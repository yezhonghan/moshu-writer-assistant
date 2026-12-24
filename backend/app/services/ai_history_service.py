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
