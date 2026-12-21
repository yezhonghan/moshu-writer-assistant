"""Shared URL, image, metric, and platform helpers for rank crawlers & parsers."""

import re
from typing import Any, Dict, List, Optional
from urllib.parse import parse_qsl, quote, unquote, urlencode, urlparse, urlunparse

_QD_BASE = "https://" + "www.qidian.com"
_FQ_BASE = "https://" + "fanqienovel.com"

_PLACEHOLDER_TITLES = {
    "书名",
    "小说名",
    "作品名",
    "标题",
    "未知",
    "暂无",
    "测试书名",
}

_PLACEHOLDER_COVER_HINTS = (
    "default",
    "loading",
    "placeholder",
    "bytednsdoc",
    "lf-cdn",
    "eden-cn",
    "douyinstatic",
    "bytescm",
    "bytegoofy",
    "reading-fe",
    "pstatp.com/obj/",
    "cover_default",
    "book-cover-default",
    "novel-default",
    "web_default",
    "blank",
    "empty",
    ".svg",
)


def detect_platform(url: str, source_name: str = "") -> str:
    combined = f"{url} {source_name}".lower()
    if "qidian" in combined or "起点" in combined:
        return "qidian"
    if "fanqie" in combined or "fqnovel" in combined or "番茄" in combined:
        return "fanqie"
    return "custom"


def _normalize_title(title: str) -> str:
    return re.sub(r"[《》【】\[\]\s：:·\-—_]+", "", title or "").strip().lower()


def _is_placeholder_cover_url(url: str) -> bool:
    u = (url or "").strip().lower()
    if not u:
        return True
    if u.startswith("data:"):
        return True
    return any(h in u for h in _PLACEHOLDER_COVER_HINTS)


def _normalize_img_url(src: str) -> str:
    s = (src or "").strip().replace("\\u002F", "/").replace("\\/", "/")
    if not s or s.startswith("data:"):
        return ""
    if s.startswith("//"):
        s = "https:" + s
    if not (s.startswith("http://") or s.startswith("https://")):
        return ""
    if _is_placeholder_cover_url(s):
        return ""
    return s


def _extract_fanqie_cover_map(html: str) -> Dict[str, str]:
    """Extract book_id -> real cover URL from inline JSON/SSR scripts in Fanqie HTML."""
    cover_map: Dict[str, str] = {}
    if not html:
        return cover_map
    for m in re.finditer(
        r'"(?:bookId|book_id)"\s*:\s*"?(\d{8,24})"?[^\{\}]{0,800}"(?:thumbUri|thumb_uri|thumbUrl|thumb_url|coverUrl|cover)"\s*:\s*"([^"]+)"',
        html,
    ):
        bid, raw_u = m.group(1), m.group(2)
        u = _normalize_img_url(raw_u)
        if u and bid not in cover_map:
            cover_map[bid] = u
    for m in re.finditer(
        r'"(?:thumbUri|thumb_uri|thumbUrl|thumb_url|coverUrl|cover)"\s*:\s*"([^"]+)"[^\{\}]{0,800}"(?:bookId|book_id)"\s*:\s*"?(\d{8,24})"?',
        html,
    ):
        raw_u, bid = m.group(1), m.group(2)
        u = _normalize_img_url(raw_u)
        if u and bid not in cover_map:
            cover_map[bid] = u
    return cover_map


def _is_placeholder_item(item: Dict[str, Any]) -> bool:
    title = str(item.get("title") or "").strip().strip("《》")
    if not title or len(title) < 1 or title in _PLACEHOLDER_TITLES:
        return True
    syn = str(item.get("synopsis") or "")
    if "简介或核心卖点" in syn or "80字内" in syn:
        return True
    if title.startswith("书名") and str(item.get("author") or "").strip() in ("", "作者"):
        return True
    return False


_INLINE_HIGHLIGHT_TAG_RE = re.compile(r"</?(?:em|span|b|strong|mark|cite|font)\b[^>]*>", re.IGNORECASE)


def _strip_inline_highlight_tags(raw: Any) -> str:
    return _INLINE_HIGHLIGHT_TAG_RE.sub("", str(raw or ""))


def _is_search_url(url: str) -> bool:
    low = (url or "").lower()
    return "/so/" in low or "/search/" in low


def _build_qidian_mobile_fallback_url(url: str) -> str:
    if "www.qidian.com/rank/" in url:
        return url.replace("www.qidian.com", "m.qidian.com")
    m = re.search(r"qidian\.com/so/([^/?#]+?)(?:\.html)?(?:[?#]|$)", url, re.IGNORECASE)
    if m:
        kw = unquote(m.group(1)).strip()
        if kw:
            return f"https://m.qidian.com/search?kw={quote(kw)}"
    return ""


def _extract_search_keyword(url: str, platform: str) -> str:
    if platform == "qidian":
        m = re.search(r"/so/([^/?#]+?)(?:\.html)?(?:[?#]|$)", url, re.IGNORECASE)
        if m:
            return unquote(m.group(1)).strip()
    elif platform == "fanqie":
        m = re.search(r"/search/([^/?#]+)(?:[?#]|$)", url, re.IGNORECASE)
        if m:
            return unquote(m.group(1)).strip()
    return ""


def _update_url_query(url: str, updates: Dict[str, Optional[str]]) -> str:
    parsed = urlparse(url)
    pairs = [(k, v) for k, v in parse_qsl(parsed.query, keep_blank_values=False) if k not in updates]
    for k, v in updates.items():
        if v is not None and str(v).strip() != "":
            pairs.append((k, str(v).strip()))
    new_query = urlencode(pairs, doseq=True)
    return urlunparse((parsed.scheme, parsed.netloc, parsed.path, parsed.params, new_query, ""))


def _format_cn_count(val: Any, suffix: str = "") -> str:
    raw = str(val or "").strip()
    if not raw:
        return ""
    if "万" in raw or "亿" in raw:
        return raw if (not suffix or raw.endswith(suffix)) else f"{raw}{suffix}"
    try:
        num = float(raw)
        if num <= 0:
            return ""
        if num >= 10000:
            return f"{num / 10000:.1f}万{suffix}"
        return f"{int(num)}{suffix}"
    except Exception:
        return raw if (not suffix or raw.endswith(suffix)) else f"{raw}{suffix}"


def _parse_cn_int_metric(val: Any) -> int:
    if val is None or isinstance(val, bool):
        return 0
    if isinstance(val, (int, float)):
        return max(0, int(round(val)))
    s = str(val).replace(",", "").strip()
    if not s:
        return 0
    m = re.search(r"(\d+(?:\.\d+)?)\s*([万亿wWkK]?)", s)
    if not m:
        return 0
    num = float(m.group(1))
    unit = m.group(2).lower()
    if unit in ("万", "w"):
        num *= 10000
    elif unit == "亿":
        num *= 100000000
    elif unit == "k":
        num *= 1000
    return max(0, int(round(num)))


def _parse_float_metric(val: Any) -> float:
    if val is None or isinstance(val, bool):
        return 0.0
    if isinstance(val, (int, float)):
        return round(float(val), 2)
    m = re.search(r"(\d+(?:\.\d+)?)", str(val or ""))
    return round(float(m.group(1)), 2) if m else 0.0

