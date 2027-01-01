"""Reusable, decoupled prose post-processing helpers.

Includes:
- Quote-aware lossless paragraph splitting & gentle pure-narrative merging
- Exact / near-duplicate paragraph cleanup
- Dynamic world-bible negative-constraint (taboo) extraction & violation check
- Schema-aligned surgical repair target collection & monotonic repair loop
- Retry-based de-duplicated short chapter title validator
"""

from __future__ import annotations

import re
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

_SENT_END_CHARS = set("。！？；")
_OPEN_QUOTES = {"“": "”", "「": "」", "『": "』"}
_CLOSE_QUOTES = set(_OPEN_QUOTES.values())
_ALL_QUOTE_CHARS = set(_OPEN_QUOTES.keys()) | _CLOSE_QUOTES | {'"', "”", "“"}
_DIVIDER_LINE_RE = re.compile(r"^\s*(?:[-*_—=~·•・]\s*){3,}$")
_NORM_STRIP_RE = re.compile(r"[\s，。！？；：、“”‘’「」『』（）()—…·.,!?;:'\"-]")
_TITLE_BAD_CHARS_RE = re.compile(r"[【】《》“”‘’「」『』\"'()（）\[\]{}<>…]")
_TITLE_PREFIX_RE = re.compile(r"^第\s*[0-9一二三四五六七八九十百千万零两]+\s*[章回节卷]")
_NEAR_DUP_LABEL_RE = re.compile(r"第\s*(\d+)\s*/\s*(\d+)\s*行")

# Dynamic world-bible negative-constraint definitions.
# Zero book-specific plot nouns: patterns only match generic system/meta tropes
# when explicitly forbidden by the project's world_bible text.
_TABOO_RULES: List[Tuple[str, str, re.Pattern[str], re.Pattern[str], str]] = [
    (
        "无数据面板",
        "panel",
        re.compile(r"(?:无|没有|不设|禁止|禁用|摒弃|不含)(?:任何)?(?:数据|属性|熟练度|系统|状态)?面板"),
        re.compile(r"【[^】\n]{0,12}(?:面板|属性栏|数据栏|状态栏)】|(?:数据|属性|熟练度|系统)面板"),
        "世界观明确禁止数据/属性面板，请改为纯叙述或残卷墨迹等符合设定的载体",
    ),
    (
        "不弹窗",
        "popup",
        re.compile(r"(?:不|无|没有|禁止|禁用)(?:会)?弹(?:窗|框|出提示)"),
        re.compile(r"(?:弹窗|弹出(?:了)?(?:一道|一个)?(?:提示|光幕|面板|系统))|【(?:提示|警告|系统消息)】"),
        "世界观明确禁止弹窗提示，请删除弹窗表现并改为自然感知描写",
    ),
    (
        "无提示音",
        "sound_prompt",
        re.compile(r"(?:无|没有|不设|禁止|禁用)(?:任何)?(?:系统|电子|机械)?提示音"),
        re.compile(r"(?:叮[！!~～]|滴[！!]|提示音响起|电子合成音|冰冷的机械音|系统提示音)"),
        "世界观明确禁止提示音，请删除“叮/提示音”等音效描写",
    ),
    (
        "无系统",
        "system",
        re.compile(r"(?:无|没有|非|不走|拒绝|摒弃)(?:任何)?(?:金手指)?系统(?:流|精灵|宿主|商城)?"),
        re.compile(r"(?:系统提示|系统商城|系统空间|系统奖励|宿主|叮[！!]|【系统[^】\n]*】)"),
        "世界观明确排除系统流设定，请改为符合当前世界观的表达",
    ),
]


def _quote_depth_delta(ch: str) -> int:
    if ch in _OPEN_QUOTES:
        return 1
    if ch in _CLOSE_QUOTES:
        return -1
    return 0


def _split_long_paragraph_quote_aware(
    para: str,
    max_chars: int = 80,
    target_min: int = 43,
    target_max: int = 55,
) -> List[str]:
    """Split a single paragraph strictly outside quotes while preserving every character."""
    if len(para) <= max_chars:
        return [para]

    # Collect safe split positions (index right AFTER sentence-ending punctuation
    # when quote depth == 0). Also keep trailing whitespace attached to left chunk.
    safe_breaks: List[int] = []
    depth = 0
    in_ascii_quote = False
    n = len(para)
    i = 0
    while i < n:
        ch = para[i]
        if ch == '"':
            in_ascii_quote = not in_ascii_quote
        else:
            d = _quote_depth_delta(ch)
            if d > 0:
                depth += d
            elif d < 0:
                depth = max(0, depth + d)
        if not in_ascii_quote and ch in _SENT_END_CHARS:
            j = i + 1
            tmp_depth = depth
            while j < n and para[j] in "’”」』)）】":
                if para[j] in _CLOSE_QUOTES:
                    tmp_depth = max(0, tmp_depth - 1)
                j += 1
            if tmp_depth == 0:
                depth = 0
                if j < n:
                    safe_breaks.append(j)
                i = j
                continue
        i += 1

    if not safe_breaks:
        return [para]

    parts: List[str] = []
    start = 0
    while n - start > max_chars:
        candidates = [b for b in safe_breaks if start < b < n]
        if not candidates:
            break
        within_max = [b for b in candidates if b - start <= max_chars]
        if within_max:
            # Prefer a break inside [target_min, target_max], else the longest <= max_chars.
            in_band = [b for b in within_max if target_min <= b - start <= target_max]
            if in_band:
                cut = in_band[-1]
            else:
                cut = max(within_max, key=lambda b: (b - start if b - start <= max_chars else -1))
        else:
            # All safe breaks exceed max_chars; take the earliest safe break outside quotes.
            cut = candidates[0]
        parts.append(para[start:cut])
        start = cut
    parts.append(para[start:])

    # Hard character-exact lossless guarantee: fallback cleanly if anything differs.
    if "".join(parts) != para:
        return [para]
    return [p for p in parts if p]


def _is_mergeable_pure_narrative(para: str) -> bool:
    s = para.strip()
    if not s:
        return False
    if any(ch in _ALL_QUOTE_CHARS for ch in s):
        return False
    if s.startswith(("#", "-", "*", "•", "・", "【", "[", ">")):
        return False
    if _DIVIDER_LINE_RE.match(s):
        return False
    return True


def balance_paragraphs_lossless(
    text: str,
    max_chars: int = 80,
    target_min: int = 43,
    target_max: int = 55,
    merge_choppy_runs: bool = False,
) -> str:
    """Losslessly split long paragraphs outside quotes and gently merge short pure-narrative lines.

    Never crosses blank-line scene breaks, never splits inside quotation marks,
    and preserves every non-newline character strictly verbatim.
    """
    if not text:
        return text

    eol = "\r\n" if "\r\n" in text else "\n"
    norm_text = text.replace("\r\n", "\n")

    # Preserve blank-line scene breaks as independent blocks so merging never crosses them.
    raw_lines = norm_text.split("\n")
    blocks: List[List[str]] = []
    cur: List[str] = []
    for line in raw_lines:
        if line.strip() == "":
            if cur:
                blocks.append(cur)
                cur = []
            blocks.append([""])
        else:
            cur.append(line)
    if cur:
        blocks.append(cur)

    # Step 1: Quote-aware lossless split per paragraph.
    split_blocks: List[List[str]] = []
    for blk in blocks:
        if blk == [""]:
            split_blocks.append(blk)
            continue
        new_blk: List[str] = []
        for para in blk:
            if len(para) > max_chars:
                new_blk.extend(
                    _split_long_paragraph_quote_aware(
                        para,
                        max_chars=max_chars,
                        target_min=target_min,
                        target_max=target_max,
                    )
                )
            else:
                new_blk.append(para)
        split_blocks.append(new_blk)

    # Step 2: Gentle pure-narrative merge within each non-blank block.
    merged_blocks: List[List[str]] = []
    for blk in split_blocks:
        if blk == [""]:
            merged_blocks.append(blk)
            continue
        out_blk: List[str] = []
        for para in blk:
            if (
                out_blk
                and _is_mergeable_pure_narrative(out_blk[-1])
                and _is_mergeable_pure_narrative(para)
                and (len(out_blk[-1]) < target_min or len(para) < target_min)
                and len(out_blk[-1]) + len(para) <= max_chars
            ):
                out_blk[-1] = out_blk[-1] + para
            else:
                out_blk.append(para)
        merged_blocks.append(out_blk)

    result = "\n".join(line for blk in merged_blocks for line in blk)

    if merge_choppy_runs and "\n\n" in result:
        # Also fuse runs of >=3 consecutive <=25-char pure-narrative lines separated by single blank lines (\n\n)
        # while strictly preserving dialogue quotes, panels, dramatic <7-char punches, and double+ scene breaks.
        def _is_choppy_line(s: str) -> bool:
            st = s.strip()
            return (
                _is_mergeable_pure_narrative(st)
                and 7 <= len(st) <= 25
                and st.endswith("。")
                and not re.match(r"^[^。，]{1,14}[：:]", st)
            )

        res_lines = result.split("\n")
        # Pairwise scan single-line paragraphs separated by single blank lines
        para_tokens: List[Tuple[str, int]] = []  # (line_text, trailing_blank_count)
        i = 0
        n_res = len(res_lines)
        valid_para_stream = True
        while i < n_res:
            if res_lines[i].strip() == "":
                valid_para_stream = False
                break
            txt_ln = res_lines[i]
            j = i + 1
            blanks = 0
            while j < n_res and res_lines[j].strip() == "":
                blanks += 1
                j += 1
            para_tokens.append((txt_ln, blanks))
            i = j

        if valid_para_stream and para_tokens:
            out_tokens: List[Tuple[str, int]] = []
            idx_t = 0
            m_tok = len(para_tokens)
            while idx_t < m_tok:
                ln_t, bl_t = para_tokens[idx_t]
                if _is_choppy_line(ln_t):
                    run_end = idx_t
                    while (
                        run_end + 1 < m_tok
                        and para_tokens[run_end][1] == 1
                        and _is_choppy_line(para_tokens[run_end + 1][0])
                    ):
                        run_end += 1
                    run_len = run_end - idx_t + 1
                    if run_len >= 3:
                        buf = para_tokens[idx_t][0].strip()
                        last_bl = para_tokens[run_end][1]
                        for k in range(idx_t + 1, run_end + 1):
                            nxt_s = para_tokens[k][0].strip()
                            if len(buf) + len(nxt_s) <= target_max:
                                buf += nxt_s
                            else:
                                out_tokens.append((buf, 1))
                                buf = nxt_s
                        out_tokens.append((buf, last_bl))
                        idx_t = run_end + 1
                        continue
                out_tokens.append((ln_t, bl_t))
                idx_t += 1

            rebuilt_lines: List[str] = []
            for p_s, p_bl in out_tokens:
                rebuilt_lines.append(p_s)
                if p_bl > 0:
                    rebuilt_lines.extend([""] * p_bl)
            candidate_res = "\n".join(rebuilt_lines)
            if candidate_res.replace("\n", "") == norm_text.replace("\n", ""):
                result = candidate_res

    # Safety fallback: guarantee zero non-newline character loss or reordering.
    if result.replace("\n", "") != norm_text.replace("\n", ""):
        return text

    return result.replace("\n", eol) if eol == "\r\n" else result


def _normalize_for_dup(s: str) -> str:
    return _NORM_STRIP_RE.sub("", s)


def _bigrams(s: str) -> set[str]:
    return {s[i : i + 2] for i in range(len(s) - 1)} if len(s) >= 2 else set()


def dedupe_near_duplicate_paragraphs(
    text: str,
    jaccard_threshold: float = 0.80,
    min_norm_len: int = 10,
) -> Tuple[str, List[Dict[str, Any]]]:
    """Remove obvious exact or near-duplicate non-empty paragraphs cleanly.

    Preserves blank-line scene breaks without creating runs of 3+ newlines.
    """
    if not text:
        return text, []

    eol = "\r\n" if "\r\n" in text else "\n"
    lines = text.replace("\r\n", "\n").split("\n")
    kept: List[str] = []
    seen: List[Tuple[int, str, set[str]]] = []
    removed: List[Dict[str, Any]] = []

    for idx, line in enumerate(lines, start=1):
        stripped = line.strip()
        if not stripped:
            if kept and kept[-1].strip() == "":
                continue
            kept.append(line)
            continue
        if stripped.startswith(("#", "【")) or _DIVIDER_LINE_RE.match(stripped):
            kept.append(line)
            continue

        norm = _normalize_for_dup(stripped)
        if len(norm) < min_norm_len:
            kept.append(line)
            continue

        bg = _bigrams(norm)
        dup_of: Optional[int] = None
        dup_sim = 0.0
        for prev_line, prev_norm, prev_bg in seen:
            if norm == prev_norm:
                dup_of = prev_line
                dup_sim = 1.0
                break
            lr = min(len(norm), len(prev_norm)) / max(len(norm), len(prev_norm))
            if lr < 0.75:
                continue
            union = len(bg | prev_bg)
            if union > 0:
                sim = len(bg & prev_bg) / union
                if sim >= jaccard_threshold:
                    dup_of = prev_line
                    dup_sim = round(sim, 3)
                    break

        if dup_of is not None:
            removed.append(
                {
                    "line": idx,
                    "duplicate_of_line": dup_of,
                    "similarity": dup_sim,
                    "snippet": stripped[:60],
                }
            )
            continue

        seen.append((idx, norm, bg))
        kept.append(line)

    cleaned = "\n".join(kept)
    cleaned = re.sub(r"\n{3,}", "\n\n", cleaned)
    return (cleaned.replace("\n", eol) if eol == "\r\n" else cleaned), removed


def extract_world_bible_taboos(world_bible: str) -> List[Dict[str, str]]:
    """Dynamically extract explicit negative constraints from world_bible text."""
    if not world_bible or not world_bible.strip():
        return []
    found: List[Dict[str, str]] = []
    seen_cats: set[str] = set()
    for label, cat, trigger_re, violation_re, tip in _TABOO_RULES:
        m = trigger_re.search(world_bible)
        if m and cat not in seen_cats:
            seen_cats.add(cat)
            found.append(
                {
                    "constraint": m.group(0),
                    "category": cat,
                    "label": label,
                    "pattern": violation_re.pattern,
                    "tip": tip,
                }
            )
    return found


def detect_world_bible_violations(text: str, world_bible: str) -> List[Dict[str, Any]]:
    """Check prose lines against negative constraints extracted from world_bible."""
    if not text or not world_bible:
        return []
    taboos = extract_world_bible_taboos(world_bible)
    if not taboos:
        return []

    _SOFT_SFX_RE = re.compile(r"^(?:叮|滴)[！!~～]?$")
    violations: List[Dict[str, Any]] = []
    for idx, line in enumerate(text.splitlines(), start=1):
        stripped = line.strip()
        if not stripped:
            continue
        for t in taboos:
            rx = re.compile(t["pattern"])
            for m in rx.finditer(stripped):
                matched = m.group(0)
                is_soft_sfx = (
                    t["category"] in ("sound_prompt", "system")
                    and bool(_SOFT_SFX_RE.match(matched))
                )
                violations.append(
                    {
                        "line": idx,
                        "constraint": t["constraint"],
                        "category": t["category"],
                        "match": matched,
                        "snippet": stripped[:80],
                        "tip": (
                            "检测到拟声词「叮/滴」，如为打铁、铜铃等物理音效可忽略，如为系统提示音请改写"
                            if is_soft_sfx
                            else t["tip"]
                        ),
                        "severity": "warning" if is_soft_sfx else "violation",
                    }
                )
    return violations


def build_surgical_repair_targets(
    report: Dict[str, Any],
    text: str = "",
    world_bible: str = "",
) -> List[Dict[str, Any]]:
    """Collect schema-aligned single-sentence repair targets from a de-AI report."""
    lines = text.splitlines() if text else []
    targets: List[Dict[str, Any]] = []
    seen: set[Tuple[int, str, str]] = set()

    def _add(line_no: int, kind: str, marker: str, tip: str, snippet: str = "") -> None:
        key = (line_no, kind, marker)
        if key in seen:
            return
        seen.add(key)
        sentence = snippet
        if not sentence and 1 <= line_no <= len(lines):
            sentence = lines[line_no - 1].strip()
        targets.append(
            {
                "line": line_no,
                "kind": kind,
                "marker": marker,
                "tip": tip,
                "sentence": sentence,
            }
        )

    # 1. blacklist_hits (includes 比喻叠用)
    for h in report.get("blacklist_hits") or []:
        if not isinstance(h, dict):
            continue
        ln = int(h.get("line") or 0)
        match = str(h.get("match") or "").strip()
        tip = str(h.get("tip") or "").strip()
        kind = "metaphor_stack" if "比喻叠用" in match or "比喻叠用" in tip else "blacklist"
        _add(ln, kind, match, tip, str(h.get("snippet") or ""))

    # 2. metaphor_cluster_hits (lines + markers)
    for c in report.get("metaphor_cluster_hits") or []:
        if not isinstance(c, dict):
            continue
        c_lines = c.get("lines") or []
        markers = [str(m) for m in (c.get("markers") or []) if m]
        marker_lbl = "、".join(markers[:3]) or "连续比喻"
        for ln in c_lines:
            _add(
                int(ln),
                "metaphor_cluster",
                marker_lbl,
                "连续段落比喻过密，建议删改此处比喻为直接动作或感官白描",
                str(c.get("snippet") or ""),
            )

    # 3. ending_warnings
    for pat in report.get("ending_warnings") or []:
        pat_s = str(pat)
        ln = len(lines)
        for i in range(len(lines) - 1, -1, -1):
            try:
                if re.search(pat_s, lines[i]):
                    ln = i + 1
                    break
            except re.error:
                continue
        _add(ln, "ending_cliche", pat_s, "章尾出现升华/总结套话，改为具体动作或悬念收尾")

    # 4. micro_cun_hits
    for term in dict.fromkeys(str(x) for x in (report.get("micro_cun_hits") or []) if x):
        ln = 0
        for i, l in enumerate(lines, start=1):
            if term in l:
                ln = i
                break
        _add(ln, "micro_cun", term, "传统微距量词偏模板化，建议改为自然动作描述")

    # 5. near_dup_sentences
    for label in report.get("near_dup_sentences") or []:
        ls = str(label)
        m = _NEAR_DUP_LABEL_RE.search(ls)
        ln = int(m.group(2)) if m else 0
        _add(ln, "near_dup", ls, "跨段近似重复句，请改写为新信息或删去重复表述")

    # 6. world_bible_violations (from report or freshly computed)
    wb_hits = report.get("world_bible_violations")
    if wb_hits is None and world_bible and text:
        wb_hits = detect_world_bible_violations(text, world_bible)
    for w in wb_hits or []:
        if not isinstance(w, dict):
            continue
        _add(
            int(w.get("line") or 0),
            "world_bible_taboo",
            str(w.get("match") or w.get("constraint") or ""),
            str(w.get("tip") or "违反世界观负面约束"),
            str(w.get("snippet") or ""),
        )

    return targets


def _count_report_issues(report: Dict[str, Any]) -> int:
    return (
        int(report.get("total_hit_count", 0))
        + sum(int(h.get("count", 1)) for h in (report.get("psych_tell_hits") or []) if isinstance(h, dict))
        + len(report.get("metaphor_cluster_hits") or [])
        + len(report.get("ending_warnings") or [])
        + len(report.get("micro_cun_hits") or [])
        + len(report.get("near_dup_sentences") or [])
        + len(report.get("world_bible_violations") or [])
    )


def run_surgical_repair_loop(
    text: str,
    repair_fn: Callable[[Dict[str, Any], str], Optional[str]],
    max_rounds: int = 12,
    platform_style: str = "qidian_classic",
    ignore_terms: Optional[Any] = None,
    world_bible: str = "",
) -> Dict[str, Any]:
    """Iteratively repair single flagged sentences with strict monotonic acceptance.

    `repair_fn(target, current_line)` returns a replacement line/sentence string
    or None to skip. A replacement is accepted only if total issue count strictly
    decreases, or stays equal with a strictly higher score and no added taboo/blacklist hits.
    """
    from .moshu_service import run_de_ai_check

    working = text
    report = run_de_ai_check(
        working,
        platform_style=platform_style,
        ignore_terms=ignore_terms,
        world_bible=world_bible or None,
    )
    initial_score = int(report.get("score", 100))
    initial_issues = _count_report_issues(report)
    applied_count = 0
    rounds_run = 0
    tried_keys: set[Tuple[int, str, str]] = set()

    for _ in range(max(0, max_rounds)):
        targets = build_surgical_repair_targets(report, text=working, world_bible=world_bible)
        candidate = next(
            (t for t in targets if (t["line"], t["kind"], t["marker"]) not in tried_keys and t["line"] >= 1),
            None,
        )
        if candidate is None:
            break

        rounds_run += 1
        key = (candidate["line"], candidate["kind"], candidate["marker"])
        tried_keys.add(key)

        lines = working.splitlines()
        idx = candidate["line"] - 1
        if idx < 0 or idx >= len(lines):
            continue
        orig_line = lines[idx]
        if not orig_line.strip():
            continue

        rev = repair_fn(candidate, orig_line)
        if not rev or not isinstance(rev, str):
            continue
        rev_clean = rev.strip()
        if not rev_clean or rev_clean == orig_line.strip():
            continue
        # Guard against destructive truncation.
        if len(rev_clean) < max(4, int(len(orig_line.strip()) * 0.4)):
            continue

        cand_lines = list(lines)
        cand_lines[idx] = rev_clean
        cand_text = "\n".join(cand_lines)
        new_report = run_de_ai_check(
            cand_text,
            platform_style=platform_style,
            ignore_terms=ignore_terms,
            world_bible=world_bible or None,
        )

        cur_issues = _count_report_issues(report)
        new_issues = _count_report_issues(new_report)
        cur_score = int(report.get("score", 100))
        new_score = int(new_report.get("score", 100))
        cur_wb = len(report.get("world_bible_violations") or [])
        new_wb = len(new_report.get("world_bible_violations") or [])
        cur_bl = int(report.get("total_hit_count", 0))
        new_bl = int(new_report.get("total_hit_count", 0))

        strictly_better = (
            new_wb <= cur_wb
            and new_bl <= cur_bl
            and (new_issues < cur_issues or (new_issues == cur_issues and new_score > cur_score))
        )
        if strictly_better:
            working = cand_text
            report = new_report
            applied_count += 1
            # Re-allow future checks on updated text lines.
            tried_keys.clear()

    return {
        "text": working,
        "initial_score": initial_score,
        "final_score": int(report.get("score", 100)),
        "initial_issues": initial_issues,
        "final_issues": _count_report_issues(report),
        "applied_count": applied_count,
        "rounds_run": rounds_run,
        "remaining_targets": build_surgical_repair_targets(report, text=working, world_bible=world_bible),
    }


def validate_chapter_title(
    title: str,
    recent_titles: Sequence[str] = (),
    min_len: int = 2,
    max_len: int = 5,
) -> Tuple[bool, List[str]]:
    """Validate a short chapter title with zero hard slicing/truncation.

    Rejects:
    - empty, bracketed/quoted, prefixed (`第X章`), or incomplete trailing punctuation
    - length outside [min_len, max_len]
    - exact match or 2–3 char suffix clash across the last 20 recent titles
    - 2-char bigram/root clash across the last 5 recent titles
    """
    reasons: List[str] = []
    t = (title or "").strip()
    if not t:
        return False, ["标题为空"]
    if _TITLE_PREFIX_RE.search(t):
        reasons.append("包含章节序号前缀")
    if _TITLE_BAD_CHARS_RE.search(t):
        reasons.append("包含括号、引号或省略号等非法符号")
    if t[-1] in "，。！？；：、-—·":
        reasons.append("标题以标点结尾疑似截断")
    if len(t) < min_len or len(t) > max_len:
        reasons.append(f"字数 {len(t)} 不在 {min_len}~{max_len} 字范围内")

    norm_recent_20 = [
        _NORM_STRIP_RE.sub("", _TITLE_PREFIX_RE.sub("", str(rt or "")).strip())
        for rt in list(recent_titles)[-20:]
    ]
    norm_recent_20 = [r for r in norm_recent_20 if r]
    norm_t = _NORM_STRIP_RE.sub("", t)

    if norm_t and norm_t in norm_recent_20:
        reasons.append(f"与近20章标题完全重复：{norm_t}")

    for rt in norm_recent_20:
        if rt == norm_t:
            continue
        for k in (3, 2):
            if len(norm_t) >= k and len(rt) >= k and norm_t[-k:] == rt[-k:]:
                reasons.append(f"与近20章标题「{rt}」尾部{k}字重复（{norm_t[-k:]}）")
                break

    norm_recent_5 = norm_recent_20[-5:]
    t_bgs = _bigrams(norm_t)
    if t_bgs:
        for rt in norm_recent_5:
            shared = sorted(t_bgs & _bigrams(rt))
            if shared:
                reasons.append(f"与近5章标题「{rt}」词根/二元词重复（{'、'.join(shared[:2])}）")

    return len(reasons) == 0, list(dict.fromkeys(reasons))


_OPENING_DIALOGUE_RE = re.compile(r'[“「『][^”」』]{1,200}[”」』]|"[^"]{1,200}"')
_OPENING_CONFLICT_RE = re.compile(
    r"(?:退婚|赔钱|交出|滚|死|杀|抢|逼|押|欠|断指|抄家|贬|逐出|跪|巴掌|刀|剑|血|火|炸|破产|举报|算账|对质|撕|骂|冷笑|怒|厉声|逼问|威胁|危机|埋伏|失踪|尸体|毒)"
)
_ANTI_SUMMARY_ENDING_RES = [
    re.compile(r"既然这条路走得通"),
    re.compile(r"(?:好戏|大戏|故事|游戏|一切|麻烦)?才刚刚开始"),
    re.compile(r"真正的.{1,12}才.{0,4}开始"),
    re.compile(r"属于.{1,10}的.{1,8}(?:时代|传奇|故事)"),
    re.compile(r"命运的齿轮开始转动"),
    re.compile(r"未来可期|前路漫漫|这只是开始"),
]


def check_opening_hook(text: str, ch_num: int = 1) -> Dict[str, Any]:
    """Measure opening hook pace & detect Ch1-3 anti-summary endings."""
    raw = (text or "").strip()
    if not raw:
        return {
            "ch_num": ch_num,
            "chars_to_first_dialogue": None,
            "chars_to_first_conflict": None,
            "dialogue_ratio": 0.0,
            "anti_summary_warnings": [],
        }

    dm = _OPENING_DIALOGUE_RE.search(raw)
    chars_to_first_dialogue = dm.start() if dm else None

    cm = _OPENING_CONFLICT_RE.search(raw)
    chars_to_first_conflict = cm.start() if cm else None

    dialogue_chars = sum(len(m.group(0)) for m in _OPENING_DIALOGUE_RE.finditer(raw))
    dialogue_ratio = round(dialogue_chars / max(1, len(raw)), 4)

    anti_summary_warnings: List[str] = []
    if 1 <= int(ch_num or 1) <= 3:
        tail = "\n".join(line.strip() for line in raw.splitlines() if line.strip())[-220:]
        for rx in _ANTI_SUMMARY_ENDING_RES:
            m = rx.search(tail)
            if m:
                anti_summary_warnings.append(
                    f"第 {ch_num} 章章末出现总结腔收尾「{m.group(0)}」，建议改为具体行动或悬念钩子收尾"
                )

    return {
        "ch_num": int(ch_num or 1),
        "chars_to_first_dialogue": chars_to_first_dialogue,
        "chars_to_first_conflict": chars_to_first_conflict,
        "dialogue_ratio": dialogue_ratio,
        "anti_summary_warnings": anti_summary_warnings,
    }


_UNEXPECTED_ENGLISH_ALLOWLIST = frozenset({"ai","api","app","atm","bgm","boss","bug","cctv","ceo","cfo","cg","cp","cpu","css","cto","dna","dvd","epub","fbi","fps","gb","gif","gps","gpu","hp","html","http","https","id","ip","iq","it","jpg","json","kb","kg","km","ktv","led","lv","mb","md","mp","mv","npc","ok","os","pc","pdf","pk","pm","png","pov","ppt","qq","qr","ram","rpg","rv","sim","sms","sos","spa","suv","tv","txt","ui","url","usb","utf","vip","vr","vs","wifi","xp"})
_UNEXPECTED_ENGLISH_RE = re.compile(r"[A-Za-z]{2,}")


def detect_unexpected_english(text: str, allowlist: Optional[set[str]] = None) -> List[Dict[str, Any]]:
    """检测中文正文或大纲中意外混入的非白名单英文单词（纯增量诊断，不改变既有评分）。"""
    if not text:
        return []
    allowed = _UNEXPECTED_ENGLISH_ALLOWLIST if allowlist is None else {w.lower() for w in allowlist}
    grouped: Dict[str, Dict[str, Any]] = {}
    for line_no, raw_line in enumerate(text.splitlines(), start=1):
        for m in _UNEXPECTED_ENGLISH_RE.finditer(raw_line):
            word = m.group(0)
            key = word.lower()
            if key in allowed:
                continue
            entry = grouped.get(key)
            if entry is None:
                lo = max(0, m.start() - 12)
                hi = min(len(raw_line), m.end() + 12)
                grouped[key] = {"word": word, "line": line_no, "count": 1, "snippet": raw_line[lo:hi].strip()}
            else:
                entry["count"] += 1
    return list(grouped.values())
