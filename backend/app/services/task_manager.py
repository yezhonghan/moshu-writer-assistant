"""Unified persistent SQLite-backed background task manager.

Provides durable task tracking across restarts for:
- Single & batch book deconstruction
- Trend wind report generation
- RAG book ingest & deep analysis
- Any future long-running async jobs
"""

import asyncio
from contextlib import asynccontextmanager
from datetime import datetime
import json
import logging
import uuid
from typing import Any, AsyncIterator, Awaitable, Callable, Dict, List, Optional, Set

from ..database import db_session

logger = logging.getLogger(__name__)

# In-memory cooperative cancellation set for active tasks in this process
_CANCELLED_TASKS: Set[str] = set()
# Strong references to active background asyncio tasks so they are never GC-dropped and cancel cleanly on shutdown
_ACTIVE_ASYNC_TASKS: Set[asyncio.Task] = set()


def track_background_task(coro: Awaitable[Any], *, name: Optional[str] = None) -> asyncio.Task:
    """Schedule a coroutine on the running event loop with strong-reference tracking & automatic cleanup."""
    task = asyncio.create_task(coro, name=name) if name else asyncio.create_task(coro)
    _ACTIVE_ASYNC_TASKS.add(task)

    def _on_done(t: asyncio.Task) -> None:
        _ACTIVE_ASYNC_TASKS.discard(t)
        if not t.cancelled():
            exc = t.exception()
            if exc is not None:
                logger.debug("Tracked background task exited with error: %s", exc)

    task.add_done_callback(_on_done)
    return task


async def cancel_all_background_tasks(timeout_sec: float = 3.0) -> int:
    """Cancel and await all tracked background tasks cleanly during application shutdown."""
    pending = [t for t in list(_ACTIVE_ASYNC_TASKS) if not t.done()]
    if not pending:
        return 0
    for t in pending:
        t.cancel()
    try:
        await asyncio.wait_for(asyncio.gather(*pending, return_exceptions=True), timeout=timeout_sec)
    except asyncio.TimeoutError:
        logger.debug("Some background tasks did not finish within %.1fs during shutdown", timeout_sec)
    return len(pending)


def _now_iso() -> str:
    return datetime.now().isoformat(timespec="seconds")


def create_task(
    *,
    task_type: str,
    title: str,
    task_id: Optional[str] = None,
    detail: str = "任务已创建，排队执行中...",
    progress: int = 0,
) -> Dict[str, Any]:
    tid = task_id or uuid.uuid4().hex[:12]
    now = _now_iso()
    with db_session() as conn:
        conn.execute(
            """
            INSERT INTO background_tasks (
                id, task_type, title, status, progress, detail, result_json, error_msg, created_at, updated_at
            )
            VALUES (?, ?, ?, 'running', ?, ?, '', '', ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                task_type = excluded.task_type,
                title = excluded.title,
                status = 'running',
                progress = excluded.progress,
                detail = excluded.detail,
                error_msg = '',
                updated_at = excluded.updated_at
            """,
            (tid, task_type, title[:120], int(progress), detail[:300], now, now),
        )
    _CANCELLED_TASKS.discard(tid)
    return {
        "id": tid,
        "task_type": task_type,
        "title": title[:120],
        "status": "running",
        "progress": int(progress),
        "detail": detail[:300],
        "result_json": "",
        "error_msg": "",
        "created_at": now,
        "updated_at": now,
    }


def update_task(
    task_id: str,
    *,
    status: Optional[str] = None,
    progress: Optional[int] = None,
    detail: Optional[str] = None,
    result: Optional[Any] = None,
    error_msg: Optional[str] = None,
) -> None:
    fields: List[str] = ["updated_at = ?"]
    vals: List[Any] = [_now_iso()]
    if status is not None:
        fields.append("status = ?")
        vals.append(status)
    if progress is not None:
        fields.append("progress = ?")
        vals.append(max(0, min(100, int(progress))))
    if detail is not None:
        fields.append("detail = ?")
        vals.append(str(detail)[:300])
    if result is not None:
        fields.append("result_json = ?")
        vals.append(json.dumps(result, ensure_ascii=False) if not isinstance(result, str) else result)
    if error_msg is not None:
        fields.append("error_msg = ?")
        vals.append(str(error_msg)[:500])
    vals.append(task_id)
    try:
        with db_session() as conn:
            conn.execute(f"UPDATE background_tasks SET {', '.join(fields)} WHERE id = ?", vals)
    except Exception as exc:
        logger.debug("update_task(%s) skipped: %s", task_id, exc)


def complete_task(task_id: str, detail: str = "任务已完成", result: Optional[Any] = None) -> None:
    _CANCELLED_TASKS.discard(task_id)
    update_task(task_id, status="done", progress=100, detail=detail, result=result, error_msg="")


def fail_task(task_id: str, error_msg: str, detail: Optional[str] = None) -> None:
    _CANCELLED_TASKS.discard(task_id)
    update_task(
        task_id,
        status="error",
        detail=detail or f"执行失败：{error_msg}",
        error_msg=error_msg,
    )


def cancel_task(task_id: str) -> bool:
    _CANCELLED_TASKS.add(task_id)
    with db_session() as conn:
        row = conn.execute("SELECT status FROM background_tasks WHERE id = ?", (task_id,)).fetchone()
        if not row:
            return False
        if row["status"] in ("running", "queued"):
            conn.execute(
                "UPDATE background_tasks SET status = 'cancelled', detail = '用户已取消任务', updated_at = ? WHERE id = ?",
                (_now_iso(), task_id),
            )
    return True


def is_cancelled(task_id: str) -> bool:
    if task_id in _CANCELLED_TASKS:
        return True
    try:
        with db_session() as conn:
            row = conn.execute("SELECT status FROM background_tasks WHERE id = ?", (task_id,)).fetchone()
            return bool(row and row["status"] == "cancelled")
    except Exception:
        return False


def get_task(task_id: str) -> Optional[Dict[str, Any]]:
    with db_session() as conn:
        row = conn.execute("SELECT * FROM background_tasks WHERE id = ?", (task_id,)).fetchone()
    if not row:
        return None
    d = dict(row)
    try:
        d["result"] = json.loads(d["result_json"]) if d.get("result_json") else None
    except Exception:
        d["result"] = None
    return d


def list_tasks(
    *,
    status: str = "all",
    task_type: str = "all",
    limit: int = 50,
    offset: int = 0,
    include_result: bool = False,
) -> List[Dict[str, Any]]:
    clauses: List[str] = []
    params: List[Any] = []
    if status and status != "all":
        clauses.append("status = ?")
        params.append(status)
    if task_type and task_type != "all":
        clauses.append("task_type = ?")
        params.append(task_type)
    where_sql = f"WHERE {' AND '.join(clauses)}" if clauses else ""
    params.append(max(1, min(200, int(limit))))
    params.append(max(0, int(offset)))
    with db_session() as conn:
        rows = conn.execute(
            f"""
            SELECT * FROM background_tasks
            {where_sql}
            ORDER BY CASE WHEN status IN ('running', 'queued') THEN 0 ELSE 1 END ASC, updated_at DESC
            LIMIT ? OFFSET ?
            """,
            params,
        ).fetchall()
    out: List[Dict[str, Any]] = []
    for r in rows:
        d = dict(r)
        raw_res = d.pop("result_json", None)
        if include_result:
            d["result_json"] = raw_res
            try:
                d["result"] = json.loads(raw_res) if raw_res else None
            except Exception:
                d["result"] = None
        else:
            d["result"] = None
            d["has_result"] = bool(raw_res)
        out.append(d)
    return out


def delete_task(task_id: str) -> bool:
    _CANCELLED_TASKS.discard(task_id)
    with db_session() as conn:
        cur = conn.execute("DELETE FROM background_tasks WHERE id = ?", (task_id,))
    return cur.rowcount > 0


def clear_finished_tasks() -> int:
    with db_session() as conn:
        cur = conn.execute("DELETE FROM background_tasks WHERE status IN ('done', 'error', 'cancelled')")
    return cur.rowcount


def mark_stale_tasks_on_startup() -> Dict[str, int]:
    """Recover cleanly on backend restart by marking orphaned 'running' rows as interrupted."""
    now = _now_iso()
    counts = {"background_tasks": 0, "book_deconstruct_reports": 0, "trend_wind_reports": 0}
    with db_session() as conn:
        c1 = conn.execute(
            """
            UPDATE background_tasks
            SET status = 'error',
                error_msg = '服务已重启，任务被中断（可重新发起）',
                detail = '服务重启中断，可重试',
                updated_at = ?
            WHERE status IN ('running', 'queued')
            """,
            (now,),
        )
        counts["background_tasks"] = c1.rowcount

        c2 = conn.execute(
            """
            UPDATE book_deconstruct_reports
            SET status = CASE WHEN chapters_analyzed > 0 AND report_json != '' THEN 'done' ELSE 'error' END,
                progress = CASE WHEN chapters_analyzed > 0 AND report_json != '' THEN 100 ELSE 0 END,
                progress_detail = CASE WHEN chapters_analyzed > 0 AND report_json != '' THEN '上次续拆因重启中断，已保留原报告' ELSE '服务重启中断，请重新拆书' END,
                error_msg = CASE WHEN chapters_analyzed > 0 AND report_json != '' THEN '' ELSE '服务重启中断' END,
                updated_at = ?
            WHERE status IN ('running', 'queued')
            """,
            (now,),
        )
        counts["book_deconstruct_reports"] = c2.rowcount

        c3 = conn.execute(
            """
            UPDATE trend_wind_reports
            SET status = 'error',
                progress = 0,
                progress_detail = '服务重启中断，请重新生成',
                error_msg = '服务重启中断',
                updated_at = ?
            WHERE status IN ('running', 'queued')
            """,
            (now,),
        )
        counts["trend_wind_reports"] = c3.rowcount
    return counts


def spawn_tracked_task(
    *,
    task_type: str,
    title: str,
    coro_factory: Callable[[str], Awaitable[Any]],
    task_id: Optional[str] = None,
    detail: str = "任务已启动...",
) -> Dict[str, Any]:
    """Create a persistent task record and launch its coroutine on the active event loop."""
    rec = create_task(task_type=task_type, title=title, task_id=task_id, detail=detail, progress=5)
    tid = rec["id"]

    async def _wrapped() -> None:
        try:
            res = await coro_factory(tid)
            if not is_cancelled(tid):
                complete_task(tid, detail="任务已完成", result=res if isinstance(res, (dict, list)) else None)
        except asyncio.CancelledError:
            cancel_task(tid)
        except Exception as exc:
            logger.warning("Tracked task %s (%s) failed: %s", tid, task_type, exc)
            fail_task(tid, str(exc))

    track_background_task(_wrapped(), name=f"tracked:{task_type}:{tid}")
    return rec


@asynccontextmanager
async def tracked_task_context(
    *,
    task_type: str,
    title: str,
    detail: str = "任务执行中...",
    done_detail: str = "任务已完成",
) -> AsyncIterator[str]:
    """Track any foreground/streaming async operation in the unified Task Center automatically."""
    rec = create_task(task_type=task_type, title=title, detail=detail, progress=15)
    tid = rec["id"]
    try:
        yield tid
        if not is_cancelled(tid):
            complete_task(tid, detail=done_detail)
    except asyncio.CancelledError:
        cancel_task(tid)
        raise
    except Exception as exc:
        fail_task(tid, str(exc))
        raise

