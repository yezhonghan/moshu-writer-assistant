"""Durable cross-session history store for all AI generation & diagnostic outputs.

Ensures outputs that previously lived only in React component state—such as:
- world_audit (毒舌编辑排雷 10 问)
- golden_3 (黄金三章商业对标诊断)
- packaging (书名与简介商业包装)
- architect_chat (5 步立项策划顾问对话)
- asset_snapshot (设定集覆写前的历史快照)
- director_report (导演多智能体审稿精修报告)
- close_loop (写后闭环审计报告)
- director_beats (导演分镜计划与场景状态机)
- dialogue_theater (小黑屋对话飙戏结果)
- drought_insight / draft_benchmark / market_pitch (市场洞察与草稿对标)

are persisted in SQLite, retrievable across page switches/restarts with full version history,
and synced across devices via cloud object storage with deletion tombstones.
"""

from datetime import datetime
import json
import uuid
from typing import Any, Dict, List, Optional

from ..database import db_session


def _ensure_history_table(conn: Any) -> None:
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS ai_generation_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            record_uid TEXT UNIQUE NOT NULL,
            project_id INTEGER DEFAULT 0,
            project_title TEXT DEFAULT '',
            chapter_id INTEGER DEFAULT 0,
            chapter_num INTEGER DEFAULT 0,
            kind TEXT NOT NULL,
            title TEXT DEFAULT '',
            content TEXT NOT NULL,
            meta_json TEXT DEFAULT '{}',
            created_at TEXT NOT NULL
        )
        """
    )


def save_ai_history(
    *,
    kind: str,
    content: Any,
    title: str = "",
    project_id: Optional[int] = None,
    chapter_id: Optional[int] = None,
    meta: Optional[Dict[str, Any]] = None,
    record_uid: Optional[str] = None,
    max_per_scope: int = 30,
) -> Dict[str, Any]:
    """Persist an AI generation result into `ai_generation_history` and return the saved row."""
    clean_kind = str(kind or "").strip()
    if not clean_kind:
        raise ValueError("kind 不能为空")
    content_str = (
        content
        if isinstance(content, str)
        else json.dumps(content, ensure_ascii=False)
    )
    if not content_str.strip():
        return {}

    pid = int(project_id or 0)
    cid = int(chapter_id or 0)
    uid = (record_uid or "").strip() or uuid.uuid4().hex
    now = datetime.now().isoformat(timespec="seconds")
    meta_str = json.dumps(meta or {}, ensure_ascii=False)

    with db_session() as conn:
        _ensure_history_table(conn)
        p_title = ""
        c_num = 0
        if pid > 0:
            prow = conn.execute("SELECT title FROM projects WHERE id = ?", (pid,)).fetchone()
            if prow:
                p_title = str(prow["title"] or "")
        if cid > 0:
            crow = conn.execute("SELECT chapter_num, project_id FROM chapters WHERE id = ?", (cid,)).fetchone()
            if crow:
                c_num = int(crow["chapter_num"] or 0)
                if pid <= 0 and crow["project_id"]:
                    pid = int(crow["project_id"])
                    prow = conn.execute("SELECT title FROM projects WHERE id = ?", (pid,)).fetchone()
                    if prow:
                        p_title = str(prow["title"] or "")

        conn.execute(
            """
            INSERT INTO ai_generation_history (
                record_uid, project_id, project_title, chapter_id, chapter_num,
                kind, title, content, meta_json, created_at
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(record_uid) DO UPDATE SET
                title = excluded.title,
                content = excluded.content,
                meta_json = excluded.meta_json,
                created_at = excluded.created_at
            """,
            (uid, pid, p_title, cid, c_num, clean_kind, str(title or "")[:160], content_str, meta_str, now),
        )
        from .cloud_sync_service import clear_sync_tombstone

        clear_sync_tombstone(conn, "ai_history", uid)

        # Keep per-(kind, project_id, chapter_id) bounded so DB never grows unbounded
        if max_per_scope > 0:
            conn.execute(
                """
                DELETE FROM ai_generation_history
                WHERE kind = ? AND project_id = ? AND chapter_id = ?
                  AND id NOT IN (
                      SELECT id FROM ai_generation_history
                      WHERE kind = ? AND project_id = ? AND chapter_id = ?
                      ORDER BY created_at DESC, id DESC
                      LIMIT ?
                  )
                """,
                (clean_kind, pid, cid, clean_kind, pid, cid, max_per_scope),
            )
        row = conn.execute(
            "SELECT * FROM ai_generation_history WHERE record_uid = ?",
            (uid,),
        ).fetchone()

    return _row_to_dict(row) if row else {}


def list_ai_history(
    *,
    kind: str = "",
    project_id: Optional[int] = None,
    chapter_id: Optional[int] = None,
    limit: int = 30,
) -> List[Dict[str, Any]]:
    clauses: List[str] = []
    params: List[Any] = []
    if kind.strip():
        clauses.append("kind = ?")
        params.append(kind.strip())
    if project_id is not None:
        clauses.append("project_id = ?")
        params.append(int(project_id))
    if chapter_id is not None:
        clauses.append("chapter_id = ?")
        params.append(int(chapter_id))
    where_sql = f"WHERE {' AND '.join(clauses)}" if clauses else ""
    params.append(max(1, min(100, int(limit or 30))))
    with db_session() as conn:
        _ensure_history_table(conn)
        rows = conn.execute(
            f"SELECT * FROM ai_generation_history {where_sql} ORDER BY created_at DESC, id DESC LIMIT ?",
            params,
        ).fetchall()
    return [_row_to_dict(r) for r in rows]


def delete_ai_history(history_id: int) -> bool:
    from .cloud_sync_service import record_sync_tombstone

    with db_session() as conn:
        _ensure_history_table(conn)
        row = conn.execute("SELECT record_uid FROM ai_generation_history WHERE id = ?", (history_id,)).fetchone()
        if not row:
            return False
        conn.execute("DELETE FROM ai_generation_history WHERE id = ?", (history_id,))
        if row["record_uid"]:
            record_sync_tombstone(conn, "ai_history", str(row["record_uid"]))
    return True


def _row_to_dict(row: Any) -> Dict[str, Any]:
    d = dict(row)
    try:
        d["meta"] = json.loads(d.get("meta_json") or "{}")
    except Exception:
        d["meta"] = {}
    return d


import re

DEFAULT_SNAPSHOT_CAP = 28
ASSET_SNAPSHOT_FIELDS = ("world_bible", "character_matrix", "total_outline", "volume_outlines", "style_fingerprint")
CHAPTER_CONTENT_SNAPSHOT_KINDS = ("chapter_snapshot:content", "chapter_prose_snapshot")
CHAPTER_OUTLINE_SNAPSHOT_KINDS = ("chapter_snapshot:outline", "chapter_outline_snapshot")


def compute_char_count(text: str) -> int:
    return len(re.sub(r"\s+", "", str(text or "")))


def _normalize_trigger(trigger: str) -> str:
    t = str(trigger or "").strip()
    return t if t in ("首写", "重生成", "润色", "微调", "手存", "恢复前备份") else ("手存" if not t else t[:16])


def save_snapshot(*, kind: str, content: str, title: str = "", trigger: str = "手存", project_id: Optional[int] = None, chapter_id: Optional[int] = None, model_name: str = "", new_content: Optional[str] = None, extra_meta: Optional[Dict[str, Any]] = None, max_per_scope: int = DEFAULT_SNAPSHOT_CAP, skip_if_duplicate: bool = True) -> Dict[str, Any]:
    clean_kind = str(kind or "").strip()
    if not clean_kind:
        raise ValueError("kind 不能为空")
    text = str(content or "")
    if not text.strip():
        return {}
    pid, cid = int(project_id or 0), int(chapter_id or 0)
    trig = _normalize_trigger(trigger)
    char_count = compute_char_count(text)
    char_delta = (compute_char_count(new_content) - char_count) if new_content is not None else 0
    with db_session() as conn:
        _ensure_history_table(conn)
        latest = conn.execute("SELECT content FROM ai_generation_history WHERE kind=? AND project_id=? AND chapter_id=? ORDER BY created_at DESC, id DESC LIMIT 1", (clean_kind, pid, cid)).fetchone()
        if latest:
            prev_text = str(latest["content"] or "")
            if skip_if_duplicate and trig != "手存" and prev_text.strip() == text.strip():
                return {}
            if new_content is None:
                char_delta = char_count - compute_char_count(prev_text)
    meta: Dict[str, Any] = dict(extra_meta or {})
    meta.update({"trigger": trig, "char_count": char_count, "char_delta": char_delta})
    if model_name and str(model_name).strip():
        meta["model_name"] = str(model_name).strip()[:80]
    return save_ai_history(kind=clean_kind, content=text, title=title or f"{trig}快照 ({char_count}字)", project_id=pid or None, chapter_id=cid or None, meta=meta, max_per_scope=max(1, min(30, int(max_per_scope or DEFAULT_SNAPSHOT_CAP))))


def restore_snapshot(history_id: int) -> Dict[str, Any]:
    with db_session() as conn:
        _ensure_history_table(conn)
        row = conn.execute("SELECT * FROM ai_generation_history WHERE id=?", (int(history_id),)).fetchone()
        if not row:
            raise ValueError("快照记录不存在")
        snap = dict(row)
    kind, pid, cid, target_text = str(snap.get("kind") or "").strip(), int(snap.get("project_id") or 0), int(snap.get("chapter_id") or 0), str(snap.get("content") or "")
    now = datetime.now().isoformat(timespec="seconds")
    backup_item: Dict[str, Any] = {}
    from .safety_guard_service import ASSET_LABELS, check_chapter_lock_reason, is_field_locked
    if kind in CHAPTER_CONTENT_SNAPSHOT_KINDS:
        if cid <= 0: raise ValueError("快照缺少章节 ID")
        with db_session() as conn:
            crow = conn.execute("SELECT id, project_id, chapter_num, content, is_locked, outline_locked, content_locked FROM chapters WHERE id=?", (cid,)).fetchone()
            if not crow: raise ValueError("对应章节不存在")
            lock_err = check_chapter_lock_reason(crow, ["content"])
            if lock_err: raise PermissionError(lock_err)
            pid, cur_text, ch_num = pid or int(crow["project_id"] or 0), str(crow["content"] or ""), int(crow["chapter_num"] or 0)
        if cur_text.strip() and cur_text.strip() != target_text.strip():
            backup_item = save_snapshot(kind="chapter_snapshot:content", content=cur_text, title=f"恢复前备份 · 第{ch_num}章正文", trigger="恢复前备份", project_id=pid, chapter_id=cid, new_content=target_text, skip_if_duplicate=False)
        from .self_rag_service import compute_content_hash
        wc, ch_hash = compute_char_count(target_text), compute_content_hash(target_text)
        with db_session() as conn:
            conn.execute("UPDATE chapters SET content=?, word_count=?, content_hash=?, updated_at=? WHERE id=?", (target_text, wc, ch_hash, now, cid))
        return {"ok": True, "target_type": "chapter_content", "project_id": pid, "chapter_id": cid, "content": target_text, "word_count": wc, "backup_item": backup_item}
    if kind in CHAPTER_OUTLINE_SNAPSHOT_KINDS:
        if cid <= 0: raise ValueError("快照缺少章节 ID")
        with db_session() as conn:
            crow = conn.execute("SELECT id, project_id, chapter_num, outline, is_locked, outline_locked, content_locked FROM chapters WHERE id=?", (cid,)).fetchone()
            if not crow: raise ValueError("对应章节不存在")
            lock_err = check_chapter_lock_reason(crow, ["outline"])
            if lock_err: raise PermissionError(lock_err)
            pid, cur_text, ch_num = pid or int(crow["project_id"] or 0), str(crow["outline"] or ""), int(crow["chapter_num"] or 0)
        if cur_text.strip() and cur_text.strip() != target_text.strip():
            backup_item = save_snapshot(kind="chapter_snapshot:outline", content=cur_text, title=f"恢复前备份 · 第{ch_num}章细纲", trigger="恢复前备份", project_id=pid, chapter_id=cid, new_content=target_text, skip_if_duplicate=False)
        with db_session() as conn:
            conn.execute("UPDATE chapters SET outline=?, updated_at=? WHERE id=?", (target_text, now, cid))
        return {"ok": True, "target_type": "chapter_outline", "project_id": pid, "chapter_id": cid, "content": target_text, "backup_item": backup_item}
    if kind.startswith("asset_snapshot:"):
        field = kind.split(":", 1)[1].strip()
        if field not in ASSET_SNAPSHOT_FIELDS: raise ValueError(f"不支持恢复的资产类型: {field}")
        if pid <= 0: raise ValueError("快照缺少项目 ID")
        with db_session() as conn:
            prow = conn.execute(f"SELECT id, {field}, locked_fields_json FROM projects WHERE id=?", (pid,)).fetchone()
            if not prow: raise ValueError("对应小说项目不存在")
            if is_field_locked(prow["locked_fields_json"], field):
                raise PermissionError(f"「{ASSET_LABELS.get(field, field)}」已定稿锁定，禁止恢复覆盖（请先解锁）")
            cur_text = str(prow[field] or "")
        if cur_text.strip() and cur_text.strip() != target_text.strip():
            backup_item = save_snapshot(kind=f"asset_snapshot:{field}", content=cur_text, title=f"恢复前备份 · {field}", trigger="恢复前备份", project_id=pid, new_content=target_text, skip_if_duplicate=False)
        with db_session() as conn:
            conn.execute(f"UPDATE projects SET {field}=?, updated_at=? WHERE id=?", (target_text, now, pid))
        return {"ok": True, "target_type": "asset", "field": field, "project_id": pid, "content": target_text, "backup_item": backup_item}
    raise ValueError(f"该历史记录类型不支持一键恢复: {kind}")
