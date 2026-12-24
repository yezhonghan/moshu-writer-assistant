import ctypes
import inspect
import os
from pathlib import Path
import socket
import sys
import threading
import time
import uvicorn
import webview

from app.main import app


def _set_windows_app_user_model_id() -> None:
    if os.name != "nt":
        return
    try:
        ctypes.windll.shell32.SetCurrentProcessExplicitAppUserModelID("com.moshu.writer.assistant")
    except Exception:
        pass


def _resolve_icon_path() -> str | None:
    candidates: list[Path] = []
    if getattr(sys, "frozen", False):
        if hasattr(sys, "_MEIPASS"):
            candidates.append(Path(sys._MEIPASS) / "app_icon.ico")
        candidates.append(Path(sys.executable).resolve().parent / "app_icon.ico")
    here = Path(__file__).resolve().parent
    candidates.append(here / "app_icon.ico")
    for p in candidates:
        if p.exists() and p.is_file():
            return str(p)
    return None


def _find_free_port(preferred: int = 18765) -> int:
    for candidate in (preferred, preferred + 1, preferred + 2, 0):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            try:
                s.bind(("127.0.0.1", candidate))
                return int(s.getsockname()[1])
            except OSError:
                continue
    raise RuntimeError("无法分配本地空闲端口，请检查系统端口占用情况。")


class _DesktopBridge:
    """JS-callable bridge for native Windows file save dialogs inside PyWebView."""

    def __init__(self) -> None:
        self._window = None

    def bind_window(self, win) -> None:
        self._window = win

    def save_text_file(self, filename: str, content: str) -> dict:
        if self._window is None:
            return {"ok": False, "fallback": True}
        try:
            save_mode = getattr(getattr(webview, "FileDialog", None), "SAVE", None)
            if save_mode is None:
                save_mode = getattr(webview, "SAVE_DIALOG", 30)
            ext = Path(filename).suffix.lower()
            if ext == ".md":
                file_types = ("Markdown 文档 (*.md)", "所有文件 (*.*)")
            else:
                file_types = ("纯文本文件 (*.txt)", "所有文件 (*.*)")
            result = self._window.create_file_dialog(
                save_mode,
                save_filename=filename,
                file_types=file_types,
            )
            if not result:
                return {"ok": False, "cancelled": True}
            target = result[0] if isinstance(result, (list, tuple)) else str(result)
            if not target:
                return {"ok": False, "cancelled": True}
            Path(target).write_text(content, encoding="utf-8")
            return {"ok": True, "path": str(target)}
        except Exception as exc:
            return {"ok": False, "fallback": True, "error": str(exc)}


def main() -> None:
    _set_windows_app_user_model_id()
    port = _find_free_port(18765)
    config = uvicorn.Config(app, host="127.0.0.1", port=port, log_level="warning")
    server = uvicorn.Server(config)

    t = threading.Thread(target=server.run, daemon=True)
    t.start()

    # Wait for uvicorn socket readiness (startup cloud sync runs silently in background)
    for _ in range(80):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            if s.connect_ex(("127.0.0.1", port)) == 0:
                break
        time.sleep(0.1)

    try:
        webview.settings["ALLOW_DOWNLOADS"] = True
    except Exception:
        pass

    bridge = _DesktopBridge()
    win = webview.create_window(
        "墨枢作家助手",
        f"http://127.0.0.1:{port}",
        width=1440,
        height=900,
        min_size=(1024, 700),
        js_api=bridge,
    )
    bridge.bind_window(win)
    start_kwargs: dict = {}
    icon_path = _resolve_icon_path()
    if icon_path and "icon" in inspect.signature(webview.start).parameters:
        start_kwargs["icon"] = icon_path
    try:
        webview.start(**start_kwargs)
    finally:
        server.should_exit = True
        # Window is already closed; wait silently in background for cloud sync push to finish
        t.join(timeout=26.0)
        try:
            from app.services.browser_fetch_service import shutdown_browser_daemon

            shutdown_browser_daemon()
        except Exception:
            pass


if __name__ == "__main__":
    main()
