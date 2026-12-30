"""Unified persistent background task center API routes."""

from fastapi import APIRouter, HTTPException
from ..services.task_manager import (
    cancel_task,
    clear_finished_tasks,
    delete_task,
    get_task,
    list_tasks,
)

router = APIRouter(prefix="/api/tasks", tags=["tasks"])


@router.get("")
def get_all_tasks(status: str = "all", task_type: str = "all", limit: int = 50, offset: int = 0, include_result: bool = False):
    return list_tasks(status=status, task_type=task_type, limit=limit, offset=offset, include_result=include_result)


@router.get("/{task_id}")
def get_single_task(task_id: str):
    rec = get_task(task_id)
    if not rec:
        raise HTTPException(status_code=404, detail="任务不存在")
    return rec


@router.post("/{task_id}/cancel")
def cancel_single_task(task_id: str):
    ok = cancel_task(task_id)
    if not ok:
        raise HTTPException(status_code=404, detail="任务不存在")
    return {"ok": True}


@router.post("/{task_id}/retry")
async def retry_single_task(task_id: str):
    rec = get_task(task_id)
    if not rec:
        raise HTTPException(status_code=404, detail="任务不存在")
    if rec.get("status") in ("running", "queued"):
        return {"ok": True, "already_running": True, "task_id": task_id}

    from ..services.trend_deconstruct_service import (
        start_continue_deconstruct_task,
        start_retry_book_report_task,
        start_retry_wind_report_task,
    )

    ttype = str(rec.get("task_type") or "")
    try:
        if task_id.startswith("deconstruct_") or ttype == "book_deconstruct":
            rid = int(task_id.split("_")[-1])
            res = start_retry_book_report_task(rid)
            return {"ok": True, **res}
        if task_id.startswith("continue_") or ttype == "book_continue_deconstruct":
            rid = int(task_id.split("_")[-1])
            res = start_continue_deconstruct_task(rid)
            return {"ok": True, **res}
        if task_id.startswith("wind_") or ttype == "trend_wind_report":
            wid = int(task_id.split("_")[-1])
            res = start_retry_wind_report_task(wid)
            return {"ok": True, **res}
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"重试任务失败：{exc}")

    raise HTTPException(status_code=400, detail="当前任务类型暂不支持从任务中心直接重试，请回到原页面重新发起。")


@router.delete("/{task_id}")
def delete_single_task(task_id: str):
    ok = delete_task(task_id)
    if not ok:
        raise HTTPException(status_code=404, detail="任务不存在")
    return {"ok": True}


@router.post("/clear-finished")
def clear_all_finished_tasks():
    removed = clear_finished_tasks()
    return {"ok": True, "removed": removed}
