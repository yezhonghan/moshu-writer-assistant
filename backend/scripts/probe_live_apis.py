"""Live API Field Auditor for Fanqie & Qidian (zero-side-effect probe).

Run locally:
    cd G:\\professional\\code\\moshu-writer-assistant
    .\\backend\\.venv\\Scripts\\python.exe backend\\scripts\\probe_live_apis.py

Outputs:
    backend/data/logs/api_field_audit.json

What it inspects:
1. Fanqie Book Drought Square (`bookmall/cell/change/v1`)
2. Fanqie App Rank API (男频推荐榜 algo_type=101)
3. Fanqie Web Search (warm signed tab in-page fetch, keyword="高武")
4. Fanqie Book Reviews (`novel_comment/book/v1`)
5. Qidian Rank Page (`/rank/yuepiao/`) & Book Detail SSR (`vite-plugin-ssr_pageContext`)

For every endpoint, it recursively collects all raw JSON keys with sample values,
and diffs them against the fields currently consumed by our parsers so zero
high-value fields are missed.
"""

from __future__ import annotations

import asyncio
import json
from pathlib import Path
import re
import sys
import time
from typing import Any, Dict, Set
from urllib.parse import quote

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

from app.config import DATA_DIR  # noqa: E402
from app.services.book_drought_service import DEFAULT_DROUGHT_SOURCE_URL  # noqa: E402
from app.services.browser_fetch_service import browser_eval_warm_tab, find_local_browser  # noqa: E402
from app.services.fanqie_app_rank_service import build_fanqie_app_rank_url  # noqa: E402
from app.services.outbound_service import sanitized_fetch  # noqa: E402
from app.services.rank_crawler_service import (  # noqa: E402
    _FQ_BASE,
    _QD_BASE,
    _build_fanqie_warm_tab_fetch_js,
    _get_cached_cookie,
    _parse_fanqie_search_params,
    fetch_rank_page_smart,
    prewarm_fanqie_session_cookie,
    prewarm_qidian_session_cookie,
)

_UGC_HOST = "https://" + "novel.snssdk.com"


def _collect_schema(obj: Any, prefix: str = "", out: Dict[str, str] | None = None, depth: int = 0) -> Dict[str, str]:
    if out is None:
        out = {}
    if depth > 5 or len(out) > 240:
        return out
    if isinstance(obj, dict):
        for k, v in obj.items():
            key_path = f"{prefix}.{k}" if prefix else str(k)
            if isinstance(v, (dict, list)):
                if isinstance(v, list):
                    out.setdefault(key_path, f"list(len={len(v)})")
                    if v and isinstance(v[0], dict):
                        _collect_schema(v[0], f"{key_path}[0]", out, depth + 1)
                else:
                    out.setdefault(key_path, f"dict(keys={len(v)})")
                    _collect_schema(v, key_path, out, depth + 1)
            else:
                s = str(v)
                if len(s) > 80:
                    s = s[:77] + "..."
                out.setdefault(key_path, s)
    elif isinstance(obj, list) and obj and isinstance(obj[0], dict):
        _collect_schema(obj[0], f"{prefix}[0]", out, depth + 1)
    return out


def _leaf_keys(schema_map: Dict[str, str]) -> Set[str]:
    leaves: Set[str] = set()
    for kp in schema_map.keys():
        leaf = kp.split(".")[-1].replace("[0]", "")
        if leaf:
            leaves.add(leaf)
    return leaves


KNOWN_CONSUMED = {
    "fanqie_drought": {
        "topic_id", "topic_name", "topic_title", "title", "topic_content", "topic_desc", "description",
        "post_count", "save_count", "saved_count", "heat", "heat_score", "topic_cover", "share_url",
        "book_list", "book_data", "recommend_books", "read_count", "like_count", "follow_count",
        "participate_count", "user_count", "book_count", "comment_count", "tags", "category",
    },
    "fanqie_book": {
        "book_id", "bookId", "book_name", "bookName", "author", "authorName", "category", "categoryName",
        "abstract", "book_abstract_v2", "thumb_url", "thumbUri", "creation_status", "creationStatus",
        "word_number", "word_count", "wordNumber", "read_count", "readCount", "score", "score_count",
        "serial_count", "serialCount", "chapterTotal", "last_chapter_title", "lastChapterTitle",
        "last_chapter_update_time", "lastPublishTime", "create_time", "createTime", "role",
        "add_bookshelf_count", "addBookshelfCount", "tags", "tag_list", "category_v2", "pure_category_tags",
        "rank_score", "sub_info", "gender",
    },
    "qidian_book": {
        "bookId", "bookName", "authorName", "intro", "actionStatus", "updChapterName", "wordsCnt",
        "chanName", "subCateName", "bookTags", "authorLevel", "monthTicket", "totalRecommend",
        "weekRecommend", "fansCount", "chapterCnt", "updTime", "isVip",
    },
    "reviews": {
        "reviewId", "threadId", "comment_id", "userName", "nickName", "user_name", "content", "body",
        "text", "subject", "title", "likeCount", "digg_count", "replyCount", "reply_count", "postCount",
        "rate", "score", "star", "createTime", "create_time", "isEssence", "isTop",
        "read_progress", "read_duration_text", "read_time_text",
    },
}


async def run_probe() -> Dict[str, Any]:
    report: Dict[str, Any] = {"probed_at": time.strftime("%Y-%m-%dT%H:%M:%S"), "endpoints": {}}

    # 1. Fanqie Drought Square
    try:
        t0 = time.perf_counter()
        r = await sanitized_fetch(
            DEFAULT_DROUGHT_SOURCE_URL,
            extra_headers={"Accept": "application/json, text/plain, */*", "User-Agent": "Mozilla/5.0"},
            max_body_chars=2500000,
        )
        obj = json.loads(r.get("body") or "{}")
        schema = _collect_schema(obj)
        unconsumed = sorted(_leaf_keys(schema) - KNOWN_CONSUMED["fanqie_drought"])
        report["endpoints"]["fanqie_drought_square"] = {
            "status": r.get("status_code"),
            "elapsed_ms": round((time.perf_counter() - t0) * 1000, 1),
            "key_count": len(schema),
            "unconsumed_leaf_keys": unconsumed[:80],
            "schema_sample": schema,
        }
    except Exception as exc:
        report["endpoints"]["fanqie_drought_square"] = {"error": str(exc)}

    # 2. Fanqie App Rank API (algo_type=101)
    sample_fq_book_id = ""
    try:
        t0 = time.perf_counter()
        u = build_fanqie_app_rank_url("101", "0", "1", 10)
        r = await sanitized_fetch(u, extra_headers={"Accept": "application/json, text/plain, */*", "User-Agent": "Mozilla/5.0"})
        obj = json.loads(r.get("body") or "{}")
        cell_data = (((obj.get("data") or {}).get("cell_view") or {}).get("cell_data")) or []
        first_book = (cell_data[0].get("book_data") or [{}])[0] if cell_data else {}
        sample_fq_book_id = str(first_book.get("book_id") or "")
        schema = _collect_schema(first_book)
        unconsumed = sorted(_leaf_keys(schema) - KNOWN_CONSUMED["fanqie_book"])
        report["endpoints"]["fanqie_app_rank_book"] = {
            "status": r.get("status_code"),
            "elapsed_ms": round((time.perf_counter() - t0) * 1000, 1),
            "sample_book_id": sample_fq_book_id,
            "unconsumed_leaf_keys": unconsumed,
            "schema_sample": schema,
        }
    except Exception as exc:
        report["endpoints"]["fanqie_app_rank_book"] = {"error": str(exc)}

    # 3. Fanqie Warm Tab Search Speed & Schema
    if find_local_browser():
        try:
            await prewarm_fanqie_session_cookie()
            t0 = time.perf_counter()
            search_u = f"{_FQ_BASE}/search/{quote('高武')}"
            params = _parse_fanqie_search_params(search_u)
            wt_res = await browser_eval_warm_tab(
                "fanqie_search",
                f"{_FQ_BASE}/search/",
                _build_fanqie_warm_tab_fetch_js(params, top_n=20),
                timeout_sec=7.0,
            )
            wt_obj = json.loads(wt_res.get("script_result") or "{}")
            p0_txt = (wt_obj.get("pages") or [""])[0]
            p0_obj = json.loads(p0_txt) if p0_txt.strip().startswith("{") else {}
            first_hit = (((p0_obj.get("data") or {}).get("search_book_data_list")) or [{}])[0]
            schema = _collect_schema(first_hit)
            report["endpoints"]["fanqie_warm_tab_search"] = {
                "ok": wt_obj.get("ok"),
                "tab_reused": wt_res.get("tab_reused"),
                "elapsed_ms": round((time.perf_counter() - t0) * 1000, 1),
                "statuses": wt_obj.get("statuses"),
                "unconsumed_leaf_keys": sorted(_leaf_keys(schema) - KNOWN_CONSUMED["fanqie_book"]),
                "schema_sample": schema,
            }
        except Exception as exc:
            report["endpoints"]["fanqie_warm_tab_search"] = {"error": str(exc)}

    # 4. Fanqie Book Reviews (UGC v1)
    if sample_fq_book_id:
        try:
            t0 = time.perf_counter()
            rev_u = f"{_UGC_HOST}/reading/ugc/novel_comment/book/v1?query_type=0&offset=0&count=5&sort=hot&need_hot_comment=1&book_id={sample_fq_book_id}&aid=1967"
            r = await sanitized_fetch(rev_u, extra_headers={"Accept": "application/json, text/plain, */*"})
            obj = json.loads(r.get("body") or "{}")
            schema = _collect_schema(obj)
            report["endpoints"]["fanqie_book_reviews"] = {
                "status": r.get("status_code"),
                "elapsed_ms": round((time.perf_counter() - t0) * 1000, 1),
                "unconsumed_leaf_keys": sorted(_leaf_keys(schema) - KNOWN_CONSUMED["reviews"])[:80],
                "schema_sample": schema,
            }
        except Exception as exc:
            report["endpoints"]["fanqie_book_reviews"] = {"error": str(exc)}

    # 5. Qidian Rank + Detail SSR
    try:
        if find_local_browser():
            await prewarm_qidian_session_cookie()
        t0 = time.perf_counter()
        qd_resp, qd_items = await fetch_rank_page_smart(f"{_QD_BASE}/rank/yuepiao/", "qidian", top_n=5)
        sample_qd_id = str(qd_items[0].get("book_id") or "") if qd_items else ""
        report["endpoints"]["qidian_rank_yuepiao"] = {
            "status": qd_resp.get("status_code"),
            "elapsed_ms": round((time.perf_counter() - t0) * 1000, 1),
            "items_count": len(qd_items),
            "sample_book_id": sample_qd_id,
            "sample_detail_json": qd_items[0].get("detail_json") if qd_items else "",
        }
        if sample_qd_id:
            det_url = f"{_QD_BASE}/book/{sample_qd_id}/"
            ck = _get_cached_cookie(det_url)
            hdrs = {"Cookie": ck} if ck else {}
            r_det = await sanitized_fetch(det_url, extra_headers=hdrs, max_body_chars=500000)
            m_ssr = re.search(r'<script[^>]+id=["\']vite-plugin-ssr_pageContext["\'][^>]*>([\s\S]*?)</script>', r_det.get("body") or "", re.I)
            if m_ssr:
                ssr_obj = json.loads(m_ssr.group(1).strip())
                bi = (((ssr_obj.get("pageContext") or ssr_obj).get("pageProps") or {}).get("pageData") or {}).get("bookInfo") or {}
                schema = _collect_schema(bi)
                report["endpoints"]["qidian_detail_ssr_bookInfo"] = {
                    "status": r_det.get("status_code"),
                    "unconsumed_leaf_keys": sorted(_leaf_keys(schema) - KNOWN_CONSUMED["qidian_book"]),
                    "schema_sample": schema,
                }
    except Exception as exc:
        report["endpoints"]["qidian_probe"] = {"error": str(exc)}

    out_path = DATA_DIR / "logs" / "api_field_audit.json"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"[OK] Audit report written to: {out_path}")
    for name, info in report["endpoints"].items():
        unc = info.get("unconsumed_leaf_keys") if isinstance(info, dict) else None
        print(f" - {name}: status={info.get('status', info.get('ok', 'err'))}, elapsed_ms={info.get('elapsed_ms', '-')}, unconsumed={len(unc) if isinstance(unc, list) else '-'}")
    return report


if __name__ == "__main__":
    asyncio.run(run_probe())
