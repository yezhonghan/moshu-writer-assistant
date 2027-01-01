"""Fanqie Book Drought Square (番茄书荒广场) polling, aggregation, trend history & cloud sync service.

Polls Fanqie's bookmall cell/change endpoint every minute in the background, extracts
book-drought discussion topics (title, description, post count, saved-readers count,
heat metrics, share URL), deduplicates & aggregates by topic_id, persists time-series
snapshots for trend analysis, and automatically backs up to configured Object Storage.
"""

from __future__ import annotations

import ast
import asyncio
from datetime import datetime
import gzip
import hashlib
import html as html_lib
import json
import logging
import re
import sys
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import unquote

from ..database import db_session
from .fanqie_font_decoder import decode_fanqie_checked
from .llm_service import chat_completion, load_settings
from .object_storage_service import download_object, download_object_conditional, upload_object
from .sync_codec import CONTENT_TYPE_BY_CODEC, compute_canonical_content_hash, pack_payload, unpack_payload
_ORIG_DL = download_object
from .outbound_service import sanitized_fetch

logger = logging.getLogger(__name__)

DEFAULT_DROUGHT_SOURCE_URL = (
    "https://api5-normal-sinfonlinea.fqnovel.com/reading/bookapi/bookmall/cell/change/v1"
    "?cell_id=6914906572011339784&aid=1967"
)
DROUGHT_TOPIC_URL_TEMPLATE = (
    "https://reading.snssdk.com/wap/topic-share.html"
    "?topic_id={topic_id}&book_id=11111&offset=0&count=10&sort=smart_hot&service_id=6&session_id=0&aid=1967"
)
DROUGHT_CLOUD_OBJECT_KEY = "moshu_writer_drought_topics.json.gz"
DEFAULT_POLL_INTERVAL_SEC = 60

_DROUGHT_FETCH_LOCK: Optional[asyncio.Lock] = None
_DROUGHT_LOOP_ID: Optional[int] = None

_RUNTIME_STATUS: Dict[str, Any] = {
    "scheduler_active": False,
    "last_fetch_at": "",
    "last_fetch_ok": True,
    "last_fetch_count": 0,
    "last_new_count": 0,
    "last_updated_count": 0,
    "last_error": "",
    "last_raw_preview": "",
    "total_polls": 0,
    "last_cloud_sync_at": "",
    "last_cloud_sync_status": "",
}


def _get_fetch_lock() -> asyncio.Lock:
    global _DROUGHT_FETCH_LOCK, _DROUGHT_LOOP_ID
    cur_loop = id(asyncio.get_running_loop())
    if _DROUGHT_FETCH_LOCK is None or _DROUGHT_LOOP_ID != cur_loop:
        _DROUGHT_FETCH_LOCK = asyncio.Lock()
        _DROUGHT_LOOP_ID = cur_loop
    return _DROUGHT_FETCH_LOCK


def get_drought_config() -> Dict[str, Any]:
    with db_session() as conn:
        rows = conn.execute(
            "SELECT key, value FROM settings WHERE key IN ('drought_auto_enabled', 'drought_source_url', 'drought_interval_sec', 'drought_last_cloud_sync_at', 'drought_last_cloud_sync_status')"
        ).fetchall()
    kv = {r["key"]: r["value"] for r in rows}
    enabled = str(kv.get("drought_auto_enabled", "true")).strip().lower() != "false"
    source_url = (kv.get("drought_source_url") or "").strip() or DEFAULT_DROUGHT_SOURCE_URL
    try:
        interval = max(30, min(3600, int(kv.get("drought_interval_sec") or DEFAULT_POLL_INTERVAL_SEC)))
    except Exception:
        interval = DEFAULT_POLL_INTERVAL_SEC
    return {
        "enabled": enabled,
        "source_url": source_url,
        "interval_sec": interval,
        "last_cloud_sync_at": kv.get("drought_last_cloud_sync_at") or _RUNTIME_STATUS.get("last_cloud_sync_at") or "",
        "last_cloud_sync_status": kv.get("drought_last_cloud_sync_status")
        or _RUNTIME_STATUS.get("last_cloud_sync_status")
        or "",
    }


def update_drought_config(
    *,
    enabled: Optional[bool] = None,
    source_url: Optional[str] = None,
    interval_sec: Optional[int] = None,
) -> Dict[str, Any]:
    updates: List[Tuple[str, str]] = []
    if enabled is not None:
        updates.append(("drought_auto_enabled", "true" if enabled else "false"))
    if source_url is not None:
        clean_u = source_url.strip() or DEFAULT_DROUGHT_SOURCE_URL
        updates.append(("drought_source_url", clean_u))
    if interval_sec is not None:
        clamped = max(30, min(3600, int(interval_sec)))
        updates.append(("drought_interval_sec", str(clamped)))
    if updates:
        with db_session() as conn:
            for k, v in updates:
                conn.execute(
                    "INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    (k, v),
                )
    return get_drought_config()


def _save_cloud_sync_meta(sync_at: str, status_text: str) -> None:
    _RUNTIME_STATUS["last_cloud_sync_at"] = sync_at
    _RUNTIME_STATUS["last_cloud_sync_status"] = status_text
    try:
        with db_session() as conn:
            for k, v in (
                ("drought_last_cloud_sync_at", sync_at),
                ("drought_last_cloud_sync_status", status_text),
            ):
                conn.execute(
                    "INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    (k, v),
                )
    except Exception:
        pass


def _decode_text(raw: Any) -> str:
    s = str(raw or "").strip()
    if not s:
        return ""
    s = re.sub(r"</?(?:em|span|b|strong|mark|cite|font)\b[^>]*>", "", s, flags=re.IGNORECASE)
    return decode_fanqie_checked(s, context="rank").strip()


def _parse_cn_number(val: Any) -> int:
    if val is None or isinstance(val, bool):
        return 0
    if isinstance(val, (int, float)):
        return max(0, int(round(val)))
    s = _decode_text(val).replace(",", "").replace("+", "").strip()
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


def _format_count(n: int, suffix: str = "") -> str:
    if n <= 0:
        return ""
    if n >= 100000000:
        return f"{n / 100000000:.2f}亿{suffix}"
    if n >= 10000:
        return f"{n / 10000:.1f}万{suffix}"
    return f"{n}{suffix}"


def _build_topic_share_url(topic_id: str, existing_url: str = "") -> str:
    u = (existing_url or "").strip()
    if u.startswith(("http://", "https://")) and "topic" in u.lower():
        return u
    clean_id = re.sub(r"[^0-9A-Za-z_\-]", "", str(topic_id or ""))
    if clean_id:
        return DROUGHT_TOPIC_URL_TEMPLATE.format(topic_id=clean_id)
    return ""


def _try_parse_json_str(val: Any) -> Any:
    if not isinstance(val, str):
        return None
    s = val.strip()
    if len(s) < 2 or s[0] not in ("{", "["):
        return None
    try:
        return json.loads(s)
    except Exception:
        pass
    # Handle Python dict/list repr strings (e.g. `{'topic_title': '...', 'topic_content': '...'}`)
    if s[0] == "{" and ("'" in s or ": " in s):
        try:
            parsed = ast.literal_eval(s)
            if isinstance(parsed, (dict, list)):
                return parsed
        except Exception:
            pass
    return None


def _strip_html_to_plain_text(raw: str) -> str:
    if not raw:
        return ""
    s = str(raw)
    s = re.sub(r"<\s*br\s*/?\s*>", "\n", s, flags=re.IGNORECASE)
    s = re.sub(r"</\s*(?:p|div|li|h[1-6])\s*>", "\n", s, flags=re.IGNORECASE)
    s = re.sub(r"<[^>]+>", "", s)
    s = html_lib.unescape(s)
    s = s.replace("\xa0", " ").replace("\u200b", "")
    lines = [re.sub(r"[ \t]+", " ", ln).strip() for ln in s.splitlines()]
    cleaned = "\n".join(ln for ln in lines if ln)
    return _decode_text(cleaned).strip()


def _extract_drought_rich_fields(raw_val: Any) -> Tuple[str, str, str]:
    """Extract `(full_title, clean_plain_desc, cover_url)` from raw string/dict/skeleton-JSON fields."""
    if raw_val is None:
        return "", "", ""
    obj: Any = raw_val
    if isinstance(raw_val, str):
        s = raw_val.strip()
        if not s:
            return "", "", ""
        parsed = _try_parse_json_str(s)
        if parsed is not None:
            obj = parsed
        elif s.startswith("{'") or s.startswith('{"'):
            # Truncated dict repr (e.g. saved at 600 chars) — extract fields via regex safely
            r_title = ""
            r_desc = ""
            r_cover = ""
            m_t = re.search(r"""['"]topic_title['"]\s*:\s*['"]([^'"]+)['"]""", s)
            if m_t:
                r_title = _decode_text(m_t.group(1)).strip()
            m_c = re.search(r"""['"]topic_cover['"]\s*:\s*['"](https?://[^'"]+)['"]""", s)
            if m_c:
                r_cover = m_c.group(1).strip()
            m_sk = re.search(r"""\\?["']data\\?["']\s*:\s*\\?["']([\s\S]*?)\\?["']\s*(?:,|})""", s)
            if m_sk:
                r_desc = _strip_html_to_plain_text(m_sk.group(1).replace('\\"', '"').replace("\\'", "'"))
            elif "topic_content" in s:
                m_html = re.search(r"(<(?:div|p)[\s\S]*)", s, re.IGNORECASE)
                if m_html:
                    r_desc = _strip_html_to_plain_text(m_html.group(1).split("', '")[0].split('", "')[0])
            return r_title, r_desc, r_cover
        else:
            if s.startswith(("http://", "https://", "dragon")):
                return "", "", ""
            return "", _strip_html_to_plain_text(s), ""

    if isinstance(obj, dict):
        out_title = ""
        out_desc = ""
        out_cover = ""
        for tk in ("topic_title", "topic_name", "title", "name"):
            tv = obj.get(tk)
            if isinstance(tv, str) and tv.strip() and not tv.strip().startswith(("http://", "https://", "dragon", "{")):
                out_title = _decode_text(tv).strip()
                break
        for ck in ("topic_cover", "cover_url", "cover", "thumb_url", "image_url", "pic_url"):
            cv = obj.get(ck)
            if isinstance(cv, str) and cv.strip().startswith(("http://", "https://", "//")):
                out_cover = ("https:" + cv.strip()) if cv.strip().startswith("//") else cv.strip()
                break
        # Handle Fanqie skeleton rich-text container: `{"materials":[],"skeleton":{"data":"<div><p>...</p></div>","type":"html"}}`
        if isinstance(obj.get("skeleton"), dict):
            sk_data = obj["skeleton"].get("data")
            if isinstance(sk_data, str) and sk_data.strip():
                out_desc = _strip_html_to_plain_text(sk_data)
        if not out_desc:
            for dk in ("topic_content", "topic_desc", "description", "desc", "intro", "summary", "content", "abstract", "data"):
                dv = obj.get(dk)
                if dv in (None, "", [], {}):
                    continue
                sub_t, sub_d, sub_c = _extract_drought_rich_fields(dv)
                if sub_t and not out_title:
                    out_title = sub_t
                if sub_c and not out_cover:
                    out_cover = sub_c
                if sub_d and sub_d != out_title:
                    out_desc = sub_d
                    break
        return out_title, out_desc, out_cover

    return "", "", ""


def _clean_count_display(raw_text: str, count: int, kind: str) -> str:
    """Return clean unit-only metric label without redundant prefixes like `拯救 拯救 ...`."""
    if count <= 0:
        return ""
    if kind == "saved":
        return _format_count(count, "人")
    if kind == "posts":
        return _format_count(count, "篇")
    return _format_count(count)


def _extract_topic_id_from_dict(d: Dict[str, Any], deep_text: str = "") -> str:
    for key in (
        "topic_id",
        "topicId",
        "forum_id",
        "forumId",
        "forum_topic_id",
        "discussion_id",
        "square_topic_id",
        "post_topic_id",
        "circle_id",
        "group_id",
        "tag_id",
    ):
        v = d.get(key)
        if v is not None and str(v).strip() and str(v).strip() != "0":
            return str(v).strip()

    # Check schema / link / jump_url fields (and deep_text) for topic_id=xxxx (supports URL-encoded topic_id%3D...)
    def _scan_topic_id(raw_s: str) -> str:
        if not raw_s:
            return ""
        candidates = [raw_s]
        try:
            u1 = unquote(raw_s)
            if u1 != raw_s:
                candidates.append(u1)
                u2 = unquote(u1)
                if u2 != u1:
                    candidates.append(u2)
        except Exception:
            pass
        for s in candidates:
            m = re.search(r"topic_id[=:](\d{6,24})", s, re.IGNORECASE)
            if m:
                return m.group(1)
        return ""

    for key in ("schema", "schema_url", "jump_schema", "jump_url", "action_url", "url", "link", "share_url", "detail_url", "open_url", "web_url", "h5_url"):
        found_id = _scan_topic_id(str(d.get(key) or ""))
        if found_id:
            return found_id
    if deep_text:
        found_id = _scan_topic_id(deep_text)
        if found_id:
            return found_id

    # Generic id when object clearly represents a topic/discussion card
    raw_id = d.get("id") or d.get("item_id") or d.get("entity_id") or d.get("cell_item_id")
    if raw_id is not None and str(raw_id).strip() and str(raw_id).strip() != "0":
        id_s = str(raw_id).strip()
        topic_hints = (
            "topic_name",
            "topic_title",
            "topic_desc",
            "topic_content",
            "post_count",
            "posts_count",
            "post_num",
            "save_count",
            "saved_count",
            "help_count",
            "rescue_count",
            "solve_count",
            "discuss_count",
            "participate_count",
            "feed_count",
            "sub_info",
            "rank_score",
        )
        if any(k in d for k in topic_hints):
            return id_s
        joined = deep_text or " ".join(
            str(d.get(k) or "") for k in ("title", "name", "desc", "sub_title", "description", "text", "content", "schema")
        )
        if any(tok in joined for tok in ("书荒", "帖子", "topic_id", "话题", "推书", "求书", "拯救")):
            return id_s
    return ""


def _collect_all_strings(obj: Any, out: List[str], limit: int = 80) -> None:
    if len(out) >= limit:
        return
    if isinstance(obj, str):
        s = obj.strip()
        if s:
            nested = _try_parse_json_str(s)
            if nested is not None:
                _collect_all_strings(nested, out, limit)
            else:
                out.append(_decode_text(s))
    elif isinstance(obj, dict):
        for v in obj.values():
            _collect_all_strings(v, out, limit)
            if len(out) >= limit:
                break
    elif isinstance(obj, list):
        for elem in obj[:15]:
            _collect_all_strings(elem, out, limit)
            if len(out) >= limit:
                break


def _parse_ts_int(val: Any) -> int:
    if val is None or isinstance(val, bool):
        return 0
    if isinstance(val, (int, float)):
        n = int(val)
        return n // 1000 if n > 10**12 else (n if n >= 10**9 else 0)
    s = str(val).strip()
    if not s:
        return 0
    try:
        n = int(float(s))
        return n // 1000 if n > 10**12 else (n if n >= 10**9 else 0)
    except Exception:
        pass
    try:
        return int(datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp())
    except Exception:
        return 0


def _normalize_topic_gender(raw_gender_text: Any, raw_gender_code: Any = None) -> str:
    txt = str(raw_gender_text or "").strip()
    if "男" in txt:
        return "男频"
    if "女" in txt:
        return "女频"
    if txt in ("通用", "综合", "全部"):
        return "通用"
    code = str(raw_gender_code).strip() if raw_gender_code is not None else ""
    if code == "1":
        return "男频"
    if code == "0" and txt:
        return "女频"
    return ""


def _extract_single_topic_candidate(d: Dict[str, Any], *, from_cell_data: bool = False) -> Optional[Dict[str, Any]]:
    # Flatten nested topic/wrapper objects (both dicts and single-item lists like `topic_data[0]`, `topic_desc`, `review_feature`)
    merged: Dict[str, Any] = dict(d)
    for sub_k in (
        "topic_data",
        "topic_desc",
        "topicDesc",
        "topic_info",
        "topic",
        "forum_data",
        "forum_info",
        "forum_topic",
        "post_data",
        "cell_item",
        "cell_info",
        "item_info",
        "detail",
        "raw_data",
        "extra_data",
        "extra",
        "extra_info",
        "stat",
        "stats",
        "counter",
        "display_info",
    ):
        sub_v = d.get(sub_k)
        if isinstance(sub_v, str):
            sub_v = _try_parse_json_str(sub_v)
        if isinstance(sub_v, list) and sub_v and isinstance(sub_v[0], dict):
            sub_v = sub_v[0]
        if isinstance(sub_v, dict):
            for k, v in sub_v.items():
                if k not in merged or merged[k] in (None, "", 0):
                    merged[k] = v

    # Flatten nested `review_feature` (lives inside `topic_desc` in live Fanqie cell/change payload)
    rf = merged.get("review_feature")
    if isinstance(rf, str):
        rf = _try_parse_json_str(rf)
    if isinstance(rf, dict):
        for k, v in rf.items():
            if k not in merged or merged[k] in (None, "", 0):
                merged[k] = v

    all_strs: List[str] = []
    _collect_all_strings(merged, all_strs, limit=60)
    joined_text = " ".join(all_strs)

    # Reject pure book objects (unless they explicitly carry a topic_id or drought/topic signals)
    decoded_joined = joined_text
    try:
        decoded_joined = unquote(unquote(joined_text))
    except Exception:
        pass
    has_explicit_topic_id = any(
        merged.get(k) not in (None, "", 0, "0")
        for k in ("topic_id", "topicId", "forum_id", "forumId", "forum_topic_id", "square_topic_id")
    ) or bool(re.search(r"topic_id[=:]\d{6,24}", decoded_joined))
    if not has_explicit_topic_id and merged.get("book_id") and merged.get("book_name") and not any(
        k in merged
        for k in ("post_count", "posts_count", "post_num", "save_count", "saved_count", "help_count", "rescue_count", "discuss_count")
    ) and not any(tok in joined_text for tok in ("书荒", "拯救", "篇帖", "条帖", "个帖", "帖子")):
        return None

    topic_id = _extract_topic_id_from_dict(merged, deep_text=joined_text)
    title = ""
    topic_cover = ""
    for tk in (
        "topic_name",
        "topicTitle",
        "topic_title",
        "forum_name",
        "main_title",
        "cell_name",
        "title",
        "name",
        "subject",
        "tag_name",
        "question",
    ):
        raw_tv = merged.get(tk)
        if isinstance(raw_tv, str):
            cand = _decode_text(raw_tv)
            if cand and len(cand) >= 2 and not cand.startswith(("http://", "https://", "dragon", "{", "[")):
                title = cand
                break
    if not title and from_cell_data:
        for tk in ("content", "text", "desc", "sub_title"):
            raw_tv = merged.get(tk)
            if isinstance(raw_tv, str):
                cand = _decode_text(raw_tv)
                if cand and 2 <= len(cand) <= 80 and not cand.startswith(("http://", "https://", "dragon", "{", "[")):
                    title = cand
                    break

    description = ""
    for ck in ("topic_cover", "cover_url", "cover", "thumb_url", "image_url"):
        cv = merged.get(ck)
        if isinstance(cv, str) and cv.strip().startswith(("http://", "https://", "//")):
            topic_cover = ("https:" + cv.strip()) if cv.strip().startswith("//") else cv.strip()
            break

    for dk in (
        "pure_content",
        "topic_content",
        "topic_desc",
        "topicDesc",
        "description",
        "desc",
        "intro",
        "summary",
        "content",
        "abstract",
        "guide_text",
        "sub_title",
        "subtitle",
        "sub_info",
    ):
        raw_dv = merged.get(dk)
        if raw_dv in (None, "", [], {}):
            continue
        rich_t, rich_d, rich_c = _extract_drought_rich_fields(raw_dv)
        if rich_c and not topic_cover:
            topic_cover = rich_c
        if rich_t and (not title or title.endswith(("...", "…")) or len(rich_t) > len(title)):
            title = rich_t
        if rich_d and rich_d != title:
            description = rich_d
            break

    if not title:
        return None

    # 1. Post count
    post_count = 0
    post_count_text = ""
    for pk in (
        "post_count",
        "posts_count",
        "topic_post_count",
        "feed_count",
        "feed_num",
        "discuss_count",
        "discuss_num",
        "comment_count",
        "article_count",
        "total_post_count",
        "post_num",
        "reply_count",
        "reply_num",
        "book_count",
        "recommend_count",
    ):
        if merged.get(pk) not in (None, ""):
            val = _parse_cn_number(merged.get(pk))
            if val > 0:
                post_count = val
                raw_s = _decode_text(merged.get(pk))
                post_count_text = raw_s if any(c in raw_s for c in ("万", "亿", "帖", "条", "篇")) else _format_count(val)
                break
    if post_count == 0:
        m_post = re.search(
            r"(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*(?:篇|条|个)?\s*(?:帖子|贴子|回复|讨论|推书|参与讨论|人讨论)",
            joined_text,
        )
        if m_post:
            post_count = _parse_cn_number(m_post.group(1))
            post_count_text = re.sub(r"\s+", "", m_post.group(0))

    # 2. Saved book-drought readers count ("拯救了多少人的书荒")
    saved_count = 0
    saved_count_text = ""
    exact_saved = False
    for sk in (
        "read_book_count",
        "save_count",
        "saved_count",
        "save_num",
        "save_book_drought_count",
        "book_drought_save_count",
        "help_count",
        "help_num",
        "rescue_count",
        "rescue_num",
        "solve_count",
        "solve_num",
        "helped_user_count",
        "save_user_count",
        "benefit_user_count",
        "participate_count",
        "participate_num",
        "join_count",
        "member_count",
        "user_count",
        "follow_count",
    ):
        if merged.get(sk) not in (None, ""):
            val = _parse_cn_number(merged.get(sk))
            if val > 0:
                saved_count = val
                exact_saved = sk in ("read_book_count", "save_count", "saved_count", "save_book_drought_count")
                saved_count_text = _format_count(val, "人")
                break
    m_save = re.search(
        r"(?:已?拯救了?|帮|解决|缓解)\s*(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*(?:位|个)?人?(?:的)?(?:书荒)?",
        joined_text,
    )
    if m_save and (not exact_saved or saved_count <= 0):
        parsed_save = _parse_cn_number(m_save.group(1))
        if parsed_save > 0:
            saved_count = parsed_save
            saved_count_text = _format_count(parsed_save, "人")
    elif saved_count > 0:
        saved_count_text = _format_count(saved_count, "人")

    # 3. Heat & extra metrics
    heat_score = 0.0
    heat_text = ""
    for hk in (
        "heat",
        "heat_score",
        "hot_score",
        "hot_value",
        "hot_num",
        "popularity",
        "topic_hot",
        "heat_value",
        "rank_score",
        "read_count",
        "view_count",
        "browse_count",
        "click_count",
        "exposure_count",
        "show_count",
    ):
        if merged.get(hk) not in (None, ""):
            val = _parse_cn_number(merged.get(hk))
            if val > 0:
                heat_score = float(val)
                raw_s = _decode_text(merged.get(hk))
                heat_text = raw_s if any(c in raw_s for c in ("万", "亿", "热度", "人气")) else _format_count(val)
                break
    if heat_score <= 0:
        m_heat = re.search(
            r"(?:热度|人气|围观|浏览)\s*[:：]?\s*(\d+(?:\.\d+)?\s*[万亿wWkK]?)|(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*(?:热度|人气|人在看|人围观|次浏览)",
            joined_text,
        )
        if m_heat:
            num_tok = m_heat.group(1) or m_heat.group(2) or ""
            hv = _parse_cn_number(num_tok)
            if hv > 0:
                heat_score = float(hv)
                heat_text = _format_count(hv)

    extra_metrics: Dict[str, Any] = {}
    for ek in (
        "read_count",
        "view_count",
        "browse_count",
        "visit_count",
        "show_pv",
        "like_count",
        "digg_count",
        "follow_count",
        "forwarded_count",
        "participate_count",
        "join_count",
        "user_count",
        "book_count",
        "comment_count",
        "share_count",
        "score",
        "hot_score",
        "heat",
        "rank_score",
        "sub_info",
        "category",
        "tag",
        "tags",
    ):
        if merged.get(ek) not in (None, "", [], {}):
            ev = merged.get(ek)
            if isinstance(ev, (int, float)):
                extra_metrics[ek] = ev
            elif isinstance(ev, str):
                extra_metrics[ek] = _decode_text(ev)[:120]
            elif isinstance(ev, list):
                extra_metrics[ek] = [_decode_text(x)[:40] for x in ev[:8] if str(x or "").strip()]

    # Live-audited official multi-window demand & quality signals from `topic_desc` + `review_feature`
    salvation_7d = _parse_cn_number(merged.get("salvation_count_7d"))
    pv_1d = _parse_cn_number(merged.get("show_pv_1d"))
    pv_2d = _parse_cn_number(merged.get("show_pv_2d"))
    pv_7d = _parse_cn_number(merged.get("show_pv_7d"))
    pv_14d = _parse_cn_number(merged.get("show_pv_14d"))
    with_book_cnt = _parse_cn_number(merged.get("with_book_count"))
    if salvation_7d > 0:
        extra_metrics["salvation_count_7d"] = salvation_7d
    if pv_1d > 0:
        extra_metrics["show_pv_1d"] = pv_1d
    if pv_2d > 0:
        extra_metrics["show_pv_2d"] = pv_2d
    if pv_7d > 0:
        extra_metrics["show_pv_7d"] = pv_7d
    if pv_14d > 0:
        extra_metrics["show_pv_14d"] = pv_14d
    if pv_1d > 0 and pv_7d > 0:
        extra_metrics["pv_daily_accel"] = round(pv_1d / max(1.0, pv_7d / 7.0), 2)
    if pv_7d > 0 and pv_14d > pv_7d:
        prev_7d_pv = max(1, pv_14d - pv_7d)
        extra_metrics["pv_week_wow_ratio"] = round(pv_7d / prev_7d_pv, 2)
    if salvation_7d > 0 and pv_7d > 0:
        extra_metrics["pv_to_save_pct"] = round(salvation_7d * 100.0 / pv_7d, 2)
    if with_book_cnt > 0:
        extra_metrics["with_book_count"] = with_book_cnt
        if post_count > 0:
            extra_metrics["with_book_ratio_pct"] = round(min(100.0, with_book_cnt * 100.0 / post_count), 1)

    t_gender = _normalize_topic_gender(merged.get("topic_gender"), merged.get("gender"))
    if t_gender:
        extra_metrics["topic_gender"] = t_gender

    raw_ret = merged.get("retain_1day_rate_for_supress_unlimited_booklist")
    if raw_ret is None:
        raw_ret = merged.get("retain_1day_rate")
    if raw_ret not in (None, ""):
        try:
            rv = float(raw_ret)
            if 0 < rv <= 1.0:
                extra_metrics["retain_1day_pct"] = round(rv * 100.0, 2)
            elif 1.0 < rv <= 100.0:
                extra_metrics["retain_1day_pct"] = round(rv, 2)
        except Exception:
            pass

    raw_hot_ids = merged.get("hot_book_ids")
    if isinstance(raw_hot_ids, list):
        hot_ids = [str(x).strip() for x in raw_hot_ids[:10] if str(x or "").strip() and str(x).strip() != "0"]
        if hot_ids:
            extra_metrics["hot_book_ids"] = hot_ids

    raw_srv_tags = merged.get("server_topic_tags")
    if isinstance(raw_srv_tags, list):
        srv_tags: List[str] = []
        for st in raw_srv_tags[:8]:
            if isinstance(st, dict):
                tn = _decode_text(st.get("tag_name") or st.get("name") or st.get("title") or st.get("text") or "")
            else:
                tn = _decode_text(st)
            if tn and len(tn) <= 20 and not re.fullmatch(r"#?\d+", tn) and tn not in srv_tags:
                srv_tags.append(tn)
        if srv_tags:
            extra_metrics["server_topic_tags"] = srv_tags

    t_create_ts = _parse_ts_int(merged.get("create_time"))
    if t_create_ts > 0:
        extra_metrics["create_time"] = t_create_ts
    t_reply_ts = _parse_ts_int(merged.get("newest_reply_time") or merged.get("last_add_comment_time"))
    if t_reply_ts > 0:
        extra_metrics["newest_reply_time"] = t_reply_ts

    if str(merged.get("high_single_intent") or "").strip() in ("1", "True", "true"):
        extra_metrics["high_single_intent"] = True
    if any(
        str(merged.get(lk) or "").strip() in ("1", "True", "true")
        for lk in ("is_low_info_v2", "no_intention", "no_intention_v2")
    ):
        extra_metrics["is_low_info"] = True

    sample_books: List[str] = []
    for bk in ("book_list", "books", "book_data", "recommend_books", "items"):
        bl = merged.get(bk)
        if isinstance(bl, list):
            for b in bl[:5]:
                if isinstance(b, dict):
                    bn = _decode_text(b.get("book_name") or b.get("bookName") or b.get("title") or "")
                    if bn and bn not in sample_books and bn != title:
                        sample_books.append(bn)
    if sample_books:
        extra_metrics["sample_books"] = sample_books
    if topic_cover:
        extra_metrics["topic_cover"] = topic_cover

    if not topic_id:
        if not from_cell_data and post_count <= 0 and saved_count <= 0 and heat_score <= 0 and "书荒" not in (title + description):
            return None
        topic_id = "hash_" + hashlib.md5(title.encode("utf-8")).hexdigest()[:12]

    if heat_score <= 0:
        heat_score = float(saved_count + post_count * 15)
        if heat_score > 0 and not heat_text:
            heat_text = _format_count(int(heat_score))

    raw_url = str(merged.get("share_url") or merged.get("topic_url") or merged.get("web_url") or merged.get("h5_url") or merged.get("url") or "").strip()
    topic_url = _build_topic_share_url(topic_id if not topic_id.startswith("hash_") else "", raw_url)

    return {
        "topic_id": topic_id,
        "title": title[:120],
        "description": description[:1200],
        "post_count": post_count,
        "post_count_text": _clean_count_display(post_count_text, post_count, "posts"),
        "saved_count": saved_count,
        "saved_count_text": _clean_count_display(saved_count_text, saved_count, "saved"),
        "heat_score": round(heat_score, 2),
        "heat_text": _clean_count_display(heat_text, int(heat_score), "heat"),
        "topic_url": topic_url,
        "extra_metrics": extra_metrics,
        "raw_json": json.dumps(d, ensure_ascii=False)[:4000],
    }


def _merge_topic_into(found: Dict[str, Dict[str, Any]], cand: Dict[str, Any]) -> None:
    tid = cand["topic_id"]
    prev = found.get(tid)
    if prev is None:
        found[tid] = cand
        return
    if len(cand["description"]) > len(prev["description"]):
        prev["description"] = cand["description"]
    if cand["post_count"] > prev["post_count"]:
        prev["post_count"] = cand["post_count"]
        prev["post_count_text"] = cand["post_count_text"]
    if cand["saved_count"] > prev["saved_count"]:
        prev["saved_count"] = cand["saved_count"]
        prev["saved_count_text"] = cand["saved_count_text"]
    if cand["heat_score"] > prev["heat_score"]:
        prev["heat_score"] = cand["heat_score"]
        prev["heat_text"] = cand["heat_text"]
    if cand["topic_url"] and not prev["topic_url"]:
        prev["topic_url"] = cand["topic_url"]
    prev["extra_metrics"].update(cand["extra_metrics"])


def parse_drought_square_payload(raw_payload: Any) -> List[Dict[str, Any]]:
    """Extract normalized Fanqie book-drought square topics from cell/change JSON (`data.cell_view.cell_data` + recursive fallback)."""
    if isinstance(raw_payload, str):
        parsed = _try_parse_json_str(raw_payload)
        if parsed is None:
            return []
        root = parsed
    else:
        root = raw_payload

    found: Dict[str, Dict[str, Any]] = {}

    # Priority 1: Direct inspection of `data.cell_view.topic_data` & `data.cell_view.cell_data`
    if isinstance(root, dict):
        data_obj = root.get("data")
        if isinstance(data_obj, dict):
            cell_view = data_obj.get("cell_view") if isinstance(data_obj.get("cell_view"), dict) else data_obj
            if isinstance(cell_view, dict):
                # Fanqie Book Drought Square (show_type=147) returns topics directly in `cell_view.topic_data`
                for list_key in ("topic_data", "cell_data", "topic_list", "forum_list"):
                    arr = cell_view.get(list_key)
                    if isinstance(arr, str):
                        arr = _try_parse_json_str(arr)
                    if not isinstance(arr, list):
                        continue
                    for entry in arr:
                        if isinstance(entry, str):
                            entry = _try_parse_json_str(entry)
                        if not isinstance(entry, dict):
                            continue
                        sub_lists = [
                            entry.get(k)
                            for k in ("topic_data", "topic_list", "forum_list", "items", "list")
                            if isinstance(entry.get(k), list) and entry.get(k)
                        ]
                        if sub_lists:
                            for sl in sub_lists:
                                for sub_item in sl:
                                    if isinstance(sub_item, dict):
                                        cand = _extract_single_topic_candidate(sub_item, from_cell_data=True)
                                        if cand:
                                            _merge_topic_into(found, cand)
                        cand = _extract_single_topic_candidate(entry, from_cell_data=True)
                        if cand:
                            _merge_topic_into(found, cand)

    if found:
        return list(found.values())

    # Priority 2: Deep recursive walk across all nested dicts/lists/JSON-strings
    stack: List[Any] = [root]
    visited = 0
    while stack and visited < 6000:
        cur = stack.pop()
        visited += 1
        if isinstance(cur, str):
            nested = _try_parse_json_str(cur)
            if nested is not None:
                stack.append(nested)
            continue
        if isinstance(cur, list):
            for elem in reversed(cur):
                if isinstance(elem, (dict, list, str)):
                    stack.append(elem)
            continue
        if not isinstance(cur, dict):
            continue

        cand = _extract_single_topic_candidate(cur, from_cell_data=False)
        if cand:
            _merge_topic_into(found, cand)

        for v in cur.values():
            if isinstance(v, (dict, list)):
                stack.append(v)
            elif isinstance(v, str) and len(v) >= 2 and v.lstrip().startswith(("{", "[")):
                stack.append(v)

    return list(found.values())


def record_drought_topics(topics: List[Dict[str, Any]], recorded_at: Optional[str] = None) -> Dict[str, int]:
    """Deduplicate/aggregate topics into `fanqie_drought_topics` and append trend snapshots into `fanqie_drought_topic_history`."""
    now = recorded_at or datetime.now().isoformat(timespec="seconds")
    new_cnt = 0
    upd_cnt = 0

    with db_session() as conn:
        for t in topics:
            tid = str(t.get("topic_id") or "").strip()
            title = str(t.get("title") or "").strip()
            if not tid or not title:
                continue
            desc = str(t.get("description") or "").strip()
            p_cnt = int(t.get("post_count") or 0)
            p_txt = str(t.get("post_count_text") or "").strip()
            s_cnt = int(t.get("saved_count") or 0)
            s_txt = str(t.get("saved_count_text") or "").strip()
            h_score = float(t.get("heat_score") or 0.0)
            h_txt = str(t.get("heat_text") or "").strip()
            t_url = str(t.get("topic_url") or "").strip()
            extra = t.get("extra_metrics") if isinstance(t.get("extra_metrics"), dict) else {}
            raw_j = str(t.get("raw_json") or "")

            existing = conn.execute(
                "SELECT * FROM fanqie_drought_topics WHERE topic_id = ?",
                (tid,),
            ).fetchone()

            if not existing:
                conn.execute(
                    """
                    INSERT INTO fanqie_drought_topics (
                        topic_id, title, description, post_count, post_count_text,
                        saved_count, saved_count_text, heat_score, heat_text, topic_url,
                        extra_metrics_json, seen_count, first_seen_at, last_seen_at,
                        first_post_count, first_saved_count, post_delta, saved_delta, raw_json
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?, 0, 0, ?)
                    """,
                    (
                        tid,
                        title,
                        desc,
                        p_cnt,
                        p_txt,
                        s_cnt,
                        s_txt,
                        h_score,
                        h_txt,
                        t_url,
                        json.dumps(extra, ensure_ascii=False),
                        now,
                        now,
                        p_cnt,
                        s_cnt,
                        raw_j,
                    ),
                )
                seen_next = 1
                eff_post, eff_saved, eff_heat = p_cnt, s_cnt, h_score
                eff_post_txt, eff_saved_txt, eff_heat_txt = p_txt, s_txt, h_txt
                new_cnt += 1
            else:
                seen_next = int(existing["seen_count"] or 0) + 1
                eff_post = p_cnt if p_cnt > 0 else int(existing["post_count"] or 0)
                eff_post_txt = p_txt or str(existing["post_count_text"] or "")
                eff_saved = s_cnt if s_cnt > 0 else int(existing["saved_count"] or 0)
                eff_saved_txt = s_txt or str(existing["saved_count_text"] or "")
                eff_heat = h_score if h_score > 0 else float(existing["heat_score"] or 0.0)
                eff_heat_txt = h_txt or str(existing["heat_text"] or "")
                eff_desc = desc if len(desc) >= len(existing["description"] or "") else str(existing["description"] or "")
                eff_url = t_url or str(existing["topic_url"] or "")

                first_post = int(existing["first_post_count"] or 0)
                if first_post == 0 and eff_post > 0:
                    first_post = eff_post
                first_saved = int(existing["first_saved_count"] or 0)
                if first_saved == 0 and eff_saved > 0:
                    first_saved = eff_saved

                post_delta = eff_post - first_post
                saved_delta = eff_saved - first_saved

                old_extra: Dict[str, Any] = {}
                try:
                    old_extra = json.loads(existing["extra_metrics_json"] or "{}")
                    if not isinstance(old_extra, dict):
                        old_extra = {}
                except Exception:
                    old_extra = {}
                old_extra.update(extra)

                conn.execute(
                    """
                    UPDATE fanqie_drought_topics
                    SET title = ?, description = ?, post_count = ?, post_count_text = ?,
                        saved_count = ?, saved_count_text = ?, heat_score = ?, heat_text = ?,
                        topic_url = ?, extra_metrics_json = ?, seen_count = ?, last_seen_at = ?,
                        first_post_count = ?, first_saved_count = ?, post_delta = ?, saved_delta = ?,
                        raw_json = ?
                    WHERE topic_id = ?
                    """,
                    (
                        title or existing["title"],
                        eff_desc,
                        eff_post,
                        eff_post_txt,
                        eff_saved,
                        eff_saved_txt,
                        eff_heat,
                        eff_heat_txt,
                        eff_url,
                        json.dumps(old_extra, ensure_ascii=False),
                        seen_next,
                        now,
                        first_post,
                        first_saved,
                        post_delta,
                        saved_delta,
                        raw_j or existing["raw_json"],
                        tid,
                    ),
                )
                upd_cnt += 1

            # Record historical snapshot with first+last plateau deduplication:
            # If consecutive identical metrics appear >=3 times, roll the 2nd point's timestamp forward
            # so only the FIRST and LAST timestamps of an unchanged range are retained (zero bloat).
            sig_cur = (int(eff_post), int(eff_saved), int(round(eff_heat)))
            last_two = conn.execute(
                """
                SELECT id, post_count, saved_count, heat_score
                FROM fanqie_drought_topic_history
                WHERE topic_id = ?
                ORDER BY id DESC
                LIMIT 2
                """,
                (tid,),
            ).fetchall()
            can_roll_endpoint = (
                len(last_two) == 2
                and (int(last_two[0]["post_count"] or 0), int(last_two[0]["saved_count"] or 0), int(round(float(last_two[0]["heat_score"] or 0.0)))) == sig_cur
                and (int(last_two[1]["post_count"] or 0), int(last_two[1]["saved_count"] or 0), int(round(float(last_two[1]["heat_score"] or 0.0)))) == sig_cur
            )
            if can_roll_endpoint:
                conn.execute(
                    """
                    UPDATE fanqie_drought_topic_history
                    SET recorded_at = ?, post_count_text = ?, saved_count_text = ?, heat_text = ?, seen_count = ?
                    WHERE id = ?
                    """,
                    (now, eff_post_txt, eff_saved_txt, eff_heat_txt, seen_next, int(last_two[0]["id"])),
                )
            else:
                conn.execute(
                    """
                    INSERT INTO fanqie_drought_topic_history (
                        topic_id, recorded_at, post_count, saved_count, heat_score,
                        post_count_text, saved_count_text, heat_text, seen_count
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (tid, now, eff_post, eff_saved, eff_heat, eff_post_txt, eff_saved_txt, eff_heat_txt, seen_next),
                )

    return {"new_count": new_cnt, "updated_count": upd_cnt, "total_in_batch": new_cnt + upd_cnt}


def compact_drought_topic_history(
    conn=None,
    *,
    downsample_after_days: int = 7,
    retention_days: int = 90,
    now_ts: Optional[float] = None,
) -> Dict[str, int]:
    """Three-tier compaction & cleanup of `fanqie_drought_topic_history`:
    1. Consecutive plateau dedup: for any run of >=3 consecutive identical `(post_count, saved_count, round(heat_score))`
       snapshots of a topic, delete middle rows and keep ONLY the first and last snapshot (preserves exact time range).
    2. >7-day daily downsampling: for snapshots older than `downsample_after_days`, keep only the earliest and
       latest snapshot per `(topic_id, YYYY-MM-DD)` day.
    3. >90-day retention pruning: delete snapshots older than `retention_days`, while always keeping each topic's
       very first baseline snapshot and latest snapshot.
    """
    cur_ts = float(now_ts if now_ts is not None else datetime.now().timestamp())
    ds_cutoff = cur_ts - max(1, int(downsample_after_days)) * 86400.0
    ret_cutoff = cur_ts - max(7, int(retention_days)) * 86400.0

    def _run(c) -> Dict[str, int]:
        rows = c.execute(
            """
            SELECT id, topic_id, recorded_at, post_count, saved_count, heat_score
            FROM fanqie_drought_topic_history
            ORDER BY topic_id ASC, recorded_at ASC, id ASC
            """
        ).fetchall()
        delete_set: set[int] = set()

        # Group by topic_id
        by_topic: Dict[str, List[Dict[str, Any]]] = {}
        for r in rows:
            tid = str(r["topic_id"])
            by_topic.setdefault(tid, []).append(
                {
                    "id": int(r["id"]),
                    "recorded_at": str(r["recorded_at"] or ""),
                    "ts": _parse_iso_ts(r["recorded_at"]),
                    "sig": (int(r["post_count"] or 0), int(r["saved_count"] or 0), int(round(float(r["heat_score"] or 0.0)))),
                }
            )

        for tid, pts in by_topic.items():
            if len(pts) <= 2:
                continue
            first_id = pts[0]["id"]
            last_id = pts[-1]["id"]

            # Tier 1: Consecutive identical plateau dedup (strictly keep first + last)
            run_sig = None
            run_ids: List[int] = []
            for p in pts:
                if p["sig"] != run_sig:
                    if len(run_ids) >= 3:
                        delete_set.update(run_ids[1:-1])
                    run_sig = p["sig"]
                    run_ids = [p["id"]]
                else:
                    run_ids.append(p["id"])
            if len(run_ids) >= 3:
                delete_set.update(run_ids[1:-1])

            # Tier 2 & 3: >7-day daily downsampling & >90-day retention pruning
            old_by_day: Dict[str, List[int]] = {}
            for p in pts:
                pid = p["id"]
                if pid in delete_set or pid == first_id or pid == last_id:
                    continue
                ts_v = p["ts"]
                if ts_v <= 0:
                    continue
                if ts_v < ret_cutoff:
                    delete_set.add(pid)
                elif ts_v < ds_cutoff:
                    day_key = p["recorded_at"][:10]
                    old_by_day.setdefault(day_key, []).append(pid)

            for day_ids in old_by_day.values():
                if len(day_ids) >= 3:
                    delete_set.update(day_ids[1:-1])

        delete_ids = sorted(delete_set)
        for i in range(0, len(delete_ids), 400):
            chunk = delete_ids[i : i + 400]
            ph = ",".join("?" for _ in chunk)
            c.execute(f"DELETE FROM fanqie_drought_topic_history WHERE id IN ({ph})", chunk)
        return {"scanned": len(rows), "deleted": len(delete_ids), "kept": len(rows) - len(delete_ids)}

    if conn is not None:
        return _run(conn)
    with db_session() as c:
        return _run(c)


def _parse_iso_ts(raw: Any) -> float:
    s = str(raw or "").strip()
    if not s:
        return 0.0
    try:
        return datetime.fromisoformat(s.replace("Z", "")).timestamp()
    except Exception:
        return 0.0


def compute_drought_history_metrics(
    topic_ids: Optional[List[str]] = None,
    *,
    now_ts: Optional[float] = None,
) -> Dict[str, Dict[str, Any]]:
    """Compute windowed 24h velocity, plateau duration, and trend stage from `fanqie_drought_topic_history`."""
    cur_ts = float(now_ts if now_ts is not None else datetime.now().timestamp())
    cutoff_24h = cur_ts - 86400.0
    grouped: Dict[str, List[Dict[str, Any]]] = {}

    with db_session() as conn:
        if topic_ids is not None:
            clean_ids = [str(x).strip() for x in topic_ids if str(x).strip()]
            if not clean_ids:
                return {}
            ph = ",".join("?" for _ in clean_ids)
            rows = conn.execute(
                f"""
                SELECT topic_id, recorded_at, post_count, saved_count, heat_score, seen_count
                FROM fanqie_drought_topic_history
                WHERE topic_id IN ({ph})
                ORDER BY topic_id ASC, recorded_at ASC, id ASC
                """,
                clean_ids,
            ).fetchall()
        else:
            rows = conn.execute(
                """
                SELECT topic_id, recorded_at, post_count, saved_count, heat_score, seen_count
                FROM fanqie_drought_topic_history
                ORDER BY topic_id ASC, recorded_at ASC, id ASC
                """
            ).fetchall()

    for r in rows:
        tid = str(r["topic_id"])
        grouped.setdefault(tid, []).append(
            {
                "ts": _parse_iso_ts(r["recorded_at"]),
                "post_count": int(r["post_count"] or 0),
                "saved_count": int(r["saved_count"] or 0),
                "heat_score": float(r["heat_score"] or 0.0),
                "seen_count": int(r["seen_count"] or 1),
            }
        )

    out: Dict[str, Dict[str, Any]] = {}
    for tid, pts in grouped.items():
        if not pts:
            continue
        first = pts[0]
        latest = pts[-1]
        span_hours = round(max(0.0, (latest["ts"] - first["ts"]) / 3600.0), 1) if (first["ts"] > 0 and latest["ts"] >= first["ts"]) else 0.0

        # Baseline point ~24h ago (latest point <= cutoff_24h, else earliest point within 24h window)
        base = first
        for p in pts:
            if p["ts"] <= cutoff_24h:
                base = p
            else:
                if base["ts"] < cutoff_24h and p is not first:
                    break
                break
        if base is latest and len(pts) >= 2:
            base = pts[0]

        win_hours = max(0.5, (latest["ts"] - base["ts"]) / 3600.0) if (base["ts"] > 0 and latest["ts"] > base["ts"]) else 0.0
        saved_24h = max(0, latest["saved_count"] - base["saved_count"])
        post_24h = max(0, latest["post_count"] - base["post_count"])
        heat_24h = round(max(0.0, latest["heat_score"] - base["heat_score"]), 1)
        saved_per_hour = round(saved_24h / win_hours, 1) if win_hours > 0 else 0.0
        heat_per_hour = round(heat_24h / win_hours, 1) if win_hours > 0 else 0.0

        # Plateau duration: how long the latest metric tuple has stayed completely unchanged
        latest_sig = (latest["post_count"], latest["saved_count"], int(round(latest["heat_score"])))
        plateau_start_ts = latest["ts"]
        for p in reversed(pts):
            if (p["post_count"], p["saved_count"], int(round(p["heat_score"]))) == latest_sig:
                plateau_start_ts = p["ts"]
            else:
                break
        plateau_hours = (
            round(max(0.0, (latest["ts"] - plateau_start_ts) / 3600.0), 1)
            if (plateau_start_ts > 0 and latest["ts"] >= plateau_start_ts)
            else 0.0
        )
        hours_since_last = round(max(0.0, (cur_ts - latest["ts"]) / 3600.0), 1) if latest["ts"] > 0 else 0.0

        if saved_24h >= 5000 or saved_per_hour >= 300.0 or post_24h >= 30:
            stage, label = "exploding", "极速爆发"
        elif saved_24h > 0 or post_24h > 0 or heat_24h > 0:
            stage, label = "rising", "持续升温"
        elif (plateau_hours >= 24.0) or (span_hours >= 12.0 and hours_since_last >= 6.0):
            stage, label = "cooling", "热度趋缓"
        else:
            stage, label = "steady", "稳定长青"

        out[tid] = {
            "saved_24h_delta": saved_24h,
            "post_24h_delta": post_24h,
            "heat_24h_delta": heat_24h,
            "saved_per_hour": saved_per_hour,
            "heat_per_hour": heat_per_hour,
            "span_hours": span_hours,
            "plateau_hours": plateau_hours,
            "history_points_count": len(pts),
            "trend_stage": stage,
            "trend_label": label,
        }
    return out


def build_drought_cloud_payload() -> Dict[str, Any]:
    with db_session() as conn:
        topics = [dict(r) for r in conn.execute("SELECT * FROM fanqie_drought_topics ORDER BY heat_score DESC").fetchall()]
        history = [
            dict(r)
            for r in conn.execute(
                "SELECT topic_id, recorded_at, post_count, saved_count, heat_score, post_count_text, saved_count_text, heat_text, seen_count "
                "FROM fanqie_drought_topic_history ORDER BY id ASC"
            ).fetchall()
        ]
    return {
        "schema_version": 1,
        "exported_at": datetime.now().isoformat(timespec="seconds"),
        "topics": topics,
        "history": history,
    }


def apply_drought_cloud_payload(payload: Dict[str, Any]) -> Dict[str, int]:
    """Merge cloud-backed drought topics and history snapshots into local SQLite without losing existing data."""
    topics = payload.get("topics") or []
    history = payload.get("history") or []
    topics_merged = 0
    history_merged = 0

    with db_session() as conn:
        for t in topics:
            if not isinstance(t, dict) or not t.get("topic_id") or not t.get("title"):
                continue
            tid = str(t["topic_id"])
            existing = conn.execute("SELECT * FROM fanqie_drought_topics WHERE topic_id = ?", (tid,)).fetchone()
            if not existing:
                conn.execute(
                    """
                    INSERT INTO fanqie_drought_topics (
                        topic_id, title, description, post_count, post_count_text,
                        saved_count, saved_count_text, heat_score, heat_text, topic_url,
                        extra_metrics_json, seen_count, first_seen_at, last_seen_at,
                        first_post_count, first_saved_count, post_delta, saved_delta, raw_json
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        tid,
                        str(t.get("title") or ""),
                        str(t.get("description") or ""),
                        int(t.get("post_count") or 0),
                        str(t.get("post_count_text") or ""),
                        int(t.get("saved_count") or 0),
                        str(t.get("saved_count_text") or ""),
                        float(t.get("heat_score") or 0.0),
                        str(t.get("heat_text") or ""),
                        str(t.get("topic_url") or ""),
                        str(t.get("extra_metrics_json") or "{}"),
                        int(t.get("seen_count") or 1),
                        str(t.get("first_seen_at") or datetime.now().isoformat(timespec="seconds")),
                        str(t.get("last_seen_at") or datetime.now().isoformat(timespec="seconds")),
                        int(t.get("first_post_count") or 0),
                        int(t.get("first_saved_count") or 0),
                        int(t.get("post_delta") or 0),
                        int(t.get("saved_delta") or 0),
                        str(t.get("raw_json") or ""),
                    ),
                )
            else:
                # Merge keeping earliest first_seen, latest last_seen, and max seen/metrics
                first_seen = min(str(existing["first_seen_at"] or "9999"), str(t.get("first_seen_at") or "9999"))
                last_seen = max(str(existing["last_seen_at"] or ""), str(t.get("last_seen_at") or ""))
                post_cnt = max(int(existing["post_count"] or 0), int(t.get("post_count") or 0))
                saved_cnt = max(int(existing["saved_count"] or 0), int(t.get("saved_count") or 0))
                heat = max(float(existing["heat_score"] or 0.0), float(t.get("heat_score") or 0.0))
                seen = max(int(existing["seen_count"] or 1), int(t.get("seen_count") or 1))
                first_post = min(
                    x for x in (int(existing["first_post_count"] or 0), int(t.get("first_post_count") or 0)) if x > 0
                ) if (int(existing["first_post_count"] or 0) > 0 or int(t.get("first_post_count") or 0) > 0) else 0
                first_saved = min(
                    x for x in (int(existing["first_saved_count"] or 0), int(t.get("first_saved_count") or 0)) if x > 0
                ) if (int(existing["first_saved_count"] or 0) > 0 or int(t.get("first_saved_count") or 0) > 0) else 0
                conn.execute(
                    """
                    UPDATE fanqie_drought_topics
                    SET post_count = ?, saved_count = ?, heat_score = ?, seen_count = ?,
                        first_seen_at = ?, last_seen_at = ?,
                        first_post_count = ?, first_saved_count = ?,
                        post_delta = ?, saved_delta = ?
                    WHERE topic_id = ?
                    """,
                    (
                        post_cnt,
                        saved_cnt,
                        heat,
                        seen,
                        first_seen,
                        last_seen,
                        first_post,
                        first_saved,
                        post_cnt - first_post,
                        saved_cnt - first_saved,
                        tid,
                    ),
                )
            topics_merged += 1

        existing_hist = {
            (str(r["topic_id"]), str(r["recorded_at"]))
            for r in conn.execute("SELECT topic_id, recorded_at FROM fanqie_drought_topic_history").fetchall()
        }
        for h in history:
            if not isinstance(h, dict) or not h.get("topic_id") or not h.get("recorded_at"):
                continue
            key = (str(h["topic_id"]), str(h["recorded_at"]))
            if key in existing_hist:
                continue
            existing_hist.add(key)
            conn.execute(
                """
                INSERT INTO fanqie_drought_topic_history (
                    topic_id, recorded_at, post_count, saved_count, heat_score,
                    post_count_text, saved_count_text, heat_text, seen_count
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    str(h["topic_id"]),
                    str(h["recorded_at"]),
                    int(h.get("post_count") or 0),
                    int(h.get("saved_count") or 0),
                    float(h.get("heat_score") or 0.0),
                    str(h.get("post_count_text") or ""),
                    str(h.get("saved_count_text") or ""),
                    str(h.get("heat_text") or ""),
                    int(h.get("seen_count") or 1),
                ),
            )
            history_merged += 1

        if history_merged > 0:
            compact_drought_topic_history(conn=conn)

    return {"topics_merged": topics_merged, "history_merged": history_merged}


def _is_object_storage_configured(cfg: Dict[str, str]) -> bool:
    if not (cfg.get("obj_endpoint") or "").strip() or not (cfg.get("obj_bucket") or "").strip():
        return False
    provider = (cfg.get("obj_provider") or "s3").strip()
    if provider == "supabase_storage":
        return bool((cfg.get("obj_access_key") or "").strip())
    return bool((cfg.get("obj_access_key") or "").strip() and (cfg.get("obj_secret_key") or "").strip())


async def _dl_drought_cond(cfg: Dict[str, str], *, force: bool = False) -> Dict[str, Any]:
    from .cloud_sync_service import _get_sync_cache, _sync_scope_key
    cached = _get_sync_cache(_sync_scope_key(cfg), DROUGHT_CLOUD_OBJECT_KEY)
    etag_req = "" if force else str((cached or {}).get("etag") or "").strip()
    kw = dict(provider=cfg.get("obj_provider") or "s3", endpoint=cfg.get("obj_endpoint") or "", bucket=cfg.get("obj_bucket") or "", region=cfg.get("obj_region") or "auto", access_key=cfg.get("obj_access_key") or "", secret_key=cfg.get("obj_secret_key") or "", object_key=DROUGHT_CLOUD_OBJECT_KEY)
    if download_object is _ORIG_DL: return await download_object_conditional(**kw, if_none_match=etag_req)
    return {"not_modified": False, "etag": "", "data": await download_object(**kw)}

def _has_local_drought_topics() -> bool:
    try:
        with db_session() as conn: return int(conn.execute("SELECT COUNT(*) FROM fanqie_drought_topics").fetchone()[0] or 0) > 0
    except Exception: return False

async def _try_pull_and_merge_remote(cfg: Dict[str, str]) -> Optional[Dict[str, int]]:
    from .cloud_sync_service import _sync_scope_key, _upsert_sync_cache
    try:
        res = await _dl_drought_cond(cfg, force=not _has_local_drought_topics())
        if res.get("not_modified"): return {"topics_merged": 0, "history_merged": 0}
        raw = bytes(res.get("data") or b"")
        if not raw: return None
        payload = unpack_payload(raw)
        if isinstance(payload, dict):
            c = apply_drought_cloud_payload(payload)
            _upsert_sync_cache(_sync_scope_key(cfg), DROUGHT_CLOUD_OBJECT_KEY, etag=str(res.get("etag") or ""), payload_sha256=compute_canonical_content_hash(payload), compressed_size=len(raw))
            return c
    except Exception as exc: logger.info("Drought square remote pre-merge skipped: %s", exc)
    return None


async def sync_drought_topics_to_cloud(*, silent: bool = True, merge_remote: bool = True, reason: str = "manual", force: bool = False) -> Dict[str, Any]:
    from .cloud_sync_service import _get_sync_cache, _sync_scope_key, _upsert_sync_cache
    cfg = load_settings(); now = datetime.now().isoformat(timespec="seconds")
    if not _is_object_storage_configured(cfg):
        msg = "未配置云端对象存储（仅本地保存，配置后自动双向同步）"; _save_cloud_sync_meta("", msg)
        if not silent: raise ValueError("请先在「模型与云端设置」中配置对象存储 Endpoint / Bucket / Key")
        return {"ok": False, "skipped": True, "detail": msg}
    merged_remote = await _try_pull_and_merge_remote(cfg) if merge_remote else None
    if not merge_remote:
        try: compact_drought_topic_history()
        except Exception: pass
    payload = build_drought_cloud_payload(); raw_bytes, sha, _ = pack_payload(payload, codec="xz", preset=6)
    scope = _sync_scope_key(cfg); cached = _get_sync_cache(scope, DROUGHT_CLOUD_OBJECT_KEY)
    if (not force) and cached and cached.get("payload_sha256") == sha:
        msg = f"云端书荒数据无变更，已跳过重复上传（{len(payload['topics'])} 话题）"; _save_cloud_sync_meta(now, msg)
        return {"ok": True, "skipped": True, "synced_at": now, "topics_count": len(payload["topics"]), "history_count": len(payload["history"]), "size": int(cached.get("compressed_size") or len(raw_bytes)), "url": "", "detail": msg}
    try:
        res = await upload_object(provider=cfg.get("obj_provider") or "s3", endpoint=cfg.get("obj_endpoint") or "", bucket=cfg.get("obj_bucket") or "", region=cfg.get("obj_region") or "auto", access_key=cfg.get("obj_access_key") or "", secret_key=cfg.get("obj_secret_key") or "", object_key=DROUGHT_CLOUD_OBJECT_KEY, data=raw_bytes, content_type=CONTENT_TYPE_BY_CODEC["xz"])
        _upsert_sync_cache(scope, DROUGHT_CLOUD_OBJECT_KEY, etag=str(res.get("etag") or ""), payload_sha256=sha, compressed_size=len(raw_bytes))
        rl = {"hourly": "每小时自动", "shutdown": "退出自动", "manual": "手动"}.get(reason, "自动")
        mn = f"（先合并云端 {merged_remote['topics_merged']} 话题）" if merged_remote and merged_remote.get("topics_merged") else ""
        msg = f"{rl}合并推送云端成功{mn}：{len(payload['topics'])} 话题 / {len(payload['history'])} 历史点"; _save_cloud_sync_meta(now, msg)
        return {"ok": True, "skipped": False, "synced_at": now, "topics_count": len(payload["topics"]), "history_count": len(payload["history"]), "size": len(raw_bytes), "url": res.get("url", ""), "detail": msg}
    except Exception as exc:
        msg = f"云端同步失败：{exc}"; _save_cloud_sync_meta(now, msg)
        if not silent: raise
        logger.info("Drought square auto cloud sync failed: %s", exc); return {"ok": False, "detail": msg}

async def pull_drought_topics_from_cloud(*, silent: bool = False, reason: str = "manual", force: bool = False) -> Dict[str, Any]:
    from .cloud_sync_service import _sync_scope_key, _upsert_sync_cache
    cfg = load_settings()
    if not _is_object_storage_configured(cfg):
        msg = "未配置云端对象存储（仅本地保存，配置后自动双向同步）"; _save_cloud_sync_meta("", msg)
        if not silent: raise ValueError("请先在「模型与云端设置」中配置对象存储 Endpoint / Bucket / Key")
        return {"ok": False, "skipped": True, "detail": msg}
    try:
        res = await _dl_drought_cond(cfg, force=force or (not _has_local_drought_topics())); now = datetime.now().isoformat(timespec="seconds")
        if res.get("not_modified"):
            msg = "云端书荒数据无变更（304 零流量跳过）"; _save_cloud_sync_meta(now, msg)
            return {"ok": True, "not_modified": True, "synced_at": now, "detail": msg, "topics_merged": 0, "history_merged": 0}
        raw = bytes(res.get("data") or b""); payload = unpack_payload(raw); counts = apply_drought_cloud_payload(payload)
        _upsert_sync_cache(_sync_scope_key(cfg), DROUGHT_CLOUD_OBJECT_KEY, etag=str(res.get("etag") or ""), payload_sha256=compute_canonical_content_hash(payload), compressed_size=len(raw))
        rl = {"startup": "启动自动", "hourly": "每小时自动", "manual": "手动"}.get(reason, "自动")
        msg = f"{rl}拉取合并云端成功（{counts['topics_merged']} 话题 / 新增 {counts['history_merged']} 历史点）"; _save_cloud_sync_meta(now, msg)
        return {"ok": True, "not_modified": False, "synced_at": now, "detail": msg, **counts}
    except Exception as exc:
        if not silent: raise
        logger.info("Drought square silent cloud pull skipped: %s", exc); return {"ok": False, "skipped": True, "detail": f"云端尚无历史备份或暂不可达：{exc}"}


async def sync_drought_topics_bidirectional(*, reason: str = "hourly", silent: bool = True) -> Dict[str, Any]:
    """Pull & merge cloud -> local, then push merged dataset back to cloud."""
    return await sync_drought_topics_to_cloud(silent=silent, merge_remote=True, reason=reason)


async def drought_square_cloud_sync_loop() -> None:
    """Startup pull-merge + hourly bidirectional pull-merge-push cloud sync scheduler (respects auto_cloud_sync)."""
    if "unittest" in sys.modules or "pytest" in sys.modules:
        return
    from .cloud_sync_service import is_auto_cloud_sync_enabled
    try:
        await asyncio.sleep(2.0)
        if is_auto_cloud_sync_enabled(load_settings(bypass_cache=True)):
            await pull_drought_topics_from_cloud(silent=True, reason="startup")
        while True:
            await asyncio.sleep(3600)
            try:
                if is_auto_cloud_sync_enabled(load_settings(bypass_cache=True)):
                    await sync_drought_topics_bidirectional(reason="hourly", silent=True)
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                logger.info("Hourly drought cloud sync skipped: %s", exc)
    except asyncio.CancelledError:
        return


async def flush_drought_cloud_sync_on_shutdown(timeout_sec: float = 8.0) -> None:
    """Merge with cloud and push latest local drought topics on shutdown when auto_cloud_sync is enabled."""
    if "unittest" in sys.modules or "pytest" in sys.modules:
        return
    from .cloud_sync_service import is_auto_cloud_sync_enabled
    if not is_auto_cloud_sync_enabled(load_settings(bypass_cache=True)):
        return
    try:
        await asyncio.wait_for(sync_drought_topics_bidirectional(reason="shutdown", silent=True), timeout=timeout_sec)
    except Exception as exc:
        logger.info("Shutdown drought cloud sync skipped: %s", exc)

_DROUGHT_TOPIC_DETAIL_APIS = (
    "https://" + "api5-normal-sinfonlinea." + "fqnovel.com/reading/ugc/topic/detail/v1/?topic_id={topic_id}&aid=1967",
    "https://" + "api5-normal-sinfonlinea." + "fqnovel.com/reading/bookapi/topic/detail/v1/?topic_id={topic_id}&aid=1967",
)


async def _enrich_single_drought_topic(topic: Dict[str, Any]) -> None:
    """Enrich topic description, post_count, saved_count & heat when cell_view.topic_data only returns brief title+url."""
    tid = str(topic.get("topic_id") or "").strip()
    if not tid or tid.startswith("hash_"):
        return
    needs_enrich = (
        not topic.get("description")
        or int(topic.get("post_count") or 0) <= 0
        or int(topic.get("saved_count") or 0) <= 0
        or str(topic.get("title") or "").endswith(("...", "…"))
    )
    if not needs_enrich:
        return

    # 1. Try lightweight topic detail JSON APIs first
    for tpl in _DROUGHT_TOPIC_DETAIL_APIS:
        api_url = tpl.format(topic_id=tid)
        try:
            r = await asyncio.wait_for(
                sanitized_fetch(
                    api_url,
                    method="GET",
                    extra_headers={"User-Agent": "Mozilla/5.0", "Accept": "application/json, text/plain, */*"},
                    max_body_chars=800000,
                ),
                timeout=5.0,
            )
            if r.get("status_code") == 200 and (r.get("body") or "").strip().startswith("{"):
                parsed = parse_drought_square_payload(r.get("body") or "")
                matched = next((x for x in parsed if x.get("topic_id") == tid), None) or (parsed[0] if parsed else None)
                if matched:
                    if len(matched.get("title") or "") > len(topic.get("title") or "") or str(topic.get("title") or "").endswith(("...", "…")):
                        if matched.get("title"):
                            topic["title"] = matched["title"]
                    if len(matched.get("description") or "") > len(topic.get("description") or ""):
                        topic["description"] = matched["description"]
                    if int(matched.get("post_count") or 0) > int(topic.get("post_count") or 0):
                        topic["post_count"] = matched["post_count"]
                        topic["post_count_text"] = matched["post_count_text"]
                    if int(matched.get("saved_count") or 0) > int(topic.get("saved_count") or 0):
                        topic["saved_count"] = matched["saved_count"]
                        topic["saved_count_text"] = matched["saved_count_text"]
                    if float(matched.get("heat_score") or 0.0) > float(topic.get("heat_score") or 0.0):
                        topic["heat_score"] = matched["heat_score"]
                        topic["heat_text"] = matched["heat_text"]
                    if isinstance(matched.get("extra_metrics"), dict):
                        topic.setdefault("extra_metrics", {}).update(matched["extra_metrics"])
                    if int(topic.get("post_count") or 0) > 0 or int(topic.get("saved_count") or 0) > 0:
                        return
        except Exception:
            continue

    # 2. Fallback: fetch the public topic-share.html page and extract inline SSR/JSON or meta text
    share_url = str(topic.get("topic_url") or "") or _build_topic_share_url(tid)
    if not share_url:
        return
    try:
        r = await asyncio.wait_for(
            sanitized_fetch(
                share_url,
                method="GET",
                extra_headers={"User-Agent": "Mozilla/5.0"},
                max_body_chars=600000,
            ),
            timeout=5.5,
        )
        html = r.get("body") or ""
        if r.get("status_code") != 200 or len(html) < 200:
            return

        # Look for inline SSR state JSON inside topic-share.html
        for pat in (
            r"window\.__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>",
            r"window\._ROUTER_DATA\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>",
            r'<script[^>]+id=["\']__NEXT_DATA__["\'][^>]*>([\s\S]*?)</script>',
        ):
            m = re.search(pat, html, re.IGNORECASE)
            if not m:
                continue
            parsed = parse_drought_square_payload(m.group(1))
            matched = next((x for x in parsed if x.get("topic_id") == tid), None) or (parsed[0] if parsed else None)
            if matched:
                if matched.get("title") and (
                    str(topic.get("title") or "").endswith(("...", "…"))
                    or len(matched["title"]) > len(topic.get("title") or "")
                ):
                    topic["title"] = matched["title"]
                if len(matched.get("description") or "") > len(topic.get("description") or ""):
                    topic["description"] = matched["description"]
                if int(matched.get("post_count") or 0) > int(topic.get("post_count") or 0):
                    topic["post_count"] = matched["post_count"]
                    topic["post_count_text"] = matched["post_count_text"]
                if int(matched.get("saved_count") or 0) > int(topic.get("saved_count") or 0):
                    topic["saved_count"] = matched["saved_count"]
                    topic["saved_count_text"] = matched["saved_count_text"]
                if float(matched.get("heat_score") or 0.0) > float(topic.get("heat_score") or 0.0):
                    topic["heat_score"] = matched["heat_score"]
                    topic["heat_text"] = matched["heat_text"]
                break

        # Regex scan on plain text of share page for 帖子 / 拯救...书荒
        plain = re.sub(r"<[^>]+>", " ", html)
        plain = _decode_text(re.sub(r"\s+", " ", plain))
        if int(topic.get("post_count") or 0) <= 0:
            mp = re.search(r"(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*(?:篇|条|个)?\s*(?:帖子|贴子|回复|讨论|推书)", plain)
            if mp:
                pv = _parse_cn_number(mp.group(1))
                if pv > 0:
                    topic["post_count"] = pv
                    topic["post_count_text"] = _format_count(pv, "篇")
        if int(topic.get("saved_count") or 0) <= 0:
            ms = re.search(r"(?:已?拯救了?|帮|解决)\s*(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*(?:位|个)?人?(?:的)?书荒", plain)
            if ms:
                sv = _parse_cn_number(ms.group(1))
                if sv > 0:
                    topic["saved_count"] = sv
                    topic["saved_count_text"] = _format_count(sv, "人")
        if float(topic.get("heat_score") or 0.0) <= 0:
            comp = float(int(topic.get("saved_count") or 0) + int(topic.get("post_count") or 0) * 15)
            if comp > 0:
                topic["heat_score"] = comp
                topic["heat_text"] = _format_count(int(comp))
    except Exception:
        return


async def _enrich_drought_topics_metadata(topics: List[Dict[str, Any]]) -> None:
    sem = asyncio.Semaphore(4)

    async def _run(t: Dict[str, Any]) -> None:
        async with sem:
            await _enrich_single_drought_topic(t)

    try:
        await asyncio.wait_for(
            asyncio.gather(*(_run(t) for t in topics[:12]), return_exceptions=True),
            timeout=10.0,
        )
    except Exception:
        pass


async def fetch_and_record_drought_square(
    *,
    source_url: Optional[str] = None,
    sync_cloud: bool = False,
) -> Dict[str, Any]:
    """Fetch Fanqie Book Drought Square once, aggregate deduplicated topics, record history, and auto-sync cloud."""
    lock = _get_fetch_lock()
    async with lock:
        cfg = get_drought_config()
        target_url = (source_url or "").strip() or cfg["source_url"]
        now = datetime.now().isoformat(timespec="seconds")
        _RUNTIME_STATUS["total_polls"] = int(_RUNTIME_STATUS.get("total_polls") or 0) + 1
        try:
            headers = {
                "Accept": "application/json, text/plain, */*",
                "User-Agent": "Mozilla/5.0",
            }
            resp = await sanitized_fetch(target_url, method="GET", extra_headers=headers, max_body_chars=2500000)
            status_code = int(resp.get("status_code") or 0)
            body = resp.get("body") or ""
            if status_code != 200 or not body.strip():
                raise RuntimeError(f"接口返回 HTTP {status_code}（内容长度 {len(body)}）")

            topics = parse_drought_square_payload(body)
            # Some cell/change endpoints return empty cell_data unless `change_type=1` is included; auto-retry once
            if not topics and "change_type=" not in target_url.lower():
                sep = "&" if "?" in target_url else "?"
                retry_url = f"{target_url}{sep}change_type=1"
                try:
                    retry_resp = await sanitized_fetch(retry_url, method="GET", extra_headers=headers, max_body_chars=2500000)
                    if retry_resp.get("status_code") == 200 and (retry_resp.get("body") or "").strip():
                        retry_topics = parse_drought_square_payload(retry_resp.get("body") or "")
                        if retry_topics:
                            topics = retry_topics
                            body = retry_resp.get("body") or body
                except Exception:
                    pass

            # Lightweight enrichment for topics missing description/post_count/saved_count via topic-share detail API/page
            if topics:
                await _enrich_drought_topics_metadata(topics)

            raw_preview = ""
            if not topics:
                raw_preview = re.sub(r"\s+", " ", body).strip()[:600]
                logger.info("Drought square parsed 0 topics from %s; raw preview: %s", target_url, raw_preview[:300])
                try:
                    from .system_log_service import record_system_log

                    record_system_log(
                        f"番茄书荒广场解析出 0 条话题（HTTP {status_code}，响应长度 {len(body)}）",
                        level="PARSE",
                        category="parse_error",
                        source="book_drought_service.fetch_and_record_drought_square",
                        detail=body[:2500],
                        context={"source_url": target_url, "status_code": status_code, "body_len": len(body)},
                    )
                except Exception:
                    pass

            rec_stats = record_drought_topics(topics, recorded_at=now)
            _RUNTIME_STATUS.update(
                {
                    "last_fetch_at": now,
                    "last_fetch_ok": True,
                    "last_fetch_count": len(topics),
                    "last_new_count": rec_stats["new_count"],
                    "last_updated_count": rec_stats["updated_count"],
                    "last_error": "",
                    "last_raw_preview": raw_preview,
                }
            )
            cloud_res: Dict[str, Any] = {"ok": False, "skipped": True}
            if sync_cloud and topics:
                cloud_res = await sync_drought_topics_to_cloud(silent=True)

            return {
                "ok": True,
                "fetched_at": now,
                "status_code": status_code,
                "fetched_count": len(topics),
                "new_count": rec_stats["new_count"],
                "updated_count": rec_stats["updated_count"],
                "raw_preview": raw_preview,
                "cloud_sync": cloud_res,
            }
        except Exception as exc:
            _RUNTIME_STATUS.update(
                {
                    "last_fetch_at": now,
                    "last_fetch_ok": False,
                    "last_fetch_count": 0,
                    "last_error": str(exc),
                }
            )
            logger.warning("Fanqie drought square poll failed (%s): %s", target_url, exc)
            return {
                "ok": False,
                "fetched_at": now,
                "fetched_count": 0,
                "new_count": 0,
                "updated_count": 0,
                "error": str(exc),
            }


async def drought_square_polling_loop() -> None:
    """Background 1-minute scheduler for Fanqie Book Drought Square (persists locally; cloud sync runs hourly & on app start/stop)."""
    if "unittest" in sys.modules or "pytest" in sys.modules:
        return
    _RUNTIME_STATUS["scheduler_active"] = True
    try:
        sanitize_existing_drought_topics()
        # Short initial delay so FastAPI finishes startup cleanly before first poll
        await asyncio.sleep(3.5)
        while True:
            cfg = get_drought_config()
            if cfg["enabled"]:
                try:
                    await fetch_and_record_drought_square(source_url=cfg["source_url"], sync_cloud=False)
                except asyncio.CancelledError:
                    raise
                except Exception as exc:
                    logger.warning("Drought square scheduled poll exception: %s", exc)
            await asyncio.sleep(max(30, int(cfg["interval_sec"] or DEFAULT_POLL_INTERVAL_SEC)))
    except asyncio.CancelledError:
        return
    finally:
        _RUNTIME_STATUS["scheduler_active"] = False


def sanitize_existing_drought_topics() -> int:
    """One-pass cleanup of historical DB rows that stored raw dict reprs or duplicate metric prefixes."""
    updated = 0
    try:
        with db_session() as conn:
            rows = conn.execute(
                "SELECT topic_id, title, description, post_count, post_count_text, saved_count, saved_count_text, heat_score, heat_text, extra_metrics_json FROM fanqie_drought_topics"
            ).fetchall()
            for r in rows:
                desc = str(r["description"] or "")
                title = str(r["title"] or "")
                s_txt = str(r["saved_count_text"] or "")
                p_txt = str(r["post_count_text"] or "")
                dirty_desc = desc.lstrip().startswith(("{", "[")) or "topic_content" in desc or "<div" in desc or "<p>" in desc
                dirty_prefix = s_txt.startswith("拯救") or "个帖子" in p_txt
                if not dirty_desc and not dirty_prefix:
                    continue

                new_title = title
                new_desc = desc
                extra: Dict[str, Any] = {}
                try:
                    extra = json.loads(r["extra_metrics_json"] or "{}")
                    if not isinstance(extra, dict):
                        extra = {}
                except Exception:
                    extra = {}

                if dirty_desc:
                    rt, rd, rc = _extract_drought_rich_fields(desc)
                    if rt and (title.endswith(("...", "…")) or len(rt) > len(title)):
                        new_title = rt[:120]
                    if rc and not extra.get("topic_cover"):
                        extra["topic_cover"] = rc
                    new_desc = rd[:1200] if rd else ""

                new_s_txt = _clean_count_display(s_txt, int(r["saved_count"] or 0), "saved")
                new_p_txt = _clean_count_display(p_txt, int(r["post_count"] or 0), "posts")
                new_h_txt = _clean_count_display(str(r["heat_text"] or ""), int(r["heat_score"] or 0), "heat")
                conn.execute(
                    """
                    UPDATE fanqie_drought_topics
                    SET title = ?, description = ?, post_count_text = ?, saved_count_text = ?, heat_text = ?, extra_metrics_json = ?
                    WHERE topic_id = ?
                    """,
                    (
                        new_title,
                        new_desc,
                        new_p_txt,
                        new_s_txt,
                        new_h_txt,
                        json.dumps(extra, ensure_ascii=False),
                        r["topic_id"],
                    ),
                )
                updated += 1
            compact_drought_topic_history(conn=conn)
    except Exception as exc:
        logger.info("Sanitize drought topics skipped: %s", exc)
    return updated


def list_drought_topics(
    *,
    sort: str = "heat",
    q: str = "",
    limit: int = 120,
    gender: str = "all",
) -> Dict[str, Any]:
    sort_norm = (sort or "heat").strip().lower()
    gender_norm = (gender or "all").strip().lower()
    order_map = {
        "heat": "heat_score DESC, saved_count DESC, post_count DESC, last_seen_at DESC",
        "saved": "saved_count DESC, heat_score DESC, last_seen_at DESC",
        "posts": "post_count DESC, saved_count DESC, last_seen_at DESC",
        "delta": "(saved_delta + post_delta * 10) DESC, heat_score DESC, last_seen_at DESC",
        "velocity": "(saved_delta + post_delta * 10) DESC, heat_score DESC, last_seen_at DESC",
        "salvation_7d": "heat_score DESC, saved_count DESC, last_seen_at DESC",
        "retain": "heat_score DESC, saved_count DESC, last_seen_at DESC",
        "hunger": "CASE WHEN post_count > 0 THEN CAST(saved_count AS REAL) / post_count ELSE 0 END DESC, saved_count DESC",
        "seen": "seen_count DESC, heat_score DESC, last_seen_at DESC",
        "recent": "last_seen_at DESC, heat_score DESC",
    }
    order_sql = order_map.get(sort_norm, order_map["heat"])
    cap = max(1, min(500, int(limit or 120)))
    needs_post_sort = sort_norm in ("velocity", "delta", "salvation_7d", "retain") or gender_norm not in ("", "all")
    fetch_cap = max(cap, 400) if needs_post_sort else cap
    kw = (q or "").strip()

    with db_session() as conn:
        if kw:
            like_q = f"%{kw}%"
            rows = conn.execute(
                f"""
                SELECT * FROM fanqie_drought_topics
                WHERE title LIKE ? OR description LIKE ?
                ORDER BY {order_sql}
                LIMIT ?
                """,
                (like_q, like_q, fetch_cap),
            ).fetchall()
        else:
            rows = conn.execute(
                f"SELECT * FROM fanqie_drought_topics ORDER BY {order_sql} LIMIT ?",
                (fetch_cap,),
            ).fetchall()

        total_topics = int(conn.execute("SELECT COUNT(*) FROM fanqie_drought_topics").fetchone()[0])
        total_history = int(conn.execute("SELECT COUNT(*) FROM fanqie_drought_topic_history").fetchone()[0])
        sum_row = conn.execute(
            "SELECT COALESCE(SUM(post_count), 0) AS sp, COALESCE(SUM(saved_count), 0) AS ss FROM fanqie_drought_topics"
        ).fetchone()
        all_em_rows = conn.execute(
            "SELECT extra_metrics_json, saved_count FROM fanqie_drought_topics WHERE extra_metrics_json != '' AND extra_metrics_json != '{}'"
        ).fetchall()

        # Fetch recent sparkline points (up to 24 latest snapshots per returned topic)
        topic_ids = [r["topic_id"] for r in rows]
        spark_map: Dict[str, List[Dict[str, Any]]] = {tid: [] for tid in topic_ids}
        if topic_ids:
            placeholders = ",".join("?" for _ in topic_ids)
            h_rows = conn.execute(
                f"""
                SELECT topic_id, recorded_at, post_count, saved_count, heat_score
                FROM fanqie_drought_topic_history
                WHERE topic_id IN ({placeholders})
                ORDER BY id DESC
                LIMIT ?
                """,
                [*topic_ids, min(4000, len(topic_ids) * 24)],
            ).fetchall()
            for hr in reversed(h_rows):
                bucket = spark_map.get(hr["topic_id"])
                if bucket is not None and len(bucket) < 24:
                    bucket.append(
                        {
                            "recorded_at": hr["recorded_at"],
                            "post_count": int(hr["post_count"] or 0),
                            "saved_count": int(hr["saved_count"] or 0),
                            "heat_score": float(hr["heat_score"] or 0.0),
                        }
                    )

    # Compute cross-topic reader-cited benchmark books (`top_cited_books`)
    cited_agg: Dict[str, Dict[str, Any]] = {}
    for er in all_em_rows:
        try:
            em = json.loads(er["extra_metrics_json"] or "{}")
            if isinstance(em, dict) and isinstance(em.get("sample_books"), list):
                sc_v = int(er["saved_count"] or 0)
                for sb in em["sample_books"][:6]:
                    bn = str(sb or "").strip()
                    if not bn or len(bn) < 2:
                        continue
                    ent = cited_agg.setdefault(bn, {"title": bn, "topic_count": 0, "total_saved": 0})
                    ent["topic_count"] += 1
                    ent["total_saved"] += sc_v
        except Exception:
            continue
    top_cited_books = sorted(
        cited_agg.values(),
        key=lambda x: (-x["topic_count"], -x["total_saved"]),
    )[:15]

    hist_metrics = compute_drought_history_metrics(topic_ids) if topic_ids else {}

    topics_out: List[Dict[str, Any]] = []
    male_cnt = 0
    female_cnt = 0
    for r in rows:
        extra: Dict[str, Any] = {}
        try:
            extra = json.loads(r["extra_metrics_json"] or "{}")
            if not isinstance(extra, dict):
                extra = {}
        except Exception:
            extra = {}
        tid = r["topic_id"]
        title_val = str(r["title"] or "")
        desc_val = str(r["description"] or "")
        if desc_val.lstrip().startswith(("{", "[")) or "topic_content" in desc_val or "<div" in desc_val:
            rt, rd, rc = _extract_drought_rich_fields(desc_val)
            if rt and (title_val.endswith(("...", "…")) or len(rt) > len(title_val)):
                title_val = rt[:120]
            if rc and not extra.get("topic_cover"):
                extra["topic_cover"] = rc
            desc_val = rd
        p_cnt = int(r["post_count"] or 0)
        s_cnt = int(r["saved_count"] or 0)
        h_sc = float(r["heat_score"] or 0.0)
        hm = hist_metrics.get(tid) or {}
        save_per_post = round(s_cnt / p_cnt, 1) if (p_cnt > 0 and s_cnt > 0) else 0.0

        t_gender = str(extra.get("topic_gender") or "").strip()
        if t_gender == "男频":
            male_cnt += 1
        elif t_gender == "女频":
            female_cnt += 1

        if gender_norm in ("male", "男", "男频") and t_gender != "男频":
            continue
        if gender_norm in ("female", "女", "女频") and t_gender != "女频":
            continue

        salvation_7d = int(extra.get("salvation_count_7d") or 0)
        pv_1d = int(extra.get("show_pv_1d") or 0)
        pv_2d = int(extra.get("show_pv_2d") or 0)
        pv_7d = int(extra.get("show_pv_7d") or 0)
        pv_14d = int(extra.get("show_pv_14d") or 0)
        pv_wow = float(extra.get("pv_week_wow_ratio") or 0.0)
        if pv_wow <= 0 and pv_7d > 0 and pv_14d > pv_7d:
            pv_wow = round(pv_7d / max(1, pv_14d - pv_7d), 2)
        pv_accel = float(extra.get("pv_daily_accel") or 0.0)
        retain_1d = float(extra.get("retain_1day_pct") or 0.0)
        with_book_cnt = int(extra.get("with_book_count") or 0)
        with_book_ratio = float(extra.get("with_book_ratio_pct") or 0.0)
        if with_book_ratio <= 0 and with_book_cnt > 0 and p_cnt > 0:
            with_book_ratio = round(min(100.0, with_book_cnt * 100.0 / p_cnt), 1)
        hot_book_ids = [str(x) for x in (extra.get("hot_book_ids") or []) if str(x or "").strip()][:10]
        srv_tags = [
            str(x).strip()
            for x in (extra.get("server_topic_tags") or [])
            if str(x or "").strip() and not re.fullmatch(r"#?\d+", str(x).strip())
        ][:8]
        t_create_ts = int(extra.get("create_time") or 0)
        t_reply_ts = int(extra.get("newest_reply_time") or 0)

        # Combine local history trend with official 1d/7d/14d PV & 7d salvation momentum (zero cold-start!)
        trend_stage = str(hm.get("trend_stage") or "steady")
        trend_label = str(hm.get("trend_label") or "稳定长青")
        if trend_stage == "steady":
            if salvation_7d >= 3000 or (pv_wow >= 1.35 and pv_7d >= 5000) or (pv_accel >= 1.5 and pv_1d >= 2000):
                trend_stage, trend_label = "exploding", "极速爆发"
            elif salvation_7d >= 500 or (pv_wow >= 1.12 and pv_7d >= 2000):
                trend_stage, trend_label = "rising", "持续升温"
            elif pv_wow > 0 and pv_wow <= 0.80 and int(hm.get("saved_24h_delta") or 0) == 0:
                trend_stage, trend_label = "cooling", "热度趋缓"

        topics_out.append(
            {
                "topic_id": tid,
                "title": title_val,
                "description": desc_val,
                "post_count": p_cnt,
                "post_count_text": _clean_count_display(str(r["post_count_text"] or ""), p_cnt, "posts"),
                "saved_count": s_cnt,
                "saved_count_text": _clean_count_display(str(r["saved_count_text"] or ""), s_cnt, "saved"),
                "heat_score": h_sc,
                "heat_text": _clean_count_display(str(r["heat_text"] or ""), int(h_sc), "heat"),
                "topic_url": r["topic_url"] or _build_topic_share_url(tid if not tid.startswith("hash_") else ""),
                "extra_metrics": extra,
                "seen_count": int(r["seen_count"] or 1),
                "first_seen_at": r["first_seen_at"],
                "last_seen_at": r["last_seen_at"],
                "first_post_count": int(r["first_post_count"] or 0),
                "first_saved_count": int(r["first_saved_count"] or 0),
                "post_delta": int(r["post_delta"] or 0),
                "saved_delta": int(r["saved_delta"] or 0),
                "saved_24h_delta": int(hm.get("saved_24h_delta") or 0),
                "post_24h_delta": int(hm.get("post_24h_delta") or 0),
                "heat_24h_delta": float(hm.get("heat_24h_delta") or 0.0),
                "saved_per_hour": float(hm.get("saved_per_hour") or 0.0),
                "heat_per_hour": float(hm.get("heat_per_hour") or 0.0),
                "save_per_post": save_per_post,
                "span_hours": float(hm.get("span_hours") or 0.0),
                "plateau_hours": float(hm.get("plateau_hours") or 0.0),
                "trend_stage": trend_stage,
                "trend_label": trend_label,
                "topic_gender": t_gender,
                "salvation_count_7d": salvation_7d,
                "show_pv_1d": pv_1d,
                "show_pv_2d": pv_2d,
                "show_pv_7d": pv_7d,
                "show_pv_14d": pv_14d,
                "pv_week_wow_ratio": pv_wow,
                "pv_daily_accel": pv_accel,
                "retain_1day_pct": retain_1d,
                "with_book_count": with_book_cnt,
                "with_book_ratio_pct": with_book_ratio,
                "hot_book_ids": hot_book_ids,
                "server_topic_tags": srv_tags,
                "topic_create_ts": t_create_ts,
                "newest_reply_ts": t_reply_ts,
                "high_single_intent": bool(extra.get("high_single_intent")),
                "is_low_info": bool(extra.get("is_low_info")),
                "recent_history": spark_map.get(tid, []),
            }
        )

    if sort_norm == "velocity":
        topics_out.sort(
            key=lambda x: (-x["saved_per_hour"], -x["salvation_count_7d"], -x["pv_week_wow_ratio"], -x["heat_score"])
        )
    elif sort_norm == "salvation_7d":
        topics_out.sort(key=lambda x: (-x["salvation_count_7d"], -x["show_pv_7d"], -x["heat_score"]))
    elif sort_norm == "retain":
        topics_out.sort(key=lambda x: (-x["retain_1day_pct"], -x["salvation_count_7d"], -x["saved_count"]))
    elif sort_norm == "delta":
        topics_out.sort(
            key=lambda x: (-(x["saved_24h_delta"] + x["post_24h_delta"] * 15), -x["salvation_count_7d"], -(x["saved_delta"] + x["post_delta"] * 10), -x["heat_score"])
        )
    topics_out = topics_out[:cap]

    exploding_cnt = sum(1 for x in topics_out if x["trend_stage"] == "exploding")
    rising_cnt = sum(1 for x in topics_out if x["trend_stage"] == "rising")

    cfg = get_drought_config()
    status = {
        **cfg,
        **_RUNTIME_STATUS,
        "last_cloud_sync_at": cfg["last_cloud_sync_at"] or _RUNTIME_STATUS.get("last_cloud_sync_at") or "",
        "last_cloud_sync_status": cfg["last_cloud_sync_status"] or _RUNTIME_STATUS.get("last_cloud_sync_status") or "",
    }
    return {
        "status": status,
        "summary": {
            "total_topics": total_topics,
            "total_history_points": total_history,
            "total_posts_sum": int(sum_row["sp"] or 0) if sum_row else 0,
            "total_saved_sum": int(sum_row["ss"] or 0) if sum_row else 0,
            "exploding_count": exploding_cnt,
            "rising_count": rising_cnt,
            "male_count": male_cnt,
            "female_count": female_cnt,
            "top_cited_books": top_cited_books,
        },
        "topics": topics_out,
    }


def get_drought_topic_history(topic_id: str, limit: int = 200) -> Optional[Dict[str, Any]]:
    cap = max(1, min(1000, int(limit or 200)))
    with db_session() as conn:
        t = conn.execute("SELECT * FROM fanqie_drought_topics WHERE topic_id = ?", (topic_id,)).fetchone()
        if not t:
            return None
        hist = conn.execute(
            """
            SELECT id, topic_id, recorded_at, post_count, saved_count, heat_score,
                   post_count_text, saved_count_text, heat_text, seen_count
            FROM fanqie_drought_topic_history
            WHERE topic_id = ?
            ORDER BY id DESC
            LIMIT ?
            """,
            (topic_id, cap),
        ).fetchall()
    return {
        "topic": dict(t),
        "history": [dict(h) for h in reversed(hist)],
    }


def delete_drought_topic(topic_id: str) -> bool:
    with db_session() as conn:
        cur = conn.execute("DELETE FROM fanqie_drought_topics WHERE topic_id = ?", (topic_id,))
    return cur.rowcount > 0


async def analyze_drought_topics_report(limit: int = 30) -> Dict[str, Any]:
    data = list_drought_topics(sort="heat", limit=limit)
    topics = data["topics"]
    if not topics:
        raise ValueError("当前书荒广场尚无采集到的话题样本，请先点击「立即采集」等待数据入库")

    lines: List[str] = []
    for idx, t in enumerate(topics, start=1):
        gender_tag = f"[{t['topic_gender']}]" if t.get("topic_gender") else ""
        trend_note = f" | 趋势:{t.get('trend_label') or '稳定长青'}"
        if float(t.get("saved_per_hour") or 0) > 0:
            trend_note += f"(+{t['saved_per_hour']}人/时, 24h+{t.get('saved_24h_delta', 0)}人)"
        elif float(t.get("plateau_hours") or 0) >= 12:
            trend_note += f"(已横盘{t['plateau_hours']}h)"
        off_bits: List[str] = []
        if int(t.get("salvation_count_7d") or 0) > 0:
            off_bits.append(f"近7日拯救+{t['salvation_count_7d']}人")
        if int(t.get("show_pv_7d") or 0) > 0:
            wow_s = f",周环比{t['pv_week_wow_ratio']}x" if float(t.get("pv_week_wow_ratio") or 0) > 0 else ""
            off_bits.append(f"曝光1d/7d/14d={t.get('show_pv_1d', 0)}/{t['show_pv_7d']}/{t.get('show_pv_14d', 0)}{wow_s}")
        if float(t.get("retain_1day_pct") or 0) > 0:
            off_bits.append(f"次日留存{t['retain_1day_pct']}%")
        if float(t.get("with_book_ratio_pct") or 0) > 0:
            off_bits.append(f"带书率{t['with_book_ratio_pct']}%")
        off_note = (" | " + " · ".join(off_bits)) if off_bits else ""
        spp_note = f" | 单帖拯救:{t['save_per_post']}人/帖" if float(t.get("save_per_post") or 0) > 0 else ""
        srv_tags = t.get("server_topic_tags") or []
        tags_note = f" | 官方标签:{'/'.join(srv_tags[:4])}" if srv_tags else ""
        sbooks = (t.get("extra_metrics") or {}).get("sample_books") or []
        sb_note = f"\n   读者原帖热推同款：{'、'.join(f'《{b}》' for b in sbooks[:4])}" if sbooks else ""
        lines.append(
            f"{idx}. {gender_tag}【{t['title']}】 帖子:{t['post_count']} | 拯救书荒:{t['saved_count']}人{spp_note} | "
            f"热度:{int(t['heat_score'])}{trend_note}{off_note}{tags_note}\n"
            f"   描述：{t['description'] or '无'}{sb_note}"
        )

    cited_books = (data.get("summary") or {}).get("top_cited_books") or []
    cited_block = (
        "\n【跨话题读者高频点名同款书（读者心中公认标杆）】\n"
        + "、".join(f"《{b['title']}》({b['topic_count']}话题点名)" for b in cited_books[:10])
        if cited_books
        else ""
    )

    prompt = [
        {
            "role": "system",
            "content": (
                "你是番茄小说资深总编与读者需求分析师，擅长从『书荒广场』高频求书话题的帖子数、拯救书荒人数、24h增速趋势（极速爆发/持续升温/趋缓）与单帖拯救比中，"
                "反推出当前最饥渴的读者痛点、蓝海题材组合与可直接开书的爆款切口。严禁空洞套话与脱离输入数据的臆造数字，输出结构化 Markdown 报告。"
            ),
        },
        {
            "role": "user",
            "content": f"""请分析以下番茄书荒广场实时汇总的 Top {len(topics)} 热门求书话题（累计独立话题 {data['summary']['total_topics']} 个，历史追踪快照 {data['summary']['total_history_points']} 条）：

{chr(10).join(lines)}{cited_block}

请按以下维度输出可执行报告：
## 1. 读者最饥渴的 Top 5 题材与核心爽点需求（结合拯救书荒人数、单帖拯救比与 24h 增速排序，区分『正在爆发』与『老热趋缓』）
## 2. 高转化情绪词与“求书痛点”拆解（读者到底嫌弃市面上现有书的什么问题？）
## 3. 正在升温的蓝海微创新组合（高拯救人数/高增速但同质化低的方向）
## 4. 3 套直接瞄准书荒痛点的开书选题（书名 + 细分标签 + 一句话卖点 + 前 3 章破局钩子）""",
        },
    ]
    report_md = await chat_completion(
        prompt,
        temperature=0.45,
        tier="architect",
        scene="trends.drought_insight",
        scene_detail=f"Top {len(topics)} 书荒话题",
    )
    if not report_md or not report_md.strip():
        report_md = await chat_completion(
            prompt,
            temperature=0.45,
            tier="writer",
            scene="trends.drought_insight",
            scene_detail=f"Top {len(topics)} 书荒话题",
        )
    if not report_md or not report_md.strip():
        raise ValueError("模型返回书荒分析报告为空，请检查模型设置")
    return {
        "ok": True,
        "topics_analyzed": len(topics),
        "generated_at": datetime.now().isoformat(timespec="seconds"),
        "report": report_md,
    }
