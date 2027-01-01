from collections import OrderedDict
import copy
from datetime import datetime, timezone
import json
import re
import threading
from typing import Any, Dict, Optional, Literal
from fastapi import APIRouter, File, Form, HTTPException, UploadFile
from fastapi.responses import FileResponse, StreamingResponse
from pydantic import BaseModel, Field

from ..database import db_session

_PROJECT_ANALYSIS_CACHE_MAX = 32
_PROJECT_ANALYSIS_CACHE: "OrderedDict[tuple[Any, ...], dict[str, Any]]" = OrderedDict()
_PROJECT_ANALYSIS_CACHE_LOCK = threading.Lock()


def _analysis_cache_get(key: tuple[Any, ...]) -> Optional[dict[str, Any]]:
    with _PROJECT_ANALYSIS_CACHE_LOCK:
        hit = _PROJECT_ANALYSIS_CACHE.get(key)
        if hit is None:
            return None
        _PROJECT_ANALYSIS_CACHE.move_to_end(key)
        return copy.deepcopy(hit)


def _analysis_cache_set(key: tuple[Any, ...], value: dict[str, Any]) -> None:
    with _PROJECT_ANALYSIS_CACHE_LOCK:
        _PROJECT_ANALYSIS_CACHE[key] = copy.deepcopy(value)
        _PROJECT_ANALYSIS_CACHE.move_to_end(key)
        while len(_PROJECT_ANALYSIS_CACHE) > _PROJECT_ANALYSIS_CACHE_MAX:
            _PROJECT_ANALYSIS_CACHE.popitem(last=False)


def _clear_project_analysis_cache(project_id: Optional[int] = None) -> None:
    with _PROJECT_ANALYSIS_CACHE_LOCK:
        if project_id is None:
            _PROJECT_ANALYSIS_CACHE.clear()
            return
        stale = [k for k in _PROJECT_ANALYSIS_CACHE.keys() if len(k) > 1 and k[1] == project_id]
        for k in stale:
            _PROJECT_ANALYSIS_CACHE.pop(k, None)
from ..services.rag_service import decode_text_bytes, split_into_chapters
from ..models import (
    AssetGenerateRequest,
    AuthorExemplarCreate,
    BatchChapterOutlineRequest,
    ChapterCreate,
    ChapterOutlineGenerateRequest,
    ChapterUpdate,
    CharacterVoiceUpsert,
    EntityCreate,
    EntityUpdate,
    LedgerItemCreate,
    LedgerItemUpdate,
    LedgerTransactionCreate,
    ProjectCreate,
    ProjectFindReplaceRequest,
    ProjectUpdate,
    RelationCreate,
    SceneCreate,
    SceneUpdate,
    StyleExtractRequest,
    WorldAuditRequest,
    GuardBatchSnapshotRequest,
    GuardDirtyClearRequest,
    GuardImpactPreviewRequest,
    GuardLockRequest,
    GuardPostCheckRequest,
    ClearUnlockedOutlinesRequest,
)
from ..services.export_service import export_project_epub, sync_project_markdown
from ..services.moshu_service import (
    STYLE_SCENE_KEYS,
    build_asset_messages,
    build_chapter_outline_messages,
    parse_multi_scene_extraction,
    parse_style_fingerprint,
    serialize_style_fingerprint,
    build_chapter_summary_messages,
    build_style_extract_messages,
    build_world_audit_messages,
)
from ..services.json_utils import parse_json_robust
from ..services.llm_service import chat_completion, stream_chat_completion
from ..services.self_rag_service import (
    apply_ledger_transaction,
    compute_content_hash,
    find_and_replace_across_project,
    reindex_chapter_chunks,
    search_self_book,
)

router = APIRouter(prefix="/api/projects", tags=["projects"])


@router.get("")
def list_projects():
    with db_session() as conn:
        rows = conn.execute(
            "SELECT id, title, genre, logline, outline_style, created_at, updated_at "
            "FROM projects ORDER BY updated_at DESC"
        ).fetchall()
    return [dict(r) for r in rows]


@router.post("")
def create_project(payload: ProjectCreate):
    from ..services.cloud_sync_service import clear_sync_tombstone

    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO projects (title, genre, logline, outline_style, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            (payload.title, payload.genre, payload.logline, payload.outline_style, now, now),
        )
        clear_sync_tombstone(conn, "project", payload.title)
        project_id = cur.lastrowid
        row = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
    sync_project_markdown(project_id)
    return dict(row)


@router.get("/gacha-history")
def list_gacha_history(limit: int = 20, offset: int = 0):
    safe_limit = max(1, min(100, int(limit)))
    safe_offset = max(0, int(offset))
    with db_session() as conn:
        rows = conn.execute(
            "SELECT * FROM gacha_history ORDER BY id DESC LIMIT ? OFFSET ?",
            (safe_limit, safe_offset),
        ).fetchall()
    out = []
    for r in rows:
        d = dict(r)
        raw_tags = d.pop("tags_json", None)
        raw_props = d.pop("proposals_json", None)
        try:
            d["tags"] = json.loads(raw_tags or "[]")
        except Exception:
            d["tags"] = []
        try:
            d["proposals"] = json.loads(raw_props or "[]")
        except Exception:
            d["proposals"] = []
        out.append(d)
    return out


@router.delete("/gacha-history/{history_id}")
def delete_gacha_history(history_id: int):
    with db_session() as conn:
        cur = conn.execute("DELETE FROM gacha_history WHERE id = ?", (history_id,))
    if cur.rowcount == 0:
        raise HTTPException(status_code=404, detail="抽卡记录不存在")
    return {"ok": True}


class AiHistorySaveRequest(BaseModel):
    kind: str = Field(..., min_length=1)
    content: Any
    title: str = ""
    project_id: Optional[int] = None
    chapter_id: Optional[int] = None
    meta: Optional[Dict[str, Any]] = None
    record_uid: Optional[str] = None


@router.get("/ai-history")
def get_ai_generation_history(
    kind: str = "",
    project_id: Optional[int] = None,
    chapter_id: Optional[int] = None,
    limit: int = 30,
):
    from ..services.ai_history_service import list_ai_history

    return {
        "items": list_ai_history(
            kind=kind,
            project_id=project_id,
            chapter_id=chapter_id,
            limit=limit,
        )
    }


@router.post("/ai-history")
def create_ai_generation_history(payload: AiHistorySaveRequest):
    from ..services.ai_history_service import save_ai_history

    try:
        item = save_ai_history(
            kind=payload.kind,
            content=payload.content,
            title=payload.title,
            project_id=payload.project_id,
            chapter_id=payload.chapter_id,
            meta=payload.meta,
            record_uid=payload.record_uid,
        )
        return {"ok": True, "item": item}
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.delete("/ai-history/{history_id}")
def remove_ai_generation_history(history_id: int):
    from ..services.ai_history_service import delete_ai_history

    ok = delete_ai_history(history_id)
    if not ok:
        raise HTTPException(status_code=404, detail="历史记录不存在")
    return {"ok": True}


class SnapshotCreateRequest(BaseModel):
    kind: str
    content: str
    title: str = ""
    trigger: str = "手存"
    chapter_id: Optional[int] = None
    model_name: str = ""


@router.post("/{project_id}/snapshots")
def create_manual_snapshot(project_id: int, payload: SnapshotCreateRequest):
    from ..services.ai_history_service import save_snapshot

    try:
        item = save_snapshot(
            kind=payload.kind,
            content=payload.content,
            title=payload.title,
            trigger=payload.trigger or "手存",
            project_id=project_id,
            chapter_id=payload.chapter_id,
            model_name=payload.model_name,
            skip_if_duplicate=False,
        )
        if not item:
            raise HTTPException(status_code=400, detail="快照内容为空")
        return {"ok": True, "item": item}
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.post("/ai-history/{history_id}/restore")
def restore_history_snapshot(history_id: int):
    from ..services.ai_history_service import restore_snapshot

    try:
        res = restore_snapshot(history_id)
        pid = int(res.get("project_id") or 0)
        if pid > 0:
            sync_project_markdown(pid)
        return res
    except PermissionError as exc:
        raise HTTPException(status_code=423, detail=str(exc))
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.get("/{project_id}/guard/status")
def get_project_guard_status(project_id: int):
    from ..services.safety_guard_service import get_guard_status

    try:
        return get_guard_status(project_id)
    except LookupError as exc:
        raise HTTPException(status_code=404, detail=str(exc))


@router.put("/{project_id}/guard/lock")
def toggle_project_guard_lock(project_id: int, payload: GuardLockRequest):
    from ..services.safety_guard_service import set_lock

    try:
        return set_lock(
            project_id,
            target_type=payload.target_type,
            target_id=payload.target_id,
            field=payload.field,
            locked=payload.locked,
            scope=payload.scope,
        )
    except LookupError as exc:
        raise HTTPException(status_code=404, detail=str(exc))
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.post("/{project_id}/guard/impact-preview")
def preview_project_guard_impact(project_id: int, payload: GuardImpactPreviewRequest):
    from ..services.safety_guard_service import scan_impact

    try:
        return scan_impact(
            project_id,
            target_type=payload.target_type,
            target_key=payload.target_key,
            new_text=payload.new_text,
            keywords=payload.keywords,
        )
    except LookupError as exc:
        raise HTTPException(status_code=404, detail=str(exc))


@router.post("/{project_id}/guard/post-check")
def check_project_guard_post(project_id: int, payload: GuardPostCheckRequest):
    from ..services.safety_guard_service import run_post_check

    return run_post_check(
        project_id,
        target_type=payload.target_type,
        target_key=payload.target_key,
        old_text=payload.old_text,
        new_text=payload.new_text,
    )


@router.post("/{project_id}/guard/dirty/clear")
def clear_project_guard_dirty(project_id: int, payload: GuardDirtyClearRequest):
    from ..services.safety_guard_service import clear_dirty

    try:
        return clear_dirty(
            project_id,
            target_type=payload.target_type,
            target_id=payload.target_id,
            field=payload.field,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.get("/{project_id}/guard/batch-snapshots")
def list_project_guard_batch_snapshots(project_id: int, limit: int = 20):
    from ..services.safety_guard_service import list_batch_snapshots

    return {"items": list_batch_snapshots(project_id, limit=limit)}


@router.post("/{project_id}/guard/batch-snapshots")
def create_project_guard_batch_snapshot(project_id: int, payload: GuardBatchSnapshotRequest):
    from ..services.safety_guard_service import create_batch_snapshot

    try:
        item = create_batch_snapshot(
            project_id,
            label=payload.label,
            trigger=payload.trigger,
            chapter_ids=payload.chapter_ids,
        )
        return {"ok": True, "item": item}
    except LookupError as exc:
        raise HTTPException(status_code=404, detail=str(exc))


@router.post("/guard/batch-snapshots/{history_id}/restore")
def restore_project_guard_batch_snapshot(history_id: int):
    from ..services.safety_guard_service import restore_batch_snapshot

    try:
        res = restore_batch_snapshot(history_id)
        if res.get("project_id"):
            sync_project_markdown(int(res["project_id"]))
        return res
    except LookupError as exc:
        raise HTTPException(status_code=404, detail=str(exc))
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.get("/{project_id}/search")
def search_project_keyword(project_id: int, q: str = "", limit: int = 40):
    """Zero-token SQLite keyword search across chapters, project assets, and snapshots."""
    from ..services.chapter_tools_service import search_project_all

    try:
        return search_project_all(project_id, q, limit=limit)
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc))


@router.get("/{project_id}/chapters/{chapter_id}/elements")
def get_chapter_elements(project_id: int, chapter_id: int):
    """Zero-token chapter element analyzer (characters/locations/items/events, candidates, conflicts, continuity)."""
    from ..services.chapter_tools_service import analyze_chapter_elements

    try:
        return analyze_chapter_elements(project_id, chapter_id)
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc))



@router.get("/{project_id}/chapters/meta")
def get_project_chapters_meta(project_id: int, limit: int = 0, offset: int = 0):
    """Lightweight chapter metadata list without full content/outline/summary bodies."""
    with db_session() as conn:
        exists = conn.execute("SELECT 1 FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not exists:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        rows = conn.execute(
            """
            SELECT
                id,
                project_id,
                chapter_num,
                title,
                word_count,
                'draft' AS status,
                COALESCE(is_locked, 0) AS is_locked,
                COALESCE(outline_locked, 0) AS outline_locked,
                NULL AS de_ai_score,
                updated_at,
                CASE WHEN content IS NOT NULL AND LENGTH(TRIM(content)) > 0 THEN 1 ELSE 0 END AS has_content,
                CASE WHEN outline IS NOT NULL AND LENGTH(TRIM(outline)) > 0 THEN 1 ELSE 0 END AS has_outline,
                CASE WHEN summary IS NOT NULL AND LENGTH(TRIM(summary)) > 0 THEN 1 ELSE 0 END AS has_summary,
                COALESCE(LENGTH(content), 0) AS content_len,
                COALESCE(LENGTH(outline), 0) AS outline_len,
                COALESCE(LENGTH(summary), 0) AS summary_len
            FROM chapters
            WHERE project_id = ?
            ORDER BY chapter_num ASC, id ASC
            """ + (" LIMIT ? OFFSET ?" if limit and limit > 0 else ""),
            (project_id, max(1, min(500, int(limit))), max(0, int(offset))) if limit and limit > 0 else (project_id,),
        ).fetchall()
    result = []
    for r in rows:
        d = dict(r)
        d["has_content"] = bool(d["has_content"])
        d["has_outline"] = bool(d["has_outline"])
        d["has_summary"] = bool(d["has_summary"])
        d["is_locked"] = bool(d["is_locked"])
        d["outline_locked"] = bool(d["outline_locked"])
        result.append(d)
    return result


@router.get("/{project_id}/chapters/{chapter_id}")
def get_chapter_detail(project_id: int, chapter_id: int):
    """Fetch a single chapter's full text/outline/summary on demand."""
    with db_session() as conn:
        row = conn.execute(
            "SELECT * FROM chapters WHERE project_id = ? AND id = ?",
            (project_id, chapter_id),
        ).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="章节不存在")
    return dict(row)


@router.get("/{project_id}")
def get_project(project_id: int, include_chapters: bool = True):
    with db_session() as conn:
        row = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        chapters = (
            conn.execute(
                "SELECT * FROM chapters WHERE project_id = ? ORDER BY chapter_num ASC",
                (project_id,),
            ).fetchall()
            if include_chapters
            else []
        )
        bench_title = ""
        bench_id = int(row["benchmark_report_id"] or 0) if "benchmark_report_id" in row.keys() else 0
        if bench_id > 0:
            br = conn.execute(
                "SELECT title FROM book_deconstruct_reports WHERE id = ?",
                (bench_id,),
            ).fetchone()
            if br:
                bench_title = str(br["title"] or "")
    result = dict(row)
    result["benchmark_report_title"] = bench_title
    result["chapters"] = [dict(c) for c in chapters]
    return result


@router.put("/{project_id}")
def update_project(project_id: int, payload: ProjectUpdate):
    from ..services.cloud_sync_service import clear_sync_tombstone, record_sync_tombstone
    from ..services.safety_guard_service import (
        ASSET_LABELS,
        mark_downstream_dirty,
        parse_locked_fields,
        run_post_check,
    )

    raw_updates = payload.model_dump()
    skip_post_check = bool(raw_updates.pop("skip_post_check", False))
    updates = {k: v for k, v in raw_updates.items() if v is not None}
    if not updates:
        return get_project(project_id)

    changed_asset_fields = [k for k in updates.keys() if k in ASSET_LABELS]
    updates["updated_at"] = datetime.now().isoformat(timespec="seconds")
    set_clause = ", ".join(f"{k} = ?" for k in updates.keys())
    values = list(updates.values()) + [project_id]

    with db_session() as conn:
        old_row = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not old_row:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        locked_fields = set(parse_locked_fields(old_row["locked_fields_json"] if "locked_fields_json" in old_row.keys() else "[]"))
        blocked_fields = [f for f in changed_asset_fields if f in locked_fields and str(updates[f]) != str(old_row[f] or "")]
        if blocked_fields:
            names = "、".join(ASSET_LABELS.get(f, f) for f in blocked_fields)
            raise HTTPException(status_code=423, detail=f"以下资产已定稿锁定，禁止覆盖或修改：{names}（请先解锁）")
        if not skip_post_check:
            for f in changed_asset_fields:
                old_val = str(old_row[f] or "")
                new_val = str(updates[f] or "")
                if old_val == new_val:
                    continue
                chk = run_post_check(project_id, target_type="asset", target_key=f, old_text=old_val, new_text=new_val, conn=conn)
                if not chk["ok"]:
                    raise HTTPException(status_code=409, detail={"message": f"「{ASSET_LABELS.get(f, f)}」落盘前 POST 自检未通过", "issues": chk["issues"]})
        old_title = str(old_row["title"] or "").strip()
        new_title = str(updates.get("title") or "").strip() if "title" in updates else old_title
        ch_nums = (
            [
                int(r["chapter_num"])
                for r in conn.execute("SELECT chapter_num FROM chapters WHERE project_id = ?", (project_id,)).fetchall()
            ]
            if (new_title and old_title and new_title != old_title)
            else []
        )
        cur = conn.execute(f"UPDATE projects SET {set_clause} WHERE id = ?", values)
        if cur.rowcount == 0:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        if new_title and old_title and new_title != old_title:
            record_sync_tombstone(conn, "project", old_title)
            clear_sync_tombstone(conn, "project", new_title)
            for c_num in ch_nums:
                record_sync_tombstone(conn, "chapter", f"{old_title}::{c_num}")
                clear_sync_tombstone(conn, "chapter", f"{new_title}::{c_num}")
    if changed_asset_fields:
        with db_session() as conn:
            for f in changed_asset_fields:
                old_val = str(old_row[f] or "")
                new_val = str(updates[f] or "")
                if old_val != new_val and (old_val.strip() or new_val.strip()):
                    mark_downstream_dirty(project_id, source_type="asset", source_key=f, source_label=ASSET_LABELS.get(f, f), new_text=new_val, conn=conn)
    sync_project_markdown(project_id)
    return get_project(project_id)


@router.delete("/{project_id}")
def delete_project(project_id: int):
    from ..services.cloud_sync_service import record_sync_tombstone

    with db_session() as conn:
        prow = conn.execute("SELECT title FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not prow:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        p_title = str(prow["title"] or "").strip()
        ch_rows = conn.execute("SELECT chapter_num FROM chapters WHERE project_id = ?", (project_id,)).fetchall()
        conn.execute("DELETE FROM projects WHERE id = ?", (project_id,))
        if p_title:
            record_sync_tombstone(conn, "project", p_title)
            for cr in ch_rows:
                record_sync_tombstone(conn, "chapter", f"{p_title}::{int(cr['chapter_num'])}")
    return {"ok": True}


@router.post("/{project_id}/export")
def export_project(project_id: int):
    try:
        path = sync_project_markdown(project_id)
        return {"ok": True, "path": str(path)}
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc))


@router.post("/{project_id}/generate-asset")
async def generate_asset(project_id: int, payload: AssetGenerateRequest):
    with db_session() as conn:
        row = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        project = dict(row)
    from ..services.safety_guard_service import ASSET_LABELS, parse_locked_fields
    if payload.asset_type in set(parse_locked_fields(project.get("locked_fields_json"))):
        raise HTTPException(
            status_code=423,
            detail=f"「{ASSET_LABELS.get(payload.asset_type, payload.asset_type)}」已定稿锁定，禁止 AI 覆盖重写（请先解锁）",
        )

    effective_char_mode = (payload.char_mode or "full_replace").strip() if payload.asset_type == "character_matrix" else None
    effective_append = bool(payload.append_mode) and payload.asset_type in ("world_bible", "total_outline", "volume_outlines")
    chapters_summary = ""
    if (payload.asset_type == "character_matrix" and effective_char_mode == "expand_new") or effective_append:
        with db_session() as conn:
            ch_rows = conn.execute(
                "SELECT chapter_num, title, outline, content FROM chapters WHERE project_id = ? ORDER BY chapter_num ASC",
                (project_id,),
            ).fetchall()
        sum_lines = []
        for cr in ch_rows[-12:]:
            ch_num = int(cr["chapter_num"])
            ch_title = str(cr["title"] or "").strip()
            ch_outline = str(cr["outline"] or "").strip().replace("\n", " ")[:180]
            ch_content = str(cr["content"] or "").strip()
            tail = ch_content[-120:].replace("\n", " ") if ch_content else ""
            parts = [f"第{ch_num}章《{ch_title or f'第{ch_num}章'}》"]
            if ch_outline:
                parts.append(f"细纲：{ch_outline}")
            if tail:
                parts.append(f"正文尾段：{tail}")
            sum_lines.append("｜".join(parts))
        chapters_summary = "\n".join(sum_lines)

    messages = build_asset_messages(
        project,
        payload.asset_type,
        payload.extra_instruction,
        char_mode=effective_char_mode,
        chapters_summary=chapters_summary,
        append_mode=effective_append,
    )

    asset_scene_map = {
        "world_bible": "project.generate_world_bible",
        "character_matrix": "project.generate_characters",
        "total_outline": "project.generate_total_outline",
        "volume_outlines": "project.generate_volume_outlines",
    }
    asset_label_map = {
        "world_bible": "世界观设定集",
        "character_matrix": "人物卡矩阵",
        "total_outline": "全书总纲",
        "volume_outlines": "分卷大纲",
    }
    asset_scene = asset_scene_map.get(payload.asset_type, "project.generate_asset")
    asset_label = asset_label_map.get(payload.asset_type, payload.asset_type)
    prev_asset_text = str(project.get(payload.asset_type) or "").strip()
    use_web_search = payload.enable_web_search is True

    async def event_stream():
        from ..services.ai_history_service import save_snapshot
        from ..services.task_manager import tracked_task_context

        full_text = []
        try:
            _asset_task_title = (
                f"扩展新人物：《{project['title']}》"
                if payload.asset_type == "character_matrix" and effective_char_mode == "expand_new"
                else f"续写后续卷：《{project['title']}》"
                if payload.asset_type == "total_outline" and effective_append
                else f"续写下一卷故事卡：《{project['title']}》"
                if payload.asset_type == "volume_outlines" and effective_append
                else f"补充新设定：《{project['title']}》"
                if payload.asset_type == "world_bible" and effective_append
                else f"生成{asset_label}：《{project['title']}》"
            )
            _task_verb = _asset_task_title.split("：")[0]
            async with tracked_task_context(
                task_type="project_asset",
                title=_asset_task_title,
                detail=f"正在流式{_task_verb}...",
                done_detail=f"{_task_verb}已完成并落盘",
            ):
                async for token in stream_chat_completion(
                    messages,
                    temperature=0.75,
                    tier="architect",
                    scene=asset_scene,
                    scene_detail=f"《{project['title']}》{payload.asset_type}"[:80],
                    enable_web_search=use_web_search,
                ):
                    full_text.append(token)
                    yield f"data: {json.dumps({'type': 'token', 'content': token}, ensure_ascii=False)}\n\n"

                generated_text = "".join(full_text).strip()
                if (
                    payload.asset_type == "character_matrix"
                    and effective_char_mode == "expand_new"
                    and prev_asset_text
                    and generated_text
                ):
                    stamp = datetime.now().strftime("%Y-%m-%d %H:%M")
                    final_content = f"{prev_asset_text}\n\n## 增量扩展新人物（{stamp}）\n\n{generated_text}"
                elif effective_append and prev_asset_text and generated_text:
                    stamp = datetime.now().strftime("%Y-%m-%d %H:%M")
                    heading_map = {
                        "world_bible": "增量补充新设定",
                        "total_outline": "续写后续卷",
                        "volume_outlines": "续写下一卷故事卡",
                    }
                    sec_heading = heading_map.get(payload.asset_type, "增量续写")
                    final_content = f"{prev_asset_text}\n\n## {sec_heading}（{stamp}）\n\n{generated_text}"
                else:
                    final_content = "".join(full_text)
                if prev_asset_text and prev_asset_text != final_content.strip():
                    save_snapshot(
                        kind=f"asset_snapshot:{payload.asset_type}",
                        content=prev_asset_text,
                        title=f"覆盖前备份 · {asset_label}",
                        trigger="重生成",
                        project_id=project_id,
                        new_content=final_content,
                    )
                now = datetime.now().isoformat(timespec="seconds")
                from ..services.safety_guard_service import mark_downstream_dirty, parse_dirty_fields
                with db_session() as conn:
                    conn.execute(
                        f"UPDATE projects SET {payload.asset_type} = ?, updated_at = ? WHERE id = ?",
                        (final_content, now, project_id),
                    )
                    if prev_asset_text != final_content.strip():
                        mark_downstream_dirty(project_id, source_type="asset", source_key=payload.asset_type, source_label=asset_label, new_text=final_content, conn=conn)
                    prow = conn.execute("SELECT dirty_fields_json FROM projects WHERE id = ?", (project_id,)).fetchone()
                    if prow:
                        dirty_map = parse_dirty_fields(prow["dirty_fields_json"])
                        if payload.asset_type in dirty_map:
                            dirty_map.pop(payload.asset_type, None)
                            conn.execute(
                                "UPDATE projects SET dirty_fields_json = ? WHERE id = ?",
                                (json.dumps(dirty_map, ensure_ascii=False), project_id),
                            )
                sync_project_markdown(project_id)
                yield f"data: {json.dumps({'type': 'done', 'content': final_content, 'web_search': use_web_search}, ensure_ascii=False)}\n\n"
        except Exception as exc:
            yield f"data: {json.dumps({'type': 'error', 'detail': str(exc)}, ensure_ascii=False)}\n\n"

    return StreamingResponse(event_stream(), media_type="text/event-stream")


@router.post("/{project_id}/audit-world")
async def audit_world(project_id: int, payload: WorldAuditRequest):
    with db_session() as conn:
        row = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        project = dict(row)

    messages = build_world_audit_messages(project, payload.extra_focus)
    use_web_search = payload.enable_web_search is True

    async def event_stream():
        from ..services.ai_history_service import save_ai_history
        from ..services.task_manager import tracked_task_context

        full_text = []
        try:
            async with tracked_task_context(
                task_type="world_audit",
                title=f"编辑排雷(10问)：《{project['title']}》",
                detail="正在执行商业世界观 10 问排雷审计...",
                done_detail="排雷 10 问已完成并存入历史",
            ):
                async for token in stream_chat_completion(
                    messages,
                    temperature=0.7,
                    tier="architect",
                    scene="project.audit_world",
                    scene_detail=f"《{project['title']}》"[:80],
                    enable_web_search=use_web_search,
                ):
                    full_text.append(token)
                    yield f"data: {json.dumps({'type': 'token', 'content': token}, ensure_ascii=False)}\n\n"
                final_audit = "".join(full_text).strip()
                saved_rec = None
                if final_audit:
                    saved_rec = save_ai_history(
                        kind="world_audit",
                        content=final_audit,
                        title=f"排雷10问 · 《{project['title']}》",
                        project_id=project_id,
                        meta={"extra_focus": (payload.extra_focus or "")[:120], "web_search": use_web_search},
                    )
                yield f"data: {json.dumps({'type': 'done', 'content': final_audit, 'history_item': saved_rec}, ensure_ascii=False)}\n\n"
        except Exception as exc:
            yield f"data: {json.dumps({'type': 'error', 'detail': str(exc)}, ensure_ascii=False)}\n\n"

    return StreamingResponse(event_stream(), media_type="text/event-stream")


@router.post("/{project_id}/extract-style")
async def extract_style(project_id: int, payload: StyleExtractRequest):
    with db_session() as conn:
        row = conn.execute("SELECT id, title, style_fingerprint, locked_fields_json FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        existing_raw = row["style_fingerprint"] or ""
        proj_title = str(row["title"] or "")
        from ..services.safety_guard_service import ASSET_LABELS, parse_locked_fields
        if "style_fingerprint" in set(parse_locked_fields(row["locked_fields_json"] if "locked_fields_json" in row.keys() else "[]")):
            raise HTTPException(status_code=423, detail="「文风指纹」已定稿锁定，禁止 AI 覆盖重写（请先解锁）")

    scene_type = (payload.scene_type or "all").strip()
    messages = build_style_extract_messages(payload.samples, scene_type=scene_type)

    async def event_stream():
        from ..services.ai_history_service import save_snapshot
        from ..services.task_manager import tracked_task_context

        full_text = []
        try:
            async with tracked_task_context(
                task_type="extract_style",
                title=f"提取文风指纹：《{proj_title}》({scene_type})",
                detail="正在从标杆样本拆解量化文风指纹...",
                done_detail="文风指纹已提取并落盘",
            ):
                async for token in stream_chat_completion(
                    messages,
                    temperature=0.5,
                    tier="architect",
                    scene="project.extract_style",
                    scene_detail=f"场景:{scene_type}",
                ):
                    full_text.append(token)
                    yield f"data: {json.dumps({'type': 'token', 'content': token}, ensure_ascii=False)}\n\n"
                final_content = "".join(full_text)
                if existing_raw.strip():
                    save_snapshot(
                        kind="asset_snapshot:style_fingerprint",
                        content=existing_raw,
                        title=f"覆盖前备份 · 文风指纹 ({scene_type})",
                        trigger="重生成",
                        project_id=project_id,
                        new_content=final_content,
                    )
                if scene_type == "all":
                    scenes = parse_multi_scene_extraction(final_content)
                elif scene_type in STYLE_SCENE_KEYS:
                    scenes = parse_style_fingerprint(existing_raw)
                    scenes[scene_type] = final_content.strip()
                else:
                    scenes = parse_style_fingerprint(existing_raw)
                    scenes["global"] = final_content.strip()
                serialized = serialize_style_fingerprint(scenes)
                now = datetime.now().isoformat(timespec="seconds")
                from ..services.safety_guard_service import mark_downstream_dirty
                with db_session() as conn:
                    conn.execute(
                        "UPDATE projects SET style_fingerprint = ?, updated_at = ? WHERE id = ?",
                        (serialized, now, project_id),
                    )
                    if existing_raw.strip() != serialized.strip():
                        mark_downstream_dirty(project_id, source_type="asset", source_key="style_fingerprint", source_label=ASSET_LABELS.get("style_fingerprint", "文风指纹"), new_text=serialized, conn=conn)
                sync_project_markdown(project_id)
                yield f"data: {json.dumps({'type': 'done', 'content': serialized, 'scenes': scenes}, ensure_ascii=False)}\n\n"
        except Exception as exc:
            yield f"data: {json.dumps({'type': 'error', 'detail': str(exc)}, ensure_ascii=False)}\n\n"

    return StreamingResponse(event_stream(), media_type="text/event-stream")


@router.post("/{project_id}/chapters")
def create_chapter(project_id: int, payload: ChapterCreate):
    from ..services.cloud_sync_service import clear_sync_tombstone

    now = datetime.now().isoformat(timespec="seconds")
    word_count = len(re.sub(r"\s+", "", payload.content))
    ch_hash = compute_content_hash(payload.content)
    with db_session() as conn:
        row = conn.execute("SELECT id, title FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        cur = conn.execute(
            """
            INSERT INTO chapters (project_id, chapter_num, title, outline, content, summary, story_day, story_location, content_hash, word_count, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                project_id,
                payload.chapter_num,
                payload.title,
                payload.outline,
                payload.content,
                payload.summary,
                payload.story_day,
                payload.story_location,
                ch_hash,
                word_count,
                now,
            ),
        )
        clear_sync_tombstone(conn, "chapter", f"{row['title']}::{payload.chapter_num}")
        ch_id = int(cur.lastrowid)
        ch = conn.execute("SELECT * FROM chapters WHERE id = ?", (ch_id,)).fetchone()
    if payload.content.strip():
        reindex_chapter_chunks(project_id, ch_id, payload.chapter_num, payload.title, payload.content)
    sync_project_markdown(project_id)
    return dict(ch)


@router.put("/{project_id}/chapters/{chapter_id}")
def update_chapter(project_id: int, chapter_id: int, payload: ChapterUpdate):
    from ..services.safety_guard_service import (
        check_chapter_lock_reason,
        mark_downstream_dirty,
        run_post_check,
    )

    raw_updates = payload.model_dump()
    skip_post_check = bool(raw_updates.pop("skip_post_check", False))
    updates = {k: v for k, v in raw_updates.items() if v is not None}
    if not updates:
        with db_session() as conn:
            ch = conn.execute("SELECT * FROM chapters WHERE id = ? AND project_id = ?", (chapter_id, project_id)).fetchone()
            if not ch:
                raise HTTPException(status_code=404, detail="章节不存在")
            return dict(ch)
    if "content" in updates:
        updates["word_count"] = len(re.sub(r"\s+", "", updates["content"]))
        updates["content_hash"] = compute_content_hash(updates["content"])
    updates["updated_at"] = datetime.now().isoformat(timespec="seconds")

    set_clause = ", ".join(f"{k} = ?" for k in updates.keys())
    values = list(updates.values()) + [chapter_id, project_id]
    outline_changed = False
    new_outline_val = ""
    ch_num_val = 0
    with db_session() as conn:
        old_ch = conn.execute("SELECT * FROM chapters WHERE id = ? AND project_id = ?", (chapter_id, project_id)).fetchone()
        if not old_ch:
            raise HTTPException(status_code=404, detail="章节不存在")
        ch_num_val = int(old_ch["chapter_num"] or 0)
        really_changed = [k for k in ("outline", "content", "title", "chapter_num") if k in updates and str(updates[k]) != str(old_ch[k] or "")]
        lock_err = check_chapter_lock_reason(old_ch, really_changed)
        if lock_err:
            raise HTTPException(status_code=423, detail=lock_err)
        if not skip_post_check:
            for field_name, target_t in (("outline", "chapter_outline"), ("content", "chapter_content")):
                if field_name in really_changed:
                    chk = run_post_check(project_id, target_type=target_t, target_key=str(chapter_id), old_text=str(old_ch[field_name] or ""), new_text=str(updates[field_name] or ""), conn=conn)
                    if not chk["ok"]:
                        raise HTTPException(status_code=409, detail={"message": f"第{ch_num_val}章落盘前 POST 自检未通过", "issues": chk["issues"]})
        if "outline" in really_changed:
            outline_changed = True
            new_outline_val = str(updates["outline"] or "")
        cur = conn.execute(
            f"UPDATE chapters SET {set_clause} WHERE id = ? AND project_id = ?",
            values,
        )
        if cur.rowcount == 0:
            raise HTTPException(status_code=404, detail="章节不存在")
        if outline_changed:
            mark_downstream_dirty(project_id, source_type="chapter_outline", source_key=str(chapter_id), source_label=f"第{ch_num_val}章细纲", new_text=new_outline_val, conn=conn)
        ch = conn.execute("SELECT * FROM chapters WHERE id = ?", (chapter_id,)).fetchone()
    if "content" in updates and ch:
        reindex_chapter_chunks(project_id, chapter_id, int(ch["chapter_num"]), str(ch["title"] or ""), str(ch["content"] or ""))
    sync_project_markdown(project_id)
    return dict(ch)


@router.post("/{project_id}/chapters/{chapter_id}/summarize")
async def summarize_chapter(project_id: int, chapter_id: int):
    with db_session() as conn:
        ch = conn.execute(
            "SELECT * FROM chapters WHERE id = ? AND project_id = ?",
            (chapter_id, project_id),
        ).fetchone()
        if not ch:
            raise HTTPException(status_code=404, detail="章节不存在")
        if not (ch["content"] or "").strip():
            raise HTTPException(status_code=400, detail="章节正文为空，无法提取剧情记忆摘要")

    messages = build_chapter_summary_messages(ch["chapter_num"], ch["title"], ch["content"])
    summary = await chat_completion(
        messages,
        temperature=0.3,
        max_tokens=400,
        tier="fast",
        scene="project.chapter_summary",
        scene_detail=f"第{ch['chapter_num']}章",
    )
    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        conn.execute(
            "UPDATE chapters SET summary = ?, updated_at = ? WHERE id = ?",
            (summary.strip(), now, chapter_id),
        )
        updated = conn.execute("SELECT * FROM chapters WHERE id = ?", (chapter_id,)).fetchone()
    sync_project_markdown(project_id)
    return dict(updated)


@router.delete("/{project_id}/chapters/{chapter_id}")
def delete_chapter(project_id: int, chapter_id: int):
    from ..services.cloud_sync_service import record_sync_tombstone

    with db_session() as conn:
        row = conn.execute(
            """
            SELECT c.chapter_num, c.is_locked, c.outline_locked, c.content_locked, p.title AS project_title
            FROM chapters c
            JOIN projects p ON p.id = c.project_id
            WHERE c.id = ? AND c.project_id = ?
            """,
            (chapter_id, project_id),
        ).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="章节不存在")
        if int(row["is_locked"] or 0) or int(row["outline_locked"] or 0) or int(row["content_locked"] or 0):
            raise HTTPException(status_code=423, detail=f"第{int(row['chapter_num'] or 0)}章存在锁定保护，禁止删除（请先解锁）")
        conn.execute(
            "DELETE FROM chapters WHERE id = ? AND project_id = ?",
            (chapter_id, project_id),
        )
        record_sync_tombstone(conn, "chapter", f"{row['project_title']}::{row['chapter_num']}")
    return {"ok": True}


def _load_outline_entity_state(conn, project_id: int, before_chapter: int) -> str:
    """Load compact entity status & relation snapshot effective before the target chapter."""
    ent_rows = conn.execute(
        """
        SELECT id, name, category, status, description, last_updated_chapter
        FROM entities
        WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 AND (last_updated_chapter IS NULL OR last_updated_chapter < ?)
        ORDER BY last_updated_chapter DESC, id DESC
        LIMIT 24
        """,
        (project_id, before_chapter),
    ).fetchall()
    name_by_id = {int(r["id"]): str(r["name"]) for r in ent_rows}
    rel_rows = conn.execute(
        """
        SELECT source_id, target_id, relation_type, description, effective_chapter
        FROM entity_relations
        WHERE project_id = ? AND (effective_chapter IS NULL OR effective_chapter < ?)
        ORDER BY effective_chapter DESC, id DESC
        LIMIT 16
        """,
        (project_id, before_chapter),
    ).fetchall()
    lines = []
    for r in ent_rows:
        desc = (r["description"] or "").strip().replace("\n", " ")[:60]
        status = (r["status"] or "").strip()
        ch = r["last_updated_chapter"]
        tag = f"·第{ch}章" if ch else ""
        lines.append(f"- [{r['category']}{tag}] {r['name']}（{status or '未标状态'}）：{desc}")
    for rel in rel_rows:
        src = name_by_id.get(int(rel["source_id"]), f"实体#{rel['source_id']}")
        tgt = name_by_id.get(int(rel["target_id"]), f"实体#{rel['target_id']}")
        rdesc = (rel["description"] or "").strip().replace("\n", " ")[:50]
        lines.append(f"- 关系：{src} →[{rel['relation_type']}]→ {tgt}：{rdesc}")
    return "\n".join(lines)


@router.post("/{project_id}/generate-chapter-outline")
async def generate_chapter_outline(project_id: int, payload: ChapterOutlineGenerateRequest):
    from ..services.memory_service import collect_permanent_foreshadows, load_benchmark_pacing_guide

    with db_session() as conn:
        row = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        project = dict(row)
        prev_rows = conn.execute(
            """
            SELECT chapter_num, title, summary FROM chapters
            WHERE project_id = ? AND chapter_num < ? AND summary != ''
            ORDER BY chapter_num DESC LIMIT 3
            """,
            (project_id, payload.chapter_num),
        ).fetchall()
        min_l1 = min((int(r["chapter_num"]) for r in prev_rows), default=payload.chapter_num)
        vol_rows = conn.execute(
            """
            SELECT volume_index, chapter_start, chapter_end, summary, open_foreshadows
            FROM volume_memories
            WHERE project_id = ? AND chapter_end < ?
            ORDER BY chapter_start ASC
            """,
            (project_id, min_l1),
        ).fetchall()
        led_rows = conn.execute(
            "SELECT item_name, category, numeric_value, unit, text_value, notes FROM ledger_items WHERE project_id = ?",
            (project_id,),
        ).fetchall()
        open_foreshadows = collect_permanent_foreshadows(
            conn, project_id, vol_rows=vol_rows, current_ch_num=payload.chapter_num
        )
        entities_state_text = _load_outline_entity_state(conn, project_id, payload.chapter_num)

    prev_summaries = "\n".join(
        f"第{r['chapter_num']}章《{r['title']}》：{r['summary']}" for r in reversed(prev_rows)
    )
    volume_memory = "\n".join(
        f"- 第{vr['chapter_start']}–{vr['chapter_end']}章卷级总记忆：{vr['summary']}"
        + (f"（未回收伏笔：{vr['open_foreshadows']}）" if (vr["open_foreshadows"] or "").strip() else "")
        for vr in vol_rows[-4:]
    )
    ledger_text = "\n".join(
        f"- [{l['category']}] {l['item_name']}: {l['text_value'] or str(l['numeric_value']) + str(l['unit'])} ({l['notes']})"
        for l in led_rows
    )
    benchmark_guide = load_benchmark_pacing_guide(int(project.get("benchmark_report_id") or 0))

    messages = build_chapter_outline_messages(
        project,
        payload.chapter_num,
        payload.title_hint,
        payload.extra_instruction,
        prev_summaries=prev_summaries,
        volume_memory=volume_memory,
        open_foreshadows=open_foreshadows,
        ledger_text=ledger_text,
        benchmark_guide=benchmark_guide,
        entities_state_text=entities_state_text,
    )

    async def event_stream():
        from ..services.task_manager import tracked_task_context

        full_text = []
        try:
            async with tracked_task_context(
                task_type="chapter_outline",
                title=f"生成第{payload.chapter_num}章细纲：《{project['title']}》",
                detail=f"正在流式生成第{payload.chapter_num}章细纲...",
                done_detail=f"第{payload.chapter_num}章细纲已生成",
            ):
              async for token in stream_chat_completion(
                messages,
                temperature=0.72,
                tier="architect",
                scene="project.generate_chapter_outline",
                  scene_detail=f"第{payload.chapter_num}章",
              ):
                  full_text.append(token)
                  yield f"data: {json.dumps({'type': 'token', 'content': token}, ensure_ascii=False)}\n\n"
              yield f"data: {json.dumps({'type': 'done', 'content': ''.join(full_text)}, ensure_ascii=False)}\n\n"
        except Exception as exc:
            yield f"data: {json.dumps({'type': 'error', 'detail': str(exc)}, ensure_ascii=False)}\n\n"

    return StreamingResponse(event_stream(), media_type="text/event-stream")


@router.post("/{project_id}/chapters/batch-outlines")
async def generate_batch_chapter_outlines(project_id: int, payload: BatchChapterOutlineRequest):
    """Continuous serialized arc planner: generate 2-10 cohesive chapter outlines with pacing wave & optionally persist them."""
    from ..services.moshu_service import build_batch_chapter_outlines_messages, build_chapter_outline_messages
    from ..services.llm_service import chat_completion, chat_completion_json
    from ..services.memory_service import collect_permanent_foreshadows, load_benchmark_pacing_guide

    with db_session() as conn:
        row = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        project = dict(row)
        prev_rows = conn.execute(
            """
            SELECT chapter_num, title, summary FROM chapters
            WHERE project_id = ? AND chapter_num < ? AND summary != ''
            ORDER BY chapter_num DESC LIMIT 3
            """,
            (project_id, payload.start_chapter),
        ).fetchall()
        min_l1 = min((int(r["chapter_num"]) for r in prev_rows), default=payload.start_chapter)
        vol_rows = conn.execute(
            """
            SELECT volume_index, chapter_start, chapter_end, summary, open_foreshadows
            FROM volume_memories
            WHERE project_id = ? AND chapter_end < ?
            ORDER BY chapter_start ASC
            """,
            (project_id, min_l1),
        ).fetchall()
        led_rows = conn.execute(
            "SELECT item_name, category, numeric_value, unit, text_value, notes FROM ledger_items WHERE project_id = ?",
            (project_id,),
        ).fetchall()
        open_foreshadows = collect_permanent_foreshadows(
            conn, project_id, vol_rows=vol_rows, current_ch_num=payload.start_chapter
        )
        entities_state_text = _load_outline_entity_state(conn, project_id, payload.start_chapter)

    prev_summaries = "\n".join(
        f"第{r['chapter_num']}章《{r['title']}》：{r['summary']}" for r in reversed(prev_rows)
    )
    volume_memory = "\n".join(
        f"- 第{vr['chapter_start']}–{vr['chapter_end']}章卷级总记忆：{vr['summary']}"
        + (f"（未回收伏笔：{vr['open_foreshadows']}）" if (vr["open_foreshadows"] or "").strip() else "")
        for vr in vol_rows[-4:]
    )
    ledger_text = "\n".join(
        f"- [{l['category']}] {l['item_name']}: {l['text_value'] or str(l['numeric_value']) + str(l['unit'])} ({l['notes']})"
        for l in led_rows
    )
    benchmark_guide = load_benchmark_pacing_guide(int(project.get("benchmark_report_id") or 0))

    msgs = build_batch_chapter_outlines_messages(
        project=project,
        start_chapter=payload.start_chapter,
        count=payload.count,
        extra_instruction=payload.extra_instruction,
        prev_summaries=prev_summaries,
        volume_memory=volume_memory,
        open_foreshadows=open_foreshadows,
        ledger_text=ledger_text,
        benchmark_guide=benchmark_guide,
        entities_state_text=entities_state_text,
    )
    from ..services.task_manager import tracked_task_context

    _end_ch = payload.start_chapter + payload.count - 1
    async with tracked_task_context(
        task_type="batch_chapter_outlines",
        title=f"批量细纲（第{payload.start_chapter}-{_end_ch}章）：《{project['title']}》",
        detail=f"正在规划第{payload.start_chapter}~{_end_ch}章连续细纲...",
        done_detail=f"已生成第{payload.start_chapter}~{_end_ch}章细纲",
    ):
        data = await chat_completion_json(
            msgs,
            temperature=0.55,
            tier="architect",
            scene="project.batch_chapter_outlines",
            scene_detail=f"第{payload.start_chapter}章起共{payload.count}章",
        )
    if not isinstance(data, dict) or not isinstance(data.get("chapters"), list):
        raise HTTPException(status_code=400, detail="未能解析出连续章纲规划，请重试")

    arc_theme = str(data.get("arc_theme") or "").strip()
    def _extract_outline_text(it: Dict[str, Any]) -> str:
        raw_out = it.get("outline") or it.get("summary") or it.get("content") or ""
        if isinstance(raw_out, list):
            return "\n".join(str(x).strip() for x in raw_out if str(x).strip())
        return str(raw_out).strip()

    raw_items = [it for it in data["chapters"] if isinstance(it, dict) and _extract_outline_text(it)][: payload.count]
    expected_nums = list(range(payload.start_chapter, payload.start_chapter + payload.count))
    if len(raw_items) == payload.count:
        normalized_items = [
            {**it, "chapter_num": expected_nums[i], "outline": _extract_outline_text(it)}
            for i, it in enumerate(raw_items)
        ]
    else:
        by_num: Dict[int, Dict[str, Any]] = {}
        leftover: List[Dict[str, Any]] = []
        for it in raw_items:
            it_norm = {**it, "outline": _extract_outline_text(it)}
            try:
                cn = int(it.get("chapter_num") or 0)
            except Exception:
                cn = 0
            if cn in expected_nums and cn not in by_num:
                by_num[cn] = it_norm
            else:
                leftover.append(it_norm)
        for miss in expected_nums:
            if miss not in by_num and leftover:
                by_num[miss] = leftover.pop(0)
        # Backfill any genuinely skipped/empty chapter via plain-Markdown single-chapter outline generator (capped at 3 calls)
        still_missing = [n for n in expected_nums if n not in by_num][:3]
        for miss_num in still_missing:
            so_far_sums = "\n".join(
                f"第{k}章《{by_num[k].get('title', '')}》：{str(by_num[k].get('outline') or '')[:180]}"
                for k in sorted(by_num)
                if k < miss_num
            )
            eff_prev = (prev_summaries + "\n" + so_far_sums).strip()
            try:
                fill_msgs = build_chapter_outline_messages(
                    project=project,
                    chapter_num=miss_num,
                    title_hint="",
                    extra_instruction=payload.extra_instruction,
                    prev_summaries=eff_prev,
                    volume_memory=volume_memory,
                    open_foreshadows=open_foreshadows,
                    ledger_text=ledger_text,
                    benchmark_guide=benchmark_guide,
                    entities_state_text=entities_state_text,
                )
                fill_raw = await chat_completion(
                    fill_msgs,
                    temperature=0.55,
                    tier="architect",
                    scene="project.batch_chapter_outlines",
                    scene_detail=f"补全第{miss_num}章",
                )
                fill_txt = re.sub(r"<think>[\s\S]*?</think>", "", str(fill_raw or ""), flags=re.IGNORECASE).strip()
                if fill_txt:
                    t_m = re.search(r"《([^》\n]{1,40})》", fill_txt)
                    parsed_title = t_m.group(1).strip() if t_m else f"第{miss_num}章"
                    by_num[miss_num] = {
                        "chapter_num": miss_num,
                        "title": parsed_title,
                        "pacing_role": "冲突推进",
                        "tension_score": 7,
                        "outline": fill_txt,
                    }
            except Exception:
                pass
        normalized_items = [{**by_num[k], "chapter_num": k} for k in sorted(by_num)]

    planned: List[Dict] = []
    created_chapters: List[int] = []
    updated_chapters: List[int] = []
    skipped_locked: List[int] = []
    skipped_existing: List[int] = []
    now = datetime.now().isoformat(timespec="seconds")

    with db_session() as conn:
        for idx, item in enumerate(normalized_items):
            if not isinstance(item, dict):
                continue
            ch_num = int(item.get("chapter_num") or (payload.start_chapter + idx))
            title = str(item.get("title") or f"第{ch_num}章").strip()[:60]
            pacing_role = str(item.get("pacing_role") or "").strip()[:30]
            try:
                tension = max(1, min(10, int(item.get("tension_score") or 6)))
            except Exception:
                tension = 6
            outline_body = str(item.get("outline") or "").strip()
            if pacing_role and pacing_role not in outline_body[:40]:
                outline_body = f"【节奏定位：{pacing_role} | 张力 {tension}/10】\n{outline_body}"

            saved_id = 0
            if payload.auto_create_chapters:
                existing = conn.execute(
                    "SELECT id, title, outline, is_locked, outline_locked FROM chapters WHERE project_id = ? AND chapter_num = ?",
                    (project_id, ch_num),
                ).fetchone()
                if existing:
                    saved_id = int(existing["id"])
                    is_ch_locked = bool(int(existing["is_locked"] or 0) or int(existing["outline_locked"] or 0))
                    has_outline = bool((existing["outline"] or "").strip())
                    if is_ch_locked:
                        skipped_locked.append(ch_num)
                    elif has_outline and not payload.overwrite_existing:
                        skipped_existing.append(ch_num)
                    else:
                        _new_t = (title if ((not (existing["title"] or "").strip() or bool(re.fullmatch(rf"第\s*{ch_num}\s*章", (existing["title"] or "").strip()))) and title and not bool(re.fullmatch(rf"第\s*{ch_num}\s*章", title.strip()))) else ((existing["title"] or "").strip() or title))
                        conn.execute(
                            "UPDATE chapters SET title = ?, outline = ?, updated_at = ? WHERE id = ?",
                            (_new_t, outline_body, now, saved_id),
                        )
                        updated_chapters.append(ch_num)
                        if has_outline:
                            from ..services.safety_guard_service import mark_downstream_dirty
                            mark_downstream_dirty(
                                project_id,
                                source_type="chapter_outline",
                                source_key=str(saved_id),
                                source_label=f"第{ch_num}章细纲",
                                new_text=outline_body,
                                conn=conn,
                            )
                else:
                    cur = conn.execute(
                        """
                        INSERT INTO chapters (project_id, chapter_num, title, outline, content, summary, word_count, updated_at)
                        VALUES (?, ?, ?, ?, '', '', 0, ?)
                        """,
                        (project_id, ch_num, title, outline_body, now),
                    )
                    saved_id = int(cur.lastrowid)
                    created_chapters.append(ch_num)

            planned.append(
                {
                    "id": saved_id,
                    "chapter_num": ch_num,
                    "title": title,
                    "pacing_role": pacing_role,
                    "tension_score": tension,
                    "outline": outline_body,
                }
            )

    if payload.auto_create_chapters and planned:
        sync_project_markdown(project_id)

    return {
        "arc_theme": arc_theme,
        "count": len(planned),
        "chapters": planned,
        "created_chapters": created_chapters,
        "updated_chapters": updated_chapters,
        "skipped_locked": skipped_locked,
        "skipped_existing": skipped_existing,
    }


@router.post("/{project_id}/chapters/clear-unlocked-outlines")
def clear_unlocked_outlines(project_id: int, payload: Optional[ClearUnlockedOutlinesRequest] = None):
    from ..services.safety_guard_service import create_batch_snapshot
    from ..services.cloud_sync_service import record_sync_tombstone

    delete_empty = bool(payload and payload.delete_empty_chapters)

    with db_session() as conn:
        prow = conn.execute("SELECT id, title FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not prow:
            raise HTTPException(status_code=404, detail="小说项目不存在")
        project_title = prow["title"] or ""

        target_ids = sorted({int(x) for x in payload.chapter_ids if int(x) > 0}) if (payload and payload.chapter_ids) else None
        target_nums = sorted({int(x) for x in payload.chapter_numbers if int(x) > 0}) if (payload and payload.chapter_numbers) else None

        if target_ids and target_nums:
            iph, nph = ",".join("?" for _ in target_ids), ",".join("?" for _ in target_nums)
            rows = conn.execute(f"SELECT id, chapter_num, title, outline, content, is_locked, outline_locked, content_locked FROM chapters WHERE project_id = ? AND (id IN ({iph}) OR chapter_num IN ({nph})) ORDER BY chapter_num ASC", (project_id, *target_ids, *target_nums)).fetchall()
        elif target_ids:
            iph = ",".join("?" for _ in target_ids)
            rows = conn.execute(f"SELECT id, chapter_num, title, outline, content, is_locked, outline_locked, content_locked FROM chapters WHERE project_id = ? AND id IN ({iph}) ORDER BY chapter_num ASC", (project_id, *target_ids)).fetchall()
        elif target_nums:
            nph = ",".join("?" for _ in target_nums)
            rows = conn.execute(f"SELECT id, chapter_num, title, outline, content, is_locked, outline_locked, content_locked FROM chapters WHERE project_id = ? AND chapter_num IN ({nph}) ORDER BY chapter_num ASC", (project_id, *target_nums)).fetchall()
        else:
            rows = conn.execute("SELECT id, chapter_num, title, outline, content, is_locked, outline_locked, content_locked FROM chapters WHERE project_id = ? ORDER BY chapter_num ASC", (project_id,)).fetchall()

        to_mutate, skipped_locked, skipped_has_content = [], [], []
        for r in rows:
            ch_num = int(r["chapter_num"])
            if bool(int(r["is_locked"] or 0) or int(r["outline_locked"] or 0) or int(r["content_locked"] or 0)):
                skipped_locked.append(ch_num)
                continue
            if (r["content"] or "").strip():
                skipped_has_content.append(ch_num)
                continue
            if delete_empty or (r["outline"] or "").strip():
                to_mutate.append((int(r["id"]), ch_num))

    cleared_chapters, deleted_chapters = [], []
    if to_mutate:
        snap_action = "批量删除空章" if delete_empty else "批量清空细纲"
        create_batch_snapshot(project_id, label=f"{snap_action}前备份（{len(to_mutate)} 章）", trigger=snap_action)
        now = datetime.now().isoformat(timespec="seconds")
        with db_session() as conn:
            for ch_id, ch_num in to_mutate:
                if delete_empty:
                    conn.execute("DELETE FROM chapters WHERE id = ? AND project_id = ?", (ch_id, project_id))
                    record_sync_tombstone(conn, "chapter", f"{project_title}::{ch_num}")
                    deleted_chapters.append(ch_num)
                else:
                    conn.execute("UPDATE chapters SET outline = '', updated_at = ? WHERE id = ? AND project_id = ?", (now, ch_id, project_id))
                    cleared_chapters.append(ch_num)
        sync_project_markdown(project_id)

    return {"ok": True, "mode": "delete_empty_chapters" if delete_empty else "clear_outlines", "cleared_count": len(cleared_chapters), "cleared_chapters": cleared_chapters, "deleted_count": len(deleted_chapters), "deleted_chapters": deleted_chapters, "skipped_locked": skipped_locked, "skipped_has_content": skipped_has_content}


# --- Dynamic Lorebook & Foreshadowing Ledger ---

@router.get("/{project_id}/entities")
def list_entities(project_id: int, category: str = "", include_archived: bool = False):
    with db_session() as conn:
        arch_clause = "" if include_archived else " AND COALESCE(is_archived, 0) = 0"
        if category:
            rows = conn.execute(
                f"SELECT * FROM entities WHERE project_id = ? AND category = ?{arch_clause} ORDER BY updated_at DESC",
                (project_id, category),
            ).fetchall()
        else:
            rows = conn.execute(
                f"SELECT * FROM entities WHERE project_id = ?{arch_clause} ORDER BY category ASC, updated_at DESC",
                (project_id,),
            ).fetchall()
    return [dict(r) for r in rows]


@router.post("/{project_id}/entities")
def create_entity(project_id: int, payload: "EntityCreate"):
    now = datetime.now().isoformat(timespec="seconds")
    eff_ch = int(payload.effective_chapter or 0)
    last_ch = max(eff_ch, int(payload.last_updated_chapter or 0))
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO entities (project_id, name, aliases, category, status, trigger_keywords, description, last_updated_chapter, effective_chapter, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                project_id,
                payload.name,
                payload.aliases,
                payload.category,
                payload.status,
                payload.trigger_keywords or payload.name,
                payload.description,
                last_ch,
                eff_ch,
                now,
            ),
        )
        eid = int(cur.lastrowid)
        conn.execute(
            """
            INSERT INTO entity_snapshots (project_id, entity_id, chapter_num, status, description, created_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(entity_id, chapter_num) DO UPDATE SET
                status = excluded.status,
                description = excluded.description,
                created_at = excluded.created_at
            """,
            (project_id, eid, last_ch, payload.status, payload.description, now),
        )
        row = conn.execute("SELECT * FROM entities WHERE id = ?", (eid,)).fetchone()
    return dict(row)


@router.put("/{project_id}/entities/{entity_id}")
def update_entity(project_id: int, entity_id: int, payload: "EntityUpdate"):
    updates = {k: v for k, v in payload.model_dump().items() if v is not None}
    if not updates:
        return {"ok": True}
    now = datetime.now().isoformat(timespec="seconds")
    updates["updated_at"] = now
    set_clause = ", ".join(f"{k} = ?" for k in updates.keys())
    values = list(updates.values()) + [entity_id, project_id]
    from ..services.safety_guard_service import check_entity_locked, mark_downstream_dirty
    with db_session() as conn:
        old_ent = conn.execute("SELECT * FROM entities WHERE id = ? AND project_id = ?", (entity_id, project_id)).fetchone()
        if not old_ent:
            raise HTTPException(status_code=404, detail="实体不存在")
        if check_entity_locked(old_ent):
            raise HTTPException(status_code=423, detail=f"实体「{old_ent['name']}」已锁定，禁止修改（请先解锁）")
        cur = conn.execute(f"UPDATE entities SET {set_clause} WHERE id = ? AND project_id = ?", values)
        if cur.rowcount == 0:
            raise HTTPException(status_code=404, detail="实体不存在")
        row = conn.execute("SELECT * FROM entities WHERE id = ?", (entity_id,)).fetchone()
        if row and any(k in updates for k in ("name", "description", "status")):
            mark_downstream_dirty(project_id, source_type="entity", source_key=str(entity_id), source_label=f"设定实体·{row['name']}", new_text=str(row["description"] or ""), conn=conn)
        if row and ("status" in updates or "description" in updates or "last_updated_chapter" in updates):
            snap_ch = int(row["last_updated_chapter"] or 0)
            conn.execute(
                """
                INSERT INTO entity_snapshots (project_id, entity_id, chapter_num, status, description, created_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(entity_id, chapter_num) DO UPDATE SET
                    status = excluded.status,
                    description = excluded.description,
                    created_at = excluded.created_at
                """,
                (project_id, entity_id, snap_ch, row["status"], row["description"], now),
            )
    return dict(row)


@router.delete("/{project_id}/entities/{entity_id}")
def delete_entity(project_id: int, entity_id: int):
    from ..services.safety_guard_service import check_entity_locked
    with db_session() as conn:
        old_ent = conn.execute("SELECT name, is_locked FROM entities WHERE id = ? AND project_id = ?", (entity_id, project_id)).fetchone()
        if not old_ent:
            raise HTTPException(status_code=404, detail="实体不存在")
        if check_entity_locked(old_ent):
            raise HTTPException(status_code=423, detail=f"实体「{old_ent['name']}」已锁定，禁止删除（请先解锁）")
        cur = conn.execute("DELETE FROM entities WHERE id = ? AND project_id = ?", (entity_id, project_id))
        if cur.rowcount == 0:
            raise HTTPException(status_code=404, detail="实体不存在")
    return {"ok": True}


class RefineEntityRequest(BaseModel):
    instruction: str
    enable_web_search: Optional[bool] = None


@router.post("/{project_id}/entities/{entity_id}/refine")
async def refine_entity(project_id: int, entity_id: int, payload: RefineEntityRequest):
    """AI-refine a single Lorebook entity (character/faction/item/foreshadow) according to user instruction."""
    from ..services.trend_deconstruct_service import _repair_and_parse_json_obj

    instruction = payload.instruction.strip()
    if not instruction:
        raise HTTPException(status_code=400, detail="请输入具体的调整要求")

    with db_session() as conn:
        proj = conn.execute("SELECT title, genre FROM projects WHERE id = ?", (project_id,)).fetchone()
        ent = conn.execute(
            "SELECT * FROM entities WHERE id = ? AND project_id = ?",
            (entity_id, project_id),
        ).fetchone()
    if not proj or not ent:
        raise HTTPException(status_code=404, detail="实体或项目不存在")

    ent_d = dict(ent)
    if int(ent_d.get("is_locked") or 0):
        raise HTTPException(status_code=423, detail=f"设定条目「{ent_d.get('name', '')}」已锁定，请先解锁后再 AI 微调")
    messages = [
        {
            "role": "system",
            "content": (
                "你是起点/番茄顶级网文设定策划，擅长微调小说设定集条目。\n"
                "请严格按作者要求更新该条目的状态、别名、触发词与核心设定描述，保留未被要求修改的原有信息。\n"
                "严格输出合法 JSON 对象：\n"
                '{"name":"名称","status":"当前状态","aliases":"别名(逗号分隔)","trigger_keywords":"触发关键词(逗号分隔)","description":"更新后的精炼设定描述"}'
            ),
        },
        {
            "role": "user",
            "content": (
                f"【当前条目】\n"
                f"- 分类：{ent_d['category']}\n"
                f"- 名称：{ent_d['name']}\n"
                f"- 状态：{ent_d['status']}\n"
                f"- 别名：{ent_d.get('aliases') or '无'}\n"
                f"- 触发关键词：{ent_d.get('trigger_keywords') or '无'}\n"
                f"- 描述：{ent_d.get('description') or '无'}\n\n"
                f"【作者调整要求】\n{instruction}"
            ),
        },
    ]

    use_web_search = payload.enable_web_search is True
    raw = await chat_completion(
        messages,
        temperature=0.45,
        tier="architect",
        scene="project.refine_entity",
        scene_detail=f"{ent_d['category']}:{ent_d['name']}"[:60],
        enable_web_search=use_web_search,
    )
    if not raw or not raw.strip():
        raw = await chat_completion(
            messages,
            temperature=0.45,
            tier="writer",
            scene="project.refine_entity",
            scene_detail=f"{ent_d['category']}:{ent_d['name']}"[:60],
            enable_web_search=use_web_search,
        )
    parsed = _repair_and_parse_json_obj(raw)
    if not isinstance(parsed, dict):
        raise HTTPException(status_code=400, detail="设定微调结果解析失败，请重试")

    now = datetime.now().isoformat(timespec="seconds")
    new_name = str(parsed.get("name") or ent_d["name"]).strip()[:80]
    new_status = str(parsed.get("status") or ent_d["status"]).strip()[:40]
    new_aliases = str(parsed.get("aliases") if parsed.get("aliases") is not None else ent_d.get("aliases", "")).strip()[:160]
    new_kw = str(parsed.get("trigger_keywords") if parsed.get("trigger_keywords") is not None else ent_d.get("trigger_keywords", "")).strip()[:200]
    new_desc = str(parsed.get("description") or ent_d.get("description", "")).strip()

    with db_session() as conn:
        conn.execute(
            """
            UPDATE entities
            SET name = ?, status = ?, aliases = ?, trigger_keywords = ?, description = ?, updated_at = ?
            WHERE id = ? AND project_id = ?
            """,
            (new_name, new_status, new_aliases, new_kw, new_desc, now, entity_id, project_id),
        )
        updated = conn.execute("SELECT * FROM entities WHERE id = ?", (entity_id,)).fetchone()
        if updated:
            snap_ch = int(updated["last_updated_chapter"] or 0)
            conn.execute(
                """
                INSERT INTO entity_snapshots (project_id, entity_id, chapter_num, status, description, created_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(entity_id, chapter_num) DO UPDATE SET
                    status = excluded.status,
                    description = excluded.description,
                    created_at = excluded.created_at
                """,
                (project_id, entity_id, snap_ch, new_status, new_desc, now),
            )
        if (new_name != str(ent_d.get("name") or "") or new_status != str(ent_d.get("status") or "") or new_desc != str(ent_d.get("description") or "")):
            from ..services.safety_guard_service import mark_downstream_dirty
            mark_downstream_dirty(
                project_id,
                source_type="entity",
                source_key=str(entity_id),
                source_label=f"实体「{new_name}」已 AI 微调",
                new_text=new_desc,
                conn=conn,
            )
    return dict(updated)


@router.post("/{project_id}/entities/extract-from-assets")
async def extract_entities_from_assets(project_id: int):
    from ..services.memory_service import select_relevant_markdown_sections

    with db_session() as conn:
        proj = conn.execute("SELECT title, genre, logline, world_bible, character_matrix FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not proj:
            raise HTTPException(status_code=404, detail="项目不存在")
    if not (proj["world_bible"] or "").strip() and not (proj["character_matrix"] or "").strip():
        raise HTTPException(status_code=400, detail="请先生成或填写世界观或人物卡")

    wb_ctx = select_relevant_markdown_sections(
        proj["world_bible"] or "",
        f"{proj['logline'] or ''} 核心梗 金手指 势力 力量体系 宝物",
        max_chars=4800,
        always_include_hints=("核心梗", "金手指", "势力", "力量体系"),
    )
    cm_ctx = select_relevant_markdown_sections(
        proj["character_matrix"] or "",
        f"{proj['logline'] or ''} 主角 核心角色 反派 关系",
        max_chars=4800,
        always_include_hints=("主角", "核心角色", "反派"),
    )
    messages = [
        {
            "role": "system",
            "content": (
                "你是小说知识图谱与硬账本初始化专家。请从世界观和人物卡中提取核心实体、人物/势力初始关系边，以及主角初始数值/资产硬账本。"
                "严格输出合法 JSON 对象，不要多余文字。"
            ),
        },
        {
            "role": "user",
            "content": f"""请提取结构化初始设定 JSON：
{{
  "entities": [
    {{"name":"实体主名","aliases":"别名1,别名2","category":"角色|势力|功法|宝物|地点|伏笔","status":"活跃|未出场|未回收","trigger_keywords":"关键词1,关键词2","description":"一句话核心设定与初始状态(45字以内)"}}
  ],
  "relations": [
    {{"source":"实体1主名","target":"实体2主名","relation_type":"死敌|师徒|上下级|同门|家族|戒备|结盟","description":"初始关系说明(30字以内)"}}
  ],
  "ledger_items": [
    {{"item_name":"初始境界或核心资产/底牌","category":"境界|货币资产|底牌次数|坐标|其他","numeric_value":0,"unit":"灵石/枚/次","text_value":"文本型如炼气三层","notes":"开局初始状态"}}
  ]
}}

世界观：
{wb_ctx or '（无）'}

人物卡：
{cm_ctx or '（无）'}""",
        },
    ]
    from ..services.task_manager import tracked_task_context

    async with tracked_task_context(
        task_type="extract_entities",
        title=f"提取世界书实体与账本：《{proj['title']}》",
        detail="正在从世界观与人物卡提取初始实体、关系边与主角硬账本...",
        done_detail="初始实体图谱与硬账本提取完成",
    ):
        raw = await chat_completion(
            messages,
            temperature=0.2,
            tier="fast",
            json_mode=True,
            scene="project.extract_from_assets",
            scene_detail=f"《{proj['title']}》"[:60],
        )
    parsed = parse_json_robust(raw, expect_array=False)
    if isinstance(parsed, list):
        parsed = {"entities": parsed, "relations": [], "ledger_items": []}
    if not isinstance(parsed, dict):
        raise HTTPException(status_code=400, detail="未能解析出结构化实体")

    items = parsed.get("entities") or []
    rels = parsed.get("relations") or []
    ledgers = parsed.get("ledger_items") or []

    now = datetime.now().isoformat(timespec="seconds")
    inserted = 0
    archived = 0
    relations_inserted = 0
    alias_split_re = re.compile(r"[,，、;；\s]+")

    with db_session() as conn:
        existing_rows = conn.execute(
            "SELECT id, name, aliases, is_locked, COALESCE(is_archived, 0) AS is_archived, category FROM entities WHERE project_id = ?", (project_id,)
        ).fetchall()
        lookup_by_key = {}
        matched_ids = set()
        extracted_valid_count = 0
        for r in existing_rows:
            nm = str(r["name"] or "").strip().lower()
            if nm:
                lookup_by_key[nm] = int(r["id"])
            for al in alias_split_re.split(r["aliases"] or ""):
                al_clean = al.strip().lower()
                if al_clean:
                    lookup_by_key[al_clean] = int(r["id"])

        for item in items:
            if not isinstance(item, dict) or not item.get("name"):
                continue
            ename = str(item["name"]).strip()[:40]
            if not ename:
                continue
            aliases_raw = str(item.get("aliases", "")).strip()[:160]
            cand_keys = [ename.lower()] + [a.strip().lower() for a in alias_split_re.split(aliases_raw) if a.strip()]
            extracted_valid_count += 1
            matched_existing_id = next((lookup_by_key[k] for k in cand_keys if k in lookup_by_key), None)
            if matched_existing_id is not None:
                matched_ids.add(int(matched_existing_id))
                continue
            ecat = item.get("category", "角色") if item.get("category") in ("角色", "势力", "功法", "宝物", "地点", "伏笔") else "角色"
            estatus = str(item.get("status", "活跃")).strip()[:40]
            edesc = str(item.get("description", "")).strip()[:140]
            cur = conn.execute(
                """
                INSERT INTO entities (project_id, name, aliases, category, status, trigger_keywords, description, last_updated_chapter, effective_chapter, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 0, 0, ?)
                """,
                (
                    project_id,
                    ename,
                    aliases_raw,
                    ecat,
                    estatus,
                    str(item.get("trigger_keywords", ename))[:200],
                    edesc,
                    now,
                ),
            )
            new_eid = int(cur.lastrowid)
            for k in cand_keys:
                lookup_by_key[k] = new_eid
            conn.execute(
                """
                INSERT INTO entity_snapshots (project_id, entity_id, chapter_num, status, description, created_at)
                VALUES (?, ?, 0, ?, ?, ?)
                ON CONFLICT(entity_id, chapter_num) DO NOTHING
                """,
                (project_id, new_eid, estatus, edesc, now),
            )
            matched_ids.add(new_eid)
            inserted += 1

        if extracted_valid_count > 0:
            for r in existing_rows:
                rid = int(r["id"])
                if rid in matched_ids:
                    if int(r["is_archived"] or 0) == 1:
                        conn.execute("UPDATE entities SET is_archived = 0, updated_at = ? WHERE id = ? AND project_id = ?", (now, rid, project_id))
                    continue
                if int(r["is_locked"] or 0) == 1 or str(r["name"] or "").strip() == "市场读者毒点避坑红线":
                    continue
                if int(r["is_archived"] or 0) == 0:
                    conn.execute("UPDATE entities SET is_archived = 1, updated_at = ? WHERE id = ? AND project_id = ?", (now, rid, project_id))
                    archived += 1

        for rel in rels:
            if not isinstance(rel, dict):
                continue
            s_name = str(rel.get("source") or "").strip().lower()
            t_name = str(rel.get("target") or "").strip().lower()
            r_type = str(rel.get("relation_type") or "").strip()[:30]
            r_desc = str(rel.get("description") or "").strip()[:120]
            sid = lookup_by_key.get(s_name)
            tid = lookup_by_key.get(t_name)
            if sid and tid and sid != tid and r_type:
                ex_r = conn.execute(
                    "SELECT id FROM entity_relations WHERE project_id = ? AND source_id = ? AND target_id = ? AND relation_type = ?",
                    (project_id, sid, tid, r_type),
                ).fetchone()
                if not ex_r:
                    conn.execute(
                        """
                        INSERT INTO entity_relations (project_id, source_id, target_id, relation_type, description, effective_chapter, created_at)
                        VALUES (?, ?, ?, ?, ?, 0, ?)
                        """,
                        (project_id, sid, tid, r_type, r_desc, now),
                    )
                    relations_inserted += 1

        for li in ledgers:
            if not isinstance(li, dict) or not str(li.get("item_name") or "").strip():
                continue
            iname = str(li["item_name"]).strip()[:60]
            ex_l = conn.execute(
                "SELECT id FROM ledger_items WHERE project_id = ? AND item_name = ?",
                (project_id, iname),
            ).fetchone()
            if ex_l:
                continue
            lcat = str(li.get("category") or "其他")
            if lcat not in ("境界", "货币资产", "底牌次数", "坐标", "其他"):
                lcat = "其他"
            try:
                nval = float(li.get("numeric_value") or 0)
            except Exception:
                nval = 0.0
            conn.execute(
                """
                INSERT INTO ledger_items (project_id, item_name, category, numeric_value, unit, text_value, notes, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    project_id,
                    iname,
                    lcat,
                    nval,
                    str(li.get("unit") or "")[:20],
                    str(li.get("text_value") or "")[:80],
                    str(li.get("notes") or "开局初始账本")[:120],
                    now,
                ),
            )

    return {"inserted": inserted, "archived": archived, "relations_inserted": relations_inserted}


@router.post("/{project_id}/chapters/{chapter_id}/close-loop")
async def close_loop_chapter(project_id: int, chapter_id: int):
    from ..services.task_manager import tracked_task_context, update_task

    with db_session() as conn:
        ch = conn.execute(
            "SELECT chapter_num, title, content FROM chapters WHERE id = ? AND project_id = ?",
            (chapter_id, project_id),
        ).fetchone()
        if not ch:
            raise HTTPException(status_code=404, detail="章节不存在")
        if not (ch["content"] or "").strip():
            raise HTTPException(status_code=400, detail="章节正文为空")
        ch_num = ch["chapter_num"]
        ch_title = ch["title"]

    async with tracked_task_context(
        task_type="close_loop",
        title=f"写后闭环审计：第{ch_num}章《{ch_title}》",
        detail="正在进行吃书审计、摘要提炼与图谱/账本同步...",
        done_detail="闭环审计已完成并存档",
    ) as tid:
        res = await _close_loop_chapter_impl(project_id, chapter_id)
        score = (res.get("de_ai_report") or {}).get("score", 100)
        issues_cnt = len(res.get("consistency_issues") or [])
        update_task(tid, progress=95, detail=f"闭环审计完成（去AI {score} 分 · 发现 {issues_cnt} 处逻辑提示）")
        return res


async def _close_loop_chapter_impl(project_id: int, chapter_id: int):
    import asyncio
    from ..services.ai_history_service import save_ai_history
    from ..services.moshu_service import build_close_loop_audit_messages, run_de_ai_check
    from ..services.llm_service import chat_completion_json
    from ..services.memory_service import maybe_rollup_volume_memory

    with db_session() as conn:
        ch = conn.execute(
            "SELECT * FROM chapters WHERE id = ? AND project_id = ?",
            (chapter_id, project_id),
        ).fetchone()
        if not ch:
            raise HTTPException(status_code=404, detail="章节不存在")
        if not (ch["content"] or "").strip():
            raise HTTPException(status_code=400, detail="章节正文为空")

        entities = conn.execute("SELECT name, category, status, description FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0", (project_id,)).fetchall()
        ledgers = conn.execute(
            "SELECT item_name, category, numeric_value, unit, text_value, notes FROM ledger_items WHERE project_id = ?",
            (project_id,),
        ).fetchall()
        prev_rows = conn.execute(
            "SELECT chapter_num, title, summary FROM chapters WHERE project_id = ? AND chapter_num < ? AND summary != '' ORDER BY chapter_num DESC LIMIT 3",
            (project_id, ch["chapter_num"]),
        ).fetchall()

    entities_text = "\n".join(f"[{e['category']}] {e['name']} ({e['status']}): {e['description']}" for e in entities)
    ledger_text = "\n".join(
        f"[{l['category']}] {l['item_name']}: {l['text_value'] or str(l['numeric_value']) + str(l['unit'])} ({l['notes']})"
        for l in ledgers
    )
    prev_memory = "\n".join(f"第{r['chapter_num']}章《{r['title']}》：{r['summary']}" for r in reversed(prev_rows))

    de_ai_report = run_de_ai_check(ch["content"])
    content_full = str(ch["content"] or "")
    # Lossless segmented close-loop audit for long chapters (>7200 chars) so mid-chapter ledger spends / exits are never dropped.
    # Use overlap_chars=0 (paragraph-aligned non-overlapping segments) to avoid double-counting delta_value ledger transactions.
    if len(content_full) > 7200:
        from ..services.agent_pipeline import split_chapter_for_lossless_audit

        segs = split_chapter_for_lossless_audit(content_full, max_seg_chars=4600, overlap_chars=0)
        seg_calls = [
            chat_completion_json(
                build_close_loop_audit_messages(
                    ch["chapter_num"],
                    f"{ch['title']}（第{idx}/{len(segs)}段）",
                    seg,
                    entities_text,
                    prev_memory,
                    ledger_text=ledger_text,
                ),
                temperature=0.25,
                tier="writer",
                scene="project.close_loop_audit",
                scene_detail=f"第{ch['chapter_num']}章 ({idx}/{len(segs)})",
            )
            for idx, seg in enumerate(segs, start=1)
        ]
        seg_results = await asyncio.gather(*seg_calls, return_exceptions=True)
        merged_summaries: List[str] = []
        merged_issues: List[Dict[str, Any]] = []
        merged_entities: Dict[str, Dict[str, Any]] = {}
        merged_relations: List[Dict[str, Any]] = []
        merged_ledgers: List[Dict[str, Any]] = []
        seen_rel = set()
        seen_iss = set()
        seen_led = set()
        for res_item in seg_results:
            if not isinstance(res_item, dict):
                continue
            s_part = str(res_item.get("summary") or "").strip()
            if s_part:
                merged_summaries.append(s_part)
            for iss in res_item.get("consistency_issues") or []:
                if isinstance(iss, dict):
                    ik = str(iss.get("issue") or "")[:36]
                    if ik and ik not in seen_iss:
                        seen_iss.add(ik)
                        merged_issues.append(iss)
            for eu in res_item.get("entity_updates") or []:
                if isinstance(eu, dict) and str(eu.get("name") or "").strip():
                    ename_key = str(eu["name"]).strip()
                    prev_eu = merged_entities.get(ename_key)
                    if prev_eu:
                        merged_entities[ename_key] = {
                            **prev_eu,
                            **{k: v for k, v in eu.items() if str(v or "").strip()},
                        }
                    else:
                        merged_entities[ename_key] = dict(eu)
            for ru in res_item.get("relation_updates") or []:
                if isinstance(ru, dict):
                    rk = (str(ru.get("source") or ""), str(ru.get("target") or ""), str(ru.get("relation_type") or ""))
                    if rk[0] and rk[1] and rk not in seen_rel:
                        seen_rel.add(rk)
                        merged_relations.append(ru)
            for lu in res_item.get("ledger_updates") or []:
                if isinstance(lu, dict) and str(lu.get("item_name") or "").strip():
                    lk = (
                        str(lu.get("item_name") or "").strip(),
                        str(lu.get("delta_value") if lu.get("delta_value") is not None else "").strip(),
                        str(lu.get("numeric_value") if lu.get("numeric_value") is not None else "").strip(),
                        str(lu.get("text_value") or "").strip(),
                    )
                    if lk not in seen_led:
                        seen_led.add(lk)
                        merged_ledgers.append(lu)
        audit_data = {
            "summary": "；".join(merged_summaries)[:260],
            "consistency_issues": merged_issues,
            "entity_updates": list(merged_entities.values()),
            "relation_updates": merged_relations,
            "ledger_updates": merged_ledgers,
        }
    else:
        messages = build_close_loop_audit_messages(
            ch["chapter_num"], ch["title"], content_full, entities_text, prev_memory, ledger_text=ledger_text
        )
        # Upgraded default tier from 'fast' to 'writer' for higher continuity & knowledge-graph extraction accuracy
        parsed = await chat_completion_json(
            messages,
            temperature=0.25,
            tier="writer",
            scene="project.close_loop_audit",
            scene_detail=f"第{ch['chapter_num']}章",
        )
        audit_data = (
            parsed
            if isinstance(parsed, dict)
            else {
                "summary": "",
                "consistency_issues": [],
                "entity_updates": [],
                "relation_updates": [],
                "ledger_updates": [],
            }
        )

    now = datetime.now().isoformat(timespec="seconds")
    summary_text = str(audit_data.get("summary", "")).strip()
    entity_updates = audit_data.get("entity_updates", []) if isinstance(audit_data.get("entity_updates"), list) else []
    relation_updates = (
        audit_data.get("relation_updates", []) if isinstance(audit_data.get("relation_updates"), list) else []
    )
    ledger_updates = audit_data.get("ledger_updates", []) if isinstance(audit_data.get("ledger_updates"), list) else []
    applied_entities_count = 0
    applied_relations_count = 0
    ch_num_int = int(ch["chapter_num"])

    with db_session() as conn:
        if summary_text:
            conn.execute(
                "UPDATE chapters SET summary = ?, updated_at = ? WHERE id = ?",
                (summary_text, now, chapter_id),
            )
            conn.execute(
                "INSERT INTO chapter_versions (chapter_id, label, content, created_at) VALUES (?, ?, ?, ?)",
                (chapter_id, f"闭环审计快照 (去AI分:{de_ai_report['score']})", ch["content"], now),
            )

        # True Closed-Loop 1: Auto-upsert entity_updates with alias-aware deduplication + temporal snapshots
        valid_cats = ("角色", "势力", "功法", "宝物", "地点", "伏笔")
        alias_split_re = re.compile(r"[,，、;；\s]+")

        def _find_entity_by_name_or_alias(target_name: str):
            exact = conn.execute(
                "SELECT id, name, aliases, description, is_locked FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 AND name = ?",
                (project_id, target_name),
            ).fetchone()
            if exact:
                return exact
            all_rows = conn.execute(
                "SELECT id, name, aliases, description, is_locked FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0",
                (project_id,),
            ).fetchall()
            t_low = target_name.lower()
            for r in all_rows:
                if (r["name"] or "").strip().lower() == t_low:
                    return r
                raw_aliases = r["aliases"] or ""
                if raw_aliases:
                    alias_tokens = [a.strip().lower() for a in alias_split_re.split(raw_aliases) if a.strip()]
                    if t_low in alias_tokens:
                        return r
            return None

        def _record_entity_snapshot(ent_id: int, status_val: str, desc_val: str) -> None:
            conn.execute(
                """
                INSERT INTO entity_snapshots (project_id, entity_id, chapter_num, status, description, created_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(entity_id, chapter_num) DO UPDATE SET
                    status = excluded.status,
                    description = COALESCE(NULLIF(excluded.description, ''), entity_snapshots.description),
                    created_at = excluded.created_at
                """,
                (project_id, ent_id, ch_num_int, status_val, desc_val, now),
            )

        for eu in entity_updates:
            if not isinstance(eu, dict):
                continue
            ename = str(eu.get("name") or "").strip()[:40]
            if not ename:
                continue
            ecat = str(eu.get("category") or "角色").strip()
            if ecat not in valid_cats:
                ecat = "角色"
            estatus = str(eu.get("status") or "活跃").strip()[:40]
            edesc = str(eu.get("description") or "").strip()[:160]
            existing_ent = _find_entity_by_name_or_alias(ename)
            if existing_ent:
                if int(existing_ent["is_locked"] or 0):
                    continue
                ent_id = int(existing_ent["id"])
                conn.execute(
                    """
                    UPDATE entities
                    SET status = CASE WHEN ? >= last_updated_chapter THEN ? ELSE status END,
                        description = CASE WHEN ? >= last_updated_chapter THEN COALESCE(NULLIF(?, ''), description) ELSE description END,
                        last_updated_chapter = MAX(last_updated_chapter, ?), updated_at = ?
                    WHERE id = ?
                    """,
                    (ch_num_int, estatus, ch_num_int, edesc, ch_num_int, now, ent_id),
                )
                _record_entity_snapshot(ent_id, estatus, edesc or str(existing_ent["description"] or ""))
            else:
                cur_ent = conn.execute(
                    """
                    INSERT INTO entities (
                        project_id, name, aliases, category, status, trigger_keywords,
                        description, last_updated_chapter, effective_chapter, updated_at
                    )
                    VALUES (?, ?, '', ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (project_id, ename, ecat, estatus, ename, edesc, ch_num_int, ch_num_int, now),
                )
                _record_entity_snapshot(int(cur_ent.lastrowid), estatus, edesc)
            applied_entities_count += 1

        # True Closed-Loop 2: Auto-upsert relation_updates into `entity_relations` with timeline `effective_chapter`
        for ru in relation_updates:
            if not isinstance(ru, dict):
                continue
            src_name = str(ru.get("source") or "").strip()[:40]
            tgt_name = str(ru.get("target") or "").strip()[:40]
            rel_type = str(ru.get("relation_type") or "").strip()[:30]
            rel_desc = str(ru.get("description") or "").strip()[:140]
            if not src_name or not tgt_name or not rel_type or src_name == tgt_name:
                continue

            def _ensure_node_id(node_name: str) -> int:
                row_n = _find_entity_by_name_or_alias(node_name)
                if row_n:
                    return int(row_n["id"])
                cur_n = conn.execute(
                    """
                    INSERT INTO entities (
                        project_id, name, aliases, category, status, trigger_keywords,
                        description, last_updated_chapter, effective_chapter, updated_at
                    )
                    VALUES (?, ?, '', '角色', '活跃', ?, ?, ?, ?, ?)
                    """,
                    (project_id, node_name, node_name, f"第{ch_num_int}章新登场", ch_num_int, ch_num_int, now),
                )
                nid = int(cur_n.lastrowid)
                _record_entity_snapshot(nid, "活跃", f"第{ch_num_int}章新登场")
                return nid

            src_id = _ensure_node_id(src_name)
            tgt_id = _ensure_node_id(tgt_name)
            existing_rel = conn.execute(
                """
                SELECT id FROM entity_relations
                WHERE project_id = ? AND source_id = ? AND target_id = ? AND relation_type = ?
                """,
                (project_id, src_id, tgt_id, rel_type),
            ).fetchone()
            if existing_rel:
                conn.execute(
                    "UPDATE entity_relations SET description = COALESCE(NULLIF(?, ''), description) WHERE id = ?",
                    (rel_desc, existing_rel["id"]),
                )
            else:
                conn.execute(
                    """
                    INSERT INTO entity_relations (project_id, source_id, target_id, relation_type, description, effective_chapter, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    (project_id, src_id, tgt_id, rel_type, rel_desc, ch_num_int, now),
                )
            applied_relations_count += 1

        # True Closed-Loop 3 (V4.0): Deterministic Ledger Transactions + Overdraft Guard
        consistency_issues = list(audit_data.get("consistency_issues", []) or [])
        for lu in ledger_updates:
            if not isinstance(lu, dict) or not str(lu.get("item_name", "")).strip():
                continue
            item_name = str(lu["item_name"]).strip()[:60]
            cat = str(lu.get("category") or "其他")
            delta_raw = lu.get("delta_value")
            abs_raw = lu.get("numeric_value")
            delta_val: float | None = None
            abs_val: float | None = None
            if delta_raw is not None and str(delta_raw).strip() != "":
                try:
                    d_f = float(delta_raw)
                    if d_f != 0.0:
                        delta_val = d_f
                except Exception:
                    pass
            if delta_val is None and abs_raw is not None and str(abs_raw).strip() != "":
                try:
                    abs_val = float(abs_raw)
                except Exception:
                    pass
            tx_res = apply_ledger_transaction(
                conn,
                project_id,
                chapter_num=ch_num_int,
                item_name=item_name,
                category=cat,
                delta_value=delta_val,
                absolute_value=abs_val,
                unit=str(lu.get("unit") or "")[:20],
                text_value=str(lu.get("text_value") or "")[:80],
                reason=str(lu.get("notes") or f"第{ch['chapter_num']}章自动核算")[:140],
            )
            if tx_res.get("overdraft_warning"):
                consistency_issues.append(
                    {
                        "severity": "high",
                        "issue": tx_res["overdraft_warning"],
                        "suggestion": "请核对本章消费/消耗数量或前文库存，避免数值透支吃书。",
                    }
                )

    reindex_chapter_chunks(project_id, chapter_id, ch_num_int, str(ch["title"] or ""), str(ch["content"] or ""))
    if summary_text:
        sync_project_markdown(project_id)
        # Fire-and-forget L2 volume memory rollup if enough summarized chapters accumulated
        from ..services.task_manager import track_background_task

        track_background_task(maybe_rollup_volume_memory(project_id), name=f"volume_rollup:{project_id}")

    result_payload = {
        "de_ai_report": de_ai_report,
        "summary": summary_text,
        "consistency_issues": consistency_issues,
        "entity_updates": entity_updates,
        "relation_updates": relation_updates,
        "ledger_updates": ledger_updates,
        "applied_entities_count": applied_entities_count,
        "applied_relations_count": applied_relations_count,
    }
    try:
        save_ai_history(
            kind="close_loop",
            content=result_payload,
            title=f"闭环审计 · 第{ch['chapter_num']}章 (去AI {de_ai_report.get('score', 100)}分)",
            project_id=project_id,
            chapter_id=chapter_id,
            meta={"de_ai_score": de_ai_report.get("score", 100), "issues_count": len(consistency_issues)},
        )
    except Exception:
        pass
    return result_payload



class AuditRepairRequest(BaseModel):
    consistency_issues: Optional[list] = None
    apply: bool = False
    max_patches: int = Field(default=6, ge=1, le=12)


@router.post("/{project_id}/chapters/{chapter_id}/repair-audit")
async def repair_chapter_audit(project_id: int, chapter_id: int, payload: Optional[AuditRepairRequest] = None):
    import difflib
    from ..services.agent_pipeline import apply_non_overlapping_surgical_patches
    from ..services.ai_history_service import save_ai_history
    from ..services.llm_service import chat_completion_json
    from ..services.moshu_service import build_audit_repair_messages, filter_audit_repair_issues

    req = payload or AuditRepairRequest()
    with db_session() as conn:
        ch = conn.execute("SELECT id, chapter_num, title, content, is_locked, outline_locked, content_locked FROM chapters WHERE id = ? AND project_id = ?", (chapter_id, project_id)).fetchone()
        if not ch:
            raise HTTPException(status_code=404, detail="章节不存在")
        if req.apply:
            from ..services.safety_guard_service import check_chapter_lock_reason
            _lk = check_chapter_lock_reason(ch, ["content"])
            if _lk:
                raise HTTPException(status_code=423, detail=_lk)
        content = str(ch["content"] or "")
        if not content.strip():
            raise HTTPException(status_code=400, detail="章节正文为空")
        proj = conn.execute("SELECT genre FROM projects WHERE id = ?", (project_id,)).fetchone()
        genre = str((proj["genre"] if proj else "") or "")
        ent_rows = conn.execute("SELECT name FROM entities WHERE project_id = ?", (project_id,)).fetchall()
        ignore_terms = [str(r["name"] or "").strip() for r in ent_rows if str(r["name"] or "").strip()]
        issues = req.consistency_issues
        if issues is None:
            row = conn.execute("SELECT content_json FROM ai_history WHERE kind = ? AND project_id = ? AND chapter_id = ? ORDER BY id DESC LIMIT 1", ("close_loop", project_id, chapter_id)).fetchone()
            if row and row["content_json"]:
                try:
                    hist = json.loads(row["content_json"])
                    issues = hist.get("consistency_issues") or []
                except Exception:
                    issues = []
            else:
                issues = []
        clean_issues = filter_audit_repair_issues(issues or [], max_items=req.max_patches)

    if not clean_issues:
        return {
            "patched_content": content,
            "applied_patches": [],
            "patches_proposed": 0,
            "patches_applied": 0,
            "skipped_count": 0,
            "preservation_ratio": 1.0,
            "applied_to_chapter": False,
            "source_issues_count": 0,
        }

    msgs = build_audit_repair_messages(content, clean_issues[: req.max_patches], genre=genre)
    raw = await chat_completion_json(msgs, temperature=0.2, tier="writer", scene="project.audit_repair", scene_detail=f"第{ch['chapter_num']}章")
    proposed = raw.get("patches") if isinstance(raw, dict) else []
    if not isinstance(proposed, list):
        proposed = []
    proposed = proposed[: req.max_patches]
    patched_content, patch_details = apply_non_overlapping_surgical_patches(content, proposed)
    applied_patches = [p for p in patch_details if p.get("applied")]
    if applied_patches and patched_content:
        from ..services.moshu_service import dedupe_beat_repetition, run_de_ai_check
        from ..services.prose_postprocess import balance_paragraphs_lossless
        from .writer import _run_beat_de_ai_gate
        patched_content = dedupe_beat_repetition(patched_content)
        patched_content = balance_paragraphs_lossless(
            patched_content,
            max_chars=96,
            target_min=36,
            target_max=56,
            merge_choppy_runs=True,
        )
        pre_deai = run_de_ai_check(content, ignore_terms=ignore_terms)
        post_deai = run_de_ai_check(patched_content, ignore_terms=ignore_terms)
        pre_score = int(pre_deai.get("score", 100))
        post_score = int(post_deai.get("score", 100))
        pre_hits = int(pre_deai.get("total_hit_count", 0))
        post_hits = int(post_deai.get("total_hit_count", 0))
        if post_hits > pre_hits or (post_score < 90 and post_score < pre_score) or post_score <= pre_score - 6:
            patched_content, _deai_score, _deai_n, _deai_rep = await _run_beat_de_ai_gate(
                patched_content,
                enabled=True,
                platform_style="fanqie_fast",
                ignore_terms=ignore_terms,
                track_label=genre,
            )
    skipped_count = len(proposed) - len(applied_patches)
    preservation_ratio = round(difflib.SequenceMatcher(None, content, patched_content).ratio(), 4) if content else 1.0
    applied_to_chapter = False
    if req.apply and applied_patches and patched_content != content:
        now = datetime.now(timezone.utc).isoformat()
        with db_session() as conn:
            conn.execute("INSERT INTO chapter_versions (chapter_id, label, content, created_at) VALUES (?, ?, ?, ?)", (chapter_id, f"闭环修补前 ({len(applied_patches)}处)", content, now))
            conn.execute("UPDATE chapters SET content = ?, word_count = ?, updated_at = ? WHERE id = ? AND project_id = ?", (patched_content, len(re.sub(r"\s+", "", patched_content)), now, chapter_id, project_id))
        applied_to_chapter = True
        try:
            save_ai_history(kind="audit_repair", content={"patches_applied": len(applied_patches), "skipped_count": skipped_count, "preservation_ratio": preservation_ratio, "applied_patches": applied_patches}, title=f"闭环外科修补 · 第{ch['chapter_num']}章 ({len(applied_patches)}/{len(proposed)})", project_id=project_id, chapter_id=chapter_id)
        except Exception:
            pass

    return {
        "patched_content": patched_content,
        "applied_patches": applied_patches,
        "patches_proposed": len(proposed),
        "patches_applied": len(applied_patches),
        "skipped_count": skipped_count,
        "preservation_ratio": preservation_ratio,
        "applied_to_chapter": applied_to_chapter,
        "source_issues_count": len(clean_issues),
    }


@router.get("/{project_id}/chapters/{chapter_id}/versions")
def list_chapter_versions(project_id: int, chapter_id: int, include_content: bool = True):
    with db_session() as conn:
        if include_content:
            rows = conn.execute(
                "SELECT * FROM chapter_versions WHERE chapter_id = ? ORDER BY id DESC LIMIT 15",
                (chapter_id,),
            ).fetchall()
        else:
            rows = conn.execute(
                """
                SELECT id, chapter_id, label, created_at, COALESCE(LENGTH(content), 0) AS content_len
                FROM chapter_versions
                WHERE chapter_id = ?
                ORDER BY id DESC LIMIT 15
                """,
                (chapter_id,),
            ).fetchall()
    return [dict(r) for r in rows]


@router.get("/{project_id}/pacing-radar")
def get_pacing_radar(project_id: int):
    from ..services.rag_service import detect_structural_patterns

    with db_session() as conn:
        ch_sig = conn.execute(
            "SELECT COUNT(*), COALESCE(MAX(updated_at), ''), COALESCE(SUM(LENGTH(content)), 0), COALESCE(SUM(LENGTH(outline)), 0) FROM chapters WHERE project_id = ?",
            (project_id,),
        ).fetchone()
        ent_sig = conn.execute(
            "SELECT COUNT(*), COALESCE(MAX(updated_at), '') FROM entities WHERE project_id = ?",
            (project_id,),
        ).fetchone()
        cache_key = ("pacing_radar", project_id, tuple(ch_sig), tuple(ent_sig))
        cached = _analysis_cache_get(cache_key)
        if cached is not None:
            return cached
        chapters = conn.execute(
            "SELECT id, chapter_num, title, outline, content, summary, word_count FROM chapters WHERE project_id = ? ORDER BY chapter_num ASC",
            (project_id,),
        ).fetchall()
        open_foreshadows = conn.execute(
            "SELECT id, name, description, last_updated_chapter FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 AND category = '伏笔' AND status != '已回收'",
            (project_id,),
        ).fetchall()

    warnings = []
    dry_streak = 0
    streak_start_ch = 0
    for ch in chapters:
        blob = (ch["outline"] or "") + (ch["content"] or "")
        has_kw = any(k in blob for k in ("打脸", "突破", "震惊", "反杀", "获得", "斩", "轰", "钩子", "危机"))
        has_struct = bool(detect_structural_patterns(blob))
        if has_kw or has_struct:
            if dry_streak >= 3:
                warnings.append(
                    f"第 {streak_start_ch}–{int(ch['chapter_num']) - 1} 章（连续 {dry_streak} 章）未检测到明显爽点或冲突结构，存在水文卡文风险"
                )
            dry_streak = 0
            streak_start_ch = 0
        else:
            if dry_streak == 0:
                streak_start_ch = int(ch["chapter_num"])
            dry_streak += 1
    if dry_streak >= 3 and chapters:
        warnings.append(
            f"第 {streak_start_ch}–{chapters[-1]['chapter_num']} 章（连续 {dry_streak} 章）未检测到明显爽点或冲突结构，存在水文卡文风险"
        )

    payload = {
        "total_chapters": len(chapters),
        "total_words": sum(c["word_count"] for c in chapters),
        "open_foreshadows": [dict(f) for f in open_foreshadows],
        "warnings": warnings,
    }
    _analysis_cache_set(cache_key, payload)
    return payload


# --- GraphRAG Relations & Visual Graph ---

@router.get("/{project_id}/graph")
def get_project_graph(project_id: int, chapter_num: int = 9999):
    from ..services.graph_service import _apply_temporal_snapshots

    with db_session() as conn:
        nodes = conn.execute(
            "SELECT id, name, aliases, category, status, description, effective_chapter FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 AND effective_chapter <= ?",
            (project_id, chapter_num),
        ).fetchall()
        node_map = {int(n["id"]): dict(n) for n in nodes}
        _apply_temporal_snapshots(conn, project_id, chapter_num, node_map)
        edges = conn.execute(
            """
            SELECT r.id, r.source_id, r.target_id, r.relation_type, r.description, r.effective_chapter,
                   s.name AS source_name, t.name AS target_name
            FROM entity_relations r
            JOIN entities s ON r.source_id = s.id
            JOIN entities t ON r.target_id = t.id
            WHERE r.project_id = ? AND r.effective_chapter <= ? AND COALESCE(s.is_archived, 0) = 0 AND COALESCE(t.is_archived, 0) = 0
            """,
            (project_id, chapter_num),
        ).fetchall()
    return {"nodes": list(node_map.values()), "edges": [dict(e) for e in edges]}


@router.post("/{project_id}/relations")
def create_relation(project_id: int, payload: RelationCreate):
    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO entity_relations (project_id, source_id, target_id, relation_type, description, effective_chapter, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (
                project_id,
                payload.source_id,
                payload.target_id,
                payload.relation_type,
                payload.description,
                payload.effective_chapter,
                now,
            ),
        )
        row = conn.execute("SELECT * FROM entity_relations WHERE id = ?", (cur.lastrowid,)).fetchone()
    return dict(row)


@router.delete("/{project_id}/relations/{relation_id}")
def delete_relation(project_id: int, relation_id: int):
    with db_session() as conn:
        conn.execute("DELETE FROM entity_relations WHERE id = ? AND project_id = ?", (relation_id, project_id))
    return {"ok": True}


class CharacterEdgeUpsertPayload(BaseModel):
    source_name: str
    target_name: str
    relation_type: str
    description: str = ""
    effective_chapter: int = 0
    relation_id: Optional[int] = None


class CharacterEdgeHidePayload(BaseModel):
    edge_key: str


@router.get("/{project_id}/character-graph")
def get_project_character_graph(project_id: int, chapter_num: int = 9999):
    from ..services.character_graph_service import build_character_graph

    return build_character_graph(project_id, chapter_num=chapter_num)


@router.post("/{project_id}/character-graph/edges")
def upsert_character_graph_edge(project_id: int, payload: CharacterEdgeUpsertPayload):
    from ..services.character_graph_service import upsert_character_edge_by_name

    try:
        return upsert_character_edge_by_name(
            project_id=project_id,
            source_name=payload.source_name,
            target_name=payload.target_name,
            relation_type=payload.relation_type,
            description=payload.description,
            effective_chapter=payload.effective_chapter,
            relation_id=payload.relation_id,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.post("/{project_id}/character-graph/edges/hide")
def hide_character_graph_edge(project_id: int, payload: CharacterEdgeHidePayload):
    from ..services.character_graph_service import hide_parsed_edge

    try:
        return hide_parsed_edge(project_id=project_id, edge_key=payload.edge_key)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.put("/{project_id}/relations/{relation_id}")
def update_relation(project_id: int, relation_id: int, payload: CharacterEdgeUpsertPayload):
    from ..services.character_graph_service import upsert_character_edge_by_name

    try:
        return upsert_character_edge_by_name(
            project_id=project_id,
            source_name=payload.source_name,
            target_name=payload.target_name,
            relation_type=payload.relation_type,
            description=payload.description,
            effective_chapter=payload.effective_chapter,
            relation_id=relation_id,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))


# --- Atomic Scenes ---

@router.get("/{project_id}/chapters/{chapter_id}/scenes")
def list_scenes(project_id: int, chapter_id: int):
    with db_session() as conn:
        rows = conn.execute(
            "SELECT * FROM chapter_scenes WHERE chapter_id = ? ORDER BY scene_order ASC",
            (chapter_id,),
        ).fetchall()
    return [dict(r) for r in rows]


@router.post("/{project_id}/chapters/{chapter_id}/scenes")
def create_scene(project_id: int, chapter_id: int, payload: SceneCreate):
    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO chapter_scenes (chapter_id, scene_order, title, pov, location, conflict, target_words, content, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                chapter_id,
                payload.scene_order,
                payload.title,
                payload.pov,
                payload.location,
                payload.conflict,
                payload.target_words,
                payload.content,
                now,
            ),
        )
        row = conn.execute("SELECT * FROM chapter_scenes WHERE id = ?", (cur.lastrowid,)).fetchone()
    return dict(row)


@router.put("/{project_id}/chapters/{chapter_id}/scenes/{scene_id}")
def update_scene(project_id: int, chapter_id: int, scene_id: int, payload: SceneUpdate):
    updates = {k: v for k, v in payload.model_dump().items() if v is not None}
    updates["updated_at"] = datetime.now().isoformat(timespec="seconds")
    set_clause = ", ".join(f"{k} = ?" for k in updates.keys())
    values = list(updates.values()) + [scene_id, chapter_id]
    with db_session() as conn:
        conn.execute(f"UPDATE chapter_scenes SET {set_clause} WHERE id = ? AND chapter_id = ?", values)
        row = conn.execute("SELECT * FROM chapter_scenes WHERE id = ?", (scene_id,)).fetchone()
    return dict(row)


@router.delete("/{project_id}/chapters/{chapter_id}/scenes/{scene_id}")
def delete_scene(project_id: int, chapter_id: int, scene_id: int):
    with db_session() as conn:
        conn.execute("DELETE FROM chapter_scenes WHERE id = ? AND chapter_id = ?", (scene_id, chapter_id))
    return {"ok": True}


@router.post("/{project_id}/chapters/{chapter_id}/scenes/split-ai")
async def split_chapter_to_scenes(project_id: int, chapter_id: int):
    with db_session() as conn:
        ch = conn.execute("SELECT * FROM chapters WHERE id = ? AND project_id = ?", (chapter_id, project_id)).fetchone()
        if not ch:
            raise HTTPException(status_code=404, detail="章节不存在")
    outline_text = (ch["outline"] or "").strip() or f"第{ch['chapter_num']}章《{ch['title']}》"
    prompt = [
        {"role": "system", "content": "你是网文原子场景拆解助手。严格返回 JSON 数组，不要多余文字。"},
        {
            "role": "user",
            "content": f"""请将以下章纲拆解为 3~4 个原子场景（Scene），严格返回 JSON 数组：
[{{"title":"场景名","pov":"主角","location":"地点","conflict":"核心冲突与情绪走势","target_words":700}}]

章纲：
{outline_text}""",
        },
    ]
    raw = await chat_completion(
        prompt,
        temperature=0.35,
        use_fast=True,
        scene="project.split_scenes",
        scene_detail=f"第{ch['chapter_num']}章",
    )
    items = parse_json_robust(raw, expect_array=True)
    if not isinstance(items, list):
        raise HTTPException(status_code=400, detail="未能拆解出原子场景")
    now = datetime.now().isoformat(timespec="seconds")
    created = []
    with db_session() as conn:
        conn.execute("DELETE FROM chapter_scenes WHERE chapter_id = ?", (chapter_id,))
        for idx, it in enumerate(items[:6], start=1):
            cur = conn.execute(
                """
                INSERT INTO chapter_scenes (chapter_id, scene_order, title, pov, location, conflict, target_words, content, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, '', ?)
                """,
                (
                    chapter_id,
                    idx,
                    str(it.get("title", f"场景{idx}")),
                    str(it.get("pov", "主角")),
                    str(it.get("location", "")),
                    str(it.get("conflict", "")),
                    int(it.get("target_words", 700)),
                    now,
                ),
            )
            created.append(dict(conn.execute("SELECT * FROM chapter_scenes WHERE id = ?", (cur.lastrowid,)).fetchone()))
    return created


# --- Golden 3 Chapters Diagnostic & EPUB Export ---

@router.post("/{project_id}/golden-3-diagnostic")
async def golden_3_diagnostic(project_id: int):
    from ..services.rag_service import analyze_chunk_local

    with db_session() as conn:
        proj = conn.execute("SELECT title, genre, logline FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not proj:
            raise HTTPException(status_code=404, detail="项目不存在")
        chs = conn.execute(
            "SELECT chapter_num, title, content FROM chapters WHERE project_id = ? AND chapter_num <= 3 ORDER BY chapter_num ASC",
            (project_id,),
        ).fetchall()
        rag_sample = conn.execute(
            "SELECT dialogue_ratio, avg_sentence_len, action_density FROM rag_chunks WHERE chunk_index <= 15 LIMIT 20"
        ).fetchall()

    combined = "\n\n".join(c["content"] or "" for c in chs if (c["content"] or "").strip())
    if len(combined) < 200:
        raise HTTPException(status_code=400, detail="前 3 章正文不足 200 字，无法执行黄金三章诊断")

    metrics = analyze_chunk_local(combined)
    rag_avg_dialogue = round(sum(r["dialogue_ratio"] for r in rag_sample) / max(1, len(rag_sample)), 3) if rag_sample else 0.32
    rag_avg_sent = round(sum(r["avg_sentence_len"] for r in rag_sample) / max(1, len(rag_sample)), 1) if rag_sample else 19.0

    prompt = [
        {"role": "system", "content": "你是起点金牌编辑星河风格的资深男频主编，专精【1.7秒定律 + 代入感四要素 + 做减法 + 黄金三章一万字决高下】商业诊断。严禁讨好夸奖！"},
        {
            "role": "user",
            "content": f"""请对《{proj['title']}》（{proj['genre']}）的前三章做手术级商业诊断：
量化指标：当前总字数 {len(combined)} 字，对话占比 {int(metrics['dialogue_ratio']*100)}%（RAG标杆均值为 {int(rag_avg_dialogue*100)}%），平均句长 {metrics['avg_sentence_len']} 字（RAG标杆均值为 {rag_avg_sent} 字）。

【前 300 字（手机第一屏 / 1.7 秒钩子检验原文）】：
{combined[:300]}

请严格按以下 5 项输出诊断手术单：
1. 【1.7秒第一屏生死线】：前 300 字是否清晰交代了主角处境、困境、前期人际关系与目标？是否犯了“先抛世界观说明书/修炼体系论文”的大忌？
2. 【代入感四要素核验】：①低身份/身边小事切入 ②低阅读障碍 ③动机共鸣（如生存焦虑/弥补遗憾） ④情绪共鸣（暖心报恩或欺压打脸）。
3. 【金手指与 S 级关系改变】：金手指是否在 3000 字内亮出？它是否改变了人与人之间的关系（利益/竞争/情绪），而不是自己埋头升级？
4. 【做减法砍废戏清单】：指出哪些“景物散文/无效对话/告别爹娘不出村”废戏必须直接删掉！
5. 【具体修改手术单】：给出 3 条可直接落刀的改法。

前三章完整正文：
{combined[:6000]}""",
        },
    ]
    from ..services.ai_history_service import save_ai_history
    from ..services.task_manager import tracked_task_context

    async with tracked_task_context(
        task_type="golden_3",
        title=f"黄金三章诊断：《{proj['title']}》",
        detail="正在对标起点/番茄留存标准诊断前 3 章...",
        done_detail="黄金三章诊断已完成并存档",
    ):
        report = await chat_completion(
            prompt,
            temperature=0.4,
            tier="architect",
            scene="project.golden_3_diagnostic",
            scene_detail=f"《{proj['title']}》"[:60],
        )
    result_obj = {
        "metrics": {
            "total_chars": len(combined),
            "dialogue_ratio": metrics["dialogue_ratio"],
            "avg_sentence_len": metrics["avg_sentence_len"],
            "action_density": metrics["action_density"],
            "rag_benchmark_dialogue": rag_avg_dialogue,
            "rag_benchmark_sentence_len": rag_avg_sent,
        },
        "report": report,
    }
    try:
        save_ai_history(
            kind="golden_3",
            content=result_obj,
            title=f"黄金三章诊断 · 《{proj['title']}》({len(combined)}字)",
            project_id=project_id,
        )
    except Exception:
        pass
    return result_obj


@router.get("/{project_id}/export-epub")
def download_epub(project_id: int):
    try:
        epub_path = export_project_epub(project_id)
        return FileResponse(
            path=str(epub_path),
            filename=epub_path.name,
            media_type="application/epub+zip",
        )
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc))


# --- Numerical & Inventory Ledger ---

@router.get("/{project_id}/ledger")
def list_ledger(project_id: int):
    with db_session() as conn:
        rows = conn.execute(
            "SELECT * FROM ledger_items WHERE project_id = ? ORDER BY category ASC, id DESC",
            (project_id,),
        ).fetchall()
    return [dict(r) for r in rows]


@router.post("/{project_id}/ledger")
def create_ledger_item(project_id: int, payload: LedgerItemCreate):
    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO ledger_items (project_id, item_name, category, numeric_value, unit, text_value, notes, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                project_id,
                payload.item_name,
                payload.category,
                payload.numeric_value,
                payload.unit,
                payload.text_value,
                payload.notes,
                now,
            ),
        )
        row = conn.execute("SELECT * FROM ledger_items WHERE id = ?", (cur.lastrowid,)).fetchone()
    return dict(row)


@router.put("/{project_id}/ledger/{item_id}")
def update_ledger_item(project_id: int, item_id: int, payload: LedgerItemUpdate):
    updates = {k: v for k, v in payload.model_dump().items() if v is not None}
    updates["updated_at"] = datetime.now().isoformat(timespec="seconds")
    set_clause = ", ".join(f"{k} = ?" for k in updates.keys())
    values = list(updates.values()) + [item_id, project_id]
    with db_session() as conn:
        conn.execute(f"UPDATE ledger_items SET {set_clause} WHERE id = ? AND project_id = ?", values)
        row = conn.execute("SELECT * FROM ledger_items WHERE id = ?", (item_id,)).fetchone()
    return dict(row)


@router.delete("/{project_id}/ledger/{item_id}")
def delete_ledger_item(project_id: int, item_id: int):
    with db_session() as conn:
        conn.execute("DELETE FROM ledger_items WHERE id = ? AND project_id = ?", (item_id, project_id))
    return {"ok": True}


# --- Scene Assembly ---

@router.post("/{project_id}/chapters/{chapter_id}/scenes/assemble")
def assemble_scenes_to_chapter(project_id: int, chapter_id: int):
    from ..services.safety_guard_service import check_chapter_lock_reason

    with db_session() as conn:
        old_ch = conn.execute(
            "SELECT id, chapter_num, is_locked, outline_locked, content_locked FROM chapters WHERE id = ? AND project_id = ?",
            (chapter_id, project_id),
        ).fetchone()
        if not old_ch:
            raise HTTPException(status_code=404, detail="章节不存在")
        lock_err = check_chapter_lock_reason(old_ch, ["content"])
        if lock_err:
            raise HTTPException(status_code=423, detail=lock_err)
        scenes = conn.execute(
            "SELECT content FROM chapter_scenes WHERE chapter_id = ? ORDER BY scene_order ASC",
            (chapter_id,),
        ).fetchall()
        merged = "\n\n".join((s["content"] or "").strip() for s in scenes if (s["content"] or "").strip())
        word_count = len(re.sub(r"\s+", "", merged))
        now = datetime.now().isoformat(timespec="seconds")
        conn.execute(
            "UPDATE chapters SET content = ?, word_count = ?, updated_at = ? WHERE id = ? AND project_id = ?",
            (merged, word_count, now, chapter_id, project_id),
        )
        ch = conn.execute("SELECT * FROM chapters WHERE id = ?", (chapter_id,)).fetchone()
    sync_project_markdown(project_id)
    return dict(ch)


# --- Story Analytics Dashboard ---

@router.get("/{project_id}/analytics")
def get_story_analytics(project_id: int):
    from ..services.moshu_service import run_de_ai_check
    from ..services.rag_service import analyze_chunk_local

    with db_session() as conn:
        ch_sig = conn.execute(
            "SELECT COUNT(*), COALESCE(MAX(updated_at), ''), COALESCE(SUM(LENGTH(CAST(COALESCE(content, '') AS BLOB))), 0), COALESCE(SUM(COALESCE(word_count, 0)), 0), COALESCE(SUM(CASE WHEN TRIM(COALESCE(summary, '')) != '' THEN 1 ELSE 0 END), 0), COALESCE(MAX(id), 0) FROM chapters WHERE project_id = ?",
            (project_id,),
        ).fetchone()
        ent_sig = conn.execute(
            "SELECT COUNT(*), COALESCE(MAX(updated_at), ''), COALESCE(SUM(CASE WHEN category = '伏笔' THEN 1 ELSE 0 END), 0), COALESCE(SUM(CASE WHEN category = '伏笔' AND status = '已回收' THEN 1 ELSE 0 END), 0) FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0",
            (project_id,),
        ).fetchone()
        led_sig = conn.execute(
            "SELECT COUNT(*), COALESCE(MAX(updated_at), '') FROM ledger_items WHERE project_id = ?",
            (project_id,),
        ).fetchone()
        cache_key = ("analytics", project_id, tuple(ch_sig), tuple(ent_sig), tuple(led_sig))
        cached = _analysis_cache_get(cache_key)
        if cached is not None:
            return cached
        chapters = conn.execute(
            "SELECT id, chapter_num, title, content, word_count, summary FROM chapters WHERE project_id = ? ORDER BY chapter_num ASC",
            (project_id,),
        ).fetchall()
        entities = conn.execute(
            "SELECT category, status FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0",
            (project_id,),
        ).fetchall()
        ledger = conn.execute(
            "SELECT item_name, category, numeric_value, unit, text_value FROM ledger_items WHERE project_id = ?",
            (project_id,),
        ).fetchall()

    chapter_stats = []
    for ch in chapters:
        txt = ch["content"] or ""
        if txt.strip():
            metrics = analyze_chunk_local(txt)
            de_ai = run_de_ai_check(txt)
            thrill_hits = len(re.findall(r"(震惊|骇然|打脸|突破|斩|轰|反杀|获得|底牌)", txt))
            chapter_stats.append(
                {
                    "id": ch["id"],
                    "chapter_num": ch["chapter_num"],
                    "title": ch["title"],
                    "word_count": ch["word_count"],
                    "dialogue_ratio": metrics["dialogue_ratio"],
                    "de_ai_score": de_ai["score"],
                    "thrill_density": round(thrill_hits / max(1, ch["word_count"] / 1000), 2),
                    "has_summary": bool((ch["summary"] or "").strip()),
                }
            )
        else:
            chapter_stats.append(
                {
                    "id": ch["id"],
                    "chapter_num": ch["chapter_num"],
                    "title": ch["title"],
                    "word_count": 0,
                    "dialogue_ratio": 0,
                    "de_ai_score": 100,
                    "thrill_density": 0,
                    "has_summary": False,
                }
            )

    open_foreshadows = sum(1 for e in entities if e["category"] == "伏笔" and e["status"] != "已回收")
    closed_foreshadows = sum(1 for e in entities if e["category"] == "伏笔" and e["status"] == "已回收")
    total_words = sum(c["word_count"] for c in chapters)

    # Xinghe 2026 pacing & stop-loss alerts
    xinghe_alerts = []
    if 28000 <= total_words < 95000:
        xinghe_alerts.append("已接近/进入【3万字试错验证期】：请核验黄金三章留存与前10章追读期待感，避免盲目闷头写。")
    elif total_words >= 95000:
        xinghe_alerts.append("已达【10万字/1个月试错止损线】：若平台数据（追读/推荐PK）未达预期，请果断复盘或止损开新。")

    no_climax_streak = 0
    streak_start = 0
    for cs in chapter_stats:
        if cs["thrill_density"] >= 1.5:
            if no_climax_streak >= 14:
                xinghe_alerts.append(
                    f"第 {streak_start}–{int(cs['chapter_num']) - 1} 章（连续 {no_climax_streak} 章）未见高密度爽点爆发，违背「三日一小爽，七日一大爽（大高潮≤14章）」铁律！"
                )
            no_climax_streak = 0
            streak_start = 0
        elif cs["word_count"] > 0:
            if no_climax_streak == 0:
                streak_start = int(cs["chapter_num"])
            no_climax_streak += 1
    if no_climax_streak >= 14 and chapter_stats:
        xinghe_alerts.append(
            f"第 {streak_start}–{chapter_stats[-1]['chapter_num']} 章（连续 {no_climax_streak} 章）未见高密度爽点爆发，违背「三日一小爽，七日一大爽（大高潮≤14章）」铁律！"
        )

    result = {
        "total_chapters": len(chapters),
        "total_words": total_words,
        "total_entities": len(entities),
        "open_foreshadows": open_foreshadows,
        "closed_foreshadows": closed_foreshadows,
        "ledger": [dict(l) for l in ledger],
        "chapter_stats": chapter_stats,
        "xinghe_alerts": xinghe_alerts,
    }
    _analysis_cache_set(cache_key, result)
    return result


def _build_relevant_market_context(genre: str, tags: list[str] | None = None, idea: str = "") -> str:
    """Tier-2 creative-generation light context injector:
    Only injects Book Drought topics & poison-avoidance rules that actually intersect with the author's
    genre/tags/idea so creative generation gains real market grounding WITHOUT homogenizing unrelated ideas.
    """
    try:
        from ..services.market_intel_service import _extract_tropes, extract_drought_poison_rules

        query_blob = f"{genre or ''} {' '.join(tags or [])} {idea or ''}".strip()
        if not query_blob:
            return ""
        seed_tokens = set(_extract_tropes(query_blob))
        for t in (tags or []):
            ts = str(t or "").strip()
            if 2 <= len(ts) <= 8:
                seed_tokens.add(ts)
        for seg in re.findall(r"[\u4e00-\u9fff]{2,4}", genre or ""):
            seed_tokens.add(seg)
        if not seed_tokens:
            return ""

        matched_drought: list[str] = []
        with db_session() as conn:
            d_rows = conn.execute(
                """
                SELECT title, saved_count, saved_count_text, post_count
                FROM fanqie_drought_topics
                ORDER BY (saved_delta + post_delta * 15) DESC, heat_score DESC
                LIMIT 120
                """
            ).fetchall()
        for r in d_rows:
            title_s = str(r["title"] or "")
            if any(tok in title_s for tok in seed_tokens):
                sv = str(r["saved_count_text"] or r["saved_count"] or "")
                matched_drought.append(f"- 「{title_s[:38]}」（拯救 {sv}）")
                if len(matched_drought) >= 3:
                    break

        poison_hints: list[str] = []
        for pr in extract_drought_poison_rules():
            if int(pr.get("matched_count") or 0) > 0:
                poison_hints.append(f"- {pr['label']}：{str(pr['rule'])[:55]}")
                if len(poison_hints) >= 2:
                    break

        blocks: list[str] = []
        if matched_drought:
            blocks.append("【同题材真实读者书荒需求参考（仅顺势借力，勿生硬套模板）】\n" + "\n".join(matched_drought))
        if poison_hints:
            blocks.append("【高频读者避坑提醒】\n" + "\n".join(poison_hints))
        return ("\n" + "\n".join(blocks)) if blocks else ""
    except Exception:
        return ""


@router.post("/{project_id}/generate-packaging")
async def generate_packaging(project_id: int):
    with db_session() as conn:
        proj = conn.execute("SELECT title, genre, logline, world_bible FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not proj:
            raise HTTPException(status_code=404, detail="项目不存在")

    rel_market_hint = _build_relevant_market_context(str(proj["genre"] or ""), idea=f"{proj['title']} {proj['logline'] or ''}")

    prompt = [
        {"role": "system", "content": "你是起点金牌编辑星河风格的商业包装顾问，奉行「新人卖的是商品，大神卖的是作品」。"},
        {
            "role": "user",
            "content": f"""请为小说《{proj['title']}》（题材：{proj['genre']}）生成【商业包装三件套】：
核心梗：{proj['logline'] or '暂无'}
世界观摘要：{(proj['world_bible'] or '')[:1200]}{rel_market_hint}

请严格输出：
## 1. 5 个直白吸睛书名（善用“重生/开局/开始/从……开始”等直白词点明卖点与金手指，严禁谜语人或文艺短名）
## 2. 3 版商业简介（公式：主角处境 + 金手指 + 核心期待感/爽点，严禁写纯世界观说明书！）
## 3. 2026 S 级题材校验（肘子标准）
- 检验当前核心设定是否“改变了人与人之间的关系（利益/竞争/情绪）”；若偏孤狼埋头升级，给出 2 条“增加人际关系冲突”的微调建议。""",
        },
    ]
    from ..services.ai_history_service import save_ai_history
    from ..services.task_manager import tracked_task_context

    async with tracked_task_context(
        task_type="packaging",
        title=f"商业书名简介包装：《{proj['title']}》",
        detail="正在生成 5 个直白吸睛书名与 3 版商业简介...",
        done_detail="商业包装方案已生成并存档",
    ):
        result = await chat_completion(
            prompt,
            temperature=0.75,
            tier="architect",
            scene="project.generate_packaging",
            scene_detail=f"《{proj['title']}》"[:60],
        )
    try:
        save_ai_history(
            kind="packaging",
            content=result,
            title=f"书名简介包装 · 《{proj['title']}》",
            project_id=project_id,
        )
    except Exception:
        pass
    return {"packaging": result}


class AssetReviseRequest(BaseModel):
    asset_type: str
    current_content: str
    instruction: str
    enable_web_search: Optional[bool] = None


@router.post("/{project_id}/revise-asset")
async def revise_asset(project_id: int, payload: AssetReviseRequest):
    with db_session() as conn:
        row = conn.execute("SELECT title, genre, locked_fields_json FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="项目不存在")
        from ..services.safety_guard_service import is_field_locked
        if is_field_locked(row["locked_fields_json"], payload.asset_type):
            raise HTTPException(status_code=423, detail=f"设定字段「{payload.asset_type}」已锁定，请先解锁后再 AI 修订")

    use_web_search = payload.enable_web_search is True
    messages = [
        {
            "role": "system",
            "content": "你是资深网文策划编辑。请严格根据作者的修改意见，对现有设定文本进行定向修改，保留未被要求改动的结构与表格，直接输出修改后的完整 Markdown。",
        },
        {
            "role": "user",
            "content": f"【作品信息】《{row['title']}》（{row['genre']}）\n\n【当前设定文本】\n{payload.current_content}\n\n【作者修改指令】\n{payload.instruction}",
        },
    ]

    async def event_stream():
        from ..services.ai_history_service import save_snapshot
        from ..services.task_manager import tracked_task_context

        full_text = []
        try:
            async with tracked_task_context(
                task_type="revise_asset",
                title=f"定向修订设定：《{row['title']}》({payload.asset_type})",
                detail="正在根据修改意见修订设定文档...",
                done_detail="设定文档修订完成并已保存旧版快照",
            ):
                async for token in stream_chat_completion(
                    messages,
                    temperature=0.65,
                    tier="architect",
                    scene="project.revise_asset",
                    scene_detail=f"《{row['title']}》{payload.asset_type}"[:80],
                    enable_web_search=use_web_search,
                ):
                    full_text.append(token)
                    yield f"data: {json.dumps({'type': 'token', 'content': token}, ensure_ascii=False)}\n\n"
                final_content = "".join(full_text)
                now = datetime.now().isoformat(timespec="seconds")
                if payload.asset_type in ("world_bible", "character_matrix", "total_outline", "volume_outlines", "style_fingerprint"):
                    if (payload.current_content or "").strip() and payload.current_content.strip() != final_content.strip():
                        save_snapshot(
                            kind=f"asset_snapshot:{payload.asset_type}",
                            content=payload.current_content.strip(),
                            title=f"修订前备份 · {payload.asset_type}",
                            trigger="微调",
                            project_id=project_id,
                            new_content=final_content,
                        )
                    with db_session() as conn:
                        conn.execute(
                            f"UPDATE projects SET {payload.asset_type} = ?, updated_at = ? WHERE id = ?",
                            (final_content, now, project_id),
                        )
                        if (payload.current_content or "").strip() != final_content.strip():
                            from ..services.safety_guard_service import ASSET_LABELS, mark_downstream_dirty
                            mark_downstream_dirty(
                                project_id,
                                source_type="asset",
                                source_key=payload.asset_type,
                                source_label=ASSET_LABELS.get(payload.asset_type, payload.asset_type),
                                new_text=final_content,
                                conn=conn,
                            )
                    sync_project_markdown(project_id)
                yield f"data: {json.dumps({'type': 'done', 'content': final_content, 'web_search': use_web_search}, ensure_ascii=False)}\n\n"
        except Exception as exc:
            yield f"data: {json.dumps({'type': 'error', 'detail': str(exc)}, ensure_ascii=False)}\n\n"

    return StreamingResponse(event_stream(), media_type="text/event-stream")


@router.post("/smart-import")
async def smart_import_project(
    file: UploadFile = File(...),
    title: str = Form(""),
    genre: str = Form(""),
    auto_reverse: bool = Form(True),
):
    raw_bytes = await file.read()
    if not raw_bytes:
        raise HTTPException(status_code=400, detail="上传文件为空")
    text = decode_text_bytes(raw_bytes).strip()
    if not text:
        raise HTTPException(status_code=400, detail="未能解析出有效文本")

    file_name = file.filename or "未命名小说.txt"
    book_title = title.strip() or file_name.rsplit(".", 1)[0]
    chapters = split_into_chapters(text)
    if not chapters:
        chapters = [("", "第一章", text)]

    now = datetime.now().isoformat(timespec="seconds")
    inferred_genre = genre.strip() or "网文"
    logline = ""
    world_bible = ""
    character_matrix = ""
    recent_summaries: list[str] = []
    ai_reverse_ok = False

    if auto_reverse:
        head_sample = text[:3500]
        tail_chapters = chapters[-3:]
        tail_sample = "\n\n".join(
            f"【{ch_title}】\n{body[:1200]}" for _, ch_title, body in tail_chapters
        )
        prompt = [
            {
                "role": "system",
                "content": (
                    "你是资深网文编辑。请根据半成品小说片段反推其立项档案与最近章节摘要，严格输出合法 JSON（不要 markdown 代码块外多余文字）：\n"
                    '{"genre":"题材流派","logline":"一句话核心卖点与金手指","world_bible":"Markdown格式世界观与力量体系/核心规则","character_matrix":"Markdown格式主要人物卡与关系","recent_summaries":["倒数第3章摘要","倒数第2章摘要","最新1章摘要"]}'
                ),
            },
            {
                "role": "user",
                "content": f"书名：《{book_title}》\n预设题材：{inferred_genre}\n\n【开篇片段】\n{head_sample}\n\n【最新章节片段】\n{tail_sample}",
            },
        ]
        try:
            raw = await chat_completion(
                prompt,
                temperature=0.35,
                tier="fast",
                json_mode=True,
                scene="project.smart_import",
                scene_detail=f"《{book_title}》"[:60],
            )
            parsed = parse_json_robust(raw, expect_array=False)
            if isinstance(parsed, dict):
                if not genre.strip() and parsed.get("genre"):
                    inferred_genre = str(parsed["genre"]).strip()
                logline = str(parsed.get("logline", "")).strip()
                world_bible = str(parsed.get("world_bible", "")).strip()
                character_matrix = str(parsed.get("character_matrix", "")).strip()
                if isinstance(parsed.get("recent_summaries"), list):
                    recent_summaries = [str(s).strip() for s in parsed["recent_summaries"]]
                ai_reverse_ok = True
        except Exception:
            ai_reverse_ok = False

    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO projects (
                title, genre, logline, world_bible, character_matrix,
                outline_style, created_at, updated_at
            )
            VALUES (?, ?, ?, ?, ?, 'chronicle', ?, ?)
            """,
            (book_title, inferred_genre, logline, world_bible, character_matrix, now, now),
        )
        project_id = cur.lastrowid

        total_ch = len(chapters)
        summary_offset = max(0, total_ch - len(recent_summaries))
        for idx, (_vol, ch_title, body) in enumerate(chapters, start=1):
            ch_summary = ""
            if recent_summaries and idx - 1 >= summary_offset:
                s_idx = (idx - 1) - summary_offset
                if 0 <= s_idx < len(recent_summaries):
                    ch_summary = recent_summaries[s_idx]
            word_count = len(re.sub(r"\s+", "", body))
            conn.execute(
                """
                INSERT INTO chapters (
                    project_id, chapter_num, title, outline, content, summary,
                    word_count, updated_at
                )
                VALUES (?, ?, ?, '', ?, ?, ?, ?)
                """,
                (project_id, idx, ch_title or f"第{idx}章", body, ch_summary, word_count, now),
            )

    sync_project_markdown(project_id)
    return {
        "project": get_project(project_id),
        "chapters_imported": len(chapters),
        "ai_reverse_ok": ai_reverse_ok,
    }


class GachaProposalsRequest(BaseModel):
    tags: list[str] = []
    idea: str = ""
    genre: str = ""
    count: int = 3


class GachaRefineRequest(BaseModel):
    proposals: list[dict]
    selected_indices: list[int] = []
    instruction: str
    genre: str = ""
    tags: list[str] = []
    idea: str = ""


class RefineAssetRequest(BaseModel):
    field: str
    current_content: str = ""
    instruction: str
    enable_web_search: Optional[bool] = None


@router.post("/gacha-proposals")
async def gacha_proposals(payload: GachaProposalsRequest):
    from ..services.trend_deconstruct_service import _repair_and_parse_json_obj

    clean_tags = [t.strip() for t in payload.tags if t.strip()]
    clean_idea = payload.idea.strip()
    if not clean_tags and not clean_idea:
        raise HTTPException(status_code=400, detail="请至少选择 1 个标签或输入一句脑洞想法")

    count = max(2, min(payload.count, 5))
    genre_hint = payload.genre.strip() or "不限（按标签和脑洞匹配最吸金流派）"
    tags_line = "、".join(clean_tags) if clean_tags else "自由发挥"
    idea_line = clean_idea or "无指定限制，请自由脑洞突破"

    # Inject live market trend wind signals if available in local DB
    market_wind_hint = ""
    try:
        with db_session() as conn:
            wind_rows = conn.execute(
                "SELECT title, category_name, report_md FROM trend_wind_reports WHERE status = 'done' AND report_md != '' ORDER BY id DESC LIMIT 2"
            ).fetchall()
        if wind_rows:
            snippets = [f"- 《{w['title']}》：{str(w['report_md'])[:360]}" for w in wind_rows]
            market_wind_hint = "\n【最新榜单风向参考（可顺势借力或差异化反套路切入）】\n" + "\n".join(snippets)
    except Exception:
        market_wind_hint = ""
    rel_drought_hint = _build_relevant_market_context(payload.genre, tags=clean_tags, idea=clean_idea)
    if rel_drought_hint:
        market_wind_hint += rel_drought_hint

    messages = [
        {
            "role": "system",
            "content": (
                "你是起点/番茄 2026 金牌开书策划，擅长「立项盲盒抽卡」构思风格迥异、拒绝同质化的新书方案。\n"
                "要求：\n"
                "1. 每套方案必须遵循「七分八股三分创新」，金手指必须能改变人与人之间的关系，且开篇前三章必须有强冲突钩子。\n"
                "2. 必须严格按用户消息指定的数量输出明显不同切入点/脑洞方向的方案（分别侧重不同视角、反差或升级路径）。\n"
                "3. 严格输出合法 JSON（不要 markdown 代码块外多余文字）：\n"
                '{"proposals":[{"title":"吸睛书名","genre":"具体题材流派","rarity":"SSR或SR或R（按商业潜力与新意评级）","hook_tags":["卖点标签1","卖点标签2","卖点标签3"],"logline":"一句话核心卖点与爽点","goldfinger":"金手指机制与关系变现方式","opening_conflict":"前三章核心矛盾与开篇钩子","monetization_loop":"前10章预期兑现与商业变现节拍"}]}'
            ),
        },
        {
            "role": "user",
            "content": f"【目标流派】{genre_hint}\n【选中标签】{tags_line}\n【作者想法/碎片脑洞】{idea_line}{market_wind_hint}\n\n请一次性抽取 {count} 张立项灵感卡。",
        },
    ]

    from ..services.task_manager import tracked_task_context

    async with tracked_task_context(
        task_type="gacha",
        title=f"灵感抽卡：{payload.genre.strip() or '不限题材'} ({count}套)",
        detail="正在结合最新市场风向推演立项灵感卡...",
        done_detail=f"已生成 {count} 套立项灵感卡",
    ):
        raw = await chat_completion(
            messages,
            temperature=0.85,
            tier="architect",
            scene="project.gacha_generate",
            scene_detail=f"{genre_hint} ({count}张)"[:60],
        )
        if not raw or not raw.strip():
            raw = await chat_completion(
                messages,
                temperature=0.85,
                tier="writer",
                scene="project.gacha_generate",
                scene_detail=f"{genre_hint} ({count}张)"[:60],
            )
    data = _repair_and_parse_json_obj(raw)
    if not isinstance(data, dict):
        raise HTTPException(status_code=400, detail="未能解析出抽卡方案，请重试")
    proposals = data.get("proposals", [])
    if not isinstance(proposals, list) or not proposals:
        raise HTTPException(status_code=400, detail="抽卡结果为空")
    final_props = proposals[:count]

    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO gacha_history (genre, tags_json, idea, note, proposals_json, created_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            (
                payload.genre.strip(),
                json.dumps(clean_tags, ensure_ascii=False),
                clean_idea,
                f"初始抽卡（{len(final_props)} 张）",
                json.dumps(final_props, ensure_ascii=False),
                now,
            ),
        )
        history_id = int(cur.lastrowid)

    return {"history_id": history_id, "proposals": final_props}


@router.post("/gacha-refine")
async def refine_gacha_proposals(payload: GachaRefineRequest):
    """Refine all or a selected subset of gacha proposals according to user's instruction, and save to history."""
    from ..services.trend_deconstruct_service import _repair_and_parse_json_obj

    if not payload.proposals:
        raise HTTPException(status_code=400, detail="没有可调整的方案卡")
    instruction = payload.instruction.strip()
    if not instruction:
        raise HTTPException(status_code=400, detail="请输入你的调整要求")

    indices = [i for i in payload.selected_indices if 0 <= i < len(payload.proposals)]
    if not indices:
        indices = list(range(len(payload.proposals)))
    targets = [payload.proposals[i] for i in indices]

    messages = [
        {
            "role": "system",
            "content": (
                "你是起点/番茄金牌开书策划。现在需要在作者已有立项方案卡的基础上，严格按照作者的新要求进行**定向二次迭代优化**。\n"
                f"请返回与输入数量完全一致的 {len(targets)} 套调整后的方案，严格输出合法 JSON：\n"
                '{"proposals":[{"title":"吸睛书名","genre":"具体题材流派","rarity":"SSR或SR或R","hook_tags":["标签1","标签2","标签3"],"logline":"一句话核心卖点与爽点","goldfinger":"金手指机制与关系变现方式","opening_conflict":"前三章核心矛盾与开篇钩子"}]}'
            ),
        },
        {
            "role": "user",
            "content": (
                f"【当前待调整方案（共 {len(targets)} 套）】\n"
                f"{json.dumps(targets, ensure_ascii=False, indent=2)}\n\n"
                f"【作者二次调整要求】\n{instruction}\n\n"
                f"请严格保留原方案中未要求修改的核心亮点，重点落地上述调整要求，输出 {len(targets)} 套优化后的方案 JSON。"
            ),
        },
    ]

    from ..services.task_manager import tracked_task_context

    async with tracked_task_context(
        task_type="gacha_refine",
        title=f"灵感抽卡二次迭代 ({len(targets)}套)",
        detail=f"按指令迭代：{instruction[:40]}",
        done_detail="灵感方案迭代已完成",
    ):
        raw = await chat_completion(
            messages,
            temperature=0.7,
            tier="architect",
            scene="project.gacha_refine",
            scene_detail=instruction[:60],
        )
        if not raw or not raw.strip():
            raw = await chat_completion(
                messages,
                temperature=0.7,
                tier="writer",
                scene="project.gacha_refine",
                scene_detail=instruction[:60],
            )
    data = _repair_and_parse_json_obj(raw)
    if not isinstance(data, dict) or not isinstance(data.get("proposals"), list) or not data["proposals"]:
        raise HTTPException(status_code=400, detail="二次调整方案解析失败，请重试")

    refined_list = data["proposals"]
    merged = list(payload.proposals)
    for pos, orig_idx in enumerate(indices):
        if pos < len(refined_list) and isinstance(refined_list[pos], dict):
            merged[orig_idx] = refined_list[pos]

    now = datetime.now().isoformat(timespec="seconds")
    note = f"二次微调（{len(indices)}/{len(merged)} 张）：{instruction[:40]}"
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO gacha_history (genre, tags_json, idea, note, proposals_json, created_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            (
                payload.genre.strip(),
                json.dumps(payload.tags, ensure_ascii=False),
                payload.idea.strip(),
                note,
                json.dumps(merged, ensure_ascii=False),
                now,
            ),
        )
        history_id = int(cur.lastrowid)

    return {"history_id": history_id, "proposals": merged}


@router.post("/{project_id}/refine-asset")
async def refine_project_asset(project_id: int, payload: RefineAssetRequest):
    """AI-refine an existing project asset (world_bible, character_matrix, total_outline, volume_outlines, logline) based on user instruction."""
    allowed_fields = {
        "logline": "核心卖点与立项梗概",
        "world_bible": "世界观设定集",
        "character_matrix": "人物卡与关系网",
        "total_outline": "天地双线总纲",
        "volume_outlines": "分卷细纲",
    }
    if payload.field not in allowed_fields:
        raise HTTPException(status_code=400, detail="不支持微调该字段")
    instruction = payload.instruction.strip()
    if not instruction:
        raise HTTPException(status_code=400, detail="请输入具体的调整要求")

    with db_session() as conn:
        row = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="作品不存在")
    proj = dict(row)
    from ..services.safety_guard_service import is_field_locked
    if is_field_locked(proj.get("locked_fields_json"), payload.field):
        raise HTTPException(status_code=423, detail=f"设定字段「{allowed_fields[payload.field]}」已锁定，请先解锁后再 AI 微调")
    base_content = (payload.current_content or proj.get(payload.field) or "").strip()
    if not base_content:
        raise HTTPException(status_code=400, detail="当前内容为空，请先生成或填写基础内容后再微调")

    field_label = allowed_fields[payload.field]
    messages = [
        {
            "role": "system",
            "content": (
                "你是起点/番茄顶级网文总编，擅长在保留原稿骨架与核心设定的前提下，按作者要求对小说设定资产进行精准二次修改与升级。\n"
                "要求：直接输出修改后的完整 Markdown 正文，不要输出多余的客套解释。"
            ),
        },
        {
            "role": "user",
            "content": (
                f"【作品信息】《{proj['title']}》（{proj.get('genre') or '网文'}）\n"
                f"【当前「{field_label}」原稿】\n{base_content}\n\n"
                f"【作者调整要求】\n{instruction}\n\n"
                "请在保留未提及部分的基础上，精准落地上述修改，输出完整更新后的内容。"
            ),
        },
    ]

    from ..services.ai_history_service import save_snapshot
    from ..services.task_manager import tracked_task_context

    async with tracked_task_context(
        task_type="refine_asset",
        title=f"微调{field_label}：《{proj['title']}》",
        detail=f"按指令微调：{instruction[:40]}",
        done_detail=f"{field_label}微调完成并已保存覆盖前快照",
    ):
        use_web_search = payload.enable_web_search is True
        refined = await chat_completion(
            messages,
            temperature=0.5,
            tier="architect",
            scene="project.refine_asset",
            scene_detail=f"《{proj['title']}》{field_label}"[:80],
            enable_web_search=use_web_search,
        )
        if not refined or not refined.strip():
            refined = await chat_completion(
                messages,
                temperature=0.5,
                tier="writer",
                scene="project.refine_asset",
                scene_detail=f"《{proj['title']}》{field_label}"[:80],
                enable_web_search=use_web_search,
            )
    if not refined or not refined.strip():
        raise HTTPException(status_code=400, detail="模型返回内容为空，请重试")

    cleaned = re.sub(r"<think>[\s\S]*?</think>", "", refined, flags=re.IGNORECASE).strip()
    if payload.field in ("world_bible", "character_matrix", "total_outline", "volume_outlines") and base_content != cleaned:
        try:
            save_snapshot(
                kind=f"asset_snapshot:{payload.field}",
                content=base_content,
                title=f"微调前备份 · {field_label}",
                trigger="微调",
                project_id=project_id,
                new_content=cleaned,
            )
        except Exception:
            pass
    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        conn.execute(
            f"UPDATE projects SET {payload.field} = ?, updated_at = ? WHERE id = ?",
            (cleaned, now, project_id),
        )
        if base_content != cleaned.strip():
            from ..services.safety_guard_service import mark_downstream_dirty
            mark_downstream_dirty(
                project_id,
                source_type="asset",
                source_key=payload.field,
                source_label=allowed_fields[payload.field],
                new_text=cleaned,
                conn=conn,
            )
    sync_project_markdown(project_id)
    return {"ok": True, "field": payload.field, "content": cleaned, "updated_at": now, "web_search": use_web_search}


class ChatTurn(BaseModel):
    role: str
    content: str


class ArchitectChatRequest(BaseModel):
    messages: list[ChatTurn]
    genre: str = ""
    enable_web_search: Optional[bool] = None


class ArchitectCommitRequest(ArchitectChatRequest):
    mode: Literal["minimal", "full"] = "minimal"
    outline_style: Optional[str] = None


@router.post("/architect-chat")
async def architect_chat(payload: ArchitectChatRequest):
    if not payload.messages:
        raise HTTPException(status_code=400, detail="对话内容不能为空")
    genre_line = f"当前预设题材：{payload.genre.strip()}\n" if payload.genre.strip() else ""
    sys_msg = {
        "role": "system",
        "content": (
            "你是起点/番茄金牌策划编辑，正在通过自然对话引导作者完成「立项五步向导」：\n"
            "① 核心卖点与金手指（必须改变人与人之间的关系）\n"
            "② 世界观与战力刻度尺\n"
            "③ 三方阵营人物与关系网\n"
            "④ 天地双线总纲与核心升级路径\n"
            "⑤ 黄金三章开篇冲突与钩子\n\n"
            f"{genre_line}"
            "请结合作者当前发言，给出有建设性的脑洞补全、风险提醒或下一步追问，保持条理清晰、精炼不啰嗦。"
            "当这五个维度基本聊透时，在结尾提示作者：『如果你对当前方案满意，可以直接点击「对话完成 · 一键立项」生成完整项目！』"
        ),
    }
    chat_msgs = [sys_msg] + [{"role": m.role, "content": m.content} for m in payload.messages]
    use_web_search = payload.enable_web_search is True
    reply = await chat_completion(
        chat_msgs,
        temperature=0.75,
        tier="architect",
        scene="project.gacha_consultant",
        scene_detail=payload.genre.strip()[:40] or "立项对话",
        enable_web_search=use_web_search,
    )
    return {"reply": reply, "web_search": use_web_search}


@router.post("/architect-commit")
async def architect_commit(payload: ArchitectCommitRequest):
    if not payload.messages:
        raise HTTPException(status_code=400, detail="请先与 AI 对话后再立项")

    import logging
    from ..services.safety_guard_service import create_batch_snapshot
    from ..services.task_manager import tracked_task_context

    _arch_logger = logging.getLogger(__name__)
    effective_mode = (payload.mode or "minimal").strip().lower()
    if effective_mode not in ("minimal", "full"):
        effective_mode = "minimal"
    use_web_search = payload.enable_web_search is True
    effective_outline_style = (payload.outline_style or "").strip() or "chronicle"

    transcript = "\n\n".join(
        f"{'作者' if m.role == 'user' else '策划AI'}：{m.content}" for m in payload.messages
    )
    if effective_mode == "minimal":
        sys_prompt = (
            "你是资深网文编辑。请把下面这段作者与策划AI的立项讨论记录，提炼成轻量「立项卡」JSON（不要生成世界观/人物卡/总纲/章节细纲，不要输出代码块外多余文字）：\n"
            '{"title":"书名","genre":"题材流派","logline":"一句话核心卖点与金手指","constraints_summary":"从对话中提炼的核心约束、雷区禁忌、风格要求与关键约定（精炼条目）"}'
        )
        task_detail = "正在提炼立项卡与对话约束纪要（最小建库）..."
        task_done_detail = "最小立项卡已建库并创建初始快照"
    else:
        sys_prompt = (
            "你是资深网文编辑。请把下面这段作者与策划AI的立项讨论记录，整理成可直接建库的结构化立项档案，严格输出合法 JSON（不要 markdown 代码块外多余文字）：\n"
            '{"title":"书名","genre":"题材流派","logline":"一句话核心卖点与金手指","constraints_summary":"核心约束与约定","world_bible":"Markdown格式世界观设定集","character_matrix":"Markdown格式人物卡与关系网","total_outline":"Markdown格式天地双线总纲","golden_chapters":[{"title":"第1章 标题","outline":"第1章细纲"},{"title":"第2章 标题","outline":"第2章细纲"},{"title":"第3章 标题","outline":"第3章细纲"}]}'
        )
        task_detail = "正在将策划讨论结晶为世界观、人物卡、总纲、黄金三章与实体库..."
        task_done_detail = "全套新书立项档案已建库"

    prompt = [
        {"role": "system", "content": sys_prompt},
        {"role": "user", "content": transcript},
    ]

    project_id = 0
    constraints_summary = ""
    async with tracked_task_context(
        task_type="architect_commit",
        title=f"对话立项建库（{'最小立项卡' if effective_mode == 'minimal' else '全套'}）：{payload.genre.strip() or '新书项目'}",
        detail=task_detail,
        done_detail=task_done_detail,
    ):
        raw = await chat_completion(
            prompt,
            temperature=0.35,
            tier="architect",
            json_mode=True,
            scene="project.gacha_crystallize",
            scene_detail=payload.genre.strip()[:40] or "对话立项",
            enable_web_search=use_web_search,
        )
        data = parse_json_robust(raw, expect_array=False)
        if not isinstance(data, dict):
            raise HTTPException(status_code=400, detail="未能从对话中提取出立项 JSON")

        now = datetime.now().isoformat(timespec="seconds")
        title = str(data.get("title") or "AI对话立项新书").strip()
        genre = str(data.get("genre") or payload.genre or "玄幻").strip()
        logline = str(data.get("logline") or "").strip()
        constraints_summary = str(data.get("constraints_summary") or data.get("chat_notes") or "").strip()
        persisted_logline = logline
        if constraints_summary:
            persisted_logline = (
                f"{logline}\n\n【对话约束纪要】\n{constraints_summary}"
                if logline
                else f"【对话约束纪要】\n{constraints_summary}"
            )

        if effective_mode == "minimal":
            world_bible = ""
            character_matrix = ""
            total_outline = ""
        else:
            world_bible = str(data.get("world_bible") or "").strip()
            character_matrix = str(data.get("character_matrix") or "").strip()
            total_outline = str(data.get("total_outline") or "").strip()

        with db_session() as conn:
            cur = conn.execute(
                """
                INSERT INTO projects (
                    title, genre, logline, world_bible, character_matrix, total_outline,
                    outline_style, created_at, updated_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    title,
                    genre,
                    persisted_logline,
                    world_bible,
                    character_matrix,
                    total_outline,
                    effective_outline_style,
                    now,
                    now,
                ),
            )
            project_id = cur.lastrowid
            if effective_mode == "full":
                golden = data.get("golden_chapters") or []
                if isinstance(golden, list):
                    for idx, gc in enumerate(golden[:3], start=1):
                        if not isinstance(gc, dict):
                            continue
                        ch_title = str(gc.get("title") or f"第{idx}章").strip()
                        ch_outline = str(gc.get("outline") or "").strip()
                        conn.execute(
                            """
                            INSERT INTO chapters (project_id, chapter_num, title, outline, content, summary, word_count, updated_at)
                            VALUES (?, ?, ?, ?, '', '', 0, ?)
                            """,
                            (project_id, idx, ch_title, ch_outline, now),
                        )

        sync_project_markdown(project_id)
        try:
            create_batch_snapshot(
                project_id,
                label="对话立项初始建库（最小立项卡）" if effective_mode == "minimal" else "对话立项初始建库（全套）",
                trigger="立项",
            )
        except Exception as snap_exc:
            _arch_logger.warning("architect_commit initial snapshot failed for project_id=%s: %s", project_id, snap_exc)

        if effective_mode == "full" and (world_bible or character_matrix):
            try:
                await extract_entities_from_assets(project_id)
            except Exception as ent_exc:
                _arch_logger.warning("architect_commit entity extraction failed for project_id=%s: %s", project_id, ent_exc)

    return {
        "project": get_project(project_id),
        "mode": effective_mode,
        "web_search": use_web_search,
        "constraints_summary": constraints_summary,
    }


@router.post("/{project_id}/upload-object-storage")
async def upload_project_to_object_storage(project_id: int):
    from ..services.llm_service import load_settings
    from ..services.object_storage_service import upload_object

    proj = get_project(project_id)
    cfg = load_settings()
    epub_path = export_project_epub(project_id)
    with open(epub_path, "rb") as f:
        epub_bytes = f.read()

    safe_title = re.sub(r'[\\/:*?"<>|]', "_", proj["title"]).strip() or f"project_{project_id}"
    epub_res = await upload_object(
        provider=cfg.get("obj_provider", "s3"),
        endpoint=cfg.get("obj_endpoint", ""),
        bucket=cfg.get("obj_bucket", ""),
        region=cfg.get("obj_region", "auto"),
        access_key=cfg.get("obj_access_key", ""),
        secret_key=cfg.get("obj_secret_key", ""),
        object_key=f"novels/{safe_title}/{safe_title}.epub",
        data=epub_bytes,
        content_type="application/epub+zip",
    )
    from ..services.sync_codec import CONTENT_TYPE_BY_CODEC, pack_payload
    json_bytes, _, _ = pack_payload(proj, codec="xz", preset=6)
    json_res = await upload_object(
        provider=cfg.get("obj_provider", "s3"),
        endpoint=cfg.get("obj_endpoint", ""),
        bucket=cfg.get("obj_bucket", ""),
        region=cfg.get("obj_region", "auto"),
        access_key=cfg.get("obj_access_key", ""),
        secret_key=cfg.get("obj_secret_key", ""),
        object_key=f"novels/{safe_title}/{safe_title}_backup.json.xz",
        data=json_bytes,
        content_type=CONTENT_TYPE_BY_CODEC["xz"],
    )
    return {"ok": True, "epub": epub_res, "backup": json_res}


# --- V4.0 Self-Book Full-Text Search, Global Find/Replace, Author Style Clone, Character Voices, Ledger Tx, Foreshadow & Pacing Wave ---

@router.get("/{project_id}/self-search")
def search_project_self_book(project_id: int, q: str = "", max_chapter: int | None = None, top_k: int = 8):
    """Search across the author's own written chapters (Self-Book RAG) for callback accuracy."""
    if not q.strip():
        return {"results": []}
    return {"results": search_self_book(project_id, q, max_chapter_num=max_chapter, top_k=max(1, min(20, top_k)))}


@router.post("/{project_id}/find-replace")
def project_find_and_replace(project_id: int, payload: ProjectFindReplaceRequest):
    """Atomic full-book Find & Replace across chapters, project assets, and optionally Lorebook entities."""
    try:
        res = find_and_replace_across_project(
            project_id,
            payload.find_text,
            payload.replace_text,
            include_assets=payload.include_assets,
            sync_entities=payload.sync_entities,
        )
        sync_project_markdown(project_id)
        return {"ok": True, **res}
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc))


@router.get("/{project_id}/author-exemplars")
def list_project_author_exemplars(project_id: int):
    with db_session() as conn:
        rows = conn.execute(
            "SELECT * FROM author_exemplars WHERE project_id = ? ORDER BY id DESC",
            (project_id,),
        ).fetchall()
    return [dict(r) for r in rows]


@router.post("/{project_id}/author-exemplars")
def create_project_author_exemplar(project_id: int, payload: AuthorExemplarCreate):
    from ..services.rag_service import analyze_chunk_local

    excerpt = payload.excerpt.strip()[:1200]
    stats = analyze_chunk_local(excerpt)
    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO author_exemplars
                (project_id, scene_type, label, excerpt, avg_sentence_len, dialogue_ratio, action_density, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                project_id,
                payload.scene_type or "global",
                (payload.label or "手写高光").strip()[:40],
                excerpt,
                float(stats.get("avg_sentence_len", 16)),
                float(stats.get("dialogue_ratio", 0.3)),
                float(stats.get("action_density", 0.0)),
                now,
            ),
        )
        row = conn.execute("SELECT * FROM author_exemplars WHERE id = ?", (cur.lastrowid,)).fetchone()
    return dict(row)


@router.delete("/{project_id}/author-exemplars/{exemplar_id}")
def delete_project_author_exemplar(project_id: int, exemplar_id: int):
    with db_session() as conn:
        conn.execute("DELETE FROM author_exemplars WHERE id = ? AND project_id = ?", (exemplar_id, project_id))
    return {"ok": True}


@router.get("/{project_id}/character-voices")
def list_character_voices(project_id: int):
    with db_session() as conn:
        rows = conn.execute(
            "SELECT * FROM character_voices WHERE project_id = ? ORDER BY updated_at DESC",
            (project_id,),
        ).fetchall()
    out = []
    for r in rows:
        d = dict(r)
        try:
            d["address_map"] = json.loads(d.get("address_map_json") or "{}")
        except Exception:
            d["address_map"] = {}
        try:
            d["sample_lines"] = json.loads(d.get("sample_lines_json") or "[]")
        except Exception:
            d["sample_lines"] = []
        out.append(d)
    return out


@router.post("/{project_id}/character-voices")
def upsert_character_voice(project_id: int, payload: CharacterVoiceUpsert):
    now = datetime.now().isoformat(timespec="seconds")
    addr_json = json.dumps(payload.address_map, ensure_ascii=False)
    samples_json = json.dumps([s.strip() for s in payload.sample_lines if s.strip()][:6], ensure_ascii=False)
    with db_session() as conn:
        conn.execute(
            """
            INSERT INTO character_voices
                (project_id, name, speech_pattern, catchphrases, taboos, address_map_json, sample_lines_json, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(project_id, name) DO UPDATE SET
                speech_pattern = excluded.speech_pattern,
                catchphrases = excluded.catchphrases,
                taboos = excluded.taboos,
                address_map_json = excluded.address_map_json,
                sample_lines_json = excluded.sample_lines_json,
                updated_at = excluded.updated_at
            """,
            (
                project_id,
                payload.name.strip()[:40],
                payload.speech_pattern.strip()[:200],
                payload.catchphrases.strip()[:160],
                payload.taboos.strip()[:160],
                addr_json,
                samples_json,
                now,
            ),
        )
        row = conn.execute(
            "SELECT * FROM character_voices WHERE project_id = ? AND name = ?",
            (project_id, payload.name.strip()[:40]),
        ).fetchone()
    d = dict(row)
    d["address_map"] = payload.address_map
    d["sample_lines"] = payload.sample_lines
    return d


@router.delete("/{project_id}/character-voices/{voice_id}")
def delete_character_voice(project_id: int, voice_id: int):
    with db_session() as conn:
        conn.execute("DELETE FROM character_voices WHERE id = ? AND project_id = ?", (voice_id, project_id))
    return {"ok": True}


@router.get("/{project_id}/ledger/transactions")
def list_ledger_transactions(project_id: int, limit: int = 80):
    with db_session() as conn:
        rows = conn.execute(
            "SELECT * FROM ledger_transactions WHERE project_id = ? ORDER BY id DESC LIMIT ?",
            (project_id, max(1, min(200, limit))),
        ).fetchall()
    return [dict(r) for r in rows]


@router.post("/{project_id}/ledger/transactions")
def create_ledger_transaction(project_id: int, payload: LedgerTransactionCreate):
    with db_session() as conn:
        res = apply_ledger_transaction(
            conn,
            project_id,
            chapter_num=payload.chapter_num,
            item_name=payload.item_name,
            category=payload.category,
            delta_value=payload.delta_value,
            absolute_value=payload.absolute_value,
            unit=payload.unit,
            text_value=payload.text_value,
            reason=payload.reason or "手动记账",
        )
    return res


@router.get("/{project_id}/foreshadow-dashboard")
def get_foreshadow_dashboard(project_id: int):
    """V4.0 Foreshadow Lifecycle Tracker: tracks planted chapter, elapsed chapters, and overdue payoff alerts."""
    with db_session() as conn:
        max_row = conn.execute(
            "SELECT COALESCE(MAX(chapter_num), 0) AS max_ch FROM chapters WHERE project_id = ?",
            (project_id,),
        ).fetchone()
        latest_ch = int(max_row["max_ch"] or 0)
        rows = conn.execute(
            """
            SELECT id, name, status, description, effective_chapter, last_updated_chapter, updated_at
            FROM entities
            WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 AND category = '伏笔'
            ORDER BY CASE WHEN status = '已回收' THEN 1 ELSE 0 END ASC, effective_chapter ASC
            """,
            (project_id,),
        ).fetchall()

    items = []
    overdue_count = 0
    for r in rows:
        planted = int(r["effective_chapter"] or r["last_updated_chapter"] or 0)
        last_upd = int(r["last_updated_chapter"] or planted)
        is_closed = str(r["status"] or "") == "已回收"
        elapsed = max(0, latest_ch - last_upd) if latest_ch > 0 else 0
        if is_closed:
            urgency = "closed"
        elif elapsed >= 25:
            urgency = "overdue"
            overdue_count += 1
        elif elapsed >= 12:
            urgency = "reminder"
        else:
            urgency = "healthy"
        items.append(
            {
                "id": int(r["id"]),
                "name": r["name"],
                "status": r["status"],
                "description": r["description"],
                "planted_chapter": planted,
                "last_updated_chapter": last_upd,
                "elapsed_chapters": elapsed,
                "urgency": urgency,
                "updated_at": r["updated_at"],
            }
        )
    return {
        "latest_chapter": latest_ch,
        "total_count": len(items),
        "open_count": sum(1 for x in items if x["urgency"] != "closed"),
        "overdue_count": overdue_count,
        "items": items,
    }


@router.get("/{project_id}/pacing-wave")
def get_project_pacing_wave(project_id: int):
    """V4.0 Full-Book Tension & Rhythm Waveform vs Bound Benchmark Book Baseline."""
    from ..services.moshu_service import run_de_ai_check
    from ..services.rag_service import analyze_chunk_local, detect_structural_patterns

    with db_session() as conn:
        proj = conn.execute(
            "SELECT title, benchmark_report_id FROM projects WHERE id = ?", (project_id,)
        ).fetchone()
        if not proj:
            raise HTTPException(status_code=404, detail="项目不存在")
        ch_sig = conn.execute(
            "SELECT COUNT(*), COALESCE(MAX(updated_at), ''), COALESCE(SUM(LENGTH(CAST(COALESCE(content, '') AS BLOB))), 0), COALESCE(SUM(COALESCE(word_count, 0)), 0), COALESCE(MAX(id), 0) FROM chapters WHERE project_id = ?",
            (project_id,),
        ).fetchone()
        bench_id = proj["benchmark_report_id"]
        bench_sig = ("", "")
        br = None
        if bench_id:
            br_meta = conn.execute(
                "SELECT title, COALESCE(updated_at, '') FROM book_deconstruct_reports WHERE id = ?",
                (bench_id,),
            ).fetchone()
            if br_meta:
                bench_sig = (br_meta[0] or "", br_meta[1] or "")
        cache_key = ("pacing_wave", project_id, proj["title"] or "", bench_id or 0, bench_sig, tuple(ch_sig))
        cached = _analysis_cache_get(cache_key)
        if cached is not None:
            return cached
        chs = conn.execute(
            "SELECT id, chapter_num, title, content, word_count, story_day, story_location FROM chapters WHERE project_id = ? ORDER BY chapter_num ASC",
            (project_id,),
        ).fetchall()
        bench = None
        if bench_id:
            br = conn.execute(
                "SELECT title, report_json FROM book_deconstruct_reports WHERE id = ?",
                (bench_id,),
            ).fetchone()
            if br and br["report_json"]:
                try:
                    rj = json.loads(br["report_json"], strict=False)
                    bench = {
                        "title": br["title"],
                        "metrics": rj.get("metrics") or {},
                        "beat_scores": [
                            {"chapter_num": int(b.get("chapter_num") or i + 1), "pacing_score": int(b.get("pacing_score") or 7)}
                            for i, b in enumerate((rj.get("chapter_beats") or [])[:30])
                            if isinstance(b, dict)
                        ],
                    }
                except Exception:
                    bench = None

    points = []
    for ch in chs:
        txt = ch["content"] or ""
        if txt.strip():
            m = analyze_chunk_local(txt)
            d = run_de_ai_check(txt)
            pats = detect_structural_patterns(txt)
            wc = max(1, int(ch["word_count"] or len(re.sub(r"\s+", "", txt))))
            thrill_hits = len(re.findall(r"(震惊|骇然|打脸|突破|斩|轰|反杀|获得|底牌|鸦雀无声|冷笑)", txt))
            tension = min(10.0, round(3.0 + (thrill_hits / (wc / 1000.0)) * 1.1 + len(pats) * 1.2 + float(m["action_density"]) * 0.6, 1))
            points.append(
                {
                    "chapter_num": int(ch["chapter_num"]),
                    "title": ch["title"],
                    "word_count": wc,
                    "tension_score": tension,
                    "dialogue_ratio": m["dialogue_ratio"],
                    "avg_sentence_len": m["avg_sentence_len"],
                    "de_ai_score": d["score"],
                    "patterns": pats,
                    "story_day": ch["story_day"] or "",
                    "story_location": ch["story_location"] or "",
                }
            )
        else:
            points.append(
                {
                    "chapter_num": int(ch["chapter_num"]),
                    "title": ch["title"],
                    "word_count": 0,
                    "tension_score": 0.0,
                    "dialogue_ratio": 0.0,
                    "avg_sentence_len": 0.0,
                    "de_ai_score": 100,
                    "patterns": [],
                    "story_day": ch["story_day"] or "",
                    "story_location": ch["story_location"] or "",
                }
            )

    result = {
        "project_title": proj["title"],
        "points": points,
        "benchmark": bench,
    }
    _analysis_cache_set(cache_key, result)
    return result

