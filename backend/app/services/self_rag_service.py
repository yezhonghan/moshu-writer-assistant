"""V4.0 Self-Book Full-Text RAG, Context Budget Compiler, Full-Book Find/Replace & Deterministic Ledger Helpers.

Provides:
1. `reindex_chapter_chunks`: Auto-indexes the author's own chapters into `project_chunks` + `project_chunks_fts`.
2. `search_self_book`: Timeline-isolated BM25 retrieval across the author's own earlier chapters (`< max_chapter_num`)。
   时间线隔离不变量：只召回 chapter_num 严格小于当前正在写的章号的切片，未来章节与本章正文永不进入上下文。
3. `compile_beat_context_budget`: Deduplicates & compiles high-SNR prompt context within an optimal token budget
   to eliminate Lost-in-the-Middle instruction dilution during beat-by-beat Director Craft.
4. `find_and_replace_across_project`: Atomic full-book search & replace across chapters, assets, and optionally entities.
5. `apply_ledger_transaction`: Deterministic ledger delta accounting with overdraft alerts.
6. `format_for_platform`: Commercial webnovel platform formatting (Qidian / Fanqie / Feilu).
"""

from datetime import datetime
import hashlib
import json
import re
from typing import Any, Dict, List, Optional, Tuple
import jieba

from ..database import db_session
from .rag_service import analyze_chunk_local, chunk_chapter_text, tokenize_zh


def compute_content_hash(content: str) -> str:
    clean = (content or "").replace("\r\n", "\n").strip()
    if not clean:
        return ""
    return hashlib.sha256(clean.encode("utf-8")).hexdigest()[:16]


def reindex_chapter_chunks(
    project_id: int,
    chapter_id: int,
    chapter_num: int,
    chapter_title: str,
    content: str,
) -> int:
    """Slice and index one authored chapter into `project_chunks` + `project_chunks_fts`."""
    now = datetime.now().isoformat(timespec="seconds")
    clean = (content or "").strip()
    chunks = (
        chunk_chapter_text("", chapter_title or f"第{chapter_num}章", clean, target_min=360, target_max=650, overlap_chars=80)
        if clean
        else []
    )
    with db_session() as conn:
        old_ids = [
            int(r["id"])
            for r in conn.execute(
                "SELECT id FROM project_chunks WHERE chapter_id = ?", (chapter_id,)
            ).fetchall()
        ]
        if old_ids:
            placeholders = ",".join("?" for _ in old_ids)
            conn.execute(f"DELETE FROM project_chunks_fts WHERE chunk_id IN ({placeholders})", old_ids)
        conn.execute("DELETE FROM project_chunks WHERE chapter_id = ?", (chapter_id,))

        inserted = 0
        for idx, ch in enumerate(chunks):
            body = ch["content"]
            tok = tokenize_zh(f"{chapter_title} {body}")
            cur = conn.execute(
                """
                INSERT INTO project_chunks
                    (project_id, chapter_id, chapter_num, chapter_title, chunk_index, content, tokens, char_count, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    project_id,
                    chapter_id,
                    int(chapter_num),
                    chapter_title or f"第{chapter_num}章",
                    idx,
                    body,
                    tok,
                    len(body),
                    now,
                ),
            )
            cid = int(cur.lastrowid)
            conn.execute(
                "INSERT INTO project_chunks_fts (chunk_id, project_id, chapter_num, tokens) VALUES (?, ?, ?, ?)",
                (cid, project_id, int(chapter_num), tok),
            )
            inserted += 1
    return inserted


def ensure_project_self_indexed(project_id: int) -> int:
    """Lazy-index any authored chapters that haven't been indexed into `project_chunks` yet."""
    with db_session() as conn:
        missing = conn.execute(
            """
            SELECT c.id, c.chapter_num, c.title, c.content
            FROM chapters c
            LEFT JOIN (SELECT DISTINCT chapter_id FROM project_chunks WHERE project_id = ?) p
              ON c.id = p.chapter_id
            WHERE c.project_id = ? AND TRIM(COALESCE(c.content, '')) != '' AND p.chapter_id IS NULL
            ORDER BY c.chapter_num ASC
            """,
            (project_id, project_id),
        ).fetchall()
    total = 0
    for r in missing:
        total += reindex_chapter_chunks(
            project_id, int(r["id"]), int(r["chapter_num"]), str(r["title"] or ""), str(r["content"] or "")
        )
    return total


def search_self_book(
    project_id: int,
    query: str,
    max_chapter_num: Optional[int] = None,
    top_k: int = 4,
) -> List[Dict[str, Any]]:
    """BM25 full-text recall across the author's own earlier chapters (strictly `< max_chapter_num` when provided).

    P2-6 时间线隔离：max_chapter_num 应传当前正在写的章号。SQL 使用严格小于号，保证只召回更早章节的切片，
    未来章节（chapter_num >= max_chapter_num）绝不会被召回，避免正文创作时提前泄露未写剧情。
    若调用方不传 max_chapter_num 则无章号过滤，写作链路必须始终传入该参数。
    """
    q = (query or "").strip()
    if not q or project_id <= 0:
        return []
    ensure_project_self_indexed(project_id)

    sanitize_re = re.compile(r'["\'\*\:\-\(\)\^\.\[\]\{\}\\\/]+')
    terms: List[str] = []
    seen = set()
    for w in jieba.cut_for_search(q[:500]):
        t = sanitize_re.sub("", w).strip()
        if len(t) >= 2 and t not in seen:
            seen.add(t)
            terms.append(t)
    if not terms and len(q) >= 2:
        t0 = sanitize_re.sub("", q[:20]).strip()
        if t0:
            terms.append(t0)
    if not terms:
        return []

    fts_q = " OR ".join(f'"{t}"' for t in terms[:16])
    sql = """
        SELECT pc.id, pc.chapter_id, pc.chapter_num, pc.chapter_title, pc.chunk_index, pc.content, pc.char_count,
               bm25(project_chunks_fts, 0.0, 0.0, 0.0, 1.0) AS rank
        FROM project_chunks_fts
        JOIN project_chunks pc ON pc.id = project_chunks_fts.chunk_id
        WHERE project_chunks_fts MATCH ? AND project_chunks_fts.project_id = ?
    """
    params: List[Any] = [fts_q, project_id]
    if max_chapter_num is not None:
        # 严格小于：仅召回已写完的更早章节，杜绝未来章节内容泄漏。
        sql += " AND pc.chapter_num < ?"
        params.append(int(max_chapter_num))
    sql += " ORDER BY rank ASC LIMIT ?"
    params.append(max(1, min(20, top_k * 3)))

    try:
        with db_session() as conn:
            rows = conn.execute(sql, params).fetchall()
    except Exception:
        return []

    # Deduplicate by chapter (keep best chunk per chapter for diversity)
    results: List[Dict[str, Any]] = []
    seen_ch = set()
    for r in rows:
        ch_n = int(r["chapter_num"])
        if ch_n in seen_ch and len(rows) > top_k:
            continue
        seen_ch.add(ch_n)
        body = str(r["content"] or "")
        hit_terms = [t for t in terms if t in body][:4]
        results.append(
            {
                "id": int(r["id"]),
                "chapter_id": int(r["chapter_id"]),
                "chapter_num": ch_n,
                "chapter_title": str(r["chapter_title"] or f"第{ch_n}章"),
                "chunk_index": int(r["chunk_index"]),
                "content": body,
                "char_count": int(r["char_count"] or len(body)),
                "matched_terms": hit_terms,
                "score": round(abs(float(r["rank"] or 0.0)), 3),
            }
        )
        if len(results) >= top_k:
            break
    return results


def load_author_exemplars(project_id: int, scene_type: str = "", limit: int = 2) -> List[Dict[str, Any]]:
    """Load author's personal hand-written highlight style exemplars (Author Style Clone)."""
    if not project_id or project_id <= 0:
        return []
    try:
        with db_session() as conn:
            if scene_type and scene_type not in ("auto", "global"):
                rows = conn.execute(
                    """
                    SELECT id, scene_type, label, excerpt, avg_sentence_len, dialogue_ratio, action_density
                    FROM author_exemplars
                    WHERE project_id = ?
                    ORDER BY CASE WHEN scene_type = ? THEN 0 WHEN scene_type = 'global' THEN 1 ELSE 2 END ASC, id DESC
                    LIMIT ?
                    """,
                    (project_id, scene_type, limit),
                ).fetchall()
            else:
                rows = conn.execute(
                    """
                    SELECT id, scene_type, label, excerpt, avg_sentence_len, dialogue_ratio, action_density
                    FROM author_exemplars
                    WHERE project_id = ?
                    ORDER BY id DESC
                    LIMIT ?
                    """,
                    (project_id, limit),
                ).fetchall()
        return [
            {
                "book_title": f"作者本人高光范本·{r['label'] or r['scene_type']}",
                "content": str(r["excerpt"] or ""),
                "avg_sentence_len": float(r["avg_sentence_len"] or 16),
                "dialogue_ratio": float(r["dialogue_ratio"] or 0.35),
                "action_density": float(r["action_density"] or 0.0),
                "is_author_exemplar": True,
            }
            for r in rows
            if str(r["excerpt"] or "").strip()
        ]
    except Exception:
        return []


def load_character_voices_block(project_id: int, hint_text: str = "", limit: int = 5) -> str:
    """Format structured character voice cards (speech pattern, catchphrases, address map, taboos, sample lines)."""
    if not project_id or project_id <= 0:
        return ""
    try:
        with db_session() as conn:
            rows = conn.execute(
                "SELECT * FROM character_voices WHERE project_id = ? ORDER BY updated_at DESC",
                (project_id,),
            ).fetchall()
    except Exception:
        return ""
    if not rows:
        return ""

    # Prioritize characters mentioned in current outline/beat
    scored: List[Tuple[int, Dict[str, Any]]] = []
    for r in rows:
        d = dict(r)
        nm = str(d.get("name") or "").strip()
        sc = 10 if (nm and hint_text and nm in hint_text) else 0
        scored.append((sc, d))
    scored.sort(key=lambda x: (-x[0], x[1]["id"]))

    lines: List[str] = []
    for _, v in scored[:limit]:
        parts = [f"- **{v['name']}**"]
        if (v.get("speech_pattern") or "").strip():
            parts.append(f"语风：{v['speech_pattern'].strip()}")
        if (v.get("catchphrases") or "").strip():
            parts.append(f"口癖：{v['catchphrases'].strip()}")
        if (v.get("taboos") or "").strip():
            parts.append(f"台词禁区：{v['taboos'].strip()}")
        try:
            addr = json.loads(v.get("address_map_json") or "{}")
            if isinstance(addr, dict) and addr:
                addr_s = "、".join(f"称{k}为「{val}」" for k, val in list(addr.items())[:4])
                parts.append(f"称呼：{addr_s}")
        except (json.JSONDecodeError, TypeError, ValueError):
            pass
        try:
            samples = json.loads(v.get("sample_lines_json") or "[]")
            if isinstance(samples, list) and samples:
                s_str = " / ".join(f"「{str(x).strip()[:40]}」" for x in samples[:2] if str(x).strip())
                if s_str:
                    parts.append(f"例句：{s_str}")
        except (json.JSONDecodeError, TypeError, ValueError):
            pass
        lines.append(" | ".join(parts))
    return "\n".join(lines)


def _clip_at_line_boundary(text: str, cap: int) -> str:
    """Truncate text within `cap` chars without shearing the last sentence/bullet in half."""
    s = (text or "").strip()
    if len(s) <= cap:
        return s
    if cap <= 0:
        return ""
    window = s[:cap]
    last_nl = window.rfind("\n")
    if last_nl >= int(cap * 0.6):
        return window[:last_nl].rstrip()
    for sep in ("。", "！", "？", "；"):
        pos = window.rfind(sep)
        if pos >= int(cap * 0.65):
            return window[: pos + 1].rstrip()
    return window.rstrip()


def compile_beat_context_budget(
    *,
    world_bible: str,
    character_matrix: str,
    lorebook_text: str,
    ledger_text: str,
    benchmark_guide: str,
    open_foreshadows: str,
    character_voices: str = "",
    self_book_recalls: Optional[List[Dict[str, Any]]] = None,
    max_static_chars: int = 6200,
) -> Dict[str, str]:
    """V4.0 Context Budget Compiler: deduplicates lore overlap & caps static prefix to prevent instruction dilution."""
    # Deduplicate lorebook lines whose entity name is already detailed in character_matrix or world_bible
    dedup_lore_lines: List[str] = []
    combined_base = f"{world_bible}\n{character_matrix}"
    for line in (lorebook_text or "").splitlines():
        s = line.strip()
        if not s:
            continue
        m = re.search(r"\]\s*([^\(\):：]{2,14})", s)
        # Always keep foreshadows and entries with status updates not present verbatim
        if "[伏笔]" in s or not m:
            dedup_lore_lines.append(s)
        else:
            ent_name = m.group(1).strip()
            # Keep if not yet in combined_base OR contains a distinct status cue
            if ent_name not in combined_base or len(dedup_lore_lines) < 6:
                dedup_lore_lines.append(s)
    clean_lore = "\n".join(dedup_lore_lines[:14])

    # Format Self-Book RAG historical recall concisely
    self_recall_lines: List[str] = []
    for item in (self_book_recalls or [])[:3]:
        ch_n = item.get("chapter_num", "?")
        ch_t = item.get("chapter_title", "")
        snippet = str(item.get("content") or "").strip()[:260]
        if snippet:
            self_recall_lines.append(f"- [前文实录·第{ch_n}章《{ch_t}》] {snippet}")
    self_recall_block = "\n".join(self_recall_lines)

    # Priority-tiered character budget allocation so high-signal anchors are never starved
    budgets = {
        "world_bible": 1650,
        "character_matrix": 1450,
        "character_voices": 650,
        "lorebook_text": 850,
        "ledger_text": 550,
        "open_foreshadows": 550,
        "benchmark_guide": 650,
        "self_recall_block": 850,
    }
    raw_map = {
        "world_bible": (world_bible or "").strip(),
        "character_matrix": (character_matrix or "").strip(),
        "character_voices": (character_voices or "").strip(),
        "lorebook_text": clean_lore.strip(),
        "ledger_text": (ledger_text or "").strip(),
        "open_foreshadows": (open_foreshadows or "").strip(),
        "benchmark_guide": (benchmark_guide or "").strip(),
        "self_recall_block": self_recall_block.strip(),
    }

    compiled: Dict[str, str] = {}
    used = 0
    # Budget static project/chapter anchors FIRST so fluctuating dynamic recalls
    # (character_voices / lorebook_text / self_recall_block) never alter static truncation boundaries.
    for key in (
        "ledger_text",
        "open_foreshadows",
        "benchmark_guide",
        "world_bible",
        "character_matrix",
        "character_voices",
        "lorebook_text",
        "self_recall_block",
    ):
        txt = raw_map[key]
        if not txt:
            compiled[key] = ""
            continue
        cap = min(budgets[key], max(0, max_static_chars - used))
        if cap < 80:
            compiled[key] = ""
            continue
        piece = _clip_at_line_boundary(txt, cap)
        compiled[key] = piece
        used += len(piece)
    return compiled


def apply_ledger_transaction(
    conn: Any,
    project_id: int,
    *,
    chapter_num: int,
    item_name: str,
    category: str,
    delta_value: Optional[float] = None,
    absolute_value: Optional[float] = None,
    unit: str = "",
    text_value: str = "",
    reason: str = "",
) -> Dict[str, Any]:
    """Deterministic ledger transaction engine: records audit trail & detects negative balance overdrafts."""
    now = datetime.now().isoformat(timespec="seconds")
    clean_name = item_name.strip()[:60]
    cat = category if category in ("境界", "货币资产", "底牌次数", "坐标", "其他") else "其他"

    ex = conn.execute(
        "SELECT id, numeric_value, unit, text_value FROM ledger_items WHERE project_id = ? AND item_name = ?",
        (project_id, clean_name),
    ).fetchone()

    prev_val = float(ex["numeric_value"] or 0.0) if ex else 0.0
    final_unit = unit.strip() or (str(ex["unit"] or "") if ex else "")
    final_text = text_value.strip() if text_value.strip() else (str(ex["text_value"] or "") if ex else "")

    if delta_value is not None:
        new_val = round(prev_val + float(delta_value), 4)
        recorded_delta = round(float(delta_value), 4)
    elif absolute_value is not None:
        new_val = round(float(absolute_value), 4)
        recorded_delta = round(new_val - prev_val, 4)
    else:
        new_val = prev_val
        recorded_delta = 0.0

    overdraft_warning = ""
    if new_val < 0 and cat in ("货币资产", "底牌次数"):
        overdraft_warning = f"账本透支预警：「{clean_name}」变动 {recorded_delta:g}{final_unit} 后余额为 {new_val:g}{final_unit}（原余额 {prev_val:g}）"

    if ex:
        conn.execute(
            """
            UPDATE ledger_items
            SET category = ?, numeric_value = ?, unit = ?, text_value = ?, notes = ?, updated_at = ?
            WHERE id = ?
            """,
            (cat, new_val, final_unit, final_text, reason[:140], now, ex["id"]),
        )
    else:
        conn.execute(
            """
            INSERT INTO ledger_items (project_id, item_name, category, numeric_value, unit, text_value, notes, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (project_id, clean_name, cat, new_val, final_unit, final_text, reason[:140], now),
        )

    tx_cur = conn.execute(
        """
        INSERT INTO ledger_transactions
            (project_id, chapter_num, item_name, category, delta_value, balance_after, unit, text_value, reason, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        (project_id, int(chapter_num), clean_name, cat, recorded_delta, new_val, final_unit, final_text, reason[:160], now),
    )
    return {
        "id": int(tx_cur.lastrowid),
        "item_name": clean_name,
        "category": cat,
        "delta_value": recorded_delta,
        "balance_after": new_val,
        "unit": final_unit,
        "text_value": final_text,
        "overdraft_warning": overdraft_warning,
    }


def find_and_replace_across_project(
    project_id: int,
    find_text: str,
    replace_text: str,
    *,
    include_assets: bool = True,
    sync_entities: bool = True,
) -> Dict[str, Any]:
    """Atomic full-book Find & Replace across chapters, project assets, and optionally Lorebook entities."""
    needle = find_text
    if not needle or needle == replace_text:
        return {"chapters_updated": 0, "occurrences_replaced": 0, "entities_updated": 0}

    now = datetime.now().isoformat(timespec="seconds")
    from .safety_guard_service import check_chapter_lock_reason, parse_locked_fields
    chapters_updated = 0
    occurrences_replaced = 0
    entities_updated = 0
    skipped_locked_assets: List[str] = []
    skipped_locked_chapters: List[int] = []
    skipped_locked_entities: List[str] = []
    reindexed_chapters: List[Tuple[int, int, str, str]] = []

    with db_session() as conn:
        proj = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not proj:
            raise ValueError("小说项目不存在")

        locked_asset_fields = set(parse_locked_fields(proj["locked_fields_json"] if "locked_fields_json" in proj.keys() else "[]"))
        if include_assets:
            for col in ("logline", "world_bible", "character_matrix", "total_outline", "volume_outlines"):
                val = str(proj[col] or "")
                cnt = val.count(needle)
                if cnt > 0:
                    if col in locked_asset_fields:
                        skipped_locked_assets.append(col)
                        continue
                    occurrences_replaced += cnt
                    conn.execute(
                        f"UPDATE projects SET {col} = ?, updated_at = ? WHERE id = ?",
                        (val.replace(needle, replace_text), now, project_id),
                    )

        chs = conn.execute(
            "SELECT id, chapter_num, title, outline, content, summary, is_locked, outline_locked, content_locked FROM chapters WHERE project_id = ?",
            (project_id,),
        ).fetchall()
        for ch in chs:
            t_old = str(ch["title"] or "")
            o_old = str(ch["outline"] or "")
            c_old = str(ch["content"] or "")
            s_old = str(ch["summary"] or "")
            cnt = t_old.count(needle) + o_old.count(needle) + c_old.count(needle) + s_old.count(needle)
            if cnt == 0:
                continue
            _ch_fields = []
            if t_old.count(needle) > 0: _ch_fields.append("title")
            if o_old.count(needle) > 0: _ch_fields.append("outline")
            if c_old.count(needle) > 0: _ch_fields.append("content")
            if check_chapter_lock_reason(ch, _ch_fields):
                skipped_locked_chapters.append(int(ch["chapter_num"]))
                continue
            # Preserve safety version snapshot before modifying chapter content
            if c_old.count(needle) > 0 and c_old.strip():
                conn.execute(
                    "INSERT INTO chapter_versions (chapter_id, label, content, created_at) VALUES (?, ?, ?, ?)",
                    (ch["id"], f"全书替换前快照 ({needle[:10]}→{replace_text[:10]})", c_old, now),
                )
            t_new = t_old.replace(needle, replace_text)
            o_new = o_old.replace(needle, replace_text)
            c_new = c_old.replace(needle, replace_text)
            s_new = s_old.replace(needle, replace_text)
            wc = len(re.sub(r"\s+", "", c_new))
            ch_hash = compute_content_hash(c_new)
            conn.execute(
                """
                UPDATE chapters
                SET title = ?, outline = ?, content = ?, summary = ?, word_count = ?, content_hash = ?, updated_at = ?
                WHERE id = ?
                """,
                (t_new, o_new, c_new, s_new, wc, ch_hash, now, ch["id"]),
            )
            chapters_updated += 1
            occurrences_replaced += cnt
            reindexed_chapters.append((int(ch["id"]), int(ch["chapter_num"]), t_new, c_new))

        if sync_entities:
            ents = conn.execute(
                "SELECT id, name, aliases, trigger_keywords, description, is_locked FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0",
                (project_id,),
            ).fetchall()
            for e in ents:
                fields = {k: str(e[k] or "") for k in ("name", "aliases", "trigger_keywords", "description")}
                cnt = sum(v.count(needle) for v in fields.values())
                if cnt > 0:
                    if int(e["is_locked"] or 0):
                        skipped_locked_entities.append(str(e["name"] or ""))
                        continue
                    conn.execute(
                        """
                        UPDATE entities
                        SET name = ?, aliases = ?, trigger_keywords = ?, description = ?, updated_at = ?
                        WHERE id = ?
                        """,
                        (
                            fields["name"].replace(needle, replace_text),
                            fields["aliases"].replace(needle, replace_text),
                            fields["trigger_keywords"].replace(needle, replace_text),
                            fields["description"].replace(needle, replace_text),
                            now,
                            e["id"],
                        ),
                    )
                    entities_updated += 1
                    occurrences_replaced += cnt

    for cid, cnum, ctitle, cbody in reindexed_chapters:
        reindex_chapter_chunks(project_id, cid, cnum, ctitle, cbody)

    return {
        "chapters_updated": chapters_updated,
        "occurrences_replaced": occurrences_replaced,
        "entities_updated": entities_updated,
        "skipped_locked_assets": skipped_locked_assets,
        "skipped_locked_chapters": skipped_locked_chapters,
        "skipped_locked_entities": skipped_locked_entities,
    }


def format_for_platform(text: str, platform: str = "qidian") -> Dict[str, Any]:
    """Clean & format manuscript for direct paste into Qidian / Fanqie / Feilu author backend."""
    raw = (text or "").replace("\r\n", "\n")
    try:
        from .moshu_service import normalize_dialogue_quotes
        raw = normalize_dialogue_quotes(raw)
    except Exception:
        pass
    # Strip stray markdown markers (**bold**, ## headings, code fences) and decorative symbols
    cleaned = re.sub(r"^#{1,6}\s*", "", raw, flags=re.MULTILINE)
    cleaned = cleaned.replace("**", "").replace("__", "").replace("```", "")
    cleaned = re.sub(r"[△▲▼▽★☆♥♡♛♕√✔✕✖✦✧※]", "", cleaned)
    # Normalize ellipsis & lone em-dash, and strip unintended spaces inside Chinese prose
    cleaned = re.sub(r"\.{3,}", "……", cleaned)
    cleaned = re.sub(r"(?<!—)—(?!—)", "——", cleaned)
    cleaned = re.sub(
        r"(?<=[\u4e00-\u9fff，。！？；：、“”‘’（）])[^\S\r\n]+(?=[\u4e00-\u9fff，。！？；：、“”‘’（）])",
        "",
        cleaned,
    )
    # Stitch obvious mid-sentence broken line wraps ending with Chinese comma/enumeration comma
    raw_lines = [p.strip() for p in re.split(r"\n+", cleaned) if p.strip()]
    paras: List[str] = []
    for ln in raw_lines:
        if (
            paras
            and re.search(r"[，、]$", paras[-1])
            and not re.match(r"^(?:【|\[|[-*•・]|第[零一二三四五六七八九十百千万两0-9]+[章节回卷集篇]\b)", paras[-1])
            and not re.match(r"^(?:[“「『【\[]|[-*•・]|第[零一二三四五六七八九十百千万两0-9]+[章节回卷集篇]\b)", ln)
        ):
            paras[-1] = paras[-1] + ln
        else:
            paras.append(ln)

    if platform == "fanqie":
        # Fanqie favors crisp short paragraphs (auto-split >135 chars on sentence boundary)
        split_paras: List[str] = []
        for p in paras:
            if len(p) > 135:
                sents = [s.strip() for s in re.split(r"(?<=[。！？…」”])", p) if s.strip()]
                buf = ""
                for s in sents:
                    if len(buf) + len(s) > 110 and buf:
                        split_paras.append(buf)
                        buf = s
                    else:
                        buf += s
                if buf:
                    split_paras.append(buf)
            else:
                split_paras.append(p)
        paras = split_paras
        formatted = "\n\n".join(f"\u3000\u3000{p}" for p in paras)
    else:
        formatted = "\n\n".join(f"\u3000\u3000{p}" for p in paras)

    stats = analyze_chunk_local(formatted)
    clean_chars = len(re.sub(r"\s+", "", formatted))
    return {
        "platform": platform,
        "formatted_text": formatted,
        "char_count": clean_chars,
        "paragraph_count": len(paras),
        "avg_sentence_len": stats.get("avg_sentence_len", 0),
        "dialogue_ratio": stats.get("dialogue_ratio", 0),
    }
