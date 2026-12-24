"""Pure chapter sampling, stylometric KPI metrics, confidence tagging, and report helpers
extracted from `trend_deconstruct_service.py` (zero DB/LLM side effects).
"""

import json
import re
from typing import Any, Dict, List, Optional

from .rag_service import analyze_chunk_local, detect_structural_patterns
from .rank_crawler_service import _normalize_title

_LOW_METADATA_CONFIDENCE_NOTE = "（基于元数据推演，未经正文验证）"


def _resolve_confidence_label(confidence_level: str) -> str:
    """Map confidence_level to an authoritative human-readable confidence tag."""
    if confidence_level == "low_metadata":
        return "low_metadata_derived: " + _LOW_METADATA_CONFIDENCE_NOTE
    if confidence_level == "medium_online":
        return "online_verified: 基于在线免费章节样本拆解"
    return "fulltext_verified: 基于正文样本拆解"


def _tag_low_metadata_confidence(report_obj: Dict[str, Any]) -> Dict[str, Any]:
    """Mark inference-only fields so low_metadata reports aren't mistaken for fulltext-verified ones."""
    note = _LOW_METADATA_CONFIDENCE_NOTE
    for field in ("reusable_formulas", "style_dna_rules", "new_reusable_formulas", "new_style_dna_rules"):
        vals = report_obj.get(field)
        if isinstance(vals, list):
            report_obj[field] = [
                note + v if isinstance(v, str) and not v.startswith(note) else v for v in vals
            ]
    scene_dna = report_obj.get("scene_style_dna")
    if isinstance(scene_dna, dict):
        report_obj["scene_style_dna"] = {
            k: (note + v if isinstance(v, str) and v.strip() and not v.startswith(note) else v)
            for k, v in scene_dna.items()
        }
    audit = report_obj.get("reader_feedback_audit")
    if isinstance(audit, dict) and isinstance(audit.get("poison_points"), list):
        for pp in audit["poison_points"]:
            if isinstance(pp, dict):
                issue = pp.get("issue")
                if isinstance(issue, str) and not issue.startswith(note):
                    pp["issue"] = note + issue
    if isinstance(report_obj.get("new_poison_points"), list):
        for pp in report_obj["new_poison_points"]:
            if isinstance(pp, dict):
                issue = pp.get("issue")
                if isinstance(issue, str) and not issue.startswith(note):
                    pp["issue"] = note + issue
    report_obj["confidence"] = _resolve_confidence_label("low_metadata")
    return report_obj


def _sample_chapter_head_tail(text: str, max_chars: int = 2400) -> str:
    """Preserve opening hook (55%) + climax/ending cliffhanger (45%) so Map-Reduce never drops chapter hooks."""
    txt = (text or "").strip()
    if len(txt) <= max_chars:
        return txt
    head = int(max_chars * 0.55)
    tail = max_chars - head
    return f"{txt[:head]}\n…[中段略去 {len(txt) - max_chars} 字]…\n{txt[-tail:]}"


def _sample_chapter_for_exemplars(
    text: str,
    para_rows: Optional[List[Dict[str, Any]]] = None,
    max_chars: int = 3400,
) -> str:
    """Sample opening + mid-chapter climax/hotspot window + ending hook for exemplar extraction.

    Unlike pure head/tail truncation (which cuts out mid-chapter confrontations and reversals),
    this allocates ~50% of the budget around either the highest non-plot-hole reader comment
    peak or the highest local trope/action/dialogue density paragraph in the chapter middle.
    """
    txt = (text or "").strip()
    if len(txt) <= max_chars:
        return txt
    paras = [p.strip() for p in re.split(r"\n+", txt) if p.strip()]
    if len(paras) < 6:
        return _sample_chapter_head_tail(txt, max_chars)

    n = len(paras)
    peak_idx: Optional[int] = None
    best_comment_heat = -1
    for pr in para_rows or []:
        if str(pr.get("sentiment") or "") == "plot_hole":
            continue
        pidx = int(pr.get("para_index", -1))
        cnt = int(pr.get("comment_count") or 0)
        if 0 <= pidx < n and cnt >= 3 and cnt > best_comment_heat:
            best_comment_heat = cnt
            peak_idx = pidx

    if peak_idx is None:
        mid_start = max(1, n // 5)
        mid_end = min(n - 1, max(mid_start + 1, int(n * 0.85)))
        best_score = -1.0
        for i in range(mid_start, mid_end):
            p = paras[i]
            pats = detect_structural_patterns(p)
            quotes = p.count("“") + p.count("「")
            act_cues = len(re.findall(r"[拳剑刀斩劈刺轰砸退碎爆冷笑沉喝]", p))
            sc = len(pats) * 4.0 + quotes * 1.4 + act_cues * 0.8 + min(1.5, len(p) / 100.0)
            if sc > best_score:
                best_score = sc
                peak_idx = i

    if peak_idx is None:
        peak_idx = n // 2

    selected: set[int] = set()
    head_budget = int(max_chars * 0.25)
    mid_budget = int(max_chars * 0.50)
    tail_budget = max_chars - head_budget - mid_budget

    used = 0
    for i in range(n):
        if used >= head_budget and selected:
            break
        selected.add(i)
        used += len(paras[i]) + 1

    used = 0
    left = peak_idx
    right = peak_idx + 1
    while (left >= 0 or right < n) and used < mid_budget:
        progressed = False
        if left >= 0:
            if left not in selected:
                selected.add(left)
                used += len(paras[left]) + 1
            left -= 1
            progressed = True
        if right < n and used < mid_budget:
            if right not in selected:
                selected.add(right)
                used += len(paras[right]) + 1
            right += 1
            progressed = True
        if not progressed:
            break

    used = 0
    for i in range(n - 1, -1, -1):
        if used >= tail_budget and i != n - 1:
            break
        if i not in selected:
            selected.add(i)
            used += len(paras[i]) + 1

    ordered = sorted(selected)
    out_parts: List[str] = []
    prev_i = -1
    for i in ordered:
        if prev_i != -1 and i > prev_i + 1:
            skipped_chars = sum(len(paras[j]) for j in range(prev_i + 1, i))
            out_parts.append(f"…[中段略去约 {skipped_chars} 字]…")
        out_parts.append(paras[i])
        prev_i = i
    return "\n\n".join(out_parts)


def _merge_metrics_weighted(old_metrics: Dict[str, Any], new_metrics: Dict[str, Any]) -> Dict[str, Any]:
    """Combine stylometric KPIs across initial + continued chapters by weighted chapter counts."""
    c_old = int((old_metrics or {}).get("chapters_count") or 0)
    c_new = int((new_metrics or {}).get("chapters_count") or 0)
    if c_new <= 0:
        return old_metrics or new_metrics
    if c_old <= 0:
        return new_metrics
    total_c = c_old + c_new
    total_chars = int(old_metrics.get("total_chars") or 0) + int(new_metrics.get("total_chars") or 0)
    w_avg = lambda k, nd: round(
        (float(old_metrics.get(k) or 0) * c_old + float(new_metrics.get(k) or 0) * c_new) / total_c, nd
    )
    avg_sl = w_avg("avg_sentence_len", 1)
    short_pr = w_avg("short_para_ratio", 3)
    dial_r = w_avg("dialogue_ratio", 3)
    act_d = w_avg("action_density", 2)
    if avg_sl <= 20 and short_pr >= 0.72:
        pacing = "番茄式极速短段快节奏"
    elif act_d >= 1.4:
        pacing = "高动作密度强冲突流"
    elif dial_r >= 0.42:
        pacing = "高对话群像交锋流"
    else:
        pacing = "起点经典扎实铺垫流"
    return {
        "chapters_count": total_c,
        "total_chars": total_chars,
        "avg_chapter_chars": round(total_chars / max(1, total_c)),
        "dialogue_ratio": dial_r,
        "avg_sentence_len": avg_sl,
        "short_para_ratio": short_pr,
        "action_density": act_d,
        "pacing_profile": pacing,
    }


def compute_chapters_metrics(chapters: List[Dict[str, Any]]) -> Dict[str, Any]:
    """Objective stylometric & pacing KPIs calculated locally before LLM analysis."""
    if not chapters:
        return {
            "chapters_count": 0,
            "total_chars": 0,
            "avg_chapter_chars": 0,
            "dialogue_ratio": 0.0,
            "avg_sentence_len": 0.0,
            "short_para_ratio": 0.0,
            "action_density": 0.0,
            "pacing_profile": "无全文样本（商业元数据推演）",
        }

    joined = "\n\n".join(c["content"] for c in chapters)
    local_meta = analyze_chunk_local(joined)
    paras = [p.strip() for p in re.split(r"\n+", joined) if p.strip()]
    short_paras = sum(1 for p in paras if len(p) <= 60)
    short_para_ratio = round(short_paras / max(1, len(paras)), 3)
    total_chars = len(re.sub(r"\s+", "", joined))
    avg_ch_chars = round(total_chars / max(1, len(chapters)))

    if local_meta["avg_sentence_len"] <= 20 and short_para_ratio >= 0.72:
        pacing = "番茄式极速短段快节奏"
    elif local_meta["action_density"] >= 1.4:
        pacing = "高动作密度强冲突流"
    elif local_meta["dialogue_ratio"] >= 0.42:
        pacing = "高对话群像交锋流"
    else:
        pacing = "起点经典扎实铺垫流"

    return {
        "chapters_count": len(chapters),
        "total_chars": total_chars,
        "avg_chapter_chars": avg_ch_chars,
        "dialogue_ratio": local_meta["dialogue_ratio"],
        "avg_sentence_len": local_meta["avg_sentence_len"],
        "short_para_ratio": short_para_ratio,
        "action_density": local_meta["action_density"],
        "pacing_profile": pacing,
    }


def _build_chapter_digest_for_prompt(
    chapters: List[Dict[str, Any]],
    *,
    total_char_budget: int = 24000,
) -> str:
    """Budget chapter text so 3/10/20/custom-N chapters fit cleanly."""
    n = len(chapters)
    if n <= 3:
        per_cap = 3000
    elif n <= 10:
        per_cap = 2000
    elif n <= 20:
        per_cap = 1500
    else:
        per_cap = 1200

    blocks: List[str] = []
    effective_budget = max(0, int(total_char_budget) - 2 * max(0, len(chapters) - 1))
    used = 0
    for c in chapters:
        txt = c["content"].strip()
        ch_num = c["chapter_num"]
        header = f"=== 第 {ch_num} 章：{c['title']}（约{len(txt)}字）===\n"
        if ch_num <= 3:
            excerpt = txt
        elif len(txt) <= per_cap:
            excerpt = txt
        else:
            head = int(per_cap * 0.58)
            tail = per_cap - head
            excerpt = f"{txt[:head]}\n…[中段略去约 {len(txt) - per_cap} 字]…\n{txt[-tail:]}"

        remaining = max(0, effective_budget - used)
        if remaining <= 0:
            break
        block = header + excerpt
        if len(block) <= remaining:
            blocks.append(block)
            used += len(block)
        else:
            room = remaining - len(header)
            suffix = "\n…[受总样本预算限制，本章余下内容略去]"
            if room <= len(suffix):
                blocks.append(header + "[受总样本预算限制，本章正文略去]")
            else:
                blocks.append(header + excerpt[: room - len(suffix)] + suffix)
            used = effective_budget
    return "\n\n".join(blocks)


def _compute_book_key(platform: str, book_id: str, title: str) -> str:
    plat = (platform or "custom").strip().lower()
    bid = (book_id or "").strip()
    if bid:
        return f"{plat}:{bid}"
    return f"{plat}:{_normalize_title(title) or title.strip()}"


def _has_valid_report_json(rec: Optional[Dict[str, Any]]) -> bool:
    if not rec:
        return False
    raw = str(rec.get("report_json") or "").strip()
    if not raw:
        return False
    try:
        parsed = json.loads(raw, strict=False)
        return isinstance(parsed, dict) and bool(parsed)
    except Exception:
        return False


def _authors_compatible(a1: str, a2: str) -> bool:
    n1 = _normalize_title(a1)
    n2 = _normalize_title(a2)
    if not n1 or not n2:
        return True
    return n1 == n2 or n1 in n2 or n2 in n1
