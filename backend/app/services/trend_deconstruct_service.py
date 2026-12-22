import asyncio
import json
import logging
import math
import re
import time
import uuid
from datetime import datetime
from typing import Any, Dict, List, Optional, Tuple

from bs4 import BeautifulSoup

from ..database import db_session
from .agent_pipeline import locate_excerpt_span
from .browser_fetch_service import browser_dump_dom, find_local_browser, get_runtime_user_agent
from .comment_crawler_service import (
    annotate_exemplar_with_reader_heat,
    apply_reviewed_paragraph_sentiments,
    build_reader_feedback_digest_for_deconstruct,
    flag_high_heat_for_review,
    get_or_fetch_book_reviews,
    get_or_fetch_chapter_comments,
    refresh_reviews_payload_sentiments,
    score_chapter_reader_heat,
)
from .trend_html_parser import (  # noqa: F401 - re-exported for backwards compatibility
    _FQ_UNKNOWN_PUA_WARN_THRESHOLD,
    _LEADING_META_LINE_RE,
    _NAV_ANCHOR_TEXTS,
    _PAYWALL_STUB_HINTS,
    _PROSE_NOISE_CLASS_TOKENS,
    _RELATED_VOLUME_HINTS,
    _TOC_SKIP_ANCESTOR_CLASSES,
    _TOC_SKIP_TITLE_HINTS,
    _TRAILING_NOISE_LINE_RE,
    _clean_prose_lines,
    _clean_qidian_volume_name,
    _decode_fq_checked,
    _extract_fanqie_reader_text_from_html,
    _extract_fanqie_toc_entries_from_ssr,
    _extract_fanqie_toc_from_ssr,
    _extract_paragraphs_from_node,
    _extract_qidian_reader_text_from_html,
    _extract_qidian_toc_entries_from_ssr,
    _extract_qidian_toc_from_ssr,
    _extract_toc_entries,
    _extract_toc_links,
    _has_skip_toc_ancestor,
    _is_qidian_locked_anchor,
    _is_qidian_vip_volume_text,
    _is_related_volume,
    _is_valid_toc_title,
    _normalize_unclosed_p_tags,
    _parse_online_chapter_body,
    _prune_non_prose_nodes,
    _strip_media_and_captions,
    compute_toc_pacing_metrics,
)
from .json_utils import parse_json_robust, strip_think_and_fences
from .llm_service import chat_completion, chat_completion_json
from .outbound_service import RateLimitExceededError, sanitized_fetch
from .rag_service import _strip_think_and_extract_json, analyze_chunk_local, detect_structural_patterns
from .rank_crawler_service import (
    DEFAULT_FANQIE_FEMALE_CATS,
    DEFAULT_FANQIE_GROUPS,
    DEFAULT_FANQIE_MALE_CATS,
    DEFAULT_QIDIAN_BOARDS,
    PRESET_BOARDS,
    PUA_PATTERN,
    _FQ_BASE,
    _QD_BASE,
    _clear_cached_cookie,
    _extract_fanqie_cover_map,
    _get_cached_cookie,
    _is_placeholder_cover_url,
    _is_placeholder_item,
    _match_local_rag_book_id,
    _normalize_img_url,
    _normalize_title,
    _set_cached_cookie,
    detect_platform,
    extract_rank_items,
    fetch_rank_page_smart,
    get_platform_categories,
    maybe_sync_categories_daily,
    parse_fanqie_rank_html,
    parse_qidian_rank_html,
    sync_platform_categories,
)
from .task_manager import (
    cancel_task as tm_cancel_task,
    complete_task as tm_complete_task,
    create_task as tm_create_task,
    fail_task as tm_fail_task,
    is_cancelled as tm_is_cancelled,
    list_tasks as tm_list_tasks,
    track_background_task as tm_track_background_task,
    update_task as tm_update_task,
)

logger = logging.getLogger(__name__)

# Background batch deconstruction job store
TREND_JOBS: Dict[str, Dict[str, Any]] = {}
_MAX_TREND_JOBS = 48
_TREND_JOB_TTL = 3600.0

# Fanqie decoding quality gate threshold is defined in trend_html_parser (_FQ_UNKNOWN_PUA_WARN_THRESHOLD).
_LOW_METADATA_CONFIDENCE_NOTE = "（基于元数据推演，未经正文验证）"


def _prune_trend_jobs() -> None:
    now = time.time()
    terminal = ("done", "error", "cancelled")
    expired = [
        jid
        for jid, info in TREND_JOBS.items()
        if info.get("stage") in terminal and (now - float(info.get("_created_ts", now))) > _TREND_JOB_TTL
    ]
    for jid in expired:
        TREND_JOBS.pop(jid, None)
    if len(TREND_JOBS) > _MAX_TREND_JOBS:
        ordered = sorted(
            TREND_JOBS.items(),
            key=lambda kv: (0 if kv[1].get("stage") in terminal else 1, float(kv[1].get("_created_ts", 0.0))),
        )
        for jid, _ in ordered[: len(TREND_JOBS) - _MAX_TREND_JOBS]:
            TREND_JOBS.pop(jid, None)


def rehydrate_trend_jobs_from_task_store() -> int:
    """Rebuild in-memory TREND_JOBS entries from persisted ``background_tasks`` after a restart.

    Interrupted ``running``/``queued`` batch jobs cannot resume their coroutine,
    so they are surfaced as terminal ``error`` entries with an explicit message
    instead of silently disappearing from the status store. Terminal jobs are
    intentionally skipped (their results live in the report/trend tables).

    This helper is opt-in: call it once during application startup. Returns the
    number of rebuilt entries. Never raises on a malformed/unavailable task table.
    """
    rebuilt = 0
    try:
        tasks = tm_list_tasks(task_type="batch_deconstruct", status="all", limit=200)
    except Exception as exc:
        logger.warning("重建 TREND_JOBS 失败（读取任务表异常）: %s", exc)
        return 0
    now_ts = time.time()
    for task in tasks:
        jid = str(task.get("id") or "")
        if not jid or jid in TREND_JOBS:
            continue
        if str(task.get("status") or "") in ("done", "error", "cancelled"):
            continue
        TREND_JOBS[jid] = {
            "job_id": jid,
            "list_id": 0,
            "stage": "error",
            "progress": int(task.get("progress") or 0),
            "completed": 0,
            "failed": 0,
            "total": 0,
            "chapter_count": 0,
            "current_book": "",
            "detail": "服务重启导致任务中断（原协程无法恢复），请在任务列表中重试",
            "error": "interrupted_by_restart",
            "cancelled": False,
            "trend_report": "",
            "_created_ts": now_ts,
        }
        rebuilt += 1
    if rebuilt:
        _prune_trend_jobs()
    return rebuilt


def _resolve_confidence_label(confidence_level: str) -> str:
    """Map confidence_level to an authoritative human-readable confidence tag."""
    if confidence_level == "low_metadata":
        return "low_metadata_derived: " + _LOW_METADATA_CONFIDENCE_NOTE
    if confidence_level == "medium_online":
        return "online_verified: 基于在线免费章节样本拆解"
    return "fulltext_verified: 基于正文样本拆解"


def _tag_low_metadata_confidence(report_obj: Dict[str, Any]) -> Dict[str, Any]:
    """Mark inference-only fields so low_metadata reports aren't mistaken for fulltext-verified ones."""
    note = _LOW_METADATA_CONFIDENCE_NOTE
    for field in ("reusable_formulas", "style_dna_rules", "new_reusable_formulas", "new_style_dna_rules"):
        vals = report_obj.get(field)
        if isinstance(vals, list):
            report_obj[field] = [
                note + v if isinstance(v, str) and not v.startswith(note) else v for v in vals
            ]
    scene_dna = report_obj.get("scene_style_dna")
    if isinstance(scene_dna, dict):
        report_obj["scene_style_dna"] = {
            k: (note + v if isinstance(v, str) and v.strip() and not v.startswith(note) else v)
            for k, v in scene_dna.items()
        }
    audit = report_obj.get("reader_feedback_audit")
    if isinstance(audit, dict) and isinstance(audit.get("poison_points"), list):
        for pp in audit["poison_points"]:
            if isinstance(pp, dict):
                issue = pp.get("issue")
                if isinstance(issue, str) and not issue.startswith(note):
                    pp["issue"] = note + issue
    if isinstance(report_obj.get("new_poison_points"), list):
        for pp in report_obj["new_poison_points"]:
            if isinstance(pp, dict):
                issue = pp.get("issue")
                if isinstance(issue, str) and not issue.startswith(note):
                    pp["issue"] = note + issue
    report_obj["confidence"] = _resolve_confidence_label("low_metadata")
    return report_obj


def get_trend_job(job_id: str) -> Optional[Dict[str, Any]]:
    return TREND_JOBS.get(job_id)


def cancel_trend_job(job_id: str) -> bool:
    tm_cancel_task(job_id)
    job = TREND_JOBS.get(job_id)
    if not job:
        return False
    job["cancelled"] = True
    if job.get("stage") not in ("done", "error", "cancelled"):
        job["detail"] = "正在终止批量拆书任务（等待当前书籍完成）..."
    return True


def _extract_chapters_from_rag_book(rag_book_id: int, chapter_count: int) -> List[Dict[str, Any]]:
    """Reconstruct ordered chapters from local rag_chunks (chapter_count <= 0 returns all up to 500)."""
    target_limit = 500 if int(chapter_count or 0) <= 0 else max(1, min(500, int(chapter_count)))
    row_limit = 3000 if target_limit > 50 else 900
    with db_session() as conn:
        rows = conn.execute(
            """
            SELECT chapter_title, volume_title, chunk_index, content
            FROM rag_chunks
            WHERE book_id = ?
            ORDER BY chunk_index ASC
            LIMIT ?
            """,
            (rag_book_id, row_limit),
        ).fetchall()
    if not rows:
        return []

    chapters: List[Dict[str, Any]] = []
    cur_title: Optional[str] = None
    cur_vol: str = ""
    cur_parts: List[str] = []

    for r in rows:
        ct = (r["chapter_title"] or "").strip() or f"片段#{r['chunk_index'] + 1}"
        vt = (r["volume_title"] or "").strip()
        if cur_title is None:
            cur_title = ct
            cur_vol = vt
            cur_parts = [r["content"]]
        elif ct == cur_title:
            cur_parts.append(r["content"])
        else:
            chapters.append(
                {"chapter_num": len(chapters) + 1, "title": cur_title, "volume": cur_vol, "content": "\n".join(cur_parts)}
            )
            if len(chapters) >= target_limit:
                break
            cur_title = ct
            cur_vol = vt
            cur_parts = [r["content"]]

    if cur_title is not None and len(chapters) < target_limit and cur_parts:
        chapters.append(
            {"chapter_num": len(chapters) + 1, "title": cur_title, "volume": cur_vol, "content": "\n".join(cur_parts)}
        )

    return chapters[:target_limit]


def _extract_rag_toc_entries(rag_book_id: int, max_count: int = 500) -> List[Dict[str, Any]]:
    """Lightweight TOC listing from local rag_chunks without transferring full chapter body."""
    with db_session() as conn:
        rows = conn.execute(
            """
            SELECT chapter_title, volume_title, chunk_index, char_count
            FROM rag_chunks
            WHERE book_id = ?
            ORDER BY chunk_index ASC
            LIMIT 4000
            """,
            (rag_book_id,),
        ).fetchall()
    if not rows:
        return []
    entries: List[Dict[str, Any]] = []
    cur_title: Optional[str] = None
    cur_vol: str = ""
    cur_chars = 0
    for r in rows:
        ct = (r["chapter_title"] or "").strip() or f"片段#{r['chunk_index'] + 1}"
        vt = (r["volume_title"] or "").strip()
        cc = int(r["char_count"] or 0)
        if cur_title is None:
            cur_title = ct
            cur_vol = vt
            cur_chars = cc
        elif ct == cur_title:
            cur_chars += cc
        else:
            entries.append(
                {
                    "chapter_num": len(entries) + 1,
                    "title": cur_title,
                    "volume": cur_vol,
                    "is_related": _is_related_volume(cur_vol),
                    "cached": True,
                    "char_count": cur_chars,
                }
            )
            if len(entries) >= max_count:
                break
            cur_title = ct
            cur_vol = vt
            cur_chars = cc
    if cur_title is not None and len(entries) < max_count:
        entries.append(
            {
                "chapter_num": len(entries) + 1,
                "title": cur_title,
                "volume": cur_vol,
                "is_related": _is_related_volume(cur_vol),
                "cached": True,
                "char_count": cur_chars,
            }
        )
    return entries[:max_count]


_TOC_MEMORY_CACHE: Dict[str, Tuple[float, List[Dict[str, Any]], str]] = {}
_TOC_CACHE_TTL_SEC = 600.0


def _resolve_book_url(platform: str, book_id: str, book_url: str) -> str:
    target_url = (book_url or "").strip()
    if not target_url and book_id:
        if platform == "qidian":
            target_url = f"{_QD_BASE}/book/{book_id}/"
        elif platform == "fanqie":
            target_url = f"{_FQ_BASE}/page/{book_id}"
    return target_url


def _titles_compatible(toc_title: str, cached_title: str) -> bool:
    """Detect whether a persisted chapter title matches the current TOC slot (auto-heals legacy related-volume offset)."""
    a = re.sub(r"[\s第0-9一二三四五六七八九十百千万两章:：·\-—_【】《》()（）\[\]!?！？.,，。]+", "", toc_title or "")
    b = re.sub(r"[\s第0-9一二三四五六七八九十百千万两章:：·\-—_【】《》()（）\[\]!?！？.,，。]+", "", cached_title or "")
    if not a or not b:
        return True
    if a == b or a in b or b in a:
        return True
    common = set(a) & set(b)
    return len(common) >= max(2, min(len(a), len(b)) // 2)


async def _fetch_online_toc_entries(
    platform: str,
    book_id: str,
    book_url: str,
    *,
    force_refresh: bool = False,
    max_count: int = 500,
) -> Tuple[List[Dict[str, Any]], str, str]:
    """Fetch full free/public TOC entries (story chapters first, related volumes tagged) with in-memory TTL cache."""
    target_url = _resolve_book_url(platform, book_id, book_url)
    if not target_url:
        return [], "", ""

    cache_key = f"{platform}:{book_id or target_url}"
    now_ts = time.time()
    if not force_refresh and cache_key in _TOC_MEMORY_CACHE:
        ts, cached_entries, cached_cookie = _TOC_MEMORY_CACHE[cache_key]
        if (now_ts - ts) <= _TOC_CACHE_TTL_SEC and cached_entries:
            active_ck = _get_cached_cookie(target_url) or cached_cookie
            return [dict(e) for e in cached_entries[:max_count]], active_ck, target_url

    has_browser = bool(find_local_browser())
    active_cookie = _get_cached_cookie(target_url)
    body = ""

    # Qidian PC always returns HTTP 202 WAF without cookies; go straight to CDP if no cached cookie
    should_try_httpx = not (platform == "qidian" and not active_cookie and has_browser)
    if should_try_httpx:
        try:
            extra_headers: Dict[str, str] = {"User-Agent": get_runtime_user_agent()}
            if active_cookie:
                extra_headers["Cookie"] = active_cookie
            page = await sanitized_fetch(target_url, method="GET", extra_headers=extra_headers)
            if page.get("status_code", 0) == 200 and len(page.get("body", "")) >= 400:
                body = page.get("body", "")
            elif active_cookie and page.get("status_code") in (202, 403):
                _clear_cached_cookie(target_url)
                active_cookie = ""
        except Exception as exc:
            logger.info("HTTP book page fetch skipped for %s: %s", target_url, exc)

    entries: List[Dict[str, Any]] = (
        _extract_toc_entries(
            BeautifulSoup(body, "html.parser"),
            platform,
            max_count=max_count,
            raw_html=body,
            book_id=book_id,
            prioritize_story=True,
        )
        if body
        else []
    )

    # CDP headless browser fallback when WAF / JS rendering blocks plain HTTP TOC extraction
    if not entries and has_browser:
        toc_urls = [target_url]
        if platform == "qidian" and book_id:
            toc_urls.append(f"https://m.qidian.com/book/{book_id}/catalog/")
        ready_js = (
            "document.querySelectorAll(\"#allCatalog .catalog-volume a[href*='/chapter/'], #j-catalogWrap a[href*='/chapter/'], .catalog-content-wrap a[href*='/chapter/'], .volume-wrap a[href*='/chapter/'], .chapter-ol a[href*='/chapter/'], li.chapter-li a[href*='/chapter/'], a[href*='/chapter/']\").length >= 3 || Boolean(document.getElementById('vite-plugin-ssr_pageContext'))"
            if platform == "qidian"
            else "document.querySelectorAll(\".page-directory-content a[href*='/reader/'], .chapter-item a[href*='/reader/'], a[href*='/reader/']\").length >= 3"
            if platform == "fanqie"
            else ""
        )
        for cand_toc_url in toc_urls:
            try:
                cdp_res = await browser_dump_dom(cand_toc_url, timeout_sec=11.0, ready_js=ready_js)
                ck_hdr = str(cdp_res.get("cookie_header") or "").strip()
                if ck_hdr:
                    _set_cached_cookie(cand_toc_url, ck_hdr)
                    _set_cached_cookie(target_url, ck_hdr)
                    active_cookie = ck_hdr
                cdp_body = cdp_res.get("body", "")
                if len(cdp_body) >= 400:
                    entries = _extract_toc_entries(
                        BeautifulSoup(cdp_body, "html.parser"),
                        platform,
                        max_count=max_count,
                        raw_html=cdp_body,
                        book_id=book_id,
                        prioritize_story=True,
                    )
                if entries:
                    break
            except Exception as exc:
                logger.info("CDP book TOC fallback skipped for %s: %s", cand_toc_url, exc)

    if entries:
        if len(_TOC_MEMORY_CACHE) >= 120:
            oldest_k = min(_TOC_MEMORY_CACHE.keys(), key=lambda k: _TOC_MEMORY_CACHE[k][0])
            _TOC_MEMORY_CACHE.pop(oldest_k, None)
        _TOC_MEMORY_CACHE[cache_key] = (now_ts, [dict(e) for e in entries], active_cookie)

    return entries, active_cookie, target_url


async def _fetch_single_online_chapter(
    *,
    platform: str,
    target_url: str,
    entry: Dict[str, Any],
    has_browser: bool,
    sem: asyncio.Semaphore,
    cdp_sem: asyncio.Semaphore,
    cookie_box: Dict[str, str],
    min_chars: int = 80,
) -> Optional[Dict[str, Any]]:
    idx = int(entry.get("chapter_num") or 1)
    ch_title = str(entry.get("title") or f"第{idx}章").strip()
    ch_url = str(entry.get("url") or "").strip()
    if not ch_url:
        return None
    eff_min = min(min_chars, 20) if entry.get("is_related") else min_chars

    async with sem:
        ch_body = ""
        rate_limited = False
        for http_attempt in range(2):
            try:
                hdrs: Dict[str, str] = {"Referer": target_url, "User-Agent": get_runtime_user_agent()}
                if cookie_box.get("cookie"):
                    hdrs["Cookie"] = cookie_box["cookie"]
                ch_resp = await sanitized_fetch(ch_url, method="GET", extra_headers=hdrs)
                if ch_resp.get("status_code") == 200:
                    ch_body = ch_resp.get("body", "")
                rate_limited = False
                break
            except RateLimitExceededError:
                rate_limited = True
                if http_attempt == 0:
                    await asyncio.sleep(1.5)
                    continue
                break
            except Exception:
                ch_body = ""
                break

        text, clean_title = _parse_online_chapter_body(platform, ch_body, ch_title) if ch_body else ("", ch_title)

        # Headless browser fallback ONLY for WAF/challenge pages (NEVER on local rate-limit)
        if not rate_limited and (len(text.strip()) < eff_min or len(PUA_PATTERN.findall(text[:2000])) >= 15) and has_browser and platform == "qidian":
            async with cdp_sem:
                try:
                    qd_ch_ready = "Boolean(document.querySelector('main.content, .read-content, #chapterContent, [class*=chapter-content]')) || Boolean(document.getElementById('vite-plugin-ssr_pageContext'))"
                    b_res = await browser_dump_dom(ch_url, timeout_sec=14.0, ready_js=qd_ch_ready)
                    ck_hdr = str(b_res.get("cookie_header") or "").strip()
                    if ck_hdr:
                        _set_cached_cookie(ch_url, ck_hdr)
                        _set_cached_cookie(target_url, ck_hdr)
                        cookie_box["cookie"] = ck_hdr
                    b_body = b_res.get("body", "")
                    if b_body:
                        text, clean_title = _parse_online_chapter_body(platform, b_body, ch_title)
                except Exception:
                    pass

        if len(PUA_PATTERN.findall(text[:2000])) >= 15:
            return None
        if len(text.strip()) < eff_min:
            return None
        cid_val = str(entry.get("chapter_id") or "").strip()
        if not cid_val and ch_url:
            m_cid = re.search(r"/(?:chapter/\d+|reader)/(\d+)", ch_url)
            if m_cid:
                cid_val = m_cid.group(1)
        return {
            "chapter_num": idx,
            "chapter_id": cid_val,
            "title": (clean_title or f"第{idx}章")[:80],
            "content": text.strip(),
            "volume": str(entry.get("volume") or ""),
            "is_related": bool(entry.get("is_related")),
        }


async def _fetch_online_free_chapters(
    platform: str,
    book_id: str,
    book_url: str,
    chapter_count: int,
    *,
    all_free: bool = False,
    skip_chapter_nums: Optional[set] = None,
    force_toc_refresh: bool = False,
) -> List[Dict[str, Any]]:
    """
    Best-effort public free chapter fetcher for Qidian & Fanqie with:
    - Independent TOC extraction (story chapters prioritized over '作品相关' volumes)
    - Support for fetching ALL free chapters (`all_free=True` or `chapter_count <= 0`)
    - Incremental skipping of already-cached chapter_nums
    - Bounded concurrency with consecutive-failure paywall detection
    """
    entries, active_cookie, target_url = await _fetch_online_toc_entries(
        platform=platform,
        book_id=book_id,
        book_url=book_url,
        force_refresh=force_toc_refresh,
        max_count=500,
    )
    if not entries:
        return []

    story_entries = [e for e in entries if not e.get("is_related")]
    pool = story_entries if story_entries else entries
    if all_free or int(chapter_count or 0) <= 0:
        target_entries = pool
    else:
        target_entries = pool[: max(1, int(chapter_count))]

    skip_set = set(skip_chapter_nums or ())
    pending_entries = [e for e in target_entries if int(e["chapter_num"]) not in skip_set]
    if not pending_entries:
        return []

    has_browser = bool(find_local_browser())
    wave_size = 5 if (all_free or len(pending_entries) > 15) else 3
    sem = asyncio.Semaphore(wave_size)
    cdp_sem = asyncio.Semaphore(1)
    cookie_box = {"cookie": active_cookie}
    max_consec_fail = 3 if (all_free or len(pending_entries) > 15) else 2

    fetched: List[Dict[str, Any]] = []
    consecutive_failures = 0
    for wave_start in range(0, len(pending_entries), wave_size):
        wave = pending_entries[wave_start : wave_start + wave_size]
        wave_res = await asyncio.gather(
            *[
                _fetch_single_online_chapter(
                    platform=platform,
                    target_url=target_url,
                    entry=ent,
                    has_browser=has_browser,
                    sem=sem,
                    cdp_sem=cdp_sem,
                    cookie_box=cookie_box,
                )
                for ent in wave
            ]
        )
        for item_ch in wave_res:
            if item_ch is None:
                consecutive_failures += 1
                if consecutive_failures >= max_consec_fail:
                    break
            else:
                consecutive_failures = 0
                fetched.append(item_ch)
        if consecutive_failures >= max_consec_fail:
            break

    return fetched


def _sample_chapter_head_tail(text: str, max_chars: int = 2400) -> str:
    """Preserve opening hook (55%) + climax/ending cliffhanger (45%) so Map-Reduce never drops chapter hooks."""
    txt = (text or "").strip()
    if len(txt) <= max_chars:
        return txt
    head = int(max_chars * 0.55)
    tail = max_chars - head
    return f"{txt[:head]}\n…[中段略去 {len(txt) - max_chars} 字]…\n{txt[-tail:]}"


def _sample_chapter_for_exemplars(
    text: str,
    para_rows: Optional[List[Dict[str, Any]]] = None,
    max_chars: int = 3400,
) -> str:
    """Sample opening + mid-chapter climax/hotspot window + ending hook for exemplar extraction.

    Unlike pure head/tail truncation (which cuts out mid-chapter confrontations and reversals),
    this allocates ~50% of the budget around either the highest non-plot-hole reader comment
    peak or the highest local trope/action/dialogue density paragraph in the chapter middle.
    """
    txt = (text or "").strip()
    if len(txt) <= max_chars:
        return txt
    paras = [p.strip() for p in re.split(r"\n+", txt) if p.strip()]
    if len(paras) < 6:
        return _sample_chapter_head_tail(txt, max_chars)

    n = len(paras)
    peak_idx: Optional[int] = None
    best_comment_heat = -1
    for pr in para_rows or []:
        if str(pr.get("sentiment") or "") == "plot_hole":
            continue
        pidx = int(pr.get("para_index", -1))
        cnt = int(pr.get("comment_count") or 0)
        if 0 <= pidx < n and cnt >= 3 and cnt > best_comment_heat:
            best_comment_heat = cnt
            peak_idx = pidx

    if peak_idx is None:
        mid_start = max(1, n // 5)
        mid_end = min(n - 1, max(mid_start + 1, int(n * 0.85)))
        best_score = -1.0
        for i in range(mid_start, mid_end):
            p = paras[i]
            pats = detect_structural_patterns(p)
            quotes = p.count("“") + p.count("「")
            act_cues = len(re.findall(r"[拳剑刀斩劈刺轰砸退碎爆冷笑沉喝]", p))
            sc = len(pats) * 4.0 + quotes * 1.4 + act_cues * 0.8 + min(1.5, len(p) / 100.0)
            if sc > best_score:
                best_score = sc
                peak_idx = i

    if peak_idx is None:
        peak_idx = n // 2

    selected: set[int] = set()
    head_budget = int(max_chars * 0.25)
    mid_budget = int(max_chars * 0.50)
    tail_budget = max_chars - head_budget - mid_budget

    used = 0
    for i in range(n):
        if used >= head_budget and selected:
            break
        selected.add(i)
        used += len(paras[i]) + 1

    used = 0
    left = peak_idx
    right = peak_idx + 1
    while (left >= 0 or right < n) and used < mid_budget:
        progressed = False
        if left >= 0:
            if left not in selected:
                selected.add(left)
                used += len(paras[left]) + 1
            left -= 1
            progressed = True
        if right < n and used < mid_budget:
            if right not in selected:
                selected.add(right)
                used += len(paras[right]) + 1
            right += 1
            progressed = True
        if not progressed:
            break

    used = 0
    for i in range(n - 1, -1, -1):
        if used >= tail_budget and i != n - 1:
            break
        if i not in selected:
            selected.add(i)
            used += len(paras[i]) + 1

    ordered = sorted(selected)
    out_parts: List[str] = []
    prev_i = -1
    for i in ordered:
        if prev_i != -1 and i > prev_i + 1:
            skipped_chars = sum(len(paras[j]) for j in range(prev_i + 1, i))
            out_parts.append(f"…[中段略去约 {skipped_chars} 字]…")
        out_parts.append(paras[i])
        prev_i = i
    return "\n\n".join(out_parts)


def _merge_metrics_weighted(old_metrics: Dict[str, Any], new_metrics: Dict[str, Any]) -> Dict[str, Any]:
    """Combine stylometric KPIs across initial + continued chapters by weighted chapter counts."""
    c_old = int((old_metrics or {}).get("chapters_count") or 0)
    c_new = int((new_metrics or {}).get("chapters_count") or 0)
    if c_new <= 0:
        return old_metrics or new_metrics
    if c_old <= 0:
        return new_metrics
    total_c = c_old + c_new
    total_chars = int(old_metrics.get("total_chars") or 0) + int(new_metrics.get("total_chars") or 0)
    w_avg = lambda k, nd: round(
        (float(old_metrics.get(k) or 0) * c_old + float(new_metrics.get(k) or 0) * c_new) / total_c, nd
    )
    avg_sl = w_avg("avg_sentence_len", 1)
    short_pr = w_avg("short_para_ratio", 3)
    dial_r = w_avg("dialogue_ratio", 3)
    act_d = w_avg("action_density", 2)
    if avg_sl <= 20 and short_pr >= 0.72:
        pacing = "番茄式极速短段快节奏"
    elif act_d >= 1.4:
        pacing = "高动作密度强冲突流"
    elif dial_r >= 0.42:
        pacing = "高对话群像交锋流"
    else:
        pacing = "起点经典扎实铺垫流"
    return {
        "chapters_count": total_c,
        "total_chars": total_chars,
        "avg_chapter_chars": round(total_chars / max(1, total_c)),
        "dialogue_ratio": dial_r,
        "avg_sentence_len": avg_sl,
        "short_para_ratio": short_pr,
        "action_density": act_d,
        "pacing_profile": pacing,
    }


def compute_chapters_metrics(chapters: List[Dict[str, Any]]) -> Dict[str, Any]:
    """Objective stylometric & pacing KPIs calculated locally before LLM analysis."""
    if not chapters:
        return {
            "chapters_count": 0,
            "total_chars": 0,
            "avg_chapter_chars": 0,
            "dialogue_ratio": 0.0,
            "avg_sentence_len": 0.0,
            "short_para_ratio": 0.0,
            "action_density": 0.0,
            "pacing_profile": "无全文样本（商业元数据推演）",
        }

    joined = "\n\n".join(c["content"] for c in chapters)
    local_meta = analyze_chunk_local(joined)
    paras = [p.strip() for p in re.split(r"\n+", joined) if p.strip()]
    short_paras = sum(1 for p in paras if len(p) <= 60)
    short_para_ratio = round(short_paras / max(1, len(paras)), 3)
    total_chars = len(re.sub(r"\s+", "", joined))
    avg_ch_chars = round(total_chars / max(1, len(chapters)))

    if local_meta["avg_sentence_len"] <= 20 and short_para_ratio >= 0.72:
        pacing = "番茄式极速短段快节奏"
    elif local_meta["action_density"] >= 1.4:
        pacing = "高动作密度强冲突流"
    elif local_meta["dialogue_ratio"] >= 0.42:
        pacing = "高对话群像交锋流"
    else:
        pacing = "起点经典扎实铺垫流"

    return {
        "chapters_count": len(chapters),
        "total_chars": total_chars,
        "avg_chapter_chars": avg_ch_chars,
        "dialogue_ratio": local_meta["dialogue_ratio"],
        "avg_sentence_len": local_meta["avg_sentence_len"],
        "short_para_ratio": short_para_ratio,
        "action_density": local_meta["action_density"],
        "pacing_profile": pacing,
    }


def _build_chapter_digest_for_prompt(
    chapters: List[Dict[str, Any]],
    *,
    total_char_budget: int = 24000,
) -> str:
    """
    Budget chapter text so 3/10/20/custom-N chapters fit cleanly.

    The golden first three chapters are kept in full (no head/tail sampling);
    later chapters get a much larger per-chapter cap than before and any elided
    middle is marked explicitly so the model knows the excerpt is incomplete.
    A global character budget keeps the final prompt from exploding on long books.
    """
    n = len(chapters)
    if n <= 3:
        per_cap = 3000
    elif n <= 10:
        per_cap = 2000
    elif n <= 20:
        per_cap = 1500
    else:
        per_cap = 1200

    blocks: List[str] = []
    # Reserve room for the "\n\n" join separators so the final string stays within budget.
    effective_budget = max(0, int(total_char_budget) - 2 * max(0, len(chapters) - 1))
    used = 0
    for c in chapters:
        txt = c["content"].strip()
        ch_num = c["chapter_num"]
        header = f"=== 第 {ch_num} 章：{c['title']}（约{len(txt)}字）===\n"
        if ch_num <= 3:
            # 黄金三章保留全文，不做头尾截断
            excerpt = txt
        elif len(txt) <= per_cap:
            excerpt = txt
        else:
            head = int(per_cap * 0.58)
            tail = per_cap - head
            excerpt = f"{txt[:head]}\n…[中段略去约 {len(txt) - per_cap} 字]…\n{txt[-tail:]}"

        remaining = max(0, effective_budget - used)
        if remaining <= 0:
            # 预算耗尽：后续章节不再追加（单章中段省略已在 excerpt 中显式标注）
            break
        block = header + excerpt
        if len(block) <= remaining:
            blocks.append(block)
            used += len(block)
        else:
            room = remaining - len(header)
            suffix = "\n…[受总样本预算限制，本章余下内容略去]"
            if room <= len(suffix):
                blocks.append(header + "[受总样本预算限制，本章正文略去]")
            else:
                blocks.append(header + excerpt[: room - len(suffix)] + suffix)
            used = effective_budget
    return "\n\n".join(blocks)


def _compute_book_key(platform: str, book_id: str, title: str) -> str:
    plat = (platform or "custom").strip().lower()
    bid = (book_id or "").strip()
    if bid:
        return f"{plat}:{bid}"
    return f"{plat}:{_normalize_title(title) or title.strip()}"


def _has_valid_report_json(rec: Optional[Dict[str, Any]]) -> bool:
    if not rec:
        return False
    raw = str(rec.get("report_json") or "").strip()
    if not raw:
        return False
    try:
        parsed = json.loads(raw, strict=False)
        return isinstance(parsed, dict) and bool(parsed)
    except Exception:
        return False


def _authors_compatible(a1: str, a2: str) -> bool:
    n1 = _normalize_title(a1)
    n2 = _normalize_title(a2)
    if not n1 or not n2:
        return True
    return n1 == n2 or n1 in n2 or n2 in n1


def _find_existing_book_report(
    *,
    conn: Optional[Any] = None,
    book_key: str = "",
    platform: str = "",
    book_id: str = "",
    title: str = "",
    author: str = "",
    rag_book_id: int = 0,
) -> Optional[Dict[str, Any]]:
    """Find an existing canonical report for the same book (same platform across any board, or self-imported)."""
    eff_plat = (platform or "custom").strip().lower()
    eff_bid = str(book_id or "").strip()
    norm_title = _normalize_title(title)
    eff_rag = int(rag_book_id or 0)

    def _query(c: Any) -> Optional[Dict[str, Any]]:
        rows = c.execute(
            """
            SELECT * FROM book_deconstruct_reports
            ORDER BY CASE WHEN status = 'done' THEN 0 WHEN status = 'running' THEN 1 ELSE 2 END ASC,
                     chapters_analyzed DESC,
                     id DESC
            """
        ).fetchall()
        recs = [dict(r) for r in rows]

        # 1. Exact book_key
        if book_key:
            for r in recs:
                if r.get("book_key") == book_key:
                    return r

        # 2. Same platform + platform book_id
        if eff_bid and eff_plat not in ("", "custom", "local_rag"):
            for r in recs:
                if (r.get("platform") or "").strip().lower() == eff_plat and str(r.get("book_id") or "").strip() == eff_bid:
                    return r

        # 3. Linked rag_book_id (within same platform or bridging self-imported local_rag)
        if eff_rag > 0:
            for r in recs:
                if int(r.get("rag_book_id") or 0) == eff_rag:
                    r_plat = (r.get("platform") or "custom").strip().lower()
                    if r_plat == eff_plat or r_plat == "local_rag" or eff_plat == "local_rag":
                        return r

        # 4. Normalized title + compatible author within same platform OR involving self-imported local_rag
        if norm_title:
            for r in recs:
                if _normalize_title(r.get("title") or "") != norm_title:
                    continue
                r_plat = (r.get("platform") or "custom").strip().lower()
                if not (r_plat == eff_plat or r_plat == "local_rag" or eff_plat == "local_rag"):
                    continue
                if not _authors_compatible(author, str(r.get("author") or "")):
                    continue
                return r
        return None

    if conn is not None:
        return _query(conn)
    with db_session() as c:
        return _query(c)


def _repair_and_parse_json_obj(raw: str) -> Optional[Dict[str, Any]]:
    """Unified JSON object repairer backed by json_utils + deconstruct field-anchor fallback."""
    if not raw or not raw.strip():
        return None
    parsed = parse_json_robust(raw, expect_array=False)
    if isinstance(parsed, dict):
        return parsed

    # Field-level anchor fallback for severely malformed deconstruct JSON
    cleaned = strip_think_and_fences(raw)
    field_keys = [
        "summary_verdict",
        "commercial_packaging",
        "title_formula",
        "logline",
        "target_audience",
        "goldfinger_grade",
        "goldfinger_loop",
        "golden_three_chapters",
        "ch1",
        "ch2",
        "ch3",
        "chapter_beats",
        "pacing_and_expectation",
        "climax_cycle",
        "expectation_ladder",
        "reaction_chain",
        "style_dna_rules",
        "reusable_formulas",
        "world_and_characters",
        "protagonist_profile",
        "world_hook",
    ]
    anchors: List[Tuple[int, int, str]] = []
    for k in field_keys:
        for m in re.finditer(rf'"{k}"\s*:', cleaned):
            anchors.append((m.start(), m.end(), k))
    if anchors:
        anchors.sort(key=lambda x: x[0])
        extracted: Dict[str, str] = {}
        for idx, (_s, val_start, key) in enumerate(anchors):
            if key in (
                "commercial_packaging",
                "golden_three_chapters",
                "pacing_and_expectation",
                "world_and_characters",
            ):
                continue
            val_end = anchors[idx + 1][0] if idx + 1 < len(anchors) else len(cleaned)
            seg = cleaned[val_start:val_end].strip()
            seg = re.sub(r'[\s,\}\]]+$', "", seg).strip()
            if seg.startswith('"'):
                seg = seg[1:]
            if seg.endswith('"'):
                seg = seg[:-1]
            seg = seg.replace('\\"', '"').replace("\\n", "\n").strip()
            if seg:
                extracted[key] = seg
        if extracted.get("summary_verdict") or extracted.get("logline") or extracted.get("ch1"):
            res_obj: Dict[str, Any] = {}
            if extracted.get("summary_verdict"):
                res_obj["summary_verdict"] = extracted["summary_verdict"]
            pkg = {
                k: extracted[k]
                for k in ("title_formula", "logline", "target_audience", "goldfinger_grade", "goldfinger_loop")
                if extracted.get(k)
            }
            if pkg:
                res_obj["commercial_packaging"] = pkg
            g3 = {k: extracted[k] for k in ("ch1", "ch2", "ch3") if extracted.get(k)}
            if g3:
                res_obj["golden_three_chapters"] = g3
            pacing = {
                k: extracted[k]
                for k in ("climax_cycle", "expectation_ladder", "reaction_chain")
                if extracted.get(k)
            }
            if pacing:
                res_obj["pacing_and_expectation"] = pacing
            if extracted.get("reusable_formulas"):
                raw_rf = extracted["reusable_formulas"].lstrip("[").rstrip("]")
                items = [
                    it.strip().strip('"').strip("'")
                    for it in re.split(r'"\s*,\s*"|\n+', raw_rf)
                    if it.strip().strip('"').strip("'")
                ]
                res_obj["reusable_formulas"] = items
            if extracted.get("style_dna_rules"):
                raw_sd = extracted["style_dna_rules"].lstrip("[").rstrip("]")
                sd_items = [
                    it.strip().strip('"').strip("'")
                    for it in re.split(r'"\s*,\s*"|\n+', raw_sd)
                    if it.strip().strip('"').strip("'")
                ]
                res_obj["style_dna_rules"] = sd_items
            res_obj.setdefault("chapter_beats", [])
            res_obj.setdefault("reusable_formulas", [])
            res_obj.setdefault("style_dna_rules", [])
            return res_obj

    try:
        from .system_log_service import record_system_log

        record_system_log(
            f"模型返回 JSON 解析修复失败（原文长度 {len(raw)} 字符）",
            level="PARSE",
            category="parse_error",
            source="trend_deconstruct_service._repair_and_parse_json_obj",
            detail=raw[:2000],
            context={"raw_length": len(raw)},
        )
    except Exception:
        pass
    return None


def _extract_deconstruct_json_robust(raw: str, book_title: str) -> Dict[str, Any]:
    """Never hard-fails on minor LLM formatting issues; wraps clean Markdown prose if JSON fails."""
    obj = _repair_and_parse_json_obj(raw)
    if isinstance(obj, dict) and obj:
        return obj

    # Graceful prose fallback so deconstruction still delivers readable analysis
    cleaned = re.sub(r"<think>[\s\S]*?</think>", "", raw or "", flags=re.IGNORECASE).strip()
    cleaned = re.sub(r"^```(?:json|markdown|md)?\s*", "", cleaned, flags=re.IGNORECASE)
    cleaned = re.sub(r"\s*```$", "", cleaned).strip()
    if not cleaned:
        raise ValueError("模型返回内容为空，请检查 T1/T2 模型 API 配置与余额")
    first_line = next((ln.strip("#* >-") for ln in cleaned.splitlines() if ln.strip()), f"《{book_title}》拆书报告")
    return {
        "summary_verdict": first_line[:180],
        "raw_markdown": cleaned,
        "chapter_beats": [],
        "reusable_formulas": [],
        "style_dna_rules": [],
        "reader_feedback_audit": {"poison_points": []},
    }


def _update_book_report_status(
    report_id: int,
    *,
    status: Optional[str] = None,
    progress: Optional[int] = None,
    progress_detail: Optional[str] = None,
    error_msg: Optional[str] = None,
) -> None:
    fields: List[str] = ["updated_at = ?"]
    vals: List[Any] = [datetime.now().isoformat(timespec="seconds")]
    if status is not None:
        fields.append("status = ?")
        vals.append(status)
    if progress is not None:
        fields.append("progress = ?")
        vals.append(int(progress))
    if progress_detail is not None:
        fields.append("progress_detail = ?")
        vals.append(progress_detail)
    if error_msg is not None:
        fields.append("error_msg = ?")
        vals.append(error_msg)
    vals.append(report_id)
    with db_session() as conn:
        conn.execute(f"UPDATE book_deconstruct_reports SET {', '.join(fields)} WHERE id = ?", vals)


def _extract_item_commercial_profile(item: Dict[str, Any], toc_pacing: Optional[Dict[str, Any]] = None) -> Tuple[Dict[str, Any], str]:
    """Build a structured commercial profile and prompt-ready summary line from `detail_json` + `stats_text` + `toc_pacing`."""
    det: Dict[str, Any] = {}
    raw_det = item.get("detail_json")
    if isinstance(raw_det, dict):
        det = raw_det
    elif isinstance(raw_det, str) and raw_det.strip().startswith("{"):
        try:
            parsed_d = json.loads(raw_det)
            if isinstance(parsed_d, dict):
                det = parsed_d
        except Exception:
            det = {}

    word_num = int(det.get("word_num") or 0)
    read_num = int(det.get("read_num") or 0)
    read_count_all = int(det.get("read_count_all") or 0)
    bookshelf_num = int(det.get("bookshelf_num") or 0)
    shelf_cnt_history = int(det.get("shelf_cnt_history") or 0)
    listen_count = int(det.get("listen_count") or 0)
    keep_publish_days = int(det.get("keep_publish_days") or 0)
    daily_avg_words = int(det.get("daily_avg_words") or 0)
    quality_rate = int(det.get("quality_rate") or 0)
    book_short_name = str(det.get("book_short_name") or "").strip()
    ticket_num = int(det.get("ticket_num") or 0)
    recommend_num = int(det.get("recommend_num") or 0)
    week_recommend_num = int(det.get("week_recommend_num") or 0)
    is_vip = bool(det.get("is_vip"))
    fans_num = int(det.get("fans_num") or 0)
    serial_count = int(det.get("serial_count") or 0)
    avg_ch_words = int(det.get("avg_chapter_words") or 0) or (int(round(word_num / serial_count)) if (word_num > 0 and serial_count > 0) else 0)
    try:
        read_retention_pct = round(float(det.get("read_retention_pct") or 0.0), 1)
    except Exception:
        read_retention_pct = 0.0
    if read_retention_pct <= 0 and read_num > 0 and read_count_all > 0:
        read_retention_pct = round(min(100.0, read_num * 100.0 / read_count_all), 1)
    try:
        shelf_retention_pct = round(float(det.get("shelf_retention_pct") or 0.0), 1)
    except Exception:
        shelf_retention_pct = 0.0
    if shelf_retention_pct <= 0 and bookshelf_num > 0 and shelf_cnt_history > 0:
        shelf_retention_pct = round(min(100.0, bookshelf_num * 100.0 / shelf_cnt_history), 1)
    try:
        listen_ratio_pct = round(float(det.get("listen_ratio_pct") or 0.0), 1)
    except Exception:
        listen_ratio_pct = 0.0
    if listen_ratio_pct <= 0 and listen_count > 0 and read_num > 0:
        listen_ratio_pct = round(listen_count * 100.0 / read_num, 1)
    try:
        score_num = round(float(det.get("score_num") or 0.0), 2)
    except Exception:
        score_num = 0.0
    status = str(det.get("status") or "").strip()
    author_level = str(det.get("author_level") or "").strip()
    role = str(det.get("role") or "").strip()
    tags = [str(t).strip() for t in (det.get("tags") or []) if str(t).strip()][:8]
    update_ts = int(det.get("update_ts") or 0)
    freshness = ""
    if status == "已完结":
        freshness = "已完结"
    elif update_ts > 0:
        days_ago = max(0, int((time.time() - update_ts) // 86400))
        if days_ago <= 3:
            freshness = "高频日更活跃"
        elif days_ago <= 14:
            freshness = f"近{days_ago}天更新"
        elif days_ago >= 30:
            freshness = f"停更约{days_ago}天"
        else:
            freshness = f"{days_ago}天前更新"

    def _fmt_w(n: int, unit: str = "") -> str:
        if n >= 100000000:
            return f"{n / 100000000:.2f}亿{unit}"
        if n >= 10000:
            return f"{n / 10000:.1f}万{unit}"
        return f"{n}{unit}"

    parts: List[str] = []
    if author_level:
        parts.append(f"作者等级:{author_level}")
    if status:
        parts.append(status)
    if word_num > 0:
        tier = "新书期" if word_num <= 300000 else "成长期" if word_num <= 1000000 else "长篇老书"
        parts.append(f"体量:{_fmt_w(word_num, '字')}({tier})")
    elif det.get("word_count"):
        parts.append(f"体量:{det['word_count']}")
    if serial_count > 0:
        parts.append(f"共{serial_count}章" + (f"(章均{avg_ch_words}字)" if avg_ch_words > 0 else ""))
    if read_num > 0:
        ret_s = f"(追读留存{read_retention_pct}%)" if read_retention_pct > 0 else ""
        parts.append(f"在读:{_fmt_w(read_num, '人')}{ret_s}")
    if bookshelf_num > 0:
        sret_s = f"(留存{shelf_retention_pct}%)" if shelf_retention_pct > 0 else ""
        parts.append(f"书架:{_fmt_w(bookshelf_num)}{sret_s}")
    if listen_count > 0:
        lrat_s = f"(占在读{listen_ratio_pct}%)" if listen_ratio_pct > 0 else ""
        parts.append(f"听书:{_fmt_w(listen_count, '人')}{lrat_s}")
    if ticket_num > 0:
        parts.append(f"月票:{_fmt_w(ticket_num)}")
    if recommend_num > 0:
        wrec_s = f"(周推{_fmt_w(week_recommend_num)})" if week_recommend_num > 0 else ""
        parts.append(f"推荐:{_fmt_w(recommend_num)}{wrec_s}")
    elif week_recommend_num > 0:
        parts.append(f"周推:{_fmt_w(week_recommend_num)}")
    if is_vip:
        parts.append("VIP上架")
    if fans_num > 0:
        parts.append(f"粉丝/收藏:{_fmt_w(fans_num)}")
    if score_num > 0:
        parts.append(f"评分:{score_num}分")
    if quality_rate > 0:
        parts.append(f"官方质量分:{quality_rate}")
    if keep_publish_days >= 3:
        dw_s = f"/日均{daily_avg_words}字" if daily_avg_words > 0 else ""
        parts.append(f"连更{keep_publish_days}天{dw_s}")
    elif daily_avg_words > 0:
        parts.append(f"日均{daily_avg_words}字")
    if book_short_name:
        parts.append(f"短书名:{book_short_name}")
    if role:
        parts.append(f"主角:{role}")
    if freshness and freshness != status:
        parts.append(freshness)
    if tags:
        parts.append(f"标签:{'/'.join(tags[:6])}")

    if toc_pacing and isinstance(toc_pacing, dict):
        tp_parts: List[str] = []
        if toc_pacing.get("cadence_label"):
            tp_parts.append(str(toc_pacing["cadence_label"]))
        if int(toc_pacing.get("free_total_words") or 0) > 0:
            tp_parts.append(f"免费体量约{int(toc_pacing['free_total_words']) / 10000:.1f}万字")
        if int(toc_pacing.get("golden3_avg_words") or 0) > 0:
            tp_parts.append(f"前三章均{int(toc_pacing['golden3_avg_words'])}字")
        if float(toc_pacing.get("avg_daily_chapters") or 0) > 0:
            tp_parts.append(f"日均{toc_pacing['avg_daily_chapters']}章")
        if tp_parts:
            parts.append("目录节奏:" + "·".join(tp_parts))

    if not parts and item.get("stats_text"):
        parts.append(str(item["stats_text"]).strip()[:120])

    profile = {
        "word_num": word_num,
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
        "ticket_num": ticket_num,
        "recommend_num": recommend_num,
        "week_recommend_num": week_recommend_num,
        "is_vip": is_vip,
        "fans_num": fans_num,
        "serial_count": serial_count,
        "avg_chapter_words": avg_ch_words,
        "score_num": score_num,
        "status": status,
        "author_level": author_level,
        "role": role,
        "tags": tags,
        "freshness": freshness,
    }
    return profile, " | ".join(parts)


def _derive_item_category_and_tags(item: Dict[str, Any]) -> Tuple[str, List[str], str]:
    """Derive clean category, tag list, and reading/stats text from a rank_items row + board source_name."""
    category = str(item.get("category") or "").strip()
    source_name = str(item.get("source_name") or item.get("list_source_name") or "").strip()
    if not category and source_name:
        if "·" in source_name:
            cand = source_name.split("·")[-1].strip()
            if cand and "榜" not in cand:
                category = cand[:30]
    tags: List[str] = []
    detail_raw = str(item.get("detail_json") or "").strip()
    stats_text = str(item.get("stats_text") or "").strip()
    if detail_raw:
        try:
            dj = json.loads(detail_raw)
            if isinstance(dj, dict):
                for t in dj.get("tags") or []:
                    ts = str(t or "").strip()
                    if ts and ts not in tags:
                        tags.append(ts)
                rc = str(dj.get("read_count") or "").strip()
                if rc and "在读" not in stats_text:
                    stats_text = f"{rc} · {stats_text}".strip(" ·")
        except Exception:
            pass
    if category and category not in tags:
        tags.insert(0, category)
    return category, tags[:10], stats_text


def _save_deconstruct_chapters(
    book_key: str,
    report_id: int,
    chapters: List[Dict[str, Any]],
    source_mode: str,
    replace_all: bool = False,
) -> int:
    """Persist fetched/extracted chapters for reader verification & TXT/MD download."""
    if not book_key or not chapters:
        return 0
    now = datetime.now().isoformat(timespec="seconds")
    saved = 0
    with db_session() as conn:
        if replace_all:
            conn.execute("DELETE FROM deconstruct_chapters WHERE book_key = ?", (book_key,))
        for ch in chapters:
            cnum = int(ch.get("chapter_num") or 0)
            content = str(ch.get("content") or "").strip()
            if cnum <= 0 or not content:
                continue
            title = str(ch.get("title") or f"第{cnum}章").strip()[:120]
            chapter_id = str(ch.get("chapter_id") or "").strip()[:64]
            char_count = len(re.sub(r"\s+", "", content))
            conn.execute(
                """
                INSERT INTO deconstruct_chapters (
                    book_key, report_id, chapter_num, chapter_id, title, content, char_count, source_mode, created_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(book_key, chapter_num) DO UPDATE SET
                    report_id = CASE WHEN excluded.report_id > 0 THEN excluded.report_id ELSE deconstruct_chapters.report_id END,
                    chapter_id = CASE WHEN excluded.chapter_id != '' THEN excluded.chapter_id ELSE deconstruct_chapters.chapter_id END,
                    title = excluded.title,
                    content = excluded.content,
                    char_count = excluded.char_count,
                    source_mode = excluded.source_mode,
                    created_at = excluded.created_at
                """,
                (book_key, int(report_id or 0), cnum, chapter_id, title, content, char_count, source_mode, now),
            )
            saved += 1
    return saved


def _load_persisted_deconstruct_chapters(book_key: str, report_id: int = 0) -> List[Dict[str, Any]]:
    with db_session() as conn:
        rows = conn.execute(
            """
            SELECT chapter_num, chapter_id, title, content, char_count, source_mode, created_at
            FROM deconstruct_chapters
            WHERE book_key = ? OR (? > 0 AND report_id = ?)
            ORDER BY chapter_num ASC
            """,
            (book_key, int(report_id or 0), int(report_id or 0)),
        ).fetchall()
    seen = set()
    out: List[Dict[str, Any]] = []
    for r in rows:
        cn = int(r["chapter_num"])
        if cn in seen:
            continue
        seen.add(cn)
        out.append(dict(r))
    return out


def _load_persisted_deconstruct_chapters_meta(book_key: str, report_id: int = 0) -> Dict[int, Dict[str, Any]]:
    """Lightweight persisted chapter metadata lookup (without transferring chapter body text)."""
    with db_session() as conn:
        rows = conn.execute(
            """
            SELECT chapter_num, title, char_count, source_mode, created_at
            FROM deconstruct_chapters
            WHERE book_key = ? OR (? > 0 AND report_id = ?)
            ORDER BY chapter_num ASC
            """,
            (book_key, int(report_id or 0), int(report_id or 0)),
        ).fetchall()
    out: Dict[int, Dict[str, Any]] = {}
    for r in rows:
        cn = int(r["chapter_num"])
        if cn not in out:
            out[cn] = dict(r)
    return out


async def get_book_toc(
    *,
    platform: str,
    book_id: str,
    book_url: str,
    title: str,
    author: str = "",
    category: str = "",
    stats_text: str = "",
    rag_book_id: int = 0,
    report_id: int = 0,
    force_refresh: bool = False,
) -> Dict[str, Any]:
    """Return full free/public TOC independently of chapter body fetching, annotated with local cache status."""
    book_key = _compute_book_key(platform, book_id, title)
    resolved_url = _resolve_book_url(platform, book_id, book_url)
    persisted_meta = _load_persisted_deconstruct_chapters_meta(book_key, report_id=report_id)
    source_mode = next(iter(persisted_meta.values()))["source_mode"] if persisted_meta else ""

    toc_items: List[Dict[str, Any]] = []
    if rag_book_id > 0:
        toc_items = _extract_rag_toc_entries(rag_book_id, max_count=500)
        if toc_items:
            source_mode = "local_rag_fulltext"

    if not toc_items and (resolved_url or book_id):
        online_entries, _ck, _url = await _fetch_online_toc_entries(
            platform=platform,
            book_id=book_id,
            book_url=resolved_url,
            force_refresh=force_refresh,
            max_count=500,
        )
        if online_entries:
            source_mode = source_mode or "online_free_chapters"
            for e in online_entries:
                cn = int(e["chapter_num"])
                pm = persisted_meta.get(cn)
                is_cached = bool(pm and _titles_compatible(e["title"], pm.get("title") or ""))
                cached_chars = int(pm["char_count"]) if is_cached and pm else 0
                ssr_wc = int(e.get("word_count") or 0)
                toc_items.append(
                    {
                        "chapter_num": cn,
                        "title": e["title"],
                        "volume": str(e.get("volume") or ""),
                        "is_related": bool(e.get("is_related")),
                        "cached": is_cached,
                        "char_count": cached_chars,
                        "word_count": cached_chars if cached_chars > 0 else ssr_wc,
                        "publish_time": str(e.get("publish_time") or ""),
                    }
                )

    if not toc_items and persisted_meta:
        for cn, pm in sorted(persisted_meta.items()):
            cc = int(pm.get("char_count") or 0)
            toc_items.append(
                {
                    "chapter_num": cn,
                    "title": pm.get("title") or f"第{cn}章",
                    "volume": "",
                    "is_related": False,
                    "cached": True,
                    "char_count": cc,
                    "word_count": cc,
                    "publish_time": "",
                }
            )

    story_count = sum(1 for item in toc_items if not item.get("is_related"))
    related_count = sum(1 for item in toc_items if item.get("is_related"))
    cached_count = sum(1 for item in toc_items if item.get("cached"))
    toc_pacing = compute_toc_pacing_metrics(toc_items)
    return {
        "book_key": book_key,
        "title": title,
        "author": author,
        "category": category,
        "stats_text": stats_text,
        "platform": platform,
        "book_id": book_id,
        "book_url": resolved_url,
        "source_mode": source_mode or ("metadata_only" if not toc_items else "online_free_chapters"),
        "total_free_chapters": story_count if story_count > 0 else len(toc_items),
        "total_toc_chapters": len(toc_items),
        "related_chapters_count": related_count,
        "cached_chapters_count": cached_count,
        "toc_pacing": toc_pacing,
        "toc": toc_items,
    }


async def get_or_fetch_single_book_chapter(
    *,
    platform: str,
    book_id: str,
    book_url: str,
    title: str,
    rag_book_id: int = 0,
    report_id: int = 0,
    chapter_num: int = 1,
    force_fetch: bool = False,
) -> Dict[str, Any]:
    """Fetch a single chapter on demand (DB cache hit -> 0ms; miss -> fetch just that 1 chapter & cache)."""
    target_cn = max(1, int(chapter_num or 1))
    book_key = _compute_book_key(platform, book_id, title)
    resolved_url = _resolve_book_url(platform, book_id, book_url)

    # Look up TOC entry if cached in memory to verify title compatibility against stale cache
    expected_title = ""
    cache_key = f"{platform}:{book_id or resolved_url}"
    if cache_key in _TOC_MEMORY_CACHE:
        for e in _TOC_MEMORY_CACHE[cache_key][1]:
            if int(e.get("chapter_num") or 0) == target_cn:
                expected_title = str(e.get("title") or "")
                break

    if not force_fetch:
        with db_session() as conn:
            row = conn.execute(
                """
                SELECT chapter_num, title, content, char_count, source_mode, created_at
                FROM deconstruct_chapters
                WHERE (book_key = ? OR (? > 0 AND report_id = ?)) AND chapter_num = ?
                LIMIT 1
                """,
                (book_key, int(report_id or 0), int(report_id or 0), target_cn),
            ).fetchone()
        if row and (not expected_title or _titles_compatible(expected_title, row["title"] or "")):
            ch_dict = dict(row)
            return {
                "book_key": book_key,
                "source_mode": ch_dict.get("source_mode") or "online_free_chapters",
                "chapter": ch_dict,
            }

    if rag_book_id > 0:
        rag_chapters = _extract_chapters_from_rag_book(rag_book_id, max(target_cn, 50))
        matched = next((c for c in rag_chapters if int(c["chapter_num"]) == target_cn), None)
        if matched:
            _save_deconstruct_chapters(book_key, report_id, [matched], "local_rag_fulltext", replace_all=False)
            cc = len(re.sub(r"\s+", "", matched["content"]))
            return {
                "book_key": book_key,
                "source_mode": "local_rag_fulltext",
                "chapter": {
                    "chapter_num": matched["chapter_num"],
                    "title": matched["title"],
                    "content": matched["content"],
                    "char_count": cc,
                    "source_mode": "local_rag_fulltext",
                },
            }

    entries, active_cookie, target_url = await _fetch_online_toc_entries(
        platform=platform,
        book_id=book_id,
        book_url=resolved_url,
        force_refresh=force_fetch,
        max_count=500,
    )
    entry = next((e for e in entries if int(e.get("chapter_num") or 0) == target_cn), None)
    if not entry:
        raise ValueError(f"目录中未找到第 {target_cn} 章（可能超出免费章节范围）")

    ch_data = await _fetch_single_online_chapter(
        platform=platform,
        target_url=target_url,
        entry=entry,
        has_browser=bool(find_local_browser()),
        sem=asyncio.Semaphore(1),
        cdp_sem=asyncio.Semaphore(1),
        cookie_box={"cookie": active_cookie},
        min_chars=40,
    )
    if not ch_data:
        raise ValueError(f"《{entry['title']}》暂无法在线获取（可能为付费 VIP 章节或触发站点防护）")

    _save_deconstruct_chapters(book_key, report_id, [ch_data], "online_free_chapters", replace_all=False)
    cc = len(re.sub(r"\s+", "", ch_data["content"]))
    return {
        "book_key": book_key,
        "source_mode": "online_free_chapters",
        "chapter": {
            "chapter_num": ch_data["chapter_num"],
            "chapter_id": ch_data.get("chapter_id") or "",
            "title": ch_data["title"],
            "content": ch_data["content"],
            "char_count": cc,
            "source_mode": "online_free_chapters",
        },
    }


async def get_or_fetch_book_chapters(
    *,
    platform: str,
    book_id: str,
    book_url: str,
    title: str,
    author: str = "",
    category: str = "",
    stats_text: str = "",
    rag_book_id: int = 0,
    report_id: int = 0,
    chapter_count: int = 10,
    fetch_if_missing: bool = True,
    force_fetch: bool = False,
    all_free: bool = False,
) -> Dict[str, Any]:
    """Return persisted sample chapters for reading/download, supporting incremental fetch & all_free mode."""
    want_all_free = bool(all_free) or int(chapter_count or 0) <= 0
    target_count = 500 if want_all_free else max(1, min(500, int(chapter_count)))
    book_key = _compute_book_key(platform, book_id, title)
    persisted = [] if force_fetch else _load_persisted_deconstruct_chapters(book_key, report_id=report_id)
    source_mode = persisted[0]["source_mode"] if persisted else ""

    existing_nums = {int(c["chapter_num"]) for c in persisted}
    needs_fetch = force_fetch
    if not needs_fetch and fetch_if_missing:
        if want_all_free:
            needs_fetch = True
        else:
            missing_in_range = [n for n in range(1, target_count + 1) if n not in existing_nums]
            needs_fetch = len(missing_in_range) > 0

    if needs_fetch and (rag_book_id > 0 or book_url or book_id):
        # Detect legacy cache where '作品相关' occupied chapter 1..N when TOC is fetched
        skip_nums: Optional[set] = None if force_fetch else set(existing_nums)
        if not force_fetch and rag_book_id <= 0 and persisted:
            toc_entries, _ck, _u = await _fetch_online_toc_entries(
                platform=platform,
                book_id=book_id,
                book_url=book_url,
                force_refresh=False,
                max_count=500,
            )
            if toc_entries:
                toc_by_num = {int(e["chapter_num"]): e["title"] for e in toc_entries}
                mismatched = {
                    int(c["chapter_num"])
                    for c in persisted
                    if int(c["chapter_num"]) in toc_by_num
                    and not _titles_compatible(toc_by_num[int(c["chapter_num"])], c.get("title") or "")
                }
                if mismatched and skip_nums is not None:
                    skip_nums -= mismatched

        fetched, f_mode = await _fetch_chapters_range(
            platform=platform,
            book_id=book_id,
            book_url=book_url,
            rag_book_id=rag_book_id,
            start_chapter=1,
            end_chapter=0 if want_all_free else target_count,
            try_online_fetch=True,
            all_free=want_all_free,
            skip_chapter_nums=skip_nums,
            force_toc_refresh=force_fetch,
        )
        if fetched:
            _save_deconstruct_chapters(book_key, report_id, fetched, f_mode, replace_all=force_fetch)
            persisted = _load_persisted_deconstruct_chapters(book_key, report_id=report_id)
            source_mode = f_mode

    resolved_url = _resolve_book_url(platform, book_id, book_url)
    total_chars = sum(int(c.get("char_count") or len(re.sub(r"\s+", "", str(c.get("content") or "")))) for c in persisted)
    return {
        "book_key": book_key,
        "title": title,
        "author": author,
        "category": category,
        "stats_text": stats_text,
        "platform": platform,
        "book_id": book_id,
        "book_url": resolved_url,
        "source_mode": source_mode or ("metadata_only" if not persisted else "online_free_chapters"),
        "all_free": want_all_free,
        "chapters_count": len(persisted),
        "total_chars": total_chars,
        "chapters": persisted,
    }


def build_chapters_download_text(
    *,
    title: str,
    author: str,
    category: str,
    book_url: str,
    stats_text: str,
    chapters: List[Dict[str, Any]],
    fmt: str = "txt",
    book_reviews: Optional[List[Dict[str, Any]]] = None,
    para_comments_by_ch: Optional[Dict[int, List[Dict[str, Any]]]] = None,
    include_reviews: bool = False,
) -> str:
    """Format persisted chapters into clean UTF-8 TXT/Markdown, optionally bundling book reviews & chapter-end hot paragraph comments."""
    is_md = fmt.lower() == "md"
    emoji_re = re.compile(r"\[(?:fn|em|emo|face|img)=[^\]]{1,24}\]", re.IGNORECASE)

    def _clean_cm(raw: Any) -> str:
        s = emoji_re.sub("", str(raw or ""))
        return re.sub(r"\s+", " ", s).strip()

    lines: List[str] = []
    if is_md:
        lines.append(f"# 《{title}》")
        meta = [x for x in [f"作者：{author or '未知'}", f"分类：{category or '未分类'}", stats_text] if x]
        lines.append(" | ".join(meta))
        if book_url:
            lines.append(f"\n原书链接：{book_url}")
        lines.append("\n---\n")
    else:
        lines.append(f"《{title}》")
        lines.append(f"作者：{author or '未知'}    分类：{category or '未分类'}")
        if stats_text:
            lines.append(f"数据：{stats_text}")
        if book_url:
            lines.append(f"原址：{book_url}")
        lines.append("=" * 52)
        lines.append("")

    if include_reviews:
        rv_list = [r for r in (book_reviews or []) if _clean_cm(r.get("content"))]
        if rv_list:
            pos_list = [r for r in rv_list if r.get("sentiment") == "positive"]
            neg_list = [r for r in rv_list if r.get("sentiment") == "negative"]
            neu_list = [r for r in rv_list if r.get("sentiment") not in ("positive", "negative")]
            if is_md:
                lines.append("## 读者书评与口碑精选\n")
            else:
                lines.append("【读者书评与口碑精选】")
                lines.append("-" * 36)
            lines.append(
                f"共收录 {len(rv_list)} 条书评（好评 {len(pos_list)} 条 / 吐槽差评 {len(neg_list)} 条 / 其他 {len(neu_list)} 条）"
            )
            lines.append("")

            def _append_review_group(heading_txt: str, heading_md: str, items_grp: List[Dict[str, Any]], cap: int) -> None:
                if not items_grp:
                    return
                lines.append(heading_md if is_md else heading_txt)
                for idx_r, rv in enumerate(items_grp[:cap], start=1):
                    auth = _clean_cm(rv.get("author") or "书友") or "书友"
                    likes = int(rv.get("likes") or 0)
                    rt = float(rv.get("rating") or 0)
                    meta_bits = [auth]
                    if rt > 0:
                        meta_bits.append(f"{rt:g}分")
                    if likes > 0:
                        meta_bits.append(f"赞{likes}")
                    body_r = _clean_cm(rv.get("content"))
                    if is_md:
                        lines.append(f"{idx_r}. **{' · '.join(meta_bits)}**：{body_r}")
                    else:
                        lines.append(f"  {idx_r}. [{' · '.join(meta_bits)}] {body_r}")
                lines.append("")

            _append_review_group("▸ 好评热评：", "### 好评热评", pos_list, 15)
            _append_review_group("▸ 差评与毒点吐槽：", "### 差评与毒点吐槽", neg_list, 15)
            _append_review_group("▸ 其他热评：", "### 其他热评", neu_list, 10)
            lines.append("---\n" if is_md else ("=" * 52 + "\n"))

    para_map_all = para_comments_by_ch or {}
    for ch in chapters:
        ch_num = int(ch.get("chapter_num") or 0)
        ct = str(ch.get("title") or f"第{ch_num or 1}章").strip()
        if not ct.startswith("第") and ch_num:
            ct = f"第{ch_num}章 {ct}"
        body = str(ch.get("content") or "").strip()
        paras = [p.strip() for p in re.split(r"\n+", body) if p.strip()]

        if is_md:
            lines.append(f"## {ct}\n")
        else:
            lines.append(ct)
            lines.append("-" * 36)

        # Always keep the chapter body completely clean and readable with proper paragraph spacing
        if paras:
            lines.append("\n\n".join(paras))
        elif body:
            lines.append(body)

        # Append ONLY real, non-empty hot paragraph comments cleanly at chapter end (never empty shells inline!)
        if include_reviews:
            ch_para_rows = para_map_all.get(ch_num) or []
            rich_rows: List[Tuple[int, Dict[str, Any], List[Dict[str, Any]]]] = []
            for pr in ch_para_rows:
                pidx = int(pr.get("para_index", -1))
                cleaned_comments = [
                    {**cm, "content": _clean_cm(cm.get("content"))}
                    for cm in (pr.get("top_comments") or [])
                    if _clean_cm(cm.get("content"))
                ]
                if pidx >= 0 and cleaned_comments:
                    rich_rows.append((pidx, pr, cleaned_comments))

            if rich_rows:
                rich_rows.sort(key=lambda item: (-int(item[1].get("comment_count") or 0), item[0]))
                selected_rows = sorted(rich_rows[:8], key=lambda item: item[0])
                lines.append("")
                if is_md:
                    lines.append("### 本章热门段评精选\n")
                else:
                    lines.append("── 本章热门段评精选 ──")
                for pidx, pr, cleaned_comments in selected_rows:
                    cnt = int(pr.get("comment_count") or len(cleaned_comments))
                    sent = str(pr.get("sentiment") or "neutral")
                    tag_suffix = (
                        " · 毒点吐槽"
                        if sent == "plot_hole"
                        else " · 高光"
                        if sent == "highlight"
                        else " · 争议"
                        if sent == "controversy"
                        else ""
                    )
                    quote_para = paras[pidx] if 0 <= pidx < len(paras) else ""
                    if len(quote_para) > 46:
                        quote_para = quote_para[:46] + "……"
                    if is_md:
                        lines.append(f"- **第{pidx + 1}段（{cnt}条段评{tag_suffix}）**「{quote_para}」")
                        for cm in cleaned_comments[:3]:
                            c_auth = _clean_cm(cm.get("author") or "书友") or "书友"
                            c_lk = int(cm.get("likes") or 0)
                            lk_str = f" (赞{c_lk})" if c_lk > 0 else ""
                            lines.append(f"  - {c_auth}{lk_str}：{cm['content'][:160]}")
                    else:
                        lines.append(f"  [第{pidx + 1}段 · {cnt}条段评{tag_suffix}]")
                        if quote_para:
                            lines.append(f"  原文：「{quote_para}」")
                        for cm in cleaned_comments[:3]:
                            c_auth = _clean_cm(cm.get("author") or "书友") or "书友"
                            c_lk = int(cm.get("likes") or 0)
                            lk_str = f"(赞{c_lk})" if c_lk > 0 else ""
                            lines.append(f"    · {c_auth}{lk_str}：{cm['content'][:160]}")
                        lines.append("")

        lines.append("\n")
    return "\n".join(lines).strip() + "\n"


def _upsert_book_report_record(
    *,
    book_key: str,
    platform: str,
    book_id: str,
    title: str,
    book_url: str = "",
    author: str = "",
    category: str = "",
    cover_url: str = "",
    synopsis: str = "",
    stats_text: str = "",
    rag_book_id: int = 0,
    tags_json: str = "",
    status: str = "running",
    progress: int = 5,
    progress_detail: str = "准备开始拆书...",
    chapters_analyzed: Optional[int] = None,
    source_mode: Optional[str] = None,
    report_json: Optional[str] = None,
) -> int:
    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        existing = _find_existing_book_report(
            conn=conn,
            book_key=book_key,
            platform=platform,
            book_id=book_id,
            title=title,
            author=author,
            rag_book_id=rag_book_id,
        )
        if existing:
            rid = int(existing["id"])
            existing_plat = str(existing.get("platform") or "").strip().lower()
            next_plat = platform if (existing_plat in ("", "custom", "local_rag") and platform not in ("", "custom", "local_rag")) else (existing.get("platform") or platform)
            conn.execute(
                """
                UPDATE book_deconstruct_reports
                SET platform = ?, book_id = COALESCE(NULLIF(?, ''), book_id),
                    book_url = COALESCE(NULLIF(?, ''), book_url),
                    title = ?,
                    author = COALESCE(NULLIF(?, ''), author),
                    category = COALESCE(NULLIF(?, ''), category),
                    cover_url = COALESCE(NULLIF(?, ''), cover_url),
                    synopsis = COALESCE(NULLIF(?, ''), synopsis),
                    stats_text = COALESCE(NULLIF(?, ''), stats_text),
                    tags_json = CASE WHEN ? NOT IN ('', '[]') THEN ? ELSE tags_json END,
                    rag_book_id = CASE WHEN ? > 0 THEN ? ELSE rag_book_id END,
                    chapters_analyzed = CASE WHEN ? IS NOT NULL THEN ? ELSE chapters_analyzed END,
                    source_mode = COALESCE(NULLIF(?, ''), source_mode),
                    report_json = COALESCE(NULLIF(?, ''), report_json),
                    status = ?, progress = ?, progress_detail = ?, error_msg = '', updated_at = ?
                WHERE id = ?
                """,
                (
                    next_plat,
                    book_id,
                    book_url,
                    title,
                    author,
                    category,
                    cover_url,
                    synopsis,
                    stats_text,
                    tags_json,
                    tags_json,
                    rag_book_id,
                    rag_book_id,
                    chapters_analyzed,
                    chapters_analyzed,
                    source_mode or "",
                    report_json or "",
                    status,
                    progress,
                    progress_detail,
                    now,
                    rid,
                ),
            )
            return rid

        cur = conn.execute(
            """
            INSERT INTO book_deconstruct_reports (
                book_key, platform, book_id, book_url, title, author, category,
                cover_url, synopsis, stats_text, tags_json, rag_book_id,
                status, progress, progress_detail, chapters_analyzed, source_mode,
                report_json, error_msg, created_at, updated_at
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '', ?, ?)
            """,
            (
                book_key,
                platform,
                book_id,
                book_url,
                title,
                author,
                category,
                cover_url,
                synopsis,
                stats_text,
                tags_json or "[]",
                rag_book_id,
                status,
                progress,
                progress_detail,
                int(chapters_analyzed or 0),
                source_mode or "",
                report_json or "",
                now,
                now,
            ),
        )
        return int(cur.lastrowid)


def _sync_report_back_to_rank_items(
    *,
    book_id: str,
    title: str,
    rag_book_id: int,
    chapters_analyzed: int,
    source_mode: str,
    report_json_str: str,
    item_id: Optional[int] = None,
    platform: str = "",
) -> None:
    now = datetime.now().isoformat(timespec="seconds")
    eff_plat = (platform or "").strip().lower()
    set_sql = (
        "SET rag_book_id = CASE WHEN ? > 0 THEN ? ELSE rag_book_id END, "
        "chapters_analyzed = ?, source_mode = ?, deconstruct_report = ?, updated_at = ?"
    )
    update_values = (rag_book_id, rag_book_id, chapters_analyzed, source_mode, report_json_str, now)
    with db_session() as conn:
        updated_ids: set = set()
        if item_id:
            conn.execute(
                f"UPDATE rank_items {set_sql} WHERE id = ?",
                (*update_values, item_id),
            )
            updated_ids.add(int(item_id))

        # Sync across ALL rank lists of the same platform (or all lists when originating from self-imported local_rag)
        rows = conn.execute(
            """
            SELECT i.id, i.book_id, i.title, l.platform AS list_platform
            FROM rank_items i
            JOIN rank_lists l ON l.id = i.list_id
            """
        ).fetchall()
        norm_title = _normalize_title(title)
        clean_bid = str(book_id or "").strip()
        for r in rows:
            rid = int(r["id"])
            if rid in updated_ids:
                continue
            r_plat = str(r["list_platform"] or "").strip().lower()
            if eff_plat and eff_plat != "local_rag" and r_plat and r_plat != eff_plat:
                continue
            same_bid = bool(clean_bid and str(r["book_id"] or "").strip() == clean_bid)
            same_title = bool(norm_title and _normalize_title(r["title"] or "") == norm_title)
            if same_bid or same_title:
                conn.execute(
                    f"UPDATE rank_items {set_sql} WHERE id = ?",
                    (*update_values, rid),
                )
                updated_ids.add(rid)


def _maybe_heal_legacy_raw_markdown_report(rec: Dict[str, Any]) -> Dict[str, Any]:
    """Auto-heal previously saved reports where raw JSON fell back into `raw_markdown` or failed strict parsing."""
    raw_str = rec.get("report_json") or ""
    if not raw_str.strip():
        return rec
    obj: Optional[Dict[str, Any]] = None
    try:
        parsed = json.loads(raw_str, strict=False)
        if isinstance(parsed, dict):
            obj = parsed
    except Exception:
        obj = None

    healed_final: Optional[Dict[str, Any]] = None
    if obj is None:
        repaired = _repair_and_parse_json_obj(raw_str)
        if isinstance(repaired, dict) and (repaired.get("summary_verdict") or repaired.get("commercial_packaging")):
            healed_final = repaired
    else:
        rmd = obj.get("raw_markdown")
        if isinstance(rmd, str) and "{" in rmd and ('"summary_verdict"' in rmd or '"commercial_packaging"' in rmd):
            healed = _repair_and_parse_json_obj(rmd)
            if isinstance(healed, dict) and (healed.get("summary_verdict") or healed.get("commercial_packaging")):
                merged = {k: v for k, v in obj.items() if k != "raw_markdown"}
                merged.update(healed)
                healed_final = merged

    if not healed_final:
        return rec

    new_str = json.dumps(healed_final, ensure_ascii=False)
    rec["report_json"] = new_str
    try:
        with db_session() as conn:
            conn.execute(
                "UPDATE book_deconstruct_reports SET report_json = ? WHERE id = ?",
                (new_str, rec["id"]),
            )
            if rec.get("book_id"):
                conn.execute(
                    "UPDATE rank_items SET deconstruct_report = ? WHERE book_id = ?",
                    (new_str, rec["book_id"]),
                )
            elif rec.get("title"):
                conn.execute(
                    "UPDATE rank_items SET deconstruct_report = ? WHERE title = ?",
                    (new_str, rec["title"]),
                )
    except Exception:
        pass
    return rec


def _enrich_book_report_metadata(rec: Dict[str, Any], conn) -> Dict[str, Any]:
    """Attach parsed tags, cached chapter count, and backfill missing category/stats/book_url from latest rank_items."""
    tags: List[str] = []
    try:
        parsed_t = json.loads(rec.get("tags_json") or "[]")
        if isinstance(parsed_t, list):
            tags = [str(x).strip() for x in parsed_t if str(x).strip()]
    except Exception:
        tags = []

    if not rec.get("category") or not rec.get("stats_text") or not tags or not rec.get("book_url"):
        row_it = None
        if rec.get("book_id"):
            row_it = conn.execute(
                """
                SELECT i.category, i.stats_text, i.detail_json, i.book_url, l.source_name
                FROM rank_items i
                JOIN rank_lists l ON l.id = i.list_id
                WHERE i.book_id = ?
                ORDER BY i.id DESC LIMIT 1
                """,
                (rec["book_id"],),
            ).fetchone()
        if not row_it and rec.get("title"):
            row_it = conn.execute(
                """
                SELECT i.category, i.stats_text, i.detail_json, i.book_url, l.source_name
                FROM rank_items i
                JOIN rank_lists l ON l.id = i.list_id
                WHERE i.title = ?
                ORDER BY i.id DESC LIMIT 1
                """,
                (rec["title"],),
            ).fetchone()
        if row_it:
            cat_d, tags_d, stats_d = _derive_item_category_and_tags(dict(row_it))
            if not rec.get("category") and cat_d:
                rec["category"] = cat_d
            if not rec.get("stats_text") and stats_d:
                rec["stats_text"] = stats_d
            if not rec.get("book_url") and row_it["book_url"]:
                rec["book_url"] = row_it["book_url"]
            for t in tags_d:
                if t not in tags:
                    tags.append(t)

    if rec.get("category") and rec["category"] not in tags:
        tags.insert(0, rec["category"])
    if not rec.get("book_url") and rec.get("book_id"):
        if rec.get("platform") == "qidian":
            rec["book_url"] = f"{_QD_BASE}/book/{rec['book_id']}/"
        elif rec.get("platform") == "fanqie":
            rec["book_url"] = f"{_FQ_BASE}/page/{rec['book_id']}"
    rec["tags"] = tags[:10]

    ch_cnt_row = conn.execute(
        "SELECT COUNT(*) FROM deconstruct_chapters WHERE book_key = ? OR report_id = ?",
        (rec.get("book_key") or "", int(rec.get("id") or 0)),
    ).fetchone()
    rec["cached_chapters_count"] = int(ch_cnt_row[0]) if ch_cnt_row else 0
    return rec


def list_book_reports(
    platform: str = "",
    status: str = "",
    q: str = "",
) -> List[Dict[str, Any]]:
    clauses: List[str] = []
    params: List[Any] = []
    if platform and platform != "all":
        clauses.append("platform = ?")
        params.append(platform)
    if status and status != "all":
        clauses.append("status = ?")
        params.append(status)
    if q and q.strip():
        like = f"%{q.strip()}%"
        clauses.append("(title LIKE ? OR author LIKE ? OR category LIKE ? OR tags_json LIKE ?)")
        params.extend([like, like, like, like])
    where_sql = f"WHERE {' AND '.join(clauses)}" if clauses else ""
    with db_session() as conn:
        rows = conn.execute(
            f"""
            SELECT * FROM book_deconstruct_reports
            {where_sql}
            ORDER BY CASE WHEN status = 'running' THEN 0 ELSE 1 END ASC, updated_at DESC
            LIMIT 200
            """,
            params,
        ).fetchall()
        enriched = [_enrich_book_report_metadata(dict(r), conn) for r in rows]
    return [_maybe_heal_legacy_raw_markdown_report(rec) for rec in enriched]


def get_book_report(report_id: int) -> Optional[Dict[str, Any]]:
    with db_session() as conn:
        row = conn.execute("SELECT * FROM book_deconstruct_reports WHERE id = ?", (report_id,)).fetchone()
        if not row:
            return None
        rec = _enrich_book_report_metadata(dict(row), conn)
    return _maybe_heal_legacy_raw_markdown_report(rec)


def delete_book_report(report_id: int) -> bool:
    with db_session() as conn:
        cur = conn.execute("DELETE FROM book_deconstruct_reports WHERE id = ?", (report_id,))
    return cur.rowcount > 0


def batch_delete_book_reports(report_ids: List[int]) -> int:
    clean_ids = sorted({int(x) for x in (report_ids or []) if int(x) > 0})
    if not clean_ids:
        return 0
    placeholders = ",".join("?" for _ in clean_ids)
    with db_session() as conn:
        cur = conn.execute(
            f"DELETE FROM book_deconstruct_reports WHERE id IN ({placeholders})",
            clean_ids,
        )
    return int(cur.rowcount or 0)


async def _fetch_chapters_range(
    *,
    platform: str,
    book_id: str,
    book_url: str,
    rag_book_id: int,
    start_chapter: int,
    end_chapter: int,
    try_online_fetch: bool,
    all_free: bool = False,
    skip_chapter_nums: Optional[set] = None,
    force_toc_refresh: bool = False,
) -> Tuple[List[Dict[str, Any]], str]:
    """Fetch chapters in inclusive range [start_chapter, end_chapter], or all free chapters when all_free=True."""
    chapters: List[Dict[str, Any]] = []
    source_mode = "metadata_only"
    want_all = bool(all_free) or int(end_chapter or 0) <= 0

    if rag_book_id > 0:
        all_rag = _extract_chapters_from_rag_book(rag_book_id, 0 if want_all else end_chapter)
        sliced = (
            [c for c in all_rag if c["chapter_num"] >= start_chapter]
            if want_all
            else [c for c in all_rag if start_chapter <= c["chapter_num"] <= end_chapter]
        )
        if skip_chapter_nums:
            sliced = [c for c in sliced if c["chapter_num"] not in skip_chapter_nums]
        if sliced:
            return sliced, "local_rag_fulltext"

    if try_online_fetch and (book_url or book_id):
        all_online = await _fetch_online_free_chapters(
            platform=platform,
            book_id=book_id,
            book_url=book_url,
            chapter_count=0 if want_all else end_chapter,
            all_free=want_all,
            skip_chapter_nums=skip_chapter_nums,
            force_toc_refresh=force_toc_refresh,
        )
        sliced = (
            [c for c in all_online if c["chapter_num"] >= start_chapter]
            if want_all
            else [c for c in all_online if start_chapter <= c["chapter_num"] <= end_chapter]
        )
        if sliced:
            return sliced, "online_free_chapters"

    return chapters, source_mode


def _select_exemplar_candidate_chapters(
    chapters: List[Dict[str, Any]],
    max_count: int = 8,
    chapter_heat_map: Optional[Dict[int, int]] = None,
) -> List[Dict[str, Any]]:
    """Stratified selection across the full chapter range: keep opening chapters + peak climax/reader-hot chapters."""
    if len(chapters) <= max_count:
        return chapters
    chosen_idx: List[int] = list(range(min(3, len(chapters))))
    rest = list(range(len(chosen_idx), len(chapters)))
    heat_map = chapter_heat_map or {}
    # Score remaining chapters by action density + dialogue tension + real reader comment heat
    scored_rest: List[Tuple[float, int]] = []
    for idx in rest:
        ch = chapters[idx]
        meta = analyze_chunk_local(ch.get("content", ""))
        intensity = float(meta.get("action_density", 0)) * 1.4 + float(meta.get("dialogue_ratio", 0)) * 3.0
        if "装逼打脸" in (meta.get("tags") or []):
            intensity += 2.0
        heat = int(heat_map.get(int(ch.get("chapter_num") or 0), 0))
        if heat > 0:
            intensity += min(4.0, math.log1p(heat) * 0.9)
        scored_rest.append((intensity, idx))
    scored_rest.sort(key=lambda x: (-x[0], x[1]))
    # Ensure final chapter is also considered for hook exemplars
    final_idx = len(chapters) - 1
    picked_set = set(chosen_idx)
    if final_idx not in picked_set:
        picked_set.add(final_idx)
    for _score, idx in scored_rest:
        if len(picked_set) >= max_count:
            break
        picked_set.add(idx)
    return [chapters[i] for i in sorted(picked_set)]


def _verify_exemplar_verbatim(excerpt: str, preferred_ch_num: int, chapters: List[Dict[str, Any]]) -> Tuple[str, int, bool]:
    """Snap extracted exemplar back to exact verbatim novel prose via 4-tier locator to eliminate LLM hallucination."""
    clean = (excerpt or "").strip()
    if len(clean) < 24:
        return "", preferred_ch_num, False
    # Check preferred chapter first, then all chapters
    ordered = sorted(chapters, key=lambda c: (0 if int(c.get("chapter_num") or 0) == preferred_ch_num else 1))
    for ch in ordered:
        body = str(ch.get("content") or "")
        span = locate_excerpt_span(body, clean)
        if span is not None:
            s0, e0, _tier = span
            verbatim = body[s0:e0].strip()
            if len(verbatim) >= 24:
                return verbatim[:600], int(ch.get("chapter_num") or preferred_ch_num), True
    return clean[:600], preferred_ch_num, False


async def _extract_and_save_exemplars(
    report_id: int,
    book_title: str,
    chapters: List[Dict[str, Any]],
    append: bool = False,
    book_key: str = "",
    para_comments_by_ch: Optional[Dict[int, List[Dict[str, Any]]]] = None,
) -> int:
    """Stage 3.0: Stratified highlight excerpt extraction weighted by real reader paragraph comments."""
    if not chapters or report_id <= 0:
        return 0
    ch_nums = [int(c.get("chapter_num") or 0) for c in chapters if int(c.get("chapter_num") or 0) > 0]
    heat_map = score_chapter_reader_heat(book_key, ch_nums) if book_key else {}
    picked_chapters = _select_exemplar_candidate_chapters(chapters, max_count=8, chapter_heat_map=heat_map)
    ch_content_by_num = {int(c.get("chapter_num") or 0): str(c.get("content") or "") for c in picked_chapters}
    sample_digest = "\n\n".join(
        f"=== 第 {c['chapter_num']} 章：{c['title']} ===\n"
        f"{_sample_chapter_for_exemplars(c['content'], para_rows=(para_comments_by_ch or {}).get(int(c.get('chapter_num') or 0)), max_chars=3400)}"
        for c in picked_chapters
    )

    hot_hints_lines: List[str] = []
    if para_comments_by_ch:
        for c in picked_chapters:
            cn = int(c.get("chapter_num") or 0)
            p_rows = para_comments_by_ch.get(cn) or []
            paras = [p.strip() for p in re.split(r"\n+", str(c.get("content") or "")) if p.strip()]
            for pr in sorted(p_rows, key=lambda x: -int(x.get("comment_count") or 0))[:2]:
                pidx = int(pr.get("para_index", -1))
                cnt = int(pr.get("comment_count") or 0)
                if 0 <= pidx < len(paras) and cnt >= 3:
                    sent = str(pr.get("sentiment") or "neutral")
                    tag = "读者高赞热点" if sent == "highlight" else "读者吐槽毒点（请避开作为正面范本）" if sent == "plot_hole" else "读者热议"
                    hot_hints_lines.append(f"- 第{cn}章第{pidx + 1}段【{tag}·{cnt}评】：{paras[pidx][:90]}")
    hot_hint_block = (
        "\n\n【真实读者段落评论热度参考（优先采纳读者高赞热点段落，严禁把读者集中吐槽的毒点当高光范本）】\n"
        + "\n".join(hot_hints_lines[:10])
        if hot_hints_lines
        else ""
    )

    prompt = [
        {
            "role": "system",
            "content": (
                "你是男频网文金牌拆书师。请从以下爆款书真实正文中，精选 4~6 段最具仿写价值的【高光原文切片】"
                "（覆盖不同场景：开篇立危、压抑铺垫、战斗打斗、群像对话、信息差打脸、高能断章钩子；若提供了读者高赞热点段落优先采纳，避开读者吐槽毒点段落），"
                "原文必须**一字不差直接摘自样本**（严禁改写或拼凑），每段 120~380 字。\n"
                "严格返回合法 JSON 对象：\n"
                '{"exemplars":[{"chapter_num":1,"scene_type":"battle|dialogue|thrill|daily|suspense|scene","pattern_tag":"开篇立危|势利眼打脸|信息差反杀|群像震惊链|悬念断章","technique_note":"30字以内拆解这段的句长节奏/动作密度/情绪手法","excerpt":"原文高光段落"}]}'
            ),
        },
        {
            "role": "user",
            "content": f"作品：《{book_title}》{hot_hint_block}\n\n{sample_digest}",
        },
    ]
    try:
        res = await chat_completion_json(prompt, temperature=0.22, tier="fast")
        items = res.get("exemplars") if isinstance(res, dict) else []
        if not isinstance(items, list) or not items:
            return 0
        now = datetime.now().isoformat(timespec="seconds")
        valid_scenes = ("battle", "dialogue", "thrill", "daily", "suspense", "scene", "global")

        verified_rows: List[Tuple[int, str, str, str, str, int, str, bool]] = []
        fallback_rows: List[Tuple[int, str, str, str, str, int, str, bool]] = []
        for it in items[:6]:
            if not isinstance(it, dict):
                continue
            raw_excerpt = str(it.get("excerpt") or "").strip()
            if len(raw_excerpt) < 40:
                continue
            sc = str(it.get("scene_type") or "global").strip().lower()
            if sc not in valid_scenes:
                sc = "global"
            ch_n = int(it.get("chapter_num") or picked_chapters[0].get("chapter_num") or 1)
            ptag = str(it.get("pattern_tag") or "").strip()[:30]
            tnote = str(it.get("technique_note") or "").strip()[:120]
            snapped, real_ch_n, is_verified = _verify_exemplar_verbatim(raw_excerpt, ch_n, picked_chapters)
            r_heat, r_verdict, is_hole = (
                annotate_exemplar_with_reader_heat(
                    book_key,
                    real_ch_n,
                    snapped,
                    ch_content_by_num.get(real_ch_n, ""),
                )
                if book_key and snapped
                else (0, "", False)
            )
            if is_verified:
                verified_rows.append((real_ch_n, sc, ptag, tnote, snapped, r_heat, r_verdict, is_hole))
            elif snapped:
                fallback_rows.append((real_ch_n, sc, ptag, tnote, snapped, r_heat, r_verdict, is_hole))

        # Prefer strictly verified verbatim excerpts; drop pure plot-hole paragraphs when clean ones exist
        pool = verified_rows if verified_rows else fallback_rows[:3]
        clean_pool = [r for r in pool if not r[7]]
        to_save = clean_pool if clean_pool else pool
        if not to_save:
            return 0
        # Sort highest reader-validated heat first so top exemplars lead the bank
        to_save.sort(key=lambda r: (-int(r[5]), r[0]))

        saved = 0
        with db_session() as conn:
            existing_sigs = set()
            if not append:
                conn.execute("DELETE FROM deconstruct_exemplars WHERE report_id = ?", (report_id,))
            else:
                cur_rows = conn.execute(
                    "SELECT chapter_num, excerpt FROM deconstruct_exemplars WHERE report_id = ?",
                    (report_id,),
                ).fetchall()
                existing_sigs = {(int(r["chapter_num"]), str(r["excerpt"] or "")[:36]) for r in cur_rows}

            for real_ch_n, sc, ptag, tnote, excerpt_txt, r_heat, r_verdict, _is_hole in to_save:
                sig = (real_ch_n, excerpt_txt[:36])
                if sig in existing_sigs:
                    continue
                existing_sigs.add(sig)
                conn.execute(
                    """
                    INSERT INTO deconstruct_exemplars
                        (report_id, book_title, chapter_num, scene_type, pattern_tag, technique_note, excerpt, reader_heat, reader_verdict, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (report_id, book_title, real_ch_n, sc, ptag, tnote, excerpt_txt[:600], int(r_heat), r_verdict[:120], now),
                )
                saved += 1

            # Keep per-report exemplar bank bounded to top 12 entries (prioritizing reader-validated heat)
            if append:
                conn.execute(
                    """
                    DELETE FROM deconstruct_exemplars
                    WHERE report_id = ? AND id NOT IN (
                        SELECT id FROM deconstruct_exemplars WHERE report_id = ? ORDER BY reader_heat DESC, id DESC LIMIT 12
                    )
                    """,
                    (report_id, report_id),
                )
        return saved
    except Exception:
        return 0


async def _collect_reader_feedback_for_deconstruct(
    *,
    platform: str,
    book_id: str,
    book_url: str,
    title: str,
    book_key: str,
    chapters: List[Dict[str, Any]],
    try_online_fetch: bool,
) -> Tuple[Optional[Dict[str, Any]], Dict[int, List[Dict[str, Any]]]]:
    """Concurrently gather book-level reviews & Qidian paragraph comments with strict timeout safety."""
    if not try_online_fetch or platform not in ("qidian", "fanqie") or not (book_id or book_url):
        return None, {}

    reviews_payload: Optional[Dict[str, Any]] = None
    para_by_ch: Dict[int, List[Dict[str, Any]]] = {}

    async def _fetch_reviews_safe() -> Optional[Dict[str, Any]]:
        try:
            return await asyncio.wait_for(
                get_or_fetch_book_reviews(
                    platform=platform,
                    book_id=book_id,
                    book_url=book_url,
                    title=title,
                    book_key=book_key,
                    force_refresh=False,
                ),
                timeout=12.0,
            )
        except Exception as exc:
            logger.debug("Deconstruct book reviews fetch skipped for %s: %s", title, exc)
            return None

    async def _fetch_para_safe(ch: Dict[str, Any]) -> Tuple[int, List[Dict[str, Any]]]:
        cn = int(ch.get("chapter_num") or 0)
        cid = str(ch.get("chapter_id") or "")
        try:
            res = await asyncio.wait_for(
                get_or_fetch_chapter_comments(
                    platform=platform,
                    book_id=book_id,
                    book_url=book_url,
                    book_key=book_key,
                    chapter_num=cn,
                    chapter_id=cid,
                    top_hot_paras=4,
                    force_refresh=False,
                ),
                timeout=12.0,
            )
            return cn, list(res.get("paragraphs") or [])
        except Exception as exc:
            logger.debug("Deconstruct chapter %s comments skipped: %s", cn, exc)
            return cn, []

    tasks: List[Any] = [_fetch_reviews_safe()]
    target_chs = chapters[:6] if platform == "qidian" else []
    for ch in target_chs:
        tasks.append(_fetch_para_safe(ch))

    results = await asyncio.gather(*tasks, return_exceptions=True)
    if results and isinstance(results[0], dict):
        reviews_payload = results[0]
    for item in results[1:]:
        if isinstance(item, tuple) and item[1]:
            para_by_ch[int(item[0])] = item[1]
    return reviews_payload, para_by_ch


async def _reverify_high_heat_reader_feedback(
    book_key: str,
    reviews_payload: Optional[Dict[str, Any]],
    para_comments_by_ch: Dict[int, List[Dict[str, Any]]],
    threshold: int = 10,
) -> Dict[str, Any]:
    """Run a single batched fast-LLM sentiment check on high-like comments flagged by flag_high_heat_for_review.

    Dictionary heuristics frequently misread sarcasm, negated praise ("无毒点"), or mock-complaints
    ("熬夜追更太毒了"). Overwriting high-like labels before building the feedback digest and
    reclassifying paragraph verdicts prevents inverted heat signals from polluting deconstruction.
    """
    targets: List[Tuple[str, Dict[str, Any], int]] = []

    reviews = (reviews_payload or {}).get("reviews") or []
    if isinstance(reviews, list) and reviews:
        flagged_r = flag_high_heat_for_review(reviews, threshold=threshold)
        flagged_r.sort(
            key=lambda i: -int(reviews[i].get("likes") if reviews[i].get("likes") is not None else reviews[i].get("like_count") or 0)
        )
        for idx in flagged_r[:15]:
            targets.append(("review", reviews[idx], 0))

    para_candidates: List[Tuple[int, int, Dict[str, Any]]] = []
    for ch_num in sorted((para_comments_by_ch or {}).keys()):
        for pr in para_comments_by_ch.get(ch_num) or []:
            top_c = pr.get("top_comments") or []
            if not isinstance(top_c, list) or not top_c:
                continue
            for idx in flag_high_heat_for_review(top_c, threshold=threshold):
                cm = top_c[idx]
                likes = cm.get("likes") if cm.get("likes") is not None else cm.get("like_count", 0)
                try:
                    like_n = int(likes or 0)
                except (TypeError, ValueError):
                    like_n = 0
                para_candidates.append((like_n, ch_num, cm))
    para_candidates.sort(key=lambda x: -x[0])
    for _likes, ch_num, cm in para_candidates[:15]:
        targets.append(("para", cm, ch_num))

    if not targets:
        return {"flagged": 0, "updated": 0}

    prompt_lines: List[str] = []
    for tid, (kind, cm, ch_num) in enumerate(targets):
        likes = cm.get("likes") if cm.get("likes") is not None else cm.get("like_count", 0)
        cur_sent = str(cm.get("sentiment") or "neutral")
        rating = cm.get("rating")
        rate_hint = f" | 评分:{rating}" if rating else ""
        src_tag = "书评" if kind == "review" else f"第{ch_num}章段评"
        snippet = str(cm.get("content") or "").replace("\n", " ").strip()[:180]
        prompt_lines.append(f"- id={tid} [{src_tag} | 赞{likes}{rate_hint} | 初判:{cur_sent}] {snippet}")

    prompt = [
        {
            "role": "system",
            "content": (
                "你是网文读者评论情绪复核官。请判断每条高赞评论的真实态度（positive=好评/催更/玩梗赞美，"
                "negative=批评/劝退/吐槽毒点/逻辑硬伤，neutral=纯打卡/无明显褒贬）。"
                "注意识别反话（如“太上头毒死我了”“好看得想寄刀片”实为 positive）与否定前缀（如“无毒点”实为 positive）。"
                "严格返回 JSON，不要输出多余文字。"
            ),
        },
        {
            "role": "user",
            "content": (
                "请复核以下高赞评论的真实情绪：\n"
                + "\n".join(prompt_lines)
                + '\n\n返回严格 JSON：{"verdicts":[{"id":0,"sentiment":"positive|negative|neutral"}]}'
            ),
        },
    ]

    try:
        res = await asyncio.wait_for(
            chat_completion_json(prompt, temperature=0.1, tier="fast"),
            timeout=10.0,
        )
    except Exception as exc:
        logger.debug("High-heat comment AI second-pass skipped: %s", exc)
        return {"flagged": len(targets), "updated": 0, "degraded": True}

    raw_items: Any = []
    if isinstance(res, dict):
        raw_items = res.get("verdicts") or res.get("items") or []
    elif isinstance(res, list):
        raw_items = res
    if not isinstance(raw_items, list):
        return {"flagged": len(targets), "updated": 0}

    valid_sents = {"positive", "negative", "neutral"}
    updated = 0
    reviews_changed = False
    updated_para_chapters: set[int] = set()

    for item in raw_items:
        if not isinstance(item, dict):
            continue
        try:
            tid = int(item.get("id"))
        except (TypeError, ValueError):
            continue
        if tid < 0 or tid >= len(targets):
            continue
        new_sent = str(item.get("sentiment") or "").strip().lower()
        if new_sent not in valid_sents:
            continue
        kind, cm, ch_num = targets[tid]
        old_sent = str(cm.get("sentiment") or "")
        if new_sent != old_sent:
            cm["sentiment"] = new_sent
            updated += 1
            if kind == "review":
                reviews_changed = True
            elif kind == "para" and ch_num > 0:
                updated_para_chapters.add(ch_num)

    if reviews_changed and isinstance(reviews_payload, dict):
        refresh_reviews_payload_sentiments(reviews_payload)
        if book_key:
            try:
                with db_session() as conn:
                    for kind, cm, _ in targets:
                        if kind == "review" and cm.get("review_id") and cm.get("sentiment") in valid_sents:
                            conn.execute(
                                "UPDATE book_reviews SET sentiment = ? WHERE book_key = ? AND review_id = ?",
                                (cm["sentiment"], book_key, str(cm["review_id"])),
                            )
            except Exception:
                pass

    if updated_para_chapters:
        apply_reviewed_paragraph_sentiments(
            book_key, para_comments_by_ch, updated_chapters=updated_para_chapters
        )

    return {"flagged": len(targets), "updated": updated}


async def _run_map_reduce_beats(
    *,
    chapters: List[Dict[str, Any]],
    book_title: str,
    report_id: int,
    initial_rolling_context: str = "",
    para_comments_by_ch: Optional[Dict[int, List[Dict[str, Any]]]] = None,
    progress_base: int = 30,
    progress_span: int = 12,
    stage_label: str = "滑动上下文精拆进度",
) -> Tuple[List[Dict[str, Any]], Dict[str, Any]]:
    """Shared Map-Reduce beat extraction with 3-part chapter sampling, 480-char clue carryover & 1x retry."""
    beats: List[Dict[str, Any]] = []
    coverage: Dict[str, Any] = {
        "enabled": bool(chapters) and len(chapters) >= 6,
        "succeeded": 0,
        "total": 0,
        "failed_batches": [],
        "coverage_ratio": 1.0,
    }
    if not chapters or len(chapters) < 6:
        return beats, coverage

    batch_size = 4
    batches = [chapters[i : i + batch_size] for i in range(0, len(chapters), batch_size)]
    coverage["total"] = len(batches)
    rolling_context = (initial_rolling_context or "").strip()[:480]

    for b_idx, batch_chs in enumerate(batches, start=1):
        b_digest = "\n\n".join(
            f"=== 第 {c['chapter_num']} 章：{c['title']}（约{len(c['content'])}字）===\n"
            f"{_sample_chapter_for_exemplars(c['content'], para_rows=(para_comments_by_ch or {}).get(int(c.get('chapter_num') or 0)), max_chars=2800)}"
            for c in batch_chs
        )
        prev_ctx_note = (
            f"【前一批次主线、势力与未回收伏笔账本接力】\n{rolling_context}\n\n"
            if rolling_context
            else ""
        )
        b_prompt = [
            {
                "role": "system",
                "content": (
                    "你是起点/番茄拆书专家。请结合前批伏笔接力，对以下连续章节逐章提炼真实节拍，必须给出具体角色名/道具名/事件证据，严禁空泛套话。\n"
                    "严格返回 JSON 对象：\n"
                    '{"batch_carryover":"360字以内结构化接力：主线进度 | 关键人物状态 | 未回收长线伏笔清单（便于跨章识别回收）","beats":[{"chapter_num":1,"title":"章名","role":"立危开篇/压抑铺垫/金手指激活/小高潮打脸/悬念断章","setup_cost":"本拍或前序压抑代价/困境","info_asymmetry":"主角与配角的信息差落差","conflict":"核心矛盾(含具体人物与事件)","payoff":"爽点或实质收益兑现","hook":"章末断章钩子","pacing_score":8}]}'
                ),
            },
            {"role": "user", "content": f"作品：《{book_title}》\n{prev_ctx_note}{b_digest}"},
        ]
        batch_ok = False
        last_exc: Optional[Exception] = None
        for attempt in (1, 2):
            try:
                res = await chat_completion_json(b_prompt, temperature=0.25, tier="fast")
                if isinstance(res, dict):
                    if isinstance(res.get("beats"), list):
                        beats.extend(b for b in res["beats"] if isinstance(b, dict))
                    carry = str(res.get("batch_carryover") or "").strip()
                    if carry:
                        rolling_context = carry[:480]
                batch_ok = True
                break
            except Exception as exc:
                last_exc = exc
                if attempt == 1:
                    logger.warning(
                        "Map-Reduce 批次 %d/%d（《%s》）解析失败，准备重试一次: %s",
                        b_idx,
                        len(batches),
                        book_title,
                        exc,
                    )
        if batch_ok:
            coverage["succeeded"] += 1
        else:
            coverage["failed_batches"].append(b_idx)
            logger.warning(
                "Map-Reduce 批次 %d/%d（《%s》）重试后仍失败，已跳过: %s",
                b_idx,
                len(batches),
                book_title,
                last_exc,
            )
        pct = progress_base + int((b_idx / max(1, len(batches))) * progress_span)
        _update_book_report_status(
            report_id,
            progress=pct,
            progress_detail=f"{stage_label}：{b_idx}/{len(batches)} 组...",
        )

    beats.sort(key=lambda x: int(x.get("chapter_num") or 0))
    coverage["coverage_ratio"] = round(coverage["succeeded"] / max(1, len(batches)), 3)
    if coverage["failed_batches"]:
        logger.warning(
            "《%s》Map-Reduce 覆盖率 %d/%d（%.1f%%），失败批次: %s",
            book_title,
            coverage["succeeded"],
            len(batches),
            coverage["coverage_ratio"] * 100,
            coverage["failed_batches"],
        )
    return beats, coverage


async def deconstruct_rank_item(
    item_id: int,
    chapter_count: int = 3,
    try_online_fetch: bool = True,
    report_id: Optional[int] = None,
    item_override: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """
    Professional commercial webnovel deconstruction for a single rank item (or standalone report retry)
    covering the first `chapter_count` chapters (3 / 10 / 20 / custom N).
    Always persists/updates the unified `book_deconstruct_reports` row for this book.
    """
    chapter_count = max(1, min(50, int(chapter_count)))
    if item_override is not None:
        item = dict(item_override)
    else:
        with db_session() as conn:
            row = conn.execute(
                """
                SELECT i.*, l.platform, l.source_name
                FROM rank_items i
                JOIN rank_lists l ON i.list_id = l.id
                WHERE i.id = ?
                """,
                (item_id,),
            ).fetchone()
        if not row:
            raise ValueError("未找到对应的榜单书籍")
        item = dict(row)
    platform = item.get("platform") or detect_platform(item.get("book_url", ""), item.get("source_name", ""))
    platform_label = "起点中文网" if platform == "qidian" else "番茄小说" if platform == "fanqie" else "自定义榜单"
    book_id = str(item.get("book_id") or "")
    book_url = str(item.get("book_url") or "")
    if not book_url and book_id:
        if platform == "qidian":
            book_url = f"{_QD_BASE}/book/{book_id}/"
        elif platform == "fanqie":
            book_url = f"{_FQ_BASE}/page/{book_id}"
    rag_book_id = int(item.get("rag_book_id") or 0) or _match_local_rag_book_id(item["title"])
    book_key = _compute_book_key(platform, book_id, item["title"])
    derived_cat, derived_tags, derived_stats = _derive_item_category_and_tags(item)
    tags_json_str = json.dumps(derived_tags, ensure_ascii=False)

    existing_rec = get_book_report(report_id) if report_id is not None else _find_existing_book_report(
        book_key=book_key,
        platform=platform,
        book_id=book_id,
        title=item["title"],
        author=item.get("author", ""),
        rag_book_id=rag_book_id,
    )
    if existing_rec:
        book_key = str(existing_rec.get("book_key") or book_key)
        existing_max = int(existing_rec.get("chapters_analyzed") or 0)
        if existing_max > 0 and _has_valid_report_json(existing_rec) and (
            existing_rec.get("status") == "done" or report_id is None
        ):
            # Sync newer rag_book_id / metadata non-destructively
            if rag_book_id > 0 and int(existing_rec.get("rag_book_id") or 0) <= 0:
                with db_session() as conn:
                    conn.execute(
                        "UPDATE book_deconstruct_reports SET rag_book_id = ?, updated_at = ? WHERE id = ?",
                        (rag_book_id, datetime.now().isoformat(timespec="seconds"), int(existing_rec["id"])),
                    )
            eff_rag = int(existing_rec.get("rag_book_id") or 0) or rag_book_id
            eff_report_str = str(existing_rec.get("report_json") or "")
            eff_mode = str(existing_rec.get("source_mode") or "")
            _sync_report_back_to_rank_items(
                book_id=str(existing_rec.get("book_id") or book_id),
                title=existing_rec["title"],
                rag_book_id=eff_rag,
                chapters_analyzed=existing_max,
                source_mode=eff_mode,
                report_json_str=eff_report_str,
                item_id=item_id if item_id > 0 else None,
                platform=str(existing_rec.get("platform") or platform),
            )
            if chapter_count <= existing_max:
                return {
                    "item_id": item_id,
                    "report_id": int(existing_rec["id"]),
                    "report": json.loads(eff_report_str, strict=False),
                    "already_deconstructed": True,
                    "reused_existing": True,
                    "action": "reused_existing",
                    "chapters_analyzed": existing_max,
                    "next_start_chapter": existing_max + 1,
                }
            # Append only subsequent chapters (existing_max + 1 .. chapter_count)
            cont_res = await _run_continue_deconstruct(
                int(existing_rec["id"]),
                add_chapters=chapter_count - existing_max,
                try_online_fetch=try_online_fetch,
            )
            return {
                "item_id": item_id,
                "report_id": int(existing_rec["id"]),
                "report": cont_res["report"],
                "reused_existing": True,
                "action": "continued",
                "start_chapter": existing_max + 1,
                "end_chapter": chapter_count,
                "existing_chapters": existing_max,
            }

    if report_id is None:
        report_id = _upsert_book_report_record(
            book_key=book_key,
            platform=platform,
            book_id=book_id,
            book_url=book_url,
            title=item["title"],
            author=item.get("author", ""),
            category=derived_cat,
            cover_url=item.get("cover_url", ""),
            synopsis=item.get("synopsis", ""),
            stats_text=derived_stats,
            tags_json=tags_json_str,
            rag_book_id=rag_book_id,
            status="running",
            progress=12,
            progress_detail=f"正在获取《{item['title']}》前 {chapter_count} 章样本...",
        )
    else:
        _update_book_report_status(
            report_id,
            status="running",
            progress=15,
            progress_detail=f"正在获取《{item['title']}》前 {chapter_count} 章样本...",
        )

    try:
        chapters, source_mode = await _fetch_chapters_range(
            platform=platform,
            book_id=book_id,
            book_url=book_url,
            rag_book_id=rag_book_id,
            start_chapter=1,
            end_chapter=chapter_count,
            try_online_fetch=try_online_fetch,
        )
        if chapters:
            _save_deconstruct_chapters(book_key, report_id, chapters, source_mode, replace_all=True)

        # Optionally collect real reader feedback (book reviews + Qidian paragraph comments) when enabled in settings
        from .llm_service import is_reviews_in_ai_enabled

        use_reviews_in_ai = is_reviews_in_ai_enabled()
        if use_reviews_in_ai:
            reviews_payload, para_comments_by_ch = await _collect_reader_feedback_for_deconstruct(
                platform=platform,
                book_id=book_id,
                book_url=book_url,
                title=item["title"],
                book_key=book_key,
                chapters=chapters,
                try_online_fetch=try_online_fetch,
            )
            await _reverify_high_heat_reader_feedback(
                book_key,
                reviews_payload,
                para_comments_by_ch,
            )
            reader_feedback_digest, reader_feedback_stats = build_reader_feedback_digest_for_deconstruct(
                chapters=chapters,
                book_reviews_payload=reviews_payload,
                para_comments_by_ch=para_comments_by_ch,
            )
        else:
            reviews_payload, para_comments_by_ch = None, {}
            reader_feedback_digest, reader_feedback_stats = "", {
                "reviews_count": 0,
                "positive_reviews": 0,
                "negative_reviews": 0,
                "total_para_comments": 0,
                "hot_paragraphs_count": 0,
                "disabled_by_setting": True,
            }
        reader_feedback_block = (
            f"\n\n【真实读者评论与段落反馈数据（务必据此核验哪些情节真正精彩、哪些情节被读者吐槽为毒点或逻辑硬伤）】\n{reader_feedback_digest}\n"
            if reader_feedback_digest.strip()
            else ""
        )

        metrics = compute_chapters_metrics(chapters)
        # Reuse already-cached TOC metadata (0 extra network calls) to compute objective free-volume & cadence pacing
        toc_cache_key = f"{platform}:{book_id or book_url}"
        cached_toc_slot = _TOC_MEMORY_CACHE.get(toc_cache_key)
        toc_pacing = (
            compute_toc_pacing_metrics(cached_toc_slot[1])
            if (cached_toc_slot and cached_toc_slot[1])
            else (compute_toc_pacing_metrics(chapters) if chapters else {})
        )
        commercial_profile, commercial_line = _extract_item_commercial_profile(item, toc_pacing=toc_pacing)
        actual_ch = len(chapters) if chapters else chapter_count
        confidence_level = (
            "high_fulltext"
            if source_mode == "local_rag_fulltext"
            else "medium_online"
            if source_mode == "online_free_chapters"
            else "low_metadata"
        )

        # Sliding-Context Map-Reduce chunked beat extraction when >= 6 real chapters are available
        if chapters and len(chapters) >= 6:
            _update_book_report_status(
                report_id,
                progress=30,
                progress_detail=f"正在对《{item['title']}》{len(chapters)} 章执行滑动上下文 Map-Reduce 分块精拆（保留跨章伏笔链）...",
            )
        map_reduce_beats, map_reduce_coverage = await _run_map_reduce_beats(
            chapters=chapters,
            book_title=item["title"],
            report_id=report_id,
            para_comments_by_ch=para_comments_by_ch if use_reviews_in_ai else None,
            progress_base=30,
            progress_span=12,
            stage_label="滑动上下文精拆进度",
        )

        if chapters:
            if map_reduce_beats:
                top3_digest = _build_chapter_digest_for_prompt(chapters[:3])
                beats_json = json.dumps(map_reduce_beats, ensure_ascii=False)
                chapter_digest = (
                    f"【前 3 章完整样本】\n{top3_digest}\n\n"
                    f"【第 1–{len(chapters)} 章 Map-Reduce 逐章精拆节拍（共 {len(map_reduce_beats)} 章）】\n{beats_json}"
                )
            else:
                chapter_digest = _build_chapter_digest_for_prompt(chapters)
            source_note = (
                f"已获取真实前 {len(chapters)} 章正文（来源：{'本地书库全文' if source_mode == 'local_rag_fulltext' else '在线免费章抓取'}）。"
                f"客观量化指标：章均 {metrics['avg_chapter_chars']} 字，对话占比 {round(metrics['dialogue_ratio'] * 100)}%，"
                f"平均句长 {metrics['avg_sentence_len']} 字，短段率 {round(metrics['short_para_ratio'] * 100)}%，"
                f"动作密度 {metrics['action_density']}/百字，节奏特征：{metrics['pacing_profile']}。"
            )
        else:
            chapter_digest = "（当前未获取到公开正文，请基于书名、作者、分类、简介、所属平台榜单规律进行深度商业开篇推演，并如实标注为推演版。）"
            source_note = "仅基于榜单元数据（书名/分类/简介/平台特征）进行商业结构与前 N 章开篇推演。"

        _update_book_report_status(
            report_id,
            progress=42,
            progress_detail=f"正在由模型深度拆解《{item['title']}》前 {actual_ch} 章商业结构...",
        )

        prompt = [
            {
                "role": "system",
                "content": (
                    "你是起点白金责编兼番茄百万爆款主编，精通商业包装三件套、S级关系改变金手指、期待感阶梯与三幕节奏曲线。\n"
                    "【证据锚定铁律】：所有拆解结论必须引用样本中的具体角色名、道具/能力名、事件或客观指标，严禁输出“节奏紧凑、冲突激烈”等空泛套话！\n"
                    "请严格返回合法 JSON 对象（字符串内部换行用 \\n 表示，不要输出未转义双引号或额外说明）。"
                ),
            },
            {
                "role": "user",
                "content": f"""请对以下作品执行【前 {actual_ch} 章专业商业拆书】：
- 所属平台与榜单：{platform_label} · {item.get('source_name', '')}（排名 #{item['rank_num']}）
- 书名：《{item['title']}》
- 作者：{item.get('author') or '未知'}
- 分类：{derived_cat or item.get('category') or '未分类'}
- 商业量化画像：{commercial_line or derived_stats or '（无额外指标）'}
- 简介：{item.get('synopsis') or '（无）'}
- 样本状态：{source_note}

【正文样本】
{chapter_digest}{reader_feedback_block}

请严格返回以下 JSON 结构（确保 `chapter_beats` 覆盖前 {actual_ch} 章）：
{{
  "summary_verdict": "一句话核心商业判断（为什么这本书能上榜、最核心的吸量/留存武器是什么）",
  "commercial_packaging": {{
    "title_formula": "书名钩子拆解（切口+反差+期待感）",
    "logline": "一句话核心卖点",
    "target_audience": "精准读者画像与情绪痛点",
    "goldfinger_grade": "S级/A级/B级及原因（评估金手指是否真正改变了人与人的社会/利益关系）",
    "goldfinger_loop": "金手指获取 -> 消耗/升级 -> 装逼/变现闭环"
  }},
  "golden_three_chapters": {{
    "ch1": "第1章手术（切入视角、立危方式、信息差、结尾钩子）",
    "ch2": "第2章手术（金手指激活/初次破局、情绪释放点）",
    "ch3": "第3章手术（首次小高潮验证、新矛盾抛出、首轮留存锚点）"
  }},
  "chapter_beats": [
    {{
      "chapter_num": 1,
      "title": "章名或阶段名",
      "role": "立危开篇/压抑铺垫/金手指激活/小高潮打脸/悬念断章",
      "setup_cost": "本章铺垫的困境、压抑或代价",
      "info_asymmetry": "主角已知但配角不知的关键信息差",
      "conflict": "本章节核心矛盾（须指明具体角色与事件）",
      "payoff": "本章节爽点或实质收益兑现",
      "hook": "章末断章钩子",
      "pacing_score": 8
    }}
  ],
  "pacing_and_expectation": {{
    "climax_cycle": "爽点节奏周期（例如：每2-3章一小爽，每8-10章一大高潮）",
    "expectation_ladder": "长/中/短期期待感如何嵌套铺设",
    "reaction_chain": "配角反应链与情绪放大特色"
  }},
  "world_and_characters": {{
    "protagonist_profile": "主角人设底色、性格反差与行为准则（附具体事件证据）",
    "antagonist_and_cast": "初期对手利益动机与功能型配角配置",
    "world_hook": "世界观独特切口与力量/资源刻度尺"
  }},
  "style_dna_rules": [
    "可直接注入写作台执行的硬文风规则 1（如：动作句长、对话占比、感官细节偏好与禁区）",
    "可直接注入写作台执行的硬文风规则 2",
    "可直接注入写作台执行的硬文风规则 3"
  ],
  "scene_style_dna": {{
    "global": "全局视角、句长习惯与核心禁忌（80字内）",
    "battle": "战斗/动作场景写法特征（未出现可留空）",
    "dialogue": "群像对话口癖与潜台词特征（未出现可留空）",
    "thrill": "爆发/打脸/反转释放节奏特征（未出现可留空）",
    "daily": "日常/发育/交易烟火气特征（未出现可留空）",
    "suspense": "悬疑/压迫/钩子铺设特征（未出现可留空）",
    "scene": "环境与人物交互描写特征（未出现可留空）"
  }},
  "reusable_formulas": [
    "可直接复用的开篇/桥段仿写公式 1（剥离原著专有名词，给出 4 步骨架）",
    "可直接复用的开篇/桥段仿写公式 2",
    "仿写避坑与毒点禁忌"
  ],
  "reader_feedback_audit": {{
    "sentiment_summary": "结合真实读者书评/段评（若无真实评论则基于样本客观研判）总结核心口碑亮点与主要争议点",
    "validated_highlights": [
      {{"chapter_num": 1, "excerpt_hint": "触发读者高赞/热议的具体情节或句段", "heat_signal": "评论热度/好评证据", "why_it_works": "从情绪/节奏/信息差拆解为何写得精彩"}}
    ],
    "poison_points": [
      {{"location": "第X章或整体", "issue": "读者集中吐槽的毒点/逻辑漏洞/劝退点", "reader_evidence": "代表性读者原话或具体问题证据", "avoidance_rule": "仿写与创作时可直接执行的避坑硬规"}}
    ]
  }}
}}""",
            },
        ]

        async def _run_main_report() -> str:
            r = await chat_completion(prompt, temperature=0.3, tier="architect")
            if not r or not r.strip():
                r = await chat_completion(prompt, temperature=0.3, tier="writer")
            return r

        # Concurrently generate main commercial report + extract real highlight exemplars (weighted by reader heat if enabled)
        if chapters:
            raw, exemplars_count = await asyncio.gather(
                _run_main_report(),
                _extract_and_save_exemplars(
                    report_id,
                    item["title"],
                    chapters,
                    book_key=book_key if use_reviews_in_ai else "",
                    para_comments_by_ch=para_comments_by_ch if use_reviews_in_ai else None,
                ),
            )
        else:
            raw = await _run_main_report()
            exemplars_count = 0

        parsed = _extract_deconstruct_json_robust(raw, item["title"])

        if map_reduce_beats and len(parsed.get("chapter_beats") or []) < len(map_reduce_beats):
            parsed["chapter_beats"] = map_reduce_beats

        # 推演版置信度隔离：无正文时仍产出完整报告，但显式标注未经正文验证
        if confidence_level == "low_metadata":
            _tag_low_metadata_confidence(parsed)

        analyzed_n = len(chapters) if chapters else chapter_count
        # Authoritative metadata comes after **parsed so LLM keys cannot overwrite confidence/source_mode.
        report_obj = {
            **parsed,
            "book_title": item["title"],
            "author": item.get("author", ""),
            "category": derived_cat,
            "tags": derived_tags,
            "stats_text": derived_stats,
            "book_url": book_url,
            "rank_num": item["rank_num"],
            "platform": platform,
            "source_mode": source_mode,
            "confidence_level": confidence_level,
            "confidence": _resolve_confidence_label(confidence_level),
            "map_reduce_coverage": map_reduce_coverage,
            "requested_chapters": chapter_count,
            "analyzed_chapters": analyzed_n,
            "exemplars_count": exemplars_count,
            "reader_feedback_stats": reader_feedback_stats,
            "metrics": metrics,
            "commercial_profile": commercial_profile,
            "toc_pacing": toc_pacing,
            "generated_at": datetime.now().isoformat(timespec="seconds"),
        }

        report_str = json.dumps(report_obj, ensure_ascii=False)
        now = datetime.now().isoformat(timespec="seconds")
        with db_session() as conn:
            conn.execute(
                """
                UPDATE book_deconstruct_reports
                SET status = 'done', progress = 100, progress_detail = ?,
                    chapters_analyzed = ?, source_mode = ?, report_json = ?,
                    error_msg = '', updated_at = ?
                WHERE id = ?
                """,
                (
                    f"已完成前 {analyzed_n} 章拆解",
                    analyzed_n,
                    source_mode,
                    report_str,
                    now,
                    report_id,
                ),
            )

        _sync_report_back_to_rank_items(
            book_id=book_id,
            title=item["title"],
            rag_book_id=rag_book_id,
            chapters_analyzed=analyzed_n,
            source_mode=source_mode,
            report_json_str=report_str,
            item_id=item_id,
            platform=platform,
        )
        return {"item_id": item_id, "report_id": report_id, "report": report_obj, "action": "created"}
    except Exception as exc:
        _update_book_report_status(
            report_id,
            status="error",
            progress=0,
            progress_detail=f"拆书失败：{exc}",
            error_msg=str(exc),
        )
        raise


def start_single_deconstruct_task(
    item_id: int,
    chapter_count: int = 3,
    try_online_fetch: bool = True,
) -> Dict[str, Any]:
    """Immediately create/update the unified book report in 'running' state and execute in background."""
    chapter_count = max(1, min(50, int(chapter_count)))
    with db_session() as conn:
        row = conn.execute(
            """
            SELECT i.*, l.platform, l.source_name
            FROM rank_items i
            JOIN rank_lists l ON i.list_id = l.id
            WHERE i.id = ?
            """,
            (item_id,),
        ).fetchone()
    if not row:
        raise ValueError("未找到对应的榜单书籍")
    item = dict(row)
    platform = item.get("platform") or detect_platform(item.get("book_url", ""), item.get("source_name", ""))
    book_id = str(item.get("book_id") or "")
    book_url = str(item.get("book_url") or "")
    if not book_url and book_id:
        if platform == "qidian":
            book_url = f"{_QD_BASE}/book/{book_id}/"
        elif platform == "fanqie":
            book_url = f"{_FQ_BASE}/page/{book_id}"
    rag_book_id = int(item.get("rag_book_id") or 0) or _match_local_rag_book_id(item["title"])
    book_key = _compute_book_key(platform, book_id, item["title"])
    derived_cat, derived_tags, derived_stats = _derive_item_category_and_tags(item)

    existing = _find_existing_book_report(
        book_key=book_key,
        platform=platform,
        book_id=book_id,
        title=item["title"],
        author=item.get("author", ""),
        rag_book_id=rag_book_id,
    )
    if existing:
        existing_id = int(existing["id"])
        if rag_book_id > 0 and int(existing.get("rag_book_id") or 0) <= 0:
            with db_session() as conn:
                conn.execute(
                    "UPDATE book_deconstruct_reports SET rag_book_id = ?, updated_at = ? WHERE id = ?",
                    (rag_book_id, datetime.now().isoformat(timespec="seconds"), existing_id),
                )
        if existing.get("status") in ("running", "queued"):
            return {
                "report_id": existing_id,
                "task_id": f"deconstruct_{existing_id}",
                "status": "running",
                "already_running": True,
                "reused_existing": True,
                "action": "already_running",
                "title": existing["title"],
                "chapter_count": int(existing.get("chapters_analyzed") or chapter_count),
                "message": f"《{existing['title']}》正在拆解中，已复用当前任务",
            }
        existing_max = int(existing.get("chapters_analyzed") or 0)
        if existing_max > 0 and _has_valid_report_json(existing):
            eff_rag = int(existing.get("rag_book_id") or 0) or rag_book_id
            _sync_report_back_to_rank_items(
                book_id=str(existing.get("book_id") or book_id),
                title=existing["title"],
                rag_book_id=eff_rag,
                chapters_analyzed=existing_max,
                source_mode=str(existing.get("source_mode") or ""),
                report_json_str=str(existing.get("report_json") or ""),
                item_id=item_id,
                platform=str(existing.get("platform") or platform),
            )
            if chapter_count <= existing_max:
                return {
                    "report_id": existing_id,
                    "task_id": None,
                    "status": "done",
                    "already_deconstructed": True,
                    "reused_existing": True,
                    "action": "reused_existing",
                    "title": existing["title"],
                    "chapter_count": existing_max,
                    "next_start_chapter": existing_max + 1,
                    "message": (
                        f"《{existing['title']}》此前已拆至第 {existing_max} 章，不能重复拆解；"
                        f"已自动同步原报告，请直接从第 {existing_max + 1} 章起追加续拆。"
                    ),
                }
            # Append ONLY subsequent chapters (existing_max + 1 .. chapter_count)
            cont = start_continue_deconstruct_task(
                existing_id,
                add_chapters=chapter_count - existing_max,
                try_online_fetch=try_online_fetch,
            )
            return {
                **cont,
                "title": existing["title"],
                "chapter_count": chapter_count,
                "existing_chapters": existing_max,
                "reused_existing": True,
                "action": "continued",
                "message": (
                    f"《{existing['title']}》已有前 {existing_max} 章记录，"
                    f"已衔接并追加拆解第 {existing_max + 1}–{chapter_count} 章。"
                ),
            }

    report_id = _upsert_book_report_record(
        book_key=book_key,
        platform=platform,
        book_id=book_id,
        book_url=book_url,
        title=item["title"],
        author=item.get("author", ""),
        category=derived_cat,
        cover_url=item.get("cover_url", ""),
        synopsis=item.get("synopsis", ""),
        stats_text=derived_stats,
        tags_json=json.dumps(derived_tags, ensure_ascii=False),
        rag_book_id=rag_book_id,
        status="running",
        progress=8,
        progress_detail=f"已加入拆书队列：准备拆解《{item['title']}》前 {chapter_count} 章...",
    )

    tid = f"deconstruct_{report_id}"
    tm_create_task(
        task_id=tid,
        task_type="book_deconstruct",
        title=f"拆书《{item['title']}》前{chapter_count}章",
        detail=f"已加入拆书队列：准备拆解《{item['title']}》前 {chapter_count} 章...",
        progress=8,
    )

    async def _runner() -> None:
        try:
            await deconstruct_rank_item(
                item_id=item_id,
                chapter_count=chapter_count,
                try_online_fetch=try_online_fetch,
                report_id=report_id,
            )
            tm_complete_task(tid, detail=f"《{item['title']}》前 {chapter_count} 章拆解完成")
        except Exception as exc:
            logger.warning("Async single deconstruct failed for report %s: %s", report_id, exc)
            tm_fail_task(tid, str(exc))

    tm_track_background_task(_runner(), name=f"deconstruct_single:{report_id}")
    return {
        "report_id": report_id,
        "task_id": tid,
        "status": "running",
        "action": "created",
        "title": item["title"],
        "chapter_count": chapter_count,
    }


def start_retry_book_report_task(
    report_id: int,
    chapter_count: Optional[int] = None,
    try_online_fetch: bool = True,
) -> Dict[str, Any]:
    """Retry a failed/interrupted book report without wiping already-deconstructed chapters."""
    rec = get_book_report(report_id)
    if not rec:
        raise ValueError("拆书报告不存在")

    existing_max = int(rec.get("chapters_analyzed") or 0)
    if existing_max > 0 and _has_valid_report_json(rec):
        if rec.get("status") == "done":
            raise ValueError(
                f"《{rec['title']}》已拆至第 {existing_max} 章，同一本书不能从头重复重拆，"
                f"请使用「续拆后续」从第 {existing_max + 1} 章起继续追加。"
            )
        # If an error happened during a later continuation, resume appending subsequent chapters instead of wiping 1..M
        req_total = int(chapter_count or 0)
        add_n = (req_total - existing_max) if req_total > existing_max else 5
        return start_continue_deconstruct_task(
            report_id,
            add_chapters=add_n,
            try_online_fetch=try_online_fetch,
        )

    eff_chapters = 0
    if chapter_count is not None and int(chapter_count) > 0:
        eff_chapters = int(chapter_count)
    elif int(rec.get("chapters_analyzed") or 0) > 0:
        eff_chapters = int(rec["chapters_analyzed"])
    else:
        if rec.get("report_json"):
            try:
                rj = json.loads(rec["report_json"])
                if isinstance(rj, dict) and int(rj.get("requested_chapters") or 0) > 0:
                    eff_chapters = int(rj["requested_chapters"])
            except Exception:
                pass
        if eff_chapters <= 0:
            m_ch = re.search(r"前\s*(\d+)\s*章", str(rec.get("progress_detail") or ""))
            if m_ch:
                eff_chapters = int(m_ch.group(1))
    eff_chapters = max(1, min(50, eff_chapters or 3))

    # Locate matching rank_item if still present; otherwise synthesize item from report metadata
    matched_item_id: Optional[int] = None
    with db_session() as conn:
        if rec.get("book_id"):
            r_it = conn.execute(
                "SELECT id FROM rank_items WHERE book_id = ? ORDER BY id DESC LIMIT 1",
                (str(rec["book_id"]),),
            ).fetchone()
            if r_it:
                matched_item_id = int(r_it["id"])
        if matched_item_id is None and rec.get("title"):
            r_it = conn.execute(
                "SELECT id FROM rank_items WHERE title = ? ORDER BY id DESC LIMIT 1",
                (rec["title"],),
            ).fetchone()
            if r_it:
                matched_item_id = int(r_it["id"])

    fallback_item: Optional[Dict[str, Any]] = None
    if matched_item_id is None:
        fallback_item = {
            "id": 0,
            "rank_num": 1,
            "title": rec["title"],
            "author": rec.get("author") or "",
            "category": rec.get("category") or "",
            "synopsis": rec.get("synopsis") or "",
            "stats_text": rec.get("stats_text") or "",
            "book_id": str(rec.get("book_id") or ""),
            "book_url": str(rec.get("book_url") or ""),
            "cover_url": str(rec.get("cover_url") or ""),
            "rag_book_id": int(rec.get("rag_book_id") or 0),
            "platform": rec.get("platform") or "custom",
            "source_name": "拆书报告重试",
            "detail_json": json.dumps({"tags": rec.get("tags") or []}, ensure_ascii=False),
        }

    _update_book_report_status(
        report_id,
        status="running",
        progress=8,
        progress_detail=f"正在重新拆解《{rec['title']}》前 {eff_chapters} 章...",
        error_msg="",
    )

    tid = f"deconstruct_{report_id}"
    tm_create_task(
        task_id=tid,
        task_type="book_deconstruct",
        title=f"拆书《{rec['title']}》前{eff_chapters}章",
        detail=f"正在重新拆解《{rec['title']}》前 {eff_chapters} 章...",
        progress=8,
    )

    async def _runner() -> None:
        try:
            await deconstruct_rank_item(
                item_id=matched_item_id or 0,
                chapter_count=eff_chapters,
                try_online_fetch=try_online_fetch,
                report_id=report_id,
                item_override=fallback_item,
            )
            tm_complete_task(tid, detail=f"《{rec['title']}》前 {eff_chapters} 章重新拆解完成")
        except Exception as exc:
            logger.warning("Retry deconstruct failed for report %s: %s", report_id, exc)
            tm_fail_task(tid, str(exc))

    tm_track_background_task(_runner(), name=f"deconstruct_retry:{report_id}")
    return {
        "report_id": report_id,
        "task_id": tid,
        "status": "running",
        "title": rec["title"],
        "chapter_count": eff_chapters,
    }


async def _run_continue_deconstruct(
    report_id: int,
    add_chapters: int = 5,
    try_online_fetch: bool = True,
) -> Dict[str, Any]:
    """Continue deconstructing chapters (existing + 1 .. existing + add_chapters) and merge into the SAME report."""
    add_chapters = max(1, min(50, int(add_chapters)))
    rec = get_book_report(report_id)
    if not rec:
        raise ValueError("拆书报告不存在")

    existing_max = int(rec.get("chapters_analyzed") or 0)
    start_ch = existing_max + 1
    end_ch = existing_max + add_chapters
    platform = rec.get("platform") or "custom"
    book_id = str(rec.get("book_id") or "")
    book_url = str(rec.get("book_url") or "")
    rag_book_id = int(rec.get("rag_book_id") or 0) or _match_local_rag_book_id(rec["title"])

    existing_report: Dict[str, Any] = {}
    if rec.get("report_json"):
        try:
            existing_report = json.loads(rec["report_json"])
        except Exception:
            existing_report = {}

    _update_book_report_status(
        report_id,
        status="running",
        progress=18,
        progress_detail=f"正在获取《{rec['title']}》第 {start_ch}–{end_ch} 章后续样本...",
    )

    try:
        chapters, source_mode = await _fetch_chapters_range(
            platform=platform,
            book_id=book_id,
            book_url=book_url,
            rag_book_id=rag_book_id,
            start_chapter=start_ch,
            end_chapter=end_ch,
            try_online_fetch=try_online_fetch,
        )
        if chapters:
            _save_deconstruct_chapters(rec["book_key"], report_id, chapters, source_mode)

        from .llm_service import is_reviews_in_ai_enabled

        if is_reviews_in_ai_enabled():
            reviews_payload, para_comments_by_ch = await _collect_reader_feedback_for_deconstruct(
                platform=platform,
                book_id=book_id,
                book_url=book_url,
                title=rec["title"],
                book_key=rec["book_key"],
                chapters=chapters,
                try_online_fetch=try_online_fetch,
            )
            await _reverify_high_heat_reader_feedback(
                rec["book_key"],
                reviews_payload,
                para_comments_by_ch,
            )
            reader_feedback_digest, cont_fb_stats = build_reader_feedback_digest_for_deconstruct(
                chapters=chapters,
                book_reviews_payload=reviews_payload,
                para_comments_by_ch=para_comments_by_ch,
            )
        else:
            reviews_payload, para_comments_by_ch = None, {}
            reader_feedback_digest, cont_fb_stats = "", {}
        cont_feedback_block = (
            f"\n【续拆章节读者段评/书评反馈】\n{reader_feedback_digest}\n"
            if reader_feedback_digest.strip()
            else ""
        )

        prev_beats = existing_report.get("chapter_beats") or []
        prev_tail_summary = json.dumps(prev_beats[-3:], ensure_ascii=False) if prev_beats else "（无）"
        confidence_level = (
            "high_fulltext"
            if source_mode == "local_rag_fulltext"
            else "medium_online"
            if source_mode == "online_free_chapters"
            else "low_metadata"
        )

        if chapters and len(chapters) >= 6:
            _update_book_report_status(
                report_id,
                progress=32,
                progress_detail=f"正在对《{rec['title']}》续拆第 {start_ch}–{end_ch} 章执行 Map-Reduce 分块精拆...",
            )
        cont_mr_beats, cont_mr_coverage = await _run_map_reduce_beats(
            chapters=chapters,
            book_title=rec["title"],
            report_id=report_id,
            initial_rolling_context=prev_tail_summary[:480] if prev_beats else "",
            para_comments_by_ch=para_comments_by_ch if is_reviews_in_ai_enabled() else None,
            progress_base=32,
            progress_span=14,
            stage_label="续拆滑动精拆进度",
        )

        if chapters:
            if cont_mr_beats:
                top_cont = _build_chapter_digest_for_prompt(chapters[:3])
                chapter_digest = (
                    f"【续拆前 3 章完整样本】\n{top_cont}\n\n"
                    f"【第 {start_ch}–{end_ch} 章 Map-Reduce 逐章精拆节拍（共 {len(cont_mr_beats)} 章）】\n"
                    f"{json.dumps(cont_mr_beats, ensure_ascii=False)}"
                    f"{cont_feedback_block}"
                )
            else:
                chapter_digest = _build_chapter_digest_for_prompt(chapters) + cont_feedback_block
            source_note = f"已获取真实第 {start_ch}–{end_ch} 章正文（共 {len(chapters)} 章）。"
        else:
            chapter_digest = f"（未获取到第 {start_ch}–{end_ch} 章公开正文，请承接已有前 {existing_max} 章拆解结论，推演该书第 {start_ch}–{end_ch} 章的商业剧情推进、期待感升级与断章钩子，并如实标注为推演续拆。）"
            source_note = f"基于已有前 {existing_max} 章拆解与平台规律续拆第 {start_ch}–{end_ch} 章。"

        _update_book_report_status(
            report_id,
            progress=48,
            progress_detail=f"正在续拆《{rec['title']}》第 {start_ch}–{end_ch} 章并融合更新主报告...",
        )

        prompt = [
            {
                "role": "system",
                "content": (
                    "你是起点白金责编兼番茄百万爆款主编。现在需要在已有拆书报告的基础上，**继续拆解后续章节（第 "
                    f"{start_ch} 至第 {end_ch} 章）**，并将新发现融入原报告。\n"
                    "请严格返回合法 JSON 对象（字符串内部换行用 \\n 表示）。"
                ),
            },
            {
                "role": "user",
                "content": f"""目标作品：《{rec['title']}》（作者：{rec.get('author') or '未知'}，分类：{rec.get('category') or '未分类'}）
【已有前 {existing_max} 章核心判断】
{existing_report.get('summary_verdict', '（无）')}

【前序最近章节节拍】
{prev_tail_summary}

【本次续拆范围】：第 {start_ch} 章 至 第 {end_ch} 章
【样本状态】：{source_note}
【后续章节样本】：
{chapter_digest}

请严格返回以下 JSON 对象：
{{
  "updated_summary_verdict": "结合第 1–{end_ch} 章后的升级版一句话核心商业判断",
  "new_chapter_beats": [
    {{
      "chapter_num": {start_ch},
      "title": "章名或阶段名",
      "role": "剧情定位",
      "setup_cost": "铺垫困境或代价",
      "info_asymmetry": "信息差落差",
      "conflict": "核心矛盾（须指明具体角色与事件）",
      "payoff": "爽点或收益兑现",
      "hook": "章末断章钩子",
      "pacing_score": 8
    }}
  ],
  "updated_pacing_and_expectation": {{
    "climax_cycle": "更新后的爽点节奏周期",
    "expectation_ladder": "中后期期待感阶梯升级方式",
    "reaction_chain": "群像反应链与情绪放大规律"
  }},
  "updated_world_and_characters": {{
    "protagonist_profile": "主角最新成长与行为变化（无新变化可留空）",
    "antagonist_and_cast": "新登场反派/配角与势力格局变化（无新变化可留空）",
    "world_hook": "中后期世界观/力量刻度扩展（无新变化可留空）"
  }},
  "new_style_dna_rules": [
    "第 {start_ch}–{end_ch} 章新总结的可执行文风/节奏硬规"
  ],
  "scene_style_dna": {{
    "battle": "续拆章节新观察到的战斗写法（无则留空）",
    "dialogue": "续拆章节新观察到的对话写法（无则留空）",
    "thrill": "续拆章节新观察到的爆发/反转写法（无则留空）",
    "suspense": "续拆章节新观察到的悬疑钩子写法（无则留空）"
  }},
  "new_reusable_formulas": [
    "第 {start_ch}–{end_ch} 章新提炼的可复用桥段/推进公式"
  ],
  "new_validated_highlights": [
    {{"chapter_num": {start_ch}, "excerpt_hint": "结合读者反馈或高能正文确认的精彩桥段", "heat_signal": "读者好评或热度信号", "why_it_works": "精彩原因"}}
  ],
  "new_poison_points": [
    {{"location": "第{start_ch}–{end_ch}章", "issue": "续拆阶段新暴露的读者吐槽毒点或节奏硬伤（无则空数组）", "reader_evidence": "具体读者证据或文本问题", "avoidance_rule": "避坑硬规"}}
  ]
}}""",
            },
        ]

        async def _run_continue_report() -> str:
            r = await chat_completion(prompt, temperature=0.3, tier="architect")
            if not r or not r.strip():
                r = await chat_completion(prompt, temperature=0.3, tier="writer")
            return r

        if chapters:
            raw, added_exemplars = await asyncio.gather(
                _run_continue_report(),
                _extract_and_save_exemplars(
                    report_id,
                    rec["title"],
                    chapters,
                    append=True,
                    book_key=rec["book_key"],
                    para_comments_by_ch=para_comments_by_ch,
                ),
            )
            new_metrics = compute_chapters_metrics(chapters)
            merged_metrics = _merge_metrics_weighted(existing_report.get("metrics") or {}, new_metrics)
        else:
            raw = await _run_continue_report()
            added_exemplars = 0
            merged_metrics = existing_report.get("metrics") or {}
        parsed = _extract_deconstruct_json_robust(raw, rec["title"])

        # Merge chapter_beats cleanly (deduplicate by chapter_num, preserve ascending order)
        beat_map: Dict[int, Dict[str, Any]] = {}
        for b in prev_beats:
            if isinstance(b, dict) and b.get("chapter_num") is not None:
                try:
                    beat_map[int(b["chapter_num"])] = b
                except Exception:
                    pass
        new_beats = parsed.get("new_chapter_beats") or parsed.get("chapter_beats") or []
        if cont_mr_beats and len(new_beats) < len(cont_mr_beats):
            new_beats = cont_mr_beats
        for idx_b, b in enumerate(new_beats):
            if isinstance(b, dict):
                cnum = int(b.get("chapter_num") or (start_ch + idx_b))
                b["chapter_num"] = cnum
                beat_map[cnum] = b
        merged_beats = [beat_map[k] for k in sorted(beat_map.keys())]

        if confidence_level == "low_metadata":
            _tag_low_metadata_confidence(parsed)

        merged_formulas = list(existing_report.get("reusable_formulas") or [])
        for f in (parsed.get("new_reusable_formulas") or parsed.get("reusable_formulas") or []):
            if f and f not in merged_formulas:
                merged_formulas.append(f)

        merged_style_dna = list(existing_report.get("style_dna_rules") or [])
        for sr in (parsed.get("new_style_dna_rules") or parsed.get("style_dna_rules") or []):
            if sr and sr not in merged_style_dna:
                merged_style_dna.append(sr)

        # Merge 7-scene style DNA non-destructively
        merged_scene_dna = dict(existing_report.get("scene_style_dna") or {}) if isinstance(existing_report.get("scene_style_dna"), dict) else {}
        if isinstance(parsed.get("scene_style_dna"), dict):
            for sk, sv in parsed["scene_style_dna"].items():
                sv_clean = str(sv or "").strip()
                if sv_clean and not str(merged_scene_dna.get(sk) or "").strip():
                    merged_scene_dna[sk] = sv_clean

        # Merge world_and_characters updates without wiping opening profile
        merged_world_chars = dict(existing_report.get("world_and_characters") or {}) if isinstance(existing_report.get("world_and_characters"), dict) else {}
        if isinstance(parsed.get("updated_world_and_characters"), dict):
            for wk, wv in parsed["updated_world_and_characters"].items():
                wv_clean = str(wv or "").strip()
                if wv_clean:
                    prev_v = str(merged_world_chars.get(wk) or "").strip()
                    merged_world_chars[wk] = f"{prev_v}；[第{start_ch}-{end_ch}章进展]{wv_clean}"[:420] if prev_v and wv_clean not in prev_v else wv_clean

        # Merge newly discovered reader highlights & poison points from continuation chapters
        prev_audit = dict(existing_report.get("reader_feedback_audit") or {}) if isinstance(existing_report.get("reader_feedback_audit"), dict) else {}
        merged_highlights = list(prev_audit.get("validated_highlights") or [])
        seen_hl = {str(h.get("excerpt_hint") or "")[:30] for h in merged_highlights if isinstance(h, dict)}
        for hl in (parsed.get("new_validated_highlights") or []):
            if isinstance(hl, dict):
                hk = str(hl.get("excerpt_hint") or "").strip()[:30]
                if hk and hk not in seen_hl:
                    seen_hl.add(hk)
                    merged_highlights.append(hl)
        merged_poisons = list(prev_audit.get("poison_points") or [])
        seen_pp = {str(p.get("issue") or "")[:30] for p in merged_poisons if isinstance(p, dict)}
        for pp in (parsed.get("new_poison_points") or []):
            if isinstance(pp, dict):
                pk = str(pp.get("issue") or "").strip()[:30]
                if pk and pk not in seen_pp:
                    seen_pp.add(pk)
                    merged_poisons.append(pp)
        prev_audit["validated_highlights"] = merged_highlights[:12]
        prev_audit["poison_points"] = merged_poisons[:12]

        prev_fb_stats = existing_report.get("reader_feedback_stats") or {}
        merged_fb_stats = {
            "reviews_count": max(int(prev_fb_stats.get("reviews_count") or 0), int(cont_fb_stats.get("reviews_count") or 0)),
            "positive_count": max(int(prev_fb_stats.get("positive_count") or 0), int(cont_fb_stats.get("positive_count") or 0)),
            "negative_count": max(int(prev_fb_stats.get("negative_count") or 0), int(cont_fb_stats.get("negative_count") or 0)),
            "hot_paragraphs_count": int(prev_fb_stats.get("hot_paragraphs_count") or 0) + int(cont_fb_stats.get("hot_paragraphs_count") or 0),
            "total_para_comments": int(prev_fb_stats.get("total_para_comments") or 0) + int(cont_fb_stats.get("total_para_comments") or 0),
        }
        final_max = max(end_ch, max((b["chapter_num"] for b in merged_beats), default=end_ch))
        eff_source_mode = source_mode if source_mode != "metadata_only" else (existing_report.get("source_mode") or source_mode)
        eff_conf_level = (
            "high_fulltext"
            if eff_source_mode == "local_rag_fulltext"
            else "medium_online"
            if eff_source_mode == "online_free_chapters"
            else confidence_level
        )
        merged_report = {
            **existing_report,
            "book_title": rec["title"],
            "author": rec.get("author", ""),
            "category": rec.get("category", ""),
            "platform": platform,
            "source_mode": eff_source_mode,
            "confidence_level": eff_conf_level,
            "confidence": _resolve_confidence_label(eff_conf_level),
            "map_reduce_coverage": cont_mr_coverage if cont_mr_coverage.get("enabled") else existing_report.get("map_reduce_coverage"),
            "requested_chapters": final_max,
            "analyzed_chapters": final_max,
            "exemplars_count": int(existing_report.get("exemplars_count") or 0) + added_exemplars,
            "reader_feedback_stats": merged_fb_stats,
            "metrics": merged_metrics,
            "summary_verdict": parsed.get("updated_summary_verdict") or parsed.get("summary_verdict") or existing_report.get("summary_verdict", ""),
            "chapter_beats": merged_beats,
            "pacing_and_expectation": parsed.get("updated_pacing_and_expectation") or existing_report.get("pacing_and_expectation"),
            "world_and_characters": merged_world_chars or existing_report.get("world_and_characters"),
            "style_dna_rules": merged_style_dna[:8],
            "scene_style_dna": merged_scene_dna,
            "reusable_formulas": merged_formulas,
            "reader_feedback_audit": prev_audit,
            "generated_at": datetime.now().isoformat(timespec="seconds"),
        }
        if parsed.get("raw_markdown"):
            prev_md = existing_report.get("raw_markdown", "")
            merged_report["raw_markdown"] = f"{prev_md}\n\n---\n### 续拆第 {start_ch}–{end_ch} 章\n{parsed['raw_markdown']}".strip()

        report_str = json.dumps(merged_report, ensure_ascii=False)
        now = datetime.now().isoformat(timespec="seconds")
        with db_session() as conn:
            conn.execute(
                """
                UPDATE book_deconstruct_reports
                SET status = 'done', progress = 100, progress_detail = ?,
                    chapters_analyzed = ?, source_mode = ?, report_json = ?,
                    error_msg = '', updated_at = ?
                WHERE id = ?
                """,
                (
                    f"已续拆并合并至第 {final_max} 章",
                    final_max,
                    merged_report["source_mode"],
                    report_str,
                    now,
                    report_id,
                ),
            )

        _sync_report_back_to_rank_items(
            book_id=book_id,
            title=rec["title"],
            rag_book_id=rag_book_id,
            chapters_analyzed=final_max,
            source_mode=merged_report["source_mode"],
            report_json_str=report_str,
            platform=platform,
        )
        return {"report_id": report_id, "report": merged_report}
    except Exception as exc:
        _update_book_report_status(
            report_id,
            status="error",
            progress=0,
            progress_detail=f"续拆失败：{exc}",
            error_msg=str(exc),
        )
        raise


def start_continue_deconstruct_task(
    report_id: int,
    add_chapters: int = 5,
    try_online_fetch: bool = True,
) -> Dict[str, Any]:
    rec = get_book_report(report_id)
    if not rec:
        raise ValueError("拆书报告不存在")
    add_chapters = max(1, min(50, int(add_chapters)))
    existing_max = int(rec.get("chapters_analyzed") or 0)
    _update_book_report_status(
        report_id,
        status="running",
        progress=10,
        progress_detail=f"已启动续拆：第 {existing_max + 1}–{existing_max + add_chapters} 章...",
        error_msg="",
    )

    tid = f"continue_{report_id}"
    tm_create_task(
        task_id=tid,
        task_type="book_continue_deconstruct",
        title=f"续拆《{rec['title']}》第{existing_max + 1}–{existing_max + add_chapters}章",
        detail=f"已启动续拆：第 {existing_max + 1}–{existing_max + add_chapters} 章...",
        progress=10,
    )

    async def _runner() -> None:
        try:
            await _run_continue_deconstruct(report_id, add_chapters=add_chapters, try_online_fetch=try_online_fetch)
            tm_complete_task(tid, detail=f"《{rec['title']}》已续拆至第 {existing_max + add_chapters} 章")
        except Exception as exc:
            logger.warning("Continue deconstruct failed for report %s: %s", report_id, exc)
            tm_fail_task(tid, str(exc))

    tm_track_background_task(_runner(), name=f"deconstruct_continue:{report_id}")
    return {
        "report_id": report_id,
        "task_id": tid,
        "status": "running",
        "start_chapter": existing_max + 1,
        "end_chapter": existing_max + add_chapters,
    }


async def generate_board_trend_report(
    list_id: int,
    item_ids: Optional[List[int]] = None,
    wind_report_id: Optional[int] = None,
) -> Dict[str, Any]:
    """
    Aggregate horizontal market trend & actionable opening blueprint report
    combining rank metadata + already-deconstructed chapter reports.
    """
    with db_session() as conn:
        lst = conn.execute("SELECT * FROM rank_lists WHERE id = ?", (list_id,)).fetchone()
        if not lst:
            raise ValueError("榜单不存在")
        if item_ids:
            placeholders = ",".join("?" for _ in item_ids)
            rows = conn.execute(
                f"SELECT * FROM rank_items WHERE list_id = ? AND id IN ({placeholders}) ORDER BY rank_num ASC",
                [list_id, *item_ids],
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT * FROM rank_items WHERE list_id = ? ORDER BY rank_num ASC",
                (list_id,),
            ).fetchall()

    if not rows:
        raise ValueError("该榜单下没有可分析的书籍")

    entries: List[str] = []
    deconstructed_count = 0
    board_word_nums: List[int] = []
    board_read_nums: List[int] = []
    board_ticket_nums: List[int] = []
    board_scores: List[float] = []
    board_avg_ch_words: List[int] = []
    board_read_retentions: List[float] = []
    board_shelf_retentions: List[float] = []
    board_listen_ratios: List[float] = []
    board_new_cnt = 0
    board_completed_cnt = 0
    board_veteran_authors = 0
    board_tag_pairs: Dict[Tuple[str, str], int] = {}

    for r in rows:
        r_dict = dict(r)
        prof, comm_line = _extract_item_commercial_profile(r_dict)
        wn = int(prof.get("word_num") or 0)
        rn = int(prof.get("read_num") or 0)
        tn = int(prof.get("ticket_num") or 0)
        sc = float(prof.get("score_num") or 0.0)
        acw = int(prof.get("avg_chapter_words") or 0)
        if wn > 0:
            board_word_nums.append(wn)
            if wn <= 300000:
                board_new_cnt += 1
        if rn > 0:
            board_read_nums.append(rn)
        if tn > 0:
            board_ticket_nums.append(tn)
        if sc > 0:
            board_scores.append(sc)
        if acw > 0:
            board_avg_ch_words.append(acw)
        if float(prof.get("read_retention_pct") or 0) > 0:
            board_read_retentions.append(float(prof["read_retention_pct"]))
        if float(prof.get("shelf_retention_pct") or 0) > 0:
            board_shelf_retentions.append(float(prof["shelf_retention_pct"]))
        if float(prof.get("listen_ratio_pct") or 0) > 0:
            board_listen_ratios.append(float(prof["listen_ratio_pct"]))
        if prof.get("status") == "已完结":
            board_completed_cnt += 1
        if any(k in str(prof.get("author_level") or "") for k in ("白金", "大神")):
            board_veteran_authors += 1
        clean_tgs = [
            t
            for t in (prof.get("tags") or [])
            if 2 <= len(t) <= 8 and t not in ("连载中", "已完结", "连载", "完结", "签约", "VIP") and not t.endswith("分")
        ]
        for i_t in range(len(clean_tgs)):
            for j_t in range(i_t + 1, len(clean_tgs)):
                pk = tuple(sorted((clean_tgs[i_t], clean_tgs[j_t])))
                board_tag_pairs[pk] = board_tag_pairs.get(pk, 0) + 1

        base = (
            f"#{r['rank_num']} 《{r['title']}》 | 作者：{r['author'] or '未知'} | "
            f"分类：{r['category'] or '未知'}"
            + (f" | 指标：{comm_line}" if comm_line else "")
            + f" | 简介：{(r['synopsis'] or '无')[:240]}"
        )
        rep_raw = r["deconstruct_report"] or ""
        if rep_raw.strip():
            try:
                rep = json.loads(rep_raw)
                deconstructed_count += 1
                pkg = rep.get("commercial_packaging") or {}
                pacing = rep.get("pacing_and_expectation") or {}
                base += (
                    f"\n  [已深度拆前{r['chapters_analyzed']}章·{r['source_mode']}] "
                    f"结论：{rep.get('summary_verdict', '')} | "
                    f"金手指：{pkg.get('goldfinger_grade', '')} {pkg.get('goldfinger_loop', '')} | "
                    f"节奏：{pacing.get('climax_cycle', '')}"
                )
            except Exception:
                pass
        entries.append(base)

    def _med(vals: List[int]) -> int:
        if not vals:
            return 0
        s_v = sorted(vals)
        m = len(s_v) // 2
        return s_v[m] if len(s_v) % 2 == 1 else int(round((s_v[m - 1] + s_v[m]) / 2.0))

    quant_parts = [f"样本总数 {len(rows)} 本"]
    if board_word_nums:
        quant_parts.append(f"新书占比(≤30万字) {round(board_new_cnt * 100.0 / len(rows), 1)}%（{board_new_cnt}本）")
        quant_parts.append(f"字数中位数 {_med(board_word_nums) / 10000:.1f}万字")
    if board_avg_ch_words:
        quant_parts.append(f"章均字数中位 {_med(board_avg_ch_words)}字")
    if board_read_nums:
        quant_parts.append(f"在读中位数 {_med(board_read_nums) / 10000:.1f}万人")
    if board_read_retentions:
        quant_parts.append(f"平均追读留存 {sum(board_read_retentions) / len(board_read_retentions):.1f}%")
    if board_shelf_retentions:
        quant_parts.append(f"平均书架留存 {sum(board_shelf_retentions) / len(board_shelf_retentions):.1f}%")
    if board_listen_ratios:
        quant_parts.append(f"平均听书占比 {sum(board_listen_ratios) / len(board_listen_ratios):.1f}%")
    if board_ticket_nums:
        quant_parts.append(f"月票中位数 {_med(board_ticket_nums)}")
    if board_scores:
        hs_r = round(sum(1 for x in board_scores if x >= 9.0) * 100.0 / len(board_scores), 1)
        quant_parts.append(f"均分 {sum(board_scores) / len(board_scores):.2f}（≥9分占比 {hs_r}%）")
    if board_completed_cnt:
        quant_parts.append(f"完结占比 {round(board_completed_cnt * 100.0 / len(rows), 1)}%")
    if board_veteran_authors:
        quant_parts.append(f"大神/白金作者 {board_veteran_authors} 本")
    top_pairs = sorted(board_tag_pairs.items(), key=lambda x: -x[1])[:5]
    if top_pairs:
        quant_parts.append("高频标签组合：" + "、".join(f"{a}×{b}({c}本)" for (a, b), c in top_pairs))
    board_quant_summary = "；".join(quant_parts)

    platform = lst["platform"] or detect_platform(lst["url"], lst["source_name"])
    platform_label = "起点中文网" if platform == "qidian" else "番茄小说" if platform == "fanqie" else "自定义榜单"
    plat_short = "起点" if platform == "qidian" else "番茄" if platform == "fanqie" else "自定义"
    cat_clean = re.sub(r"^(?:起点|番茄)[·\-_\s]*", "", str(lst["source_name"] or "")).strip() or "总榜"
    today_str = datetime.now().strftime("%Y-%m-%d")
    default_title = f"{plat_short}-{cat_clean}-{today_str}"

    if wind_report_id is not None:
        with db_session() as conn:
            conn.execute(
                "UPDATE trend_wind_reports SET progress = 35, progress_detail = ?, updated_at = ? WHERE id = ?",
                (f"正在由模型汇总分析 {len(rows)} 本样本风向...", datetime.now().isoformat(timespec="seconds"), wind_report_id),
            )

    is_search_board = (
        "/so/" in str(lst["url"] or "").lower()
        or "/search/" in str(lst["url"] or "").lower()
        or "搜索" in str(lst["source_name"] or "")
    )
    search_focus_hint = (
        "\n\n补充要求：本次样本来自**关键词题材搜索榜单**，请重点回答作者最关心的两个问题：\n"
        "1) 该关键词/题材下近期最火的细分方向、热门元素组合与头部代表作卖点；\n"
        "2) 该题材目前最常见、转化率最高的主流写法（开篇套路、金手指载体、节奏与冲突结构）以及避免同质化的切入角度。"
        if is_search_board
        else ""
    )

    prompt = [
        {
            "role": "system",
            "content": (
                "你是顶级网文平台总编与商业风向分析师，擅长从 Top 10 / Top 20 榜单与前 N 章拆书样本中提炼可落地的开书赚钱公式。"
                "输出专业、结构化、带量化判断的 Markdown 报告。"
            ),
        },
        {
            "role": "user",
            "content": f"""请基于以下【{platform_label} · {lst['source_name']}】共 {len(rows)} 本样本（其中 {deconstructed_count} 本已完成前 N 章深度拆书）输出《榜单风向与开书决策总报告》：

【整榜客观量化盘面（请务必据此给出量化结论，勿凭空猜测体量与新书比例）】
{board_quant_summary}

{chr(10).join(entries)}

请按以下专业维度输出 Markdown：
## 1. 榜单赛道结构与题材切口风向（占比、红海预警与蓝海切口）
## 2. 书名与简介高转化包装公式（高频情绪词、反差结构）
## 3. 黄金三章与前 10–20 章节奏共性（立危模式、金手指登场时机、爽点周期）
## 4. 头部金手指变现与人设底色规律（重点拆解 S 级关系改变机制）
## 5. 可直接落地的 3 套差异化新书选题（每套含：推荐书名 + 细分题材 + 一句话核心梗 + 前3章开篇骨架）{search_focus_hint}""",
        },
    ]

    try:
        report_md = await chat_completion(prompt, temperature=0.45, tier="architect")
        if not report_md or not report_md.strip():
            report_md = await chat_completion(prompt, temperature=0.45, tier="writer")
        if not report_md or not report_md.strip():
            raise ValueError("模型返回榜单风向为空，请检查模型配置")
    except Exception as exc:
        if wind_report_id is not None:
            with db_session() as conn:
                conn.execute(
                    "UPDATE trend_wind_reports SET status = 'error', progress = 0, progress_detail = ?, error_msg = ?, updated_at = ? WHERE id = ?",
                    (f"生成失败：{exc}", str(exc), datetime.now().isoformat(timespec="seconds"), wind_report_id),
                )
        raise

    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        conn.execute("UPDATE rank_lists SET trend_report = ? WHERE id = ?", (report_md, list_id))
        if wind_report_id is not None:
            conn.execute(
                """
                UPDATE trend_wind_reports
                SET status = 'done', progress = 100, progress_detail = ?, error_msg = '',
                    book_count = ?, deconstructed_count = ?, report_md = ?, updated_at = ?
                WHERE id = ?
                """,
                (f"已完成（分析 {len(rows)} 本样本）", len(rows), deconstructed_count, report_md, now, wind_report_id),
            )
        else:
            wcur = conn.execute(
                """
                INSERT INTO trend_wind_reports (
                    title, platform, category_name, source_list_id,
                    book_count, deconstructed_count, status, progress, progress_detail,
                    error_msg, report_md, created_at, updated_at
                )
                VALUES (?, ?, ?, ?, ?, ?, 'done', 100, ?, '', ?, ?, ?)
                """,
                (
                    default_title,
                    platform,
                    cat_clean,
                    list_id,
                    len(rows),
                    deconstructed_count,
                    f"已完成（分析 {len(rows)} 本样本）",
                    report_md,
                    now,
                    now,
                ),
            )
            wind_report_id = int(wcur.lastrowid)

    return {
        "list_id": list_id,
        "wind_report_id": wind_report_id,
        "title": default_title,
        "status": "done",
        "report": report_md,
        "book_count": len(rows),
        "deconstructed_count": deconstructed_count,
    }


def start_board_trend_report_task(list_id: int, item_ids: Optional[List[int]] = None) -> Dict[str, Any]:
    """Immediately create a running trend_wind_reports row and generate in background (supports concurrent boards)."""
    with db_session() as conn:
        lst = conn.execute("SELECT * FROM rank_lists WHERE id = ?", (list_id,)).fetchone()
        if not lst:
            raise ValueError("榜单不存在")
        if item_ids:
            placeholders = ",".join("?" for _ in item_ids)
            cnt = conn.execute(
                f"SELECT COUNT(*) FROM rank_items WHERE list_id = ? AND id IN ({placeholders})",
                [list_id, *item_ids],
            ).fetchone()[0]
        else:
            cnt = conn.execute("SELECT COUNT(*) FROM rank_items WHERE list_id = ?", (list_id,)).fetchone()[0]
        if cnt == 0:
            raise ValueError("该榜单下没有可分析的书籍")

        platform = lst["platform"] or detect_platform(lst["url"], lst["source_name"])
        plat_short = "起点" if platform == "qidian" else "番茄" if platform == "fanqie" else "自定义"
        cat_clean = re.sub(r"^(?:起点|番茄)[·\-_\s]*", "", str(lst["source_name"] or "")).strip() or "总榜"
        today_str = datetime.now().strftime("%Y-%m-%d")
        default_title = f"{plat_short}-{cat_clean}-{today_str}"
        now = datetime.now().isoformat(timespec="seconds")

        wcur = conn.execute(
            """
            INSERT INTO trend_wind_reports (
                title, platform, category_name, source_list_id,
                book_count, deconstructed_count, status, progress, progress_detail,
                error_msg, report_md, created_at, updated_at
            )
            VALUES (?, ?, ?, ?, ?, 0, 'running', 12, ?, '', '', ?, ?)
            """,
            (
                default_title,
                platform,
                cat_clean,
                list_id,
                int(cnt),
                f"正在队列中准备分析《{lst['source_name']}》共 {cnt} 本书...",
                now,
                now,
            ),
        )
        wind_report_id = int(wcur.lastrowid)

    tid = f"wind_{wind_report_id}"
    tm_create_task(
        task_id=tid,
        task_type="trend_wind_report",
        title=f"榜单风向《{default_title}》",
        detail=f"正在队列中准备分析《{lst['source_name']}》共 {cnt} 本书...",
        progress=12,
    )

    async def _runner() -> None:
        try:
            await generate_board_trend_report(
                list_id=list_id,
                item_ids=item_ids,
                wind_report_id=wind_report_id,
            )
            tm_complete_task(tid, detail=f"《{default_title}》风向报告生成完成")
        except Exception as exc:
            logger.warning("Async wind report failed for list %s: %s", list_id, exc)
            tm_fail_task(tid, str(exc))

    tm_track_background_task(_runner(), name=f"wind_report:{wind_report_id}")
    return {
        "list_id": list_id,
        "wind_report_id": wind_report_id,
        "task_id": tid,
        "title": default_title,
        "status": "running",
        "book_count": int(cnt),
    }


def start_retry_wind_report_task(wind_report_id: int) -> Dict[str, Any]:
    """Retry a failed/interrupted trend wind report in-place."""
    with db_session() as conn:
        wrow = conn.execute("SELECT * FROM trend_wind_reports WHERE id = ?", (wind_report_id,)).fetchone()
        if not wrow:
            raise ValueError("榜单风向报告不存在")
        list_id = int(wrow["source_list_id"] or 0)
        lst = conn.execute("SELECT * FROM rank_lists WHERE id = ?", (list_id,)).fetchone() if list_id > 0 else None
        if not lst:
            raise ValueError("关联榜单已被删除，无法重试该风向报告")
        now = datetime.now().isoformat(timespec="seconds")
        conn.execute(
            """
            UPDATE trend_wind_reports
            SET status = 'running', progress = 12, progress_detail = ?, error_msg = '', updated_at = ?
            WHERE id = ?
            """,
            (f"正在重新分析《{lst['source_name']}》榜单风向...", now, wind_report_id),
        )
        title = str(wrow["title"] or lst["source_name"])

    tid = f"wind_{wind_report_id}"
    tm_create_task(
        task_id=tid,
        task_type="trend_wind_report",
        title=f"榜单风向《{title}》",
        detail=f"正在重新分析《{lst['source_name']}》榜单风向...",
        progress=12,
    )

    async def _runner() -> None:
        try:
            await generate_board_trend_report(list_id=list_id, item_ids=None, wind_report_id=wind_report_id)
            tm_complete_task(tid, detail=f"《{title}》风向报告生成完成")
        except Exception as exc:
            logger.warning("Retry wind report failed for %s: %s", wind_report_id, exc)
            tm_fail_task(tid, str(exc))

    tm_track_background_task(_runner(), name=f"wind_retry:{wind_report_id}")
    return {"list_id": list_id, "wind_report_id": wind_report_id, "task_id": tid, "title": title, "status": "running"}


def list_trend_wind_reports(platform: str = "all", q: str = "") -> List[Dict[str, Any]]:
    clauses: List[str] = []
    params: List[Any] = []
    if platform and platform != "all":
        clauses.append("platform = ?")
        params.append(platform)
    if q and q.strip():
        like = f"%{q.strip()}%"
        clauses.append("(title LIKE ? OR category_name LIKE ? OR report_md LIKE ?)")
        params.extend([like, like, like])
    where_sql = f"WHERE {' AND '.join(clauses)}" if clauses else ""
    with db_session() as conn:
        rows = conn.execute(
            f"""
            SELECT * FROM trend_wind_reports
            {where_sql}
            ORDER BY CASE WHEN status = 'running' THEN 0 ELSE 1 END ASC, updated_at DESC
            LIMIT 200
            """,
            params,
        ).fetchall()
    return [dict(r) for r in rows]


def rename_trend_wind_report(report_id: int, title: str) -> Optional[Dict[str, Any]]:
    clean = title.strip()[:120]
    if not clean:
        raise ValueError("名称不能为空")
    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        cur = conn.execute(
            "UPDATE trend_wind_reports SET title = ?, updated_at = ? WHERE id = ?",
            (clean, now, report_id),
        )
        if cur.rowcount == 0:
            return None
        row = conn.execute("SELECT * FROM trend_wind_reports WHERE id = ?", (report_id,)).fetchone()
    return dict(row) if row else None


def delete_trend_wind_report(report_id: int) -> bool:
    with db_session() as conn:
        cur = conn.execute("DELETE FROM trend_wind_reports WHERE id = ?", (report_id,))
    return cur.rowcount > 0


def batch_delete_trend_wind_reports(report_ids: List[int]) -> int:
    clean_ids = sorted({int(x) for x in (report_ids or []) if int(x) > 0})
    if not clean_ids:
        return 0
    placeholders = ",".join("?" for _ in clean_ids)
    with db_session() as conn:
        cur = conn.execute(
            f"DELETE FROM trend_wind_reports WHERE id IN ({placeholders})",
            clean_ids,
        )
    return int(cur.rowcount or 0)


def start_batch_deconstruct_job(
    list_id: int,
    item_ids: List[int],
    chapter_count: int = 3,
    try_online_fetch: bool = True,
    auto_trend_report: bool = True,
) -> str:
    """Async background job to deconstruct multiple books (Top 10 / Top 20 / selected) for first N chapters."""
    _prune_trend_jobs()
    job_id = str(uuid.uuid4())[:10]
    chapter_count = max(1, min(50, int(chapter_count)))

    with db_session() as conn:
        lst = conn.execute("SELECT source_name FROM rank_lists WHERE id = ?", (list_id,)).fetchone()
        placeholders = ",".join("?" for _ in item_ids)
        rows = conn.execute(
            f"SELECT id, rank_num, title FROM rank_items WHERE list_id = ? AND id IN ({placeholders}) ORDER BY rank_num ASC",
            [list_id, *item_ids],
        ).fetchall()

    board_name = lst["source_name"] if lst else f"榜单#{list_id}"
    targets = [dict(r) for r in rows]
    total = len(targets)

    TREND_JOBS[job_id] = {
        "job_id": job_id,
        "list_id": list_id,
        "stage": "running",
        "progress": 0,
        "completed": 0,
        "skipped": 0,
        "continued": 0,
        "failed": 0,
        "total": total,
        "chapter_count": chapter_count,
        "current_book": "",
        "detail": f"准备拆解《{board_name}》共 {total} 本书（每本前 {chapter_count} 章）...",
        "error": None,
        "cancelled": False,
        "trend_report": "",
        "_created_ts": time.time(),
    }
    tm_create_task(
        task_id=job_id,
        task_type="batch_deconstruct",
        title=f"批量拆书《{board_name}》({total}本)",
        detail=TREND_JOBS[job_id]["detail"],
        progress=0,
    )

    async def _runner() -> None:
        completed = 0
        skipped = 0
        continued = 0
        failed = 0
        batch_sem = asyncio.Semaphore(3)
        try:
            async def _run_one(idx: int, tgt: Dict[str, Any]) -> None:
                nonlocal completed, skipped, continued, failed
                async with batch_sem:
                    if TREND_JOBS[job_id].get("cancelled") or tm_is_cancelled(job_id):
                        return
                    step_msg = f"并发深度拆书 [{completed + failed + 1}/{total}]：#{tgt['rank_num']}《{tgt['title']}》（前 {chapter_count} 章）..."
                    TREND_JOBS[job_id].update({"current_book": tgt["title"], "detail": step_msg})
                    tm_update_task(job_id, detail=step_msg)
                    try:
                        res_one = await deconstruct_rank_item(
                            item_id=tgt["id"],
                            chapter_count=chapter_count,
                            try_online_fetch=try_online_fetch,
                        )
                        act = res_one.get("action") if isinstance(res_one, dict) else ""
                        if act == "reused_existing":
                            skipped += 1
                        elif act == "continued":
                            continued += 1
                        completed += 1
                    except Exception as exc:
                        logger.warning("Batch deconstruct failed for item %s: %s", tgt["id"], exc)
                        failed += 1

                    pct = min(
                        92 if auto_trend_report else 99,
                        int(((completed + failed) / max(1, total)) * (92 if auto_trend_report else 100)),
                    )
                    TREND_JOBS[job_id].update(
                        {
                            "completed": completed,
                            "skipped": skipped,
                            "continued": continued,
                            "failed": failed,
                            "progress": pct,
                        }
                    )
                    tm_update_task(job_id, progress=pct)

            await asyncio.gather(*[_run_one(i, t) for i, t in enumerate(targets, start=1)])

            if TREND_JOBS[job_id].get("cancelled") or tm_is_cancelled(job_id):
                c_msg = f"已手动终止拆书任务（已完成 {completed}/{total} 本）"
                TREND_JOBS[job_id].update({"stage": "cancelled", "detail": c_msg})
                tm_update_task(job_id, status="cancelled", detail=c_msg)
                return

            trend_md = ""
            if auto_trend_report and completed > 0 and not (TREND_JOBS[job_id].get("cancelled") or tm_is_cancelled(job_id)):
                w_msg = f"已完成 {completed} 本拆书，正在生成《{board_name}》横向风向总报告..."
                TREND_JOBS[job_id].update({"progress": 94, "current_book": "", "detail": w_msg})
                tm_update_task(job_id, progress=94, detail=w_msg)
                try:
                    tr = await generate_board_trend_report(list_id, item_ids=[t["id"] for t in targets])
                    trend_md = tr["report"]
                except Exception as exc:
                    logger.warning("Auto trend report failed: %s", exc)

            parts_note: List[str] = []
            if skipped:
                parts_note.append(f"复用跳过已拆 {skipped} 本")
            if continued:
                parts_note.append(f"续拆追加 {continued} 本")
            if failed:
                parts_note.append(f"{failed} 本失败")
            extra_note = ("，" + "、".join(parts_note)) if parts_note else ""
            done_msg = f"批量拆书完成：成功 {completed}/{total} 本（目标前 {chapter_count} 章{extra_note}）"
            TREND_JOBS[job_id].update(
                {
                    "stage": "done",
                    "progress": 100,
                    "current_book": "",
                    "trend_report": trend_md,
                    "detail": done_msg,
                }
            )
            tm_complete_task(job_id, detail=done_msg)
        except Exception as exc:
            err_msg = f"批量拆书异常中断：{exc}"
            TREND_JOBS[job_id].update({"stage": "error", "error": str(exc), "detail": err_msg})
            tm_fail_task(job_id, str(exc), detail=err_msg)

    tm_track_background_task(_runner(), name=f"batch_deconstruct:{job_id}")
    return job_id


def _extract_rule_bullets(md_text: str, limit: int = 6) -> List[str]:
    lines: List[str] = []
    for raw_ln in (md_text or "").splitlines():
        clean = re.sub(r"^[\s\-*•\d\.、]+", "", raw_ln).strip()
        if len(clean) >= 8 and not clean.startswith("#"):
            lines.append(clean[:180])
            if len(lines) >= limit:
                break
    return lines


def promote_rag_book_to_benchmark(book_id: int, project_id: Optional[int] = None) -> Dict[str, Any]:
    """Promote a local RAG book (and its macro report/chunks) into a bindable benchmark report + exemplar bank."""
    with db_session() as conn:
        book_row = conn.execute("SELECT * FROM rag_books WHERE id = ?", (book_id,)).fetchone()
        if not book_row:
            raise ValueError("参考书库书目不存在")
        book = dict(book_row)
        chunk_rows = conn.execute(
            """
            SELECT id, chapter_title, content, summary, tags, dialogue_ratio, action_density
            FROM rag_chunks
            WHERE book_id = ?
            ORDER BY CASE WHEN summary != '' THEN 0 ELSE 1 END ASC,
                     action_density DESC,
                     dialogue_ratio DESC,
                     chunk_index ASC
            LIMIT 24
            """,
            (book_id,),
        ).fetchall()

    chapters = _extract_chapters_from_rag_book(book_id, 20)
    metrics = compute_chapters_metrics(chapters) if chapters else {}

    macro: Dict[str, Any] = {}
    if book.get("book_report"):
        try:
            parsed = json.loads(str(book["book_report"]))
            if isinstance(parsed, dict):
                macro = parsed
        except Exception:
            macro = {}

    dims = macro.get("deconstruction_dimensions") if isinstance(macro.get("deconstruction_dimensions"), dict) else {}
    style_dna = _extract_rule_bullets(str(macro.get("style_and_techniques") or ""), limit=6)
    formulas = _extract_rule_bullets(str(macro.get("golden_three_chapters") or ""), limit=3)
    if not formulas:
        formulas = _extract_rule_bullets(str(macro.get("plot_and_pacing") or ""), limit=3)

    category = str(dims.get("genre_positioning") or "本地书库精选")[:30]
    summary_verdict = str(macro.get("story_overview") or f"源自本地参考书库《{book['title']}》的实测节奏标杆。")[:260]
    existing = _find_existing_book_report(
        platform="local_rag",
        book_id=str(book_id),
        title=book["title"],
        author=book.get("author") or "",
        rag_book_id=book_id,
    )
    if existing and int(existing.get("chapters_analyzed") or 0) > 0 and _has_valid_report_json(existing):
        report_id = int(existing["id"])
        existing_max = int(existing.get("chapters_analyzed") or 0)
        now = datetime.now().isoformat(timespec="seconds")
        with db_session() as conn:
            conn.execute(
                "UPDATE book_deconstruct_reports SET rag_book_id = ?, updated_at = ? WHERE id = ?",
                (book_id, now, report_id),
            )
            existing_ex_cnt = int(
                conn.execute("SELECT COUNT(*) FROM deconstruct_exemplars WHERE report_id = ?", (report_id,)).fetchone()[0]
            )
            exemplars_saved = existing_ex_cnt
            if existing_ex_cnt == 0:
                ch_num_by_title = {c["title"]: int(c["chapter_num"]) for c in chapters}
                seen_ex = set()
                for r in chunk_rows:
                    content = str(r["content"] or "").strip()
                    if len(content) < 40:
                        continue
                    sig = content[:36]
                    if sig in seen_ex:
                        continue
                    seen_ex.add(sig)
                    try:
                        r_tags = json.loads(r["tags"] or "[]")
                    except Exception:
                        r_tags = []
                    sc = "battle" if "战斗" in r_tags or float(r["action_density"] or 0) >= 1.2 else (
                        "dialogue" if "对话" in r_tags or float(r["dialogue_ratio"] or 0) >= 0.35 else (
                            "thrill" if "装逼打脸" in r_tags else "global"
                        )
                    )
                    ch_n = ch_num_by_title.get(str(r["chapter_title"] or "").strip(), 1)
                    tnote = str(r["summary"] or "").strip()[:120] or f"本地库高密度片段（{', '.join(r_tags[:2]) or sc}）"
                    conn.execute(
                        """
                        INSERT INTO deconstruct_exemplars
                            (report_id, book_title, chapter_num, scene_type, pattern_tag, technique_note, excerpt, reader_heat, reader_verdict, created_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?, 0, '', ?)
                        """,
                        (report_id, existing["title"], ch_n, sc, str(r_tags[0])[:30] if r_tags else sc, tnote, content[:600], now),
                    )
                    exemplars_saved += 1
                    if exemplars_saved >= 8:
                        break
            if project_id and project_id > 0:
                conn.execute(
                    "UPDATE projects SET benchmark_report_id = ?, updated_at = ? WHERE id = ?",
                    (report_id, now, project_id),
                )
        _sync_report_back_to_rank_items(
            book_id=str(existing.get("book_id") or ""),
            title=existing["title"],
            rag_book_id=book_id,
            chapters_analyzed=existing_max,
            source_mode=str(existing.get("source_mode") or "local_rag_fulltext"),
            report_json_str=str(existing.get("report_json") or ""),
            platform=str(existing.get("platform") or "local_rag"),
        )
        return {
            "ok": True,
            "book_id": book_id,
            "report_id": report_id,
            "exemplars_count": exemplars_saved,
            "bound_project_id": project_id if (project_id and project_id > 0) else None,
            "title": existing["title"],
            "reused_existing": True,
            "existing_chapters": existing_max,
            "next_start_chapter": existing_max + 1,
        }

    analyzed_n = len(chapters) if chapters else max(1, int(book.get("total_chunks") or 1))
    book_key = f"rag:{book_id}"

    report_obj = {
        "book_title": book["title"],
        "author": book.get("author") or "",
        "category": category,
        "tags": [category, "本地精拆"] if category else ["本地精拆"],
        "stats_text": f"本地全文 · 约{int(book.get('total_chars') or 0)}字",
        "book_url": "",
        "rank_num": 0,
        "platform": "local_rag",
        "source_mode": "local_rag_fulltext",
        "confidence_level": "high_fulltext",
        "confidence": _resolve_confidence_label("high_fulltext"),
        "requested_chapters": analyzed_n,
        "analyzed_chapters": analyzed_n,
        "metrics": metrics,
        "summary_verdict": summary_verdict,
        "commercial_packaging": {
            "title_formula": f"《{book['title']}》本地拆书标杆",
            "logline": summary_verdict[:120],
            "target_audience": str(dims.get("genre_positioning") or ""),
            "goldfinger_grade": "本地全文参考",
            "goldfinger_loop": str(macro.get("world_bible") or "")[:200],
        },
        "pacing_and_expectation": {
            "climax_cycle": str(dims.get("pacing_rhythm") or metrics.get("pacing_profile") or ""),
            "expectation_ladder": str(dims.get("thrill_mechanism") or ""),
            "reaction_chain": str(macro.get("plot_and_pacing") or "")[:220],
        },
        "style_dna_rules": style_dna,
        "scene_style_dna": macro.get("scene_style_dna") if isinstance(macro.get("scene_style_dna"), dict) else {},
        "reusable_formulas": formulas,
        "generated_at": datetime.now().isoformat(timespec="seconds"),
    }
    report_str = json.dumps(report_obj, ensure_ascii=False)
    report_id = _upsert_book_report_record(
        book_key=book_key,
        platform="local_rag",
        book_id=str(book_id),
        book_url="",
        title=book["title"],
        author=book.get("author") or "",
        category=category,
        cover_url="",
        synopsis=summary_verdict[:220],
        stats_text=report_obj["stats_text"],
        tags_json=json.dumps(report_obj["tags"], ensure_ascii=False),
        rag_book_id=book_id,
        status="done",
        progress=100,
        progress_detail=f"已由参考书库《{book['title']}》同步为对标模板",
        chapters_analyzed=analyzed_n,
        source_mode="local_rag_fulltext",
        report_json=report_str,
    )

    now = datetime.now().isoformat(timespec="seconds")
    ch_num_by_title = {c["title"]: int(c["chapter_num"]) for c in chapters}
    exemplars_saved = 0
    with db_session() as conn:
        conn.execute("DELETE FROM deconstruct_exemplars WHERE report_id = ?", (report_id,))
        seen_ex = set()
        for r in chunk_rows:
            content = str(r["content"] or "").strip()
            if len(content) < 40:
                continue
            sig = content[:36]
            if sig in seen_ex:
                continue
            seen_ex.add(sig)
            try:
                r_tags = json.loads(r["tags"] or "[]")
            except Exception:
                r_tags = []
            sc = "battle" if "战斗" in r_tags or float(r["action_density"] or 0) >= 1.2 else (
                "dialogue" if "对话" in r_tags or float(r["dialogue_ratio"] or 0) >= 0.35 else (
                    "thrill" if "装逼打脸" in r_tags else "global"
                )
            )
            ch_n = ch_num_by_title.get(str(r["chapter_title"] or "").strip(), 1)
            tnote = str(r["summary"] or "").strip()[:120] or f"本地库高密度片段（{', '.join(r_tags[:2]) or sc}）"
            conn.execute(
                """
                INSERT INTO deconstruct_exemplars
                    (report_id, book_title, chapter_num, scene_type, pattern_tag, technique_note, excerpt, reader_heat, reader_verdict, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 0, '', ?)
                """,
                (
                    report_id,
                    book["title"],
                    ch_n,
                    sc,
                    str(r_tags[0])[:30] if r_tags else sc,
                    tnote,
                    content[:600],
                    now,
                ),
            )
            exemplars_saved += 1
            if exemplars_saved >= 8:
                break

        if project_id and project_id > 0:
            conn.execute(
                "UPDATE projects SET benchmark_report_id = ?, updated_at = ? WHERE id = ?",
                (report_id, now, project_id),
            )

    return {
        "ok": True,
        "book_id": book_id,
        "report_id": report_id,
        "exemplars_count": exemplars_saved,
        "bound_project_id": project_id if (project_id and project_id > 0) else None,
        "title": book["title"],
    }


async def sync_report_to_rag_library(report_id: int) -> Dict[str, Any]:
    """Sync persisted chapters of a trend deconstruct report into the RAG reference library."""
    from .rag_service import ingest_novel

    rec = get_book_report(report_id)
    if not rec:
        raise ValueError("拆书报告不存在")
    chapters = _load_persisted_deconstruct_chapters(rec["book_key"], report_id)
    if not chapters:
        raise ValueError("该拆书报告暂无已缓存的正文章节，请先抓取/拆解真实章节后再同步入库")

    blocks: List[str] = []
    for c in chapters:
        c_title = str(c.get("title") or "").strip()
        c_num = int(c.get("chapter_num") or 0)
        if not re.match(r"^第[零一二三四五六七八九十百千万0-9]+[章节回集幕]", c_title):
            c_title = f"第{c_num}章 {c_title}".strip()
        blocks.append(f"{c_title}\n\n{str(c.get('content') or '').strip()}")
    raw_bytes = "\n\n".join(blocks).encode("utf-8")

    book = await ingest_novel(
        title=rec["title"],
        author=rec.get("author") or "",
        file_name=f"{rec['title']}_deconstruct.txt",
        raw_bytes=raw_bytes,
        auto_tag=False,
        overwrite=True,
    )
    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        conn.execute(
            "UPDATE book_deconstruct_reports SET rag_book_id = ?, updated_at = ? WHERE id = ?",
            (book["id"], now, report_id),
        )
        if rec.get("book_id"):
            conn.execute(
                "UPDATE rank_items SET rag_book_id = ? WHERE book_id = ? OR title = ?",
                (book["id"], rec["book_id"], rec["title"]),
            )
        else:
            conn.execute(
                "UPDATE rank_items SET rag_book_id = ? WHERE title = ?",
                (book["id"], rec["title"]),
            )

    return {
        "ok": True,
        "report_id": report_id,
        "rag_book_id": book["id"],
        "chapters_synced": len(chapters),
        "book": book,
    }
