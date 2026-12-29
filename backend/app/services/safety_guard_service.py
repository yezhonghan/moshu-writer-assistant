"""Zero-token five-layer 'motherboard-style' safety guard service.

Covers the full pipeline: `01 设定` <-> `02 总纲/故事卡/章纲` <-> `正文`:
1. Finalized Lock / Write Protection (persisted in SQLite, enforced on write & AI overwrite).
2. Edit Impact Ripple Preview (zero-token dependency & keyword scan of downstream items).
3. Pre-commit POST Self-Check (placeholder/empty-shell, locked entity loss, core numeric/debt conflict, heading drop).
4. Batch-level Dual-BIOS Snapshot (reuses `ai_generation_history` with `kind='batch_snapshot'`).
5. Downstream Dirty-Flag Isolation (marks downstream items without auto-overwriting).
"""

from __future__ import annotations

from datetime import datetime
import json
import re
from typing import Any, Dict, Iterable, List, Optional, Sequence, Set, Tuple

from ..database import db_session
from .ai_history_service import (
    ASSET_SNAPSHOT_FIELDS,
    _ensure_history_table,
    compute_char_count,
    list_ai_history,
    save_ai_history,
)

BATCH_SNAPSHOT_KIND = "batch_snapshot"

ASSET_LABELS: Dict[str, str] = {
    "world_bible": "世界观设定集",
    "character_matrix": "人物卡与关系网",
    "total_outline": "天地双线总纲",
    "volume_outlines": "分卷故事卡与细纲",
    "style_fingerprint": "文风指纹与禁忌",
}

ASSET_DOWNSTREAM_MAP: Dict[str, Tuple[str, ...]] = {
    "world_bible": ("character_matrix", "total_outline", "volume_outlines"),
    "character_matrix": ("total_outline", "volume_outlines"),
    "total_outline": ("volume_outlines",),
    "volume_outlines": (),
    "style_fingerprint": (),
}

_PLACEHOLDER_PATTERNS: Tuple[Tuple[str, re.Pattern[str]], ...] = (
    ("TODO/TBD", re.compile(r"\b(TODO|TBD|FIXME|XXX)\b", re.I)),
    ("待补充占位", re.compile(r"(待补充|待完善|待填写|待定稿|此处省略|略去不表|【待填】|\[待填\])")),
)

_ANCHOR_KEYWORDS: Tuple[str, ...] = (
    "债期",
    "债务",
    "偿还",
    "欠债",
    "还债",
    "寿元",
    "寿命",
    "期限",
    "余额",
    "银两",
    "灵石",
    "金币",
    "铜板",
    "积分",
    "倒计时",
)

_NUM_UNIT_RX = re.compile(
    r"(\d+(?:\.\d+)?|[一二三四五六七八九十百千万两半]+)\s*(天|日|月|个月|年|两|枚|文|块|积分|灵石|金币|银两|岁|章)"
)

_VOLUME_HEADING_RX = re.compile(r"^#{1,3}\s*第\s*[\d一二三四五六七八九十百]+\s*卷", re.M)
_STORY_CARD_RX = re.compile(r"(故事卡|卷纲|分卷|阶段\s*\d+)", re.M)


def _now_iso() -> str:
    return datetime.now().isoformat(timespec="seconds")


def is_field_locked(locked_fields_json, field_name: str) -> bool:
    return str(field_name or "").strip() in set(parse_locked_fields(locked_fields_json))


def parse_locked_fields(raw: Any) -> List[str]:
    if isinstance(raw, list):
        return [str(x).strip() for x in raw if str(x).strip() in ASSET_SNAPSHOT_FIELDS]
    try:
        data = json.loads(str(raw or "[]"))
    except Exception:
        return []
    if not isinstance(data, list):
        return []
    out: List[str] = []
    for item in data:
        key = str(item or "").strip()
        if key in ASSET_SNAPSHOT_FIELDS and key not in out:
            out.append(key)
    return out


def parse_dirty_fields(raw: Any) -> Dict[str, Dict[str, Any]]:
    if isinstance(raw, dict):
        data = raw
    else:
        try:
            data = json.loads(str(raw or "{}"))
        except Exception:
            return {}
    if not isinstance(data, dict):
        return {}
    out: Dict[str, Dict[str, Any]] = {}
    for k, v in data.items():
        if k in ASSET_SNAPSHOT_FIELDS and isinstance(v, dict):
            out[k] = {
                "source": str(v.get("source") or ""),
                "reason": str(v.get("reason") or ""),
                "updated_at": str(v.get("updated_at") or ""),
            }
    return out


# ---------------------------------------------------------------------------
# Layer 1: Lock / Write Protection
# ---------------------------------------------------------------------------

def set_lock(
    project_id: int,
    *,
    target_type: str,
    target_id: int = 0,
    field: str = "",
    locked: bool,
    scope: str = "all",
) -> Dict[str, Any]:
    """Persist lock state for an asset field, chapter (all/outline/content), or entity."""
    now = _now_iso()
    with db_session() as conn:
        if target_type == "asset":
            clean_field = str(field or "").strip()
            if clean_field not in ASSET_SNAPSHOT_FIELDS:
                raise ValueError(f"不支持锁定的资产字段: {clean_field}")
            row = conn.execute(
                "SELECT id, locked_fields_json FROM projects WHERE id = ?",
                (project_id,),
            ).fetchone()
            if not row:
                raise LookupError("小说项目不存在")
            locks = parse_locked_fields(row["locked_fields_json"])
            if locked and clean_field not in locks:
                locks.append(clean_field)
            elif not locked and clean_field in locks:
                locks = [x for x in locks if x != clean_field]
            conn.execute(
                "UPDATE projects SET locked_fields_json = ?, updated_at = ? WHERE id = ?",
                (json.dumps(locks, ensure_ascii=False), now, project_id),
            )
            return {"ok": True, "target_type": "asset", "field": clean_field, "locked": locked, "locked_fields": locks}

        if target_type == "chapter":
            row = conn.execute(
                "SELECT id, is_locked, outline_locked, content_locked FROM chapters WHERE id = ? AND project_id = ?",
                (int(target_id), project_id),
            ).fetchone()
            if not row:
                raise LookupError("章节不存在")
            val = 1 if locked else 0
            if scope == "outline":
                conn.execute(
                    "UPDATE chapters SET outline_locked = ?, updated_at = ? WHERE id = ? AND project_id = ?",
                    (val, now, int(target_id), project_id),
                )
            elif scope == "content":
                conn.execute(
                    "UPDATE chapters SET content_locked = ?, updated_at = ? WHERE id = ? AND project_id = ?",
                    (val, now, int(target_id), project_id),
                )
            else:
                conn.execute(
                    "UPDATE chapters SET is_locked = ?, outline_locked = ?, content_locked = ?, updated_at = ? WHERE id = ? AND project_id = ?",
                    (val, val, val, now, int(target_id), project_id),
                )
            updated = conn.execute(
                "SELECT id, chapter_num, title, is_locked, outline_locked, content_locked FROM chapters WHERE id = ?",
                (int(target_id),),
            ).fetchone()
            return {"ok": True, "target_type": "chapter", "chapter": dict(updated) if updated else {}}

        if target_type == "entity":
            row = conn.execute(
                "SELECT id FROM entities WHERE id = ? AND project_id = ?",
                (int(target_id), project_id),
            ).fetchone()
            if not row:
                raise LookupError("实体不存在")
            conn.execute(
                "UPDATE entities SET is_locked = ?, updated_at = ? WHERE id = ? AND project_id = ?",
                (1 if locked else 0, now, int(target_id), project_id),
            )
            updated = conn.execute(
                "SELECT id, name, is_locked FROM entities WHERE id = ?",
                (int(target_id),),
            ).fetchone()
            return {"ok": True, "target_type": "entity", "entity": dict(updated) if updated else {}}

    raise ValueError(f"不支持的锁定类型: {target_type}")


def check_asset_locked(conn: Any, project_id: int, field: str) -> bool:
    row = conn.execute("SELECT locked_fields_json FROM projects WHERE id = ?", (project_id,)).fetchone()
    if not row:
        return False
    return str(field or "").strip() in parse_locked_fields(row["locked_fields_json"])


def check_chapter_lock_reason(chapter_row: Any, modifying_fields: Iterable[str]) -> Optional[str]:
    if not chapter_row:
        return None
    keys = chapter_row.keys() if hasattr(chapter_row, "keys") else chapter_row
    is_locked = bool(int(chapter_row["is_locked"] or 0)) if "is_locked" in keys else False
    outline_locked = bool(int(chapter_row["outline_locked"] or 0)) if "outline_locked" in keys else False
    content_locked = bool(int(chapter_row["content_locked"] or 0)) if "content_locked" in keys else False
    mod = set(modifying_fields)
    ch_num = int(chapter_row["chapter_num"] or 0) if "chapter_num" in keys else 0
    if is_locked and (mod & {"outline", "content", "title", "chapter_num"}):
        return f"第{ch_num}章已定稿锁定，禁止覆盖或修改（请先解锁）"
    if outline_locked and "outline" in mod:
        return f"第{ch_num}章细纲已锁定，禁止覆盖或修改（请先解锁）"
    if content_locked and (mod & {"content", "title"}):
        return f"第{ch_num}章正文已锁定，禁止覆盖或修改（请先解锁）"
    return None


def check_entity_locked(entity_row: Any) -> bool:
    if not entity_row:
        return False
    keys = entity_row.keys() if hasattr(entity_row, "keys") else entity_row
    return bool(int(entity_row["is_locked"] or 0)) if "is_locked" in keys else False


# ---------------------------------------------------------------------------
# Layer 2: Impact Ripple Preview (zero token)
# ---------------------------------------------------------------------------

def _extract_scan_terms(
    conn: Any,
    project_id: int,
    *,
    target_type: str,
    target_key: str,
    source_text: str,
    extra_keywords: Sequence[str] = (),
) -> List[str]:
    terms: List[str] = []
    seen: Set[str] = set()

    def _add(t: str) -> None:
        clean = str(t or "").strip()
        if len(clean) >= 2 and clean not in seen:
            seen.add(clean)
            terms.append(clean)

    for kw in extra_keywords:
        _add(kw)

    if target_type == "entity" and target_key:
        if target_key.isdigit():
            er = conn.execute(
                "SELECT name, aliases, trigger_keywords FROM entities WHERE id = ? AND project_id = ?",
                (int(target_key), project_id),
            ).fetchone()
            if er:
                _add(er["name"])
                for part in re.split(r"[,，;；、\s]+", str(er["aliases"] or "")):
                    _add(part)
                for part in re.split(r"[,，;；、\s]+", str(er["trigger_keywords"] or "")):
                    _add(part)
        else:
            _add(target_key)

    ent_rows = conn.execute(
        "SELECT name FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 ORDER BY length(name) DESC LIMIT 40",
        (project_id,),
    ).fetchall()
    for er in ent_rows:
        nm = str(er["name"] or "").strip()
        if len(nm) >= 2 and (not source_text or nm in source_text):
            _add(nm)

    for kw in _ANCHOR_KEYWORDS:
        if source_text and kw in source_text:
            _add(kw)

    return terms[:24]


def _make_snippet(text: str, term: str, radius: int = 24) -> str:
    idx = text.find(term)
    if idx < 0:
        return ""
    start = max(0, idx - radius)
    end = min(len(text), idx + len(term) + radius)
    return text[start:end].replace("\n", " ").strip()


def scan_impact(
    project_id: int,
    *,
    target_type: str,
    target_key: str = "",
    new_text: str = "",
    keywords: Sequence[str] = (),
    conn: Any = None,
) -> Dict[str, Any]:
    """Zero-token scan of downstream assets, entities, and chapters impacted by an upstream edit."""
    own_conn = conn is None
    if own_conn:
        with db_session() as c:
            return scan_impact(
                project_id,
                target_type=target_type,
                target_key=target_key,
                new_text=new_text,
                keywords=keywords,
                conn=c,
            )

    prow = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
    if not prow:
        raise LookupError("小说项目不存在")

    old_source = ""
    if target_type == "asset" and target_key in ASSET_SNAPSHOT_FIELDS:
        old_source = str(prow[target_key] or "")
    elif target_type == "chapter_outline" and target_key.isdigit():
        crow = conn.execute(
            "SELECT outline FROM chapters WHERE id = ? AND project_id = ?",
            (int(target_key), project_id),
        ).fetchone()
        if crow:
            old_source = str(crow["outline"] or "")
    source_blob = f"{old_source}\n{new_text}".strip()
    terms = _extract_scan_terms(
        conn,
        project_id,
        target_type=target_type,
        target_key=target_key,
        source_text=source_blob,
        extra_keywords=keywords,
    )

    locked_fields = set(parse_locked_fields(prow["locked_fields_json"]))
    affected_assets: List[Dict[str, Any]] = []
    affected_chapters: List[Dict[str, Any]] = []
    affected_entities: List[Dict[str, Any]] = []

    if target_type == "asset":
        downstream_fields = ASSET_DOWNSTREAM_MAP.get(target_key, ())
        for df in downstream_fields:
            txt = str(prow[df] or "")
            if not txt.strip():
                continue
            matched = [t for t in terms if t in txt][:6]
            if matched or df in ("total_outline", "volume_outlines"):
                affected_assets.append(
                    {
                        "field": df,
                        "label": ASSET_LABELS.get(df, df),
                        "is_locked": df in locked_fields,
                        "matched_terms": matched,
                        "char_count": compute_char_count(txt),
                    }
                )
    elif target_type == "entity":
        for df in ("character_matrix", "total_outline", "volume_outlines"):
            txt = str(prow[df] or "")
            matched = [t for t in terms if t in txt][:6]
            if matched:
                affected_assets.append(
                    {
                        "field": df,
                        "label": ASSET_LABELS.get(df, df),
                        "is_locked": df in locked_fields,
                        "matched_terms": matched,
                        "char_count": compute_char_count(txt),
                    }
                )

    ch_rows = conn.execute(
        "SELECT id, chapter_num, title, outline, content, is_locked, outline_locked, content_locked FROM chapters WHERE project_id = ? ORDER BY chapter_num ASC",
        (project_id,),
    ).fetchall()

    source_ch_num = 0
    if target_type == "chapter_outline" and target_key.isdigit():
        for cr in ch_rows:
            if int(cr["id"]) == int(target_key):
                source_ch_num = int(cr["chapter_num"] or 0)
                break

    broad_asset_change = target_type == "asset" and target_key in ("world_bible", "total_outline", "volume_outlines")
    for cr in ch_rows:
        cid = int(cr["id"])
        cnum = int(cr["chapter_num"] or 0)
        ctitle = str(cr["title"] or f"第{cnum}章")
        cout = str(cr["outline"] or "")
        ccon = str(cr["content"] or "")
        if target_type == "chapter_outline":
            if source_ch_num and cnum < source_ch_num:
                continue
            if cid == int(target_key) and not ccon.strip():
                continue
        matched = [t for t in terms if t in cout or t in ccon][:6]
        hit_same_ch_prose = target_type == "chapter_outline" and target_key.isdigit() and cid == int(target_key) and bool(ccon.strip())
        if matched or hit_same_ch_prose or (broad_asset_change and (cout.strip() or ccon.strip()) and not terms):
            snippet = _make_snippet(ccon or cout, matched[0]) if matched else (ccon or cout)[:50].replace("\n", " ")
            affected_chapters.append(
                {
                    "id": cid,
                    "chapter_num": cnum,
                    "title": ctitle,
                    "has_outline": bool(cout.strip()),
                    "has_content": bool(ccon.strip()),
                    "is_locked": bool(int(cr["is_locked"] or 0) or int(cr["outline_locked"] or 0) or int(cr["content_locked"] or 0)),
                    "matched_terms": matched,
                    "snippet": snippet,
                }
            )

    if target_type == "asset" and target_key in ("world_bible", "character_matrix"):
        erows = conn.execute(
            "SELECT id, name, category, description, is_locked FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 ORDER BY id ASC",
            (project_id,),
        ).fetchall()
        for er in erows:
            desc = f"{er['name']} {er['description']}"
            matched = [t for t in terms if t in desc][:4]
            if matched:
                affected_entities.append(
                    {
                        "id": int(er["id"]),
                        "name": str(er["name"] or ""),
                        "category": str(er["category"] or ""),
                        "is_locked": bool(int(er["is_locked"] or 0)),
                        "matched_terms": matched,
                    }
                )

    locked_hit_count = (
        sum(1 for x in affected_assets if x["is_locked"])
        + sum(1 for x in affected_chapters if x["is_locked"])
        + sum(1 for x in affected_entities if x["is_locked"])
    )
    return {
        "target_type": target_type,
        "target_key": target_key,
        "terms_scanned": terms,
        "affected_assets": affected_assets,
        "affected_chapters": affected_chapters,
        "affected_entities": affected_entities,
        "summary": {
            "assets_count": len(affected_assets),
            "chapters_count": len(affected_chapters),
            "entities_count": len(affected_entities),
            "locked_count": locked_hit_count,
            "total_count": len(affected_assets) + len(affected_chapters) + len(affected_entities),
        },
    }


# ---------------------------------------------------------------------------
# Layer 3: Pre-commit POST Self-Check (zero token)
# ---------------------------------------------------------------------------

def _extract_anchor_values(text: str) -> Dict[str, Set[str]]:
    found: Dict[str, Set[str]] = {}
    for line in str(text or "").splitlines():
        for kw in _ANCHOR_KEYWORDS:
            if kw in line:
                vals = {f"{m.group(1)}{m.group(2)}" for m in _NUM_UNIT_RX.finditer(line)}
                if vals:
                    found.setdefault(kw, set()).update(vals)
    return found


def run_post_check(
    project_id: int,
    *,
    target_type: str,
    target_key: str = "",
    old_text: str = "",
    new_text: str = "",
    conn: Any = None,
) -> Dict[str, Any]:
    """Run deterministic zero-token POST self-checks before committing text to SQLite."""
    own_conn = conn is None
    if own_conn:
        with db_session() as c:
            return run_post_check(
                project_id,
                target_type=target_type,
                target_key=target_key,
                old_text=old_text,
                new_text=new_text,
                conn=c,
            )

    issues: List[Dict[str, str]] = []
    old_s = str(old_text or "")
    new_s = str(new_text or "")
    old_len = compute_char_count(old_s)
    new_len = compute_char_count(new_s)

    # 1. Empty shell / placeholder fallback
    if old_len >= 80 and new_len == 0:
        issues.append(
            {
                "code": "EMPTY_OVERWRITE",
                "severity": "block",
                "message": "禁止用空内容直接覆盖已有定稿文本",
                "detail": f"原字数 {old_len} → 新字数 0",
            }
        )
    elif old_len >= 200 and new_len < max(30, int(old_len * 0.25)):
        issues.append(
            {
                "code": "SEVERE_SHRINKAGE",
                "severity": "warn",
                "message": "内容字数骤降超过 75%，请确认不是 AI 截断或空壳回退",
                "detail": f"原字数 {old_len} → 新字数 {new_len}",
            }
        )

    for label, rx in _PLACEHOLDER_PATTERNS:
        m = rx.search(new_s)
        if m:
            issues.append(
                {
                    "code": "PLACEHOLDER_DETECTED",
                    "severity": "warn",
                    "message": f"检测到占位符或省略表达（{label}）：{m.group(0)}",
                    "detail": "落盘前建议补全具体设定或情节，避免占位符污染下游",
                }
            )
            break

    # 2. Locked entity deletion check
    if old_s.strip() and target_type in ("asset", "chapter_outline", "chapter_content"):
        locked_ents = conn.execute(
            "SELECT name FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 AND is_locked = 1",
            (project_id,),
        ).fetchall()
        missing = [
            str(r["name"] or "").strip()
            for r in locked_ents
            if len(str(r["name"] or "").strip()) >= 2
            and str(r["name"] or "").strip() in old_s
            and str(r["name"] or "").strip() not in new_s
        ]
        if missing:
            issues.append(
                {
                    "code": "LOCKED_ENTITY_DROPPED",
                    "severity": "block",
                    "message": f"检测到已锁定实体被删改/丢失：{'、'.join(missing[:8])}",
                    "detail": "请保留已锁定核心角色/设定名，或先在设定库中解锁对应实体",
                }
            )

    # 3. Heading/volume drop check for outlines
    if target_type == "asset" and target_key == "volume_outlines" and old_s.strip():
        old_vols = len(_VOLUME_HEADING_RX.findall(old_s))
        new_vols = len(_VOLUME_HEADING_RX.findall(new_s))
        if old_vols >= 2 and new_vols < old_vols:
            issues.append(
                {
                    "code": "VOLUME_COUNT_DROP",
                    "severity": "warn",
                    "message": f"分卷标题数量从 {old_vols} 下降到 {new_vols}",
                    "detail": "请确认是否误删了已有分卷或故事卡",
                }
            )
        old_cards = len(_STORY_CARD_RX.findall(old_s))
        new_cards = len(_STORY_CARD_RX.findall(new_s))
        if old_cards >= 3 and new_cards < int(old_cards * 0.6):
            issues.append(
                {
                    "code": "STORY_CARD_DROP",
                    "severity": "warn",
                    "message": f"故事卡/阶段锚点数量明显减少（{old_cards} → {new_cards}）",
                    "detail": "建议核对是否丢失后续卷规划",
                }
            )

    # 4. Core numeric/timeline/debt-period conflict against locked assets
    prow = conn.execute(
        "SELECT world_bible, character_matrix, total_outline, volume_outlines, locked_fields_json FROM projects WHERE id = ?",
        (project_id,),
    ).fetchone()
    if prow and new_s.strip():
        locked_fields = parse_locked_fields(prow["locked_fields_json"])
        ref_anchors: Dict[str, Set[str]] = {}
        for lf in locked_fields:
            if target_type == "asset" and lf == target_key:
                continue
            for kw, vals in _extract_anchor_values(str(prow[lf] or "")).items():
                ref_anchors.setdefault(kw, set()).update(vals)
        new_anchors = _extract_anchor_values(new_s)
        conflicts: List[str] = []
        for kw, nvals in new_anchors.items():
            rvals = ref_anchors.get(kw)
            if rvals and not (nvals & rvals):
                conflicts.append(f"{kw}（锁定值 {'/'.join(sorted(rvals)[:3])} vs 新值 {'/'.join(sorted(nvals)[:3])}）")
        if conflicts:
            issues.append(
                {
                    "code": "CORE_VALUE_CONFLICT",
                    "severity": "warn",
                    "message": "检测到核心数值/时间线/债期与已锁定设定不一致",
                    "detail": "；".join(conflicts[:4]),
                }
            )

    has_block = any(i["severity"] == "block" for i in issues)
    has_warn = any(i["severity"] == "warn" for i in issues)
    level = "block" if has_block else ("warn" if has_warn else "pass")
    return {"ok": not has_block, "level": level, "issues": issues}


# ---------------------------------------------------------------------------
# Layer 4: Batch-level Dual-BIOS Snapshot
# ---------------------------------------------------------------------------

def create_batch_snapshot(
    project_id: int,
    *,
    label: str = "",
    trigger: str = "手存",
    chapter_ids: Optional[Sequence[int]] = None,
) -> Dict[str, Any]:
    """Capture project asset fields + lock/dirty state + chapters as a single reversible snapshot."""
    with db_session() as conn:
        prow = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not prow:
            raise LookupError("小说项目不存在")
        if chapter_ids:
            placeholders = ",".join("?" for _ in chapter_ids)
            ch_rows = conn.execute(
                f"SELECT * FROM chapters WHERE project_id = ? AND id IN ({placeholders}) ORDER BY chapter_num ASC",
                [project_id, *[int(x) for x in chapter_ids]],
            ).fetchall()
        else:
            ch_rows = conn.execute(
                "SELECT * FROM chapters WHERE project_id = ? ORDER BY chapter_num ASC",
                (project_id,),
            ).fetchall()
        assets = {f: str(prow[f] or "") for f in ASSET_SNAPSHOT_FIELDS}
        payload = {
            "version": 1,
            "project_id": project_id,
            "created_at": _now_iso(),
            "assets": assets,
            "locked_fields": parse_locked_fields(prow["locked_fields_json"]),
            "dirty_fields": parse_dirty_fields(prow["dirty_fields_json"]),
            "chapters": [
                {
                    "id": int(r["id"]),
                    "chapter_num": int(r["chapter_num"]),
                    "title": str(r["title"] or ""),
                    "outline": str(r["outline"] or ""),
                    "content": str(r["content"] or ""),
                    "summary": str(r["summary"] or ""),
                    "word_count": int(r["word_count"] or 0),
                    "is_locked": int(r["is_locked"] or 0),
                    "outline_locked": int(r["outline_locked"] or 0),
                    "content_locked": int(r["content_locked"] or 0),
                    "dirty_flag": int(r["dirty_flag"] or 0),
                    "dirty_reason": str(r["dirty_reason"] or ""),
                    "dirty_source": str(r["dirty_source"] or ""),
                    "dirty_updated_at": str(r["dirty_updated_at"] or ""),
                }
                for r in ch_rows
            ],
        }
        snap_title = str(label or "").strip() or f"{trigger} · 批次双BIOS快照（{len(payload['chapters'])}章）"
        total_chars = sum(compute_char_count(v) for v in assets.values()) + sum(
            compute_char_count(c["outline"]) + compute_char_count(c["content"]) for c in payload["chapters"]
        )
    return save_ai_history(
        kind=BATCH_SNAPSHOT_KIND,
        content=payload,
        title=snap_title[:160],
        project_id=project_id,
        meta={
            "trigger": str(trigger or "手存")[:16],
            "chapter_count": len(payload["chapters"]),
            "char_count": total_chars,
            "asset_fields": list(ASSET_SNAPSHOT_FIELDS),
        },
        max_per_scope=20,
    )


def list_batch_snapshots(project_id: int, limit: int = 20) -> List[Dict[str, Any]]:
    rows = list_ai_history(kind=BATCH_SNAPSHOT_KIND, project_id=project_id, limit=limit)
    out: List[Dict[str, Any]] = []
    for r in rows:
        out.append(
            {
                "id": r["id"],
                "record_uid": r["record_uid"],
                "project_id": r["project_id"],
                "title": r["title"],
                "created_at": r["created_at"],
                "meta": r.get("meta") or {},
            }
        )
    return out


def restore_batch_snapshot(history_id: int) -> Dict[str, Any]:
    """Dual-BIOS rollback: save a backup snapshot first, then atomically restore assets & chapters."""
    with db_session() as conn:
        _ensure_history_table(conn)
        row = conn.execute(
            "SELECT * FROM ai_generation_history WHERE id = ? AND kind = ?",
            (int(history_id), BATCH_SNAPSHOT_KIND),
        ).fetchone()
        if not row:
            raise LookupError("批次快照不存在")
        data = json.loads(str(row["content"] or "{}"))
        pid = int(row["project_id"] or data.get("project_id") or 0)
        if pid <= 0:
            raise ValueError("快照缺少项目 ID")

    backup = create_batch_snapshot(pid, label=f"恢复前备份 · 回滚自快照#{history_id}", trigger="恢复前备份")
    now = _now_iso()
    assets = data.get("assets") or {}
    locked_fields = data.get("locked_fields") or []
    dirty_fields = data.get("dirty_fields") or {}
    chapters = data.get("chapters") or []

    restored_chapters = 0
    with db_session() as conn:
        conn.execute(
            """
            UPDATE projects
            SET world_bible = ?, character_matrix = ?, total_outline = ?,
                volume_outlines = ?, style_fingerprint = ?,
                locked_fields_json = ?, dirty_fields_json = ?, updated_at = ?
            WHERE id = ?
            """,
            (
                str(assets.get("world_bible") or ""),
                str(assets.get("character_matrix") or ""),
                str(assets.get("total_outline") or ""),
                str(assets.get("volume_outlines") or ""),
                str(assets.get("style_fingerprint") or ""),
                json.dumps(locked_fields, ensure_ascii=False),
                json.dumps(dirty_fields, ensure_ascii=False),
                now,
                pid,
            ),
        )
        for ch in chapters:
            cid = int(ch.get("id") or 0)
            if cid <= 0:
                continue
            exists = conn.execute(
                "SELECT id FROM chapters WHERE id = ? AND project_id = ?",
                (cid, pid),
            ).fetchone()
            content_str = str(ch.get("content") or "")
            wc = compute_char_count(content_str)
            if exists:
                conn.execute(
                    """
                    UPDATE chapters
                    SET title = ?, outline = ?, content = ?, summary = ?, word_count = ?,
                        is_locked = ?, outline_locked = ?, content_locked = ?,
                        dirty_flag = ?, dirty_reason = ?, dirty_source = ?, dirty_updated_at = ?,
                        updated_at = ?
                    WHERE id = ? AND project_id = ?
                    """,
                    (
                        str(ch.get("title") or ""),
                        str(ch.get("outline") or ""),
                        content_str,
                        str(ch.get("summary") or ""),
                        wc,
                        int(ch.get("is_locked") or 0),
                        int(ch.get("outline_locked") or 0),
                        int(ch.get("content_locked") or 0),
                        int(ch.get("dirty_flag") or 0),
                        str(ch.get("dirty_reason") or ""),
                        str(ch.get("dirty_source") or ""),
                        str(ch.get("dirty_updated_at") or ""),
                        now,
                        cid,
                        pid,
                    ),
                )
            else:
                conn.execute(
                    """
                    INSERT INTO chapters (
                        id, project_id, chapter_num, title, outline, content, summary, word_count,
                        is_locked, outline_locked, content_locked,
                        dirty_flag, dirty_reason, dirty_source, dirty_updated_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        cid,
                        pid,
                        int(ch.get("chapter_num") or 1),
                        str(ch.get("title") or ""),
                        str(ch.get("outline") or ""),
                        content_str,
                        str(ch.get("summary") or ""),
                        wc,
                        int(ch.get("is_locked") or 0),
                        int(ch.get("outline_locked") or 0),
                        int(ch.get("content_locked") or 0),
                        int(ch.get("dirty_flag") or 0),
                        str(ch.get("dirty_reason") or ""),
                        str(ch.get("dirty_source") or ""),
                        str(ch.get("dirty_updated_at") or ""),
                        now,
                    ),
                )
            restored_chapters += 1

    return {
        "ok": True,
        "project_id": pid,
        "restored_chapters": restored_chapters,
        "backup_snapshot": backup,
    }


# ---------------------------------------------------------------------------
# Layer 5: Downstream Dirty-Flag Isolation (never auto-overwrite)
# ---------------------------------------------------------------------------

def mark_downstream_dirty(
    project_id: int,
    *,
    source_type: str,
    source_key: str,
    source_label: str = "",
    new_text: str = "",
    conn: Any = None,
) -> Dict[str, int]:
    """Tag impacted downstream assets, chapters, and entities as dirty without altering their text."""
    own_conn = conn is None
    if own_conn:
        with db_session() as c:
            return mark_downstream_dirty(
                project_id,
                source_type=source_type,
                source_key=source_key,
                source_label=source_label,
                new_text=new_text,
                conn=c,
            )

    impact = scan_impact(
        project_id,
        target_type=source_type,
        target_key=source_key,
        new_text=new_text,
        conn=conn,
    )
    now = _now_iso()
    label = source_label or ASSET_LABELS.get(source_key, source_key)
    reason = f"上游「{label}」已更新，未自动覆盖下游内容"
    source_tag = f"{source_type}:{source_key}"

    prow = conn.execute("SELECT dirty_fields_json FROM projects WHERE id = ?", (project_id,)).fetchone()
    dirty_fields = parse_dirty_fields(prow["dirty_fields_json"]) if prow else {}
    for item in impact["affected_assets"]:
        dirty_fields[item["field"]] = {"source": source_tag, "reason": reason, "updated_at": now}
    if impact["affected_assets"]:
        conn.execute(
            "UPDATE projects SET dirty_fields_json = ? WHERE id = ?",
            (json.dumps(dirty_fields, ensure_ascii=False), project_id),
        )

    for ch in impact["affected_chapters"]:
        conn.execute(
            """
            UPDATE chapters
            SET dirty_flag = 1, dirty_reason = ?, dirty_source = ?, dirty_updated_at = ?
            WHERE id = ? AND project_id = ?
            """,
            (reason, source_tag, now, int(ch["id"]), project_id),
        )

    for ent in impact["affected_entities"]:
        conn.execute(
            """
            UPDATE entities
            SET dirty_flag = 1, dirty_reason = ?, dirty_source = ?, dirty_updated_at = ?
            WHERE id = ? AND project_id = ?
            """,
            (reason, source_tag, now, int(ent["id"]), project_id),
        )

    return {
        "assets_marked": len(impact["affected_assets"]),
        "chapters_marked": len(impact["affected_chapters"]),
        "entities_marked": len(impact["affected_entities"]),
    }


def clear_dirty(
    project_id: int,
    *,
    target_type: str = "all",
    target_id: int = 0,
    field: str = "",
) -> Dict[str, Any]:
    with db_session() as conn:
        if target_type == "all":
            conn.execute("UPDATE projects SET dirty_fields_json = '{}' WHERE id = ?", (project_id,))
            conn.execute(
                "UPDATE chapters SET dirty_flag = 0, dirty_reason = '', dirty_source = '', dirty_updated_at = '' WHERE project_id = ?",
                (project_id,),
            )
            conn.execute(
                "UPDATE entities SET dirty_flag = 0, dirty_reason = '', dirty_source = '', dirty_updated_at = '' WHERE project_id = ?",
                (project_id,),
            )
            return {"ok": True, "cleared": "all"}
        if target_type == "asset":
            prow = conn.execute("SELECT dirty_fields_json FROM projects WHERE id = ?", (project_id,)).fetchone()
            dirty_fields = parse_dirty_fields(prow["dirty_fields_json"]) if prow else {}
            dirty_fields.pop(str(field or "").strip(), None)
            conn.execute(
                "UPDATE projects SET dirty_fields_json = ? WHERE id = ?",
                (json.dumps(dirty_fields, ensure_ascii=False), project_id),
            )
            return {"ok": True, "cleared": "asset", "field": field}
        if target_type == "chapter":
            conn.execute(
                "UPDATE chapters SET dirty_flag = 0, dirty_reason = '', dirty_source = '', dirty_updated_at = '' WHERE id = ? AND project_id = ?",
                (int(target_id), project_id),
            )
            return {"ok": True, "cleared": "chapter", "target_id": target_id}
        if target_type == "entity":
            conn.execute(
                "UPDATE entities SET dirty_flag = 0, dirty_reason = '', dirty_source = '', dirty_updated_at = '' WHERE id = ? AND project_id = ?",
                (int(target_id), project_id),
            )
            return {"ok": True, "cleared": "entity", "target_id": target_id}
    raise ValueError(f"不支持的清除类型: {target_type}")


def get_guard_status(project_id: int) -> Dict[str, Any]:
    with db_session() as conn:
        prow = conn.execute(
            "SELECT id, locked_fields_json, dirty_fields_json FROM projects WHERE id = ?",
            (project_id,),
        ).fetchone()
        if not prow:
            raise LookupError("小说项目不存在")
        ch_rows = conn.execute(
            """
            SELECT id, chapter_num, title, is_locked, outline_locked, content_locked,
                   dirty_flag, dirty_reason, dirty_source, dirty_updated_at
            FROM chapters WHERE project_id = ? ORDER BY chapter_num ASC
            """,
            (project_id,),
        ).fetchall()
        ent_rows = conn.execute(
            """
            SELECT id, name, category, is_locked, dirty_flag, dirty_reason, dirty_source, dirty_updated_at
            FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 ORDER BY id ASC
            """,
            (project_id,),
        ).fetchall()

    locked_fields = parse_locked_fields(prow["locked_fields_json"])
    dirty_fields = parse_dirty_fields(prow["dirty_fields_json"])
    dirty_chapters = [dict(r) for r in ch_rows if int(r["dirty_flag"] or 0)]
    dirty_entities = [dict(r) for r in ent_rows if int(r["dirty_flag"] or 0)]
    locked_chapters = [
        dict(r)
        for r in ch_rows
        if int(r["is_locked"] or 0) or int(r["outline_locked"] or 0) or int(r["content_locked"] or 0)
    ]
    locked_entities = [dict(r) for r in ent_rows if int(r["is_locked"] or 0)]

    return {
        "project_id": project_id,
        "locked_fields": locked_fields,
        "dirty_fields": dirty_fields,
        "locked_chapters": locked_chapters,
        "dirty_chapters": dirty_chapters,
        "locked_entities": locked_entities,
        "dirty_entities": dirty_entities,
        "summary": {
            "locked_total": len(locked_fields) + len(locked_chapters) + len(locked_entities),
            "dirty_total": len(dirty_fields) + len(dirty_chapters) + len(dirty_entities),
        },
        "recent_snapshots": list_batch_snapshots(project_id, limit=10),
    }
