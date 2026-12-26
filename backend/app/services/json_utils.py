"""Unified, ultra-tolerant JSON extractor & repairer for LLM / reasoning model outputs."""

import json
import re
from typing import Any, Dict, List, Optional, Tuple


def strip_think_and_fences(raw: str) -> str:
    if not raw:
        return ""
    cleaned = re.sub(r"<think>[\s\S]*?(?:</think>|$)", "", raw, flags=re.IGNORECASE).strip()
    if not cleaned:
        cleaned = raw.strip()
    fenced = re.search(r"```(?:json|markdown|md)?\s*([\s\S]*?)\s*```", cleaned, flags=re.IGNORECASE)
    if fenced and ("{" in fenced.group(1) or "[" in fenced.group(1)):
        cleaned = fenced.group(1).strip()
    else:
        cleaned = re.sub(r"^```(?:json)?\s*", "", cleaned, flags=re.IGNORECASE)
        cleaned = re.sub(r"\s*```$", "", cleaned).strip()
    # Strip accidental Markdown list bullets before JSON keys
    cleaned = re.sub(r'(?m)^\s*[-*]\s+(?=")', "", cleaned)
    return cleaned.strip()


def _repair_json_strings_single_pass(s: str) -> str:
    """Single-pass state machine: escape unescaped inner double quotes AND raw control chars."""
    out: List[str] = []
    in_str = False
    esc = False
    n = len(s)
    for i, ch in enumerate(s):
        if esc:
            out.append(ch)
            esc = False
            continue
        if ch == "\\":
            out.append(ch)
            esc = True
            continue
        if ch == '"':
            if not in_str:
                in_str = True
                out.append(ch)
            else:
                j = i + 1
                while j < n and s[j] in " \t\r\n":
                    j += 1
                if j >= n or s[j] in ",}]:":
                    in_str = False
                    out.append(ch)
                else:
                    out.append('\\"')
            continue
        if in_str:
            if ch == "\n":
                out.append("\\n")
            elif ch == "\r":
                continue
            elif ch == "\t":
                out.append("  ")
            elif ord(ch) < 32:
                continue
            else:
                out.append(ch)
        else:
            out.append(ch)
    return "".join(out)


def _auto_close_truncated(fixed: str) -> str:
    attempt = fixed.rstrip(", \n\t:")
    in_str = False
    esc = False
    stack: List[str] = []
    for ch in attempt:
        if esc:
            esc = False
            continue
        if ch == "\\":
            esc = True
            continue
        if ch == '"':
            in_str = not in_str
        elif not in_str:
            if ch == "{":
                stack.append("}")
            elif ch == "[":
                stack.append("]")
            elif ch in ("}", "]") and stack and stack[-1] == ch:
                stack.pop()
    if in_str:
        attempt += '"'
    attempt = re.sub(r",\s*$", "", attempt)
    attempt += "".join(reversed(stack))
    return re.sub(r",\s*([}\]])", r"\1", attempt)


def parse_json_robust(raw: str, expect_array: bool = False) -> Optional[Any]:
    """Multi-stage tolerant JSON extractor & repairer for objects or arrays."""
    if not raw or not raw.strip():
        return None
    cleaned = strip_think_and_fences(raw)
    if not cleaned:
        return None

    open_ch, close_ch = ("[", "]") if expect_array else ("{", "}")
    start = cleaned.find(open_ch)
    if start == -1:
        return None
    end = cleaned.rfind(close_ch)
    candidate = cleaned[start : end + 1] if end > start else cleaned[start:]

    def _check(obj: Any) -> Optional[Any]:
        if expect_array and isinstance(obj, list):
            return obj
        if not expect_array and isinstance(obj, dict):
            return obj
        return None

    # Stage 1: Direct strict=False parse with trailing comma cleanup
    try:
        res = _check(json.loads(re.sub(r",\s*([}\]])", r"\1", candidate), strict=False))
        if res is not None:
            return res
    except (json.JSONDecodeError, TypeError, ValueError):
        pass

    # Stage 2: Single-pass inner quote + control char repair
    fixed = re.sub(r",\s*([}\]])", r"\1", _repair_json_strings_single_pass(candidate))
    try:
        res = _check(json.loads(fixed, strict=False))
        if res is not None:
            return res
    except (json.JSONDecodeError, TypeError, ValueError):
        pass

    # Stage 3: Auto-close truncated JSON
    closed = _auto_close_truncated(fixed)
    try:
        res = _check(json.loads(closed, strict=False))
        if res is not None:
            return res
    except (json.JSONDecodeError, TypeError, ValueError):
        pass

    return None


def parse_json_obj_with_anchor_fallback(
    raw: str,
    anchor_keys: Optional[List[str]] = None,
) -> Optional[Dict[str, Any]]:
    """Parse JSON object robustly; if severely malformed and anchor_keys provided, extract by key anchors."""
    parsed = parse_json_robust(raw, expect_array=False)
    if isinstance(parsed, dict):
        return parsed
    if not anchor_keys or not raw:
        return None

    cleaned = strip_think_and_fences(raw)
    anchors: List[Tuple[int, int, str]] = []
    for k in anchor_keys:
        for m in re.finditer(rf'"{re.escape(k)}"\s*:', cleaned):
            anchors.append((m.start(), m.end(), k))
    if not anchors:
        return None
    anchors.sort(key=lambda x: x[0])
    extracted: Dict[str, Any] = {}
    for idx, (_s, val_start, key) in enumerate(anchors):
        val_end = anchors[idx + 1][0] if idx + 1 < len(anchors) else len(cleaned)
        seg = cleaned[val_start:val_end].strip()
        seg = re.sub(r"[\s,\}\]]+$", "", seg).strip()
        if seg.startswith('"'):
            seg = seg[1:]
        if seg.endswith('"'):
            seg = seg[:-1]
        seg = seg.replace('\\"', '"').replace("\\n", "\n").strip()
        if seg:
            extracted[key] = seg
    return extracted or None
