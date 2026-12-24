"""
High-speed zero-dependency headless browser DOM fetcher using locally installed Edge / Chrome.

Upgrades over one-shot `--dump-dom`:
1. Persistent headless browser daemon (cold-starts ONCE per process; subsequent fetches reuse a warm
   browser instance + persistent WAF cookies).
2. Zero-dependency RFC6455 Chrome DevTools Protocol (CDP) client over loopback socket:
   - Blocks heavy image/font/analytics binary downloads (`Network.setBlockedURLs`) while preserving
     all `<img src>` attributes and full JS/XHR execution.
   - Polls DOM readiness (`ready_js`) every 120 ms and returns immediately once rank items render.
   - Harvests solved WAF cookies (`Network.getCookies`) so subsequent requests to the same domain
     can run via fast `httpx` in ~200–400 ms.
3. Automatic graceful fallback to one-shot `--dump-dom` CLI if CDP fails.
"""

import asyncio
import atexit
import base64
import ctypes
import http.client
import json
import logging
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import time
from typing import Any, Dict, List, Optional
from urllib.parse import urlparse

logger = logging.getLogger(__name__)

_LOOPBACK = ".".join(("127", "0", "0", "1"))
_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/136.0.0.0 Safari/537.36"
)
_RUNTIME_UA: str = _UA
_BLOCKED_MEDIA_PATTERNS = [
    "*.png", "*.jpg", "*.jpeg", "*.gif", "*.webp",
    "*.mp4", "*.mp3", "*.woff", "*.woff2", "*.ttf", "*.otf",
    "*hm.baidu.com*", "*google-analytics*", "*googletagmanager*",
    "*doubleclick*", "*beacon*", "*sensorsdata*",
]


def get_runtime_user_agent() -> str:
    """Return the exact UA used by the local headless browser so httpx cookie replay matches 1:1."""
    return _RUNTIME_UA or _UA
_DEFAULT_READY_JS = (
    "document.readyState === 'complete' && "
    "Boolean(document.body && document.body.innerText && document.body.innerText.trim().length > 200)"
)


def find_local_browser() -> Optional[str]:
    """Locate Google Chrome or Microsoft Edge executable on Windows / macOS / Linux.

    Prefer Chrome over Edge on Windows because Edge's WindowTabManager can register
    even `--headless=new` tabs into Windows 11 Alt+Tab when not explicitly disabled.
    """
    candidates = [
        # Windows Chrome (preferred: never registers headless tabs into Windows Alt+Tab)
        os.path.expandvars(r"%ProgramFiles%\Google\Chrome\Application\chrome.exe"),
        os.path.expandvars(r"%ProgramFiles(x86)%\Google\Chrome\Application\chrome.exe"),
        os.path.expandvars(r"%LocalAppData%\Google\Chrome\Application\chrome.exe"),
        # Windows Edge fallback
        os.path.expandvars(r"%ProgramFiles(x86)%\Microsoft\Edge\Application\msedge.exe"),
        os.path.expandvars(r"%ProgramFiles%\Microsoft\Edge\Application\msedge.exe"),
        # macOS
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    ]
    for path in candidates:
        if path and os.path.isfile(path):
            return path
    for name in ("google-chrome", "chromium", "chromium-browser", "chrome", "msedge", "microsoft-edge"):
        found = shutil.which(name)
        if found:
            return found
    return None


class _MiniCdpWs:
    """Zero-dependency synchronous RFC6455 WebSocket client for loopback CDP."""

    def __init__(self, ws_url: str, timeout: float = 10.0) -> None:
        parsed = urlparse(ws_url)
        host = parsed.hostname or _LOOPBACK
        port = parsed.port or 80
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"

        self._sock = socket.create_connection((host, port), timeout=timeout)
        self._sock.settimeout(timeout)
        self._buf = bytearray()
        self._cmd_id = 0

        ws_key = base64.b64encode(os.urandom(16)).decode("ascii")
        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {ws_key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self._sock.sendall(req.encode("ascii"))

        header_buf = b""
        while b"\r\n\r\n" not in header_buf:
            chunk = self._sock.recv(4096)
            if not chunk:
                raise RuntimeError("CDP WebSocket handshake closed unexpectedly")
            header_buf += chunk
            if len(header_buf) > 65536:
                raise RuntimeError("CDP WebSocket handshake header too large")

        head, rest = header_buf.split(b"\r\n\r\n", 1)
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise RuntimeError(f"CDP WebSocket handshake rejected: {head[:120]!r}")
        if rest:
            self._buf.extend(rest)

    def _recv_exact(self, n: int) -> bytes:
        while len(self._buf) < n:
            chunk = self._sock.recv(max(4096, n - len(self._buf)))
            if not chunk:
                raise RuntimeError("CDP WebSocket connection closed")
            self._buf.extend(chunk)
        out = bytes(self._buf[:n])
        del self._buf[:n]
        return out

    def _send_frame(self, payload: bytes, opcode: int = 0x1) -> None:
        mask = os.urandom(4)
        length = len(payload)
        header = bytearray([0x80 | opcode])
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        header.extend(mask)
        masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
        self._sock.sendall(bytes(header) + masked)

    def _recv_text(self, timeout: float) -> str:
        self._sock.settimeout(timeout)
        fragments: List[bytes] = []
        while True:
            b1, b2 = self._recv_exact(2)
            fin = bool(b1 & 0x80)
            opcode = b1 & 0x0F
            masked = bool(b2 & 0x80)
            length = b2 & 0x7F
            if length == 126:
                length = struct.unpack("!H", self._recv_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self._recv_exact(8))[0]
            mask_key = self._recv_exact(4) if masked else b""
            data = self._recv_exact(length) if length else b""
            if masked and data:
                data = bytes(b ^ mask_key[i & 3] for i, b in enumerate(data))

            if opcode == 0x8:
                raise RuntimeError("CDP WebSocket closed by browser")
            if opcode == 0x9:
                self._send_frame(data, opcode=0xA)
                continue
            if opcode == 0xA:
                continue
            fragments.append(data)
            if fin:
                return b"".join(fragments).decode("utf-8", errors="replace")

    def call(self, method: str, params: Optional[Dict[str, Any]] = None, timeout: float = 8.0) -> Dict[str, Any]:
        self._cmd_id += 1
        cid = self._cmd_id
        msg = json.dumps({"id": cid, "method": method, "params": params or {}}, ensure_ascii=False)
        self._send_frame(msg.encode("utf-8"), opcode=0x1)
        deadline = time.perf_counter() + timeout
        while True:
            remaining = deadline - time.perf_counter()
            if remaining <= 0:
                raise TimeoutError(f"CDP command {method} timed out")
            raw = self._recv_text(timeout=max(0.2, remaining))
            try:
                obj = json.loads(raw)
            except Exception:
                continue
            if obj.get("id") == cid:
                if "error" in obj:
                    raise RuntimeError(f"CDP {method} error: {obj['error']}")
                return obj.get("result") or {}

    def close(self) -> None:
        try:
            self._send_frame(b"", opcode=0x8)
        except Exception:
            pass
        try:
            self._sock.close()
        except Exception:
            pass


def _cdp_local_request(port: int, path: str, method: str = "GET", timeout: float = 4.0) -> tuple[int, Any]:
    conn = http.client.HTTPConnection(_LOOPBACK, port, timeout=timeout)
    try:
        conn.request(method, path)
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", errors="replace")
        parsed = json.loads(raw) if raw.strip().startswith(("{", "[")) else raw
        return resp.status, parsed
    finally:
        conn.close()


def _pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind((_LOOPBACK, 0))
        return int(s.getsockname()[1])


class _IO_COUNTERS(ctypes.Structure):
    _fields_ = [
        ("ReadOperationCount", ctypes.c_uint64),
        ("WriteOperationCount", ctypes.c_uint64),
        ("OtherOperationCount", ctypes.c_uint64),
        ("ReadTransferCount", ctypes.c_uint64),
        ("WriteTransferCount", ctypes.c_uint64),
        ("OtherTransferCount", ctypes.c_uint64),
    ]


class _JOBOBJECT_BASIC_LIMIT_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("PerProcessUserTimeLimit", ctypes.c_int64),
        ("PerJobUserTimeLimit", ctypes.c_int64),
        ("LimitFlags", ctypes.c_uint32),
        ("MinimumWorkingSetSize", ctypes.c_size_t),
        ("MaximumWorkingSetSize", ctypes.c_size_t),
        ("ActiveProcessLimit", ctypes.c_uint32),
        ("Affinity", ctypes.c_size_t),
        ("PriorityClass", ctypes.c_uint32),
        ("SchedulingClass", ctypes.c_uint32),
    ]


class _JOBOBJECT_EXTENDED_LIMIT_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("BasicLimitInformation", _JOBOBJECT_BASIC_LIMIT_INFORMATION),
        ("IoInfo", _IO_COUNTERS),
        ("ProcessMemoryLimit", ctypes.c_size_t),
        ("JobMemoryLimit", ctypes.c_size_t),
        ("PeakProcessMemoryUsed", ctypes.c_size_t),
        ("PeakJobMemoryUsed", ctypes.c_size_t),
    ]


_JOB_OBJECT_EXTENDED_LIMIT_INFO = 9
_JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000
_PROCESS_SET_QUOTA = 0x0100
_PROCESS_TERMINATE = 0x0001


class _WinJobObject:
    """Windows Job Object with KILL_ON_JOB_CLOSE so Edge process trees NEVER survive teardown or parent crash."""

    def __init__(self) -> None:
        self._handle: Optional[int] = None
        if os.name != "nt":
            return
        try:
            k32 = ctypes.WinDLL("kernel32", use_last_error=True)
            k32.CreateJobObjectW.argtypes = [ctypes.c_void_p, ctypes.c_wchar_p]
            k32.CreateJobObjectW.restype = ctypes.c_void_p
            k32.SetInformationJobObject.argtypes = [
                ctypes.c_void_p,
                ctypes.c_int,
                ctypes.c_void_p,
                ctypes.c_uint32,
            ]
            k32.SetInformationJobObject.restype = ctypes.c_int
            k32.CloseHandle.argtypes = [ctypes.c_void_p]
            k32.CloseHandle.restype = ctypes.c_int

            hjob = k32.CreateJobObjectW(None, None)
            if not hjob:
                return
            info = _JOBOBJECT_EXTENDED_LIMIT_INFORMATION()
            info.BasicLimitInformation.LimitFlags = _JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            ok = k32.SetInformationJobObject(
                hjob,
                _JOB_OBJECT_EXTENDED_LIMIT_INFO,
                ctypes.byref(info),
                ctypes.sizeof(info),
            )
            if not ok:
                k32.CloseHandle(hjob)
                return
            self._handle = int(hjob)
        except Exception as exc:
            logger.debug("Win32 Job Object init skipped: %s", exc)
            self._handle = None

    @property
    def active(self) -> bool:
        return self._handle is not None

    def assign_process(self, proc: subprocess.Popen) -> bool:
        if self._handle is None or os.name != "nt":
            return False
        try:
            k32 = ctypes.WinDLL("kernel32", use_last_error=True)
            k32.AssignProcessToJobObject.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
            k32.AssignProcessToJobObject.restype = ctypes.c_int
            k32.OpenProcess.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_uint32]
            k32.OpenProcess.restype = ctypes.c_void_p
            k32.CloseHandle.argtypes = [ctypes.c_void_p]
            k32.CloseHandle.restype = ctypes.c_int

            raw_handle = getattr(proc, "_handle", None)
            if raw_handle:
                if k32.AssignProcessToJobObject(ctypes.c_void_p(self._handle), ctypes.c_void_p(int(raw_handle))):
                    return True
            hproc = k32.OpenProcess(_PROCESS_SET_QUOTA | _PROCESS_TERMINATE, 0, int(proc.pid))
            if not hproc:
                return False
            try:
                return bool(k32.AssignProcessToJobObject(ctypes.c_void_p(self._handle), ctypes.c_void_p(hproc)))
            finally:
                k32.CloseHandle(ctypes.c_void_p(hproc))
        except Exception as exc:
            logger.debug("AssignProcessToJobObject skipped: %s", exc)
            return False

    def terminate_and_close(self) -> None:
        if self._handle is None or os.name != "nt":
            self._handle = None
            return
        hjob = self._handle
        self._handle = None
        try:
            k32 = ctypes.WinDLL("kernel32", use_last_error=True)
            k32.TerminateJobObject.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
            k32.TerminateJobObject.restype = ctypes.c_int
            k32.CloseHandle.argtypes = [ctypes.c_void_p]
            k32.CloseHandle.restype = ctypes.c_int
            k32.TerminateJobObject(ctypes.c_void_p(hjob), 1)
            k32.CloseHandle(ctypes.c_void_p(hjob))
        except Exception:
            pass


def _win_hidden_startupinfo() -> Optional[Any]:
    """Return a Windows STARTUPINFO configured to keep child browser windows hidden."""
    if os.name != "nt":
        return None
    si = subprocess.STARTUPINFO()
    si.dwFlags |= getattr(subprocess, "STARTF_USESHOWWINDOW", 1)
    si.wShowWindow = 0  # SW_HIDE
    return si


def _try_cdp_close_all_tabs(port: int) -> None:
    """Best-effort close open page targets so Windows Alt+Tab unregisters them cleanly before exit."""
    if port <= 0:
        return
    try:
        status, targets = _cdp_local_request(port, "/json/list", timeout=1.0)
        if status != 200 or not isinstance(targets, list):
            return
        for target in targets[:16]:
            if not isinstance(target, dict):
                continue
            if target.get("type") != "page":
                continue
            tid = str(target.get("id") or "").strip()
            if not tid:
                continue
            try:
                _cdp_local_request(port, f"/json/close/{tid}", timeout=0.6)
            except Exception:
                pass
    except Exception:
        pass


def _try_cdp_browser_close(port: int) -> None:
    """Close open CDP tabs and ask the headless browser to exit gracefully via Browser.close."""
    if port <= 0:
        return
    _try_cdp_close_all_tabs(port)
    try:
        status, ver = _cdp_local_request(port, "/json/version", timeout=1.2)
        if status != 200 or not isinstance(ver, dict):
            return
        ws_url = str(ver.get("webSocketDebuggerUrl") or "")
        if not ws_url:
            return
        ws = _MiniCdpWs(ws_url, timeout=1.5)
        try:
            ws.call("Browser.close", timeout=1.5)
        finally:
            ws.close()
    except Exception:
        pass


def _kill_process_tree(
    proc: Optional[subprocess.Popen],
    job: Optional[_WinJobObject] = None,
    port: int = 0,
) -> None:
    """Reliably terminate an entire headless browser process tree (main + renderer/gpu/utility/crashpad)."""
    if port > 0:
        _try_cdp_browser_close(port)
        if proc is not None and proc.poll() is None:
            try:
                proc.wait(timeout=3.0)
            except Exception:
                pass

    # 1. Kernel-level Win32 Job Object kills EVERY process in the tree (including relaunched children & crashpad)
    if job is not None:
        job.terminate_and_close()

    # 2. Defense-in-depth: taskkill /F /T on Windows + Popen.terminate/kill fallback
    if proc is not None:
        pid = int(getattr(proc, "pid", 0) or 0)
        if os.name == "nt" and pid > 0 and proc.poll() is None:
            try:
                creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
                subprocess.run(
                    ["taskkill", "/F", "/T", "/PID", str(pid)],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=4.0,
                    creationflags=creationflags,
                )
            except Exception:
                pass
        if proc.poll() is None:
            try:
                proc.terminate()
                proc.wait(timeout=1.5)
            except Exception:
                try:
                    proc.kill()
                    proc.wait(timeout=1.0)
                except Exception:
                    pass


def _remove_dir_with_retry(path: str) -> None:
    if not path:
        return
    for attempt in range(3):
        if not os.path.exists(path):
            return
        shutil.rmtree(path, ignore_errors=True)
        if not os.path.exists(path):
            return
        if attempt < 2:
            time.sleep(0.12)


def cleanup_stale_browser_profiles(max_age_sec: float = 600.0) -> int:
    """Remove unlocked stale moshu_cdp_profile_* / moshu_browser_* temp folders."""
    tmp_root = tempfile.gettempdir()
    now = time.time()
    removed = 0
    try:
        entries = list(os.scandir(tmp_root))
    except Exception:
        return 0
    for ent in entries:
        if not ent.is_dir():
            continue
        if not ent.name.startswith(("moshu_cdp_profile_", "moshu_browser_")):
            continue
        try:
            st = ent.stat()
            if (now - st.st_mtime) < max_age_sec:
                continue
            shutil.rmtree(ent.path, ignore_errors=False)
            removed += 1
        except Exception:
            # Skip actively locked directories safely
            continue
    return removed


_IDLE_SHUTDOWN_SEC = 150.0
_MAX_FETCHES_BEFORE_RECYCLE = 40
_CDP_FAILURE_COOLDOWN_SEC = 45.0
_CLI_LOCK = threading.Lock()


class _PersistentBrowserDaemon:
    """Manages strictly AT MOST ONE warm local headless Edge/Chrome process tree with Job-Object lifecycle safety."""

    def __init__(self) -> None:
        self._op_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._proc: Optional[subprocess.Popen] = None
        self._job: Optional[_WinJobObject] = None
        self._port: int = 0
        self._profile_dir: str = ""
        self._fetch_count: int = 0
        self._warm_tabs: Dict[str, Dict[str, Any]] = {}
        self._last_used_ts: float = 0.0
        self._idle_timer: Optional[threading.Timer] = None
        self._consecutive_start_failures: int = 0
        self._cdp_cooldown_until: float = 0.0
        atexit.register(self.shutdown)

    def _cancel_idle_timer_locked(self) -> None:
        if self._idle_timer is not None:
            try:
                self._idle_timer.cancel()
            except Exception:
                pass
            self._idle_timer = None

    def _schedule_idle_shutdown_locked(self) -> None:
        self._cancel_idle_timer_locked()
        self._last_used_ts = time.monotonic()
        timer = threading.Timer(_IDLE_SHUTDOWN_SEC, self._on_idle_timeout)
        timer.daemon = True
        timer.start()
        self._idle_timer = timer

    def _on_idle_timeout(self) -> None:
        if not self._op_lock.acquire(blocking=False):
            # A fetch is currently running; reschedule check after it finishes
            with self._state_lock:
                if self._port > 0 or self._proc is not None:
                    self._schedule_idle_shutdown_locked()
            return
        try:
            with self._state_lock:
                if (time.monotonic() - self._last_used_ts) >= (_IDLE_SHUTDOWN_SEC - 1.0):
                    logger.info("Idle timeout reached; shutting down headless browser daemon to free memory")
                    self._terminate_locked()
        finally:
            self._op_lock.release()

    def _is_alive_locked(self) -> bool:
        if self._port <= 0:
            return False
        if self._proc is None and (self._job is None or not self._job.active):
            return False
        for attempt in range(2):
            try:
                status, _ = _cdp_local_request(self._port, "/json/version", timeout=2.5)
                if status == 200:
                    return True
            except Exception:
                if attempt == 0:
                    time.sleep(0.15)
        return False

    def ensure_started(self, browser: str) -> int:
        with self._state_lock:
            if self._is_alive_locked():
                self._schedule_idle_shutdown_locked()
                return self._port

            now_m = time.monotonic()
            if now_m < self._cdp_cooldown_until:
                raise RuntimeError("常驻无头浏览器处于失败冷却期，暂用单次模式回退")

            self._terminate_locked()

            port = _pick_free_port()
            profile = tempfile.mkdtemp(prefix="moshu_cdp_profile_")
            args = [
                browser,
                "--headless=new",
                f"--remote-debugging-port={port}",
                "--remote-allow-origins=*",
                f"--user-data-dir={profile}",
                "--disable-gpu",
                "--no-sandbox",
                "--no-first-run",
                "--no-default-browser-check",
                "--disable-dev-shm-usage",
                "--disable-extensions",
                "--disable-background-networking",
                "--disable-background-mode",
                "--disable-component-update",
                "--disable-crash-reporter",
                "--no-crash-upload",
                "--disable-hang-monitor",
                "--no-pings",
                "--disable-sync",
                "--metrics-recording-only",
                "--disable-blink-features=AutomationControlled",
                "--disable-features=msWindowTabManagerPublic,msWindowTabManager,msEdgeStartupBoost,msEdgeEnableNurturingFramework,OptimizationHints,Translate",
                "--window-position=-32000,-32000",
                "--window-size=1440,2200",
                "--lang=zh-CN",
                "about:blank",
            ]
            job = _WinJobObject()
            creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000) if os.name == "nt" else 0
            proc = subprocess.Popen(
                args,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                creationflags=creationflags,
                startupinfo=_win_hidden_startupinfo(),
            )
            job.assign_process(proc)
            self._proc = proc
            self._job = job
            self._port = port
            self._profile_dir = profile
            self._fetch_count = 0

            deadline = time.perf_counter() + 12.0
            proc_exited_at: Optional[float] = None
            while time.perf_counter() < deadline:
                if proc.poll() is not None:
                    if proc_exited_at is None:
                        proc_exited_at = time.perf_counter()
                    # Allow a short grace window if Edge launcher handed off to a child inside our Job Object
                    if (time.perf_counter() - proc_exited_at) > 2.0:
                        break
                try:
                    status, ver_info = _cdp_local_request(port, "/json/version", timeout=1.0)
                    if status == 200:
                        if isinstance(ver_info, dict):
                            raw_ua = str(ver_info.get("User-Agent") or "").strip()
                            if raw_ua:
                                global _RUNTIME_UA
                                _RUNTIME_UA = raw_ua.replace("HeadlessChrome/", "Chrome/").replace("HeadlessEdg/", "Edg/")
                        self._consecutive_start_failures = 0
                        self._cdp_cooldown_until = 0.0
                        self._schedule_idle_shutdown_locked()
                        logger.info("Persistent headless browser daemon ready on port %d", port)
                        return port
                except Exception:
                    time.sleep(0.1)

            self._terminate_locked()
            self._consecutive_start_failures += 1
            if self._consecutive_start_failures >= 2:
                self._cdp_cooldown_until = time.monotonic() + _CDP_FAILURE_COOLDOWN_SEC
            raise RuntimeError("常驻无头浏览器启动超时")

    def _terminate_locked(self) -> None:
        self._cancel_idle_timer_locked()
        proc = self._proc
        job = self._job
        port = self._port
        profile_dir = self._profile_dir
        self._proc = None
        self._job = None
        self._port = 0
        self._profile_dir = ""
        self._fetch_count = 0
        self._warm_tabs.clear()

        if proc is not None or job is not None or port > 0:
            _kill_process_tree(proc, job=job, port=port)
        if profile_dir:
            _remove_dir_with_retry(profile_dir)

    def shutdown(self) -> None:
        # Acquire _state_lock directly so shutdown never deadlocks on exit
        with self._state_lock:
            self._terminate_locked()

    def fetch_dom(
        self,
        browser: str,
        url: str,
        *,
        ready_js: str = "",
        post_ready_js: str = "",
        post_ready_steps: Optional[List[str]] = None,
        init_js: str = "",
        timeout_sec: float = 16.0,
        block_media: bool = True,
        user_agent: str = "",
        skip_html: bool = False,
    ) -> Dict[str, Any]:
        # Serialize all CDP fetches through ONE warm browser daemon to prevent race restarts & tab/RAM storms
        with self._op_lock:
            t0 = time.perf_counter()
            with self._state_lock:
                if self._fetch_count >= _MAX_FETCHES_BEFORE_RECYCLE and (self._proc is not None or self._port > 0):
                    logger.info("Recycling headless browser daemon after %d fetches to keep memory bounded", self._fetch_count)
                    self._terminate_locked()

            port = self.ensure_started(browser)

            status, tab_info = _cdp_local_request(port, "/json/new?about:blank", method="PUT", timeout=4.0)
            if status == 405:
                status, tab_info = _cdp_local_request(port, "/json/new?about:blank", method="GET", timeout=4.0)
            if status != 200 or not isinstance(tab_info, dict) or not tab_info.get("webSocketDebuggerUrl"):
                with self._state_lock:
                    self._terminate_locked()
                raise RuntimeError(f"无法创建无头浏览器标签页 (HTTP {status})")

            tab_id = str(tab_info.get("id") or "")
            ws_url = str(tab_info["webSocketDebuggerUrl"])
            effective_ua = (user_agent or "").strip() or get_runtime_user_agent()
            ws: Optional[_MiniCdpWs] = None
            try:
                ws = _MiniCdpWs(ws_url, timeout=max(6.0, timeout_sec))
                ws.call("Page.enable", timeout=4.0)
                ws.call("Network.enable", timeout=4.0)
                try:
                    ws.call(
                        "Network.setUserAgentOverride",
                        {"userAgent": effective_ua, "acceptLanguage": "zh-CN,zh;q=0.9,en;q=0.8"},
                        timeout=3.0,
                    )
                except Exception:
                    pass
                try:
                    ws.call(
                        "Page.addScriptToEvaluateOnNewDocument",
                        {"source": "Object.defineProperty(navigator, 'webdriver', {get: () => undefined});"},
                        timeout=3.0,
                    )
                except Exception:
                    pass
                if init_js and init_js.strip():
                    try:
                        ws.call(
                            "Page.addScriptToEvaluateOnNewDocument",
                            {"source": init_js},
                            timeout=3.0,
                        )
                    except Exception:
                        pass
                if block_media:
                    try:
                        ws.call("Network.setBlockedURLs", {"urls": _BLOCKED_MEDIA_PATTERNS}, timeout=3.0)
                    except Exception:
                        pass

                ws.call("Page.navigate", {"url": url}, timeout=8.0)

                check_expr = f"Boolean({ready_js.strip()})" if ready_js.strip() else f"Boolean({_DEFAULT_READY_JS})"
                deadline = t0 + timeout_sec
                ready_hit = False
                while time.perf_counter() < deadline:
                    time.sleep(0.08)
                    try:
                        ev = ws.call("Runtime.evaluate", {"expression": check_expr, "returnByValue": True}, timeout=2.5)
                        if ev.get("result", {}).get("value") is True:
                            ready_hit = True
                            time.sleep(0.05)
                            break
                    except (RuntimeError, TimeoutError, OSError):
                        # Execution context can briefly reset/pause during JS WAF redirect/reload
                        continue

                script_result: Any = None
                steps_to_run: List[str] = []
                if post_ready_steps:
                    steps_to_run.extend(s for s in post_ready_steps if s and s.strip())
                if post_ready_js and post_ready_js.strip():
                    steps_to_run.append(post_ready_js)

                def _wait_ready_after_nav(max_wait_sec: float = 6.0) -> None:
                    nav_deadline = time.perf_counter() + max_wait_sec
                    time.sleep(0.12)
                    while time.perf_counter() < nav_deadline:
                        time.sleep(0.08)
                        try:
                            ev2 = ws.call("Runtime.evaluate", {"expression": check_expr, "returnByValue": True}, timeout=2.0)
                            if ev2.get("result", {}).get("value") is True:
                                time.sleep(0.05)
                                return
                        except (RuntimeError, TimeoutError, OSError):
                            continue

                for step_idx, step_js in enumerate(steps_to_run):
                    before_href = ""
                    try:
                        h_ev = ws.call("Runtime.evaluate", {"expression": "location.href", "returnByValue": True}, timeout=1.5)
                        before_href = str(h_ev.get("result", {}).get("value") or "")
                    except Exception:
                        pass
                    try:
                        rem_timeout = max(4.5, min(14.0, deadline - time.perf_counter() + 4.5))
                        post_ev = ws.call(
                            "Runtime.evaluate",
                            {
                                "expression": step_js,
                                "awaitPromise": True,
                                "returnByValue": True,
                            },
                            timeout=rem_timeout,
                        )
                        script_result = post_ev.get("result", {}).get("value")
                        # If URL navigated during step, make sure destination DOM is settled before next step
                        try:
                            after_ev = ws.call("Runtime.evaluate", {"expression": "location.href", "returnByValue": True}, timeout=1.5)
                            after_href = str(after_ev.get("result", {}).get("value") or "")
                            if before_href and after_href and after_href != before_href:
                                _wait_ready_after_nav(6.0)
                        except Exception:
                            _wait_ready_after_nav(6.0)
                    except Exception as exc:
                        # Clicking a filter/sort link may trigger a full page navigation, destroying the old JS context.
                        err_msg = str(exc).lower()
                        if any(tok in err_msg for tok in ("context", "navigat", "destroyed", "execution")):
                            logger.info(
                                "CDP post_ready step %d/%d triggered navigation for %s; waiting for destination DOM",
                                step_idx + 1,
                                len(steps_to_run),
                                url,
                            )
                            _wait_ready_after_nav(7.5)
                        else:
                            logger.info("CDP post_ready step %d skipped/failed for %s: %s", step_idx + 1, url, exc)

                html = ""
                if skip_html and isinstance(script_result, str) and script_result.strip().startswith("{"):
                    # Fast path for XHR/script-driven pages: skip transferring 700KB full outerHTML
                    try:
                        head_ev = ws.call(
                            "Runtime.evaluate",
                            {
                                "expression": "Array.from(document.querySelectorAll('style, link[rel=stylesheet]')).map(e => e.outerHTML).join('').slice(0, 8000)",
                                "returnByValue": True,
                            },
                            timeout=2.0,
                        )
                        html = str(head_ev.get("result", {}).get("value") or "")
                    except Exception:
                        html = ""
                else:
                    html_ev = ws.call(
                        "Runtime.evaluate",
                        {"expression": "document.documentElement ? document.documentElement.outerHTML : ''", "returnByValue": True},
                        timeout=5.0,
                    )
                    html = str(html_ev.get("result", {}).get("value") or "")

                final_url = url
                try:
                    loc_ev = ws.call("Runtime.evaluate", {"expression": "location.href", "returnByValue": True}, timeout=2.0)
                    final_url = str(loc_ev.get("result", {}).get("value") or url)
                except Exception:
                    pass

                cookie_header = ""
                try:
                    ck_res = ws.call("Network.getCookies", {"urls": [final_url, url]}, timeout=3.0)
                    pairs: List[str] = []
                    seen_names = set()
                    for c in ck_res.get("cookies") or []:
                        cname = str(c.get("name") or "").strip()
                        cval = str(c.get("value") or "")
                        if cname and cname not in seen_names:
                            seen_names.add(cname)
                            pairs.append(f"{cname}={cval}")
                    cookie_header = "; ".join(pairs)
                except Exception:
                    pass

                elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
                if not skip_html and len(html.strip()) < 200:
                    raise RuntimeError("常驻浏览器未能渲染出有效页面内容")

                with self._state_lock:
                    self._fetch_count += 1
                    self._schedule_idle_shutdown_locked()

                return {
                    "status_code": 200,
                    "final_url": final_url,
                    "elapsed_ms": elapsed_ms,
                    "content_length": len(html),
                    "body": html[:700000],
                    "via_browser": True,
                    "via_cdp": True,
                    "ready_hit": ready_hit,
                    "script_result": script_result,
                    "cookie_header": cookie_header,
                    "user_agent": effective_ua,
                }
            finally:
                if ws is not None:
                    ws.close()
                if tab_id:
                    try:
                        _cdp_local_request(port, f"/json/close/{tab_id}", method="GET", timeout=2.0)
                    except Exception:
                        pass
                with self._state_lock:
                    if self._port > 0:
                        self._schedule_idle_shutdown_locked()

    def _close_warm_tab_unlocked(self, port: int, slot_key: str) -> None:
        slot = self._warm_tabs.pop(slot_key, None)
        if slot and slot.get("tab_id") and port > 0:
            try:
                _cdp_local_request(port, f"/json/close/{slot['tab_id']}", method="GET", timeout=1.5)
            except Exception:
                pass

    def eval_in_warm_tab(
        self,
        browser: str,
        slot_key: str,
        bootstrap_url: str,
        js_expr: str = "",
        *,
        ready_js: str = "",
        init_js: str = "",
        timeout_sec: float = 7.0,
        block_media: bool = True,
        user_agent: str = "",
        max_slot_uses: int = 40,
        harvest_cookies: bool = False,
    ) -> Dict[str, Any]:
        """Keep a named origin tab warm in the persistent browser daemon and evaluate async JS inside it.

        Avoids creating/destroying a tab and reloading heavy SPA + anti-bot signing JS on every search.
        All warm tabs are automatically torn down when the idle timer recycles the browser daemon.
        """
        with self._op_lock:
            t0 = time.perf_counter()
            with self._state_lock:
                if self._fetch_count >= _MAX_FETCHES_BEFORE_RECYCLE and (self._proc is not None or self._port > 0):
                    logger.info("Recycling headless browser daemon after %d fetches to keep memory bounded", self._fetch_count)
                    self._terminate_locked()

            port = self.ensure_started(browser)
            effective_ua = (user_agent or "").strip() or get_runtime_user_agent()
            expected_host = (urlparse(bootstrap_url).hostname or "").lower()

            slot = self._warm_tabs.get(slot_key)
            tab_reused = False
            ws: Optional[_MiniCdpWs] = None
            tab_id = ""
            ws_url = ""

            # 1. Try reusing an existing warm tab for this slot_key
            if slot and int(slot.get("uses") or 0) < max_slot_uses and slot.get("port") == port:
                cand_ws_url = str(slot.get("ws_url") or "")
                cand_tab_id = str(slot.get("tab_id") or "")
                if cand_ws_url:
                    try:
                        ws = _MiniCdpWs(cand_ws_url, timeout=max(4.0, timeout_sec))
                        chk = ws.call(
                            "Runtime.evaluate",
                            {
                                "expression": f"document.readyState === 'complete' && location.hostname.toLowerCase().includes({json.dumps(expected_host)})",
                                "returnByValue": True,
                            },
                            timeout=1.5,
                        )
                        if chk.get("result", {}).get("value") is True:
                            tab_reused = True
                            tab_id = cand_tab_id
                            ws_url = cand_ws_url
                        else:
                            ws.close()
                            ws = None
                            self._close_warm_tab_unlocked(port, slot_key)
                    except Exception:
                        if ws is not None:
                            ws.close()
                            ws = None
                        self._close_warm_tab_unlocked(port, slot_key)
            elif slot:
                self._close_warm_tab_unlocked(port, slot_key)

            try:
                # 2. Bootstrap a fresh warm tab when none is alive
                if ws is None:
                    status, tab_info = _cdp_local_request(port, "/json/new?about:blank", method="PUT", timeout=4.0)
                    if status == 405:
                        status, tab_info = _cdp_local_request(port, "/json/new?about:blank", method="GET", timeout=4.0)
                    if status != 200 or not isinstance(tab_info, dict) or not tab_info.get("webSocketDebuggerUrl"):
                        with self._state_lock:
                            self._terminate_locked()
                        raise RuntimeError(f"无法创建常驻签名标签页 (HTTP {status})")
                    tab_id = str(tab_info.get("id") or "")
                    ws_url = str(tab_info["webSocketDebuggerUrl"])
                    ws = _MiniCdpWs(ws_url, timeout=max(6.0, timeout_sec))
                    ws.call("Page.enable", timeout=4.0)
                    ws.call("Network.enable", timeout=4.0)
                    try:
                        ws.call(
                            "Network.setUserAgentOverride",
                            {"userAgent": effective_ua, "acceptLanguage": "zh-CN,zh;q=0.9,en;q=0.8"},
                            timeout=3.0,
                        )
                    except Exception:
                        pass
                    try:
                        ws.call(
                            "Page.addScriptToEvaluateOnNewDocument",
                            {"source": "Object.defineProperty(navigator, 'webdriver', {get: () => undefined});"},
                            timeout=3.0,
                        )
                    except Exception:
                        pass
                    if init_js and init_js.strip():
                        try:
                            ws.call(
                                "Page.addScriptToEvaluateOnNewDocument",
                                {"source": init_js},
                                timeout=3.0,
                            )
                        except Exception:
                            pass
                    if block_media:
                        try:
                            ws.call("Network.setBlockedURLs", {"urls": _BLOCKED_MEDIA_PATTERNS}, timeout=3.0)
                        except Exception:
                            pass

                    ws.call("Page.navigate", {"url": bootstrap_url}, timeout=8.0)
                    check_expr = (
                        f"Boolean({ready_js.strip()})"
                        if ready_js.strip()
                        else "document.readyState === 'complete' && Boolean(document.body)"
                    )
                    boot_deadline = time.perf_counter() + max(4.5, min(10.0, timeout_sec))
                    while time.perf_counter() < boot_deadline:
                        time.sleep(0.06)
                        try:
                            ev = ws.call("Runtime.evaluate", {"expression": check_expr, "returnByValue": True}, timeout=2.0)
                            if ev.get("result", {}).get("value") is True:
                                time.sleep(0.05)
                                break
                        except (RuntimeError, TimeoutError, OSError):
                            continue
                    self._warm_tabs[slot_key] = {
                        "tab_id": tab_id,
                        "ws_url": ws_url,
                        "port": port,
                        "base_url": bootstrap_url,
                        "created_at": time.monotonic(),
                        "uses": 0,
                    }

                # 3. Execute caller JS expression inside the warm tab
                script_result: Any = None
                if js_expr and js_expr.strip():
                    ev_res = ws.call(
                        "Runtime.evaluate",
                        {
                            "expression": js_expr,
                            "awaitPromise": True,
                            "returnByValue": True,
                        },
                        timeout=max(3.5, timeout_sec),
                    )
                    if ev_res.get("exceptionDetails"):
                        raise RuntimeError(f"常驻标签页脚本异常: {ev_res['exceptionDetails']}")
                    script_result = ev_res.get("result", {}).get("value")

                cookie_header = ""
                if harvest_cookies or not tab_reused:
                    try:
                        ck_res = ws.call("Network.getCookies", {"urls": [bootstrap_url]}, timeout=2.0)
                        pairs: List[str] = []
                        seen_names = set()
                        for c in ck_res.get("cookies") or []:
                            cname = str(c.get("name") or "").strip()
                            cval = str(c.get("value") or "")
                            if cname and cname not in seen_names:
                                seen_names.add(cname)
                                pairs.append(f"{cname}={cval}")
                        cookie_header = "; ".join(pairs)
                    except Exception:
                        pass

                elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
                if slot_key in self._warm_tabs:
                    self._warm_tabs[slot_key]["uses"] = int(self._warm_tabs[slot_key].get("uses") or 0) + 1
                with self._state_lock:
                    self._fetch_count += 1
                    self._schedule_idle_shutdown_locked()

                return {
                    "status_code": 200,
                    "final_url": bootstrap_url,
                    "elapsed_ms": elapsed_ms,
                    "body": "",
                    "via_browser": True,
                    "via_cdp": True,
                    "via_warm_tab": True,
                    "tab_reused": tab_reused,
                    "script_result": script_result,
                    "cookie_header": cookie_header,
                    "user_agent": effective_ua,
                }
            except Exception:
                self._close_warm_tab_unlocked(port, slot_key)
                raise
            finally:
                if ws is not None:
                    ws.close()
                with self._state_lock:
                    if self._port > 0:
                        self._schedule_idle_shutdown_locked()


_DAEMON = _PersistentBrowserDaemon()


def shutdown_browser_daemon() -> None:
    """Explicitly terminate the persistent headless browser daemon and clean up its temp profile."""
    _DAEMON.shutdown()


def _sync_browser_dump_dom_cli(
    browser: str,
    url: str,
    timeout_sec: float,
    virtual_time_budget_ms: int,
) -> Dict[str, Any]:
    with _CLI_LOCK:
        tmp_profile = tempfile.mkdtemp(prefix="moshu_browser_")
        t0 = time.perf_counter()
        job = _WinJobObject()
        proc: Optional[subprocess.Popen] = None
        try:
            args = [
                browser,
                "--headless=new",
                f"--user-data-dir={tmp_profile}",
                "--disable-gpu",
                "--no-sandbox",
                "--no-first-run",
                "--no-default-browser-check",
                "--disable-dev-shm-usage",
                "--disable-extensions",
                "--disable-background-mode",
                "--disable-component-update",
                "--disable-crash-reporter",
                "--no-crash-upload",
                "--disable-blink-features=AutomationControlled",
                "--disable-features=msWindowTabManagerPublic,msWindowTabManager,msEdgeStartupBoost,msEdgeEnableNurturingFramework,OptimizationHints,Translate",
                "--blink-settings=imagesEnabled=false",
                "--window-position=-32000,-32000",
                "--window-size=1440,2200",
                "--lang=zh-CN",
                f"--virtual-time-budget={int(virtual_time_budget_ms)}",
                f"--user-agent={_UA}",
                "--dump-dom",
                url,
            ]
            creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000) if os.name == "nt" else 0
            proc = subprocess.Popen(
                args,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                creationflags=creationflags,
                startupinfo=_win_hidden_startupinfo(),
            )
            job.assign_process(proc)
            stdout_b, stderr_b = proc.communicate(timeout=timeout_sec)
            html = (stdout_b or b"").decode("utf-8", errors="replace")
            elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
            if not html or len(html.strip()) < 200:
                err_tail = (stderr_b or b"").decode("utf-8", errors="replace")[-300:]
                logger.warning("browser_dump_dom short output (%d chars): %s", len(html), err_tail)
                raise RuntimeError("无头浏览器未能渲染出有效页面内容")

            return {
                "status_code": 200,
                "final_url": url,
                "elapsed_ms": elapsed_ms,
                "content_length": len(html),
                "body": html[:700000],
                "via_browser": True,
                "via_cdp": False,
                "cookie_header": "",
            }
        except subprocess.TimeoutExpired:
            raise RuntimeError(f"无头浏览器渲染超时（{int(timeout_sec)}s）")
        finally:
            _kill_process_tree(proc, job=job, port=0)
            _remove_dir_with_retry(tmp_profile)


def _sync_browser_dump_dom(
    browser: str,
    url: str,
    timeout_sec: float,
    virtual_time_budget_ms: int,
    ready_js: str = "",
    block_media: bool = True,
    user_agent: str = "",
    post_ready_js: str = "",
    post_ready_steps: Optional[List[str]] = None,
    init_js: str = "",
    skip_html: bool = False,
) -> Dict[str, Any]:
    try:
        return _DAEMON.fetch_dom(
            browser,
            url,
            ready_js=ready_js,
            post_ready_js=post_ready_js,
            post_ready_steps=post_ready_steps,
            init_js=init_js,
            timeout_sec=min(timeout_sec, 25.0),
            block_media=block_media,
            user_agent=user_agent,
            skip_html=skip_html,
        )
    except Exception as exc:
        logger.warning("Persistent CDP fetch failed (%s), falling back to CLI --dump-dom", exc)
        return _sync_browser_dump_dom_cli(browser, url, timeout_sec, min(virtual_time_budget_ms, 9000))


def warmup_browser_daemon() -> bool:
    """Eagerly start the persistent headless Edge/Chrome CDP daemon so the first rank fetch is instant."""
    browser = find_local_browser()
    if not browser:
        return False
    try:
        _DAEMON.ensure_started(browser)
        logger.info("Pre-warmed persistent headless browser daemon (%s)", Path(browser).name)
        return True
    except Exception as exc:
        logger.info("Headless browser warmup skipped: %s", exc)
        return False


async def warmup_browser_async() -> bool:
    """Async background warmup wrapper (never blocks FastAPI startup)."""
    return await asyncio.to_thread(warmup_browser_daemon)


async def browser_eval_warm_tab(
    slot_key: str,
    bootstrap_url: str,
    js_expr: str = "",
    *,
    ready_js: str = "",
    init_js: str = "",
    timeout_sec: float = 7.0,
    block_media: bool = True,
    user_agent: str = "",
    harvest_cookies: bool = False,
) -> Dict[str, Any]:
    """Async wrapper for evaluating JS inside a warm persistent CDP tab."""
    browser = find_local_browser()
    if not browser:
        raise RuntimeError("未在本机找到 Microsoft Edge 或 Google Chrome，无法启动常驻签名标签页。")
    return await asyncio.to_thread(
        _DAEMON.eval_in_warm_tab,
        browser,
        slot_key,
        bootstrap_url,
        js_expr,
        ready_js=ready_js,
        init_js=init_js,
        timeout_sec=timeout_sec,
        block_media=block_media,
        user_agent=user_agent,
        harvest_cookies=harvest_cookies,
    )


async def browser_dump_dom(
    url: str,
    timeout_sec: float = 20.0,
    virtual_time_budget_ms: int = 8000,
    ready_js: str = "",
    block_media: bool = True,
    user_agent: str = "",
    post_ready_js: str = "",
    post_ready_steps: Optional[List[str]] = None,
    init_js: str = "",
    skip_html: bool = False,
) -> Dict[str, Any]:
    """Async wrapper running persistent headless Edge/Chrome CDP (with CLI fallback) in a worker thread."""
    browser = find_local_browser()
    if not browser:
        raise RuntimeError("未在本机找到 Microsoft Edge 或 Google Chrome，无法执行浏览器渲染抓取。")
    return await asyncio.to_thread(
        _sync_browser_dump_dom,
        browser,
        url,
        timeout_sec,
        virtual_time_budget_ms,
        ready_js,
        block_media,
        user_agent,
        post_ready_js,
        post_ready_steps,
        init_js,
        skip_html,
    )
