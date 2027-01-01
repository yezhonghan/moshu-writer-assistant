import asyncio
import inspect
import json
import re
from typing import Any, Dict, List, Optional, Tuple
from fastapi import APIRouter, Request
from fastapi.responses import StreamingResponse

from ..database import db_session
from ..models import (
    BeatVariantsRequest,
    ComplianceCheckRequest,
    DeAiCheckRequest,
    DeAiRewriteRequest,
    DialogueTheaterRequest,
    DirectorRefineRequest,
    GhostCompleteRequest,
    PlatformFormatRequest,
    SlashBeatRequest,
    WriterBeatPlanRequest,
    WriterExpandBeatRequest,
    WriterGenerateRequest,
    WriterVariantsRequest,
)
from ..services.agent_pipeline import locate_excerpt_span, run_director_pipeline
from ..services.graph_service import get_chapter_subgraph
from ..services.moshu_service import (
    detect_character_name_drift,
    STYLE_SCENE_META,
    build_beat_expand_messages,
    break_long_paragraphs,
    build_de_ai_rewrite_messages,
    build_director_beat_plan_messages,
    build_inline_action_messages,
    build_micro_de_ai_patch_messages,
    build_scene_state_update_messages,
    build_writer_messages,
    dedupe_beat_repetition,
    extract_overused_phrases_local,
    get_scene_sampling_params,
    infer_style_scene,
    parse_style_fingerprint,
    resolve_style_fingerprint_for_scene,
    run_compliance_check,
    run_de_ai_check,
    slice_block_aligned_tail,
)
from ..services.prose_postprocess import (
    balance_paragraphs_lossless,
    build_surgical_repair_targets,
    check_opening_hook,
    dedupe_near_duplicate_paragraphs,
    detect_unexpected_english,
    run_surgical_repair_loop,
    validate_chapter_title,
)
from ..services.llm_service import chat_completion, is_local_tier_configured, chat_completion_json, stream_chat_completion
from ..services.memory_service import (
    assemble_writer_memory,
    load_benchmark_exemplars,
    load_benchmark_scene_dna,
)
from ..services.rag_service import search_chunks
from ..services.self_rag_service import (
    format_for_platform,
    load_author_exemplars,
    load_character_voices_block,
    search_self_book,
)

router = APIRouter(prefix="/api/writer", tags=["writer"])


_KEY_SPLIT_RE = re.compile(r"[,，\s]+")
_SSE_HEADERS = {
    "Cache-Control": "no-cache",
    "Connection": "keep-alive",
    "X-Accel-Buffering": "no",
}


def match_lorebook_entities(project_id: int, text_blob: str) -> List[Dict[str, Any]]:
    with db_session() as conn:
        rows = conn.execute(
            "SELECT id, name, aliases, category, status, trigger_keywords, description FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0",
            (project_id,),
        ).fetchall()
    direct_matched: List[Dict[str, Any]] = []
    foreshadows: List[Dict[str, Any]] = []
    for r in rows:
        keys = [r["name"]] if r["name"] else []
        for extra in (r["aliases"] or "", r["trigger_keywords"] or ""):
            if extra:
                keys.extend(k.strip() for k in _KEY_SPLIT_RE.split(extra) if len(k.strip()) >= 2)
        if any(k in text_blob for k in keys):
            direct_matched.append(dict(r))
        elif r["category"] == "伏笔" and r["status"] != "已回收":
            foreshadows.append(dict(r))
    return (direct_matched + foreshadows)[:15]


_SCENE_TO_RAG_HINTS = {
    "battle": ("high_action", "action", ["战斗"]),
    "dialogue": ("high_dialogue", "dialogue_style", ["对话"]),
    "thrill": ("fast_pacing", "plot", ["装逼打脸"]),
    "suspense": ("all", "emotion", ["悬念"]),
    "daily": ("all", "scene", ["日常"]),
    "scene": ("all", "scene", None),
}


async def _auto_fetch_scene_style_anchors(scene_key: str, query_text: str) -> List[Dict[str, Any]]:
    """Scene-aware RAG 2.0: auto-fetch 1-2 stylometric anchor snippets matching current scene."""
    q = (query_text or "").strip()[:120]
    if not q:
        q = scene_key
    style_f, dim_k, tag_list = _SCENE_TO_RAG_HINTS.get(scene_key, ("all", None, None))
    try:
        hits = await search_chunks(
            query=q,
            tags=tag_list,
            style_filter=style_f,
            dimension=dim_k,
            expand_query=True,
            use_ai_expand=False,
            mmr_dedup=True,
            top_k=2,
        )
        if not hits and tag_list:
            hits = await search_chunks(
                query=q,
                style_filter="all",
                dimension=dim_k,
                expand_query=True,
                use_ai_expand=False,
                mmr_dedup=True,
                top_k=2,
            )
        return hits[:2]
    except Exception:
        return []


def _load_writer_context(payload: Any) -> Dict[str, Any]:
    """Unified context loader for generate / plan-beats / expand-beat (4-layer memory + references + formulas)."""
    world_bible = ""
    world_bible_static = ""
    world_bible_dynamic = ""
    character_matrix = ""
    character_matrix_static = ""
    character_matrix_dynamic = ""
    style_fingerprint = ""
    prev_memory = ""
    volume_memory = ""
    open_foreshadows = ""
    outline_stage_context = ""
    benchmark_guide = ""
    benchmark_report_id = 0
    project_genre = ""
    chapter_outline = getattr(payload, "chapter_outline", "") or ""
    draft_text = getattr(payload, "draft_text", "") or getattr(payload, "written_so_far", "") or ""
    instruction = getattr(payload, "instruction", "") or ""
    lorebook_entities: List[Dict[str, Any]] = []
    lorebook_relations: List[Dict[str, Any]] = []
    ledger_items: List[Dict[str, Any]] = []
    formulas: List[Dict[str, Any]] = []
    reference_snippets: List[Dict[str, Any]] = []
    character_voices = ""
    self_book_recalls: List[Dict[str, Any]] = []
    prev_avoid_phrases: List[str] = []
    current_ch_num: Optional[int] = None

    if getattr(payload, "project_id", None):
        mem = assemble_writer_memory(
            project_id=payload.project_id,
            chapter_id=payload.chapter_id,
            chapter_outline=chapter_outline,
            draft_text=draft_text,
            instruction=instruction,
            include_world_bible=payload.include_world_bible,
            include_characters=payload.include_characters,
            include_style_fingerprint=payload.include_style_fingerprint,
            include_prev_memory=payload.include_prev_memory,
            include_lorebook=payload.include_lorebook,
        )
        world_bible = mem["world_bible"]
        world_bible_static = mem.get("world_bible_static", world_bible)
        world_bible_dynamic = mem.get("world_bible_dynamic", "")
        project_genre = str(mem.get("project_genre") or "")
        character_matrix = mem["character_matrix"]
        character_matrix_static = mem.get("character_matrix_static", character_matrix)
        character_matrix_dynamic = mem.get("character_matrix_dynamic", "")
        style_fingerprint = mem["style_fingerprint"]
        prev_memory = mem["prev_memory"]
        prev_ch_content = str(mem.get("prev_chapter_content") or "")
        volume_memory = mem["volume_memory"]
        open_foreshadows = mem.get("open_foreshadows", "")
        outline_stage_context = mem.get("outline_stage_context", "")
        benchmark_guide = mem["benchmark_guide"]
        benchmark_report_id = int(mem.get("benchmark_report_id") or 0)
        chapter_outline = mem["chapter_outline"]
        current_ch_num = mem.get("current_ch_num")
        lorebook_entities = mem["lorebook_entities"]
        lorebook_relations = mem["lorebook_relations"]
        ledger_items = mem["ledger_items"]
        q_hint = f"{chapter_outline}\n{instruction}\n{draft_text[-500:]}"
        character_voices = load_character_voices_block(payload.project_id, hint_text=q_hint, limit=5)
        if payload.include_prev_memory:
            # 时间线过滤：旧版仅支持 max_chapter_num（SQL 用 < 比较，已排除未来章）。
            # 若 self_rag_service 升级后新增 effective_chapter，则同步传入当前章号，
            # 用签名探测保持兼容，避免自定义参数触发 TypeError。
            self_book_kwargs: Dict[str, Any] = {
                "query": q_hint,
                "max_chapter_num": current_ch_num,
                "top_k": 3,
            }
            try:
                if "effective_chapter" in inspect.signature(search_self_book).parameters:
                    self_book_kwargs["effective_chapter"] = current_ch_num
            except (TypeError, ValueError):
                pass
            self_book_recalls = search_self_book(payload.project_id, **self_book_kwargs)

    ref_ids = getattr(payload, "reference_chunk_ids", None) or []
    if ref_ids:
        capped_ref_ids = ref_ids[:10]
        placeholders = ",".join("?" for _ in capped_ref_ids)
        with db_session() as conn:
            rows = conn.execute(
                f"""
                SELECT c.id, b.title AS book_title, c.chapter_title, c.content, c.tags
                FROM rag_chunks c
                JOIN rag_books b ON c.book_id = b.id
                WHERE c.id IN ({placeholders})
                """,
                capped_ref_ids,
            ).fetchall()
        for r in rows:
            item = dict(r)
            item["tags"] = json.loads(item["tags"] or "[]")
            reference_snippets.append(item)

    f_ids = getattr(payload, "formula_ids", None) or []
    if f_ids:
        capped_formula_ids = f_ids[:8]
        placeholders = ",".join("?" for _ in capped_formula_ids)
        with db_session() as conn:
            f_rows = conn.execute(
                f"SELECT id, title, category, steps_md FROM trope_formulas WHERE id IN ({placeholders})",
                capped_formula_ids,
            ).fetchall()
        formulas = [dict(r) for r in f_rows]

    lorebook_text = "\n".join(
        f"- [{e.get('category')}] {e.get('name')}({e.get('status')}): {e.get('description')}"
        for e in lorebook_entities
    )
    ledger_text = "\n".join(
        f"- [{it.get('category')}] {it.get('item_name')}: {it.get('text_value') or str(it.get('numeric_value', 0)) + str(it.get('unit', ''))}"
        for it in ledger_items
    )

    ignore_terms: List[str] = []
    for _ent in lorebook_entities or []:
        _nm = str(_ent.get("name") or "").strip()
        if len(_nm) >= 2 and _nm not in ignore_terms:
            ignore_terms.append(_nm)
    for _m in re.findall(r"(?:^|\n)[#\-*\s]*(?:主角|核心角色|配角|反派|女主|男主)?[:：\s]*([\u4e00-\u9fff]{2,4})(?:[（(｜|·,，:：\n]|$)", character_matrix or ""):
        _nm = _m.strip()
        if len(_nm) >= 2 and _nm not in ("角色", "主角", "反派", "女主", "男主", "性格", "动机", "小传", "身份", "阵营", "备注", "口癖", "名字", "关系", "核心", "成长") and _nm not in ignore_terms:
            ignore_terms.append(_nm)
    if prev_ch_content:
        prev_avoid_phrases = extract_overused_phrases_local(prev_ch_content, min_count=3, ignore_terms=ignore_terms)[:5]
    return {
        "ignore_terms": ignore_terms,
        "project_genre": project_genre,
        "world_bible": world_bible,
        "world_bible_static": world_bible_static,
        "world_bible_dynamic": world_bible_dynamic,
        "character_matrix": character_matrix,
        "character_matrix_static": character_matrix_static,
        "character_matrix_dynamic": character_matrix_dynamic,
        "character_voices": character_voices,
        "self_book_recalls": self_book_recalls,
        "current_ch_num": current_ch_num,
        "style_fingerprint": style_fingerprint,
        "prev_memory": prev_memory,
        "prev_avoid_phrases": prev_avoid_phrases,
        "volume_memory": volume_memory,
        "open_foreshadows": open_foreshadows,
        "outline_stage_context": outline_stage_context,
        "benchmark_guide": benchmark_guide,
        "benchmark_report_id": benchmark_report_id,
        "chapter_outline": chapter_outline,
        "lorebook_entities": lorebook_entities,
        "lorebook_relations": lorebook_relations,
        "ledger_items": ledger_items,
        "lorebook_text": lorebook_text,
        "ledger_text": ledger_text,
        "reference_snippets": reference_snippets,
        "formulas": formulas,
    }


def _split_style_blocks(raw_style: str, scene_key: str) -> Tuple[str, str]:
    """Split style fingerprint into (static global block, dynamic scene-specific block) for Prompt Prefix Caching."""
    if not raw_style.strip():
        return "", ""
    scenes = parse_style_fingerprint(raw_style)
    global_block = (
        f"【全局基础文风与个人禁忌（必须严格执行）】\n{scenes['global'].strip()[:1400]}"
        if scenes.get("global", "").strip()
        else ""
    )
    scene_block = ""
    if scene_key and scene_key != "global" and scene_key in scenes and scenes[scene_key].strip():
        label = next((x["label"] for x in STYLE_SCENE_META if x["key"] == scene_key), scene_key)
        scene_block = f"【当前场景专属文风约束：{label}（优先严格贴合）】\n{scenes[scene_key].strip()[:1100]}"
    return global_block, scene_block


def _normalize_director_beats(
    raw_beats: Any,
    detected_scene: str,
    chapter_outline: str,
    instruction: str,
    target_words: int,
) -> List[Dict[str, Any]]:
    normalized: List[Dict[str, Any]] = []
    if isinstance(raw_beats, list):
        for i, b in enumerate(raw_beats, start=1):
            if not isinstance(b, dict):
                continue
            goal = str(b.get("goal") or "").strip()
            if not goal:
                continue
            ck_raw = b.get("character_knowledge")
            ck = ck_raw if isinstance(ck_raw, dict) else {}
            try:
                emo = max(1, min(10, int(b.get("emotion_level") or 5)))
            except Exception:
                emo = 5
            try:
                tw = max(200, min(1200, int(b.get("target_words") or max(280, target_words // max(1, len(raw_beats))))))
            except Exception:
                tw = 450
            raw_aa = b.get("action_anchors")
            if isinstance(raw_aa, list):
                aa_str = "；".join(str(x).strip() for x in raw_aa if str(x).strip())
            else:
                aa_str = str(raw_aa or "").strip()
            normalized.append(
                {
                    "beat_no": i,
                    "scene_type": str(b.get("scene_type") or detected_scene or "global"),
                    "pov_character": str(b.get("pov_character") or "主角").strip(),
                    "emotion_level": emo,
                    "goal": goal,
                    "character_knowledge": {
                        "protagonist_knows": str(ck.get("protagonist_knows") or "").strip(),
                        "protagonist_blind": str(ck.get("protagonist_blind") or "").strip(),
                        "others_misjudge": str(ck.get("others_misjudge") or "").strip(),
                    },
                    "exit_handoff": str(b.get("exit_handoff") or "").strip(),
                    "do_not_touch": str(b.get("do_not_touch") or "").strip(),
                    "info_gap": str(b.get("info_gap") or "").strip(),
                    "action_anchors": aa_str,
                    "dialogue_tone": str(b.get("dialogue_tone") or "").strip(),
                    "target_words": tw,
                }
            )
    if not normalized:
        normalized.append(
            {
                "beat_no": 1,
                "scene_type": detected_scene or "global",
                "pov_character": "主角",
                "emotion_level": 6,
                "goal": chapter_outline or instruction or "承接前文推进核心冲突并留出断章钩子",
                "character_knowledge": {
                    "protagonist_knows": "",
                    "protagonist_blind": "",
                    "others_misjudge": "严禁泄露主角底牌给未出场/不知情配角",
                },
                "exit_handoff": "",
                "do_not_touch": "",
                "info_gap": "严禁泄露主角底牌给未出场/不知情配角",
                "action_anchors": "具体物理动作与场景物件交互",
                "dialogue_tone": "贴合人物自然语气、分寸与称呼（一般人物勿强加口癖或习惯性小动作）",
                "target_words": target_words,
            }
        )
    return normalized


def _summarize_consumed_beat(beat: Dict[str, Any], beat_idx: int) -> str:
    """Create a past-only ledger line so subsequent beats never repeat already-spent tropes/reactions."""
    emo = beat.get("emotion_level", 5)
    goal = str(beat.get("goal") or "").strip()[:80]
    exit_h = str(beat.get("exit_handoff") or "").strip()[:60]
    suffix = f"（已停在：{exit_h}）" if exit_h else ""
    return f"第{beat_idx}拍 [情绪{emo}/10] 已写完：{goal}{suffix}"


def _compute_beat_word_budget(
    planned_target: Any,
    *,
    total_target_words: Optional[int] = None,
    written_chars: int = 0,
    remaining_beats: int = 1,
) -> int:
    """Compute a per-beat target word count clamped to [220, 1400], dynamically rebalancing remaining budget."""
    planned = max(220, min(1400, int(planned_target or 700)))
    if total_target_words is None or total_target_words <= 0:
        return planned
    rem_beats = max(1, int(remaining_beats))
    rem_total = max(220 * rem_beats, int(total_target_words) - max(0, int(written_chars)))
    if rem_beats == 1:
        balanced = rem_total
    else:
        balanced = int(round(0.5 * planned + 0.5 * (rem_total / rem_beats)))
    return max(220, min(1400, balanced))


async def _run_beat_de_ai_gate(
    beat_text: str,
    enabled: bool = True,
    voice_anchor: str = "",
    exit_handoff: str = "",
    platform_style: str = "qidian_classic",
    ignore_terms: Optional[List[str]] = None,
    track_label: str = "",
    style_hint: str = "",
) -> Tuple[str, int, int, Dict[str, Any]]:
    """Zero-cost local structural & blacklist de-AI check + track/style-aware micro surgical patch."""
    fast_mob = platform_style in ("fanqie_fast", "feilu_cool", "urban_brainhole")
    beat_text = break_long_paragraphs(
        beat_text,
        max_para_chars=96 if fast_mob else 145,
        target_chunk_chars=48 if fast_mob else 72,
    )
    beat_text = balance_paragraphs_lossless(
        beat_text,
        max_chars=96 if fast_mob else 145,
        target_min=36 if fast_mob else 45,
        target_max=56 if fast_mob else 68,
        merge_choppy_runs=fast_mob,
    )
    report = run_de_ai_check(beat_text, platform_style=platform_style, ignore_terms=ignore_terms)
    score = int(report.get("score", 100))
    if not enabled:
        return beat_text, score, 0, report
    hit_count = int(report.get("total_hit_count", 0))
    psych_hits = report.get("psych_tell_hits") or []
    struct_warns = report.get("structural_warnings") or []
    # Only trigger fast-model patch on real AI tells or high-risk structural defects (never on non-punitive repetition hints alone)
    hard_struct_warns = [w for w in struct_warns if "高频复读" not in w]
    end_warns = report.get("ending_warnings") or []
    if hit_count == 0 and not psych_hits and not hard_struct_warns and not end_warns:
        return beat_text, score, 0, report

    lines: List[str] = []
    for h in (report.get("blacklist_hits") or [])[:5]:
        lines.append(f"- 命中套壳词「{h.get('match')}」（{h.get('tip')}）：{h.get('snippet')}")
    for ph in psych_hits[:3]:
        lines.append(f"- 命中抽象心理直述「{ph.get('match')}」（{ph.get('tip')}）：{ph.get('snippet')}")
    for sw in struct_warns[:5]:
        lines.append(f"- 结构问题：{sw}")
    for ew in end_warns[:2]:
        lines.append(f"- 章尾出现升华套话（匹配 {ew}），请删去升华改用具体动作/台词收尾")

    try:
        patch_msgs = build_micro_de_ai_patch_messages(
            beat_text,
            "\n".join(lines),
            voice_anchor=voice_anchor,
            exit_handoff=exit_handoff,
            track_label=track_label,
            style_hint=style_hint,
        )
        patch_obj = await chat_completion_json(
            patch_msgs,
            temperature=0.35,
            tier="fast",
            scene="writer.beat_de_ai_patch",
        )
        raw_patches = patch_obj.get("patches") if isinstance(patch_obj, dict) else []
        located_edits: List[Tuple[int, int, str]] = []
        if isinstance(raw_patches, list):
            for p in raw_patches[:6]:
                if not isinstance(p, dict):
                    continue
                orig = str(p.get("original") or "").strip()
                raw_rev = str(p.get("revised") or "").strip()
                from ..services.moshu_service import sanitize_patch_revision
                ok_rev, rev = sanitize_patch_revision(raw_rev)
                if not ok_rev or not orig or orig == rev:
                    continue
                span = locate_excerpt_span(beat_text, orig)
                if span is None:
                    continue
                s0, e0, _tier = span
                # Reject overlapping spans to guarantee atomic, conflict-free replacement
                if any(not (e0 <= es or s0 >= ee) for es, ee, _ in located_edits):
                    continue
                located_edits.append((s0, e0, rev))

        if located_edits:
            working = beat_text
            for s0, e0, rev in sorted(located_edits, key=lambda x: x[0], reverse=True):
                orig_seg = working[s0:e0]
                eff_rev = rev
                if orig_seg and orig_seg[-1] in "。！？…”" and eff_rev and eff_rev[-1] not in "。！？…”】":
                    eff_rev = eff_rev + ("。" if orig_seg[-1] == "”" and "“" not in eff_rev else orig_seg[-1])
                working = working[:s0] + eff_rev + working[e0:]
            working = re.sub(r"\n{3,}", "\n\n", working).strip()
            working = dedupe_beat_repetition(working)
            working = balance_paragraphs_lossless(
                working,
                max_chars=96 if fast_mob else 145,
                target_min=36 if fast_mob else 45,
                target_max=56 if fast_mob else 68,
                merge_choppy_runs=fast_mob,
            )
            new_report = run_de_ai_check(working, platform_style=platform_style, ignore_terms=ignore_terms)
            new_score = int(new_report.get("score", score))
            # Only accept patch if it improves or preserves quality (never degrade)
            if new_score >= score:
                return working, new_score, len(located_edits), new_report
    except Exception:
        pass
    return beat_text, score, 0, report


async def _update_scene_state_after_beat(
    beat_text: str,
    prev_state: Optional[Dict[str, Any]],
    beat_index: int,
) -> Dict[str, Any]:
    """Update live Scene State Ledger via fast model (bounded 8s timeout, graceful fallback to prev_state)."""
    fallback = dict(prev_state) if isinstance(prev_state, dict) else {}
    if not beat_text or len(beat_text.strip()) < 60:
        return fallback
    try:
        local_timeout = 24.0 if is_local_tier_configured("fast") else 8.0
        msgs = build_scene_state_update_messages(beat_text, prev_state, beat_index)
        res = await asyncio.wait_for(
            chat_completion_json(
                msgs,
                temperature=0.15,
                tier="fast",
                scene="writer.scene_state_update",
                scene_detail=f"第{beat_index}拍",
            ),
            timeout=local_timeout,
        )
        if isinstance(res, dict) and res:
            merged = dict(fallback)
            for key in ("location", "injuries_and_status"):
                val = str(res.get(key) or "").strip()
                if val:
                    merged[key] = val[:120]
            for list_key in ("present_characters", "exited_characters", "held_items", "revealed_info", "spent_imagery"):
                val = res.get(list_key)
                if isinstance(val, list):
                    cleaned = [str(x).strip()[:60] for x in val if str(x).strip()]
                    if cleaned:
                        if list_key in ("revealed_info", "spent_imagery"):
                            # Accumulate across beats so earlier revealed facts & spent imagery stay remembered
                            prev_list = [str(x) for x in (fallback.get(list_key) or []) if str(x).strip()]
                            merged[list_key] = list(dict.fromkeys(prev_list + cleaned))[-10:]
                        else:
                            merged[list_key] = cleaned[:8]
            return merged
    except Exception:
        pass
    return fallback


async def _fetch_style_anchors_with_benchmark(
    benchmark_report_id: int,
    scene_key: str,
    query_text: str,
    project_id: Optional[int] = None,
) -> List[Dict[str, Any]]:
    """Priority 0: Author's own hand-written style exemplars; Priority 1: benchmark book exemplars; Priority 2: RAG 3.0."""
    anchors: List[Dict[str, Any]] = []
    if project_id and project_id > 0:
        anchors.extend(load_author_exemplars(project_id, scene_type=scene_key, limit=2))
    if len(anchors) < 2 and benchmark_report_id > 0:
        anchors.extend(load_benchmark_exemplars(benchmark_report_id, scene_type=scene_key, limit=2 - len(anchors)))
    if len(anchors) < 2:
        rag_hits = await _auto_fetch_scene_style_anchors(scene_key, query_text)
        anchors.extend(rag_hits[: max(0, 2 - len(anchors))])
    return anchors[:2]


@router.post("/plan-beats")
async def plan_director_beats(payload: WriterBeatPlanRequest):
    """Stage 1 standalone endpoint: T1 Architect returns an editable, epistemically isolated beat plan."""
    ctx = _load_writer_context(payload)
    detected_scene = (
        payload.style_scene
        if payload.style_scene and payload.style_scene != "auto"
        else infer_style_scene(payload.reference_focus, f"{ctx['chapter_outline']}\n{payload.instruction}")
    )
    plan_msgs = build_director_beat_plan_messages(
        chapter_outline=ctx["chapter_outline"],
        target_words=payload.target_words,
        platform_style=payload.platform_style,
        world_bible=ctx["world_bible"],
        world_bible_static=ctx["world_bible_static"],
        world_bible_dynamic=ctx["world_bible_dynamic"],
        character_matrix=ctx["character_matrix"],
        character_matrix_static=ctx["character_matrix_static"],
        character_matrix_dynamic=ctx["character_matrix_dynamic"],
        prev_memory=ctx["prev_memory"],
        volume_memory=ctx["volume_memory"],
        open_foreshadows=ctx["open_foreshadows"],
        outline_context=ctx.get("outline_stage_context", ""),
        benchmark_guide=ctx["benchmark_guide"],
        lorebook_text=ctx["lorebook_text"],
        ledger_text=ctx["ledger_text"],
        instruction=payload.instruction,
        reference_snippets=ctx["reference_snippets"],
        formulas=ctx["formulas"],
        draft_text=getattr(payload, "draft_text", "") or "",
        genre=ctx["project_genre"],
    )
    from ..services.ai_history_service import save_ai_history
    from ..services.task_manager import tracked_task_context

    async with tracked_task_context(
        task_type="plan_beats",
        title=f"导演分镜规划 ({payload.target_words}字)",
        detail="T1 架构模型正在拆分脱敏分镜拍与认知边界...",
        done_detail="导演分镜规划已完成并存档",
    ):
        plan_obj = await chat_completion_json(
            plan_msgs,
            temperature=0.45,
            tier="architect",
            scene="writer.plan_beats",
        )
    raw_beats = plan_obj.get("beats", []) if isinstance(plan_obj, dict) else []
    chapter_hook_goal = str(plan_obj.get("chapter_hook_goal") or "").strip() if isinstance(plan_obj, dict) else ""
    beats = _normalize_director_beats(
        raw_beats,
        detected_scene=detected_scene,
        chapter_outline=ctx["chapter_outline"],
        instruction=payload.instruction,
        target_words=payload.target_words,
    )
    try:
        save_ai_history(
            kind="director_beats",
            content={"chapter_hook_goal": chapter_hook_goal, "beats": beats},
            title=f"分镜规划 · {len(beats)} 拍 ({payload.target_words}字)",
            project_id=payload.project_id,
            chapter_id=payload.chapter_id,
        )
    except Exception:
        pass
    return {
        "chapter_hook_goal": chapter_hook_goal,
        "beats": beats,
        "triggered_entities": [e["name"] for e in ctx["lorebook_entities"]],
    }


@router.post("/expand-beat")
async def expand_single_beat(payload: WriterExpandBeatRequest, request: Request):
    """Stage 2 standalone endpoint: Stream-write or re-roll a single beat with strict epistemic isolation."""
    ctx = _load_writer_context(payload)
    b_scene = str(payload.beat.get("scene_type") or payload.style_scene or "global")
    if b_scene == "auto":
        b_scene = infer_style_scene(payload.reference_focus, str(payload.beat.get("goal") or ""))
    global_style, scene_style = _split_style_blocks(ctx["style_fingerprint"], b_scene)
    beat_anchors = (
        load_author_exemplars(payload.project_id or 0, scene_type=b_scene, limit=1)
        or (load_benchmark_exemplars(ctx["benchmark_report_id"], scene_type=b_scene, limit=1) if ctx["benchmark_report_id"] > 0 else [])
        if ctx["reference_snippets"]
        else await _fetch_style_anchors_with_benchmark(
            ctx["benchmark_report_id"], b_scene, str(payload.beat.get("goal") or ""), project_id=payload.project_id
        )
    )
    avoid_phrases = list(dict.fromkeys(
        extract_overused_phrases_local(payload.written_so_far, min_count=3, ignore_terms=ctx.get("ignore_terms")) + list(ctx.get("prev_avoid_phrases") or [])
    ))[:8]
    bench_scene_dna = load_benchmark_scene_dna(ctx["benchmark_report_id"], scene_type=b_scene)
    sampling = get_scene_sampling_params(b_scene, is_local=is_local_tier_configured("writer"))
    beat_word_budget = _compute_beat_word_budget(payload.beat.get("target_words"))
    beat_for_prompt = {**payload.beat, "target_words": beat_word_budget}
    example_seed = int(payload.project_id or 0)

    b_msgs = build_beat_expand_messages(
        beat=beat_for_prompt,
        beat_index=payload.beat_index,
        total_beats=payload.total_beats,
        written_so_far=payload.written_so_far,
        platform_style=payload.platform_style,
        style_block="",
        global_style_block=global_style,
        scene_style_block=scene_style,
        world_bible=ctx["world_bible_static"],
        world_bible_dynamic=ctx["world_bible_dynamic"],
        prev_memory=ctx["prev_memory"],
        open_foreshadows=ctx["open_foreshadows"],
        character_matrix=ctx["character_matrix_static"],
        character_matrix_dynamic=ctx["character_matrix_dynamic"],
        character_voices=ctx["character_voices"],
        self_book_recalls=ctx["self_book_recalls"],
        lorebook_text=ctx["lorebook_text"],
        ledger_text=ctx["ledger_text"],
        benchmark_guide=ctx["benchmark_guide"],
        reference_snippets=ctx["reference_snippets"],
        formulas=ctx["formulas"],
        style_anchors=beat_anchors,
        past_beats_summary=payload.past_beats_summary,
        scene_state=payload.scene_state,
        avoid_phrases=avoid_phrases,
        example_seed=example_seed,
        genre=ctx["project_genre"],
        benchmark_scene_dna=bench_scene_dna,
        outline_context=ctx.get("outline_stage_context", ""),
    )

    async def single_beat_stream():
        buf: List[str] = []
        try:
            async for token in stream_chat_completion(
                b_msgs,
                temperature=sampling["temperature"],
                frequency_penalty=sampling["frequency_penalty"],
                top_p=sampling.get("top_p"),
                presence_penalty=sampling["presence_penalty"],
                repeat_penalty=sampling.get("repeat_penalty"),
                max_tokens=max(500, int(beat_word_budget * 2.0)),
                tier="writer",
                scene="writer.expand_beat",
                scene_detail=f"第{payload.beat_index}/{payload.total_beats}拍 ({b_scene})",
            ):
                if await request.is_disconnected():
                    return
                buf.append(token)
                yield f"data: {json.dumps({'type': 'token', 'content': token}, ensure_ascii=False)}\n\n"
            raw_text = "".join(buf).strip()
            final_text, de_ai_score, applied, gate_rep = await _run_beat_de_ai_gate(
                raw_text,
                enabled=payload.auto_de_ai_gate,
                voice_anchor=ctx["character_voices"],
                exit_handoff=str(payload.beat.get("exit_handoff") or ""),
                platform_style=payload.platform_style,
                ignore_terms=ctx.get("ignore_terms"),
                track_label=ctx.get("project_genre", ""),
                style_hint=global_style,
            )
            if applied > 0:
                yield f"data: {json.dumps({'type': 'beat_refined', 'beat_index': payload.beat_index, 'content': final_text, 'applied_patches': applied, 'de_ai_score': de_ai_score}, ensure_ascii=False)}\n\n"
            yield f"data: {json.dumps({'type': 'done', 'content': final_text, 'de_ai_score': de_ai_score, 'applied_patches': applied, 'style_metrics': gate_rep.get('style_metrics', {})}, ensure_ascii=False)}\n\n"
        except asyncio.CancelledError:
            return
        except Exception as exc:
            yield f"data: {json.dumps({'type': 'error', 'detail': str(exc)}, ensure_ascii=False)}\n\n"

    return StreamingResponse(single_beat_stream(), media_type="text/event-stream", headers=_SSE_HEADERS)


def _compute_outline_gate_warning(project_id: Optional[int], chapter_id: Optional[int], mode: str) -> Optional[str]:
    """Non-blocking pre-flight check warning when volume or next-chapter outline is missing."""
    if not project_id or mode == "beat_sheet":
        return None
    warnings: List[str] = []
    try:
        with db_session() as conn:
            proj = conn.execute("SELECT total_outline, volume_outlines FROM projects WHERE id = ?", (project_id,)).fetchone()
            if proj is not None:
                if not str(proj["volume_outlines"] or "").strip():
                    warnings.append("缺少卷纲（volume_outlines 为空）")
                if not str(proj["total_outline"] or "").strip():
                    warnings.append("缺少总纲（total_outline 为空）")
            if chapter_id:
                cur = conn.execute("SELECT chapter_num, project_id FROM chapters WHERE id = ?", (chapter_id,)).fetchone()
                if cur is not None:
                    next_num = int(cur["chapter_num"]) + 1
                    nxt = conn.execute("SELECT outline FROM chapters WHERE project_id = ? AND chapter_num = ?", (cur["project_id"], next_num)).fetchone()
                    if nxt is None or not str(nxt["outline"] or "").strip():
                        warnings.append(f"第 {next_num} 章后续细纲缺失或为空")
    except Exception:
        return None
    if not warnings:
        return None
    return "滚动大纲提示：" + "；".join(warnings) + "。建议先补齐后续细纲再继续正文写作。"


@router.post("/generate")
async def generate_content(payload: WriterGenerateRequest, request: Request):
    if payload.mode == "beat_sheet" and payload.chapter_id:
        from ..services.safety_guard_service import check_chapter_lock_reason
        with db_session() as _lconn:
            _lch = _lconn.execute("SELECT chapter_num, is_locked, outline_locked, content_locked FROM chapters WHERE id = ?", (payload.chapter_id,)).fetchone()
        if _lch is not None:
            _lerr = check_chapter_lock_reason(_lch, ["outline"])
            if _lerr:
                raise HTTPException(status_code=423, detail=_lerr)
    ctx = _load_writer_context(payload)
    outline_gate_warning = _compute_outline_gate_warning(payload.project_id, payload.chapter_id, payload.mode)
    world_bible = ctx["world_bible"]
    character_matrix = ctx["character_matrix"]
    style_fingerprint = ctx["style_fingerprint"]
    prev_memory = ctx["prev_memory"]
    volume_memory = ctx["volume_memory"]
    open_foreshadows = ctx["open_foreshadows"]
    benchmark_guide = ctx["benchmark_guide"]
    benchmark_report_id = ctx["benchmark_report_id"]
    chapter_outline = ctx["chapter_outline"]
    lorebook_entities = ctx["lorebook_entities"]
    lorebook_relations = ctx["lorebook_relations"]
    ledger_items = ctx["ledger_items"]
    reference_snippets = ctx["reference_snippets"]
    formulas = ctx["formulas"]

    detected_scene = (
        payload.style_scene
        if payload.style_scene and payload.style_scene != "auto"
        else infer_style_scene(payload.reference_focus, f"{chapter_outline}\n{payload.instruction}\n{payload.selected_text}")
    )
    style_anchors: List[Dict[str, Any]] = []
    if not reference_snippets and payload.mode in ("expand_outline", "continue", "director_craft"):
        style_anchors = await _fetch_style_anchors_with_benchmark(
            benchmark_report_id,
            detected_scene,
            f"{chapter_outline[:120]} {payload.instruction[:80]}",
            project_id=payload.project_id,
        )

    # Industrial Director Craft 2.0: T1 Plan (or User-Edited Beats) -> Epistemically Isolated Beat-by-Beat Streaming + Micro De-AI Gate
    if payload.mode == "director_craft":
        lorebook_text = ctx["lorebook_text"]
        ledger_text = ctx["ledger_text"]

        async def director_craft_stream():
            from ..services.ai_history_service import save_ai_history
            from ..services.task_manager import complete_task, create_task, fail_task, update_task

            beat_texts: List[str] = []
            _dc_task = create_task(
                task_type="director_craft",
                title=f"导演分拍精写 ({payload.target_words}字)",
                detail="正在规划分镜并逐拍精写...",
                progress=8,
            )
            _dc_tid = _dc_task["id"]
            try:
                chapter_hook_goal = ""
                if payload.custom_beats:
                    beats = _normalize_director_beats(
                        payload.custom_beats,
                        detected_scene=detected_scene,
                        chapter_outline=chapter_outline,
                        instruction=payload.instruction,
                        target_words=payload.target_words,
                    )
                else:
                    plan_msgs = build_director_beat_plan_messages(
                        chapter_outline=chapter_outline,
                        target_words=payload.target_words,
                        platform_style=payload.platform_style,
                        world_bible=world_bible,
                        world_bible_static=ctx["world_bible_static"],
                        world_bible_dynamic=ctx["world_bible_dynamic"],
                        character_matrix=character_matrix,
                        character_matrix_static=ctx["character_matrix_static"],
                        character_matrix_dynamic=ctx["character_matrix_dynamic"],
                        prev_memory=prev_memory,
                        volume_memory=volume_memory,
                        open_foreshadows=open_foreshadows,
                        benchmark_guide=benchmark_guide,
                        lorebook_text=lorebook_text,
                        ledger_text=ledger_text,
                        instruction=payload.instruction,
                        reference_snippets=reference_snippets,
                        formulas=formulas,
                        draft_text=payload.draft_text or "",
                        genre=ctx["project_genre"],
                        outline_context=ctx.get("outline_stage_context", ""),
                    )
                    plan_obj = await chat_completion_json(
                        plan_msgs,
                        temperature=0.45,
                        tier="architect",
                        scene="writer.plan_beats",
                    )
                    raw_beats = plan_obj.get("beats", []) if isinstance(plan_obj, dict) else []
                    chapter_hook_goal = str(plan_obj.get("chapter_hook_goal") or "").strip() if isinstance(plan_obj, dict) else ""
                    beats = _normalize_director_beats(
                        raw_beats,
                        detected_scene=detected_scene,
                        chapter_outline=chapter_outline,
                        instruction=payload.instruction,
                        target_words=payload.target_words,
                    )

                update_task(_dc_tid, progress=18, detail=f"分镜就绪（共 {len(beats)} 拍），开始逐拍精写...")
                try:
                    save_ai_history(
                        kind="director_beats",
                        content={"chapter_hook_goal": chapter_hook_goal, "beats": beats},
                        title=f"导演分镜 · {len(beats)} 拍 ({payload.target_words}字)",
                        project_id=payload.project_id,
                        chapter_id=payload.chapter_id,
                    )
                except Exception:
                    pass

                if outline_gate_warning:
                    yield f"data: {json.dumps({'type': 'meta', 'outline_gate_warning': outline_gate_warning}, ensure_ascii=False)}\n\n"
                yield f"data: {json.dumps({'type': 'beat_plan', 'chapter_hook_goal': chapter_hook_goal, 'beats': beats}, ensure_ascii=False)}\n\n"

                full_written_acc = payload.draft_text or ""
                past_beats_summary: List[str] = []
                live_scene_state: Dict[str, Any] = {}
                total_beats = len(beats)
                # 章级范例轮换种子：同章各拍共用，保证 system prefix 逐字节一致以命中缓存；
                # 不同章使用不同种子，避免同一组白金意象跨章复读。
                example_seed = int(payload.project_id or 0) + int(ctx.get("current_ch_num") or 0) * 131

                for idx, beat in enumerate(beats, start=1):
                    if await request.is_disconnected():
                        return
                    yield f"data: {json.dumps({'type': 'beat_start', 'beat_index': idx, 'total_beats': total_beats, 'beat_no': beat.get('beat_no', idx)}, ensure_ascii=False)}\n\n"
                    if idx > 1:
                        sep = "\n\n"
                        yield f"data: {json.dumps({'type': 'token', 'content': sep}, ensure_ascii=False)}\n\n"

                    b_scene = str(beat.get("scene_type") or detected_scene or "global")
                    global_style, scene_style = _split_style_blocks(style_fingerprint, b_scene)
                    beat_anchors = (
                        load_author_exemplars(payload.project_id or 0, scene_type=b_scene, limit=1)
                        or (load_benchmark_exemplars(benchmark_report_id, scene_type=b_scene, limit=1) if benchmark_report_id > 0 else [])
                        if reference_snippets
                        else await _fetch_style_anchors_with_benchmark(
                            benchmark_report_id, b_scene, str(beat.get("goal") or ""), project_id=payload.project_id
                        )
                    )
                    avoid_phrases = list(dict.fromkeys(
                        extract_overused_phrases_local(full_written_acc, min_count=3, ignore_terms=ctx.get("ignore_terms")) + list(ctx.get("prev_avoid_phrases") or [])
                    ))[:8]
                    bench_scene_dna = load_benchmark_scene_dna(benchmark_report_id, scene_type=b_scene)
                    sampling = get_scene_sampling_params(b_scene, is_local=is_local_tier_configured("writer"))
                    written_chars_so_far = len(re.sub(r"\s+", "", "".join(beat_texts)))
                    beat_word_budget = _compute_beat_word_budget(
                        beat.get("target_words"),
                        total_target_words=payload.target_words,
                        written_chars=written_chars_so_far,
                        remaining_beats=total_beats - idx + 1,
                    )
                    beat_for_prompt = {**beat, "target_words": beat_word_budget}

                    # Strictly pass ONLY past consumed beats + live Scene State Ledger + desensitized current boundaries
                    b_msgs = build_beat_expand_messages(
                        beat=beat_for_prompt,
                        beat_index=idx,
                        total_beats=total_beats,
                        written_so_far=full_written_acc,
                        platform_style=payload.platform_style,
                        style_block="",
                        global_style_block=global_style,
                        scene_style_block=scene_style,
                        world_bible=ctx["world_bible_static"],
                        world_bible_dynamic=ctx["world_bible_dynamic"],
                        prev_memory=prev_memory,
                        open_foreshadows=open_foreshadows,
                        character_matrix=ctx["character_matrix_static"],
                        character_matrix_dynamic=ctx["character_matrix_dynamic"],
                        character_voices=ctx["character_voices"],
                        self_book_recalls=ctx["self_book_recalls"],
                        lorebook_text=lorebook_text,
                        ledger_text=ledger_text,
                        benchmark_guide=benchmark_guide,
                        reference_snippets=reference_snippets,
                        formulas=formulas,
                        style_anchors=beat_anchors or style_anchors,
                        past_beats_summary=past_beats_summary,
                        scene_state=live_scene_state,
                        avoid_phrases=avoid_phrases,
                        # 章级种子在循环外统一算好：同章各拍 seed 一致（system 逐字节相同，命中 prefix cache），
                        # 不同章轮换不同的"白金质感"范例，避免同一意象跨章复读。
                        example_seed=example_seed,
                        genre=ctx["project_genre"],
                        benchmark_scene_dna=bench_scene_dna,
                        outline_context=ctx.get("outline_stage_context", ""),
                    )
                    beat_buf: List[str] = []
                    async for token in stream_chat_completion(
                        b_msgs,
                        temperature=sampling["temperature"],
                        frequency_penalty=sampling["frequency_penalty"],
                        top_p=sampling.get("top_p"),
                        presence_penalty=sampling["presence_penalty"],
                        repeat_penalty=sampling.get("repeat_penalty"),
                        max_tokens=max(500, int(beat_word_budget * 2.0)),
                        tier="writer",
                        scene="writer.director_beat_expand",
                        scene_detail=f"第{idx}/{total_beats}拍 ({b_scene})",
                    ):
                        if await request.is_disconnected():
                            return
                        beat_buf.append(token)
                        yield f"data: {json.dumps({'type': 'token', 'content': token}, ensure_ascii=False)}\n\n"

                    raw_beat_text = "".join(beat_buf).strip()
                    deduped_beat_text = dedupe_beat_repetition(raw_beat_text, full_written_acc)
                    dedup_changed = deduped_beat_text != raw_beat_text
                    # Run micro de-AI gate and Scene State Tracker (sequential on local single-GPU queues to avoid contention timeouts)
                    if idx < total_beats:
                        if is_local_tier_configured("fast"):
                            final_beat_text, de_ai_score, applied, gate_rep = await _run_beat_de_ai_gate(
                                deduped_beat_text,
                                enabled=payload.auto_de_ai_gate,
                                voice_anchor=ctx["character_voices"],
                                exit_handoff=str(beat.get("exit_handoff") or ""),
                                platform_style=payload.platform_style,
                                ignore_terms=ctx.get("ignore_terms"),
                                track_label=ctx.get("project_genre", ""),
                                style_hint=global_style,
                            )
                            live_scene_state = await _update_scene_state_after_beat(final_beat_text, live_scene_state, idx)
                        else:
                            (final_beat_text, de_ai_score, applied, gate_rep), live_scene_state = await asyncio.gather(
                                _run_beat_de_ai_gate(
                                    deduped_beat_text,
                                    enabled=payload.auto_de_ai_gate,
                                    voice_anchor=ctx["character_voices"],
                                    exit_handoff=str(beat.get("exit_handoff") or ""),
                                    platform_style=payload.platform_style,
                                    ignore_terms=ctx.get("ignore_terms"),
                                    track_label=ctx.get("project_genre", ""),
                                    style_hint=global_style,
                                ),
                                _update_scene_state_after_beat(deduped_beat_text, live_scene_state, idx),
                            )
                    else:
                        final_beat_text, de_ai_score, applied, gate_rep = await _run_beat_de_ai_gate(
                            deduped_beat_text,
                            enabled=payload.auto_de_ai_gate,
                            voice_anchor=ctx["character_voices"],
                            exit_handoff=str(beat.get("exit_handoff") or ""),
                            platform_style=payload.platform_style,
                            ignore_terms=ctx.get("ignore_terms"),
                            track_label=ctx.get("project_genre", ""),
                            style_hint=global_style,
                        )
                    beat_texts.append(final_beat_text)
                    if applied > 0 or dedup_changed or final_beat_text != raw_beat_text:
                        refined_full = "\n\n".join(beat_texts)
                        yield f"data: {json.dumps({'type': 'beat_refined', 'beat_index': idx, 'content': final_beat_text, 'full_content': refined_full, 'applied_patches': max(applied, 1 if dedup_changed else 0), 'de_ai_score': de_ai_score}, ensure_ascii=False)}\n\n"

                    if idx < total_beats and live_scene_state:
                        yield f"data: {json.dumps({'type': 'scene_state', 'beat_index': idx, 'state': live_scene_state}, ensure_ascii=False)}\n\n"

                    yield f"data: {json.dumps({'type': 'beat_done', 'beat_index': idx, 'beat_no': beat.get('beat_no', idx), 'content': final_beat_text, 'de_ai_score': de_ai_score, 'style_metrics': gate_rep.get('style_metrics', {})}, ensure_ascii=False)}\n\n"

                    past_beats_summary.append(_summarize_consumed_beat(beat, idx))
                    full_written_acc = (full_written_acc + "\n\n" + final_beat_text).strip()

                final_full = "\n\n".join(beat_texts).strip()
                if final_full:
                    final_full = re.sub(r"([\u4e00-\u9fff])$", r"\1。", final_full)
                    _ch_fast_mob = payload.platform_style in ("fanqie_fast", "feilu_cool", "urban_brainhole")
                    # Chapter-level safety net: catch cross-beat accumulated metaphors / repeated adverbs / end defects
                    if payload.auto_de_ai_gate:
                        merged_rep = run_de_ai_check(final_full, platform_style=payload.platform_style, ignore_terms=ctx.get("ignore_terms"))
                        if int(merged_rep.get("score", 100)) < 90:
                            patched_ch, ch_score, ch_applied, _ = await _run_beat_de_ai_gate(
                                final_full,
                                enabled=True,
                                voice_anchor=ctx["character_voices"],
                                exit_handoff="",
                                platform_style=payload.platform_style,
                                ignore_terms=ctx.get("ignore_terms"),
                                track_label=ctx.get("project_genre", ""),
                                style_hint=global_style,
                            )
                            if ch_applied > 0 and patched_ch and ch_score >= int(merged_rep.get("score", 0)):
                                final_full = re.sub(r"([\u4e00-\u9fff])$", r"\1。", patched_ch.strip())
                    final_full = dedupe_beat_repetition(final_full)
                    final_full, _deduped_dir = dedupe_near_duplicate_paragraphs(final_full)
                    final_full = balance_paragraphs_lossless(
                        final_full,
                        max_chars=96 if _ch_fast_mob else 145,
                        target_min=36 if _ch_fast_mob else 45,
                        target_max=56 if _ch_fast_mob else 68,
                        merge_choppy_runs=_ch_fast_mob,
                    )
                actual_chars = len(re.sub(r"\s+", "", final_full))
                if final_full.strip():
                    try:
                        from ..services.ai_history_service import save_ai_history
                        save_ai_history(
                            kind="writer_generate:director_craft",
                            content=final_full,
                            title=f"导演分拍精写 · {len(beats)} 拍 ({actual_chars}字)",
                            project_id=payload.project_id,
                            chapter_id=payload.chapter_id,
                            meta={"mode": "director_craft", "actual_chars": actual_chars, "target_words": payload.target_words, "beats_count": len(beats)},
                        )
                    except Exception as _persist_exc:
                        import logging
                        logging.getLogger(__name__).warning("save_ai_history failed (director_craft): %s", _persist_exc)
                complete_task(_dc_tid, detail=f"导演分拍精写完成（共 {len(beats)} 拍 · 实测 {actual_chars} 字）", result={"content": final_full, "actual_chars": actual_chars, "chapter_id": payload.chapter_id, "project_id": payload.project_id, "mode": "director_craft"})
                dc_done_payload: Dict[str, Any] = {'type': 'done', 'content': final_full, 'beat_texts': beat_texts, 'actual_chars': actual_chars, 'target_words': payload.target_words, 'triggered_entities': [e['name'] for e in lorebook_entities]}
                if outline_gate_warning:
                    dc_done_payload['outline_gate_warning'] = outline_gate_warning
                yield f"data: {json.dumps(dc_done_payload, ensure_ascii=False)}\n\n"
            except asyncio.CancelledError:
                from ..services.task_manager import cancel_task

                cancel_task(_dc_tid)
                return
            except Exception as exc:
                fail_task(_dc_tid, str(exc))
                yield f"data: {json.dumps({'type': 'error', 'detail': str(exc)}, ensure_ascii=False)}\n\n"

        return StreamingResponse(director_craft_stream(), media_type="text/event-stream", headers=_SSE_HEADERS)

    reg_bench_scene_dna = (
        load_benchmark_scene_dna(benchmark_report_id, scene_type=detected_scene)
        if benchmark_report_id > 0
        else ""
    )
    regular_avoid_phrases = list(dict.fromkeys(
        extract_overused_phrases_local(payload.draft_text or "", min_count=3, ignore_terms=ctx.get("ignore_terms")) + list(ctx.get("prev_avoid_phrases") or [])
    ))[:8]
    messages = build_writer_messages(
        mode=payload.mode,
        platform_style=payload.platform_style,
        reference_focus=payload.reference_focus,
        target_words=payload.target_words,
        instruction=payload.instruction,
        draft_text=payload.draft_text,
        selected_text=payload.selected_text,
        chapter_outline=chapter_outline,
        reference_snippets=reference_snippets,
        world_bible=world_bible,
        world_bible_static=ctx["world_bible_static"],
        world_bible_dynamic=ctx["world_bible_dynamic"],
        character_matrix=character_matrix,
        character_matrix_static=ctx["character_matrix_static"],
        character_matrix_dynamic=ctx["character_matrix_dynamic"],
        style_fingerprint=style_fingerprint,
        style_scene=payload.style_scene,
        prev_memory=prev_memory,
        volume_memory=volume_memory,
        open_foreshadows=open_foreshadows,
        benchmark_guide=benchmark_guide,
        benchmark_scene_dna=reg_bench_scene_dna,
        style_anchors=style_anchors,
        lorebook_entities=lorebook_entities,
        lorebook_relations=lorebook_relations,
        ledger_items=ledger_items,
        formulas=formulas,
        character_voices=ctx["character_voices"],
        self_book_recalls=ctx["self_book_recalls"],
        genre=ctx["project_genre"],
        example_seed=int(payload.project_id or 0),
        avoid_phrases=regular_avoid_phrases,
        outline_context=ctx.get("outline_stage_context", ""),
    )

    # P0-2: max_tokens 是输出上限而非字数目标。中文约 1 字≈1.3~1.5 token，1.8 系数留余量但不放纵；
    # 去掉旧的 2400 下限兜底（曾让 300 字目标拿到 ≈1600 字预算，必然超写）。
    estimated_tokens = max(400, min(16000, int(payload.target_words * 1.8)))
    gen_sampling = get_scene_sampling_params(detected_scene, is_local=is_local_tier_configured("writer"))

    async def event_stream():
        from ..services.task_manager import cancel_task, complete_task, create_task, fail_task

        mode_label_map = {
            "expand_outline": "按章纲扩写",
            "continue": "接续草稿",
            "imitate_style": "仿写桥段",
            "beat_sheet": "生成节拍骨架",
            "partial_rewrite": "局部选中改写",
        }
        _gen_task = create_task(
            task_type="writer_generate",
            title=f"写作生成：{mode_label_map.get(payload.mode, payload.mode)} ({payload.target_words}字)",
            detail="正在流式生成正文...",
            progress=15,
        )
        _gen_tid = _gen_task["id"]
        if outline_gate_warning:
            yield f"data: {json.dumps({'type': 'meta', 'outline_gate_warning': outline_gate_warning}, ensure_ascii=False)}\n\n"
        full_text = []
        try:
            mode_scene_map = {
                "expand_outline": "writer.generate_expand_outline",
                "continue": "writer.generate_continue",
                "beat_sheet": "writer.generate_beat_sheet",
                "rewrite": "writer.generate_rewrite",
            }
            gen_scene = mode_scene_map.get(payload.mode, "writer.generate")
            async for token in stream_chat_completion(
                messages,
                temperature=gen_sampling["temperature"],
                frequency_penalty=gen_sampling["frequency_penalty"],
                top_p=gen_sampling.get("top_p"),
                presence_penalty=gen_sampling["presence_penalty"],
                repeat_penalty=gen_sampling.get("repeat_penalty"),
                max_tokens=estimated_tokens,
                scene=gen_scene,
                scene_detail=f"{payload.mode} ({detected_scene})",
            ):
                if await request.is_disconnected():
                    cancel_task(_gen_tid)
                    return
                full_text.append(token)
                yield f"data: {json.dumps({'type': 'token', 'content': token}, ensure_ascii=False)}\n\n"
            raw_final = "".join(full_text)
            de_ai_score: Optional[int] = None
            if payload.mode != "beat_sheet" and raw_final.strip():
                refined_text, de_ai_score, applied, _rep = await _run_beat_de_ai_gate(
                    raw_final,
                    enabled=payload.auto_de_ai_gate,
                    voice_anchor=ctx["character_voices"],
                )
                if applied > 0:
                    yield f"data: {json.dumps({'type': 'beat_refined', 'content': refined_text, 'full_content': refined_text, 'applied_patches': applied, 'de_ai_score': de_ai_score}, ensure_ascii=False)}\n\n"
                final_text = refined_text
            else:
                final_text = raw_final
            if payload.mode != "beat_sheet" and final_text.strip():
                final_text, _deduped_norm = dedupe_near_duplicate_paragraphs(final_text)
                if getattr(payload, "balance_paragraphs", True):
                    final_text = balance_paragraphs_lossless(final_text)
            # P0-2: 回写实测字数，供前端进度条与用户核对，形成字数闭环。
            actual_chars = len(re.sub(r"\s+", "", final_text))
            done_payload: Dict[str, Any] = {
                "type": "done",
                "content": final_text,
                "actual_chars": actual_chars,
                "target_words": payload.target_words,
                "triggered_entities": [e["name"] for e in lorebook_entities],
            }
            if de_ai_score is not None:
                done_payload["de_ai_score"] = de_ai_score
            if outline_gate_warning:
                done_payload["outline_gate_warning"] = outline_gate_warning
            if final_text.strip():
                try:
                    from ..services.ai_history_service import save_ai_history
                    save_ai_history(
                        kind=f"writer_generate:{payload.mode}",
                        content=final_text,
                        title=f"{mode_label_map.get(payload.mode, payload.mode)} ({actual_chars}字)",
                        project_id=payload.project_id,
                        chapter_id=payload.chapter_id,
                        meta={"mode": payload.mode, "actual_chars": actual_chars, "target_words": payload.target_words, "de_ai_score": de_ai_score},
                    )
                except Exception as _persist_exc:
                    import logging
                    logging.getLogger(__name__).warning("save_ai_history failed (%s): %s", payload.mode, _persist_exc)
            if payload.mode != "beat_sheet" and payload.chapter_id and final_text.strip():
                try:
                    with db_session() as _pconn:
                        _prow = _pconn.execute("SELECT content, chapter_num, project_id FROM chapters WHERE id = ?", (payload.chapter_id,)).fetchone()
                    if _prow is not None and (_prow["content"] or "").strip():
                        from ..services.ai_history_service import save_snapshot
                        _trig_map = {"polish": "润色", "rewrite": "重生成", "expand": "微调", "continue": "微调", "draft": "首写"}
                        _trig = _trig_map.get(payload.mode, "重生成")
                        save_snapshot(kind="chapter_snapshot:content", content=str(_prow["content"]), title=f"覆盖前备份 · 第{_prow['chapter_num']}章正文", trigger=_trig, project_id=payload.project_id or _prow["project_id"], chapter_id=payload.chapter_id, new_content=final_text)
                except Exception:
                    pass
            outline_persisted = False
            if payload.mode == "beat_sheet" and payload.chapter_id and final_text.strip():
                try:
                    from datetime import datetime, timezone
                    _now_iso = datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds")
                    with db_session() as _conn:
                        _row = _conn.execute("SELECT outline, chapter_num, project_id, is_locked, outline_locked, content_locked FROM chapters WHERE id = ?", (payload.chapter_id,)).fetchone()
                        if _row is not None:
                            _old_outline = (_row["outline"] or "").strip()
                            if _old_outline and _old_outline != final_text.strip():
                                try:
                                    from ..services.ai_history_service import save_snapshot
                                    save_snapshot(kind="chapter_outline_snapshot", content=_old_outline, title=f"覆盖前备份 · 第{_row['chapter_num']}章细纲", trigger="重生成", project_id=payload.project_id or _row["project_id"], chapter_id=payload.chapter_id, new_content=final_text, extra_meta={"reason": "beat_sheet_replace"})
                                except Exception:
                                    pass
                            from ..services.safety_guard_service import check_chapter_lock_reason, mark_downstream_dirty
                            _lerr = check_chapter_lock_reason(_row, ["outline"])
                            if _lerr:
                                done_payload["outline_persisted"] = False
                                done_payload["outline_skip_reason"] = _lerr
                            else:
                                _conn.execute("UPDATE chapters SET outline = ?, updated_at = ? WHERE id = ?", (final_text, _now_iso, payload.chapter_id))
                                if _old_outline != final_text.strip():
                                    mark_downstream_dirty(int(payload.project_id or _row["project_id"]), source_type="chapter_outline", source_key=str(payload.chapter_id), source_label=f"第{_row['chapter_num']}章细纲", new_text=final_text, conn=_conn)
                                _conn.commit()
                                outline_persisted = True
                    if outline_persisted:
                        done_payload["outline_persisted"] = True
                except Exception as _ol_exc:
                    import logging
                    logging.getLogger(__name__).warning("persist beat_sheet outline failed: %s", _ol_exc)
            complete_task(_gen_tid, detail=f"生成完成（实测 {actual_chars} 字）", result={"content": final_text, "actual_chars": actual_chars, "chapter_id": payload.chapter_id, "project_id": payload.project_id, "mode": payload.mode, "outline_persisted": outline_persisted})
            yield f"data: {json.dumps(done_payload, ensure_ascii=False)}\n\n"
        except asyncio.CancelledError:
            cancel_task(_gen_tid)
            return
        except Exception as exc:
            fail_task(_gen_tid, str(exc))
            yield f"data: {json.dumps({'type': 'error', 'detail': str(exc)}, ensure_ascii=False)}\n\n"

    return StreamingResponse(event_stream(), media_type="text/event-stream", headers=_SSE_HEADERS)


@router.post("/inline-action")
async def inline_action(payload: WriterVariantsRequest):
    lorebook_text = ""
    if payload.project_id:
        matched = match_lorebook_entities(payload.project_id, f"{payload.selected_text}\n{payload.draft_context[-500:]}")
        lorebook_text = "\n".join(
            f"[{e['category']}] {e['name']} ({e['status']}): {e['description']}" for e in matched
        )

    if payload.action == "rewrite_variants":
        # 划词精修：把作者的额外要求融入两个版本的变体提示，避免仅靠通用模板。
        author_requirement = payload.instruction.strip()
        author_hint_suffix = f"\n【作者要求】{author_requirement}" if author_requirement else ""
        m1 = build_inline_action_messages(
            payload.action,
            payload.selected_text,
            payload.draft_context,
            lorebook_text,
            payload.instruction,
            variant_hint=f"【版本A：短句快节奏、强动作白描、零废话】{author_hint_suffix}",
        )
        m2 = build_inline_action_messages(
            payload.action,
            payload.selected_text,
            payload.draft_context,
            lorebook_text,
            payload.instruction,
            variant_hint=f"【版本B：强情绪张力、感官压迫与环境交互】{author_hint_suffix}",
        )
        v1, v2 = await asyncio.gather(
            chat_completion(m1, temperature=0.75, scene="writer.inline_rewrite_variants", scene_detail="版本A"),
            chat_completion(m2, temperature=0.85, scene="writer.inline_rewrite_variants", scene_detail="版本B"),
        )
        return {"variants": [v1.strip(), v2.strip()], "action": payload.action}

    msgs = build_inline_action_messages(
        payload.action,
        payload.selected_text,
        payload.draft_context,
        lorebook_text,
        payload.instruction,
    )
    res = await chat_completion(
        msgs,
        temperature=0.65,
        tier="architect" if payload.action == "check_conflict" else "writer",
        scene="writer.inline_action",
        scene_detail=payload.action,
    )
    return {"variants": [res.strip()], "action": payload.action}


def _deterministic_punct_repair(target: Dict[str, Any], current_line: str) -> Optional[str]:
    """Zero-token monotonic repair for unambiguous clustered punctuation."""
    if target.get("kind") != "clustered_punct":
        return None
    fixed = re.sub(r"[，。；：、]{2,}", lambda m: m.group(0)[0], current_line)
    fixed = re.sub(r"[，；：、]([！？])", r"\1", fixed)
    fixed = re.sub(r"([！？])[，；：、]", r"\1", fixed)
    fixed = re.sub(r"[！？]{3,}", lambda m: m.group(0)[:2], fixed)
    return fixed if fixed != current_line else None


def apply_deterministic_surgical_repair(
    text: str,
    platform_style: str = "qidian_classic",
    ignore_terms: Optional[Any] = None,
    world_bible: str = "",
) -> Dict[str, Any]:
    return run_surgical_repair_loop(
        text,
        repair_fn=_deterministic_punct_repair,
        max_rounds=6,
        platform_style=platform_style,
        ignore_terms=ignore_terms,
        world_bible=world_bible,
    )


@router.post("/de-ai-check")
def check_de_ai(payload: DeAiCheckRequest):
    wb = getattr(payload, "world_bible", None)
    rep = run_de_ai_check(
        payload.text,
        world_bible=wb,
    )
    if isinstance(rep, dict):
        rep["opening_hook"] = check_opening_hook(
            payload.text,
            ch_num=int(getattr(payload, "ch_num", 1) or 1),
        )
        rep["repair_targets"] = build_surgical_repair_targets(
            rep,
            text=payload.text,
            world_bible=wb or "",
        )
        canon_names = getattr(payload, "canon_names", None)
        if canon_names:
            rep["name_drift_hits"] = detect_character_name_drift(payload.text, list(canon_names))
        title = getattr(payload, "title", None)
        if title is not None:
            ok, reasons = validate_chapter_title(
                title,
                recent_titles=list(getattr(payload, "recent_titles", None) or ()),
            )
            rep["title_validation"] = {"ok": ok, "reasons": reasons}
        rep["unexpected_english_hits"] = detect_unexpected_english(payload.text)
    return rep


@router.post("/de-ai-rewrite")
async def rewrite_de_ai(payload: DeAiRewriteRequest, request: Request):
    messages = build_de_ai_rewrite_messages(payload.text, payload.issues_summary)

    async def event_stream():
        full_text = []
        try:
            async for token in stream_chat_completion(
                messages,
                temperature=0.55,
                scene="writer.de_ai_rewrite",
            ):
                if await request.is_disconnected():
                    return
                full_text.append(token)
                yield f"data: {json.dumps({'type': 'token', 'content': token}, ensure_ascii=False)}\n\n"
            yield f"data: {json.dumps({'type': 'done', 'content': ''.join(full_text)}, ensure_ascii=False)}\n\n"
        except asyncio.CancelledError:
            return
        except Exception as exc:
            yield f"data: {json.dumps({'type': 'error', 'detail': str(exc)}, ensure_ascii=False)}\n\n"

    return StreamingResponse(event_stream(), media_type="text/event-stream", headers=_SSE_HEADERS)


@router.post("/director-refine")
async def director_refine(payload: DirectorRefineRequest):
    graph_context = ""
    character_matrix = ""
    world_bible = ""
    ledger_text = ""
    style_fingerprint = ""
    project_genre = ""
    if payload.project_id:
        mem = assemble_writer_memory(
            project_id=payload.project_id,
            chapter_id=payload.chapter_id,
            chapter_outline="",
            draft_text=payload.text,
            instruction="",
            include_world_bible=True,
            include_characters=True,
            include_style_fingerprint=True,
            include_prev_memory=True,
            include_lorebook=True,
        )
        world_bible = mem["world_bible"]
        project_genre = str(mem.get("project_genre") or "")
        character_matrix = mem["character_matrix"]
        style_fingerprint = resolve_style_fingerprint_for_scene(
            mem["style_fingerprint"],
            style_scene="auto",
            hint_text=payload.text[:600],
        ) if mem["style_fingerprint"].strip() else ""
        lines = [
            f"[{e['category']}] {e['name']} ({e['status']}): {e['description']}"
            for e in mem["lorebook_entities"]
        ]
        lines.extend(
            [f"{r['source_name']} -[{r['relation_type']}]-> {r['target_name']}" for r in mem["lorebook_relations"]]
        )
        if mem.get("prev_memory", "").strip():
            lines.append("\n【前文剧情记忆（跨章一致性核对基准）】\n" + mem["prev_memory"][:1600])
        if mem.get("open_foreshadows", "").strip():
            lines.append("\n【未回收长线伏笔】\n" + mem["open_foreshadows"][:800])
        graph_context = "\n".join(lines)
        ledger_text = "\n".join(
            f"- [{it.get('category')}] {it.get('item_name')}: {it.get('text_value') or str(it.get('numeric_value', 0)) + str(it.get('unit', ''))} ({it.get('notes', '')})"
            for it in mem["ledger_items"]
        )

    from ..services.ai_history_service import save_ai_history
    from ..services.task_manager import tracked_task_context

    async with tracked_task_context(
        task_type="director_refine",
        title="导演多智能体审稿精修",
        detail="逻辑官 / 三人试读团 / 声纹官并发审稿并生成局部精修补丁...",
        done_detail="导演审稿报告已生成并存档",
    ):
        report = await run_director_pipeline(
            text=payload.text,
            graph_context=graph_context,
            character_matrix=character_matrix,
            world_bible=world_bible,
            ledger_text=ledger_text,
            style_fingerprint=style_fingerprint,
            auto_patch=payload.auto_patch,
            genre=project_genre,
        )
    try:
        sc = report.get("scores") or {}
        save_ai_history(
            kind="director_report",
            content=report,
            title=f"导演审稿 · 逻辑{sc.get('logic', 0)} / 爽点{sc.get('thrill', 0)} / 质感{sc.get('craft', 0)}",
            project_id=payload.project_id,
            chapter_id=payload.chapter_id,
            meta={"scores": sc, "patches_count": len(report.get("surgical_patches") or [])},
        )
    except Exception:
        pass
    return report


@router.post("/slash-beat")
async def slash_beat(payload: SlashBeatRequest, request: Request):
    lorebook_text = ""
    style_fingerprint = ""
    character_voices = ""
    hint_text = f"{payload.beat_instruction}\n{payload.preceding_text[-600:]}"
    if payload.project_id:
        style_raw = ""
        with db_session() as conn:
            proj = conn.execute(
                "SELECT style_fingerprint FROM projects WHERE id = ?", (payload.project_id,)
            ).fetchone()
            if proj:
                style_raw = str(proj["style_fingerprint"] or "")
            eff_ch = 9999
            if payload.chapter_id:
                ch = conn.execute(
                    "SELECT chapter_num FROM chapters WHERE id = ?", (payload.chapter_id,)
                ).fetchone()
                if ch:
                    eff_ch = ch["chapter_num"]
        ents, _ = get_chapter_subgraph(payload.project_id, eff_ch, hint_text)
        lorebook_text = "\n".join(f"[{e['category']}] {e['name']} ({e['status']}): {e['description']}" for e in ents)
        if style_raw.strip():
            style_fingerprint = resolve_style_fingerprint_for_scene(style_raw, hint_text=hint_text)
        character_voices = load_character_voices_block(payload.project_id, hint_text=hint_text, limit=5)

    context_blocks = [
        block for block in (
            f"【文风指纹（必须严格执行）】\n{style_fingerprint}" if style_fingerprint else "",
            f"【角色声纹（贴合人物自然语气、分寸与称呼；一般人物勿强加口癖或习惯性小动作）】\n{character_voices}" if character_voices else "",
            f"【动态世界书】\n{lorebook_text}" if lorebook_text else "",
        ) if block
    ]
    context_prefix = ("\n".join(context_blocks) + "\n") if context_blocks else ""

    messages = [
        {
            "role": "system",
            "content": (
                "你是 NovelCrafter 风格的极速节拍写作助手。根据作者在光标处输入的 `/` 节拍指令，"
                "无缝接续前文写出 150~350 字高质感、零 AI 味的小说正文片段。直接输出正文，不要输出任何解释。\n"
                "【去AI闸门】严禁“嘴角微微上扬/眼神微眯/空气仿佛凝固/心中暗想/不由得”等套壳词，"
                "禁止抽象心理直述与升华式结尾；用具体动作、物件交互和带潜台词的对话收尾。"
            ),
        },
        {
            "role": "user",
            "content": f"""{context_prefix}【前文】
{slice_block_aligned_tail(payload.preceding_text, min_keep=900, max_keep=1500)}

【节拍指令】
{payload.beat_instruction}

{f'【后文衔接参考】\n{payload.following_text[:400]}' if payload.following_text else ''}""",
        },
    ]

    async def event_stream():
        full_text: List[str] = []
        try:
            async for token in stream_chat_completion(
                messages,
                temperature=0.78,
                max_tokens=700,
                scene="writer.slash_beat",
            ):
                if await request.is_disconnected():
                    return
                full_text.append(token)
                yield f"data: {json.dumps({'type': 'token', 'content': token}, ensure_ascii=False)}\n\n"
            raw_text = "".join(full_text)
            # 复用节拍级去AI闸门：零成本检测 + 必要时四级容错微手术，分数只升不降。
            refined, de_ai_score, patch_count, _report = await _run_beat_de_ai_gate(raw_text)
            yield f"data: {json.dumps({'type': 'beat_refined', 'content': refined, 'de_ai_score': de_ai_score, 'patch_count': patch_count}, ensure_ascii=False)}\n\n"
            yield f"data: {json.dumps({'type': 'done', 'content': refined, 'de_ai_score': de_ai_score}, ensure_ascii=False)}\n\n"
        except asyncio.CancelledError:
            return
        except Exception as exc:
            yield f"data: {json.dumps({'type': 'error', 'detail': str(exc)}, ensure_ascii=False)}\n\n"

    return StreamingResponse(event_stream(), media_type="text/event-stream", headers=_SSE_HEADERS)


@router.post("/compliance-check")
def compliance_check(payload: ComplianceCheckRequest):
    if not payload.enabled:
        return {"passed": True, "hit_count": 0, "hits": [], "active_poison_rules": [], "skipped": True}
    return run_compliance_check(payload.text, project_id=payload.project_id)


@router.post("/ghost-complete")
async def ghost_complete(payload: GhostCompleteRequest):
    """V4.0 Copilot Ghost Text: ultra-fast 1-2 sentence inline continuation for Tab-accept in the editor."""
    tail = slice_block_aligned_tail(payload.preceding_text, min_keep=800, max_keep=1400)
    style_hint = ""
    if payload.project_id:
        exemplars = load_author_exemplars(payload.project_id, scene_type=payload.style_scene, limit=1)
        if exemplars:
            style_hint = f"\n【作者本人文风参考（只学节奏与短句，勿抄内容）】\n{exemplars[0]['content'][:220]}\n"
    msgs = [
        {
            "role": "system",
            "content": (
                "你是男频网文极速行内续写补全助手（Copilot Ghost Text）。\n"
                "请紧接作者光标前的最后一个字，自然续写 1~2 句（约 30~75 字）高质感正文动作或对话。\n"
                "严禁重复光标前已写文字，严禁使用“嘴角微微上扬/眼神微眯/空气仿佛凝固/心中暗想”等 AI 套壳词，严禁输出任何解释或引号包裹。"
            ),
        },
        {
            "role": "user",
            "content": f"{f'【本章章纲参考】{payload.chapter_outline[:300]}\n' if payload.chapter_outline else ''}{style_hint}【光标前正文】\n{tail}",
        },
    ]
    raw = await chat_completion(
        msgs,
        temperature=0.72,
        max_tokens=120,
        tier="fast",
        scene="writer.ghost_complete",
    )
    cleaned = re.sub(r"<think>[\s\S]*?</think>", "", raw or "", flags=re.IGNORECASE).strip()
    cleaned = cleaned.strip("`").strip()
    return {"suggestion": cleaned[:160]}


@router.post("/beat-variants")
async def generate_beat_variants(payload: BeatVariantsRequest):
    """V4.0 Best-of-N High-Climax Beat Explorer: generate 2-3 contrasting takes and rank by local De-AI quality."""
    class _Shim:
        project_id = payload.project_id
        chapter_id = payload.chapter_id
        chapter_outline = ""
        draft_text = payload.written_so_far
        instruction = ""
        include_world_bible = True
        include_characters = True
        include_style_fingerprint = True
        include_prev_memory = True
        include_lorebook = True
        reference_chunk_ids: List[int] = []
        formula_ids: List[int] = []

    ctx = _load_writer_context(_Shim())
    b_scene = str(payload.beat.get("scene_type") or "thrill")
    global_style, scene_style = _split_style_blocks(ctx["style_fingerprint"], b_scene)
    anchors = await _fetch_style_anchors_with_benchmark(
        ctx["benchmark_report_id"], b_scene, str(payload.beat.get("goal") or ""), project_id=payload.project_id
    )
    avoid_phrases = extract_overused_phrases_local(payload.written_so_far, min_count=3)

    angles = [
        ("冷峻压迫版", "切入角度：极致克制冷峻、短句爆破、用沉默与细微物件声响制造高压压迫感。", 0.72),
        ("强爽爆发版", "切入角度：情绪释放拉满、先抑后扬信息差猛烈反杀、强化旁观者真实动作震惊链。", 0.84),
        ("悬疑暗涌版", "切入角度：感官细节与潜台词拉扯、表面不动声色暗中埋刺、结尾留强悬念定格。", 0.78),
    ][: payload.variant_count]

    async def _gen_one(label: str, angle_note: str, temp: float) -> Dict[str, Any]:
        beat_copy = {**payload.beat, "dialogue_tone": f"{payload.beat.get('dialogue_tone', '')} {angle_note}".strip()}
        msgs = build_beat_expand_messages(
            beat=beat_copy,
            beat_index=payload.beat_index,
            total_beats=payload.total_beats,
            written_so_far=payload.written_so_far,
            platform_style=payload.platform_style,
            style_block="",
            global_style_block=global_style,
            scene_style_block=scene_style,
            world_bible=ctx["world_bible_static"],
            world_bible_dynamic=ctx["world_bible_dynamic"],
            prev_memory=ctx["prev_memory"],
            open_foreshadows=ctx["open_foreshadows"],
            character_matrix=ctx["character_matrix_static"],
            character_matrix_dynamic=ctx["character_matrix_dynamic"],
            character_voices=ctx["character_voices"],
            self_book_recalls=ctx["self_book_recalls"],
            lorebook_text=ctx["lorebook_text"],
            ledger_text=ctx["ledger_text"],
            benchmark_guide=ctx["benchmark_guide"],
            style_anchors=anchors,
            past_beats_summary=payload.past_beats_summary,
            scene_state=payload.scene_state,
            avoid_phrases=avoid_phrases,
            genre=ctx["project_genre"],
        )
        raw = await chat_completion(
            msgs,
            temperature=temp,
            frequency_penalty=0.32,
            presence_penalty=0.22,
            tier="writer",
            scene="writer.beat_variants",
            scene_detail=label,
        )
        clean = re.sub(r"<think>[\s\S]*?</think>", "", raw or "", flags=re.IGNORECASE).strip()
        rep = run_de_ai_check(clean)
        return {
            "label": label,
            "content": clean,
            "de_ai_score": int(rep.get("score", 80)),
            "style_metrics": rep.get("style_metrics", {}),
            "char_count": len(re.sub(r"\s+", "", clean)),
        }

    variants = await asyncio.gather(*[_gen_one(lbl, note, t) for lbl, note, t in angles])
    ranked = sorted(variants, key=lambda x: (-x["de_ai_score"], -x["char_count"]))
    return {"variants": ranked}


@router.post("/dialogue-theater")
async def run_dialogue_theater(payload: DialogueTheaterRequest):
    """V4.0 Dialogue Theater Sandbox: role-play 2-4 characters with distinct voice cards & epistemic blind spots."""
    voice_block = ""
    char_matrix = ""
    world_ctx = ""
    outline_ctx = ""
    if payload.project_id:
        hint = " ".join(payload.characters) + " " + payload.conflict_setup
        voice_block = load_character_voices_block(payload.project_id, hint_text=hint, limit=6)
        with db_session() as conn:
            proj = conn.execute("SELECT world_bible, character_matrix, total_outline, volume_outlines FROM projects WHERE id = ?", (payload.project_id,)).fetchone()
            if proj:
                from ..services.memory_service import select_outline_stage_slice, select_relevant_markdown_sections

                if proj["character_matrix"]:
                    char_matrix = select_relevant_markdown_sections(proj["character_matrix"], hint, max_chars=2200)
                if proj["world_bible"]:
                    world_ctx = select_relevant_markdown_sections(proj["world_bible"], hint, max_chars=1400, always_include_hints=("核心梗", "力量体系", "势力"))
                if (proj["volume_outlines"] or "").strip() or (proj["total_outline"] or "").strip():
                    outline_ctx = select_outline_stage_slice(proj["total_outline"] or "", proj["volume_outlines"] or "", None, hint, max_chars=1200)

    chars_str = "、".join(payload.characters)
    msgs = [
        {
            "role": "system",
            "content": (
                "你是顶级网文群像编剧，正在「小黑屋对话飙戏沙盒」中演练一场高质量对手戏。\n"
                "要求：\n"
                "1. 区分每个角色的自然语气、分寸、身份称呼与潜台词，绝不千人一面（一般人物勿强加口癖或习惯性小动作）；\n"
                "2. 长短句结合、由对话意图与立场交锋驱动场面：在合适轮次穿插贴合处境的神态、动作或场景细节，合并“嗯/啊/是吗/然后呢”等纯过渡水词，避免一连串光秃秃念剧本式短对话；同时严禁每轮机械强加重复手部小动作（如搓手指、敲桌面、端茶停步等），砍掉无意义的“他冷笑道/他微微一笑道”；\n"
                "3. 严格遵守信息差：不知道底牌的角色只能按自己的误判试探与施压；\n"
                "4. 排版与标点规范：人物台词全用中文全角双引号、“某某说”就近贴住台词、换人说话必另起一段，慎用破折号；直接输出可直接拼入小说正文的高质感对话段落，不要加剧本式角色冒号前缀。"
            ),
        },
        {
            "role": "user",
            "content": f"""【参演角色】{chars_str}
【本场冲突与场景】{payload.conflict_setup}
【信息差与盲区】{payload.hidden_info_gap or '各方互相试探，主角藏着未亮出的底牌'}
【交锋基调与轮数】{payload.tone}（约 {payload.turns} 轮来回交锋）
{f'\n【结构化角色声纹卡（贴合人物自然语气、分寸与称呼；一般人物勿强加口癖或习惯性小动作）】\n{voice_block}' if voice_block else ''}
{f'\n【世界观设定参考】\n{world_ctx}' if world_ctx else ''}\n{f'\n【总纲/分卷阶段参考】\n{outline_ctx}' if outline_ctx else ''}\n{f'\n【人物卡参考】\n{char_matrix}' if char_matrix else ''}""",
        },
    ]
    from ..services.ai_history_service import save_ai_history
    from ..services.task_manager import tracked_task_context

    async with tracked_task_context(
        task_type="dialogue_theater",
        title=f"小黑屋对话飙戏：{chars_str[:30]}",
        detail=f"正在演练 {payload.turns} 轮对手戏（{payload.tone}）...",
        done_detail="飙戏成稿已生成并存档",
    ):
        raw = await chat_completion(
            msgs,
            temperature=0.82,
            frequency_penalty=0.30,
            presence_penalty=0.25,
            tier="writer",
            scene="writer.dialogue_theater",
            scene_detail=chars_str[:60],
        )
    clean = re.sub(r"<think>[\s\S]*?</think>", "", raw or "", flags=re.IGNORECASE).strip()
    rep = run_de_ai_check(clean)
    res_obj = {
        "dialogue_text": clean,
        "de_ai_score": int(rep.get("score", 90)),
        "style_metrics": rep.get("style_metrics", {}),
    }
    try:
        save_ai_history(
            kind="dialogue_theater",
            content={
                **res_obj,
                "characters": payload.characters,
                "conflict_setup": payload.conflict_setup,
                "hidden_info_gap": payload.hidden_info_gap,
                "tone": payload.tone,
                "turns": payload.turns,
            },
            title=f"{chars_str[:36]} · {payload.tone[:14]}",
            project_id=payload.project_id,
            chapter_id=payload.chapter_id,
            meta={"de_ai_score": res_obj["de_ai_score"]},
        )
    except Exception:
        pass
    return res_obj


@router.post("/platform-format")
def platform_format(payload: PlatformFormatRequest):
    """V4.0 Commercial Platform Direct-Copy Formatter (Qidian / Fanqie / Feilu)."""
    return format_for_platform(payload.text, platform=payload.platform)

