#!/usr/bin/env python3
"""Single-command offline seam verification for moshu-writer-assistant.

Zero live LLM/search tokens, zero git calls, never mutates live DB.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

ROOT = Path(__file__).resolve().parent.parent


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def hex_to_rgb(hx: str) -> Tuple[int, int, int]:
    hx = hx.strip().lstrip("#")
    if len(hx) == 3:
        hx = "".join(c * 2 for c in hx)
    return int(hx[0:2], 16), int(hx[2:4], 16), int(hx[4:6], 16)


def blend_over(fg: Tuple[int, int, int], bg: Tuple[int, int, int], alpha: float) -> Tuple[int, int, int]:
    return tuple(round(fg[i] * alpha + bg[i] * (1.0 - alpha)) for i in range(3))  # type: ignore[return-value]


def rel_luminance(rgb: Tuple[int, int, int]) -> float:
    def chan(v: int) -> float:
        c = v / 255.0
        return c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4

    r, g, b = chan(rgb[0]), chan(rgb[1]), chan(rgb[2])
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def contrast_ratio(c1: Tuple[int, int, int], c2: Tuple[int, int, int]) -> float:
    l1, l2 = rel_luminance(c1), rel_luminance(c2)
    hi, lo = max(l1, l2), min(l1, l2)
    return (hi + 0.05) / (lo + 0.05)


def parse_css_theme_tokens(css_text: str) -> Tuple[Dict[str, str], Dict[str, str]]:
    dark_split = re.search(r'(?:\.dark|\[data-theme=["\']?dark["\']?\])', css_text)
    light_part = css_text[: dark_split.start()] if dark_split else css_text
    dark_part = css_text[dark_split.start() :] if dark_split else ""
    pat = re.compile(r"(--color-[a-z0-9-]+)\s*:\s*(#[0-9a-fA-F]{3,6})")
    return dict(pat.findall(light_part)), dict(pat.findall(dark_part))


def find_backend_python() -> str:
    for cand in (
        ROOT / "backend" / ".venv" / "Scripts" / "python.exe",
        ROOT / ".venv" / "Scripts" / "python.exe",
        ROOT / "backend" / ".venv" / "bin" / "python",
    ):
        if cand.exists():
            return str(cand)
    return sys.executable


def find_esbuild() -> Optional[str]:
    for cand in (
        ROOT / "frontend" / "node_modules" / "@esbuild" / "win32-x64" / "esbuild.exe",
        ROOT / "frontend" / "node_modules" / ".bin" / "esbuild.cmd",
        ROOT / "frontend" / "node_modules" / ".bin" / "esbuild",
    ):
        if cand.exists():
            return str(cand)
    return shutil.which("esbuild")


def find_chrome() -> Optional[str]:
    for cand in (
        r"C:\Program Files\Google\Chrome\Application\chrome.exe",
        r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
    ):
        if os.path.exists(cand):
            return cand
    return shutil.which("chrome") or shutil.which("chromium")


def gate_rules_parity() -> Dict[str, Any]:
    a = ROOT / "shared" / "engine_rules.json"
    b = ROOT / "mobile_app" / "assets" / "engine_rules.json"
    if not a.exists() or not b.exists():
        return {"status": "FAIL", "detail": f"missing: shared={a.exists()}, mobile={b.exists()}"}
    ha, hb = sha256_file(a), sha256_file(b)
    if ha != hb:
        return {"status": "FAIL", "detail": f"sha256 mismatch: {ha[:12]} != {hb[:12]}"}
    return {"status": "PASS", "detail": f"sha256={ha[:16]} bytes={a.stat().st_size}"}


def gate_frontend_static_hygiene() -> Dict[str, Any]:
    src_dir = ROOT / "frontend" / "src"
    css_path = src_dir / "index.css"
    dark_hits: List[str] = []
    typo_hits: List[str] = []
    dark_pat = re.compile(r"(?<![A-Za-z0-9_-])dark:[A-Za-z0-9_:\-/\[\].%]+")
    typo_pat = re.compile(r"[A-Za-z0-9-]+/100/[0-9]+")
    scanned = 0
    for path in sorted(src_dir.rglob("*")):
        if path.suffix not in (".ts", ".tsx"):
            continue
        scanned += 1
        text = path.read_text(encoding="utf-8", errors="ignore")
        text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
        for idx, line in enumerate(text.splitlines(), 1):
            stripped = line.lstrip()
            if stripped.startswith("//") or stripped.startswith("*"):
                continue
            if dark_pat.search(line):
                dark_hits.append(f"{path.relative_to(ROOT)}:{idx}")
            if typo_pat.search(line):
                typo_hits.append(f"{path.relative_to(ROOT)}:{idx}")
    light_tokens, _ = parse_css_theme_tokens(css_path.read_text(encoding="utf-8"))
    bg_base = hex_to_rgb("#fcfcfc")
    rose_500 = hex_to_rgb(light_tokens.get("--color-rose-500", "#e11d48"))
    bg_rose_tint = blend_over(rose_500, bg_base, 0.10)
    ratios: Dict[str, float] = {}
    contrast_fails: List[str] = []
    for tok in ("--color-emerald-400", "--color-rose-400"):
        hx = light_tokens.get(tok)
        if not hx:
            contrast_fails.append(f"missing {tok}")
            continue
        fg = hex_to_rgb(hx)
        r_base = round(contrast_ratio(fg, bg_base), 2)
        r_tint = round(contrast_ratio(fg, bg_rose_tint), 2)
        ratios[tok] = r_base
        ratios[f"{tok}@rose10"] = r_tint
        if r_base < 4.5:
            contrast_fails.append(f"{tok}={hx} vs #fcfcfc={r_base}")
        if r_tint < 4.5:
            contrast_fails.append(f"{tok}={hx} vs rose500/10={r_tint}")
    issues: List[str] = []
    if dark_hits:
        issues.append(f"dark:{len(dark_hits)} ({dark_hits[:3]})")
    if typo_hits:
        issues.append(f"/100/:{len(typo_hits)} ({typo_hits[:3]})")
    issues.extend(contrast_fails)
    if issues:
        return {"status": "FAIL", "detail": f"scanned={scanned} " + "; ".join(issues)}
    return {"status": "PASS", "detail": f"scanned={scanned} dark=0 /100/=0 ratios={ratios}"}


def gate_backend_health_route_order() -> Dict[str, Any]:
    main_py = ROOT / "backend" / "app" / "main.py"
    lines = main_py.read_text(encoding="utf-8").splitlines()
    health_line = next((i + 1 for i, l in enumerate(lines) if '@app.get("/api/health")' in l), None)
    spa_line = next((i + 1 for i, l in enumerate(lines) if '@app.get("/{full_path:path}")' in l), None)
    if health_line is None or spa_line is None:
        return {"status": "FAIL", "detail": f"health={health_line} spa={spa_line}"}
    if health_line >= spa_line:
        return {"status": "FAIL", "detail": f"order violation: health={health_line} >= spa={spa_line}"}
    return {"status": "PASS", "detail": f"health={health_line} < spa={spa_line}"}


def gate_backend_empty_overwrite_contract() -> Dict[str, Any]:
    py = find_backend_python()
    backend_dir = ROOT / "backend"
    contract_script = r"""
import json, sys, tempfile
from pathlib import Path
from fastapi import HTTPException

with tempfile.TemporaryDirectory() as td:
    tmp = Path(td)
    tmp_db = tmp / "contract_test.db"
    tmp_data = tmp / "data"
    tmp_projects = tmp / "projects"
    tmp_data.mkdir()
    tmp_projects.mkdir()

    import app.config as cfg
    cfg.DB_PATH = tmp_db
    for attr in ("DATA_DIR", "PROJECTS_DIR", "EXPORTS_DIR"):
        if hasattr(cfg, attr):
            setattr(cfg, attr, tmp_projects if attr == "PROJECTS_DIR" else tmp_data)

    import app.database as db
    db.DB_PATH = tmp_db
    db.init_db()

    import app.routers.projects as proj_router
    for fn_name in ("sync_project_markdown", "reindex_chapter_chunks", "record_sync_tombstone", "clear_sync_tombstone"):
        if hasattr(proj_router, fn_name):
            setattr(proj_router, fn_name, lambda *a, **k: None)

    from app.models import ProjectUpdate, ChapterUpdate

    with db.db_session() as conn:
        cur = conn.execute(
            "INSERT INTO projects (title, volume_outlines, created_at, updated_at) VALUES (?, ?, '2026-01-01T00:00:00', '2026-01-01T00:00:00')",
            ("contract-test", "卷一：测试卷纲\n" + ("主线推进节点。" * 25)),
        )
        pid = cur.lastrowid
        cur2 = conn.execute(
            "INSERT INTO chapters (project_id, chapter_num, title, outline, content, updated_at) VALUES (?, 1, '第1章', ?, '', '2026-01-01T00:00:00')",
            (pid, "细纲要点：" + ("冲突升级。" * 25)),
        )
        cid = cur2.lastrowid

    def has_empty_overwrite(exc):
        det = exc.detail if isinstance(exc.detail, dict) else {}
        return exc.status_code == 409 and any(i.get("code") == "EMPTY_OVERWRITE" for i in det.get("issues", []))

    res = {}
    try:
        proj_router.update_project(pid, ProjectUpdate(volume_outlines=""))
        res["project_block"] = "NO_ERROR"
    except HTTPException as exc:
        res["project_block"] = "409_EMPTY_OVERWRITE" if has_empty_overwrite(exc) else f"UNEXPECTED_{exc.status_code}"

    proj_router.update_project(pid, ProjectUpdate(volume_outlines="", skip_post_check=True))
    res["project_skip"] = "OK"

    try:
        proj_router.update_chapter(pid, cid, ChapterUpdate(outline=""))
        res["chapter_block"] = "NO_ERROR"
    except HTTPException as exc:
        res["chapter_block"] = "409_EMPTY_OVERWRITE" if has_empty_overwrite(exc) else f"UNEXPECTED_{exc.status_code}"

    proj_router.update_chapter(pid, cid, ChapterUpdate(outline="", skip_post_check=True))
    res["chapter_skip"] = "OK"

    print(json.dumps(res))
"""
    proc = subprocess.run(
        [py, "-c", contract_script],
        cwd=str(backend_dir),
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=30,
    )
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout).strip().splitlines()[-3:]
        return {"status": "FAIL", "detail": f"exit={proc.returncode} err={' | '.join(err)}"}
    data = json.loads(proc.stdout.strip().splitlines()[-1])
    ok = (
        data.get("project_block") == "409_EMPTY_OVERWRITE"
        and data.get("project_skip") == "OK"
        and data.get("chapter_block") == "409_EMPTY_OVERWRITE"
        and data.get("chapter_skip") == "OK"
    )
    return {"status": "PASS" if ok else "FAIL", "detail": json.dumps(data, ensure_ascii=False)}


def gate_total_outline_parser_coverage() -> Dict[str, Any]:
    esbuild = find_esbuild()
    node = shutil.which("node")
    entry = ROOT / "frontend" / "src" / "utils" / "assetViews.ts"
    if not esbuild or not node or not entry.exists():
        return {"status": "FAIL", "detail": f"missing esbuild={bool(esbuild)} node={bool(node)} entry={entry.exists()}"}
    with tempfile.TemporaryDirectory() as td:
        bundle = Path(td) / "assetViews.mjs"
        b_proc = subprocess.run(
            [esbuild, str(entry), "--bundle", "--format=esm", "--platform=node", f"--outfile={bundle}"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=20,
        )
        if b_proc.returncode != 0:
            err = (b_proc.stderr or b_proc.stdout).strip().splitlines()[-3:]
            return {"status": "FAIL", "detail": f"esbuild failed: {' | '.join(err)}"}
        runner = Path(td) / "check.mjs"
        runner.write_text(
            f"""
import {{ parseTotalOutlineLanes }} from {json.dumps(bundle.as_uri())};
const fixture = [
  "# 总纲",
  "## 天线与终局",
  "| 时间层 | 核心 |",
  "| --- | --- |",
  "| 过去 | 天道旧局崩塌，余烬未灭 |",
  "| 现在 | 主角破开底层牢笼，触及顶层法则 |",
  "## 阶段一：起势",
  "### 1.2 地线",
  "- 主角在底层坊市求生",
  "### 1.3 三线并行检查",
  "- 天线、地线、暗线同步推进",
  "## 阶段二：立局",
  "### 3. 黄金三章",
  "- 第1章立钩子，第2章反转，第3章小高潮",
  "## 分卷大纲",
  "| 卷次 | 地图 | 主线目标 |",
  "| --- | --- | --- |",
  "| 卷一 | 青云城 | 站稳脚跟 |",
  "| 第二卷 | 天都 | 反杀旧主 |",
  "## 卷一：风起云涌",
  "- 卷目标：站稳脚跟",
  "## 第二卷：破局而出",
  "- 卷目标：反杀旧主",
].join("\\n");
const parsed = parseTotalOutlineLanes(fixture);
const skyBlob = JSON.stringify(parsed.skySections || []);
const volBlob = JSON.stringify(parsed.volumes || []);
const allBlob = skyBlob + "\\n" + volBlob + "\\n" + JSON.stringify(parsed.extraSections || []);
const required = ["地线", "三线并行检查", "黄金三章", "卷一", "第二卷"];
const missing = required.filter((k) => !allBlob.includes(k));
const hasRawPipeJoin = skyBlob.includes(" ｜ ");
console.log(JSON.stringify({{
  hasStructuredData: parsed.hasStructuredData,
  skyCount: (parsed.skySections || []).length,
  volCount: (parsed.volumes || []).length,
  missing,
  hasRawPipeJoin,
}}));
""",
            encoding="utf-8",
        )
        r_proc = subprocess.run(
            [node, str(runner)],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=20,
        )
        if r_proc.returncode != 0:
            err = (r_proc.stderr or r_proc.stdout).strip().splitlines()[-3:]
            return {"status": "FAIL", "detail": f"node failed: {' | '.join(err)}"}
        res = json.loads(r_proc.stdout.strip().splitlines()[-1])
        ok = (
            bool(res.get("hasStructuredData"))
            and res.get("skyCount", 0) > 0
            and res.get("volCount", 0) >= 2
            and not res.get("missing")
            and not res.get("hasRawPipeJoin")
        )
        return {"status": "PASS" if ok else "FAIL", "detail": json.dumps(res, ensure_ascii=False)}


def gate_chrome_contrast() -> Dict[str, Any]:
    chrome = find_chrome()
    if not chrome:
        return {"status": "SKIP", "detail": "chrome.exe not found"}
    css_text = (ROOT / "frontend" / "src" / "index.css").read_text(encoding="utf-8")
    light_tokens, dark_tokens = parse_css_theme_tokens(css_text)
    with tempfile.TemporaryDirectory() as td:
        html_path = Path(td) / "contrast_probe.html"
        light_em = light_tokens.get("--color-emerald-400", "#047857")
        light_ro = light_tokens.get("--color-rose-400", "#be123c")
        dark_em = dark_tokens.get("--color-emerald-400", "#34d399")
        dark_ro = dark_tokens.get("--color-rose-400", "#fb7185")
        html_path.write_text(
            f"""<!doctype html><html><head><meta charset="utf-8"></head><body>
<div id="light" data-theme="素纸墨色" style="background:#fcfcfc;color:{light_em}">emerald</div>
<div id="light-rose" data-theme="素纸墨色" style="background:#fcfcfc;color:{light_ro}">rose</div>
<div id="dark" data-theme="墨夜" style="background:#0f172a;color:{dark_em}">emerald</div>
<div id="dark-rose" data-theme="墨夜" style="background:#0f172a;color:{dark_ro}">rose</div>
<pre id="out"></pre>
<script>
const parseRgb = (s) => s.match(/\\d+/g).slice(0,3).map(Number);
const lum = ([r,g,b]) => {{
  const c = [r,g,b].map(v => {{ v/=255; return v<=0.03928 ? v/12.92 : Math.pow((v+0.055)/1.055, 2.4); }});
  return 0.2126*c[0] + 0.7152*c[1] + 0.0722*c[2];
}};
const cr = (a,b) => {{ const la=lum(parseRgb(a)), lb=lum(parseRgb(b)); return Number(((Math.max(la,lb)+0.05)/(Math.min(la,lb)+0.05)).toFixed(2)); }};
const ids = ["light","light-rose","dark","dark-rose"];
const res = {{}};
for (const id of ids) {{
  const cs = getComputedStyle(document.getElementById(id));
  res[id] = cr(cs.color, cs.backgroundColor);
}}
document.getElementById("out").textContent = "PROBE_JSON:" + JSON.stringify(res);
</script></body></html>""",
            encoding="utf-8",
        )
        proc = subprocess.run(
            [chrome, "--headless=new", "--disable-gpu", "--no-sandbox", "--dump-dom", html_path.as_uri()],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=25,
        )
        m = re.search(r"PROBE_JSON:(\{.*?\})", proc.stdout)
        if not m:
            return {"status": "FAIL", "detail": f"chrome dump-dom missing probe exit={proc.returncode}"}
        ratios = json.loads(m.group(1))
        ok = all(v >= 4.5 for v in ratios.values())
        return {"status": "PASS" if ok else "FAIL", "detail": json.dumps(ratios, ensure_ascii=False)}


def run_gate(name: str, fn: Callable[[], Dict[str, Any]]) -> Dict[str, Any]:
    t0 = time.perf_counter()
    try:
        res = fn()
    except Exception as exc:
        res = {"status": "FAIL", "detail": f"{type(exc).__name__}: {exc}"}
    elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
    return {"status": res["status"], "elapsed_ms": elapsed_ms, "detail": res["detail"]}


def main() -> int:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    parser = argparse.ArgumentParser(description="Offline seam verification gate")
    parser.add_argument("--mode", choices=("fast", "full"), default="fast")
    args = parser.parse_args()

    t0 = time.perf_counter()
    gates: Dict[str, Dict[str, Any]] = {}
    suite: List[Tuple[str, Callable[[], Dict[str, Any]]]] = [
        ("rules_parity", gate_rules_parity),
        ("frontend_static_hygiene", gate_frontend_static_hygiene),
        ("backend_health_route_order", gate_backend_health_route_order),
        ("backend_empty_overwrite_contract", gate_backend_empty_overwrite_contract),
        ("total_outline_parser_coverage", gate_total_outline_parser_coverage),
    ]
    if args.mode == "full":
        suite.append(("chrome_contrast", gate_chrome_contrast))

    for name, fn in suite:
        gates[name] = run_gate(name, fn)

    failed = [k for k, v in gates.items() if v["status"] == "FAIL"]
    overall = "PASS" if not failed else "FAIL"
    summary = {
        "overall": overall,
        "mode": args.mode,
        "elapsed_ms": round((time.perf_counter() - t0) * 1000, 1),
        "gates": gates,
    }
    print(json.dumps(summary, ensure_ascii=False, separators=(",", ":")))
    return 0 if overall == "PASS" else 1


if __name__ == "__main__":
    raise SystemExit(main())
