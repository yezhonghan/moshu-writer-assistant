"""Rank crawler, HTML parser, and platform category sync service (Qidian & Fanqie).

Extracted from trend_deconstruct_service.py to keep crawling/parsing cleanly
separated from LLM deconstruction and trend analysis.
"""

import asyncio
from datetime import datetime
import json
import logging
from pathlib import Path
import re
import struct
import sys
import time
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import parse_qsl, quote, unquote, urlencode, urljoin, urlparse, urlunparse
import zlib

from bs4 import BeautifulSoup
import httpx

from .. import config as _app_config
from ..config import DATA_DIR
from ..database import db_session
from .browser_fetch_service import (
    browser_dump_dom,
    browser_eval_warm_tab,
    find_local_browser,
    get_runtime_user_agent,
)
from .fanqie_font_decoder import (
    PUA_PATTERN,
    decode_fanqie_checked as _shared_decode_fanqie_checked,
    detect_fanqie_font_id,
)
from .json_utils import parse_json_robust
from .llm_service import chat_completion
from .outbound_service import RateLimitExceededError, sanitized_fetch, sanitized_fetch_head

_ORIG_SANITIZED_FETCH = sanitized_fetch

logger = logging.getLogger(__name__)


from .rank_fanqie_parser import (
    _FANQIE_BOGUS_AUTHOR_TOKENS,
    _FANQIE_SEARCH_FILTER_GROUPS,
    _FANQIE_SEARCH_SORTS,
    _FQ_QUERY_TYPE_MAP,
    _FQ_SEO_PREFIX_RE,
    _FQ_STATUS_FILTER_MAP,
    _FQ_TIME_FILTER_MAP,
    _FQ_WORDS_FILTER_MAP,
    _apply_fanqie_search_filters_and_sort,
    _build_fanqie_search_post_ready_js,
    _build_fanqie_warm_tab_fetch_js,
    _extract_fanqie_page_seo_plain,
    _is_bogus_fanqie_author,
    _is_incomplete_fanqie_synopsis,
    _parse_fanqie_mobile_search_json,
    _parse_fanqie_search_api_json,
    _parse_fanqie_search_params,
    _strip_fanqie_seo_prefix,
    build_fanqie_search_meta,
    decode_fanqie_checked,
    parse_fanqie_rank_html,
)
from .rank_parser_common import (
    _FQ_BASE,
    _INLINE_HIGHLIGHT_TAG_RE,
    _PLACEHOLDER_COVER_HINTS,
    _PLACEHOLDER_TITLES,
    _QD_BASE,
    _build_qidian_mobile_fallback_url,
    _extract_fanqie_cover_map,
    _extract_search_keyword,
    _format_cn_count,
    _is_placeholder_cover_url,
    _is_placeholder_item,
    _is_search_url,
    _normalize_img_url,
    _normalize_title,
    _parse_cn_int_metric,
    _parse_float_metric,
    _strip_inline_highlight_tags,
    _update_url_query,
    detect_platform,
)
from .rank_qidian_parser import (
    _MAC_STANDARD_GLYPH_NAMES,
    _QIDIAN_FILTER_GROUP_ORDER,
    _QIDIAN_FILTER_OPTIONS_FALLBACK,
    _QIDIAN_SORT_LABELS,
    _QD_ANTI_SPIDER_GLYPH_RE,
    _QD_FONT_CACHE,
    _QD_FONT_CACHE_MAX,
    _QD_GLYPH_NAME_TO_CHAR,
    _apply_qidian_font_map_to_html,
    _build_qidian_search_post_ready_steps,
    _decode_qidian_anti_spider_html,
    _extract_qidian_interactive_params,
    _find_qidian_next_page_url,
    _parse_woff_or_ttf_digit_map,
    _resolve_qidian_filter_href,
    parse_qidian_rank_html,
    parse_qidian_search_meta,
)

PRESET_BOARDS: List[Dict[str, str]] = [
    {
        "id": "qidian_yuepiao",
        "platform": "qidian",
        "name": "起点·月票榜",
        "url": f"{_QD_BASE}/rank/yuepiao/",
        "desc": "起点头部畅销风向标，反映当前核心付费读者审美",
    },
    {
        "id": "qidian_hotsales",
        "platform": "qidian",
        "name": "起点·畅销榜",
        "url": f"{_QD_BASE}/rank/hotsales/",
        "desc": "24小时热销与高均订变现标杆",
    },
    {
        "id": "qidian_readindex",
        "platform": "qidian",
        "name": "起点·阅读指数榜",
        "url": f"{_QD_BASE}/rank/readindex/",
        "desc": "追读热度与近期爆款上升趋势",
    },
    {
        "id": "qidian_sign_new",
        "platform": "qidian",
        "name": "起点·签约作家新书榜",
        "url": f"{_QD_BASE}/rank/signnewbook/",
        "desc": "新书期吸量与黄金三章最新标杆",
    },
    {
        "id": "qidian_pub_new",
        "platform": "qidian",
        "name": "起点·公众作者新书榜",
        "url": f"{_QD_BASE}/rank/pubnewbook/",
        "desc": "早期脑洞切口与题材试水池",
    },
    {
        "id": "qidian_recom",
        "platform": "qidian",
        "name": "起点·推荐票榜",
        "url": f"{_QD_BASE}/rank/recom/",
        "desc": "读者互动推荐热度榜",
    },
    {
        "id": "qidian_collect",
        "platform": "qidian",
        "name": "起点·收藏榜",
        "url": f"{_QD_BASE}/rank/collect/",
        "desc": "全站书架收藏人气榜",
    },
    {
        "id": "fanqie_1_2_1141",
        "platform": "fanqie",
        "name": "男频阅读榜·西方奇幻",
        "url": f"{_FQ_BASE}/rank/1_2_1141",
        "desc": "番茄男频阅读榜 · 西方奇幻",
    },
    {
        "id": "fanqie_1_2_1140",
        "platform": "fanqie",
        "name": "男频阅读榜·东方仙侠",
        "url": f"{_FQ_BASE}/rank/1_2_1140",
        "desc": "番茄男频阅读榜 · 东方仙侠",
    },
    {
        "id": "fanqie_1_2_261",
        "platform": "fanqie",
        "name": "男频阅读榜·都市日常",
        "url": f"{_FQ_BASE}/rank/1_2_261",
        "desc": "番茄男频阅读榜 · 都市日常",
    },
    {
        "id": "fanqie_1_2_257",
        "platform": "fanqie",
        "name": "男频阅读榜·玄幻脑洞",
        "url": f"{_FQ_BASE}/rank/1_2_257",
        "desc": "番茄男频阅读榜 · 玄幻脑洞",
    },
    {
        "id": "fanqie_1_2_262",
        "platform": "fanqie",
        "name": "男频阅读榜·都市脑洞",
        "url": f"{_FQ_BASE}/rank/1_2_262",
        "desc": "番茄男频阅读榜 · 都市脑洞",
    },
    {
        "id": "fanqie_0_2_267",
        "platform": "fanqie",
        "name": "女频阅读榜·现言脑洞",
        "url": f"{_FQ_BASE}/rank/0_2_267",
        "desc": "番茄女频阅读榜 · 现言脑洞",
    },
]

def _match_local_rag_book_id(title: str) -> int:
    norm = _normalize_title(title)
    if not norm:
        return 0
    with db_session() as conn:
        rows = conn.execute("SELECT id, title FROM rag_books ORDER BY id DESC").fetchall()
    for r in rows:
        rn = _normalize_title(r["title"])
        if rn and (rn == norm or norm in rn or rn in norm):
            return int(r["id"])
    return 0


_FQ_WARM_TAB_SLOT = "fanqie_search"
_FQ_WARM_TAB_READY_JS = (
    "document.readyState === 'complete' && "
    "(document.cookie.includes('ttwid') || document.querySelectorAll('input, a, button').length >= 4)"
)

_SEARCH_HOT_CACHE: Dict[str, Tuple[float, Dict[str, Any], List[Dict[str, Any]]]] = {}
_SEARCH_HOT_CACHE_TTL_SEC = 30.0
_MAX_SEARCH_HOT_CACHE = 64


def _get_search_hot_cache(cache_key: str, top_n: int) -> Optional[Tuple[Dict[str, Any], List[Dict[str, Any]]]]:
    if _is_test_runtime():
        return None
    ent = _SEARCH_HOT_CACHE.get(cache_key)
    if not ent:
        return None
    ts, cached_resp, cached_items = ent
    if (time.time() - ts) > _SEARCH_HOT_CACHE_TTL_SEC:
        _SEARCH_HOT_CACHE.pop(cache_key, None)
        return None
    if len(cached_items) >= top_n or cached_resp.get("is_search_empty"):
        resp_copy = {**cached_resp, "elapsed_ms": 1.0, "via_hot_cache": True}
        items_copy = [dict(x) for x in cached_items[:top_n]]
        for idx, it in enumerate(items_copy, start=1):
            it["rank_num"] = idx
        return resp_copy, items_copy
    return None


def _set_search_hot_cache(cache_key: str, resp: Dict[str, Any], items: List[Dict[str, Any]]) -> None:
    if _is_test_runtime():
        return
    if not items and not resp.get("is_search_empty"):
        return
    if len(_SEARCH_HOT_CACHE) >= _MAX_SEARCH_HOT_CACHE and cache_key not in _SEARCH_HOT_CACHE:
        oldest_k = min(_SEARCH_HOT_CACHE.keys(), key=lambda k: _SEARCH_HOT_CACHE[k][0])
        _SEARCH_HOT_CACHE.pop(oldest_k, None)
    # Keep a lightweight copy without huge raw HTML body
    light_resp = {k: v for k, v in resp.items() if k != "body"}
    light_resp["body"] = ""
    _SEARCH_HOT_CACHE[cache_key] = (time.time(), light_resp, [dict(x) for x in items])


_DOMAIN_COOKIE_CACHE: Dict[str, Tuple[float, str]] = {}
_COOKIE_TTL_SEC = 1500.0  # 25 minutes
_MAX_COOKIE_HOSTS = 64
_HOST_UNLOCK_LOCKS: Dict[Tuple[int, str], asyncio.Lock] = {}

_MOBILE_IOS_UA = (
    "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) "
    "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
)


def _get_host_unlock_lock(url: str) -> asyncio.Lock:
    host = (urlparse(url).hostname or "default").lower()
    loop_id = id(asyncio.get_running_loop())
    key = (loop_id, host)
    lock = _HOST_UNLOCK_LOCKS.get(key)
    if lock is None:
        if len(_HOST_UNLOCK_LOCKS) > 32:
            _HOST_UNLOCK_LOCKS.clear()
        lock = asyncio.Lock()
        _HOST_UNLOCK_LOCKS[key] = lock
    return lock

_QIDIAN_READY_JS = (
    "document.querySelectorAll('.book-img-text li, .rank-view-list li, .book-li').length >= 5 "
    "|| document.querySelectorAll('a[href*=\"/book/\"]').length >= 12"
)
_QIDIAN_SEARCH_READY_JS = (
    "document.querySelectorAll('li.res-book-item, .book-img-text li, .book-li').length >= 1 "
    "|| document.querySelectorAll('a[href*=\"/book/\"]').length >= 6 "
    "|| Boolean(document.querySelector('.no-result-wrap, .search-no-result'))"
)
_FANQIE_READY_JS = (
    "document.querySelectorAll('.muye-rank-book-list .rank-book-item, .rank-book-item').length >= 5 "
    "|| document.querySelectorAll('a[href*=\"/page/\"]').length >= 10"
)
_FANQIE_SEARCH_INIT_JS = """(() => {
  window.__moshu_fq_search_resps = [];
  window.__moshu_fq_search_empty_confirmed = false;
  const pushResp = (url, text) => {
    try {
      const u = String(url || '');
      if (!u.includes('search') && !u.includes('book_list')) return;
      if (!text || text[0] !== '{') return;
      if (text.includes('book_id') || text.includes('bookId')) {
        window.__moshu_fq_search_resps.push({ url: u, text, ts: Date.now() });
        if (window.__moshu_fq_search_resps.length > 8) window.__moshu_fq_search_resps.shift();
        return;
      }
      if (text.includes('search_book_data_list')) {
        try {
          const obj = JSON.parse(text);
          const d = obj && obj.data;
          const lst = d && (d.search_book_data_list || d.book_list || d.list);
          if (Array.isArray(lst) && lst.length > 0) {
            window.__moshu_fq_search_resps.push({ url: u, text, ts: Date.now() });
            if (window.__moshu_fq_search_resps.length > 8) window.__moshu_fq_search_resps.shift();
          } else if (obj && obj.code === 0 && d && Number(d.total_count) === 0 && Array.isArray(lst)) {
            window.__moshu_fq_search_empty_confirmed = true;
          }
        } catch (_) {}
      }
    } catch (_) {}
  };
  const origFetch = window.fetch;
  if (typeof origFetch === 'function') {
    window.fetch = function(...args) {
      const reqUrl = typeof args[0] === 'string' ? args[0] : (args[0] && args[0].url) || '';
      return origFetch.apply(this, args).then((res) => {
        try {
          res.clone().text().then((txt) => pushResp(res.url || reqUrl, txt)).catch(() => {});
        } catch (_) {}
        return res;
      });
    };
  }
  const origOpen = XMLHttpRequest.prototype.open;
  const origSend = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function(method, url, ...rest) {
    this.__moshu_url = String(url || '');
    return origOpen.call(this, method, url, ...rest);
  };
  XMLHttpRequest.prototype.send = function(...args) {
    this.addEventListener('load', function() {
      try {
        if (typeof this.responseText === 'string') pushResp(this.responseURL || this.__moshu_url, this.responseText);
      } catch (_) {}
    });
    return origSend.apply(this, args);
  };
})();"""

_FANQIE_SEARCH_READY_JS = (
    "(() => {"
    "  if (!window.__moshu_fq_t0) window.__moshu_fq_t0 = Date.now();"
    "  if (Array.isArray(window.__moshu_fq_search_resps) && window.__moshu_fq_search_resps.length >= 1) return true;"
    "  if (window.__moshu_fq_search_empty_confirmed) return true;"
    "  const ids = new Set();"
    "  for (const a of document.querySelectorAll('a[href*=\"/page/\"]')) {"
    "    const m = (a.getAttribute('href') || '').match(/\\/page\\/(\\d+)/);"
    "    if (m) ids.add(m[1]);"
    "  }"
    "  if (ids.size >= 1) return true;"
    "  if (document.querySelectorAll('.search-book-item, .muye-search-book-item, [class*=\"search-book-item\"]').length >= 1) return true;"
    "  const txt = (document.body && document.body.innerText) || '';"
    "  if (/共\\s*[1-9]\\d*\\s*项相关的结果/.test(txt)) return true;"
    "  const elapsed = Date.now() - window.__moshu_fq_t0;"
    "  if (elapsed < 2600) return false;"
    "  return /共\\s*0\\s*项|没有找到相关|暂无搜索结果|无搜索结果/.test(txt);"
    "})()"
)


_INITIAL_COOKIE_CACHE_FILE = DATA_DIR / "domain_cookie_cache.json"
_COOKIE_CACHE_FILE = _INITIAL_COOKIE_CACHE_FILE
_COOKIE_CACHE_LOADED = False


def _effective_cookie_cache_file() -> Path:
    if _COOKIE_CACHE_FILE != _INITIAL_COOKIE_CACHE_FILE:
        return Path(_COOKIE_CACHE_FILE)
    return Path(_app_config.DATA_DIR) / "domain_cookie_cache.json"


def _is_test_runtime() -> bool:
    return "unittest" in sys.modules or "pytest" in sys.modules


def _load_persisted_cookie_cache() -> None:
    global _COOKIE_CACHE_LOADED
    if _COOKIE_CACHE_LOADED:
        return
    _COOKIE_CACHE_LOADED = True
    if _is_test_runtime():
        return
    try:
        cache_file = _effective_cookie_cache_file()
        if not cache_file.exists():
            return
        raw = json.loads(cache_file.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            return
        now = time.time()
        for host, entry in raw.items():
            if not isinstance(entry, dict):
                continue
            ts = float(entry.get("ts") or 0)
            ck = str(entry.get("cookie") or "").strip()
            if host and ck and (now - ts) < _COOKIE_TTL_SEC:
                _DOMAIN_COOKIE_CACHE[str(host).lower()] = (ts, ck)
    except Exception:
        pass


def _save_persisted_cookie_cache() -> None:
    if _is_test_runtime():
        return
    try:
        now = time.time()
        payload = {
            h: {"ts": ts, "cookie": ck}
            for h, (ts, ck) in _DOMAIN_COOKIE_CACHE.items()
            if ck and (now - ts) < _COOKIE_TTL_SEC
        }
        cache_file = _effective_cookie_cache_file()
        cache_file.parent.mkdir(parents=True, exist_ok=True)
        tmp = cache_file.with_suffix(".tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        tmp.replace(cache_file)
    except Exception:
        pass


def _get_cached_cookie(url: str) -> str:
    _load_persisted_cookie_cache()
    host = (urlparse(url).hostname or "").lower()
    if not host:
        return ""
    entry = _DOMAIN_COOKIE_CACHE.get(host)
    if not entry:
        return ""
    ts, cookie = entry
    if time.time() - ts > _COOKIE_TTL_SEC:
        _DOMAIN_COOKIE_CACHE.pop(host, None)
        _save_persisted_cookie_cache()
        return ""
    return cookie


def _set_cached_cookie(url: str, cookie_header: str) -> None:
    _load_persisted_cookie_cache()
    host = (urlparse(url).hostname or "").lower()
    if host and cookie_header.strip():
        if len(_DOMAIN_COOKIE_CACHE) >= _MAX_COOKIE_HOSTS and host not in _DOMAIN_COOKIE_CACHE:
            oldest = min(_DOMAIN_COOKIE_CACHE.keys(), key=lambda k: _DOMAIN_COOKIE_CACHE[k][0])
            _DOMAIN_COOKIE_CACHE.pop(oldest, None)
        _DOMAIN_COOKIE_CACHE[host] = (time.time(), cookie_header.strip())
        _save_persisted_cookie_cache()


def _clear_cached_cookie(url: str) -> None:
    host = (urlparse(url).hostname or "").lower()
    if host:
        _DOMAIN_COOKIE_CACHE.pop(host, None)
        _save_persisted_cookie_cache()


async def prewarm_qidian_session_cookie() -> bool:
    """Silently solve Qidian WAF once on startup so the first user rank click runs via fast httpx (~250ms)."""
    if _is_test_runtime():
        return False
    probe_url = f"{_QD_BASE}/rank/yuepiao/"
    if _get_cached_cookie(probe_url):
        return True
    if not find_local_browser():
        return False
    host_lock = _get_host_unlock_lock(probe_url)
    async with host_lock:
        if _get_cached_cookie(probe_url):
            return True
        try:
            b_resp = await browser_dump_dom(
                probe_url,
                timeout_sec=10.0,
                virtual_time_budget_ms=5500,
                ready_js=_QIDIAN_READY_JS,
                block_media=True,
            )
            ck_hdr = str(b_resp.get("cookie_header") or "").strip()
            if ck_hdr:
                _set_cached_cookie(probe_url, ck_hdr)
                logger.info("Prewarmed Qidian WAF session cookie on startup (%.1f ms)", float(b_resp.get("elapsed_ms") or 0))
                return True
        except Exception as exc:
            logger.info("Startup Qidian WAF prewarm skipped: %s", exc)
    return False


async def prewarm_fanqie_session_cookie() -> bool:
    """Silently bootstrap the warm Fanqie search signing tab & ttwid/msToken cookies on startup so the very first search runs in <1s."""
    if _is_test_runtime():
        return False
    probe_url = f"{_FQ_BASE}/search/"
    if not find_local_browser():
        return False
    host_lock = _get_host_unlock_lock(probe_url)
    async with host_lock:
        try:
            b_resp = await browser_eval_warm_tab(
                _FQ_WARM_TAB_SLOT,
                probe_url,
                "",
                ready_js=_FQ_WARM_TAB_READY_JS,
                timeout_sec=9.0,
                block_media=True,
                harvest_cookies=True,
            )
            ck_hdr = str(b_resp.get("cookie_header") or "").strip()
            if ck_hdr:
                _set_cached_cookie(probe_url, ck_hdr)
            logger.info("Prewarmed Fanqie warm search tab on startup (%.1f ms)", float(b_resp.get("elapsed_ms") or 0))
            return True
        except Exception as exc:
            logger.info("Startup Fanqie warm-tab prewarm skipped: %s", exc)
    return False


_FQ_MULTI_DETAIL_HOSTS = (
    "https://" + "api5-normal-sinfonlinea." + "fqnovel.com",
    "https://" + "api5-normal-sinfonlinec." + "fqnovel.com",
    "https://" + "api5-normal-sinfonlineb." + "fqnovel.com",
)
_FQ_MULTI_DETAIL_PATH = "/reading/bookapi/" + "multi-detail/v/"
_FQ_MULTI_DETAIL_URL = _FQ_MULTI_DETAIL_HOSTS[0] + _FQ_MULTI_DETAIL_PATH
_FQ_MULTI_DETAIL_FAIL_UNTIL: float = 0.0
_FQ_WEB_SEARCH_API_FAIL_UNTIL: float = 0.0


_FQ_PLAIN_CACHE_TTL_DAYS = 7


def _load_fanqie_plain_cache_db(book_ids: List[str]) -> Dict[str, Dict[str, Any]]:
    """Load non-expired plain-text book metadata from SQLite `fanqie_book_plain_cache` (7-day TTL)."""
    if not book_ids:
        return {}
    out: Dict[str, Dict[str, Any]] = {}
    try:
        ph = ",".join("?" for _ in book_ids)
        with db_session() as conn:
            rows = conn.execute(
                f"SELECT book_id, title, author, category, synopsis, cover_url, detail_json, updated_at FROM fanqie_book_plain_cache WHERE book_id IN ({ph})",
                book_ids,
            ).fetchall()
        now = datetime.now()
        for r in rows:
            try:
                upd = datetime.fromisoformat(str(r["updated_at"] or ""))
                if (now - upd).days >= _FQ_PLAIN_CACHE_TTL_DAYS:
                    continue
            except Exception:
                continue
            if not r["title"] or PUA_PATTERN.search(str(r["title"])):
                continue
            cached_title = str(r["title"]).strip()
            cached_author = str(r["author"] or "").strip()
            cached_cover = str(r["cover_url"] or "").strip()
            # Self-heal dirty cached rows where author echoed book title or cover stored an SSR placeholder
            if cached_author and _is_bogus_fanqie_author(cached_author, cached_title):
                continue
            if cached_cover and _is_placeholder_cover_url(cached_cover):
                continue
            det_obj: Dict[str, Any] = {}
            try:
                det_obj = json.loads(r["detail_json"] or "{}")
                if not isinstance(det_obj, dict):
                    det_obj = {}
            except Exception:
                det_obj = {}
            out[str(r["book_id"])] = {
                **det_obj,
                "title": cached_title,
                "author": cached_author,
                "category": str(r["category"] or ""),
                "synopsis": _strip_fanqie_seo_prefix(str(r["synopsis"] or "")),
                "cover_url": cached_cover,
            }
    except Exception:
        pass
    return out


def _save_fanqie_plain_cache_db(records: Dict[str, Dict[str, Any]]) -> None:
    """Persist resolved plain-text Fanqie metadata to SQLite so subsequent restarts resolve in 0ms."""
    if not records:
        return
    now_str = datetime.now().isoformat(timespec="seconds")
    try:
        with db_session() as conn:
            for bid, meta in records.items():
                title = str(meta.get("title") or "").strip()
                if not bid or not title or PUA_PATTERN.search(title):
                    continue
                raw_author = str(meta.get("author") or "").strip()
                clean_author = "" if _is_bogus_fanqie_author(raw_author, title) else raw_author[:40]
                clean_cover = _normalize_img_url(str(meta.get("cover_url") or ""))
                det_clean = {
                    k: v
                    for k, v in meta.items()
                    if k
                    in (
                        "tags",
                        "word_count",
                        "word_num",
                        "status",
                        "score",
                        "score_num",
                        "latest_chapter",
                        "read_count",
                        "read_num",
                        "bookshelf_num",
                        "serial_count",
                        "avg_chapter_words",
                        "update_ts",
                        "create_ts",
                        "role",
                    )
                }
                conn.execute(
                    """
                    INSERT INTO fanqie_book_plain_cache (book_id, title, author, category, synopsis, cover_url, detail_json, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(book_id) DO UPDATE SET
                        title = excluded.title,
                        author = CASE
                            WHEN excluded.author != '' THEN excluded.author
                            WHEN fanqie_book_plain_cache.author = excluded.title THEN ''
                            ELSE fanqie_book_plain_cache.author
                        END,
                        category = COALESCE(NULLIF(excluded.category, ''), fanqie_book_plain_cache.category),
                        synopsis = COALESCE(NULLIF(excluded.synopsis, ''), fanqie_book_plain_cache.synopsis),
                        cover_url = COALESCE(NULLIF(excluded.cover_url, ''), fanqie_book_plain_cache.cover_url),
                        detail_json = excluded.detail_json,
                        updated_at = excluded.updated_at
                    """,
                    (
                        str(bid),
                        title[:60],
                        clean_author,
                        str(meta.get("category") or "")[:30],
                        str(meta.get("synopsis") or "")[:1500],
                        clean_cover,
                        json.dumps(det_clean, ensure_ascii=False)[:1500],
                        now_str,
                    ),
                )
    except Exception:
        pass


async def _enrich_fanqie_books_via_page_html(
    items: List[Dict[str, Any]],
    pending_ids: set,
) -> Tuple[List[Dict[str, Any]], int]:
    """Parallel `/page/{book_id}` plain-text hydration fallback (reuses memory + 7-day SQLite cache + keep-alive pool)."""
    if not pending_ids:
        return items, 0

    now = time.time()
    resolved_meta: Dict[str, Dict[str, Any]] = {}
    need_db_ids: List[str] = []
    for bid in list(pending_ids)[:24]:
        page_url = f"{_FQ_BASE}/page/{bid}"
        cached = _BOOK_DETAIL_CACHE.get(page_url.rstrip("/"))
        if cached and (now - cached[0] < _BOOK_DETAIL_TTL_SEC) and cached[1].get("title"):
            c_meta = cached[1]
            c_au = str(c_meta.get("author") or "").strip()
            c_cov = str(c_meta.get("cover_url") or "").strip()
            if (not c_au or not _is_bogus_fanqie_author(c_au, str(c_meta.get("title") or ""))) and (
                not c_cov or not _is_placeholder_cover_url(c_cov)
            ):
                resolved_meta[bid] = dict(c_meta)
                continue
        need_db_ids.append(bid)

    # Check 7-day persistent SQLite plain-text cache before hitting network
    if need_db_ids:
        db_hits = _load_fanqie_plain_cache_db(need_db_ids)
        for bid, meta in db_hits.items():
            resolved_meta[bid] = meta
            page_url = f"{_FQ_BASE}/page/{bid}"
            _BOOK_DETAIL_CACHE[page_url] = (now, dict(meta))
    to_fetch = [bid for bid in need_db_ids if bid not in resolved_meta]
    newly_fetched: Dict[str, Dict[str, Any]] = {}

    if to_fetch:
        sem = asyncio.Semaphore(20)
        cached_ck = _get_cached_cookie(f"{_FQ_BASE}/")
        hdrs: Dict[str, str] = {"User-Agent": get_runtime_user_agent()}
        if cached_ck:
            hdrs["Cookie"] = cached_ck

        async def _fetch_one(bid: str) -> None:
            page_url = f"{_FQ_BASE}/page/{bid}"
            async with sem:
                try:
                    if sanitized_fetch is _ORIG_SANITIZED_FETCH:
                        r = await asyncio.wait_for(
                            sanitized_fetch_head(
                                page_url,
                                extra_headers=hdrs,
                                max_bytes=98304,
                                stop_markers=("page-directory-content",),
                            ),
                            timeout=1.6,
                        )
                    else:
                        r = await asyncio.wait_for(
                            sanitized_fetch(page_url, method="GET", extra_headers=hdrs, max_body_chars=350000),
                            timeout=1.8,
                        )
                    if r.get("status_code") != 200 or not r.get("body"):
                        return
                    html = r.get("body") or ""
                    # Fast regex + __INITIAL_STATE__ extraction first (avoids blocking event loop with 20x BeautifulSoup)
                    seo = _extract_fanqie_page_seo_plain(html, book_id=bid)
                    title_clean = str(seo.get("title") or "").strip()
                    author_clean = str(seo.get("author") or "").strip()
                    syn_clean = str(seo.get("synopsis") or "").strip()
                    cover_clean = _normalize_img_url(str(seo.get("cover_url") or ""))
                    det: Dict[str, Any] = {}
                    # Only invoke BeautifulSoup fallback on trimmed header slice (strip 250KB TOC) off the event loop
                    if not title_clean or not author_clean or not syn_clean:
                        dir_pos = html.find("page-directory-content")
                        trimmed_html = html[:dir_pos] if dir_pos > 1200 else html[:65000]
                        det = await asyncio.to_thread(parse_book_detail_html, trimmed_html, "fanqie")
                        if not title_clean:
                            m_h1 = re.search(
                                r"""<h1[^>]*class=["'][^"']*info-name[^"']*["'][^>]*>([\s\S]*?)</h1>""",
                                html,
                                re.IGNORECASE,
                            )
                            if m_h1:
                                h1_txt = re.sub(r"<[^>]+>", "", m_h1.group(1)).strip()
                                if h1_txt:
                                    title_clean = decode_fanqie_checked(
                                        h1_txt, html=html, context="detail", warn_threshold=1.0
                                    ).strip()
                        det_au = str(det.get("author") or "").strip()
                        if det_au and not _is_bogus_fanqie_author(det_au, title_clean):
                            author_clean = det_au
                        elif author_clean and _is_bogus_fanqie_author(author_clean, title_clean):
                            author_clean = ""
                        det_syn = str(det.get("synopsis") or "").strip()
                        if det_syn and not PUA_PATTERN.search(det_syn) and len(det_syn) > len(syn_clean):
                            syn_clean = det_syn
                        if not cover_clean:
                            cover_clean = _normalize_img_url(str(det.get("cover_url") or ""))

                    merged = {
                        **det,
                        "tags": seo.get("tags") or det.get("tags") or [],
                        "word_count": seo.get("word_count") or det.get("word_count") or "",
                        "word_num": seo.get("word_num") or det.get("word_num") or 0,
                        "read_num": seo.get("read_num") or det.get("read_num") or 0,
                        "bookshelf_num": seo.get("bookshelf_num") or det.get("bookshelf_num") or 0,
                        "score_num": seo.get("score_num") or det.get("score_num") or 0.0,
                        "serial_count": seo.get("serial_count") or det.get("serial_count") or 0,
                        "avg_chapter_words": seo.get("avg_chapter_words") or det.get("avg_chapter_words") or 0,
                        "update_ts": seo.get("update_ts") or det.get("update_ts") or 0,
                        "create_ts": seo.get("create_ts") or det.get("create_ts") or 0,
                        "role": seo.get("role") or det.get("role") or "",
                        "status": seo.get("status") or det.get("status") or "",
                        "title": title_clean[:60],
                        "author": author_clean[:40],
                        "synopsis": _strip_fanqie_seo_prefix(syn_clean)[:1500],
                        "synopsis_from_meta": bool(seo.get("synopsis_from_meta") and not det.get("synopsis")),
                        "cover_url": cover_clean,
                    }
                    if merged.get("title") or merged.get("synopsis"):
                        resolved_meta[bid] = merged
                        newly_fetched[bid] = merged
                        # Only populate the 30-min detail cache if synopsis is genuinely complete (never poison cache with truncated <meta> head)
                        if merged.get("synopsis") and not _is_incomplete_fanqie_synopsis(merged["synopsis"]) and not merged.get("synopsis_from_meta"):
                            if len(_BOOK_DETAIL_CACHE) >= _MAX_BOOK_DETAIL_CACHE and page_url not in _BOOK_DETAIL_CACHE:
                                oldest = min(_BOOK_DETAIL_CACHE.keys(), key=lambda k: _BOOK_DETAIL_CACHE[k][0])
                                _BOOK_DETAIL_CACHE.pop(oldest, None)
                            _BOOK_DETAIL_CACHE[page_url] = (time.time(), dict(merged))
                except Exception:
                    return

        await asyncio.gather(*(_fetch_one(bid) for bid in to_fetch), return_exceptions=True)
        if newly_fetched:
            _save_fanqie_plain_cache_db(newly_fetched)

    if not resolved_meta:
        return items, 0

    hydrated_cnt = 0
    out: List[Dict[str, Any]] = []
    for idx, it in enumerate(items, start=1):
        bid = str(it.get("book_id") or "").strip()
        meta = resolved_meta.get(bid)
        if not meta:
            it["rank_num"] = idx
            out.append(it)
            continue
        hydrated_cnt += 1
        title = str(meta.get("title") or "").strip() or it.get("title", "")
        meta_au = str(meta.get("author") or "").strip()
        orig_au = str(it.get("author") or "").strip()
        if meta_au and not _is_bogus_fanqie_author(meta_au, title):
            author = meta_au
        elif orig_au and not _is_bogus_fanqie_author(orig_au, title):
            author = orig_au
        else:
            author = ""
        syn = _strip_fanqie_seo_prefix(str(meta.get("synopsis") or "").strip() or it.get("synopsis", ""))
        # Never overwrite an already-valid real cover from search XHR with an empty/placeholder URL
        existing_cov = _normalize_img_url(str(it.get("cover_url") or ""))
        meta_cov = _normalize_img_url(str(meta.get("cover_url") or ""))
        cover = existing_cov or meta_cov
        tags = meta.get("tags") or []
        cat = str(it.get("category") or "").strip()
        if not cat and tags:
            for tg in tags:
                if tg not in ("连载中", "已完结", "完结", "连载") and not str(tg).endswith("分"):
                    cat = str(tg)[:30]
                    break
        detail_payload = it.get("detail_json") or ""
        try:
            existing_det = json.loads(detail_payload) if detail_payload else {}
            if not isinstance(existing_det, dict):
                existing_det = {}
        except Exception:
            existing_det = {}
        eff_word_num = existing_det.get("word_num") or meta.get("word_num", 0)
        eff_serial_cnt = existing_det.get("serial_count") or meta.get("serial_count", 0)
        eff_avg_ch_words = (
            existing_det.get("avg_chapter_words")
            or meta.get("avg_chapter_words", 0)
            or (int(round(eff_word_num / eff_serial_cnt)) if (eff_word_num and eff_serial_cnt) else 0)
        )
        existing_det.update(
            {
                "tags": tags[:8] or existing_det.get("tags", []),
                # Dynamic metrics & status prefer current live search result, falling back to 7-day cache when absent
                "word_count": existing_det.get("word_count") or meta.get("word_count", ""),
                "word_num": eff_word_num,
                "read_count": existing_det.get("read_count") or meta.get("read_count", ""),
                "read_num": existing_det.get("read_num") or meta.get("read_num", 0),
                "bookshelf_num": existing_det.get("bookshelf_num") or meta.get("bookshelf_num", 0),
                "score": existing_det.get("score") or meta.get("score", ""),
                "score_num": existing_det.get("score_num") or meta.get("score_num", 0.0),
                "serial_count": eff_serial_cnt,
                "avg_chapter_words": eff_avg_ch_words,
                "update_ts": existing_det.get("update_ts") or meta.get("update_ts", 0),
                "create_ts": meta.get("create_ts") or existing_det.get("create_ts", 0),
                "role": meta.get("role") or existing_det.get("role", ""),
                "status": existing_det.get("status") or meta.get("status", ""),
                # Latest chapter text stays cache/page-plain preferred to avoid search-font PUA mis-decodes
                "latest_chapter": meta.get("latest_chapter") or existing_det.get("latest_chapter", ""),
                "author": author[:40],
                "cover_url": cover,
                "detail_enriched": bool(syn and not _is_incomplete_fanqie_synopsis(syn) and not meta.get("synopsis_from_meta")),
            }
        )
        out.append(
            {
                **it,
                "rank_num": idx,
                "title": title[:60],
                "author": author[:40],
                "category": cat[:30],
                "synopsis": syn[:1500],
                "cover_url": cover,
                "detail_json": json.dumps(existing_det, ensure_ascii=False),
            }
        )
    return out, hydrated_cnt


async def _enrich_fanqie_books_via_multi_detail(items: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """Resolve 100% plain-text official metadata for Fanqie search items:
    1. Check memory + 7-day SQLite plain-text cache FIRST (0ms, zero network on cache hits).
    2. For remaining uncached IDs, probe `multi-detail/v/` (with 60-min negative cache if unavailable).
    3. Guaranteed parallel `/page/{book_id}` SEO plain-text hydration for any still-missing items.
    """
    global _FQ_MULTI_DETAIL_FAIL_UNTIL
    book_ids = [str(it.get("book_id") or "").strip() for it in items if str(it.get("book_id") or "").strip()]
    if not book_ids:
        return items

    now = time.time()
    # Stage 0: Check memory + 7-day SQLite cache BEFORE hitting any remote endpoint
    pre_cached_ids: set[str] = set()
    need_db_ids: List[str] = []
    for bid in book_ids:
        page_url = f"{_FQ_BASE}/page/{bid}"
        cached = _BOOK_DETAIL_CACHE.get(page_url.rstrip("/"))
        if cached and (now - cached[0] < _BOOK_DETAIL_TTL_SEC) and cached[1].get("title"):
            c_au = str(cached[1].get("author") or "").strip()
            c_cov = str(cached[1].get("cover_url") or "").strip()
            if (not c_au or not _is_bogus_fanqie_author(c_au, str(cached[1].get("title") or ""))) and (
                not c_cov or not _is_placeholder_cover_url(c_cov)
            ):
                pre_cached_ids.add(bid)
                continue
        need_db_ids.append(bid)

    if need_db_ids:
        db_hits = _load_fanqie_plain_cache_db(need_db_ids)
        for bid, meta in db_hits.items():
            pre_cached_ids.add(bid)
            _BOOK_DETAIL_CACHE[f"{_FQ_BASE}/page/{bid}"] = (now, dict(meta))

    uncached_ids = [bid for bid in book_ids if bid not in pre_cached_ids]
    if not uncached_ids:
        # 100% local cache hit -> hydrate directly from memory/DB in <1ms with ZERO network calls
        hydrated_items, _ = await _enrich_fanqie_books_via_page_html(items, set(book_ids))
        return hydrated_items

    by_id: Dict[str, Dict[str, Any]] = {}
    skip_multi_detail = (not _is_test_runtime()) and (now < _FQ_MULTI_DETAIL_FAIL_UNTIL)

    if not skip_multi_detail:
        qs = urlencode([("aid", "1967"), ("iid", "1"), ("version_code", "999"), ("book_id", ",".join(uncached_ids[:30]))])
        hosts_to_try = (_FQ_MULTI_DETAIL_HOSTS[0],) if _is_test_runtime() else _FQ_MULTI_DETAIL_HOSTS
        last_err = ""
        for host in hosts_to_try:
            detail_url = f"{host}{_FQ_MULTI_DETAIL_PATH}?{qs}"
            try:
                r = await asyncio.wait_for(
                    sanitized_fetch(
                        detail_url,
                        method="GET",
                        extra_headers={"User-Agent": "Mozilla/5.0", "Accept": "application/json, text/plain, */*"},
                        max_body_chars=2500000,
                    ),
                    timeout=1.5,
                )
                body_txt = (r.get("body") or "").strip()
                if r.get("status_code") == 200 and body_txt.startswith("{"):
                    payload = json.loads(body_txt)
                    raw_data = payload.get("data")
                    rows_iter: List[Dict[str, Any]] = []
                    if isinstance(raw_data, list):
                        rows_iter = [x for x in raw_data if isinstance(x, dict)]
                    elif isinstance(raw_data, dict):
                        for k_id, v_obj in raw_data.items():
                            if isinstance(v_obj, dict):
                                rows_iter.append({"book_id": str(v_obj.get("book_id") or k_id), **v_obj})
                    for row in rows_iter:
                        bid = str(row.get("book_id") or "").strip()
                        bname = str(row.get("book_name") or "").strip()
                        if bid and bname and not PUA_PATTERN.search(bname):
                            by_id[bid] = row
                    if by_id:
                        _FQ_MULTI_DETAIL_FAIL_UNTIL = 0.0
                        break
                    last_err = f"HTTP 200 无有效明文书目 (code={payload.get('code')}, keys={list(payload.keys())[:5]})"
                else:
                    last_err = f"HTTP {r.get('status_code', 0)} (len={len(body_txt)})"
            except Exception as exc:
                last_err = str(exc)

        if not by_id and not _is_test_runtime():
            _FQ_MULTI_DETAIL_FAIL_UNTIL = time.time() + 3600.0
            logger.info("Fanqie multi-detail/v/ unavailable (%s); caching fallback for 60m and using parallel /page/{id}", last_err)

    hydrated_ids = set()
    multi_cache_save: Dict[str, Dict[str, Any]] = {}
    enriched: List[Dict[str, Any]] = []
    for idx, it in enumerate(items, start=1):
        bid = str(it.get("book_id") or "").strip()
        meta = by_id.get(bid)
        if not meta:
            it["rank_num"] = idx
            enriched.append(it)
            continue
        hydrated_ids.add(bid)
        title = _strip_inline_highlight_tags(meta.get("book_name") or it.get("title") or "").strip()
        author = _strip_inline_highlight_tags(meta.get("author") or it.get("author") or "").strip()
        category = _strip_inline_highlight_tags(meta.get("category") or it.get("category") or "").strip()
        synopsis = _strip_inline_highlight_tags(
            meta.get("book_abstract_v2") or meta.get("abstract") or it.get("synopsis") or ""
        ).strip()
        cover = _normalize_img_url(str(meta.get("thumb_url") or meta.get("thumb_uri") or it.get("cover_url") or ""))
        cs = meta.get("creation_status")
        status_lbl = "已完结" if str(cs) in ("0", "2") else "连载中" if str(cs) == "1" else ""
        wc_raw = meta.get("word_number") or meta.get("word_count") or ""
        wc_str = _format_cn_count(wc_raw, suffix="字")
        word_num = _parse_cn_int_metric(wc_raw)
        rc_raw = meta.get("read_count") or ""
        rc_str = _format_cn_count(rc_raw)
        read_num = _parse_cn_int_metric(rc_raw)
        score_raw = str(meta.get("score") or "").strip()
        score_num = _parse_float_metric(score_raw)
        serial_count = _parse_cn_int_metric(meta.get("serial_count") or 0)
        avg_ch_words = int(round(word_num / serial_count)) if (word_num > 0 and serial_count > 0) else 0
        bookshelf_num = _parse_cn_int_metric(meta.get("add_bookshelf_count") or meta.get("shelf_count") or 0)
        role_str = _strip_inline_highlight_tags(meta.get("role") or "").strip()[:40]
        raw_ut = meta.get("last_chapter_update_time") or meta.get("update_time") or 0
        try:
            update_ts = int(float(str(raw_ut).strip()))
            if update_ts > 10**12:
                update_ts //= 1000
        except Exception:
            update_ts = 0
        raw_ct = meta.get("create_time") or 0
        try:
            create_ts = int(float(str(raw_ct).strip()))
            if create_ts > 10**12:
                create_ts //= 1000
        except Exception:
            create_ts = 0
        last_ch = _strip_inline_highlight_tags(meta.get("last_chapter_title") or "").strip()

        stats_parts: List[str] = []
        if status_lbl:
            stats_parts.append(status_lbl)
        if wc_str:
            stats_parts.append(wc_str)
        if rc_str:
            stats_parts.append(f"{rc_str}人在读")
        if score_raw and score_raw not in ("0", "0.0"):
            stats_parts.append(f"{score_raw}分")
        if last_ch:
            stats_parts.append(f"最近更新：{last_ch[:40]}")

        tags_list: List[str] = []
        if category:
            tags_list.append(category)
        if status_lbl:
            tags_list.append(status_lbl)
        if score_raw and score_raw not in ("0", "0.0"):
            tags_list.append(f"{score_raw}分")
        raw_tags = meta.get("tags")
        if isinstance(raw_tags, str) and raw_tags.strip():
            for tg in re.split(r"[,，·|/、\s]+", raw_tags.strip()):
                tg = tg.strip()
                if tg and tg not in tags_list and len(tags_list) < 8:
                    tags_list.append(tg)

        detail_payload = json.dumps(
            {
                "tags": tags_list,
                "word_count": wc_str,
                "word_num": word_num,
                "read_count": rc_str,
                "read_num": read_num,
                "bookshelf_num": bookshelf_num,
                "status": status_lbl,
                "score": score_raw,
                "score_num": score_num,
                "serial_count": serial_count,
                "avg_chapter_words": avg_ch_words,
                "update_ts": update_ts,
                "create_ts": create_ts,
                "role": role_str,
                "latest_chapter": last_ch[:100],
                "author": author[:40],
                "cover_url": cover,
                "detail_enriched": bool(synopsis),
            },
            ensure_ascii=False,
        )
        if title:
            multi_cache_save[bid] = {
                "title": title[:60],
                "author": author[:40],
                "category": category[:30],
                "synopsis": synopsis[:1500],
                "cover_url": cover,
                "tags": tags_list,
                "word_count": wc_str,
                "word_num": word_num,
                "read_count": rc_str,
                "read_num": read_num,
                "bookshelf_num": bookshelf_num,
                "serial_count": serial_count,
                "avg_chapter_words": avg_ch_words,
                "update_ts": update_ts,
                "create_ts": create_ts,
                "role": role_str,
                "status": status_lbl,
                "score": score_raw,
                "score_num": score_num,
                "latest_chapter": last_ch[:100],
            }
        enriched.append(
            {
                **it,
                "rank_num": idx,
                "title": title[:60] or it.get("title", ""),
                "author": author[:40],
                "category": category[:30],
                "synopsis": synopsis[:1500],
                "cover_url": cover or it.get("cover_url", ""),
                "stats_text": " · ".join(stats_parts)[:180] or it.get("stats_text", ""),
                "detail_json": detail_payload,
            }
        )

    if multi_cache_save:
        _save_fanqie_plain_cache_db(multi_cache_save)

    missing_ids = {bid for bid in book_ids if bid not in hydrated_ids}
    if missing_ids:
        enriched, _ = await _enrich_fanqie_books_via_page_html(enriched, missing_ids)
    return enriched


async def _fetch_fanqie_search_smart(
    url: str,
    top_n: int = 20,
    *,
    force_refresh: bool = False,
) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
    """Dedicated high-speed Fanqie keyword search fetcher (<1s target):
    0. 30-second hot query cache (bypassed when `force_refresh=True`).
    1. Primary fast path: warm persistent signed Fanqie tab (`slot=fanqie_search`) executing in-page
       concurrent `Promise.all(fetch(p0), fetch(p1))` with native `filter` & `query_type` params (~180-350 ms).
    2. Fallback path: full persistent CDP live search SPA with XHR interception + DOM click filters.
    3. Zero-garble plain-text hydration: 7-day SQLite/memory cache + streaming head-only `/page/{id}` (~200-350 ms).
    """
    params = _parse_fanqie_search_params(url)
    kw = params["keyword"]
    base_url = params["base_url"]
    has_custom_filter = (
        params["fq_sort"] != "相关"
        or params["fq_time"] != "全部"
        or params["fq_words"] != "全部"
        or params["fq_status"] != "全部"
    )
    hot_key = f"fq|{base_url}|{params['fq_sort']}|{params['fq_time']}|{params['fq_words']}|{params['fq_status']}"
    if not force_refresh:
        hot_hit = _get_search_hot_cache(hot_key, top_n)
        if hot_hit is not None:
            return hot_hit

    resp: Dict[str, Any] = {"status_code": 200, "body": "", "elapsed_ms": 0.0, "via_browser": False}
    items: List[Dict[str, Any]] = []
    total_text = ""
    t0 = time.perf_counter()
    stage1_ms = 0.0
    warm_tab_ms = 0.0
    warm_tab_reused = False
    cdp_ms = 0.0
    hydrate_ms = 0.0
    warm_empty_confirmed = False

    has_browser = bool(find_local_browser())

    # Stage 1A: Warm signed tab in-page concurrent fetch (supports ALL sorts/filters & Top 20 in 1 RTT!)
    if kw and has_browser and not _is_test_runtime():
        t_wt = time.perf_counter()
        host_lock = _get_host_unlock_lock(base_url)
        async with host_lock:
            try:
                wt_js = _build_fanqie_warm_tab_fetch_js(params, top_n=top_n)
                wt_resp = await browser_eval_warm_tab(
                    _FQ_WARM_TAB_SLOT,
                    f"{_FQ_BASE}/search/",
                    wt_js,
                    ready_js=_FQ_WARM_TAB_READY_JS,
                    timeout_sec=6.5,
                    block_media=True,
                )
                warm_tab_reused = bool(wt_resp.get("tab_reused"))
                ck_hdr = str(wt_resp.get("cookie_header") or "").strip()
                if ck_hdr:
                    _set_cached_cookie(base_url, ck_hdr)
                wt_raw = wt_resp.get("script_result")
                if isinstance(wt_raw, str) and wt_raw.strip().startswith("{"):
                    wt_obj = json.loads(wt_raw)
                    pages_raw = wt_obj.get("pages") if isinstance(wt_obj, dict) else []
                    seen_wt_ids = set()
                    for p_txt in pages_raw or []:
                        if not isinstance(p_txt, str) or not p_txt.strip().startswith("{"):
                            continue
                        try:
                            p_json = json.loads(p_txt)
                            p_data = p_json.get("data") if isinstance(p_json, dict) else None
                            if (
                                isinstance(p_json, dict)
                                and p_json.get("code") == 0
                                and isinstance(p_data, dict)
                                and int(p_data.get("total_count") or -1) == 0
                                and isinstance(p_data.get("search_book_data_list"), list)
                                and len(p_data["search_book_data_list"]) == 0
                            ):
                                warm_empty_confirmed = True
                        except Exception:
                            pass
                        p_items, t_txt = _parse_fanqie_search_api_json(p_txt, top_n=top_n, warn_threshold=1.0)
                        if not p_items:
                            p_items = [
                                {k: v for k, v in x.items() if not k.startswith("_")}
                                for x in _parse_fanqie_mobile_search_json(p_txt)
                            ]
                        if t_txt and not total_text:
                            total_text = t_txt
                        for it in p_items:
                            bid = str(it.get("book_id") or "")
                            if bid and bid not in seen_wt_ids and len(items) < top_n:
                                seen_wt_ids.add(bid)
                                it["rank_num"] = len(items) + 1
                                items.append(it)
                    if items or warm_empty_confirmed:
                        resp = wt_resp
                        if warm_empty_confirmed and not items:
                            resp["is_search_empty"] = True
                            total_text = total_text or "共 0 项相关的结果"
            except Exception as exc:
                logger.info("Fanqie warm-tab in-page fetch fallback to SPA for %s: %s", kw, exc)
        warm_tab_ms = round((time.perf_counter() - t_wt) * 1000, 1)

    # Stage 1B: Direct httpx Web JSON search API (for tests / browserless environments)
    global _FQ_WEB_SEARCH_API_FAIL_UNTIL
    cached_cookie = _get_cached_cookie(base_url)
    skip_stage1_api = (not _is_test_runtime()) and (time.time() < _FQ_WEB_SEARCH_API_FAIL_UNTIL)
    if not items and not warm_empty_confirmed and kw and not has_custom_filter and cached_cookie and not skip_stage1_api:
        t_s1 = time.perf_counter()
        extra_headers: Dict[str, str] = {
            "User-Agent": get_runtime_user_agent(),
            "Accept": "application/json, text/plain, */*",
            "Referer": base_url,
            "Cookie": cached_cookie,
        }
        seen_ids = set()
        pages_needed = 2 if top_n > 10 else 1
        for page_idx in range(pages_needed):
            api_url = (
                f"{_FQ_BASE}/api/author/search/search_book/v1"
                f"?filter=127,127,127,127&page_count=10&page_index={page_idx}&query_type=0&query_word={quote(kw)}"
            )
            try:
                api_resp = await asyncio.wait_for(
                    sanitized_fetch(api_url, method="GET", extra_headers=extra_headers, max_body_chars=1500000),
                    timeout=2.0,
                )
                resp = api_resp
                if api_resp.get("status_code") == 200:
                    page_items, t_txt = _parse_fanqie_search_api_json(
                        api_resp.get("body") or "",
                        top_n=top_n,
                        warn_threshold=1.0,
                    )
                    if page_items and t_txt and not total_text:
                        total_text = t_txt
                    for it in page_items:
                        bid = str(it.get("book_id") or "")
                        if bid and bid not in seen_ids and len(items) < top_n:
                            seen_ids.add(bid)
                            it["rank_num"] = len(items) + 1
                            items.append(it)
                    if len(page_items) < 10 or len(items) >= top_n:
                        break
                else:
                    break
            except Exception as exc:
                logger.info("Fanqie search API page %d failed for %s: %s", page_idx, kw, exc)
                break
        stage1_ms = round((time.perf_counter() - t_s1) * 1000, 1)
        if not items and not _is_test_runtime():
            _FQ_WEB_SEARCH_API_FAIL_UNTIL = time.time() + 3600.0
        elif items:
            _FQ_WEB_SEARCH_API_FAIL_UNTIL = 0.0

    # Stage 2: Persistent CDP live search SPA fallback (only when warm-tab fetch didn't succeed)
    if not items and not warm_empty_confirmed and has_browser:
        t_cdp = time.perf_counter()
        host_lock = _get_host_unlock_lock(base_url)
        async with host_lock:
            post_js = _build_fanqie_search_post_ready_js(params, top_n=top_n)
            # Always allow 1 automatic retry when a cold/recycled CDP profile renders a false "共 0 项" before ttwid settles
            for cdp_attempt in range(2):
                try:
                    b_resp = await browser_dump_dom(
                        base_url,
                        timeout_sec=(8.0 if cdp_attempt > 0 else (12.0 if has_custom_filter else 9.0)),
                        virtual_time_budget_ms=5000,
                        ready_js=_FANQIE_SEARCH_READY_JS,
                        post_ready_js=post_js,
                        init_js=_FANQIE_SEARCH_INIT_JS,
                        block_media=True,
                        skip_html=True,
                    )
                    ck_hdr = str(b_resp.get("cookie_header") or "").strip()
                    if ck_hdr:
                        _set_cached_cookie(base_url, ck_hdr)
                    resp = b_resp
                    b_body = b_resp.get("body") or ""
                    fq_font = detect_fanqie_font_id(b_body, context="rank")

                    def _fq(raw: Any) -> str:
                        # Suppress pre-hydration font warnings; plain-text hydration runs immediately below
                        return decode_fanqie_checked(
                            _strip_inline_highlight_tags(raw),
                            html=b_body,
                            font_id=fq_font,
                            context="rank",
                            warn_threshold=1.0,
                        ).strip()

                    script_raw = b_resp.get("script_result")
                    parsed_from_script: List[Dict[str, Any]] = []
                    parsed_from_xhr: List[Dict[str, Any]] = []
                    xhr_empty_confirmed = False
                    got_any_xhr = False
                    if isinstance(script_raw, str) and script_raw.strip().startswith("{"):
                        try:
                            sr = json.loads(script_raw)
                            if isinstance(sr, dict):
                                if sr.get("total_text"):
                                    total_text = _fq(sr.get("total_text"))
                                xhr_empty_confirmed = bool(sr.get("xhr_empty_confirmed"))
                                if sr.get("is_empty"):
                                    resp["is_search_empty"] = True
                                seen_xhr_ids = set()
                                captured_list = sr.get("captured_jsons") or []
                                got_any_xhr = bool(captured_list)
                                for cap_txt in captured_list:
                                    if not isinstance(cap_txt, str):
                                        continue
                                    xhr_items, t_txt = _parse_fanqie_search_api_json(
                                        cap_txt,
                                        top_n=top_n,
                                        html=b_body,
                                        font_id=fq_font,
                                        warn_threshold=1.0,
                                    )
                                    if not xhr_items:
                                        xhr_items = [
                                            {k: v for k, v in x.items() if not k.startswith("_")}
                                            for x in _parse_fanqie_mobile_search_json(cap_txt)
                                        ]
                                    if t_txt and not total_text:
                                        total_text = t_txt
                                    for xit in xhr_items:
                                        xbid = str(xit.get("book_id") or "")
                                        if xbid and xbid not in seen_xhr_ids and len(parsed_from_xhr) < top_n:
                                            seen_xhr_ids.add(xbid)
                                            xit["rank_num"] = len(parsed_from_xhr) + 1
                                            parsed_from_xhr.append(xit)
                                for raw_it in sr.get("items") or []:
                                    if not isinstance(raw_it, dict) or len(parsed_from_script) >= top_n:
                                        continue
                                    bid = str(raw_it.get("book_id") or "").strip()
                                    title = _fq(raw_it.get("title") or "")
                                    if not bid or not title:
                                        continue
                                    parsed_from_script.append(
                                        {
                                            "rank_num": len(parsed_from_script) + 1,
                                            "title": title[:60],
                                            "author": _fq(raw_it.get("author") or "")[:40],
                                            "category": _fq(raw_it.get("category") or "")[:30],
                                            "synopsis": _fq(raw_it.get("synopsis") or "")[:600],
                                            "book_id": bid,
                                            "book_url": f"{_FQ_BASE}/page/{bid}",
                                            "cover_url": _normalize_img_url(str(raw_it.get("cover_url") or "")),
                                            "stats_text": _fq(raw_it.get("stats_text") or "")[:180],
                                        }
                                    )
                        except Exception as exc:
                            logger.info("Fanqie search script_result parse failed: %s", exc)

                    if parsed_from_xhr:
                        items = parsed_from_xhr
                    elif parsed_from_script:
                        items = parsed_from_script
                    elif b_body:
                        b_items = parse_fanqie_rank_html(b_body, top_n=top_n)
                        if b_items:
                            items = b_items

                    # Stop immediately if we got items or server XHR genuinely confirmed total_count==0
                    if items or xhr_empty_confirmed:
                        break
                    # On cold-profile attempt 0 with zero XHR captured, DOM "共 0 项" is a false cold-cookie empty;
                    # clear the stale flag and retry immediately now that ttwid is seeded in the browser profile.
                    if cdp_attempt == 0 and not got_any_xhr:
                        resp["is_search_empty"] = False
                        total_text = ""
                        logger.info("Fanqie search cold-session returned 0 items without XHR for %s; retrying once with seeded cookies", kw)
                        continue
                    break
                except Exception as exc:
                    logger.warning("Fanqie search CDP fetch failed for %s: %s", base_url, exc)
                    break
        cdp_ms = round((time.perf_counter() - t_cdp) * 1000, 1)

    # Stage 3: Hydrate all matched book_ids with 100% plain-text metadata (multi-detail -> parallel /page/{id})
    if items:
        t_hy = time.perf_counter()
        items = await _enrich_fanqie_books_via_multi_detail(items[:top_n])
        hydrate_ms = round((time.perf_counter() - t_hy) * 1000, 1)

    total_ms = round((time.perf_counter() - t0) * 1000, 1)
    resp["elapsed_ms"] = total_ms
    resp["search_meta"] = build_fanqie_search_meta(url, total_text=total_text)
    if not items and ("共 0 项" in total_text or resp.get("is_search_empty")):
        resp["is_search_empty"] = True

    _set_search_hot_cache(hot_key, resp, items[:top_n])

    if total_ms >= 1000.0 and not _is_test_runtime():
        try:
            from .system_log_service import record_system_log

            record_system_log(
                f"番茄搜索慢请求 {total_ms:.1f} ms（关键词={kw}，Top {len(items)}）",
                level="SLOW",
                category="slow_request",
                source="rank_crawler_service._fetch_fanqie_search_smart",
                context={
                    "keyword": kw,
                    "top_n": top_n,
                    "items_count": len(items),
                    "total_ms": total_ms,
                    "warm_tab_ms": warm_tab_ms,
                    "warm_tab_reused": warm_tab_reused,
                    "stage1_api_ms": stage1_ms,
                    "cdp_ms": cdp_ms,
                    "hydrate_ms": hydrate_ms,
                    "via_browser": bool(resp.get("via_browser")),
                    "via_warm_tab": bool(resp.get("via_warm_tab")),
                    "has_custom_filter": has_custom_filter,
                },
            )
        except Exception:
            pass

    return resp, items[:top_n]


async def fetch_rank_page_smart(
    url: str,
    platform: str,
    top_n: int = 20,
    *,
    force_refresh: bool = False,
) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
    """High-speed rank & search fetcher:
    - Fanqie App rank API: direct backend JSON fetch via `fanqie_app_rank_service` (~150-350 ms, no CORS/cookies).
    - Fanqie search: 30s hot cache + warm signed CDP tab in-page concurrent fetch + streaming head hydration (<1s).
    - Qidian: 30s search hot cache + harvested WAF cookies via fast httpx (~200-400 ms); persistent CDP fallback.
    - Fanqie web rank / Others: tries fast httpx first, falls back to persistent CDP with DOM-ready early exit.
    """
    from .fanqie_app_rank_service import fetch_fanqie_app_rank, is_fanqie_app_rank_url

    if is_fanqie_app_rank_url(url):
        return await fetch_fanqie_app_rank(url, top_n=top_n)

    is_search = _is_search_url(url)
    if platform == "fanqie" and is_search:
        return await _fetch_fanqie_search_smart(url, top_n=top_n, force_refresh=force_refresh)

    qd_hot_key = f"qd|{url.strip()}" if (platform == "qidian" and is_search) else ""
    if qd_hot_key and not force_refresh:
        qd_hit = _get_search_hot_cache(qd_hot_key, top_n)
        if qd_hit is not None:
            return qd_hit

    t_smart_0 = time.perf_counter()
    resp: Dict[str, Any] = {"status_code": 0, "body": "", "elapsed_ms": 0.0, "via_browser": False}
    items: List[Dict[str, Any]] = []
    has_browser = bool(find_local_browser())
    min_needed = 1 if is_search else 3

    # For Qidian search URLs carrying internal interactive `qd_sort` / `qd_f_*` params,
    # strip them so we always load Qidian's valid base URL and click controls inside CDP.
    qd_clean_url, qd_sort_target, qd_filter_targets = (
        _extract_qidian_interactive_params(url) if (platform == "qidian" and is_search) else (url, "", {})
    )
    has_qd_interactive = bool(qd_sort_target or qd_filter_targets)
    fetch_url = qd_clean_url if has_qd_interactive else url
    cached_cookie = _get_cached_cookie(fetch_url)

    async def _try_fast_httpx(cookie_val: str, target_u: str = fetch_url) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
        r_out: Dict[str, Any] = {"status_code": 0, "body": "", "elapsed_ms": 0.0, "via_browser": False}
        parsed_out: List[Dict[str, Any]] = []
        try:
            extra_headers: Dict[str, str] = {"User-Agent": get_runtime_user_agent()}
            if cookie_val:
                extra_headers["Cookie"] = cookie_val
            r_out = await sanitized_fetch(target_u, method="GET", extra_headers=extra_headers)
            body_txt = r_out.get("body") or ""
            if r_out.get("status_code") == 200 and len(body_txt.strip()) >= 500:
                if platform == "qidian":
                    if "qd_anti_spider" in body_txt:
                        body_txt = await _decode_qidian_anti_spider_html(body_txt)
                        r_out["body"] = body_txt
                    parsed_out = parse_qidian_rank_html(body_txt, top_n=top_n)
                elif platform == "fanqie":
                    parsed_out = parse_fanqie_rank_html(body_txt, top_n=top_n)
                if len(parsed_out) >= min_needed and cookie_val:
                    r_out["via_cookie_cache"] = True
            elif cookie_val and r_out.get("status_code") in (202, 403):
                _clear_cached_cookie(target_u)
        except Exception as exc:
            logger.info("Fast httpx fetch failed for %s: %s; will try headless browser", target_u, exc)
        return r_out, parsed_out

    # Qidian PC rank/search pages always return HTTP 202 WAF challenge without cookies; skip wasted probe if browser available
    should_try_httpx = (not has_qd_interactive) and not (platform == "qidian" and not cached_cookie and has_browser)

    if should_try_httpx:
        resp, items = await _try_fast_httpx(cached_cookie)

    missing_fanqie_covers = (
        platform == "fanqie"
        and len(items) > 0
        and sum(1 for x in items if x.get("cover_url")) < max(1, len(items) // 2)
    )
    if (len(items) < min_needed or missing_fanqie_covers or has_qd_interactive) and has_browser:
        # Single-flight per host: if another Qidian board just harvested WAF cookies, reuse them via fast httpx!
        host_lock = _get_host_unlock_lock(fetch_url)
        async with host_lock:
            if platform == "qidian" and len(items) < min_needed and not has_qd_interactive:
                fresh_ck = _get_cached_cookie(fetch_url)
                if fresh_ck and fresh_ck != cached_cookie:
                    cached_cookie = fresh_ck
                    resp, items = await _try_fast_httpx(fresh_ck)

            if len(items) < min_needed or missing_fanqie_covers or has_qd_interactive:
                if platform == "qidian":
                    ready_js = _QIDIAN_SEARCH_READY_JS if is_search else _QIDIAN_READY_JS
                elif platform == "fanqie":
                    ready_js = _FANQIE_SEARCH_READY_JS if is_search else _FANQIE_READY_JS
                else:
                    ready_js = ""
                post_steps = (
                    _build_qidian_search_post_ready_steps(qd_sort_target, qd_filter_targets)
                    if (platform == "qidian" and has_qd_interactive)
                    else None
                )
                try:
                    b_resp = await browser_dump_dom(
                        fetch_url,
                        timeout_sec=20.0 if has_qd_interactive else (11.0 if platform == "qidian" else 14.0),
                        virtual_time_budget_ms=6500,
                        ready_js=ready_js,
                        post_ready_steps=post_steps,
                        block_media=True,
                    )
                    ck_hdr = str(b_resp.get("cookie_header") or "").strip()
                    if ck_hdr:
                        _set_cached_cookie(fetch_url, ck_hdr)
                    b_body = b_resp.get("body") or ""
                    b_items: List[Dict[str, Any]] = []
                    if platform == "qidian":
                        if "qd_anti_spider" in b_body:
                            b_body = await _decode_qidian_anti_spider_html(b_body)
                            b_resp["body"] = b_body
                        b_items = parse_qidian_rank_html(b_body, top_n=top_n)
                    elif platform == "fanqie":
                        b_items = parse_fanqie_rank_html(b_body, top_n=top_n)
                    b_covers = sum(1 for x in b_items if x.get("cover_url"))
                    cur_covers = sum(1 for x in items if x.get("cover_url"))
                    if len(b_items) > len(items) or (len(b_items) >= len(items) and b_covers > cur_covers):
                        resp = b_resp
                        items = b_items
                    elif not resp.get("body") or resp.get("status_code") in (0, 202, 403):
                        resp = b_resp
                except Exception as exc:
                    logger.warning("Headless browser fetch failed for %s: %s", fetch_url, exc)

    if len(items) < min_needed and platform == "qidian":
        mobile_url = _build_qidian_mobile_fallback_url(fetch_url)
        if mobile_url:
            try:
                m_resp = await sanitized_fetch(
                    mobile_url,
                    method="GET",
                    extra_headers={
                        "User-Agent": _MOBILE_IOS_UA,
                        "Referer": "https://m.qidian.com/",
                    },
                )
                m_items = parse_qidian_rank_html(m_resp.get("body") or "", top_n=top_n)
                if len(m_items) > len(items):
                    resp = m_resp
                    items = m_items
            except Exception as exc:
                logger.warning("Qidian mobile fallback failed for %s: %s", mobile_url, exc)

    # Qidian search enhancements: extract live filter/sort panel & auto-fetch page 2 for Top 20
    if platform == "qidian" and is_search:
        page1_html = resp.get("body") or ""
        actual_url = str(resp.get("final_url") or fetch_url)
        resp["search_meta"] = parse_qidian_search_meta(page1_html, actual_url, requested_url=url)
        if not items and any(tok in page1_html for tok in ("no-result-wrap", "search-no-result", "没有找到相关", "暂无相关")):
            resp["is_search_empty"] = True
        if top_n > len(items) and len(items) >= 8:
            page2_url = _find_qidian_next_page_url(page1_html, actual_url)
            if page2_url and page2_url != actual_url:
                p2_items: List[Dict[str, Any]] = []
                fresh_ck = _get_cached_cookie(actual_url)
                if fresh_ck:
                    _, p2_items = await _try_fast_httpx(fresh_ck, target_u=page2_url)
                if not p2_items and has_browser:
                    try:
                        p2_resp = await browser_dump_dom(
                            page2_url,
                            timeout_sec=10.0,
                            virtual_time_budget_ms=5500,
                            ready_js=_QIDIAN_SEARCH_READY_JS,
                            block_media=True,
                        )
                        p2_body = p2_resp.get("body") or ""
                        if "qd_anti_spider" in p2_body:
                            p2_body = await _decode_qidian_anti_spider_html(p2_body)
                        p2_items = parse_qidian_rank_html(p2_body, top_n=top_n)
                    except Exception as exc:
                        logger.info("Qidian search page 2 CDP fetch skipped: %s", exc)
                if p2_items:
                    seen_keys = {(it.get("book_id") or it.get("title") or "").strip() for it in items}
                    for it in p2_items:
                        k = (it.get("book_id") or it.get("title") or "").strip()
                        if k and k not in seen_keys and len(items) < top_n:
                            seen_keys.add(k)
                            it["rank_num"] = len(items) + 1
                            items.append(it)

    if not items and not resp.get("is_search_empty"):
        try:
            from .system_log_service import record_system_log

            raw_body = str(resp.get("body") or "")
            record_system_log(
                f"榜单/搜索页面解析出 0 条作品（platform={platform}, HTTP {resp.get('status_code', 0)}）",
                level="PARSE",
                category="parse_error",
                source="rank_crawler_service.fetch_rank_page_smart",
                detail=raw_body[:2500],
                context={
                    "platform": platform,
                    "url": url[:300],
                    "status_code": resp.get("status_code", 0),
                    "via_browser": bool(resp.get("via_browser")),
                    "body_len": len(raw_body),
                },
            )
        except Exception:
            pass

    if qd_hot_key and (items or resp.get("is_search_empty")):
        _set_search_hot_cache(qd_hot_key, resp, items[:top_n])

    smart_elapsed_ms = round((time.perf_counter() - t_smart_0) * 1000, 1)
    if smart_elapsed_ms >= 1000.0 and not _is_test_runtime():
        try:
            from .system_log_service import record_system_log

            record_system_log(
                f"榜单抓取慢请求 {smart_elapsed_ms:.1f} ms（platform={platform}, Top {len(items[:top_n])}）",
                level="SLOW",
                category="slow_request",
                source="rank_crawler_service.fetch_rank_page_smart",
                context={
                    "platform": platform,
                    "url": url[:300],
                    "elapsed_ms": smart_elapsed_ms,
                    "status_code": resp.get("status_code", 0),
                    "via_browser": bool(resp.get("via_browser")),
                    "via_cookie_cache": bool(resp.get("via_cookie_cache")),
                    "items_count": len(items[:top_n]),
                },
            )
        except Exception:
            pass

    return resp, items[:top_n]


_BOOK_DETAIL_CACHE: Dict[str, Tuple[float, Dict[str, Any]]] = {}
_BOOK_DETAIL_TTL_SEC = 1800.0  # 30 minutes
_MAX_BOOK_DETAIL_CACHE = 200
_ENRICHING_LIST_IDS: set[int] = set()


def parse_book_detail_html(html: str, platform: str) -> Dict[str, Any]:
    """Extract untruncated synopsis, tags, word count, status & latest chapter from Qidian/Fanqie book pages."""
    soup = BeautifulSoup(html or "", "html.parser")
    synopsis = ""
    tags: List[str] = []
    word_count = ""
    word_num = 0
    read_count = ""
    read_num = 0
    bookshelf_num = 0
    ticket_num = 0
    recommend_num = 0
    week_recommend_num = 0
    fans_num = 0
    is_vip = False
    serial_count = 0
    avg_chapter_words = 0
    update_ts = 0
    create_ts = 0
    role = ""
    score_num = 0.0
    author_level = ""
    status = ""
    latest_chapter = ""
    author = ""
    cover_url = ""

    fq_detail_font = detect_fanqie_font_id(html or "", context="detail") if platform == "fanqie" else ""

    def _clean(s: str) -> str:
        if platform == "fanqie":
            return decode_fanqie_checked(s or "", html=html or "", font_id=fq_detail_font, context="detail")
        return PUA_PATTERN.sub("", s or "").strip()

    if platform == "qidian":
        # Full intro on Qidian PC & Mobile book detail pages
        for sel in ("#book-intro-detail", ".book-intro p", ".book-intro", "#bookSummary content", ".book-summary content", ".book-summary"):
            node = soup.select_one(sel)
            if node:
                lines = [_clean(ln) for ln in node.get_text("\n").splitlines() if _clean(ln)]
                cand = "\n".join(lines)
                if len(cand) > len(synopsis):
                    synopsis = cand
        # Tags & status badges
        seen_tags = set()
        for el in soup.select(".book-attribute a, .book-attribute span, .tag-wrap a, .book-info .tag a, .book-info .tag span, .book-meta span"):
            txt = _clean(el.get_text(strip=True))
            if not txt or len(txt) > 14 or txt in seen_tags:
                continue
            if txt in ("连载", "连载中", "完本", "完结"):
                status = txt
            if txt not in ("签约", "VIP") or len(tags) < 8:
                seen_tags.add(txt)
                tags.append(txt)
            if len(tags) >= 8:
                break
        # Word count & tickets/recommends (e.g. "245.6万字 12.3万总推荐 8420月票")
        count_el = soup.select_one(".count, .book-info p.count, .book-detail-info .count")
        if count_el:
            ct = re.sub(r"\s+", "", _clean(count_el.get_text(" ", strip=True)))
            m_wc = re.search(r"(\d+(?:\.\d+)?万?字)", ct)
            if m_wc:
                word_count = m_wc.group(1)
            m_tk = re.search(r"(\d+(?:\.\d+)?[万亿]?)\s*月票", ct)
            if m_tk:
                ticket_num = _parse_cn_int_metric(m_tk.group(1))
            m_rc = re.search(r"(\d+(?:\.\d+)?[万亿]?)\s*(?:总?推荐|周推荐)", ct)
            if m_rc:
                recommend_num = _parse_cn_int_metric(m_rc.group(1))
        if not word_count:
            body_head = _clean(soup.get_text(" ", strip=True)[:3000])
            m_wc = re.search(r"(\d+(?:\.\d+)?\s*万字)", body_head)
            if m_wc:
                word_count = re.sub(r"\s+", "", m_wc.group(1))
        # Latest chapter
        for sel in (".detail .cf a.blue", ".update .detail a", "a.chapter-name", ".book-update-time", ".update a[href*='/chapter/']"):
            lnode = soup.select_one(sel)
            if lnode:
                lt = _clean(lnode.get_text(" ", strip=True))
                if lt and len(lt) >= 2:
                    latest_chapter = lt[:100]
                    break
        a_el = soup.select_one(".author-name, .writer, .book-info h1 a, a.writer")
        if a_el:
            author = _clean(a_el.get_text(strip=True))[:40]
        img_el = soup.select_one("#bookImg img, .book-img img, .book-cover img")
        if img_el:
            cover_url = _normalize_img_url(str(img_el.get("data-src") or img_el.get("src") or ""))
        # Enrich from Qidian Vite SSR / __NEXT_DATA__ JSON (bookTags, wordsCnt, authorLevel, etc.)
        for pat in (
            r'<script[^>]+id=["\']vite-plugin-ssr_pageContext["\'][^>]*>([\s\S]*?)</script>',
            r'<script[^>]+id=["\']__NEXT_DATA__["\'][^>]*>([\s\S]*?)</script>',
        ):
            m_ssr = re.search(pat, html or "", re.IGNORECASE)
            if not m_ssr:
                continue
            try:
                ssr_obj = json.loads(m_ssr.group(1).strip())
                stack: List[Any] = [ssr_obj]
                while stack:
                    cur = stack.pop()
                    if isinstance(cur, dict):
                        bi = cur.get("bookInfo") if isinstance(cur.get("bookInfo"), dict) else None
                        if bi:
                            intro_raw = str(bi.get("intro") or bi.get("description") or "").strip()
                            if intro_raw:
                                intro_clean = "\n".join(
                                    _clean(ln) for ln in re.sub(r"<br\s*/?>", "\n", intro_raw, flags=re.I).splitlines() if _clean(ln)
                                )
                                if len(intro_clean) > len(synopsis):
                                    synopsis = intro_clean
                            if not author and bi.get("authorName"):
                                author = _clean(str(bi["authorName"]))[:40]
                            if not status and bi.get("actionStatus"):
                                status = _clean(str(bi["actionStatus"]))[:20]
                            if not latest_chapter and bi.get("updChapterName"):
                                latest_chapter = _clean(str(bi["updChapterName"]))[:100]
                            if bi.get("wordsCnt") and word_num <= 0:
                                word_num = _parse_cn_int_metric(bi.get("wordsCnt"))
                                if word_num > 0 and not word_count:
                                    word_count = _format_cn_count(word_num, suffix="字")
                            if ticket_num <= 0:
                                for tk_k in ("monthTicket", "monthTicketCnt", "monthlyTicket", "ticketCnt", "monthTickets"):
                                    if bi.get(tk_k):
                                        ticket_num = _parse_cn_int_metric(bi.get(tk_k))
                                        if ticket_num > 0:
                                            break
                            if recommend_num <= 0:
                                for rc_k in ("totalRecommend", "recomAll", "recommendCnt", "allRecommend", "weekRecommend"):
                                    if bi.get(rc_k):
                                        recommend_num = _parse_cn_int_metric(bi.get(rc_k))
                                        if recommend_num > 0:
                                            break
                            if week_recommend_num <= 0 and (bi.get("weekRecommend") or bi.get("recomWeek")):
                                week_recommend_num = _parse_cn_int_metric(bi.get("weekRecommend") or bi.get("recomWeek"))
                            if bi.get("isVip") is not None:
                                is_vip = bool(int(bi["isVip"])) if str(bi["isVip"]).isdigit() else bool(bi["isVip"])
                            if fans_num <= 0:
                                for fn_k in ("fansCount", "bookFans", "collectCnt", "collectCount", "fansCnt"):
                                    if bi.get(fn_k):
                                        fans_num = _parse_cn_int_metric(bi.get(fn_k))
                                        if fans_num > 0:
                                            break
                            if serial_count <= 0:
                                for ch_k in ("chapterCnt", "chapterTotal", "chaptersCnt", "chapterCount"):
                                    if bi.get(ch_k):
                                        serial_count = _parse_cn_int_metric(bi.get(ch_k))
                                        if serial_count > 0:
                                            break
                            if update_ts <= 0:
                                raw_ut = bi.get("updTime") or bi.get("updateTime") or bi.get("updTimestamp")
                                if raw_ut:
                                    try:
                                        if isinstance(raw_ut, (int, float)) or str(raw_ut).strip().isdigit():
                                            ut_n = int(float(str(raw_ut).strip()))
                                            if ut_n > 10**12:
                                                ut_n //= 1000
                                            if ut_n >= 10**9:
                                                update_ts = ut_n
                                        else:
                                            dt_s = str(raw_ut).strip().replace("/", "-")
                                            for fmt in ("%Y-%m-%d %H:%M:%S", "%Y-%m-%d %H:%M", "%Y-%m-%d"):
                                                try:
                                                    update_ts = int(datetime.strptime(dt_s[:19], fmt).timestamp())
                                                    break
                                                except Exception:
                                                    continue
                                    except Exception:
                                        pass
                            for tk in ("chanName", "subCateName", "actionStatus"):
                                tv = _clean(str(bi.get(tk) or ""))
                                if tv and len(tv) <= 14 and tv not in seen_tags and len(tags) < 10:
                                    seen_tags.add(tv)
                                    tags.append(tv)
                            for bt in (bi.get("bookTags") or bi.get("tags") or []):
                                tv = _clean(str(bt.get("tagName") or bt.get("name") or "") if isinstance(bt, dict) else str(bt))
                                if tv and len(tv) <= 14 and tv not in seen_tags and len(tags) < 10:
                                    seen_tags.add(tv)
                                    tags.append(tv)
                        ai = cur.get("authorInfo") if isinstance(cur.get("authorInfo"), dict) else None
                        if ai and not author_level:
                            author_level = _clean(str(ai.get("authorLevel") or ai.get("levelName") or ai.get("badge") or ""))[:20]
                        for v in cur.values():
                            if isinstance(v, (dict, list)):
                                stack.append(v)
                    elif isinstance(cur, list):
                        for v in cur:
                            if isinstance(v, (dict, list)):
                                stack.append(v)
            except Exception:
                pass
    elif platform == "fanqie":
        for sel in (".page-abstract-content p", ".page-abstract-content", ".abstract-content", "[class*='abstract-content']"):
            nodes = soup.select(sel)
            if nodes:
                lines = [_clean(n.get_text(" ", strip=True)) for n in nodes if _clean(n.get_text(" ", strip=True))]
                cand = "\n".join(lines)
                if len(cand) > len(synopsis):
                    synopsis = cand
        seen_tags = set()
        for el in soup.select(".info-label span, .info-label a, [class*='info-label'] span"):
            txt = _clean(el.get_text(strip=True))
            if not txt or len(txt) > 14 or txt in seen_tags:
                continue
            if txt in ("连载中", "已完结", "完结"):
                status = txt
            seen_tags.add(txt)
            tags.append(txt)
            if len(tags) >= 8:
                break
        cnt_el = soup.select_one(".info-count-word, .info-count")
        if cnt_el:
            ct = re.sub(r"\s+", "", _clean(cnt_el.get_text(" ", strip=True)))
            m_wc = re.search(r"(\d+(?:\.\d+)?万?字)", ct)
            if m_wc:
                word_count = m_wc.group(1)
        read_el = soup.select_one(".info-count-read, [class*='count-read']")
        if read_el:
            rt = re.sub(r"\s+", "", _clean(read_el.get_text(" ", strip=True)))
            m_rc = re.search(r"(\d+(?:\.\d+)?万?人?在读|在读\d+(?:\.\d+)?万?)", rt)
            if m_rc:
                read_count = m_rc.group(1)
            elif rt:
                read_count = rt[:24]
        last_el = soup.select_one(".info-last a, .info-last, [class*='info-last']")
        if last_el:
            latest_chapter = _clean(last_el.get_text(" ", strip=True))[:100]
        a_el = soup.select_one(".author-name-text, .author-name, [class*='author-name']")
        if a_el:
            author = _clean(a_el.get_text(strip=True))[:40]
        img_el = soup.select_one(".book-cover-img, .page-header-img img")
        if img_el:
            cover_url = _normalize_img_url(str(img_el.get("data-src") or img_el.get("src") or ""))
        # Prefer real SSR cover (__INITIAL_STATE__ / inline cover_map / og:image) over lazy SSR placeholder <img>
        if "__INITIAL_STATE__" in (html or ""):
            m_st = re.search(r"window\.__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>", html or "")
            if m_st:
                try:
                    st_obj = json.loads(m_st.group(1))
                    stack_f: List[Any] = [st_obj]
                    while stack_f:
                        cur = stack_f.pop()
                        if isinstance(cur, dict):
                            if not cover_url:
                                cov_st = _normalize_img_url(
                                    str(
                                        cur.get("thumbUri")
                                        or cur.get("thumb_uri")
                                        or cur.get("thumbUrl")
                                        or cur.get("thumb_url")
                                        or cur.get("coverUrl")
                                        or cur.get("cover")
                                        or ""
                                    )
                                )
                                if cov_st:
                                    cover_url = cov_st
                            if not author and (cur.get("authorName") or cur.get("author")):
                                au_st = _clean(str(cur.get("authorName") or cur.get("author") or ""))
                                if au_st and not _is_bogus_fanqie_author(au_st):
                                    author = au_st[:40]
                            raw_abs = cur.get("abstract") or cur.get("bookAbstract") or cur.get("book_abstract")
                            if isinstance(raw_abs, str) and raw_abs.strip():
                                abs_st = _strip_fanqie_seo_prefix(_clean(raw_abs))
                                if abs_st and (
                                    len(abs_st) > len(synopsis)
                                    or (_is_incomplete_fanqie_synopsis(synopsis) and not _is_incomplete_fanqie_synopsis(abs_st))
                                ):
                                    synopsis = abs_st[:2000]
                            if cur.get("wordNumber") and word_num <= 0:
                                word_num = _parse_cn_int_metric(_clean(str(cur.get("wordNumber"))))
                                if word_num > 0 and not word_count:
                                    word_count = _format_cn_count(word_num, suffix="字")
                            if cur.get("readCount") and read_num <= 0:
                                read_num = _parse_cn_int_metric(_clean(str(cur.get("readCount"))))
                            if cur.get("score") and score_num <= 0:
                                score_num = _parse_float_metric(_clean(str(cur.get("score"))))
                            if serial_count <= 0 and (cur.get("chapterTotal") or cur.get("serialCount") or cur.get("serial_count")):
                                serial_count = _parse_cn_int_metric(_clean(str(cur.get("chapterTotal") or cur.get("serialCount") or cur.get("serial_count"))))
                            if bookshelf_num <= 0 and (cur.get("addBookshelfCount") or cur.get("add_bookshelf_count") or cur.get("shelfCount")):
                                bookshelf_num = _parse_cn_int_metric(_clean(str(cur.get("addBookshelfCount") or cur.get("add_bookshelf_count") or cur.get("shelfCount"))))
                            if not role and cur.get("role"):
                                role = _clean(str(cur.get("role")))[:40]
                            if update_ts <= 0 and (cur.get("lastPublishTime") or cur.get("lastChapterUpdateTime") or cur.get("updateTime")):
                                try:
                                    ut_v = int(float(str(cur.get("lastPublishTime") or cur.get("lastChapterUpdateTime") or cur.get("updateTime"))))
                                    if ut_v > 10**12:
                                        ut_v //= 1000
                                    if ut_v >= 10**9:
                                        update_ts = ut_v
                                except Exception:
                                    pass
                            if create_ts <= 0 and (cur.get("createTime") or cur.get("create_time")):
                                try:
                                    ct_v = int(float(str(cur.get("createTime") or cur.get("create_time"))))
                                    if ct_v > 10**12:
                                        ct_v //= 1000
                                    if ct_v >= 10**9:
                                        create_ts = ct_v
                                except Exception:
                                    pass
                            raw_tgs = cur.get("tags") or cur.get("categoryV2")
                            if isinstance(raw_tgs, str) and raw_tgs.strip():
                                for tg in re.split(r"[,，·|/、\s]+", raw_tgs.strip()):
                                    dtg = _clean(tg)
                                    if dtg and len(dtg) <= 14 and dtg not in seen_tags and len(tags) < 10:
                                        seen_tags.add(dtg)
                                        tags.append(dtg)
                            elif isinstance(raw_tgs, list):
                                for tg in raw_tgs:
                                    dtg = _clean(str(tg.get("Name") or tg.get("name") or "") if isinstance(tg, dict) else str(tg))
                                    if dtg and len(dtg) <= 14 and dtg not in seen_tags and len(tags) < 10:
                                        seen_tags.add(dtg)
                                        tags.append(dtg)
                            for v in cur.values():
                                if isinstance(v, (dict, list)):
                                    stack_f.append(v)
                        elif isinstance(cur, list):
                            for v in cur:
                                if isinstance(v, (dict, list)):
                                    stack_f.append(v)
                except Exception:
                    pass
        if not cover_url:
            cov_map = _extract_fanqie_cover_map(html or "")
            if cov_map:
                cover_url = next(iter(cov_map.values()))
        if not cover_url:
            og_img = soup.select_one("meta[property='og:image'], meta[name='og:image']")
            if og_img and og_img.get("content"):
                cover_url = _normalize_img_url(str(og_img.get("content")))

    if word_num <= 0 and word_count:
        word_num = _parse_cn_int_metric(word_count)
    if read_num <= 0 and read_count:
        read_num = _parse_cn_int_metric(read_count)
    if avg_chapter_words <= 0 and word_num > 0 and serial_count > 0:
        avg_chapter_words = int(round(word_num / serial_count))

    # Generic meta description fallback
    if not synopsis:
        meta_desc = soup.select_one("meta[name='description'], meta[property='og:description']")
        if meta_desc and meta_desc.get("content"):
            cand_m = _clean(str(meta_desc.get("content")))
            synopsis = _strip_fanqie_seo_prefix(cand_m) if platform == "fanqie" else cand_m

    return {
        "synopsis": synopsis[:2000],
        "tags": tags[:10],
        "word_count": word_count[:30],
        "word_num": word_num,
        "read_count": read_count[:30],
        "read_num": read_num,
        "bookshelf_num": bookshelf_num,
        "ticket_num": ticket_num,
        "recommend_num": recommend_num,
        "week_recommend_num": week_recommend_num,
        "fans_num": fans_num,
        "is_vip": is_vip,
        "serial_count": serial_count,
        "avg_chapter_words": avg_chapter_words,
        "update_ts": update_ts,
        "create_ts": create_ts,
        "role": role,
        "score_num": score_num,
        "author_level": author_level,
        "status": status[:20],
        "latest_chapter": latest_chapter[:120],
        "author": author,
        "cover_url": cover_url,
    }


async def fetch_book_detail_smart(
    book_url: str,
    platform: str,
    book_id: str = "",
    *,
    allow_browser: bool = True,
) -> Dict[str, Any]:
    """Fetch full book metadata (untruncated synopsis, tags, word count, latest chapter) with 30-min bounded cache."""
    target_url = (book_url or "").strip()
    if not target_url and book_id:
        if platform == "qidian":
            target_url = f"{_QD_BASE}/book/{book_id}/"
        elif platform == "fanqie":
            target_url = f"{_FQ_BASE}/page/{book_id}"
    if not target_url:
        return {}

    cache_key = target_url.rstrip("/")
    cached = _BOOK_DETAIL_CACHE.get(cache_key)
    if cached and (time.time() - cached[0] < _BOOK_DETAIL_TTL_SEC):
        cached_syn = str(cached[1].get("synopsis") or "").strip()
        if platform != "fanqie" or not _is_incomplete_fanqie_synopsis(cached_syn):
            return dict(cached[1])

    html = ""
    cached_cookie = _get_cached_cookie(target_url)
    has_browser = bool(find_local_browser()) if allow_browser else False
    rate_limited = False
    should_try_httpx = not (platform == "qidian" and not cached_cookie and has_browser)

    if should_try_httpx:
        if platform == "qidian" and not cached_cookie and not allow_browser:
            return {}
        try:
            extra_headers = {"User-Agent": get_runtime_user_agent()}
            if cached_cookie:
                extra_headers["Cookie"] = cached_cookie
            resp = await sanitized_fetch(target_url, method="GET", extra_headers=extra_headers)
            if resp.get("status_code") == 200 and len(resp.get("body") or "") > 500:
                html = resp.get("body") or ""
            elif allow_browser and cached_cookie and resp.get("status_code") in (202, 403):
                # Never let silent background detail enrichment wipe a healthy rank-board WAF cookie
                _clear_cached_cookie(target_url)
        except RateLimitExceededError as exc:
            rate_limited = True
            logger.info("Book detail fetch hit local rate limit for %s: %s", target_url, exc)
        except Exception as exc:
            logger.info("Fast book detail fetch skipped for %s: %s", target_url, exc)

    parsed = parse_book_detail_html(html, platform) if html else {}

    needs_browser_syn = (
        _is_incomplete_fanqie_synopsis(str(parsed.get("synopsis") or ""))
        if platform == "fanqie"
        else (not parsed.get("synopsis") or len(parsed.get("synopsis", "")) < 30)
    )
    if allow_browser and not rate_limited and needs_browser_syn and has_browser:
        ready_js = (
            "Boolean(document.querySelector('#book-intro-detail, .book-intro, .book-summary'))"
            if platform == "qidian"
            else "Boolean(document.querySelector('.page-abstract-content, .abstract-content'))"
            if platform == "fanqie"
            else ""
        )
        try:
            b_resp = await browser_dump_dom(
                target_url,
                timeout_sec=12.0,
                virtual_time_budget_ms=6000,
                ready_js=ready_js,
                block_media=True,
            )
            ck_hdr = str(b_resp.get("cookie_header") or "").strip()
            if ck_hdr:
                _set_cached_cookie(target_url, ck_hdr)
            b_parsed = parse_book_detail_html(b_resp.get("body") or "", platform)
            if len(b_parsed.get("synopsis") or "") >= len(parsed.get("synopsis") or ""):
                parsed = b_parsed
        except Exception as exc:
            logger.info("Browser book detail fetch failed for %s: %s", target_url, exc)

    if parsed.get("synopsis") or parsed.get("tags") or parsed.get("word_count"):
        if len(_BOOK_DETAIL_CACHE) >= _MAX_BOOK_DETAIL_CACHE and cache_key not in _BOOK_DETAIL_CACHE:
            oldest = min(_BOOK_DETAIL_CACHE.keys(), key=lambda k: _BOOK_DETAIL_CACHE[k][0])
            _BOOK_DETAIL_CACHE.pop(oldest, None)
        _BOOK_DETAIL_CACHE[cache_key] = (time.time(), dict(parsed))
    return parsed


def _is_detail_json_enriched(detail_json_str: str) -> bool:
    if not detail_json_str or not detail_json_str.strip():
        return False
    try:
        obj = json.loads(detail_json_str)
        return isinstance(obj, dict) and bool(obj.get("detail_enriched"))
    except Exception:
        return False


async def enrich_rank_list_items_background(list_id: int, platform: str) -> None:
    """Silently enrich items in a newly fetched rank list via lightweight httpx ONLY (never spawns headless Edge)."""
    # Qidian PC rank cards already contain full author/category/synopsis/update/cover;
    # bombarding 20 book pages in background triggers Qidian WAF rate-limits and slows subsequent boards.
    if platform == "qidian":
        return
    if list_id in _ENRICHING_LIST_IDS:
        return
    _ENRICHING_LIST_IDS.add(list_id)
    try:
        try:
            with db_session() as conn:
                rows = conn.execute(
                    "SELECT id, book_id, book_url, synopsis, detail_json FROM rank_items WHERE list_id = ? ORDER BY rank_num ASC",
                    (list_id,),
                ).fetchall()
        except Exception:
            return

        pending = [
            dict(r)
            for r in rows
            if (r["book_url"] or r["book_id"]) and not _is_detail_json_enriched(r["detail_json"] or "")
        ]
        if not pending:
            return

        sem = asyncio.Semaphore(3)

        async def _enrich_one(row_d: Dict[str, Any]) -> None:
            async with sem:
                try:
                    fetched = await fetch_book_detail_smart(
                        book_url=str(row_d.get("book_url") or ""),
                        platform=platform,
                        book_id=str(row_d.get("book_id") or ""),
                        allow_browser=False,
                    )
                    if not fetched:
                        return
                    stored_syn = str(row_d.get("synopsis") or "").strip()
                    f_syn = str(fetched.get("synopsis") or "").strip()
                    looks_trunc = stored_syn.endswith(("...", "…", "……")) or len(stored_syn) < 60
                    final_syn = f_syn if f_syn and (len(f_syn) > len(stored_syn) or looks_trunc) else stored_syn
                    prev_det: Dict[str, Any] = {}
                    if row_d.get("detail_json"):
                        try:
                            pdj = json.loads(row_d["detail_json"])
                            if isinstance(pdj, dict):
                                prev_det = pdj
                        except Exception:
                            prev_det = {}
                    detail_obj = {
                        **prev_det,
                        "tags": fetched.get("tags") or prev_det.get("tags") or [],
                        "word_count": fetched.get("word_count") or prev_det.get("word_count") or "",
                        "word_num": fetched.get("word_num") or prev_det.get("word_num") or 0,
                        "read_count": fetched.get("read_count") or prev_det.get("read_count") or "",
                        "read_num": fetched.get("read_num") or prev_det.get("read_num") or 0,
                        "bookshelf_num": fetched.get("bookshelf_num") or prev_det.get("bookshelf_num") or 0,
                        "ticket_num": fetched.get("ticket_num") or prev_det.get("ticket_num") or 0,
                        "recommend_num": fetched.get("recommend_num") or prev_det.get("recommend_num") or 0,
                        "fans_num": fetched.get("fans_num") or prev_det.get("fans_num") or 0,
                        "serial_count": fetched.get("serial_count") or prev_det.get("serial_count") or 0,
                        "avg_chapter_words": fetched.get("avg_chapter_words") or prev_det.get("avg_chapter_words") or 0,
                        "update_ts": fetched.get("update_ts") or prev_det.get("update_ts") or 0,
                        "create_ts": fetched.get("create_ts") or prev_det.get("create_ts") or 0,
                        "role": fetched.get("role") or prev_det.get("role") or "",
                        "score_num": fetched.get("score_num") or prev_det.get("score_num") or 0.0,
                        "author_level": fetched.get("author_level") or prev_det.get("author_level") or "",
                        "status": fetched.get("status") or prev_det.get("status") or "",
                        "latest_chapter": fetched.get("latest_chapter") or prev_det.get("latest_chapter") or "",
                        "author": fetched.get("author") or prev_det.get("author") or "",
                        "cover_url": fetched.get("cover_url") or prev_det.get("cover_url") or "",
                        "detail_enriched": True,
                    }
                    with db_session() as conn:
                        conn.execute(
                            "UPDATE rank_items SET synopsis = ?, detail_json = ? WHERE id = ?",
                            (final_syn[:1500], json.dumps(detail_obj, ensure_ascii=False), row_d["id"]),
                        )
                except asyncio.CancelledError:
                    raise
                except Exception as exc:
                    logger.debug("Background detail enrich skipped for item %s: %s", row_d.get("id"), exc)

        await asyncio.gather(*(_enrich_one(r) for r in pending), return_exceptions=True)
    finally:
        _ENRICHING_LIST_IDS.discard(list_id)


async def extract_rank_items(
    raw_content: str,
    url: str,
    platform: str,
    top_n: int = 20,
    captured_links: Optional[List[Dict[str, str]]] = None,
) -> List[Dict[str, Any]]:
    """Multi-channel rank extractor: JSON -> platform DOM -> T3 Fast LLM fallback."""
    top_n = max(1, min(30, int(top_n)))
    items_data: List[Dict[str, Any]] = []

    try:
        parsed_json = json.loads(raw_content)
        if isinstance(parsed_json, list):
            for idx, it in enumerate(parsed_json[:top_n], start=1):
                if isinstance(it, dict) and it.get("title"):
                    items_data.append(
                        {
                            "rank_num": int(it.get("rank_num", idx)),
                            "title": str(it["title"]).strip()[:60],
                            "author": str(it.get("author", "")).strip()[:40],
                            "category": str(it.get("category", "")).strip()[:30],
                            "synopsis": str(it.get("synopsis", "")).strip()[:160],
                            "book_id": str(it.get("book_id", "")).strip(),
                            "book_url": str(it.get("book_url", "")).strip(),
                        }
                    )
    except Exception:
        pass

    is_html = "<html" in raw_content.lower() or "<div" in raw_content.lower() or "<li" in raw_content.lower()
    if not items_data and is_html:
        if platform == "qidian":
            items_data = parse_qidian_rank_html(raw_content, top_n=top_n)
        elif platform == "fanqie":
            items_data = parse_fanqie_rank_html(raw_content, top_n=top_n)

    link_map: Dict[str, Tuple[str, str]] = {}
    if captured_links:
        for lk in captured_links:
            ltitle = str(lk.get("title", "")).strip()
            lurl = str(lk.get("url", "")).strip()
            if not ltitle or not lurl:
                continue
            m = re.search(r"/(?:book|info|page)/(\d+)", lurl)
            bid = m.group(1) if m else ""
            link_map[_normalize_title(ltitle)] = (bid, lurl)

    if not items_data:
        if is_html:
            soup = BeautifulSoup(raw_content, "html.parser")
            for tag in soup(["script", "style", "noscript"]):
                tag.decompose()
            plain_text = "\n".join(line.strip() for line in soup.get_text("\n").splitlines() if line.strip())
        else:
            plain_text = raw_content

        prompt = [
            {
                "role": "system",
                "content": (
                    f"你是专业的起点/番茄网文榜单解析器。从以下文本中精准提取真实存在的前 {top_n} 本小说条目，严格返回 JSON 数组。"
                    "严禁编造或输出占位符（如“书名”“作者”）；如果原文中没有任何真实小说条目，必须返回空数组 []。"
                ),
            },
            {
                "role": "user",
                "content": f"""请从下列原始文本中提取真实小说条目（最多 {top_n} 本），若文本为空或无真实书名请直接返回 []。
字段格式：rank_num, title, author, category, synopsis

榜单原始文本：
{plain_text[:9500]}""",
            },
        ]
        raw_llm = await chat_completion(
            prompt,
            temperature=0.1,
            tier="fast",
            scene="trends.rank_fallback_parse",
            scene_detail=f"Top {top_n}",
        )
        parsed = parse_json_robust(raw_llm, expect_array=True)
        if isinstance(parsed, list):
            for it in parsed[:top_n]:
                if isinstance(it, dict) and it.get("title") and not _is_placeholder_item(it):
                    items_data.append(
                        {
                            "rank_num": len(items_data) + 1,
                            "title": str(it["title"]).strip()[:60],
                            "author": str(it.get("author", "")).strip()[:40],
                            "category": str(it.get("category", "")).strip()[:30],
                            "synopsis": str(it.get("synopsis", "")).strip()[:220],
                            "book_id": str(it.get("book_id", "")).strip(),
                            "book_url": str(it.get("book_url", "")).strip(),
                            "cover_url": str(it.get("cover_url", "")).strip(),
                            "stats_text": str(it.get("stats_text", "")).strip()[:80],
                        }
                    )

    items_data = [it for it in items_data if not _is_placeholder_item(it)]
    for rank_i, it in enumerate(items_data, start=1):
        it["rank_num"] = rank_i
        norm = _normalize_title(it["title"])
        if (not it.get("book_url") or not it.get("book_id")) and norm in link_map:
            bid, lurl = link_map[norm]
            it["book_id"] = it.get("book_id") or bid
            it["book_url"] = it.get("book_url") or lurl
        it["rag_book_id"] = _match_local_rag_book_id(it["title"])

    return items_data[:top_n]


DEFAULT_FANQIE_MALE_CATS = [
    {"id": "1141", "name": "西方奇幻"},
    {"id": "1140", "name": "东方仙侠"},
    {"id": "8", "name": "科幻末世"},
    {"id": "261", "name": "都市日常"},
    {"id": "124", "name": "都市修真"},
    {"id": "1014", "name": "都市高武"},
    {"id": "273", "name": "历史古代"},
    {"id": "27", "name": "战神赘婿"},
    {"id": "263", "name": "都市种田"},
    {"id": "258", "name": "传统玄幻"},
    {"id": "272", "name": "历史脑洞"},
    {"id": "539", "name": "悬疑脑洞"},
    {"id": "262", "name": "都市脑洞"},
    {"id": "257", "name": "玄幻脑洞"},
    {"id": "751", "name": "悬疑灵异"},
    {"id": "504", "name": "抗战谍战"},
    {"id": "746", "name": "游戏体育"},
    {"id": "718", "name": "动漫衍生"},
    {"id": "1016", "name": "男频衍生"},
]

DEFAULT_FANQIE_FEMALE_CATS = [
    {"id": "267", "name": "现言脑洞"},
    {"id": "246", "name": "宫斗宅斗"},
    {"id": "253", "name": "古言脑洞"},
    {"id": "248", "name": "玄幻言情"},
    {"id": "749", "name": "青春甜宠"},
    {"id": "748", "name": "豪门总裁"},
    {"id": "750", "name": "职场婚恋"},
    {"id": "539", "name": "悬疑脑洞"},
    {"id": "8", "name": "科幻末世"},
]

DEFAULT_FANQIE_GROUPS = [
    {"key": "male_read", "label": "男频阅读榜", "gender": "1", "rtype": "2", "categories": DEFAULT_FANQIE_MALE_CATS},
    {"key": "male_new", "label": "男频新书榜", "gender": "1", "rtype": "1", "categories": DEFAULT_FANQIE_MALE_CATS},
    {"key": "female_read", "label": "女频阅读榜", "gender": "0", "rtype": "2", "categories": DEFAULT_FANQIE_FEMALE_CATS},
    {"key": "female_new", "label": "女频新书榜", "gender": "0", "rtype": "1", "categories": DEFAULT_FANQIE_FEMALE_CATS},
]

DEFAULT_QIDIAN_BOARDS = [
    {"id": "qidian_yuepiao", "name": "月票榜", "url": f"{_QD_BASE}/rank/yuepiao/", "group": "hot"},
    {"id": "qidian_hotsales", "name": "畅销榜", "url": f"{_QD_BASE}/rank/hotsales/", "group": "hot"},
    {"id": "qidian_readindex", "name": "阅读指数榜", "url": f"{_QD_BASE}/rank/readindex/", "group": "hot"},
    {"id": "qidian_recom", "name": "推荐票榜", "url": f"{_QD_BASE}/rank/recom/", "group": "hot"},
    {"id": "qidian_collect", "name": "收藏榜", "url": f"{_QD_BASE}/rank/collect/", "group": "hot"},
    {"id": "qidian_sign_new", "name": "签约作家新书榜", "url": f"{_QD_BASE}/rank/signnewbook/", "group": "new"},
    {"id": "qidian_pub_new", "name": "公众作者新书榜", "url": f"{_QD_BASE}/rank/pubnewbook/", "group": "new"},
]

_CATEGORIES_CACHE_KEY = "trend_categories_cache"


def get_platform_categories() -> Dict[str, Any]:
    with db_session() as conn:
        row = conn.execute("SELECT value FROM settings WHERE key = ?", (_CATEGORIES_CACHE_KEY,)).fetchone()
    if row and row["value"]:
        try:
            cached = json.loads(row["value"])
            if isinstance(cached, dict) and cached.get("fanqie_groups") and cached.get("qidian_boards"):
                return cached
        except Exception:
            pass
    return {
        "fanqie_groups": DEFAULT_FANQIE_GROUPS,
        "qidian_boards": DEFAULT_QIDIAN_BOARDS,
        "updated_at": "",
        "source": "builtin",
    }


async def sync_platform_categories(platform: str = "all") -> Dict[str, Any]:
    """Scrape live sidebar categories from Fanqie & Qidian rank pages via headless browser and persist to SQLite."""
    current = get_platform_categories()
    fanqie_groups = json.loads(json.dumps(current["fanqie_groups"]))
    qidian_boards = json.loads(json.dumps(current["qidian_boards"]))
    synced_counts = {"fanqie": 0, "qidian": 0}

    if platform in ("all", "fanqie") and find_local_browser():
        try:
            resp = await browser_dump_dom(
                f"{_FQ_BASE}/rank/1_2_1141",
                timeout_sec=16.0,
                virtual_time_budget_ms=8000,
                ready_js=_FANQIE_READY_JS,
            )
            soup = BeautifulSoup(resp.get("body") or "", "html.parser")
            discovered: Dict[Tuple[str, str], List[Dict[str, str]]] = {}
            seen_per_pair: Dict[Tuple[str, str], set] = {}
            for a in soup.select("a[href*='/rank/']"):
                href = str(a.get("href") or "")
                m = re.search(r"/rank/([01])_([12])_(\d+)", href)
                if not m:
                    continue
                gender, rtype, cid = m.group(1), m.group(2), m.group(3)
                cname = decode_fanqie_checked(a.get_text(strip=True), html=resp.get("body") or "", context="rank")
                if not cname or len(cname) > 16 or cid in ("1", "2"):
                    continue
                pair = (gender, rtype)
                seen_per_pair.setdefault(pair, set())
                if cid in seen_per_pair[pair]:
                    continue
                seen_per_pair[pair].add(cid)
                discovered.setdefault(pair, []).append({"id": cid, "name": cname})
                synced_counts["fanqie"] += 1

            for grp in fanqie_groups:
                pair = (grp["gender"], grp["rtype"])
                if pair in discovered and len(discovered[pair]) >= 3:
                    existing_ids = {c["id"] for c in discovered[pair]}
                    merged = list(discovered[pair])
                    for old_c in grp["categories"]:
                        if old_c["id"] not in existing_ids:
                            merged.append(old_c)
                    grp["categories"] = merged
        except Exception as exc:
            logger.warning("Fanqie category sync failed: %s", exc)

    if platform in ("all", "qidian") and find_local_browser():
        try:
            resp = await browser_dump_dom(
                f"{_QD_BASE}/rank/yuepiao/",
                timeout_sec=16.0,
                virtual_time_budget_ms=8000,
                ready_js=_QIDIAN_READY_JS,
            )
            soup = BeautifulSoup(resp.get("body") or "", "html.parser")
            existing_urls = {b["url"].rstrip("/") for b in qidian_boards}
            for a in soup.select("a[href*='/rank/']"):
                href = str(a.get("href") or "").strip()
                m = re.search(r"/rank/([a-zA-Z0-9]+)/?$", href)
                if not m:
                    continue
                slug = m.group(1).lower()
                if slug in ("", "index", "all"):
                    continue
                bname = a.get_text(strip=True)
                if not bname or len(bname) < 2 or len(bname) > 14 or "榜" not in bname:
                    continue
                full_url = f"{_QD_BASE}/rank/{slug}/"
                if full_url.rstrip("/") not in existing_urls:
                    existing_urls.add(full_url.rstrip("/"))
                    qidian_boards.append(
                        {
                            "id": f"qidian_{slug}",
                            "name": bname,
                            "url": full_url,
                            "group": "new" if "新书" in bname else "hot",
                        }
                    )
                    synced_counts["qidian"] += 1
        except Exception as exc:
            logger.warning("Qidian category sync failed: %s", exc)

    now = datetime.now().isoformat(timespec="seconds")
    payload = {
        "fanqie_groups": fanqie_groups,
        "qidian_boards": qidian_boards,
        "updated_at": now,
        "source": "cloud_sync" if (synced_counts["fanqie"] or synced_counts["qidian"]) else current.get("source", "builtin"),
        "synced_counts": synced_counts,
    }
    with db_session() as conn:
        conn.execute(
            "INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            (_CATEGORIES_CACHE_KEY, json.dumps(payload, ensure_ascii=False)),
        )
    return payload


async def maybe_sync_categories_daily() -> None:
    """Run sync_platform_categories if cache is missing or older than 24 hours."""
    cached = get_platform_categories()
    updated_at = cached.get("updated_at") or ""
    if updated_at:
        try:
            last_dt = datetime.fromisoformat(updated_at)
            if (datetime.now() - last_dt).total_seconds() < 24 * 3600:
                return
        except Exception:
            pass
    await sync_platform_categories("all")
