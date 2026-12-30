import asyncio
from datetime import datetime
import json
import re
from typing import Any, Dict, List, Optional
from urllib.parse import quote
from bs4 import BeautifulSoup
from fastapi import APIRouter, File, Form, HTTPException, Response, UploadFile
from pydantic import BaseModel, Field

from ..database import db_session
from ..services.comment_crawler_service import (
    get_or_fetch_book_reviews,
    get_or_fetch_chapter_comments,
    get_or_fetch_single_paragraph_comments,
    load_all_chapter_comments_map,
    load_persisted_book_reviews,
)
from ..services.outbound_service import sanitized_fetch
from ..services.rag_service import ingest_novel
from ..services.trend_deconstruct_service import (
    PRESET_BOARDS,
    PUA_PATTERN,
    _compute_book_key,
    batch_delete_book_reports,
    batch_delete_trend_wind_reports,
    build_chapters_download_text,
    cancel_trend_job,
    deconstruct_rank_item,
    delete_book_report,
    delete_trend_wind_report,
    detect_platform,
    extract_rank_items,
    fetch_rank_page_smart,
    generate_board_trend_report,
    get_book_report,
    get_book_toc,
    get_or_fetch_book_chapters,
    get_or_fetch_single_book_chapter,
    get_platform_categories,
    get_trend_job,
    list_book_reports,
    list_trend_wind_reports,
    rename_trend_wind_report,
    start_batch_deconstruct_job,
    start_board_trend_report_task,
    start_continue_deconstruct_task,
    start_retry_book_report_task,
    start_single_deconstruct_task,
    sync_platform_categories,
    sync_report_to_rag_library,
)

router = APIRouter(prefix="/api/trends", tags=["trends"])


class FetchRankRequest(BaseModel):
    source_name: str = Field(default="自定义榜单")
    url: str = Field(..., min_length=8)
    platform: str = Field(default="auto")
    top_n: int = Field(default=20, ge=1, le=50)
    force_refresh: bool = Field(default=False)


class AnalyzeRankRequest(BaseModel):
    item_ids: List[int] = Field(default_factory=list)
    list_id: Optional[int] = None
    async_mode: bool = Field(default=True)


class SingleDeconstructRequest(BaseModel):
    chapter_count: int = Field(default=3, ge=1, le=50)
    try_online_fetch: bool = Field(default=True)
    async_mode: bool = Field(default=True)


class ContinueDeconstructRequest(BaseModel):
    add_chapters: int = Field(default=5, ge=1, le=50)
    try_online_fetch: bool = Field(default=True)


class RetryDeconstructRequest(BaseModel):
    chapter_count: Optional[int] = Field(default=None, ge=1, le=50)
    try_online_fetch: bool = Field(default=True)


class CategorySyncRequest(BaseModel):
    platform: str = Field(default="all")


class RenameWindReportRequest(BaseModel):
    title: str = Field(..., min_length=1, max_length=120)


class BatchDeleteIdsRequest(BaseModel):
    ids: List[int] = Field(default_factory=list)


class BatchDeconstructRequest(BaseModel):
    item_ids: Optional[List[int]] = None
    top_n: Optional[int] = Field(default=None, ge=1, le=50)
    chapter_count: int = Field(default=3, ge=1, le=50)
    try_online_fetch: bool = Field(default=True)
    auto_trend_report: bool = Field(default=True)


class BindRagBookRequest(BaseModel):
    rag_book_id: int = Field(..., ge=0)


class SaveFormulaFromReportRequest(BaseModel):
    title: str = Field(..., min_length=1)
    category: str = Field(default="榜单拆书公式")
    steps_md: str = Field(..., min_length=5)


class PrefetchExportCommentsRequest(BaseModel):
    format: str = Field(default="txt")
    chapter_count: int = Field(default=20, ge=0, le=500)
    all_free: bool = Field(default=False)
    comment_scope: str = Field(default="all")  # cached_only | first_10 | first_20 | all
    top_hot_paras: int = Field(default=3, ge=1, le=8)


@router.get("/presets")
def list_preset_boards():
    return {"boards": PRESET_BOARDS}


@router.get("/fanqie-app/meta")
def get_fanqie_app_meta():
    from ..services.fanqie_app_rank_service import get_fanqie_app_rank_meta

    return get_fanqie_app_rank_meta()


@router.get("/categories")
def get_rank_categories():
    return get_platform_categories()


@router.post("/categories/sync")
async def manual_sync_rank_categories(payload: CategorySyncRequest):
    try:
        return await sync_platform_categories(platform=payload.platform)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"分类同步失败：{exc}")


@router.get("/reports")
def get_all_book_reports(platform: str = "all", status: str = "all", q: str = "", summary: bool = False, limit: int = 50, offset: int = 0):
    safe_limit = max(1, min(200, int(limit)))
    safe_offset = max(0, int(offset))
    if not summary:
        return list_book_reports(platform=platform, status=status, q=q)[safe_offset:safe_offset + safe_limit]
    clauses = []
    params = []
    if platform and platform != "all":
        clauses.append("platform = ?")
        params.append(platform)
    if status and status != "all":
        clauses.append("status = ?")
        params.append(status)
    if q and q.strip():
        like_q = f"%{q.strip()}%"
        clauses.append("(title LIKE ? OR author LIKE ? OR category LIKE ? OR tags_json LIKE ?)")
        params.extend([like_q, like_q, like_q, like_q])
    where_sql = f"WHERE {' AND '.join(clauses)}" if clauses else ""
    with db_session() as conn:
        rows = conn.execute(
            f"SELECT id, book_key, platform, book_id, book_url, title, author, category, cover_url, synopsis, stats_text, rag_book_id, status, progress, progress_detail, chapters_analyzed, source_mode, error_msg, created_at, updated_at, tags_json, LENGTH(COALESCE(report_json, '')) AS report_json_len FROM book_deconstruct_reports {where_sql} ORDER BY updated_at DESC, id DESC LIMIT ? OFFSET ?",
            (*params, safe_limit, safe_offset),
        ).fetchall()
    slim = []
    for r in rows:
        d = dict(r)
        rj_len = d.pop("report_json_len", 0) or 0
        raw_tags = d.pop("tags_json", "[]") or "[]"
        try:
            d["tags"] = json.loads(raw_tags) if isinstance(raw_tags, str) else raw_tags
        except Exception:
            d["tags"] = []
        d["has_report_json"] = rj_len > 0
        slim.append(d)
    return slim


@router.get("/reports/{report_id}")
def get_single_book_report(report_id: int):
    rec = get_book_report(report_id)
    if not rec:
        raise HTTPException(status_code=404, detail="拆书报告不存在")
    return rec


@router.get("/reports/{report_id}/toc")
async def get_report_book_toc(
    report_id: int,
    force_refresh: bool = False,
):
    rec = get_book_report(report_id)
    if not rec:
        raise HTTPException(status_code=404, detail="拆书报告不存在")
    return await get_book_toc(
        platform=rec.get("platform") or "custom",
        book_id=str(rec.get("book_id") or ""),
        book_url=str(rec.get("book_url") or ""),
        title=rec["title"],
        author=rec.get("author") or "",
        category=rec.get("category") or "",
        stats_text=rec.get("stats_text") or "",
        rag_book_id=int(rec.get("rag_book_id") or 0),
        report_id=report_id,
        force_refresh=force_refresh,
    )


@router.get("/reports/{report_id}/chapters")
async def get_report_sample_chapters(
    report_id: int,
    chapter_count: int = 10,
    fetch_if_missing: bool = True,
    force_fetch: bool = False,
    all_free: bool = False,
):
    rec = get_book_report(report_id)
    if not rec:
        raise HTTPException(status_code=404, detail="拆书报告不存在")
    want_all = bool(all_free) or int(chapter_count) <= 0
    target_n = 0 if want_all else max(1, min(500, int(chapter_count or rec.get("chapters_analyzed") or 10)))
    return await get_or_fetch_book_chapters(
        platform=rec.get("platform") or "custom",
        book_id=str(rec.get("book_id") or ""),
        book_url=str(rec.get("book_url") or ""),
        title=rec["title"],
        author=rec.get("author") or "",
        category=rec.get("category") or "",
        stats_text=rec.get("stats_text") or "",
        rag_book_id=int(rec.get("rag_book_id") or 0),
        report_id=report_id,
        chapter_count=target_n,
        fetch_if_missing=fetch_if_missing,
        force_fetch=force_fetch,
        all_free=want_all,
    )


def _build_export_filename(
    title: str,
    author: str,
    chapter_count: int,
    ext: str,
    fallback_stem: str = "novel",
    include_reviews: bool = False,
) -> str:
    safe_title = re.sub(r'[\\/:*?"<>|]+', "_", (title or "").strip()).strip(" ._-") or fallback_stem
    safe_author = re.sub(r'[\\/:*?"<>|]+', "_", (author or "").strip()).strip(" ._-") or "未知作者"
    review_tag = "-含书评" if include_reviews else ""
    return f"{safe_title}-{safe_author}-{int(chapter_count)}章{review_tag}.{ext}"


async def _load_reviews_for_export(
    *,
    platform: str,
    book_id: str,
    book_url: str,
    title: str,
    book_key: str,
    chapters: Optional[List[Dict[str, Any]]] = None,
    skip_prefetch: bool = False,
) -> tuple[list[dict], dict[int, list[dict]]]:
    reviews = load_persisted_book_reviews(book_key, limit=120)
    if not reviews and platform in ("qidian", "fanqie") and (book_id or book_url):
        try:
            res = await asyncio.wait_for(
                get_or_fetch_book_reviews(
                    platform=platform,
                    book_id=book_id,
                    book_url=book_url,
                    title=title,
                    book_key=book_key,
                    force_refresh=False,
                    max_pages=2,
                ),
                timeout=8.0,
            )
            reviews = list(res.get("reviews") or [])
        except Exception:
            reviews = []
    para_map = load_all_chapter_comments_map(book_key)
    # For small inline Qidian exports (unless skip_prefetch=True), lightly prefetch top hot paragraph comments for up to first 5 uncached chapters
    if not skip_prefetch and platform == "qidian" and chapters and (book_id or book_url):
        missing_chs = [
            ch for ch in chapters[:5]
            if int(ch.get("chapter_num") or 0) > 0 and not para_map.get(int(ch.get("chapter_num") or 0))
        ]
        if missing_chs:
            async def _fetch_one(ch: Dict[str, Any]) -> None:
                cnum = int(ch.get("chapter_num") or 0)
                if cnum <= 0:
                    return
                await get_or_fetch_chapter_comments(
                    platform="qidian",
                    book_id=book_id,
                    book_url=book_url,
                    book_key=book_key,
                    chapter_num=cnum,
                    chapter_id=str(ch.get("chapter_id") or ""),
                    top_hot_paras=5,
                    force_refresh=False,
                )

            try:
                await asyncio.wait_for(
                    asyncio.gather(*(_fetch_one(ch) for ch in missing_chs), return_exceptions=True),
                    timeout=8.0,
                )
                para_map = load_all_chapter_comments_map(book_key)
            except Exception:
                pass
    return reviews, para_map


def _start_export_comments_prefetch_task(
    *,
    kind: str,
    target_id: int,
    platform: str,
    book_id: str,
    book_url: str,
    title: str,
    author: str,
    category: str,
    stats_text: str,
    rag_book_id: int,
    report_id: int,
    payload: PrefetchExportCommentsRequest,
) -> Dict[str, Any]:
    from ..services.task_manager import (
        complete_task,
        create_task,
        fail_task,
        is_cancelled,
        track_background_task,
        update_task,
    )

    ext = "md" if payload.format.lower() == "md" else "txt"
    want_all = bool(payload.all_free) or int(payload.chapter_count) <= 0
    target_n = 0 if want_all else max(1, min(500, int(payload.chapter_count or 20)))
    scope = (payload.comment_scope or "all").strip().lower()
    top_k = max(1, min(8, int(payload.top_hot_paras or 3)))

    scope_label = (
        "前10章段评"
        if scope == "first_10"
        else "前20章段评"
        if scope == "first_20"
        else "仅已缓存段评"
        if scope == "cached_only"
        else "全部章节段评"
    )
    task = create_task(
        task_type="export_comments_prefetch",
        title=f"补拉《{title}》{scope_label}并导出",
        detail="正在核对已缓存章节与书评...",
        progress=2,
    )
    task_id = task["id"]

    async def _runner() -> None:
        try:
            data = await get_or_fetch_book_chapters(
                platform=platform,
                book_id=book_id,
                book_url=book_url,
                title=title,
                author=author,
                category=category,
                stats_text=stats_text,
                rag_book_id=rag_book_id,
                report_id=report_id,
                chapter_count=target_n,
                fetch_if_missing=True,
                force_fetch=False,
                all_free=want_all,
            )
            export_chapters = data["chapters"] if want_all else data["chapters"][:target_n]
            if not export_chapters:
                fail_task(task_id, "当前未能拉取到该书的公开免费章节")
                return

            book_key = data.get("book_key") or _compute_book_key(platform, book_id, title)
            download_url = (
                f"/api/trends/{'reports' if kind == 'report' else 'items'}/{target_id}/chapters/download"
                f"?format={ext}&chapter_count={target_n}&all_free={'true' if want_all else 'false'}"
                f"&include_reviews=true&skip_prefetch=true"
            )
            filename = _build_export_filename(
                data.get("title") or title,
                data.get("author") or author,
                len(export_chapters),
                ext,
                fallback_stem=f"{kind}_{target_id}",
                include_reviews=True,
            )

            # 1. Ensure book reviews are fetched once
            existing_reviews = load_persisted_book_reviews(book_key, limit=120)
            if not existing_reviews and platform in ("qidian", "fanqie") and (book_id or book_url):
                update_task(task_id, progress=6, detail=f"正在拉取《{title}》全书读者书评...")
                try:
                    await asyncio.wait_for(
                        get_or_fetch_book_reviews(
                            platform=platform,
                            book_id=book_id,
                            book_url=book_url,
                            title=title,
                            book_key=book_key,
                            force_refresh=False,
                            max_pages=2,
                        ),
                        timeout=10.0,
                    )
                except Exception:
                    pass

            # 2. Determine which chapters need paragraph comment prefetch (Qidian only)
            if platform == "qidian" and scope != "cached_only" and (book_id or book_url):
                cap = 10 if scope == "first_10" else 20 if scope == "first_20" else len(export_chapters)
                target_chs = export_chapters[:cap]
                para_map = load_all_chapter_comments_map(book_key)
                pending_chs = [
                    ch
                    for ch in target_chs
                    if int(ch.get("chapter_num") or 0) > 0 and not para_map.get(int(ch.get("chapter_num") or 0))
                ]
                total_need = len(pending_chs)
                done_cnt = 0
                fetched_with_data = 0
                consecutive_empty = 0

                for idx, ch in enumerate(pending_chs, start=1):
                    if is_cancelled(task_id):
                        update_task(
                            task_id,
                            status="cancelled",
                            detail=f"已停止补拉（已完成 {done_cnt}/{total_need} 章，已抓段评已保存，可直接下载）",
                            result={
                                "download_url": download_url,
                                "filename": filename,
                                "fetched_chapters": done_cnt,
                                "total_chapters": len(export_chapters),
                                "partial": True,
                            },
                        )
                        return

                    cnum = int(ch.get("chapter_num") or 0)
                    rem_sec = max(1, int((total_need - idx + 1) * 1.4))
                    rem_str = f"{rem_sec // 60}分{rem_sec % 60}秒" if rem_sec >= 60 else f"{rem_sec}秒"
                    pct = 10 + int((idx - 1) / max(1, total_need) * 86)
                    update_task(
                        task_id,
                        progress=pct,
                        detail=f"补拉《{title}》段评 {idx}/{total_need} 章（第{cnum}章）· 预计剩余 {rem_str}",
                    )
                    try:
                        res = await asyncio.wait_for(
                            get_or_fetch_chapter_comments(
                                platform="qidian",
                                book_id=book_id,
                                book_url=book_url,
                                book_key=book_key,
                                chapter_num=cnum,
                                chapter_id=str(ch.get("chapter_id") or ""),
                                top_hot_paras=top_k,
                                force_refresh=False,
                            ),
                            timeout=10.0,
                        )
                        done_cnt += 1
                        if res.get("paragraphs"):
                            fetched_with_data += 1
                            consecutive_empty = 0
                        else:
                            consecutive_empty += 1
                    except Exception:
                        consecutive_empty += 1

                    # Guard against sustained WAF block so we don't spin for minutes uselessly
                    if consecutive_empty >= 6:
                        complete_task(
                            task_id,
                            detail=f"连续触发站点限流已自动暂停（已补拉 {done_cnt}/{total_need} 章，含段评 {fetched_with_data} 章），可直接点击下载",
                            result={
                                "download_url": download_url,
                                "filename": filename,
                                "fetched_chapters": done_cnt,
                                "total_chapters": len(export_chapters),
                                "partial": True,
                            },
                        )
                        return

                    # Gentle per-chapter pacing to stay comfortably under outbound rate limits
                    await asyncio.sleep(0.65)

                complete_task(
                    task_id,
                    detail=f"《{title}》段评补拉完成（新增 {done_cnt} 章，共导出 {len(export_chapters)} 章），点击即可下载",
                    result={
                        "download_url": download_url,
                        "filename": filename,
                        "fetched_chapters": done_cnt,
                        "total_chapters": len(export_chapters),
                        "partial": False,
                    },
                )
                return

            complete_task(
                task_id,
                detail=f"《{title}》书评与 {len(export_chapters)} 章正文已就绪，点击即可下载",
                result={
                    "download_url": download_url,
                    "filename": filename,
                    "fetched_chapters": 0,
                    "total_chapters": len(export_chapters),
                    "partial": False,
                },
            )
        except Exception as exc:
            fail_task(task_id, str(exc))

    track_background_task(_runner(), name=f"export_comments_prefetch:{task_id}")
    return {"task_id": task_id, "status": "running", "title": task["title"]}


@router.get("/reports/{report_id}/chapters/download")
async def download_report_sample_chapters(
    report_id: int,
    format: str = "txt",
    chapter_count: int = 20,
    all_free: bool = False,
    include_reviews: bool = False,
    skip_prefetch: bool = False,
):
    rec = get_book_report(report_id)
    if not rec:
        raise HTTPException(status_code=404, detail="拆书报告不存在")
    want_all = bool(all_free) or int(chapter_count) <= 0
    target_n = 0 if want_all else max(1, min(500, int(chapter_count or rec.get("chapters_analyzed") or 20)))
    data = await get_or_fetch_book_chapters(
        platform=rec.get("platform") or "custom",
        book_id=str(rec.get("book_id") or ""),
        book_url=str(rec.get("book_url") or ""),
        title=rec["title"],
        author=rec.get("author") or "",
        category=rec.get("category") or "",
        stats_text=rec.get("stats_text") or "",
        rag_book_id=int(rec.get("rag_book_id") or 0),
        report_id=report_id,
        chapter_count=target_n,
        fetch_if_missing=True,
        force_fetch=False,
        all_free=want_all,
    )
    export_chapters = data["chapters"] if want_all else data["chapters"][:target_n]
    if not export_chapters:
        raise HTTPException(status_code=404, detail="当前未能拉取到该书的公开免费章节（可能为付费章或站点拦截）")
    ext = "md" if format.lower() == "md" else "txt"
    book_reviews: list[dict] = []
    para_map: dict[int, list[dict]] = {}
    if include_reviews:
        book_reviews, para_map = await _load_reviews_for_export(
            platform=rec.get("platform") or "custom",
            book_id=str(rec.get("book_id") or ""),
            book_url=str(rec.get("book_url") or ""),
            title=rec["title"],
            book_key=data.get("book_key") or rec.get("book_key") or "",
            chapters=export_chapters,
            skip_prefetch=skip_prefetch,
        )
    content = build_chapters_download_text(
        title=data["title"],
        author=data["author"],
        category=data["category"],
        book_url=data["book_url"],
        stats_text=data["stats_text"],
        chapters=export_chapters,
        fmt=ext,
        book_reviews=book_reviews,
        para_comments_by_ch=para_map,
        include_reviews=include_reviews,
    )
    filename = _build_export_filename(
        data.get("title") or rec["title"],
        data.get("author") or rec.get("author") or "",
        len(export_chapters),
        ext,
        fallback_stem=f"book_{report_id}",
        include_reviews=include_reviews,
    )
    media_type = "text/markdown; charset=utf-8" if ext == "md" else "text/plain; charset=utf-8"
    return Response(
        content=content.encode("utf-8"),
        media_type=media_type,
        headers={"Content-Disposition": f"attachment; filename*=UTF-8''{quote(filename)}"},
    )


@router.post("/reports/{report_id}/comments/prefetch")
async def prefetch_report_comments_for_export(
    report_id: int,
    payload: PrefetchExportCommentsRequest,
):
    rec = get_book_report(report_id)
    if not rec:
        raise HTTPException(status_code=404, detail="拆书报告不存在")
    return _start_export_comments_prefetch_task(
        kind="report",
        target_id=report_id,
        platform=rec.get("platform") or "custom",
        book_id=str(rec.get("book_id") or ""),
        book_url=str(rec.get("book_url") or ""),
        title=rec["title"],
        author=rec.get("author") or "",
        category=rec.get("category") or "",
        stats_text=rec.get("stats_text") or "",
        rag_book_id=int(rec.get("rag_book_id") or 0),
        report_id=report_id,
        payload=payload,
    )


@router.get("/reports/{report_id}/reviews")
async def get_report_book_reviews(
    report_id: int,
    force_refresh: bool = False,
    offset: int = 0,
    page_size: int = 20,
    sort: str = "hot",
):
    rec = get_book_report(report_id)
    if not rec:
        raise HTTPException(status_code=404, detail="拆书报告不存在")
    platform = rec.get("platform") or "custom"
    book_id = str(rec.get("book_id") or "")
    book_key = rec.get("book_key") or _compute_book_key(platform, book_id, rec["title"])
    return await get_or_fetch_book_reviews(
        platform=platform,
        book_id=book_id,
        book_url=str(rec.get("book_url") or ""),
        title=rec["title"],
        book_key=book_key,
        force_refresh=force_refresh,
        offset=offset,
        page_size=page_size,
        sort=sort,
    )


@router.get("/reports/{report_id}/chapters/{chapter_num}/comments")
async def get_report_chapter_comments(
    report_id: int,
    chapter_num: int,
    force_refresh: bool = False,
):
    rec = get_book_report(report_id)
    if not rec:
        raise HTTPException(status_code=404, detail="拆书报告不存在")
    platform = rec.get("platform") or "custom"
    book_id = str(rec.get("book_id") or "")
    book_key = rec.get("book_key") or _compute_book_key(platform, book_id, rec["title"])
    return await get_or_fetch_chapter_comments(
        platform=platform,
        book_id=book_id,
        book_url=str(rec.get("book_url") or ""),
        book_key=book_key,
        chapter_num=chapter_num,
        force_refresh=force_refresh,
    )


@router.get("/reports/{report_id}/chapters/{chapter_num}/comments/{para_index}")
async def get_report_paragraph_comments(
    report_id: int,
    chapter_num: int,
    para_index: int,
    segment_id: int = 0,
    page: int = 1,
    page_size: int = 20,
    sort: str = "hot",
    force_refresh: bool = False,
):
    rec = get_book_report(report_id)
    if not rec:
        raise HTTPException(status_code=404, detail="拆书报告不存在")
    platform = rec.get("platform") or "custom"
    book_id = str(rec.get("book_id") or "")
    book_key = rec.get("book_key") or _compute_book_key(platform, book_id, rec["title"])
    return await get_or_fetch_single_paragraph_comments(
        platform=platform,
        book_id=book_id,
        book_url=str(rec.get("book_url") or ""),
        book_key=book_key,
        chapter_num=chapter_num,
        para_index=para_index,
        segment_id=segment_id,
        page=page,
        page_size=page_size,
        sort=sort,
        force_refresh=force_refresh,
    )


@router.get("/reports/{report_id}/chapters/{chapter_num}")
async def get_report_single_chapter(
    report_id: int,
    chapter_num: int,
    force_fetch: bool = False,
):
    rec = get_book_report(report_id)
    if not rec:
        raise HTTPException(status_code=404, detail="拆书报告不存在")
    try:
        return await get_or_fetch_single_book_chapter(
            platform=rec.get("platform") or "custom",
            book_id=str(rec.get("book_id") or ""),
            book_url=str(rec.get("book_url") or ""),
            title=rec["title"],
            rag_book_id=int(rec.get("rag_book_id") or 0),
            report_id=report_id,
            chapter_num=chapter_num,
            force_fetch=force_fetch,
        )
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc))


@router.post("/reports/batch-delete")
def remove_book_reports_batch(payload: BatchDeleteIdsRequest):
    deleted = batch_delete_book_reports(payload.ids)
    return {"ok": True, "deleted": deleted}


@router.delete("/reports/{report_id}")
def remove_book_report(report_id: int):
    ok = delete_book_report(report_id)
    if not ok:
        raise HTTPException(status_code=404, detail="拆书报告不存在")
    return {"ok": True}


@router.get("/wind-reports")
def get_all_wind_reports(platform: str = "all", q: str = "", summary: bool = False, limit: int = 50, offset: int = 0):
    safe_limit = max(1, min(200, int(limit)))
    safe_offset = max(0, int(offset))
    if not summary:
        return list_trend_wind_reports(platform=platform, q=q)[safe_offset:safe_offset + safe_limit]
    clauses = []
    params = []
    if platform and platform != "all":
        clauses.append("platform = ?")
        params.append(platform)
    if q and q.strip():
        like_q = f"%{q.strip()}%"
        clauses.append("(title LIKE ? OR category_name LIKE ?)")
        params.extend([like_q, like_q])
    where_sql = f"WHERE {' AND '.join(clauses)}" if clauses else ""
    with db_session() as conn:
        rows = conn.execute(
            f"SELECT id, title, platform, category_name, source_list_id, book_count, deconstructed_count, status, progress, progress_detail, error_msg, created_at, updated_at, LENGTH(COALESCE(report_md, '')) AS report_md_len FROM trend_wind_reports {where_sql} ORDER BY updated_at DESC, id DESC LIMIT ? OFFSET ?",
            (*params, safe_limit, safe_offset),
        ).fetchall()
    out = []
    for r in rows:
        d = dict(r)
        md_len = d.pop("report_md_len", 0) or 0
        d["report_md"] = ""
        d["has_report_md"] = md_len > 0
        out.append(d)
    return out


@router.get("/wind-reports/{report_id}")
def get_single_wind_report(report_id: int):
    with db_session() as conn:
        row = conn.execute("SELECT * FROM trend_wind_reports WHERE id = ?", (report_id,)).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="榜单风向报告不存在")
    d = dict(row)
    d["has_report_md"] = bool((d.get("report_md") or "").strip())
    return d


@router.post("/wind-reports/batch-delete")
def remove_wind_reports_batch(payload: BatchDeleteIdsRequest):
    deleted = batch_delete_trend_wind_reports(payload.ids)
    return {"ok": True, "deleted": deleted}


@router.put("/wind-reports/{report_id}")
def update_wind_report_title(report_id: int, payload: RenameWindReportRequest):
    updated = rename_trend_wind_report(report_id, payload.title)
    if not updated:
        raise HTTPException(status_code=404, detail="榜单风向报告不存在")
    return updated


@router.delete("/wind-reports/{report_id}")
def remove_wind_report(report_id: int):
    ok = delete_trend_wind_report(report_id)
    if not ok:
        raise HTTPException(status_code=404, detail="榜单风向报告不存在")
    return {"ok": True}


@router.post("/reports/{report_id}/retry")
async def retry_book_report(report_id: int, payload: Optional[RetryDeconstructRequest] = None):
    try:
        req = payload or RetryDeconstructRequest()
        return start_retry_book_report_task(
            report_id=report_id,
            chapter_count=req.chapter_count,
            try_online_fetch=req.try_online_fetch,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"重新拆书启动失败：{exc}")


@router.post("/reports/{report_id}/continue")
async def continue_book_report(report_id: int, payload: ContinueDeconstructRequest):
    try:
        return start_continue_deconstruct_task(
            report_id=report_id,
            add_chapters=payload.add_chapters,
            try_online_fetch=payload.try_online_fetch,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"续拆任务启动失败：{exc}")


@router.post("/reports/{report_id}/save-formula")
def save_formula_from_book_report(report_id: int, payload: SaveFormulaFromReportRequest):
    from ..services.cloud_sync_service import clear_sync_tombstone

    rec = get_book_report(report_id)
    source_book = rec["title"] if rec else "榜单拆书"
    now = datetime.now().isoformat(timespec="seconds")
    f_title = payload.title.strip()[:80]
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO trope_formulas (title, category, source_book, steps_md, tags, created_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            (
                f_title,
                payload.category.strip()[:30],
                source_book,
                payload.steps_md.strip(),
                json.dumps(["榜单拆书", "开篇公式"], ensure_ascii=False),
                now,
            ),
        )
        clear_sync_tombstone(conn, "trope_formula", f_title)
        saved = conn.execute("SELECT * FROM trope_formulas WHERE id = ?", (cur.lastrowid,)).fetchone()
    item = dict(saved)
    item["tags"] = json.loads(item["tags"] or "[]")
    return item


class ApplyReportToProjectRequest(BaseModel):
    project_id: int
    mode: str = Field(default="benchmark")  # benchmark | style_dna | both


_BENCHMARK_DNA_START = "<!-- BENCHMARK_DNA_START -->"
_BENCHMARK_DNA_END = "<!-- BENCHMARK_DNA_END -->"


def _replace_or_append_benchmark_slot(existing_text: str, dna_block: str) -> str:
    """Replace isolated benchmark DNA slot without polluting or duplicating author's original style rules."""
    wrapped = f"{_BENCHMARK_DNA_START}\n{dna_block.strip()}\n{_BENCHMARK_DNA_END}"
    src = (existing_text or "").strip()
    if _BENCHMARK_DNA_START in src and _BENCHMARK_DNA_END in src:
        s_idx = src.index(_BENCHMARK_DNA_START)
        e_idx = src.index(_BENCHMARK_DNA_END) + len(_BENCHMARK_DNA_END)
        replaced = (src[:s_idx].rstrip() + "\n\n" + wrapped + "\n\n" + src[e_idx:].lstrip()).strip()
        return replaced
    return f"{src}\n\n{wrapped}".strip() if src else wrapped


@router.post("/reports/{report_id}/apply-to-project")
async def apply_report_to_project(report_id: int, payload: ApplyReportToProjectRequest):
    """Bridge deconstruction assets directly into a writing project (benchmark pacing &/or isolated style DNA slot)."""
    from ..services.moshu_service import parse_style_fingerprint, serialize_style_fingerprint

    rec = get_book_report(report_id)
    if not rec:
        raise HTTPException(status_code=404, detail="拆书报告不存在")

    rep: Dict = {}
    if rec.get("report_json"):
        try:
            rep = json.loads(rec["report_json"], strict=False)
        except Exception:
            rep = {}

    now = datetime.now().isoformat(timespec="seconds")
    from ..services.safety_guard_service import is_field_locked
    with db_session() as conn:
        proj = conn.execute(
            "SELECT id, title, style_fingerprint, locked_fields_json FROM projects WHERE id = ?",
            (payload.project_id,),
        ).fetchone()
        if not proj:
            raise HTTPException(status_code=404, detail="目标小说项目不存在")
        if payload.mode in ("style_dna", "both") and is_field_locked(proj["locked_fields_json"] if "locked_fields_json" in proj.keys() else "[]", "style_fingerprint"):
            raise HTTPException(status_code=423, detail="「文风指纹」已定稿锁定，禁止写入对标 DNA（请先解锁）")

        applied_actions: List[str] = []
        if payload.mode in ("benchmark", "both"):
            conn.execute(
                "UPDATE projects SET benchmark_report_id = ?, updated_at = ? WHERE id = ?",
                (report_id, now, payload.project_id),
            )
            ex_cnt = conn.execute(
                "SELECT COUNT(*) FROM deconstruct_exemplars WHERE report_id = ?",
                (report_id,),
            ).fetchone()[0]
            ex_note = f"（含 {ex_cnt} 段高光原文范本直连）" if ex_cnt else ""
            applied_actions.append(f"已绑定为对标爆款节奏模板{ex_note}")

        if payload.mode in ("style_dna", "both"):
            metrics = rep.get("metrics") or {}
            pacing = rep.get("pacing_and_expectation") or {}
            pkg = rep.get("commercial_packaging") or {}
            dna_lines = [
                f"【源自爆款拆书：《{rec['title']}》（{rec.get('category') or '网文'}）】",
            ]
            if isinstance(metrics, dict) and metrics.get("chapters_count", 0) > 0:
                dna_lines.append(
                    f"- 量化节奏标尺：章均 {metrics.get('avg_chapter_chars', 0)} 字，"
                    f"平均句长 {metrics.get('avg_sentence_len', 0)} 字，"
                    f"短段率 {round(float(metrics.get('short_para_ratio', 0)) * 100)}%，"
                    f"对话占比 {round(float(metrics.get('dialogue_ratio', 0)) * 100)}%，"
                    f"流派特征：{metrics.get('pacing_profile', '')}"
                )
            if isinstance(pacing, dict):
                if pacing.get("climax_cycle"):
                    dna_lines.append(f"- 爽点周期：{pacing['climax_cycle']}")
                if pacing.get("reaction_chain"):
                    dna_lines.append(f"- 配角反应链：{pacing['reaction_chain']}")
            if isinstance(pkg, dict) and pkg.get("goldfinger_loop"):
                dna_lines.append(f"- 金手指变现节拍：{pkg['goldfinger_loop']}")
            style_dna_rules = rep.get("style_dna_rules") or []
            if isinstance(style_dna_rules, list) and style_dna_rules:
                dna_lines.append("- 可执行文风 DNA 硬规：")
                for rule in style_dna_rules[:5]:
                    if str(rule).strip():
                        dna_lines.append(f"  * {str(rule).strip()}")
            fb_audit = rep.get("reader_feedback_audit") or {}
            if isinstance(fb_audit, dict) and isinstance(fb_audit.get("poison_points"), list):
                avoid_rules = [
                    str(p.get("avoidance_rule") or p.get("issue") or "").strip()
                    for p in fb_audit["poison_points"][:3]
                    if isinstance(p, dict) and str(p.get("avoidance_rule") or p.get("issue") or "").strip()
                ]
                if avoid_rules:
                    dna_lines.append("- 读者实测毒点避坑：")
                    for ar in avoid_rules:
                        dna_lines.append(f"  * {ar}")
            dna_text = "\n".join(dna_lines)

            scenes = parse_style_fingerprint(proj["style_fingerprint"] or "")
            scenes["global"] = _replace_or_append_benchmark_slot(scenes.get("global", ""), dna_text)
            scene_dna = rep.get("scene_style_dna") if isinstance(rep.get("scene_style_dna"), dict) else {}
            for sc_key in ("battle", "dialogue", "thrill", "daily", "suspense", "scene"):
                sc_val = str(scene_dna.get(sc_key) or "").strip()
                if sc_val:
                    sc_note = f"【对标《{rec['title']}》{sc_key}场景 DNA】{sc_val}"
                    scenes[sc_key] = _replace_or_append_benchmark_slot(scenes.get(sc_key, ""), sc_note)
            if isinstance(pacing, dict) and pacing.get("reaction_chain") and not str(scene_dna.get("thrill") or "").strip():
                t_note = f"【对标《{rec['title']}》爆发与反应链】{pacing['reaction_chain']}"
                scenes["thrill"] = _replace_or_append_benchmark_slot(scenes.get("thrill", ""), t_note)
            serialized = serialize_style_fingerprint(scenes)
            if (proj["style_fingerprint"] or "").strip() and (proj["style_fingerprint"] or "").strip() != serialized.strip():
                try:
                    from ..services.ai_history_service import save_snapshot
                    save_snapshot(
                        kind="asset_snapshot:style_fingerprint",
                        content=str(proj["style_fingerprint"]),
                        title=f"对标覆盖前备份 · 《{rec['title']}》",
                        trigger="重生成",
                        project_id=payload.project_id,
                        new_content=serialized,
                    )
                except Exception:
                    pass
            conn.execute(
                "UPDATE projects SET style_fingerprint = ?, updated_at = ? WHERE id = ?",
                (serialized, now, payload.project_id),
            )
            applied_actions.append("已更新独立对标文风 DNA 槽位（不污染原有文风）")

    return {
        "ok": True,
        "project_id": payload.project_id,
        "report_id": report_id,
        "report_title": rec["title"],
        "detail": "；".join(applied_actions),
    }


def _save_rank_list_and_items(
    source_name: str,
    url: str,
    platform: str,
    top_n: int,
    status_code: int,
    notice: str,
    items_data: List[Dict],
    search_meta: Optional[Dict[str, Any]] = None,
) -> Dict:
    from ..services.cloud_sync_service import clear_sync_tombstone
    from ..services.trend_deconstruct_service import _find_existing_book_report, _has_valid_report_json

    now = datetime.now().isoformat(timespec="seconds")
    search_meta_json = json.dumps(search_meta, ensure_ascii=False) if search_meta else ""
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO rank_lists (source_name, url, platform, top_n, status_code, notice, trend_report, search_meta_json, created_at)
            VALUES (?, ?, ?, ?, ?, ?, '', ?, ?)
            """,
            (source_name, url, platform, top_n, status_code, notice, search_meta_json, now),
        )
        clear_sync_tombstone(conn, "rank_list", f"{platform}||{source_name}")
        clear_sync_tombstone(conn, "rank_list", source_name)
        list_id = cur.lastrowid
        for it in items_data:
            rag_id = int(it.get("rag_book_id") or 0)
            ch_analyzed = 0
            src_mode = ""
            rep_json = ""
            existing_rep = _find_existing_book_report(
                conn=conn,
                platform=platform,
                book_id=str(it.get("book_id") or ""),
                title=str(it.get("title") or ""),
                author=str(it.get("author") or ""),
                rag_book_id=rag_id,
            )
            if existing_rep and int(existing_rep.get("chapters_analyzed") or 0) > 0 and _has_valid_report_json(existing_rep):
                if existing_rep.get("status") == "done":
                    ch_analyzed = int(existing_rep.get("chapters_analyzed") or 0)
                    src_mode = str(existing_rep.get("source_mode") or "")
                    rep_json = str(existing_rep.get("report_json") or "")
                    if rag_id <= 0 and int(existing_rep.get("rag_book_id") or 0) > 0:
                        rag_id = int(existing_rep["rag_book_id"])

            conn.execute(
                """
                INSERT INTO rank_items (
                    list_id, rank_num, title, author, category, synopsis,
                    book_id, book_url, cover_url, stats_text, rag_book_id,
                    chapters_analyzed, source_mode, deconstruct_report, detail_json, updated_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    list_id,
                    it["rank_num"],
                    it["title"],
                    it.get("author", ""),
                    it.get("category", ""),
                    it.get("synopsis", ""),
                    it.get("book_id", ""),
                    it.get("book_url", ""),
                    it.get("cover_url", ""),
                    it.get("stats_text", ""),
                    rag_id,
                    ch_analyzed,
                    src_mode,
                    rep_json,
                    str(it.get("detail_json") or ""),
                    now,
                ),
            )
        saved_items = [
            dict(r)
            for r in conn.execute(
                "SELECT * FROM rank_items WHERE list_id = ? ORDER BY rank_num ASC",
                (list_id,),
            ).fetchall()
        ]

    return {
        "id": list_id,
        "source_name": source_name,
        "url": url,
        "platform": platform,
        "top_n": top_n,
        "status_code": status_code,
        "notice": notice,
        "trend_report": "",
        "search_meta": search_meta,
        "items": saved_items,
        "created_at": now,
    }


@router.get("/lists")
def get_rank_lists(summary: bool = False, limit: int = 20, offset: int = 0):
    safe_limit = max(1, min(100, int(limit)))
    safe_offset = max(0, int(offset))
    with db_session() as conn:
        lists = conn.execute(
            "SELECT * FROM rank_lists ORDER BY id DESC LIMIT ? OFFSET ?",
            (safe_limit, safe_offset),
        ).fetchall()
        items_by_list: dict[int, list[dict]] = {}
        counts_by_list: dict[int, int] = {}
        if lists:
            list_ids = [int(l["id"]) for l in lists]
            placeholders = ",".join("?" for _ in list_ids)
            if summary:
                cnt_rows = conn.execute(
                    f"SELECT list_id, COUNT(*) AS cnt FROM rank_items WHERE list_id IN ({placeholders}) GROUP BY list_id",
                    tuple(list_ids),
                ).fetchall()
                for cr in cnt_rows:
                    counts_by_list[int(cr["list_id"])] = int(cr["cnt"])
            else:
                all_items = conn.execute(
                    f"SELECT * FROM rank_items WHERE list_id IN ({placeholders}) ORDER BY list_id ASC, rank_num ASC",
                    tuple(list_ids),
                ).fetchall()
                for item in all_items:
                    lid = int(item["list_id"])
                    items_by_list.setdefault(lid, []).append(dict(item))
        result = []
        for l in lists:
            d = dict(l)
            raw_meta = d.pop("search_meta_json", "") or ""
            if summary:
                d["search_meta"] = None
                d["items"] = []
                d["item_count"] = counts_by_list.get(int(l["id"]), 0)
            else:
                parsed_meta = None
                if raw_meta.strip():
                    try:
                        parsed_meta = json.loads(raw_meta)
                    except Exception:
                        parsed_meta = None
                d["search_meta"] = parsed_meta
                d["items"] = items_by_list.get(int(l["id"]), [])
                d["item_count"] = len(d["items"])
            result.append(d)
    return result


@router.get("/lists/{list_id}")
def get_single_rank_list(list_id: int):
    with db_session() as conn:
        l = conn.execute("SELECT * FROM rank_lists WHERE id = ?", (list_id,)).fetchone()
        if not l:
            raise HTTPException(status_code=404, detail="榜单不存在")
        items = conn.execute(
            "SELECT * FROM rank_items WHERE list_id = ? ORDER BY rank_num ASC",
            (list_id,),
        ).fetchall()
        d = dict(l)
        raw_meta = d.pop("search_meta_json", "") or ""
        parsed_meta = None
        if raw_meta.strip():
            try:
                parsed_meta = json.loads(raw_meta)
            except Exception:
                parsed_meta = None
        d["search_meta"] = parsed_meta
        d["items"] = [dict(i) for i in items]
        d["item_count"] = len(d["items"])
    return d


@router.delete("/lists/{list_id}")
def delete_rank_list(list_id: int):
    from ..services.cloud_sync_service import record_sync_tombstone

    with db_session() as conn:
        rrow = conn.execute(
            "SELECT platform, source_name FROM rank_lists WHERE id = ?",
            (list_id,),
        ).fetchone()
        conn.execute("DELETE FROM rank_lists WHERE id = ?", (list_id,))
        if rrow and rrow["source_name"]:
            plat = str(rrow["platform"] or "custom")
            sname = str(rrow["source_name"])
            record_sync_tombstone(conn, "rank_list", f"{plat}||{sname}")
    return {"ok": True}


@router.post("/fetch")
async def fetch_rank_from_url(payload: FetchRankRequest):
    platform = (
        detect_platform(payload.url, payload.source_name)
        if payload.platform in ("", "auto")
        else payload.platform
    )
    try:
        resp, smart_items = await fetch_rank_page_smart(
            payload.url.strip(),
            platform=platform,
            top_n=payload.top_n,
            force_refresh=payload.force_refresh,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc))

    status_code = int(resp.get("status_code") or 200)
    body = resp.get("body") or ""
    via_browser = bool(resp.get("via_browser"))
    search_meta = resp.get("search_meta") if isinstance(resp.get("search_meta"), dict) else None
    is_search_url = "/so/" in payload.url.lower() or "/search/" in payload.url.lower()
    is_structured_api = bool(resp.get("is_structured_api"))

    if not smart_items and resp.get("api_empty_detail"):
        return _save_rank_list_and_items(
            payload.source_name,
            payload.url,
            platform,
            payload.top_n,
            status_code,
            str(resp["api_empty_detail"]),
            [],
            search_meta=search_meta,
        )

    if not smart_items and resp.get("is_search_empty"):
        notice = f"未搜索到匹配的小说（HTTP {status_code}，耗时 {resp.get('elapsed_ms', 0)} ms），可尝试更换关键词或放宽筛选条件。"
        return _save_rank_list_and_items(
            payload.source_name, payload.url, platform, payload.top_n, status_code, notice, [], search_meta=search_meta
        )

    if not smart_items and (status_code in (0, 202, 403) or len(body.strip()) < 450):
        notice = (
            f"目标站点返回 HTTP {status_code}（仅 {len(body)} 字节，触发了反爬/JS 校验），"
            "请确认本机已安装 Edge/Chrome 或稍后重试。"
        )
        return _save_rank_list_and_items(
            payload.source_name, payload.url, platform, payload.top_n, status_code, notice, [], search_meta=search_meta
        )

    if smart_items:
        # Enrich local RAG book matching
        from ..services.trend_deconstruct_service import _match_local_rag_book_id
        items_data = []
        for idx, it in enumerate(smart_items[: payload.top_n], start=1):
            it["rank_num"] = idx
            it["rag_book_id"] = _match_local_rag_book_id(it.get("title", ""))
            items_data.append(it)
    elif (is_search_url and platform in ("qidian", "fanqie")) or is_structured_api:
        items_data = []
    else:
        try:
            items_data = await extract_rank_items(
                raw_content=body,
                url=payload.url,
                platform=platform,
                top_n=payload.top_n,
            )
        except Exception as exc:
            notice = f"页面已拉取（HTTP {status_code}），但自动结构化解析失败：{exc}"
            return _save_rank_list_and_items(
                payload.source_name, payload.url, platform, payload.top_n, status_code, notice, [], search_meta=search_meta
            )

    if not items_data:
        notice = (
            f"搜索页已返回 HTTP {status_code}，但未解析出匹配书籍（可尝试切换筛选条件、重试，或点击「原网页」确认是否有结果）。"
            if is_search_url
            else f"页面已返回 HTTP {status_code}，但未解析出有效书籍条目（目标站点可能触发验证码或字体加密）。"
        )
    else:
        matched_rag = sum(1 for x in items_data if x.get("rag_book_id"))
        rag_hint = f"，自动关联本地全文 {matched_rag} 本" if matched_rag else ""
        if resp.get("via_hot_cache"):
            engine_hint = "30s热缓存秒回"
        elif resp.get("via_warm_tab"):
            engine_hint = "常驻签名页极速直连"
        elif via_browser:
            engine_hint = "常驻浏览器急速渲染" if resp.get("via_cdp") else "浏览器渲染"
        elif resp.get("via_cookie_cache"):
            engine_hint = f"HTTP {status_code}·会话复用"
        else:
            engine_hint = f"HTTP {status_code}"
        notice = f"成功扫榜 Top {len(items_data)}（{engine_hint}，耗时 {resp.get('elapsed_ms', 0)} ms{rag_hint}）"

    saved = _save_rank_list_and_items(
        payload.source_name, payload.url, platform, payload.top_n, status_code, notice, items_data, search_meta=search_meta
    )
    if saved.get("items"):
        from ..services.rank_crawler_service import enrich_rank_list_items_background
        from ..services.task_manager import track_background_task

        track_background_task(
            enrich_rank_list_items_background(int(saved["id"]), platform),
            name=f"enrich_rank_list:{saved['id']}",
        )
    return saved


@router.post("/analyze")
async def analyze_selected_books(payload: AnalyzeRankRequest):
    list_id = payload.list_id
    if not list_id:
        if not payload.item_ids:
            raise HTTPException(status_code=400, detail="请指定榜单或书籍样本")
        with db_session() as conn:
            row = conn.execute(
                "SELECT list_id FROM rank_items WHERE id = ?",
                (payload.item_ids[0],),
            ).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="未找到选中的书籍")
        list_id = int(row["list_id"])
    try:
        if payload.async_mode:
            return start_board_trend_report_task(
                list_id=list_id,
                item_ids=payload.item_ids or None,
            )
        return await generate_board_trend_report(
            list_id=list_id,
            item_ids=payload.item_ids or None,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"趋势报告生成失败：{exc}")


class IngestRawRankRequest(BaseModel):
    source_name: str = Field(default="浏览器采集榜单")
    url: str = Field(default="browser://capture")
    raw_content: str = Field(..., min_length=20)
    platform: str = Field(default="auto")
    top_n: int = Field(default=20, ge=1, le=30)
    captured_links: List[Dict[str, str]] = Field(default_factory=list)


@router.post("/ingest-raw")
async def ingest_raw_rank(payload: IngestRawRankRequest):
    platform = (
        detect_platform(payload.url, payload.source_name)
        if payload.platform in ("", "auto")
        else payload.platform
    )
    raw = payload.raw_content.strip()

    if "<html" in raw.lower() or "<div" in raw.lower() or "<li" in raw.lower():
        soup = BeautifulSoup(raw, "html.parser")
        for tag in soup(["script", "style", "noscript"]):
            tag.decompose()
        plain_check = "\n".join(line.strip() for line in soup.get_text("\n").splitlines() if line.strip())
    else:
        plain_check = raw

    pua_hits = len(PUA_PATTERN.findall(plain_check[:4000]))
    if pua_hits >= 15 and platform != "fanqie":
        notice = f"检测到采集内容含 {pua_hits} 处自定义字体加密字符，无法明文解析。"
        return _save_rank_list_and_items(
            payload.source_name, payload.url, platform, payload.top_n, 200, notice, []
        )

    try:
        items_data = await extract_rank_items(
            raw_content=raw,
            url=payload.url,
            platform=platform,
            top_n=payload.top_n,
            captured_links=payload.captured_links,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"后端解析失败：{exc}")

    matched_rag = sum(1 for x in items_data if x.get("rag_book_id"))
    rag_hint = f"，自动关联本地全文 {matched_rag} 本" if matched_rag else ""
    notice = f"已从浏览器采集解析 Top {len(items_data)} 书籍{rag_hint}"
    return _save_rank_list_and_items(
        payload.source_name, payload.url, platform, payload.top_n, 200, notice, items_data
    )


@router.post("/items/{item_id}/deconstruct")
async def deconstruct_single_item(item_id: int, payload: SingleDeconstructRequest):
    try:
        if payload.async_mode:
            return start_single_deconstruct_task(
                item_id=item_id,
                chapter_count=payload.chapter_count,
                try_online_fetch=payload.try_online_fetch,
            )
        return await deconstruct_rank_item(
            item_id=item_id,
            chapter_count=payload.chapter_count,
            try_online_fetch=payload.try_online_fetch,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"单书拆书失败：{exc}")


@router.get("/items/{item_id}/detail")
async def get_rank_item_detail(item_id: int):
    """Return full untruncated metadata for a rank book item, enriching synopsis/tags/word_count from its book page."""
    from ..services.rank_crawler_service import fetch_book_detail_smart

    with db_session() as conn:
        row = conn.execute(
            """
            SELECT i.*, l.platform AS list_platform, l.source_name AS list_source_name
            FROM rank_items i
            JOIN rank_lists l ON l.id = i.list_id
            WHERE i.id = ?
            """,
            (item_id,),
        ).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="榜单书籍不存在")

    item = dict(row)
    platform = item.get("list_platform") or detect_platform(item.get("book_url") or "", item.get("list_source_name") or "")
    stored_synopsis = (item.get("synopsis") or "").strip()
    book_url = (item.get("book_url") or "").strip()
    book_id = (item.get("book_id") or "").strip()

    # Fast path: return immediately from persisted detail_json if already enriched (0 network calls)
    stored_detail: Dict = {}
    if item.get("detail_json"):
        try:
            parsed_dj = json.loads(item["detail_json"])
            if isinstance(parsed_dj, dict):
                stored_detail = parsed_dj
        except Exception:
            stored_detail = {}

    def _safe_author(raw_au: str, fallback_au: str, title_str: str) -> str:
        norm_t = re.sub(r"[《》\s]+", "", title_str or "")
        for cand in (raw_au, fallback_au):
            c = (cand or "").strip()
            if c and re.sub(r"[《》\s]+", "", c) != norm_t:
                return c
        return ""

    stored_syn_incomplete = (
        not stored_synopsis
        or len(stored_synopsis) < 35
        or stored_synopsis.endswith(("...", "…", "……"))
        or stored_synopsis.startswith("番茄小说提供")
        or "精彩小说尽在番茄小说网" in stored_synopsis
    )
    if stored_detail.get("detail_enriched") and not stored_syn_incomplete:
        wn = int(stored_detail.get("word_num") or 0)
        sc = int(stored_detail.get("serial_count") or 0)
        acw = int(stored_detail.get("avg_chapter_words") or 0) or (int(round(wn / sc)) if (wn > 0 and sc > 0) else 0)
        return {
            "item_id": item["id"],
            "rank_num": item["rank_num"],
            "title": item["title"],
            "author": _safe_author(str(item.get("author") or ""), str(stored_detail.get("author") or ""), str(item["title"])),
            "author_level": str(stored_detail.get("author_level") or ""),
            "category": item.get("category") or "",
            "synopsis": stored_synopsis,
            "stats_text": item.get("stats_text") or "",
            "book_id": book_id,
            "book_url": book_url,
            "cover_url": item.get("cover_url") or stored_detail.get("cover_url") or "",
            "platform": platform,
            "source_name": item.get("list_source_name") or "",
            "tags": stored_detail.get("tags") or [],
            "word_count": stored_detail.get("word_count") or "",
            "word_num": wn,
            "read_num": int(stored_detail.get("read_num") or 0),
            "read_count_all": int(stored_detail.get("read_count_all") or 0),
            "read_retention_pct": float(stored_detail.get("read_retention_pct") or 0.0),
            "bookshelf_num": int(stored_detail.get("bookshelf_num") or 0),
            "shelf_cnt_history": int(stored_detail.get("shelf_cnt_history") or 0),
            "shelf_retention_pct": float(stored_detail.get("shelf_retention_pct") or 0.0),
            "listen_count": int(stored_detail.get("listen_count") or 0),
            "listen_ratio_pct": float(stored_detail.get("listen_ratio_pct") or 0.0),
            "keep_publish_days": int(stored_detail.get("keep_publish_days") or 0),
            "daily_avg_words": int(stored_detail.get("daily_avg_words") or 0),
            "quality_rate": int(stored_detail.get("quality_rate") or 0),
            "book_short_name": str(stored_detail.get("book_short_name") or ""),
            "ticket_num": int(stored_detail.get("ticket_num") or 0),
            "recommend_num": int(stored_detail.get("recommend_num") or 0),
            "week_recommend_num": int(stored_detail.get("week_recommend_num") or 0),
            "is_vip": bool(stored_detail.get("is_vip")),
            "fans_num": int(stored_detail.get("fans_num") or 0),
            "serial_count": sc,
            "avg_chapter_words": acw,
            "update_ts": int(stored_detail.get("update_ts") or 0),
            "create_ts": int(stored_detail.get("create_ts") or 0),
            "role": str(stored_detail.get("role") or ""),
            "score_num": float(stored_detail.get("score_num") or 0.0),
            "status": stored_detail.get("status") or "",
            "latest_chapter": stored_detail.get("latest_chapter") or "",
            "detail_enriched": True,
        }

    fetched: Dict = {}
    if book_url or book_id:
        try:
            fetched = await fetch_book_detail_smart(book_url=book_url, platform=platform, book_id=book_id)
        except Exception:
            fetched = {}

    fetched_synopsis = str(fetched.get("synopsis") or "").strip()
    looks_truncated = (
        stored_synopsis.endswith(("...", "…", "……"))
        or stored_synopsis.startswith("番茄小说提供")
        or "精彩小说尽在番茄小说网" in stored_synopsis
        or len(stored_synopsis) < 60
    )
    full_synopsis = (
        fetched_synopsis
        if fetched_synopsis and (len(fetched_synopsis) > len(stored_synopsis) or looks_truncated)
        else stored_synopsis
    )
    enriched = bool(fetched_synopsis and full_synopsis != stored_synopsis) or bool(
        fetched.get("tags") or fetched.get("word_count") or fetched.get("latest_chapter")
    )

    # Persist enriched metadata & full synopsis into rank_items so subsequent clicks never re-fetch
    clean_author = _safe_author(str(fetched.get("author") or ""), str(item.get("author") or ""), str(item["title"]))
    author_level = str(fetched.get("author_level") or stored_detail.get("author_level") or "")
    word_num = int(fetched.get("word_num") or stored_detail.get("word_num") or 0)
    read_num = int(fetched.get("read_num") or stored_detail.get("read_num") or 0)
    bookshelf_num = int(fetched.get("bookshelf_num") or stored_detail.get("bookshelf_num") or 0)
    ticket_num = int(fetched.get("ticket_num") or stored_detail.get("ticket_num") or 0)
    recommend_num = int(fetched.get("recommend_num") or stored_detail.get("recommend_num") or 0)
    week_recommend_num = int(fetched.get("week_recommend_num") or stored_detail.get("week_recommend_num") or 0)
    is_vip = bool(fetched.get("is_vip") or stored_detail.get("is_vip"))
    fans_num = int(fetched.get("fans_num") or stored_detail.get("fans_num") or 0)
    read_count_all = int(fetched.get("read_count_all") or stored_detail.get("read_count_all") or 0)
    read_retention_pct = float(fetched.get("read_retention_pct") or stored_detail.get("read_retention_pct") or 0.0)
    shelf_cnt_history = int(fetched.get("shelf_cnt_history") or stored_detail.get("shelf_cnt_history") or 0)
    shelf_retention_pct = float(fetched.get("shelf_retention_pct") or stored_detail.get("shelf_retention_pct") or 0.0)
    listen_count = int(fetched.get("listen_count") or stored_detail.get("listen_count") or 0)
    listen_ratio_pct = float(fetched.get("listen_ratio_pct") or stored_detail.get("listen_ratio_pct") or 0.0)
    keep_publish_days = int(fetched.get("keep_publish_days") or stored_detail.get("keep_publish_days") or 0)
    daily_avg_words = int(fetched.get("daily_avg_words") or stored_detail.get("daily_avg_words") or 0)
    quality_rate = int(fetched.get("quality_rate") or stored_detail.get("quality_rate") or 0)
    book_short_name = str(fetched.get("book_short_name") or stored_detail.get("book_short_name") or "")
    serial_count = int(fetched.get("serial_count") or stored_detail.get("serial_count") or 0)
    avg_chapter_words = (
        int(fetched.get("avg_chapter_words") or stored_detail.get("avg_chapter_words") or 0)
        or (int(round(word_num / serial_count)) if (word_num > 0 and serial_count > 0) else 0)
    )
    update_ts = int(fetched.get("update_ts") or stored_detail.get("update_ts") or 0)
    create_ts = int(fetched.get("create_ts") or stored_detail.get("create_ts") or 0)
    role = str(fetched.get("role") or stored_detail.get("role") or "")
    score_num = float(fetched.get("score_num") or stored_detail.get("score_num") or 0.0)
    if enriched or fetched_synopsis:
        detail_obj = {
            **stored_detail,
            "tags": fetched.get("tags") or stored_detail.get("tags") or [],
            "word_count": fetched.get("word_count") or stored_detail.get("word_count") or "",
            "word_num": word_num,
            "read_num": read_num,
            "bookshelf_num": bookshelf_num,
            "ticket_num": ticket_num,
            "recommend_num": recommend_num,
            "week_recommend_num": week_recommend_num,
            "is_vip": is_vip,
            "fans_num": fans_num,
            "read_count_all": read_count_all,
            "read_retention_pct": read_retention_pct,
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
            "role": role,
            "score_num": score_num,
            "status": fetched.get("status") or stored_detail.get("status") or "",
            "latest_chapter": fetched.get("latest_chapter") or stored_detail.get("latest_chapter") or "",
            "author": clean_author,
            "author_level": author_level,
            "cover_url": fetched.get("cover_url") or stored_detail.get("cover_url") or "",
            "detail_enriched": True,
        }
        with db_session() as conn:
            conn.execute(
                "UPDATE rank_items SET synopsis = ?, detail_json = ? WHERE id = ?",
                (full_synopsis[:1500], json.dumps(detail_obj, ensure_ascii=False), item_id),
            )

    return {
        "item_id": item["id"],
        "rank_num": item["rank_num"],
        "title": item["title"],
        "author": clean_author,
        "author_level": author_level,
        "category": item.get("category") or "",
        "synopsis": full_synopsis,
        "stats_text": item.get("stats_text") or "",
        "book_id": book_id,
        "book_url": book_url,
        "cover_url": item.get("cover_url") or fetched.get("cover_url") or "",
        "platform": platform,
        "source_name": item.get("list_source_name") or "",
        "tags": fetched.get("tags") or stored_detail.get("tags") or [],
        "word_count": fetched.get("word_count") or stored_detail.get("word_count") or "",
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
        "avg_chapter_words": avg_chapter_words,
        "update_ts": update_ts,
        "create_ts": create_ts,
        "role": role,
        "score_num": score_num,
        "status": fetched.get("status") or stored_detail.get("status") or "",
        "latest_chapter": fetched.get("latest_chapter") or stored_detail.get("latest_chapter") or "",
        "detail_enriched": enriched,
    }


def _load_rank_item_context(item_id: int):
    with db_session() as conn:
        row = conn.execute(
            """
            SELECT i.*, l.platform AS list_platform, l.source_name AS list_source_name
            FROM rank_items i
            JOIN rank_lists l ON l.id = i.list_id
            WHERE i.id = ?
            """,
            (item_id,),
        ).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="榜单书籍不存在")
    it = dict(row)
    platform = it.get("list_platform") or detect_platform(it.get("book_url") or "", it.get("list_source_name") or "")
    from ..services.trend_deconstruct_service import _derive_item_category_and_tags

    cat, _tags, stats = _derive_item_category_and_tags(it)
    return it, platform, cat, stats


@router.get("/items/{item_id}/toc")
async def get_rank_item_book_toc(
    item_id: int,
    force_refresh: bool = False,
):
    it, platform, cat, stats = _load_rank_item_context(item_id)
    return await get_book_toc(
        platform=platform,
        book_id=str(it.get("book_id") or ""),
        book_url=str(it.get("book_url") or ""),
        title=it["title"],
        author=it.get("author") or "",
        category=cat,
        stats_text=stats,
        rag_book_id=int(it.get("rag_book_id") or 0),
        report_id=0,
        force_refresh=force_refresh,
    )


@router.get("/items/{item_id}/chapters")
async def get_rank_item_sample_chapters(
    item_id: int,
    chapter_count: int = 10,
    fetch_if_missing: bool = True,
    force_fetch: bool = False,
    all_free: bool = False,
):
    it, platform, cat, stats = _load_rank_item_context(item_id)
    want_all = bool(all_free) or int(chapter_count) <= 0
    target_n = 0 if want_all else max(1, min(500, int(chapter_count or 10)))
    return await get_or_fetch_book_chapters(
        platform=platform,
        book_id=str(it.get("book_id") or ""),
        book_url=str(it.get("book_url") or ""),
        title=it["title"],
        author=it.get("author") or "",
        category=cat,
        stats_text=stats,
        rag_book_id=int(it.get("rag_book_id") or 0),
        report_id=0,
        chapter_count=target_n,
        fetch_if_missing=fetch_if_missing,
        force_fetch=force_fetch,
        all_free=want_all,
    )


@router.get("/items/{item_id}/chapters/download")
async def download_rank_item_sample_chapters(
    item_id: int,
    format: str = "txt",
    chapter_count: int = 20,
    all_free: bool = False,
    include_reviews: bool = False,
    skip_prefetch: bool = False,
):
    want_all = bool(all_free) or int(chapter_count) <= 0
    target_n = 0 if want_all else max(1, min(500, int(chapter_count or 20)))
    data = await get_rank_item_sample_chapters(
        item_id=item_id,
        chapter_count=target_n,
        fetch_if_missing=True,
        force_fetch=False,
        all_free=want_all,
    )
    export_chapters = data["chapters"] if want_all else data["chapters"][:target_n]
    if not export_chapters:
        raise HTTPException(status_code=404, detail="当前未能拉取到该书的公开免费章节（可能为付费章或站点拦截）")
    ext = "md" if format.lower() == "md" else "txt"
    book_reviews: list[dict] = []
    para_map: dict[int, list[dict]] = {}
    if include_reviews:
        book_reviews, para_map = await _load_reviews_for_export(
            platform=data.get("platform") or "custom",
            book_id=str(data.get("book_id") or ""),
            book_url=str(data.get("book_url") or ""),
            title=data.get("title") or "",
            book_key=data.get("book_key") or "",
            chapters=export_chapters,
            skip_prefetch=skip_prefetch,
        )
    content = build_chapters_download_text(
        title=data["title"],
        author=data["author"],
        category=data["category"],
        book_url=data["book_url"],
        stats_text=data["stats_text"],
        chapters=export_chapters,
        fmt=ext,
        book_reviews=book_reviews,
        para_comments_by_ch=para_map,
        include_reviews=include_reviews,
    )
    filename = _build_export_filename(
        data.get("title") or "",
        data.get("author") or "",
        len(export_chapters),
        ext,
        fallback_stem=f"item_{item_id}",
        include_reviews=include_reviews,
    )
    media_type = "text/markdown; charset=utf-8" if ext == "md" else "text/plain; charset=utf-8"
    return Response(
        content=content.encode("utf-8"),
        media_type=media_type,
        headers={"Content-Disposition": f"attachment; filename*=UTF-8''{quote(filename)}"},
    )


@router.post("/items/{item_id}/comments/prefetch")
async def prefetch_rank_item_comments_for_export(
    item_id: int,
    payload: PrefetchExportCommentsRequest,
):
    it, platform, cat, stats = _load_rank_item_context(item_id)
    return _start_export_comments_prefetch_task(
        kind="item",
        target_id=item_id,
        platform=platform,
        book_id=str(it.get("book_id") or ""),
        book_url=str(it.get("book_url") or ""),
        title=it["title"],
        author=it.get("author") or "",
        category=cat,
        stats_text=stats,
        rag_book_id=int(it.get("rag_book_id") or 0),
        report_id=0,
        payload=payload,
    )


@router.get("/items/{item_id}/reviews")
async def get_rank_item_book_reviews(
    item_id: int,
    force_refresh: bool = False,
    offset: int = 0,
    page_size: int = 20,
    sort: str = "hot",
):
    it, platform, _cat, _stats = _load_rank_item_context(item_id)
    book_id = str(it.get("book_id") or "")
    book_key = _compute_book_key(platform, book_id, it["title"])
    return await get_or_fetch_book_reviews(
        platform=platform,
        book_id=book_id,
        book_url=str(it.get("book_url") or ""),
        title=it["title"],
        book_key=book_key,
        force_refresh=force_refresh,
        offset=offset,
        page_size=page_size,
        sort=sort,
    )


@router.get("/items/{item_id}/chapters/{chapter_num}/comments")
async def get_rank_item_chapter_comments(
    item_id: int,
    chapter_num: int,
    force_refresh: bool = False,
):
    it, platform, _cat, _stats = _load_rank_item_context(item_id)
    book_id = str(it.get("book_id") or "")
    book_key = _compute_book_key(platform, book_id, it["title"])
    return await get_or_fetch_chapter_comments(
        platform=platform,
        book_id=book_id,
        book_url=str(it.get("book_url") or ""),
        book_key=book_key,
        chapter_num=chapter_num,
        force_refresh=force_refresh,
    )


@router.get("/items/{item_id}/chapters/{chapter_num}/comments/{para_index}")
async def get_rank_item_paragraph_comments(
    item_id: int,
    chapter_num: int,
    para_index: int,
    segment_id: int = 0,
    page: int = 1,
    page_size: int = 20,
    sort: str = "hot",
    force_refresh: bool = False,
):
    it, platform, _cat, _stats = _load_rank_item_context(item_id)
    book_id = str(it.get("book_id") or "")
    book_key = _compute_book_key(platform, book_id, it["title"])
    return await get_or_fetch_single_paragraph_comments(
        platform=platform,
        book_id=book_id,
        book_url=str(it.get("book_url") or ""),
        book_key=book_key,
        chapter_num=chapter_num,
        para_index=para_index,
        segment_id=segment_id,
        page=page,
        page_size=page_size,
        sort=sort,
        force_refresh=force_refresh,
    )


@router.get("/items/{item_id}/chapters/{chapter_num}")
async def get_rank_item_single_chapter(
    item_id: int,
    chapter_num: int,
    force_fetch: bool = False,
):
    it, platform, _cat, _stats = _load_rank_item_context(item_id)
    try:
        return await get_or_fetch_single_book_chapter(
            platform=platform,
            book_id=str(it.get("book_id") or ""),
            book_url=str(it.get("book_url") or ""),
            title=it["title"],
            rag_book_id=int(it.get("rag_book_id") or 0),
            report_id=0,
            chapter_num=chapter_num,
            force_fetch=force_fetch,
        )
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc))


def _propagate_item_rag_link(item_id: int, rag_book_id: int) -> None:
    from ..services.trend_deconstruct_service import _find_existing_book_report, _normalize_title

    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        row = conn.execute(
            """
            SELECT i.book_id, i.title, i.author, l.platform
            FROM rank_items i
            JOIN rank_lists l ON l.id = i.list_id
            WHERE i.id = ?
            """,
            (item_id,),
        ).fetchone()
        if not row:
            return
        plat = str(row["platform"] or "custom").strip().lower()
        bid = str(row["book_id"] or "").strip()
        ntitle = _normalize_title(row["title"] or "")
        siblings = conn.execute(
            """
            SELECT i.id, i.book_id, i.title, l.platform AS list_platform
            FROM rank_items i
            JOIN rank_lists l ON l.id = i.list_id
            """
        ).fetchall()
        for s in siblings:
            s_plat = str(s["list_platform"] or "custom").strip().lower()
            if s_plat != plat:
                continue
            if (bid and str(s["book_id"] or "").strip() == bid) or (ntitle and _normalize_title(s["title"] or "") == ntitle):
                conn.execute("UPDATE rank_items SET rag_book_id = ? WHERE id = ?", (rag_book_id, int(s["id"])))

        existing = _find_existing_book_report(
            conn=conn,
            platform=plat,
            book_id=bid,
            title=str(row["title"] or ""),
            author=str(row["author"] or ""),
            rag_book_id=rag_book_id,
        )
        if existing:
            conn.execute(
                "UPDATE book_deconstruct_reports SET rag_book_id = ?, updated_at = ? WHERE id = ?",
                (rag_book_id, now, int(existing["id"])),
            )


@router.post("/items/{item_id}/bind-rag")
def bind_item_rag_book(item_id: int, payload: BindRagBookRequest):
    with db_session() as conn:
        cur = conn.execute(
            "UPDATE rank_items SET rag_book_id = ? WHERE id = ?",
            (payload.rag_book_id, item_id),
        )
        if cur.rowcount == 0:
            raise HTTPException(status_code=404, detail="榜单书籍不存在")
    _propagate_item_rag_link(item_id, payload.rag_book_id)
    return {"ok": True, "item_id": item_id, "rag_book_id": payload.rag_book_id}


@router.post("/items/{item_id}/upload-text")
async def upload_text_for_rank_item(
    item_id: int,
    file: UploadFile = File(...),
    overwrite: bool = Form(True),
):
    """Upload a local TXT/MD/EPUB directly into RAG library and bind it to this rank item."""
    with db_session() as conn:
        row = conn.execute("SELECT id, title, author FROM rank_items WHERE id = ?", (item_id,)).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="榜单书籍不存在")

    raw_bytes = await file.read()
    if not raw_bytes:
        raise HTTPException(status_code=400, detail="上传文件为空")

    try:
        book = await ingest_novel(
            title=row["title"],
            author=row["author"] or "",
            file_name=file.filename or f"{row['title']}.txt",
            raw_bytes=raw_bytes,
            auto_tag=False,
            overwrite=overwrite,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"导入全文失败：{exc}")

    _propagate_item_rag_link(item_id, int(book["id"]))
    return {"ok": True, "item_id": item_id, "rag_book_id": book["id"], "book": book}


@router.post("/lists/{list_id}/batch-deconstruct")
async def batch_deconstruct_list(list_id: int, payload: BatchDeconstructRequest):
    with db_session() as conn:
        lst = conn.execute("SELECT id FROM rank_lists WHERE id = ?", (list_id,)).fetchone()
        if not lst:
            raise HTTPException(status_code=404, detail="榜单不存在")
        if payload.item_ids:
            target_ids = payload.item_ids
        else:
            limit = payload.top_n or 20
            rows = conn.execute(
                "SELECT id FROM rank_items WHERE list_id = ? ORDER BY rank_num ASC LIMIT ?",
                (list_id, limit),
            ).fetchall()
            target_ids = [int(r["id"]) for r in rows]

    if not target_ids:
        raise HTTPException(status_code=400, detail="没有可拆解的书籍")

    job_id = start_batch_deconstruct_job(
        list_id=list_id,
        item_ids=target_ids,
        chapter_count=payload.chapter_count,
        try_online_fetch=payload.try_online_fetch,
        auto_trend_report=payload.auto_trend_report,
    )
    return {"job_id": job_id, "total": len(target_ids), "chapter_count": payload.chapter_count}


@router.get("/jobs/{job_id}")
def poll_trend_job(job_id: str):
    job = get_trend_job(job_id)
    if job:
        return job
    # P2-5: TREND_JOBS 是进程内状态，服务重启后丢失；此时回退到 SQLite 持久化任务表，
    # 避免任务列表里还显示记录、点进去却 404 的前后端不一致。
    from ..services.task_manager import get_task

    persisted = get_task(job_id)
    if persisted:
        return persisted
    raise HTTPException(status_code=404, detail="拆书任务不存在")


@router.post("/jobs/{job_id}/cancel")
def stop_trend_job(job_id: str):
    ok = cancel_trend_job(job_id)
    if ok:
        return {"ok": True}
    # P2-5: 内存态查不到时，只要 SQLite 里有该任务记录就视为取消成功
    # （cancel_trend_job 内部已调用 tm_cancel_task 落库）。
    from ..services.task_manager import get_task

    if get_task(job_id):
        return {"ok": True}
    raise HTTPException(status_code=404, detail="拆书任务不存在")


@router.post("/reports/{report_id}/sync-to-rag")
async def sync_report_chapters_to_rag(report_id: int):
    try:
        return await sync_report_to_rag_library(report_id)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"同步参考书库失败: {exc}")


@router.post("/items/{item_id}/save-formula")
def save_formula_from_deconstruction(item_id: int, payload: SaveFormulaFromReportRequest):
    from ..services.cloud_sync_service import clear_sync_tombstone

    f_title = payload.title.strip()[:80]
    with db_session() as conn:
        row = conn.execute("SELECT title FROM rank_items WHERE id = ?", (item_id,)).fetchone()
        source_book = row["title"] if row else "榜单拆书"
        now = datetime.now().isoformat(timespec="seconds")
        cur = conn.execute(
            """
            INSERT INTO trope_formulas (title, category, source_book, steps_md, tags, created_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            (
                f_title,
                payload.category.strip()[:30],
                source_book,
                payload.steps_md.strip(),
                json.dumps(["榜单拆书", "开篇公式"], ensure_ascii=False),
                now,
            ),
        )
        clear_sync_tombstone(conn, "trope_formula", f_title)
        saved = conn.execute("SELECT * FROM trope_formulas WHERE id = ?", (cur.lastrowid,)).fetchone()
    item = dict(saved)
    item["tags"] = json.loads(item["tags"] or "[]")
    return item


# ==================== FANQIE BOOK DROUGHT SQUARE (番茄书荒广场) ====================


class DroughtFetchRequest(BaseModel):
    source_url: Optional[str] = None
    sync_cloud: bool = Field(default=False)


class DroughtConfigRequest(BaseModel):
    enabled: Optional[bool] = None
    source_url: Optional[str] = None
    interval_sec: Optional[int] = Field(default=None, ge=30, le=3600)


class DroughtCloudSyncRequest(BaseModel):
    direction: str = Field(default="push")  # push | pull


class DroughtAnalyzeRequest(BaseModel):
    limit: int = Field(default=30, ge=5, le=100)


@router.get("/drought/topics")
def get_drought_topics(sort: str = "heat", q: str = "", limit: int = 120, gender: str = "all"):
    from ..services.book_drought_service import list_drought_topics

    return list_drought_topics(sort=sort, q=q, limit=limit, gender=gender)


@router.get("/drought/topics/{topic_id}/history")
def get_drought_topic_trend_history(topic_id: str, limit: int = 200):
    from ..services.book_drought_service import get_drought_topic_history

    data = get_drought_topic_history(topic_id, limit=limit)
    if not data:
        raise HTTPException(status_code=404, detail="书荒话题不存在")
    return data


@router.delete("/drought/topics/{topic_id}")
def remove_drought_topic(topic_id: str):
    from ..services.book_drought_service import delete_drought_topic

    ok = delete_drought_topic(topic_id)
    if not ok:
        raise HTTPException(status_code=404, detail="书荒话题不存在")
    return {"ok": True}


@router.post("/drought/fetch")
async def trigger_drought_fetch(payload: Optional[DroughtFetchRequest] = None):
    from ..services.book_drought_service import fetch_and_record_drought_square

    req = payload or DroughtFetchRequest()
    return await fetch_and_record_drought_square(
        source_url=req.source_url,
        sync_cloud=req.sync_cloud,
    )


@router.post("/drought/config")
def save_drought_config(payload: DroughtConfigRequest):
    from ..services.book_drought_service import update_drought_config

    return update_drought_config(
        enabled=payload.enabled,
        source_url=payload.source_url,
        interval_sec=payload.interval_sec,
    )


@router.post("/drought/sync-cloud")
async def sync_drought_cloud(payload: DroughtCloudSyncRequest):
    from ..services.book_drought_service import pull_drought_topics_from_cloud, sync_drought_topics_to_cloud

    try:
        if payload.direction.strip().lower() == "pull":
            return await pull_drought_topics_from_cloud(silent=False, reason="manual")
        return await sync_drought_topics_to_cloud(silent=False, merge_remote=True, reason="manual")
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.post("/drought/analyze")
async def analyze_drought_square(payload: Optional[DroughtAnalyzeRequest] = None):
    from ..services.ai_history_service import save_ai_history
    from ..services.book_drought_service import analyze_drought_topics_report
    from ..services.task_manager import tracked_task_context

    req = payload or DroughtAnalyzeRequest()
    try:
        async with tracked_task_context(
            task_type="drought_insight",
            title=f"书荒广场洞察报告 (Top {req.limit})",
            detail="正在聚合书荒广场高频痛点生成蓝海洞察...",
            done_detail="书荒洞察报告已生成并存档",
        ):
            res = await analyze_drought_topics_report(limit=req.limit)
        try:
            save_ai_history(
                kind="drought_insight",
                content=res,
                title=f"书荒广场洞察 (Top {req.limit})",
            )
        except Exception:
            pass
        return res
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.post("/drought/topics/{topic_id}/pitch")
async def generate_drought_topic_pitch(topic_id: str):
    from ..services.ai_history_service import save_ai_history
    from ..services.market_intel_service import generate_pitch_from_drought_topic
    from ..services.task_manager import tracked_task_context

    try:
        async with tracked_task_context(
            task_type="market_pitch",
            title=f"书荒定向立项切口 ({topic_id[:16]})",
            detail="正在根据读者求书痛点生成高留存开书切口...",
            done_detail="定向开书切口已生成并存档",
        ):
            res = await generate_pitch_from_drought_topic(topic_id)
        try:
            save_ai_history(
                kind="market_pitch",
                content=res,
                title=f"书荒定向切口 · {str(res.get('topic_title') or topic_id)[:40]}",
            )
        except Exception:
            pass
        return res
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"生成开书立项方案失败: {exc}")


@router.get("/intel/overview")
def get_market_intel_overview(platform: str = "all", limit: int = 20):
    from ..services.market_intel_service import compute_market_intelligence

    return compute_market_intelligence(platform=platform, limit=limit)


class AutoScanConfigRequest(BaseModel):
    enabled: Optional[bool] = None
    interval_hours: Optional[int] = Field(default=None, ge=1, le=48)


class AutoScanTriggerRequest(BaseModel):
    include_qidian: bool = Field(default=True)


class PoisonRuleInjectRequest(BaseModel):
    project_id: int = Field(..., ge=1)
    rule_ids: Optional[List[str]] = None


class BenchmarkScoreRequest(BaseModel):
    title: str = Field(default="")
    synopsis: str = Field(default="")
    opening_text: str = Field(default="")
    platform: str = Field(default="fanqie")
    genre: str = Field(default="")
    use_llm: bool = Field(default=False)


class CompetitorWatchAddRequest(BaseModel):
    platform: str = Field(default="fanqie")
    title: str = Field(..., min_length=1)
    book_id: str = Field(default="")
    book_url: str = Field(default="")
    author: str = Field(default="")
    category: str = Field(default="")
    cover_url: str = Field(default="")
    board_name: str = Field(default="")
    rank_num: int = Field(default=0)
    stats_text: str = Field(default="")
    notes: str = Field(default="")


class DroughtFusionRequest(BaseModel):
    topic_id: str = Field(..., min_length=1)
    extra_focus: str = Field(default="")


class DailyBriefingGenerateRequest(BaseModel):
    use_llm: bool = Field(default=False)
    force_refresh: bool = Field(default=True)


@router.get("/intel/auto-scan/config")
def get_rank_auto_scan_config():
    from ..services.market_intel_service import get_auto_scan_config

    return get_auto_scan_config()


@router.post("/intel/auto-scan/config")
def save_rank_auto_scan_config(payload: AutoScanConfigRequest):
    from ..services.market_intel_service import update_auto_scan_config

    return update_auto_scan_config(enabled=payload.enabled, interval_hours=payload.interval_hours)


@router.post("/intel/auto-scan/run")
async def trigger_rank_auto_scan(payload: Optional[AutoScanTriggerRequest] = None):
    from ..services.market_intel_service import run_core_rank_auto_scan

    req = payload or AutoScanTriggerRequest()
    return await run_core_rank_auto_scan(include_qidian=req.include_qidian)


@router.get("/intel/poison-rules")
def get_drought_poison_rules():
    from ..services.market_intel_service import extract_drought_poison_rules

    return {"rules": extract_drought_poison_rules()}


@router.post("/intel/poison-rules/inject")
def inject_drought_poison_rules(payload: PoisonRuleInjectRequest):
    from ..services.market_intel_service import inject_poison_rules_to_project

    try:
        return inject_poison_rules_to_project(payload.project_id, rule_ids=payload.rule_ids)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.post("/intel/benchmark-score")
async def benchmark_score_draft(payload: BenchmarkScoreRequest):
    from ..services.ai_history_service import save_ai_history
    from ..services.market_intel_service import score_draft_against_market
    from ..services.task_manager import tracked_task_context

    try:
        async with tracked_task_context(
            task_type="draft_benchmark",
            title=f"草稿市场对标诊断：{payload.title.strip() or '未命名草稿'}",
            detail="正在对标全站榜单头部作品与书荒痛点打分...",
            done_detail="市场对标诊断已完成并存档",
        ):
            res = await score_draft_against_market(
                title=payload.title,
                synopsis=payload.synopsis,
                opening_text=payload.opening_text,
                platform=payload.platform,
                genre=payload.genre,
                use_llm=payload.use_llm,
            )
        try:
            save_ai_history(
                kind="draft_benchmark",
                content=res,
                title=f"市场对标 · {payload.title.strip() or '未命名草稿'} ({res.get('total_score', 0)}分)",
            )
        except Exception:
            pass
        return res
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"对标打分失败: {exc}")


@router.get("/intel/watchlist")
def get_competitor_watchlist():
    from ..services.market_intel_service import list_competitor_watchlist

    return {"items": list_competitor_watchlist()}


@router.post("/intel/watchlist")
def add_competitor_to_watchlist(payload: CompetitorWatchAddRequest):
    from ..services.market_intel_service import add_competitor_watch

    try:
        return add_competitor_watch(**payload.model_dump())
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.delete("/intel/watchlist/{watch_id}")
def delete_competitor_from_watchlist(watch_id: int):
    from ..services.market_intel_service import remove_competitor_watch

    ok = remove_competitor_watch(watch_id)
    if not ok:
        raise HTTPException(status_code=404, detail="监控记录不存在")
    return {"ok": True}


class WatchlistDeconstructRequest(BaseModel):
    chapter_count: int = Field(default=10, ge=1, le=50)
    add_chapters: int = Field(default=10, ge=1, le=30)
    try_online_fetch: bool = Field(default=True)


@router.post("/intel/watchlist/refresh")
async def refresh_watchlist():
    from ..services.market_intel_service import refresh_competitor_watchlist

    return await refresh_competitor_watchlist(fetch_live_detail=True)


@router.post("/intel/watchlist/{watch_id}/deconstruct")
async def deconstruct_competitor_watch_item(
    watch_id: int,
    payload: Optional[WatchlistDeconstructRequest] = None,
):
    """One-click AI deconstruct (or continue deconstruct if already analyzed) for a watched competitor."""
    req = payload or WatchlistDeconstructRequest()
    with db_session() as conn:
        w = conn.execute("SELECT * FROM competitor_watchlist WHERE id = ?", (watch_id,)).fetchone()
        if not w:
            raise HTTPException(status_code=404, detail="监控记录不存在")
        plat = str(w["platform"] or "fanqie")
        bid = str(w["book_id"] or "").strip()
        title = str(w["title"] or "").strip()
        book_url = str(w["book_url"] or "").strip()
        if not book_url and bid:
            book_url = (
                f"https://www.qidian.com/book/{bid}/"
                if plat == "qidian"
                else f"https://fanqienovel.com/page/{bid}"
            )

        # 1. If already has a completed report, continue deconstructing next N chapters
        existing_rep = None
        if bid:
            existing_rep = conn.execute(
                "SELECT id, status, chapters_analyzed FROM book_deconstruct_reports WHERE platform = ? AND book_id = ? ORDER BY id DESC LIMIT 1",
                (plat, bid),
            ).fetchone()
        if not existing_rep and title:
            existing_rep = conn.execute(
                "SELECT id, status, chapters_analyzed FROM book_deconstruct_reports WHERE title = ? ORDER BY id DESC LIMIT 1",
                (title,),
            ).fetchone()
        if existing_rep and str(existing_rep["status"] or "") == "done":
            return start_continue_deconstruct_task(
                int(existing_rep["id"]),
                add_chapters=req.add_chapters,
                try_online_fetch=req.try_online_fetch,
            )

        # 2. Reuse existing rank_items row or create a synthetic watchlist rank_items entry
        item_row = None
        if bid:
            item_row = conn.execute(
                "SELECT id FROM rank_items WHERE book_id = ? ORDER BY id DESC LIMIT 1",
                (bid,),
            ).fetchone()
        if not item_row and title:
            item_row = conn.execute(
                "SELECT id FROM rank_items WHERE title = ? ORDER BY id DESC LIMIT 1",
                (title,),
            ).fetchone()

        if item_row:
            item_id = int(item_row["id"])
        else:
            now = datetime.now().isoformat(timespec="seconds")
            synth_url = f"watchlist://{plat}"
            rl = conn.execute("SELECT id FROM rank_lists WHERE url = ? ORDER BY id DESC LIMIT 1", (synth_url,)).fetchone()
            if rl:
                list_id = int(rl["id"])
            else:
                list_id = int(
                    conn.execute(
                        """
                        INSERT INTO rank_lists (source_name, url, platform, top_n, status_code, notice, created_at)
                        VALUES (?, ?, ?, 50, 200, '竞品监控池快捷拆书', ?)
                        """,
                        ("竞品监控池", synth_url, plat, now),
                    ).lastrowid
                    or 0
                )
            item_id = int(
                conn.execute(
                    """
                    INSERT INTO rank_items (
                        list_id, rank_num, title, author, category, synopsis,
                        book_id, book_url, cover_url, stats_text, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, '', ?, ?, ?, ?, ?)
                    """,
                    (
                        list_id,
                        int(w["latest_rank"] or 1),
                        title,
                        str(w["author"] or ""),
                        str(w["category"] or ""),
                        bid,
                        book_url,
                        str(w["cover_url"] or ""),
                        str(w["latest_stats"] or ""),
                        now,
                    ),
                ).lastrowid
                or 0
            )

    return start_single_deconstruct_task(
        item_id,
        chapter_count=req.chapter_count,
        try_online_fetch=req.try_online_fetch,
    )


@router.post("/intel/drought-fusion")
async def run_drought_targeted_fusion(payload: DroughtFusionRequest):
    from ..services.market_intel_service import fuse_drought_with_top_books
    from ..services.task_manager import tracked_task_context

    try:
        async with tracked_task_context(
            task_type="drought_fusion",
            title=f"书荒定向融书选题 ({payload.topic_id[:16]})",
            detail="正在融合书荒痛点与在榜爆款生成选题方案...",
            done_detail="书荒定向融书方案已生成",
        ):
            return await fuse_drought_with_top_books(payload.topic_id, extra_focus=payload.extra_focus)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"书荒定向融书失败: {exc}")


@router.get("/intel/briefings")
async def get_daily_briefings(limit: int = 14):
    from ..services.market_intel_service import generate_daily_briefing, list_daily_briefings

    items = list_daily_briefings(limit=limit)
    today = datetime.now().strftime("%Y-%m-%d")
    if not any(b.get("brief_date") == today for b in items):
        try:
            today_brief = await generate_daily_briefing(use_llm=False, force_refresh=False)
            items = [today_brief] + [b for b in items if b.get("brief_date") != today]
        except Exception:
            pass
    return {"briefings": items[:limit]}


@router.post("/intel/briefings/generate")
async def trigger_daily_briefing(payload: Optional[DailyBriefingGenerateRequest] = None):
    from ..services.market_intel_service import generate_daily_briefing
    from ..services.task_manager import tracked_task_context

    req = payload or DailyBriefingGenerateRequest()
    try:
        async with tracked_task_context(
            task_type="morning_briefing",
            title="生成每日主编晨报",
            detail="正在汇总今日榜单风向、书荒异动与竞品动态...",
            done_detail="每日主编晨报已生成并存档",
        ):
            return await generate_daily_briefing(use_llm=req.use_llm, force_refresh=req.force_refresh)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"生成编辑晨报失败: {exc}")
