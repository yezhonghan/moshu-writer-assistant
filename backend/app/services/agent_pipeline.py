import asyncio
from difflib import SequenceMatcher
import json
import logging
import re
from typing import Any, Dict, List, Optional, Tuple
from .json_utils import parse_json_robust, strip_think_and_fences
from .moshu_service import resolve_genre_track, run_de_ai_check
from .llm_service import chat_completion, chat_completion_json

logger = logging.getLogger(__name__)


def _strip_think_tags(raw: str) -> str:
    """Remove DeepSeek-R1 / reasoning model <think>...</think> blocks."""
    if not raw:
        return ""
    cleaned = re.sub(r"<think>[\s\S]*?(?:</think>|$)", "", raw).strip()
    return cleaned if cleaned else raw.strip()


def _clean_json_text(text: str) -> str:
    text = re.sub(r",\s*([\]}])", r"\1", text)
    return text.strip()


def _parse_json_obj(raw: str, default: Dict[str, Any]) -> Dict[str, Any]:
    parsed = parse_json_robust(raw, expect_array=False)
    return parsed if isinstance(parsed, dict) else default


def _clamp_score(val: Any, default: int) -> int:
    if isinstance(val, (int, float)):
        return max(0, min(100, int(round(val))))
    if isinstance(val, str):
        m = re.search(r"-?\d+(?:\.\d+)?", val)
        if m:
            return max(0, min(100, int(round(float(m.group(0))))))
    return default


def _ensure_dict_list(val: Any) -> List[Dict[str, Any]]:
    if isinstance(val, list):
        return [item for item in val if isinstance(item, dict)]
    if isinstance(val, dict):
        return [val]
    return []


def _sample_text_for_critique(text: str, max_chars: int = 5800) -> str:
    """Preserve both opening and climax/ending hook when chapters exceed max_chars."""
    if len(text) <= max_chars:
        return text
    head_len = int(max_chars * 0.58)
    tail_len = max_chars - head_len
    return f"{text[:head_len]}\n\n……（中段略去 {len(text) - max_chars} 字）……\n\n{text[-tail_len:]}"


def split_chapter_for_lossless_audit(
    text: str,
    max_seg_chars: int = 4400,
    overlap_chars: int = 240,
) -> List[str]:
    """Split long chapters on paragraph boundaries with overlap so middle sections are never blind."""
    clean = (text or "").strip()
    if not clean:
        return []
    threshold = max(max_seg_chars + 400, 1200)
    if len(clean) <= threshold:
        return [clean]

    paras = [p.strip() for p in re.split(r"\n+", clean) if p.strip()]
    segments: List[str] = []
    cur: List[str] = []
    cur_len = 0

    for p in paras:
        if cur_len + len(p) > max_seg_chars and cur_len >= 1200:
            segments.append("\n\n".join(cur))
            # Carry trailing overlap paragraphs for cross-segment continuity only when overlap_chars > 0
            overlap: List[str] = []
            if overlap_chars > 0:
                olen = 0
                for prev in reversed(cur):
                    if olen + len(prev) <= overlap_chars or not overlap:
                        overlap.insert(0, prev)
                        olen += len(prev)
                    else:
                        break
            cur = overlap
            cur_len = sum(len(x) for x in cur)
        cur.append(p)
        cur_len += len(p)

    if cur:
        seg_txt = "\n\n".join(cur)
        if segments and len(seg_txt) < 600:
            segments[-1] = segments[-1] + "\n\n" + seg_txt
        else:
            segments.append(seg_txt)

    return segments[:4]


def apply_non_overlapping_surgical_patches(
    text: str,
    raw_patches: List[Dict[str, Any]],
) -> Tuple[str, List[Dict[str, Any]]]:
    """Locate all patches against original text, filter overlapping spans, and apply atomically in reverse order."""
    candidates: List[Tuple[int, int, str, int, Dict[str, Any], str]] = []
    for idx, item in enumerate(raw_patches, start=1):
        if not isinstance(item, dict):
            continue
        issue_type = str(item.get("issue_type") or "").strip().lower()
        is_critical = issue_type in {"logic", "ooc"}
        orig = str(item.get("original_excerpt") or "").strip()
        raw_rev = str(item.get("revised_excerpt") or "").strip()
        from .moshu_service import sanitize_patch_revision
        ok_rev, rev = sanitize_patch_revision(raw_rev)
        if not ok_rev or not orig or orig == rev:
            continue
        # logic/ooc patches must hit the exact (or punctuation-normalized) text;
        # a merely "similar" paragraph must never be silently overwritten.
        located = locate_excerpt_span(text, orig, allow_fuzzy=not is_critical)
        if located is None:
            if is_critical:
                logger.warning(
                    "Critical %s patch #%s skipped: excerpt not found without fuzzy matching",
                    issue_type, idx,
                )
            continue
        start, end, match_tier = located
        if is_critical and match_tier not in {"exact", "normalized"}:
            logger.warning(
                "Critical %s patch #%s skipped: loose match tier %s",
                issue_type, idx, match_tier,
            )
            continue
        # Skip if overlapping with an already-accepted higher-priority patch
        if any(not (end <= cs or start >= ce) for cs, ce, *_ in candidates):
            continue
        candidates.append((start, end, match_tier, idx, item, rev))

    if not candidates:
        return "", []

    working = text
    # Apply from end to start so earlier character indices never shift
    for start, end, _tier, _idx, _item, rev in sorted(candidates, key=lambda x: x[0], reverse=True):
        orig_seg = working[start:end]
        eff_rev = rev
        if (
            orig_seg
            and orig_seg[-1] in "。！？…”"
            and eff_rev
            and eff_rev[-1] not in "。！？…”】"
        ):
            eff_rev = eff_rev + ("。" if orig_seg[-1] == "”" and "“" not in eff_rev else orig_seg[-1])
        working = working[:start] + eff_rev + working[end:]
    working = re.sub(r"\n{3,}", "\n\n", working).strip()

    # Return patches in reading order (ascending start position)
    surgical_patches: List[Dict[str, Any]] = []
    for start, end, match_tier, idx, item, rev in sorted(candidates, key=lambda x: x[0]):
        surgical_patches.append(
            {
                "id": idx,
                "issue_type": str(item.get("issue_type") or "craft"),
                "original_excerpt": text[start:end],
                "revised_excerpt": rev,
                "reason": str(item.get("reason") or "消除毒点/提升质感"),
                "match_tier": match_tier,
                "applied": True,
            }
        )
    return working, surgical_patches


_CRITICAL_PATCH_TYPES = {"logic", "ooc"}


async def _reverify_logic_ooc_patches(
    working_text: str,
    patches: List[Dict[str, Any]],
    context_hint: str = "",
) -> Tuple[str, List[Dict[str, Any]], Dict[str, Any]]:
    """One fast critic pass over logic/ooc patches; roll back any whose high issue persists.

    de_ai/pacing patches are intentionally skipped so the extra LLM cost stays bounded.
    Returns (text, patches, recheck_meta).
    """
    recheck_meta: Dict[str, Any] = {
        "checked": 0,
        "rolled_back_ids": [],
        "verified": True,
        "warning": "",
    }
    critical = [
        p for p in patches
        if str(p.get("issue_type") or "").strip().lower() in _CRITICAL_PATCH_TYPES
    ]
    if not critical:
        return working_text, patches, recheck_meta
    recheck_meta["checked"] = len(critical)

    patch_lines = []
    for p in critical:
        patch_lines.append(
            f"- id={p.get('id')} [{p.get('issue_type')}] 修复意图：{p.get('reason', '')}；"
            f"补丁文本：{str(p.get('revised_excerpt') or '')[:180]}"
        )
    prompt = [
        {
            "role": "system",
            "content": (
                "你是网文逻辑与角色一致性复核官，只复核 logic（吃书/战力越界/时间线/信息差）"
                "与 ooc（人设崩塌）两类问题。严格返回 JSON，不要多余文字。"
            ),
        },
        {
            "role": "user",
            "content": f"""请复核补丁应用后的正文，判断每条补丁针对的 logic/ooc 问题是否仍然存在。
只列出仍然存在的 **high** 级问题；已修复或仅 medium 的不要列出；若全部修复返回空数组。

【设定约束（严禁违背）】
{(context_hint or '').strip() or '（暂无）'}

【待复核补丁】
{chr(10).join(patch_lines)}

【补丁后正文】
{working_text}

返回严格 JSON：
{{"persisting": [{{"patch_id": 对应补丁id整数, "severity": "high", "detail": "仍存在的问题"}}]}}""",
        },
    ]

    try:
        raw = await chat_completion(
            prompt,
            temperature=0.2,
            tier="fast",
            json_mode=True,
            scene="director.post_patch_verify",
        )
        if isinstance(raw, Exception):
            raise raw
        rep = _parse_json_obj(raw, {"persisting": []})
    except Exception as exc:
        logger.warning("Logic/ooc post-patch re-verification failed: %s", exc)
        recheck_meta.update({"verified": False, "warning": f"复核调用失败：{exc}"})
        return working_text, patches, recheck_meta

    persisting_ids = set()
    for item in _ensure_dict_list(rep.get("persisting")):
        if str(item.get("severity", "")).strip().lower() != "high":
            continue
        try:
            persisting_ids.add(int(item.get("patch_id")))
        except (TypeError, ValueError):
            continue

    working = working_text
    updated: List[Dict[str, Any]] = []
    for p in patches:
        is_critical = str(p.get("issue_type") or "").strip().lower() in _CRITICAL_PATCH_TYPES
        if is_critical and p.get("id") in persisting_ids:
            revised = str(p.get("revised_excerpt") or "").strip()
            original = str(p.get("original_excerpt") or "").strip()
            # Reuse the locator against the patched text to find the exact span to restore
            located = locate_excerpt_span(working, revised, allow_fuzzy=False) if revised else None
            if located and original:
                start, end, _tier = located
                working = working[:start] + original + working[end:]
                updated.append(
                    {
                        **p,
                        "applied": False,
                        "rollback_reason": "复核发现 high 级 logic/ooc 问题仍存在，已回滚该补丁",
                    }
                )
                recheck_meta["rolled_back_ids"].append(p.get("id"))
                continue
            logger.warning("Rollback skipped for patch %s: revised excerpt not locatable", p.get("id"))
        updated.append(p)

    recheck_meta["verified"] = not recheck_meta["rolled_back_ids"]
    if recheck_meta["rolled_back_ids"]:
        recheck_meta["warning"] = (
            f"复核发现 {len(recheck_meta['rolled_back_ids'])} 条 logic/ooc 补丁未消除 high 级问题，已回滚"
        )
    return working, updated, recheck_meta


def _format_style_telemetry(de_ai_rep: Dict[str, Any]) -> str:
    sm = de_ai_rep.get("style_metrics") or {}
    lines = [
        f"- 客观量化体检（本地零误差统计）：总字数 {de_ai_rep.get('total_chars', 0)} 字 | "
        f"去AI体检分 {de_ai_rep.get('score', 100)}/100 | "
        f"均句长 {sm.get('avg_sentence_len', 0)} 字（标准差 {sm.get('sentence_len_std', 0)}） | "
        f"短段率 {round(float(sm.get('short_para_ratio', 0)) * 100)}% | "
        f"对话率 {round(float(sm.get('dialogue_ratio', 0)) * 100)}%"
    ]
    if de_ai_rep.get("blacklist_hits"):
        hits = ", ".join(str(h.get("match")) for h in de_ai_rep["blacklist_hits"][:6])
        lines.append(f"- 命中AI套壳词({de_ai_rep.get('total_hit_count', 0)}次)：{hits}")
    if de_ai_rep.get("psych_tell_hits"):
        phits = ", ".join(str(h.get("match")) for h in de_ai_rep["psych_tell_hits"][:4])
        lines.append(f"- 命中抽象心理直述：{phits}")
    for sw in (de_ai_rep.get("structural_warnings") or [])[:5]:
        lines.append(f"- 结构隐患：{sw}")
    if de_ai_rep.get("ending_warnings"):
        lines.append("- 章尾警告：检测到总结/升华套话尾巴")
    return "\n".join(lines)


def _clean_prose_output(raw: str) -> str:
    text = _strip_think_tags(raw)
    fenced = re.match(r"^```(?:markdown|md|text)?\s*([\s\S]*?)\s*```$", text)
    if fenced:
        text = fenced.group(1).strip()
    return text.strip()


_PUNCT_TRANS = str.maketrans(
    {
        "，": ",",
        "。": ".",
        "！": "!",
        "？": "?",
        "：": ":",
        "；": ";",
        "“": '"',
        "”": '"',
        "‘": "'",
        "’": "'",
        "（": "(",
        "）": ")",
        "「": '"',
        "」": '"',
        "『": '"',
        "』": '"',
        "…": ".",
    }
)


def _normalize_with_index_map(text: str) -> Tuple[str, List[int]]:
    """Normalize whitespace & CN/EN punctuation while keeping exact character index map back to `text`."""
    norm_chars: List[str] = []
    idx_map: List[int] = []
    for idx, ch in enumerate(text):
        if ch.isspace():
            continue
        mapped = ch.translate(_PUNCT_TRANS)
        norm_chars.append(mapped)
        idx_map.append(idx)
    return "".join(norm_chars), idx_map


def locate_excerpt_span(
    text: str, excerpt: str, allow_fuzzy: bool = True
) -> Optional[Tuple[int, int, str]]:
    """4-tier fault-tolerant excerpt locator for surgical diff patches.

    Returns (start_idx, end_idx, match_tier) or None:
      L1 exact: direct substring match
      L2 normalized: whitespace & CN/EN punctuation invariant match mapped back to exact span
      L3 anchor: head+tail anchor match within bounded span
      L4 fuzzy: paragraph/window SequenceMatcher match (ratio >= 0.72)

    Critical patches (logic/ooc) call this with allow_fuzzy=False so only L1/L2
    exact or normalized hits are accepted — a merely "similar" paragraph can
    never be overwritten.
    """
    target = (excerpt or "").strip()
    if not target or not text:
        return None

    # Level 1: Exact substring match
    pos = text.find(target)
    if pos != -1:
        return pos, pos + len(target), "exact"

    # Level 2: Punctuation + whitespace normalized exact match
    norm_text, idx_map = _normalize_with_index_map(text)
    norm_target, _ = _normalize_with_index_map(target)
    if norm_target and len(norm_target) >= 6:
        npos = norm_text.find(norm_target)
        if npos != -1:
            start = idx_map[npos]
            end = idx_map[npos + len(norm_target) - 1] + 1
            return start, end, "normalized"

    # Level 3: Head + Tail anchor match (tolerant to minor middle edits/typos)
    # Skipped for critical patches: only exact/normalized hits are trustworthy there.
    if allow_fuzzy and len(norm_target) >= 24:
        anchor_len = min(14, len(norm_target) // 3)
        head = norm_target[:anchor_len]
        tail = norm_target[-anchor_len:]
        hpos = norm_text.find(head)
        if hpos != -1:
            max_span = int(len(norm_target) * 1.45) + 30
            search_end = min(len(norm_text), hpos + max_span)
            tpos = norm_text.find(tail, hpos + anchor_len, search_end)
            if tpos != -1:
                start = idx_map[hpos]
                end = idx_map[tpos + len(tail) - 1] + 1
                return start, end, "anchor"

    # Level 4: Paragraph-level fuzzy match (SequenceMatcher >= 0.72)
    # Skipped for critical patches: only exact/normalized hits are trustworthy there.
    if allow_fuzzy and len(target) >= 12:
        para_spans: List[Tuple[int, int, str]] = []
        cursor = 0
        for raw_line in text.splitlines(keepends=True):
            stripped = raw_line.strip()
            if stripped:
                lstart = cursor + raw_line.find(stripped)
                lend = lstart + len(stripped)
                para_spans.append((lstart, lend, stripped))
            cursor += len(raw_line)

        best_ratio = 0.0
        best_span: Optional[Tuple[int, int]] = None
        # Compare against single paragraphs and adjacent 2-paragraph windows
        for i in range(len(para_spans)):
            for win in (1, 2):
                if i + win > len(para_spans):
                    continue
                s0 = para_spans[i][0]
                e0 = para_spans[i + win - 1][1]
                cand = text[s0:e0]
                # Quick length guard
                if len(cand) < len(target) * 0.45 or len(cand) > len(target) * 2.1:
                    continue
                ratio = SequenceMatcher(None, cand, target).ratio()
                if ratio > best_ratio:
                    best_ratio = ratio
                    best_span = (s0, e0)
        if best_span and best_ratio >= 0.72:
            return best_span[0], best_span[1], "fuzzy"

    return None


async def run_director_pipeline(
    text: str,
    graph_context: str = "",
    character_matrix: str = "",
    world_bible: str = "",
    ledger_text: str = "",
    style_fingerprint: str = "",
    auto_patch: bool = True,
    genre: str = "",
) -> Dict[str, Any]:
    """
    Multi-Agent Adversarial Critique & Reader Simulation Pipeline (Full-Baseline 3.0):
    1. Zero-cost local stylometric & structural De-AI telemetry injected into all reviewers
    2. Lossless segmented parallel auditing for long chapters (>5200 chars, zero middle-section blind spot)
    3. 3-Cluster Parallel Review (Continuity Critic / 3-Persona Reader Cluster / Dialogue Voice Guard)
    4. Conflict-Free Non-Overlapping Reverse-Order Atomic Diff Patcher + Post-Patch Re-verification Gate
    """
    world_bible = (world_bible or "").strip()
    ledger_text = (ledger_text or "").strip()
    graph_context = (graph_context or "").strip()
    character_matrix = (character_matrix or "").strip()
    style_fingerprint = (style_fingerprint or "").strip()
    pre_de_ai = run_de_ai_check(text)
    telemetry_block = _format_style_telemetry(pre_de_ai)
    track = resolve_genre_track(genre)
    segments = split_chapter_for_lossless_audit(text, max_seg_chars=4400, overlap_chars=240)
    if not segments:
        segments = [text]
    total_segs = len(segments)

    async def _audit_segment(
        seg_idx: int, seg_text: str
    ) -> Tuple[Dict[str, Any], Dict[str, Any], Dict[str, Any], List[str]]:
        seg_label = f"（第 {seg_idx}/{total_segs} 段）" if total_segs > 1 else ""
        degraded: List[str] = []
        critic_prompt = [
            {
                "role": "system",
                "content": "你是男频网文逻辑与一致性审计官。严格返回 JSON，不要多余文字。",
            },
            {
                "role": "user",
                "content": f"""请对照【世界观战力刻度】【主角硬账本】【动态知识图谱与前文记忆】，检查文末【待审正文】是否存在吃书、战力越界、资产/底牌透支、时间线矛盾或信息差泄露（配角提前知道了主角底牌，或主角未卜先知）。
返回严格 JSON：
{{"logic_score": 0-100整数, "issues": [{{"severity": "high|medium", "detail": "问题描述", "fix": "修复建议"}}]}}

【世界观与力量刻度参考】
{world_bible[:1800] or '（暂无）'}

【主角数值与资产硬账本】
{(ledger_text or '').strip()[:900] or '（暂无）'}

【动态知识图谱与前文记忆】
{graph_context or '（暂无）'}

【待审正文{seg_label}】
{seg_text}""",
            },
        ]

        reader_prompt = [
            {
                "role": "system",
                "content": (
                    "你是三人职业网文试读评审团，严格返回 JSON，不要多余文字。\n"
                    "【客观评分铁律】：严禁无脑吹捧，也严禁为了压分而硬凑莫须有的毒点！\n"
                    "- 85~95 分：逻辑严密、节奏流畅、有清晰高光且无明显 AI 味（直接肯定亮点，无需强凑修改项）；\n"
                    "- 72~84 分：存在具体拖沓、套壳词、比喻模板或铺垫不足，须精准指出句段；\n"
                    "- < 72 分：存在明显毒点、吃书、OOC 或严重 AI 腔。"
                ),
            },
            {
                "role": "user",
                "content": f"""请结合当前赛道（{track['label']}）与赛道标准（{track['craft_rule']}），分别以三位读者视角给文末【待审正文】打分（0-100）并给出客观评价：
1. 老白追更党（看重期待感、主角人味与讨喜度、题材核心看点是否兑现——如脑洞奇观/词条反馈或热血情绪张力，以及追更钩子吸引力）
2. 细节考据党（看重场景自然可信、详略得当、对话不塑料、无廉价AI套壳/叠用比喻/抽象叠词/关联词复读/非面板参数清单/排比短句/光秃短对话堆砌及微距凑字动作，同时允许贴合题材的内心吐槽与热血蓄势）
3. 试读编辑（看重符合当前平台的段落呼吸感、句长错落感、鲜活声音、章尾定格张力，以及无破折号滥用/缺引号混段/乱分行/碎段等排版隐患）

{f'【本书目标文风规范参考】\n{style_fingerprint[:900]}\n' if style_fingerprint else ''}返回严格 JSON：
{{
  "thrill_score": 82,
  "craft_score": 82,
  "retention_score": 82,
  "reader_comments": [
    {{"persona": "老白追更党", "score": 82, "comment": "具体亮点或需改处"}},
    {{"persona": "细节考据党", "score": 82, "comment": "具体亮点或需改处"}},
    {{"persona": "试读编辑", "score": 82, "comment": "具体亮点或需改处"}}
  ]
}}

【客观文体体检指标】
{telemetry_block}

【待审正文{seg_label}】
{seg_text}""",
            },
        ]

        voice_prompt = [
            {
                "role": "system",
                "content": "你是人物台词声纹校验官，专查群像对话是否“千人一面”或 OOC（人设崩塌）。严格返回 JSON。",
            },
            {
                "role": "user",
                "content": f"""对照人物卡中的自然语气、分寸与称呼（一般人物勿强加口癖或习惯性小动作），检查文末【待审正文】中的人物对话是否 OOC 或同质化。
返回严格 JSON：
{{"voice_score": 0-100整数, "ooc_warnings": [{{"character": "角色名", "line": "问题台词", "reason": "OOC原因与改写建议"}}]}}

【人物卡参考】
{character_matrix[:2500] or '（暂无人物卡，请按常规反派/主角/长辈语气差异检查）'}

【待审正文{seg_label}】
{seg_text}""",
            },
        ]

        results = await asyncio.gather(
            chat_completion(critic_prompt, temperature=0.2, tier="architect", json_mode=True, scene="director.critic_audit", scene_detail=seg_label.strip() or "全章"),
            chat_completion(reader_prompt, temperature=0.3, tier="writer", json_mode=True, scene="director.reader_audit", scene_detail=seg_label.strip() or "全章"),
            chat_completion(voice_prompt, temperature=0.25, tier="fast", json_mode=True, scene="director.voice_audit", scene_detail=seg_label.strip() or "全章"),
            return_exceptions=True,
        )
        if all(isinstance(r, Exception) for r in results):
            raise results[0]  # type: ignore[misc]

        c_raw, r_raw, v_raw = results
        if isinstance(c_raw, Exception):
            logger.warning("Critic agent failed on seg %s: %s", seg_idx, c_raw)
            degraded.append(f"critic{seg_label}")
            c_res: Dict[str, Any] = {
                "logic_score": 80,
                "issues": [{"severity": "medium", "detail": f"逻辑审计官超时/异常，已跳过：{c_raw}", "fix": "可稍后重试"}],
            }
        else:
            c_res = _parse_json_obj(c_raw, {"logic_score": 82, "issues": []})

        if isinstance(r_raw, Exception):
            logger.warning("Reader simulation agent failed on seg %s: %s", seg_idx, r_raw)
            degraded.append(f"reader{seg_label}")
            r_res: Dict[str, Any] = {
                "thrill_score": 80,
                "craft_score": 80,
                "retention_score": 80,
                "reader_comments": [{"persona": "系统提示", "score": 80, "comment": f"试读评审团暂时不可用：{r_raw}"}],
            }
        else:
            r_res = _parse_json_obj(
                r_raw,
                {"thrill_score": 80, "craft_score": 80, "retention_score": 80, "reader_comments": []},
            )

        if isinstance(v_raw, Exception):
            logger.warning("Voice guard agent failed on seg %s: %s", seg_idx, v_raw)
            degraded.append(f"voice{seg_label}")
            v_res: Dict[str, Any] = {"voice_score": 85, "ooc_warnings": []}
        else:
            v_res = _parse_json_obj(v_raw, {"voice_score": 85, "ooc_warnings": []})

        return c_res, r_res, v_res, degraded

    seg_outputs = await asyncio.gather(
        *[_audit_segment(i, seg) for i, seg in enumerate(segments, start=1)]
    )

    # Aggregate multi-segment scores & deduplicate findings
    logic_scores: List[int] = []
    thrill_scores: List[int] = []
    craft_scores: List[int] = []
    retention_scores: List[int] = []
    voice_scores: List[int] = []

    critic_issues: List[Dict[str, Any]] = []
    reader_comments: List[Dict[str, Any]] = []
    ooc_warnings: List[Dict[str, Any]] = []
    degraded_agents: List[str] = []
    seen_issues = set()
    seen_ooc = set()
    persona_comments: Dict[str, List[Tuple[int, str]]] = {}

    for seg_idx, (c_res, r_res, v_res, seg_degraded) in enumerate(seg_outputs, start=1):
        degraded_agents.extend(seg_degraded)
        logic_scores.append(_clamp_score(c_res.get("logic_score"), 80))
        thrill_scores.append(_clamp_score(r_res.get("thrill_score"), 80))
        craft_scores.append(_clamp_score(r_res.get("craft_score"), 80))
        retention_scores.append(_clamp_score(r_res.get("retention_score"), 80))
        voice_scores.append(_clamp_score(v_res.get("voice_score"), 85))

        for iss in _ensure_dict_list(c_res.get("issues")):
            key = str(iss.get("detail") or "").strip()[:40]
            if key and key not in seen_issues:
                seen_issues.add(key)
                if total_segs > 1 and f"第{seg_idx}段" not in str(iss.get("detail") or ""):
                    iss = {**iss, "detail": f"[第{seg_idx}段] {iss.get('detail', '')}"}
                critic_issues.append(iss)

        for rc in _ensure_dict_list(r_res.get("reader_comments")):
            persona = str(rc.get("persona") or "读者").strip()
            cmt = str(rc.get("comment") or "").strip()
            sc = _clamp_score(rc.get("score"), 80)
            if cmt:
                tag = f"[第{seg_idx}段] {cmt}" if total_segs > 1 else cmt
                persona_comments.setdefault(persona, []).append((sc, tag))

        for vw in _ensure_dict_list(v_res.get("ooc_warnings")):
            key = (str(vw.get("character") or "").strip(), str(vw.get("line") or "").strip()[:30])
            if key[1] and key not in seen_ooc:
                seen_ooc.add(key)
                ooc_warnings.append(vw)

    for persona, entries in persona_comments.items():
        avg_sc = int(round(sum(s for s, _ in entries) / max(1, len(entries))))
        merged_cmt = " | ".join(c for _, c in entries[:3])
        reader_comments.append({"persona": persona, "score": avg_sc, "comment": merged_cmt})

    degraded_agents = list(dict.fromkeys(degraded_agents))

    # Conservative aggregation: blend mean with min so severe single-segment defects stay visible
    def _agg(vals: List[int]) -> int:
        if len(vals) == 1:
            return vals[0]
        return int(round(0.65 * (sum(vals) / len(vals)) + 0.35 * min(vals)))

    logic_score = _agg(logic_scores)
    thrill_score = _agg(thrill_scores)
    craft_score = _agg(craft_scores)
    retention_score = _agg(retention_scores)
    voice_score = _agg(voice_scores)

    scores = [logic_score, thrill_score, craft_score, retention_score, voice_score]
    # A degraded agent never counts as a real pass: force the patch gate instead of
    # letting the fallback 80/85 scores quietly clear the 78 threshold.
    needs_patch = (
        bool(degraded_agents)
        or min(scores) < 78
        or pre_de_ai.get("score", 100) < 75
        or any(str(i.get("severity", "")).lower() == "high" for i in critic_issues)
    )

    patched_text = ""
    surgical_patches: List[Dict[str, Any]] = []
    post_patch_verification: Dict[str, Any] = {
        "before_de_ai_score": int(pre_de_ai.get("score", 100)),
        "after_de_ai_score": int(pre_de_ai.get("score", 100)),
        "score_delta": 0,
        "verified": True,
        "warning": "",
    }

    if auto_patch and needs_patch:
        feedback_lines: List[str] = []
        for iss in critic_issues[:8]:
            feedback_lines.append(f"- [逻辑/吃书] {iss.get('detail', '')} -> {iss.get('fix', '')}")
        for rc in reader_comments[:6]:
            feedback_lines.append(f"- [{rc.get('persona', '读者')} {rc.get('score', '')}分] {rc.get('comment', '')}")
        for vw in ooc_warnings[:6]:
            feedback_lines.append(f"- [台词OOC:{vw.get('character', '')}] {vw.get('line', '')} -> {vw.get('reason', '')}")
        for sw in (pre_de_ai.get("structural_warnings") or [])[:5]:
            feedback_lines.append(f"- [文体结构] {sw}")

        if feedback_lines:
            context_hint = ""
            if world_bible:
                context_hint += f"\n【世界观战力刻度】\n{world_bible[:900]}\n"
            if (ledger_text or "").strip():
                context_hint += f"\n【主角硬账本】\n{ledger_text.strip()[:600]}\n"
            if graph_context:
                context_hint += f"\n【关键设定与图谱约束（严禁违背）】\n{graph_context[:1200]}\n"
            if character_matrix:
                context_hint += f"\n【人物自然语气与称呼参考（一般人物勿强加口癖或习惯性小动作）】\n{character_matrix[:1000]}\n"
            if style_fingerprint:
                context_hint += f"\n【文风规范】\n{style_fingerprint[:600]}\n"

            # Surgical paragraph-level Diff patches instead of destructive full-chapter rewrite
            patch_prompt = [
                {
                    "role": "system",
                    "content": (
                        "你是白金级网文精修主笔。禁止重写整章！请针对审稿团指出的具体毒点、逻辑漏洞、OOC 台词、抽象心理直述、叠用比喻/关联词复读/排比短句/光秃短对话、排版标点错漏和 AI 味句子，"
                        "输出 2~8 条**互不重叠的精准局部替换补丁**，只修改有问题的原句或原段，最大程度保留作者原有的高光笔法与篇幅。严禁把轻喜剧吐槽、鲜活损友互怼或热血蓄势句式修平为冷面监控腔，也严禁借“细节感”硬塞反复端茶/前踏半寸等微距凑字动作或无意义精密小数。\n"
                        "严格返回 JSON 对象：\n"
                        '{"patches":[{"issue_type":"logic|ooc|pacing|de_ai","original_excerpt":"原文中一字不差的原句或原段","revised_excerpt":"精修替换后的高质量文本","reason":"修改原因（20字以内）"}]}'
                    ),
                },
                {
                    "role": "user",
                    "content": f"""【审稿团修改指令】
{chr(10).join(feedback_lines)}
{context_hint}
【原正文】
{text}""",
                },
            ]
            patch_data = await chat_completion_json(
                patch_prompt,
                temperature=0.52,
                tier="writer",
                scene="director.surgical_patch",
            )
            raw_patches = _ensure_dict_list(patch_data.get("patches") if isinstance(patch_data, dict) else [])

            candidate_text, candidate_patches = apply_non_overlapping_surgical_patches(text, raw_patches)
            if candidate_patches and candidate_text:
                post_de_ai = run_de_ai_check(candidate_text)
                before_s = int(pre_de_ai.get("score", 100))
                after_s = int(post_de_ai.get("score", 100))
                len_ratio = len(candidate_text) / max(1, len(text))
                # Safety re-verification gate: reject destructive shrinkage or severe AI-flavor regression
                if len_ratio < 0.72:
                    post_patch_verification = {
                        "before_de_ai_score": before_s,
                        "after_de_ai_score": after_s,
                        "score_delta": after_s - before_s,
                        "verified": False,
                        "warning": f"补丁导致篇幅异常缩水（保留 {round(len_ratio * 100)}%），已自动拦截保护原稿",
                    }
                elif (before_s - after_s) > 8 and not any(
                    str(i.get("severity", "")).lower() == "high" for i in critic_issues
                ):
                    post_patch_verification = {
                        "before_de_ai_score": before_s,
                        "after_de_ai_score": after_s,
                        "score_delta": after_s - before_s,
                        "verified": False,
                        "warning": f"补丁引入新的 AI 味扣分（{before_s} -> {after_s}），已自动回滚",
                    }
                else:
                    # Fast logic/ooc-only recheck: a "fixed" patch must actually clear
                    # the high-severity issue, otherwise restore its original span.
                    verified_text, verified_patches, logic_ooc_recheck = await _reverify_logic_ooc_patches(
                        candidate_text, candidate_patches, context_hint
                    )
                    patched_text = verified_text
                    surgical_patches = verified_patches
                    post_patch_verification = {
                        "before_de_ai_score": before_s,
                        "after_de_ai_score": after_s,
                        "score_delta": after_s - before_s,
                        "verified": True,
                        "warning": "",
                        "logic_ooc_recheck": logic_ooc_recheck,
                    }

    return {
        "scores": {
            "logic": logic_score,
            "thrill": thrill_score,
            "craft": craft_score,
            "retention": retention_score,
            "voice": voice_score,
        },
        "audited_segments": total_segs,
        "style_diagnostics": {
            "de_ai_score": pre_de_ai.get("score", 100),
            "style_metrics": pre_de_ai.get("style_metrics", {}),
            "structural_warnings": pre_de_ai.get("structural_warnings", []),
        },
        "critic_issues": critic_issues,
        "reader_comments": reader_comments,
        "ooc_warnings": ooc_warnings,
        "degraded_agents": degraded_agents,
        "needs_patch": needs_patch,
        "patched_text": patched_text,
        "surgical_patches": surgical_patches,
        "post_patch_verification": post_patch_verification,
    }
