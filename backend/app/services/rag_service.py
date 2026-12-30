import asyncio
import hashlib
import io
import json
import logging
import re
import threading
import time
import uuid
from datetime import datetime
from typing import Any, Dict, List, Optional, Set, Tuple

import ebooklib
from bs4 import BeautifulSoup
from ebooklib import epub
import jieba
import jieba.posseg as pseg
import numpy as np

from ..database import db_session
from .json_utils import parse_json_robust
from .llm_service import chat_completion, get_api_embeddings
from .task_manager import (
    cancel_task as tm_cancel_task,
    complete_task as tm_complete_task,
    create_task as tm_create_task,
    fail_task as tm_fail_task,
    is_cancelled as tm_is_cancelled,
    track_background_task as tm_track_background_task,
    update_task as tm_update_task,
)

logger = logging.getLogger(__name__)

VOLUME_PATTERN = re.compile(
    r"^\s*(第[零一二三四五六七八九十百千万0-9]+卷[^\n]{0,40}|Volume\s+\d+[^\n]{0,40})\s*$",
    re.MULTILINE,
)
# P2-1: 章节标题识别扩充。保留原有整行匹配 + 行内短标题风格，新增：
#   1) 【第N章】/「第N章」/（第N章）等包裹变体（外壳在 split_into_chapters 中剥除）
#   2) "1." / "1、" 编号行
#   3) "001 风暴将至" / "123 章名" 这类行首纯数字 + 空白 + 短标题
CHAPTER_PATTERN = re.compile(
    r"^\s*("
    r"[【「（]第[零一二三四五六七八九十百千万0-9]+[章节回集幕][】」）][^\n]{0,40}"
    r"|第[零一二三四五六七八九十百千万0-9]+[章节回集幕][^\n]{0,40}"
    r"|Chapter\s+\d+[^\n]{0,40}"
    r"|楔子[^\n]{0,20}"
    r"|序章[^\n]{0,20}"
    r"|\d{1,4}[.、]\s*[^\n]{0,40}"
    r"|\d{1,4}\s+[^\n]{1,40}"
    r")\s*$",
    re.MULTILINE,
)
SCENE_DIVIDER_PATTERN = re.compile(r"^\s*([*\-=~—]{3,}|PS[:：].*)\s*$")
NOISE_LINE_PATTERN = re.compile(
    r"(本书由.{0,20}整理|手机阅读请访问|求月票|求推荐票|求订阅|求收藏|www\.[a-zA-Z0-9\.\-]+)",
    re.IGNORECASE,
)

AVAILABLE_TAGS = [
    "战斗",
    "装逼打脸",
    "对话",
    "设定",
    "悬念",
    "扮猪吃虎",
    "拍卖捡漏",
    "宗门大比",
    "秘境夺宝",
    "权谋设局",
    "规则怪谈",
    "基建种田",
    "末世囤货",
    "情感拉扯",
    "日常",
]

WEBNOVEL_SYNONYMS: Dict[str, List[str]] = {
    "打脸": ["震惊", "骇然", "嘲讽", "嗤笑", "怎么可能", "蝼蚁", "脸色剧变", "信息差反杀", "势利眼打脸"],
    "装逼": ["震惊", "骇然", "全场死寂", "不可思议", "倒吸凉气", "目瞪口呆", "亮底牌", "碾压"],
    "拍卖": ["竞拍", "报价", "灵石", "压轴", "贵宾", "包厢", "加价", "捡漏"],
    "战斗": ["一拳", "一剑", "真气", "灵力", "暴退", "轰鸣", "剑气", "破空", "以弱搏强", "绝境反杀"],
    "反杀": ["暴起", "底牌", "冷笑", "剑光", "秒杀", "鲜血", "倒飞", "信息差反杀", "扮猪吃虎"],
    "大比": ["擂台", "比武", "弟子", "长老", "抽签", "认输", "晋级"],
    "秘境": ["遗迹", "阵法", "宝物", "传承", "禁制", "灵药", "妖兽"],
    "突破": ["境界", "瓶颈", "灵气", "丹田", "轰然", "蜕变", "气息"],
    "借势": ["靠山", "令牌", "大人物", "背景", "震慑", "狐假虎威", "借势压人"],
    "势利眼": ["嘲讽", "轻视", "狗眼看人低", "赶出去", "不配", "打脸"],
    "立危": ["危机", "死局", "追杀", "逼债", "退婚", "绝境", "开篇立危"],
    "钩子": ["黑影", "密信", "脚步声", "忽然", "瞳孔", "悬念断章"],
}

# Cross-genre structural trope detectors for RAG 4.0 (16 patterns covering Xianxia/Urban/History/Mystery/Farming/LightNovel/SciFi)
STRUCTURAL_PATTERN_RULES: List[Tuple[str, Tuple[str, ...]]] = [
    ("信息差反杀", ("底牌", "暗中", "早有准备", "岂料", "反杀", "局中局", "陷阱")),
    ("势利眼打脸", ("轻视", "嘲讽", "狗眼", "不配", "废物", "蝼蚁", "滚出去", "怎么可能")),
    ("借势压人", ("令牌", "贵宾", "大人物", "背景", "靠山", "亲自", "行礼", "赔罪")),
    ("以弱搏强", ("越级", "以弱", "硬撼", "重伤", "底牌尽出", "险胜", "绝境")),
    ("扮猪吃虎", ("藏拙", "装傻", "低调", "外门", "杂役", "笑而不语", "深藏不露")),
    ("拍卖捡漏", ("拍卖", "竞拍", "压轴", "捡漏", "识货", "残片", "低价")),
    ("开篇立危", ("死局", "追杀", "逼债", "退婚", "处斩", "命悬一线", "危机")),
    ("压抑爆发", ("忍耐", "屈辱", "沉默", "终于", "轰然", "掀翻", "彻底爆发")),
    ("群像震惊链", ("不敢置信", "鸦雀无声", "死寂", "失声", "目光", "面面相觑", "哗然")),
    ("悬念断章", ("脚步声", "推门", "黑影", "信封", "抬头", "缓缓", "赫然写着")),
    ("权谋设局", ("弹劾", "党争", "暗棋", "密奏", "借刀杀人", "制衡", "朝堂", "账册")),
    ("规则怪谈", ("规则", "禁忌", "纸条", "不要回头", "敲门", "诡异", "污染", "认知")),
    ("基建种田", ("领地", "工坊", "流民", "高炉", "改良", "产量", "税赋", "基建")),
    ("日常贴贴", ("耳根发红", "傲娇", "吐槽", "投喂", "并肩", "轻哼", "日常")),
    ("末世囤货", ("末世", "丧尸", "囤货", "安全屋", "物资", "极寒", "基地")),
    ("情感拉扯", ("试探", "暧昧", "回避", "对视", "呼吸", "克制", "拉扯")),
]

# Register domain compound terms into jieba so RAG 3.0 structural fingerprints are never split into broken fragments
_jieba_init_lock = threading.Lock()
_jieba_initialized = False


def _ensure_jieba_ready() -> None:
    """Lazily initialize jieba dict and register domain terms on first tokenization call."""
    global _jieba_initialized
    if _jieba_initialized:
        return
    with _jieba_init_lock:
        if _jieba_initialized:
            return
        for _term in (
            [p[0] for p in STRUCTURAL_PATTERN_RULES]
            + AVAILABLE_TAGS
            + ["信息差", "金手指", "情绪价值", "断章钩子", "爽点爆发", "先抑后扬"]
        ):
            jieba.add_word(_term, freq=100000)
        _jieba_initialized = True


def detect_structural_patterns(text: str) -> List[str]:
    """Detect genre-agnostic narrative structure fingerprints for cross-genre RAG recall."""
    patterns: List[str] = []
    for pname, cues in STRUCTURAL_PATTERN_RULES:
        hits = sum(1 for c in cues if c in text)
        if hits >= 2 or (hits >= 1 and pname in ("拍卖捡漏", "借势压人")):
            patterns.append(pname)
    return patterns[:3]

# Background job store (with TTL pruning to prevent unbounded memory growth)
RAG_JOBS: Dict[str, Dict[str, Any]] = {}
_MAX_RAG_JOBS = 64
_JOB_TTL_SECONDS = 3600.0


def _prune_jobs() -> None:
    now = time.time()
    terminal = ("done", "error", "cancelled")
    expired = [
        jid
        for jid, info in RAG_JOBS.items()
        if info.get("stage") in terminal and (now - float(info.get("_created_ts", now))) > _JOB_TTL_SECONDS
    ]
    for jid in expired:
        RAG_JOBS.pop(jid, None)
    if len(RAG_JOBS) > _MAX_RAG_JOBS:
        ordered = sorted(
            RAG_JOBS.items(),
            key=lambda kv: (0 if kv[1].get("stage") in terminal else 1, float(kv[1].get("_created_ts", 0.0))),
        )
        for jid, _ in ordered[: len(RAG_JOBS) - _MAX_RAG_JOBS]:
            RAG_JOBS.pop(jid, None)


def _strip_think_and_extract_json(raw: str, expect_array: bool = False) -> Any:
    """Unified delegate to json_utils.parse_json_robust."""
    return parse_json_robust(raw, expect_array=expect_array)


class RagVectorCache:
    """Thread-safe in-memory NumPy matrix cache for O(1) batch cosine similarity."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.dirty = True
        self.chunk_ids: np.ndarray = np.array([], dtype=np.int64)
        self.book_ids: np.ndarray = np.array([], dtype=np.int64)
        self.matrix: Optional[np.ndarray] = None

    def invalidate(self) -> None:
        with self._lock:
            self.dirty = True

    def get_snapshot(self) -> Tuple[np.ndarray, np.ndarray, Optional[np.ndarray]]:
        self.ensure_loaded()
        with self._lock:
            return self.chunk_ids, self.book_ids, self.matrix

    def ensure_loaded(self) -> None:
        if not self.dirty:
            return
        with self._lock:
            if not self.dirty:
                return
            with db_session() as conn:
                rows = conn.execute(
                    "SELECT id, book_id, embedding FROM rag_chunks WHERE embedding IS NOT NULL"
                ).fetchall()
            if not rows:
                self.chunk_ids = np.array([], dtype=np.int64)
                self.book_ids = np.array([], dtype=np.int64)
                self.matrix = None
                self.dirty = False
                return

            ids: List[int] = []
            bids: List[int] = []
            vecs: List[np.ndarray] = []
            expected_dim: Optional[int] = None
            for r in rows:
                v = np.frombuffer(r["embedding"], dtype=np.float32)
                if expected_dim is None:
                    expected_dim = v.shape[0]
                if v.shape[0] == expected_dim:
                    ids.append(r["id"])
                    bids.append(r["book_id"])
                    vecs.append(v)

            if vecs:
                self.chunk_ids = np.array(ids, dtype=np.int64)
                self.book_ids = np.array(bids, dtype=np.int64)
                self.matrix = np.vstack(vecs)
            else:
                self.matrix = None
            self.dirty = False


_VECTOR_CACHE = RagVectorCache()


def invalidate_rag_cache() -> None:
    _VECTOR_CACHE.invalidate()


def get_job_status(job_id: str) -> Optional[Dict[str, Any]]:
    return RAG_JOBS.get(job_id)


def decode_text_bytes(raw: bytes) -> str:
    for enc in ("utf-8-sig", "utf-8", "gb18030", "gbk"):
        try:
            return raw.decode(enc)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", errors="replace")


def parse_epub_bytes(raw: bytes) -> str:
    book = epub.read_epub(io.BytesIO(raw))
    texts: List[str] = []
    for item in book.get_items_of_type(ebooklib.ITEM_DOCUMENT):
        soup = BeautifulSoup(item.get_content(), "html.parser")
        text = soup.get_text("\n")
        cleaned = "\n".join(line.strip() for line in text.splitlines() if line.strip())
        if cleaned and "版权信息" not in cleaned[:40] and "目录" != cleaned.strip():
            texts.append(cleaned)
    return "\n\n".join(texts)


def clean_novel_text(text: str) -> str:
    lines = []
    for line in text.splitlines():
        if NOISE_LINE_PATTERN.search(line):
            continue
        lines.append(line.rstrip())
    return "\n".join(lines)


def split_into_chapters(text: str) -> List[Tuple[str, str, str]]:
    """Returns list of (volume_title, chapter_title, body)."""
    vol_positions = [(m.start(), m.group(1).strip()) for m in VOLUME_PATTERN.finditer(text)]

    def _find_vol(pos: int) -> str:
        current = ""
        for vpos, vtitle in vol_positions:
            if vpos <= pos:
                current = vtitle
            else:
                break
        return current

    matches = list(CHAPTER_PATTERN.finditer(text))
    if not matches:
        return [("", "正文", text)]

    chapters: List[Tuple[str, str, str]] = []
    if matches[0].start() > 80:
        intro = text[: matches[0].start()].strip()
        if intro:
            chapters.append(("", "序/简介", intro))

    for idx, match in enumerate(matches):
        title = match.group(1).strip()
        # P2-1: 剥除【】/「」/（）包裹，统一为普通"第N章"标题文本。
        # 兼容两种形态：整行包裹"【第1章】"与"包裹+后随标题""【第1章】风暴"——
        # 后者只需去掉开头的包裹符与紧随其后的闭合符，保留后面标题。
        for _open, _close in (("【", "】"), ("「", "」"), ("（", "）")):
            if title.startswith(_open):
                _end = title.find(_close)
                if _end != -1:
                    title = (title[len(_open) : _end] + title[_end + len(_close) :]).strip()
                break
        start = match.end()
        end = matches[idx + 1].start() if idx + 1 < len(matches) else len(text)
        body = text[start:end].strip()
        if body:
            chapters.append((_find_vol(match.start()), title, body))
    return chapters


def chunk_chapter_text(
    volume_title: str,
    chapter_title: str,
    body: str,
    target_min: int = 450,
    target_max: int = 800,
    overlap_chars: int = 120,
) -> List[Dict[str, Any]]:
    raw_lines = [p.strip() for p in re.split(r"\n+", body) if p.strip()]
    if not raw_lines:
        return []

    # Split by explicit scene dividers first so scenes never bleed across dividers
    scene_groups: List[List[str]] = [[]]
    for line in raw_lines:
        if SCENE_DIVIDER_PATTERN.match(line):
            if scene_groups[-1]:
                scene_groups.append([])
        else:
            scene_groups[-1].append(line)

    chunks: List[Dict[str, Any]] = []
    for paragraphs in scene_groups:
        if not paragraphs:
            continue
        current_paras: List[str] = []
        current_len = 0

        for para in paragraphs:
            if len(para) > target_max:
                sentences = re.split(r"(?<=[。！？…」”])", para)
                sub_units = [s.strip() for s in sentences if s.strip()]
            else:
                sub_units = [para]

            for unit in sub_units:
                if current_len + len(unit) > target_max and current_len >= target_min:
                    chunk_text = "\n".join(current_paras)
                    chunks.append(
                        {
                            "volume_title": volume_title,
                            "chapter_title": chapter_title,
                            "content": chunk_text,
                            "char_count": len(chunk_text),
                        }
                    )
                    overlap: List[str] = []
                    olen = 0
                    for prev in reversed(current_paras):
                        if olen + len(prev) <= overlap_chars or not overlap:
                            overlap.insert(0, prev)
                            olen += len(prev)
                        else:
                            break
                    current_paras = overlap
                    current_len = sum(len(x) for x in current_paras)

                current_paras.append(unit)
                current_len += len(unit)

        if current_paras:
            chunk_text = "\n".join(current_paras)
            # P0-4: 每个场景组的尾部独立成片。旧逻辑把不足 60 字的尾部并入
            # chunks[-1]，而后者可能属于上一个场景组，导致跨场景内容污染，
            # 与上方 "scenes never bleed across dividers" 的约定相悖。
            # 短场景独立成片只损失极少量上下文连续性，却保证了切片语义纯净。
            chunks.append(
                {
                    "volume_title": volume_title,
                    "chapter_title": chapter_title,
                    "content": chunk_text,
                    "char_count": len(chunk_text),
                }
            )

    return chunks


# P2-4: posseg 动词口径密度换算系数。实测 posseg(动词 + 二元动作短语) 的百字密度
# 约为旧单字集合口径的 10~20 倍；保留该系数可把 action_density 换回旧量纲，
# 使既有阈值（战斗标签 1.2 / 强动作 1.4~2.0 / high_action 筛选 1.2）语义不漂移，
# 下游 trend_deconstruct_service.py 与 projects.py 的阈值无需联动修改。
_ACTION_DENSITY_SCALE = 20.0


def analyze_chunk_local(text: str) -> Dict[str, Any]:
    """Fast zero-cost stylometric & trope analyzer for Chinese webnovels."""
    clean_len = max(1, len(re.sub(r"\s+", "", text)))

    # 1. Dialogue ratio
    quoted_chars = sum(len(m) for m in re.findall(r"[“「]([^”」]*)[”」]", text))
    dialogue_ratio = round(min(1.0, quoted_chars / clean_len), 3)

    # 2. Average sentence length
    sentences = [s.strip() for s in re.split(r"[。！？…\n]+", text) if len(s.strip()) > 1]
    avg_sentence_len = round(
        sum(len(s) for s in sentences) / max(1, len(sentences)), 1
    )

    # 3. Action verb density (per 100 chars)
    # P2-4: 旧版单字集合会把"剑/刀"名词与"退"等状态词误算为动作，同时漏掉大量真正动词。
    # 现改用 jieba.posseg：统计动词词性（flag 以 'v' 开头）的词语数，并额外计入
    # "动词 + 动词/趋向补语"构成的二元动作短语，再按百字归一化并换算回旧量纲。
    try:
        _ensure_jieba_ready()
        pos_tokens = [(w.word, w.flag) for w in pseg.cut(text)]
        verb_hits = sum(1 for _word, flag in pos_tokens if flag.startswith("v"))
        bigram_hits = sum(
            1
            for (_w1, f1), (_w2, f2) in zip(pos_tokens, pos_tokens[1:])
            if f1.startswith("v") and (f2.startswith("v") or f2 in ("f", "d", "p", "r"))
        )
        action_density = round(
            ((verb_hits + bigram_hits) / clean_len) * 100 / _ACTION_DENSITY_SCALE, 2
        )
    except Exception:
        # posseg 不可用时退化为旧单字口径，保证零成本分析永不中断
        action_words = re.findall(
            r"(拳|剑|刀|劈|斩|刺|轰|砸|扫|踢|抓|捏|踩|掠|闪|退|震|碎|裂|爆|射|抽|甩)",
            text,
        )
        action_density = round((len(action_words) / clean_len) * 100, 2)

    # 4. Trope tags
    tags: List[str] = []
    if dialogue_ratio >= 0.35 or text.count("“") >= 4:
        tags.append("对话")
    if action_density >= 1.2:
        tags.append("战斗")
    if any(k in text for k in ("嘲讽", "废物", "不可能", "震惊", "骇然", "蝼蚁", "跪", "打脸", "怎么可能")):
        tags.append("装逼打脸")
    if any(k in text for k in ("拍卖", "竞拍", "报价", "灵石", "压轴", "捡漏")):
        tags.append("拍卖捡漏")
    if any(k in text for k in ("擂台", "大比", "比武", "晋级", "长老", "抽签")):
        tags.append("宗门大比")
    if any(k in text for k in ("秘境", "遗迹", "禁制", "传承", "阵法", "夺宝")):
        tags.append("秘境夺宝")
    if any(k in text for k in ("藏拙", "扮猪", "区区", "外门", "杂役", "笑而不语")):
        tags.append("扮猪吃虎")
    if any(k in text for k in ("境界", "宗门", "功法", "品阶", "大帝", "规则", "修炼")):
        tags.append("设定")
    if any(k in text for k in ("黑影", "诡异", "秘密", "究竟", "杀机", "危机")):
        tags.append("悬念")

    structural_patterns = detect_structural_patterns(text)
    for pat_tag in ("权谋设局", "规则怪谈", "基建种田", "末世囤货", "情感拉扯"):
        if pat_tag in structural_patterns and pat_tag not in tags:
            tags.append(pat_tag)

    if not tags:
        tags.append("日常")

    # 5. Narrative role
    if "装逼打脸" in tags or ("战斗" in tags and action_density >= 2.0):
        narrative_role = "高潮爆发"
    elif "悬念" in tags or "规则怪谈" in tags:
        narrative_role = "冲突/悬念"
    elif "权谋设局" in tags:
        narrative_role = "权谋交锋"
    elif "设定" in tags or "基建种田" in tags:
        narrative_role = "设定铺垫"
    elif dialogue_ratio >= 0.45:
        narrative_role = "群像交锋"
    else:
        narrative_role = "日常推进"

    return {
        "tags": tags[:3],
        "narrative_role": narrative_role,
        "structural_patterns": structural_patterns,
        "dialogue_ratio": dialogue_ratio,
        "avg_sentence_len": avg_sentence_len,
        "action_density": action_density,
    }


def tokenize_zh(text: str) -> str:
    _ensure_jieba_ready()
    words = [w.strip() for w in jieba.cut_for_search(text) if len(w.strip()) > 0]
    return " ".join(words)


def _prepare_chunks_sync(
    file_name: str, raw_bytes: bytes
) -> Tuple[List[Dict[str, Any]], List[str], List[str], List[Dict[str, Any]], int]:
    if file_name.lower().endswith(".epub"):
        full_text = parse_epub_bytes(raw_bytes)
    else:
        full_text = decode_text_bytes(raw_bytes)

    full_text = clean_novel_text(full_text)
    total_chars = len(re.sub(r"\s+", "", full_text))
    chapters = split_into_chapters(full_text)

    all_chunks: List[Dict[str, Any]] = []
    for vol_title, ch_title, ch_body in chapters:
        all_chunks.extend(chunk_chapter_text(vol_title, ch_title, ch_body))

    if not all_chunks:
        raise ValueError("未能从文件中解析出有效文本切片。")

    tokens_list: List[str] = []
    meta_tokens_list: List[str] = []
    analyses: List[Dict[str, Any]] = []

    for c in all_chunks:
        meta = analyze_chunk_local(c["content"])
        analyses.append(meta)
        tokens_list.append(tokenize_zh(c["content"]))
        patterns_str = " ".join(meta.get("structural_patterns", []))
        meta_str = f"{c['volume_title']} {c['chapter_title']} {' '.join(meta['tags'])} {meta['narrative_role']} {patterns_str}"
        meta_tokens_list.append(tokenize_zh(meta_str))

    return all_chunks, tokens_list, meta_tokens_list, analyses, total_chars


SEARCH_DIMENSIONS = [
    {"key": "characters", "label": "人物/人设"},
    {"key": "scene", "label": "场景/环境"},
    {"key": "action", "label": "打斗/动作"},
    {"key": "emotion", "label": "情绪/氛围"},
    {"key": "expression", "label": "微表情/神态"},
    {"key": "plot", "label": "情节/爽点"},
    {"key": "items", "label": "物品/宝物/功法"},
    {"key": "dialogue_style", "label": "台词/金句"},
    {"key": "sensory", "label": "感官细节"},
    {"key": "technique", "label": "写作技法"},
]


async def _ai_deep_analyze_batch(chunks_slice: List[Dict[str, Any]], sem: asyncio.Semaphore) -> List[Dict[str, Any]]:
    async with sem:
        items_text = "\n\n".join(
            f"[{idx}] {c['content'][:760]}" for idx, c in enumerate(chunks_slice)
        )
        prompt = (
            f"你是男频网文资深拆书编辑。请多维度拆解以下 {len(chunks_slice)} 个小说片段，为每个片段输出：\n"
            f"0. index: 对应方括号内的整数序号 (0..{len(chunks_slice) - 1})\n"
            f"1. summary: 一句话桥段梗概（25字以内，点出谁做了什么、爽点或冲突）\n"
            f"2. tags: 1~3个标签，仅限 {AVAILABLE_TAGS}\n"
            f"3. role: 叙事功能（如：开篇立危/压抑铺垫/高潮打脸/底牌反杀/群像交锋/收尾悬念）\n"
            "4. dims: 多维索引对象（没有则留空字符串），键包括：\n"
            '   {"characters":"登场人物与身份","scene":"场景与环境","action":"打斗招式与肢体动作","emotion":"情绪氛围","expression":"神态与微表情","plot":"情节桥段模式","items":"物品/宝物/功法","dialogue_style":"台词金句风格","sensory":"感官细节(声音/气味/光影)","technique":"写作技法"}\n'
            '严格返回 JSON 数组，不要任何多余文字。\n\n'
            f"{items_text}"
        )
        try:
            raw = await chat_completion(
                [{"role": "user", "content": prompt}],
                temperature=0.2,
                use_fast=True,
                scene="rag.chunk_deep_analyze",
                scene_detail=f"{len(chunks_slice)}个切片",
            )
            parsed = _strip_think_and_extract_json(raw, expect_array=True)
            if isinstance(parsed, list):
                return [x for x in parsed if isinstance(x, dict)]
        except Exception as exc:
            logger.warning("Deep analyze batch failed: %s", exc)
        return []


async def deep_analyze_book(
    book_id: int,
    max_chunks: int = 40,
    exclude_ids: Optional[Set[int]] = None,
    cancel_check: Optional[Any] = None,
) -> Dict[str, Any]:
    with db_session() as conn:
        sql = """
            SELECT id, volume_title, chapter_title, content, tags, narrative_role
            FROM rag_chunks
            WHERE book_id = ? AND summary = ''
        """
        params: List[Any] = [book_id]
        if exclude_ids:
            capped_ex = list(exclude_ids)[:500]
            placeholders = ",".join("?" for _ in capped_ex)
            sql += f" AND id NOT IN ({placeholders})"
            params.extend(capped_ex)
        sql += " ORDER BY chunk_index ASC LIMIT ?"
        params.append(max_chunks)
        rows = conn.execute(sql, params).fetchall()

    if not rows:
        return {"analyzed": 0, "attempted_ids": [], "message": "所有切片已完成深度拆书分析"}

    chunks_data = [dict(r) for r in rows]
    # P2-4: 每个 chunk 进入批次前检查一次取消标志，避免等到整批 LLM 调用结束才响应终止
    if cancel_check is not None:
        chunks_data = [c for c in chunks_data if not cancel_check()]
        if not chunks_data:
            return {"analyzed": 0, "attempted_ids": [], "message": "任务已取消"}
    attempted_ids = [int(c["id"]) for c in chunks_data]
    sem = asyncio.Semaphore(4)
    batch_size = 8
    batches = [chunks_data[i : i + batch_size] for i in range(0, len(chunks_data), batch_size)]
    batch_results = await asyncio.gather(*[_ai_deep_analyze_batch(b, sem) for b in batches])

    updated_count = 0
    with db_session() as conn:
        for batch, parsed_list in zip(batches, batch_results):
            # Map by explicit index when provided, falling back to positional order
            mapped: Dict[int, Dict[str, Any]] = {}
            for pos, item in enumerate(parsed_list):
                raw_idx = item.get("index")
                if isinstance(raw_idx, int) and 0 <= raw_idx < len(batch) and raw_idx not in mapped:
                    mapped[raw_idx] = item
                elif pos < len(batch) and pos not in mapped:
                    mapped[pos] = item

            for idx, item in mapped.items():
                if cancel_check is not None and cancel_check():
                    break
                chunk = batch[idx]
                summary = str(item.get("summary", "")).strip()[:80]
                if not summary:
                    continue
                raw_tags = item.get("tags", [])
                if not isinstance(raw_tags, list):
                    raw_tags = []
                valid_tags = [t for t in raw_tags if t in AVAILABLE_TAGS][:3]
                role = str(item.get("role", "")).strip() or chunk["narrative_role"]
                raw_dims = item.get("dims", {})
                dims: Dict[str, str] = {}
                if isinstance(raw_dims, dict):
                    for d in SEARCH_DIMENSIONS:
                        k = d["key"]
                        v = str(raw_dims.get(k, "")).strip()
                        if v:
                            dims[k] = v[:100]

                if not valid_tags:
                    valid_tags = json.loads(chunk["tags"] or "[]")

                conn.execute(
                    "UPDATE rag_chunks SET summary = ?, tags = ?, narrative_role = ?, dimensions_json = ? WHERE id = ?",
                    (
                        summary,
                        json.dumps(valid_tags, ensure_ascii=False),
                        role,
                        json.dumps(dims, ensure_ascii=False),
                        chunk["id"],
                    ),
                )
                dims_text = " ".join(dims.values())
                # Preserve RAG 3.0 cross-genre structural fingerprints in meta_tokens after deep analysis
                patterns_str = " ".join(detect_structural_patterns(chunk["content"]))
                meta_str = f"{chunk['volume_title']} {chunk['chapter_title']} {summary} {' '.join(valid_tags)} {role} {patterns_str} {dims_text}"
                conn.execute(
                    "UPDATE rag_chunks_fts SET meta_tokens = ? WHERE chunk_id = ?",
                    (tokenize_zh(meta_str), chunk["id"]),
                )
                updated_count += 1

        conn.execute(
            "UPDATE rag_books SET deep_analyzed_chunks = (SELECT COUNT(*) FROM rag_chunks WHERE book_id = ? AND summary != '') WHERE id = ?",
            (book_id, book_id),
        )

    return {"analyzed": updated_count, "attempted_ids": attempted_ids}


def cancel_job(job_id: str) -> bool:
    tm_cancel_task(job_id)
    job = RAG_JOBS.get(job_id)
    if not job:
        return False
    job["cancelled"] = True
    if job.get("stage") not in ("done", "error", "cancelled"):
        job["detail"] = "正在终止拆书任务（等待当前小批完成）..."
    return True


def start_deep_analyze_all_job(book_id: int) -> str:
    _prune_jobs()
    job_id = str(uuid.uuid4())
    with db_session() as conn:
        book = conn.execute("SELECT title, total_chunks FROM rag_books WHERE id = ?", (book_id,)).fetchone()
        pending = conn.execute(
            "SELECT COUNT(*) FROM rag_chunks WHERE book_id = ? AND summary = ''", (book_id,)
        ).fetchone()[0]
    title = book["title"] if book else f"书目#{book_id}"
    total = book["total_chunks"] if book else pending

    RAG_JOBS[job_id] = {
        "job_id": job_id,
        "stage": "analyzing",
        "progress": 0,
        "detail": f"准备全本拆解《{title}》（待拆 {pending} / 共 {total} 切片）",
        "error": None,
        "cancelled": False,
        "book": None,
        "_created_ts": time.time(),
    }
    tm_create_task(
        task_id=job_id,
        task_type="rag_deep_analyze",
        title=f"全本拆解《{title}》",
        detail=RAG_JOBS[job_id]["detail"],
        progress=0,
    )

    async def _runner():
        done_in_job = 0
        # P2-4: 失败 chunk 不再永久拉黑。retry_ids 记录待下一轮重试的切片，最多重试 2 次；
        # 只有达到重试上限的切片才进入 blacklisted_ids，避免一次 LLM 抖动就永久丢失内容。
        blacklisted_ids: Set[int] = set()
        retry_ids: List[int] = []
        retry_counts: Dict[int, int] = {}
        consecutive_zero = 0

        def _is_cancelled() -> bool:
            return bool(RAG_JOBS[job_id].get("cancelled") or tm_is_cancelled(job_id))

        def _queue_for_retry(cid: int) -> bool:
            """True = 仍会重试；False = 已达 2 次上限，永久跳过。"""
            count = int(retry_counts.get(cid, 0)) + 1
            retry_counts[cid] = count
            if count >= 2:
                blacklisted_ids.add(cid)
                return False
            retry_ids.append(cid)
            return True

        try:
            while True:
                if _is_cancelled():
                    msg = f"已手动终止《{title}》拆书（本次已保存 {done_in_job}/{pending} 切片）"
                    RAG_JOBS[job_id].update({"stage": "cancelled", "detail": msg})
                    tm_update_task(job_id, status="cancelled", detail=msg)
                    return
                retry_ids = []
                res = await deep_analyze_book(
                    book_id,
                    max_chunks=16,
                    exclude_ids=blacklisted_ids,
                    cancel_check=_is_cancelled,
                )
                if _is_cancelled():
                    msg = f"已手动终止《{title}》拆书（本次已保存 {done_in_job}/{pending} 切片）"
                    RAG_JOBS[job_id].update({"stage": "cancelled", "detail": msg})
                    tm_update_task(job_id, status="cancelled", detail=msg)
                    return
                attempted = res.get("attempted_ids", [])
                analyzed = int(res.get("analyzed", 0))
                if not attempted:
                    break
                if analyzed <= 0:
                    retriable = sum(1 for cid in attempted if _queue_for_retry(int(cid)))
                    consecutive_zero += 1
                    if consecutive_zero >= 3 and retriable == 0:
                        break
                    continue
                consecutive_zero = 0
                if analyzed < len(attempted):
                    with db_session() as conn:
                        placeholders = ",".join("?" for _ in attempted)
                        still_empty = conn.execute(
                            f"SELECT id FROM rag_chunks WHERE id IN ({placeholders}) AND summary = ''",
                            attempted,
                        ).fetchall()
                    for row in still_empty:
                        _queue_for_retry(int(row["id"]))

                done_in_job += analyzed
                pct = min(99, int((done_in_job / max(1, pending)) * 100))
                if _is_cancelled():
                    msg = f"已手动终止《{title}》拆书（本次已保存 {done_in_job}/{pending} 切片）"
                    RAG_JOBS[job_id].update({"stage": "cancelled", "progress": pct, "detail": msg})
                    tm_update_task(job_id, status="cancelled", progress=pct, detail=msg)
                    return
                retry_note = f"，待重试 {len(retry_ids)} 个切片" if retry_ids else ""
                detail_msg = f"《{title}》全本拆解中：已完成 {done_in_job} / {pending} 切片 ({pct}%){retry_note}"
                RAG_JOBS[job_id].update({"stage": "analyzing", "progress": pct, "detail": detail_msg})
                tm_update_task(job_id, progress=pct, detail=detail_msg)
            skip_note = f"，跳过 {len(blacklisted_ids)} 个重试失败的异常切片" if blacklisted_ids else ""
            done_msg = f"《{title}》全部拆解完成（本次新增 {done_in_job} 切片{skip_note}）"
            RAG_JOBS[job_id].update({"stage": "done", "progress": 100, "detail": done_msg})
            tm_complete_task(job_id, detail=done_msg)
        except Exception as exc:
            err_msg = f"全本拆解中断: {exc}"
            RAG_JOBS[job_id].update(
                {
                    "stage": "error",
                    "progress": RAG_JOBS[job_id]["progress"],
                    "detail": err_msg,
                    "error": str(exc),
                }
            )
            tm_fail_task(job_id, str(exc), detail=err_msg)

    tm_track_background_task(_runner(), name=f"rag_deep_analyze:{job_id}")
    return job_id


async def macro_analyze_book(book_id: int) -> Dict[str, Any]:
    with db_session() as conn:
        book = conn.execute("SELECT * FROM rag_books WHERE id = ?", (book_id,)).fetchone()
        if not book:
            raise ValueError("参考书不存在")
        all_chunks = conn.execute(
            """
            SELECT chunk_index, chapter_title, content, summary, tags, dimensions_json,
                   dialogue_ratio, action_density
            FROM rag_chunks
            WHERE book_id = ?
            ORDER BY chunk_index ASC
            """,
            (book_id,),
        ).fetchall()

    if not all_chunks:
        raise ValueError("该书暂无切片数据")

    n = len(all_chunks)
    # Hierarchical Sampling 2.0: leverage already deep-analyzed summaries across the whole book + high-action/climax highlights
    summarized_timeline: List[str] = []
    for c in all_chunks:
        if (c["summary"] or "").strip():
            summarized_timeline.append(f"[#{c['chunk_index']+1} {c['chapter_title']}] {c['summary']}")
    timeline_block = ""
    if len(summarized_timeline) >= 8:
        # Evenly sample up to 48 deep-analyzed chunk summaries across the entire book arc
        step = max(1, len(summarized_timeline) // 48)
        picked_tl = summarized_timeline[::step][:48]
        timeline_block = "【全书已拆解剧情脉络总览】\n" + "\n".join(picked_tl) + "\n\n"

    # Pick opening 6 chunks + mid-arc evenly spaced + highest-climax/thrill chunks + finale 4 chunks
    base_indices = set(
        list(range(min(6, n)))
        + [int(n * r) for r in (0.18, 0.32, 0.48, 0.64, 0.78, 0.88)]
        + list(range(max(0, n - 4), n))
    )
    # Add up to 4 peak climax chunks identified by cross-genre tags or local action/dialogue peaks
    climax_candidates = [
        idx
        for idx, c in enumerate(all_chunks)
        if idx not in base_indices
        and (
            any(k in (c["tags"] or "") for k in ("装逼打脸", "战斗", "悬念", "权谋设局", "规则怪谈", "末世囤货"))
            or float(c["action_density"] or 0.0) >= 1.3
            or float(c["dialogue_ratio"] or 0.0) >= 0.48
        )
    ]
    if climax_candidates:
        c_step = max(1, len(climax_candidates) // 4)
        base_indices.update(climax_candidates[::c_step][:4])

    sample_indices = sorted(idx for idx in base_indices if 0 <= idx < n)
    samples_text = []
    for idx in sample_indices[:18]:
        c = all_chunks[idx]
        samples_text.append(
            f"[片段#{idx+1} · {c['chapter_title']}]\n"
            f"{'梗概: ' + c['summary'] + chr(10) if c['summary'] else ''}"
            f"{c['content'][:600]}"
        )

    joined_samples = timeline_block + "\n\n---\n\n".join(samples_text)
    prompt = [
        {
            "role": "system",
            "content": (
                "你是起点/番茄金牌审稿编辑与资深拆书专家（融合商业拆书与三幕剧结构）。\n"
                "【证据锚定铁律】：所有拆解结论必须引用样本中的具体角色名、道具/能力名或事件证据，严禁输出空泛套话！\n"
                "请根据下面抽样的小说开篇、中段与高潮片段，为这本书生成一份**完整、深刻、可直接用于仿写与立项参考的全书拆书报告**。\n"
                "严格输出合法 JSON（不要 markdown 代码块外多余文字）：\n"
                "{\n"
                '  "story_overview": "讲了一个什么样的故事（含核心卖点Logline、主线升级/变现闭环、读者核心期待感）",\n'
                '  "deconstruction_dimensions": {\n'
                '    "genre_positioning": "题材定位与细分切口",\n'
                '    "pov_and_hook": "开篇切入视角与核心钩子",\n'
                '    "thrill_mechanism": "核心爽点与情绪释放机制",\n'
                '    "pacing_rhythm": "整体节奏曲线与断章规律"\n'
                "  },\n"
                '  "world_bible": "Markdown格式：世界观架构、力量/境界刻度尺、金手指机制与关系变现方式、核心势力与宝物规则",\n'
                '  "character_cards": [\n'
                '    {"name":"角色名","role":"主角/核心反派/关键配角","personality":"性格标签与反差","desire_and_flaw":"核心欲望与性格缺陷","ability":"金手指/战力/底牌","arc":"成长或命运弧光"}\n'
                "  ],\n"
                '  "character_relations": "Markdown格式：正/反/中三方阵营格局、核心人物网与利益/宿命/情感冲突关系",\n'
                '  "golden_three_chapters": "Markdown格式：黄金三章逐章拆解（立危、破局、钩子与代入感四要素，附具体事件证据）",\n'
                '  "plot_and_pacing": "Markdown格式：压抑-铺垫-爆发的循环结构与高潮设计规律",\n'
                '  "style_and_techniques": "Markdown格式：文风指纹（句式/对话/感官/微表情描写特色）与可复用写作技法",\n'
                '  "scene_style_dna": {\n'
                '    "global": "全局视角、句长习惯与核心禁忌（80字内）",\n'
                '    "battle": "战斗/动作场景写法特征（未出现可留空）",\n'
                '    "dialogue": "群像对话口癖与潜台词特征（未出现可留空）",\n'
                '    "thrill": "爆发/打脸/反转释放节奏特征（未出现可留空）",\n'
                '    "daily": "日常/发育/交易烟火气特征（未出现可留空）",\n'
                '    "suspense": "悬疑/压迫/钩子铺设特征（未出现可留空）",\n'
                '    "scene": "环境与人物交互描写特征（未出现可留空）"\n'
                "  }\n"
                "}"
            ),
        },
        {
            "role": "user",
            "content": f"书名：《{book['title']}》\n作者：{book['author'] or '未知'}\n总字数：约{book['total_chars'] or 0}字\n\n{joined_samples}",
        },
    ]

    raw = await chat_completion(
        prompt,
        temperature=0.45,
        tier="architect",
        scene="rag.book_report",
        scene_detail=f"《{book['title']}》",
    )
    report = _strip_think_and_extract_json(raw, expect_array=False)
    if not isinstance(report, dict):
        raise ValueError("未能解析全书拆书报告 JSON")
    report_str = json.dumps(report, ensure_ascii=False)

    with db_session() as conn:
        conn.execute("UPDATE rag_books SET book_report = ? WHERE id = ?", (report_str, book_id))

    return {"book_id": book_id, "report": report}


def _norm_book_str(val: str) -> str:
    return re.sub(r"[《》【】\[\]\s：:·\-—_]+", "", val or "").strip().lower()


def _find_existing_rag_book(conn: Any, file_hash: str, title: str, author: str) -> Tuple[Optional[Dict[str, Any]], str]:
    row_hash = conn.execute("SELECT * FROM rag_books WHERE file_hash = ?", (file_hash,)).fetchone()
    if row_hash:
        return dict(row_hash), "hash"
    nt = _norm_book_str(title)
    na = _norm_book_str(author)
    if not nt:
        return None, ""
    rows = conn.execute("SELECT * FROM rag_books ORDER BY id DESC").fetchall()
    for r in rows:
        if _norm_book_str(r["title"]) != nt:
            continue
        ra = _norm_book_str(r["author"] or "")
        if na and ra and na != ra and na not in ra and ra not in na:
            continue
        return dict(r), "title"
    return None, ""


async def ingest_novel(
    title: str,
    author: str,
    file_name: str,
    raw_bytes: bytes,
    auto_tag: bool = False,
    overwrite: bool = False,
    job_id: Optional[str] = None,
) -> Dict[str, Any]:
    t0 = time.perf_counter()
    file_hash = hashlib.sha256(raw_bytes).hexdigest()

    def _update_job(stage: str, progress: int, detail: str) -> None:
        if job_id and job_id in RAG_JOBS:
            RAG_JOBS[job_id].update({"stage": stage, "progress": progress, "detail": detail})
        if job_id:
            tm_update_task(job_id, progress=progress, detail=detail)

    preserved_chunks: Dict[Tuple[str, str], Dict[str, str]] = {}
    preserved_by_content_hash: Dict[str, Dict[str, str]] = {}
    preserved_book_report = ""
    reuse_book_id: Optional[int] = None

    with db_session() as conn:
        existing, match_kind = _find_existing_rag_book(conn, file_hash, title, author)
        if existing:
            if not overwrite:
                if match_kind == "hash":
                    raise ValueError(f"检测到完全相同的文件已入库（《{existing['title']}》），如需更新后续章节请勾选覆盖（保留已拆切片进度）。")
                raise ValueError(f"检测到参考书库已存在同名书籍《{existing['title']}》，不能重复建档重拆；请勾选覆盖以原地追加/更新后续章节（已拆切片会自动保留）。")
            reuse_book_id = int(existing["id"])
            preserved_book_report = str(existing.get("book_report") or "")
            old_rows = conn.execute(
                """
                SELECT chapter_title, content, summary, tags, narrative_role, dimensions_json
                FROM rag_chunks
                WHERE book_id = ? AND summary != ''
                """,
                (reuse_book_id,),
            ).fetchall()
            for r in old_rows:
                ch_hash = hashlib.sha1(str(r["content"] or "").strip().encode("utf-8")).hexdigest()
                snap = {
                    "summary": str(r["summary"] or ""),
                    "tags": str(r["tags"] or "[]"),
                    "narrative_role": str(r["narrative_role"] or ""),
                    "dimensions_json": str(r["dimensions_json"] or "{}"),
                }
                preserved_chunks[(str(r["chapter_title"] or "").strip(), ch_hash)] = snap
                preserved_by_content_hash[ch_hash] = snap

    _update_job("parsing", 15, "正在清洗文本并识别卷/章/场景边界...")
    all_chunks, tokens_list, meta_tokens_list, analyses, total_chars = await asyncio.to_thread(
        _prepare_chunks_sync, file_name, raw_bytes
    )

    _update_job("embedding", 55, f"已切分 {len(all_chunks)} 个场景切片，正在构建检索索引...")
    embeddings: Optional[np.ndarray] = None
    try:
        embeddings = await get_api_embeddings(
            [c["content"] for c in all_chunks],
            scene="rag.embedding_ingest",
            scene_detail=f"《{title}》({len(all_chunks)}片)",
        )
    except Exception:
        embeddings = None

    now = datetime.now().isoformat(timespec="seconds")
    _update_job("saving", 75, "正在写入 SQLite 与 FTS5 多列倒排索引...")

    def _write_db() -> int:
        with db_session() as conn:
            if reuse_book_id is not None:
                conn.execute("DELETE FROM rag_chunks WHERE book_id = ?", (reuse_book_id,))
                conn.execute("DELETE FROM rag_chunks_fts WHERE book_id = ?", (reuse_book_id,))
                conn.execute(
                    """
                    UPDATE rag_books
                    SET title = ?, author = COALESCE(NULLIF(?, ''), author), file_name = ?, file_hash = ?,
                        total_chunks = ?, total_chars = ?, auto_tagged = CASE WHEN auto_tagged = 1 OR ? = 1 THEN 1 ELSE 0 END,
                        book_report = CASE WHEN book_report = '' THEN ? ELSE book_report END
                    WHERE id = ?
                    """,
                    (
                        title,
                        author,
                        file_name,
                        file_hash,
                        len(all_chunks),
                        total_chars,
                        1 if auto_tag else 0,
                        preserved_book_report,
                        reuse_book_id,
                    ),
                )
                book_id = reuse_book_id
            else:
                cur = conn.execute(
                    """
                    INSERT INTO rag_books (title, author, file_name, file_hash, total_chunks, total_chars, auto_tagged, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (title, author, file_name, file_hash, len(all_chunks), total_chars, 1 if auto_tag else 0, now),
                )
                book_id = cur.lastrowid

            from .cloud_sync_service import clear_sync_tombstone

            clear_sync_tombstone(conn, "rag_book", title)

            fts_rows = []
            for idx, chunk in enumerate(all_chunks):
                meta = analyses[idx]
                c_hash = hashlib.sha1(str(chunk["content"] or "").strip().encode("utf-8")).hexdigest()
                prev = (
                    preserved_chunks.get((str(chunk["chapter_title"] or "").strip(), c_hash))
                    or preserved_by_content_hash.get(c_hash)
                )
                row_summary = prev["summary"] if prev else ""
                row_tags_json = prev["tags"] if prev else json.dumps(meta["tags"], ensure_ascii=False)
                row_role = (prev["narrative_role"] or meta["narrative_role"]) if prev else meta["narrative_role"]
                row_dims_json = prev["dimensions_json"] if prev else "{}"

                emb_blob = (
                    embeddings[idx].astype(np.float32).tobytes()
                    if embeddings is not None and idx < len(embeddings)
                    else None
                )
                c_cur = conn.execute(
                    """
                    INSERT INTO rag_chunks (
                        book_id, volume_title, chapter_title, chunk_index, content,
                        summary, tags, narrative_role, dialogue_ratio, avg_sentence_len,
                        action_density, tokens, char_count, embedding, dimensions_json
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        book_id,
                        chunk["volume_title"],
                        chunk["chapter_title"],
                        idx,
                        chunk["content"],
                        row_summary,
                        row_tags_json,
                        row_role,
                        meta["dialogue_ratio"],
                        meta["avg_sentence_len"],
                        meta["action_density"],
                        tokens_list[idx],
                        chunk["char_count"],
                        emb_blob,
                        row_dims_json,
                    ),
                )
                fts_rows.append((c_cur.lastrowid, book_id, tokens_list[idx], meta_tokens_list[idx]))

            conn.executemany(
                "INSERT INTO rag_chunks_fts (chunk_id, book_id, tokens, meta_tokens) VALUES (?, ?, ?, ?)",
                fts_rows,
            )
            return book_id

    book_id = await asyncio.to_thread(_write_db)
    _VECTOR_CACHE.invalidate()

    deep_count = 0
    if auto_tag:
        _update_job("analyzing", 85, "正在并发执行 AI 深度拆书分析（前 40 个高价值切片）...")
        res = await deep_analyze_book(book_id, max_chunks=40)
        deep_count = res.get("analyzed", 0)

    elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
    result = {
        "id": book_id,
        "title": title,
        "author": author,
        "file_name": file_name,
        "total_chunks": len(all_chunks),
        "total_chars": total_chars,
        "deep_analyzed_chunks": deep_count,
        "auto_tagged": auto_tag,
        "elapsed_ms": elapsed_ms,
        "created_at": now,
    }
    if job_id and job_id in RAG_JOBS:
        RAG_JOBS[job_id].update({"stage": "done", "progress": 100, "detail": f"入库完成（耗时 {elapsed_ms} ms）", "book": result})
    if job_id:
        tm_complete_task(job_id, detail=f"《{title}》入库完成（{len(all_chunks)} 切片，耗时 {elapsed_ms} ms）")
    return result


def start_ingest_job(
    title: str,
    author: str,
    file_name: str,
    raw_bytes: bytes,
    auto_tag: bool = False,
    overwrite: bool = False,
) -> str:
    _prune_jobs()
    job_id = str(uuid.uuid4())[:8]
    RAG_JOBS[job_id] = {
        "job_id": job_id,
        "stage": "queued",
        "progress": 5,
        "detail": "任务已创建，准备解析...",
        "error": None,
        "book": None,
        "_created_ts": time.time(),
    }
    tm_create_task(
        task_id=job_id,
        task_type="rag_ingest",
        title=f"书库入库《{title}》",
        detail="任务已创建，准备解析...",
        progress=5,
    )

    async def _runner():
        try:
            await ingest_novel(
                title=title,
                author=author,
                file_name=file_name,
                raw_bytes=raw_bytes,
                auto_tag=auto_tag,
                overwrite=overwrite,
                job_id=job_id,
            )
        except Exception as exc:
            RAG_JOBS[job_id].update({"stage": "error", "progress": 0, "error": str(exc), "detail": str(exc)})
            tm_fail_task(job_id, str(exc))

    tm_track_background_task(_runner(), name=f"rag_ingest:{job_id}")
    return job_id


ZH_STOPWORDS = {
    "的", "了", "在", "是", "我", "有", "和", "就", "不", "人", "都", "一", "一个",
    "上", "也", "很", "到", "说", "要", "去", "你", "会", "着", "没有", "看", "好",
    "自己", "这", "那", "什么", "怎么", "为什么", "这个", "那个", "一下", "起来",
    "出去", "进来", "过来", "过去", "这里", "那里", "他们", "她们", "我们", "你们",
    "然后", "但是", "可是", "因为", "所以", "如果", "虽然", "不过", "只是", "已经",
    "或者", "还是", "以及", "关于", "对于", "通过", "进行", "开始", "之后", "此时",
}


def _extract_core_and_syn_tokens(query: str, expand_query: bool = True) -> Tuple[List[str], List[str]]:
    _ensure_jieba_ready()
    raw_tokens = [w.strip() for w in jieba.cut_for_search(query) if len(w.strip()) > 1]
    core_tokens = [t for t in raw_tokens if t not in ZH_STOPWORDS]
    if not core_tokens:
        core_tokens = [w.strip() for w in jieba.cut(query) if w.strip() and w.strip() not in ZH_STOPWORDS]
    if not core_tokens:
        core_tokens = [w.strip() for w in jieba.cut(query) if w.strip()]

    # Deduplicate core tokens
    core_unique: List[str] = []
    seen = set()
    for t in core_tokens:
        if t not in seen:
            seen.add(t)
            core_unique.append(t)

    syn_unique: List[str] = []
    if expand_query:
        for key, syns in WEBNOVEL_SYNONYMS.items():
            if key in query or any(key in t for t in core_unique):
                for s in syns:
                    if s not in seen:
                        seen.add(s)
                        syn_unique.append(s)

    return core_unique, syn_unique


async def _expand_query_ai(query: str) -> List[str]:
    prompt = (
        "你是一位男频网文检索专家。请将下面这段写作需求/剧情描述，扩写为 6~10 个在小说正文中高频出现的具体动作词、情绪反应词或场景名词（空格分隔，只输出关键词）：\n"
        f"{query[:300]}"
    )
    try:
        raw = await chat_completion(
            [{"role": "user", "content": prompt}],
            temperature=0.3,
            max_tokens=80,
            use_fast=True,
            scene="rag.query_rewrite",
            scene_detail=query[:60],
        )
        return [w.strip() for w in re.split(r"[\s,，、]+", raw) if len(w.strip()) > 1 and w.strip() not in ZH_STOPWORDS][:10]
    except Exception:
        return []


def _build_chunk_filter_sql(
    alias: str,
    style_filter: Optional[str] = None,
    tags: Optional[List[str]] = None,
) -> Tuple[str, List[Any]]:
    """Build SQL filter clauses for style_filter & tags so FTS/fallback limits never drop valid hits."""
    clauses: List[str] = []
    params: List[Any] = []
    if style_filter == "fast_pacing":
        clauses.append(f"{alias}.avg_sentence_len <= 24")
    elif style_filter == "high_dialogue":
        clauses.append(f"{alias}.dialogue_ratio >= 0.30")
    elif style_filter == "high_action":
        clauses.append(f"{alias}.action_density >= 1.2")

    clean_tags = [str(t).strip().replace('"', "") for t in (tags or []) if str(t).strip()]
    if clean_tags:
        tag_ors = " OR ".join(f"{alias}.tags LIKE ?" for _ in clean_tags)
        clauses.append(f"({tag_ors})")
        params.extend(f'%"{t}"%' for t in clean_tags)

    if not clauses:
        return "", []
    return " AND " + " AND ".join(clauses), params


def _eligible_chunk_ids_sync(
    book_ids: Optional[List[int]],
    style_filter: Optional[str],
    tags: Optional[List[str]],
) -> Optional[Set[int]]:
    filter_sql, filter_params = _build_chunk_filter_sql("rag_chunks", style_filter, tags)
    if not filter_sql:
        return None
    sql = "SELECT id FROM rag_chunks WHERE 1=1"
    params: List[Any] = []
    if book_ids:
        placeholders = ",".join("?" for _ in book_ids)
        sql += f" AND book_id IN ({placeholders})"
        params.extend(book_ids)
    sql += filter_sql
    params.extend(filter_params)
    with db_session() as conn:
        rows = conn.execute(sql, params).fetchall()
    return {int(r["id"]) for r in rows}


def _run_fts_query(
    terms: List[str],
    book_ids: Optional[List[int]],
    limit: int,
    style_filter: Optional[str] = None,
    tags: Optional[List[str]] = None,
) -> List[Tuple[int, float]]:
    if not terms:
        return []
    fts_query = " OR ".join(f'"{t}"' for t in terms[:24])
    filter_sql, filter_params = _build_chunk_filter_sql("c", style_filter, tags)
    # FTS5 columns: (chunk_id UNINDEXED, book_id UNINDEXED, tokens, meta_tokens)
    if filter_sql:
        sql = f"""
            SELECT rag_chunks_fts.chunk_id, bm25(rag_chunks_fts, 0.0, 0.0, 1.0, 2.6) AS rank
            FROM rag_chunks_fts
            JOIN rag_chunks c ON c.id = rag_chunks_fts.chunk_id
            WHERE rag_chunks_fts MATCH ?{filter_sql}
        """
        params: List[Any] = [fts_query, *filter_params]
        if book_ids:
            placeholders = ",".join("?" for _ in book_ids)
            sql += f" AND rag_chunks_fts.book_id IN ({placeholders})"
            params.extend(book_ids)
    else:
        sql = """
            SELECT chunk_id, bm25(rag_chunks_fts, 0.0, 0.0, 1.0, 2.6) AS rank
            FROM rag_chunks_fts
            WHERE rag_chunks_fts MATCH ?
        """
        params = [fts_query]
        if book_ids:
            placeholders = ",".join("?" for _ in book_ids)
            sql += f" AND book_id IN ({placeholders})"
            params.extend(book_ids)
    sql += " ORDER BY rank ASC LIMIT ?"
    params.append(limit)

    try:
        with db_session() as conn:
            rows = conn.execute(sql, params).fetchall()
        return [(int(r["chunk_id"]), abs(float(r["rank"]))) for r in rows]
    except Exception as exc:
        logger.warning("FTS5 query failed (%s), falling back to empty candidates", exc)
        return []


def _fts_ranked_candidates(
    core_tokens: List[str],
    syn_tokens: List[str],
    book_ids: Optional[List[int]],
    limit: int = 200,
    style_filter: Optional[str] = None,
    tags: Optional[List[str]] = None,
) -> List[Tuple[int, float]]:
    # Tiered FTS5 recall: run high-precision core-token query first so noisy synonyms never crowd out exact hits
    sanitize_re = re.compile(r'["\'\*\:\-\(\)\^\.\[\]\{\}\\\/]+')
    clean_core = [sanitize_re.sub("", t).strip() for t in core_tokens[:20] if t]
    clean_core = [t for t in clean_core if t]
    clean_syn = [sanitize_re.sub("", t).strip() for t in syn_tokens[:14] if t]
    clean_syn = [t for t in clean_syn if t and t not in clean_core]

    # P0-1: The FTS index is built from jieba space-separated tokens (tokenize_zh),
    # but synonym / AI-expanded terms are whole phrases (e.g. "全场死寂", "倒吸凉气").
    # Querying them as quoted phrases never matches the tokenized index. Tokenize
    # them with the same segmenter before querying so synonym recall actually fires.
    tokenized_syn: List[str] = []
    if clean_syn:
        _ensure_jieba_ready()
    for syn in clean_syn:
        for w in jieba.cut_for_search(syn):
            w = w.strip()
            if len(w) > 0 and w not in clean_core and w not in tokenized_syn:
                tokenized_syn.append(w)
    clean_syn = tokenized_syn[:24]

    primary = (
        _run_fts_query(clean_core, book_ids, limit, style_filter=style_filter, tags=tags)
        if clean_core
        else []
    )
    seen = {cid for cid, _ in primary}
    if len(primary) < limit and clean_syn:
        secondary = _run_fts_query(
            clean_syn,
            book_ids,
            max(60, limit - len(primary)),
            style_filter=style_filter,
            tags=tags,
        )
        for cid, score in secondary:
            if cid not in seen:
                seen.add(cid)
                # Slightly attenuate synonym-only recall rank relative to core-token matches
                primary.append((cid, score * 0.7))
                if len(primary) >= limit:
                    break
    return primary


def _fetch_candidate_rows_sync(candidate_ids: List[int]) -> List[Dict[str, Any]]:
    if not candidate_ids:
        return []
    capped = candidate_ids[:360]
    placeholders = ",".join("?" for _ in capped)
    with db_session() as conn:
        rows = conn.execute(
            f"""
            SELECT c.id, c.book_id, b.title AS book_title, c.volume_title, c.chapter_title,
                   c.chunk_index, c.content, c.summary, c.tags, c.narrative_role,
                   c.dialogue_ratio, c.avg_sentence_len, c.action_density, c.char_count,
                   c.dimensions_json
            FROM rag_chunks c
            JOIN rag_books b ON c.book_id = b.id
            WHERE c.id IN ({placeholders})
            """,
            capped,
        ).fetchall()
    return [dict(r) for r in rows]


def _fallback_candidate_ids_sync(
    book_ids: Optional[List[int]],
    limit: int = 80,
    style_filter: Optional[str] = None,
    tags: Optional[List[str]] = None,
) -> List[int]:
    filter_sql, filter_params = _build_chunk_filter_sql("rag_chunks", style_filter, tags)
    with db_session() as conn:
        sql = "SELECT id FROM rag_chunks WHERE 1=1"
        params: List[Any] = []
        if book_ids:
            placeholders = ",".join("?" for _ in book_ids)
            sql += f" AND book_id IN ({placeholders})"
            params.extend(book_ids)
        sql += filter_sql
        params.extend(filter_params)
        sql += " LIMIT ?"
        params.append(limit)
        return [int(r["id"]) for r in conn.execute(sql, params).fetchall()]


async def search_chunks(
    query: str,
    book_ids: Optional[List[int]] = None,
    tags: Optional[List[str]] = None,
    style_filter: Optional[str] = "all",
    dimension: Optional[str] = None,
    expand_query: bool = True,
    use_ai_expand: bool = False,
    mmr_dedup: bool = True,
    top_k: int = 8,
) -> List[Dict[str, Any]]:
    core_tokens, syn_tokens = _extract_core_and_syn_tokens(query, expand_query=expand_query)
    core_tokens = core_tokens[:24]
    if use_ai_expand:
        ai_terms = await _expand_query_ai(query)
        for t in ai_terms:
            if t not in core_tokens and t not in syn_tokens:
                syn_tokens.append(t)

    # Way 1: Multi-column FTS5 BM25 with SQL-level style_filter & tags pushdown
    fts_ranked = await asyncio.to_thread(
        _fts_ranked_candidates,
        core_tokens,
        syn_tokens,
        book_ids,
        max(160, top_k * 20),
        style_filter,
        tags,
    )
    fts_rank_map = {cid: rank_idx for rank_idx, (cid, _) in enumerate(fts_ranked, start=1)}

    # Way 2: In-memory NumPy cosine similarity + rank map for RRF fusion
    vec_sim_map: Dict[int, float] = {}
    vec_rank_map: Dict[int, int] = {}
    try:
        emb = await get_api_embeddings(
            [query],
            use_cache=True,
            scene="rag.embedding_query",
            scene_detail=query[:60],
        )
        if emb is not None and len(emb) == 1:
            q_vec = emb[0]
            chunk_ids, cached_book_ids, matrix = await asyncio.to_thread(_VECTOR_CACHE.get_snapshot)
            if matrix is not None and len(matrix) > 0 and matrix.shape[1] == q_vec.shape[0]:
                sims = matrix @ q_vec
                if book_ids:
                    mask = np.isin(cached_book_ids, np.array(book_ids, dtype=np.int64))
                    sims = np.where(mask, sims, -1.0)
                eligible_ids = await asyncio.to_thread(_eligible_chunk_ids_sync, book_ids, style_filter, tags)
                if eligible_ids is not None:
                    elig_mask = np.isin(chunk_ids, np.array(list(eligible_ids), dtype=np.int64)) if eligible_ids else np.zeros(len(chunk_ids), dtype=bool)
                    sims = np.where(elig_mask, sims, -1.0)
                top_n = min(max(160, top_k * 20), len(sims))
                top_idx = np.argpartition(sims, -top_n)[-top_n:]
                ranked_vec = sorted(
                    ((int(chunk_ids[idx]), float(sims[idx])) for idx in top_idx if sims[idx] > 0),
                    key=lambda x: x[1],
                    reverse=True,
                )
                for r_idx, (cid_v, sim_v) in enumerate(ranked_vec, start=1):
                    vec_sim_map[cid_v] = sim_v
                    vec_rank_map[cid_v] = r_idx
    except Exception:
        pass

    candidate_ids_list = list(dict.fromkeys(list(fts_rank_map.keys()) + list(vec_sim_map.keys())))
    if not candidate_ids_list:
        candidate_ids_list = await asyncio.to_thread(_fallback_candidate_ids_sync, book_ids, 80, style_filter, tags)

    if not candidate_ids_list:
        return []

    rows = await asyncio.to_thread(_fetch_candidate_rows_sync, candidate_ids_list)

    filter_tags = set(tags) if tags else None
    clean_query = re.sub(r"\s+", "", query)
    # Detect narrative structural patterns in query for cross-genre RAG 3.0 structural recall
    query_patterns = set(detect_structural_patterns(query))
    for pname, cues in STRUCTURAL_PATTERN_RULES:
        if pname in query or any(c in query for c in cues[:3]):
            query_patterns.add(pname)

    # Sample at most 36 trigrams so long outline queries don't trigger O(N*300) scans
    if len(clean_query) >= 3:
        raw_phrases = [clean_query[i : i + 3] for i in range(len(clean_query) - 2)]
        if len(raw_phrases) > 36:
            step = max(1, len(raw_phrases) // 36)
            query_phrases = raw_phrases[::step][:36]
        else:
            query_phrases = raw_phrases
    else:
        query_phrases = []
    scored: List[Tuple[float, Dict[str, Any]]] = []
    _rrf_k = 40.0

    for r in rows:
        row_tags = json.loads(r["tags"] or "[]")
        if filter_tags and not (filter_tags & set(row_tags)):
            continue

        if style_filter == "fast_pacing" and r["avg_sentence_len"] > 24:
            continue
        if style_filter == "high_dialogue" and r["dialogue_ratio"] < 0.30:
            continue
        if style_filter == "high_action" and r["action_density"] < 1.2:
            continue

        cid = int(r["id"])
        dims: Dict[str, str] = {}
        try:
            parsed_dims = json.loads(r["dimensions_json"] or "{}")
            if isinstance(parsed_dims, dict):
                dims = {str(k): str(v) for k, v in parsed_dims.items() if v}
        except Exception:
            dims = {}
        dims_blob = " ".join(dims.values())
        row_patterns = detect_structural_patterns(r["content"])
        searchable_blob = f"{r['chapter_title']} {r['summary']} {' '.join(row_tags)} {' '.join(row_patterns)} {dims_blob} {r['content']}"

        # Precision Signal 1: Core query term coverage (0..1)
        core_hits = sum(1 for t in core_tokens if t in searchable_blob)
        core_cov = core_hits / max(1, len(core_tokens))

        # Precision Signal 2: Exact phrase / substring match (0..1)
        exact_bonus = 0.0
        if len(clean_query) >= 2 and clean_query in searchable_blob:
            exact_bonus = 1.0
        elif query_phrases:
            phrase_hits = sum(1 for p in query_phrases if p in searchable_blob)
            exact_bonus = phrase_hits / len(query_phrases)

        # Precision Signal 3: Standard RRF normalized score for FTS5 BM25 (0..1)
        fts_rrf = ((_rrf_k + 1.0) / (_rrf_k + fts_rank_map[cid])) if cid in fts_rank_map else 0.0

        # Precision Signal 4: Synonym coverage (auxiliary recall only)
        syn_hits = sum(1 for s in syn_tokens if s in searchable_blob)
        syn_cov = min(1.0, syn_hits / max(1, min(4, len(syn_tokens)))) if syn_tokens else 0.0

        # Precision Signal 5: Cross-genre structural pattern alignment (RAG 3.0)
        matched_patterns = sorted(query_patterns & set(row_patterns)) if query_patterns else []
        pattern_bonus = min(0.18, 0.10 * len(matched_patterns))

        lex_precision = 0.42 * core_cov + 0.20 * exact_bonus + 0.25 * fts_rrf + 0.13 * syn_cov

        if vec_sim_map:
            vec_sim = vec_sim_map.get(cid, 0.0)
            vec_rrf = ((_rrf_k + 1.0) / (_rrf_k + vec_rank_map[cid])) if cid in vec_rank_map else 0.0
            # True Hybrid RRF + calibrated cosine + lexical precision
            rrf_blend = 0.50 * fts_rrf + 0.50 * vec_rrf
            final_score = 0.35 * rrf_blend + 0.25 * vec_sim + 0.40 * lex_precision + pattern_bonus
        else:
            final_score = lex_precision + pattern_bonus

        dim_hit = False
        if dimension and dimension != "all":
            dim_val = dims.get(dimension, "")
            if dim_val:
                if any(t in dim_val for t in core_tokens) or (len(clean_query) >= 2 and clean_query in dim_val):
                    final_score += 0.35
                    dim_hit = True
                else:
                    final_score += 0.12

        if final_score < 0.06:
            continue

        reasons: List[str] = []
        if matched_patterns:
            reasons.append(f"结构指纹[{matched_patterns[0]}]")
        if dim_hit and dimension:
            dim_label = next((d["label"] for d in SEARCH_DIMENSIONS if d["key"] == dimension), dimension)
            reasons.append(f"维度命中[{dim_label}]")
        if core_cov >= 0.6:
            reasons.append(f"核心词命中({core_hits}/{len(core_tokens)})")
        elif syn_hits > 0:
            reasons.append("桥段同义词匹配")
        if exact_bonus >= 0.4:
            reasons.append("精准短语命中")
        if vec_sim_map.get(cid, 0) >= 0.45:
            reasons.append("语义高度相近")
        if r["avg_sentence_len"] <= 20:
            reasons.append(f"短句快节奏(均{r['avg_sentence_len']}字)")
        if r["dialogue_ratio"] >= 0.35:
            reasons.append(f"高对话({int(r['dialogue_ratio']*100)}%)")
        if r["action_density"] >= 1.5:
            reasons.append("强动作密度")

        scored.append(
            (
                final_score,
                {
                    "id": cid,
                    "book_id": r["book_id"],
                    "book_title": r["book_title"],
                    "volume_title": r["volume_title"],
                    "chapter_title": r["chapter_title"],
                    "chunk_index": r["chunk_index"],
                    "content": r["content"],
                    "summary": r["summary"],
                    "tags": row_tags,
                    "structural_patterns": row_patterns,
                    "narrative_role": r["narrative_role"],
                    "dialogue_ratio": r["dialogue_ratio"],
                    "avg_sentence_len": r["avg_sentence_len"],
                    "action_density": r["action_density"],
                    "char_count": r["char_count"],
                    "dimensions": dims,
                    "score": round(min(0.99, final_score), 4),
                    "match_reasons": reasons[:3],
                },
            )
        )

    scored.sort(key=lambda x: x[0], reverse=True)

    if not mmr_dedup:
        return [item for _, item in scored[:top_k]]

    # P2-4: 真 MMR 去重 —— score = λ*relevance - (1-λ)*max_sim_to_selected, λ=0.7。
    # relevance 沿用上面已算好的 final_score；冗余项优先用向量缓存中的 chunk 向量余弦
    # （vec_sim_map 非空代表向量可用），默认 local_hybrid 无向量时退化为 token Jaccard；
    # 同书相邻切片直接视为高冗余，保留旧实现"避免相邻重叠切片"的语义。返回结构不变。
    _mmr_lambda = 0.7
    pool = scored[: max(top_k * 6, 48)]
    remainder = scored[len(pool) :]

    vec_by_id: Dict[int, np.ndarray] = {}
    if vec_sim_map:
        try:
            vec_ids, _vec_book_ids, vec_matrix = _VECTOR_CACHE.get_snapshot()
            if vec_matrix is not None:
                id_to_pos = {int(cid_v): pos for pos, cid_v in enumerate(vec_ids)}
                for _rel, item in pool:
                    pos = id_to_pos.get(int(item["id"]))
                    if pos is None:
                        continue
                    vec = vec_matrix[pos]
                    norm = float(np.linalg.norm(vec))
                    if norm > 0:
                        vec_by_id[int(item["id"])] = vec / norm
        except Exception:
            vec_by_id = {}

    token_cache: Dict[int, Set[str]] = {}

    def _tokens(item: Dict[str, Any]) -> Set[str]:
        cid_t = int(item["id"])
        if cid_t not in token_cache:
            token_cache[cid_t] = set(tokenize_zh(str(item.get("content") or "")[:600]).split())
        return token_cache[cid_t]

    def _redundancy(a: Dict[str, Any], b: Dict[str, Any]) -> float:
        if a["book_id"] == b["book_id"] and abs(int(a["chunk_index"]) - int(b["chunk_index"])) <= 1:
            return 1.0
        vec_a = vec_by_id.get(int(a["id"]))
        vec_b = vec_by_id.get(int(b["id"]))
        if vec_a is not None and vec_b is not None:
            return max(0.0, float(np.dot(vec_a, vec_b)))
        set_a, set_b = _tokens(a), _tokens(b)
        if not set_a or not set_b:
            return 0.0
        return len(set_a & set_b) / len(set_a | set_b)

    remaining = list(pool)
    selected: List[Dict[str, Any]] = []
    while remaining and len(selected) < top_k:
        best_pos = 0
        best_mmr = float("-inf")
        for pos, (rel, item) in enumerate(remaining):
            max_sim = max((_redundancy(item, chosen) for chosen in selected), default=0.0)
            mmr_score = _mmr_lambda * rel - (1.0 - _mmr_lambda) * max_sim
            if mmr_score > best_mmr:
                best_mmr = mmr_score
                best_pos = pos
        selected.append(remaining.pop(best_pos)[1])

    if len(selected) < top_k:
        selected.extend(item for _, item in remainder[: top_k - len(selected)])
    return selected


def get_chunk_context(chunk_id: int, window: int = 1) -> List[Dict[str, Any]]:
    with db_session() as conn:
        target = conn.execute(
            "SELECT book_id, chunk_index FROM rag_chunks WHERE id = ?", (chunk_id,)
        ).fetchone()
        if not target:
            return []
        rows = conn.execute(
            """
            SELECT c.id, c.book_id, b.title AS book_title, c.volume_title, c.chapter_title,
                   c.chunk_index, c.content, c.summary, c.tags, c.narrative_role,
                   c.dialogue_ratio, c.avg_sentence_len, c.action_density, c.char_count,
                   c.dimensions_json
            FROM rag_chunks c
            JOIN rag_books b ON c.book_id = b.id
            WHERE c.book_id = ? AND c.chunk_index BETWEEN ? AND ?
            ORDER BY c.chunk_index ASC
            """,
            (target["book_id"], target["chunk_index"] - window, target["chunk_index"] + window),
        ).fetchall()
    result = []
    for r in rows:
        item = dict(r)
        item["tags"] = json.loads(item["tags"] or "[]")
        try:
            parsed_dims = json.loads(item.get("dimensions_json") or "{}")
            item["dimensions"] = (
                {str(k): str(v) for k, v in parsed_dims.items() if v}
                if isinstance(parsed_dims, dict)
                else {}
            )
        except Exception:
            item["dimensions"] = {}
        result.append(item)
    return result
