"""Four-layer lossless long-form novel memory & context assembly engine.

Layers:
  L1 Immediate Window: Last 800 chars of previous chapter + summaries of recent 3 chapters.
  L2 Volume Rolling Memory: Compressed summaries & open foreshadows of earlier chapters (>3 ago).
  L3 Semantic Section Retrieval: Section-aware extraction from World Bible & Character Matrix
     (replaces destructive `[:2500]` character truncation so mid/late-game lore never vanishes).
  L4 Timeline-Isolated GraphRAG + Hard Ledger: 2-hop entities/relations + numeric/asset ledger.
"""

from datetime import datetime
import json
import re
from typing import Any, Dict, List, Optional, Tuple
import jieba

from ..database import db_session
from .graph_service import get_chapter_subgraph
from .llm_service import chat_completion

_TOKEN_RE = re.compile(r"[\u4e00-\u9fff]{2,}|[A-Za-z0-9_]{2,}")
_HEADING_RE = re.compile(r"(?m)^(#{1,4}\s+.+)$")
_MEM_STOPWORDS = {
    "我们", "你们", "他们", "她们", "自己", "这个", "那个", "什么", "怎么", "为什么",
    "一个", "一些", "已经", "开始", "之后", "之前", "然后", "但是", "可是", "因为",
    "所以", "如果", "虽然", "不过", "只是", "或者", "还是", "以及", "关于", "对于",
    "通过", "进行", "此时", "此刻", "本章", "章节", "剧情", "核心", "目标", "推进",
    "主角", "镜头", "信息", "需要", "可以", "没有", "不是", "就是", "这里", "那里",
}


def _extract_keywords(text: str) -> List[str]:
    """Use jieba search-mode tokenization + stopword filtering so Chinese queries accurately match L3 sections."""
    if not text:
        return []
    freq: Dict[str, int] = {}
    order: Dict[str, int] = {}
    idx = 0
    for raw in jieba.cut_for_search(text[:3000]):
        t = raw.strip()
        if len(t) < 2 or t in _MEM_STOPWORDS:
            continue
        if not _TOKEN_RE.fullmatch(t):
            continue
        if t not in order:
            order[t] = idx
            idx += 1
        freq[t] = freq.get(t, 0) + 1
    ranked = sorted(freq.keys(), key=lambda w: (-freq[w], -len(w), order[w]))
    return ranked[:64]


def _split_markdown_sections(md: str) -> List[Tuple[str, str]]:
    """Split markdown document into (heading, full_section_text) pairs."""
    text = (md or "").strip()
    if not text:
        return []
    matches = list(_HEADING_RE.finditer(text))
    if not matches:
        return [("", text)]
    sections: List[Tuple[str, str]] = []
    if matches[0].start() > 0:
        preamble = text[: matches[0].start()].strip()
        if preamble:
            sections.append(("核心概述", preamble))
    for i, m in enumerate(matches):
        heading = m.group(1).strip()
        end = matches[i + 1].start() if i + 1 < len(matches) else len(text)
        body = text[m.start() : end].strip()
        if body:
            sections.append((heading, body))
    return sections


def select_relevant_markdown_sections(
    md: str,
    query_blob: str,
    max_chars: int = 3400,
    always_include_hints: Tuple[str, ...] = (),
) -> str:
    """Select the highest-relevance Markdown sections within `max_chars` without blind truncation."""
    text = (md or "").strip()
    if not text:
        return ""
    if len(text) <= max_chars:
        return text

    sections = _split_markdown_sections(text)
    if len(sections) <= 1:
        return text[:max_chars]

    keywords = _extract_keywords(query_blob)
    scored: List[Tuple[float, int, str]] = []
    for idx, (heading, body) in enumerate(sections):
        score = 0.0
        # Always prioritize foundational sections (e.g. goldfinger, protagonist)
        if idx == 0 or any(h in heading for h in always_include_hints):
            score += 100.0
        for kw in keywords:
            if kw in heading:
                score += 7.5
            elif kw in body:
                # Cap per-keyword term frequency boost so one repetitive word does not dominate
                tf = min(3, body.count(kw))
                score += 1.5 + 0.5 * (tf - 1)
        # Slight preference for concise, dense sections
        if len(body) < 1200:
            score += 0.5
        scored.append((score, idx, body))

    scored.sort(key=lambda x: (-x[0], x[1]))
    chosen: List[Tuple[int, str]] = []
    used = 0
    for _score, idx, body in scored:
        remaining = max_chars - used
        if remaining <= 0:
            break
        if len(body) <= remaining:
            piece = body
        else:
            if remaining < 80:
                continue
            piece = body[:remaining]
        if not piece.strip():
            continue
        chosen.append((idx, piece))
        used += len(piece) + 2
        if max_chars - used < 40:
            break

    chosen.sort(key=lambda x: x[0])
    return "\n\n".join(body for _, body in chosen)




def _match_chapter_range_in_text(text: str, chapter_num: int) -> bool:
    if not text or chapter_num <= 0:
        return False
    if re.search(rf"第\s*0*{chapter_num}\s*章", text):
        return True
    for m in re.finditer(r"第?\s*(\d{1,4})\s*(?:[-~–—至到])\s*(\d{1,4})\s*章", text):
        lo, hi = int(m.group(1)), int(m.group(2))
        if lo <= chapter_num <= hi and (hi - lo) <= 120:
            return True
    return False


def _extract_golden_three_rows(md: str, chapter_num: int) -> str:
    if not md or chapter_num not in (1, 2, 3):
        return ""
    for heading, body in _split_markdown_sections(md):
        if "黄金三章" in heading or "黄金三章" in body[:120]:
            return body[:1000]
    rows = [ln.strip() for ln in md.splitlines() if chr(124) in ln and (f"第{chapter_num}章" in ln or f"第 {chapter_num} 章" in ln or "黄金三章" in ln)]
    return "\n".join(rows[:6])[:900]


def select_outline_stage_slice(
    total_outline: str,
    volume_outlines: str,
    chapter_num: Optional[int],
    query_blob: str = "",
    max_chars: int = 2400,
) -> str:
    vol = (volume_outlines or "").strip()
    tot = (total_outline or "").strip()
    if not vol and not tot:
        return ""
    def _score_sections(md: str, budget: int) -> str:
        if not md or budget <= 0:
            return ""
        if len(md) <= budget:
            return md
        sections = _split_markdown_sections(md)
        if len(sections) <= 1:
            return md[:budget]
        keywords = _extract_keywords(query_blob)
        scored = []
        for idx, (heading, body) in enumerate(sections):
            score = 0.0
            if chapter_num is not None:
                if _match_chapter_range_in_text(heading, chapter_num):
                    score += 200.0
                elif _match_chapter_range_in_text(body, chapter_num):
                    score += 120.0
                if chapter_num in (1, 2, 3) and ("黄金三章" in heading or "黄金三章" in body[:180]):
                    score += 180.0
            if any(k in heading for k in ("故事卡", "阶段", "卷纲", "核心路线", "天地双线")):
                score += 12.0
            for kw in keywords:
                if kw in heading:
                    score += 7.5
                elif kw in body:
                    score += 1.5 + 0.5 * (min(3, body.count(kw)) - 1)
            if idx == 0:
                score += 6.0
            scored.append((score, idx, body))
        scored.sort(key=lambda x: (-x[0], x[1]))
        chosen = []
        used = 0
        for _sc, idx, body in scored:
            rem = budget - used
            if rem <= 80:
                break
            piece = body if len(body) <= rem else body[:rem]
            chosen.append((idx, piece))
            used += len(piece) + 2
        chosen.sort(key=lambda x: x[0])
        return "\n\n".join(b for _, b in chosen)
    parts = []
    remaining = max_chars
    if chapter_num in (1, 2, 3) and tot:
        g3 = _extract_golden_three_rows(tot, chapter_num)
        if g3:
            clipped = g3[: min(850, remaining)]
            parts.append(f"【总纲·黄金三章锚点】\n{clipped}")
            remaining -= len(clipped) + 16
    if vol and remaining > 120:
        vol_budget = remaining if not tot else int(remaining * 0.72)
        vs = _score_sections(vol, min(remaining - 24, max(300, vol_budget)) if remaining > 320 else max(80, remaining - 24))
        if vs:
            parts.append(f"【分卷细纲/当前阶段】\n{vs}")
            remaining -= len(vs) + 16
    if tot and remaining > 160:
        ts = _score_sections(tot, remaining)
        if ts and (not parts or ts[:80] not in parts[0]):
            parts.append(f"【全书总纲相关切片】\n{ts}")
    return "\n\n".join(parts)[:max_chars].strip()


def split_markdown_static_and_dynamic(
    md: str,
    query_blob: str,
    *,
    static_max_chars: int = 2200,
    dynamic_max_chars: int = 1600,
    always_include_hints: Tuple[str, ...] = (),
) -> Tuple[str, str]:
    """Split a Markdown asset into (static_anchor_part, dynamic_recalled_part) with strict section dedup.

    - `static_anchor_part` depends ONLY on `md` and `always_include_hints` (never on `query_blob`),
      so it remains byte-identical across continuations/re-rolls for Prompt Prefix Caching.
    - `dynamic_recalled_part` contains ONLY non-anchor sections relevant to `query_blob` (zero heading overlap).
    """
    text = (md or "").strip()
    if not text:
        return "", ""
    if len(text) <= static_max_chars:
        return text, ""

    sections = _split_markdown_sections(text)
    if len(sections) <= 1:
        return text[:static_max_chars], ""

    static_chosen: List[Tuple[int, str]] = []
    static_indices: set[int] = set()
    static_headings: set[str] = set()
    used_static = 0
    for idx, (heading, body) in enumerate(sections):
        if not (idx == 0 or any(h in heading for h in always_include_hints)):
            continue
        remaining = static_max_chars - used_static
        if remaining < 80:
            break
        piece = body if len(body) <= remaining else body[:remaining]
        if not piece.strip():
            continue
        static_chosen.append((idx, piece))
        static_indices.add(idx)
        if heading:
            static_headings.add(heading)
        used_static += len(piece) + 2
        if static_max_chars - used_static < 40:
            break

    static_part = "\n\n".join(body for _, body in static_chosen)

    if dynamic_max_chars <= 0 or not (query_blob or "").strip():
        return static_part, ""

    keywords = _extract_keywords(query_blob)
    if not keywords:
        return static_part, ""

    scored: List[Tuple[float, int, str]] = []
    for idx, (heading, body) in enumerate(sections):
        if idx in static_indices or (heading and heading in static_headings):
            continue
        score = 0.0
        for kw in keywords:
            if kw in heading:
                score += 7.5
            elif kw in body:
                tf = min(3, body.count(kw))
                score += 1.5 + 0.5 * (tf - 1)
        if score <= 0.0:
            continue
        if len(body) < 1200:
            score += 0.5
        scored.append((score, idx, body))

    if not scored:
        return static_part, ""

    scored.sort(key=lambda x: (-x[0], x[1]))
    dyn_chosen: List[Tuple[int, str]] = []
    used_dyn = 0
    for _score, idx, body in scored:
        remaining = dynamic_max_chars - used_dyn
        if remaining < 80:
            break
        piece = body if len(body) <= remaining else body[:remaining]
        if not piece.strip():
            continue
        dyn_chosen.append((idx, piece))
        used_dyn += len(piece) + 2
        if dynamic_max_chars - used_dyn < 40:
            break

    dyn_chosen.sort(key=lambda x: x[0])
    dynamic_part = "\n\n".join(body for _, body in dyn_chosen)
    return static_part, dynamic_part


def load_benchmark_scene_dna(benchmark_report_id: int, scene_type: str = "") -> str:
    """Load only the scene-specific DNA slice from a bound benchmark report (for dynamic per-beat suffix without breaking Prefix Cache)."""
    sc_key = (scene_type or "").strip().lower()
    if not benchmark_report_id or benchmark_report_id <= 0 or not sc_key or sc_key in ("auto", "global"):
        return ""
    with db_session() as conn:
        row = conn.execute(
            "SELECT title, report_json FROM book_deconstruct_reports WHERE id = ?",
            (benchmark_report_id,),
        ).fetchone()
    if not row or not row["report_json"]:
        return ""
    try:
        rep = json.loads(row["report_json"], strict=False)
    except Exception:
        return ""
    if not isinstance(rep, dict):
        return ""
    scene_dna = rep.get("scene_style_dna")
    if not isinstance(scene_dna, dict):
        return ""
    val = str(scene_dna.get(sc_key) or "").strip()
    if not val:
        return ""
    return f"【对标书《{row['title']}》本拍场景 DNA（{sc_key}）】{val[:260]}"


def load_benchmark_pacing_guide(benchmark_report_id: int, scene_type: str = "") -> str:
    """Load structured commercial pacing & hook guide from a bound deconstruct report."""
    if not benchmark_report_id or benchmark_report_id <= 0:
        return ""
    with db_session() as conn:
        row = conn.execute(
            "SELECT title, platform, chapters_analyzed, report_json FROM book_deconstruct_reports WHERE id = ?",
            (benchmark_report_id,),
        ).fetchone()
    if not row or not row["report_json"]:
        return ""
    try:
        rep = json.loads(row["report_json"], strict=False)
    except Exception:
        return ""
    if not isinstance(rep, dict):
        return ""

    lines = [f"【对标爆款节奏模板：《{row['title']}》（已拆前 {row['chapters_analyzed']} 章）】"]
    metrics = rep.get("metrics") or {}
    if isinstance(metrics, dict) and metrics.get("chapters_count", 0) > 0:
        lines.append(
            f"- 量化节奏标尺：章均 {metrics.get('avg_chapter_chars', 0)} 字 | "
            f"对话占比 {round(float(metrics.get('dialogue_ratio', 0)) * 100)}% | "
            f"平均句长 {metrics.get('avg_sentence_len', 0)} 字 | "
            f"短段率 {round(float(metrics.get('short_para_ratio', 0)) * 100)}% | "
            f"风格：{metrics.get('pacing_profile', '')}"
        )
    pacing = rep.get("pacing_and_expectation") or {}
    if isinstance(pacing, dict):
        if pacing.get("climax_cycle"):
            lines.append(f"- 爽点周期：{pacing['climax_cycle']}")
        if pacing.get("expectation_ladder"):
            lines.append(f"- 期待感阶梯：{pacing['expectation_ladder']}")
        if pacing.get("reaction_chain"):
            lines.append(f"- 群像反应链：{pacing['reaction_chain']}")
    scene_dna = rep.get("scene_style_dna")
    if isinstance(scene_dna, dict) and any(str(v or "").strip() for v in scene_dna.values()):
        picked_dna: List[str] = []
        g_dna = str(scene_dna.get("global") or "").strip()
        if g_dna:
            picked_dna.append(f"[全局] {g_dna[:220]}")
        sc_key = (scene_type or "").strip().lower()
        if sc_key and sc_key not in ("auto", "global"):
            sc_dna = str(scene_dna.get(sc_key) or "").strip()
            if sc_dna:
                picked_dna.append(f"[{sc_key}] {sc_dna[:240]}")
        if picked_dna:
            lines.append(f"- 对标分场景文风 DNA：{'；'.join(picked_dna)}")
    else:
        style_dna = rep.get("style_dna_rules") or []
        if isinstance(style_dna, list) and style_dna:
            lines.append(f"- 可执行文风 DNA 硬规：{'；'.join(str(x) for x in style_dna[:4])}")
    formulas = rep.get("reusable_formulas") or []
    if isinstance(formulas, list) and formulas:
        lines.append(f"- 可复用结构公式：{'；'.join(str(x) for x in formulas[:2])}")
    from .llm_service import is_reviews_in_ai_enabled

    if is_reviews_in_ai_enabled():
        audit = rep.get("reader_feedback_audit") or {}
        if isinstance(audit, dict):
            poisons = audit.get("poison_points") or []
            if isinstance(poisons, list) and poisons:
                rules = []
                for p in poisons[:3]:
                    if isinstance(p, dict):
                        r_txt = str(p.get("avoidance_rule") or p.get("issue") or "").strip()
                        if r_txt:
                            rules.append(r_txt)
                if rules:
                    lines.append(f"- 读者实测避坑（毒点警戒）：{'；'.join(rules)}")
    return "\n".join(lines) if len(lines) > 1 else ""


def load_benchmark_exemplars(
    benchmark_report_id: int,
    scene_type: str = "",
    limit: int = 2,
) -> List[Dict[str, Any]]:
    """Load annotated real highlight excerpts extracted from the bound benchmark book, optionally weighted by reader heat."""
    if not benchmark_report_id or benchmark_report_id <= 0:
        return []
    from .llm_service import is_reviews_in_ai_enabled

    use_reviews = is_reviews_in_ai_enabled()
    order_clause = "COALESCE(reader_heat, 0) DESC, id ASC" if use_reviews else "id ASC"
    try:
        with db_session() as conn:
            if scene_type and scene_type not in ("auto", "global"):
                rows = conn.execute(
                    f"""
                    SELECT book_title, chapter_num, scene_type, pattern_tag, technique_note, excerpt,
                           COALESCE(reader_heat, 0) AS reader_heat,
                           COALESCE(reader_verdict, '') AS reader_verdict
                    FROM deconstruct_exemplars
                    WHERE report_id = ?
                    ORDER BY CASE WHEN scene_type = ? THEN 0 ELSE 1 END ASC, {order_clause}
                    LIMIT ?
                    """,
                    (benchmark_report_id, scene_type, limit),
                ).fetchall()
            else:
                rows = conn.execute(
                    f"""
                    SELECT book_title, chapter_num, scene_type, pattern_tag, technique_note, excerpt,
                           COALESCE(reader_heat, 0) AS reader_heat,
                           COALESCE(reader_verdict, '') AS reader_verdict
                    FROM deconstruct_exemplars
                    WHERE report_id = ?
                    ORDER BY {order_clause}
                    LIMIT ?
                    """,
                    (benchmark_report_id, limit),
                ).fetchall()
    except Exception:
        return []
    from .rag_service import analyze_chunk_local

    out: List[Dict[str, Any]] = []
    for r in rows:
        d = dict(r)
        excerpt = str(d.get("excerpt") or "")
        stats = analyze_chunk_local(excerpt) if excerpt.strip() else {}
        note_parts: List[str] = []
        if d.get("technique_note"):
            note_parts.append(f"技法拆解：{d['technique_note']}")
        if use_reviews and d.get("reader_verdict"):
            note_parts.append(f"读者实测：{d['reader_verdict']}")
        note = f"【{' | '.join(note_parts)}】\n" if note_parts else ""
        out.append(
            {
                "book_title": f"{d.get('book_title') or '对标爆款'}·{d.get('pattern_tag') or d.get('scene_type') or '高光'}",
                "chapter_title": f"第{d.get('chapter_num') or 1}章",
                "content": f"{note}{excerpt}",
                "avg_sentence_len": stats.get("avg_sentence_len", 16),
                "dialogue_ratio": stats.get("dialogue_ratio", 0.35),
                "action_density": stats.get("action_density", 0.0),
                "reader_heat": int(d.get("reader_heat") or 0),
                "reader_verdict": str(d.get("reader_verdict") or ""),
                "is_benchmark_exemplar": True,
            }
        )
    return out


def collect_permanent_foreshadows(
    conn: Any,
    project_id: int,
    vol_rows: Optional[List[Any]] = None,
    current_ch_num: Optional[int] = None,
) -> str:
    """L2.5 Permanent Plot Thread & Foreshadow Tracker: never drops unresolved clues past chapter 50+."""
    lines: List[str] = []
    seen = set()

    # 1. All unresolved foreshadow entities up to current chapter
    if current_ch_num is not None:
        ent_rows = conn.execute(
            """
            SELECT name, status, description, last_updated_chapter
            FROM entities
            WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 AND category = '伏笔' AND status != '已回收' AND effective_chapter <= ?
            ORDER BY last_updated_chapter ASC, id ASC
            LIMIT 24
            """,
            (project_id, current_ch_num),
        ).fetchall()
    else:
        ent_rows = conn.execute(
            """
            SELECT name, status, description, last_updated_chapter
            FROM entities
            WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 AND category = '伏笔' AND status != '已回收'
            ORDER BY last_updated_chapter ASC, id ASC
            LIMIT 24
            """,
            (project_id,),
        ).fetchall()

    for er in ent_rows:
        key = str(er["name"]).strip()
        if key and key not in seen:
            seen.add(key)
            ch_hint = f"(第{er['last_updated_chapter']}章)" if er["last_updated_chapter"] else ""
            lines.append(f"- [长线伏笔{ch_hint}] {key}（{er['status']}）：{er['description']}")

    # 2. Unresolved foreshadow notes from earlier rolled-up volumes that aged out of the 4-volume L2 window
    if vol_rows and len(vol_rows) > 4:
        older_vols = vol_rows[:-4]
        for ov in older_vols:
            fs = (ov["open_foreshadows"] or "").strip()
            if fs and fs not in ("无", "暂无", "无。") and fs not in seen:
                seen.add(fs)
                lines.append(f"- [早期卷第{ov['chapter_start']}–{ov['chapter_end']}章遗留伏笔] {fs[:140]}")

    return "\n".join(lines[:20])


def assemble_writer_memory(
    *,
    project_id: int,
    chapter_id: Optional[int],
    chapter_outline: str,
    draft_text: str,
    instruction: str,
    include_world_bible: bool = True,
    include_characters: bool = True,
    include_style_fingerprint: bool = True,
    include_prev_memory: bool = True,
    include_lorebook: bool = True,
    include_outline_context: bool = True,
    scene_type: str = "",
) -> Dict[str, Any]:
    """Assemble 4-layer lossless writing context for a project & chapter."""
    world_bible = ""
    world_bible_static = ""
    world_bible_dynamic = ""
    character_matrix = ""
    character_matrix_static = ""
    character_matrix_dynamic = ""
    style_fingerprint = ""
    prev_memory = ""
    prev_chapter_content = ""
    volume_memory = ""
    open_foreshadows = ""
    benchmark_guide = ""
    benchmark_report_id = 0
    project_genre = ""
    outline_stage_context = ""
    lorebook_entities: List[Dict[str, Any]] = []
    lorebook_relations: List[Dict[str, Any]] = []
    ledger_items: List[Dict[str, Any]] = []
    resolved_outline = chapter_outline
    current_ch_num: Optional[int] = None
    vol_rows: List[Any] = []

    with db_session() as conn:
        proj = conn.execute(
            """
            SELECT genre, world_bible, character_matrix, total_outline, volume_outlines, style_fingerprint, benchmark_report_id
            FROM projects WHERE id = ?
            """,
            (project_id,),
        ).fetchone()

        if chapter_id:
            ch = conn.execute(
                "SELECT chapter_num, outline FROM chapters WHERE id = ? AND project_id = ?",
                (chapter_id, project_id),
            ).fetchone()
            if ch:
                current_ch_num = int(ch["chapter_num"])
                if not resolved_outline.strip():
                    resolved_outline = ch["outline"] or ""

        query_blob = f"{resolved_outline}\n{draft_text[-1200:]}\n{instruction}"

        if proj:
            project_genre = str(proj["genre"] or "").strip()
            if include_world_bible and proj["world_bible"]:
                world_bible_static, world_bible_dynamic = split_markdown_static_and_dynamic(
                    proj["world_bible"],
                    query_blob,
                    static_max_chars=2200,
                    dynamic_max_chars=1600,
                    always_include_hints=("核心梗", "金手指", "力量体系", "刻度尺", "毒点避坑", "避坑红线"),
                )
                world_bible = "\n\n".join(x for x in (world_bible_static, world_bible_dynamic) if x)
            if include_characters and proj["character_matrix"]:
                character_matrix_static, character_matrix_dynamic = split_markdown_static_and_dynamic(
                    proj["character_matrix"],
                    query_blob,
                    static_max_chars=1900,
                    dynamic_max_chars=1500,
                    always_include_hints=("主角", "核心角色", "男主"),
                )
                character_matrix = "\n\n".join(x for x in (character_matrix_static, character_matrix_dynamic) if x)
            if include_style_fingerprint and proj["style_fingerprint"]:
                style_fingerprint = proj["style_fingerprint"]
            if include_outline_context and ((proj["volume_outlines"] or "").strip() or (proj["total_outline"] or "").strip()):
                outline_stage_context = select_outline_stage_slice(proj["total_outline"] or "", proj["volume_outlines"] or "", current_ch_num, query_blob, max_chars=2200)
            if proj["benchmark_report_id"]:
                benchmark_report_id = int(proj["benchmark_report_id"])
                benchmark_guide = load_benchmark_pacing_guide(benchmark_report_id, scene_type=scene_type)

        if include_prev_memory:
            # L1: Immediate 3 chapters + last 800 chars of immediately preceding chapter
            if current_ch_num is not None:
                prev_rows = conn.execute(
                    """
                    SELECT chapter_num, title, summary, content FROM chapters
                    WHERE project_id = ? AND chapter_num < ?
                    ORDER BY chapter_num DESC LIMIT 3
                    """,
                    (project_id, current_ch_num),
                ).fetchall()
                min_l1_ch = min((int(r["chapter_num"]) for r in prev_rows), default=current_ch_num)
                vol_rows = conn.execute(
                    """
                    SELECT volume_index, chapter_start, chapter_end, summary, open_foreshadows
                    FROM volume_memories
                    WHERE project_id = ? AND chapter_end < ?
                    ORDER BY chapter_start ASC
                    """,
                    (project_id, min_l1_ch),
                ).fetchall()
            else:
                prev_rows = conn.execute(
                    """
                    SELECT chapter_num, title, summary, content FROM chapters
                    WHERE project_id = ?
                    ORDER BY chapter_num DESC LIMIT 3
                    """,
                    (project_id,),
                ).fetchall()
                min_l1_ch = min((int(r["chapter_num"]) for r in prev_rows), default=9999)
                vol_rows = conn.execute(
                    """
                    SELECT volume_index, chapter_start, chapter_end, summary, open_foreshadows
                    FROM volume_memories
                    WHERE project_id = ? AND chapter_end < ?
                    ORDER BY chapter_start ASC
                    """,
                    (project_id, min_l1_ch),
                ).fetchall()

            mem_parts: List[str] = []
            ordered = list(reversed(prev_rows))
            for idx, pr in enumerate(ordered):
                if (pr["summary"] or "").strip():
                    mem_parts.append(f"第{pr['chapter_num']}章《{pr['title']}》摘要：{pr['summary']}")
                if idx == len(ordered) - 1 and (pr["content"] or "").strip():
                    prev_chapter_content = str(pr["content"] or "")
                    mem_parts.append(f"上一章结尾衔接（保留动作与情绪张力）：\n{pr['content'][-800:]}")
            prev_memory = "\n\n".join(mem_parts)

            if vol_rows:
                v_parts: List[str] = []
                for vr in vol_rows[-4:]:
                    fs = f"\n  未回收伏笔：{vr['open_foreshadows']}" if (vr["open_foreshadows"] or "").strip() else ""
                    v_parts.append(
                        f"- 第{vr['chapter_start']}–{vr['chapter_end']}章卷级总记忆：{vr['summary']}{fs}"
                    )
                volume_memory = "\n".join(v_parts)

        open_foreshadows = collect_permanent_foreshadows(
            conn, project_id, vol_rows=vol_rows, current_ch_num=current_ch_num
        )

        led_rows = conn.execute(
            "SELECT item_name, category, numeric_value, unit, text_value, notes FROM ledger_items WHERE project_id = ?",
            (project_id,),
        ).fetchall()
        ledger_items = [dict(r) for r in led_rows]

    if include_lorebook:
        eff_ch = current_ch_num if current_ch_num is not None else 9999
        scan_blob = f"{resolved_outline}\n{draft_text[-1200:]}\n{instruction}"
        lorebook_entities, lorebook_relations = get_chapter_subgraph(project_id, eff_ch, scan_blob)

    return {
        "project_genre": project_genre,
        "world_bible": world_bible,
        "world_bible_static": world_bible_static,
        "world_bible_dynamic": world_bible_dynamic,
        "character_matrix": character_matrix,
        "character_matrix_static": character_matrix_static,
        "character_matrix_dynamic": character_matrix_dynamic,
        "style_fingerprint": style_fingerprint,
        "prev_memory": prev_memory,
        "prev_chapter_content": prev_chapter_content,
        "volume_memory": volume_memory,
        "open_foreshadows": open_foreshadows,
        "benchmark_guide": benchmark_guide,
        "benchmark_report_id": benchmark_report_id,
        "chapter_outline": resolved_outline,
        "outline_stage_context": outline_stage_context,
        "current_ch_num": current_ch_num,
        "lorebook_entities": lorebook_entities,
        "lorebook_relations": lorebook_relations,
        "ledger_items": ledger_items,
    }


async def maybe_rollup_volume_memory(project_id: int, batch_size: int = 5) -> Optional[Dict[str, Any]]:
    """Compress every `batch_size` summarized chapters into a durable L2 volume_memories block."""
    with db_session() as conn:
        last_rolled = conn.execute(
            "SELECT COALESCE(MAX(chapter_end), 0) AS max_end, COALESCE(MAX(volume_index), 0) AS max_vol FROM volume_memories WHERE project_id = ?",
            (project_id,),
        ).fetchone()
        max_end = int(last_rolled["max_end"] or 0)
        next_vol = int(last_rolled["max_vol"] or 0) + 1

        candidates = conn.execute(
            """
            SELECT chapter_num, title, summary FROM chapters
            WHERE project_id = ? AND chapter_num > ? AND TRIM(COALESCE(summary, '')) != ''
            ORDER BY chapter_num ASC
            """,
            (project_id, max_end),
        ).fetchall()

    # Keep the most recent 3 chapters in L1; only roll up once there are >= batch_size older chapters
    if len(candidates) < batch_size + 3:
        return None

    to_roll = candidates[:batch_size]
    ch_start = int(to_roll[0]["chapter_num"])
    ch_end = int(to_roll[-1]["chapter_num"])
    digest = "\n".join(f"第{r['chapter_num']}章《{r['title']}》：{r['summary']}" for r in to_roll)

    messages = [
        {
            "role": "system",
            "content": (
                "你是长篇网文剧情记忆总管。请将连续多章的剧情摘要无损压缩为一段高密度【卷级阶段记忆】"
                "和【未回收伏笔清单】，保留所有主线推进、关键人物状态转折、重要获得物与未解悬念。"
            ),
        },
        {
            "role": "user",
            "content": (
                f"请压缩 第 {ch_start}–{ch_end} 章剧情摘要：\n{digest}\n\n"
                "请用两段输出：\n【主线压缩】（250字以内）\n【未回收伏笔】（120字以内，无则写无）"
            ),
        },
    ]
    raw = await chat_completion(
        messages,
        temperature=0.25,
        tier="fast",
        scene="project.volume_memory",
        scene_detail=f"第{ch_start}-{ch_end}章",
    )
    text = (raw or "").strip()
    if not text:
        return None

    summary_part = text
    foreshadow_part = ""
    if "【未回收伏笔】" in text:
        parts = text.split("【未回收伏笔】", 1)
        summary_part = parts[0].replace("【主线压缩】", "").strip()
        foreshadow_part = parts[1].strip()
    else:
        summary_part = text.replace("【主线压缩】", "").strip()

    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        conn.execute(
            """
            INSERT INTO volume_memories (project_id, volume_index, chapter_start, chapter_end, summary, open_foreshadows, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (project_id, next_vol, ch_start, ch_end, summary_part, foreshadow_part, now),
        )
    return {
        "volume_index": next_vol,
        "chapter_start": ch_start,
        "chapter_end": ch_end,
        "summary": summary_part,
        "open_foreshadows": foreshadow_part,
    }
