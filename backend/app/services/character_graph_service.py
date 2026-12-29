# -*- coding: utf-8 -*-
"""Zero-token character relationship network parser and manual-override store.

Parses nodes and typed semantic edges from ``projects.character_matrix``
(structured ``A → B｜关系类型｜简短说明`` lines, core character cards, and
markdown role-pool tables), merges them with ``entity_relations`` manual/DB
edges, and computes chapter appearance counts purely from local SQLite data.
"""

from __future__ import annotations

import json
import re
from datetime import datetime
from typing import Any

from ..database import db_session

SEMANTIC_KINDS = ("hostile", "ally", "interest", "secret")

SEMANTIC_LABELS = {
    "hostile": "敌对",
    "ally": "盟友",
    "interest": "利益",
    "secret": "暗线",
}

_HOSTILE_KEYWORDS = (
    "死敌", "敌对", "敌视", "宿敌", "仇人", "仇怨", "死仇", "栽赃", "灭口",
    "围杀", "追杀", "暗杀", "伏杀", "反派", "打压", "逼债", "打断", "压迫",
    "割弓弦", "下毒", "封杀", "翻脸", "威胁", "对手", "冲突", "恶魔", "血祭",
    "决裂", "血魔", "抢夺", "掠夺", "强抢",
)
_SECRET_KEYWORDS = (
    "暗线", "暗中", "勾结", "间谍", "卧底", "秘密", "洗钱", "监视", "监控",
    "出卖", "偷学", "密卷", "残魂", "信息差", "幕后", "收买", "线人", "私下",
    "暗账", "假账", "隐藏", "伪装", "预埋", "潜伏", "泄密", "感应", "隐秘", "暗卖", "把柄", "暗算",
)
_INTEREST_KEYWORDS = (
    "利益", "交易", "债主", "欠债", "药债", "契约", "雇佣", "分成", "合作",
    "合伙", "买卖", "账", "商道", "商盟", "压价", "改约", "报价", "抽成",
    "收税", "押注", "拍卖", "赏识", "招募", "交换", "抵押", "欠药", "买",
    "卖", "分成", "换", "生意", "客户", "资助", "试探", "忌惮",
)
_ALLY_KEYWORDS = (
    "盟友", "恩人", "亲友", "师徒", "师父", "徒弟", "父母", "父亲", "母亲",
    "父子", "父女", "兄妹", "姐弟", "兄弟", "姐妹", "伴侣", "相恋", "恋人",
    "托付", "引路", "收留", "追随", "旧部", "接应", "庇护", "信任", "同门",
    "相知", "救命", "救下", "护卫", "保护", "结盟", "友好", "支持", "掩护",
)

# Concise action keywords extracted from role-pool tables / events
_CONCISE_EDGE_VERBS = [
    ("栽赃", "hostile"),
    ("灭口", "hostile"),
    ("围杀", "hostile"),
    ("追杀", "hostile"),
    ("伏杀", "hostile"),
    ("逼债", "hostile"),
    ("死敌", "hostile"),
    ("敌视", "hostile"),
    ("下毒", "hostile"),
    ("割弓弦", "hostile"),
    ("勾结", "secret"),
    ("收买", "secret"),
    ("出卖", "secret"),
    ("监视", "secret"),
    ("监控", "secret"),
    ("假账", "secret"),
    ("洗钱", "secret"),
    ("密卷", "secret"),
    ("改约", "interest"),
    ("契约", "interest"),
    ("合作", "interest"),
    ("交易", "interest"),
    ("雇佣", "interest"),
    ("拍卖", "interest"),
    ("压价", "interest"),
    ("分成", "interest"),
    ("债主", "interest"),
    ("欠药债", "interest"),
    ("收税", "interest"),
    ("试探", "interest"),
    ("赏识", "interest"),
    ("师徒", "ally"),
    ("托付", "ally"),
    ("引路", "ally"),
    ("引荐", "ally"),
    ("收留", "ally"),
    ("追随", "ally"),
    ("旧部", "ally"),
    ("接应", "ally"),
    ("掩护", "ally"),
    ("相知", "ally"),
    ("相恋", "ally"),
    ("救", "ally"),
]

_GENERIC_NAME_BLACKLIST = {
    "主角", "女主", "女配", "反派", "配角", "男主", "长辈", "引路人",
    "核心角色", "角色名", "人物", "众人", "矿工", "家族", "宗门", "佣兵",
}

# Explicit structured relation line:
#   A → B｜敌对｜栽赃
#   A -> B | 盟友 | 师徒
#   - A ↔ B｜利益｜分成契约
_STRUCTURED_REL_RE = re.compile(
    r"^\s*[-*•]?\s*\*{0,2}([^｜|\->→↔\n]{1,20}?)\*{0,2}\s*(→|->|↔|<->|——|—)\s*\*{0,2}([^｜|\n]{1,20}?)\*{0,2}\s*[｜|]\s*([^｜|\n]{1,20}?)\s*(?:[｜|]\s*([^\n]{1,60}))?\s*$"
)

_CORE_HEADING_RE = re.compile(r"^#{2,4}\s*(?:\d+(?:\.\d+)*)?\s*([^#\n]{2,40})$")
_MD_BOLD_RE = re.compile(r"\*\*([^*]+)\*\*")


_ROLE_PREFIX_RE = re.compile(
    r"^(?:核心|主要|关键|阶段|终极|幕后|主角|女主|男主|女配|男配|反派|配角|长辈|引路人|师父|盟友|死敌|对手|中立|正方|反方|中方|第[一二三四五六七八九十\d]+|[①②③④⑤⑥⑦⑧⑨⑩/\s·])+$"
)


def _clean_name(raw: str) -> str:
    txt = (raw or "").strip()
    # Remove markdown formatting markers
    txt = re.sub(r"[*`]+", "", txt).strip()
    # Remove parenthetical contents (roles/titles like （核心女主线一·利益同盟型）) BEFORE splitting on ·
    txt = re.sub(r"[（(][^）)]*[）)]", "", txt).strip()
    txt = re.sub(r"[【】\[\]《》<>：:]+", "", txt).strip()
    # Strip leading section numbering (e.g. "1.2 ", "2 ", "一、")
    txt = re.sub(r"^(?:\d+(?:\.\d+)*\s*[、.．]?\s*|[一二三四五六七八九十]+[、.．]\s*|[①②③④⑤⑥⑦⑧⑨⑩]+\s*)", "", txt).strip()
    # Only split on · when the LEFT side is a role prefix (e.g. "主角·秦朗" -> "秦朗"),
    # preserving Western/fantasy names like "霍峥·沃伦", "巴洛·格雷", "苏绮·林"
    if "·" in txt:
        parts = [p.strip() for p in txt.split("·") if p.strip()]
        if len(parts) >= 2 and _ROLE_PREFIX_RE.match(parts[0]):
            txt = "·".join(parts[1:])
    txt = re.sub(r"^[①②③④⑤⑥⑦⑧⑨⑩\d.\s、]+", "", txt).strip()
    return txt


def classify_relation_kind(label: str = "", description: str = "") -> str:
    """Map free-text relationship type/description to hostile/ally/interest/secret."""
    combined = f"{label or ''} {description or ''}".strip()
    low = combined.lower()
    if label:
        lab = label.strip()
        if lab in ("敌对", "仇怨", "死敌", "hostile"):
            return "hostile"
        if lab in ("暗线", "暗中", "暗中勾结", "信息差", "secret"):
            return "secret"
        if lab in ("利益", "债主", "交易", "interest"):
            return "interest"
        if lab in ("盟友", "恩人", "亲友", "ally"):
            return "ally"
    # Check secret / hostile first since they carry high narrative conflict signal
    for kw in _SECRET_KEYWORDS:
        if kw in low:
            return "secret"
    for kw in _HOSTILE_KEYWORDS:
        if kw in low:
            return "hostile"
    for kw in _INTEREST_KEYWORDS:
        if kw in low:
            return "interest"
    for kw in _ALLY_KEYWORDS:
        if kw in low:
            return "ally"
    return "interest"


def _make_edge_key(source_name: str, target_name: str, label: str) -> str:
    return f"{source_name.strip()}->{target_name.strip()}::{label.strip()}"


def _hidden_edges_setting_key(project_id: int) -> str:
    return f"char_graph_hidden_edges:{int(project_id)}"


def _load_hidden_edge_keys(conn: Any, project_id: int) -> set[str]:
    row = conn.execute(
        "SELECT value FROM settings WHERE key = ?",
        (_hidden_edges_setting_key(project_id),),
    ).fetchone()
    if not row or not row["value"]:
        return set()
    try:
        data = json.loads(row["value"])
        if isinstance(data, list):
            return {str(x) for x in data if x}
    except Exception:
        pass
    return set()


def _save_hidden_edge_keys(conn: Any, project_id: int, keys: set[str]) -> None:
    now = datetime.now().isoformat(timespec="seconds")
    payload = json.dumps(sorted(keys), ensure_ascii=False)
    conn.execute(
        """
        INSERT INTO settings (key, value)
        VALUES (?, ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value
        """,
        (_hidden_edges_setting_key(project_id), payload),
    )


def _split_md_table_row(line: str) -> list[str]:
    stripped = line.strip()
    if not stripped.startswith("|"):
        return []
    parts = [c.strip() for c in stripped.strip("|").split("|")]
    return parts


def _is_separator_row(cells: list[str]) -> bool:
    if not cells:
        return False
    return all(re.match(r"^:?-{2,}:?$", c.replace(" ", "")) for c in cells)


def _short_edge_label(raw_label: str, desc: str = "") -> str:
    lbl = (raw_label or "").strip()
    lbl = re.sub(r"[*`]+", "", lbl)
    lbl = re.sub(r"[（(][^）)]*[）)]", "", lbl).strip()
    if 1 <= len(lbl) <= 6:
        return lbl
    # Extract a concise verb keyword from label or description
    for kw, _kind in _CONCISE_EDGE_VERBS:
        if kw in f"{raw_label} {desc}":
            return kw
    return lbl[:6] if lbl else "关联"


def _extract_characters_and_edges_from_matrix(
    character_matrix: str,
) -> tuple[dict[str, dict[str, Any]], list[dict[str, Any]], str]:
    """Parse nodes, edges, and protagonist name from Markdown ``character_matrix``."""
    text = (character_matrix or "").strip()
    nodes: dict[str, dict[str, Any]] = {}
    edges: list[dict[str, Any]] = []
    seen_edges: set[tuple[str, str, str]] = set()
    protagonist = ""

    if not text:
        return nodes, edges, protagonist

    def ensure_node(
        raw_name: str,
        *,
        is_core: bool = False,
        is_protagonist: bool = False,
        stance: str = "",
        power_level: str = "",
        stage_label: str = "",
        description: str = "",
    ) -> str | None:
        name = _clean_name(raw_name)
        if not name or len(name) > 12 or name in _GENERIC_NAME_BLACKLIST:
            return None
        if re.search(r"[，。；！？、/\\|]", name):
            return None
        cur = nodes.get(name)
        if cur is None:
            nodes[name] = {
                "name": name,
                "is_core": is_core or is_protagonist,
                "is_protagonist": is_protagonist,
                "stance": stance,
                "power_level": power_level,
                "stage_label": stage_label,
                "description": description,
            }
        else:
            if is_core:
                cur["is_core"] = True
            if is_protagonist:
                cur["is_protagonist"] = True
                cur["is_core"] = True
            if stance and not cur["stance"]:
                cur["stance"] = stance
            if power_level and not cur["power_level"]:
                cur["power_level"] = power_level
            if stage_label and not cur["stage_label"]:
                cur["stage_label"] = stage_label
            if description and not cur["description"]:
                cur["description"] = description
        return name

    def add_edge(
        src: str,
        dst: str,
        label: str,
        description: str = "",
        semantic_kind: str | None = None,
        directed: bool = True,
        origin: str = "parsed",
    ) -> None:
        if not src or not dst or src == dst:
            return
        if src not in nodes or dst not in nodes:
            return
        short_lbl = _short_edge_label(label, description)
        kind = semantic_kind if semantic_kind in SEMANTIC_KINDS else classify_relation_kind(label, description)
        sig = (src, dst, kind)
        if sig in seen_edges:
            return
        seen_edges.add(sig)
        edges.append(
            {
                "source_name": src,
                "target_name": dst,
                "label": short_lbl,
                "semantic_kind": kind,
                "description": (description or "").strip()[:120],
                "directed": directed,
                "is_dashed": kind == "secret",
                "is_manual": False,
                "origin": origin,
                "relation_id": None,
                "edge_key": _make_edge_key(src, dst, short_lbl),
            }
        )

    lines = text.splitlines()

    # Pass 1: Core character card headings (### 1.1 主角·秦朗)
    current_core_name = ""
    for line in lines:
        m = _CORE_HEADING_RE.match(line.strip())
        if m:
            heading = m.group(1).strip()
            if ("·" in heading or "（" in heading or "(" in heading) and any(
                tag in heading for tag in ("主角", "女主", "女配", "男主", "反派", "长辈", "引路", "师父", "核心", "男二")
            ):
                is_prot = "主角" in heading or "男主" in heading
                cname = ensure_node(heading, is_core=True, is_protagonist=is_prot)
                if cname:
                    current_core_name = cname
                    if is_prot and not protagonist:
                        protagonist = cname
            elif line.startswith("## "):
                current_core_name = ""
            continue
        if current_core_name and line.strip().startswith("|"):
            cells = _split_md_table_row(line)
            if len(cells) >= 2 and not _is_separator_row(cells):
                k = re.sub(r"[*①②③④⑤⑥⑦⑧⑨\s]+", "", cells[0])
                v = re.sub(r"\s+", " ", cells[1].replace("<br>", "；")).strip()
                if "阵营" in k and v:
                    nodes[current_core_name]["stance"] = v[:60]
                elif "身份" in k or "类型模型" in k:
                    if not nodes[current_core_name]["description"]:
                        nodes[current_core_name]["description"] = v[:90]

    # Pass 2: Structured explicit relation lines (A → B｜关系类型｜简短说明)
    structured_lines_raw: list[tuple[str, str, str, str, bool]] = []
    for line in lines:
        sm = _STRUCTURED_REL_RE.match(line)
        if not sm:
            continue
        a_raw, arrow, b_raw, rel_type, desc = sm.groups()
        a_clean = _clean_name(a_raw)
        b_clean = _clean_name(b_raw)
        if not a_clean or not b_clean or a_clean == b_clean:
            continue
        if a_clean in _GENERIC_NAME_BLACKLIST or b_clean in _GENERIC_NAME_BLACKLIST:
            continue
        if len(a_clean) > 10 or len(b_clean) > 10:
            continue
        if re.search(r"[，。；！？]", a_clean + b_clean):
            continue
        if rel_type.strip() in ("关系类型", "类型", "关系") or "→" in desc:
            continue
        ensure_node(a_clean)
        ensure_node(b_clean)
        directed = arrow not in ("↔", "<->", "——", "—")
        structured_lines_raw.append((a_clean, b_clean, rel_type.strip(), (desc or "").strip(), directed))

    # Pass 3: Markdown role-pool table (角色名 | 牵出源头 | 当前关系阶段 | 战力锚定 | 下一次复出)
    role_rows: list[dict[str, str]] = []
    table_headers: list[str] = []
    in_role_table = False
    for line in lines:
        if not line.strip().startswith("|"):
            in_role_table = False
            table_headers = []
            continue
        cells = _split_md_table_row(line)
        if _is_separator_row(cells):
            continue
        if not table_headers:
            joined = "".join(cells)
            if ("角色" in joined or "姓名" in joined) and ("关系" in joined or "牵出" in joined or "战力" in joined or "立场" in joined):
                table_headers = cells
                in_role_table = True
            continue
        if in_role_table and len(cells) >= 2:
            row_map = {}
            for idx, h in enumerate(table_headers):
                if idx < len(cells):
                    row_map[h] = cells[idx]
            name_cell = cells[0]
            bold_m = _MD_BOLD_RE.search(name_cell)
            cname = ensure_node(
                bold_m.group(1) if bold_m else name_cell,
                is_core=False,
            )
            if not cname:
                continue
            source_cell = next((v for k, v in row_map.items() if "牵出" in k or "源头" in k), "")
            stage_cell = next((v for k, v in row_map.items() if "关系" in k or "阶段" in k), "")
            power_cell = next((v for k, v in row_map.items() if "战力" in k), "")
            next_cell = next((v for k, v in row_map.items() if "复出" in k or "节点" in k or "藏着用" in k), "")
            ensure_node(
                cname,
                power_level=re.sub(r"[*`]+", "", power_cell).strip()[:40],
                stage_label=re.sub(r"[*`]+", "", stage_cell).strip()[:40],
                description=re.sub(r"[*`]+", "", next_cell or source_cell).strip()[:90],
            )
            role_rows.append(
                {
                    "name": cname,
                    "source": source_cell,
                    "stage": stage_cell,
                    "next": next_cell,
                }
            )

    # Apply explicit structured lines first (highest parsed priority)
    for a_clean, b_clean, rel_type, desc, directed in structured_lines_raw:
        kind = classify_relation_kind(rel_type, desc)
        lbl = _short_edge_label(desc or rel_type, f"{rel_type} {desc}")
        if rel_type in ("敌对", "盟友", "利益", "暗线") and desc:
            lbl = _short_edge_label(desc, desc)
        add_edge(a_clean, b_clean, lbl, desc or rel_type, semantic_kind=kind, directed=directed, origin="structured")

    # Infer edges from role-pool table if protagonist or other known characters are referenced
    known_names_sorted = sorted(nodes.keys(), key=len, reverse=True)
    for r in role_rows:
        cname = r["name"]
        stage_txt = r["stage"]
        src_txt = r["source"]
        next_txt = r["next"]

        # Edge from protagonist -> character based on 当前关系阶段
        if protagonist and cname != protagonist and stage_txt:
            kind = classify_relation_kind(stage_txt, f"{src_txt} {next_txt}")
            lbl = _short_edge_label(stage_txt, f"{stage_txt} {next_txt}")
            # Avoid noisy generic labels when stage is "未相遇（预埋）"
            if "未相遇" in stage_txt:
                kind = "secret"
                lbl = "终极暗线" if "终极" in stage_txt else "预埋暗线"
            elif "死敌" in stage_txt:
                kind = "hostile"
                lbl = "死敌"
            elif "敌视" in stage_txt:
                kind = "hostile"
                lbl = "敌视"
            elif "师徒" in stage_txt:
                kind = "ally"
                lbl = "师徒托付"
            elif "契约" in stage_txt or "合作" in stage_txt:
                kind = "interest"
                lbl = "契约合作"
            elif "雇佣" in stage_txt:
                kind = "interest"
                lbl = "雇佣合作"
            elif "追随" in stage_txt:
                kind = "ally"
                lbl = "追随"
            add_edge(protagonist, cname, lbl, f"{stage_txt}｜{src_txt}".strip("｜"), semantic_kind=kind)

        # Edges from source hint ("谁带出的") & next plot node referencing OTHER characters
        combined_hint = f"{src_txt}；{next_txt}"
        for other in known_names_sorted:
            if other in (cname, protagonist) or len(other) < 2:
                continue
            if other in src_txt:
                kind = classify_relation_kind(src_txt, "")
                lbl = _short_edge_label("", src_txt)
                if lbl == "关联":
                    lbl = "牵出关联"
                add_edge(other, cname, lbl, src_txt[:90], semantic_kind=kind)
            elif other in next_txt:
                # Only add cross-character link when a concrete verb is present
                hit_verb = ""
                hit_kind = ""
                for kw, kw_kind in _CONCISE_EDGE_VERBS:
                    if kw in next_txt:
                        hit_verb = kw
                        hit_kind = kw_kind
                        break
                if hit_verb:
                    add_edge(cname, other, hit_verb, next_txt[:90], semantic_kind=hit_kind)

        # Check explicit mentions in source/next of protagonist as target if not yet covered
        if protagonist and cname != protagonist and any(v in next_txt for v in ("围杀", "伏杀", "栽赃", "灭口", "收买", "暗卖", "出卖")):
            for kw, kw_kind in _CONCISE_EDGE_VERBS:
                if kw in next_txt:
                    add_edge(cname, protagonist, kw, next_txt[:90], semantic_kind=kw_kind)
                    break

    # Also match canonical core characters mentioned with high-signal conflict verbs in Section 1
    if protagonist:
        for line in lines:
            if "高光事件" not in line and not line.strip().startswith("| **⑨"):
                continue
            for other in known_names_sorted:
                if other == protagonist or len(other) < 2 or other not in line:
                    continue
                for seg in re.split(r"[；;。！<br>]", line):
                    if other not in seg:
                        continue
                    for kw, kw_kind in _CONCISE_EDGE_VERBS:
                        if kw in seg and kw_kind in ("hostile", "secret"):
                            add_edge(other, protagonist, kw, seg.strip()[:80], semantic_kind=kw_kind)
                            break

    return nodes, edges, protagonist


def build_character_graph(project_id: int, chapter_num: int = 9999) -> dict[str, Any]:
    """Build zero-token interactive character relationship graph for a project."""
    with db_session() as conn:
        proj = conn.execute(
            "SELECT id, title, character_matrix FROM projects WHERE id = ?",
            (project_id,),
        ).fetchone()
        if not proj:
            return {
                "nodes": [],
                "edges": [],
                "stats": {
                    "total_nodes": 0,
                    "core_nodes": 0,
                    "total_edges": 0,
                    "hostile_count": 0,
                    "ally_count": 0,
                    "interest_count": 0,
                    "secret_count": 0,
                    "manual_count": 0,
                    "parsed_count": 0,
                },
            }

        character_matrix = proj["character_matrix"] or ""
        ent_rows = conn.execute(
            """
            SELECT id, name, category, status, description, effective_chapter
            FROM entities
            WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 AND effective_chapter <= ?
            """,
            (project_id, chapter_num),
        ).fetchall()
        ent_by_name = {str(r["name"]).strip(): dict(r) for r in ent_rows}

        rel_rows = conn.execute(
            """
            SELECT r.id, r.source_id, r.target_id, r.relation_type, r.description, r.effective_chapter,
                   s.name AS source_name, t.name AS target_name
            FROM entity_relations r
            JOIN entities s ON r.source_id = s.id
            JOIN entities t ON r.target_id = t.id
            WHERE r.project_id = ? AND r.effective_chapter <= ? AND COALESCE(s.is_archived, 0) = 0 AND COALESCE(t.is_archived, 0) = 0
            ORDER BY r.id ASC
            """,
            (project_id, chapter_num),
        ).fetchall()

        chapters = conn.execute(
            """
            SELECT chapter_num, title, outline, content
            FROM chapters
            WHERE project_id = ? AND chapter_num <= ?
            ORDER BY chapter_num ASC
            """,
            (project_id, chapter_num),
        ).fetchall()

        hidden_keys = _load_hidden_edge_keys(conn, project_id)

    parsed_nodes, parsed_edges, protagonist = _extract_characters_and_edges_from_matrix(character_matrix)

    # Merge DB character entities & manual relation endpoints
    node_map: dict[str, dict[str, Any]] = {}
    for name, info in parsed_nodes.items():
        ent = ent_by_name.get(name)
        node_map[name] = {
            **info,
            "id": name,
            "entity_id": int(ent["id"]) if ent else None,
            "category": str(ent["category"]) if ent else "character",
            "status": str(ent["status"]) if ent else "",
            "description": info.get("description") or (str(ent["description"]) if ent else ""),
            "appeared_chapters": [],
            "mention_count": 0,
        }

    # Include character-typed entities from DB even if absent from character_matrix
    for ent in ent_rows:
        cat = str(ent["category"] or "").lower()
        name = str(ent["name"] or "").strip()
        if not name or name in node_map:
            continue
        if any(k in cat for k in ("char", "person", "人物", "角色")):
            node_map[name] = {
                "id": name,
                "entity_id": int(ent["id"]),
                "name": name,
                "category": str(ent["category"] or "character"),
                "status": str(ent["status"] or ""),
                "is_core": False,
                "is_protagonist": name == protagonist,
                "stance": "",
                "power_level": "",
                "stage_label": "",
                "description": str(ent["description"] or "")[:90],
                "appeared_chapters": [],
                "mention_count": 0,
            }

    # Ensure endpoints of manual/DB relations exist in node_map
    manual_edges: list[dict[str, Any]] = []
    manual_pairs: set[tuple[str, str]] = set()
    for r in rel_rows:
        sn = str(r["source_name"] or "").strip()
        tn = str(r["target_name"] or "").strip()
        if not sn or not tn or sn == tn:
            continue
        for endpoint in (sn, tn):
            if endpoint not in node_map:
                ent = ent_by_name.get(endpoint)
                node_map[endpoint] = {
                    "id": endpoint,
                    "entity_id": int(ent["id"]) if ent else None,
                    "name": endpoint,
                    "category": str(ent["category"] or "character") if ent else "character",
                    "status": str(ent["status"] or "") if ent else "",
                    "is_core": False,
                    "is_protagonist": endpoint == protagonist,
                    "stance": "",
                    "power_level": "",
                    "stage_label": "",
                    "description": str(ent["description"] or "")[:90] if ent else "",
                    "appeared_chapters": [],
                    "mention_count": 0,
                }
        rel_type = str(r["relation_type"] or "")
        desc = str(r["description"] or "")
        kind = classify_relation_kind(rel_type, desc)
        lbl = _short_edge_label(rel_type, desc)
        manual_pairs.add((sn, tn))
        manual_edges.append(
            {
                "id": f"rel:{r['id']}",
                "source": sn,
                "target": tn,
                "source_name": sn,
                "target_name": tn,
                "label": lbl,
                "relation_type": rel_type,
                "semantic_kind": kind,
                "description": desc,
                "directed": True,
                "is_dashed": kind == "secret",
                "is_manual": True,
                "origin": "db",
                "relation_id": int(r["id"]),
                "edge_key": _make_edge_key(sn, tn, lbl),
                "effective_chapter": int(r["effective_chapter"] or 0),
            }
        )

    final_edges: list[dict[str, Any]] = list(manual_edges)
    for idx, pe in enumerate(parsed_edges):
        sn = pe["source_name"]
        tn = pe["target_name"]
        if (sn, tn) in manual_pairs:
            continue
        if pe["edge_key"] in hidden_keys:
            continue
        final_edges.append(
            {
                "id": f"parsed:{idx}:{pe['edge_key']}",
                "source": sn,
                "target": tn,
                "source_name": sn,
                "target_name": tn,
                "label": pe["label"],
                "relation_type": SEMANTIC_LABELS.get(pe["semantic_kind"], pe["label"]),
                "semantic_kind": pe["semantic_kind"],
                "description": pe["description"],
                "directed": pe["directed"],
                "is_dashed": pe["is_dashed"],
                "is_manual": False,
                "origin": pe["origin"],
                "relation_id": None,
                "edge_key": pe["edge_key"],
                "effective_chapter": 0,
            }
        )

    # Compute chapter appearances (zero-token exact string scan)
    for ch in chapters:
        ch_num = int(ch["chapter_num"] or 0)
        blob = f"{ch['title'] or ''}\n{ch['outline'] or ''}\n{ch['content'] or ''}"
        if not blob.strip():
            continue
        for name, node in node_map.items():
            if len(name) < 2:
                continue
            cnt = blob.count(name)
            if cnt > 0:
                node["appeared_chapters"].append(ch_num)
                node["mention_count"] += cnt

    # Mark high-degree nodes as core if none were explicitly marked
    degree: dict[str, int] = {name: 0 for name in node_map}
    for e in final_edges:
        degree[e["source"]] = degree.get(e["source"], 0) + 1
        degree[e["target"]] = degree.get(e["target"], 0) + 1
    for name, node in node_map.items():
        node["degree"] = degree.get(name, 0)
        if node["degree"] >= 3:
            node["is_core"] = True

    nodes_sorted = sorted(
        node_map.values(),
        key=lambda n: (not n["is_protagonist"], not n["is_core"], -n["degree"], -n["mention_count"], n["name"]),
    )

    stats = {
        "total_nodes": len(nodes_sorted),
        "core_nodes": sum(1 for n in nodes_sorted if n["is_core"]),
        "total_edges": len(final_edges),
        "hostile_count": sum(1 for e in final_edges if e["semantic_kind"] == "hostile"),
        "ally_count": sum(1 for e in final_edges if e["semantic_kind"] == "ally"),
        "interest_count": sum(1 for e in final_edges if e["semantic_kind"] == "interest"),
        "secret_count": sum(1 for e in final_edges if e["semantic_kind"] == "secret"),
        "manual_count": sum(1 for e in final_edges if e["is_manual"]),
        "parsed_count": sum(1 for e in final_edges if not e["is_manual"]),
    }

    return {"nodes": nodes_sorted, "edges": final_edges, "stats": stats}


def upsert_character_edge_by_name(
    project_id: int,
    source_name: str,
    target_name: str,
    relation_type: str,
    description: str = "",
    effective_chapter: int = 0,
    relation_id: int | None = None,
) -> dict[str, Any]:
    """Create or update a persisted relation edge using character names."""
    sn = (source_name or "").strip()
    tn = (target_name or "").strip()
    rt = (relation_type or "").strip() or "关联"
    desc = (description or "").strip()
    if not sn or not tn or sn == tn:
        raise ValueError("source_name and target_name must be non-empty and distinct")

    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        def ensure_entity(name: str) -> int:
            row = conn.execute(
                "SELECT id FROM entities WHERE project_id = ? AND name = ? LIMIT 1",
                (project_id, name),
            ).fetchone()
            if row:
                return int(row["id"])
            cur = conn.execute(
                """
                INSERT INTO entities (project_id, name, aliases, category, status, description, effective_chapter, updated_at)
                VALUES (?, ?, '', 'character', 'active', '', ?, ?)
                """,
                (project_id, name, effective_chapter, now),
            )
            return int(cur.lastrowid)

        src_id = ensure_entity(sn)
        dst_id = ensure_entity(tn)

        if relation_id is not None:
            conn.execute(
                """
                UPDATE entity_relations
                SET source_id = ?, target_id = ?, relation_type = ?, description = ?, effective_chapter = ?
                WHERE id = ? AND project_id = ?
                """,
                (src_id, dst_id, rt, desc, effective_chapter, relation_id, project_id),
            )
            row = conn.execute(
                "SELECT * FROM entity_relations WHERE id = ? AND project_id = ?",
                (relation_id, project_id),
            ).fetchone()
        else:
            cur = conn.execute(
                """
                INSERT INTO entity_relations (project_id, source_id, target_id, relation_type, description, effective_chapter, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (project_id, src_id, dst_id, rt, desc, effective_chapter, now),
            )
            row = conn.execute("SELECT * FROM entity_relations WHERE id = ?", (cur.lastrowid,)).fetchone()

        # Un-hide if user manually re-added a previously suppressed edge
        hidden = _load_hidden_edge_keys(conn, project_id)
        lbl = _short_edge_label(rt, desc)
        ek = _make_edge_key(sn, tn, lbl)
        if ek in hidden:
            hidden.discard(ek)
            _save_hidden_edge_keys(conn, project_id, hidden)

    return dict(row) if row else {"ok": True}


def hide_parsed_edge(project_id: int, edge_key: str) -> dict[str, Any]:
    """Persistently suppress an auto-parsed edge for a project."""
    ek = (edge_key or "").strip()
    if not ek:
        raise ValueError("edge_key is required")
    with db_session() as conn:
        hidden = _load_hidden_edge_keys(conn, project_id)
        hidden.add(ek)
        _save_hidden_edge_keys(conn, project_id, hidden)
    return {"ok": True, "hidden_count": len(hidden)}
