"""Fanqie App Official Rank Board API service (番茄APP榜单).

Directly calls Fanqie's bookmall cell change endpoint from the backend (avoiding browser CORS),
supports all 13 verified App rank boards (+ optional 新书榜), 16 category tabs, and male/female
channel switching, and normalizes items into the standard `rank_items` schema so users can
seamlessly batch-deconstruct, read chapters, and generate trend wind reports.
"""

from __future__ import annotations

import asyncio
from datetime import datetime
import json
import logging
import re
import time
from typing import Any, Dict, List, Tuple
from urllib.parse import parse_qsl, urlencode, urlparse

from .fanqie_font_decoder import decode_fanqie_checked
from .outbound_service import sanitized_fetch

logger = logging.getLogger(__name__)

_FQ_API_HOST = "https://" + "api5-normal-sinfonlinea." + "fqnovel.com"
_FQ_CELL_PATH = "/reading/bookapi/bookmall/" + "cell/change/v1"
FANQIE_APP_RANK_API_URL = _FQ_API_HOST + _FQ_CELL_PATH
FANQIE_APP_RANK_CELL_ID = "7098235271900037133"
FANQIE_APP_AID = "1967"
_FQ_WEB_BASE = "https://" + "fanqienovel.com"

FANQIE_APP_BOARDS: List[Dict[str, Any]] = [
    {"algo_type": "101", "name": "推荐榜", "desc": "根据阅读热度排行", "limit": 30},
    {"algo_type": "100", "name": "完本榜", "desc": "根据完本人气排行", "limit": 30},
    {"algo_type": "200", "name": "巅峰榜", "desc": "根据全站综合在读排行", "limit": 30},
    {"algo_type": "201", "name": "听书榜", "desc": "根据听书热门排行", "limit": 30},
    {"algo_type": "104", "name": "口碑榜", "desc": "根据高口碑在读排行", "limit": 30},
    {"algo_type": "111", "name": "阅读榜", "desc": "根据实时阅读人数排行", "limit": 30},
    {"algo_type": "205", "name": "作者榜", "desc": "热门签约作者排行（最多 50 位）", "limit": 50, "is_author_rank": True},
    {"algo_type": "115", "name": "高分榜", "desc": "根据读者评分排行", "limit": 30},
    {"algo_type": "109", "name": "追更榜", "desc": "根据追更热度排行", "limit": 30},
    {"algo_type": "110", "name": "热评榜", "desc": "根据热评互动排行", "limit": 30},
    {"algo_type": "102", "name": "黑马榜", "desc": "根据新粉丝增速排行", "limit": 30},
    {"algo_type": "103", "name": "热搜榜", "desc": "根据站内搜索热度排行", "limit": 30},
    {"algo_type": "146", "name": "人气榜", "desc": "根据综合人气在读排行", "limit": 30},
    {"algo_type": "108", "name": "新书榜", "desc": "新书潜力热度排行", "limit": 30},
]

FANQIE_APP_CATEGORIES: List[Dict[str, str]] = [
    {"id": "0", "name": "全部"},
    {"id": "37", "name": "穿越"},
    {"id": "19", "name": "系统"},
    {"id": "1", "name": "都市"},
    {"id": "3", "name": "现代言情"},
    {"id": "7", "name": "玄幻"},
    {"id": "5", "name": "古代言情"},
    {"id": "36", "name": "重生"},
    {"id": "452", "name": "架空"},
    {"id": "511", "name": "东方玄幻"},
    {"id": "522", "name": "打脸"},
    {"id": "259", "name": "奇幻仙侠"},
    {"id": "262", "name": "都市脑洞"},
    {"id": "8", "name": "科幻末世"},
    {"id": "257", "name": "玄幻脑洞"},
    {"id": "1079", "name": "衍生"},
]

FANQIE_APP_GENDERS: List[Dict[str, str]] = [
    {"id": "1", "name": "主榜/男频"},
    {"id": "0", "name": "女频"},
]


def is_fanqie_app_rank_url(url: str) -> bool:
    low = (url or "").lower()
    return (
        "fqnovel.com" in low
        and "bookmall" in low
        and (FANQIE_APP_RANK_CELL_ID in low or "algo_type=" in low)
    )


def build_fanqie_app_rank_url(
    algo_type: str = "101",
    category_id: str = "0",
    cell_gender: str = "1",
    limit: int = 30,
    offset: int = 0,
) -> str:
    params = [
        ("cell_id", FANQIE_APP_RANK_CELL_ID),
        ("aid", FANQIE_APP_AID),
        ("change_type", "1"),
        ("algo_type", str(algo_type or "101")),
        ("support_gender_list", "true"),
        ("category_id", str(category_id if category_id is not None else "0")),
        ("cell_gender", str(cell_gender if cell_gender is not None else "1")),
        ("offset", str(max(0, int(offset)))),
        ("limit", str(max(1, min(50, int(limit or 30))))),
    ]
    return f"{FANQIE_APP_RANK_API_URL}?{urlencode(params)}"


def _clean_text(val: Any) -> str:
    s = str(val or "").strip()
    if not s:
        return ""
    s = re.sub(r"</?(?:em|span|b|strong|mark|cite|font)\b[^>]*>", "", s, flags=re.IGNORECASE)
    return decode_fanqie_checked(s, context="rank").strip()


def _format_cn_num(val: Any, suffix: str = "") -> str:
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


def _normalize_cover(src: str) -> str:
    s = (src or "").strip().replace("\\u002F", "/").replace("\\/", "/")
    if not s or s.startswith("data:"):
        return ""
    if s.startswith("//"):
        s = "https:" + s
    if not s.startswith(("http://", "https://")):
        return ""
    return s


def _parse_int_metric(val: Any) -> int:
    if val is None or isinstance(val, bool):
        return 0
    if isinstance(val, (int, float)):
        return max(0, int(round(val)))
    s = _clean_text(val).replace(",", "").strip()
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
    s = _clean_text(val)
    m = re.search(r"(\d+(?:\.\d+)?)", s)
    return round(float(m.group(1)), 2) if m else 0.0


def _extract_raw_tags(book: Dict[str, Any], category: str, status_label: str, score_raw: str) -> List[str]:
    tags_list: List[str] = []

    def _add(raw_tag: Any) -> None:
        t = _clean_text(raw_tag)
        if not t or len(t) > 16 or t in tags_list or len(tags_list) >= 8:
            return
        tags_list.append(t)

    if category:
        _add(category)
    if status_label:
        _add("连载中" if status_label == "连载" else "已完结")
    if score_raw and score_raw not in ("0", "0.0"):
        _add(f"{score_raw}分")

    for tk in ("tags", "tag_list", "category_v2", "pure_category_tags"):
        raw_t = book.get(tk)
        if isinstance(raw_t, str) and raw_t.strip():
            # Handle JSON-array string like '[{"Name":"末世"}]' or comma-separated tags
            st = raw_t.strip()
            if st.startswith("["):
                try:
                    arr = json.loads(st)
                    if isinstance(arr, list):
                        for elem in arr:
                            if isinstance(elem, dict):
                                _add(elem.get("Name") or elem.get("name") or elem.get("tag_name") or "")
                            elif isinstance(elem, str):
                                _add(elem)
                        continue
                except Exception:
                    pass
            for seg in re.split(r"[,，·|/、\s]+", st):
                _add(seg)
        elif isinstance(raw_t, list):
            for elem in raw_t:
                if isinstance(elem, dict):
                    _add(elem.get("Name") or elem.get("name") or elem.get("tag_name") or "")
                elif isinstance(elem, str):
                    _add(elem)
    return tags_list


def _parse_any_ts(val: Any) -> int:
    """Parse Unix sec/ms, ISO-8601 timestamp strings, or Fanqie first_online_time JSON dicts into Unix seconds."""
    if val is None or isinstance(val, bool):
        return 0
    if isinstance(val, (int, float)):
        n = int(val)
        return n // 1000 if n > 10**12 else (n if n >= 10**9 else 0)
    s = str(val).strip()
    if not s:
        return 0
    if s.startswith("{"):
        try:
            obj = json.loads(s)
            if isinstance(obj, dict):
                cand = obj.get("1967") or next((v for v in obj.values() if isinstance(v, (int, float)) and v >= 10**9), 0)
                return _parse_any_ts(cand)
        except Exception:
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


_APP_RANK_LIST_KEYS = (
    "cell_data",
    "cell_book_data",
    "book_data",
    "book_list",
    "books",
    "card_list",
    "cards",
    "items",
    "sub_cell_data",
    "sub_cells",
    "cell_list",
    "rank_list",
    "tab_data",
    "tabs",
    "group_list",
    "modules",
    "data_list",
    "list",
)

_BOOK_SIGNAL_KEYS = {
    "book_id",
    "bookId",
    "author",
    "author_name",
    "authorName",
    "word_number",
    "word_count",
    "wordNumber",
    "book_abstract_v2",
    "abstract",
    "read_count",
    "readCount",
    "thumb_url",
    "thumb_uri",
    "thumbUri",
    "creation_status",
    "creationStatus",
    "rank_score",
    "sub_info",
    "score",
    "serial_count",
    "last_chapter_title",
}

_SKIP_RECURSIVE_KEYS = {
    "cell_url",
    "url",
    "schema",
    "schema_url",
    "jump_url",
    "share_url",
    "open_url",
    "web_url",
    "h5_url",
    "icon",
    "icon_url",
    "filter_list",
    "category_list",
    "gender_list",
    # Fanqie UI DSL card templates & metadata (never contain real rank books)
    "static_configs",
    "rank_with_category_data",
    "sub_info_list",
    "style",
    "biz_config_ctx_info",
    "rootElement",
    "ConfigValue",
    "reportMapper",
    "paramsMapper",
    "schemaParamMapper",
    "extraParamsMapper",
    "displayEvent",
    "tapEvent",
    "longPressEvent",
    "componentConfig",
    "labelConfig",
    "layoutConfig",
    "imageConfig",
}

_NEW_BOOK_AGG_CATEGORIES: Dict[str, List[str]] = {
    # Core male categories supporting sub_algo_type=108 (新书榜)
    "1": ["262", "257", "1", "7", "8", "37", "259", "452"],
    # Core female categories supporting sub_algo_type=108 (新书榜)
    "0": ["3", "5", "37", "36", "452", "8"],
}


def _is_template_placeholder(val: Any) -> bool:
    """Detect Fanqie DSL card template bindings like {'key': '#book_name_0'} or '#book_name'."""
    if not isinstance(val, str):
        return True
    s = val.strip()
    if not s:
        return True
    if s.startswith(("{", "[", "#", "$")):
        return True
    if "'key':" in s or '"key":' in s or "#book_name" in s or "#book_id" in s:
        return True
    return False


def _extract_scalar_str(val: Any) -> str:
    if isinstance(val, str):
        return val
    if isinstance(val, (int, float)) and not isinstance(val, bool):
        return str(val)
    return ""


def _try_decode_nested_json(val: Any) -> Any:
    if isinstance(val, str):
        s = val.strip()
        if len(s) >= 2 and s[0] in ("{", "["):
            try:
                return json.loads(s)
            except Exception:
                return None
    return None


def _summarize_fanqie_payload_schema(raw_json: str) -> str:
    """Summarize top-level and `cell_view` structure when an HTTP 200 payload yields 0 books."""
    try:
        payload = json.loads(raw_json)
    except Exception:
        return "JSON解析失败"
    if not isinstance(payload, dict):
        return f"root={type(payload).__name__}"
    parts: List[str] = [f"root_keys={list(payload.keys())[:10]}"]
    data = payload.get("data")
    if isinstance(data, dict):
        parts.append(f"data_keys={list(data.keys())[:12]}")
        cv = data.get("cell_view")
        if isinstance(cv, dict):
            parts.append(f"show_type={cv.get('show_type')}")
            parts.append(f"cell_view_keys={list(cv.keys())[:15]}")
            list_info: Dict[str, Any] = {}
            for k, v in cv.items():
                if isinstance(v, list):
                    list_info[k] = len(v)
                    if v and isinstance(v[0], dict):
                        parts.append(f"{k}[0]_keys={list(v[0].keys())[:12]}")
                        bd = v[0].get("book_data")
                        if isinstance(bd, list):
                            parts.append(f"{k}[0].book_data_len={len(bd)}")
                            if bd and isinstance(bd[0], dict):
                                parts.append(f"{k}[0].book_data[0]_keys={list(bd[0].keys())[:12]}")
                        elif isinstance(bd, dict):
                            parts.append(f"{k}[0].book_data_keys={list(bd.keys())[:12]}")
            if list_info:
                parts.append(f"cv_lists={list_info}")
        else:
            list_info = {k: len(v) for k, v in data.items() if isinstance(v, list)}
            if list_info:
                parts.append(f"data_lists={list_info}")
    elif isinstance(data, list):
        parts.append(f"data=list({len(data)})")
    return " | ".join(parts)


def _normalize_single_book_dict(
    book: Dict[str, Any],
    entry: Dict[str, Any],
    *,
    is_author_rank: bool,
    seen: set[str],
    rank_num: int,
) -> Dict[str, Any] | None:
    raw_bid = book.get("book_id") if book.get("book_id") is not None else book.get("bookId")
    bid = _extract_scalar_str(raw_bid).strip()
    if bid.lower() == "none" or (bid and _is_template_placeholder(bid)):
        bid = ""
    raw_title = book.get("book_name") or book.get("bookName") or book.get("title")
    if not isinstance(raw_title, str) or _is_template_placeholder(raw_title):
        return None
    title = _clean_text(raw_title)
    if not title or _is_template_placeholder(title):
        return None
    if not is_author_rank and bid and not re.fullmatch(r"[A-Za-z0-9_\-]{3,32}", bid):
        bid = ""
    dedup_key = bid or f"author:{title}"
    if dedup_key in seen:
        return None
    seen.add(dedup_key)

    author = _clean_text(_extract_scalar_str(book.get("author") or book.get("author_name") or book.get("authorName")))
    if author and _is_template_placeholder(author):
        author = ""
    category = _clean_text(_extract_scalar_str(book.get("category") or book.get("category_name") or book.get("categoryName")))
    if category and _is_template_placeholder(category):
        category = ""
    synopsis = _clean_text(_extract_scalar_str(book.get("book_abstract_v2") or book.get("abstract") or book.get("desc")))
    cover = _normalize_cover(
        _extract_scalar_str(
            book.get("thumb_url")
            or book.get("thumb_uri")
            or book.get("thumbUri")
            or book.get("avatar_url")
            or book.get("cover_url")
        )
    )

    cs = book.get("creation_status") if book.get("creation_status") is not None else book.get("creationStatus")
    status_label = "连载" if str(cs) == "1" else "完结" if str(cs) in ("0", "2") else ""
    rank_score = _clean_text(book.get("rank_score") or entry.get("rank_score") or "")
    sub_info = _clean_text(book.get("sub_info") or book.get("read_cnt_text") or entry.get("sub_info") or "")
    score_raw = _clean_text(book.get("score") or "")
    score_num = _parse_float_metric(score_raw)
    score_count = _parse_int_metric(book.get("score_count") or book.get("comment_count") or 0)
    gender_val = str(book.get("gender") if book.get("gender") is not None else "")
    raw_word_val = book.get("word_number") or book.get("word_count") or book.get("wordNumber")
    word_num = _parse_int_metric(raw_word_val)
    word_str = _format_cn_num(raw_word_val, suffix="字")
    read_raw = str(book.get("read_count") or book.get("readCount") or "").strip()
    read_num = _parse_int_metric(read_raw)
    if read_num <= 0 and sub_info and "在读" in sub_info:
        read_num = _parse_int_metric(sub_info)
    if read_num <= 0 and rank_score and ("在读" in rank_score or "人气" in rank_score):
        read_num = _parse_int_metric(rank_score)
    read_str = _format_cn_num(read_raw, suffix="人在读") if read_raw and read_raw != "0" else ""
    serial_count = _parse_int_metric(book.get("serial_count") or book.get("chapter_number") or 0)
    avg_chapter_words = int(round(word_num / serial_count)) if (word_num > 0 and serial_count > 0) else 0
    update_ts = _parse_any_ts(
        book.get("last_publish_time")
        or book.get("last_chapter_update_time")
        or book.get("last_chapter_time")
        or book.get("update_time")
    )
    create_ts = _parse_any_ts(book.get("create_time")) or _parse_any_ts(book.get("first_online_time")) or _parse_any_ts(book.get("publish_time"))
    bookshelf_num = _parse_int_metric(
        book.get("all_bookshelf_count")
        or book.get("add_bookshelf_count")
        or book.get("shelf_count")
        or book.get("collect_count")
        or 0
    )
    shelf_cnt_history = _parse_int_metric(book.get("shelf_cnt_history") or 0)
    read_count_all = _parse_int_metric(book.get("read_count_all") or 0)
    listen_count = _parse_int_metric(book.get("listen_count") or 0)
    keep_publish_days = _parse_int_metric(book.get("keep_publish_days") or 0)
    quality_rate = _parse_int_metric(book.get("quality_rate") or 0)
    book_short_name = _clean_text(book.get("book_short_name") or "")[:40]
    if book_short_name == title:
        book_short_name = ""
    shelf_retention_pct = round(min(100.0, bookshelf_num * 100.0 / shelf_cnt_history), 1) if (bookshelf_num > 0 and shelf_cnt_history > 0) else 0.0
    read_retention_pct = round(min(100.0, read_num * 100.0 / read_count_all), 1) if (read_num > 0 and read_count_all > 0) else 0.0
    listen_ratio_pct = round(listen_count * 100.0 / read_num, 1) if (listen_count > 0 and read_num > 0) else 0.0
    daily_avg_words = 0
    if word_num > 0:
        if keep_publish_days >= 3:
            daily_avg_words = int(round(word_num / keep_publish_days))
        elif create_ts >= 10**9:
            age_days = max(1, int((time.time() - create_ts) // 86400))
            if age_days <= 3650:
                daily_avg_words = int(round(word_num / age_days))
    role = _clean_text(book.get("role") or "")[:40]
    last_chapter = _clean_text(book.get("last_chapter_title") or "")[:100]

    primary_metric = rank_score or sub_info or read_str
    stats_parts: List[str] = []
    if category and not is_author_rank:
        stats_parts.append(category)
    if status_label and not is_author_rank:
        stats_parts.append(status_label)
    if primary_metric:
        stats_parts.append(primary_metric)
    if sub_info and sub_info != primary_metric:
        stats_parts.append(sub_info)
    if score_raw and score_raw not in ("0", "0.0") and f"{score_raw}分" not in primary_metric:
        stats_parts.append(f"{score_raw}分")
    if word_str and word_str not in primary_metric:
        stats_parts.append(word_str)

    tags_list = _extract_raw_tags(book, category, status_label, score_raw)

    detail_obj = {
        "tags": tags_list,
        "word_count": word_str,
        "word_num": word_num,
        "status": "连载中" if status_label == "连载" else "已完结" if status_label == "完结" else "",
        "score": score_raw,
        "score_num": score_num,
        "score_count": score_count,
        "gender": gender_val,
        "read_count": read_raw,
        "read_num": read_num,
        "read_count_all": read_count_all,
        "read_retention_pct": read_retention_pct,
        "bookshelf_num": bookshelf_num,
        "shelf_cnt_history": shelf_cnt_history,
        "shelf_retention_pct": shelf_retention_pct,
        "listen_count": listen_count,
        "listen_ratio_pct": listen_ratio_pct,
        "keep_publish_days": keep_publish_days,
        "daily_avg_words": daily_avg_words,
        "quality_rate": quality_rate,
        "book_short_name": book_short_name,
        "serial_count": serial_count,
        "avg_chapter_words": avg_chapter_words,
        "update_ts": update_ts,
        "create_ts": create_ts,
        "latest_chapter": last_chapter,
        "role": role,
        "rank_score": rank_score,
        "sub_info": sub_info,
        "author": author if not is_author_rank else title,
        "cover_url": cover,
        "is_author_rank": bool(is_author_rank or not bid),
        "detail_enriched": bool(synopsis or is_author_rank),
    }
    return {
        "rank_num": rank_num,
        "title": title[:60],
        "author": ("" if (is_author_rank and not author) else author)[:40],
        "category": category[:30],
        "synopsis": synopsis[:1500],
        "book_id": bid,
        "book_url": f"{_FQ_WEB_BASE}/page/{bid}" if bid else "",
        "cover_url": cover,
        "stats_text": " · ".join(stats_parts)[:180],
        "detail_json": json.dumps(detail_obj, ensure_ascii=False),
    }


def _collect_entry_book_pairs(entry: Dict[str, Any], depth: int = 0) -> List[Tuple[Dict[str, Any], Dict[str, Any]]]:
    """Yield (book_dict, parent_entry) pairs from a cell entry, handling multi-book arrays & show_type=511 sub-cells."""
    pairs: List[Tuple[Dict[str, Any], Dict[str, Any]]] = []
    if depth > 4:
        return pairs
    # Direct book arrays/dicts on the entry
    for bk in ("book_data", "cell_book_data", "book_list", "books"):
        raw_b = entry.get(bk)
        if isinstance(raw_b, str):
            raw_b = _try_decode_nested_json(raw_b)
        if isinstance(raw_b, list):
            for elem in raw_b:
                if isinstance(elem, str):
                    elem = _try_decode_nested_json(elem)
                if isinstance(elem, dict):
                    inner = elem.get("book_info") or elem.get("book") or elem
                    if isinstance(inner, dict):
                        pairs.append((inner, entry))
        elif isinstance(raw_b, dict):
            inner = raw_b.get("book_info") or raw_b.get("book") or raw_b
            if isinstance(inner, dict):
                pairs.append((inner, entry))
    if pairs:
        return pairs
    # Direct single wrapped book object
    for sk in ("book_info", "book", "item_data"):
        raw_s = entry.get(sk)
        if isinstance(raw_s, str):
            raw_s = _try_decode_nested_json(raw_s)
        if isinstance(raw_s, dict) and (raw_s.get("book_name") or raw_s.get("bookName") or raw_s.get("book_id") or raw_s.get("bookId")):
            pairs.append((raw_s, entry))
    if pairs:
        return pairs
    # Nested sub-cells (common in show_type=511 新书榜 / grouped rank cards)
    for nk in ("cell_data", "sub_cell_data", "sub_cells", "cell_list", "card_list", "cards", "items", "rank_list", "tab_data", "modules", "list"):
        raw_n = entry.get(nk)
        if isinstance(raw_n, str):
            raw_n = _try_decode_nested_json(raw_n)
        if isinstance(raw_n, list):
            for sub in raw_n:
                if isinstance(sub, str):
                    sub = _try_decode_nested_json(sub)
                if isinstance(sub, dict):
                    pairs.extend(_collect_entry_book_pairs(sub, depth + 1))
        elif isinstance(raw_n, dict):
            pairs.extend(_collect_entry_book_pairs(raw_n, depth + 1))
    if pairs:
        return pairs
    # Entry itself is a book object
    if entry.get("book_name") or entry.get("bookName") or entry.get("title"):
        pairs.append((entry, entry))
    return pairs


def parse_fanqie_app_rank_json(
    raw_json: str,
    *,
    algo_type: str = "",
    top_n: int = 30,
) -> List[Dict[str, Any]]:
    """Parse Fanqie App rank API JSON across standard `cell_data[*].book_data[0]`, multi-book / `show_type=511` sub-cells, and recursive fallback."""
    if not raw_json or not raw_json.strip().startswith("{"):
        return []
    try:
        payload = json.loads(raw_json)
    except Exception:
        return []
    if not isinstance(payload, dict):
        return []
    data = payload.get("data")
    if not isinstance(data, dict):
        return []

    is_author_rank = str(algo_type) == "205"
    cap = max(1, min(50, int(top_n or 30)))
    items: List[Dict[str, Any]] = []
    seen: set[str] = set()

    # Priority 1: Structured container lookup on `data.cell_view` (or `data`)
    cell_view = data.get("cell_view") if isinstance(data.get("cell_view"), dict) else data
    containers: List[Dict[str, Any]] = []
    if isinstance(cell_view, dict):
        containers.append(cell_view)
    if cell_view is not data:
        containers.append(data)

    for container in containers:
        if len(items) >= cap:
            break
        for list_key in _APP_RANK_LIST_KEYS:
            raw_list = container.get(list_key)
            if isinstance(raw_list, str):
                raw_list = _try_decode_nested_json(raw_list)
            if not isinstance(raw_list, list) or not raw_list:
                continue
            for entry in raw_list:
                if len(items) >= cap:
                    break
                if isinstance(entry, str):
                    entry = _try_decode_nested_json(entry)
                if not isinstance(entry, dict):
                    continue
                for book, parent_entry in _collect_entry_book_pairs(entry):
                    if len(items) >= cap:
                        break
                    norm = _normalize_single_book_dict(
                        book,
                        parent_entry,
                        is_author_rank=is_author_rank,
                        seen=seen,
                        rank_num=len(items) + 1,
                    )
                    if norm is not None:
                        items.append(norm)
            if items:
                return items

    # Priority 2: Bounded DFS fallback for unfamiliar Fanqie cell layouts (e.g. 新书榜 show_type=511 wrapping books deep inside nested JSON/tabs)
    stack: List[Tuple[Any, Dict[str, Any]]] = [(data, {})]
    visited = 0
    while stack and visited < 15000 and len(items) < cap:
        cur, parent = stack.pop()
        visited += 1
        if isinstance(cur, str):
            nested = _try_decode_nested_json(cur)
            if nested is not None:
                stack.append((nested, parent))
            continue
        if isinstance(cur, list):
            for elem in reversed(cur):
                if isinstance(elem, (dict, list, str)):
                    stack.append((elem, parent))
            continue
        if not isinstance(cur, dict):
            continue

        raw_name = cur.get("book_name") or cur.get("bookName")
        has_name = isinstance(raw_name, str) and not _is_template_placeholder(raw_name)
        has_signal = any(
            k in cur
            and isinstance(cur.get(k), (str, int, float))
            and not isinstance(cur.get(k), bool)
            and (not isinstance(cur.get(k), str) or not _is_template_placeholder(cur.get(k)))
            for k in _BOOK_SIGNAL_KEYS
        )
        if has_name and has_signal:
            norm = _normalize_single_book_dict(
                cur,
                parent,
                is_author_rank=is_author_rank,
                seen=seen,
                rank_num=len(items) + 1,
            )
            if norm is not None:
                items.append(norm)
                continue

        for k, v in reversed(list(cur.items())):
            if k in _SKIP_RECURSIVE_KEYS:
                continue
            if isinstance(v, (dict, list)):
                stack.append((v, cur))
            elif isinstance(v, str) and len(v) >= 2 and v.lstrip().startswith(("{", "[")):
                stack.append((v, cur))

    return items


async def _fetch_single_fanqie_app_rank_page(
    *,
    algo_type: str,
    category_id: str,
    cell_gender: str,
    req_limit: int,
    top_n: int,
) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
    canonical_url = build_fanqie_app_rank_url(
        algo_type=algo_type,
        category_id=category_id,
        cell_gender=cell_gender,
        limit=req_limit,
        offset=0,
    )
    resp = await sanitized_fetch(
        canonical_url,
        method="GET",
        extra_headers={
            "User-Agent": "Mozilla/5.0",
            "Accept": "application/json, text/plain, */*",
        },
        max_body_chars=2500000,
    )
    items: List[Dict[str, Any]] = []
    body_txt = resp.get("body") or ""
    if resp.get("status_code") == 200 and body_txt:
        items = parse_fanqie_app_rank_json(
            body_txt,
            algo_type=algo_type,
            top_n=50 if algo_type == "205" else top_n,
        )
    return resp, items


async def fetch_fanqie_app_rank(
    url: str,
    *,
    top_n: int = 30,
) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
    """Fetch and parse a Fanqie App rank URL directly from backend (no cookies/signatures needed)."""
    parsed = urlparse(url)
    qs = dict(parse_qsl(parsed.query, keep_blank_values=False))
    algo_type = qs.get("algo_type", "101")
    category_id = qs.get("category_id", "0")
    cell_gender = qs.get("cell_gender", "1")
    eff_top_n = 50 if algo_type == "205" else max(1, min(50, int(top_n or 30)))
    req_limit = 50 if algo_type == "205" else max(30, eff_top_n)

    resp, items = await _fetch_single_fanqie_app_rank_page(
        algo_type=algo_type,
        category_id=category_id,
        cell_gender=cell_gender,
        req_limit=req_limit,
        top_n=eff_top_n,
    )
    resp["is_structured_api"] = True

    # Fanqie App 新书榜 (algo_type=108) is a sub_algo_type board: category_id=0 returns empty cell_data
    # + static_configs DSL templates, while specific category_ids return live new-book rankings.
    if not items and str(algo_type) == "108" and str(category_id or "0") in ("0", ""):
        sub_cats = _NEW_BOOK_AGG_CATEGORIES.get(str(cell_gender or "1"), _NEW_BOOK_AGG_CATEGORIES["1"])
        sub_results = await asyncio.gather(
            *[
                _fetch_single_fanqie_app_rank_page(
                    algo_type="108",
                    category_id=cid,
                    cell_gender=cell_gender,
                    req_limit=15,
                    top_n=15,
                )
                for cid in sub_cats
            ],
            return_exceptions=True,
        )
        per_cat_lists: List[List[Dict[str, Any]]] = []
        for sr in sub_results:
            if isinstance(sr, tuple) and sr[1]:
                per_cat_lists.append(sr[1])
        if per_cat_lists:
            # Round-robin across core categories by rank slot, breaking ties by read_num descending
            merged: List[Dict[str, Any]] = []
            seen_ids: set[str] = set()
            max_depth = max(len(lst) for lst in per_cat_lists)
            for slot in range(max_depth):
                slot_candidates: List[Tuple[int, Dict[str, Any]]] = []
                for lst in per_cat_lists:
                    if slot < len(lst):
                        it = lst[slot]
                        key = str(it.get("book_id") or "") or f"title:{it.get('title', '')}"
                        if key in seen_ids:
                            continue
                        read_n = 0
                        try:
                            det = json.loads(it.get("detail_json") or "{}")
                            read_n = int(det.get("read_num") or 0)
                        except Exception:
                            read_n = 0
                        slot_candidates.append((read_n, it))
                slot_candidates.sort(key=lambda pair: -pair[0])
                for _, it in slot_candidates:
                    key = str(it.get("book_id") or "") or f"title:{it.get('title', '')}"
                    if key in seen_ids:
                        continue
                    seen_ids.add(key)
                    copy_it = dict(it)
                    copy_it["rank_num"] = len(merged) + 1
                    merged.append(copy_it)
                    if len(merged) >= eff_top_n:
                        break
                if len(merged) >= eff_top_n:
                    break
            if merged:
                items = merged
                resp["aggregated_sub_categories"] = len(per_cat_lists)
                resp["fallback_note"] = f"番茄APP新书榜总榜接口无直出数据，已自动聚合 {len(per_cat_lists)} 个核心分类新书子榜 Top {len(items)}"

    body_txt = resp.get("body") or ""
    if not items:
        schema_hint = _summarize_fanqie_payload_schema(body_txt) if body_txt else "empty_body"
        preview = re.sub(r"\s+", " ", body_txt).strip()[:200]
        resp["api_empty_detail"] = (
            f"番茄 APP 榜单接口返回 HTTP {resp.get('status_code', 0)}（{resp.get('content_length', len(body_txt))} 字节），"
            f"但未解析出榜单条目。结构摘要：{schema_hint}。返回片段：{preview}"
        )
    return resp, items


def get_fanqie_app_rank_meta() -> Dict[str, Any]:
    return {
        "boards": FANQIE_APP_BOARDS,
        "categories": FANQIE_APP_CATEGORIES,
        "genders": FANQIE_APP_GENDERS,
        "api_url": FANQIE_APP_RANK_API_URL,
        "cell_id": FANQIE_APP_RANK_CELL_ID,
    }
