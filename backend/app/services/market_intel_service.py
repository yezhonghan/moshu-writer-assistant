"""Cross-Board & Supply-Demand Market Intelligence Service (榜单数据深度挖掘引擎).

Synthesizes all locally collected market signals with zero LLM latency:
1. Cross-Board Consensus Hits (多榜霸榜书): books appearing across >= 2 distinct boards.
2. Rising Dark Horses (冲榜黑马): rank climbers & newly charted entries between consecutive snapshots.
3. Supply-Demand Blue-Ocean Radar (书荒需求 × 榜单供给缺口): cross-matches Fanqie Book Drought Square
   reader demand against live rank supply to surface high-demand / low-supply opportunities.
4. Hot Trope & Title Hook Signals (高频题材与书名卖点词频): tracks trending trope hooks across platforms.
5. One-Click Pitch Generation (书荒话题一键生成开书立项方案): turns any drought topic + matched
   benchmark books into an actionable novel pitch ready for project creation.
"""

from __future__ import annotations

import asyncio
from collections import Counter, defaultdict
from datetime import datetime
from itertools import combinations
import json
import logging
import re
import sys
import time
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import urlencode

from ..database import db_session
from .fanqie_app_rank_service import build_fanqie_app_rank_url
from .llm_service import chat_completion
from .outbound_service import sanitized_fetch

logger = logging.getLogger(__name__)

_QD_BASE = "https://" + "www.qidian.com"

# Default core boards scanned periodically (fast Fanqie App APIs + core Qidian ranks)
CORE_AUTO_SCAN_BOARDS: List[Dict[str, Any]] = [
    {"name": "番茄APP·男频推荐榜", "platform": "fanqie", "url": build_fanqie_app_rank_url("101", "0", "1", 30), "top_n": 30},
    {"name": "番茄APP·男频黑马榜", "platform": "fanqie", "url": build_fanqie_app_rank_url("102", "0", "1", 30), "top_n": 30},
    {"name": "番茄APP·男频热搜榜", "platform": "fanqie", "url": build_fanqie_app_rank_url("103", "0", "1", 30), "top_n": 30},
    {"name": "番茄APP·男频巅峰榜", "platform": "fanqie", "url": build_fanqie_app_rank_url("200", "0", "1", 30), "top_n": 30},
    {"name": "番茄APP·男频口碑榜", "platform": "fanqie", "url": build_fanqie_app_rank_url("104", "0", "1", 30), "top_n": 30},
    {"name": "番茄APP·男频完本榜", "platform": "fanqie", "url": build_fanqie_app_rank_url("100", "0", "1", 30), "top_n": 30},
    {"name": "番茄APP·男频新书榜", "platform": "fanqie", "url": build_fanqie_app_rank_url("108", "0", "1", 30), "top_n": 30},
    {"name": "起点·月票榜", "platform": "qidian", "url": f"{_QD_BASE}/rank/yuepiao/", "top_n": 20},
    {"name": "起点·畅销榜", "platform": "qidian", "url": f"{_QD_BASE}/rank/hotsales/", "top_n": 20},
    {"name": "起点·签约作家新书榜", "platform": "qidian", "url": f"{_QD_BASE}/rank/signnewbook/", "top_n": 20},
    {"name": "起点·阅读指数榜", "platform": "qidian", "url": f"{_QD_BASE}/rank/readindex/", "top_n": 20},
]

DEFAULT_AUTO_SCAN_INTERVAL_HOURS = 6
_AUTO_SCAN_LOCK: Optional[asyncio.Lock] = None
_AUTO_SCAN_LOOP_ID: Optional[int] = None
_AUTO_SCAN_STATUS: Dict[str, Any] = {
    "scheduler_active": False,
    "running_now": False,
    "last_scan_at": "",
    "last_scan_ok": True,
    "last_boards_ok": 0,
    "last_boards_total": len(CORE_AUTO_SCAN_BOARDS),
    "last_error": "",
}

_POISON_RULE_PATTERNS: List[Dict[str, Any]] = [
    {
        "id": "no_saint",
        "label": "严禁圣母心 / 强行原谅仇人",
        "patterns": (r"无圣母", r"不圣母", r"不要圣母", r"反圣母", r"杀伐果断", r"狠辣", r"绝不心软"),
        "rule": "主角面对背叛、陷害或生死仇敌时严禁圣母心泛滥或强行感化放生，必须以牙还牙、利益优先、干脆利落处理。",
        "anti_keywords": ("原谅他", "放你一马", "于心不忍", "得饶人处且饶人", "圣母"),
    },
    {
        "id": "high_iq",
        "label": "严禁降智反派与弱智误会",
        "patterns": (r"高智商", r"智商在线", r"不降智", r"不要降智", r"智斗", r"逻辑严密", r"带脑子", r"不无脑"),
        "rule": "反派与配角必须具备正常逻辑与利益动机，禁止为强行装逼制造降智挑衅或一句话就能说清的弱智误会。",
        "anti_keywords": ("找死", "区区蝼蚁", "给我废了他", "不听解释"),
    },
    {
        "id": "no_romance",
        "label": "无女主 / 绝不恋爱脑舔狗",
        "patterns": (r"无女主", r"无cp", r"无CP", r"不要女主", r"不舔狗", r"不恋爱脑", r"事业批", r"独狼"),
        "rule": "全书保持高浓度事业线与升级主线，主角严禁因美色降智、当舔狗或被感情线拖慢核心节奏。",
        "anti_keywords": ("舔狗", "为了她放弃", "一时心软", "英雄救美"),
    },
    {
        "id": "fast_pacing",
        "label": "拒绝慢热注水 / 黄金开篇快兑现",
        "patterns": (r"不水", r"节奏快", r"开局", r"爽文", r"不拖沓", r"停不下来", r"熬夜看", r"通宵"),
        "rule": "前3章必须完成世界观切入、核心冲突与金手指首次兑现，严禁大段静态背景说明书和无推进日常水字数。",
        "anti_keywords": ("话分两头", "说起这片大陆", "几千年前"),
    },
    {
        "id": "no_harem",
        "label": "拒绝无脑种马后宫 / 单女主或纯爽",
        "patterns": (r"单女主", r"无后宫", r"不后宫", r"不要后宫", r"纯爱", r"1v1"),
        "rule": "女性角色须有独立弧光与功能价值，严禁见一个收一个的花瓶工具人后宫写法。",
        "anti_keywords": ("收入后宫", "投怀送抱", "绝色佳人"),
    },
    {
        "id": "no_suppression",
        "label": "拒绝憋屈压战力 / 爽点延迟不过章",
        "patterns": (r"无敌", r"不憋屈", r"不窝囊", r"爽到底", r"碾压", r"打脸", r"不吃瘪", r"一路横推"),
        "rule": "主角遭遇打压与羞辱后必须在 1-2 章内完成实质性反击兑现，严禁连续多章吃哑巴亏或人为强行封印战力。",
        "anti_keywords": ("忍气吞声", "暂避锋芒", "只能作罢", "暗自发誓"),
    },
    {
        "id": "original_cheat",
        "label": "金手指规则清晰 / 拒绝套壳泛滥系统",
        "patterns": (r"无系统", r"不要系统", r"非系统", r"原创金手指", r"克制", r"设定严谨", r"升级体系"),
        "rule": "核心外挂或成长机制必须有清晰的代价、边界与推演逻辑，严禁随口开挂或无代价数值膨胀导致战力崩坏。",
        "anti_keywords": ("叮，恭喜宿主", "系统商城无限"),
    },
    {
        "id": "strong_emotion",
        "label": "情绪张力拉满 / 拒绝平淡白开水",
        "patterns": (r"虐到", r"意难平", r"燃", r"热血", r"搞笑", r"沙雕", r"反转", r"群像"),
        "rule": "每章必须锚定一个明确的情绪峰谷（压迫→反杀 / 悬念→反转 / 痛点→共鸣），避免平铺直叙的流水账。",
        "anti_keywords": ("平静地度过", "无事发生", "转眼过去了几天"),
    },
]


def _get_auto_scan_lock() -> asyncio.Lock:
    global _AUTO_SCAN_LOCK, _AUTO_SCAN_LOOP_ID
    cur_loop = id(asyncio.get_running_loop())
    if _AUTO_SCAN_LOCK is None or _AUTO_SCAN_LOOP_ID != cur_loop:
        _AUTO_SCAN_LOCK = asyncio.Lock()
        _AUTO_SCAN_LOOP_ID = cur_loop
    return _AUTO_SCAN_LOCK

_TROPE_KEYWORDS: Tuple[str, ...] = (
    "末世", "废土", "囤货", "丧尸", "天灾", "克苏鲁", "诡异", "规则怪谈", "惊悚", "灵异",
    "系统", "签到", "模拟器", "面板", "熟练度", "词条", "神豪", "返现", "万物", "抽奖",
    "重生", "穿越", "穿书", "快穿", "反派", "炮灰", "配角", "退婚", "离婚", "追妻",
    "修仙", "长生", "苟道", "凡人", "剑道", "宗门", "炼丹", "御兽", "家族", "群像",
    "高武", "武道", "异能", "序列", "超凡", "灵气复苏", "诡秘", "巫师", "领主", "种田",
    "基建", "争霸", "历史", "大明", "大唐", "三国", "抗战", "谍战", "官场", "年代",
    "直播", "算命", "鉴宝", "赶海", "垂钓", "医生", "神医", "学霸", "科研", "黑科技",
    "无限流", "副本", "求生", "公路求生", "海上求生", "全民", "转职", "网游", "召唤", "奶爸",
    "无敌", "无女主", "杀伐果断", "智斗", "迪化", "幕后", "老六", "搞笑", "虐文", "甜宠",
    "宫斗", "宅斗", "年代文", "豪门", "总裁", "先婚后爱", "马甲", "团宠", "大女主", "双强",
)


def _norm_title(title: str) -> str:
    return re.sub(r"[《》【】\[\]\s：:·\-—_!！?？,，.。]+", "", title or "").strip().lower()


_META_SKIP_TAGS = {
    "连载中",
    "已完结",
    "完结",
    "完本",
    "连载",
    "免费",
    "vip",
    "签约",
    "签约作品",
    "精品小说",
    "公众作品",
    "新书",
    "全部",
}


def _parse_cn_metric_num(raw: Any) -> int:
    if raw is None or isinstance(raw, bool):
        return 0
    if isinstance(raw, (int, float)):
        return max(0, int(round(raw)))
    s = str(raw).replace(",", "").strip()
    if not s:
        return 0
    m = re.search(r"(\d+(?:\.\d+)?)\s*([万亿wWkK]?)", s)
    if not m:
        return 0
    val = float(m.group(1))
    unit = m.group(2).lower()
    if unit in ("万", "w"):
        val *= 10000
    elif unit == "亿":
        val *= 100000000
    elif unit == "k":
        val *= 1000
    return max(0, int(round(val)))


def _median_int(vals: List[int]) -> int:
    clean = sorted(v for v in vals if v > 0)
    if not clean:
        return 0
    mid = len(clean) // 2
    if len(clean) % 2 == 1:
        return int(clean[mid])
    return int(round((clean[mid - 1] + clean[mid]) / 2.0))


def _extract_item_numeric_profile(item: Dict[str, Any], board_name: str = "") -> Dict[str, Any]:
    """Parse structured numeric metrics & clean tags from `detail_json` + fallback `stats_text`."""
    det: Dict[str, Any] = {}
    raw_det = item.get("detail_json")
    if isinstance(raw_det, dict):
        det = raw_det
    elif isinstance(raw_det, str) and raw_det.strip().startswith("{"):
        try:
            parsed = json.loads(raw_det)
            if isinstance(parsed, dict):
                det = parsed
        except Exception:
            det = {}

    stats_text = str(item.get("stats_text") or "")

    word_num = _parse_cn_metric_num(det.get("word_num") or det.get("word_number") or 0)
    if word_num <= 0 and det.get("word_count"):
        word_num = _parse_cn_metric_num(det.get("word_count"))
    if word_num <= 0 and stats_text:
        m_wc = re.search(r"(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*字", stats_text)
        if m_wc:
            word_num = _parse_cn_metric_num(m_wc.group(1))

    read_num = _parse_cn_metric_num(det.get("read_num") or 0)
    if read_num <= 0 and det.get("read_count"):
        read_num = _parse_cn_metric_num(det.get("read_count"))
    if read_num <= 0 and stats_text:
        m_rc = re.search(r"(?:在读\s*(\d+(?:\.\d+)?\s*[万亿wWkK]?)|(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*人?在读)", stats_text)
        if m_rc:
            read_num = _parse_cn_metric_num(m_rc.group(1) or m_rc.group(2))

    ticket_num = _parse_cn_metric_num(det.get("ticket_num") or 0)
    if ticket_num <= 0 and stats_text and "月票" in stats_text:
        m_tk = re.search(r"(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*月票|月票\s*(\d+(?:\.\d+)?\s*[万亿wWkK]?)", stats_text)
        if m_tk:
            ticket_num = _parse_cn_metric_num(m_tk.group(1) or m_tk.group(2))

    recommend_num = _parse_cn_metric_num(det.get("recommend_num") or 0)
    if recommend_num <= 0 and stats_text and "推荐" in stats_text:
        m_rm = re.search(r"(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*(?:总?推荐|周推荐|月推荐)|(?:总?推荐|推荐票)\s*(\d+(?:\.\d+)?\s*[万亿wWkK]?)", stats_text)
        if m_rm:
            recommend_num = _parse_cn_metric_num(m_rm.group(1) or m_rm.group(2))

    bookshelf_num = _parse_cn_metric_num(det.get("bookshelf_num") or det.get("all_bookshelf_count") or 0)
    shelf_cnt_history = _parse_cn_metric_num(det.get("shelf_cnt_history") or 0)
    read_count_all = _parse_cn_metric_num(det.get("read_count_all") or 0)
    listen_count = _parse_cn_metric_num(det.get("listen_count") or 0)
    keep_publish_days = _parse_cn_metric_num(det.get("keep_publish_days") or 0)
    daily_avg_words = _parse_cn_metric_num(det.get("daily_avg_words") or 0)
    quality_rate = _parse_cn_metric_num(det.get("quality_rate") or 0)
    book_short_name = str(det.get("book_short_name") or "").strip()
    week_recommend_num = _parse_cn_metric_num(det.get("week_recommend_num") or 0)
    is_vip = bool(det.get("is_vip"))
    fans_num = _parse_cn_metric_num(det.get("fans_num") or 0)
    serial_count = _parse_cn_metric_num(det.get("serial_count") or 0)
    avg_chapter_words = _parse_cn_metric_num(det.get("avg_chapter_words") or 0)
    if avg_chapter_words <= 0 and word_num > 0 and serial_count > 0:
        avg_chapter_words = int(round(word_num / serial_count))
    try:
        read_retention_pct = round(float(det.get("read_retention_pct") or 0.0), 1)
    except Exception:
        read_retention_pct = 0.0
    if read_retention_pct <= 0 and read_num > 0 and read_count_all > 0:
        read_retention_pct = round(min(100.0, read_num * 100.0 / read_count_all), 1)
    try:
        shelf_retention_pct = round(float(det.get("shelf_retention_pct") or 0.0), 1)
    except Exception:
        shelf_retention_pct = 0.0
    if shelf_retention_pct <= 0 and bookshelf_num > 0 and shelf_cnt_history > 0:
        shelf_retention_pct = round(min(100.0, bookshelf_num * 100.0 / shelf_cnt_history), 1)
    try:
        listen_ratio_pct = round(float(det.get("listen_ratio_pct") or 0.0), 1)
    except Exception:
        listen_ratio_pct = 0.0
    if listen_ratio_pct <= 0 and listen_count > 0 and read_num > 0:
        listen_ratio_pct = round(listen_count * 100.0 / read_num, 1)
    author_level = str(det.get("author_level") or "").strip()
    role = str(det.get("role") or "").strip()
    is_veteran_author = any(k in author_level for k in ("白金", "大神"))

    try:
        update_ts = int(float(str(det.get("update_ts") or 0)))
        if update_ts > 10**12:
            update_ts //= 1000
    except Exception:
        update_ts = 0

    score_num = 0.0
    raw_sc = det.get("score_num") or det.get("score")
    if raw_sc not in (None, "", 0, "0", "0.0"):
        try:
            score_num = round(float(str(raw_sc).replace("分", "").strip()), 2)
        except Exception:
            score_num = 0.0
    if score_num <= 0 and stats_text:
        m_sc = re.search(r"(\d\.\d)\s*分", stats_text)
        if m_sc:
            try:
                score_num = round(float(m_sc.group(1)), 2)
            except Exception:
                score_num = 0.0
    if score_num > 10.0 or score_num < 1.0:
        score_num = 0.0

    status = str(det.get("status") or "").strip()
    if not status:
        if "完结" in stats_text or "完本" in stats_text:
            status = "已完结"
        elif "连载" in stats_text:
            status = "连载中"
    elif "完" in status:
        status = "已完结"
    elif "连载" in status:
        status = "连载中"

    clean_tags: List[str] = []
    seen_t = set()
    raw_tags = det.get("tags")
    if isinstance(raw_tags, list):
        for tg in raw_tags:
            t = str(tg or "").strip()
            if not t or len(t) < 2 or len(t) > 10:
                continue
            if t.lower() in _META_SKIP_TAGS or re.fullmatch(r"\d+(?:\.\d+)?分?", t):
                continue
            if t not in seen_t:
                seen_t.add(t)
                clean_tags.append(t)

    is_new_board = any(k in (board_name or "") for k in ("新书榜", "新锐榜", "黑马榜"))
    is_new_book = (0 < word_num <= 300000) or (word_num == 0 and is_new_board and status != "已完结")

    days_since_update = -1
    update_freshness = "completed" if status == "已完结" else "unknown"
    is_stalled = False
    if status != "已完结" and update_ts >= 10**9:
        days_since_update = max(0, int((time.time() - update_ts) // 86400))
        if days_since_update <= 7:
            update_freshness = "active_7d"
        elif days_since_update <= 30:
            update_freshness = "recent_30d"
        else:
            update_freshness = "stalled_30d+"
            is_stalled = True

    return {
        "word_num": word_num,
        "read_num": read_num,
        "read_count_all": read_count_all,
        "read_retention_pct": read_retention_pct,
        "ticket_num": ticket_num,
        "recommend_num": recommend_num,
        "week_recommend_num": week_recommend_num,
        "is_vip": is_vip,
        "bookshelf_num": bookshelf_num,
        "shelf_cnt_history": shelf_cnt_history,
        "shelf_retention_pct": shelf_retention_pct,
        "listen_count": listen_count,
        "listen_ratio_pct": listen_ratio_pct,
        "keep_publish_days": keep_publish_days,
        "daily_avg_words": daily_avg_words,
        "quality_rate": quality_rate,
        "book_short_name": book_short_name,
        "fans_num": fans_num,
        "serial_count": serial_count,
        "avg_chapter_words": avg_chapter_words,
        "score_num": score_num,
        "status": status,
        "author_level": author_level,
        "role": role,
        "is_veteran_author": is_veteran_author,
        "update_ts": update_ts,
        "days_since_update": days_since_update,
        "update_freshness": update_freshness,
        "is_stalled": is_stalled,
        "tags": clean_tags[:8],
        "is_new_book": is_new_book,
    }


def _extract_book_signal_tags(item: Dict[str, Any], profile: Dict[str, Any]) -> List[str]:
    """Combine curated trope hits with live platform multi-tags for combo co-occurrence discovery."""
    cat = str(item.get("category") or "").strip()
    blob = f"{item.get('title') or ''} {cat} {(item.get('synopsis') or '')[:200]}"
    signals: List[str] = []
    seen = set()
    for tr in _extract_tropes(blob):
        if tr not in seen:
            seen.add(tr)
            signals.append(tr)
    for tg in profile.get("tags") or []:
        if 2 <= len(tg) <= 6 and tg not in seen:
            seen.add(tg)
            signals.append(tg)
    return signals[:10]


def _extract_tropes(text: str) -> List[str]:
    if not text:
        return []
    hits: List[str] = []
    for kw in _TROPE_KEYWORDS:
        if kw in text:
            hits.append(kw)
    return hits


def _tokenize_drought_topic(title: str, desc: str) -> List[str]:
    combined = f"{title} {desc}"
    tropes = _extract_tropes(combined)
    if tropes:
        return tropes[:6]
    # Fallback: clean 2-4 char Chinese segments from title
    cleaned = re.sub(
        r"(?:求推|求推荐|求书|书荒|有没有|求几本|求好看的|推荐几本|求一些|来点|谁有|求|小说|救救|书单|安利|推荐)",
        " ",
        title or "",
    )
    segs = re.findall(r"[\u4e00-\u9fff]{2,5}", cleaned)
    seen = set()
    out: List[str] = []
    for s in segs:
        if s not in seen:
            seen.add(s)
            out.append(s)
        if len(out) >= 4:
            break
    return out


def get_auto_scan_config() -> Dict[str, Any]:
    with db_session() as conn:
        rows = conn.execute(
            "SELECT key, value FROM settings WHERE key IN ('rank_auto_scan_enabled', 'rank_auto_scan_interval_hours', 'rank_auto_scan_last_at', 'rank_auto_scan_last_summary')"
        ).fetchall()
    kv = {r["key"]: r["value"] for r in rows}
    enabled = str(kv.get("rank_auto_scan_enabled", "true")).strip().lower() not in ("0", "false", "no", "off")
    try:
        hours = int(float(kv.get("rank_auto_scan_interval_hours", str(DEFAULT_AUTO_SCAN_INTERVAL_HOURS))))
    except Exception:
        hours = DEFAULT_AUTO_SCAN_INTERVAL_HOURS
    hours = max(1, min(48, hours))
    return {
        "enabled": enabled,
        "interval_hours": hours,
        "last_scan_at": kv.get("rank_auto_scan_last_at", "") or _AUTO_SCAN_STATUS.get("last_scan_at", ""),
        "last_summary": kv.get("rank_auto_scan_last_summary", ""),
        "core_boards_count": len(CORE_AUTO_SCAN_BOARDS),
        "core_boards": [{"name": b["name"], "platform": b["platform"]} for b in CORE_AUTO_SCAN_BOARDS],
        **_AUTO_SCAN_STATUS,
    }


def update_auto_scan_config(
    *,
    enabled: Optional[bool] = None,
    interval_hours: Optional[int] = None,
) -> Dict[str, Any]:
    with db_session() as conn:
        if enabled is not None:
            conn.execute(
                "INSERT INTO settings (key, value) VALUES ('rank_auto_scan_enabled', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                ("true" if enabled else "false",),
            )
        if interval_hours is not None:
            h = max(1, min(48, int(interval_hours)))
            conn.execute(
                "INSERT INTO settings (key, value) VALUES ('rank_auto_scan_interval_hours', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                (str(h),),
            )
    return get_auto_scan_config()


def _save_auto_scan_meta(ts: str, summary: str) -> None:
    try:
        with db_session() as conn:
            conn.execute(
                "INSERT INTO settings (key, value) VALUES ('rank_auto_scan_last_at', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                (ts,),
            )
            conn.execute(
                "INSERT INTO settings (key, value) VALUES ('rank_auto_scan_last_summary', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                (summary[:240],),
            )
    except Exception:
        pass


async def run_core_rank_auto_scan(*, include_qidian: bool = True) -> Dict[str, Any]:
    """Politely scan all core Fanqie App + Qidian boards into `rank_lists`, refresh watchlist & daily briefing."""
    from .rank_crawler_service import fetch_rank_page_smart
    from ..routers.trends import _save_rank_list_and_items

    lock = _get_auto_scan_lock()
    if lock.locked():
        return {"ok": False, "busy": True, "detail": "核心榜单巡检正在后台执行中，请稍候"}

    async with lock:
        _AUTO_SCAN_STATUS["running_now"] = True
        targets = [b for b in CORE_AUTO_SCAN_BOARDS if include_qidian or b["platform"] != "qidian"]
        ok_cnt = 0
        fail_boards: List[str] = []
        scanned_books = 0
        now = datetime.now().isoformat(timespec="seconds")
        try:
            for idx, board in enumerate(targets):
                try:
                    resp, items = await fetch_rank_page_smart(
                        board["url"],
                        platform=board["platform"],
                        top_n=int(board.get("top_n") or 20),
                    )
                    if items:
                        status_code = int(resp.get("status_code") or 200)
                        notice = f"后台定时巡检成功 Top {len(items)}（耗时 {resp.get('elapsed_ms', 0)} ms）"
                        _save_rank_list_and_items(
                            board["name"],
                            board["url"],
                            board["platform"],
                            int(board.get("top_n") or 20),
                            status_code,
                            notice,
                            items,
                        )
                        ok_cnt += 1
                        scanned_books += len(items)
                    else:
                        fail_boards.append(board["name"])
                except asyncio.CancelledError:
                    raise
                except Exception as exc:
                    logger.info("Core rank auto-scan failed for %s: %s", board["name"], exc)
                    fail_boards.append(board["name"])
                if idx + 1 < len(targets):
                    await asyncio.sleep(1.2)

            watch_res = await refresh_competitor_watchlist(fetch_live_detail=True)
            brief_res = await generate_daily_briefing(use_llm=False, force_refresh=True)

            summary = f"巡检完成：{ok_cnt}/{len(targets)} 榜成功（共 {scanned_books} 本），已同步竞品池与今日晨报"
            _AUTO_SCAN_STATUS.update(
                {
                    "last_scan_at": now,
                    "last_scan_ok": ok_cnt > 0,
                    "last_boards_ok": ok_cnt,
                    "last_boards_total": len(targets),
                    "last_error": ("失败榜单：" + "、".join(fail_boards[:4])) if fail_boards else "",
                }
            )
            _save_auto_scan_meta(now, summary)
            return {
                "ok": ok_cnt > 0,
                "scanned_at": now,
                "boards_ok": ok_cnt,
                "boards_total": len(targets),
                "scanned_books": scanned_books,
                "failed_boards": fail_boards,
                "watchlist_alerts": watch_res.get("alerts_count", 0),
                "brief_date": brief_res.get("brief_date", ""),
                "detail": summary,
            }
        finally:
            _AUTO_SCAN_STATUS["running_now"] = False


async def core_rank_auto_scan_loop() -> None:
    """Periodic background scanner for core Qidian & Fanqie App boards (default every 6h)."""
    if "unittest" in sys.modules or "pytest" in sys.modules:
        return
    _AUTO_SCAN_STATUS["scheduler_active"] = True
    try:
        await asyncio.sleep(45.0)
        while True:
            cfg = get_auto_scan_config()
            interval_sec = max(3600, int(cfg["interval_hours"]) * 3600)
            if cfg["enabled"]:
                should_run = True
                last_at = (cfg.get("last_scan_at") or "").strip()
                if last_at:
                    try:
                        elapsed = (datetime.now() - datetime.fromisoformat(last_at)).total_seconds()
                        if elapsed < interval_sec * 0.9:
                            should_run = False
                    except Exception:
                        pass
                if should_run:
                    try:
                        await run_core_rank_auto_scan(include_qidian=True)
                    except asyncio.CancelledError:
                        raise
                    except Exception as exc:
                        logger.warning("Core rank auto-scan loop error: %s", exc)
            await asyncio.sleep(1800)
    except asyncio.CancelledError:
        return
    finally:
        _AUTO_SCAN_STATUS["scheduler_active"] = False


def extract_drought_poison_rules() -> List[Dict[str, Any]]:
    """Extract high-frequency reader poison-avoidance rules from Book Drought Square demand."""
    with db_session() as conn:
        rows = conn.execute(
            """
            SELECT topic_id, title, description, saved_count, post_count, heat_score, seen_count
            FROM fanqie_drought_topics
            ORDER BY heat_score DESC, saved_count DESC
            LIMIT 300
            """
        ).fetchall()

    results: List[Dict[str, Any]] = []
    for spec in _POISON_RULE_PATTERNS:
        matched_topics: List[Dict[str, Any]] = []
        matched_total = 0
        saved_sum = 0
        post_sum = 0
        for r in rows:
            blob = f"{r['title'] or ''} {r['description'] or ''}"
            if any(re.search(pat, blob, re.IGNORECASE) for pat in spec["patterns"]):
                matched_total += 1
                sc = int(r["saved_count"] or 0)
                pc = int(r["post_count"] or 0)
                saved_sum += sc
                post_sum += pc
                if len(matched_topics) < 4:
                    matched_topics.append(
                        {
                            "topic_id": r["topic_id"],
                            "title": r["title"],
                            "saved_count": sc,
                            "post_count": pc,
                        }
                    )
        results.append(
            {
                "id": spec["id"],
                "label": spec["label"],
                "rule": spec["rule"],
                "matched_count": matched_total,
                "saved_sum": saved_sum,
                "post_sum": post_sum,
                "sample_topics": matched_topics,
                "anti_keywords": list(spec["anti_keywords"]),
            }
        )
    results.sort(key=lambda x: (-x["matched_count"], -x["saved_sum"]))
    return results


def inject_poison_rules_to_project(project_id: int, rule_ids: Optional[List[str]] = None) -> Dict[str, Any]:
    """Inject selected reader poison-avoidance rules into a project's `world_bible` AND Lorebook `entities`."""
    all_rules = extract_drought_poison_rules()
    if rule_ids:
        id_set = set(rule_ids)
        chosen = [r for r in all_rules if r["id"] in id_set]
    else:
        chosen = [r for r in all_rules if r["matched_count"] > 0][:5] or all_rules[:4]
    if not chosen:
        raise ValueError("请至少选择一条毒点避坑规则")

    now = datetime.now().isoformat(timespec="seconds")
    lines = [
        "## 【市场读者毒点避坑红线】",
        f"（自动提炼自番茄书荒广场真实读者高频求书痛点，更新时间：{now}；正文生成与多智能体审稿强制拦截）",
        "",
    ]
    for idx, r in enumerate(chosen, start=1):
        demand_note = f"（关联 {r['matched_count']} 条书荒诉求）" if r["matched_count"] > 0 else "（通用高频网文避坑）"
        lines.append(f"{idx}. **{r['label']}**{demand_note}：{r['rule']}")
    section_md = "\n".join(lines).strip()

    with db_session() as conn:
        proj = conn.execute("SELECT id, title, world_bible FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not proj:
            raise ValueError("目标项目不存在")
        old_wb = str(proj["world_bible"] or "")
        pattern = re.compile(r"##\s*【市场读者毒点避坑红线】[\s\S]*?(?=\n##\s+|\Z)")
        if pattern.search(old_wb):
            new_wb = pattern.sub(section_md, old_wb).strip()
        else:
            new_wb = f"{old_wb.rstrip()}\n\n{section_md}".strip() if old_wb.strip() else section_md

        conn.execute(
            "UPDATE projects SET world_bible = ?, updated_at = ? WHERE id = ?",
            (new_wb, now, project_id),
        )

        ent_name = "市场读者毒点避坑红线"
        existing_ent = conn.execute(
            "SELECT id FROM entities WHERE project_id = ? AND name = ?",
            (project_id, ent_name),
        ).fetchone()
        kw_list = ",".join(r["label"].split(" / ")[0] for r in chosen[:6])
        if existing_ent:
            conn.execute(
                "UPDATE entities SET category = '规则', status = '强制红线', trigger_keywords = ?, description = ?, updated_at = ? WHERE id = ?",
                (kw_list, section_md, now, existing_ent["id"]),
            )
        else:
            conn.execute(
                """
                INSERT INTO entities (project_id, name, aliases, category, status, trigger_keywords, description, last_updated_chapter, updated_at)
                VALUES (?, ?, '读者避坑,毒点红线', '规则', '强制红线', ?, ?, 0, ?)
                """,
                (project_id, ent_name, kw_list, section_md, now),
            )

    return {
        "ok": True,
        "project_id": project_id,
        "project_title": proj["title"],
        "rules_injected": len(chosen),
        "injected_section": section_md,
        "detail": f"已将 {len(chosen)} 条读者毒点避坑红线注入项目《{proj['title']}》的设定集与审稿上下文",
    }


def compute_market_intelligence(
    *,
    platform: str = "all",
    limit: int = 20,
) -> Dict[str, Any]:
    """Compute cross-board hits, movers, blue-ocean gaps, cross-platform arbitrage & poison rules."""
    plat_filter = (platform or "all").strip().lower()
    cap = max(5, min(50, int(limit or 20)))

    with db_session() as conn:
        all_lists_rows = conn.execute(
            "SELECT id, source_name, url, platform, created_at FROM rank_lists ORDER BY id DESC LIMIT 260"
        ).fetchall()

        all_list_ids = [int(r["id"]) for r in all_lists_rows]
        items_by_list: Dict[int, List[Dict[str, Any]]] = defaultdict(list)
        if all_list_ids:
            ph = ",".join("?" for _ in all_list_ids)
            item_rows = conn.execute(
                f"""
                SELECT id, list_id, rank_num, title, author, category, synopsis, book_id, book_url, cover_url, stats_text, detail_json, deconstruct_report
                FROM rank_items
                WHERE list_id IN ({ph})
                ORDER BY list_id DESC, rank_num ASC
                """,
                all_list_ids,
            ).fetchall()
            for ir in item_rows:
                items_by_list[int(ir["list_id"])].append(dict(ir))

        drought_rows = conn.execute(
            """
            SELECT topic_id, title, description, post_count, post_count_text,
                   saved_count, saved_count_text, heat_score, heat_text,
                   topic_url, extra_metrics_json, seen_count, post_delta, saved_delta, last_seen_at
            FROM fanqie_drought_topics
            ORDER BY (saved_delta + post_delta * 15) DESC, heat_score DESC, saved_count DESC
            LIMIT 250
            """
        ).fetchall()

        deconstruct_rows = conn.execute(
            "SELECT id, platform, book_id, title, status, chapters_analyzed FROM book_deconstruct_reports WHERE status = 'done'"
        ).fetchall()

        watch_count = int(conn.execute("SELECT COUNT(*) FROM competitor_watchlist").fetchone()[0])

    decon_by_bid = {
        (str(r["platform"] or "").lower(), str(r["book_id"] or "")): int(r["chapters_analyzed"] or 0)
        for r in deconstruct_rows
        if r["book_id"]
    }
    decon_by_title = {
        _norm_title(str(r["title"] or "")): int(r["chapters_analyzed"] or 0)
        for r in deconstruct_rows
        if r["title"]
    }

    all_boards_history: Dict[str, List[Dict[str, Any]]] = defaultdict(list)
    for lr in all_lists_rows:
        lid = int(lr["id"])
        its = items_by_list.get(lid) or []
        if not its:
            continue
        norm_u = str(lr["url"] or "").strip().rstrip("/")
        all_boards_history[norm_u].append(
            {
                "id": lid,
                "source_name": lr["source_name"],
                "url": lr["url"],
                "platform": str(lr["platform"] or "custom").lower(),
                "created_at": lr["created_at"],
                "items": its,
            }
        )

    boards_history = (
        {u: snaps for u, snaps in all_boards_history.items() if snaps[0]["platform"] == plat_filter}
        if plat_filter in ("fanqie", "qidian")
        else all_boards_history
    )

    qd_trope_books: Dict[str, List[Dict[str, Any]]] = defaultdict(list)
    fq_trope_books: Dict[str, List[Dict[str, Any]]] = defaultdict(list)
    seen_plat_book = set()
    for norm_u, snaps in all_boards_history.items():
        latest = snaps[0]
        if "algo_type=205" in norm_u or "作者榜" in str(latest["source_name"]):
            continue
        plat = latest["platform"]
        if plat not in ("qidian", "fanqie"):
            continue
        for it in latest["items"]:
            bid = str(it.get("book_id") or "") or _norm_title(str(it.get("title") or ""))
            pk = f"{plat}:{bid}"
            if not bid or pk in seen_plat_book:
                continue
            seen_plat_book.add(pk)
            blob = f"{it.get('title') or ''} {it.get('category') or ''} {(it.get('synopsis') or '')[:180]}"
            b_summary = {
                "title": it["title"],
                "author": it.get("author") or "",
                "board_name": latest["source_name"],
                "rank_num": int(it.get("rank_num") or 99),
                "book_url": it.get("book_url") or "",
            }
            for tr in set(_extract_tropes(blob)):
                if plat == "qidian":
                    qd_trope_books[tr].append(b_summary)
                else:
                    fq_trope_books[tr].append(b_summary)

    # 1. Cross-board consensus books (using latest snapshot of each unique board URL)
    book_agg: Dict[str, Dict[str, Any]] = {}
    latest_unique_books: List[Dict[str, Any]] = []
    seen_latest_keys = set()
    trope_counter: Counter = Counter()
    trope_samples: Dict[str, List[str]] = defaultdict(list)
    category_counter: Counter = Counter()
    category_profiles: Dict[str, List[Dict[str, Any]]] = defaultdict(list)
    combo_agg: Dict[Tuple[str, str], Dict[str, Any]] = {}

    for norm_u, snaps in boards_history.items():
        latest = snaps[0]
        # Skip author-only rank lists from book consensus
        if "algo_type=205" in norm_u or "作者榜" in str(latest["source_name"]):
            continue
        plat = str(latest["platform"] or "custom")
        bname = str(latest["source_name"] or norm_u)
        for it in latest["items"]:
            bid = str(it.get("book_id") or "").strip()
            nt = _norm_title(str(it.get("title") or ""))
            if not nt:
                continue
            key = f"{plat}:{bid}" if bid else f"{plat}:t:{nt}"
            prof = _extract_item_numeric_profile(it, board_name=bname)
            rec = book_agg.get(key)
            if rec is None:
                ch_done = decon_by_bid.get((plat, bid), 0) or decon_by_title.get(nt, 0)
                rec = {
                    "item_id": it["id"],
                    "list_id": latest["id"],
                    "platform": plat,
                    "book_id": bid,
                    "title": it["title"],
                    "author": it.get("author") or "",
                    "category": it.get("category") or "",
                    "synopsis": (it.get("synopsis") or "")[:240],
                    "book_url": it.get("book_url") or "",
                    "cover_url": it.get("cover_url") or "",
                    "stats_text": it.get("stats_text") or "",
                    "best_rank": int(it.get("rank_num") or 99),
                    "rank_sum": 0,
                    "boards": [],
                    "board_urls": set(),
                    "chapters_analyzed": ch_done,
                    "_profile": prof,
                }
                book_agg[key] = rec
            else:
                rp = rec["_profile"]
                if prof["word_num"] > rp["word_num"]:
                    rp["word_num"] = prof["word_num"]
                if prof["read_num"] > rp["read_num"]:
                    rp["read_num"] = prof["read_num"]
                if prof["ticket_num"] > rp["ticket_num"]:
                    rp["ticket_num"] = prof["ticket_num"]
                if prof["recommend_num"] > rp["recommend_num"]:
                    rp["recommend_num"] = prof["recommend_num"]
                if prof["serial_count"] > rp["serial_count"]:
                    rp["serial_count"] = prof["serial_count"]
                if prof["avg_chapter_words"] > rp["avg_chapter_words"]:
                    rp["avg_chapter_words"] = prof["avg_chapter_words"]
                if prof["score_num"] > rp["score_num"]:
                    rp["score_num"] = prof["score_num"]
                if not rp["author_level"] and prof["author_level"]:
                    rp["author_level"] = prof["author_level"]
                    rp["is_veteran_author"] = prof["is_veteran_author"]
                if prof["update_ts"] > rp["update_ts"]:
                    rp["update_ts"] = prof["update_ts"]
                    rp["days_since_update"] = prof["days_since_update"]
                    rp["update_freshness"] = prof["update_freshness"]
                    rp["is_stalled"] = prof["is_stalled"]
                if not rp["status"] and prof["status"]:
                    rp["status"] = prof["status"]
                if prof["tags"]:
                    rp["tags"] = list(dict.fromkeys([*rp["tags"], *prof["tags"]]))[:8]
                if rp["word_num"] > 0:
                    rp["is_new_book"] = rp["word_num"] <= 300000
                elif prof["is_new_book"]:
                    rp["is_new_book"] = True
            if bname not in rec["board_urls"]:
                rec["board_urls"].add(bname)
                rec["boards"].append({"name": bname, "rank": int(it.get("rank_num") or 99)})
                rec["best_rank"] = min(rec["best_rank"], int(it.get("rank_num") or 99))
                rec["rank_sum"] += int(it.get("rank_num") or 99)
                if not rec["cover_url"] and it.get("cover_url"):
                    rec["cover_url"] = it["cover_url"]
                if not rec["synopsis"] and it.get("synopsis"):
                    rec["synopsis"] = (it["synopsis"] or "")[:240]

            if key not in seen_latest_keys:
                seen_latest_keys.add(key)
                latest_unique_books.append({**it, "platform": plat, "board_name": bname, "_profile": prof})
                cat = str(it.get("category") or "").strip()
                if cat and len(cat) <= 12 and "老书虫" not in cat:
                    category_counter[cat] += 1
                    category_profiles[cat].append(prof)
                tag_blob = " ".join(prof["tags"])
                txt_for_tropes = f"{it.get('title') or ''} {cat} {tag_blob} {(it.get('synopsis') or '')[:160]}"
                for tr in set(_extract_tropes(txt_for_tropes)):
                    trope_counter[tr] += 1
                    if len(trope_samples[tr]) < 4 and it["title"] not in trope_samples[tr]:
                        trope_samples[tr].append(it["title"])
                sig_tags = _extract_book_signal_tags(it, prof)
                if len(sig_tags) >= 2:
                    for a, b in combinations(sorted(set(sig_tags)), 2):
                        pair_k = (a, b)
                        entry = combo_agg.get(pair_k)
                        if entry is None:
                            entry = {
                                "pair": [a, b],
                                "label": f"{a} × {b}",
                                "count": 0,
                                "new_book_count": 0,
                                "word_nums": [],
                                "read_nums": [],
                                "scores": [],
                                "sample_books": [],
                            }
                            combo_agg[pair_k] = entry
                        entry["count"] += 1
                        if prof["is_new_book"]:
                            entry["new_book_count"] += 1
                        if prof["word_num"] > 0:
                            entry["word_nums"].append(prof["word_num"])
                        if prof["read_num"] > 0:
                            entry["read_nums"].append(prof["read_num"])
                        if prof["score_num"] > 0:
                            entry["scores"].append(prof["score_num"])
                        if len(entry["sample_books"]) < 4 and it["title"] not in entry["sample_books"]:
                            entry["sample_books"].append(it["title"])

    consensus_books: List[Dict[str, Any]] = []
    for rec in book_agg.values():
        b_cnt = len(rec["boards"])
        if b_cnt >= 2:
            avg_rank = round(rec["rank_sum"] / b_cnt, 1)
            rp = rec.get("_profile") or {}
            consensus_books.append(
                {
                    "item_id": rec["item_id"],
                    "list_id": rec["list_id"],
                    "platform": rec["platform"],
                    "book_id": rec["book_id"],
                    "title": rec["title"],
                    "author": rec["author"],
                    "author_level": rp.get("author_level") or "",
                    "category": rec["category"],
                    "synopsis": rec["synopsis"],
                    "book_url": rec["book_url"],
                    "cover_url": rec["cover_url"],
                    "stats_text": rec["stats_text"],
                    "word_num": int(rp.get("word_num") or 0),
                    "read_num": int(rp.get("read_num") or 0),
                    "ticket_num": int(rp.get("ticket_num") or 0),
                    "score_num": float(rp.get("score_num") or 0.0),
                    "serial_count": int(rp.get("serial_count") or 0),
                    "avg_chapter_words": int(rp.get("avg_chapter_words") or 0),
                    "status": rp.get("status") or "",
                    "is_new_book": bool(rp.get("is_new_book")),
                    "update_freshness": rp.get("update_freshness") or "unknown",
                    "is_stalled": bool(rp.get("is_stalled")),
                    "tags": rp.get("tags") or [],
                    "board_count": b_cnt,
                    "best_rank": rec["best_rank"],
                    "avg_rank": avg_rank,
                    "boards": sorted(rec["boards"], key=lambda x: x["rank"]),
                    "chapters_analyzed": rec["chapters_analyzed"],
                }
            )
    consensus_books.sort(key=lambda x: (-x["board_count"], x["best_rank"], x["avg_rank"]))

    # 2. Rank Movers / Rising Dark Horses (compare latest vs previous snapshot on same board URL)
    rising_movers: List[Dict[str, Any]] = []
    seen_mover_keys = set()
    for norm_u, snaps in boards_history.items():
        if len(snaps) < 2 or "algo_type=205" in norm_u or "作者榜" in str(snaps[0]["source_name"]):
            continue
        cur_snap, prev_snap = snaps[0], snaps[1]
        prev_rank_by_key: Dict[str, int] = {}
        for pit in prev_snap["items"]:
            pkey = str(pit.get("book_id") or "") or _norm_title(str(pit.get("title") or ""))
            if pkey and pkey not in prev_rank_by_key:
                prev_rank_by_key[pkey] = int(pit.get("rank_num") or 99)

        for cit in cur_snap["items"]:
            ckey = str(cit.get("book_id") or "") or _norm_title(str(cit.get("title") or ""))
            if not ckey:
                continue
            cur_r = int(cit.get("rank_num") or 99)
            prev_r = prev_rank_by_key.get(ckey)
            if prev_r is None:
                # Newly entered board
                delta = 99
                move_type = "new_entry"
            else:
                delta = prev_r - cur_r
                move_type = "riser" if delta >= 2 else ""
            if not move_type:
                continue
            dedup = f"{cur_snap['platform']}:{ckey}:{cur_snap['source_name']}"
            if dedup in seen_mover_keys:
                continue
            seen_mover_keys.add(dedup)
            mp = _extract_item_numeric_profile(cit, board_name=cur_snap["source_name"])
            rising_movers.append(
                {
                    "item_id": cit["id"],
                    "platform": cur_snap["platform"],
                    "board_name": cur_snap["source_name"],
                    "book_id": cit.get("book_id") or "",
                    "title": cit["title"],
                    "author": cit.get("author") or "",
                    "author_level": mp.get("author_level") or "",
                    "category": cit.get("category") or "",
                    "book_url": cit.get("book_url") or "",
                    "cover_url": cit.get("cover_url") or "",
                    "stats_text": cit.get("stats_text") or "",
                    "word_num": int(mp.get("word_num") or 0),
                    "read_num": int(mp.get("read_num") or 0),
                    "ticket_num": int(mp.get("ticket_num") or 0),
                    "score_num": float(mp.get("score_num") or 0.0),
                    "avg_chapter_words": int(mp.get("avg_chapter_words") or 0),
                    "status": mp.get("status") or "",
                    "is_new_book": bool(mp.get("is_new_book")),
                    "update_freshness": mp.get("update_freshness") or "unknown",
                    "is_stalled": bool(mp.get("is_stalled")),
                    "current_rank": cur_r,
                    "previous_rank": prev_r,
                    "rank_delta": delta if prev_r is not None else None,
                    "move_type": move_type,
                    "cur_fetched_at": cur_snap["created_at"],
                    "prev_fetched_at": prev_snap["created_at"],
                }
            )
    rising_movers.sort(
        key=lambda x: (
            0 if x["move_type"] == "riser" else 1,
            -(x["rank_delta"] or 0),
            x["current_rank"],
        )
    )

    # 3. Supply-Demand Blue-Ocean Radar (Fanqie Book Drought Topics x Live Rank Supply + 24h History Velocity)
    from .book_drought_service import compute_drought_history_metrics

    drought_hist_map = compute_drought_history_metrics([str(dr["topic_id"]) for dr in drought_rows]) if drought_rows else {}
    book_search_index: List[Tuple[str, Dict[str, Any]]] = [
        (
            f"{b.get('title') or ''} {b.get('category') or ''} {' '.join((b.get('_profile') or {}).get('tags') or [])} {(b.get('synopsis') or '')[:220]}",
            b,
        )
        for b in latest_unique_books
    ]
    drought_trope_demand: Dict[str, Dict[str, Any]] = defaultdict(lambda: {"topics": 0, "saved": 0, "posts": 0, "sample_titles": []})
    opportunities: List[Dict[str, Any]] = []
    for dr in drought_rows:
        t_title = str(dr["title"] or "")
        t_desc = str(dr["description"] or "")
        em_obj: Dict[str, Any] = {}
        raw_em = dr["extra_metrics_json"] if "extra_metrics_json" in dr.keys() else ""
        if raw_em:
            try:
                parsed_em = json.loads(raw_em)
                if isinstance(parsed_em, dict):
                    em_obj = parsed_em
            except Exception:
                em_obj = {}

        server_topic_tags = [str(x).strip() for x in (em_obj.get("server_topic_tags") or []) if str(x or "").strip()][:8]
        drought_sample_books = [str(x).strip() for x in (em_obj.get("sample_books") or []) if str(x or "").strip()][:5]
        hot_book_ids = [str(x).strip() for x in (em_obj.get("hot_book_ids") or []) if str(x or "").strip()][:10]
        topic_gender = str(em_obj.get("topic_gender") or "").strip()
        salvation_7d = int(em_obj.get("salvation_count_7d") or 0)
        pv_1d = int(em_obj.get("show_pv_1d") or 0)
        pv_7d = int(em_obj.get("show_pv_7d") or 0)
        pv_14d = int(em_obj.get("show_pv_14d") or 0)
        pv_wow = float(em_obj.get("pv_week_wow_ratio") or 0.0)
        if pv_wow <= 0 and pv_7d > 0 and pv_14d > pv_7d:
            pv_wow = round(pv_7d / max(1, pv_14d - pv_7d), 2)
        pv_accel = float(em_obj.get("pv_daily_accel") or 0.0)
        retain_1d = float(em_obj.get("retain_1day_pct") or 0.0)
        with_book_cnt = int(em_obj.get("with_book_count") or 0)
        with_book_ratio = float(em_obj.get("with_book_ratio_pct") or 0.0)
        is_low_info = bool(em_obj.get("is_low_info"))
        high_single_intent = bool(em_obj.get("high_single_intent"))

        # Fuse official standardized `server_topic_tags` with title/desc tokenization for sharper supply matching
        kws = _tokenize_drought_topic(t_title, t_desc)
        for st in server_topic_tags:
            if 2 <= len(st) <= 8 and st not in kws and len(kws) < 8:
                kws.append(st)
        if not kws:
            continue
        saved_c = int(dr["saved_count"] or 0)
        post_c = int(dr["post_count"] or 0)
        heat_s = float(dr["heat_score"] or 0.0)
        if with_book_ratio <= 0 and with_book_cnt > 0 and post_c > 0:
            with_book_ratio = round(min(100.0, with_book_cnt * 100.0 / post_c), 1)

        hm = drought_hist_map.get(str(dr["topic_id"])) or {}
        saved_24h = int(hm.get("saved_24h_delta") or 0)
        post_24h = int(hm.get("post_24h_delta") or 0)
        saved_per_hour = float(hm.get("saved_per_hour") or 0.0)
        plateau_hours = float(hm.get("plateau_hours") or 0.0)
        trend_stage = str(hm.get("trend_stage") or "steady")
        trend_label = str(hm.get("trend_label") or "稳定长青")
        if trend_stage == "steady":
            if salvation_7d >= 3000 or (pv_wow >= 1.35 and pv_7d >= 5000) or (pv_accel >= 1.5 and pv_1d >= 2000):
                trend_stage, trend_label = "exploding", "极速爆发"
            elif salvation_7d >= 500 or (pv_wow >= 1.12 and pv_7d >= 2000):
                trend_stage, trend_label = "rising", "持续升温"
            elif pv_wow > 0 and pv_wow <= 0.80 and saved_24h == 0:
                trend_stage, trend_label = "cooling", "热度趋缓"
        save_per_post = round(saved_c / post_c, 1) if (post_c > 0 and saved_c > 0) else 0.0

        for kw in kws:
            if kw in _TROPE_KEYWORDS:
                d_ent = drought_trope_demand[kw]
                d_ent["topics"] += 1
                d_ent["saved"] += saved_c
                d_ent["posts"] += post_c
                if len(d_ent["sample_titles"]) < 3:
                    d_ent["sample_titles"].append(t_title[:40])
        matched_books: List[Dict[str, Any]] = []
        matched_word_nums: List[int] = []
        matched_new_cnt = 0
        for blob, b in book_search_index:
            hit_cnt = sum(1 for kw in kws if kw in blob)
            if hit_cnt >= (2 if len(kws) >= 2 else 1):
                bp = b.get("_profile") or {}
                if bp.get("is_new_book"):
                    matched_new_cnt += 1
                if int(bp.get("word_num") or 0) > 0:
                    matched_word_nums.append(int(bp["word_num"]))
                matched_books.append(
                    {
                        "title": b["title"],
                        "author": b.get("author") or "",
                        "platform": b.get("platform") or "",
                        "board_name": b.get("board_name") or "",
                        "rank_num": b.get("rank_num") or 0,
                        "book_url": b.get("book_url") or "",
                        "hit_cnt": hit_cnt,
                        "word_num": int(bp.get("word_num") or 0),
                        "is_new_book": bool(bp.get("is_new_book")),
                    }
                )
        matched_books.sort(key=lambda x: (-x["hit_cnt"], x["rank_num"]))
        supply_count = len(matched_books)
        supply_new_ratio = round(matched_new_cnt * 100.0 / supply_count, 1) if supply_count > 0 else 0.0
        supply_med_words = _median_int(matched_word_nums)
        supply_veteran_dominated = bool(supply_count >= 2 and matched_new_cnt == 0 and supply_med_words >= 800000)

        # Higher demand + 24h/7d official velocity + scarcity (low with_book_ratio) + lower supply = higher blue-ocean score
        demand_score = (
            saved_c / 10000.0
            + post_c / 100.0
            + int(dr["seen_count"] or 1) * 5.0
            + saved_24h / 2500.0
            + post_24h * 0.4
            + salvation_7d / 1500.0
        )
        base_gap = demand_score / (1.0 + supply_count * 0.65)
        if supply_veteran_dominated:
            base_gap *= 1.18
        if trend_stage == "exploding":
            base_gap *= 1.25
        elif trend_stage == "rising":
            base_gap *= 1.1
        elif trend_stage == "cooling":
            base_gap *= 0.82
        if 0 < with_book_ratio < 60.0 and post_c >= 20:
            # Low reply-with-book ratio means readers ask for books but few existing books satisfy them
            base_gap *= 1.15
        if high_single_intent:
            base_gap *= 1.08
        if is_low_info:
            base_gap *= 0.72
        gap_score = round(base_gap, 1)
        if supply_count <= 2 and (saved_c >= 50000 or post_c >= 100 or heat_s >= 50000 or saved_24h >= 3000 or salvation_7d >= 1500):
            signal = "blue_ocean"
            signal_label = "极速蓝海爆发" if trend_stage == "exploding" else "高饥渴蓝海"
        elif supply_count <= 5 or supply_veteran_dominated:
            signal = "rising_niche"
            signal_label = "老书盘踞·新书机会" if supply_veteran_dominated else "细分机会"
        else:
            signal = "red_ocean"
            signal_label = "成熟红海"

        opportunities.append(
            {
                "topic_id": dr["topic_id"],
                "title": t_title,
                "description": t_desc[:220],
                "keywords": kws,
                "saved_count": saved_c,
                "saved_count_text": dr["saved_count_text"] or "",
                "post_count": post_c,
                "post_count_text": dr["post_count_text"] or "",
                "heat_score": heat_s,
                "seen_count": int(dr["seen_count"] or 1),
                "saved_delta": int(dr["saved_delta"] or 0),
                "post_delta": int(dr["post_delta"] or 0),
                "saved_24h_delta": saved_24h,
                "post_24h_delta": post_24h,
                "saved_per_hour": saved_per_hour,
                "save_per_post": save_per_post,
                "plateau_hours": plateau_hours,
                "trend_stage": trend_stage,
                "trend_label": trend_label,
                "topic_gender": topic_gender,
                "salvation_count_7d": salvation_7d,
                "show_pv_1d": pv_1d,
                "show_pv_7d": pv_7d,
                "show_pv_14d": pv_14d,
                "pv_week_wow_ratio": pv_wow,
                "retain_1day_pct": retain_1d,
                "with_book_ratio_pct": with_book_ratio,
                "server_topic_tags": server_topic_tags,
                "hot_book_ids": hot_book_ids,
                "topic_url": dr["topic_url"] or "",
                "supply_count": supply_count,
                "supply_new_book_count": matched_new_cnt,
                "supply_new_book_ratio_pct": supply_new_ratio,
                "supply_median_word_num": supply_med_words,
                "supply_veteran_dominated": supply_veteran_dominated,
                "gap_score": gap_score,
                "signal": signal,
                "signal_label": signal_label,
                "matched_books": matched_books[:4],
                "drought_sample_books": drought_sample_books,
            }
        )
    opportunities.sort(key=lambda x: (-x["gap_score"], -x["saved_count"]))

    # 4. Cross-Platform Arbitrage Radar (Qidian <-> Fanqie)
    arbitrage_list: List[Dict[str, Any]] = []
    all_active_tropes = set(qd_trope_books.keys()) | set(fq_trope_books.keys()) | set(drought_trope_demand.keys())
    for tr in all_active_tropes:
        qd_list = sorted(qd_trope_books.get(tr, []), key=lambda x: x["rank_num"])
        fq_list = sorted(fq_trope_books.get(tr, []), key=lambda x: x["rank_num"])
        qd_cnt = len(qd_list)
        fq_cnt = len(fq_list)
        dr_info = drought_trope_demand.get(tr, {"topics": 0, "saved": 0, "posts": 0, "sample_titles": []})
        dr_topics = int(dr_info["topics"])
        dr_saved = int(dr_info["saved"])

        if qd_cnt >= 2 and qd_cnt >= fq_cnt + 2:
            score = round((qd_cnt * 12.0 + dr_topics * 18.0 + dr_saved / 200000.0) / (1.0 + fq_cnt * 0.7), 1)
            arbitrage_list.append(
                {
                    "trope": tr,
                    "direction": "qidian_to_fanqie",
                    "direction_label": "起点爆火 → 番茄稀缺套利",
                    "source_platform": "qidian",
                    "target_platform": "fanqie",
                    "qidian_count": qd_cnt,
                    "fanqie_count": fq_cnt,
                    "drought_topics": dr_topics,
                    "drought_saved": dr_saved,
                    "arbitrage_score": score,
                    "pitch_hint": f"起点在榜已有 {qd_cnt} 本验证，番茄在榜仅 {fq_cnt} 本"
                    + (f"，且书荒广场有 {dr_topics} 条求书需求" if dr_topics else "")
                    + "，适合改成番茄快节奏开篇切入。",
                    "source_books": qd_list[:3],
                    "target_books": fq_list[:2],
                    "drought_samples": dr_info["sample_titles"],
                }
            )
        elif (fq_cnt >= 2 or dr_topics >= 2) and (fq_cnt + dr_topics) >= qd_cnt + 2:
            score = round((fq_cnt * 10.0 + dr_topics * 15.0 + dr_saved / 250000.0) / (1.0 + qd_cnt * 0.75), 1)
            arbitrage_list.append(
                {
                    "trope": tr,
                    "direction": "fanqie_to_qidian",
                    "direction_label": "番茄爆发 → 起点精品化升维",
                    "source_platform": "fanqie",
                    "target_platform": "qidian",
                    "qidian_count": qd_cnt,
                    "fanqie_count": fq_cnt,
                    "drought_topics": dr_topics,
                    "drought_saved": dr_saved,
                    "arbitrage_score": score,
                    "pitch_hint": f"番茄在榜 {fq_cnt} 本 + 书荒 {dr_topics} 条高热，起点同题材仅 {qd_cnt} 本，适合强化世界观与人物群像切入起点付费。",
                    "source_books": fq_list[:3],
                    "target_books": qd_list[:2],
                    "drought_samples": dr_info["sample_titles"],
                }
            )
    arbitrage_list.sort(key=lambda x: -x["arbitrage_score"])

    # 5. Hot Tropes, Tag Co-Occurrence Combos, Numeric Category Health & Poison Rules
    total_unique = max(1, len(latest_unique_books))
    all_profiles = [b.get("_profile") or {} for b in latest_unique_books]
    all_word_nums = [int(p.get("word_num") or 0) for p in all_profiles if int(p.get("word_num") or 0) > 0]
    all_read_nums = [int(p.get("read_num") or 0) for p in all_profiles if int(p.get("read_num") or 0) > 0]
    all_ticket_nums = [int(p.get("ticket_num") or 0) for p in all_profiles if int(p.get("ticket_num") or 0) > 0]
    all_avg_ch_words = [int(p.get("avg_chapter_words") or 0) for p in all_profiles if int(p.get("avg_chapter_words") or 0) > 0]
    all_scores = [float(p.get("score_num") or 0.0) for p in all_profiles if float(p.get("score_num") or 0.0) > 0]
    new_book_total = sum(1 for p in all_profiles if p.get("is_new_book"))
    stalled_book_total = sum(1 for p in all_profiles if p.get("is_stalled"))
    veteran_author_total = sum(1 for p in all_profiles if p.get("is_veteran_author"))
    new_book_ratio_pct = round(new_book_total * 100.0 / total_unique, 1) if latest_unique_books else 0.0
    high_score_ratio_pct = (
        round(sum(1 for s in all_scores if s >= 9.0) * 100.0 / len(all_scores), 1) if all_scores else 0.0
    )

    hot_tropes = [
        {
            "trope": tr,
            "count": cnt,
            "share_pct": round(cnt * 100.0 / total_unique, 1),
            "sample_books": trope_samples[tr],
        }
        for tr, cnt in trope_counter.most_common(24)
    ]

    min_combo_cnt = 2 if len(latest_unique_books) >= 6 else 1
    trope_combos: List[Dict[str, Any]] = []
    for entry in combo_agg.values():
        cnt = int(entry["count"])
        if cnt < min_combo_cnt:
            continue
        wn_list = entry["word_nums"]
        rn_list = entry["read_nums"]
        sc_list = entry["scores"]
        trope_combos.append(
            {
                "pair": entry["pair"],
                "label": entry["label"],
                "count": cnt,
                "share_pct": round(cnt * 100.0 / total_unique, 1),
                "new_book_count": int(entry["new_book_count"]),
                "new_book_ratio_pct": round(int(entry["new_book_count"]) * 100.0 / max(1, cnt), 1),
                "median_word_num": _median_int(wn_list),
                "avg_read_num": int(round(sum(rn_list) / len(rn_list))) if rn_list else 0,
                "avg_score": round(sum(sc_list) / len(sc_list), 2) if sc_list else 0.0,
                "sample_books": entry["sample_books"],
            }
        )
    trope_combos.sort(key=lambda x: (-x["count"], -x["new_book_ratio_pct"], -x["avg_read_num"]))

    category_health: List[Dict[str, Any]] = []
    for cat, cnt in category_counter.most_common(14):
        profs = category_profiles.get(cat) or []
        nb_cnt = sum(1 for p in profs if p.get("is_new_book"))
        nb_pct = round(nb_cnt * 100.0 / max(1, cnt), 1)
        comp_cnt = sum(1 for p in profs if p.get("status") == "已完结")
        comp_pct = round(comp_cnt * 100.0 / max(1, cnt), 1)
        c_words = [int(p.get("word_num") or 0) for p in profs if int(p.get("word_num") or 0) > 0]
        c_reads = [int(p.get("read_num") or 0) for p in profs if int(p.get("read_num") or 0) > 0]
        c_tickets = [int(p.get("ticket_num") or 0) for p in profs if int(p.get("ticket_num") or 0) > 0]
        c_acw = [int(p.get("avg_chapter_words") or 0) for p in profs if int(p.get("avg_chapter_words") or 0) > 0]
        c_scores = [float(p.get("score_num") or 0.0) for p in profs if float(p.get("score_num") or 0.0) > 0]
        stalled_cnt = sum(1 for p in profs if p.get("is_stalled"))
        vet_au_cnt = sum(1 for p in profs if p.get("is_veteran_author"))
        med_w = _median_int(c_words)
        med_r = _median_int(c_reads)
        med_t = _median_int(c_tickets)
        med_acw = _median_int(c_acw)
        avg_sc = round(sum(c_scores) / len(c_scores), 2) if c_scores else 0.0
        hs_pct = round(sum(1 for s in c_scores if s >= 9.0) * 100.0 / len(c_scores), 1) if c_scores else 0.0
        if nb_pct >= 35.0 or (med_w > 0 and med_w <= 500000):
            entry_sig, entry_lbl = "rookie_friendly", "新人友好"
        elif nb_pct < 15.0 and med_w >= 1000000:
            entry_sig, entry_lbl = "veteran_heavy", "老书盘踞"
        else:
            entry_sig, entry_lbl = "balanced", "稳健均衡"
        category_health.append(
            {
                "category": cat,
                "count": cnt,
                "share_pct": round(cnt * 100.0 / total_unique, 1),
                "new_book_count": nb_cnt,
                "new_book_ratio_pct": nb_pct,
                "completed_count": comp_cnt,
                "completed_ratio_pct": comp_pct,
                "median_word_num": med_w,
                "median_read_num": med_r,
                "median_ticket_num": med_t,
                "avg_chapter_words": med_acw,
                "stalled_ratio_pct": round(stalled_cnt * 100.0 / max(1, cnt), 1),
                "veteran_author_ratio_pct": round(vet_au_cnt * 100.0 / max(1, cnt), 1),
                "avg_score": avg_sc,
                "high_score_ratio_pct": hs_pct,
                "entry_signal": entry_sig,
                "entry_label": entry_lbl,
            }
        )

    hot_categories = category_health
    poison_rules = extract_drought_poison_rules()

    return {
        "generated_at": datetime.now().isoformat(timespec="seconds"),
        "platform": plat_filter,
        "auto_scan": get_auto_scan_config(),
        "summary": {
            "tracked_boards": len(boards_history),
            "unique_books": len(latest_unique_books),
            "consensus_count": len(consensus_books),
            "movers_count": len(rising_movers),
            "drought_topics_count": len(drought_rows),
            "blue_ocean_count": sum(1 for o in opportunities if o["signal"] == "blue_ocean"),
            "arbitrage_count": len(arbitrage_list),
            "watchlist_count": watch_count,
            "deconstructed_books": len(deconstruct_rows),
            "new_book_count": new_book_total,
            "new_book_ratio_pct": new_book_ratio_pct,
            "median_word_num": _median_int(all_word_nums),
            "median_read_num": _median_int(all_read_nums),
            "median_ticket_num": _median_int(all_ticket_nums),
            "avg_chapter_words_median": _median_int(all_avg_ch_words),
            "stalled_book_count": stalled_book_total,
            "veteran_author_count": veteran_author_total,
            "high_score_ratio_pct": high_score_ratio_pct,
            "combo_count": len(trope_combos),
        },
        "consensus_books": consensus_books[:cap],
        "rising_movers": rising_movers[:cap],
        "blue_ocean_opportunities": opportunities[:cap],
        "arbitrage_opportunities": arbitrage_list[:cap],
        "poison_rules": poison_rules,
        "hot_tropes": hot_tropes,
        "trope_combos": trope_combos[:20],
        "category_health": category_health,
        "hot_categories": hot_categories,
    }


def _char_bigrams(text: str) -> set:
    s = re.sub(r"[\s《》【】\[\]：:·\-—_!！?？,，.。()（）]+", "", text or "")
    if len(s) < 2:
        return set(s)
    return {s[i : i + 2] for i in range(len(s) - 1)}


async def score_draft_against_market(
    *,
    title: str,
    synopsis: str = "",
    opening_text: str = "",
    platform: str = "fanqie",
    genre: str = "",
    use_llm: bool = False,
) -> Dict[str, Any]:
    """Benchmark a draft title / synopsis / Golden-3 opening against live rank Top books & drought pain points."""
    clean_title = (title or "").strip()
    clean_syn = (synopsis or "").strip()
    clean_open = (opening_text or "").strip()
    if not clean_title and not clean_syn and not clean_open:
        raise ValueError("请至少填写拟定书名、简介或开篇正文中的一项")

    plat = (platform or "fanqie").strip().lower()
    intel = compute_market_intelligence(platform="all" if plat == "all" else plat, limit=40)
    poison_rules = intel["poison_rules"]

    with db_session() as conn:
        if plat in ("fanqie", "qidian"):
            rows = conn.execute(
                """
                SELECT ri.title, ri.author, ri.category, ri.synopsis, ri.rank_num, ri.book_url, ri.stats_text, ri.detail_json, rl.source_name, rl.platform
                FROM rank_items ri
                JOIN rank_lists rl ON rl.id = ri.list_id
                WHERE rl.platform = ?
                ORDER BY ri.id DESC
                LIMIT 350
                """,
                (plat,),
            ).fetchall()
        else:
            rows = conn.execute(
                """
                SELECT ri.title, ri.author, ri.category, ri.synopsis, ri.rank_num, ri.book_url, ri.stats_text, ri.detail_json, rl.source_name, rl.platform
                FROM rank_items ri
                JOIN rank_lists rl ON rl.id = ri.list_id
                ORDER BY ri.id DESC
                LIMIT 350
                """
            ).fetchall()

    bench_books: List[Dict[str, Any]] = []
    seen_bt = set()
    for r in rows:
        nt = _norm_title(r["title"])
        if not nt or nt in seen_bt:
            continue
        seen_bt.add(nt)
        bench_books.append(dict(r))

    combined_draft = f"{clean_title} {genre} {clean_syn} {clean_open[:1200]}"
    hit_tropes = _extract_tropes(combined_draft)
    top_market_tropes = {t["trope"]: t["count"] for t in intel["hot_tropes"]}
    drought_hot_tropes = set()
    for opp in intel["blue_ocean_opportunities"][:30]:
        drought_hot_tropes.update(opp.get("keywords") or [])

    t_len = len(clean_title)
    has_colon_hook = any(sep in clean_title for sep in ("：", ":", "，", ",", "！", "!"))
    has_num_hook = bool(re.search(r"[0-9一二三四五六七八九十百千万亿]+", clean_title))
    has_action_hook = any(w in clean_title for w in ("开局", "觉醒", "重生", "系统", "从", "开始", "我", "求生", "无敌", "满级", "秒杀", "全球", "全民"))
    title_tropes = _extract_tropes(clean_title)
    if plat == "fanqie":
        len_score = 32 if 8 <= t_len <= 18 else (22 if 5 <= t_len <= 22 else 12)
        title_score = min(
            100,
            len_score
            + (22 if has_colon_hook else 8)
            + (14 if has_num_hook else 4)
            + (18 if has_action_hook else 6)
            + min(18, len(title_tropes) * 9),
        )
    else:
        len_score = 38 if 4 <= t_len <= 10 else (26 if 3 <= t_len <= 14 else 14)
        title_score = min(
            100,
            len_score + (18 if not has_colon_hook or t_len <= 12 else 10) + (14 if has_action_hook else 8) + min(26, len(title_tropes) * 13) + 8,
        )
    if not clean_title:
        title_score = 0

    hot_hits = [tr for tr in hit_tropes if tr in top_market_tropes]
    drought_hits = [tr for tr in hit_tropes if tr in drought_hot_tropes]
    demand_score = min(100, 38 + len(hit_tropes) * 10 + len(hot_hits) * 8 + len(drought_hits) * 10)

    # Match real Book Drought Square topics directly against the draft's tropes/title/synopsis
    matched_drought_topics: List[Dict[str, Any]] = []
    for opp in intel["blue_ocean_opportunities"]:
        okws = [k for k in (opp.get("keywords") or []) if k in combined_draft]
        if okws:
            matched_drought_topics.append(
                {
                    "topic_id": opp["topic_id"],
                    "title": opp["title"],
                    "saved_count": opp["saved_count"],
                    "saved_per_hour": opp.get("saved_per_hour") or 0.0,
                    "trend_label": opp.get("trend_label") or "",
                    "matched_keywords": okws[:4],
                }
            )
    matched_drought_topics.sort(key=lambda x: (-len(x["matched_keywords"]), -x["saved_count"]))
    matched_drought_topics = matched_drought_topics[:4]

    draft_bg = _char_bigrams(f"{clean_title} {clean_syn[:160]}")
    similar_books: List[Dict[str, Any]] = []
    max_sim = 0.0
    for b in bench_books:
        b_bg = _char_bigrams(f"{b['title']} {(b.get('synopsis') or '')[:160]}")
        if not draft_bg or not b_bg:
            continue
        inter = len(draft_bg & b_bg)
        union = len(draft_bg | b_bg)
        sim = round(inter / max(1, union), 3)
        if sim >= 0.06:
            max_sim = max(max_sim, sim)
            bp = _extract_item_numeric_profile(b, board_name=str(b.get("source_name") or ""))
            similar_books.append(
                {
                    "title": b["title"],
                    "author": b.get("author") or "",
                    "board_name": b.get("source_name") or "",
                    "rank_num": b.get("rank_num") or 0,
                    "book_url": b.get("book_url") or "",
                    "similarity_pct": round(sim * 100, 1),
                    "word_num": int(bp.get("word_num") or 0),
                    "read_num": int(bp.get("read_num") or 0),
                    "ticket_num": int(bp.get("ticket_num") or 0),
                    "score_num": float(bp.get("score_num") or 0.0),
                }
            )
    similar_books.sort(key=lambda x: -x["similarity_pct"])
    diff_score = max(25, min(98, int(round(96 - max_sim * 140))))

    triggered_poisons: List[Dict[str, str]] = []
    audit_blob = f"{clean_syn}\n{clean_open}"
    for pr in poison_rules:
        bad_hits = [kw for kw in pr.get("anti_keywords", []) if kw in audit_blob]
        if bad_hits:
            triggered_poisons.append(
                {
                    "rule": pr["label"],
                    "hits": "、".join(bad_hits),
                    "advice": pr["rule"],
                }
            )

    opening_metrics: Dict[str, Any] = {}
    if clean_open:
        paras = [p.strip() for p in re.split(r"\n+", clean_open) if p.strip()]
        short_paras = sum(1 for p in paras if len(p) <= 65)
        short_ratio = round(short_paras * 100.0 / max(1, len(paras)), 1)
        quotes = re.findall(r"[“\"「]([^”\"」]{2,80})[”\"」]", clean_open)
        diag_chars = sum(len(q) for q in quotes)
        diag_ratio = round(diag_chars * 100.0 / max(1, len(clean_open)), 1)
        first500 = clean_open[:500]
        conflict_hits = sum(
            1
            for w in ("死", "杀", "血", "滚", "系统", "觉醒", "警告", "退婚", "崩溃", "惊", "刀", "爆", "倒计时", "任务", "危")
            if w in first500
        )
        opening_metrics = {
            "char_count": len(clean_open),
            "short_para_pct": short_ratio,
            "dialogue_pct": diag_ratio,
            "first500_conflict_hits": conflict_hits,
        }
        hook_score = min(
            100,
            40
            + (22 if short_ratio >= 65 else 12 if short_ratio >= 40 else 5)
            + (16 if 18 <= diag_ratio <= 55 else 8)
            + min(22, conflict_hits * 5)
            - len(triggered_poisons) * 10,
        )
    elif clean_syn:
        syn_len = len(clean_syn)
        syn_hooks = sum(1 for w in ("开局", "觉醒", "系统", "重生", "直到", "然而", "没想到", "却", "第一", "亿", "万") if w in clean_syn)
        hook_score = min(
            100,
            45
            + (20 if 60 <= syn_len <= 320 else 10)
            + min(30, syn_hooks * 7)
            - len(triggered_poisons) * 10,
        )
    else:
        hook_score = 50
    hook_score = max(15, hook_score)

    active_dims = [d for d in (title_score if clean_title else None, demand_score, diff_score, hook_score) if d is not None]
    total_score = int(round(sum(active_dims) / max(1, len(active_dims))))

    suggestions: List[str] = []
    if clean_title:
        if plat == "fanqie" and not has_colon_hook:
            suggestions.append("番茄读者偏爱「核心设定：开局反差/收益」双段式书名（10-16字），建议补充冒号或数字收益钩子。")
        if plat == "qidian" and t_len > 12:
            suggestions.append("起点书名偏重简洁意象与辨识度（5-10字为佳），当前书名偏长，建议凝练核心词。")
        if not title_tropes:
            suggestions.append("书名尚未直接露出明确题材/金手指钩子，信息流曝光点击率可能偏低。")
    if max_sim >= 0.22 and similar_books:
        suggestions.append(f"与在榜书《{similar_books[0]['title']}》字面重合度达 {similar_books[0]['similarity_pct']}%，建议强化差异化微创新切口避免撞车。")
    if not drought_hits:
        suggestions.append("当前设定尚未直接踩中书荒广场高频求书词，可从蓝海雷达中叠加 1 个微创新标签放大转化。")
    if triggered_poisons:
        suggestions.append(f"检测到 {len(triggered_poisons)} 处疑似触碰读者书荒毒点，建议对照下方毒点列表提前修改。")
    if opening_metrics and opening_metrics.get("short_para_pct", 100) < 55:
        suggestions.append(f"开篇短段占比仅 {opening_metrics['short_para_pct']}%，手机端阅读易显闷，建议拆短段落至每段 1-3 句。")
    if not suggestions:
        suggestions.append("整体结构与市场热区契合度良好，可结合同类头部拆书报告进一步打磨第 1 章结尾断章钩子。")

    ai_review_md = ""
    if use_llm:
        comp_lines = "\n".join(
            f"- 《{b['title']}》（{b['board_name']} #{b['rank_num']}，字面重合 {b['similarity_pct']}%"
            + (f"，体量 {b['word_num'] / 10000:.1f}万字" if b.get("word_num") else "")
            + (f"，在读 {b['read_num'] / 10000:.1f}万" if b.get("read_num") else "")
            + (f"，月票 {b['ticket_num']}" if b.get("ticket_num") else "")
            + (f"，{b['score_num']}分" if b.get("score_num") else "")
            + "）"
            for b in similar_books[:4]
        )
        drought_ref_lines = "\n".join(
            f"- 「{dt['title']}」（拯救 {dt['saved_count']}人"
            + (f" · {dt['trend_label']}" if dt.get("trend_label") else "")
            + f" · 命中词：{'/'.join(dt['matched_keywords'])}）"
            for dt in matched_drought_topics
        )
        prompt = [
            {
                "role": "system",
                "content": "你是起点/番茄双平台资深签约主编，擅长用残酷的商业转化视角优化书名、简介与黄金三章。直接输出可执行改写建议，严禁空洞套话与脱离输入数据的臆造指标。",
            },
            {
                "role": "user",
                "content": f"""请对以下待开书作品进行「榜单对标商业诊断 + 改写」：
【目标平台】{'番茄小说' if plat == 'fanqie' else '起点中文网' if plat == 'qidian' else '全平台'}
【拟定书名】{clean_title or '（未填）'}
【题材】{genre or '（未填）'}
【拟定简介】{clean_syn or '（未填）'}
【开篇草稿节选】{clean_open[:1800] or '（未填）'}

【本地量化对标结果】
- 综合分：{total_score}/100（书名 {title_score} / 卖点契合 {demand_score} / 防撞车 {diff_score} / 钩子节奏 {hook_score}）
- 命中市场热词：{', '.join(hit_tropes) or '无'}
- 命中的真实读者书荒需求：
{drought_ref_lines or '暂无直接命中书荒话题'}
- 最接近的在榜竞品：
{comp_lines or '暂无高度重合竞品'}

请输出：
## 1. 一针见血的核心诊断（转化瓶颈在哪）
## 2. 3 个高点击率改写书名（说明每个改写解决的痛点）
## 3. 精修版高转化简介（直接可用，150-220字）
## 4. 前 3 章最需要立刻补强的一个商业钩子""",
            },
        ]
        ai_review_md = await chat_completion(
            prompt,
            temperature=0.5,
            tier="architect",
            scene="trends.draft_benchmark",
            scene_detail=plat,
        )
        if not ai_review_md or not ai_review_md.strip():
            ai_review_md = await chat_completion(
                prompt,
                temperature=0.5,
                tier="writer",
                scene="trends.draft_benchmark",
                scene_detail=plat,
            )

    return {
        "ok": True,
        "platform": plat,
        "total_score": total_score,
        "dimensions": {
            "title_hook": title_score,
            "market_demand": demand_score,
            "differentiation": diff_score,
            "pacing_and_hook": hook_score,
        },
        "hit_tropes": hit_tropes,
        "drought_matched_tropes": drought_hits,
        "matched_drought_topics": matched_drought_topics,
        "similar_books": similar_books[:5],
        "triggered_poisons": triggered_poisons,
        "opening_metrics": opening_metrics,
        "suggestions": suggestions,
        "ai_review_md": ai_review_md,
        "benchmark_sample_size": len(bench_books),
    }


def list_competitor_watchlist() -> List[Dict[str, Any]]:
    with db_session() as conn:
        rows = conn.execute(
            "SELECT * FROM competitor_watchlist ORDER BY CASE alert_level WHEN 'surge' THEN 0 WHEN 'new_milestone' THEN 1 ELSE 2 END, updated_at DESC"
        ).fetchall()
    out: List[Dict[str, Any]] = []
    for r in rows:
        d = dict(r)
        try:
            d["history"] = json.loads(d.pop("history_json", "[]") or "[]")
        except Exception:
            d["history"] = []
        out.append(d)
    return out


def add_competitor_watch(
    *,
    platform: str,
    title: str,
    book_id: str = "",
    book_url: str = "",
    author: str = "",
    category: str = "",
    cover_url: str = "",
    board_name: str = "",
    rank_num: int = 0,
    stats_text: str = "",
    notes: str = "",
) -> Dict[str, Any]:
    clean_title = (title or "").strip()
    if not clean_title:
        raise ValueError("书名不能为空")
    plat = (platform or "fanqie").strip().lower()
    bid = (book_id or "").strip()
    book_key = f"{plat}:{bid}" if bid else f"{plat}:t:{_norm_title(clean_title)}"
    now = datetime.now().isoformat(timespec="seconds")
    init_hist = [
        {
            "recorded_at": now,
            "rank": int(rank_num or 0),
            "board_name": board_name,
            "stats_text": stats_text,
            "latest_chapter": "",
        }
    ]

    with db_session() as conn:
        existing = conn.execute("SELECT * FROM competitor_watchlist WHERE book_key = ?", (book_key,)).fetchone()
        if existing:
            conn.execute(
                """
                UPDATE competitor_watchlist
                SET board_name = COALESCE(NULLIF(?, ''), board_name),
                    latest_stats = COALESCE(NULLIF(?, ''), latest_stats),
                    notes = COALESCE(NULLIF(?, ''), notes),
                    updated_at = ?
                WHERE id = ?
                """,
                (board_name, stats_text, notes, now, existing["id"]),
            )
            wid = existing["id"]
        else:
            wid = conn.execute(
                """
                INSERT INTO competitor_watchlist (
                    book_key, platform, book_id, book_url, title, author, category, cover_url,
                    board_name, initial_rank, best_rank, latest_rank, latest_stats,
                    latest_chapter, alert_level, alert_message, notes, history_json, created_at, updated_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '', 'normal', '', ?, ?, ?, ?)
                """,
                (
                    book_key,
                    plat,
                    bid,
                    book_url,
                    clean_title[:80],
                    author[:40],
                    category[:30],
                    cover_url,
                    board_name[:60],
                    int(rank_num or 0),
                    int(rank_num or 0),
                    int(rank_num or 0),
                    stats_text[:180],
                    notes[:300],
                    json.dumps(init_hist, ensure_ascii=False),
                    now,
                    now,
                ),
            ).lastrowid
        from .cloud_sync_service import clear_sync_tombstone

        clear_sync_tombstone(conn, "competitor_watch", book_key)
        row = conn.execute("SELECT * FROM competitor_watchlist WHERE id = ?", (wid,)).fetchone()
    d = dict(row)
    d["history"] = json.loads(d.pop("history_json", "[]") or "[]")
    return d


def remove_competitor_watch(watch_id: int) -> bool:
    from .cloud_sync_service import record_sync_tombstone

    with db_session() as conn:
        row = conn.execute("SELECT book_key FROM competitor_watchlist WHERE id = ?", (watch_id,)).fetchone()
        cur = conn.execute("DELETE FROM competitor_watchlist WHERE id = ?", (watch_id,))
        if row and row["book_key"]:
            record_sync_tombstone(conn, "competitor_watch", str(row["book_key"]))
    return cur.rowcount > 0


async def refresh_competitor_watchlist(*, fetch_live_detail: bool = True) -> Dict[str, Any]:
    """Update all watched competitors from latest local rank snapshots + optional live Fanqie multi-detail."""
    from .rank_crawler_service import _FQ_MULTI_DETAIL_URL

    watched = list_competitor_watchlist()
    if not watched:
        return {"ok": True, "updated": 0, "alerts_count": 0, "items": []}

    live_fq_map: Dict[str, Dict[str, Any]] = {}
    if fetch_live_detail:
        fq_ids = [str(w.get("book_id") or "").strip() for w in watched if w.get("platform") == "fanqie" and w.get("book_id")]
        if fq_ids:
            try:
                qs = urlencode([("aid", "1967"), ("iid", "1"), ("version_code", "999"), ("book_id", ",".join(fq_ids[:30]))])
                r = await asyncio.wait_for(
                    sanitized_fetch(
                        f"{_FQ_MULTI_DETAIL_URL}?{qs}",
                        method="GET",
                        extra_headers={"User-Agent": "Mozilla/5.0", "Accept": "application/json, text/plain, */*"},
                        max_body_chars=2000000,
                    ),
                    timeout=5.0,
                )
                if r.get("status_code") == 200 and (r.get("body") or "").strip().startswith("{"):
                    for row in (json.loads(r.get("body") or "{}").get("data") or []):
                        if isinstance(row, dict) and row.get("book_id"):
                            live_fq_map[str(row["book_id"])] = row
            except Exception as exc:
                logger.info("Watchlist live Fanqie detail refresh skipped: %s", exc)

    now = datetime.now().isoformat(timespec="seconds")
    alerts_cnt = 0
    with db_session() as conn:
        for w in watched:
            plat = w["platform"]
            bid = str(w.get("book_id") or "")
            target_board = str(w.get("board_name") or "").strip()
            hit = None

            # Prefer the LATEST snapshot of the book's tracked board so multi-board books don't flap across boards
            if target_board:
                latest_board_row = conn.execute(
                    "SELECT id FROM rank_lists WHERE platform = ? AND source_name = ? ORDER BY id DESC LIMIT 1",
                    (plat, target_board),
                ).fetchone()
                if latest_board_row:
                    if bid:
                        hit = conn.execute(
                            """
                            SELECT ri.rank_num, ri.stats_text, rl.source_name, rl.created_at
                            FROM rank_items ri
                            JOIN rank_lists rl ON rl.id = ri.list_id
                            WHERE ri.list_id = ? AND ri.book_id = ?
                            ORDER BY ri.rank_num ASC
                            LIMIT 1
                            """,
                            (latest_board_row["id"], bid),
                        ).fetchone()
                    else:
                        hit = conn.execute(
                            """
                            SELECT ri.rank_num, ri.stats_text, rl.source_name, rl.created_at
                            FROM rank_items ri
                            JOIN rank_lists rl ON rl.id = ri.list_id
                            WHERE ri.list_id = ? AND ri.title = ?
                            ORDER BY ri.rank_num ASC
                            LIMIT 1
                            """,
                            (latest_board_row["id"], w["title"]),
                        ).fetchone()

            if hit is None:
                if bid:
                    hit = conn.execute(
                        """
                        SELECT ri.rank_num, ri.stats_text, rl.source_name, rl.created_at
                        FROM rank_items ri
                        JOIN rank_lists rl ON rl.id = ri.list_id
                        WHERE rl.platform = ? AND ri.book_id = ?
                        ORDER BY rl.id DESC, ri.rank_num ASC
                        LIMIT 1
                        """,
                        (plat, bid),
                    ).fetchone()
                else:
                    hit = conn.execute(
                        """
                        SELECT ri.rank_num, ri.stats_text, rl.source_name, rl.created_at
                        FROM rank_items ri
                        JOIN rank_lists rl ON rl.id = ri.list_id
                        WHERE rl.platform = ? AND ri.title = ?
                        ORDER BY rl.id DESC, ri.rank_num ASC
                        LIMIT 1
                        """,
                        (plat, w["title"]),
                    ).fetchone()

            prev_rank = int(w.get("latest_rank") or 0)
            new_rank = int(hit["rank_num"]) if hit else prev_rank
            new_board = str(hit["source_name"]) if hit else str(w.get("board_name") or "")
            new_stats = str(hit["stats_text"] or "") if hit else str(w.get("latest_stats") or "")
            new_latest_ch = str(w.get("latest_chapter") or "")

            fq_meta = live_fq_map.get(bid)
            if fq_meta:
                ch_t = str(fq_meta.get("last_chapter_title") or "").strip()
                if ch_t:
                    new_latest_ch = ch_t[:100]
                rc = str(fq_meta.get("read_count") or "").strip()
                sc = str(fq_meta.get("score") or "").strip()
                parts = []
                if rc and rc.isdigit() and int(rc) > 0:
                    parts.append(f"{int(rc)/10000:.1f}万人在读" if int(rc) >= 10000 else f"{rc}人在读")
                if sc and sc not in ("0", "0.0"):
                    parts.append(f"{sc}分")
                if parts:
                    new_stats = " · ".join(parts)

            best_rank = int(w.get("best_rank") or 0)
            if new_rank > 0 and (best_rank == 0 or new_rank < best_rank):
                best_rank = new_rank

            alert_level = "normal"
            alert_msg = ""
            if prev_rank > 0 and new_rank > 0 and (prev_rank - new_rank) >= 3:
                alert_level = "surge"
                alert_msg = f"冲榜异动：在「{new_board}」跃升 +{prev_rank - new_rank} 名（#{prev_rank} → #{new_rank}）"
                alerts_cnt += 1
            elif new_rank > 0 and new_rank <= 5 and (prev_rank == 0 or prev_rank > 5):
                alert_level = "surge"
                alert_msg = f"杀入头部 Top 5：当前位列「{new_board}」#{new_rank}"
                alerts_cnt += 1
            elif new_latest_ch and w.get("latest_chapter") and new_latest_ch != w.get("latest_chapter"):
                alert_level = "new_milestone"
                alert_msg = f"最新章更新：{new_latest_ch}"
                alerts_cnt += 1

            hist = list(w.get("history") or [])
            if not hist or hist[-1].get("rank") != new_rank or hist[-1].get("latest_chapter") != new_latest_ch or hist[-1].get("stats_text") != new_stats:
                hist.append(
                    {
                        "recorded_at": now,
                        "rank": new_rank,
                        "board_name": new_board,
                        "stats_text": new_stats,
                        "latest_chapter": new_latest_ch,
                    }
                )
            hist = hist[-40:]

            conn.execute(
                """
                UPDATE competitor_watchlist
                SET board_name = ?, best_rank = ?, latest_rank = ?, latest_stats = ?,
                    latest_chapter = ?, alert_level = ?, alert_message = ?, history_json = ?, updated_at = ?
                WHERE id = ?
                """,
                (
                    new_board,
                    best_rank,
                    new_rank,
                    new_stats,
                    new_latest_ch,
                    alert_level,
                    alert_msg,
                    json.dumps(hist, ensure_ascii=False),
                    now,
                    w["id"],
                ),
            )

    return {"ok": True, "updated": len(watched), "alerts_count": alerts_cnt, "items": list_competitor_watchlist()}


def extract_report_fusion_lines(rep: Any, *, max_formulas: int = 3, max_poisons: int = 4) -> List[str]:
    """Extract structured fusion signals from a book_deconstruct_reports.report_json dict."""
    if not isinstance(rep, dict):
        return []
    parts: List[str] = []
    verdict = str(rep.get("summary_verdict") or "").strip()
    if verdict:
        parts.append(f"核心商业判断：{verdict[:220]}")
    pkg = rep.get("commercial_packaging")
    if isinstance(pkg, dict):
        ll = str(pkg.get("logline") or "").strip()
        gg = str(pkg.get("goldfinger_grade") or "").strip()
        gl = str(pkg.get("goldfinger_loop") or "").strip()
        if ll or gl:
            gf_str = (gg + " " + gl).strip()[:220]
            parts.append(f"卖点与金手指：{ll[:140]} | {gf_str}")
    wc = rep.get("world_and_characters")
    if isinstance(wc, dict):
        pr = str(wc.get("protagonist_profile") or "").strip()
        wh = str(wc.get("world_hook") or "").strip()
        if pr:
            parts.append(f"原型参考（仅抽象性格与功能，禁照搬姓名/原设定）：{pr[:160]}")
        if wh:
            parts.append(f"世界框架参考（仅抽象层级与约束，禁照搬专名/地图）：{wh[:160]}")
    pc = rep.get("pacing_and_expectation")
    if isinstance(pc, dict):
        cy = str(pc.get("climax_cycle") or "").strip()
        if cy:
            parts.append(f"节奏周期：{cy[:180]}")
    fm = rep.get("reusable_formulas")
    if isinstance(fm, list):
        fi = [str(x).strip()[:120] for x in fm[:max_formulas] if str(x).strip()]
        if fi:
            parts.append("可复用公式：" + "；".join(fi))
    rfa = rep.get("reader_feedback_audit")
    if isinstance(rfa, dict):
        pp_list = rfa.get("poison_points")
        if isinstance(pp_list, list):
            pi: List[str] = []
            for pp in pp_list[:max_poisons]:
                it = str(pp.get("issue") or pp.get("desc") or pp.get("title") or "").strip() if isinstance(pp, dict) else str(pp).strip()
                if it:
                    pi.append(it[:90])
            if pi:
                parts.append("读者毒点避坑：" + "；".join(pi))
    return parts


async def fuse_drought_with_top_books(topic_id: str, extra_focus: str = "") -> Dict[str, Any]:
    """Auto-pick 2-3 matching benchmark/deconstructed books for a blue-ocean drought topic and fuse into 3 pitches."""
    from .trend_deconstruct_service import _repair_and_parse_json_obj

    with db_session() as conn:
        t_row = conn.execute("SELECT * FROM fanqie_drought_topics WHERE topic_id = ?", (topic_id,)).fetchone()
        if not t_row:
            raise ValueError("未找到对应的书荒话题")
        decon_rows = conn.execute(
            "SELECT id, title, author, category, synopsis, report_json FROM book_deconstruct_reports WHERE status = 'done' ORDER BY updated_at DESC LIMIT 80"
        ).fetchall()

    t_title = str(t_row["title"] or "")
    t_desc = str(t_row["description"] or "")
    kws = _tokenize_drought_topic(t_title, t_desc)
    intel = compute_market_intelligence(limit=40)
    matched_opp = next((o for o in intel["blue_ocean_opportunities"] if o["topic_id"] == topic_id), None)

    scored_sources: List[Tuple[int, str, str]] = []
    used_titles = set()
    for dr in decon_rows:
        blob = f"{dr['title']} {dr['category'] or ''} {dr['synopsis'] or ''}"
        score = sum(3 for kw in kws if kw in blob)
        if score > 0 or len(scored_sources) < 2:
            snippet = f"《{dr['title']}》（已拆书对标 · {dr['category'] or '未分类'}）："
            try:
                rj = json.loads(dr["report_json"] or "{}")
                if isinstance(rj, dict):
                    parts = extract_report_fusion_lines(rj)
                    snippet += " | ".join(parts) if parts else (dr["synopsis"] or "")[:220]
            except Exception:
                snippet += (dr["synopsis"] or "")[:220]
            scored_sources.append((score + 5, dr["title"], snippet))
            used_titles.add(_norm_title(dr["title"]))

    if matched_opp:
        for mb in matched_opp.get("matched_books") or []:
            nt = _norm_title(mb["title"])
            if nt in used_titles:
                continue
            used_titles.add(nt)
            scored_sources.append(
                (
                    int(mb.get("hit_cnt") or 1) * 3,
                    mb["title"],
                    f"《{mb['title']}》（{mb['board_name']} #{mb['rank_num']} · {mb.get('author') or '未知作者'}）",
                )
            )
    for cb in intel["consensus_books"][:4]:
        if len(scored_sources) >= 4:
            break
        nt = _norm_title(cb["title"])
        if nt in used_titles:
            continue
        used_titles.add(nt)
        scored_sources.append(
            (
                1,
                cb["title"],
                f"《{cb['title']}》（跨 {cb['board_count']} 榜霸榜书 · 简介：{(cb.get('synopsis') or '')[:180]}）",
            )
        )

    scored_sources.sort(key=lambda x: -x[0])
    chosen = scored_sources[:3]
    source_titles = [c[1] for c in chosen]
    source_block = "\n".join(f"- {c[2]}" for c in chosen) or "- （暂无同题材在榜书，纯蓝海首创融合）"

    # Also leverage reader-cited sample_books & official review_feature metrics from `extra_metrics_json`
    reader_cited_books: List[str] = []
    em_obj: Dict[str, Any] = {}
    try:
        em_raw = t_row["extra_metrics_json"] if "extra_metrics_json" in t_row.keys() else ""
        if em_raw:
            parsed_em = json.loads(em_raw)
            if isinstance(parsed_em, dict):
                em_obj = parsed_em
                if isinstance(em_obj.get("sample_books"), list):
                    reader_cited_books = [str(x).strip() for x in em_obj["sample_books"][:5] if str(x).strip()]
    except Exception:
        reader_cited_books = []
    cited_line = (
        f"\n【读者原帖点名参考同款】{'、'.join(f'《{b}》' for b in reader_cited_books)}"
        if reader_cited_books
        else ""
    )
    fusion_meta_bits: List[str] = []
    if em_obj.get("topic_gender"):
        fusion_meta_bits.append(f"受众:{em_obj['topic_gender']}")
    if int(em_obj.get("salvation_count_7d") or 0) > 0:
        fusion_meta_bits.append(f"近7日拯救+{int(em_obj['salvation_count_7d'])}人")
    if float(em_obj.get("pv_week_wow_ratio") or 0) > 0:
        fusion_meta_bits.append(f"周环比{em_obj['pv_week_wow_ratio']}x")
    if float(em_obj.get("retain_1day_pct") or 0) > 0:
        fusion_meta_bits.append(f"书单次日留存{em_obj['retain_1day_pct']}%")
    if float(em_obj.get("with_book_ratio_pct") or 0) > 0:
        fusion_meta_bits.append(f"带书率{em_obj['with_book_ratio_pct']}%")
    if isinstance(em_obj.get("server_topic_tags"), list) and em_obj["server_topic_tags"]:
        fusion_meta_bits.append("官方标签:" + "/".join(str(x) for x in em_obj["server_topic_tags"][:5]))
    fusion_meta_note = (" · " + " · ".join(fusion_meta_bits)) if fusion_meta_bits else ""

    prompt = [
        {
            "role": "system",
            "content": "你是顶级网文总编与融书架构师，擅长把『书荒广场真实读者痛点』与『多本在榜爆款的黄金三章结构』做结构化化学熔炼，产出可直接开书的商业方案。\n1. 赛道解耦：允许种田发育/悬疑推理/脑洞日常/情感拉扯/权谋博弈等多元节奏，严禁章章硬套打脸公式，严禁向非打脸赛道强行套用打脸、装逼或系统面板公式。\n2. 结构化化学反应（拒绝A设定+B背景生硬拼贴）：每套方案须明确主骨架来源（节奏周期与冲突引擎）、金手指/核心机制的代价与上限约束、融合后新增的原创矛盾，以及黄金三章的具体节拍。\n3. 毒点避坑：若样本提供了读者毒点，须在 fusion_notes 与 risk_audit 中给出具体规避措施。\n4. 严禁捏造留存率、追读率、均订、畅销榜排名等虚构商业指标；viability_score 须客观分布在 60-95 区间。\n5. 原创去重/严禁照搬（红线）：只允许提取参考书的抽象结构、核心机制、节奏周期、爽点/情绪引擎与冲突模型；严禁复制或沿用任何参考书的主角名、配角名、家族/宗门/势力名、地名、标志性武器/功法名、开局具体桥段或 1:1 人物关系映射；所有主角、配角、世界专名、核心冲突与开局场景必须完全原创重新构建。\n严格返回合法 JSON。",
        },
        {
            "role": "user",
            "content": f"""请围绕以下【目标书荒痛点】，融合下方【在榜爆款结构基因】，生成 3 套差异化的定向融书开书方案：

【目标书荒话题】{t_title}
【读者具体诉求】{t_desc or '（按标题核心诉求深度展开）'}
【需求规模】拯救书荒 {t_row['saved_count_text'] or t_row['saved_count']} · 帖子 {t_row['post_count_text'] or t_row['post_count']}{fusion_meta_note}{cited_line}
【作者附加偏好】{extra_focus or '无'}

【系统自动匹配的在榜爆款样本】
{source_block}

请严格返回以下 JSON（不要多余 Markdown 包裹之外的说明）：
{{
  "proposals": [
    {{
      "title": "高点击率爆款书名",
      "genre": "细分题材标签",
      "logline": "一句话核心卖点（直接回应书荒痛点）",
      "goldfinger": "金手指/核心机制（规则+限制+爽点兑现）",
      "conflict": "开局核心冲突与黄金三章钩子",
      "fusion_notes": "主骨架来源（借用哪本书的节奏/冲突引擎）+ 融合后新增原创矛盾 + 黄金三章关键节拍 + 毒点避坑",
      "viability_score": 82,
      "risk_audit": "潜在题材冲突排雷、金手指崩盘风险与中后期维持张力的具体对策"
    }}
  ]
}}""",
        },
    ]
    raw = await chat_completion(
        prompt,
        temperature=0.65,
        tier="architect",
        scene="trends.drought_fusion",
        scene_detail=t_title[:60],
    )
    if not raw or not raw.strip():
        raw = await chat_completion(
            prompt,
            temperature=0.65,
            tier="writer",
            scene="trends.drought_fusion",
            scene_detail=t_title[:60],
        )
    parsed = _repair_and_parse_json_obj(raw or "")
    proposals = parsed.get("proposals") if isinstance(parsed, dict) else None
    if not isinstance(proposals, list) or not proposals:
        raise ValueError("模型未能返回有效的定向融书方案，请检查模型配置后重试")

    now = datetime.now().isoformat(timespec="seconds")
    history_id = 0
    try:
        with db_session() as conn:
            history_id = conn.execute(
                """
                INSERT INTO fusion_history (source_books_json, extra_focus, note, proposals_json, created_at)
                VALUES (?, ?, ?, ?, ?)
                """,
                (
                    json.dumps(source_titles, ensure_ascii=False),
                    f"【书荒定向融书】{t_title}" + (f" | {extra_focus}" if extra_focus else ""),
                    f"topic_id={topic_id}",
                    json.dumps(proposals, ensure_ascii=False),
                    now,
                ),
            ).lastrowid
    except Exception as exc:
        logger.warning("Failed to persist drought fusion history for %s: %s", topic_id, exc)

    return {
        "ok": True,
        "history_id": history_id,
        "topic_id": topic_id,
        "topic_title": t_title,
        "source_books": source_titles,
        "proposals": proposals,
        "generated_at": now,
    }


def list_daily_briefings(limit: int = 14) -> List[Dict[str, Any]]:
    cap = max(1, min(60, int(limit or 14)))
    with db_session() as conn:
        rows = conn.execute(
            "SELECT * FROM daily_market_briefings ORDER BY brief_date DESC LIMIT ?",
            (cap,),
        ).fetchall()
    out: List[Dict[str, Any]] = []
    for r in rows:
        d = dict(r)
        try:
            d["summary"] = json.loads(d.pop("summary_json", "{}") or "{}")
        except Exception:
            d["summary"] = {}
        out.append(d)
    return out


async def generate_daily_briefing(*, use_llm: bool = False, force_refresh: bool = False) -> Dict[str, Any]:
    """Generate (or refresh) today's Web-Novel Editorial Morning Briefing from all local market signals."""
    today = datetime.now().strftime("%Y-%m-%d")
    if not force_refresh and not use_llm:
        with db_session() as conn:
            existing = conn.execute(
                "SELECT * FROM daily_market_briefings WHERE brief_date = ?",
                (today,),
            ).fetchone()
        if existing:
            d = dict(existing)
            try:
                d["summary"] = json.loads(d.pop("summary_json", "{}") or "{}")
            except Exception:
                d["summary"] = {}
            return d

    intel = compute_market_intelligence(platform="all", limit=20)
    watched = list_competitor_watchlist()
    watch_alerts = [w for w in watched if w.get("alert_level") in ("surge", "new_milestone")]

    with db_session() as conn:
        top_drought = conn.execute(
            """
            SELECT topic_id, title, saved_count, saved_count_text, post_count, post_count_text,
                   saved_delta, post_delta, seen_count
            FROM fanqie_drought_topics
            ORDER BY (saved_delta + post_delta * 15) DESC, heat_score DESC
            LIMIT 5
            """
        ).fetchall()

    drought_list = [dict(r) for r in top_drought]
    movers_list = intel["rising_movers"][:5]
    arb_list = intel["arbitrage_opportunities"][:3]
    red_oceans = [o for o in intel["blue_ocean_opportunities"] if o["signal"] == "red_ocean"][:3]
    blue_oceans = [o for o in intel["blue_ocean_opportunities"] if o["signal"] == "blue_ocean"][:3]

    summary_obj = {
        "tracked_boards": intel["summary"]["tracked_boards"],
        "unique_books": intel["summary"]["unique_books"],
        "drought_topics": intel["summary"]["drought_topics_count"],
        "top_drought_risers": drought_list,
        "top_movers": movers_list,
        "top_arbitrage": arb_list,
        "watch_alerts_count": len(watch_alerts),
    }

    s_info = intel["summary"]
    med_w_txt = f"{s_info['median_word_num'] / 10000:.1f}万字" if s_info.get("median_word_num") else "—"
    med_r_txt = f"{s_info['median_read_num'] / 10000:.1f}万人" if s_info.get("median_read_num") else "—"
    extra_baseline = ""
    if s_info.get("median_ticket_num"):
        extra_baseline += f" / 起点月票中位 **{s_info['median_ticket_num']}**"
    if s_info.get("avg_chapter_words_median"):
        extra_baseline += f" / 章均字数 **{s_info['avg_chapter_words_median']}字**"
    if s_info.get("stalled_book_count"):
        extra_baseline += f" / 在榜停更老书 **{s_info['stalled_book_count']}本**"
    md_lines = [
        f"# 网文主编晨报 · {today}",
        f"> 大盘基线：追踪 **{s_info['tracked_boards']}** 个榜单 / **{s_info['unique_books']}** 本去重在榜书 / 新书占比（≤30万字）**{s_info.get('new_book_ratio_pct', 0)}%** / 字数中位数 **{med_w_txt}** / 在读中位数 **{med_r_txt}** / ≥9.0 高分率 **{s_info.get('high_score_ratio_pct', 0)}%**{extra_baseline}。",
        "",
        "## 1. 今日最饥渴的读者书荒诉求 Top 5",
    ]
    if drought_list:
        for i, d in enumerate(drought_list, start=1):
            delta = f"（增量 +{d['saved_delta']}人 / +{d['post_delta']}帖）" if (d["saved_delta"] or d["post_delta"]) else ""
            md_lines.append(
                f"{i}. **{d['title']}** — 拯救 {d['saved_count_text'] or d['saved_count']} · {d['post_count_text'] or d['post_count']} · 刷出 {d['seen_count']} 次{delta}"
            )
    else:
        md_lines.append("- 暂无书荒广场采集样本，请确认书荒广场定时采集已开启。")

    md_lines.extend(["", "## 2. 今日冲榜最猛的黑马与新上榜作品 Top 5"])
    if movers_list:
        for i, m in enumerate(movers_list, start=1):
            badge = f"飙升 +{m['rank_delta']}（#{m['previous_rank']}→#{m['current_rank']}）" if m["move_type"] == "riser" else f"新上榜 #{m['current_rank']}"
            md_lines.append(f"{i}. **《{m['title']}》**（{m['board_name']} · {badge} · {m['author'] or '未知作者'}）")
    else:
        md_lines.append("- 尚未累积同一榜单的两次对比快照；点击「立即巡检核心榜」或等待定时巡检后自动生成黑马对比。")

    md_lines.extend(["", "## 3. 跨平台搬运 / 套利机会 Top 3（起点 ↔ 番茄）"])
    if arb_list:
        for i, a in enumerate(arb_list, start=1):
            md_lines.append(f"{i}. **#{a['trope']}**（{a['direction_label']} · 套利指数 {a['arbitrage_score']}）— {a['pitch_hint']}")
    else:
        md_lines.append("- 需同时拥有起点与番茄榜单快照以计算跨平台套利缺口。")

    md_lines.extend(["", "## 4. 竞品监控池异动预警"])
    if watch_alerts:
        for w in watch_alerts[:5]:
            md_lines.append(f"- **《{w['title']}》**：{w['alert_message']}")
    else:
        md_lines.append(f"- 当前监控池共 {len(watched)} 本竞品，暂无异常排名飙升预警。")

    md_lines.extend(["", "## 5. 蓝海机遇 vs 红海降温提醒"])
    if blue_oceans:
        md_lines.append("- **建议切入蓝海**：" + "；".join(f"「{b['title'][:24]}」（供给仅 {b['supply_count']} 本）" for b in blue_oceans))
    if red_oceans:
        md_lines.append("- **高饱和红海（需强微创新）**：" + "；".join(f"「{r['title'][:24]}」（同质供给 {r['supply_count']} 本）" for r in red_oceans))

    combos_top = (intel.get("trope_combos") or [])[:5]
    rookie_cats = [c for c in (intel.get("category_health") or []) if c.get("entry_signal") == "rookie_friendly"][:3]
    if combos_top or rookie_cats:
        md_lines.extend(["", "## 6. 高频卖点共现组合 & 新人突围赛道"])
        if combos_top:
            md_lines.append(
                "- **高频卖点共现 Top 5**："
                + "；".join(
                    f"**{c['label']}**（{c['count']}本，新书占比 {c['new_book_ratio_pct']}%）"
                    for c in combos_top
                )
            )
        if rookie_cats:
            md_lines.append(
                "- **新人友好赛道**："
                + "；".join(
                    f"**{c['category']}**（在榜 {c['count']} 本，新书占比 {c['new_book_ratio_pct']}%，中位字数 {c['median_word_num'] / 10000:.1f}万字）"
                    for c in rookie_cats
                )
            )

    report_md = "\n".join(md_lines)
    mode = "deterministic"

    if use_llm:
        prompt = [
            {
                "role": "system",
                "content": "你是起点与番茄双平台头部网文总编，擅长从每日数据简报中提炼 3 条犀利、可直接决定今天开书/改纲方向的编辑内参。",
            },
            {
                "role": "user",
                "content": f"以下是系统今日（{today}）自动聚合的市场数据晨报：\n\n{report_md}\n\n请在此基础上追加一段 `## 6. 主编今日策略内参（AI 深度研判）`，给出：\n1. 今天最值得立刻开书试水的 1 个具体题材组合（说明为什么）\n2. 今天绝对要避开的 1 个内卷红海方向\n3. 给正在连载作者的 1 条具体节奏/人设调优建议",
            },
        ]
        ai_note = await chat_completion(
            prompt,
            temperature=0.45,
            tier="architect",
            scene="trends.morning_briefing",
            scene_detail=today,
        )
        if not ai_note or not ai_note.strip():
            ai_note = await chat_completion(
                prompt,
                temperature=0.45,
                tier="writer",
                scene="trends.morning_briefing",
                scene_detail=today,
            )
        if ai_note and ai_note.strip():
            report_md = f"{report_md}\n\n---\n\n{ai_note.strip()}"
            mode = "llm_enhanced"

    now = datetime.now().isoformat(timespec="seconds")
    title = f"网文主编晨报 · {today}"
    with db_session() as conn:
        conn.execute(
            """
            INSERT INTO daily_market_briefings (brief_date, title, summary_json, report_md, mode, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(brief_date) DO UPDATE SET
                title = excluded.title,
                summary_json = excluded.summary_json,
                report_md = excluded.report_md,
                mode = excluded.mode,
                updated_at = excluded.updated_at
            """,
            (today, title, json.dumps(summary_obj, ensure_ascii=False), report_md, mode, now, now),
        )
        saved = conn.execute("SELECT * FROM daily_market_briefings WHERE brief_date = ?", (today,)).fetchone()
    d = dict(saved)
    d["summary"] = json.loads(d.pop("summary_json", "{}") or "{}")
    return d


async def generate_pitch_from_drought_topic(topic_id: str) -> Dict[str, Any]:
    """Turn a Book Drought Square topic + matched live rank books into an actionable novel pitch."""
    with db_session() as conn:
        row = conn.execute(
            "SELECT * FROM fanqie_drought_topics WHERE topic_id = ?",
            (topic_id,),
        ).fetchone()
    if not row:
        raise ValueError("未找到对应的书荒广场话题")

    intel = compute_market_intelligence(limit=40)
    matched_opp = next((o for o in intel["blue_ocean_opportunities"] if o["topic_id"] == topic_id), None)
    ref_lines = ""
    if matched_opp and matched_opp.get("matched_books"):
        ref_lines = "\n".join(
            f"- 《{b['title']}》（{b['author'] or '未知'} · {b['board_name']} #{b['rank_num']}）"
            for b in matched_opp["matched_books"][:4]
        )

    reader_cited: List[str] = []
    em_obj: Dict[str, Any] = {}
    try:
        em_raw = row["extra_metrics_json"] if "extra_metrics_json" in row.keys() else ""
        if em_raw:
            parsed_em = json.loads(em_raw)
            if isinstance(parsed_em, dict):
                em_obj = parsed_em
                if isinstance(em_obj.get("sample_books"), list):
                    reader_cited = [str(x).strip() for x in em_obj["sample_books"][:5] if str(x).strip()]
    except Exception:
        reader_cited = []
    cited_line = f"\n【读者原帖点名参考同款】{'、'.join(f'《{b}》' for b in reader_cited)}" if reader_cited else ""
    trend_bits: List[str] = []
    if em_obj.get("topic_gender"):
        trend_bits.append(f"受众:{em_obj['topic_gender']}")
    if matched_opp:
        t_lbl = matched_opp.get("trend_label") or ""
        sph = float(matched_opp.get("saved_per_hour") or 0.0)
        spp = float(matched_opp.get("save_per_post") or 0.0)
        if t_lbl:
            trend_bits.append(t_lbl)
        if sph > 0:
            trend_bits.append(f"增速 +{sph}人/时")
        if spp > 0:
            trend_bits.append(f"单帖拯救 {spp}人/帖")
    if int(em_obj.get("salvation_count_7d") or 0) > 0:
        trend_bits.append(f"近7日拯救+{int(em_obj['salvation_count_7d'])}人")
    if float(em_obj.get("pv_week_wow_ratio") or 0) > 0:
        trend_bits.append(f"周环比{em_obj['pv_week_wow_ratio']}x")
    if float(em_obj.get("retain_1day_pct") or 0) > 0:
        trend_bits.append(f"书单次日留存{em_obj['retain_1day_pct']}%")
    if float(em_obj.get("with_book_ratio_pct") or 0) > 0:
        trend_bits.append(f"带书率{em_obj['with_book_ratio_pct']}%")
    if isinstance(em_obj.get("server_topic_tags"), list) and em_obj["server_topic_tags"]:
        trend_bits.append("官方标签:" + "/".join(str(x) for x in em_obj["server_topic_tags"][:5]))
    trend_note = (" · " + " · ".join(trend_bits)) if trend_bits else ""

    prompt = [
        {
            "role": "system",
            "content": (
                "你是顶级网文总编与爆款开书策划专家，擅长把『读者书荒痛点』直接转化为高留存、高完读率的网文立项方案。"
                "输出结构清晰、可直接用于开书建档的 Markdown。"
            ),
        },
        {
            "role": "user",
            "content": f"""请基于以下真实读者求书需求，输出一份可直接落地的爆款开书立项包：

【书荒话题】{row['title']}
【读者具体诉求】{row['description'] or '（无补充描述，按标题核心痛点展开）'}
【市场需求数据】拯救书荒：{row['saved_count_text'] or row['saved_count']} · 讨论帖：{row['post_count_text'] or row['post_count']} · 刷出频次：{row['seen_count']}次{trend_note}{cited_line}
【当前榜单相近对标书】
{ref_lines or '暂无直接同题材在榜书（疑似高饥渴蓝海缺口）'}

请严格输出以下 5 个板块：
## 1. 备选爆款书名（3 个，带番茄/起点适配风格说明）
## 2. 一句话核心卖点 & 差异化微创新（避开同类老套路）
## 3. 主角人设与金手指/核心系统设计（具体规则 + 限制 + 爽点兑现节奏）
## 4. 读者雷点避坑清单（基于此类书荒痛点，明确绝对不能写的 4 条毒点）
## 5. 黄金三章剧情钩子大纲（第1章开局冲突 / 第2章金手指兑现 / 第3章阶段微爽兑现或局势反转与大地图/悬念钩子；按题材调性推进，忌硬塞降智打脸）""",
        },
    ]
    report_md = await chat_completion(
        prompt,
        temperature=0.55,
        tier="architect",
        scene="trends.market_pitch",
        scene_detail=str(row["title"] or "")[:60],
    )
    if not report_md or not report_md.strip():
        report_md = await chat_completion(
            prompt,
            temperature=0.55,
            tier="writer",
            scene="trends.market_pitch",
            scene_detail=str(row["title"] or "")[:60],
        )
    if not report_md or not report_md.strip():
        raise ValueError("模型返回立项方案为空，请检查模型设置")

    return {
        "ok": True,
        "topic_id": topic_id,
        "topic_title": row["title"],
        "generated_at": datetime.now().isoformat(timespec="seconds"),
        "pitch_md": report_md,
        "matched_books": matched_opp.get("matched_books", []) if matched_opp else [],
    }
