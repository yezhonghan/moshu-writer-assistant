"""Zero-token cross-project SQLite keyword search & chapter element analyzer."""

from collections import Counter
import re
from typing import Any, Dict, List, Optional, Set, Tuple

from ..database import db_session

ASSET_LABELS = {
    "world_bible": "世界观设定集",
    "character_matrix": "人物卡矩阵",
    "total_outline": "全书总纲",
    "volume_outlines": "分卷大纲",
    "style_fingerprint": "文风指纹",
}

_STOPWORDS = {
    "自己", "他们", "我们", "你们", "什么", "怎么", "时候", "地方", "东西",
    "没有", "不是", "可以", "已经", "这样", "那样", "这个", "那个", "这些",
    "那些", "一个", "一些", "出来", "起来", "下来", "进去", "过去", "回来",
    "知道", "看到", "听到", "觉得", "开始", "因为", "所以", "但是", "如果",
    "虽然", "然后", "不过", "只是", "现在", "当时", "突然", "仿佛", "似乎",
    "众人", "男子", "女子", "少年", "少女", "老者", "青年", "对方", "此刻",
    "这里", "那里", "哪里", "里面", "外面", "上面", "下面", "面前", "身后",
    "银色", "金色", "黑色", "白色", "红色", "青色", "蓝色", "门口", "大门",
    "房间", "院子", "山谷", "城镇", "街道", "屋门", "书院", "城门", "后院",
    "前院", "大殿", "偏殿", "后山", "山门", "山顶", "山脚", "山下", "山上",
    "手中", "掌心", "眼前", "心头", "耳边", "脚下", "头顶", "胸口", "背后",
    "今天", "明天", "昨天", "今晚", "此时", "片刻", "半晌", "瞬间", "一刻",
    "一枚", "一把", "一道", "一块", "一座", "一间", "一座", "一柄", "一瓶",
    "第一", "第二", "第三", "第四", "第五", "人物", "地点", "物品", "事件",
}

_CANDIDATE_SUFFIX_RE = re.compile(
    r"([\u4e00-\u9fa5]{2}(?:银币|金币|铜币|灵石|魔石|元石|贡献点|丹|散|丸|剑|刀|枪|盾|印|符|阵|诀|功|法|殿|阁|楼|坊|城|镇|村|谷|峰|山|渊|域|宗|门|派|教|盟|府|堂|斋|院|矿))"
)

_NON_PERSON_TERMS = {
    "剥皮", "采药", "锻造", "箭术", "厨艺", "斗气", "魔法", "力量", "防御",
    "敏捷", "体质", "精神", "速度", "耐力", "技能", "熟练度", "经验", "等级",
    "境界", "天赋", "属性", "制药", "炼丹", "阵法", "符箓", "炼器", "御兽",
    "采集", "挖矿", "狩猎", "潜行", "侦察", "医术", "毒术", "内力", "真气",
    "灵力", "魔力", "气血", "生命", "法力", "防御力", "攻击力", "精神力",
    "爆发力", "抗性", "主线", "支线", "伏笔", "钩子", "节奏", "冲突", "高潮",
    "爽点", "转折", "目标", "阻力", "代价", "收益", "背景", "核心", "设定",
    "规则", "体系", "机制", "流程", "阶段", "模板", "清单", "角色", "人物",
    "姓名", "名称", "立场", "关系", "状态", "备注", "说明", "作用", "定位",
    "动机", "弱点", "秘密", "结局", "项目", "内容", "条目", "标题", "概览",
    "摘要", "简介", "总纲", "细纲", "卷纲", "系统", "面板", "任务", "奖励",
    "惩罚", "资源", "实力", "能力", "职业", "身份", "阵营", "势力", "关系网",
    "人物卡", "世界观", "主角", "配角", "反派", "女主", "男主", "龙套",
    "外貌", "性格", "金手指", "武器", "装备", "地点", "物品", "事件", "阶段卡",
    "时间", "数量", "数值", "升级", "突破", "迁移", "开局", "收尾", "转场",
    "悬念", "交接", "线索", "信息差", "仇怨", "盟友", "敌对", "利益", "暗线",
    "杂役", "矿工", "帮厨", "学徒", "管事", "掌柜", "铁匠", "猎户", "护卫",
}

_TRIVIAL_COUNTERS = {
    "1个", "1次", "1道", "1人", "2人", "100%",
    "一个", "一次", "一人", "两人", "两个", "一口", "一眼", "一天",
    "一息", "一阵", "一声", "一句", "一步", "一件", "一道", "一条",
    "一把", "一张", "一块", "一根", "一枚", "一刻", "一月", "一年",
    "十分", "一线", "一时", "万一", "一般", "一万", "一成",
    "二个", "二人", "二口", "二眼", "两步", "两眼", "两口", "两声", "两句", "两息",
    "半天", "三天",
}

_INLINE_ENTITY_PATTERNS = {
    "locations": re.compile(
        r"(药铺|铁匠铺|矿坑|镇公所|伙房|地牢|营地|哨所|黑市|广场|仓库|[\u4e00-\u9fa5]{2,4}(?:药铺|铁匠铺|镇公所|客栈|镖局|书院|学府|宗门|商会|集市|山脉|峡谷|森林|荒原|古城))"
    ),
    "items": re.compile(
        r"(银币|金币|铜币|灵石|魔石|元石|欠条|借据|契约|疗伤药|止血散|解毒丹|回春散|锻体膏|剥皮刀|矿镐|令牌|密信)"
    ),
    "events": re.compile(
        r"(庆功宴|鸿门宴|寿宴|洗尘宴|接风宴|猎赛|大比|考核|试炼|大会|拍卖会|大测会|祭典|典礼|审判|围剿|伏击|塌方|夜袭|兵变|叛乱|兽潮)"
    ),
}

_NUMBER_UNIT_RE = re.compile(
    r"(\d+(?:\.\d+)?|[一二两三四五六七八九十百千万亿]{1,5})\s*(枚|个|块|根|张|件|柄|把|颗|瓶|碗|杯|套|层|重|步|米|尺|寸|丈|里|秒|息|刻|分|时辰|小时|天|日|月|年|岁|两|文|钱|贯|斤|石|成|倍|次|道|阵|声|眼|口|句|人|名|位|匹|头|只|条|株|粒|滴|丝|缕|页|册|卷|品|阶|级|星|%|银币|金币|铜币|灵石|魔石|元石)"
)

_DEPRECATED_LINE_RE = re.compile(
    r"(?:旧名|原名|已废弃|已更名|旧称|废弃名|废名|曾用名)[：:\s]*([\u4e00-\u9fa5A-Za-z0-9]{2,12})"
)

_RENAME_CONTEXT_RE = re.compile(
    r"(?:改名|更名|原名|旧名|曾用名|改称|现名|废弃|废名|更替)"
)

_RENAME_ARROW_RE = re.compile(
    r"([\u4e00-\u9fa5A-Za-z0-9]{2,10})\s*(?:->|→|改为|更名为|改名)\s*([\u4e00-\u9fa5A-Za-z0-9]{2,10})"
)


def _is_non_person_term(term: str) -> bool:
    t = (term or "").strip()
    if not t or len(t) < 2 or t in _STOPWORDS or t in _NON_PERSON_TERMS:
        return True
    if re.search(r"\d", t):
        return True
    if len(t) >= 3 and t.endswith(("术", "艺", "力", "度", "率", "值", "法", "阶", "级")):
        return True
    return False

def _make_snippet(text: str, query: str, ctx: int = 38) -> str:
    raw = str(text or "")
    if not raw:
        return ""
    low = raw.lower()
    idx = low.find(query.lower())
    if idx < 0:
        return raw[: ctx * 2].replace("\n", " ").strip()
    start = max(0, idx - ctx)
    end = min(len(raw), idx + len(query) + ctx)
    prefix = "..." if start > 0 else ""
    suffix = "..." if end < len(raw) else ""
    return f"{prefix}{raw[start:end].replace(chr(10), ' ').strip()}{suffix}"


def _count_ci(text: str, needle: str) -> int:
    if not text or not needle:
        return 0
    return len(re.findall(re.escape(needle), text, flags=re.IGNORECASE))


def search_project_all(project_id: int, query: str, limit: int = 40) -> Dict[str, Any]:
    """Zero-token SQLite keyword search across chapters, project assets, and snapshots."""
    q = str(query or "").strip()
    if not q:
        return {"query": "", "total": 0, "items": []}
    like = f"%{q}%"
    cap = max(1, min(100, int(limit or 40)))
    items: List[Dict[str, Any]] = []

    with db_session() as conn:
        prow = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not prow:
            raise ValueError("小说项目不存在")
        proj = dict(prow)

        for field, label in ASSET_LABELS.items():
            val = str(proj.get(field) or "")
            if val and q.lower() in val.lower():
                items.append(
                    {
                        "source_type": "asset",
                        "source_key": field,
                        "id": int(proj["id"]),
                        "chapter_id": None,
                        "chapter_num": None,
                        "title": label,
                        "match_count": _count_ci(val, q),
                        "snippet": _make_snippet(val, q),
                        "updated_at": str(proj.get("updated_at") or ""),
                    }
                )

        ch_rows = conn.execute(
            """
            SELECT id, chapter_num, title, outline, content, updated_at FROM chapters
            WHERE project_id = ? AND (title LIKE ? OR outline LIKE ? OR content LIKE ?)
            ORDER BY chapter_num ASC
            """,
            (project_id, like, like, like),
        ).fetchall()
        for cr in ch_rows:
            ch_num = int(cr["chapter_num"] or 0)
            ch_title = str(cr["title"] or f"第{ch_num}章")
            for col, col_label in (("title", "标题"), ("outline", "细纲"), ("content", "正文")):
                txt = str(cr[col] or "")
                if txt and q.lower() in txt.lower():
                    items.append(
                        {
                            "source_type": f"chapter_{col}",
                            "source_key": col,
                            "id": int(cr["id"]),
                            "chapter_id": int(cr["id"]),
                            "chapter_num": ch_num,
                            "title": f"第{ch_num}章 · {ch_title}（{col_label}）",
                            "match_count": _count_ci(txt, q),
                            "snippet": _make_snippet(txt, q),
                            "updated_at": str(cr["updated_at"] or ""),
                        }
                    )

        try:
            h_rows = conn.execute(
                """
                SELECT id, chapter_id, chapter_num, kind, title, content, created_at FROM ai_generation_history
                WHERE project_id = ? AND (title LIKE ? OR content LIKE ?)
                ORDER BY created_at DESC, id DESC LIMIT ?
                """,
                (project_id, like, like, cap),
            ).fetchall()
            for hr in h_rows:
                items.append(
                    {
                        "source_type": "snapshot",
                        "source_key": str(hr["kind"] or ""),
                        "id": int(hr["id"]),
                        "chapter_id": int(hr["chapter_id"] or 0) or None,
                        "chapter_num": int(hr["chapter_num"] or 0) or None,
                        "title": f"快照 · {str(hr['title'] or hr['kind'] or '')}",
                        "match_count": _count_ci(str(hr["content"] or ""), q) + _count_ci(str(hr["title"] or ""), q),
                        "snippet": _make_snippet(str(hr["content"] or ""), q),
                        "updated_at": str(hr["created_at"] or ""),
                    }
                )
        except Exception:
            pass

    return {"query": q, "total": len(items), "items": items[:cap]}


def _normalize_category(raw_cat: str) -> str:
    c = str(raw_cat or "").strip()
    if any(k in c for k in ("人", "角", "反派", "配角", "主角", "NPC", "npc")):
        return "characters"
    if any(k in c for k in ("地", "城", "宗", "势", "阵营", "域", "界")):
        return "locations"
    if any(k in c for k in ("物", "宝", "器", "丹", "功", "法", "币", "钱", "金手指", "道具")):
        return "items"
    if any(k in c for k in ("事", "劫", "战", "会", "试炼", "伏笔", "契约", "剧情")):
        return "events"
    return "items"


def _extract_names_from_markdown(text: str, default_cat: str) -> List[Tuple[str, str, str]]:
    """Extract (name, category, source_hint) tuples from asset Markdown tables/headings/bullets."""
    out: List[Tuple[str, str, str]] = []
    if not text:
        return out
    current_cat = default_cat
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.startswith("#"):
            hdr = re.sub(r"^#+\s*", "", line).replace("**", "").strip()
            if any(k in hdr for k in ("人物", "角色", "主角", "反派", "配角")):
                current_cat = "characters"
            elif any(k in hdr for k in ("地点", "地理", "势力", "地图", "疆域", "城池")):
                current_cat = "locations"
            elif any(k in hdr for k in ("物品", "法宝", "货币", "道具", "资源", "丹药", "金手指", "体系")):
                current_cat = "items"
            elif any(k in hdr for k in ("事件", "阶段", "节点", "剧情", "冲突", "危机", "伏笔")):
                current_cat = "events"
            # Also extract named heading like "### 林越（主角）"
            cleaned_hdr = re.sub(r"^[一二三四五六七八九十\d]+[、.．]\s*", "", hdr)
            name_m = re.match(r"^([\u4e00-\u9fa5A-Za-z0-9]{2,10})(?:\s*[（(\[【：:]|$)", cleaned_hdr)
            if name_m:
                cand = name_m.group(1).strip()
                if cand not in _STOPWORDS and not re.match(r"^第\d+[卷章幕]", cand):
                    out.append((cand, current_cat, "heading"))
            continue

        # Markdown table row: | 林越 | 主角 | ... |
        if line.startswith("|") and line.endswith("|") and "---" not in line:
            cells = [c.strip().replace("**", "") for c in line.strip("|").split("|")]
            if cells:
                first = re.sub(r"\s*[（(\[].*?[）)\]]\s*$", "", cells[0]).strip()
                if (
                    2 <= len(first) <= 10
                    and first not in _STOPWORDS
                    and first not in ("名称", "姓名", "角色名", "人物", "地点", "物品", "事件", "类型", "备注")
                    and re.search(r"[\u4e00-\u9fa5A-Za-z]", first)
                ):
                    if current_cat != "characters" or not _is_non_person_term(first):
                        out.append((first, current_cat, "table"))
            continue

        # Bullet or bold lead-in: "- **林越**：..." or "- 青云城：..."
        bm = re.match(r"^[-*•]\s*(?:\*\*([^*]{2,12})\*\*|([\u4e00-\u9fa5A-Za-z0-9]{2,10}))\s*[：:（(]", line)
        if bm:
            cand = (bm.group(1) or bm.group(2) or "").strip()
            if 2 <= len(cand) <= 10 and cand not in _STOPWORDS and (current_cat != "characters" or not _is_non_person_term(cand)):
                out.append((cand, current_cat, "bullet"))

    return out


def _extract_continuity_strip(volume_outlines: str, chapter_num: int) -> Optional[Dict[str, Any]]:
    """Find the active stage card in volume_outlines matching chapter_num."""
    if not volume_outlines or chapter_num <= 0:
        return None
    lines = volume_outlines.splitlines()
    blocks: List[Tuple[int, int, str, List[str]]] = []
    cur_heading = ""
    cur_range: Optional[Tuple[int, int]] = None
    cur_body: List[str] = []

    def _flush() -> None:
        if cur_range and cur_heading:
            blocks.append((cur_range[0], cur_range[1], cur_heading, list(cur_body)))

    for raw in lines:
        line = raw.strip()
        hm = re.match(r"^(#{1,4})\s+(.+)$", line)
        if hm:
            heading = hm.group(2).replace("**", "").strip()
            rm = re.search(r"第?\s*(\d{1,4})\s*(?:[-~–—至到])\s*(\d{1,4})\s*章", heading)
            if rm:
                _flush()
                cur_range = (int(rm.group(1)), int(rm.group(2)))
                cur_heading = heading
                cur_body = []
                continue
            sm = re.search(r"第\s*(\d{1,4})\s*章", heading)
            if sm:
                _flush()
                n = int(sm.group(1))
                cur_range = (n, n)
                cur_heading = heading
                cur_body = []
                continue
        if cur_range is not None:
            cur_body.append(line)
    _flush()

    matched = None
    for s, e, h, b in blocks:
        if s <= chapter_num <= e:
            matched = (s, e, h, b)
            break
    if not matched:
        return None

    s, e, h, body = matched
    monetize = ""
    hook = ""
    summary_parts: List[str] = []
    for ln in body:
        if not ln:
            continue
        if re.match(r"^\|[\s\-:|]+\|$", ln):
            continue
        if ln.startswith("|") and ln.endswith("|"):
            cells = [c.strip().replace("**", "") for c in ln.strip("|").split("|")]
            if not cells or cells[0] in ("项目", "字段", "维度", "栏目", "条目", "指标", "阶段", "属性", "内容"):
                continue
            clean = "：".join(c for c in cells if c)
        else:
            clean = re.sub(r"^[-*•]\s*", "", ln).replace("**", "")
        if any(k in clean for k in ("下幕变现物品", "变现物品", "延续物品", "交接物品")):
            monetize = re.sub(r"^[^：:]*[：:]\s*", "", clean).strip()
        elif any(k in clean for k in ("钩子", "悬念", "收束", "转场", "衔接")):
            if not hook:
                hook = clean[:140]
        elif len(summary_parts) < 2:
            summary_parts.append(clean[:90])

    return {
        "stage_title": h,
        "stage_range": f"第{s}-{e}章" if s != e else f"第{s}章",
        "monetize_item": monetize,
        "hook_summary": hook or " ".join(summary_parts)[:140],
    }


def analyze_chapter_elements(project_id: int, chapter_id: int) -> Dict[str, Any]:
    """Zero-token local analysis of chapter elements, candidates, conflicts, and stage continuity."""
    with db_session() as conn:
        prow = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not prow:
            raise ValueError("小说项目不存在")
        crow = conn.execute(
            "SELECT * FROM chapters WHERE id = ? AND project_id = ?",
            (chapter_id, project_id),
        ).fetchone()
        if not crow:
            raise ValueError("章节不存在")
        ent_rows = conn.execute(
            "SELECT name, aliases, category, status FROM entities WHERE project_id = ? AND COALESCE(is_archived, 0) = 0",
            (project_id,),
        ).fetchall()

    proj = dict(prow)
    ch = dict(crow)
    outline_text = str(ch.get("outline") or "")
    content_text = str(ch.get("content") or "")
    combined_text = f"{outline_text}\n{content_text}"
    ch_num = int(ch.get("chapter_num") or 0)

    # 1) Build known asset catalog
    catalog: Dict[str, Dict[str, Any]] = {}
    deprecated_terms: Dict[str, str] = {}

    for er in ent_rows:
        name = str(er["name"] or "").strip()
        if not name:
            continue
        cat = _normalize_category(str(er["category"] or ""))
        status = str(er["status"] or "")
        catalog[name] = {"name": name, "category": cat, "source": "entity", "status": status}
        if any(k in status for k in ("废", "弃", "死", "旧", "停", "退场")):
            deprecated_terms[name] = f"实体状态为「{status}」"
        aliases = str(er["aliases"] or "")
        for al in re.split(r"[,，、;；\s/]+", aliases):
            al = al.strip()
            if len(al) >= 2 and al != name and any(k in status for k in ("旧", "弃", "废")):
                deprecated_terms[al] = f"疑为旧名/废弃别名（现名：{name}）"

    for field, def_cat in (
        ("character_matrix", "characters"),
        ("world_bible", "locations"),
        ("volume_outlines", "events"),
    ):
        txt = str(proj.get(field) or "")
        for name, cat, _src in _extract_names_from_markdown(txt, def_cat):
            if name not in catalog:
                catalog[name] = {"name": name, "category": cat, "source": field, "status": ""}
        for ln in txt.splitlines():
            for dm in _DEPRECATED_LINE_RE.finditer(ln):
                stale = dm.group(1).strip()
                if len(stale) >= 2 and not _is_non_person_term(stale):
                    deprecated_terms[stale] = f"设定文档（{ASSET_LABELS.get(field, field)}）标注为旧名/废弃"
            for rm in _RENAME_ARROW_RE.finditer(ln):
                old_n, new_n = rm.group(1).strip(), rm.group(2).strip()
                has_ctx = bool(_RENAME_CONTEXT_RE.search(ln))
                is_known_char = new_n in catalog and catalog[new_n]["category"] == "characters"
                if (
                    (has_ctx or is_known_char)
                    and old_n and new_n and old_n != new_n
                    and not _is_non_person_term(old_n)
                    and not re.search(r"\d", new_n)
                ):
                    deprecated_terms[old_n] = f"疑已更名为「{new_n}」"

    # 2) Match known elements against chapter outline + content
    groups: Dict[str, List[Dict[str, Any]]] = {
        "characters": [],
        "locations": [],
        "items": [],
        "events": [],
    }
    known_names: Set[str] = set(catalog.keys())

    asset_corpus = "\n".join(str(proj.get(k) or "") for k in ("world_bible", "total_outline", "volume_outlines", "character_matrix"))
    for inline_cat, pat in _INLINE_ENTITY_PATTERNS.items():
        for im in pat.finditer(combined_text):
            term = im.group(1).strip()
            while len(term) > 2 and term[0] in "的了在去来到把被让给和与或从向对是有一这那旁拿进出看听摸数付要里":
                term = term[1:]
            if inline_cat == "locations":
                term = re.sub(r"^(?:今天|明天|昨天|今晚|明早|刚才)+", "", term)
            if len(term) < 2 or term in _STOPWORDS or term in _NON_PERSON_TERMS or term in catalog:
                continue
            if term in asset_corpus or _count_ci(combined_text, term) >= 2:
                catalog[term] = {"name": term, "category": inline_cat, "source": "inline", "status": ""}
    known_names = set(catalog.keys())

    for name, info in catalog.items():
        if len(name) < 2:
            continue
        if info["category"] == "characters" and _is_non_person_term(name):
            continue
        o_cnt = _count_ci(outline_text, name)
        c_cnt = _count_ci(content_text, name)
        total = o_cnt + c_cnt
        if total > 0:
            groups[info["category"]].append(
                {
                    "name": name,
                    "category": info["category"],
                    "source": info["source"],
                    "outline_count": o_cnt,
                    "content_count": c_cnt,
                    "total_count": total,
                    "snippet": _make_snippet(content_text if c_cnt > 0 else outline_text, name, ctx=22),
                }
            )

    for k in groups:
        groups[k].sort(key=lambda x: (-x["total_count"], x["name"]))
        groups[k] = groups[k][:20]

    # 3) Pending candidates (low-noise heuristic for recurring unknown terms)
    cand_counter: Counter = Counter()
    for m in _CANDIDATE_SUFFIX_RE.finditer(combined_text):
        term = m.group(1).strip()
        if len(term) < 2 or len(term) > 6:
            continue
        if term in _STOPWORDS or term in known_names:
            continue
        if any((term in kn or kn in term) for kn in known_names if 2 <= len(kn) <= 8):
            continue
        # Drop pure leading filler chars like "的" "了" "在" "去" "来"
        while len(term) > 2 and term[0] in "的了在去来到把被让给和与或从向对是有一这那旁拿进出看听摸数付要":
            term = term[1:]
        if len(term) < 2 or term in _STOPWORDS or term in known_names or any(kn in term for kn in known_names if 2 <= len(kn) <= 8):
            continue
        cand_counter[term] += 1

    candidates = [
        {"term": term, "count": cnt, "snippet": _make_snippet(combined_text, term, ctx=20)}
        for term, cnt in cand_counter.most_common(12)
        if cnt >= 2
    ]

    # 4) Zero-token conflict warnings
    conflicts: List[Dict[str, Any]] = []
    for stale, reason in deprecated_terms.items():
        if stale in combined_text:
            cnt = _count_ci(combined_text, stale)
            conflicts.append(
                {
                    "kind": "stale_name",
                    "severity": "warn",
                    "term": stale,
                    "count": cnt,
                    "message": f"出现旧名/废弃词「{stale}」（{cnt}次）：{reason}",
                    "snippet": _make_snippet(combined_text, stale, ctx=20),
                }
            )

    num_counter: Counter = Counter()
    for nm in _NUMBER_UNIT_RE.finditer(content_text):
        num = nm.group(1)
        unit = nm.group(2) or ""
        token = f"{num}{unit}"
        # Skip low-signal single digits without meaningful unit
        if not unit and len(num) == 1 and num in "0123456789":
            continue
        if token in _TRIVIAL_COUNTERS:
            continue
        num_counter[token] += 1

    for token, cnt in num_counter.most_common(8):
        if cnt >= 3:
            conflicts.append(
                {
                    "kind": "repeated_number",
                    "severity": "info",
                    "term": token,
                    "count": cnt,
                    "message": f"数字「{token}」在本章正文重复出现 {cnt} 次，请核对前后数量/数值一致性。",
                    "snippet": _make_snippet(content_text, token, ctx=20),
                }
            )

    # 5) Stage continuity strip
    continuity = _extract_continuity_strip(str(proj.get("volume_outlines") or ""), ch_num)

    return {
        "project_id": project_id,
        "chapter_id": chapter_id,
        "chapter_num": ch_num,
        "groups": groups,
        "candidates": candidates,
        "conflicts": conflicts,
        "continuity": continuity,
    }
