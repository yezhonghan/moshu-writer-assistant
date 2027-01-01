"""
Full-database cloud & local backup sync service (excludes `settings` config table).

Covers all 13 business data tables:
- Core bundle (`sync/moshu_cloud_sync.json`):
  1. projects
  2. chapters
  3. chapter_scenes
  4. chapter_versions
  5. entities (incl. effective_chapter)
  6. entity_relations
  7. ledger_items
  8. trope_formulas (upsert on title)
  9. rank_lists
  10. rank_items
  11. book_deconstruct_reports
- RAG library bundle (`sync/moshu_rag_sync.json.gz`, gzip-compressed):
  12. rag_books
  13. rag_chunks (auto-rebuilds `rag_chunks_fts` FTS5 index on pull/import)
"""

import asyncio
from datetime import datetime, timedelta
import gzip
import json
from typing import Any, Dict, Iterable, List, Optional, Tuple
from weakref import WeakKeyDictionary

from ..database import db_session
from .object_storage_service import download_object, download_object_conditional, upload_object
from .sync_codec import (
    CONTENT_TYPE_BY_CODEC,
    compute_canonical_content_hash,
    pack_payload,
    rag_shard_id,
    unpack_payload,
)
from .rag_service import tokenize_zh
from .self_rag_service import compute_content_hash

CORE_OBJECT_KEY = "sync/moshu_cloud_sync.json"
MARKET_OBJECT_KEY = "sync/moshu_market_sync.json.xz"
_HOT_TOMB_TYPES = {"project", "chapter", "trope_formula", "ai_history"}
_MKT_TOMB_TYPES = {"rank_list", "book_report", "wind_report", "competitor_watch"}
RAG_OBJECT_KEY = "sync/moshu_rag_sync.json.gz"
RAG_MANIFEST_OBJECT_KEY = "sync/rag_manifest.json.xz"
RAG_BOOK_SHARD_PREFIX = "sync/rag_books/"
RAG_LEGACY_JSON_KEY = "rag/moshu_rag_library.json"
DECONSTRUCT_CACHE_OBJECT_KEY = "sync/moshu_deconstruct_cache.json.gz"
USAGE_OBJECT_KEY = "sync/moshu_usage_sync.json.gz"
_TOMBSTONE_RETENTION_DAYS = 90
_CLOUD_SYNC_LOCKS: "WeakKeyDictionary[asyncio.AbstractEventLoop, asyncio.Lock]" = WeakKeyDictionary()


def _get_cloud_sync_lock() -> asyncio.Lock:
    loop = asyncio.get_running_loop()
    lock = _CLOUD_SYNC_LOCKS.get(loop)
    if lock is None:
        lock = asyncio.Lock()
        _CLOUD_SYNC_LOCKS[loop] = lock
    return lock


def _ensure_tombstones_table(conn: Any) -> None:
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS sync_tombstones (
            entity_type TEXT NOT NULL,
            entity_key TEXT NOT NULL,
            deleted_at TEXT NOT NULL,
            PRIMARY KEY (entity_type, entity_key)
        )
        """
    )


def record_sync_tombstone(
    conn: Any,
    entity_type: str,
    entity_key: str,
    deleted_at: Optional[str] = None,
) -> None:
    """Persist a deletion tombstone so cloud sync removes the item remotely and on other devices."""
    et = str(entity_type or "").strip()
    ek = str(entity_key or "").strip()
    if not et or not ek:
        return
    ts = _norm_ts(deleted_at) or datetime.now().isoformat(timespec="seconds")
    _ensure_tombstones_table(conn)
    conn.execute(
        """
        INSERT INTO sync_tombstones (entity_type, entity_key, deleted_at)
        VALUES (?, ?, ?)
        ON CONFLICT(entity_type, entity_key) DO UPDATE SET
            deleted_at = CASE WHEN excluded.deleted_at > sync_tombstones.deleted_at
                              THEN excluded.deleted_at ELSE sync_tombstones.deleted_at END
        """,
        (et, ek, ts),
    )


def clear_sync_tombstone(conn: Any, entity_type: str, entity_key: str) -> None:
    """Clear a local tombstone when an item with the same key is freshly recreated locally."""
    et = str(entity_type or "").strip()
    ek = str(entity_key or "").strip()
    if not et or not ek:
        return
    try:
        _ensure_tombstones_table(conn)
        conn.execute(
            "DELETE FROM sync_tombstones WHERE entity_type = ? AND entity_key = ?",
            (et, ek),
        )
    except Exception:
        pass


def load_sync_tombstones(
    conn: Any,
    entity_types: Optional[Iterable[str]] = None,
) -> List[Dict[str, str]]:
    """Return active deletion tombstones (auto-prunes records older than retention window)."""
    _ensure_tombstones_table(conn)
    cutoff = (datetime.now() - timedelta(days=_TOMBSTONE_RETENTION_DAYS)).isoformat(timespec="seconds")
    try:
        conn.execute("DELETE FROM sync_tombstones WHERE deleted_at < ?", (cutoff,))
    except Exception:
        pass
    if entity_types:
        et_list = [str(x).strip() for x in entity_types if str(x).strip()]
        if not et_list:
            return []
        ph = ",".join("?" for _ in et_list)
        rows = conn.execute(
            f"SELECT entity_type, entity_key, deleted_at FROM sync_tombstones WHERE entity_type IN ({ph}) ORDER BY deleted_at DESC LIMIT 5000",
            et_list,
        ).fetchall()
    else:
        rows = conn.execute(
            "SELECT entity_type, entity_key, deleted_at FROM sync_tombstones ORDER BY deleted_at DESC LIMIT 5000"
        ).fetchall()
    return [
        {
            "entity_type": str(r["entity_type"]),
            "entity_key": str(r["entity_key"]),
            "deleted_at": str(r["deleted_at"]),
        }
        for r in rows
    ]


def _merge_incoming_tombstones(
    conn: Any,
    raw_tombstones: Any,
    *,
    respect_local_tombstones: bool = True,
    entity_types: Optional[Iterable[str]] = None,
) -> Dict[Tuple[str, str], str]:
    """Merge incoming tombstones into SQLite and return the effective {(type, key): deleted_at} map."""
    _ensure_tombstones_table(conn)
    allowed = {str(x).strip() for x in entity_types} if entity_types else None
    incoming_map: Dict[Tuple[str, str], str] = {}
    if isinstance(raw_tombstones, list):
        for item in raw_tombstones:
            if not isinstance(item, dict):
                continue
            et = str(item.get("entity_type") or "").strip()
            ek = str(item.get("entity_key") or "").strip()
            dt = _norm_ts(item.get("deleted_at"))
            if not et or not ek or not dt:
                continue
            if allowed is not None and et not in allowed:
                continue
            record_sync_tombstone(conn, et, ek, dt)
            prev = incoming_map.get((et, ek), "")
            if dt > prev:
                incoming_map[(et, ek)] = dt

    if not respect_local_tombstones:
        return incoming_map

    eff_map: Dict[Tuple[str, str], str] = dict(incoming_map)
    for t in load_sync_tombstones(conn, entity_types=entity_types):
        k = (t["entity_type"], t["entity_key"])
        dt = _norm_ts(t["deleted_at"])
        if dt > eff_map.get(k, ""):
            eff_map[k] = dt
    return eff_map


def _is_tombstoned(
    tomb_map: Dict[Tuple[str, str], str],
    entity_type: str,
    entity_key: str,
    item_ts: Any,
) -> bool:
    """Return True if a tombstone deletes an item (deleted_at >= item_ts, or item_ts missing)."""
    del_ts = tomb_map.get((entity_type, entity_key))
    if not del_ts:
        return False
    it = _norm_ts(item_ts)
    if not it:
        return True
    return del_ts >= it


def _apply_core_tombstones_to_local_db(
    conn: Any,
    tomb_map: Dict[Tuple[str, str], str],
) -> int:
    """Delete local rows covered by active tombstones (where local updated_at/created_at <= deleted_at)."""
    deleted = 0
    for (et, ek), del_ts in tomb_map.items():
        if not del_ts:
            continue
        if et == "project":
            row = conn.execute("SELECT id, updated_at FROM projects WHERE title = ?", (ek,)).fetchone()
            if row and _is_incoming_newer_or_equal(del_ts, row["updated_at"]):
                conn.execute("DELETE FROM projects WHERE id = ?", (row["id"],))
                deleted += 1
        elif et == "chapter":
            if "::" not in ek:
                continue
            p_title, ch_num_str = ek.rsplit("::", 1)
            try:
                c_num = int(ch_num_str)
            except Exception:
                continue
            prow = conn.execute("SELECT id FROM projects WHERE title = ?", (p_title,)).fetchone()
            if prow:
                crow = conn.execute(
                    "SELECT id, updated_at FROM chapters WHERE project_id = ? AND chapter_num = ?",
                    (prow["id"], c_num),
                ).fetchone()
                if crow and _is_incoming_newer_or_equal(del_ts, crow["updated_at"]):
                    conn.execute("DELETE FROM chapters WHERE id = ?", (crow["id"],))
                    deleted += 1
        elif et == "book_report":
            row = conn.execute(
                "SELECT id, updated_at FROM book_deconstruct_reports WHERE book_key = ?",
                (ek,),
            ).fetchone()
            if row and _is_incoming_newer_or_equal(del_ts, row["updated_at"]):
                conn.execute("DELETE FROM book_deconstruct_reports WHERE id = ?", (row["id"],))
                deleted += 1
        elif et == "wind_report":
            if "||" in ek:
                w_title, w_created = ek.rsplit("||", 1)
                rows = conn.execute(
                    "SELECT id, updated_at, created_at FROM trend_wind_reports WHERE title = ? AND created_at = ?",
                    (w_title, w_created),
                ).fetchall()
            else:
                rows = conn.execute(
                    "SELECT id, updated_at, created_at FROM trend_wind_reports WHERE title = ?",
                    (ek,),
                ).fetchall()
            for r in rows:
                if _is_incoming_newer_or_equal(del_ts, r["updated_at"] or r["created_at"]):
                    conn.execute("DELETE FROM trend_wind_reports WHERE id = ?", (r["id"],))
                    deleted += 1
        elif et == "rank_list":
            if "||" in ek:
                plat, sname = ek.split("||", 1)
                rows = conn.execute(
                    "SELECT id, created_at FROM rank_lists WHERE platform = ? AND source_name = ?",
                    (plat, sname),
                ).fetchall()
            else:
                rows = conn.execute(
                    "SELECT id, created_at FROM rank_lists WHERE source_name = ?",
                    (ek,),
                ).fetchall()
            for r in rows:
                if _is_incoming_newer_or_equal(del_ts, r["created_at"]):
                    conn.execute("DELETE FROM rank_lists WHERE id = ?", (r["id"],))
                    deleted += 1
        elif et == "trope_formula":
            row = conn.execute("SELECT id, created_at FROM trope_formulas WHERE title = ?", (ek,)).fetchone()
            if row and _is_incoming_newer_or_equal(del_ts, row["created_at"]):
                conn.execute("DELETE FROM trope_formulas WHERE id = ?", (row["id"],))
                deleted += 1
        elif et == "competitor_watch":
            try:
                row = conn.execute(
                    "SELECT id, updated_at FROM competitor_watchlist WHERE book_key = ?",
                    (ek,),
                ).fetchone()
                if row and _is_incoming_newer_or_equal(del_ts, row["updated_at"]):
                    conn.execute("DELETE FROM competitor_watchlist WHERE id = ?", (row["id"],))
                    deleted += 1
            except Exception:
                pass
        elif et == "ai_history":
            try:
                row = conn.execute(
                    "SELECT id, created_at FROM ai_generation_history WHERE record_uid = ?",
                    (ek,),
                ).fetchone()
                if row and _is_incoming_newer_or_equal(del_ts, row["created_at"]):
                    conn.execute("DELETE FROM ai_generation_history WHERE id = ?", (row["id"],))
                    deleted += 1
            except Exception:
                pass
    return deleted


def _apply_rag_tombstones_to_local_db(
    conn: Any,
    tomb_map: Dict[Tuple[str, str], str],
) -> int:
    deleted = 0
    for (et, ek), del_ts in tomb_map.items():
        if et != "rag_book" or not del_ts:
            continue
        rows = conn.execute("SELECT id, created_at FROM rag_books WHERE title = ?", (ek,)).fetchall()
        for r in rows:
            if _is_incoming_newer_or_equal(del_ts, r["created_at"]):
                conn.execute("DELETE FROM rag_chunks_fts WHERE book_id = ?", (r["id"],))
                conn.execute("DELETE FROM rag_books WHERE id = ?", (r["id"],))
                deleted += 1
    return deleted


def build_core_sync_payload() -> Dict[str, Any]:
    with db_session() as conn:
        projects = [dict(r) for r in conn.execute("SELECT * FROM projects").fetchall()]
        chapters = [dict(r) for r in conn.execute("SELECT * FROM chapters").fetchall()]
        entities = [dict(r) for r in conn.execute("SELECT * FROM entities").fetchall()]
        relations = [dict(r) for r in conn.execute("SELECT * FROM entity_relations").fetchall()]
        ledger = [dict(r) for r in conn.execute("SELECT * FROM ledger_items").fetchall()]
        scenes = [dict(r) for r in conn.execute("SELECT * FROM chapter_scenes").fetchall()]
        versions = [dict(r) for r in conn.execute("SELECT * FROM chapter_versions").fetchall()]
        formulas = [dict(r) for r in conn.execute("SELECT * FROM trope_formulas").fetchall()]
        rank_lists = [dict(r) for r in conn.execute("SELECT * FROM rank_lists").fetchall()]
        rank_items = [dict(r) for r in conn.execute("SELECT * FROM rank_items").fetchall()]
        book_reports = [dict(r) for r in conn.execute("SELECT * FROM book_deconstruct_reports").fetchall()]
        wind_reports = [dict(r) for r in conn.execute("SELECT * FROM trend_wind_reports").fetchall()]
        gacha_hist = [dict(r) for r in conn.execute("SELECT * FROM gacha_history").fetchall()]
        fusion_hist = [dict(r) for r in conn.execute("SELECT * FROM fusion_history").fetchall()]
        vol_memories = [dict(r) for r in conn.execute("SELECT * FROM volume_memories").fetchall()]
        try:
            ent_snapshots = [dict(r) for r in conn.execute("SELECT * FROM entity_snapshots").fetchall()]
        except Exception:
            ent_snapshots = []
        try:
            exemplars = [dict(r) for r in conn.execute("SELECT * FROM deconstruct_exemplars").fetchall()]
        except Exception:
            exemplars = []
        try:
            author_exemplars = [dict(r) for r in conn.execute("SELECT * FROM author_exemplars").fetchall()]
        except Exception:
            author_exemplars = []
        try:
            ledger_txs = [dict(r) for r in conn.execute("SELECT * FROM ledger_transactions").fetchall()]
        except Exception:
            ledger_txs = []
        try:
            char_voices = [dict(r) for r in conn.execute("SELECT * FROM character_voices").fetchall()]
        except Exception:
            char_voices = []
        try:
            comp_watchlist = [dict(r) for r in conn.execute("SELECT * FROM competitor_watchlist ORDER BY id ASC").fetchall()]
        except Exception:
            comp_watchlist = []
        try:
            daily_briefings = [dict(r) for r in conn.execute("SELECT * FROM daily_market_briefings ORDER BY brief_date DESC LIMIT 60").fetchall()]
        except Exception:
            daily_briefings = []
        try:
            ai_gen_history = [
                dict(r)
                for r in conn.execute(
                    "SELECT * FROM ai_generation_history ORDER BY created_at DESC, id DESC LIMIT 1000"
                ).fetchall()
            ]
        except Exception:
            ai_gen_history = []
        tombstones = load_sync_tombstones(conn)

    ent_name_by_id = {e["id"]: e["name"] for e in entities}
    exemplars_by_report: Dict[int, List[Dict[str, Any]]] = {}
    for ex in exemplars:
        exemplars_by_report.setdefault(int(ex["report_id"]), []).append(ex)
    proj_entries: List[Dict[str, Any]] = []
    for p in projects:
        pid = p["id"]
        p_chapters = []
        for c in chapters:
            if c["project_id"] != pid:
                continue
            cid = c["id"]
            c_hash = str(c.get("content_hash") or "") or compute_content_hash(str(c.get("content") or ""))
            p_chapters.append(
                {
                    **c,
                    "content_hash": c_hash,
                    "scenes": [s for s in scenes if s["chapter_id"] == cid],
                    "versions": [v for v in versions if v["chapter_id"] == cid],
                }
            )
        p_rels = []
        for rel in relations:
            if rel["project_id"] == pid:
                p_rels.append(
                    {
                        **rel,
                        "source_name": ent_name_by_id.get(rel["source_id"], ""),
                        "target_name": ent_name_by_id.get(rel["target_id"], ""),
                    }
                )
        p_snaps = []
        for snap in ent_snapshots:
            if snap["project_id"] == pid:
                p_snaps.append(
                    {
                        **snap,
                        "entity_name": ent_name_by_id.get(snap["entity_id"], ""),
                    }
                )
        proj_entries.append(
            {
                "project": p,
                "chapters": p_chapters,
                "entities": [e for e in entities if e["project_id"] == pid],
                "entity_snapshots": p_snaps,
                "relations": p_rels,
                "ledger": [l for l in ledger if l["project_id"] == pid],
                "ledger_transactions": [tx for tx in ledger_txs if tx["project_id"] == pid],
                "author_exemplars": [ae for ae in author_exemplars if ae["project_id"] == pid],
                "character_voices": [cv for cv in char_voices if cv["project_id"] == pid],
                "volume_memories": [vm for vm in vol_memories if vm["project_id"] == pid],
            }
        )

    return {
        "schema_version": 4,
        "synced_at": datetime.now().isoformat(timespec="seconds"),
        "projects": proj_entries,
        "trope_formulas": formulas,
        "rank_lists": [
            {**rl, "items": [ri for ri in rank_items if ri["list_id"] == rl["id"]]}
            for rl in rank_lists
        ],
        "book_deconstruct_reports": [
            {**br, "exemplars": exemplars_by_report.get(int(br["id"]), [])}
            for br in book_reports
        ],
        "trend_wind_reports": wind_reports,
        "gacha_history": gacha_hist,
        "fusion_history": fusion_hist,
        "competitor_watchlist": comp_watchlist,
        "daily_market_briefings": daily_briefings,
        "ai_generation_history": ai_gen_history,
        "drought_square": _build_drought_sync_bundle(),
        "tombstones": tombstones,
    }


def _build_drought_sync_bundle() -> Dict[str, Any]:
    try:
        from .book_drought_service import build_drought_cloud_payload

        return build_drought_cloud_payload()
    except Exception:
        return {"topics": [], "history": []}


def build_rag_sync_payload() -> Dict[str, Any]:
    with db_session() as conn:
        books = [dict(r) for r in conn.execute("SELECT * FROM rag_books ORDER BY id ASC").fetchall()]
        chunks = [
            dict(r)
            for r in conn.execute(
                """
                SELECT id, book_id, volume_title, chapter_title, chunk_index, content,
                       summary, tags, narrative_role, dialogue_ratio, avg_sentence_len,
                       action_density, dimensions_json, tokens, char_count
                FROM rag_chunks
                ORDER BY book_id ASC, chunk_index ASC
                """
            ).fetchall()
        ]
        rag_tombstones = load_sync_tombstones(conn, entity_types=("rag_book",))

    chunks_by_book: Dict[int, List[Dict[str, Any]]] = {}
    for ch in chunks:
        chunks_by_book.setdefault(int(ch["book_id"]), []).append(ch)

    rag_entries = []
    for b in books:
        bid = int(b["id"])
        rag_entries.append(
            {
                "book": b,
                "chunks": chunks_by_book.get(bid, []),
            }
        )

    return {
        "schema_version": 2,
        "synced_at": datetime.now().isoformat(timespec="seconds"),
        "rag_books": rag_entries,
        "tombstones": rag_tombstones,
    }


def _norm_ts(raw: Any) -> str:
    """Normalize ISO-8601 timestamp strings for reliable chronological comparison."""
    s = str(raw or "").strip()
    if len(s) >= 19 and s[4:5] == "-" and s[7:8] == "-":
        return s[:19].replace(" ", "T")
    return s


def _should_replace_book_report(
    *,
    in_status: Any,
    in_chapters: Any,
    in_updated: Any,
    in_report_json: Any,
    ex_status: Any,
    ex_chapters: Any,
    ex_updated: Any,
    ex_report_json: Any,
) -> bool:
    """Protect completed / deeper deconstruction reports from being regressed by older or shallower copies."""
    in_st = str(in_status or "done").strip().lower()
    ex_st = str(ex_status or "done").strip().lower()
    in_done = in_st == "done" and bool(str(in_report_json or "").strip())
    ex_done = ex_st == "done" and bool(str(ex_report_json or "").strip())
    if ex_done and not in_done:
        return False
    if in_done and not ex_done:
        return True
    try:
        in_ch = int(in_chapters or 0)
    except Exception:
        in_ch = 0
    try:
        ex_ch = int(ex_chapters or 0)
    except Exception:
        ex_ch = 0
    if in_ch != ex_ch:
        return in_ch > ex_ch
    return _is_incoming_newer_or_equal(in_updated, ex_updated)


def _is_incoming_newer_or_equal(incoming_ts: Any, local_ts: Any) -> bool:
    inc = _norm_ts(incoming_ts)
    loc = _norm_ts(local_ts)
    if not loc:
        return True
    if not inc:
        return False
    return inc >= loc


def _insert_conflict_snapshot_dedup(
    conn: Any,
    chapter_id: int,
    label: str,
    content: str,
    created_at: str,
) -> bool:
    """Persist a conflict snapshot only if an identical snapshot content does not already exist."""
    if not content.strip():
        return False
    existing_rows = conn.execute(
        "SELECT content FROM chapter_versions WHERE chapter_id=? ORDER BY id DESC LIMIT 12",
        (chapter_id,),
    ).fetchall()
    target_hash = compute_content_hash(content)
    for row in existing_rows:
        if compute_content_hash(str(row["content"] or "")) == target_hash:
            return False
    conn.execute(
        """
        INSERT INTO chapter_versions (chapter_id, label, content, created_at)
        VALUES (?, ?, ?, ?)
        """,
        (chapter_id, label, content, created_at),
    )
    return True


def apply_core_sync_payload(
    payload: Dict[str, Any],
    *,
    respect_local_tombstones: bool = True,
) -> Dict[str, int]:
    entries = payload.get("projects", [])
    if not isinstance(entries, list):
        raise ValueError("同步数据包格式无效：缺少 projects 列表")

    now = datetime.now().isoformat(timespec="seconds")
    counts = {
        "projects_count": 0,
        "projects_skipped_count": 0,
        "chapters_count": 0,
        "chapters_unchanged_count": 0,
        "versions_count": 0,
        "formulas_count": 0,
        "rank_lists_count": 0,
        "reports_count": 0,
        "volume_memories_count": 0,
        "entity_snapshots_count": 0,
        "exemplars_count": 0,
        "conflicts_preserved_count": 0,
        "watchlist_count": 0,
        "briefings_count": 0,
        "ai_history_count": 0,
        "tombstones_deleted_count": 0,
    }

    with db_session() as conn:
        tomb_map = _merge_incoming_tombstones(
            conn,
            payload.get("tombstones"),
            respect_local_tombstones=respect_local_tombstones,
        )
        counts["tombstones_deleted_count"] += _apply_core_tombstones_to_local_db(conn, tomb_map)

        for entry in entries:
            p = entry.get("project") if isinstance(entry, dict) else None
            if not isinstance(p, dict) or not p.get("title"):
                continue
            title = str(p["title"])
            in_proj_updated = str(p.get("updated_at") or p.get("created_at") or now)
            if _is_tombstoned(tomb_map, "project", title, in_proj_updated):
                counts["projects_skipped_count"] += 1
                continue
            if (not respect_local_tombstones) or (("project", title) in tomb_map):
                clear_sync_tombstone(conn, "project", title)
            existing = conn.execute(
                """
                SELECT id, genre, logline, outline_style, world_bible, character_matrix,
                       total_outline, volume_outlines, style_fingerprint, benchmark_report_id, locked_fields_json, dirty_fields_json, updated_at
                FROM projects WHERE title = ?
                """,
                (title,),
            ).fetchone()
            if existing is None:
                cur = conn.execute(
                    """
                    INSERT INTO projects (
                        title, genre, logline, outline_style, world_bible,
                        character_matrix, total_outline, volume_outlines,
                        style_fingerprint, benchmark_report_id, locked_fields_json, dirty_fields_json, created_at, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        title,
                        str(p.get("genre", "玄幻")),
                        str(p.get("logline", "")),
                        str(p.get("outline_style", "chronicle")),
                        str(p.get("world_bible", "")),
                        str(p.get("character_matrix", "")),
                        str(p.get("total_outline", "")),
                        str(p.get("volume_outlines", "")),
                        str(p.get("style_fingerprint", "")),
                        int(p.get("benchmark_report_id") or 0),
                        str(p.get("locked_fields_json") or "[]"),
                        str(p.get("dirty_fields_json") or "{}"),
                        str(p.get("created_at", now)),
                        in_proj_updated,
                    ),
                )
                pid = cur.lastrowid
                counts["projects_count"] += 1
            else:
                pid = existing["id"]
                if _is_incoming_newer_or_equal(in_proj_updated, existing["updated_at"]):
                    conn.execute(
                        """
                        UPDATE projects
                        SET genre=?, logline=?, outline_style=?, world_bible=?,
                            character_matrix=?, total_outline=?, volume_outlines=?,
                            style_fingerprint=?, benchmark_report_id=?, locked_fields_json=?, dirty_fields_json=?, updated_at=?
                        WHERE id=?
                        """,
                        (
                            str(p.get("genre", "玄幻")),
                            str(p.get("logline", "")),
                            str(p.get("outline_style", "chronicle")),
                            str(p.get("world_bible", "")),
                            str(p.get("character_matrix", "")),
                            str(p.get("total_outline", "")),
                            str(p.get("volume_outlines", "")),
                            str(p.get("style_fingerprint", "")),
                            int(p.get("benchmark_report_id") or 0),
                            str(p.get("locked_fields_json") or "[]"),
                            str(p.get("dirty_fields_json") or "{}"),
                            in_proj_updated,
                            pid,
                        ),
                    )
                    counts["projects_count"] += 1
                else:
                    # Local project metadata is newer: preserve local fields, backfill only empty slots from remote
                    conn.execute(
                        """
                        UPDATE projects
                        SET logline=?, world_bible=?, character_matrix=?, total_outline=?,
                            volume_outlines=?, style_fingerprint=?, benchmark_report_id=?
                        WHERE id=?
                        """,
                        (
                            existing["logline"] or str(p.get("logline", "")),
                            existing["world_bible"] or str(p.get("world_bible", "")),
                            existing["character_matrix"] or str(p.get("character_matrix", "")),
                            existing["total_outline"] or str(p.get("total_outline", "")),
                            existing["volume_outlines"] or str(p.get("volume_outlines", "")),
                            existing["style_fingerprint"] or str(p.get("style_fingerprint", "")),
                            int(existing["benchmark_report_id"] or 0) or int(p.get("benchmark_report_id") or 0),
                            pid,
                        ),
                    )
                    counts["projects_skipped_count"] += 1

            for c in entry.get("chapters", []):
                if not isinstance(c, dict):
                    continue
                c_num = int(c.get("chapter_num", 1))
                in_title = str(c.get("title", f"第{c_num}章"))
                in_outline = str(c.get("outline", ""))
                in_content = str(c.get("content", ""))
                in_summary = str(c.get("summary", ""))
                in_day = str(c.get("story_day", ""))
                in_loc = str(c.get("story_location", ""))
                in_wc = int(c.get("word_count", 0))
                in_ch_updated = str(c.get("updated_at") or now)
                ch_tomb_key = f"{title}::{c_num}"
                if _is_tombstoned(tomb_map, "chapter", ch_tomb_key, in_ch_updated):
                    counts["chapters_unchanged_count"] += 1
                    continue
                if (not respect_local_tombstones) or (("chapter", ch_tomb_key) in tomb_map):
                    clear_sync_tombstone(conn, "chapter", ch_tomb_key)
                in_hash = str(c.get("content_hash") or "") or compute_content_hash(in_content)
                ex_ch = conn.execute(
                    """
                    SELECT id, title, outline, content, summary, story_day, story_location, content_hash,
                           is_locked, outline_locked, content_locked, dirty_flag, dirty_reason, dirty_source, dirty_updated_at, updated_at
                    FROM chapters WHERE project_id=? AND chapter_num=?
                    """,
                    (pid, c_num),
                ).fetchone()
                should_apply_scenes = True
                if ex_ch is None:
                    ch_cur = conn.execute(
                        """
                        INSERT INTO chapters (
                            project_id, chapter_num, title, outline, content,
                            summary, story_day, story_location, content_hash, word_count,
                            is_locked, outline_locked, content_locked, dirty_flag, dirty_reason, dirty_source, dirty_updated_at, updated_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            pid,
                            c_num,
                            in_title,
                            in_outline,
                            in_content,
                            in_summary,
                            in_day,
                            in_loc,
                            in_hash,
                            in_wc,
                            int(c.get("is_locked") or 0),
                            int(c.get("outline_locked") or 0),
                            int(c.get("content_locked") or 0),
                            int(c.get("dirty_flag") or 0),
                            str(c.get("dirty_reason") or ""),
                            str(c.get("dirty_source") or ""),
                            str(c.get("dirty_updated_at") or ""),
                            in_ch_updated,
                        ),
                    )
                    chid = ch_cur.lastrowid
                    counts["chapters_count"] += 1
                else:
                    chid = ex_ch["id"]
                    local_content = str(ex_ch["content"] or "")
                    local_hash = str(ex_ch["content_hash"] or "") or compute_content_hash(local_content)
                    same_meta = (
                        str(ex_ch["title"] or "") == in_title
                        and str(ex_ch["outline"] or "") == in_outline
                        and str(ex_ch["summary"] or "") == in_summary
                        and str(ex_ch["story_day"] or "") == in_day
                        and str(ex_ch["story_location"] or "") == in_loc
                        and int(ex_ch["is_locked"] or 0) == int(c.get("is_locked") or 0)
                        and int(ex_ch["outline_locked"] or 0) == int(c.get("outline_locked") or 0)
                        and int(ex_ch["content_locked"] or 0) == int(c.get("content_locked") or 0)
                        and int(ex_ch["dirty_flag"] or 0) == int(c.get("dirty_flag") or 0)
                        and str(ex_ch["dirty_reason"] or "") == str(c.get("dirty_reason") or "")
                        and str(ex_ch["dirty_source"] or "") == str(c.get("dirty_source") or "")
                    )
                    if local_hash == in_hash and same_meta:
                        counts["chapters_unchanged_count"] += 1
                        should_apply_scenes = False
                    elif local_content.strip() and in_content.strip() and local_hash != in_hash:
                        # Conflict-Safe Incremental Merge: keep newer edit as primary & preserve losing edit as deduped snapshot
                        if _is_incoming_newer_or_equal(in_ch_updated, ex_ch["updated_at"]):
                            if _insert_conflict_snapshot_dedup(conn, chid, f"[同步冲突保留 · {now}]", local_content, now):
                                counts["versions_count"] += 1
                                counts["conflicts_preserved_count"] += 1
                            conn.execute(
                                """
                                UPDATE chapters
                                SET title=?, outline=?, content=?, summary=?, story_day=?, story_location=?, content_hash=?, word_count=?, is_locked=?, outline_locked=?, content_locked=?, dirty_flag=?, dirty_reason=?, dirty_source=?, dirty_updated_at=?, updated_at=?
                                WHERE id=?
                                """,
                                (
                                    in_title,
                                    in_outline,
                                    in_content,
                                    in_summary,
                                    in_day,
                                    in_loc,
                                    in_hash,
                                    in_wc,
                                    int(c.get('is_locked') or 0),
                                    int(c.get('outline_locked') or 0),
                                    int(c.get('content_locked') or 0),
                                    int(c.get('dirty_flag') or 0),
                                    str(c.get('dirty_reason') or ''),
                                    str(c.get('dirty_source') or ''),
                                    str(c.get('dirty_updated_at') or ''),
                                    in_ch_updated,
                                    chid,
                                ),
                            )
                            counts["chapters_count"] += 1
                        else:
                            if _insert_conflict_snapshot_dedup(conn, chid, f"[远端冲突备份 · {now}]", in_content, now):
                                counts["versions_count"] += 1
                                counts["conflicts_preserved_count"] += 1
                            should_apply_scenes = False
                            counts["chapters_unchanged_count"] += 1
                    else:
                        if _is_incoming_newer_or_equal(in_ch_updated, ex_ch["updated_at"]) or not local_content.strip():
                            conn.execute(
                                """
                                UPDATE chapters
                                SET title=?, outline=?, content=?, summary=?, story_day=?, story_location=?, content_hash=?, word_count=?, is_locked=?, outline_locked=?, content_locked=?, dirty_flag=?, dirty_reason=?, dirty_source=?, dirty_updated_at=?, updated_at=?
                                WHERE id=?
                                """,
                                (
                                    in_title,
                                    in_outline,
                                    in_content or local_content,
                                    in_summary or str(ex_ch["summary"] or ""),
                                    in_day or str(ex_ch["story_day"] or ""),
                                    in_loc or str(ex_ch["story_location"] or ""),
                                    in_hash if in_content else local_hash,
                                    in_wc if in_content else len(local_content.replace(" ", "").replace("\n", "")),
                                    int(c.get('is_locked') or 0),
                                    int(c.get('outline_locked') or 0),
                                    int(c.get('content_locked') or 0),
                                    int(c.get('dirty_flag') or 0),
                                    str(c.get('dirty_reason') or ''),
                                    str(c.get('dirty_source') or ''),
                                    str(c.get('dirty_updated_at') or ''),
                                    in_ch_updated,
                                    chid,
                                ),
                            )
                            counts["chapters_count"] += 1
                        else:
                            should_apply_scenes = False
                            counts["chapters_unchanged_count"] += 1

                if should_apply_scenes and isinstance(c.get("scenes"), list) and c["scenes"]:
                    conn.execute("DELETE FROM chapter_scenes WHERE chapter_id=?", (chid,))
                    for sc in c["scenes"]:
                        if not isinstance(sc, dict):
                            continue
                        conn.execute(
                            """
                            INSERT INTO chapter_scenes (
                                chapter_id, scene_order, title, pov, location,
                                conflict, target_words, content, updated_at
                            )
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                            (
                                chid,
                                int(sc.get("scene_order", 1)),
                                str(sc.get("title", "")),
                                str(sc.get("pov", "主角")),
                                str(sc.get("location", "")),
                                str(sc.get("conflict", "")),
                                int(sc.get("target_words", 700)),
                                str(sc.get("content", "")),
                                str(sc.get("updated_at", now)),
                            ),
                        )

                if isinstance(c.get("versions"), list) and c["versions"]:
                    ex_vers = {
                        (r["label"], r["created_at"])
                        for r in conn.execute(
                            "SELECT label, created_at FROM chapter_versions WHERE chapter_id=?",
                            (chid,),
                        ).fetchall()
                    }
                    for ver in c["versions"]:
                        if not isinstance(ver, dict):
                            continue
                        v_label = str(ver.get("label", "自动快照"))
                        v_created = str(ver.get("created_at", now))
                        if (v_label, v_created) in ex_vers:
                            continue
                        conn.execute(
                            """
                            INSERT INTO chapter_versions (chapter_id, label, content, created_at)
                            VALUES (?, ?, ?, ?)
                            """,
                            (chid, v_label, str(ver.get("content", "")), v_created),
                        )
                        ex_vers.add((v_label, v_created))
                        counts["versions_count"] += 1

            # Non-destructive upsert for entities, temporal snapshots, relations (preserves local offline additions)
            name_to_id: Dict[str, int] = {
                str(r["name"]): int(r["id"])
                for r in conn.execute("SELECT id, name FROM entities WHERE project_id=?", (pid,)).fetchall()
            }
            if isinstance(entry.get("entities"), list) and entry["entities"]:
                for ent in entry["entities"]:
                    if not isinstance(ent, dict):
                        continue
                    ename = str(ent.get("name", "")).strip()
                    if not ename:
                        continue
                    in_ent_upd = str(ent.get("updated_at", now))
                    ex_ent = conn.execute(
                        "SELECT id, updated_at FROM entities WHERE project_id=? AND name=?",
                        (pid, ename),
                    ).fetchone()
                    if ex_ent is None:
                        ecur = conn.execute(
                            """
                            INSERT INTO entities (
                                project_id, name, aliases, category, status,
                                trigger_keywords, description, last_updated_chapter,
                                effective_chapter, is_archived, is_locked, dirty_flag, dirty_reason, dirty_source, dirty_updated_at, updated_at
                            )
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                            (
                                pid,
                                ename,
                                str(ent.get("aliases", "")),
                                str(ent.get("category", "角色")),
                                str(ent.get("status", "活跃")),
                                str(ent.get("trigger_keywords", "")),
                                str(ent.get("description", "")),
                                int(ent.get("last_updated_chapter", 0)),
                                int(ent.get("effective_chapter", 0)),
                                int(ent.get("is_archived") or 0),
                                int(ent.get("is_locked") or 0),
                                int(ent.get("dirty_flag") or 0),
                                str(ent.get("dirty_reason") or ""),
                                str(ent.get("dirty_source") or ""),
                                str(ent.get("dirty_updated_at") or ""),
                                in_ent_upd,
                            ),
                        )
                        name_to_id[ename] = int(ecur.lastrowid)
                    else:
                        name_to_id[ename] = int(ex_ent["id"])
                        if _is_incoming_newer_or_equal(in_ent_upd, ex_ent["updated_at"]):
                            conn.execute(
                                """
                                UPDATE entities
                                SET aliases=?, category=?, status=?, trigger_keywords=?, description=?,
                                    last_updated_chapter=?, effective_chapter=?, is_archived=?, is_locked=?, dirty_flag=?, dirty_reason=?, dirty_source=?, dirty_updated_at=?, updated_at=?
                                WHERE id=?
                                """,
                                (
                                    str(ent.get("aliases", "")),
                                    str(ent.get("category", "角色")),
                                    str(ent.get("status", "活跃")),
                                    str(ent.get("trigger_keywords", "")),
                                    str(ent.get("description", "")),
                                    int(ent.get("last_updated_chapter", 0)),
                                    int(ent.get("effective_chapter", 0)),
                                    int(ent.get("is_archived") or 0),
                                    int(ent.get("is_locked") or 0),
                                    int(ent.get("dirty_flag") or 0),
                                    str(ent.get("dirty_reason") or ""),
                                    str(ent.get("dirty_source") or ""),
                                    str(ent.get("dirty_updated_at") or ""),
                                    in_ent_upd,
                                    ex_ent["id"],
                                ),
                            )
                for snap in entry.get("entity_snapshots", []):
                    if not isinstance(snap, dict):
                        continue
                    eid = name_to_id.get(str(snap.get("entity_name", "")).strip())
                    if eid:
                        conn.execute(
                            """
                            INSERT INTO entity_snapshots (
                                project_id, entity_id, chapter_num, status, description, created_at
                            )
                            VALUES (?, ?, ?, ?, ?, ?)
                            ON CONFLICT(entity_id, chapter_num) DO UPDATE SET
                                status = excluded.status,
                                description = excluded.description,
                                created_at = excluded.created_at
                            """,
                            (
                                pid,
                                eid,
                                int(snap.get("chapter_num", 0)),
                                str(snap.get("status", "活跃")),
                                str(snap.get("description", "")),
                                str(snap.get("created_at", now)),
                            ),
                        )
                        counts["entity_snapshots_count"] += 1
                for rel in entry.get("relations", []):
                    if not isinstance(rel, dict):
                        continue
                    sid = name_to_id.get(str(rel.get("source_name", "")).strip())
                    tid = name_to_id.get(str(rel.get("target_name", "")).strip())
                    rtype = str(rel.get("relation_type", "关联")).strip() or "关联"
                    if sid and tid:
                        ex_rel = conn.execute(
                            """
                            SELECT id FROM entity_relations
                            WHERE project_id=? AND source_id=? AND target_id=? AND relation_type=?
                            """,
                            (pid, sid, tid, rtype),
                        ).fetchone()
                        if ex_rel is None:
                            conn.execute(
                                """
                                INSERT INTO entity_relations (
                                    project_id, source_id, target_id, relation_type,
                                    description, effective_chapter, created_at
                                )
                                VALUES (?, ?, ?, ?, ?, ?, ?)
                                """,
                                (
                                    pid,
                                    sid,
                                    tid,
                                    rtype,
                                    str(rel.get("description", "")),
                                    int(rel.get("effective_chapter", 0)),
                                    str(rel.get("created_at", now)),
                                ),
                            )
                        else:
                            conn.execute(
                                """
                                UPDATE entity_relations
                                SET description = COALESCE(NULLIF(?, ''), description),
                                    effective_chapter = MAX(effective_chapter, ?)
                                WHERE id=?
                                """,
                                (
                                    str(rel.get("description", "")),
                                    int(rel.get("effective_chapter", 0)),
                                    ex_rel["id"],
                                ),
                            )

            if isinstance(entry.get("ledger"), list) and entry["ledger"]:
                for li in entry["ledger"]:
                    if not isinstance(li, dict):
                        continue
                    iname = str(li.get("item_name", "")).strip()
                    if not iname:
                        continue
                    in_li_upd = str(li.get("updated_at", now))
                    ex_li = conn.execute(
                        "SELECT id, updated_at FROM ledger_items WHERE project_id=? AND item_name=?",
                        (pid, iname),
                    ).fetchone()
                    if ex_li is None:
                        conn.execute(
                            """
                            INSERT INTO ledger_items (
                                project_id, item_name, category, numeric_value,
                                unit, text_value, notes, updated_at
                            )
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                            (
                                pid,
                                iname,
                                str(li.get("category", "货币资产")),
                                float(li.get("numeric_value", 0)),
                                str(li.get("unit", "")),
                                str(li.get("text_value", "")),
                                str(li.get("notes", "")),
                                in_li_upd,
                            ),
                        )
                    elif _is_incoming_newer_or_equal(in_li_upd, ex_li["updated_at"]):
                        conn.execute(
                            """
                            UPDATE ledger_items
                            SET category=?, numeric_value=?, unit=?, text_value=?, notes=?, updated_at=?
                            WHERE id=?
                            """,
                            (
                                str(li.get("category", "货币资产")),
                                float(li.get("numeric_value", 0)),
                                str(li.get("unit", "")),
                                str(li.get("text_value", "")),
                                str(li.get("notes", "")),
                                in_li_upd,
                                ex_li["id"],
                            ),
                        )

            if isinstance(entry.get("ledger_transactions"), list) and entry["ledger_transactions"]:
                ex_txs = {
                    (
                        int(r["chapter_num"]),
                        str(r["item_name"]),
                        round(float(r["delta_value"]), 4),
                        round(float(r["balance_after"]), 4),
                        str(r["created_at"]),
                    )
                    for r in conn.execute(
                        """
                        SELECT chapter_num, item_name, delta_value, balance_after, created_at
                        FROM ledger_transactions WHERE project_id=?
                        """,
                        (pid,),
                    ).fetchall()
                }
                for tx in entry["ledger_transactions"]:
                    if not isinstance(tx, dict) or not tx.get("item_name"):
                        continue
                    t_ch = int(tx.get("chapter_num", 0))
                    t_name = str(tx.get("item_name", ""))
                    t_delta = float(tx.get("delta_value", 0))
                    t_bal = float(tx.get("balance_after", 0))
                    t_created = str(tx.get("created_at", now))
                    t_key = (t_ch, t_name, round(t_delta, 4), round(t_bal, 4), t_created)
                    if t_key in ex_txs:
                        continue
                    conn.execute(
                        """
                        INSERT INTO ledger_transactions (
                            project_id, chapter_num, item_name, category, delta_value,
                            balance_after, unit, text_value, reason, created_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            pid,
                            t_ch,
                            t_name,
                            str(tx.get("category", "货币资产")),
                            t_delta,
                            t_bal,
                            str(tx.get("unit", "")),
                            str(tx.get("text_value", "")),
                            str(tx.get("reason", "")),
                            t_created,
                        ),
                    )
                    ex_txs.add(t_key)

            if isinstance(entry.get("author_exemplars"), list) and entry["author_exemplars"]:
                ex_aes = {
                    (str(r["scene_type"]), str(r["excerpt"]).strip())
                    for r in conn.execute(
                        "SELECT scene_type, excerpt FROM author_exemplars WHERE project_id=?",
                        (pid,),
                    ).fetchall()
                }
                for ae in entry["author_exemplars"]:
                    if not isinstance(ae, dict) or not str(ae.get("excerpt", "")).strip():
                        continue
                    ae_scene = str(ae.get("scene_type", "global"))
                    ae_exc = str(ae.get("excerpt", "")).strip()
                    if (ae_scene, ae_exc) in ex_aes:
                        continue
                    conn.execute(
                        """
                        INSERT INTO author_exemplars (
                            project_id, scene_type, label, excerpt,
                            avg_sentence_len, dialogue_ratio, action_density, created_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            pid,
                            ae_scene,
                            str(ae.get("label", "")),
                            ae_exc,
                            float(ae.get("avg_sentence_len", 0)),
                            float(ae.get("dialogue_ratio", 0)),
                            float(ae.get("action_density", 0)),
                            str(ae.get("created_at", now)),
                        ),
                    )
                    ex_aes.add((ae_scene, ae_exc))

            if isinstance(entry.get("character_voices"), list) and entry["character_voices"]:
                for cv in entry["character_voices"]:
                    if not isinstance(cv, dict) or not str(cv.get("name", "")).strip():
                        continue
                    cv_name = str(cv.get("name", "")).strip()
                    cv_upd = str(cv.get("updated_at", now))
                    ex_cv = conn.execute(
                        "SELECT id, updated_at FROM character_voices WHERE project_id=? AND name=?",
                        (pid, cv_name),
                    ).fetchone()
                    if ex_cv is None:
                        conn.execute(
                            """
                            INSERT INTO character_voices (
                                project_id, name, speech_pattern, catchphrases, taboos,
                                address_map_json, sample_lines_json, updated_at
                            )
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                            (
                                pid,
                                cv_name,
                                str(cv.get("speech_pattern", "")),
                                str(cv.get("catchphrases", "")),
                                str(cv.get("taboos", "")),
                                str(cv.get("address_map_json", "{}")),
                                str(cv.get("sample_lines_json", "[]")),
                                cv_upd,
                            ),
                        )
                    elif _is_incoming_newer_or_equal(cv_upd, ex_cv["updated_at"]):
                        conn.execute(
                            """
                            UPDATE character_voices
                            SET speech_pattern=?, catchphrases=?, taboos=?, address_map_json=?, sample_lines_json=?, updated_at=?
                            WHERE id=?
                            """,
                            (
                                str(cv.get("speech_pattern", "")),
                                str(cv.get("catchphrases", "")),
                                str(cv.get("taboos", "")),
                                str(cv.get("address_map_json", "{}")),
                                str(cv.get("sample_lines_json", "[]")),
                                cv_upd,
                                ex_cv["id"],
                            ),
                        )

            if isinstance(entry.get("volume_memories"), list) and entry["volume_memories"]:
                for vm in entry["volume_memories"]:
                    if not isinstance(vm, dict) or not vm.get("summary"):
                        continue
                    v_idx = int(vm.get("volume_index", 1))
                    v_s = int(vm.get("chapter_start", 1))
                    v_e = int(vm.get("chapter_end", 1))
                    v_upd = str(vm.get("updated_at", now))
                    ex_vm = conn.execute(
                        """
                        SELECT id, updated_at FROM volume_memories
                        WHERE project_id=? AND volume_index=? AND chapter_start=? AND chapter_end=?
                        """,
                        (pid, v_idx, v_s, v_e),
                    ).fetchone()
                    if ex_vm is None:
                        conn.execute(
                            """
                            INSERT INTO volume_memories (
                                project_id, volume_index, chapter_start, chapter_end,
                                summary, open_foreshadows, updated_at
                            )
                            VALUES (?, ?, ?, ?, ?, ?, ?)
                            """,
                            (
                                pid,
                                v_idx,
                                v_s,
                                v_e,
                                str(vm.get("summary", "")),
                                str(vm.get("open_foreshadows", "")),
                                v_upd,
                            ),
                        )
                        counts["volume_memories_count"] += 1
                    elif _is_incoming_newer_or_equal(v_upd, ex_vm["updated_at"]):
                        conn.execute(
                            """
                            UPDATE volume_memories
                            SET summary=?, open_foreshadows=?, updated_at=?
                            WHERE id=?
                            """,
                            (
                                str(vm.get("summary", "")),
                                str(vm.get("open_foreshadows", "")),
                                v_upd,
                                ex_vm["id"],
                            ),
                        )
                        counts["volume_memories_count"] += 1

        # Global trope formulas (upsert on title)
        for fm in payload.get("trope_formulas", []):
            if not isinstance(fm, dict) or not fm.get("title"):
                continue
            f_title = str(fm["title"])
            if _is_tombstoned(tomb_map, "trope_formula", f_title, fm.get("created_at")):
                continue
            if (not respect_local_tombstones) or (("trope_formula", f_title) in tomb_map):
                clear_sync_tombstone(conn, "trope_formula", f_title)
            ex_fm = conn.execute("SELECT id FROM trope_formulas WHERE title=?", (f_title,)).fetchone()
            if ex_fm is None:
                conn.execute(
                    """
                    INSERT INTO trope_formulas (title, category, source_book, steps_md, tags, created_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                    (
                        f_title,
                        str(fm.get("category", "爽点桥段")),
                        str(fm.get("source_book", "")),
                        str(fm.get("steps_md", "")),
                        str(fm.get("tags", "[]")),
                        str(fm.get("created_at", now)),
                    ),
                )
            else:
                conn.execute(
                    """
                    UPDATE trope_formulas
                    SET category=?, source_book=?, steps_md=?, tags=?
                    WHERE id=?
                    """,
                    (
                        str(fm.get("category", "爽点桥段")),
                        str(fm.get("source_book", "")),
                        str(fm.get("steps_md", "")),
                        str(fm.get("tags", "[]")),
                        ex_fm["id"],
                    ),
                )
            counts["formulas_count"] += 1

        # Rank lists & rank items (deduplicated by source_name + url + created_at)
        for rl in payload.get("rank_lists", []):
            if not isinstance(rl, dict) or not rl.get("source_name"):
                continue
            r_name = str(rl["source_name"])
            r_url = str(rl.get("url") or rl.get("source_url") or "")
            r_plat = str(rl.get("platform", "custom"))
            r_created = str(rl.get("created_at", now))
            if _is_tombstoned(tomb_map, "rank_list", f"{r_plat}||{r_name}", r_created) or _is_tombstoned(
                tomb_map, "rank_list", r_name, r_created
            ):
                continue
            if (
                (not respect_local_tombstones)
                or (("rank_list", f"{r_plat}||{r_name}") in tomb_map)
                or (("rank_list", r_name) in tomb_map)
            ):
                clear_sync_tombstone(conn, "rank_list", f"{r_plat}||{r_name}")
                clear_sync_tombstone(conn, "rank_list", r_name)
            ex_rl = conn.execute(
                "SELECT id FROM rank_lists WHERE source_name=? AND url=? AND created_at=?",
                (r_name, r_url, r_created),
            ).fetchone()
            if ex_rl is None:
                rcur = conn.execute(
                    """
                    INSERT INTO rank_lists (
                        source_name, url, platform, top_n, status_code,
                        notice, trend_report, created_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        r_name,
                        r_url,
                        str(rl.get("platform", "custom")),
                        int(rl.get("top_n", 20)),
                        int(rl.get("status_code", 200)),
                        str(rl.get("notice", "")),
                        str(rl.get("trend_report", "")),
                        r_created,
                    ),
                )
                rl_id = rcur.lastrowid
            else:
                rl_id = ex_rl["id"]
                conn.execute(
                    """
                    UPDATE rank_lists
                    SET platform=?, top_n=?, status_code=?, notice=?, trend_report=?
                    WHERE id=?
                    """,
                    (
                        str(rl.get("platform", "custom")),
                        int(rl.get("top_n", 20)),
                        int(rl.get("status_code", 200)),
                        str(rl.get("notice", "")),
                        str(rl.get("trend_report", "")),
                        rl_id,
                    ),
                )
                conn.execute("DELETE FROM rank_items WHERE list_id=?", (rl_id,))

            for ri in rl.get("items", []):
                if not isinstance(ri, dict) or not ri.get("title"):
                    continue
                conn.execute(
                    """
                    INSERT INTO rank_items (
                        list_id, rank_num, title, author, category, synopsis,
                        book_id, book_url, cover_url, stats_text, rag_book_id,
                        chapters_analyzed, source_mode, deconstruct_report, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        rl_id,
                        int(ri.get("rank_num", 1)),
                        str(ri["title"]),
                        str(ri.get("author", "")),
                        str(ri.get("category", "")),
                        str(ri.get("synopsis", "")),
                        str(ri.get("book_id", "")),
                        str(ri.get("book_url", "")),
                        str(ri.get("cover_url", "")),
                        str(ri.get("stats_text", "")),
                        int(ri.get("rag_book_id") or 0),
                        int(ri.get("chapters_analyzed") or 0),
                        str(ri.get("source_mode", "")),
                        str(ri.get("deconstruct_report", "")),
                        str(ri.get("updated_at", now)),
                    ),
                )
            counts["rank_lists_count"] += 1

        # Unified book deconstruct reports (upsert on unique book_key)
        for rep in payload.get("book_deconstruct_reports", []):
            if not isinstance(rep, dict) or not rep.get("book_key") or not rep.get("title"):
                continue
            bkey = str(rep["book_key"])
            if _is_tombstoned(tomb_map, "book_report", bkey, rep.get("updated_at") or rep.get("created_at")):
                continue
            if (not respect_local_tombstones) or (("book_report", bkey) in tomb_map):
                clear_sync_tombstone(conn, "book_report", bkey)
            ex_rep = conn.execute(
                "SELECT id, status, chapters_analyzed, updated_at, report_json FROM book_deconstruct_reports WHERE book_key=?",
                (bkey,),
            ).fetchone()
            should_replace_exemplars = False
            if ex_rep is None:
                rep_cur = conn.execute(
                    """
                    INSERT INTO book_deconstruct_reports (
                        book_key, platform, book_id, book_url, title, author,
                        category, cover_url, synopsis, stats_text, rag_book_id,
                        status, progress, progress_detail, chapters_analyzed,
                        source_mode, report_json, error_msg, created_at, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        bkey,
                        str(rep.get("platform", "custom")),
                        str(rep.get("book_id", "")),
                        str(rep.get("book_url", "")),
                        str(rep["title"]),
                        str(rep.get("author", "")),
                        str(rep.get("category", "")),
                        str(rep.get("cover_url", "")),
                        str(rep.get("synopsis", "")),
                        str(rep.get("stats_text", "")),
                        int(rep.get("rag_book_id") or 0),
                        str(rep.get("status", "done")),
                        int(rep.get("progress") or 0),
                        str(rep.get("progress_detail", "")),
                        int(rep.get("chapters_analyzed") or 0),
                        str(rep.get("source_mode", "")),
                        str(rep.get("report_json", "")),
                        str(rep.get("error_msg", "")),
                        str(rep.get("created_at", now)),
                        str(rep.get("updated_at", now)),
                    ),
                )
                rep_id = rep_cur.lastrowid
                should_replace_exemplars = True
                counts["reports_count"] += 1
            else:
                rep_id = ex_rep["id"]
                if _should_replace_book_report(
                    in_status=rep.get("status", "done"),
                    in_chapters=rep.get("chapters_analyzed", 0),
                    in_updated=rep.get("updated_at") or rep.get("created_at") or now,
                    in_report_json=rep.get("report_json", ""),
                    ex_status=ex_rep["status"],
                    ex_chapters=ex_rep["chapters_analyzed"],
                    ex_updated=ex_rep["updated_at"],
                    ex_report_json=ex_rep["report_json"],
                ):
                    conn.execute(
                        """
                        UPDATE book_deconstruct_reports
                        SET platform=?, book_id=?, book_url=?, title=?, author=?,
                            category=?, cover_url=?, synopsis=?, stats_text=?, rag_book_id=?,
                            status=?, progress=?, progress_detail=?, chapters_analyzed=?,
                            source_mode=?, report_json=?, error_msg=?, updated_at=?
                        WHERE id=?
                        """,
                        (
                            str(rep.get("platform", "custom")),
                            str(rep.get("book_id", "")),
                            str(rep.get("book_url", "")),
                            str(rep["title"]),
                            str(rep.get("author", "")),
                            str(rep.get("category", "")),
                            str(rep.get("cover_url", "")),
                            str(rep.get("synopsis", "")),
                            str(rep.get("stats_text", "")),
                            int(rep.get("rag_book_id") or 0),
                            str(rep.get("status", "done")),
                            int(rep.get("progress") or 0),
                            str(rep.get("progress_detail", "")),
                            int(rep.get("chapters_analyzed") or 0),
                            str(rep.get("source_mode", "")),
                            str(rep.get("report_json", "")),
                            str(rep.get("error_msg", "")),
                            str(rep.get("updated_at", now)),
                            rep_id,
                        ),
                    )
                    should_replace_exemplars = True
                    counts["reports_count"] += 1
                else:
                    ex_ex_cnt = conn.execute(
                        "SELECT COUNT(*) FROM deconstruct_exemplars WHERE report_id=?",
                        (rep_id,),
                    ).fetchone()[0]
                    if ex_ex_cnt == 0:
                        should_replace_exemplars = True
            if should_replace_exemplars and isinstance(rep.get("exemplars"), list) and rep["exemplars"]:
                conn.execute("DELETE FROM deconstruct_exemplars WHERE report_id=?", (rep_id,))
                for ex in rep["exemplars"]:
                    if not isinstance(ex, dict) or not str(ex.get("excerpt", "")).strip():
                        continue
                    conn.execute(
                        """
                        INSERT INTO deconstruct_exemplars (
                            report_id, book_title, chapter_num, scene_type,
                            pattern_tag, technique_note, excerpt, created_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            rep_id,
                            str(ex.get("book_title", rep.get("title", ""))),
                            int(ex.get("chapter_num") or 1),
                            str(ex.get("scene_type", "global")),
                            str(ex.get("pattern_tag", "")),
                            str(ex.get("technique_note", "")),
                            str(ex.get("excerpt", "")),
                            str(ex.get("created_at", now)),
                        ),
                    )
                    counts["exemplars_count"] += 1

        # Saved board trend wind reports (deduplicated by title + created_at)
        for wr in payload.get("trend_wind_reports", []):
            if not isinstance(wr, dict) or not wr.get("title") or not wr.get("report_md"):
                continue
            w_title = str(wr["title"])
            w_created = str(wr.get("created_at", now))
            w_ts = wr.get("updated_at") or w_created
            if _is_tombstoned(tomb_map, "wind_report", f"{w_title}||{w_created}", w_ts) or _is_tombstoned(
                tomb_map, "wind_report", w_title, w_ts
            ):
                continue
            if (
                (not respect_local_tombstones)
                or (("wind_report", f"{w_title}||{w_created}") in tomb_map)
                or (("wind_report", w_title) in tomb_map)
            ):
                clear_sync_tombstone(conn, "wind_report", f"{w_title}||{w_created}")
                clear_sync_tombstone(conn, "wind_report", w_title)
            ex_wr = conn.execute(
                "SELECT id, updated_at, created_at FROM trend_wind_reports WHERE title=? AND created_at=?",
                (w_title, w_created),
            ).fetchone()
            if ex_wr is None:
                conn.execute(
                    """
                    INSERT INTO trend_wind_reports (
                        title, platform, category_name, source_list_id,
                        book_count, deconstructed_count, report_md, created_at, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        w_title,
                        str(wr.get("platform", "custom")),
                        str(wr.get("category_name", "")),
                        int(wr.get("source_list_id") or 0),
                        int(wr.get("book_count") or 0),
                        int(wr.get("deconstructed_count") or 0),
                        str(wr["report_md"]),
                        w_created,
                        str(wr.get("updated_at", now)),
                    ),
                )
            elif _is_incoming_newer_or_equal(w_ts, ex_wr["updated_at"] or ex_wr["created_at"]):
                conn.execute(
                    """
                    UPDATE trend_wind_reports
                    SET platform=?, category_name=?, book_count=?, deconstructed_count=?, report_md=?, updated_at=?
                    WHERE id=?
                    """,
                    (
                        str(wr.get("platform", "custom")),
                        str(wr.get("category_name", "")),
                        int(wr.get("book_count") or 0),
                        int(wr.get("deconstructed_count") or 0),
                        str(wr["report_md"]),
                        str(wr.get("updated_at", now)),
                        ex_wr["id"],
                    ),
                )

        # Gacha history (deduplicated by created_at + note)
        for gh in payload.get("gacha_history", []):
            if not isinstance(gh, dict) or not gh.get("proposals_json"):
                continue
            g_created = str(gh.get("created_at", now))
            g_note = str(gh.get("note", ""))
            ex_gh = conn.execute(
                "SELECT id FROM gacha_history WHERE created_at=? AND note=?",
                (g_created, g_note),
            ).fetchone()
            if ex_gh is None:
                conn.execute(
                    """
                    INSERT INTO gacha_history (genre, tags_json, idea, note, proposals_json, created_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                    (
                        str(gh.get("genre", "")),
                        str(gh.get("tags_json", "[]")),
                        str(gh.get("idea", "")),
                        g_note,
                        str(gh["proposals_json"]),
                        g_created,
                    ),
                )

        # Fusion history (deduplicated by created_at + note)
        for fh in payload.get("fusion_history", []):
            if not isinstance(fh, dict) or not fh.get("proposals_json"):
                continue
            f_created = str(fh.get("created_at", now))
            f_note = str(fh.get("note", ""))
            ex_fh = conn.execute(
                "SELECT id FROM fusion_history WHERE created_at=? AND note=?",
                (f_created, f_note),
            ).fetchone()
            if ex_fh is None:
                conn.execute(
                    """
                    INSERT INTO fusion_history (source_books_json, extra_focus, note, proposals_json, created_at)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    (
                        str(fh.get("source_books_json", "[]")),
                        str(fh.get("extra_focus", "")),
                        f_note,
                        str(fh["proposals_json"]),
                        f_created,
                    ),
                )

        # Competitor watchlist (merge by unique book_key, preserve best_rank & merged history)
        for cw in payload.get("competitor_watchlist", []):
            if not isinstance(cw, dict) or not cw.get("book_key") or not cw.get("title"):
                continue
            bkey = str(cw["book_key"]).strip()
            if _is_tombstoned(tomb_map, "competitor_watch", bkey, cw.get("updated_at") or cw.get("created_at")):
                continue
            if (not respect_local_tombstones) or (("competitor_watch", bkey) in tomb_map):
                clear_sync_tombstone(conn, "competitor_watch", bkey)
            ex_cw = conn.execute("SELECT * FROM competitor_watchlist WHERE book_key = ?", (bkey,)).fetchone()
            in_hist = []
            try:
                in_hist = json.loads(str(cw.get("history_json") or "[]"))
                if not isinstance(in_hist, list):
                    in_hist = []
            except Exception:
                in_hist = []
            if ex_cw is None:
                conn.execute(
                    """
                    INSERT INTO competitor_watchlist (
                        book_key, platform, book_id, book_url, title, author, category, cover_url,
                        board_name, initial_rank, best_rank, latest_rank, latest_stats,
                        latest_chapter, alert_level, alert_message, notes, history_json, created_at, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        bkey,
                        str(cw.get("platform", "fanqie")),
                        str(cw.get("book_id", "")),
                        str(cw.get("book_url", "")),
                        str(cw["title"]),
                        str(cw.get("author", "")),
                        str(cw.get("category", "")),
                        str(cw.get("cover_url", "")),
                        str(cw.get("board_name", "")),
                        int(cw.get("initial_rank") or 0),
                        int(cw.get("best_rank") or 0),
                        int(cw.get("latest_rank") or 0),
                        str(cw.get("latest_stats", "")),
                        str(cw.get("latest_chapter", "")),
                        str(cw.get("alert_level", "normal")),
                        str(cw.get("alert_message", "")),
                        str(cw.get("notes", "")),
                        json.dumps(in_hist[-40:], ensure_ascii=False),
                        str(cw.get("created_at", now)),
                        str(cw.get("updated_at", now)),
                    ),
                )
            else:
                try:
                    ex_hist = json.loads(ex_cw["history_json"] or "[]")
                    if not isinstance(ex_hist, list):
                        ex_hist = []
                except Exception:
                    ex_hist = []
                merged_map = {}
                for h in ex_hist + in_hist:
                    if isinstance(h, dict) and h.get("recorded_at"):
                        merged_map[str(h["recorded_at"])] = h
                merged_hist = [merged_map[k] for k in sorted(merged_map.keys())][-40:]
                in_best = int(cw.get("best_rank") or 0)
                ex_best = int(ex_cw["best_rank"] or 0)
                best_rank = min([x for x in (in_best, ex_best) if x > 0], default=0)
                in_upd = str(cw.get("updated_at", ""))
                ex_upd = str(ex_cw["updated_at"] or "")
                use_in = in_upd >= ex_upd
                conn.execute(
                    """
                    UPDATE competitor_watchlist
                    SET board_name = ?, best_rank = ?, latest_rank = ?, latest_stats = ?,
                        latest_chapter = ?, alert_level = ?, alert_message = ?,
                        notes = COALESCE(NULLIF(?, ''), notes),
                        history_json = ?, updated_at = ?
                    WHERE id = ?
                    """,
                    (
                        str(cw.get("board_name", "")) if use_in else str(ex_cw["board_name"] or ""),
                        best_rank,
                        int(cw.get("latest_rank") or 0) if use_in else int(ex_cw["latest_rank"] or 0),
                        str(cw.get("latest_stats", "")) if use_in else str(ex_cw["latest_stats"] or ""),
                        str(cw.get("latest_chapter", "")) if use_in else str(ex_cw["latest_chapter"] or ""),
                        str(cw.get("alert_level", "normal")) if use_in else str(ex_cw["alert_level"] or "normal"),
                        str(cw.get("alert_message", "")) if use_in else str(ex_cw["alert_message"] or ""),
                        str(cw.get("notes", "")),
                        json.dumps(merged_hist, ensure_ascii=False),
                        max(in_upd, ex_upd) or now,
                        ex_cw["id"],
                    ),
                )
            counts["watchlist_count"] += 1

        # Daily market briefings (merge by unique brief_date, prefer llm_enhanced or newer)
        for br in payload.get("daily_market_briefings", []):
            if not isinstance(br, dict) or not br.get("brief_date") or not br.get("report_md"):
                continue
            bdate = str(br["brief_date"]).strip()
            ex_br = conn.execute("SELECT * FROM daily_market_briefings WHERE brief_date = ?", (bdate,)).fetchone()
            if ex_br is None:
                conn.execute(
                    """
                    INSERT INTO daily_market_briefings (brief_date, title, summary_json, report_md, mode, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        bdate,
                        str(br.get("title", f"网文主编晨报 · {bdate}")),
                        str(br.get("summary_json", "{}")),
                        str(br["report_md"]),
                        str(br.get("mode", "deterministic")),
                        str(br.get("created_at", now)),
                        str(br.get("updated_at", now)),
                    ),
                )
            else:
                in_mode = str(br.get("mode", "deterministic"))
                ex_mode = str(ex_br["mode"] or "deterministic")
                in_upd = str(br.get("updated_at", ""))
                ex_upd = str(ex_br["updated_at"] or "")
                should_replace = (in_mode == "llm_enhanced" and ex_mode != "llm_enhanced") or (
                    in_mode == ex_mode and in_upd >= ex_upd
                )
                if should_replace:
                    conn.execute(
                        """
                        UPDATE daily_market_briefings
                        SET title = ?, summary_json = ?, report_md = ?, mode = ?, updated_at = ?
                        WHERE id = ?
                        """,
                        (
                            str(br.get("title", ex_br["title"])),
                            str(br.get("summary_json", "{}")),
                            str(br["report_md"]),
                            in_mode,
                            in_upd or now,
                            ex_br["id"],
                        ),
                    )
            counts["briefings_count"] += 1

        # Durable AI generation history (world_audit, golden_3, packaging, director_report, close_loop, beats, etc.)
        raw_ai_hist = payload.get("ai_generation_history", [])
        if isinstance(raw_ai_hist, list) and raw_ai_hist:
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
            proj_id_by_title = {
                str(r["title"]): int(r["id"])
                for r in conn.execute("SELECT id, title FROM projects").fetchall()
            }
            ch_id_by_key = {
                (int(r["project_id"]), int(r["chapter_num"])): int(r["id"])
                for r in conn.execute("SELECT id, project_id, chapter_num FROM chapters").fetchall()
            }
            for ah in raw_ai_hist:
                if not isinstance(ah, dict):
                    continue
                ruid = str(ah.get("record_uid") or "").strip()
                kind = str(ah.get("kind") or "").strip()
                content = str(ah.get("content") or "")
                if not ruid or not kind or not content.strip():
                    continue
                created_at = str(ah.get("created_at") or now)
                if _is_tombstoned(tomb_map, "ai_history", ruid, created_at):
                    continue
                if (not respect_local_tombstones) or (("ai_history", ruid) in tomb_map):
                    clear_sync_tombstone(conn, "ai_history", ruid)
                p_title = str(ah.get("project_title") or "").strip()
                c_num = int(ah.get("chapter_num") or 0)
                resolved_pid = proj_id_by_title.get(p_title, 0) if p_title else 0
                resolved_cid = ch_id_by_key.get((resolved_pid, c_num), 0) if (resolved_pid and c_num > 0) else 0
                ex_ah = conn.execute(
                    "SELECT id, created_at FROM ai_generation_history WHERE record_uid = ?",
                    (ruid,),
                ).fetchone()
                if ex_ah is None:
                    conn.execute(
                        """
                        INSERT INTO ai_generation_history (
                            record_uid, project_id, project_title, chapter_id, chapter_num,
                            kind, title, content, meta_json, created_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            ruid,
                            resolved_pid,
                            p_title,
                            resolved_cid,
                            c_num,
                            kind,
                            str(ah.get("title") or "")[:160],
                            content,
                            str(ah.get("meta_json") or "{}"),
                            created_at,
                        ),
                    )
                    counts["ai_history_count"] += 1
                elif _is_incoming_newer_or_equal(created_at, ex_ah["created_at"]):
                    conn.execute(
                        """
                        UPDATE ai_generation_history
                        SET project_id = CASE WHEN ? > 0 THEN ? ELSE project_id END,
                            project_title = COALESCE(NULLIF(?, ''), project_title),
                            chapter_id = CASE WHEN ? > 0 THEN ? ELSE chapter_id END,
                            chapter_num = CASE WHEN ? > 0 THEN ? ELSE chapter_num END,
                            title = ?, content = ?, meta_json = ?, created_at = ?
                        WHERE id = ?
                        """,
                        (
                            resolved_pid,
                            resolved_pid,
                            p_title,
                            resolved_cid,
                            resolved_cid,
                            c_num,
                            c_num,
                            str(ah.get("title") or "")[:160],
                            content,
                            str(ah.get("meta_json") or "{}"),
                            created_at,
                            ex_ah["id"],
                        ),
                    )
                    counts["ai_history_count"] += 1

    drought_bundle = payload.get("drought_square")
    if isinstance(drought_bundle, dict) and (drought_bundle.get("topics") or drought_bundle.get("history")):
        try:
            from .book_drought_service import apply_drought_cloud_payload

            apply_drought_cloud_payload(drought_bundle)
        except Exception:
            pass

    return counts


def apply_rag_sync_payload(
    payload: Dict[str, Any],
    *,
    respect_local_tombstones: bool = True,
) -> Dict[str, int]:
    entries = payload.get("rag_books", [])
    if not isinstance(entries, list):
        return {"rag_books_count": 0, "rag_chunks_count": 0, "rag_deleted_count": 0}

    now = datetime.now().isoformat(timespec="seconds")
    books_count = 0
    chunks_count = 0
    deleted_count = 0

    with db_session() as conn:
        tomb_map = _merge_incoming_tombstones(
            conn,
            payload.get("tombstones"),
            respect_local_tombstones=respect_local_tombstones,
            entity_types=("rag_book",),
        )
        deleted_count = _apply_rag_tombstones_to_local_db(conn, tomb_map)

        for entry in entries:
            b = entry.get("book") if isinstance(entry, dict) else None
            if not isinstance(b, dict) or not b.get("title"):
                continue
            title = str(b["title"])
            if _is_tombstoned(tomb_map, "rag_book", title, b.get("created_at")):
                continue
            if (not respect_local_tombstones) or (("rag_book", title) in tomb_map):
                clear_sync_tombstone(conn, "rag_book", title)
            fhash = str(b.get("file_hash", ""))
            existing = None
            if fhash:
                existing = conn.execute("SELECT id FROM rag_books WHERE file_hash = ?", (fhash,)).fetchone()
            if existing is None:
                existing = conn.execute("SELECT id FROM rag_books WHERE title = ?", (title,)).fetchone()

            if existing is None:
                cur = conn.execute(
                    """
                    INSERT INTO rag_books (
                        title, author, file_name, file_hash, total_chunks,
                        total_chars, deep_analyzed_chunks, auto_tagged,
                        book_report, created_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        title,
                        str(b.get("author", "")),
                        str(b.get("file_name", "")),
                        fhash,
                        int(b.get("total_chunks") or 0),
                        int(b.get("total_chars") or 0),
                        int(b.get("deep_analyzed_chunks") or 0),
                        int(b.get("auto_tagged") or 0),
                        str(b.get("book_report", "")),
                        str(b.get("created_at", now)),
                    ),
                )
                bid = int(cur.lastrowid)
            else:
                bid = int(existing["id"])
                conn.execute(
                    """
                    UPDATE rag_books
                    SET author=?, file_name=?, file_hash=?, total_chunks=?,
                        total_chars=?, deep_analyzed_chunks=?, auto_tagged=?, book_report=?
                    WHERE id=?
                    """,
                    (
                        str(b.get("author", "")),
                        str(b.get("file_name", "")),
                        fhash,
                        int(b.get("total_chunks") or 0),
                        int(b.get("total_chars") or 0),
                        int(b.get("deep_analyzed_chunks") or 0),
                        int(b.get("auto_tagged") or 0),
                        str(b.get("book_report", "")),
                        bid,
                    ),
                )
                conn.execute("DELETE FROM rag_chunks_fts WHERE book_id=?", (bid,))
                conn.execute("DELETE FROM rag_chunks WHERE book_id=?", (bid,))

            books_count += 1
            for ch in entry.get("chunks", []):
                if not isinstance(ch, dict):
                    continue
                content = str(ch.get("content", ""))
                vol_title = str(ch.get("volume_title", ""))
                ch_title = str(ch.get("chapter_title", ""))
                summary = str(ch.get("summary", ""))
                tags_raw = str(ch.get("tags", "[]"))
                n_role = str(ch.get("narrative_role", ""))
                tok = str(ch.get("tokens", "")) or tokenize_zh(content)
                ccur = conn.execute(
                    """
                    INSERT INTO rag_chunks (
                        book_id, volume_title, chapter_title, chunk_index, content,
                        summary, tags, narrative_role, dialogue_ratio, avg_sentence_len,
                        action_density, dimensions_json, tokens, char_count
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        bid,
                        vol_title,
                        ch_title,
                        int(ch.get("chunk_index") or 0),
                        content,
                        summary,
                        tags_raw,
                        n_role,
                        float(ch.get("dialogue_ratio") or 0.0),
                        float(ch.get("avg_sentence_len") or 0.0),
                        float(ch.get("action_density") or 0.0),
                        str(ch.get("dimensions_json", "{}")),
                        tok,
                        int(ch.get("char_count") or len(content)),
                    ),
                )
                meta_text = f"{vol_title} {ch_title} {n_role} {summary} {tags_raw}"
                conn.execute(
                    "INSERT INTO rag_chunks_fts (chunk_id, book_id, tokens, meta_tokens) VALUES (?, ?, ?, ?)",
                    (ccur.lastrowid, bid, tok, tokenize_zh(meta_text)),
                )
                chunks_count += 1

    return {
        "rag_books_count": books_count,
        "rag_chunks_count": chunks_count,
        "rag_deleted_count": deleted_count,
    }


def build_deconstruct_cache_sync_payload() -> Dict[str, Any]:
    """Build compressed sync bundle for scraped deconstruction chapters, book reviews & paragraph comments."""
    with db_session() as conn:
        try:
            chapters = [
                dict(r)
                for r in conn.execute(
                    """
                    SELECT book_key, chapter_num, chapter_id, title, content, char_count, source_mode, created_at
                    FROM deconstruct_chapters
                    ORDER BY book_key ASC, chapter_num ASC
                    """
                ).fetchall()
            ]
        except Exception:
            chapters = []
        try:
            reviews = [
                dict(r)
                for r in conn.execute(
                    """
                    SELECT book_key, platform, review_id, author, rating, likes, sentiment, title, content, created_at
                    FROM book_reviews
                    ORDER BY book_key ASC, likes DESC
                    """
                ).fetchall()
            ]
        except Exception:
            reviews = []
        try:
            para_comments = [
                dict(r)
                for r in conn.execute(
                    """
                    SELECT book_key, chapter_num, chapter_id, para_index, segment_id,
                           comment_count, top_comments_json, sentiment, updated_at
                    FROM chapter_paragraph_comments
                    ORDER BY book_key ASC, chapter_num ASC, para_index ASC
                    """
                ).fetchall()
            ]
        except Exception:
            para_comments = []
    return {
        "schema_version": 1,
        "synced_at": datetime.now().isoformat(timespec="seconds"),
        "deconstruct_chapters": chapters,
        "book_reviews": reviews,
        "chapter_paragraph_comments": para_comments,
    }


def apply_deconstruct_cache_sync_payload(payload: Dict[str, Any]) -> Dict[str, int]:
    """Merge scraped deconstruction chapters, book reviews & paragraph comments into SQLite."""
    now = datetime.now().isoformat(timespec="seconds")
    counts = {
        "deconstruct_chapters_count": 0,
        "book_reviews_count": 0,
        "para_comments_count": 0,
    }
    if not isinstance(payload, dict):
        return counts

    with db_session() as conn:
        rep_id_by_key = {
            str(r["book_key"]): int(r["id"])
            for r in conn.execute("SELECT id, book_key FROM book_deconstruct_reports").fetchall()
        }
        for ch in payload.get("deconstruct_chapters", []) or []:
            if not isinstance(ch, dict):
                continue
            bkey = str(ch.get("book_key") or "").strip()
            content = str(ch.get("content") or "")
            if not bkey or not content.strip():
                continue
            ch_num = int(ch.get("chapter_num") or 1)
            rep_id = rep_id_by_key.get(bkey, 0)
            ex = conn.execute(
                "SELECT id, char_count, created_at FROM deconstruct_chapters WHERE book_key = ? AND chapter_num = ?",
                (bkey, ch_num),
            ).fetchone()
            in_cc = int(ch.get("char_count") or len(content))
            if ex is None:
                conn.execute(
                    """
                    INSERT INTO deconstruct_chapters (
                        book_key, report_id, chapter_num, chapter_id, title, content, char_count, source_mode, created_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        bkey,
                        rep_id,
                        ch_num,
                        str(ch.get("chapter_id") or ""),
                        str(ch.get("title") or ""),
                        content,
                        in_cc,
                        str(ch.get("source_mode") or ""),
                        str(ch.get("created_at") or now),
                    ),
                )
                counts["deconstruct_chapters_count"] += 1
            elif in_cc > int(ex["char_count"] or 0) or _is_incoming_newer_or_equal(ch.get("created_at"), ex["created_at"]):
                conn.execute(
                    """
                    UPDATE deconstruct_chapters
                    SET report_id = CASE WHEN ? > 0 THEN ? ELSE report_id END,
                        chapter_id = COALESCE(NULLIF(?, ''), chapter_id),
                        title = COALESCE(NULLIF(?, ''), title),
                        content = ?, char_count = ?,
                        source_mode = COALESCE(NULLIF(?, ''), source_mode),
                        created_at = ?
                    WHERE id = ?
                    """,
                    (
                        rep_id,
                        rep_id,
                        str(ch.get("chapter_id") or ""),
                        str(ch.get("title") or ""),
                        content,
                        in_cc,
                        str(ch.get("source_mode") or ""),
                        str(ch.get("created_at") or now),
                        ex["id"],
                    ),
                )
                counts["deconstruct_chapters_count"] += 1

        for rv in payload.get("book_reviews", []) or []:
            if not isinstance(rv, dict):
                continue
            bkey = str(rv.get("book_key") or "").strip()
            rid = str(rv.get("review_id") or "").strip()
            content = str(rv.get("content") or "")
            if not bkey or not rid or not content.strip():
                continue
            ex = conn.execute(
                "SELECT id, likes FROM book_reviews WHERE book_key = ? AND review_id = ?",
                (bkey, rid),
            ).fetchone()
            in_likes = int(rv.get("likes") or 0)
            if ex is None:
                conn.execute(
                    """
                    INSERT INTO book_reviews (
                        book_key, platform, review_id, author, rating, likes, sentiment, title, content, created_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        bkey,
                        str(rv.get("platform") or "custom"),
                        rid,
                        str(rv.get("author") or ""),
                        float(rv.get("rating") or 0.0),
                        in_likes,
                        str(rv.get("sentiment") or "neutral"),
                        str(rv.get("title") or ""),
                        content,
                        str(rv.get("created_at") or now),
                    ),
                )
                counts["book_reviews_count"] += 1
            elif in_likes >= int(ex["likes"] or 0):
                conn.execute(
                    """
                    UPDATE book_reviews
                    SET likes = ?, sentiment = ?, title = COALESCE(NULLIF(?, ''), title), content = ?
                    WHERE id = ?
                    """,
                    (
                        in_likes,
                        str(rv.get("sentiment") or "neutral"),
                        str(rv.get("title") or ""),
                        content,
                        ex["id"],
                    ),
                )
                counts["book_reviews_count"] += 1

        for pc in payload.get("chapter_paragraph_comments", []) or []:
            if not isinstance(pc, dict):
                continue
            bkey = str(pc.get("book_key") or "").strip()
            if not bkey:
                continue
            ch_num = int(pc.get("chapter_num") or 1)
            p_idx = int(pc.get("para_index") or 0)
            in_upd = str(pc.get("updated_at") or now)
            in_cnt = int(pc.get("comment_count") or 0)
            ex = conn.execute(
                "SELECT id, comment_count, updated_at FROM chapter_paragraph_comments WHERE book_key = ? AND chapter_num = ? AND para_index = ?",
                (bkey, ch_num, p_idx),
            ).fetchone()
            if ex is None:
                conn.execute(
                    """
                    INSERT INTO chapter_paragraph_comments (
                        book_key, chapter_num, chapter_id, para_index, segment_id,
                        comment_count, top_comments_json, sentiment, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        bkey,
                        ch_num,
                        str(pc.get("chapter_id") or ""),
                        p_idx,
                        int(pc.get("segment_id") or 0),
                        in_cnt,
                        str(pc.get("top_comments_json") or "[]"),
                        str(pc.get("sentiment") or "neutral"),
                        in_upd,
                    ),
                )
                counts["para_comments_count"] += 1
            elif in_cnt > int(ex["comment_count"] or 0) or _is_incoming_newer_or_equal(in_upd, ex["updated_at"]):
                conn.execute(
                    """
                    UPDATE chapter_paragraph_comments
                    SET chapter_id = COALESCE(NULLIF(?, ''), chapter_id),
                        segment_id = CASE WHEN ? > 0 THEN ? ELSE segment_id END,
                        comment_count = ?, top_comments_json = ?, sentiment = ?, updated_at = ?
                    WHERE id = ?
                    """,
                    (
                        str(pc.get("chapter_id") or ""),
                        int(pc.get("segment_id") or 0),
                        int(pc.get("segment_id") or 0),
                        in_cnt,
                        str(pc.get("top_comments_json") or "[]"),
                        str(pc.get("sentiment") or "neutral"),
                        in_upd,
                        ex["id"],
                    ),
                )
                counts["para_comments_count"] += 1

    return counts


def build_llm_usage_sync_payload(limit: int = 20000) -> Dict[str, Any]:
    """Build lightweight gzip sync bundle for AI usage & cost logs (`llm_usage_logs`)."""
    with db_session() as conn:
        try:
            rows = [
                dict(r)
                for r in conn.execute(
                    """
                    SELECT tier, model, call_type, scene, scene_label, scene_category, scene_detail,
                           latency_ms, prompt_tokens, completion_tokens, cached_tokens,
                           cache_creation_tokens, reasoning_tokens, total_tokens,
                           usage_estimated, raw_usage_json, ok, error_msg, created_at
                    FROM llm_usage_logs
                    ORDER BY created_at DESC, id DESC
                    LIMIT ?
                    """,
                    (max(100, min(50000, int(limit))),),
                ).fetchall()
            ]
        except Exception:
            rows = []
    return {
        "schema_version": 1,
        "synced_at": datetime.now().isoformat(timespec="seconds"),
        "llm_usage_logs": rows,
    }


def apply_llm_usage_sync_payload(payload: Dict[str, Any]) -> Dict[str, int]:
    """Merge AI usage logs from cloud without duplicating existing local entries."""
    logs = payload.get("llm_usage_logs", []) if isinstance(payload, dict) else []
    if not isinstance(logs, list) or not logs:
        return {"usage_logs_added": 0}
    added = 0
    with db_session() as conn:
        existing_sigs = {
            (
                str(r["created_at"] or ""),
                str(r["scene"] or ""),
                str(r["model"] or ""),
                int(r["prompt_tokens"] or 0),
                int(r["completion_tokens"] or 0),
                int(r["latency_ms"] or 0),
            )
            for r in conn.execute(
                "SELECT created_at, scene, model, prompt_tokens, completion_tokens, latency_ms FROM llm_usage_logs"
            ).fetchall()
        }
        for item in logs:
            if not isinstance(item, dict):
                continue
            created_at = str(item.get("created_at") or "").strip()
            if not created_at:
                continue
            sig = (
                created_at,
                str(item.get("scene") or ""),
                str(item.get("model") or ""),
                int(item.get("prompt_tokens") or 0),
                int(item.get("completion_tokens") or 0),
                int(item.get("latency_ms") or 0),
            )
            if sig in existing_sigs:
                continue
            existing_sigs.add(sig)
            conn.execute(
                """
                INSERT INTO llm_usage_logs (
                    tier, model, call_type, scene, scene_label, scene_category, scene_detail,
                    latency_ms, prompt_tokens, completion_tokens, cached_tokens,
                    cache_creation_tokens, reasoning_tokens, total_tokens,
                    usage_estimated, raw_usage_json, ok, error_msg, created_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    str(item.get("tier") or "writer"),
                    str(item.get("model") or ""),
                    str(item.get("call_type") or "chat"),
                    str(item.get("scene") or ""),
                    str(item.get("scene_label") or ""),
                    str(item.get("scene_category") or ""),
                    str(item.get("scene_detail") or ""),
                    int(item.get("latency_ms") or 0),
                    int(item.get("prompt_tokens") or 0),
                    int(item.get("completion_tokens") or 0),
                    int(item.get("cached_tokens") or 0),
                    int(item.get("cache_creation_tokens") or 0),
                    int(item.get("reasoning_tokens") or 0),
                    int(item.get("total_tokens") or 0),
                    int(item.get("usage_estimated") or 0),
                    str(item.get("raw_usage_json") or ""),
                    int(item.get("ok") if item.get("ok") is not None else 1),
                    str(item.get("error_msg") or ""),
                    created_at,
                ),
            )
            added += 1
    return {"usage_logs_added": added}


def _sync_scope_key(cfg: Dict[str, str]) -> str:
    prov = str(cfg.get("obj_provider") or "s3").strip().lower()
    ep = str(cfg.get("obj_endpoint") or "").strip().rstrip("/").lower()
    bkt = str(cfg.get("obj_bucket") or "").strip()
    return f"{prov}|{ep}|{bkt}"

def _ensure_sync_cache_table(conn: Any) -> None:
    conn.execute("CREATE TABLE IF NOT EXISTS cloud_sync_cache (scope_key TEXT NOT NULL, object_key TEXT NOT NULL, etag TEXT DEFAULT '', payload_sha256 TEXT DEFAULT '', compressed_size INTEGER DEFAULT 0, updated_at TEXT NOT NULL, PRIMARY KEY (scope_key, object_key))")

def _get_sync_cache(scope_key: str, object_key: str) -> Optional[Dict[str, Any]]:
    try:
        with db_session() as conn:
            _ensure_sync_cache_table(conn)
            row = conn.execute("SELECT etag, payload_sha256, compressed_size, updated_at FROM cloud_sync_cache WHERE scope_key=? AND object_key=?", (scope_key, object_key)).fetchone()
            return dict(row) if row else None
    except Exception:
        return None

def _upsert_sync_cache(scope_key: str, object_key: str, *, etag: Optional[str] = None, payload_sha256: Optional[str] = None, compressed_size: Optional[int] = None) -> None:
    now = datetime.now().isoformat(timespec="seconds")
    try:
        with db_session() as conn:
            _ensure_sync_cache_table(conn)
            ex = conn.execute("SELECT etag, payload_sha256, compressed_size FROM cloud_sync_cache WHERE scope_key=? AND object_key=?", (scope_key, object_key)).fetchone()
            eff_etag = (str(etag).strip() if etag is not None else (str(ex["etag"]) if ex else ""))
            eff_sha = (str(payload_sha256).strip() if payload_sha256 is not None else (str(ex["payload_sha256"]) if ex else ""))
            eff_sz = (int(compressed_size) if compressed_size is not None else (int(ex["compressed_size"] or 0) if ex else 0))
            conn.execute("INSERT INTO cloud_sync_cache (scope_key, object_key, etag, payload_sha256, compressed_size, updated_at) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(scope_key, object_key) DO UPDATE SET etag=excluded.etag, payload_sha256=excluded.payload_sha256, compressed_size=excluded.compressed_size, updated_at=excluded.updated_at", (scope_key, object_key, eff_etag, eff_sha, eff_sz, now))
    except Exception:
        pass

def export_local_full_backup_gz() -> bytes:
    core = build_core_sync_payload()
    rag = build_rag_sync_payload()
    dec_cache = build_deconstruct_cache_sync_payload()
    usage = build_llm_usage_sync_payload()
    bundle = {"app": "moshu_writer_full_data", "schema_version": 4, "exported_at": datetime.now().isoformat(timespec="seconds"), **core, "rag_books": rag["rag_books"], "deconstruct_chapters": dec_cache["deconstruct_chapters"], "book_reviews": dec_cache["book_reviews"], "chapter_paragraph_comments": dec_cache["chapter_paragraph_comments"], "llm_usage_logs": usage["llm_usage_logs"]}
    data, _, _ = pack_payload(bundle, codec="gzip", slim=True)
    return data

def import_local_full_backup(raw_bytes: bytes) -> Dict[str, Any]:
    if not raw_bytes:
        raise ValueError("备份文件为空")
    try:
        bundle = unpack_payload(raw_bytes)
    except Exception as exc:
        raise ValueError(f"无法解析备份文件（请确认是有效 .json / .gz / .xz / .bz2）：{exc}") from exc
    if not isinstance(bundle, dict) or "projects" not in bundle:
        raise ValueError("备份文件结构无效，缺少业务数据字段")
    core_counts = apply_core_sync_payload(bundle, respect_local_tombstones=False)
    rag_counts = apply_rag_sync_payload(bundle, respect_local_tombstones=False)
    cache_counts = apply_deconstruct_cache_sync_payload(bundle)
    usage_counts = apply_llm_usage_sync_payload(bundle)
    return {"ok": True, **core_counts, **rag_counts, **cache_counts, **usage_counts}

async def _upload_packed_if_changed(cfg: Dict[str, str], object_key: str, payload: Dict[str, Any], *, codec: str = "xz", preset: int = 6, force: bool = False) -> Dict[str, Any]:
    data, content_sha, raw_len = pack_payload(payload, codec=codec, preset=preset, slim=True)
    scope = _sync_scope_key(cfg)
    cached = _get_sync_cache(scope, object_key)
    if (not force) and cached and cached.get("payload_sha256") == content_sha:
        return {"ok": True, "skipped": True, "url": "", "key": object_key, "size": int(cached.get("compressed_size") or len(data)), "raw_size": raw_len, "etag": str(cached.get("etag") or ""), "sha256": content_sha}
    res = await upload_object(provider=cfg["obj_provider"], endpoint=cfg["obj_endpoint"], bucket=cfg["obj_bucket"], region=cfg["obj_region"], access_key=cfg["obj_access_key"], secret_key=cfg["obj_secret_key"], object_key=object_key, data=data, content_type=CONTENT_TYPE_BY_CODEC.get(codec, "application/octet-stream"))
    etag = str(res.get("etag") or "").strip()
    _upsert_sync_cache(scope, object_key, etag=etag, payload_sha256=content_sha, compressed_size=len(data))
    return {"ok": True, "skipped": False, "url": str(res.get("url") or ""), "key": object_key, "size": len(data), "raw_size": raw_len, "etag": etag, "sha256": content_sha}

async def _download_sync_object(cfg: Dict[str, str], object_key: str) -> bytes:
    return await download_object(provider=cfg["obj_provider"], endpoint=cfg["obj_endpoint"], bucket=cfg["obj_bucket"], region=cfg["obj_region"], access_key=cfg["obj_access_key"], secret_key=cfg["obj_secret_key"], object_key=object_key)

async def _download_conditional_object(cfg: Dict[str, str], object_key: str, *, force: bool = False) -> Dict[str, Any]:
    scope = _sync_scope_key(cfg)
    cached = _get_sync_cache(scope, object_key)
    etag_req = "" if force else str((cached or {}).get("etag") or "").strip()
    res = await download_object_conditional(provider=cfg["obj_provider"], endpoint=cfg["obj_endpoint"], bucket=cfg["obj_bucket"], region=cfg["obj_region"], access_key=cfg["obj_access_key"], secret_key=cfg["obj_secret_key"], object_key=object_key, if_none_match=etag_req)
    if res.get("not_modified"):
        return {"not_modified": True, "data": b"", "etag": str(res.get("etag") or etag_req)}
    data = bytes(res.get("data") or b"")
    new_etag = str(res.get("etag") or "").strip()
    return {"not_modified": False, "data": data, "etag": new_etag}

async def _push_rag_unlocked(cfg: Dict[str, str], *, force: bool = False) -> Dict[str, Any]:
    scope = _sync_scope_key(cfg)
    remote_manifest: Optional[Dict[str, Any]] = None
    try:
        m_res = await download_object_conditional(provider=cfg["obj_provider"], endpoint=cfg["obj_endpoint"], bucket=cfg["obj_bucket"], region=cfg["obj_region"], access_key=cfg["obj_access_key"], secret_key=cfg["obj_secret_key"], object_key=RAG_MANIFEST_OBJECT_KEY, if_none_match="")
        if m_res.get("data"):
            remote_manifest = unpack_payload(bytes(m_res["data"]))
    except Exception as exc:
        if not _is_cloud_object_missing_error(exc):
            raise
        remote_manifest = None
    with db_session() as conn:
        tomb_map = _merge_incoming_tombstones(conn, (remote_manifest or {}).get("tombstones"), respect_local_tombstones=True, entity_types=("rag_book",))
        _apply_rag_tombstones_to_local_db(conn, tomb_map)
    rag = build_rag_sync_payload()
    remote_books = (remote_manifest or {}).get("books") if isinstance((remote_manifest or {}).get("books"), dict) else {}
    manifest_books: Dict[str, Dict[str, Any]] = {}
    shards_uploaded = 0
    shards_skipped = 0
    rag_compressed_total = 0
    rag_raw_total = 0
    local_sids: set = set()
    for entry in rag["rag_books"]:
        b = entry["book"]
        title = str(b.get("title") or "").strip()
        if not title:
            continue
        sid = rag_shard_id(title)
        local_sids.add(sid)
        shard_key = f"{RAG_BOOK_SHARD_PREFIX}{sid}.xz"
        shard_payload = {"schema_version": 2, "book": b, "chunks": entry.get("chunks") or []}
        shard_bytes, shard_sha, shard_raw = pack_payload(shard_payload, codec="xz", preset=6, slim=True)
        rag_raw_total += shard_raw
        rem_meta = remote_books.get(sid) if isinstance(remote_books.get(sid), dict) else None
        cached = _get_sync_cache(scope, shard_key)
        same_remote = bool(rem_meta and str(rem_meta.get("shard_sha256") or "") == shard_sha)
        same_cache = bool(cached and str(cached.get("payload_sha256") or "") == shard_sha)
        if (not force) and (same_remote or (remote_manifest is not None and same_cache)):
            shards_skipped += 1
            rag_compressed_total += int((rem_meta or {}).get("compressed_size") or len(shard_bytes))
        else:
            up_res = await upload_object(provider=cfg["obj_provider"], endpoint=cfg["obj_endpoint"], bucket=cfg["obj_bucket"], region=cfg["obj_region"], access_key=cfg["obj_access_key"], secret_key=cfg["obj_secret_key"], object_key=shard_key, data=shard_bytes, content_type=CONTENT_TYPE_BY_CODEC["xz"])
            _upsert_sync_cache(scope, shard_key, etag=str(up_res.get("etag") or ""), payload_sha256=shard_sha, compressed_size=len(shard_bytes))
            shards_uploaded += 1
            rag_compressed_total += len(shard_bytes)
        manifest_books[sid] = {"title": title, "author": str(b.get("author") or ""), "file_hash": str(b.get("file_hash") or ""), "total_chunks": len(entry.get("chunks") or []), "total_chars": int(b.get("total_chars") or 0), "shard_key": shard_key, "shard_sha256": shard_sha, "compressed_size": len(shard_bytes), "created_at": str(b.get("created_at") or "")}
    for sid, rmeta in remote_books.items():
        if sid in local_sids or not isinstance(rmeta, dict):
            continue
        rtitle = str(rmeta.get("title") or "").strip()
        if rtitle and not _is_tombstoned(tomb_map, "rag_book", rtitle, rmeta.get("created_at")):
            manifest_books[sid] = rmeta
    manifest_payload = {"schema_version": 2, "synced_at": datetime.now().isoformat(timespec="seconds"), "books": manifest_books, "tombstones": rag["tombstones"]}
    m_up = await _upload_packed_if_changed(cfg, RAG_MANIFEST_OBJECT_KEY, manifest_payload, codec="xz", preset=6, force=force)
    total_chunks = sum(len(e["chunks"]) for e in rag["rag_books"])
    return {"rag_url": m_up["url"], "rag_size": rag_compressed_total + m_up["size"], "rag_raw_size": rag_raw_total + m_up["raw_size"], "rag_books_count": len(rag["rag_books"]), "rag_chunks_count": total_chunks, "rag_shards_uploaded": shards_uploaded, "rag_shards_skipped": shards_skipped, "rag_manifest_skipped": m_up["skipped"]}

async def _pull_rag_unlocked(cfg: Dict[str, str], *, force: bool = False) -> Dict[str, Any]:
    scope = _sync_scope_key(cfg)
    counts = {"rag_books_count": 0, "rag_chunks_count": 0, "rag_deleted_count": 0, "rag_not_modified": False, "rag_shards_downloaded": 0, "rag_shards_skipped": 0}
    try:
        m_res = await _download_conditional_object(cfg, RAG_MANIFEST_OBJECT_KEY, force=force)
    except Exception as exc:
        if _is_cloud_object_missing_error(exc):
            for legacy_key in (RAG_OBJECT_KEY, RAG_LEGACY_JSON_KEY):
                try:
                    l_res = await _download_conditional_object(cfg, legacy_key, force=force)
                    if l_res.get("not_modified"):
                        counts["rag_not_modified"] = True
                        return counts
                    if l_res.get("data"):
                        parsed = unpack_payload(bytes(l_res["data"]))
                        if "rag_books" not in parsed and isinstance(parsed.get("books"), list):
                            parsed["rag_books"] = parsed["books"]
                        counts.update(apply_rag_sync_payload(parsed))
                        _upsert_sync_cache(scope, legacy_key, etag=str(l_res.get("etag") or ""), payload_sha256=compute_canonical_content_hash(parsed), compressed_size=len(bytes(l_res["data"])))
                        return counts
                except Exception:
                    continue
            return counts
        raise
    if m_res.get("not_modified"):
        counts["rag_not_modified"] = True
        return counts
    manifest = unpack_payload(bytes(m_res["data"]))
    with db_session() as conn:
        tomb_map = _merge_incoming_tombstones(conn, manifest.get("tombstones"), respect_local_tombstones=True, entity_types=("rag_book",))
        counts["rag_deleted_count"] += _apply_rag_tombstones_to_local_db(conn, tomb_map)
        existing_titles = {str(r["title"]) for r in conn.execute("SELECT title FROM rag_books").fetchall()}
    books_map = manifest.get("books") if isinstance(manifest.get("books"), dict) else {}
    for sid, meta in books_map.items():
        if not isinstance(meta, dict):
            continue
        title = str(meta.get("title") or "").strip()
        if not title or _is_tombstoned(tomb_map, "rag_book", title, meta.get("created_at")):
            continue
        shard_key = str(meta.get("shard_key") or f"{RAG_BOOK_SHARD_PREFIX}{sid}.xz")
        rem_sha = str(meta.get("shard_sha256") or "").strip()
        cached = _get_sync_cache(scope, shard_key)
        if (not force) and title in existing_titles and rem_sha and cached and cached.get("payload_sha256") == rem_sha:
            counts["rag_shards_skipped"] += 1
            continue
        s_res = await _download_conditional_object(cfg, shard_key, force=force or (title not in existing_titles))
        if s_res.get("not_modified"):
            counts["rag_shards_skipped"] += 1
            continue
        shard_obj = unpack_payload(bytes(s_res["data"]))
        entry = shard_obj if ("book" in shard_obj) else {"book": shard_obj, "chunks": shard_obj.get("chunks") or []}
        res = apply_rag_sync_payload({"rag_books": [entry], "tombstones": []})
        counts["rag_books_count"] += res["rag_books_count"]
        counts["rag_chunks_count"] += res["rag_chunks_count"]
        counts["rag_shards_downloaded"] += 1
        _upsert_sync_cache(scope, shard_key, etag=str(s_res.get("etag") or ""), payload_sha256=rem_sha or compute_canonical_content_hash(shard_obj), compressed_size=len(bytes(s_res["data"])))
    _upsert_sync_cache(scope, RAG_MANIFEST_OBJECT_KEY, etag=str(m_res.get("etag") or ""), payload_sha256=compute_canonical_content_hash(manifest), compressed_size=len(bytes(m_res["data"])))
    return counts

async def push_rag_to_object_storage(cfg: Dict[str, str], *, force: bool = False) -> Dict[str, Any]:
    async with _get_cloud_sync_lock():
        return await _push_rag_unlocked(cfg, force=force)

async def pull_rag_from_object_storage(cfg: Dict[str, str], *, force: bool = False) -> Dict[str, Any]:
    async with _get_cloud_sync_lock():
        return await _pull_rag_unlocked(cfg, force=force)

def split_core_hot_and_market(full_core: Dict[str, Any]) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    tombs = [t for t in (full_core.get("tombstones") or []) if isinstance(t, dict)]
    ts = full_core.get("synced_at") or datetime.now().isoformat(timespec="seconds")
    sv = int(full_core.get("schema_version") or 4)
    hot = {"schema_version": sv, "market_split": True, "synced_at": ts, "projects": full_core.get("projects") or [], "trope_formulas": full_core.get("trope_formulas") or [], "gacha_history": full_core.get("gacha_history") or [], "fusion_history": full_core.get("fusion_history") or [], "ai_generation_history": full_core.get("ai_generation_history") or [], "tombstones": [t for t in tombs if str(t.get("entity_type") or "") in _HOT_TOMB_TYPES]}
    mkt = {"schema_version": sv, "synced_at": ts, "projects": [], "rank_lists": full_core.get("rank_lists") or [], "book_deconstruct_reports": full_core.get("book_deconstruct_reports") or [], "trend_wind_reports": full_core.get("trend_wind_reports") or [], "competitor_watchlist": full_core.get("competitor_watchlist") or [], "daily_market_briefings": full_core.get("daily_market_briefings") or [], "drought_square": full_core.get("drought_square") or {"topics": [], "history": []}, "tombstones": [t for t in tombs if str(t.get("entity_type") or "") in _MKT_TOMB_TYPES]}
    return hot, mkt

async def _push_all_unlocked(cfg: Dict[str, str], *, force: bool = False) -> Dict[str, Any]:
    core = build_core_sync_payload()
    hot_c, mkt_c = split_core_hot_and_market(core)
    dec_cache = build_deconstruct_cache_sync_payload()
    usage = build_llm_usage_sync_payload()
    core_res, mkt_res, rag_res, dec_res, usage_res = await asyncio.gather(_upload_packed_if_changed(cfg, CORE_OBJECT_KEY, hot_c, codec="xz", preset=6, force=force), _upload_packed_if_changed(cfg, MARKET_OBJECT_KEY, mkt_c, codec="xz", preset=6, force=force), _push_rag_unlocked(cfg, force=force), _upload_packed_if_changed(cfg, DECONSTRUCT_CACHE_OBJECT_KEY, dec_cache, codec="xz", preset=6, force=force), _upload_packed_if_changed(cfg, USAGE_OBJECT_KEY, usage, codec="xz", preset=6, force=force))
    tc = sum(len(e["chapters"]) for e in core["projects"])
    return {"ok": True, "codec": "xz", "market_split": True, "url": core_res["url"], "market_url": mkt_res["url"], "rag_url": rag_res["rag_url"], "deconstruct_cache_url": dec_res["url"], "usage_url": usage_res["url"], "core_size": core_res["size"], "market_size": mkt_res["size"], "rag_size": rag_res["rag_size"], "deconstruct_cache_size": dec_res["size"], "usage_size": usage_res["size"], "total_compressed_size": core_res["size"]+mkt_res["size"]+rag_res["rag_size"]+dec_res["size"]+usage_res["size"], "total_raw_size": core_res["raw_size"]+mkt_res["raw_size"]+rag_res["rag_raw_size"]+dec_res["raw_size"]+usage_res["raw_size"], "core_skipped": core_res["skipped"], "market_skipped": mkt_res["skipped"], "dec_skipped": dec_res["skipped"], "usage_skipped": usage_res["skipped"], "rag_shards_uploaded": rag_res["rag_shards_uploaded"], "rag_shards_skipped": rag_res["rag_shards_skipped"], "projects_count": len(core["projects"]), "chapters_count": tc, "formulas_count": len(core["trope_formulas"]), "rank_lists_count": len(core["rank_lists"]), "reports_count": len(core["book_deconstruct_reports"]), "ai_history_count": len(core.get("ai_generation_history") or []), "rag_books_count": rag_res["rag_books_count"], "rag_chunks_count": rag_res["rag_chunks_count"], "deconstruct_chapters_count": len(dec_cache["deconstruct_chapters"]), "book_reviews_count": len(dec_cache["book_reviews"]), "para_comments_count": len(dec_cache["chapter_paragraph_comments"]), "usage_logs_count": len(usage["llm_usage_logs"]), "tombstones_count": len(core.get("tombstones") or [])}

async def push_all_to_object_storage(cfg: Dict[str, str], *, force: bool = False) -> Dict[str, Any]:
    async with _get_cloud_sync_lock(): return await _push_all_unlocked(cfg, force=force)

async def _pull_all_unlocked(cfg: Dict[str, str], *, force: bool = False) -> Dict[str, Any]:
    core_res = await _download_conditional_object(cfg, CORE_OBJECT_KEY, force=force)
    if core_res.get("not_modified"): core_counts = {"projects_count": 0, "projects_skipped_count": 0, "chapters_count": 0, "chapters_unchanged_count": 0, "versions_count": 0, "formulas_count": 0, "rank_lists_count": 0, "reports_count": 0, "volume_memories_count": 0, "entity_snapshots_count": 0, "exemplars_count": 0, "conflicts_preserved_count": 0, "watchlist_count": 0, "briefings_count": 0, "ai_history_count": 0, "tombstones_deleted_count": 0, "core_not_modified": True}
    else:
        cp = unpack_payload(bytes(core_res["data"])); core_counts = apply_core_sync_payload(cp); core_counts["core_not_modified"] = False
        _upsert_sync_cache(_sync_scope_key(cfg), CORE_OBJECT_KEY, etag=str(core_res.get("etag") or ""), payload_sha256=compute_canonical_content_hash(cp), compressed_size=len(bytes(core_res["data"])))
    cache_counts = {"deconstruct_chapters_count": 0, "book_reviews_count": 0, "para_comments_count": 0, "dec_not_modified": False}
    usage_counts = {"usage_logs_added": 0, "usage_not_modified": False}
    mkt_nm = False
    async def _opt(k: str) -> Optional[Dict[str, Any]]:
        try: return await _download_conditional_object(cfg, k, force=force)
        except Exception: return None
    mkt_res, rag_counts, dec_res, usage_res = await asyncio.gather(_opt(MARKET_OBJECT_KEY), _pull_rag_unlocked(cfg, force=force), _opt(DECONSTRUCT_CACHE_OBJECT_KEY), _opt(USAGE_OBJECT_KEY))
    if mkt_res:
        if mkt_res.get("not_modified"): mkt_nm = True
        elif mkt_res.get("data"):
            try:
                mo = unpack_payload(bytes(mkt_res["data"])); mo.setdefault("projects", []); mc = apply_core_sync_payload(mo)
                for mk in ("rank_lists_count", "reports_count", "exemplars_count", "watchlist_count", "briefings_count", "tombstones_deleted_count"): core_counts[mk] = int(core_counts.get(mk, 0)) + int(mc.get(mk, 0))
                _upsert_sync_cache(_sync_scope_key(cfg), MARKET_OBJECT_KEY, etag=str(mkt_res.get("etag") or ""), payload_sha256=compute_canonical_content_hash(mo), compressed_size=len(bytes(mkt_res["data"])))
            except Exception: pass
    if dec_res:
        if dec_res.get("not_modified"): cache_counts["dec_not_modified"] = True
        elif dec_res.get("data"):
            try:
                do = unpack_payload(bytes(dec_res["data"])); cache_counts.update(apply_deconstruct_cache_sync_payload(do))
                _upsert_sync_cache(_sync_scope_key(cfg), DECONSTRUCT_CACHE_OBJECT_KEY, etag=str(dec_res.get("etag") or ""), payload_sha256=compute_canonical_content_hash(do), compressed_size=len(bytes(dec_res["data"])))
            except Exception: pass
    if usage_res:
        if usage_res.get("not_modified"): usage_counts["usage_not_modified"] = True
        elif usage_res.get("data"):
            try:
                uo = unpack_payload(bytes(usage_res["data"])); usage_counts.update(apply_llm_usage_sync_payload(uo))
                _upsert_sync_cache(_sync_scope_key(cfg), USAGE_OBJECT_KEY, etag=str(usage_res.get("etag") or ""), payload_sha256=compute_canonical_content_hash(uo), compressed_size=len(bytes(usage_res["data"])))
            except Exception: pass
    return {"ok": True, "market_not_modified": mkt_nm, **core_counts, **rag_counts, **cache_counts, **usage_counts}

async def pull_all_from_object_storage(cfg: Dict[str, str], *, force: bool = False) -> Dict[str, Any]:
    async with _get_cloud_sync_lock(): return await _pull_all_unlocked(cfg, force=force)


def is_object_storage_configured(cfg: Dict[str, str]) -> bool:
    """Return True when S3 / OSS / R2 / Supabase Storage credentials are complete."""
    if not isinstance(cfg, dict):
        return False
    provider = str(cfg.get("obj_provider") or "s3").strip().lower()
    endpoint = str(cfg.get("obj_endpoint") or "").strip()
    bucket = str(cfg.get("obj_bucket") or "").strip()
    access = str(cfg.get("obj_access_key") or "").strip()
    secret = str(cfg.get("obj_secret_key") or "").strip()
    if not endpoint or not bucket or not access:
        return False
    if provider != "supabase_storage" and not secret:
        return False
    return True


def is_auto_cloud_sync_enabled(cfg: Dict[str, str]) -> bool:
    raw = str(cfg.get("auto_cloud_sync", "true") or "true").strip().lower()
    return raw not in ("false", "0", "no", "off")


def _is_cloud_object_missing_error(exc: Exception) -> bool:
    """Return True only when the remote sync object does not exist yet (HTTP 404 / NoSuchKey)."""
    low = str(exc or "").lower()
    return any(
        tok in low
        for tok in (
            "(404)",
            " 404",
            "nosuchkey",
            "not_found",
            "object not found",
            "the specified key does not exist",
        )
    )


async def auto_pull_from_cloud_on_startup(timeout_sec: float = 15.0) -> Dict[str, Any]:
    """If cloud object storage is configured & auto-sync enabled, silently pull & merge in background."""
    import logging
    import sys

    if "unittest" in sys.modules or "pytest" in sys.modules:
        return {"skipped": True, "reason": "test_env"}
    from .llm_service import load_settings

    cfg = load_settings(bypass_cache=True)
    if not is_object_storage_configured(cfg) or not is_auto_cloud_sync_enabled(cfg):
        return {"skipped": True, "reason": "not_configured"}

    logger = logging.getLogger(__name__)
    try:
        async with _get_cloud_sync_lock():
            res = await asyncio.wait_for(_pull_all_unlocked(cfg), timeout=timeout_sec)
        logger.info("Startup background cloud sync pull completed: %s", res)
        return {"ok": True, **res}
    except asyncio.CancelledError:
        return {"skipped": True, "reason": "cancelled"}
    except Exception as exc:
        logger.warning("Startup background cloud sync pull skipped/failed (continuing offline): %s", exc)
        return {"ok": False, "error": str(exc)}


async def auto_push_to_cloud_on_shutdown(timeout_sec: float = 18.0) -> Dict[str, Any]:
    """If cloud object storage is configured & auto-sync enabled, pull-merge (applying tombstones) then push.

    Pre-pull prevents a stale/offline desktop session from overwriting newer cloud changes made on mobile
    or another machine, while local tombstones ensure deleted items are pruned from cloud on push.
    """
    import logging
    import sys

    if "unittest" in sys.modules or "pytest" in sys.modules:
        return {"skipped": True, "reason": "test_env"}
    from .llm_service import load_settings

    cfg = load_settings(bypass_cache=True)
    if not is_object_storage_configured(cfg) or not is_auto_cloud_sync_enabled(cfg):
        return {"skipped": True, "reason": "not_configured"}

    logger = logging.getLogger(__name__)
    async with _get_cloud_sync_lock():
        pull_budget = min(8.0, max(3.0, timeout_sec * 0.45))
        try:
            await asyncio.wait_for(_pull_all_unlocked(cfg), timeout=pull_budget)
        except asyncio.CancelledError:
            logger.info("Shutdown auto cloud sync pre-pull cancelled during exit")
            return {"skipped": True, "reason": "cancelled"}
        except Exception as pull_exc:
            if not _is_cloud_object_missing_error(pull_exc):
                detail = f"{type(pull_exc).__name__}: {pull_exc}" if str(pull_exc) else f"{repr(pull_exc)} (timeout={pull_budget:.1f}s)" if isinstance(pull_exc, (TimeoutError, asyncio.TimeoutError)) else repr(pull_exc)
                logger.warning(
                    "Shutdown auto cloud sync aborted because pre-pull failed (protecting cloud from overwrite): %s",
                    detail,
                )
                return {"ok": False, "skipped_push": True, "error": detail}

        push_budget = max(5.0, timeout_sec - pull_budget)
        try:
            res = await asyncio.wait_for(_push_all_unlocked(cfg), timeout=push_budget)
            logger.info("Shutdown auto cloud sync push completed: %s", res)
            return {"ok": True, **res}
        except asyncio.CancelledError:
            logger.info("Shutdown auto cloud sync push cancelled during exit")
            return {"skipped": True, "reason": "cancelled"}
        except Exception as exc:
            detail = f"{type(exc).__name__}: {exc}" if str(exc) else f"{repr(exc)} (timeout={push_budget:.1f}s)" if isinstance(exc, (TimeoutError, asyncio.TimeoutError)) else repr(exc)
            logger.warning("Shutdown auto cloud sync push failed: %s", detail)
            return {"ok": False, "error": detail}

