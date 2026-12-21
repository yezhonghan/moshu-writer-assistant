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

from datetime import datetime
import gzip
import json
from typing import Any, Dict, List

from ..database import db_session
from .object_storage_service import download_object, upload_object
from .rag_service import tokenize_zh
from .self_rag_service import compute_content_hash

CORE_OBJECT_KEY = "sync/moshu_cloud_sync.json"
RAG_OBJECT_KEY = "sync/moshu_rag_sync.json.gz"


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
        "drought_square": _build_drought_sync_bundle(),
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
    }


def apply_core_sync_payload(payload: Dict[str, Any]) -> Dict[str, int]:
    entries = payload.get("projects", [])
    if not isinstance(entries, list):
        raise ValueError("同步数据包格式无效：缺少 projects 列表")

    now = datetime.now().isoformat(timespec="seconds")
    counts = {
        "projects_count": 0,
        "chapters_count": 0,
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
    }

    with db_session() as conn:
        for entry in entries:
            p = entry.get("project") if isinstance(entry, dict) else None
            if not isinstance(p, dict) or not p.get("title"):
                continue
            title = str(p["title"])
            existing = conn.execute("SELECT id FROM projects WHERE title = ?", (title,)).fetchone()
            if existing is None:
                cur = conn.execute(
                    """
                    INSERT INTO projects (
                        title, genre, logline, outline_style, world_bible,
                        character_matrix, total_outline, volume_outlines,
                        style_fingerprint, benchmark_report_id, created_at, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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
                        str(p.get("created_at", now)),
                        str(p.get("updated_at", now)),
                    ),
                )
                pid = cur.lastrowid
            else:
                pid = existing["id"]
                conn.execute(
                    """
                    UPDATE projects
                    SET genre=?, logline=?, outline_style=?, world_bible=?,
                        character_matrix=?, total_outline=?, volume_outlines=?,
                        style_fingerprint=?, benchmark_report_id=?, updated_at=?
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
                        str(p.get("updated_at", now)),
                        pid,
                    ),
                )
            counts["projects_count"] += 1

            for c in entry.get("chapters", []):
                if not isinstance(c, dict):
                    continue
                c_num = int(c.get("chapter_num", 1))
                in_content = str(c.get("content", ""))
                in_hash = str(c.get("content_hash") or "") or compute_content_hash(in_content)
                ex_ch = conn.execute(
                    "SELECT id, content, content_hash FROM chapters WHERE project_id=? AND chapter_num=?",
                    (pid, c_num),
                ).fetchone()
                if ex_ch is None:
                    ch_cur = conn.execute(
                        """
                        INSERT INTO chapters (
                            project_id, chapter_num, title, outline, content,
                            summary, story_day, story_location, content_hash, word_count, updated_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            pid,
                            c_num,
                            str(c.get("title", f"第{c_num}章")),
                            str(c.get("outline", "")),
                            in_content,
                            str(c.get("summary", "")),
                            str(c.get("story_day", "")),
                            str(c.get("story_location", "")),
                            in_hash,
                            int(c.get("word_count", 0)),
                            str(c.get("updated_at", now)),
                        ),
                    )
                    chid = ch_cur.lastrowid
                else:
                    chid = ex_ch["id"]
                    local_content = str(ex_ch["content"] or "")
                    local_hash = str(ex_ch["content_hash"] or "") or compute_content_hash(local_content)
                    # V4.0 Conflict-Safe Sync: never silently lose divergent local edits — preserve as version snapshot!
                    if local_content.strip() and in_content.strip() and local_hash != in_hash:
                        conn.execute(
                            """
                            INSERT INTO chapter_versions (chapter_id, label, content, created_at)
                            VALUES (?, ?, ?, ?)
                            """,
                            (chid, f"[同步冲突保留 · {now}]", local_content, now),
                        )
                        counts["versions_count"] += 1
                        counts["conflicts_preserved_count"] += 1
                    conn.execute(
                        """
                        UPDATE chapters
                        SET title=?, outline=?, content=?, summary=?, story_day=?, story_location=?, content_hash=?, word_count=?, updated_at=?
                        WHERE id=?
                        """,
                        (
                            str(c.get("title", f"第{c_num}章")),
                            str(c.get("outline", "")),
                            in_content,
                            str(c.get("summary", "")),
                            str(c.get("story_day", "")),
                            str(c.get("story_location", "")),
                            in_hash,
                            int(c.get("word_count", 0)),
                            str(c.get("updated_at", now)),
                            chid,
                        ),
                    )
                counts["chapters_count"] += 1

                if isinstance(c.get("scenes"), list) and c["scenes"]:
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

            # Entities, temporal snapshots, relations, ledger
            if isinstance(entry.get("entities"), list) and entry["entities"]:
                conn.execute("DELETE FROM entity_snapshots WHERE project_id=?", (pid,))
                conn.execute("DELETE FROM entity_relations WHERE project_id=?", (pid,))
                conn.execute("DELETE FROM entities WHERE project_id=?", (pid,))
                name_to_id = {}
                for ent in entry["entities"]:
                    if not isinstance(ent, dict):
                        continue
                    ecur = conn.execute(
                        """
                        INSERT INTO entities (
                            project_id, name, aliases, category, status,
                            trigger_keywords, description, last_updated_chapter,
                            effective_chapter, updated_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            pid,
                            str(ent.get("name", "")),
                            str(ent.get("aliases", "")),
                            str(ent.get("category", "角色")),
                            str(ent.get("status", "活跃")),
                            str(ent.get("trigger_keywords", "")),
                            str(ent.get("description", "")),
                            int(ent.get("last_updated_chapter", 0)),
                            int(ent.get("effective_chapter", 0)),
                            str(ent.get("updated_at", now)),
                        ),
                    )
                    name_to_id[str(ent.get("name", ""))] = ecur.lastrowid
                for snap in entry.get("entity_snapshots", []):
                    if not isinstance(snap, dict):
                        continue
                    eid = name_to_id.get(str(snap.get("entity_name", "")))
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
                    sid = name_to_id.get(str(rel.get("source_name", "")))
                    tid = name_to_id.get(str(rel.get("target_name", "")))
                    if sid and tid:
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
                                str(rel.get("relation_type", "关联")),
                                str(rel.get("description", "")),
                                int(rel.get("effective_chapter", 0)),
                                str(rel.get("created_at", now)),
                            ),
                        )

            if isinstance(entry.get("ledger"), list) and entry["ledger"]:
                conn.execute("DELETE FROM ledger_items WHERE project_id=?", (pid,))
                for li in entry["ledger"]:
                    if not isinstance(li, dict):
                        continue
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
                            str(li.get("item_name", "")),
                            str(li.get("category", "货币资产")),
                            float(li.get("numeric_value", 0)),
                            str(li.get("unit", "")),
                            str(li.get("text_value", "")),
                            str(li.get("notes", "")),
                            str(li.get("updated_at", now)),
                        ),
                    )

            if isinstance(entry.get("ledger_transactions"), list) and entry["ledger_transactions"]:
                conn.execute("DELETE FROM ledger_transactions WHERE project_id=?", (pid,))
                for tx in entry["ledger_transactions"]:
                    if not isinstance(tx, dict) or not tx.get("item_name"):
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
                            int(tx.get("chapter_num", 0)),
                            str(tx.get("item_name", "")),
                            str(tx.get("category", "货币资产")),
                            float(tx.get("delta_value", 0)),
                            float(tx.get("balance_after", 0)),
                            str(tx.get("unit", "")),
                            str(tx.get("text_value", "")),
                            str(tx.get("reason", "")),
                            str(tx.get("created_at", now)),
                        ),
                    )

            if isinstance(entry.get("author_exemplars"), list) and entry["author_exemplars"]:
                conn.execute("DELETE FROM author_exemplars WHERE project_id=?", (pid,))
                for ae in entry["author_exemplars"]:
                    if not isinstance(ae, dict) or not str(ae.get("excerpt", "")).strip():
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
                            str(ae.get("scene_type", "global")),
                            str(ae.get("label", "")),
                            str(ae.get("excerpt", "")),
                            float(ae.get("avg_sentence_len", 0)),
                            float(ae.get("dialogue_ratio", 0)),
                            float(ae.get("action_density", 0)),
                            str(ae.get("created_at", now)),
                        ),
                    )

            if isinstance(entry.get("character_voices"), list) and entry["character_voices"]:
                conn.execute("DELETE FROM character_voices WHERE project_id=?", (pid,))
                for cv in entry["character_voices"]:
                    if not isinstance(cv, dict) or not str(cv.get("name", "")).strip():
                        continue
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
                            str(cv.get("name", "")),
                            str(cv.get("speech_pattern", "")),
                            str(cv.get("catchphrases", "")),
                            str(cv.get("taboos", "")),
                            str(cv.get("address_map_json", "{}")),
                            str(cv.get("sample_lines_json", "[]")),
                            str(cv.get("updated_at", now)),
                        ),
                    )

            if isinstance(entry.get("volume_memories"), list) and entry["volume_memories"]:
                conn.execute("DELETE FROM volume_memories WHERE project_id=?", (pid,))
                for vm in entry["volume_memories"]:
                    if not isinstance(vm, dict) or not vm.get("summary"):
                        continue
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
                            int(vm.get("volume_index", 1)),
                            int(vm.get("chapter_start", 1)),
                            int(vm.get("chapter_end", 1)),
                            str(vm.get("summary", "")),
                            str(vm.get("open_foreshadows", "")),
                            str(vm.get("updated_at", now)),
                        ),
                    )
                    counts["volume_memories_count"] += 1

        # Global trope formulas (upsert on title)
        for fm in payload.get("trope_formulas", []):
            if not isinstance(fm, dict) or not fm.get("title"):
                continue
            f_title = str(fm["title"])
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
            r_url = str(rl.get("url", ""))
            r_created = str(rl.get("created_at", now))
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
            ex_rep = conn.execute(
                "SELECT id FROM book_deconstruct_reports WHERE book_key=?",
                (bkey,),
            ).fetchone()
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
            else:
                rep_id = ex_rep["id"]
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
            if isinstance(rep.get("exemplars"), list) and rep["exemplars"]:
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
            counts["reports_count"] += 1

        # Saved board trend wind reports (deduplicated by title + created_at)
        for wr in payload.get("trend_wind_reports", []):
            if not isinstance(wr, dict) or not wr.get("title") or not wr.get("report_md"):
                continue
            w_title = str(wr["title"])
            w_created = str(wr.get("created_at", now))
            ex_wr = conn.execute(
                "SELECT id FROM trend_wind_reports WHERE title=? AND created_at=?",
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
            else:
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

    drought_bundle = payload.get("drought_square")
    if isinstance(drought_bundle, dict) and (drought_bundle.get("topics") or drought_bundle.get("history")):
        try:
            from .book_drought_service import apply_drought_cloud_payload

            apply_drought_cloud_payload(drought_bundle)
        except Exception:
            pass

    return counts


def apply_rag_sync_payload(payload: Dict[str, Any]) -> Dict[str, int]:
    entries = payload.get("rag_books", [])
    if not isinstance(entries, list):
        return {"rag_books_count": 0, "rag_chunks_count": 0}

    now = datetime.now().isoformat(timespec="seconds")
    books_count = 0
    chunks_count = 0

    with db_session() as conn:
        for entry in entries:
            b = entry.get("book") if isinstance(entry, dict) else None
            if not isinstance(b, dict) or not b.get("title"):
                continue
            title = str(b["title"])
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

    return {"rag_books_count": books_count, "rag_chunks_count": chunks_count}


def export_local_full_backup_gz() -> bytes:
    """Export all 13 business data tables (excluding settings) into a single gzip JSON backup."""
    core = build_core_sync_payload()
    rag = build_rag_sync_payload()
    bundle = {
        "app": "moshu_writer_full_data",
        "schema_version": 2,
        "exported_at": datetime.now().isoformat(timespec="seconds"),
        **core,
        "rag_books": rag["rag_books"],
    }
    raw = json.dumps(bundle, ensure_ascii=False).encode("utf-8")
    return gzip.compress(raw, compresslevel=6)


def import_local_full_backup(raw_bytes: bytes) -> Dict[str, Any]:
    """Import a local full-data backup (.json.gz or .json) without touching `settings`."""
    if not raw_bytes:
        raise ValueError("备份文件为空")
    try:
        if raw_bytes[:2] == b"\x1f\x8b":
            decoded = gzip.decompress(raw_bytes).decode("utf-8")
        else:
            decoded = raw_bytes.decode("utf-8")
        bundle = json.loads(decoded)
    except Exception as exc:
        raise ValueError(f"无法解析备份文件（请确认是有效 .json 或 .json.gz）：{exc}") from exc

    if not isinstance(bundle, dict) or "projects" not in bundle:
        raise ValueError("备份文件结构无效，缺少业务数据字段")

    core_counts = apply_core_sync_payload(bundle)
    rag_counts = apply_rag_sync_payload(bundle)
    return {"ok": True, **core_counts, **rag_counts}


async def push_all_to_object_storage(cfg: Dict[str, str]) -> Dict[str, Any]:
    core = build_core_sync_payload()
    rag = build_rag_sync_payload()

    core_bytes = json.dumps(core, ensure_ascii=False, indent=2).encode("utf-8")
    rag_bytes = gzip.compress(json.dumps(rag, ensure_ascii=False).encode("utf-8"), compresslevel=6)

    core_res = await upload_object(
        provider=cfg["obj_provider"],
        endpoint=cfg["obj_endpoint"],
        bucket=cfg["obj_bucket"],
        region=cfg["obj_region"],
        access_key=cfg["obj_access_key"],
        secret_key=cfg["obj_secret_key"],
        object_key=CORE_OBJECT_KEY,
        data=core_bytes,
        content_type="application/json; charset=utf-8",
    )
    rag_res = await upload_object(
        provider=cfg["obj_provider"],
        endpoint=cfg["obj_endpoint"],
        bucket=cfg["obj_bucket"],
        region=cfg["obj_region"],
        access_key=cfg["obj_access_key"],
        secret_key=cfg["obj_secret_key"],
        object_key=RAG_OBJECT_KEY,
        data=rag_bytes,
        content_type="application/gzip",
    )

    total_chapters = sum(len(e["chapters"]) for e in core["projects"])
    total_chunks = sum(len(e["chunks"]) for e in rag["rag_books"])
    return {
        "ok": True,
        "url": core_res["url"],
        "rag_url": rag_res["url"],
        "core_size": len(core_bytes),
        "rag_size": len(rag_bytes),
        "projects_count": len(core["projects"]),
        "chapters_count": total_chapters,
        "formulas_count": len(core["trope_formulas"]),
        "rank_lists_count": len(core["rank_lists"]),
        "reports_count": len(core["book_deconstruct_reports"]),
        "rag_books_count": len(rag["rag_books"]),
        "rag_chunks_count": total_chunks,
    }


async def _download_sync_object(cfg: Dict[str, str], object_key: str) -> bytes:
    return await download_object(
        provider=cfg["obj_provider"],
        endpoint=cfg["obj_endpoint"],
        bucket=cfg["obj_bucket"],
        region=cfg["obj_region"],
        access_key=cfg["obj_access_key"],
        secret_key=cfg["obj_secret_key"],
        object_key=object_key,
    )


async def pull_all_from_object_storage(cfg: Dict[str, str]) -> Dict[str, Any]:
    core_raw = await _download_sync_object(cfg, CORE_OBJECT_KEY)
    core_payload = json.loads(core_raw.decode("utf-8"))
    core_counts = apply_core_sync_payload(core_payload)

    rag_counts = {"rag_books_count": 0, "rag_chunks_count": 0}
    try:
        rag_raw = await _download_sync_object(cfg, RAG_OBJECT_KEY)
        rag_text = gzip.decompress(rag_raw).decode("utf-8") if rag_raw[:2] == b"\x1f\x8b" else rag_raw.decode("utf-8")
        rag_payload = json.loads(rag_text)
        rag_counts = apply_rag_sync_payload(rag_payload)
    except Exception:
        # Backward-compatible with older cloud backups that don't have RAG gzip bundle yet
        pass

    return {"ok": True, **core_counts, **rag_counts}
