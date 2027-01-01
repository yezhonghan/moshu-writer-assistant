from difflib import SequenceMatcher
import json
import math
from pathlib import Path
from collections import Counter
import re
import sys
from typing import Dict, List, Any, Optional, Tuple


def _load_shared_engine_rules() -> Dict[str, Any]:
    """Load Single Source of Truth (shared/engine_rules.json) for cross-platform parity."""
    candidates: List[Path] = []
    if getattr(sys, "frozen", False) and hasattr(sys, "_MEIPASS"):
        candidates.append(Path(getattr(sys, "_MEIPASS")) / "shared" / "engine_rules.json")
    candidates.append(Path(__file__).resolve().parents[3] / "shared" / "engine_rules.json")
    for p in candidates:
        try:
            if p.is_file():
                data = json.loads(p.read_text(encoding="utf-8"))
                if isinstance(data, dict):
                    return data
        except Exception:
            continue
    return {}


_SHARED_RULES: Dict[str, Any] = _load_shared_engine_rules()

STYLE_SCENE_META: List[Dict[str, str]] = [
    {"key": "global", "label": "全局基础与禁忌", "desc": "叙事视角、人味来源、全局句式习惯与禁用词反例"},
    {"key": "battle", "label": "战斗 / 打斗交锋", "desc": "短句密度、重心与招式物理链、受击反馈、杀伐节奏"},
    {"key": "dialogue", "label": "群像对话 / 交锋", "desc": "语气节奏区分、潜台词比例、自然呼吸感、去“XXX道”"},
    {"key": "thrill", "label": "装逼打脸 / 爆发", "desc": "先抑后扬铺垫、信息差揭晓、旁观者震惊反应链"},
    {"key": "daily", "label": "日常过渡 / 发育", "desc": "生活烟火气、舒缓吐槽感、资源收获落袋节奏"},
    {"key": "suspense", "label": "悬疑诡异 / 铺垫", "desc": "感官细节、信息留白、压迫感递进与章末钩子"},
    {"key": "scene", "label": "环境 / 场景描写", "desc": "五感锚点、空间动线、环境与人物交互"},
]
STYLE_SCENE_KEYS = [item["key"] for item in STYLE_SCENE_META]

_DEFAULT_GENRE_TRACK_PROFILES: Dict[str, Dict[str, Any]] = {
    "suspense_mystery": {
        "label": "悬疑诡异",
        "keywords": ("悬疑", "诡异", "怪谈", "民俗", "克苏鲁", "无限流", "灵异", "推理", "惊悚", "规则", "死亡游戏", "轮回游戏", "规则怪谈", "逃生", "刑侦", "罪案", "密室", "探案"),
        "craft_rule": "【题材看点：悬疑诡异】以感官异常细节、信息严格留白与逻辑推演制造压迫感；禁止爽文式嘴炮说教与廉价“全场震惊”，危险须通过环境异变与规则代价体现。",
        "outline_hint": "控制信息逐步揭露与规则代价递进，严禁过早剧透谜底或强行插入无脑打脸。",
        "emotion_hint": "压迫感与线索揭露阶梯（如 4 -> 6 -> 5 -> 8 -> 7）",
    },
    "history_intrigue": {
        "label": "历史权谋",
        "keywords": ("历史", "架空", "权谋", "朝堂", "谍战", "争霸", "种田", "官场", "三国", "汉末", "大明", "大唐", "大宋", "入宋", "宋朝", "北宋", "南宋", "清末"),
        "craft_rule": "【题材看点：历史权谋】严守时代器物、制度与称谓考据，杜绝现代网络热梗；冲突立足派系利益算计与台词潜台词，用蝴蝶效应与局势博弈推进，反派须智商在线。",
        "outline_hint": "围绕利益格局、借势制衡与局势推演拆解镜头，对手必须具备正常政治逻辑。",
        "emotion_hint": "局势暗涌与破局博弈阶梯（如 4 -> 5 -> 7 -> 8 -> 6）",
    },
    "urban_brainhole": {
        "label": "都市脑洞",
        "keywords": ("都市", "脑洞", "职场", "商战", "文娱", "神豪", "黑科技", "年代", "日常", "鉴宝"),
        "craft_rule": "【题材看点：都市脑洞】扎根现代生活烟火气与真实物价/职场细节；核心看点在于“反常金手指如何改变人与人的利益、地位和情感关系”，节奏轻快可带克制生活吐槽。",
        "outline_hint": "突出接地气现实细节与反常脑洞的反差感，每章落到真实人际/利益变化。",
        "emotion_hint": "日常反差与利益变现阶梯（如 4 -> 6 -> 8 -> 6）",
    },
    "character_romance": {
        "label": "情感群像",
        "keywords": ("言情", "甜宠", "轻小说", "宫斗", "宅斗", "治愈", "女频", "恋爱", "现言", "古言"),
        "craft_rule": "【题材看点：情感群像】重人物关系推拉、情绪克制留白与各自独立弧光；用自然的动作反应、视线落点与生活细节承载心动或暗涌，严禁生硬套用粗暴打脸模板。",
        "outline_hint": "聚焦人物立场碰撞、潜台词试探与关系微位移，严禁工具人降智挑衅。",
        "emotion_hint": "关系拉扯与情绪暗涌阶梯（如 3 -> 5 -> 7 -> 6）",
    },
    "upgrade_thrill": {
        "label": "升级爽文",
        "keywords": ("玄幻", "仙侠", "高武", "修真", "武道", "系统", "战神", "末世", "科幻", "奇幻", "同人"),
        "craft_rule": "【题材看点：升级爽文】围绕“信息差落差 + 资源/实力实质兑现”推进；配角与反派须有真实利益动机，忌无脑挑衅；爽点落在实际收获与对方态度被迫转向。",
        "outline_hint": "控制先铺垫旁人误判、后半段凭底牌破局兑现，标注【下幕变现物品】与【实质收获点】。",
        "emotion_hint": "先抑后扬与爆发兑现阶梯（如 4 -> 5 -> 6 -> 9 -> 7）",
    },
}

_GENRE_TRACK_ORDER: Tuple[str, ...] = tuple(
    _SHARED_RULES.get("genre_track_order")
    or ("suspense_mystery", "history_intrigue", "character_romance", "urban_brainhole", "upgrade_thrill")
)


def _build_genre_track_profiles() -> Dict[str, Dict[str, Any]]:
    raw = _SHARED_RULES.get("genre_tracks")
    if not isinstance(raw, dict) or not raw:
        return dict(_DEFAULT_GENRE_TRACK_PROFILES)
    merged: Dict[str, Dict[str, Any]] = dict(_DEFAULT_GENRE_TRACK_PROFILES)
    for k, v in raw.items():
        if isinstance(v, dict) and v.get("label") and v.get("craft_rule"):
            kws = v.get("keywords")
            merged[str(k)] = {
                "label": str(v["label"]),
                "keywords": tuple(str(x) for x in kws) if isinstance(kws, list) else (),
                "craft_rule": str(v["craft_rule"]),
                "outline_hint": str(v.get("outline_hint") or ""),
                "emotion_hint": str(v.get("emotion_hint") or ""),
            }
    return merged


# 5-track genre adaptive routing (loaded from shared/engine_rules.json SSOT with built-in fallback)
GENRE_TRACK_PROFILES: Dict[str, Dict[str, Any]] = _build_genre_track_profiles()


def resolve_genre_track(genre: str = "") -> Dict[str, str]:
    """Map project genre to one of 5 specialized craft tracks (zero token bloat, 1-of-5 replacement)."""
    g = (genre or "").strip().lower()
    for key in _GENRE_TRACK_ORDER:
        spec = GENRE_TRACK_PROFILES.get(key)
        if spec and any(kw in g for kw in spec["keywords"]):
            return {
                "key": key,
                "label": str(spec["label"]),
                "craft_rule": str(spec["craft_rule"]),
                "outline_hint": str(spec["outline_hint"]),
                "emotion_hint": str(spec["emotion_hint"]),
            }
    spec = GENRE_TRACK_PROFILES["upgrade_thrill"]
    return {
        "key": "upgrade_thrill",
        "label": str(spec["label"]),
        "craft_rule": str(spec["craft_rule"]),
        "outline_hint": str(spec["outline_hint"]),
        "emotion_hint": str(spec["emotion_hint"]),
    }


def compute_para_budget(
    target_words: int,
    platform_style: str = "qidian_classic",
    genre: str = "",
) -> Tuple[int, int, int]:
    """Return (max_para_chars, para_min, para_max) calibrated to platform & genre mobile reading cadence."""
    track_key = resolve_genre_track(genre)["key"] if genre else ""
    fast_mobile = (
        platform_style in ("fanqie_fast", "feilu_cool", "urban_brainhole")
        or track_key in ("brainhole_farming", "urban_brainhole")
    )
    max_para_chars = 65 if fast_mobile else 100
    avg_para = 32 if fast_mobile else 56
    est = max(4, int(round(max(180, target_words) / avg_para)))
    para_min = max(4, int(est * 0.82))
    para_max = max(para_min + 3, int(est * 1.22))
    return max_para_chars, para_min, para_max


CHAPTER_PACING_PROFILES: Dict[str, Tuple[float, float, float, str]] = {
    "冲突交锋": (0.20, 0.60, 0.20, "快速切入矛盾约 {p} 字 → 核心交锋博弈约 {c} 字 → 结果兑现与钩子约 {h} 字"),
    "脑洞发育": (0.15, 0.65, 0.20, "引出脑洞/词条契机约 {p} 字 → 演化推演与奇观/吐槽反馈约 {c} 字 → 收益落袋与新悬念约 {h} 字"),
    "奇观探索": (0.20, 0.55, 0.25, "切入未知空间/规则约 {p} 字 → 奇观展现与步步试探约 {c} 字 → 异变揭晓与悬念钩子约 {h} 字"),
    "群像日常": (0.25, 0.50, 0.25, "生活/互动起手约 {p} 字 → 性格碰撞与潜台词/损友互怼约 {c} 字 → 暗流伏笔与下章钩子约 {h} 字"),
}


def detect_chapter_type(chapter_outline: str = "", extra_instruction: str = "", genre: str = "") -> str:
    """Classify a chapter into one of 4 elastic pacing modes (冲突交锋 / 脑洞发育 / 奇观探索 / 群像日常)."""
    blob = f"{chapter_outline}\n{extra_instruction}".lower()
    g = (genre or "").lower()
    if any(k in blob for k in ("日常", "吃饭", "聚会", "闲聊", "休整", "损友", "感情", "互动", "调剂", "拜访", "回村")):
        return "群像日常"
    if any(k in blob for k in ("奇观", "秘境", "遗迹", "副本", "探索", "规则", "怪谈", "禁地", "古墓", "深渊")):
        return "奇观探索"
    if any(k in blob for k in ("脑洞", "变异", "词条", "演化", "福地", "神域", "领地", "种田", "孵化", "面板", "抽卡", "发育", "炼丹", "打造", "合成")):
        return "脑洞发育"
    if any(k in blob for k in ("打脸", "交锋", "决战", "战斗", "厮杀", "追杀", "审判", "反杀", "比试", "退婚", "逼宫", "冲突")):
        return "冲突交锋"
    if any(k in g for k in ("全民", "神域", "神祇", "地仙", "福地", "造化", "领主", "御兽", "种田", "演化")):
        return "脑洞发育"
    return "冲突交锋"


def parse_style_fingerprint(raw: str) -> Dict[str, str]:
    scenes: Dict[str, str] = {k: "" for k in STYLE_SCENE_KEYS}
    text = (raw or "").strip()
    if not text:
        return scenes
    if text.startswith("{"):
        try:
            obj = json.loads(text)
            if isinstance(obj, dict):
                src = obj.get("scenes") if isinstance(obj.get("scenes"), dict) else obj
                matched = False
                for k in STYLE_SCENE_KEYS:
                    if k in src and isinstance(src[k], str):
                        scenes[k] = src[k]
                        matched = True
                if matched:
                    return scenes
        except Exception:
            pass
    scenes["global"] = raw
    return scenes


def serialize_style_fingerprint(scenes: Dict[str, str]) -> str:
    clean = {k: (scenes.get(k) or "").strip() for k in STYLE_SCENE_KEYS}
    if all(not v for k, v in clean.items() if k != "global"):
        return clean["global"]
    return json.dumps({"__scene_styles__": True, "scenes": clean}, ensure_ascii=False, indent=2)


def parse_multi_scene_extraction(raw: str) -> Dict[str, str]:
    scenes = {k: "" for k in STYLE_SCENE_KEYS}
    pattern = re.compile(r"##\s*\[SCENE:(global|battle|dialogue|thrill|daily|suspense|scene)\][^\n]*\n", re.IGNORECASE)
    matches = list(pattern.finditer(raw or ""))
    if not matches:
        scenes["global"] = (raw or "").strip()
        return scenes
    for idx, m in enumerate(matches):
        key = m.group(1).lower()
        start = m.end()
        end = matches[idx + 1].start() if idx + 1 < len(matches) else len(raw)
        if key in scenes:
            scenes[key] = raw[start:end].strip()
    return scenes


def infer_style_scene(reference_focus: str = "", hint_text: str = "") -> str:
    t = (hint_text or "").lower()
    if any(w in t for w in ["战斗", "打斗", "厮杀", "交手", "出剑", "拳", "斩", "杀招", "围攻", "突破反杀"]):
        return "battle"
    if any(w in t for w in ["打脸", "装逼", "震惊", "拍卖", "比试", "大比", "揭晓", "碾压", "逆袭"]):
        return "thrill"
    if any(w in t for w in ["诡异", "悬疑", "线索", "试探", "潜入", "暗查", "密室", "怪谈", "压迫"]):
        return "suspense"
    if any(w in t for w in ["日常", "种田", "修炼", "炼丹", "交易", "市井", "闲聊", "复盘", "过渡"]):
        return "daily"
    if any(w in t for w in ["环境", "风景", "建筑", "地貌", "氛围", "空间", "描写"]):
        return "scene"
    if any(w in t for w in ["对话", "谈判", "争执", "嘴炮", "质问", "议事"]) or reference_focus == "dialogue_tension":
        return "dialogue"
    if reference_focus == "plot_thrill":
        return "thrill"
    return "global"


def split_style_fingerprint_blocks(
    raw: str,
    style_scene: str = "auto",
    reference_focus: str = "",
    hint_text: str = "",
) -> Tuple[str, str]:
    """Split style fingerprint into (static_global_block, dynamic_scene_block) for Prompt Prefix Caching."""
    if not (raw or "").strip():
        return "", ""
    scenes = parse_style_fingerprint(raw)
    global_block = (
        f"【全局基础文风与个人禁忌（必须严格执行）】\n{scenes['global'].strip()[:1400]}"
        if scenes.get("global", "").strip()
        else ""
    )
    target = style_scene or "auto"
    if target == "auto":
        target = infer_style_scene(reference_focus, hint_text)
    scene_block = ""
    if target != "global" and target in scenes and scenes[target].strip():
        label = next((x["label"] for x in STYLE_SCENE_META if x["key"] == target), target)
        scene_block = f"【当前场景专属文风约束：{label}（优先严格贴合）】\n{scenes[target].strip()[:1200]}"
    return global_block, scene_block


def resolve_style_fingerprint_for_scene(
    raw: str,
    style_scene: str = "auto",
    reference_focus: str = "",
    hint_text: str = "",
) -> str:
    global_block, scene_block = split_style_fingerprint_blocks(
        raw,
        style_scene=style_scene,
        reference_focus=reference_focus,
        hint_text=hint_text,
    )
    return "\n\n".join(b for b in (global_block, scene_block) if b)


def slice_block_aligned_tail(
    text: str,
    *,
    min_keep: int = 1200,
    max_keep: int = 2000,
) -> str:
    """Block-aligned sliding tail window that pins the left anchor across incremental appends.

    Instead of shifting `text[-N:]` on every single character appended (which invalidates the entire
    KV prefix cache for the draft), the start offset only advances in fixed blocks of
    `step = max_keep - min_keep`. While `len(text)` grows within the same block window, the leading
    prefix of the returned slice stays 100% byte-identical.
    """
    if not text:
        return ""
    eff_max = max(200, int(max_keep))
    eff_min = max(100, min(int(min_keep), eff_max - 100)) if eff_max > 200 else max(50, eff_max // 2)
    step = max(100, eff_max - eff_min)
    n = len(text)
    if n <= eff_max:
        return text
    base_start = ((n - eff_min) // step) * step
    start = base_start
    # Deterministic newline snap using ONLY chars within [base_start, base_start + 48),
    # which never changes as text grows at the end.
    nl = text.find("\n", base_start, min(n, base_start + 48))
    if nl != -1 and (nl + 1) < n and (n - (nl + 1)) >= int(eff_min * 0.8):
        start = nl + 1
    return text[start:]


_SHARED_DE_AI: Dict[str, Any] = _SHARED_RULES.get("de_ai") if isinstance(_SHARED_RULES.get("de_ai"), dict) else {}

# P1-5: 软化副词走独立密度阈值；对话引号内的台词不参与此统计。
SOFTENING_ADVERB_PATTERN = str(_SHARED_DE_AI.get("softening_adverb_pattern") or r"微微|缓缓|不由得|不禁|顿时|仿佛|赫然|极其")
SOFTENING_ADVERB_TIP = str(_SHARED_DE_AI.get("softening_adverb_tip") or "软化副词过量：检查是否可删去直接写动词（每1000字≤2.5次不计罚）")
NOT_BUT_PATTERN = str(_SHARED_DE_AI.get("not_but_pattern") or r"不是.{1,15}而是")
DIALOGUE_QUOTE_RE = re.compile(r"“[^”]*”|「[^」]*」|『[^』]*』|\"[^\"]*\"")
UPSTREAM_PLANNING_RULES: Dict[str, Any] = _SHARED_DE_AI.get("upstream_planning_rules") if isinstance(_SHARED_DE_AI.get("upstream_planning_rules"), dict) else {}
PROSE_NATURALNESS_RULES: Dict[str, Any] = _SHARED_DE_AI.get("prose_naturalness_rules") if isinstance(_SHARED_DE_AI.get("prose_naturalness_rules"), dict) else {}
_DEFAULT_ANTI_STIFF_PROSE = "描写与修辞克制：相邻2~3句或2~3段内严禁连续使用比喻、明喻或夸张修辞（每3段最多留1处关键比喻，默认直白白话与具体动作）；严禁生硬通感或无法在脑海直接成画的抽象比喻；删去无具体画面的抽象强形容词叠词与过细量词；减少“不是……而是/不是……是”等关联词复读；非系统面板禁罗列大段参数清单，关键信息融入人物动作与对话；同级铺垫用一略一详合并，忌短句排比重复（群众呼喊/弹幕除外）。"
_DEFAULT_DIALOGUE_GROUNDING = "对话防剧本念白：面对面问答忌连续多段一句一段“光秃秃念台词”，须适时穿插动作、神态或场景细节立住身份与试探张力，合并“嗯、啊、是吗、然后呢”等纯过渡水词（短信、电话、弹幕、论坛留言、围观议论与念信场景除外）。"
_DEFAULT_FORMATTING_HYGIENE = "排版与标点底线：慎用破折号“——”（仅用于补充说明或语气突转，普通停顿改逗号句号）；对话加全角双引号且“某某说”贴住台词，换人说话必另起段；句读全用中文全角标点，不夹空格、不用△★♥等装饰符号；忌几百字长段与三五字碎段（面板除外），严禁一句未完随意回车乱分行或截断半句强行分章，分隔线全章统一。"
_ANTI_STIFF_RULE = str(PROSE_NATURALNESS_RULES.get("anti_stiff_prose") or _DEFAULT_ANTI_STIFF_PROSE)
_DIALOGUE_GROUNDING_RULE = str(PROSE_NATURALNESS_RULES.get("dialogue_grounding") or _DEFAULT_DIALOGUE_GROUNDING)
_FORMATTING_HYGIENE_RULE = str(PROSE_NATURALNESS_RULES.get("formatting_hygiene") or _DEFAULT_FORMATTING_HYGIENE)
_PACING_BUDGET_MODES: Dict[str, str] = UPSTREAM_PLANNING_RULES.get("pacing_budget_modes") if isinstance(UPSTREAM_PLANNING_RULES.get("pacing_budget_modes"), dict) else {}
QUANT_CLUTTER_RE = re.compile(r"(?:[零一二两三四五六七八九十百千半\d]+(?:\.\d+)?(?:个点|根|层|道|遍|秒|分|下|截|手件))|零点[一-九]|0\.\d+")
SYSTEM_PANEL_LINE_RE = re.compile(r"(?:^【.*[:：]|[:：].*%)")
ADJACENT_DUP_RE = re.compile(r"([\u4e00-\u9fff]{2})\1")
_LEGIT_ABAB_WORDS = {"黑红","火红","雪白","金黄","漆黑","冰凉","滚烫","通红","惨白","干爽","亮堂","碧绿","湛蓝","乌黑","粉红","笔直","锃亮","滚圆","哗啦","滴答","叮当","咔嚓","轰隆","扑通","嘀嗒"}
_TRAILING_PARTICLE_RE = re.compile(r"[啊吧呢嘛呀哦嗯啦咯哈嘿唉哎][。！？…”~]*$")
_SIMILE_STACK_RE = re.compile(r"(?:好像|仿佛|宛如|犹如|好似|好比|恰似|(?<![好图塑偶头人录声石像不非])像(?!素|片|机|样|貌))")
_MICRO_PRECISION_EXPR_RE = re.compile(r"\d+(?:\.\d+)?\s*(?:mm|cm|毫米|厘米|微米|度|°)(?:的|之)?(?:微笑|笑意|弧度|嘴角|眉梢|距离|缝隙)")
_FIXED_TEMPLATE_CONJ_RE = re.compile(r"(?:不是[^。！？\n]{1,25}?而是|不是[^。！？\n]{1,20}?(?<!而)是|并非[^。！？\n]{1,25}?而是|不仅[^。！？\n]{1,25}?而且|不但[^。！？\n]{1,25}?而且|虽然[^。！？\n]{1,25}?但是|一方面[^。！？\n]{1,25}?另一方面)")
_FIGURATIVE_MARKER_RE = re.compile(
    r"(?:仿佛|如同|好似|宛如|犹如|恰似|好比|似的"
    r"|得能(?:照见|拧出|掐出|滴出|渗出)|得像"
    r"|如(?:墨|水|刀|火|冰|铁|霜|雷|电|风|潮|织|昼|漆|注|麻|烟|雾|玉|血)"
    r"|(?<![好图塑偶头人录声石雕肖神画不非佛铜木泥铁玉蜡])像(?!素|片|机|样|貌|话)"
    r"|(?<!不)(?<!很)一般(?=[地，。！？；：]|$)(?!人|说|情况|而言|都|会|不|只|没|也|就))"
)
_TRAD_CUN_RE = re.compile(r"[一二三四五六七八九十两半]寸")
_CLUSTERED_PUNCT_RE = re.compile(r"[，。；：、]{2,}|[，；：、][！？]|[！？][，；：、]|[！？]{3,}")
_IS_IS_REPEAT_RE = re.compile(r"(?<![不还只就也总可若要真倒凡却仍但])是[^。！？，；：\n]{1,12}是")
_NOT_IS_PLAIN_RE = re.compile(r"不是[^。！？\n]{1,15}?(?<!而)是")
_PURE_SHORT_DIALOGUE_RE = re.compile(r"^(?:[\u4e00-\u9fffA-Za-z0-9]{1,5}[说道问喊答叫笑冷哼]?[：:∶])?[“「][^”」]{1,30}[”」]$")
_EXEMPT_CHAT_PANEL_RE = re.compile(r"(?:系统|面板|属性|任务|技能|词条|状态|结算|弹幕|评论|论坛|聊天|微信|短信|电话|群聊|屏幕)")
_KV_LIST_LINE_RE = re.compile(r"^[^“”「」\"'。！？，,]{1,16}[：:]\s*(?![“「])\S+")
_EN_PUNCT_IN_ZH_RE = re.compile(r"(?<=[\u4e00-\u9fff])[,\.!?;:\(\)\"']|[,\.!?;:\(\)\"'](?=[\u4e00-\u9fff])")
_INNER_ZH_SPACE_RE = re.compile(r"(?<=[\u4e00-\u9fff，。！？；：、“”‘’（）])[^\S\r\n]+(?=[\u4e00-\u9fff，。！？；：、“”‘’（）])")
_UNQUOTED_DIALOGUE_CUE_RE = re.compile(r"(?:(?:说道|问道|喊道|喝道|骂道|答道)[：:∶]?(?![\s]*[“「])(?![，。！？\s]*$)(?![，。！？])[^，。！？\n“「]{1,12}|(?:低声|小声|冷声|大声|轻声|笑着|冷笑着)说(?![了着完过出得起去来道])[：:∶]?(?![\s]*[“「])(?![，。！？\s]*$)(?![，。！？])[^，。！？\n“「]{1,12}|说[：:](?![\s]*[“「]|$))")
_BROKEN_LINE_END_RE = re.compile(r"[，,、]$")
_DIVIDER_STYLE_RE = re.compile(r"^(?:[-*_~=—·•]{3,}|…{2,}|……+)$")

_DEFAULT_POSITIVE_CRAFT_EXAMPLES = [
    (
        "禁止（拖沓套壳）：堆砌套壳神态、重复心理播报、无因果作用的微观测量动作或无意义精密小数，拖慢场景推进。",
        "效仿（推进流畅）：直入当下冲突与人物诉求，用干脆利落的动作与带潜台词的台词推动局面变化，让对方反应直接承接下一拍。",
    ),
    (
        "拖沓套壳（禁止）：重复描写震惊、压抑、冷笑等空泛反应，再用无因果的微小视线或姿态动作拖慢节奏。",
        "推进流畅（效仿）：开场直接抛出压迫方与主角的即时对立，省去铺垫，让主角用一句亮明立场或反客为主的短台词直接接住冲突。",
    ),
    (
        "拖沓套壳（禁止）：反复用“浑身发抖”“内心愤怒”“思绪万千”等标签播报情绪，却迟迟不落到决策与行动。",
        "推进流畅（效仿）：略去重复心理描写，直接用一次不可逆的果断动作和一条改变当前局面的指令，把情绪落进结果。",
    ),
    (
        "拖沓套壳（禁止）：堆砌模糊气氛词与漫长预感描写，事件迟迟不触发，导致紧张感悬空。",
        "推进流畅（效仿）：用明确的时间或环境信号直接触发外部逼近，让主角同步完成应对准备，使危机立刻进入交锋。",
    ),
]
_raw_examples = _SHARED_RULES.get("positive_craft_examples")
POSITIVE_CRAFT_EXAMPLES: List[Tuple[str, str]] = (
    [(str(pair[0]), str(pair[1])) for pair in _raw_examples if isinstance(pair, list) and len(pair) >= 2]
    if isinstance(_raw_examples, list) and _raw_examples
    else list(_DEFAULT_POSITIVE_CRAFT_EXAMPLES)
)

_DEFAULT_TRACK_CRAFT_EXAMPLES: Dict[str, Tuple[str, str]] = {
    "brainhole_farming": (
        "僵硬冷面（禁止）：用冷漠播报腔记录设定运转，或塞入无意义精密数值与套壳神态，抹平题材本身的趣味与反差。",
        "脑洞人味（效仿）：从异常规则或超预期结果引发真实吐槽与反差感，迅速落到主角顺势利用规则做出下一步决策的轻快推进。",
    ),
    "upgrade_thrill": (
        "干瘪播报（禁止）：用同质化的情绪标签与围观惊呼代替交锋过程，只喊声势浩大却看不出招式与局势的递进。",
        "热血张力（效仿）：让冲突压力层层加码，兼顾主角付出代价时的真实体悟与短促有力的情绪爆发，推动高潮收束于干净利落的破局动作。",
    ),
}
_raw_track_examples = _SHARED_RULES.get("track_craft_examples")
TRACK_CRAFT_EXAMPLES: Dict[str, Tuple[str, str]] = dict(_DEFAULT_TRACK_CRAFT_EXAMPLES)
if isinstance(_raw_track_examples, dict):
    for _tk, _tv in _raw_track_examples.items():
        if isinstance(_tv, list) and len(_tv) >= 2:
            TRACK_CRAFT_EXAMPLES[str(_tk)] = (str(_tv[0]), str(_tv[1]))

_BOUNDARY_FUNC_CHARS = set("的了是在我你他她它这那就也都还又把被给对和与或而但且很太真最不没有个上下里中外来去到向从以为着过呢吧吗啊呀哦嗯嘛呗啦地得")

_DEFAULT_AI_BLACKLIST_PATTERNS = [
    (r"指节.{0,10}(?:发白|泛白|发青)", "高频AI词冠军：建议改为具体握持力度/青筋/器物反馈"),
    (NOT_BUT_PATTERN, "高频AI句式亚军：建议拆成干脆的短句或直接陈述"),
    (r"并非.{1,15}而是", "高频AI句式：建议拆成直接动作或判断"),
    (r"他顿了顿|她顿了顿", "高频AI词季军：建议改为具体动作（端茶/抬眼/停步）"),
    (r"眼中闪过一丝|眸中闪过一丝", "套壳神态：建议写具体视线移动或微表情"),
    (r"嘴角微微上扬|嘴角微扬|勾起一抹冷笑", "套壳神态：建议改为人物专属笑法或动作"),
    (r"空气仿佛.{0,8}凝固|气氛瞬间压抑|空气.{0,4}凝滞", "万能环境模板：建议改为声音消失/风声/器物细节"),
    (r"倒吸一口凉气|全场哗然", "工具人反应模板：建议写具体配角的动作与台词"),
    (r"就在这时|下一刻|与此同时|话音刚落|殊不知", "过渡副词成瘾：建议用声音打断或物件变化转场"),
    (SOFTENING_ADVERB_PATTERN, SOFTENING_ADVERB_TIP),
    (r"眼神微眯|双眼微眯|声音低沉|语气平静|毫无波澜", "面瘫套壳描写：建议用具体手部动作、停顿或环境声替代"),
    (r"心中掀起惊涛骇浪|脑海轰然一震|如遭雷击", "廉价震惊模板：建议写具体呼吸停滞/手抖/器物掉落"),
    (r"(?:缓缓)?吐出一口浊气|深吸一口气|深吸了一口气", "高频过渡废话：直接切入下一个动作或台词"),
    (r"脸色铁青|面色阴沉如水|瞳孔骤缩", "陈旧反应词：建议替换为下颌绷紧/脚步后撤/抬眼等具体反应"),
    (r"像一把钝刀|如同实质|仿佛某种无形的|像在看一个死人|空气中弥漫着", "新型AI比喻模板：删去抽象比喻，直接写具体动作或感官声响"),
    (r"没有[^。！？\n]{1,6}。没有[^。！？\n]{1,6}。只有", "伪深沉三连短句排比：合并为自然流畅的动作或对话句"),
    (r"一丝不易察觉|某种难以名状|一种诡异的默契", "抽象修饰起手式：直接写具体的视线、手势或停顿"),
    (r"搓了搓手指|搓着?手指", "高频AI微动作套话：一般人物勿强加习惯性手部小动作，直接用台词或剧情推进替代"),
    (r"无边.{0,6}(?:疑惑|震惊|恐惧|怒意|杀意)|极致.{0,6}(?:震惊|愤怒|冷意|压抑)|深入骨髓.{0,6}(?:恐惧|寒意|绝望|不可思议)|瞬间淹没.{0,8}思绪", "描写用力过猛（抽象叠词）：删去堆砌的抽象形容词，改为具体生理反应或动作"),
    (r"[△▲▼▽★☆♥♡♛♕√✔✕✖✦✧※]", "排版符号滥用：正文中严禁使用非常规装饰符号，改用文字与常规中文标点"),
    (r"继续加油吧|继续加油！|做出贡献|证明自己的价值|用实际行动证明|不辜负.{0,6}期望", "AI职场动员/说教口号：修仙/末世/利益博弈中人物绝不喊现代正能量口号，改用具体利益筹码或压迫对白"),
    (r"带着几分|带着一丝|声音中带|语气中带|微微一笑|点了点头|发出淡淡|继续加油", "高频套壳副词修饰：删去“带着几分/语气中带着”，直接写人物说话内容或具体小动作"),
    (r"敲击?着?桌面|敲桌面|舔指尖|摸下巴", "高频AI微动作套话：一般人物勿强加敲桌面、舔指尖、摸下巴等习惯性小动作，直接用台词或剧情推进替代"),
    (r"眼神微动|眸光微动", "高频AI套壳神态：建议改写为具体视线落点或动作变化"),
    (r"扯出一个.{0,6}弧度", "高频AI套壳笑意：删去“扯出弧度”，直接写具体表情或开口台词"),
    (r"(?:未|不)松半寸|(?:偏|退|进|挪|移|前踏|推远)了?[一二三四五六七八九十两半]寸", "微距量词凑字：删去“半寸/三寸”等微小距离描写，改用自然直白表达"),
]
_raw_bl = _SHARED_DE_AI.get("blacklist_patterns")
AI_BLACKLIST_PATTERNS: List[Tuple[str, str]] = (
    [(str(pair[0]), str(pair[1])) for pair in _raw_bl if isinstance(pair, list) and len(pair) >= 2]
    if isinstance(_raw_bl, list) and _raw_bl
    else list(_DEFAULT_AI_BLACKLIST_PATTERNS)
)

_DEFAULT_ENDING_CLICHES = [
    r"这只是开始",
    r"全新的篇章",
    r"命运的齿轮",
    r"他知道.{0,15}才刚刚开始",
    r"或许这就是",
    r"那一刻.{0,8}突然明白",
    r"只是第一步|还有很长的路要走|留下一份.{0,6}与信心|决心不断成长|成为.{0,6}不可或缺",
]
_raw_ec = _SHARED_DE_AI.get("ending_cliches")
ENDING_CLICHES: List[str] = (
    [str(x) for x in _raw_ec if str(x).strip()]
    if isinstance(_raw_ec, list) and _raw_ec
    else list(_DEFAULT_ENDING_CLICHES)
)

_DEFAULT_PSYCH_TELL_PATTERNS = [
    (r"心中暗想|心里暗道|心中暗道|内心暗自|暗自思忖", "心理直述过重：改为动作、停顿或具体反应"),
    (r"感到一阵.{1,8}(愤怒|绝望|恐惧|寒意|窒息|屈辱|震惊|不安)", "抽象情绪播报：把情绪转化为呼吸/肌肉/器物反馈"),
    (r"内心(无比|极其|十分)(激动|震撼|愤怒|冰冷|复杂|平静)", "抽象情绪标签：删去情绪词直接写动作细节"),
    (r"情绪复杂|思绪万千|百感交集|五味杂陈", "空洞心理套话：改为具体视线落点或下意识动作"),
    (r"心中涌起一股|心底泛起一丝|一股难以言喻", "高频AI心理起手式：改为生理反应或环境反衬"),
]
_raw_pt = _SHARED_DE_AI.get("psych_tell_patterns")
PSYCH_TELL_PATTERNS: List[Tuple[str, str]] = (
    [(str(pair[0]), str(pair[1])) for pair in _raw_pt if isinstance(pair, list) and len(pair) >= 2]
    if isinstance(_raw_pt, list) and _raw_pt
    else list(_DEFAULT_PSYCH_TELL_PATTERNS)
)

_DEFAULT_OVERUSED_STOP_PHRASES = {
    "没有", "不是", "已经", "一个", "自己", "这个", "那个", "什么", "怎么", "他们",
    "我们", "可以", "因为", "所以", "但是", "不过", "只是", "看着", "说道", "这时候",
    "不知道", "忍不住", "一下子", "这一刻", "一瞬间", "看起来", "好像是", "并没有",
}
_raw_stops = _SHARED_DE_AI.get("overused_stop_phrases")
OVERUSED_STOP_PHRASES = (
    {str(x) for x in _raw_stops if str(x).strip()}
    if isinstance(_raw_stops, list) and _raw_stops
    else set(_DEFAULT_OVERUSED_STOP_PHRASES)
)

# Scene-adaptive LLM sampling & repetition-penalty presets (loaded from shared/engine_rules.json SSOT)
_DEFAULT_SCENE_SAMPLING_PROFILES: Dict[str, Dict[str, float]] = {
    "battle": {"temperature": 0.72, "frequency_penalty": 0.35, "presence_penalty": 0.25},
    "dialogue": {"temperature": 0.82, "frequency_penalty": 0.30, "presence_penalty": 0.25},
    "thrill": {"temperature": 0.78, "frequency_penalty": 0.32, "presence_penalty": 0.20},
    "suspense": {"temperature": 0.68, "frequency_penalty": 0.28, "presence_penalty": 0.20},
    "daily": {"temperature": 0.80, "frequency_penalty": 0.25, "presence_penalty": 0.18},
    "scene": {"temperature": 0.76, "frequency_penalty": 0.35, "presence_penalty": 0.25},
    "global": {"temperature": 0.76, "frequency_penalty": 0.28, "presence_penalty": 0.20},
}
_raw_sampling = _SHARED_RULES.get("scene_sampling_profiles")
SCENE_SAMPLING_PROFILES: Dict[str, Dict[str, float]] = dict(_DEFAULT_SCENE_SAMPLING_PROFILES)
if isinstance(_raw_sampling, dict):
    for _sk, _sv in _raw_sampling.items():
        if isinstance(_sv, dict):
            SCENE_SAMPLING_PROFILES[str(_sk)] = {
                "temperature": float(_sv.get("temperature", 0.76)),
                "frequency_penalty": float(_sv.get("frequency_penalty", 0.28)),
                "presence_penalty": float(_sv.get("presence_penalty", 0.20)),
            }


_LOCAL_QWEN_CFG = _SHARED_RULES.get("local_qwen_sampling_profiles") if isinstance(_SHARED_RULES.get("local_qwen_sampling_profiles"), dict) else {}
_LOCAL_QWEN_PROFILES = _LOCAL_QWEN_CFG.get("profiles") if isinstance(_LOCAL_QWEN_CFG.get("profiles"), dict) else {}


def get_scene_sampling_params(scene_type: str = "global", is_local: bool = False) -> Dict[str, float]:
    key = (scene_type or "global").strip().lower()
    if is_local and _LOCAL_QWEN_PROFILES:
        task = "dialogue" if key == "dialogue" else ("polish" if key in ("polish", "rewrite", "expand") else "prose")
        prof = _LOCAL_QWEN_PROFILES.get(task) or _LOCAL_QWEN_PROFILES.get("prose") or {}
        if isinstance(prof, dict):
            return {"temperature": float(prof.get("temperature", 0.9)), "top_p": float(prof.get("top_p", 0.95)), "frequency_penalty": 0.0, "presence_penalty": float(prof.get("presence_penalty", 0.4)), "repeat_penalty": float(prof.get("repeat_penalty", 1.08))}
    return dict(SCENE_SAMPLING_PROFILES.get(key, SCENE_SAMPLING_PROFILES["global"]))


def extract_overused_phrases_local(
    text: str,
    min_count: int = 3,
    ignore_terms: Optional[Any] = None,
) -> List[str]:
    """Zero-cost local detector for overused 3-4 char action/cliché phrases, excluding entity names & boundary fragments."""
    if not text or len(text) < 120:
        return []
    stop_phrases = OVERUSED_STOP_PHRASES
    ign_set = {
        str(x).strip()
        for x in (ignore_terms or [])
        if str(x).strip() and len(str(x).strip()) >= 2
    }
    compact_len = len(re.sub(r"\s+", "", text))
    # Dynamic threshold scaling: longer chapters allow higher natural repetition before flagging
    dyn_min = max(min_count, int(round(compact_len / 550))) if compact_len >= 1600 else min_count
    counts: Dict[str, int] = {}
    for run in re.findall(r"[\u4e00-\u9fff]{3,}", text):
        rlen = len(run)
        for n in (3, 4):
            if rlen < n:
                continue
            for i in range(0, rlen - n + 1):
                seg = run[i : i + n]
                if seg in stop_phrases:
                    continue
                if seg[0] in _BOUNDARY_FUNC_CHARS or seg[-1] in _BOUNDARY_FUNC_CHARS:
                    continue
                if ign_set and any((it in seg or seg in it) for it in ign_set):
                    continue
                counts[seg] = counts.get(seg, 0) + 1
    repeated = [(cnt, len(p), p) for p, cnt in counts.items() if cnt >= dyn_min]
    repeated.sort(key=lambda x: (-x[0], -x[1], x[2]))
    def _overlaps_window(a: str, b: str, min_k: int = 2) -> bool:
        if a in b or b in a:
            return True
        max_k = min(len(a), len(b)) - 1
        for k in range(max_k, min_k - 1, -1):
            if a[-k:] == b[:k] or b[-k:] == a[:k]:
                return True
        return False

    chosen: List[str] = []
    suppressed: List[str] = []
    for _cnt, _ln, phrase in repeated:
        if any(_overlaps_window(phrase, c) for c in chosen) or any(_overlaps_window(phrase, s) for s in suppressed):
            suppressed.append(phrase)
            continue
        chosen.append(phrase)
        if len(chosen) >= 8:
            break
    return chosen


def run_de_ai_check(
    text: str,
    platform_style: str = "qidian_classic",
    ignore_terms: Optional[Any] = None,
    world_bible: Optional[str] = None,
) -> Dict[str, Any]:
    lines = text.splitlines()
    total_chars = len(re.sub(r"\s+", "", text))
    non_empty_lines = [(idx, l.strip()) for idx, l in enumerate(lines, start=1) if l.strip()]
    non_empty_paras = len(non_empty_lines)
    # P1-5: 对话引号内的台词不参与心理直述与副词密度统计，避免台词中的情绪表达被误判为叙述套壳。
    narration_lines = [DIALOGUE_QUOTE_RE.sub("", line) for line in lines]

    blacklist_hits: List[Dict[str, Any]] = []
    psych_tell_hits: List[Dict[str, Any]] = []
    for idx, line in enumerate(lines, start=1):
        narr_line = narration_lines[idx - 1]
        for pattern, tip in AI_BLACKLIST_PATTERNS:
            if pattern == SOFTENING_ADVERB_PATTERN:
                continue  # 软化副词改走下方按千字的密度阈值
            if pattern == NOT_BUT_PATTERN:
                # 同一句内出现 >=2 次才算命中，减少合法“不是A而是B”句式的误杀
                clauses = [s for s in re.split(r"[。！？；;\n]+", line) if len(re.findall(pattern, s)) >= 2]
                if clauses:
                    clause_matches = re.findall(pattern, clauses[0])
                    blacklist_hits.append(
                        {
                            "line": idx,
                            "match": clause_matches[0] if clause_matches else pattern,
                            "count": sum(len(re.findall(pattern, s)) for s in clauses),
                            "tip": tip,
                            "snippet": line.strip()[:80],
                        }
                    )
                continue
            matches = re.findall(pattern, line)
            if matches:
                blacklist_hits.append(
                    {
                        "line": idx,
                        "match": matches[0],
                        "count": len(matches),
                        "tip": tip,
                        "snippet": line.strip()[:80],
                    }
                )
        for sent in re.split(r"[。！？；\n]+", narr_line):
            st = sent.strip()
            if not st:
                continue
            if len(st) <= 90:
                sim_matches = list(_SIMILE_STACK_RE.finditer(st))
                if len(sim_matches) >= 2 and (sim_matches[-1].start() - sim_matches[0].end()) >= 2:
                    blacklist_hits.append(
                        {
                            "line": idx,
                            "match": "比喻叠用",
                            "count": 1,
                            "tip": "同句连续出现多个比喻词：只保留最准、最贴切的一个，其余删掉",
                            "snippet": st[:80],
                        }
                    )
            m_prec = _MICRO_PRECISION_EXPR_RE.search(st)
            if m_prec:
                blacklist_hits.append(
                    {
                        "line": idx,
                        "match": m_prec.group(0),
                        "count": 1,
                        "tip": "描写用力过猛（过细量词）：改为读者能直观想象的画面或神态反应",
                        "snippet": st[:80],
                    }
                )
        for pattern, tip in PSYCH_TELL_PATTERNS:
            matches = re.findall(pattern, narr_line)
            if matches:
                m_obj = re.search(pattern, narr_line)
                exact_match = m_obj.group(0) if m_obj else str(matches[0])
                psych_tell_hits.append(
                    {
                        "line": idx,
                        "match": exact_match,
                        "count": len(matches),
                        "tip": tip,
                        "snippet": line.strip()[:80],
                    }
                )

    # P1-5 / v4.1: 软化副词放宽至每 1000 字允许 <=2.5 次（短拍至少给 2 次余量），仅超出部分按次扣分。
    softening_matches: List[Tuple[int, str]] = []
    for idx, narr_line in enumerate(narration_lines, start=1):
        for m in re.findall(SOFTENING_ADVERB_PATTERN, narr_line):
            softening_matches.append((idx, m))
    adverb_allowance = max(2, int(total_chars * 2.5 / 1000))
    excess_adverbs = softening_matches[adverb_allowance:]
    if excess_adverbs:
        excess_line = excess_adverbs[0][0]
        blacklist_hits.append(
            {
                "line": excess_line,
                "match": excess_adverbs[0][1],
                "count": len(excess_adverbs),
                "tip": SOFTENING_ADVERB_TIP,
                "snippet": lines[excess_line - 1].strip()[:80],
            }
        )

    fast_mobile = platform_style in ("fanqie_fast", "feilu_cool", "urban_brainhole")
    long_para_limit = 150 if fast_mobile else 220
    long_paragraphs: List[Dict[str, Any]] = []
    for idx, stripped in non_empty_lines:
        if len(stripped) > long_para_limit and not stripped.startswith("#"):
            long_paragraphs.append(
                {
                    "line": idx,
                    "length": len(stripped),
                    "snippet": stripped[:80] + "...",
                }
            )

    # Structural Check 1: Consecutive paragraphs starting with the same subject/pronoun (>=3 in a row)
    consecutive_subject_runs: List[Dict[str, Any]] = []
    prev_lead = ""
    run_start_line = 0
    run_len = 0
    for idx, stripped in non_empty_lines:
        if stripped.startswith(("“", "「", "#", "-", "*")):
            lead = ""
        else:
            m_lead = re.match(r"^(他|她|它|[\u4e00-\u9fff]{2,3})(?=[，。、的把将被在向从往又却只已正刚缓微抬低转看望笑冷沉])", stripped)
            lead = m_lead.group(1) if m_lead else ""
        if lead and lead == prev_lead:
            run_len += 1
        else:
            if run_len >= 3 and prev_lead:
                consecutive_subject_runs.append(
                    {"start_line": run_start_line, "subject": prev_lead, "count": run_len}
                )
            prev_lead = lead
            run_start_line = idx
            run_len = 1 if lead else 0
    if run_len >= 3 and prev_lead:
        consecutive_subject_runs.append(
            {"start_line": run_start_line, "subject": prev_lead, "count": run_len}
        )

    # Structural Check 2: Stylometric burstiness & rhythm metrics
    sentences = [s.strip() for s in re.split(r"[。！？…\n]+", text) if len(s.strip()) > 1]
    sent_lens = [len(s) for s in sentences]
    avg_sentence_len = round(sum(sent_lens) / max(1, len(sent_lens)), 1)
    if len(sent_lens) >= 2:
        variance = sum((x - avg_sentence_len) ** 2 for x in sent_lens) / len(sent_lens)
        sentence_len_std = round(math.sqrt(variance), 1)
    else:
        sentence_len_std = 0.0

    short_paras = sum(1 for _, p in non_empty_lines if len(p) <= 60)
    short_para_ratio = round(short_paras / max(1, non_empty_paras), 3)
    quoted_chars = sum(len(m) for m in re.findall(r"[“「]([^”」]*)[”」]", text))
    dialogue_ratio = round(min(1.0, quoted_chars / max(1, total_chars)), 3)

    # Structural Check 3: Overused phrase echoes (entity-aware, no proper-noun false positives)
    repeated_phrases = extract_overused_phrases_local(text, min_count=3, ignore_terms=ignore_terms)

    structural_warnings: List[str] = []
    if len(sent_lens) >= 8 and sentence_len_std < 4.5:
        structural_warnings.append(
            f"句长过于均匀（均长 {avg_sentence_len} 字，标准差仅 {sentence_len_std}），缺乏短句爆破与长短错落"
        )
    if consecutive_subject_runs:
        for run in consecutive_subject_runs[:3]:
            structural_warnings.append(
                f"第 {run['start_line']} 行起连续 {run['count']} 段均以「{run['subject']}」开头，存在排比机器感"
            )
    if repeated_phrases:
        structural_warnings.append(
            f"高频复读提示（非实体词，供参考）：{'、'.join(repeated_phrases[:5])}"
        )
    # Structural Check 3b: Intra-chapter verbatim/near-duplicate long sentence or paragraph loop
    seen_norm_blocks: Dict[str, int] = {}
    dup_block_count = 0
    for _ln_idx, _stripped in non_empty_lines:
        for _cand in re.split(r"[。！？\n]+", _stripped):
            _norm = re.sub(r"[\s，。！？；：、“”‘’（）—…]", "", _cand)
            if len(_norm) >= 18:
                seen_norm_blocks[_norm] = seen_norm_blocks.get(_norm, 0) + 1
    dup_blocks = [k for k, v in seen_norm_blocks.items() if v >= 2]
    if dup_blocks:
        dup_block_count = len(dup_blocks)
        structural_warnings.append(
            f"段落/句子级严重复读（共 {dup_block_count} 处长句或整段重复）：如「{dup_blocks[0][:24]}...」"
        )
    narr_body_lines = [nl for raw_l, nl in zip(lines, narration_lines) if raw_l.strip() and not SYSTEM_PANEL_LINE_RE.search(raw_l.strip())]
    narr_body_text = "\n".join(narr_body_lines)
    _stray_eng = re.findall(r"(?<![a-zA-Z0-9_])[a-z]{3,}(?![a-zA-Z0-9_])", narr_body_text)
    if _stray_eng:
        _eng_uniq = list(dict.fromkeys(_stray_eng))[:5]
        structural_warnings.append(f"混入英文词提示：检测到中文叙述中混入英文单词 {'、'.join(_eng_uniq)}，请改为自然中文")
    narr_body_chars = len(re.sub(r"\s+", "", narr_body_text))
    quant_hits = QUANT_CLUTTER_RE.findall(narr_body_text)
    quant_per_1k = round(len(quant_hits) * 1000 / max(1, narr_body_chars), 1)
    repeated_quants = [k for k, v in Counter(quant_hits).items() if v >= 3]
    quant_penalty = 0
    if narr_body_chars >= 200 and (quant_per_1k > 10.0 or repeated_quants):
        q_parts = []
        if quant_per_1k > 10.0:
            q_parts.append(f"叙述区数字/工艺量词密度偏高（{len(quant_hits)} 处，约 {quant_per_1k}/千字 > 10）")
            quant_penalty += 3
        if repeated_quants:
            q_parts.append(f"同一数字表达重复≥3次：{'、'.join(repeated_quants[:5])}")
            quant_penalty += 2
        structural_warnings.append("量化表达过密提示：" + "；".join(q_parts) + "（无关背景建议改为模糊自然表达）")
    all_quotes = [q.strip("“”「」『』\"") for q in DIALOGUE_QUOTE_RE.findall(text)]
    if len(all_quotes) >= 10:
        particle_cnt = sum(1 for q in all_quotes if _TRAILING_PARTICLE_RE.search(q.strip()))
        p_ratio = particle_cnt / max(1, len(all_quotes))
        if p_ratio < 0.02:
            structural_warnings.append(f"对白略偏冷硬提示：{len(all_quotes)} 处引号对白中句尾语气词仅 {particle_cnt} 处（{round(p_ratio * 100, 1)}%），情绪转折处可自然点缀")
        elif p_ratio > 0.35:
            structural_warnings.append(f"语气词过密提示：{len(all_quotes)} 处引号对白中句尾语气词达 {particle_cnt} 处（{round(p_ratio * 100, 1)}%），多数台词可干净直说")
    dup_typos: List[str] = []
    for m_dup in ADJACENT_DUP_RE.finditer(text):
        w_dup = m_dup.group(1)
        if w_dup not in _LEGIT_ABAB_WORDS and len(set(w_dup)) > 1 and (w_dup * 2) not in dup_typos:
            dup_typos.append(w_dup * 2)
    if dup_typos:
        structural_warnings.append(f"疑似相邻叠词笔误：{'、'.join(dup_typos[:5])}（请人工核对删重）")

    tail_lines = [p for _, p in non_empty_lines][-10:]
    tail_text = "\n".join(tail_lines)
    ending_warnings = [p for p in ENDING_CLICHES if re.search(p, tail_text)]

    anti_stiff_penalty = 0
    if total_chars >= 30 and non_empty_paras >= 2:
        # 1) 固定关联词重复（同章高密度）
        conj_lines: List[int] = []
        for idx, narr_line in enumerate(narration_lines, start=1):
            for _m in _FIXED_TEMPLATE_CONJ_RE.finditer(narr_line):
                conj_lines.append(idx)
        conj_threshold = 3 if total_chars <= 3000 else 5
        if len(conj_lines) >= conj_threshold:
            structural_warnings.append(
                f"固定关联词句式偏密（共 {len(conj_lines)} 处，如第 {', '.join(map(str, conj_lines[:5]))} 行），建议减少“不是…而是/虽然…但是”直接陈述动作"
            )
            anti_stiff_penalty += 3

        # 2) 同结构短句排比 & 连续裸短对话 & 非面板参数清单 & 排版细节扫描
        def _shape_key(s: str) -> str:
            return re.sub(r"[一二三四五六七八九十百千万两0-9]+", "N", s.strip())

        def _is_exempt_ctx(pos: int, txt: str) -> bool:
            if (txt.startswith("【") and txt.endswith("】")) or _EXEMPT_CHAT_PANEL_RE.search(txt):
                return True
            lo = max(0, pos - 4)
            return any(_EXEMPT_CHAT_PANEL_RE.search(non_empty_lines[k][1]) for k in range(lo, pos))

        flagged_subj_lines = {int(r["start_line"]) for r in consecutive_subject_runs}
        kv_run: List[Tuple[int, str]] = []
        dlg_run: List[Tuple[int, str]] = []
        par_run: List[Tuple[int, str]] = []
        frag_run: List[Tuple[int, str]] = []
        kv_warned = False
        dlg_warned = False
        par_warned = False
        frag_warned = False
        broken_wrap_lines: List[int] = []
        en_punct_lines: List[int] = []
        inner_space_lines: List[int] = []
        quote_issue_lines: List[int] = []
        divider_styles: Dict[str, int] = {}
        ascii_ellipsis_lines: List[int] = []
        dash_total = 0
        single_dash_lines: List[int] = []

        for ne_idx, (ln_no, stripped) in enumerate(non_empty_lines):
            raw_ln = lines[ln_no - 1]
            is_heading = stripped.startswith("#") or (len(stripped) <= 40 and bool(re.match(r"^第[零一二三四五六七八九十百千万两0-9]+[章节回卷集篇]\b", stripped)))
            is_divider = bool(_DIVIDER_STYLE_RE.match(stripped))
            is_exempt = _is_exempt_ctx(ne_idx, stripped)

            if is_divider:
                divider_styles[stripped[:3]] = divider_styles.get(stripped[:3], 0) + 1
                kv_run.clear(); dlg_run.clear(); par_run.clear(); frag_run.clear()
                continue
            if is_heading:
                kv_run.clear(); dlg_run.clear(); par_run.clear(); frag_run.clear()
                continue

            # 清单罗列
            if _KV_LIST_LINE_RE.match(stripped) and not is_exempt:
                kv_run.append((ln_no, stripped))
            else:
                if len(kv_run) >= 5 and not kv_warned:
                    structural_warnings.append(
                        f"第 {kv_run[0][0]}~{kv_run[-1][0]} 行出现大段非面板参数/清单罗列，建议只留剧情关键信息并融入动作对话"
                    )
                    anti_stiff_penalty += 4
                    kv_warned = True
                kv_run.clear()

            # 连续裸短对话堆砌（连续>=6句无动作神态穿插且非短信弹幕）
            if _PURE_SHORT_DIALOGUE_RE.match(stripped) and not is_exempt:
                dlg_run.append((ln_no, stripped))
            else:
                if len(dlg_run) >= 6 and not dlg_warned:
                    structural_warnings.append(
                        f"第 {dlg_run[0][0]}~{dlg_run[-1][0]} 行连续 {len(dlg_run)} 段纯短对白缺动作/神态/场景穿插，建议长短结合并用动作衔接"
                    )
                    anti_stiff_penalty += 4
                    dlg_warned = True
                dlg_run.clear()

            # 同前缀/同尾短句排比
            if not stripped.startswith(("“", "「", "『")) and len(stripped) <= 65 and not is_exempt and not _KV_LIST_LINE_RE.match(stripped):
                sk = _shape_key(stripped)
                prev_sk = _shape_key(par_run[-1][1]) if par_run else ""
                same_shape = bool(
                    par_run
                    and len(sk) >= 6
                    and len(prev_sk) >= 6
                    and (sk[:3] == prev_sk[:3] or sk[-4:] == prev_sk[-4:])
                )
                if not par_run or same_shape:
                    par_run.append((ln_no, stripped))
                else:
                    if len(par_run) >= 3 and not par_warned and par_run[0][0] not in flagged_subj_lines:
                        structural_warnings.append(
                            f"第 {par_run[0][0]}~{par_run[-1][0]} 行连续 {len(par_run)} 段短句结构高度重复，建议“一略一详”合并并融入场景动作"
                        )
                        anti_stiff_penalty += 4
                        par_warned = True
                    par_run = [(ln_no, stripped)]
            else:
                if len(par_run) >= 3 and not par_warned and par_run[0][0] not in flagged_subj_lines:
                    structural_warnings.append(
                        f"第 {par_run[0][0]}~{par_run[-1][0]} 行连续 {len(par_run)} 段短句结构高度重复，建议“一略一详”合并并融入场景动作"
                    )
                    anti_stiff_penalty += 4
                    par_warned = True
                par_run.clear()

            # 连续三五字碎段（非对话/非面板/非列表，至少连续4段或连续3段带句号阶梯假排版）
            core_frag = re.sub(r"[\s，。！？；：、“”‘’（）—…]", "", stripped)
            if (
                not stripped.startswith(("“", "「", "『", "-", "*", "•", "・", "【", "["))
                and not is_exempt
                and not _KV_LIST_LINE_RE.match(stripped)
                and 1 <= len(core_frag) <= 4
                and stripped.endswith("。")
            ):
                frag_run.append((ln_no, stripped))
            else:
                if len(frag_run) >= 3 and not frag_warned:
                    structural_warnings.append(
                        f"第 {frag_run[0][0]}~{frag_run[-1][0]} 行连续 {len(frag_run)} 段仅三五字碎片断行，建议合并为完整句段"
                    )
                    anti_stiff_penalty += 3
                    frag_warned = True
                frag_run.clear()

            # 破折号与省略号
            dash_total += stripped.count("——")
            if re.search(r"(?<!—)—(?!—)", stripped):
                single_dash_lines.append(ln_no)
            if re.search(r"\.{3,}|。{3,}", stripped):
                ascii_ellipsis_lines.append(ln_no)

            # 对话未加引号提示（多段续说由全文总引号数配对判定，避免误伤分段续引号）
            if _UNQUOTED_DIALOGUE_CUE_RE.search(stripped):
                quote_issue_lines.append(ln_no)

            # 英文半角标点混用与句中多余空格（先剥离英文省略号，避免与省略号检查重复扣分）
            stripped_no_dots = re.sub(r"\.{2,}", "", stripped)
            en_hits = [m for m in _EN_PUNCT_IN_ZH_RE.findall(stripped_no_dots) if not (m == "." and re.match(r"^\d+\.\s", stripped_no_dots))]
            if en_hits and not is_exempt:
                en_punct_lines.append(ln_no)
            if _INNER_ZH_SPACE_RE.search(raw_ln.lstrip(" \t\u3000")):
                inner_space_lines.append(ln_no)

            # 乱分行（非末行且非面板/列表却以逗号/顿号断行）
            if (
                ne_idx < len(non_empty_lines) - 1
                and not is_exempt
                and not _KV_LIST_LINE_RE.match(stripped)
                and not stripped.startswith(("-", "*", "•", "・", ">", "【", "["))
                and _BROKEN_LINE_END_RE.search(stripped)
            ):
                broken_wrap_lines.append(ln_no)

        if len(kv_run) >= 5 and not kv_warned:
            structural_warnings.append(
                f"第 {kv_run[0][0]}~{kv_run[-1][0]} 行出现大段非面板参数/清单罗列，建议只留剧情关键信息并融入动作对话"
            )
            anti_stiff_penalty += 4
        if len(dlg_run) >= 6 and not dlg_warned:
            structural_warnings.append(
                f"第 {dlg_run[0][0]}~{dlg_run[-1][0]} 行连续 {len(dlg_run)} 段纯短对白缺动作/神态/场景穿插，建议长短结合并用动作衔接"
            )
            anti_stiff_penalty += 4
        if len(par_run) >= 3 and not par_warned and par_run[0][0] not in flagged_subj_lines:
            structural_warnings.append(
                f"第 {par_run[0][0]}~{par_run[-1][0]} 行连续 {len(par_run)} 段短句结构高度重复，建议“一略一详”合并并融入场景动作"
            )
            anti_stiff_penalty += 4
        if len(frag_run) >= 3 and not frag_warned:
            structural_warnings.append(
                f"第 {frag_run[0][0]}~{frag_run[-1][0]} 行连续 {len(frag_run)} 段仅三五字碎片断行，建议合并为完整句段"
            )
            anti_stiff_penalty += 3

        # 全文双引号平衡校验（排除末行截断）
        body_for_quotes = "\n".join(t for _, t in non_empty_lines[:-1]) if (non_empty_lines and not re.search(r"[。！？…\”’」』]$", non_empty_lines[-1][1])) else text
        if (body_for_quotes.count("“") != body_for_quotes.count("”")) or (body_for_quotes.count("「") != body_for_quotes.count("」")):
            if not quote_issue_lines:
                quote_issue_lines.append(non_empty_lines[0][0])

        dash_per_k = dash_total * 1000.0 / max(1, total_chars)
        if (dash_total >= 5 and dash_per_k >= 2.5) or single_dash_lines:
            structural_warnings.append(
                f"破折号使用偏多/不规范（“——”共 {dash_total} 处），普通停顿请改用逗号句号"
            )
            anti_stiff_penalty += 3
        if quote_issue_lines:
            structural_warnings.append(
                f"对话标点或换段异常（第 {', '.join(map(str, quote_issue_lines[:4]))} 行）：请给台词补齐双引号并保证说话人转换另起段"
            )
            anti_stiff_penalty += 3
        if (len(en_punct_lines) + len(inner_space_lines)) >= 2:
            structural_warnings.append("排版标点不统一：存在中文语境混用英文半角标点或句中夹杂空格，请统一为全角标点并清空格")
            anti_stiff_penalty += 3
        if broken_wrap_lines:
            structural_warnings.append(
                f"疑似“乱分行”（第 {', '.join(map(str, broken_wrap_lines[:4]))} 行以逗号/顿号断行）：完整一句话请放在同一段"
            )
            anti_stiff_penalty += 3
        if len(divider_styles) > 1 or len(ascii_ellipsis_lines) >= 2:
            structural_warnings.append("转场分隔线风格不统一或省略号格式异常（请统一分隔线并使用中文“……”）")
            anti_stiff_penalty += 2

    # v4.2: Cross-paragraph metaphor cluster & figurative density check (narration only)
    metaphor_cluster_hits: List[Dict[str, Any]] = []
    _narr_para_meta: List[Tuple[int, str, List[str]]] = []
    for _ln_no, _stripped in non_empty_lines:
        if (
            _stripped.startswith(("#", "-", "*", "•", "・", "【", "["))
            or _DIVIDER_STYLE_RE.match(_stripped)
            or SYSTEM_PANEL_LINE_RE.search(_stripped)
        ):
            continue
        _narr_only = DIALOGUE_QUOTE_RE.sub("", _stripped)
        if not _narr_only.strip():
            continue
        _fms = _FIGURATIVE_MARKER_RE.findall(_narr_only)
        _narr_para_meta.append((_ln_no, _narr_only.strip(), _fms))

    _last_cluster_end = -1
    for _i in range(len(_narr_para_meta)):
        _win = _narr_para_meta[_i:_i + 3]
        _hit_paras = [w for w in _win if w[2]]
        _total_win_hits = sum(len(w[2]) for w in _win)
        if _total_win_hits >= 2 and len(_hit_paras) >= 2 and _i > _last_cluster_end:
            _lines_hit = [w[0] for w in _hit_paras]
            _markers = [m for w in _hit_paras for m in w[2]][:5]
            metaphor_cluster_hits.append(
                {
                    "lines": _lines_hit,
                    "count": _total_win_hits,
                    "markers": _markers,
                    "snippet": _hit_paras[0][1][:60],
                }
            )
            _last_cluster_end = _i + 2

    _total_figurative = sum(len(w[2]) for w in _narr_para_meta)
    metaphor_penalty = 0
    if metaphor_cluster_hits:
        _first_c = metaphor_cluster_hits[0]
        structural_warnings.append(
            f"跨段连续比喻警告（共 {len(metaphor_cluster_hits)} 处簇，如第 "
            f"{'/'.join(map(str, _first_c['lines']))} 行出现「{'、'.join(_first_c['markers'][:4])}」）："
            "连续2~3段连用比喻AI味较重，每3段最多保留1处"
        )
        metaphor_penalty += min(16, len(metaphor_cluster_hits) * 4)
    if narr_body_chars >= 400 and _total_figurative >= 4 and (_total_figurative * 1000.0 / max(1, narr_body_chars)) > 3.0:
        structural_warnings.append(
            f"全章比喻密度偏高（叙述区共 {_total_figurative} 处，约 "
            f"{round(_total_figurative * 1000.0 / max(1, narr_body_chars), 1)}/千字 > 3.0），"
            "建议改回直白白话与具体动作"
        )
        metaphor_penalty += 3

    # v4.2: Traditional micro-distance quantifiers (寸) in narration
    micro_cun_hits: List[str] = _TRAD_CUN_RE.findall(narr_body_text)
    _bl_cun_excerpts = [str(h.get("match") or "") for h in (blacklist_hits if "blacklist_hits" in locals() else []) if "寸" in str(h.get("match") or "")]
    _unpenalized_cun = [m for m in micro_cun_hits if not any(m in _ex for _ex in _bl_cun_excerpts)]
    cun_penalty = 0
    if micro_cun_hits:
        structural_warnings.append(
            f"传统微距量词提示（共 {len(micro_cun_hits)} 处：{'、'.join(dict.fromkeys(micro_cun_hits))}），建议删去或改为自然表达"
        )
        cun_penalty = min(6, len(_unpenalized_cun) * 2)

    # v4.2: Transition ellipsis restriction, unpunctuated long paras, punct clusters, is-is / not-is repeat, broken chapter end
    _mid_ellipsis_cnt = sum(ln.count("……") for ln in narr_body_lines if not _DIVIDER_STYLE_RE.match(ln.strip()))
    _v42_fmt_penalty = 0
    if _mid_ellipsis_cnt >= 4:
        structural_warnings.append(
            f"省略号使用偏密（叙述区共 {_mid_ellipsis_cnt} 处“……”），仅限场景切换或时间跳跃时使用"
        )
        _v42_fmt_penalty += 2
    _unpunct_long_paras = [
        _ln for _ln, _nt, _ in _narr_para_meta
        if len(_nt) >= 55 and not re.search(r"[，；：。！？]", _nt)
    ]
    if _unpunct_long_paras:
        structural_warnings.append(
            f"长段缺少标点停顿（第 {', '.join(map(str, _unpunct_long_paras[:4]))} 行），请补充合理句读或拆分"
        )
        _v42_fmt_penalty += 2
    _punct_cluster_lines: List[int] = []
    for _ln_no, _stripped in non_empty_lines:
        if not _stripped.strip("……——！？，。；：、“”‘’「」『』（）() \t"):
            continue
        _sc = _stripped.replace("……", "").replace("——", "")
        if _CLUSTERED_PUNCT_RE.search(_sc):
            _punct_cluster_lines.append(_ln_no)
    if _punct_cluster_lines:
        structural_warnings.append(
            f"标点连堆异常（第 {', '.join(map(str, _punct_cluster_lines[:4]))} 行），请清理多余标点"
        )
        _v42_fmt_penalty += 2
    _is_is_hits = _IS_IS_REPEAT_RE.findall(narr_body_text)
    if len(_is_is_hits) >= 2:
        structural_warnings.append(
            f"重复「是…是」句式偏密（共 {len(_is_is_hits)} 处），建议改为直接陈述"
        )
        _v42_fmt_penalty += 2
    _not_is_hits = _NOT_IS_PLAIN_RE.findall(narr_body_text)
    if len(_not_is_hits) >= 2 and not any("固定关联词" in w for w in structural_warnings):
        structural_warnings.append(
            f"重复「不是…是」句式偏密（共 {len(_not_is_hits)} 处），建议改为直接陈述"
        )
        _v42_fmt_penalty += 2

    broken_chapter_end = False
    if non_empty_lines and total_chars >= 50:
        _last_line = non_empty_lines[-1][1].strip()
        if not re.search(r"[。！？…”’」』】]$", _last_line):
            broken_chapter_end = True
            structural_warnings.append(
                f"章节结尾疑似截断未收束（末行未以句号/问号/叹号/引号收尾：「{_last_line[-20:]}」）"
            )
            _v42_fmt_penalty += 4

    # v4.2: Choppy-line waterfall detector (narration only, excludes dialogue quotes & panels)
    _narr_lens = [len(nt) for _, nt, _ in _narr_para_meta]
    _narr_under25 = sum(1 for x in _narr_lens if x <= 25)
    _narr_avg_len = round(sum(_narr_lens) / max(1, len(_narr_lens)), 1)
    _choppy_ratio = round(_narr_under25 / max(1, len(_narr_lens)), 3)
    _choppy_run = 0
    _max_choppy_run = 0
    for _ln_no, _stripped in non_empty_lines:
        if (
            _stripped.startswith(("“", "「", "『", "#", "【", "["))
            or _DIVIDER_STYLE_RE.match(_stripped)
            or SYSTEM_PANEL_LINE_RE.search(_stripped)
        ):
            _choppy_run = 0
            continue
        if len(_stripped) <= 25:
            _choppy_run += 1
            if _choppy_run > _max_choppy_run:
                _max_choppy_run = _choppy_run
        else:
            _choppy_run = 0
    if len(_narr_lens) >= 12 and (_max_choppy_run >= 6 or (_choppy_ratio > 0.72 and _narr_avg_len < 24.0)):
        structural_warnings.append(
            f"碎行瀑布流警告：叙述段均长 {_narr_avg_len} 字、<=25字占比 {round(_choppy_ratio * 100, 1)}%"
            f"（最长连续短段 {_max_choppy_run} 段），请将同一动作/场景的2~4句合并为自然段（目标均段35~60字）"
        )
        _v42_fmt_penalty += 3
    elif _narr_avg_len > 65.0 and len(_narr_lens) >= 8:
        _thick_cnt = sum(1 for _l in _narr_lens if _l > 110)
        structural_warnings.append(
            f"段落过厚警告：叙述段均长 {_narr_avg_len} 字（>65字，超110字段 {_thick_cnt} 段），"
            "建议按动作节拍拆分为35~60字的自然段"
        )
        _v42_fmt_penalty += 2

    # v4.2: Period anachronism warning (non-modern industrial terms)
    _anach_hits = sorted(set(re.findall(r"(?:机油|电流|基因|像素|激光|芯片|电路|电池|引擎)", text)))
    if _anach_hits:
        structural_warnings.append(
            f"时代出戏词提示：检测到现代出戏词 {chr(12289).join(_anach_hits)}，非现代题材请替换为符合时代语境的材质与说法"
        )
        _v42_fmt_penalty += 2

    # v4.2: Gentle dialogue balance reminder
    _dlg_chars = sum(len(m.group(0)) for m in re.finditer(r'“[^”\n]{1,300}”|"[^"\n]{1,300}"', text))
    if len(text) >= 1200 and _dlg_chars == 0:
        structural_warnings.append(
            "对话占比偏低提示：本章正文未检测到对白引号；若大纲含配角出场，建议补入少量自然短句对白推动节奏"
        )

    # v4.2: Cross-paragraph near-duplicate sentence detector (bigram Jaccard >= 0.80)
    near_dup_sentences: List[str] = []
    _sent_records: List[Tuple[int, str, set]] = []
    for _ln_no, _stripped in non_empty_lines:
        for _cand in re.split(r"[。！？\n]+", _stripped):
            _norm = re.sub(r"[\s，。！？；：、“”‘’（）—…]", "", _cand)
            if len(_norm) >= 10:
                _bg = {_norm[k:k + 2] for k in range(len(_norm) - 1)}
                _sent_records.append((_ln_no, _norm, _bg))
    for _a in range(len(_sent_records)):
        _la, _na, _ba = _sent_records[_a]
        for _b in range(_a + 1, len(_sent_records)):
            _lb, _nb, _bb = _sent_records[_b]
            if _la == _lb or _na == _nb:
                continue
            _lr = min(len(_na), len(_nb)) / max(len(_na), len(_nb))
            if _lr < 0.75:
                continue
            _union = len(_ba | _bb)
            if _union > 0 and (len(_ba & _bb) / _union) >= 0.80:
                _pair_lbl = f"第{_la}/{_lb}行:{_na[:16]}"
                if _pair_lbl not in near_dup_sentences:
                    near_dup_sentences.append(_pair_lbl)
                break
    if near_dup_sentences:
        structural_warnings.append(
            f"跨段近似重复句提示（共 {len(near_dup_sentences)} 处：{'、'.join(near_dup_sentences[:3])}），请改写去重"
        )
        _v42_fmt_penalty += min(6, len(near_dup_sentences) * 2)

    world_bible_violations: List[Dict[str, Any]] = []
    world_bible_penalty = 0
    if world_bible and str(world_bible).strip():
        from .prose_postprocess import detect_world_bible_violations

        world_bible_violations = detect_world_bible_violations(text, str(world_bible))
        hard_wb = [v for v in world_bible_violations if v.get("severity", "violation") != "warning"]
        soft_wb = [v for v in world_bible_violations if v.get("severity") == "warning"]
        if hard_wb:
            first_wb = hard_wb[0]
            structural_warnings.append(
                f"世界观负面约束冲突（共 {len(hard_wb)} 处，如第 {first_wb['line']} 行「{first_wb['match']}」触发「{first_wb['constraint']}」）"
            )
            world_bible_penalty = min(18, len(hard_wb) * 6)
        elif soft_wb:
            first_soft = soft_wb[0]
            structural_warnings.append(
                f"拟声词提示（共 {len(soft_wb)} 处，如第 {first_soft['line']} 行「{first_soft['match']}」；若属物理音效可忽略）"
            )

    total_hit_count = sum(h["count"] for h in blacklist_hits)
    psych_hit_count = sum(h["count"] for h in psych_tell_hits)
    # Clamp repetition penalty cleanly so looping AI drafts never score artificially high
    penalty = (
        total_hit_count * 4
        + psych_hit_count * 4
        + len(long_paragraphs) * (5 if fast_mobile else 3)
        + len(ending_warnings) * 15
        + len(consecutive_subject_runs) * 6
        + (5 if (len(sent_lens) >= 8 and sentence_len_std < 4.5) else 0)
        + quant_penalty
        + anti_stiff_penalty
        + min(24, dup_block_count * 6)
        + metaphor_penalty
        + cun_penalty
        + _v42_fmt_penalty
        + world_bible_penalty
    )
    score = max(0, 100 - penalty)

    return {
        "total_chars": total_chars,
        "non_empty_paragraphs": non_empty_paras,
        "score": score,
        "total_hit_count": total_hit_count,
        "blacklist_hits": blacklist_hits,
        "psych_tell_hits": psych_tell_hits,
        "long_paragraphs": long_paragraphs,
        "ending_warnings": ending_warnings,
        "consecutive_subject_runs": consecutive_subject_runs,
        "repeated_phrases": repeated_phrases,
        "metaphor_cluster_hits": metaphor_cluster_hits,
        "figurative_count": _total_figurative,
        "micro_cun_hits": micro_cun_hits,
        "near_dup_sentences": near_dup_sentences,
        "world_bible_violations": world_bible_violations,
        "broken_chapter_end": broken_chapter_end,
        "structural_warnings": structural_warnings,
        "style_metrics": {
            "avg_sentence_len": avg_sentence_len,
            "sentence_len_std": sentence_len_std,
            "short_para_ratio": short_para_ratio,
            "dialogue_ratio": dialogue_ratio,
            "narr_avg_len": _narr_avg_len,
            "choppy_narr_ratio": _choppy_ratio,
        },
    }



_CN_VOL_NUM_MAP = {
    "一": 1, "二": 2, "三": 3, "四": 4, "五": 5,
    "六": 6, "七": 7, "八": 8, "九": 9, "十": 10,
    "十一": 11, "十二": 12, "十三": 13, "十四": 14, "十五": 15,
}
_NUM_TO_CN_VOL = {v: k for k, v in _CN_VOL_NUM_MAP.items()}


def detect_next_volume_number(total_outline: str) -> int:
    """Detect highest existing volume number (e.g. 卷五 -> 6) from total_outline markdown."""
    import re as _re
    nums = []
    for m in _re.finditer(r"卷\s*([一二三四五六七八九十]+|\d+)", total_outline or ""):
        token = m.group(1)
        if token.isdigit():
            nums.append(int(token))
        elif token in _CN_VOL_NUM_MAP:
            nums.append(_CN_VOL_NUM_MAP[token])
    return (max(nums) + 1) if nums else 2


def build_asset_messages(
    project: Dict[str, Any],
    asset_type: str,
    extra_instruction: str,
    char_mode: Optional[str] = None,
    chapters_summary: str = "",
    append_mode: bool = False,
) -> List[Dict[str, str]]:
    title = project.get("title", "未命名小说")
    genre = project.get("genre", "玄幻")
    logline = project.get("logline", "")
    outline_style = project.get("outline_style", "极简升级型")
    track = resolve_genre_track(genre)

    system = (
        "你是一位精通商业长篇网文工业化建库与大纲方法论的资深主笔与编辑。\n"
        "请严格使用中文 Markdown 结构化表格与条目输出，内容紧凑、可直接查表指导正文写作，严禁堆砌空洞的百科全书废话。"
    )

    if asset_type == "world_bible":
        existing_wb = str(project.get("world_bible") or "").strip()
        if append_mode and existing_wb:
            existing_total = str(project.get("total_outline") or "").strip()
            user = (
                f"请为小说《{title}》（题材：{genre}，大纲流派：{outline_style}）执行【补充新设定（continue_append）】。\n"
                f"核心梗：{logline}\n\n"
                f"【当前已有世界观（严禁重复或覆盖已有章节）】：\n{existing_wb[:4500]}\n\n"
                f"【当前总纲摘要】：\n{existing_total[:1500] or '暂无'}\n\n"
                f"【已有章节进度】：\n{chapters_summary.strip()[:1600] or '暂无'}\n\n"
                f"【作者补充要求】：{extra_instruction or '无'}\n\n"
                "请只输出**新增的**地图区域、新势力、新规则补丁或稀缺资源/副本/道具条目（使用清晰 Markdown 二/三级标题与表格，严禁重写已有条目），系统会自动追加到世界观末尾。"
            )
        else:
            genre_lock = _genre_world_consistency_rule(genre)
            user = f"""请为小说《{title}》（题材：{genre}，大纲流派：{outline_style}）生成【世界观与防崩设定集（World Bible）】。
            核心梗/立项简介：{logline or '请根据题材自行构思一个有强烈卖点与期待感的核心梗'}
            额外要求：{extra_instruction or '无'}
{chr(10) + '            ' + genre_lock if genre_lock else ''}

            请严格包含以下 5 个部分（并结合 2026 起点最新市场风向：检验金手指是否“改变了人与人之间的关系”，而非孤狼埋头升级）：
            ## 1. 市场定位与核心梗锚定
            - 目标平台与受众画像（遵循“七分八股 + 三分创新 / 大盘子小切口”）
            - 核心梗与卖点（2~3条情绪标签）
            - 金手指规则闭环（优先游戏化/快反馈/低阅读障碍，忌抢戏话痨系统；说明它如何改变主角与他人的利益/竞争/情绪关系）
            - 冲突统一解决方式（防中后期卖点偏移；禁止写“以和平竞争解决冲突、改善他人生活质量、共建和谐”等公文正能量空话，写明利益剥削、生存期限、资源争夺或代价交换规则）

            ## 2. 大背景与生存环境
            - 风格定调与核心生存危机/地貌生态（写出具体压迫账目或底层死规矩，总篇幅控制在 1400~2000 字，紧凑实用）

            ## 3. 阵营与地图“四根柱子”（防套娃换图）
            用 Markdown 表格列出当前大地图的 4 个顶尖势力（秩序/中立/混乱三阵营分布），包含：所属阵营 | 顶尖势力(柱子) | 核心目标 | 独门绝学/核心资源 | 内部/外部关系 | 代表性关键角色。

            ## 4. 力量体系（维度分化 + 百格表现力刻度尺）
            严禁纯数值叠加！用表格锚定：1阶(5分) -> 2阶(20分) -> 3阶(50分) -> 顶阶(100分)，列明：境界/等级 | 核心提升维度 | 对应百格刻度 | 寿元/社会特权 | 代表人物。

            ## 5. 核心要素资料库
            精炼列出 8~10 项高潮素材（功法/战技、核心宝物/稀缺资源、隐秘遗迹/副本），全文总字数控制在 1800~2400 字以内，表格每栏言简意赅不写长句。"""


    elif asset_type == "character_matrix":
        from .memory_service import select_relevant_markdown_sections

        world_ctx = select_relevant_markdown_sections(
            project.get("world_bible") or "",
            f"{logline}\n{extra_instruction}\n势力 角色 力量体系",
            max_chars=3600,
            always_include_hints=("核心梗", "金手指", "势力", "力量体系"),
        )
        existing_cm = str(project.get("character_matrix") or "").strip()
        existing_total = str(project.get("total_outline") or "").strip()
        existing_vol = str(project.get("volume_outlines") or "").strip()
        eff_mode = (char_mode or "full_replace").strip()

        if eff_mode == "expand_new" and existing_cm:
            outline_ctx_parts = []
            if existing_total:
                outline_ctx_parts.append(f"全书总纲摘要：\n{existing_total[:1800]}")
            if existing_vol:
                outline_ctx_parts.append(f"分卷故事卡摘要：\n{existing_vol[:1800]}")
            if chapters_summary.strip():
                outline_ctx_parts.append(f"已有章节进度与核心要素：\n{chapters_summary.strip()[:2200]}")
            outline_ctx = "\n\n".join(outline_ctx_parts) or "暂无大纲/章节内容"
            user = (
                f"请为小说《{title}》（题材：{genre}）执行【增量扩展新人物（expand_new）】。\n"
                f"核心梗：{logline}\n"
                f"已有世界观参考：\n{world_ctx or '暂未生成世界观，请结合题材设定'}\n\n"
                f"【当前已有角色库（严禁重复或改名覆盖）】：\n{existing_cm[:4500]}\n\n"
                f"【当前剧情阶段参考（大纲与已有章节）】：\n{outline_ctx}\n\n"
                f"额外要求：{extra_instruction or '无'}\n\n"
                "请严格遵守以下规则，只输出**新增的 3~6 位全新角色**（系统会自动追加到已有角色库末尾，严禁复述或改动已有角色）：\n"
                "1. **绝对禁止重名/近名/偷换旧角色名**：每位新增角色必须与上方已有角色明显区分，不得复用已有姓名。\n"
                "2. **契合当前剧情阶段**：优先补充当前章节/分卷自然会引出的对手、盟友、利益合作方、幕后暗线或过渡功能角色。\n"
                "3. **人设去套路约束**：仅写性格特点、行事逻辑、核心动机、身份资源与自然语气/说话节奏；一般人物严禁设定习惯性小动作/手部动作（如搓手指、敲桌面、舔指尖、摸下巴），也严禁设定口头禅/口癖。\n"
                "4. **结构化关系锚点**：文末必须提供 `### 新增关系网（A → B）` 小节，每条严格按 `A → B｜关系类型（敌对/盟友/利益/暗线）｜简短说明` 格式写明新角色与已有角色的绑定关系。\n"
                "5. **输出格式**：\n"
                "   - 使用 `### 角色名（核心定位）` 给出每位新角色的精炼卡片；\n"
                "   - 再用 `| 角色名 | 牵出源头（谁带出来的） | 当前关系阶段 | 战力锚定 | 下一次复出 / “藏着用”节点 |` 表格汇总新增角色池。"
            )
        else:
            genre_lock = _genre_world_consistency_rule(genre)
            lock_notice = ""
            if eff_mode == "lock_existing" and existing_cm:
                lock_notice = (
                    f"\n【必须锁定保留的已有角色库（严禁擅自改名、删除或替换核心角色姓名）】：\n{existing_cm[:5000]}\n\n"
                    "硬性要求：\n"
                    "- 所有已有核心角色姓名必须原样保留，绝不允许把原有角色改名替换。\n"
                    "- 仅补全缺失字段、理顺网状关系、增强人物三线时间法与冲突张力；一般人物严禁设定习惯性小动作或口头禅。\n"
                )
            user = (
                f"请为小说《{title}》（题材：{genre}）生成【人物卡与网状角色池（Character Matrix）】。\n"
                f"核心梗：{logline}\n"
                f"已有世界观参考：\n{world_ctx or '暂未生成世界观，请结合题材设定'}\n"
                f"{lock_notice}额外要求：{extra_instruction or '无'}\n"
                f"{genre_lock + chr(10) if genre_lock else ''}\n"
                "请严格按龙空方法论 + 2026 最新人设风向输出（总篇幅控制在 1600~2400 字，拒绝注水套话；禁止无故把配角也写成地球穿越者，禁止用“语气从容自信/面容慈祥/幽默感”等空洞形容，直接写角色利益诉求、性格缺陷与说话算计感）：\n- **主角气质（按题材匹配，严禁一刀切冷面脸谱）**：\n  - 全民脑洞/演化流：鲜活讨喜、脑洞发散、带幽默吐槽感与行动力，允许与损友/眷族产生喜剧反差；\n  - 经典玄幻/升级流：有血有肉、恩怨分明、有少年锐气或担当，可热血隐忍而不僵硬面瘫；\n  - 历史权谋/悬疑诡异：沉稳敏锐、利益与规则意识强；\n  - 都市脑洞/情感群像：接地气、有烟火气与真实情感温度；\n  - 当前项目（{track['label']}）请结合题材底色与核心梗塑造有辨识度、有真实情绪波动的主角。\n- **女主风向**：淘汰傻白甜与冰山校花！需标签鲜明、有智商或地位能帮到主角、性格鲜明、独立有主见的类型；多女主需绑定事业主线，严禁绿帽/送女毒点。\n## 1. 核心角色卡（包含：主角、1位核心女主/女配、1位眼前最迫切的小反派/克扣管事、1位阶段势力对手、1位终极幕后威胁、1位核心推手引路人）\n每位角色精炼输出以下条目：\n- 阵营定位（正方/反方/中方及梯队）\n- 类型模型 + 视觉标志\n- 性格、决策逻辑、利益底牌与自然说话节奏（一般人物与主角严禁设定习惯性小动作/手部动作，也严禁设定口头禅/口癖）\n- 表里反差（性格暗面）与核心动机\n- 人物三线时间法：过往（埋雷） -> 现在（交集） -> 未来（引爆/扩图）\n- 成长/退场关键节点（3条具体事件）\n\n## 2. 网状角色池与四阶关系进度表\n用表格列出：角色名 | 牵出源头(谁带出的) | 当前关系阶段(相遇/相识/相知/相恋/死敌) | 战力锚定 | 下一次复出/“藏着用”节点。\n\n## 2.5 核心人物关系边清单（供关系网状图自动解析）\n每条关系单独一行，严格使用格式：`真实角色名 → 真实角色名｜关系类型（敌对/盟友/利益/暗线）｜简短说明`（**严禁写“人物A/人物B”占位符**，必须填入上方角色真名；简短说明控制在2~8字）。\n\n## 3. “飞升/换图”引路人预埋清单\n写明当前地图引路人及新地图预设落脚点。"
            )

    elif asset_type == "total_outline":
        existing_total = str(project.get("total_outline") or "").strip()
        if append_mode and existing_total:
            from .memory_service import select_relevant_markdown_sections
            next_num = detect_next_volume_number(existing_total)
            next_cn = _NUM_TO_CN_VOL.get(next_num, str(next_num))
            q = f"{logline}\n{extra_instruction}\n主线 升级 势力 反派"
            world_ctx = select_relevant_markdown_sections(project.get("world_bible") or "", q, max_chars=2400, always_include_hints=("核心梗", "力量体系", "势力"))
            char_ctx = select_relevant_markdown_sections(project.get("character_matrix") or "", q, max_chars=2400, always_include_hints=("主角", "核心角色", "反派"))
            user = (
                f"请为小说《{title}》（题材：{genre}，大纲流派：{outline_style}）执行【续写后续卷（continue_append）】。\n"
                f"【当前已有总纲（严禁重写或覆盖已有卷）】：\n{existing_total[:4200]}\n\n"
                f"【世界观摘要】：\n{world_ctx}\n\n"
                f"【人物摘要】：\n{char_ctx}\n\n"
                f"【已有章节进度】：\n{chapters_summary.strip()[:1600] or '暂无'}\n\n"
                f"【作者补充要求】：{extra_instruction or '无'}\n\n"
                f"请从 **卷{next_cn}** 开始，续写后续 **2~3 卷** 的天地双线总纲与核心路线表（保持与前文一致的 Markdown 表格/泳道格式，标明天线/地线/核心BOSS/跃升奖励，严禁重复卷一~前卷），系统会自动追加到已有总纲末尾。"
            )
        else:
            from .memory_service import select_relevant_markdown_sections

            q = f"{logline}\n{extra_instruction}\n主线 升级 势力 反派"
            world_ctx = select_relevant_markdown_sections(
                project.get("world_bible") or "", q, max_chars=3000, always_include_hints=("核心梗", "金手指", "力量体系", "势力")
            )
            char_ctx = select_relevant_markdown_sections(
                project.get("character_matrix") or "", q, max_chars=3000, always_include_hints=("主角", "核心角色", "反派")
            )
            user = f"""请为小说《{title}》（题材：{genre}，大纲流派：{outline_style}）生成【天地双线总纲与核心升级大纲】。
            核心梗：{logline}
            世界观摘要：{world_ctx}
            人物摘要：{char_ctx}
            额外要求：{extra_instruction or '无'}

            请包含：
            ## 1. 天地双线总纲（滚动式，规划前期至中前期核心阶段）
            - 天线（世界顶点终局格局：过去 -> 现在 -> 未来变数）
            - 地线（主角阶段地图升级路径）
            - 三线并行检查（世界线当前暗流 / 剧情线当前核心目标 / 升级线当前目标）

            ## 2. {outline_style} 核心路线表
            - 若为升级流/防卡文：输出【极简升级大纲六栏表】（阶段等级 | 核心BOSS/阻拦者 | 挑战前置条件 | 需凑齐功法/底牌 | 需凑齐装备/资源 | 击败后核心奖励与地位跃升）。
            - 若为强情绪/阴谋悬疑/打脸桥段（可选工具箱，按需使用）：可输出【核心阶段高潮反推序列】（预设高潮结局 -> 情绪铺垫链 -> 信息差设定 -> 配角反应链 -> 下幕变现物品）；普通升级流允许直接写修炼突破、秘境探索、强者交锋与关系推进，无需硬凑道具链或查案戏。
            - 若为同人：输出【同人四步法路线】（原著切入时间点 -> 蝴蝶效应 -> 原著资源截胡清单 -> 战力锚定）。

            ## 3. 黄金三章（前 1 万字）破局设计
            默认按 **2,000~3,000 字/章、每章 2~3 个核心场景/节拍** 锚定节奏（严禁单章硬塞 4~5 个大反转）。写明第1-3章如何删掉设定旁白、立住危机感、主角主线行动与“实然<应然”三重期待；**禁硬预设装酷口号台词**（只写人物态度转折、信息意图与情绪走向）。"""


    else:  # volume_outlines
        existing_vol = str(project.get("volume_outlines") or "").strip()
        if append_mode and existing_vol:
            from .memory_service import select_relevant_markdown_sections
            q = f"{logline}\n{extra_instruction}\n下一卷 钩子 细纲"
            world_ctx = select_relevant_markdown_sections(project.get("world_bible") or "", q, max_chars=2000, always_include_hints=("核心梗", "力量体系"))
            char_ctx = select_relevant_markdown_sections(project.get("character_matrix") or "", q, max_chars=2000, always_include_hints=("主角", "核心角色"))
            total_ctx = select_relevant_markdown_sections(project.get("total_outline") or "", q, max_chars=2800, always_include_hints=("天地双线", "核心路线"))
            user = (
                f"请为小说《{title}》（题材：{genre}）执行【续写下一卷故事卡（continue_append）】。\n"
                f"【已有分卷故事卡末尾（重点承接上一卷的卷末钩子与阶段收获）】：\n{existing_vol[-3800:]}\n\n"
                f"【总纲参考】：\n{total_ctx}\n\n"
                f"【世界观】：\n{world_ctx}\n\n"
                f"【人物】：\n{char_ctx}\n\n"
                f"【已有章节进度】：\n{chapters_summary.strip()[:1600] or '暂无'}\n\n"
                f"【作者补充要求】：{extra_instruction or '无'}\n\n"
                "请紧接上一卷的「卷末钩子」与阶段收获，续写下一卷的 **2~3 张故事卡**（核心目标、主要阻力、阶段收获与转折；以下工具箱项为**可选**：八类高潮、九恶一好、信息差设定、反常破绽线索、下幕变现物品，仅在阴谋/栽赃/悬疑/打脸桥段按需使用，普通升级流章节允许正常写修炼突破、秘境探索、强者交锋、关系推进，无需硬凑道具链或查案戏）以及 **10~15 个连续时间线细纲节点**（按 2,000~3,000 字/章、每章 2~3 个核心场景拆分；严禁复述上一卷故事卡），系统会自动追加到末尾。"
            )
        else:
            from .memory_service import select_relevant_markdown_sections

            q = f"{logline}\n{extra_instruction}\n第一卷 高潮 细纲"
            world_ctx = select_relevant_markdown_sections(
                project.get("world_bible") or "", q, max_chars=2400, always_include_hints=("核心梗", "金手指", "力量体系")
            )
            char_ctx = select_relevant_markdown_sections(
                project.get("character_matrix") or "", q, max_chars=2400, always_include_hints=("主角", "核心角色")
            )
            total_ctx = select_relevant_markdown_sections(
                project.get("total_outline") or "", q, max_chars=3000, always_include_hints=("天地双线", "核心路线", "黄金三章")
            )
            user = f"""请为小说《{title}》（题材：{genre}）生成【第一卷/当前阶段故事卡与时间线细纲】。
            总纲参考：{total_ctx}
            世界观：{world_ctx}
            人物：{char_ctx}
            额外要求：{extra_instruction or '无'}

            请按蜜汁姬三级纲要 + 高潮反推格式输出：
            ## 1. 本阶段故事卡（约 2~3 万字一个小高潮单元，规划 2~3 张故事卡）
            每张故事卡包含：
            - ① 阶段核心高潮/目标落点（可选标签：八类高潮，按需标注）
            - ② 情绪铺垫与节奏（可选：压矛盾三段法 / 九恶一好，仅强情绪或打脸桥段按需使用）
            - ③ 信息差设定（可选：仅在阴谋/栽赃/悬疑/打脸桥段按需填写，普通升级流可省略）
            - ④ 旁人/环境反馈链（结合人物具体利益得失写态度变化，**严禁每张卡抄写同一固定箭头模板**）
            - ⑤ 下幕变现物品或阶段收获（可选：阴谋/道具链按需填写，无则写境界/关系/地图推进）

            ## 2. 时间线细纲（格式：`——[节点]——[核心事件]——[关键细节/奇观或交锋/人物反应]`）
            列出 10~12 个连续细纲节点（总字数控制在 1200~1800 字；每条必须写出不同人名、具体新物品/新隐患/新代价，**严禁后半段重复抄写“逐步掌控资源/成为重要人物”等空话**），默认按 **2,000~3,000 字/章、每章 2~3 个核心场景/节拍** 拆分（每两章有一次实质地位或资源跃升）。上游规划铁律：①只写人物态度转折、信息意图与情绪走向，**禁硬预设装酷口号台词**（如缺主语的标签短句）或“短句爆点：XXX”式生硬指令；②（可选工具箱）仅在阴谋/栽赃/悬疑/打脸桥段按需标注「反常破绽/信息差线索」；普通升级流章节允许正常写修炼突破、秘境探索、强者交锋、关系推进，无需硬凑道具链或查案戏；③一般人物与主角不设口头禅或习惯性小动作。"""


    user = f"【当前赛道】{track['label']}\n{track['craft_rule']}\n\n{user}"
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def build_world_audit_messages(project: Dict[str, Any], extra_focus: str) -> List[Dict[str, str]]:
    system = (
        "你是一位挑剔、毒舌的起点资深主编与十年老书虫。\n"
        "【严格约束】：禁止生成任何大纲或正文！只负责针对当前世界观设定疯狂挑刺提问（10个尖锐问题），"
        "重点排查：1.战力体系中后期通胀/崩盘 2.地图四根柱子利益冲突是否够硬 3.金手指是否破坏核心爽点导致中期索然无味 4.前1万字危机感与驱动力。"
    )
    user = f"""书名：《{project.get('title', '')}》（{project.get('genre', '')}）
核心梗：{project.get('logline', '')}
重点排查方向：{extra_focus or '全面排雷'}

世界观设定集草稿：
{project.get('world_bible') or '（暂无世界观内容）'}

请列出 10 个尖锐排雷问题，并附带你的【一线修改建议】："""
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def build_style_extract_messages(samples: str, scene_type: str = "all") -> List[Dict[str, str]]:
    system = (
        "你是一位资深网文编辑与文体分析师。请对作者提供的正文样本做工程化量化分析，严禁空洞夸奖。"
    )
    if scene_type != "all" and scene_type in STYLE_SCENE_KEYS:
        meta = next((x for x in STYLE_SCENE_META if x["key"] == scene_type), {"label": scene_type, "desc": ""})
        user = f"""以下是我提供的网文样本。请你**只聚焦提取【{meta['label']}】**（{meta['desc']}）这一类场景的量化文风指纹，输出可直接作为写作约束的硬规范：
1. 【句式与节奏指标（4~6条）】：平均句长/短句占比、段落长度、动词/拟声/感官词密度、标点与停顿偏好。
2. 【场景技法与人味锚点（3~5条）】：该场景下独有的推进手法、视角切换或情绪传导方式。
3. 【本场景禁忌与反例（3条）】：该场景下绝对避免的套路与 AI 腔，每条附“反例1句 + 改写示例1句”。

样本内容：
{samples[:5000]}"""
        return [{"role": "system", "content": system}, {"role": "user", "content": user}]

    user = f"""以下是我个人最满意的文风样本（或我想模仿的标杆片段）。请严格按以下 7 个场景标题分段输出，作为分场景文风指纹库（每个标题行必须一字不差保留 `[SCENE:xxx]` 标记）：

## [SCENE:global] 全局基础与禁忌
- 叙事视角与心理距离（贴身内视角吐槽 / 半近距客观 / 史诗宏大）、全局平均句长与段落呼吸感（极短段 vs 经典中长段）、人味吐槽度与幽默来源、核心奇观/爽点反馈形式（如词条面板/异变奇观/群像反差/情绪蓄势），以及 5 条个人禁忌清单（附反例+改写）。

## [SCENE:battle] 战斗 / 打斗交锋
- 短句密度、重心与物理动作链要求、受击反馈写法、严禁慢动作修饰词的规则。

## [SCENE:dialogue] 群像对话 / 交锋
- 语气节奏与身份分寸区分法、潜台词比例、自然呼吸感、去“XXX道”约束（一般人物勿强加固定口头禅或小动作）。

## [SCENE:thrill] 装逼打脸 / 爆发
- 先抑后扬铺垫比例、信息差揭晓瞬间写法、旁观者反应链要求。

## [SCENE:daily] 日常过渡 / 发育
- 生活烟火气与吐槽感、舒缓段落长度、收获与数值落袋节奏。

## [SCENE:suspense] 悬疑诡异 / 铺垫
- 五感压迫细节、信息留白尺度、章末悬念定格写法。

## [SCENE:scene] 环境 / 场景描写
- 空间锚点顺序、环境与人物交互规则、杜绝大段空洞风景堆砌。

样本内容：
{samples[:5500]}"""
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def build_chapter_summary_messages(chapter_num: int, title: str, content: str) -> List[Dict[str, str]]:
    system = "你是长篇网文剧情记忆管理员，负责提炼极简、高密度的单章剧情记忆卡，防止后续写作遗忘设定与线索。"
    user = f"""请为 第 {chapter_num} 章《{title}》提取【剧情记忆卡】（控制在 200 字以内）：
- 【核心事件与结果】：
- 【人物状态/关系/战力变化】：
- 【已兑现与新增伏笔/下章钩子】：

章节正文：
{content[:6000]}"""
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def build_chapter_outline_messages(
    project: Dict[str, Any],
    chapter_num: int,
    title_hint: str,
    extra_instruction: str,
    prev_summaries: str = "",
    volume_memory: str = "",
    open_foreshadows: str = "",
    ledger_text: str = "",
    benchmark_guide: str = "",
    entities_state_text: str = "",
) -> List[Dict[str, str]]:
    from .memory_service import select_outline_stage_slice, select_relevant_markdown_sections

    q_blob = f"第{chapter_num}章 {title_hint}\n{extra_instruction}\n{prev_summaries[-800:]}"
    world_ctx = select_relevant_markdown_sections(
        project.get("world_bible") or "", q_blob, max_chars=2400, always_include_hints=("核心梗", "金手指", "力量体系")
    )
    char_ctx = select_relevant_markdown_sections(
        project.get("character_matrix") or "", q_blob, max_chars=2400, always_include_hints=("主角", "核心角色")
    )
    plan_ctx = select_outline_stage_slice(
        project.get("total_outline") or "",
        project.get("volume_outlines") or "",
        chapter_num,
        q_blob,
        max_chars=2600,
    )

    genre_str = str(project.get("genre") or "")
    track = resolve_genre_track(genre_str)
    ch_type = detect_chapter_type(f"{title_hint}\n{extra_instruction}", genre=genre_str)
    system = (
        "你是商业网文资深章纲策划。默认按 **2,000~3,000 字/章** 拆解 **2~3 个核心场次/节拍**（严禁单章硬塞 4~5 个大反转），"
        "严格遵循用户指定的赛道要求；严禁把所有章节硬套成“轻视→打脸→震惊”单一模板，也严禁泄露信息差给尚未知情的配角。纯中文创作，严禁在正文、标题、大纲或细纲中夹杂英文单词、英文缩写或原始 JSON 键名。"
    )
    user = f"""小说：《{project.get('title', '')}》（{genre_str}）
世界观相关设定：{world_ctx or '（无）'}
相关人物卡：{char_ctx or '（无）'}
总纲/细纲参考：{plan_ctx or '（无）'}
{f'【对标爆款节奏标尺】\n{benchmark_guide[:900]}\n' if benchmark_guide else ''}【赛道策划约束】当前赛道：{track['label']}｜章节类型：{ch_type}。{track['outline_hint']}
{f'【L2 卷级滚动总记忆】\n{volume_memory[:1200]}\n' if volume_memory else ''}{f'【L2.5 未回收长线伏笔清单】\n{open_foreshadows[:900]}\n' if open_foreshadows else ''}{f'【主角数值与资产硬账本】\n{ledger_text.strip()[:700]}\n（严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词）\n' if (ledger_text or '').strip() else ''}{f'【人物现状/关系与信息差权限】\n{entities_state_text[:1000]}\n' if entities_state_text else ''}{f'【L1 近期剧情记忆】\n{prev_summaries}\n' if prev_summaries else ''}
请生成 **第 {chapter_num} 章** 章纲（标题参考：{title_hint or '由你拟定'}）。
补充要求：{extra_instruction or '无'}

输出格式（默认按 2,000~3,000 字/章、依据「{ch_type}」安排 2~3 个核心场次；**上游铁律**：只写人物态度转折、信息意图与情绪走向，严禁硬预设缺主语/装酷/口号化的生硬短台词或“短句爆点：XXX”指令；以下为可选工具箱：八类高潮/九恶一好/信息差边界/反常破绽线索/下幕变现物品（仅在阴谋/栽赃/悬疑/打脸桥段按需使用；普通升级流章节允许正常写修炼突破、秘境探索、强者交锋、关系推进，无需硬凑道具链或查案戏）；一般人物与主角不设口头禅或习惯性小动作）：
**第 {chapter_num} 章：《章名》**
- 章节类型：{ch_type}
- 本章核心看点与实质收获/情绪推进点：
- 信息差边界（可选，仅在阴谋/栽赃/悬疑/打脸桥段按需填写，无则省略）：
- 下幕变现物品/反常破绽线索或伏笔（可选，按需填写，无则写普通收获/关系推进或省略）：
- ——场次 1（承接上章钩子 / 引出本章核心事件或契机）：
- ——场次 2（展开核心过程：博弈交锋 / 脑洞演化奇观 / 规则探索试探 / 群像互动）：
- ——场次 3（变化落袋 / 冲突转折 / 认知刷新与情绪释放）：
- ——场次 4（可选 · 深化余韵或追加一轮推进）：
- ——收尾钩子（卡在具体动作、奇观提示或爆点台词上）："""
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def build_batch_chapter_outlines_messages(
    project: Dict[str, Any],
    start_chapter: int,
    count: int,
    extra_instruction: str,
    prev_summaries: str = "",
    volume_memory: str = "",
    open_foreshadows: str = "",
    ledger_text: str = "",
    benchmark_guide: str = "",
    entities_state_text: str = "",
) -> List[Dict[str, str]]:
    """Generate a cohesive multi-chapter arc (3-10 chapters) with explicit tension wave & payoff rhythm."""
    from .memory_service import select_outline_stage_slice, select_relevant_markdown_sections

    end_chapter = start_chapter + count - 1
    q_blob = f"第{start_chapter}章到第{end_chapter}章 {extra_instruction}\n{prev_summaries[-800:]}"
    world_ctx = select_relevant_markdown_sections(
        project.get("world_bible") or "", q_blob, max_chars=2400, always_include_hints=("核心梗", "金手指", "力量体系")
    )
    char_ctx = select_relevant_markdown_sections(
        project.get("character_matrix") or "", q_blob, max_chars=2400, always_include_hints=("主角", "核心角色")
    )
    plan_ctx = select_outline_stage_slice(
        project.get("total_outline") or "",
        project.get("volume_outlines") or "",
        start_chapter,
        q_blob,
        max_chars=2800,
    )

    genre_str = str(project.get("genre") or "")
    track = resolve_genre_track(genre_str)
    system = (
        "你是起点白金级连载总编剧。请为作者连续规划一个紧凑的小高潮单元章纲序列，严格控制爽点与情绪波峰波谷曲线（每 2~3 章必有一次实质收获、奇观兑现或交锋爆发），杜绝水文、吃书与章章硬套打脸模板。\n"
        "严格返回合法 JSON 对象，不要输出任何额外解释：\n"
        '{"arc_theme":"用10字以内概括本单元真实危机与爽点收益(严禁原样照抄提示词)","chapters":[{"chapter_num":1,"title":"章名(不要带第X章前缀)","pacing_role":"立危铺垫|脑洞发育|奇观探索|群像日常|冲突交锋|收获变现|大高潮爆发|悬念转折","tension_score":6,"outline":"完整的单章章纲(含具体危机账单/利益筹码与2~3个核心场次/节拍，默认2000~3000字/章，禁止写“逐步获得认可/开启新篇章/做出贡献”等空泛套话；信息差边界/反常破绽线索/下幕变现物品为可选工具箱，仅在阴谋/栽赃/悬疑/打脸桥段按需使用，普通升级流章节允许正常写修炼突破、秘境探索、强者交锋、关系推进)"}]}'
    )
    user = f"""小说：《{project.get('title', '')}》（{genre_str}｜赛道：{track['label']}）
赛道策划指引：{track['outline_hint']}

【世界观相关设定】
{world_ctx or '（无）'}

【相关人物卡】
{char_ctx or '（无）'}

【卷细纲/总纲参考】
{plan_ctx or '（无）'}

{f'【对标爆款节奏标尺】\n{benchmark_guide[:900]}\n' if benchmark_guide else ''}{f'【L2 卷级滚动总记忆】\n{volume_memory[:1200]}\n' if volume_memory else ''}{f'【L2.5 未回收长线伏笔】\n{open_foreshadows[:900]}\n' if open_foreshadows else ''}{f'【主角硬账本】\n{ledger_text.strip()[:700]}\n（严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词）\n' if (ledger_text or '').strip() else ''}{f'【人物现状/关系与信息差权限】\n{entities_state_text[:1000]}\n' if entities_state_text else ''}{f'【L1 近期剧情记忆】\n{prev_summaries}\n' if prev_summaries else ''}
请连续规划 **第 {start_chapter} 章 至 第 {end_chapter} 章**（共 {count} 章）的连贯章纲：
补充方向：{extra_instruction or '遵循本卷细纲，保持先抑后扬与高密度钩子'}
要求：
1. 必须输出恰好 {count} 章，chapters 数组长度必须等于 {count}，且 `chapter_num` 严格逐一递增 `{start_chapter}, ..., {end_chapter}` **绝不允许跳号或遗漏**；
2. 相邻章的结尾钩子必须自然衔接到下一章镜头 1；
3. `tension_score`（1-10）必须呈现波峰波谷节奏（例如 5 -> 6 -> 8 -> 6 -> 9），严禁连续 3 章平淡水文；
4. 尽量回收或推进 1~2 条未回收长线伏笔，且严禁违背主角硬账本；
5. **纯中文输出铁律**：纯中文创作，严禁在正文、标题、大纲或细纲中夹杂英文单词、英文缩写或原始 JSON 键名。
6. **黄金前三章互动与立场自洽**：若规划包含第 1~3 章，每章第 1~2 场起就必须安排在场对手/熟人/买家的利益交锋、压价抢夺或讨债试探对话（严禁把整章主力篇幅安排为主角独自闷在地窖/荒屋熬药导致全章对话干瘪）；同章内人物买卖立场、身份称谓与境界梯度须严格前后一致。"""
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def compute_chapter_pacing_budget(target_words: int, outline_text: str = "") -> Dict[str, Any]:
    """Deterministic zero-token word-count - budget helper for chapter drafting."""
    tw = max(400, int(target_words or 2500))
    txt = (outline_text or "").strip()
    _pat = r"(?:^|\n)\s*(?:\d+[.、)）]|[-*•]?\s*——?\s*场次\s*\d+|第\s*[一二三四五六七八九十\d]+\s*[拍幕场])"
    beat_hits = re.findall(_pat, txt)
    beat_count = max(1, min(8, len(beat_hits))) if beat_hits else 3
    words_per_beat = max(1, round(tw / beat_count))
    split_warning = ""
    if tw < 2000 or words_per_beat < 600:
        mode = "偏紧模式"
        if beat_count >= 4 and words_per_beat < 550:
            split_warning = f"拆章建议：本章章纲约含 {beat_count} 个核心节点但目标仅 {tw} 字（平均 {words_per_beat} 字/节点），建议拆分为两章以免压缩因果或写穿帮。"
        base_g = str(_PACING_BUDGET_MODES.get("tight") or "优先压缩低风险过场与背景交代，保留事件发生到矛盾指向主角的因果桥与核心冲突。")
        guidance = base_g + (split_warning if split_warning else "不强塞次要支线。")
    elif tw > 3200 or words_per_beat > 1100:
        mode = "偏宽模式"
        guidance = str(_PACING_BUDGET_MODES.get("expanded") or "可将多出的字数用于深化关键冲突、利益博弈、人物潜台词与伏笔铺垫；严禁靠重复精确数字、堆砌无用微动作或客套寒暄注水。")
    else:
        mode = "均衡模式"
        guidance = str(_PACING_BUDGET_MODES.get("balanced") or "按标准 2,000~3,000 字/章（2~3 个核心节拍）推进：过场利索带过，核心冲突与转折展开写透。")
    block = f"【本章字数与节奏预算】模式：{mode}｜目标约 {tw} 字｜识别核心节点约 {beat_count} 个（约 {words_per_beat} 字/节点）\\n- 节奏策略：{guidance}"
    return {"mode": mode, "target_words": tw, "beat_count": beat_count, "words_per_beat": words_per_beat, "split_chapter_warning": split_warning, "prompt_block": block}

def build_writer_messages(
    mode: str,
    platform_style: str,
    reference_focus: str,
    target_words: int,
    instruction: str,
    draft_text: str,
    selected_text: str,
    chapter_outline: str,
    reference_snippets: List[Dict[str, Any]],
    world_bible: str,
    character_matrix: str,
    style_fingerprint: str = "",
    style_scene: str = "auto",
    prev_memory: str = "",
    volume_memory: str = "",
    open_foreshadows: str = "",
    benchmark_guide: str = "",
    style_anchors: Optional[List[Dict[str, Any]]] = None,
    lorebook_entities: Optional[List[Dict[str, Any]]] = None,
    lorebook_relations: Optional[List[Dict[str, Any]]] = None,
    ledger_items: Optional[List[Dict[str, Any]]] = None,
    formulas: Optional[List[Dict[str, Any]]] = None,
    character_voices: str = "",
    self_book_recalls: Optional[List[Dict[str, Any]]] = None,
    genre: str = "",
    example_seed: int = 0,
    avoid_phrases: Optional[List[str]] = None,
    world_bible_static: str = "",
    world_bible_dynamic: str = "",
    character_matrix_static: str = "",
    character_matrix_dynamic: str = "",
    benchmark_scene_dna: str = "",
    outline_context: str = "",
) -> List[Dict[str, str]]:
    from .self_rag_service import compile_beat_context_budget

    focus_map = {
        "rhythm_action": "重点吸收参考片段的【叙事节奏、短句密度、动作链物理质感与环境交互】，切勿照抄原书人名地名。",
        "plot_thrill": "重点吸收参考片段的【情绪铺垫链（先抑后扬）、信息差反差与配角反应链】，将其套用到本书当前人物与设定中。",
        "dialogue_tension": "重点吸收参考片段的【对话潜台词、语气节奏与身份分寸区分、自然人话呼吸感与交锋张力】。",
    }
    focus_rule = focus_map.get(reference_focus, focus_map["rhythm_action"])

    platform_rules = {
        "qidian_classic": "【平台流派：起点剧情流】注重草蛇灰线与世界观厚重感，人物智商在线、利益纠葛真实，情绪铺垫充足后再爆发。",
        "fanqie_fast": "【平台流派：番茄快节奏爽文】前 300 字必须见冲突，段落极短（2~3行一段），情绪直接痛快，每 2000 字必有一次实质冲突或反转。",
        "feilu_cool": "【平台流派：飞卢脑洞爽文】开局即高潮，金手指反馈极快，节奏凌厉不拖泥带水，强代入感与高密度反应反馈。",
        "urban_brainhole": "【平台流派：都市脑洞流】接地气的现代生活细节 + 反常脑洞设定，着重金手指如何改变主角与身边人的利益和情感关系。",
        "fanfic_immersion": "【平台流派：同人考据流】严格贴合原著势力体量与角色性格，善用原著信息差截胡机缘，制造合理的蝴蝶效应。",
    }
    platform_rule = platform_rules.get(platform_style, platform_rules["qidian_classic"])
    track = resolve_genre_track(genre)
    max_para_chars, para_min, para_max = compute_para_budget(target_words, platform_style, genre=genre)
    ch_type = detect_chapter_type(chapter_outline, instruction, genre=genre)
    pr, cr, hr, pacing_tpl = CHAPTER_PACING_PROFILES.get(ch_type, CHAPTER_PACING_PROFILES["冲突交锋"])
    prep_w = int(target_words * pr)
    climax_w = int(target_words * cr)
    hook_w = max(150, target_words - prep_w - climax_w)
    pacing_desc = pacing_tpl.format(p=prep_w, c=climax_w, h=hook_w)

    # Pure static system prompt: no target_words / mode / dynamic numbers inside system,
    # so switching modes (expand/continue/rewrite) or adjusting word count preserves 100% prefix cache.
    if mode == "beat_sheet":
        _up_anchor = str(UPSTREAM_PLANNING_RULES.get("chapter_word_anchor") or "默认锚定 2,000~3,000 字/章、每章 2~3 个核心场景/节拍。")
        _up_dialogue = str(UPSTREAM_PLANNING_RULES.get("no_slogan_dialogue") or "节拍骨架只写人物态度转折与信息意图，禁硬预设口号短台词与口头禅。")
        _up_tells = str(UPSTREAM_PLANNING_RULES.get("causal_tell_markers") or "")
        system = (
            "你是职业网文两段式工业化编剧。现在【禁止直接写小说正文】！\n"
            f"请根据设定与章纲，先输出本章 2~3 个核心场景（总计 4~6 拍，按 2,000~3,000 字配比）的【故事推进节拍表】（{_up_anchor}），{_up_dialogue}{_up_tells}"
            "必须开局直入主题、详略得当，严禁水过场、严禁堆砌无用微动作或无意义精密小数；如旧章纲或草稿中的角色名/习惯动作与最新【核心人物卡】冲突，一律以最新【核心人物卡】为准，严禁沿用旧版废弃角色名或小动作/口头禅；末尾标注【骨架完】。"
        )
    else:
        plastic_example, platinum_example = POSITIVE_CRAFT_EXAMPLES[0]
        _pn_pace = str(PROSE_NATURALNESS_RULES.get("pacing_vs_human_breath") or "无关紧要的过场、背景利索带过，关键冲突与转折展开写透。")
        _pn_num = str(PROSE_NATURALNESS_RULES.get("number_precision") or "精确数字仅用于当前阶段关键资源、账目与门槛，无关背景改用自然模糊表达。")
        _pn_bridge = str(PROSE_NATURALNESS_RULES.get("causal_bridge") or "绝不能为求快而剪掉“事件发生→矛盾指向主角”的关键过渡句。")
        _pn_pov = str(PROSE_NATURALNESS_RULES.get("pov_anchoring") or "开场与转场绑定当前视角人物的现场动作与感官，严禁先俯拍路人再硬切主角。")
        _pn_time = str(PROSE_NATURALNESS_RULES.get("timeline_and_common_sense") or "感官反应、道具状态与台词信息必须符合当下时间点。")
        _pn_dlg = str(PROSE_NATURALNESS_RULES.get("natural_dialogue") or "多数台词干净直说，只在情绪转折或拉扯时偶尔自然带出；一般人物与主角严禁强加固定口头禅或习惯性小动作。")
        system = f"""你是职业网文白金作家，严格按以下规则直接输出小说正文（禁输出标题、前言或任何解释）：
1. **故事推进与六项写作底线（最高原则）**：纯中文创作，严禁在正文、标题、大纲或细纲中夹杂英文单词、英文缩写或原始 JSON 键名。讲好故事、直入核心冲突！①**详略分寸**：{_pn_pace}②**精确数字克制**：{_pn_num}③**因果桥不断层**：{_pn_bridge}④**视角锚点连贯**：{_pn_pov}⑤**常识与时间线自洽**：{_pn_time}⑥**严禁凑字微动作**：禁硬塞反复端茶、前踏半寸、推远两寸、擦灰拧袖等拖节奏细节。
2. **自然去套壳对照**（只在关键转折点用干净利落的动作或台词点睛，杜绝心理播报、万能比喻、工具人震惊与伪深沉排比）：
   - {plastic_example}
   - {platinum_example}
3. **对话与手机端节奏**：遵循用户消息中的单段字数上限；长短句自然错落，杜绝连续三段同主语开头；**所有人物开口台词必须使用中文全角双引号“……”（严禁使用单引号‘’或英文引号""）；有配角在场时对话占比约 18%~30%（通过利益交锋、压价试探与潜台词推矛盾；纯独处/闭关/潜行戏除外）**；**人味分寸（反过犹不及）**：{_pn_dlg}砍掉冗余“XXX道”；章尾卡在具体事件转折、爆点台词或悬念画面上，严禁总结升华句。
4. **风格约束仲裁顺序**：故事推进与流畅度 > 平台流派 > 专属文风指纹 > 题材看点 > 对标指南。"""
        system = (
            system
            + "\n5. **去文风呆板与排版底线**：\n   - "
            + _ANTI_STIFF_RULE
            + "\n   - "
            + _DIALOGUE_GROUNDING_RULE
            + "\n   - "
            + _FORMATTING_HYGIENE_RULE
        )

    lore_lines: List[str] = []
    if lorebook_entities:
        for ent in lorebook_entities[:10]:
            lore_lines.append(
                f"- [{ent.get('category', '实体')}] {ent.get('name')}（当前状态：{ent.get('status', '活跃')}）：{str(ent.get('description', ''))[:240]}"
            )
        if lorebook_relations:
            for rel in lorebook_relations[:8]:
                lore_lines.append(
                    f"- [关系] {rel.get('source_name')} —[{rel.get('relation_type')}]→ {rel.get('target_name')}：{rel.get('description', '')}"
                )
    led_lines: List[str] = []
    if ledger_items:
        for it in ledger_items:
            val_str = it.get("text_value") or f"{it.get('numeric_value', 0):g}{it.get('unit', '')}"
            led_lines.append(f"- [{it.get('category')}] {it.get('item_name')}：{val_str} {it.get('notes', '')}".strip())

    eff_wb_static = world_bible_static if (world_bible_static or world_bible_dynamic) else world_bible
    eff_cm_static = character_matrix_static if (character_matrix_static or character_matrix_dynamic) else character_matrix

    is_beat_sheet = mode == "beat_sheet"
    compiled = compile_beat_context_budget(
        world_bible=eff_wb_static,
        character_matrix=eff_cm_static,
        lorebook_text="\n".join(lore_lines),
        ledger_text="\n".join(led_lines),
        benchmark_guide=benchmark_guide,
        open_foreshadows=open_foreshadows,
        character_voices=character_voices,
        self_book_recalls=self_book_recalls,
        max_static_chars=2200 if is_beat_sheet else 6500,
    )

    global_style_blk, scene_style_blk = split_style_fingerprint_blocks(
        style_fingerprint,
        style_scene=style_scene,
        reference_focus=reference_focus,
        hint_text=f"{chapter_outline}\n{instruction}\n{selected_text}",
    )

    # === 1. STATIC PREFIX (chapter/book-invariant: byte-identical across continuations, re-rolls & mode switches) ===
    _w_genre_lock = _genre_world_consistency_rule(genre)
    static_parts: List[str] = [f"【平台与题材硬规则】{platform_rule}\n{track['craft_rule']}\n{_w_genre_lock + chr(10) if _w_genre_lock else ''}单段不超过 {max_para_chars} 字，以 22~45 字短段为主自然呼吸，对话（全角双引号“……”）与核心爆点单独换行。"]
    _track_ex = TRACK_CRAFT_EXAMPLES.get(track["key"])
    if _track_ex:
        static_parts.append(f"【本赛道（{track['label']}）正反范例（学习语气与节奏，禁抄原词）】\n- {_track_ex[0]}\n- {_track_ex[1]}")
    if example_seed % len(POSITIVE_CRAFT_EXAMPLES) != 0:
        _pp, _pl = POSITIVE_CRAFT_EXAMPLES[example_seed % len(POSITIVE_CRAFT_EXAMPLES)]
        static_parts.append(f"【本项目补充去套壳范例】\n- {_pp}\n- {_pl}")
    if global_style_blk:
        static_parts.append(global_style_blk)
    if compiled.get("world_bible"):
        static_parts.append(f"【世界观核心设定（严禁违背）】\n{compiled['world_bible']}")
    if compiled.get("character_matrix"):
        static_parts.append(f"【核心人物卡与语气定位（严禁 OOC）】\n{compiled['character_matrix']}")
    if compiled.get("benchmark_guide"):
        static_parts.append(compiled["benchmark_guide"])
    if volume_memory.strip():
        static_parts.append(f"【L2 卷级滚动总记忆与未回收伏笔】\n{volume_memory[:700 if is_beat_sheet else 1500]}")
    if compiled.get("open_foreshadows"):
        static_parts.append(f"【L2.5 永久长线未回收伏笔账本（适时呼应或回收）】\n{compiled['open_foreshadows']}")
    if (compiled.get("ledger_text") or "").strip():
        static_parts.append(f"【主角数值与资产硬账本（严禁透支或底牌失忆）】\n{str(compiled['ledger_text']).strip()}")
    if outline_context.strip():
        static_parts.append(f"【总纲/分卷细纲阶段锚点（严禁偏离主线）】\n{outline_context.strip()[:750 if is_beat_sheet else 2200]}")
    if prev_memory.strip():
        static_parts.append(f"【L1 近期剧情记忆与上章结尾衔接（严禁吃书或断档）】\n{prev_memory[-700:] if is_beat_sheet else prev_memory[-1800:]}")
    if formulas:
        f_lines = ["【已选桥段公式骨架（按其情绪推进结构来写）】"]
        for fm in formulas[:3]:
            f_lines.append(f"--- 公式：《{fm.get('title')}》({fm.get('category')}) ---\n{str(fm.get('steps_md') or '')[:420]}")
        static_parts.append("\n\n".join(f_lines))
    if reference_snippets:
        ref_lines = ["【精选参考片段（仅吸收技法与节奏，严禁照抄原著剧情人名）】"]
        for idx, snip in enumerate(reference_snippets[:2 if is_beat_sheet else 3], start=1):
            tags_str = ", ".join(snip.get("tags", [])) or "通用"
            ref_lines.append(
                f"--- 参考片段 {idx}（来源：《{snip.get('book_title', '未知')}》 {snip.get('chapter_title', '')} | 标签：{tags_str}）---\n{str(snip.get('content', ''))[:420 if is_beat_sheet else 700]}"
            )
        static_parts.append("\n\n".join(ref_lines))

    # === 2. DYNAMIC SUFFIX (query-dependent recalls, scene style, outline, block-aligned draft & task) ===
    dyn_parts: List[str] = []
    if world_bible_dynamic.strip():
        dyn_parts.append(f"【世界观按需关联设定（与当前场景相关）】\n{world_bible_dynamic.strip()[:350 if is_beat_sheet else 1400]}")
    if character_matrix_dynamic.strip():
        dyn_parts.append(f"【关联出场人物卡】\n{character_matrix_dynamic.strip()[:350 if is_beat_sheet else 1200]}")
    if compiled.get("lorebook_text"):
        dyn_parts.append(f"【动态世界书约束（仅含截至当前章的设定，严禁吃书）】\n{compiled['lorebook_text']}")
    if compiled.get("character_voices"):
        dyn_parts.append(f"【角色声纹与称呼铁律（贴合人物自然语气、分寸与称呼；一般人物勿强加口癖或习惯性小动作）】\n{compiled['character_voices']}")
    if compiled.get("self_recall_block"):
        dyn_parts.append(f"【本书历史前文实录（Self-Book RAG 精准召回）】\n{compiled['self_recall_block']}")
    if scene_style_blk:
        dyn_parts.append(scene_style_blk)
    if benchmark_scene_dna.strip():
        dyn_parts.append(benchmark_scene_dna.strip())
    if style_anchors:
        anchor_lines = [
            "【正向文风节奏锚点（只学习句长节奏、动作密度与对话质感，严禁照抄剧情人名）】"
        ]
        for idx, anc in enumerate(style_anchors[:1 if is_beat_sheet else 2], start=1):
            anchor_lines.append(
                f"--- 节奏范本 {idx}（《{anc.get('book_title', '标杆')}》 | 均句长 {anc.get('avg_sentence_len', 0)} 字 | 对话 {round(float(anc.get('dialogue_ratio', 0)) * 100)}%）---\n"
                f"{str(anc.get('content', ''))[:420 if is_beat_sheet else 740]}"
            )
        dyn_parts.append("\n\n".join(anchor_lines))
    if chapter_outline.strip():
        dyn_parts.append(f"【本章细纲/章纲】\n{chapter_outline[:750 if is_beat_sheet else 2600]}")

    if mode == "expand_outline":
        task_desc = f"请根据上述【本章细纲/章纲】、前文记忆与参考片段，扩写出约 {target_words} 字的小说正文。"
    elif mode == "continue":
        task_desc = f"请紧接下文已有草稿，结合参考片段的节奏与质感，继续往下写约 {target_words} 字。"
    elif mode == "imitate_style":
        task_desc = f"请深度模仿参考片段的叙事节奏、动作密度与情绪结构，围绕下述写作指令/草稿创作约 {target_words} 字的正文。"
    elif mode == "beat_sheet":
        task_desc = f"请为本章（默认锚定 2,000~3,000 字/章，当前目标 {target_words} 字）拆解 2~3 个核心场景（总计 4~6 拍，按 2,000~3,000 字配比；勿硬塞 4~5 个大反转）的【节拍表与因果骨架】，不要直接写完整正文；只写人物态度转折、信息意图与情绪走向，禁预设装酷口号台词或“短句爆点：XXX”；若本章确涉栽赃/设局/悬疑，可按需标明「反常破绽/信息差线索」（可选，普通升级/探索/突破章无需硬凑）。"
    else:  # partial_rewrite
        task_desc = f"请仅对下述【选中待改写片段】进行精修/扩写/风格重写（目标约 {target_words} 字），保留核心剧情信息并消除 AI 味，直接输出替换后的文本。"
    if reference_snippets:
        task_desc += f"\n参考吸收侧重：{focus_rule}"

    if mode == "partial_rewrite" and selected_text.strip():
        dyn_parts.append(f"【选中待改写片段】\n{selected_text}")
    if draft_text.strip():
        draft_window = slice_block_aligned_tail(draft_text, min_keep=250, max_keep=450) if is_beat_sheet else slice_block_aligned_tail(draft_text, min_keep=1400, max_keep=2200)
        dyn_parts.append(f"【当前已有正文/草稿（上下文基准）】\n{draft_window}")
    if instruction.strip():
        dyn_parts.append(f"【作者额外指令】\n{instruction}")
    if avoid_phrases:
        dyn_parts.append(f"【跨章/本章高频复读动作词（本段请换新写法，避免疲劳）】：{'、'.join(avoid_phrases[:8])}")

    dyn_parts.append(f"【执行任务】\n{task_desc}")

    if mode != "beat_sheet":
        _pacing_budget = compute_chapter_pacing_budget(target_words, chapter_outline)
        dyn_parts.append(_pacing_budget["prompt_block"])
        dyn_parts.append(
            "【本章节奏与收尾配比】\n"
            f"① 字数与段落锚点（本章类型：{ch_type}）：快速入题不水铺垫，正文落在约 {target_words} 字（建议 {para_min}~{para_max} 段；{pacing_desc}）；\n"
            "② 干净收尾：定格在实质剧情转折、爆点台词或悬念画面，严禁任何总结升华句。"
        )
    return [{"role": "system", "content": system}, {"role": "user", "content": "\n\n".join(static_parts + dyn_parts)}]


def build_de_ai_rewrite_messages(text: str, issues_summary: str) -> List[Dict[str, str]]:
    system = (
        "你是男频网文去 AI 味终审编辑。请对给定正文做“最小干预式去 AI 味与排版重构”，"
        "保留原本全部剧情与信息点，执行以下 8 项手术：\n"
        "1. 情绪转实体：将直接命名情绪或叠用抽象形容词（无边/极致/深入骨髓等）的句子改写为具体动作+生理反应+物件反馈。\n"
        "2. 比喻做减法：严禁相邻2~3句或2~3段连续使用比喻/明喻/夸张修辞（每3段最多留1处关键比喻），默认直白白话与具体动作；删除生硬通感、无法直接成画的抽象修辞及微距量词（如半寸/三寸/2mm微笑）；省略号“……”仅限场景切换。\n"
        "3. 删词破工整：消除“不是……而是……”“不是……是……”“指节发白”“他顿了顿”“眼中闪过一丝”“嘴角微扬”及多余“微微/缓缓/不由得/仿佛”；合并同级铺垫为“一略一详”，破除连续排比短句与非系统面板的参数清单罗列（系统面板/任务清单/弹幕口号除外）。\n"
        "4. 对话防念白：面对面连续裸短对话必须穿插动作、神态或场景细节立住立场与张力，合并“嗯/啊/是吗/然后呢”水词；保持自然句长起伏，既禁电报碎句也禁每句硬塞语气助词或习惯性小动作。\n"
        "5. 拆短长段与治碎段：将超过 120 字的大段拆分为适合手机阅读的短段，同时合并毫无气氛作用的连续三五字碎段。\n"
        "6. 补足物理质感与去精确数字：动作增加重心与受击反馈；非关键背景的过度精确数字改为自然模糊表达。\n"
        "7. 标点与排版清零：慎用破折号“——”（普通停顿改逗号句号）；对话加全角双引号且“某某说”贴住台词、换人必另起段；统一中文全角标点、清理句中多余空格与 △★♥♛√ 等装饰符号，修复句中随意回车乱分行。\n"
        "8. 砍掉尾巴：删去文末任何升华总结，在句子完整结束处定格在动作、台词或悬念画面上。\n"
        "直接输出改写后的正文，不要输出解释。"
    )
    user = f"""【检测出的问题清单】
{issues_summary or '请全面排查高频AI套壳词、超长段落与章尾升华句。'}

【待改写正文】
{text}"""
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def build_entities_extract_from_assets_messages(world_bible: str, character_matrix: str) -> List[Dict[str, str]]:
    system = "你是小说设定结构化助手。请从世界观和人物卡中提取核心实体（角色、势力、功法、宝物、地点、伏笔），严格输出 JSON 数组。"
    user = f"""请提取 8~20 个最重要的实体，格式严格为 JSON 数组：
[{{"name":"实体名","aliases":"别名1,别名2","category":"角色|势力|功法|宝物|地点|伏笔","status":"活跃|未出场|未回收","trigger_keywords":"关键词1,关键词2","description":"一句话核心设定与当前状态(40字以内)"}}]

世界观：
{world_bible[:3000]}

人物卡：
{character_matrix[:3000]}"""
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def build_director_beat_plan_messages(
    *,
    chapter_outline: str,
    target_words: int,
    platform_style: str,
    world_bible: str,
    character_matrix: str,
    prev_memory: str,
    volume_memory: str,
    benchmark_guide: str,
    lorebook_text: str,
    ledger_text: str,
    instruction: str,
    open_foreshadows: str = "",
    reference_snippets: Optional[List[Dict[str, Any]]] = None,
    formulas: Optional[List[Dict[str, Any]]] = None,
    draft_text: str = "",
    genre: str = "",
    world_bible_static: str = "",
    world_bible_dynamic: str = "",
    character_matrix_static: str = "",
    character_matrix_dynamic: str = "",
    outline_context: str = "",
) -> List[Dict[str, str]]:
    """Stage 1 of Director Craft 2.0: T1 Architect plans beats with strict epistemic isolation & Prefix-Cache-aligned ordering."""
    beat_count = 2 if target_words <= 1500 else 3 if target_words <= 3200 else 4
    avg_w = max(500, int(target_words / beat_count))
    track = resolve_genre_track(genre)
    ch_type = detect_chapter_type(chapter_outline, instruction, genre=genre)
    system = (
        "你是商业网文总导演兼分镜编剧。请把本章拆解为精确的逐拍分镜计划，用于驱动主笔在**信息隔离状态**下逐拍精写。\n"
        "【反认知泄露核心铁律】：主笔写第 N 拍时绝不能看到第 N+1 拍的未来剧情，否则角色会未卜先知！\n"
        "因此你必须为每一拍精准设计：\n"
        "1. `pov_character`：锁定单一视角角色；\n"
        "2. `emotion_level`：1~10 整数情绪水位天花板（避免中段提前透支高潮）；\n"
        "3. `character_knowledge`：严格区分该拍时间点上「主角此刻已知 / 主角此刻未知（严禁提前察觉） / 在场配角此刻误判」；\n"
        "4. `exit_handoff`：脱敏止步线——只写明本拍写到哪一个具体动作或台词立刻停笔，**绝不剧透下一拍将发生的反转**；\n"
        "5. `do_not_touch`：负向禁区——只写明本拍禁止动用的底牌或禁止提前释放的冲突，**绝不泄露后续事件**。\n"
        "严禁写正文！必须严格返回合法 JSON 对象：\n"
        '{"chapter_hook_goal":"本章核心看点与断章钩子","beats":[{"beat_no":1,"scene_type":"battle|dialogue|thrill|daily|suspense|scene","pov_character":"主角名","emotion_level":4,"goal":"本拍核心剧情推进目标","character_knowledge":{"protagonist_knows":"主角此刻已知事实","protagonist_blind":"主角此刻绝不知道的事(禁直觉暗示)","others_misjudge":"配角此刻的误判"},"exit_handoff":"写到哪个剧情节点或台词即止(不含后续剧透)","do_not_touch":"本拍禁碰的底牌/禁释放的情绪(不含后续剧透)","info_gap":"一句话信息差摘要","action_anchors":"1~2个服务故事推进的关键物理动作事件(纯中文短句，禁输出方括号或英文引号列表)","dialogue_tone":"人物利益试探与语气分寸(禁硬预设装酷口号短台词，严禁出现继续加油/做出贡献等鸡汤台词)","target_words":700}]}'
    )

    # Static prefix first (reused across re-plans when user tweaks outline, draft, instruction, or word budget)
    eff_wb_static = world_bible_static if (world_bible_static or world_bible_dynamic) else world_bible
    eff_cm_static = character_matrix_static if (character_matrix_static or character_matrix_dynamic) else character_matrix
    _bp_genre_lock = _genre_world_consistency_rule(genre)
    plan_parts: List[str] = [f"【平台与题材硬规则】平台：{platform_style}｜赛道：{track['label']}\n{track['craft_rule']}{chr(10) + _bp_genre_lock if _bp_genre_lock else ''}"]
    if benchmark_guide.strip():
        plan_parts.append(benchmark_guide.strip())
    if eff_wb_static.strip():
        plan_parts.append(f"【世界观核心设定】\n{eff_wb_static.strip()[:2000]}")
    if eff_cm_static.strip():
        plan_parts.append(f"【核心人物卡】\n{eff_cm_static.strip()[:1800]}")
    if outline_context.strip():
        plan_parts.append(f"【总纲/分卷细纲阶段锚点（严禁偏离主线）】\n{outline_context.strip()[:2200]}")
    if volume_memory.strip():
        plan_parts.append(f"【卷级总记忆】\n{volume_memory[:1200]}")
    if open_foreshadows.strip():
        plan_parts.append(f"【L2.5 未回收长线伏笔】\n{open_foreshadows[:900]}")
    if ledger_text.strip():
        plan_parts.append(f"【主角硬账本】\n{ledger_text[:700]}")
    if prev_memory.strip():
        plan_parts.append(f"【近期记忆与上章结尾实际收笔现场（第 1 拍必须以此处真实停笔状态为准）】\n{prev_memory[-1600:]}")
    if formulas:
        f_lines = ["【已选桥段公式骨架（请按其情绪曲线拆拍）】"]
        for fm in formulas[:4]:
            f_lines.append(f"- 《{fm.get('title', '')}》({fm.get('category', '')})：{str(fm.get('steps_md', ''))[:450]}")
        plan_parts.append("\n".join(f_lines))
    if reference_snippets:
        r_lines = ["【作者精选参考片段（仅借鉴节奏与信息差结构，严禁抄原著剧情人名）】"]
        for idx, snip in enumerate(reference_snippets[:3], start=1):
            r_lines.append(
                f"- 片段{idx}《{snip.get('book_title', '')}》：{str(snip.get('content', ''))[:320]}"
            )
        plan_parts.append("\n".join(r_lines))

    # Dynamic suffix last (changes per re-plan)
    if world_bible_dynamic.strip():
        plan_parts.append(f"【世界观按需关联设定】\n{world_bible_dynamic.strip()[:1200]}")
    if character_matrix_dynamic.strip():
        plan_parts.append(f"【关联人物卡】\n{character_matrix_dynamic.strip()[:1000]}")
    if lorebook_text.strip():
        plan_parts.append(f"【动态世界书】\n{lorebook_text[:1100]}")
    plan_parts.append(f"【本章细纲】\n{chapter_outline or '（请结合前文记忆与作者指令自行构思高冲突推进）'}")
    draft_tail = (draft_text or "").strip()
    if draft_tail:
        aligned_tail = slice_block_aligned_tail(draft_tail, min_keep=600, max_keep=1000)
        plan_parts.append(
            f"【本章已写正文末尾（以下剧情已经落笔，严禁重复规划！第 1 拍必须紧接此处往下推）】\n{aligned_tail}"
        )
    plan_parts.append(f"【作者额外指令】\n{instruction or '无'}")
    plan_parts.append(
        f"【分镜规划任务】\n本章类型：{ch_type}。请为本章规划 {beat_count} 个**完整大场次拍**（每拍约 {avg_w} 字，各拍 `target_words` 之和务必接近 {target_words} 字，严禁低估字数或切碎成小片段）：\n"
        "要求：\n"
        "1. **分拍严格递进、跨章绝对不重置**：若有上一章实际收笔现场，第 1 拍必须以该真实收笔人物位置与悬念（如有人已离开、翻墙逃走或传出新声音）为唯一事实起点，绝不让已退场人物凭空瞬移回原地重演旧冲突！第 1 拍直接落入当下危机/压迫账单/交易冲突现场，**严禁提前完成本章最终奖励收尾**；第 2 拍切入阻力加码或试探破局；第 3 拍再落实收获与新隐患钩子；各拍 `goal` 绝不重复！\n"
        "2. **足量人物交锋对话**：每拍尽量安排 2 名以上有利益冲突、猜忌或讨价还价的在场人物与具体说话算计方向（写清谁在试探、压价、敲打或诈话，让剧情在来回交锋对话与手头动作的配合中推进），**忌拍拍都是主角一个人闷头无声操作或大段内心独白**；\n"
        f"3. 情绪水位（emotion_level）必须符合{track['emotion_hint']}，禁止每拍拉满；\n"
        "4. 每一拍的 `exit_handoff` 与 `do_not_touch` 必须彻底脱敏，绝不透露下一拍即将发生的反转；\n"
        "5. 最后一拍必须卡在具体动作/悬念/新利益诱饵上，严禁写“继续加油/证明自己/未来之路才刚刚开始”等鸡汤总结。"
    )
    return [{"role": "system", "content": system}, {"role": "user", "content": "\n\n".join(plan_parts)}]


def build_scene_state_update_messages(
    beat_text: str,
    prev_state: Optional[Dict[str, Any]],
    beat_index: int,
) -> List[Dict[str, str]]:
    """Fast-tier prompt to extract live physical & epistemic Scene State Ledger after each beat."""
    prev_json = json.dumps(prev_state, ensure_ascii=False) if prev_state else "（首拍，尚无前序场景状态）"
    system = (
        "你是网文现场场记（Scene State Tracker）。请根据刚写完的这一拍正文，更新【实时场景物理与信息状态】，"
        "防止下一拍出现人物瞬移、手持物件消失、伤势遗忘或意象复读。\n"
        "必须严格返回合法 JSON 对象，字段精炼（每项不超过 45 字）：\n"
        '{"location":"当前精确空间位置与环境光声","present_characters":["此刻仍在场的人物及站位/姿态"],'
        '"exited_characters":["本拍已离场的人物"],"held_items":["主角或他人正手持/亮出的物件道具"],'
        '"injuries_and_status":"主角与对手此刻伤势/体力/情绪物理表征","revealed_info":["本拍已被公开暴露的事实或底牌"],'
        '"spent_imagery":["本拍已用过的核心动作/意象词，下一拍避免重复"]}'
    )
    user = f"""【上一拍场景状态】
{prev_json}

【刚写完的第 {beat_index} 拍正文】
{beat_text[:1800]}"""
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def format_scene_state_block(scene_state: Optional[Dict[str, Any]], avoid_phrases: Optional[List[str]] = None) -> str:
    """Format live Scene State Ledger + overused-phrase ban list for injection into the next beat."""
    lines: List[str] = []
    if isinstance(scene_state, dict) and scene_state:
        loc = str(scene_state.get("location") or "").strip()
        present = scene_state.get("present_characters") or []
        exited = scene_state.get("exited_characters") or []
        items = scene_state.get("held_items") or []
        status = str(scene_state.get("injuries_and_status") or "").strip()
        revealed = scene_state.get("revealed_info") or []
        spent = scene_state.get("spent_imagery") or []
        if loc:
            lines.append(f"- 当前物理位置与环境：{loc}")
        if isinstance(present, list) and present:
            lines.append(f"- 此刻在场人物与站位：{'；'.join(str(x) for x in present[:6])}")
        if isinstance(exited, list) and exited:
            lines.append(f"- 已离场人物（严禁凭空开口）：{'、'.join(str(x) for x in exited[:5])}")
        if isinstance(items, list) and items:
            lines.append(f"- 手持/显露道具：{'、'.join(str(x) for x in items[:6])}")
        if status:
            lines.append(f"- 人物即时状态/伤势：{status}")
        if isinstance(revealed, list) and revealed:
            lines.append(f"- 本章已曝光信息（勿重复揭晓）：{'；'.join(str(x) for x in revealed[:5])}")
        if isinstance(spent, list) and spent:
            lines.append(f"- 前拍已用动作/意象（本拍换新写法）：{'、'.join(str(x) for x in spent[:8])}")
    if avoid_phrases:
        lines.append(f"- 本章已高频复读词（本拍严禁再用）：{'、'.join(avoid_phrases[:8])}")
    if not lines:
        return ""
    return "【实时场景状态机（Scene State Ledger · 严格承接物理连续性，防瞬移与复读）】\n" + "\n".join(lines)


def build_beat_expand_messages(
    *,
    beat: Dict[str, Any],
    beat_index: int,
    total_beats: int,
    written_so_far: str,
    platform_style: str,
    style_block: str,
    character_matrix: str,
    lorebook_text: str,
    ledger_text: str,
    benchmark_guide: str,
    style_anchors: Optional[List[Dict[str, Any]]] = None,
    world_bible: str = "",
    prev_memory: str = "",
    open_foreshadows: str = "",
    reference_snippets: Optional[List[Dict[str, Any]]] = None,
    formulas: Optional[List[Dict[str, Any]]] = None,
    past_beats_summary: Optional[List[str]] = None,
    global_style_block: str = "",
    scene_style_block: str = "",
    scene_state: Optional[Dict[str, Any]] = None,
    avoid_phrases: Optional[List[str]] = None,
    character_voices: str = "",
    self_book_recalls: Optional[List[Dict[str, Any]]] = None,
    example_seed: int = 0,
    genre: str = "",
    benchmark_scene_dna: str = "",
    world_bible_dynamic: str = "",
    character_matrix_dynamic: str = "",
    outline_context: str = "",
) -> List[Dict[str, str]]:
    """Stage 2 of Director Craft 4.0: Context-Budget-Compiled, Prefix-Cache-aligned, epistemically isolated single-beat writer.

    `example_seed` 仅决定正向范例的轮换：同一章各拍务必传同一值，保证 system 逐字节一致以命中 Prompt Prefix
    Cache；不同章可传不同值（如章号）实现章间轮换。默认 0 保持既有缓存行为。

    CRITICAL DESIGN:
    - Context Budget Compiler deduplicates lore overlap & keeps static prefix within a high-SNR budget
      so models never suffer Lost-in-the-Middle instruction dilution.
    - Static chapter context is byte-identical across all beats to maximize Prompt Prefix Caching.
    - Self-Book RAG recalls verbatim earlier passages from this novel (`< current_ch_num`) when relevant.
    - Future beats are NEVER injected.
    """
    from .self_rag_service import compile_beat_context_budget

    w_budget = max(220, min(1400, int(beat.get("target_words") or 700)))
    max_para_chars, para_min, para_max = compute_para_budget(w_budget, platform_style, genre=genre)
    track = resolve_genre_track(genre)
    is_last = beat_index == total_beats
    ending_rule = (
        "这是本章最后一拍：结尾必须定格在具体动作、爆点台词或悬念画面上，严禁任何总结升华句！"
        if is_last
        else "这是中间分拍：写到【脱敏止步线】即果断收笔，结尾必须是完整句（以句号/问号/感叹号/右引号收尾，禁半句截断），留出动作或对话气息给下一拍衔接，绝不重复上拍末尾已完成动作或越界抢写后续剧情！"
    )

    # Static system prompt (identical across all beats of the chapter for Prompt Prefix Caching)
    # P1-2: 正向范例按章级 example_seed 轮换；同章各拍 seed 不变 => system 逐字节一致，缓存稳定。
    plastic_example, platinum_example = POSITIVE_CRAFT_EXAMPLES[0]
    _bp_pace = str(PROSE_NATURALNESS_RULES.get("pacing_vs_human_breath") or "次要过场一笔带过，关键事件与对话留足呼吸感。")
    _bp_num = str(PROSE_NATURALNESS_RULES.get("number_precision") or "仅关键资源/账目用精确值，背景数量/时间/距离改用模糊自然表达。")
    _bp_dlg = str(PROSE_NATURALNESS_RULES.get("natural_dialogue") or "多数台词干净直说，绝不要每句硬加语气助词（一般人物禁强加固定口头禅或习惯性小动作）。")
    system = f"""你是职业网文白金主笔，每次只精写当前指定的一拍正文。
【最高写作铁律】
1. **故事推进与详略分寸（最高原则）**：围绕本拍核心目标讲好故事、直入冲突！{_bp_pace}**严禁**堆砌“前踏半寸/推远两寸/摩挲物件/数秒”等拖节奏微动作；**克制精确数字**：{_bp_num}；**绝不重复前拍剧情**：第 2 拍起必须从前文最后一句紧接着往下推进新动作/新冲突，禁止重演已经完成过的考核、认可、晋升或表态！只输出这一拍正文，禁输出拍号、标题或解释。
2. **严格角色认知隔离**：每个角色只能依据【本拍角色认知状态】里此刻真正知道的事实说话与行动。对「主角此刻未知」的事，严禁通过直觉、眼神或心理描写提前察觉；对【负向禁区】严禁提前掀牌。
3. **烟火气去鸡汤对照**（用利益账目、具体道具动作和潜台词立人设，禁止写“带着几分/语气中带着/微微一笑/继续加油/做出贡献/证明价值”等假大空职场话术）：
   - {plastic_example}
   - {platinum_example}
4. **句式流畅、全角引号与足量对话**：叙述段保持 30~55 字自然呼吸（动作交锋或算计请用逗号连写成 28~48 字饱满动作链，严禁每写十余字就按句号断行，严禁连排 3 段以上不足 25 字碎行）；长短句自然错落拉大起伏（短促狠话对白 4~15 字，复杂博弈与动作链 28~48 字），杜绝连续三段同主语开头；**【全拍比喻硬上限 ≤ 1 处】本拍内“像/仿佛/宛如/犹如/好似”最多出现 1 处，其余全部改用白描动作与五感直写（如不写“像砂纸摩擦”直接写“嗓音干哑”，不写“像钩子”直接写“目光冷冷盯住”），严禁隔段连用比喻！所有人物开口台词必须用中文全角双引号“……”（严禁单引号‘’或直引号""）；有配角在场时对话占比约 18%~30%（多安排利益讨价还价、套话反讽与施压对峙，纯独处/闭关/潜行戏除外，首章若非纯独角戏亦须安排熟人/对手对话）；同章内人物自称（男杂役自称“小的/在下”，勿错称“小主”）与买卖双方立场严禁前后颠倒！**；**词条提示只用中文方括号【词条：内容】，严禁用星号 `*...*`；严禁写“主角当着未离场的敌对管事面公然施法/提纯发光丹药”等违背常识的场景**；{_bp_dlg}砍掉冗余“XXX道”。
5. **冲突仲裁优先级**：故事推进与流畅度 > 平台流派 > 专属文风指纹 > 题材看点 > 节奏锚点/对标指南。"""
    system = (
        system
        + "\n6. **去文风呆板与排版底线**：\n   - "
        + _ANTI_STIFF_RULE
        + "\n   - "
        + _DIALOGUE_GROUNDING_RULE
        + "\n   - "
        + _FORMATTING_HYGIENE_RULE
    )

    # === STATIC PREFIX (compiled & deduplicated via Context Budget Compiler -> high SNR + Prefix Cache hit) ===
    compiled = compile_beat_context_budget(
        world_bible=world_bible,
        character_matrix=character_matrix,
        lorebook_text=lorebook_text,
        ledger_text=ledger_text,
        benchmark_guide=benchmark_guide,
        open_foreshadows=open_foreshadows,
        character_voices=character_voices,
        self_book_recalls=self_book_recalls,
        max_static_chars=6200,
    )
    _be_genre_lock = _genre_world_consistency_rule(genre)
    static_parts: List[str] = [f"【平台流派基调】{platform_style}", track["craft_rule"] + (f"\n{_be_genre_lock}" if _be_genre_lock else ""), f"【单段节奏上限】单段不超过 {max_para_chars} 字，{'叙述段约 30~52 字（2~3 句自然合成一段），对话按说话人独立成段，严禁连排 3 段以上 15 字内碎行；场景切换时用 1~2 句连贯动作或感官衔接过渡' if track['key'] in ('brainhole_farming', 'urban_brainhole') or platform_style in ('fanqie_fast', 'feilu_cool', 'urban_brainhole') else '短中长错落（约 38~60 字/段），大场面可适度用中段蓄势、交锋时切短段，忌机械碎句断行'}，拒绝砖块大段。"]
    if track.get("key") == "brainhole_farming":
        static_parts.append("【脑洞词条显性呈现】若本拍涉及词条觉醒、演化变异或收益结算，必须单独起行给出简短【词条名：效果/代价】提示块（1~3行以内），忌只用比喻带过、忌堆砌冗长小数属性表。")
    _b_track_ex = TRACK_CRAFT_EXAMPLES.get(track["key"])
    if _b_track_ex:
        static_parts.append(f"【本赛道（{track['label']}）正反范例（学习语气与节奏，禁抄原词）】\n- {_b_track_ex[0]}\n- {_b_track_ex[1]}")
    if example_seed % len(POSITIVE_CRAFT_EXAMPLES) != 0:
        _bp, _bl = POSITIVE_CRAFT_EXAMPLES[example_seed % len(POSITIVE_CRAFT_EXAMPLES)]
        static_parts.append(f"【本项目补充去套壳范例】\n- {_bp}\n- {_bl}")
    base_style = global_style_block.strip() if global_style_block else style_block.strip()
    if base_style:
        static_parts.append(base_style[:1100])
    if compiled.get("world_bible"):
        static_parts.append(f"【世界观相关设定（严禁违背）】\n{compiled['world_bible']}")
    if compiled.get("character_matrix"):
        static_parts.append(f"【核心人物卡与语气定位（严禁 OOC）】\n{compiled['character_matrix']}")
    if compiled.get("character_voices"):
        static_parts.append(f"【角色声纹与称呼铁律（贴合人物自然语气、分寸与称呼；一般人物勿强加口癖或习惯性小动作）】\n{compiled['character_voices']}")
    if compiled.get("benchmark_guide"):
        static_parts.append(compiled["benchmark_guide"])
    if formulas:
        f_lines = ["【已选桥段公式骨架】"]
        for fm in formulas[:2]:
            f_lines.append(f"- 《{fm.get('title', '')}》：{str(fm.get('steps_md', ''))[:320]}")
        static_parts.append("\n".join(f_lines))
    if reference_snippets:
        r_lines = ["【作者精选参考片段（仅吸收句长节奏、动作密度与对话张力，严禁照抄剧情人名）】"]
        for idx, snip in enumerate(reference_snippets[:2], start=1):
            r_lines.append(
                f"--- 参考 {idx}（《{snip.get('book_title', '')}》）---\n{str(snip.get('content', ''))[:700]}"
            )
        static_parts.append("\n\n".join(r_lines))
    if compiled.get("lorebook_text"):
        static_parts.append(f"【动态世界书约束】\n{compiled['lorebook_text']}")
    if (compiled.get("ledger_text") or "").strip():
        static_parts.append(
            f"【主角数值与资产硬账本】\n{str(compiled['ledger_text']).strip()}\n（严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词）"
        )
    if outline_context.strip():
        static_parts.append(f"【总纲/分卷细纲阶段锚点（严禁偏离主线）】\n{outline_context.strip()[:2000]}")
    if compiled.get("open_foreshadows"):
        static_parts.append(f"【L2.5 永久未回收伏笔清单（可自然呼应，未安排回收则勿强行揭晓）】\n{compiled['open_foreshadows']}")
    if compiled.get("self_recall_block"):
        static_parts.append(f"【本书历史前文实录（Self-Book RAG 精准召回，可用于自然呼应细节）】\n{compiled['self_recall_block']}")

    # === DYNAMIC SUFFIX (changes per beat, strictly NO future beat spoilers) ===
    dyn_parts: List[str] = []
    if world_bible_dynamic.strip():
        dyn_parts.append(f"【世界观按需关联设定】\n{world_bible_dynamic.strip()[:1200]}")
    if character_matrix_dynamic.strip():
        dyn_parts.append(f"【关联出场人物卡】\n{character_matrix_dynamic.strip()[:1000]}")
    if beat_index == 1 and prev_memory.strip():
        dyn_parts.append(
            f"【L1 上章剧情与结尾衔接（第一拍必须无缝承接：若上章末尾角色已逃走/离开或产生新声音悬念，本拍绝不可重置旧场景）】\n{prev_memory[-1600:]}"
        )
    if past_beats_summary:
        consumed_lines = ["【前拍已消耗桥段清单（以下内容已写完，本拍严禁重复同类嘲讽/震惊/铺垫）】"]
        for line in past_beats_summary:
            consumed_lines.append(f"- {line}")
        dyn_parts.append("\n".join(consumed_lines))
    state_block = format_scene_state_block(scene_state, avoid_phrases)
    if state_block:
        dyn_parts.append(state_block)
    if written_so_far.strip():
        aligned_written = slice_block_aligned_tail(written_so_far, min_keep=1000, max_keep=1600)
        dyn_parts.append(f"【紧接前文正文（严禁重复已写句子，无缝续写）】\n{aligned_written}")
        _tail_non_empty = [ln.strip() for ln in written_so_far.splitlines() if ln.strip()]
        _tail_anchor = _tail_non_empty[-1][-140:] if _tail_non_empty else aligned_written[-140:]
        _live_overused = extract_overused_phrases_local(written_so_far, min_count=2)
        _ban_words = "、".join((_live_overused or [])[:8]) or "带着几分、微微一笑、空气仿佛在这一瞬凝固、继续加油"
        dyn_parts.append(
            "【硬性续写防复读锚点（违者重判废稿）】\n"
            f"- 前文最后一瞬停在：「{_tail_anchor}」\n"
            "- 你必须直接接住这一句之后的新动作或对手新反应往下演，**绝不允许复述、重开或重演前拍已经发生的对话/测试/认可/晋升场面**！\n"
            f"- 本拍严禁重复前文已用高频套话（{_ban_words}）、禁写“空气仿佛凝固/在这一瞬凝固/变声器/机械杂音”或任何职场鸡汤收尾。"
        )
    if scene_style_block.strip():
        dyn_parts.append(scene_style_block.strip())
    if benchmark_scene_dna.strip():
        dyn_parts.append(benchmark_scene_dna.strip())
    if style_anchors:
        anc_lines = ["【本拍场景正向节奏范本（只学句长节奏与动作质感，严禁抄原书人名地名）】"]
        for anc in style_anchors[:1]:
            meta_tag = f"（均句长 {anc.get('avg_sentence_len', 16)} 字 | 对话 {round(float(anc.get('dialogue_ratio', 0.35)) * 100)}%）"
            anc_lines.append(f"《{anc.get('book_title', '标杆')}》{meta_tag}\n{str(anc.get('content', ''))[:760]}")
        dyn_parts.append("\n".join(anc_lines))

    # Build strict epistemically isolated beat directive
    pov = str(beat.get("pov_character") or "主角").strip()
    try:
        emo_level = max(1, min(10, int(beat.get("emotion_level") or 5)))
    except Exception:
        emo_level = 5
    ck = beat.get("character_knowledge") if isinstance(beat.get("character_knowledge"), dict) else {}
    p_knows = str(ck.get("protagonist_knows") or "").strip()
    p_blind = str(ck.get("protagonist_blind") or "").strip()
    others_mis = str(ck.get("others_misjudge") or "").strip()
    exit_handoff = str(beat.get("exit_handoff") or "").strip()
    do_not_touch = str(beat.get("do_not_touch") or "").strip()
    info_gap = str(beat.get("info_gap") or "").strip()

    directive_lines = [
        f"【本拍脱敏导演指令（第 {beat_index}/{total_beats} 拍 | 目标约 {w_budget} 字，建议 {para_min}~{para_max} 段）】",
        f"- 节奏与收尾要求：{ending_rule}",
        f"- 锁定视角（POV）：{pov}（禁止擅自切入他人的上帝心理独白）",
        f"- 情绪水位天花板：{emo_level} / 10（严格克制在本水位内，禁止提前透支大高潮）",
        f"- 本拍推进目标：{beat.get('goal', '')}",
    ]
    if p_knows or p_blind or others_mis:
        directive_lines.append("- 角色认知隔离矩阵（必须严格遵守）：")
        if p_knows:
            directive_lines.append(f"  * 主角此刻已知：{p_knows}")
        if p_blind:
            directive_lines.append(f"  * 主角此刻未知（严禁提前察觉或直觉暗示）：{p_blind}")
        if others_mis:
            directive_lines.append(f"  * 在场配角此刻误判：{others_mis}")
    elif info_gap:
        directive_lines.append(f"- 信息差边界：{info_gap}")
    if exit_handoff:
        directive_lines.append(f"- 脱敏止步线（写到此处即停）：{exit_handoff}")
    if do_not_touch:
        directive_lines.append(f"- 负向禁区（本拍严禁触碰）：{do_not_touch}")
    if beat.get("action_anchors"):
        directive_lines.append(f"- 必写动作与物件交互：{beat.get('action_anchors')}")
    if beat.get("dialogue_tone"):
        directive_lines.append(f"- 台词与潜台词方向：{beat.get('dialogue_tone')}")

    dyn_parts.append("\n".join(directive_lines))
    dyn_parts.append(
        "【落笔前 3 项底线】\n"
        f"① 故事推进与足量对话：快速落入本拍核心事件，本拍实写务必落在 {int(round(w_budget * 0.92))}~{int(round(w_budget * 1.12))} 字（目标 {w_budget} 字，拆成 {para_min}~{para_max} 个段——叙述段保持 30~55 字自然连写，严禁连排 3 段以上不足 20 字碎行；对话按说话人单独成段，全角双引号“……”严禁‘’/""，有配角在场时对话占比约 18%~30%，纯独处/闭关/潜行戏除外）；前文最后一句已经完结的动作或台词绝不回头复述哪怕一句，第一句直接写新反应或新转折；\n"
        "② 白描降比喻与世界观一致：全拍明喻（像/仿佛/宛如）最多 1 处，其余用白描动作直写；台词写实打实的筹码与试探，严禁“继续加油吧/做出贡献/微微一笑/带着几分/空气仿佛凝固/敲击桌面/舔指尖/摸下巴/变声器/机械杂音”等套话与违和词；词条只用【词条：内容】严禁用 `*...*`；\n"
        "③ 严守认知隔离与止步线收束：动作落在关键瞬间自然收住，末字必须用“。！？…”】”完整收束，绝不将“画面定格停笔/至此停笔”或总结升华写入正文。"
    )
    user_content = "\n\n".join(static_parts + dyn_parts)
    return [{"role": "system", "content": system}, {"role": "user", "content": user_content}]


def build_micro_de_ai_patch_messages(
    beat_text: str,
    hits_desc: str,
    voice_anchor: str = "",
    exit_handoff: str = "",
    track_label: str = "",
    style_hint: str = "",
) -> List[Dict[str, str]]:
    """Ultra-fast surgical de-AI gate for a single beat: rewrites flagged clichés, psych-tells & structure defects."""
    system = (
        "你是网文极速去 AI 味精修编辑。禁止重写整段！\n"
        "请仅针对下方检测出的套壳词、心理直述、廉价/叠用比喻、连续同开头或排比短句、连续光秃短对话、复读短语、排版标点异常或升华尾巴，输出 1~6 条精确局部替换补丁：\n"
        "- 套壳神态/心理直述/抽象叠词/多比喻 -> 只留最准一个比喻，或改为具体物理动作、呼吸/器物反馈与干脆短句；\n"
        "- 连续同主语开头/排比短句/碎行瀑布流/非面板清单 -> 一略一详合并为 30~55 字自然段，把信息融入动作或对话，改用动作、环境声或台词起手；\n"
        "- 连续裸短对话/水词过渡 -> 穿插具体神态动作或场景细节衔接，合并“嗯/啊/是吗/然后呢”；\n"
        "- 破折号滥用/缺引号混段/星号斜体/句中空格/乱分行/装饰符号 -> 补全全角“……”双引号、删去 `*` 改【】、换人另起段、改回全角标点并合并半句误断行；\n"
        "- 升华尾巴/赘余说明 -> 删去整句时请直接将 `revised` 设为空字符串 `\"\"` 或改为具体动作台词，**严禁在 `revised` 里输出“（删除此句……）”“【建议……】”等编辑批注字样**！\n"
        "- 可柔化电报式碎句对话与非关键背景的过度精确数字，但严禁篡改既有称呼、自然语气与末句衔接止步线。\n"
        "严格返回合法 JSON 对象：\n"
        '{"patches":[{"original":"原文中一字不差的原句","revised":"替换后的自然句子(整句删除则填空字符串)"}]}'
    )
    guard_lines: List[str] = []
    if (voice_anchor or "").strip():
        guard_lines.append(f"- 必须原样保留的人物称呼与自然语气：{voice_anchor.strip()[:140]}")
    if (exit_handoff or "").strip():
        guard_lines.append(f"- 本拍止步线（末句衔接气息不可改死）：{exit_handoff.strip()[:80]}")
    if (track_label or "").strip():
        guard_lines.append(f"- 当前赛道为「{track_label.strip()}」：严禁把鲜活吐槽、轻喜剧反差、词条奇观或热血蓄势句式修平为冷面监控腔")
    if (style_hint or "").strip():
        guard_lines.append(f"- 专属文风锚点保护：{style_hint.strip()[:160]}")
    guard_block = ("\n【严禁破坏的硬锚点】\n" + "\n".join(guard_lines) + "\n") if guard_lines else ""
    user = f"""【命中问题】
{hits_desc}{guard_block}
【当前拍正文】
{beat_text}"""
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def _sample_head_tail(text: str, max_chars: int = 7200) -> str:
    """Preserve both chapter opening and ending climax/hooks when auditing long chapters."""
    t = text or ""
    if len(t) <= max_chars:
        return t
    head = int(max_chars * 0.55)
    tail = max_chars - head
    return f"{t[:head]}\n\n……（中段略去 {len(t) - max_chars} 字）……\n\n{t[-tail:]}"


def build_close_loop_audit_messages(
    chapter_num: int,
    title: str,
    content: str,
    entities_text: str,
    prev_memory: str,
    ledger_text: str = "",
) -> List[Dict[str, str]]:
    system = """你是男频长篇小说主编兼一致性审计官。请对刚写完的章节进行【写后闭环审计】，严格返回 JSON 对象，不要输出任何多余文字：
{
  "summary": "200字以内剧情记忆卡（核心事件+人物状态变化+遗留钩子）",
  "consistency_issues": [
    {"severity": "high|medium|low", "category": "战力|信息差|物态伤势|价格账本|时间动线|人设", "issue": "吃书/战力越界/信息差泄露/物品与伤势物理状态前后矛盾/价格数量与账本口径前后矛盾/时间线与空间动线矛盾的具体描述", "evidence": "25字以内原文冲突摘录", "suggestion": "修改建议"}
  ],
  "entity_updates": [
    {"name": "实体名（若已有别名请优先使用已有实体主名）", "category": "角色|势力|功法|宝物|地点|伏笔", "status": "如：当前境界/阶段/已死亡/已获得/未回收/已回收", "description": "最新状态描述(40字以内)"}
  ],
  "relation_updates": [
    {"source": "主体实体名", "target": "客体实体名", "relation_type": "结仇|结盟|师徒|上下级|暗中交易|爱慕|戒备", "description": "本章触发的关系变化说明(30字以内)"}
  ],
  "ledger_updates": [
    {"item_name": "资产/境界/底牌名", "category": "境界|货币资产|底牌次数|坐标|其他", "delta_value": 0, "numeric_value": null, "unit": "核心资源名/枚/次", "text_value": "若为文本型（如当前境界/阶段）则填此项", "notes": "本章收支/消耗变动原因（优先填 delta_value 增量如 -300 或 +500，便于代码精准核算防透支）"}
  ]
}"""
    sampled = _sample_head_tail(content, max_chars=7200)
    user = f"""已有实体状态表：
{entities_text or '（暂无）'}

已有主角硬账本：
{(ledger_text or '').strip() or '（暂无）'}

前文剧情记忆：
{prev_memory or '（暂无）'}

待审计章节：第 {chapter_num} 章《{title}》
本章正文：
{sampled}"""
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


AUDIT_REPAIR_TARGET_CATS = {"物态伤势", "时间动线", "价格账本", "战力", "信息差", "人设", "去AI"}


def filter_audit_repair_issues(
    consistency_issues: List[Dict[str, Any]],
    max_items: int = 6,
) -> List[Dict[str, Any]]:
    """Filter close_loop_audit issues down to actionable logic/craft repair targets."""
    selected: List[Dict[str, Any]] = []
    for item in (consistency_issues or []):
        if not isinstance(item, dict):
            continue
        sev = str(item.get("severity") or "low").lower()
        cat = str(item.get("category") or "").strip()
        issue = str(item.get("issue") or "").strip()
        if not issue:
            continue
        if sev in {"high", "medium"} or not cat or cat in AUDIT_REPAIR_TARGET_CATS:
            selected.append(item)
        if len(selected) >= max_items:
            break
    return selected


def build_audit_repair_messages(
    content: str,
    consistency_issues: List[Dict[str, Any]],
    genre: str = "",
) -> List[Dict[str, str]]:
    """Build minimal surgical-patch prompts from structured close_loop_audit issues without flattening voice."""
    selected = filter_audit_repair_issues(consistency_issues, max_items=6)
    track = resolve_genre_track(genre) if genre else {"label": "通用网文"}
    issue_lines = []
    for idx, it in enumerate(selected, start=1):
        issue_lines.append(
            f"{idx}. [{it.get(chr(115)+chr(101)+chr(118)+chr(101)+chr(114)+chr(105)+chr(116)+chr(121), chr(108)+chr(111)+chr(119))}/{it.get(chr(99)+chr(97)+chr(116)+chr(101)+chr(103)+chr(111)+chr(114)+chr(121), chr(32508)+chr(21512))}] {it.get(chr(105)+chr(115)+chr(115)+chr(117)+chr(101), chr(32))}"
            + (f"｜原文证据：{it.get(chr(101)+chr(118)+chr(105)+chr(100)+chr(101)+chr(110)+chr(99)+chr(101), chr(32))}" if it.get("evidence") else "")
            + (f"｜建议：{it.get(chr(115)+chr(117)+chr(103)+chr(103)+chr(101)+chr(115)+chr(116)+chr(105)+chr(111)+chr(110), chr(32))}" if it.get("suggestion") else "")
        )
    system = (
        "你是男频长篇小说精修责编。请仅针对给出的【闭环审计冲突项】输出最小范围的逐字外科修补补丁，严格返回合法 JSON 对象：\n"
        + "{" + chr(34) + "patches" + chr(34) + ":[{" + chr(34) + "issue_type" + chr(34) + ":" + chr(34) + "logic|craft" + chr(34) + "," + chr(34) + "category" + chr(34) + ":" + chr(34) + "物态伤势|时间动线|价格账本|战力|信息差|人设|去AI" + chr(34) + "," + chr(34) + "original_excerpt" + chr(34) + ":" + chr(34) + "必须逐字复制正文中的精确原句/短段(15~180字)" + chr(34) + "," + chr(34) + "revised_excerpt" + chr(34) + ":" + chr(34) + "修复冲突后的最小替换文本" + chr(34) + "," + chr(34) + "reason" + chr(34) + ":" + chr(34) + "一句话说明修复点" + chr(34) + "}]}"
        + "\n铁律：\n1. original_excerpt 必须逐字精准出现在原正文中，严禁改写或省略中间字符；如需整句删去请将 revised_excerpt 设为空字符串 \"\"，严禁在 revised_excerpt 中输出“（删除此句……）”“【建议……】”等编辑批注字样。\n2. 仅修【待修闭环审计问题】明确列出的逻辑/物态/账本/动线/战力/信息差冲突或指定去AI套话（去AI填 issue_type='craft', category='去AI'），严禁自行新增未列出的问题或触碰无关段落。\n3. 若修补改变了物件/货币/奖赏名称或收受动作主宾语（例如将‘一枚铜板’改为‘三枚灵石’、或修正交钱对象），必须同步输出后文紧接着提到该物件/动作的段落补丁（如把下文对应的‘铜板’也一并改为‘灵石’），绝不允许只改一句留下前后矛盾！\n4. 严禁抹平原有文风、幽默吐槽、群像拌嘴、热血蓄势与段长呼吸感；禁止把鲜活句子改写成冷冰冰的监控腔。\n5. 修补后的句子必须使用全角双引号“...”且严禁复用“瞳孔骤缩/吐出一口浊气/倒吸凉气/缓缓/微微/他顿了顿/泛白”等 AI 高频陈词，严禁在紧邻段重复前文已出现过的台词或动作；确保句末语法完整无残缺字词。"
    )
    user = f"题材赛道：{track[chr(108)+chr(97)+chr(98)+chr(101)+chr(108)]}\n\n【待修闭环审计问题】\n" + "\n".join(issue_lines) + f"\n\n【原章节正文】\n{content}"
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]

def build_formula_extract_messages(snippets_text: str) -> List[Dict[str, str]]:
    system = """你是男频网文资深拆书大师。请把参考小说片段抽象为【可复用的通用桥段骨架公式】，彻底剥离原著人名、地名、功法名，提炼出可供任意新书直接套用的结构步骤与情绪曲线。严格返回 JSON：
{
  "title": "简短有力的桥段公式名（如：核心推进或反杀公式名）",
  "category": "爽点桥段|战斗节奏|群像对话|开篇立危|悬念钩子",
  "tags": ["标签1", "标签2"],
  "steps_md": "Markdown格式的 4~6 步通用推进骨架（含每步的视角、信息差、情绪起伏与动作要求）"
}"""
    user = f"参考片段：\n{snippets_text[:4000]}"
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


def build_inline_action_messages(
    action: str,
    selected_text: str,
    draft_context: str,
    lorebook_text: str,
    instruction: str,
    variant_hint: str = "",
) -> List[Dict[str, str]]:
    action_prompts = {
        "expand_detail": "请对【选中片段】进行自然流畅的场景交互与剧情张力扩写（约原长 1.8~2.5 倍）：把情绪转化为干脆动作、带神态衔接的台词交锋与剧情推进，严禁硬塞反复端茶/前踏半寸等微距凑字动作、叠用比喻、非面板参数清单、连续光秃短对话或非关键背景的精确数字，保持全角标点不乱分行，杜绝 AI 味套壳词；严格控制字数上限，短选区不发散注水。",
        "add_reaction": "请在【选中片段】之后或之中自然融入一段【配角震惊反应链】（由轻视→诧异→震撼→台词或动作反馈），切忌使用“倒吸一口凉气/全场哗然”等工具人模板及排比流水短句；严格控制字数上限，避免凑字注水或过度发散。",
        "shorten_pace": "请对【选中片段】进行极致精简与提速（缩短为原长 50%~70%）：砍掉多余形容词、叠用比喻、水词与心理废话，保留最准画面与强动词。",
        "rewrite_variants": f"请保留【选中片段】的核心剧情信息，用完全不同的叙事切入点重写本段，避免关联词复读、句式排比与剧本式念台词。{variant_hint}",
        "check_conflict": "请核对【选中片段】是否与【动态世界书设定】或上下文逻辑冲突（战力/人设/信息差），直接输出简洁的核查结论与修改建议。",
    }
    system = (
        "你是 Cursor/Sudowrite 级别的男频网文行内精修助手。"
        + (
            "直接输出核查结论。"
            if action == "check_conflict"
            else "直接输出替换后的正文文本，不要输出任何前言、解释或引号。输出必须且只能是选中片段的替换文本，长度按任务指令控制，不要输出未选中部分。"
        )
    )
    _sel_len = len((selected_text or chr(34)*0).strip())
    _lo = max(_sel_len + 20, round(_sel_len * 1.8))
    _hi = max(_lo + 20, round(_sel_len * 2.5))
    _r_lo = max(_sel_len + 80, round(_sel_len * 1.4))
    _r_hi = max(_r_lo + 40, min(_sel_len + 220, round(_sel_len * 2.2)))
    _s_lo = max(12, round(_sel_len * 0.5))
    _s_hi = max(_s_lo + 8, round(_sel_len * 0.7))
    if action == "expand_detail" and _sel_len > 0:
        _exp_hint = f"\n字数目标：约 {_lo}~{_hi} 字（严禁超长发散）。"
    elif action == "add_reaction" and _sel_len > 0:
        _exp_hint = f"\n字数目标：约 {_r_lo}~{_r_hi} 字（紧凑反应链，严禁超长发散）。"
    elif action == "shorten_pace" and _sel_len > 0:
        _exp_hint = f"\n字数目标：约 {_s_lo}~{_s_hi} 字（紧致短句，保留核心事实/伤势/数值，严禁丢设定）。"
    else:
        _exp_hint = ""
    user = f"""【任务指令】{action_prompts.get(action, action_prompts['rewrite_variants'])}{_exp_hint}
{f'额外要求：{instruction}' if instruction else ''}

{f'【动态世界书设定】\n{lorebook_text}\n' if lorebook_text else ''}
【上下文语境】
{draft_context[-1200:] if draft_context else '（无）'}

【选中片段】
{selected_text}"""
    return [{"role": "system", "content": system}, {"role": "user", "content": user}]


COMPLIANCE_PATTERNS = [
    (r"(开膛破肚|碎尸万段|剥皮抽筋|血肉横飞|脑浆迸裂)", "高危血腥描写", "平台易判定过度血腥，建议改写为侧面动作与压迫感（如衣袍染红、兵器震颤）"),
    (r"(丰满酥胸|雪白大腿|娇喘连连|春光乍泄|衣衫尽碎)", "高危擦边描写", "番茄/起点极易触发低俗屏蔽，建议改为眼神、神态或氛围留白（遵循点到为止）"),
    (r"(政府腐败|官场黑幕|领导人|体制内黑|影射)", "涉政/隐喻鉴证红线", "2026平台绝对红线：严禁隐喻影射鉴证，建议彻底架空"),
    (r"(自杀|割腕|跳楼轻生|服毒自尽)", "自残诱导风险", "部分平台限制直接描写自残过程，建议一笔带过或改用绝境对抗"),
    (r"(毒品|冰毒|海洛因|赌博网站|洗钱)", "违法犯罪细描风险", "避免具体工具与流程细节，使用架空代称"),
    (r"(黑帮火拼|社团大哥|收保护费|地下势力|砍手剁脚)", "黑道文红线", "2026起点绝对红线：禁黑道文与帮派火拼，建议改为合法商战或正规宗门/武道组织"),
    (r"(初中生|高中生|未成年|少女娇躯|萝莉.*亲吻|校服.*诱惑)", "未成年人保护红线", "2026绝对红线：严禁未成年人任何肢体暧昧/性暗示，请确保角色均为成年人或纯洁无暧昧"),
    (r"(教学楼诡异|高中校园.*鬼|初中.*规则怪谈|宿舍午夜敲门)", "校园灵异/规则怪谈红线", "2026绝对红线：禁初高中校园灵异/规则怪谈，请将地点改为大学、废弃医院或架空秘境"),
    (r"(屠城|灭绝人类|核平全城|屠杀平民|血流成河.*万)", "极端灭世屠杀红线", "2026绝对红线：禁主角无底线屠城与极端灭世屠杀，冲突应聚焦敌对势力/反派"),
]


def _load_project_poison_rules(project_id: Optional[int]) -> List[Dict[str, Any]]:
    """Return active market poison-avoidance rules injected into a project's world_bible / entities."""
    if not project_id:
        return []
    try:
        from ..database import db_session
        from .market_intel_service import _POISON_RULE_PATTERNS

        with db_session() as conn:
            proj = conn.execute("SELECT world_bible FROM projects WHERE id = ?", (project_id,)).fetchone()
            ent = conn.execute(
                "SELECT description FROM entities WHERE project_id = ? AND name = '市场读者毒点避坑红线' AND COALESCE(is_archived, 0) = 0 LIMIT 1",
                (project_id,),
            ).fetchone()
        blob = f"{(proj['world_bible'] if proj else '') or ''}\n{(ent['description'] if ent else '') or ''}"
        if "市场读者毒点避坑红线" not in blob:
            return []
        active: List[Dict[str, Any]] = []
        for spec in _POISON_RULE_PATTERNS:
            lbl = str(spec.get("label") or "")
            short_lbl = lbl.split(" / ")[0].strip()
            if (lbl and lbl in blob) or (short_lbl and short_lbl in blob):
                active.append(spec)
        return active
    except Exception:
        return []


def run_compliance_check(text: str, project_id: Optional[int] = None) -> Dict[str, Any]:
    lines = text.splitlines()
    hits: List[Dict[str, Any]] = []
    for idx, line in enumerate(lines, start=1):
        for pattern, category, tip in COMPLIANCE_PATTERNS:
            matches = re.findall(pattern, line)
            if matches:
                hits.append(
                    {
                        "line": idx,
                        "match": matches[0],
                        "category": category,
                        "tip": tip,
                        "snippet": line.strip()[:80],
                    }
                )

    active_poisons = _load_project_poison_rules(project_id)
    if active_poisons:
        for idx, line in enumerate(lines, start=1):
            for spec in active_poisons:
                for kw in spec.get("anti_keywords") or ():
                    if kw and kw in line:
                        hits.append(
                            {
                                "line": idx,
                                "match": kw,
                                "category": "毒点避坑红线",
                                "tip": f"触发已注入红线「{spec['label']}」：{spec['rule']}",
                                "snippet": line.strip()[:80],
                            }
                        )
                        break

    return {
        "passed": len(hits) == 0,
        "hit_count": len(hits),
        "hits": hits,
        "active_poison_rules": [str(s["label"]) for s in active_poisons],
    }

def break_long_paragraphs(text: str, max_para_chars: int = 220, target_chunk_chars: int = 120) -> str:
    """Losslessly split unbroken paragraphs longer than max_para_chars on natural sentence/quote boundaries.

    Never drops, mutates, or rephrases any character; only inserts newlines.
    """
    if not text or len(text) <= max_para_chars:
        return text
    end_punct = set("。！？")
    close_chars = set("”’」』》）)")
    lines = text.split("\n")
    out_lines = []
    changed = False
    for line in lines:
        if len(line.strip()) <= max_para_chars:
            out_lines.append(line)
            continue
        n = len(line)
        quote_depth = 0
        breaks = []
        fallback_breaks = []
        i = 0
        while i < n:
            ch = line[i]
            if ch in "“「『":
                quote_depth += 1
            elif ch in "”」』" and quote_depth > 0:
                quote_depth -= 1
            if ch in end_punct:
                j = i + 1
                while j < n and line[j] in close_chars:
                    if line[j] in "”」』" and quote_depth > 0:
                        quote_depth -= 1
                    j += 1
                if j < n:
                    if quote_depth == 0:
                        breaks.append(j)
                    fallback_breaks.append(j)
                i = j
                continue
            i += 1
        pts = breaks if breaks else fallback_breaks
        if not pts:
            out_lines.append(line)
            continue
        chunks = []
        start = 0
        for pt in pts:
            if pt - start >= target_chunk_chars and n - pt >= 25:
                chunks.append(line[start:pt])
                start = pt
        if start < n:
            chunks.append(line[start:])
        if len(chunks) <= 1:
            out_lines.append(line)
        else:
            changed = True
            out_lines.extend(chunks)
    return "\n".join(out_lines) if changed else text


_HR_CLICHE_PARA_RE = re.compile(
    r"(继续加油|做出贡献|证明自己的价值|用实际行动证明|留下一份.{0,8}(?:期待|信心)|"
    r"他知道自己还有很长的路要走|只是他.{0,8}第一步|成为.{0,8}不可或缺的一员)"
)

_MODERN_ANACHRONISM_GENRE_RE = re.compile(r"(科幻|赛博|机甲|末世|星际|废土|游戏|都市|现代|系统流|灵气复苏)")
_CLASSICAL_GENRE_RE = re.compile(r"(玄幻|仙侠|修真|奇幻|武侠|历史|古言|高武)")


def _genre_world_consistency_rule(genre: str) -> str:
    """Lock terminology, voice traits, and props to the novel's genre era to prevent cyber/sci-fi leakage into Xianxia."""
    g = (genre or "").strip()
    if not g or _MODERN_ANACHRONISM_GENRE_RE.search(g):
        return ""
    if _CLASSICAL_GENRE_RE.search(g):
        return (
            "【题材时代画风锁定】本文为古典/修仙世界，人物声线、面板词条、器物与货币名必须完全古风修仙化"
            "（如传音符、沙哑老嗓、火候/灵纹/丹毒词条、铜钱灵石、木匣铁匣）；"
            "严禁混入“变声器、机械杂音、数据流、SAN值、黑匣子、代码、电子、0.1秒”等现代科幻或赛博词汇！"
            "人物兵器必须严格符合身份设定，未正式佩剑/领兵器的杂役严禁凭空写“未拔剑”。"
        )
    return ""


_DBL_QUOTE_SEG_RE = re.compile(r"(“[^”\n]*”)")
_CURLY_SINGLE_DLG_RE = re.compile(r"‘([^’\n]{1,300})’")
_ASCII_SINGLE_DLG_RE = re.compile(r"(?<![A-Za-z0-9_])'([^'\n]{2,300})'(?![A-Za-z0-9_])")
_ASCII_DBL_DLG_RE = re.compile(r'"([^"\n]{1,300})"')
_SPEECH_CUES_BEFORE_RE = re.compile(r"(?:说道|问道|喝道|冷笑道|骂道|答道|低声道|沉声道|开口|低声|冷声|沉声|嗤笑|哼道|喊道|叹道|道|说|[：:])\s*$")
_SENT_PUNCT_INSIDE_RE = re.compile(r"[，。！？、…]")
_END_SPEECH_PUNCT_RE = re.compile(r"[。！？…]$")


def normalize_dialogue_quotes(text: str) -> str:
    """Convert standalone single-quoted speech (‘...’ or '...') and stray ASCII double-quoted CJK ("...") into standard Chinese full-width double quotes (“...”) without touching nested quotes inside “...”."""
    if not text or ("‘" not in text and "'" not in text and '"' not in text and "”" not in text):
        return text

    def _replace_segment(seg: str, whole_line: str) -> str:
        def _conv_single(m: re.Match[str], cur: str) -> str:
            inner = m.group(1)
            if not inner or not re.search(r"[\u4e00-\u9fff]", inner):
                return m.group(0)
            prefix = cur[: m.start()]
            stripped_line = whole_line.strip()
            is_full_line = m.group(0).strip() == stripped_line
            has_speech_cue = bool(_SPEECH_CUES_BEFORE_RE.search(prefix))
            looks_like_utterance = bool(
                _END_SPEECH_PUNCT_RE.search(inner)
                or (_SENT_PUNCT_INSIDE_RE.search(inner) and len(inner) >= 4)
            )
            if is_full_line or has_speech_cue or looks_like_utterance:
                return f"“{inner}”"
            return m.group(0)

        def _conv_ascii_dbl(m: re.Match[str]) -> str:
            inner = m.group(1)
            if not inner or not re.search(r"[\u4e00-\u9fff]", inner):
                return m.group(0)
            return f"“{inner}”"

        out = _CURLY_SINGLE_DLG_RE.sub(lambda m: _conv_single(m, seg), seg)
        out = _ASCII_SINGLE_DLG_RE.sub(lambda m: _conv_single(m, out), out)
        out = _ASCII_DBL_DLG_RE.sub(_conv_ascii_dbl, out)
        return out

    new_lines: List[str] = []
    for raw_ln in text.splitlines():
        if "‘" not in raw_ln and "'" not in raw_ln and '"' not in raw_ln:
            fixed_ln = raw_ln
        else:
            parts = _DBL_QUOTE_SEG_RE.split(raw_ln)
            rebuilt: List[str] = []
            for idx, part in enumerate(parts):
                # Odd indices are already enclosed in “...” (keep inner single quotes intact)
                if idx % 2 == 1:
                    rebuilt.append(part)
                else:
                    rebuilt.append(_replace_segment(part, raw_ln))
            fixed_ln = "".join(rebuilt)
        if "”" in fixed_ln:
            fixed_ln = re.sub(r"([：:,，]\s*)”([^“”\n]{1,180}”)", r"\1“\2", fixed_ln)
            fixed_ln = re.sub(r"^(\s*)”([^“”\n]{1,180}”)$", r"\1“\2", fixed_ln)
        new_lines.append(fixed_ln)
    return "\n".join(new_lines)


_EDITORIAL_NOTE_RE = re.compile(
    r"^[（(\[【]\s*(?:删除|删去|去掉|建议|注[:：]|备注|修改|略|保留|删掉|移除)[^）)\]】]{0,80}[）)\]】]$"
)
_EDITORIAL_DELETE_ACTION_RE = re.compile(r"^[（(\[【]\s*(?:删除|删去|去掉|删掉|移除)")
_MD_ITALIC_LINE_RE = re.compile(r"^\*([^*\n]{2,70})\*$")
_JSON_ARTIFACT_RE = re.compile(
    r'[}\]][\s,]*[{\[]|["”]\s*\},\s*\{|"\s*,\s*"(?:original|revised|reason|issue_type|category)[a-z_]*"\s*:'
)
_JSON_ARTIFACT_TAIL_RE = re.compile(r'\s*\},\s*\{(?:["“”])?$')


def sanitize_patch_revision(rev: str) -> Tuple[bool, str]:
    """Validate surgical patch revision text: allow genuine deletions, block/clean leaked LLM editorial notes or JSON artifacts."""
    txt = (rev or "").strip()
    if not txt:
        return True, ""
    if _JSON_ARTIFACT_RE.search(txt):
        return False, ""
    if _EDITORIAL_NOTE_RE.match(txt):
        if _EDITORIAL_DELETE_ACTION_RE.match(txt):
            return True, ""
        return False, ""
    return True, txt


_STUTTER_TAIL_RE = re.compile(r"([\u4e00-\u9fff]{3,12})[，、]\1([。！？]|$)")
_PROMPT_ECHO_TAIL_RE = re.compile(r"(?:画面(?:定格|至此)?停笔[。！…”]*|至此停笔[。！…”]*)$")


def dedupe_beat_repetition(beat_text: str, prev_text: str = "") -> str:
    """Zero-cost deterministic guard that normalizes single-quote dialogue, strips leaked editorial notes / markdown italics / phrase stutters, removes intra-beat & cross-beat duplicate sentences (even across merged paragraphs) and pure HR cheerleading tails."""
    if not beat_text or not beat_text.strip():
        return beat_text
    beat_text = normalize_dialogue_quotes(beat_text)

    def _norm(s: str) -> str:
        return re.sub(r"[\s，。！？；：、“”‘’（）—…]", "", s or "")

    prev_paras_norm: List[str] = []
    prev_sents_norm: set[str] = set()
    prev_long_sents: List[str] = []
    seen_quotes_norm: set[str] = set()
    if prev_text:
        prev_lines = [ln.strip() for ln in prev_text.splitlines() if ln.strip()][-45:]
        for p in prev_lines:
            np = _norm(p)
            if len(np) >= 16:
                prev_paras_norm.append(np)
            for ps in re.findall(r"[^。！？\n]+[。！？]?”?", p):
                ns = _norm(ps)
                if len(ns) >= 8:
                    prev_sents_norm.add(ns)
                if len(ns) >= 16:
                    prev_long_sents.append(ns)
            for q in re.findall(r"“([^”\n]{5,120})”", p):
                nq = _norm(q)
                if len(nq) >= 5:
                    seen_quotes_norm.add(nq)

    seen_beat_norms: List[str] = []
    seen_beat_sents_norm: set[str] = set()
    cleaned_paras: List[str] = []
    raw_paras = [ln.strip() for ln in beat_text.splitlines() if ln.strip()]

    for para in raw_paras:
        if _EDITORIAL_NOTE_RE.match(para):
            continue
        md_m = _MD_ITALIC_LINE_RE.match(para)
        if md_m:
            para = f"【{md_m.group(1).strip()}】"
        para = _PROMPT_ECHO_TAIL_RE.sub("", para).strip()
        para = _JSON_ARTIFACT_TAIL_RE.sub("", para).strip()
        if not para:
            continue
        para = _STUTTER_TAIL_RE.sub(r"\1\2", para)

        # 1) Remove intra-beat adjacent duplicates AND sentences/clauses already written in previous beats or previous sentence
        sents = re.findall(r"[^。！？\n]+[。！？]?”?|[^。！？\n]+$", para)
        if sents:
            dedup_sents: List[str] = []
            prev_sn = ""
            for s in sents:
                sn = _norm(s)
                if not sn:
                    continue
                if len(sn) >= 8 and (sn == prev_sn or sn in seen_beat_sents_norm or sn in prev_sents_norm):
                    continue
                if len(sn) >= 12 and any(len(ls) > len(sn) and sn in ls for ls in prev_long_sents):
                    continue
                if len(sn) >= 16 and any(
                    abs(len(sn) - len(ls)) <= max(len(sn), len(ls)) * 0.35
                    and SequenceMatcher(None, sn, ls).ratio() >= 0.78
                    for ls in prev_long_sents
                ):
                    continue
                dedup_sents.append(s)
                if len(sn) >= 8:
                    prev_sn = sn
                    seen_beat_sents_norm.add(sn)
                if len(sn) >= 16:
                    prev_long_sents.append(sn)
            para = "".join(dedup_sents).strip()
        if not para:
            continue

        pn = _norm(para)
        # Drop exact repeated spoken dialogue utterance (even short <18 char quotes repeated across beat boundary)
        para_quotes = [_norm(q) for q in re.findall(r"“([^”\n]{5,120})”", para)]
        if para_quotes and any(nq in seen_quotes_norm and len(pn) - len(nq) <= 14 for nq in para_quotes):
            continue

        if len(pn) >= 18:
            # 2) Drop exact or high-similarity repeat of an earlier paragraph in this beat or previous beats
            is_dup = False
            for ref in seen_beat_norms + prev_paras_norm:
                if pn == ref:
                    is_dup = True
                    break
                if abs(len(pn) - len(ref)) <= max(len(pn), len(ref)) * 0.4:
                    if SequenceMatcher(None, pn, ref).ratio() >= 0.74:
                        is_dup = True
                        break
            if is_dup:
                continue

        # 3) Strip trailing pure corporate HR-cheerleading sentences if followed by nothing substantive
        sub_sents = re.findall(r"[^。！？\n]+[。！？]?”?", para)
        if sub_sents:
            kept_subs = [
                ss for ss in sub_sents
                if not (_HR_CLICHE_PARA_RE.search(ss) and len(_norm(ss)) <= 45)
            ]
            para = "".join(kept_subs).strip()
            if not para:
                continue

        cleaned_paras.append(para)
        if len(pn) >= 18:
            seen_beat_norms.append(pn)
        for nq in para_quotes:
            if len(nq) >= 5:
                seen_quotes_norm.add(nq)

    return "\n\n".join(cleaned_paras) if cleaned_paras else ""


def detect_character_name_drift(text: str, canon_names: List[str]) -> List[Dict[str, Any]]:
    """Lightweight zero-token check for likely surname-matching drifted 2-char names."""
    if not text or not canon_names:
        return []
    canon_set = {n.strip() for n in canon_names if n and len(n.strip()) >= 2}
    if not canon_set:
        return []
    # Map surname -> list of canon 2-char names
    by_surname: Dict[str, List[str]] = {}
    for n in canon_set:
        if len(n) == 2:
            by_surname.setdefault(n[0], []).append(n)
    if not by_surname:
        return []
    # Common non-name 2-char words starting with surnames (minimal safe filter)
    stop_words = {
        "陈旧", "老旧", "老人", "老屋", "老年", "老实", "老大", "老朽", "老者", "老汉", "老头", "老太", "老妇", "老少", "老友", "老乡", "老兵", "老夫", "陈腐", "陈皮", "老师", "老板", "老路", "陈家", "陈氏", "陈年", "陈设", "陈列", "老妪", "老翁", "老汉", "老头", "老太", "老者", "老夫", "老妇", "老农", "老仆", "老道", "老僧", "陈年", "陈设", "陈列", "陈述", "沉默",
        "林场", "林子", "林间", "林中", "林木",
        "周遭", "周围", "周身", "周末", "周日", "周全", "周折", "周密",
        "李子", "王爷", "王国", "王朝", "张开", "张望", "紧张", "张扬",
        "赵看", "孙子", "钱财", "钱袋", "铜钱", "价钱", "本钱", "工钱",
    }
    hits: List[Dict[str, Any]] = []
    seen = set()
    for surname, cands in by_surname.items():
        # Match surname followed by one CJK char not followed by typical verb/particle issues
        for m in re.finditer(rf"{re.escape(surname)}([\u4e00-\u9fff])", text):
            cand = surname + m.group(1)
            if m.group(1) in "家氏府庄族门派堂阁" or cand in canon_set or cand in stop_words or cand in seen:
                continue
            # Heuristic: check context (preceded by boundary/punct/say/look or followed by say/action/punct)
            start, end = m.start(), m.end()
            prev_ch = text[start - 1] if start > 0 else "。"
            next_ch = text[end] if end < len(text) else "。"
            if next_ch in "，。！？：；、的看着说道冷问轻低抬垂走转身站笑叹" and prev_ch in "，。！？：；、“”‘’\n\t 找叫唤喊替帮给让和与跟对向在是":
                seen.add(cand)
                hits.append({
                    "found": cand,
                    "possible_canon": sorted(cands),
                    "context": text[max(0, start - 6):min(len(text), end + 8)],
                })
    return hits
