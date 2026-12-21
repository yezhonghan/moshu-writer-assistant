import asyncio
import ipaddress
import socket
import time
from collections import defaultdict, deque
from typing import Any, Deque, Dict, List, Optional, Tuple
from urllib.parse import urlparse
from weakref import WeakKeyDictionary

import httpx

from ..database import db_session

# Sliding window timestamps per domain for rate limiting (bounded to prevent unbounded host growth)
_RATE_WINDOW: Dict[str, Deque[float]] = defaultdict(deque)
_MAX_RATE_HOSTS = 128

# Event-loop-scoped keep-alive HTTP client pool so bulk chapter fetches reuse TCP/TLS connections cleanly
_OUTBOUND_CLIENTS: "WeakKeyDictionary[asyncio.AbstractEventLoop, httpx.AsyncClient]" = WeakKeyDictionary()


class RateLimitExceededError(ValueError):
    """Raised when local outbound per-domain rate limit is reached (must NOT trigger headless browser fallback)."""


def _get_outbound_client() -> httpx.AsyncClient:
    loop = asyncio.get_running_loop()
    client = _OUTBOUND_CLIENTS.get(loop)
    if client is None or client.is_closed:
        client = httpx.AsyncClient(
            trust_env=True,
            follow_redirects=True,
            max_redirects=6,
            timeout=httpx.Timeout(18.0, connect=10.0),
            limits=httpx.Limits(max_connections=48, max_keepalive_connections=24, keepalive_expiry=45.0),
        )
        _OUTBOUND_CLIENTS[loop] = client
    return client


async def close_outbound_clients() -> None:
    """Gracefully close pooled outbound httpx clients for the active event loop on shutdown."""
    try:
        loop = asyncio.get_running_loop()
    except RuntimeError:
        return
    client = _OUTBOUND_CLIENTS.pop(loop, None)
    if client is not None and not client.is_closed:
        try:
            await client.aclose()
        except Exception:
            pass

# Standard desktop Chrome browser headers to avoid false-positive WAF/202 bot blocks
BROWSER_HEADERS = {
    "User-Agent": (
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
        "AppleWebKit/537.36 (KHTML, like Gecko) "
        "Chrome/131.0.0.0 Safari/537.36"
    ),
    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8",
    "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
    "Cache-Control": "no-cache",
    "Pragma": "no-cache",
    "Upgrade-Insecure-Requests": "1",
    "Sec-Fetch-Dest": "document",
    "Sec-Fetch-Mode": "navigate",
    "Sec-Fetch-Site": "same-origin",
}
SANDBOXED_HEADERS = BROWSER_HEADERS


def load_outbound_policy() -> Dict[str, Any]:
    with db_session() as conn:
        rows = conn.execute(
            "SELECT key, value FROM settings WHERE key LIKE 'outbound_%'"
        ).fetchall()
    data = {r["key"]: r["value"] for r in rows}
    return {
        "outbound_mode": data.get("outbound_mode", "all"),
        "outbound_domains": data.get("outbound_domains", ""),
        "outbound_rate_limit": int(data.get("outbound_rate_limit", "20") or 20),
        "outbound_strip_cookies": data.get("outbound_strip_cookies", "true") == "true",
    }


def _match_domain(host: str, allowed_patterns: List[str]) -> bool:
    host_l = host.lower()
    for pat in allowed_patterns:
        p = pat.strip().lower()
        if not p:
            continue
        if host_l == p or host_l.endswith("." + p):
            return True
    return False


_FAKE_IP_V4_NETS = (
    ipaddress.ip_network("198.18.0.0/15"),
)
_FAKE_IP_V6_NETS = (
    ipaddress.ip_network("2001:2::/48"),  # Benchmarking / Clash-Mihomo IPv6 Fake-IP
    ipaddress.ip_network("fc00::/18"),    # Sing-box / Mihomo IPv6 Fake-IP
)


def _is_fake_ip(ip_obj: ipaddress.IPv4Address | ipaddress.IPv6Address) -> bool:
    if ip_obj.version == 4:
        return any(ip_obj in net for net in _FAKE_IP_V4_NETS)
    return any(ip_obj in net for net in _FAKE_IP_V6_NETS)


_SAFE_HOST_CACHE: Dict[str, float] = {}
_SAFE_HOST_TTL_SEC = 300.0
_MAX_SAFE_HOST_CACHE = 256


def _ensure_safe_public_host(host: str) -> None:
    if not host:
        raise ValueError("无效的目标域名")
    host_l = host.lower()
    if host_l in ("localhost", "127.0.0.1", "::1"):
        raise ValueError("安全策略拦截：禁止访问本机回环地址")
    now = time.time()
    cached_ts = _SAFE_HOST_CACHE.get(host_l)
    if cached_ts is not None and (now - cached_ts) < _SAFE_HOST_TTL_SEC:
        return
    try:
        infos = socket.getaddrinfo(host, None)
        for info in infos:
            ip_str = info[4][0]
            ip_obj = ipaddress.ip_address(ip_str)
            # Allow Clash/Mihomo/Sing-box TUN Fake-IP DNS ranges (IPv4 & IPv6)
            if _is_fake_ip(ip_obj):
                continue
            if ip_obj.is_private or ip_obj.is_loopback or ip_obj.is_link_local or ip_obj.is_reserved:
                raise ValueError(f"安全策略拦截：禁止访问内网/保留地址 ({ip_str})")
    except socket.gaierror:
        raise ValueError(f"无法解析域名：{host}")
    if len(_SAFE_HOST_CACHE) >= _MAX_SAFE_HOST_CACHE:
        _SAFE_HOST_CACHE.clear()
    _SAFE_HOST_CACHE[host_l] = now


def _check_rate_limit(host: str, rpm: int) -> None:
    if rpm <= 0:
        return
    now = time.time()
    if len(_RATE_WINDOW) > _MAX_RATE_HOSTS:
        stale_hosts = [h for h, dq in list(_RATE_WINDOW.items()) if not dq or (now - dq[-1]) > 120.0]
        for h in stale_hosts:
            _RATE_WINDOW.pop(h, None)
    q = _RATE_WINDOW[host]
    while q and now - q[0] > 60.0:
        q.popleft()
    if len(q) >= rpm:
        raise RateLimitExceededError(f"已触发域名 {host} 的安全频控上限（每分钟最多 {rpm} 次）")
    q.append(now)


async def sanitized_fetch(
    url: str,
    method: str = "GET",
    extra_headers: Optional[Dict[str, str]] = None,
    max_body_chars: int = 250000,
) -> Dict[str, Any]:
    """
    Standard outbound HTTP fetch for rank scanning & public chapter retrieval:
    - Enforces basic SSRF protection (blocks localhost/private IPs)
    - Reuses loop-scoped keep-alive httpx.AsyncClient to avoid TLS/socket churn
    - Uses realistic browser headers & same-origin Referer to avoid WAF 202/403 blocks
    """
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https"):
        raise ValueError("仅支持 http/https 协议")
    host = parsed.hostname or ""

    _ensure_safe_public_host(host)
    _check_rate_limit(host, 240)

    is_json_req = bool(
        extra_headers
        and any(
            k.lower() == "accept" and "application/json" in str(v).lower()
            for k, v in extra_headers.items()
        )
    )
    if is_json_req:
        headers: Dict[str, str] = {
            "User-Agent": BROWSER_HEADERS["User-Agent"],
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
        }
    else:
        headers = dict(BROWSER_HEADERS)
        headers["Referer"] = f"{parsed.scheme}://{host}/"
    if extra_headers:
        headers.update(extra_headers)

    t0 = time.perf_counter()
    try:
        client = _get_outbound_client()
        resp = await client.request(method.upper(), url, headers=headers)
    except httpx.TimeoutException as exc:
        raise ValueError(f"目标站点请求超时（18s）：{host}") from exc
    except httpx.HTTPError as exc:
        raise ValueError(f"网络请求失败：{exc}") from exc

    # Re-validate final redirect target against SSRF
    final_parsed = urlparse(str(resp.url))
    final_host = final_parsed.hostname or ""
    if final_host and final_host.lower() != host.lower():
        _ensure_safe_public_host(final_host)

    elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
    body_text = resp.text or ""
    ctype = str(resp.headers.get("content-type") or "").lower()
    cap = max(int(max_body_chars or 250000), 2500000 if ("json" in ctype or is_json_req) else 250000)
    return {
        "status_code": resp.status_code,
        "final_url": str(resp.url),
        "elapsed_ms": elapsed_ms,
        "sent_headers": headers,
        "response_headers": dict(resp.headers),
        "content_length": len(body_text),
        "body": body_text[:cap],
    }


async def sanitized_fetch_head(
    url: str,
    *,
    extra_headers: Optional[Dict[str, str]] = None,
    max_bytes: int = 98304,
    stop_markers: Tuple[str, ...] = ("page-directory-content",),
) -> Dict[str, Any]:
    """Streaming head-only GET fetch that aborts early once a stop marker or byte cap is reached.

    Ideal for Fanqie `/page/{book_id}` SEO header hydration: reads ~30-60 KB (`<title>`, `<meta>`,
    `.author-name-text`, cover, tags) and cuts off before downloading ~250 KB of TOC HTML.
    """
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https"):
        raise ValueError("仅支持 http/https 协议")
    host = parsed.hostname or ""

    _ensure_safe_public_host(host)
    _check_rate_limit(host, 240)

    headers = dict(BROWSER_HEADERS)
    headers["Referer"] = f"{parsed.scheme}://{host}/"
    if extra_headers:
        headers.update(extra_headers)

    t0 = time.perf_counter()
    limit_bytes = max(8192, min(512000, int(max_bytes or 98304)))
    chunks: list[bytes] = []
    total_bytes = 0
    stopped_early = False
    status_code = 0
    final_url = url
    resp_headers: Dict[str, str] = {}
    marker_bytes = tuple(m.encode("utf-8") for m in (stop_markers or ()) if m)

    try:
        client = _get_outbound_client()
        async with client.stream("GET", url, headers=headers) as resp:
            status_code = resp.status_code
            final_url = str(resp.url)
            resp_headers = dict(resp.headers)
            final_host = (urlparse(final_url).hostname or "").lower()
            if final_host and final_host != host.lower():
                _ensure_safe_public_host(final_host)
            if status_code == 200:
                tail_overlap = b""
                async for chunk in resp.aiter_bytes(chunk_size=16384):
                    if not chunk:
                        continue
                    chunks.append(chunk)
                    total_bytes += len(chunk)
                    if marker_bytes:
                        probe = tail_overlap + chunk
                        if any(mb in probe for mb in marker_bytes):
                            stopped_early = True
                            break
                        tail_overlap = chunk[-64:]
                    if total_bytes >= limit_bytes:
                        stopped_early = True
                        break
    except httpx.TimeoutException as exc:
        raise ValueError(f"目标站点请求超时：{host}") from exc
    except httpx.HTTPError as exc:
        raise ValueError(f"网络请求失败：{exc}") from exc

    elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
    raw_bytes = b"".join(chunks)[:limit_bytes]
    body_text = raw_bytes.decode("utf-8", errors="replace")
    if stopped_early and stop_markers:
        for mk in stop_markers:
            pos = body_text.find(mk)
            if pos > 1200:
                body_text = body_text[:pos]
                break
    return {
        "status_code": status_code,
        "final_url": final_url,
        "elapsed_ms": elapsed_ms,
        "sent_headers": headers,
        "response_headers": resp_headers,
        "content_length": len(body_text),
        "stopped_early": stopped_early,
        "body": body_text,
    }
