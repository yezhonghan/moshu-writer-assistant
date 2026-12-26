"""Automated Webnovel Generation & Engine Quality Benchmark Suite (Golden Eval).

Supports two modes:
  1. Offline deterministic benchmark (default, zero API cost):
     Evaluates de-AI blacklist accuracy, short-paragraph ratio, dialogue ratio,
     4-tier surgical diff patch hit rate, epistemic isolation (zero future beat leakage),
     Prompt Prefix Caching byte-stability, cross-genre RAG 3.0 pattern recall, and
     isolated benchmark DNA slot replacement.
  2. Optional Live LLM benchmark (`--live`):
     Runs real T1 beat plan + T2 single-beat craft against the configured model in settings
     and scores actual generated prose quality.

Usage:
  python tests/eval_benchmark.py
  python tests/eval_benchmark.py --live
"""

from __future__ import annotations

import argparse
import asyncio
import atexit
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
from typing import Any, Dict, List

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

if "MOSHU_DATA_DIR" not in os.environ:
    _EVAL_TMP_DIR = Path(tempfile.mkdtemp(prefix="moshu_eval_"))
    os.environ["MOSHU_DATA_DIR"] = str(_EVAL_TMP_DIR)
    atexit.register(lambda: shutil.rmtree(_EVAL_TMP_DIR, ignore_errors=True))

from app.services.agent_pipeline import (  # noqa: E402
    apply_non_overlapping_surgical_patches,
    locate_excerpt_span,
    split_chapter_for_lossless_audit,
)
from app.services.graph_service import get_chapter_subgraph  # noqa: E402
from app.services.moshu_service import (  # noqa: E402
    build_beat_expand_messages,
    extract_overused_phrases_local,
    format_scene_state_block,
    get_scene_sampling_params,
    run_compliance_check,
    run_de_ai_check,
)
from app.services.llm_service import ThinkTagStreamFilter  # noqa: E402
from app.services.rag_service import analyze_chunk_local, detect_structural_patterns  # noqa: E402
from app.services.trend_deconstruct_service import (  # noqa: E402
    _sample_chapter_head_tail,
    _verify_exemplar_verbatim,
)


GOLDEN_PROSE_GOOD = """杯沿磕在案几上，茶水晃出半指宽的湿痕。

林寒把账簿往桌沿一推，抬眼看过去：“价钱不对。”

掌柜的笑声卡在喉咙里，手指在算盘珠子上停了一瞬：“小兄弟，黑市规矩向来如此，三枚灵石已经算照顾你了。”

“上个月收走这批血纹草的人，给的是十二枚。”林寒没起身，只把腰间那块缺了一角的木牌按在柜面上，“你要不要去后堂问问周管事？”

木牌磕在青石台面上，发出一声闷响。

掌柜的目光扫过那道焦黑刻痕，嘴唇动了动，半晌没吐出下半句话。门外走廊的脚步声恰好在此时停住。"""


GOLDEN_PROSE_BRAINHOLE = """周屿盯着神域里那群举着木锄开会的蜜蜂，沉默了足足三秒。

别人的眷族老老实实采蜜筑巢，他家这群玩意儿居然在研究怎么搞流水线？

【蜂群·变异】：采集效率+40%，附带“摸鱼议会”副作用，每日需消耗一份灵露。

“行吧，只要不罢工，血糯米照样管够。”周屿乐了，随手把刚攒下的两滴灵露弹进谷仓。

雾气散开的刹那，蜂王振翅嗡鸣，底下数十只工蜂整齐划一地举起了新打造的骨镰。隔壁班赵明刚凑过来看热闹，当场愣住：“不是，你这蜂群还带自己迭代工具的？”"""


GOLDEN_PROSE_BAD_AI = """他眼神微眯，指节发白，心中掀起惊涛骇浪，空气仿佛凝固了。

就在这时，他嘴角微微上扬，不是愤怒，而是冷笑。他顿了顿，缓缓吐出一口浊气，眼中闪过一丝寒芒。全场哗然，众人倒吸一口凉气，脸色铁青，瞳孔骤缩。下一刻，他知道这只是开始，命运的齿轮已经开始转动，全新的篇章即将拉开帷幕。"""


def eval_prose_metrics(text: str) -> Dict[str, Any]:
    de_ai = run_de_ai_check(text)
    comp = run_compliance_check(text)
    sty = analyze_chunk_local(text)
    paras = [p.strip() for p in text.splitlines() if p.strip()]
    short_ratio = round(sum(1 for p in paras if len(p) <= 120) / max(1, len(paras)), 3)
    return {
        "chars": de_ai["total_chars"],
        "de_ai_score": de_ai["score"],
        "blacklist_hits": de_ai["total_hit_count"],
        "ending_warnings": len(de_ai["ending_warnings"]),
        "short_para_ratio": short_ratio,
        "dialogue_ratio": sty["dialogue_ratio"],
        "avg_sentence_len": sty["avg_sentence_len"],
        "compliance_passed": comp["passed"],
    }


def eval_surgical_patch_hit_rate() -> Dict[str, Any]:
    base_text = (
        "林寒走到柜台前，将灵石袋放在木案上。\n\n"
        "执事眼神微眯，冷笑道：“区区外门杂役，也敢来内堂换功法？”\n\n"
        "周围几名弟子纷纷嗤笑，空气仿佛凝固了一般。\n\n"
        "林寒没有多言，只是静静看着他。"
    )
    cases = [
        # L1 exact
        ("执事眼神微眯，冷笑道：“区区外门杂役，也敢来内堂换功法？”", "exact"),
        # L2 punctuation + whitespace drift (English quotes / comma / extra space)
        ('执事眼神微眯, 冷笑道: "区区外门杂役, 也敢来内堂换功法?"', "normalized"),
        # L3 minor middle omission/typo -> head+tail anchor
        ("执事眼神微眯，冷笑道：“区区外门杂役，竟然敢来内堂换功法？”", "anchor"),
        # L4 fuzzy paragraph-level drift
        ("周围好几名弟子纷纷发出嗤笑，现场空气仿佛凝固了一样。", "fuzzy"),
    ]
    hits = 0
    details: List[Dict[str, Any]] = []
    for excerpt, expected_tier in cases:
        loc = locate_excerpt_span(base_text, excerpt)
        matched = loc is not None
        if matched:
            hits += 1
        details.append(
            {
                "expected_tier": expected_tier,
                "actual_tier": loc[2] if loc else None,
                "matched": matched,
            }
        )
    return {
        "total_cases": len(cases),
        "hits": hits,
        "hit_rate": round(hits / max(1, len(cases)), 3),
        "details": details,
    }


def eval_epistemic_isolation_and_prefix_cache() -> Dict[str, Any]:
    common = dict(
        total_beats=3,
        platform_style="qidian_classic",
        style_block="",
        global_style_block="【全局文风】克制冷峻，动作白描",
        scene_style_block="",
        world_bible="## 力量体系\n炼气→筑基→金丹。",
        prev_memory="上一章结尾：主角推开丹房大门。",
        open_foreshadows="- [长线伏笔] 残缺铜镜的真正来历",
        character_matrix="## 林寒\n说话简短，遇事冷静。",
        lorebook_text="- [角色] 孙长老(怀疑)：丹房执事",
        ledger_text="- [货币资产] 灵石：50枚",
        benchmark_guide="【对标节奏】每2章一小高潮",
    )
    beat1 = {
        "beat_no": 1,
        "scene_type": "dialogue",
        "pov_character": "林寒",
        "emotion_level": 4,
        "goal": "林寒交接药草清单，面对刁难保持克制",
        "character_knowledge": {
            "protagonist_knows": "这批血纹草品质远超同阶",
            "protagonist_blind": "孙长老已暗中通知执法堂在门外埋伏",
            "others_misjudge": "孙长老以为林寒只是普通杂役",
        },
        "exit_handoff": "写到孙长老合上账簿抬头看他即止",
        "do_not_touch": "本拍严禁亮出真传玉牌",
    }
    beat2 = {
        "beat_no": 2,
        "scene_type": "thrill",
        "pov_character": "林寒",
        "emotion_level": 8,
        "goal": "执法堂破门搜身，林寒亮出真传玉牌反杀",
        "character_knowledge": {
            "protagonist_knows": "真传玉牌可调动内门戒律",
            "protagonist_blind": "幕后黑手其实是二长老",
            "others_misjudge": "执法弟子以为抓定了把柄",
        },
        "exit_handoff": "写到玉牌落案全场鸦雀无声即止",
        "do_not_touch": "不牵扯二长老",
    }
    m1 = build_beat_expand_messages(beat=beat1, beat_index=1, written_so_far="", past_beats_summary=[], **common)
    m2 = build_beat_expand_messages(
        beat=beat2,
        beat_index=2,
        written_so_far="林寒将清单放在案上。",
        past_beats_summary=["第1拍 [情绪4/10] 已写完：林寒交接药草清单"],
        **common,
    )
    prefix_identical = m1[0]["content"] == m2[0]["content"]
    no_future_leak = ("执法堂破门搜身" not in m1[1]["content"]) and ("二长老" not in m1[1]["content"])
    has_knowledge_matrix = ("主角此刻未知" in m1[1]["content"]) and ("脱敏止步线" in m1[1]["content"])
    has_permanent_foreshadow = "残缺铜镜的真正来历" in m1[1]["content"]
    return {
        "prefix_cache_system_identical": prefix_identical,
        "zero_future_beat_leakage": no_future_leak,
        "knowledge_matrix_enforced": has_knowledge_matrix,
        "permanent_foreshadow_injected": has_permanent_foreshadow,
        "passed": all([prefix_identical, no_future_leak, has_knowledge_matrix, has_permanent_foreshadow]),
    }


def eval_stream_think_filter_and_rag3() -> Dict[str, Any]:
    flt = ThinkTagStreamFilter()
    out = "".join(flt.feed(x) for x in ["正文前", "<thi", "nk>思考中</th", "ink>正文后"]) + flt.flush()
    think_ok = out == "正文前正文后"

    urban_sample = "经理一脸轻视地嘲讽他不配进贵宾室，岂料他早有准备拿出暗中签下的收购底牌完成反杀，众人面面相觑鸦雀无声。"
    patterns = detect_structural_patterns(urban_sample)
    rag3_ok = ("信息差反杀" in patterns) and ("势利眼打脸" in patterns)
    return {
        "think_stream_filter_passed": think_ok,
        "rag3_detected_patterns": patterns,
        "rag3_cross_genre_passed": rag3_ok,
        "passed": think_ok and rag3_ok,
    }


def eval_evolution30_pillars() -> Dict[str, Any]:
    """Deterministic benchmark for Evolution 3.0 capabilities (0 API cost)."""
    # 1. Structural De-AI + Burstiness + Scene State Ledger
    flat_ai_sample = (
        "他缓缓抬起头，心中暗想此事绝不简单。\n"
        "他转过身，内心无比愤怒地盯着前方。\n"
        "他冷笑一声，冷笑一声又冷笑一声，冷笑一声不停。\n"
        "他走上前去，感到一阵寒意涌上心头。"
    )
    struct_rep = run_de_ai_check(flat_ai_sample)
    struct_ok = (
        len(struct_rep.get("psych_tell_hits") or []) >= 2
        and len(struct_rep.get("consecutive_subject_runs") or []) >= 1
        and len(struct_rep.get("structural_warnings") or []) >= 1
    )

    state_block = format_scene_state_block(
        {
            "location": "青云宗丹房",
            "present_characters": ["林寒（案前）", "孙长老（门口）"],
            "held_items": ["缺角木牌"],
            "revealed_info": ["血纹草品质超阶"],
        },
        avoid_phrases=extract_overused_phrases_local("冷笑一声。" * 5 + "测试文字。" * 30, min_count=3),
    )
    battle_sampling = get_scene_sampling_params("battle")
    state_ok = ("青云宗丹房" in state_block) and ("缺角木牌" in state_block) and (battle_sampling["frequency_penalty"] >= 0.3)

    # 2. Lossless Long-Chapter Segmentation + Non-Overlapping Reverse-Order Atomic Diff
    long_paras = [f"第{i}段测试正文：林寒在秘境石道中步步为营，暗中观察四方杀机与阵纹流转，指腹扣在断剑剑柄上。" * 2 for i in range(1, 70)]
    long_text = "\n\n".join(long_paras)
    segs = split_chapter_for_lossless_audit(long_text, max_seg_chars=3000, overlap_chars=200)
    lossless_ok = len(segs) >= 2 and any("第35段测试正文" in s for s in segs)

    src = "第一句：他眼神微眯，指节发白。\n第二句：全场哗然，众人倒吸一口凉气。"
    patched, applied = apply_non_overlapping_surgical_patches(
        src,
        [
            {"issue_type": "de_ai", "original_excerpt": "他眼神微眯，指节发白。", "revised_excerpt": "他指腹摩挲着粗糙剑柄。", "reason": "去套壳"},
            {"issue_type": "de_ai", "original_excerpt": "指节发白。", "revised_excerpt": "冲突重叠补丁", "reason": "重叠"},
            {"issue_type": "de_ai", "original_excerpt": "全场哗然，众人倒吸一口凉气。", "revised_excerpt": "大堂骤然静了一瞬。", "reason": "去反应模板"},
        ],
    )
    diff_ok = len(applied) == 2 and "他指腹摩挲着粗糙剑柄。" in patched and "大堂骤然静了一瞬。" in patched

    # 3. Deconstruction Head-Tail Sampling + Verbatim Exemplar Anti-Hallucination Snap
    ch_body = "开篇立危：剑锋抵喉。" + ("中段过渡。" * 400) + "章尾大反转：血色玉牌碎裂！"
    ht_sample = _sample_chapter_head_tail(ch_body, max_chars=300)
    verbatim_target = "林寒手腕一抖，断剑嗡鸣着划破夜雨，在黑衣人喉前半寸骤然停住，雨珠顺着剑脊滚落进青砖缝里。"
    snapped, _, snap_ok = _verify_exemplar_verbatim(
        "林寒手腕一抖,断剑嗡鸣着划破夜雨,在黑衣人喉前半寸骤然停住,雨珠顺着剑脊滚落进青砖缝里.",
        1,
        [{"chapter_num": 1, "title": "第1章", "content": f"前文。\n{verbatim_target}\n后文。"}],
    )
    deconstruct_ok = ("开篇立危" in ht_sample) and ("章尾大反转" in ht_sample) and snap_ok and (snapped == verbatim_target)

    return {
        "structural_de_ai_and_burstiness": struct_ok,
        "scene_state_ledger_and_sampling": state_ok,
        "lossless_long_chapter_segmentation": lossless_ok,
        "non_overlapping_atomic_diff": diff_ok,
        "deconstruct_head_tail_and_verbatim_snap": deconstruct_ok,
        "passed": all([struct_ok, state_ok, lossless_ok, diff_ok, deconstruct_ok]),
    }


def eval_evolution40_pillars() -> Dict[str, Any]:
    """Deterministic benchmark for Evolution 4.0 capabilities (0 API cost)."""
    from app.services.self_rag_service import (
        compile_beat_context_budget,
        compute_content_hash,
        format_for_platform,
    )

    compiled = compile_beat_context_budget(
        world_bible="世界观设定" * 1200,
        character_matrix="人物卡设定" * 1200,
        lorebook_text="- [角色] 林寒(筑基): 主角\n- [伏笔] 缺角木牌(未回收): 隐藏传承",
        ledger_text="- [货币资产] 灵石: 50枚",
        benchmark_guide="节奏标尺" * 400,
        open_foreshadows="- 缺角木牌",
        character_voices="- **林寒** | 口癖：价钱不对",
        self_book_recalls=[{"chapter_num": 1, "chapter_title": "开篇", "content": "林寒将缺角木牌收入袖中。"}],
        max_static_chars=4200,
    )
    budget_ok = (
        sum(len(v) for v in compiled.values()) <= 4300
        and "价钱不对" in compiled["character_voices"]
        and "缺角木牌" in compiled["self_recall_block"]
    )
    fmt = format_for_platform("## 章节\n**正文**。" + ("这是一句需要按番茄短段规范自动切分的测试正文内容。" * 10), platform="fanqie")
    fmt_ok = fmt["paragraph_count"] >= 2 and "**" not in fmt["formatted_text"]
    hash_ok = len(compute_content_hash("测试正文")) == 16 and compute_content_hash("  测试正文\r\n") == compute_content_hash("测试正文")
    patterns_v4 = detect_structural_patterns("朝堂党争暗潮涌动，他借刀杀人递上弹劾密奏，暗棋尽出。")
    pattern_v4_ok = "权谋设局" in patterns_v4
    return {
        "context_budget_compiler": budget_ok,
        "platform_formatter": fmt_ok,
        "content_hash_parity": hash_ok,
        "rag4_expanded_patterns": pattern_v4_ok,
        "passed": all([budget_ok, fmt_ok, hash_ok, pattern_v4_ok]),
    }




def _read_novel_sample(path: Path, sample_chars: int = 6000) -> str:
    raw = path.read_bytes()
    text = None
    for enc in ("utf-8-sig", "utf-8", "gb18030", "gbk"):
        try:
            text = raw.decode(enc)
            break
        except UnicodeDecodeError:
            continue
    if text is None:
        text = raw.decode("utf-8", errors="ignore")
    n = len(text)
    if n <= sample_chars:
        return text
    # Skip frontmatter/preface (~12% in, capped at 40k chars) for cleaner prose sampling
    start = min(40000, max(0, int(n * 0.12)))
    chunk = text[start : start + sample_chars + 400]
    nl = chunk.find("\n")
    if 0 < nl < 200:
        chunk = chunk[nl + 1 :]
    return chunk[:sample_chars]


def _calc_dialogue_ratio(text):
    import re as _r
    c=_r.sub(r"\s+","",text)
    q=sum(len(m.group(1) or m.group(2) or "") for m in _r.finditer(r'[“「]([^”」]*)[”」]|"([^"\n]*)"',text))
    return round(min(1.0,q/max(1,len(c))),3)

def _calc_sent_std(text):
    import re as _r,statistics as _s
    xs=[len(x.strip()) for x in _r.split(r"[。！？…\n]+",text) if len(x.strip())>1]
    return round(_s.pstdev(xs),1) if len(xs)>=2 else 0.0

def _percentile(vals: List[int], q: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = (len(s) - 1) * q
    lo = int(idx)
    hi = min(lo + 1, len(s) - 1)
    return round(s[lo] + (s[hi] - s[lo]) * (idx - lo), 1)


def eval_all_corpus_novels() -> Dict[str, Any]:
    """Dynamically scan moshu-writer-assistant/小说/ (no hardcoded count or titles)."""
    from app.services.moshu_service import resolve_genre_track

    novel_dir = BACKEND_DIR.parent / "小说"
    if not novel_dir.exists():
        return {"novel_dir_exists": False, "novel_count": 0, "books": [], "passed": True}
    files = sorted(
        p for p in novel_dir.iterdir()
        if p.is_file() and p.suffix.lower() in {".txt", ".md"}
    )
    books: List[Dict[str, Any]] = []
    for p in files:
        sample = _read_novel_sample(p)
        de_ai = run_de_ai_check(sample, platform_style="qidian_classic")
        overused = extract_overused_phrases_local(sample, min_count=3)
        track = resolve_genre_track(p.stem)
        paras = [ln.strip() for ln in sample.splitlines() if ln.strip()]
        p_lens = [len(x) for x in paras]
        short_ratio = round(sum(1 for x in p_lens if x <= 60) / max(1, len(p_lens)), 3)
        books.append({
            "file": p.name,
            "track": track["key"],
            "track_label": track["label"],
            "sample_chars": de_ai["total_chars"],
            "de_ai_score": de_ai["score"],
            "para_median": _percentile(p_lens, 0.5),
            "para_p90": _percentile(p_lens, 0.9),
            "short_para_ratio": short_ratio,
            "dialogue_ratio": _calc_dialogue_ratio(sample),
            "sentence_len_std": _calc_sent_std(sample),
            "overused_count": len(overused),
        })
    avg_score = round(sum(b["de_ai_score"] for b in books) / max(1, len(books)), 1) if books else 0.0
    return {
        "novel_dir_exists": True,
        "novel_count": len(books),
        "avg_de_ai_score": avg_score,
        "books": books,
        "passed": len(books) >= 0 and all(b["sample_chars"] > 100 for b in books),
    }


def run_offline_eval() -> Dict[str, Any]:
    good = eval_prose_metrics(GOLDEN_PROSE_GOOD)
    brainhole = eval_prose_metrics(GOLDEN_PROSE_BRAINHOLE)
    bad = eval_prose_metrics(GOLDEN_PROSE_BAD_AI)
    corpus_eval = eval_all_corpus_novels()
    patch_eval = eval_surgical_patch_hit_rate()
    epi_eval = eval_epistemic_isolation_and_prefix_cache()
    stream_rag_eval = eval_stream_think_filter_and_rag3()
    evo30_eval = eval_evolution30_pillars()
    evo40_eval = eval_evolution40_pillars()

    all_passed = (
        good["de_ai_score"] >= 95
        and brainhole["de_ai_score"] >= 90
        and bad["de_ai_score"] <= 40
        and corpus_eval["passed"]
        and patch_eval["hit_rate"] == 1.0
        and epi_eval["passed"]
        and stream_rag_eval["passed"]
        and evo30_eval["passed"]
        and evo40_eval["passed"]
    )
    return {
        "mode": "offline",
        "overall_passed": all_passed,
        "golden_good_prose": good,
        "golden_brainhole_prose": brainhole,
        "corpus_dynamic_scan": corpus_eval,
        "golden_bad_ai_prose": bad,
        "surgical_patch_4tier": patch_eval,
        "epistemic_isolation_and_cache": epi_eval,
        "stream_filter_and_rag3": stream_rag_eval,
        "evolution_30_pillars": evo30_eval,
        "evolution_40_pillars": evo40_eval,
    }


async def run_live_eval() -> Dict[str, Any]:
    from app.services.llm_service import chat_completion

    msgs = build_beat_expand_messages(
        beat={
            "beat_no": 1,
            "scene_type": "dialogue",
            "pov_character": "林寒",
            "emotion_level": 5,
            "goal": "林寒在丹房交接药草，执事刻意压价刁难，林寒平静拿出凭证反问",
            "character_knowledge": {
                "protagonist_knows": "凭证上有内门管事签印",
                "protagonist_blind": "执事背后有人指使",
                "others_misjudge": "执事以为林寒不敢声张",
            },
            "exit_handoff": "写到执事盯着凭证一时失语即止",
            "do_not_touch": "严禁发生动手冲突",
            "target_words": 350,
        },
        beat_index=1,
        total_beats=3,
        written_so_far="",
        platform_style="qidian_classic",
        style_block="",
        global_style_block="短句凌厉、动作白描、杜绝心理套壳词",
        scene_style_block="",
        character_matrix="## 林寒\n冷静克制，说话极简。",
        lorebook_text="",
        ledger_text="- [货币资产] 灵石：12枚",
        benchmark_guide="",
    )
    prose = await chat_completion(msgs, temperature=0.75, tier="writer")
    return {
        "mode": "live",
        "prose_preview": prose[:300],
        "metrics": eval_prose_metrics(prose),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Moshu Writer Assistant Golden Quality Eval")
    parser.add_argument("--live", action="store_true", help="Also execute a live LLM prose generation check")
    args = parser.parse_args()

    result = run_offline_eval()
    if args.live:
        result["live_eval"] = asyncio.run(run_live_eval())

    print(json.dumps(result, ensure_ascii=False, indent=2))
    if not result["overall_passed"]:
        sys.exit(1)


if __name__ == "__main__":
    main()
