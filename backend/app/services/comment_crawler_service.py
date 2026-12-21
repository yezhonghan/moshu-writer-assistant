"""Reader feedback crawler & sentiment analyzer for Qidian paragraph comments & Qidian/Fanqie book reviews.

Design guarantees:
- Strictly uses lightweight pooled HTTP (`sanitized_fetch`) + cached WAF cookies; NEVER spawns headless Edge.
- Persists fetched book reviews (`book_reviews`) and chapter paragraph comments (`chapter_paragraph_comments`)
  into SQLite so repeat views & deconstruction runs incur 0 extra network calls.
- Classifies reader feedback into highlight / plot_hole / controversy / neutral to drive:
  1) Deconstruction report's `reader_feedback_audit` (validated highlights + poison points)
  2) Exemplar bank heat weighting (`reader_heat`, `reader_verdict`)
  3) Reader inline paragraph comment badges & Book Detail口碑 preview
"""

import asyncio
from datetime import datetime
import hashlib
import json
import logging
import math
import re
from typing import Any, Dict, List, Optional, Tuple

from bs4 import BeautifulSoup

from ..database import db_session
from .fanqie_font_decoder import PUA_PATTERN, decode_fanqie_checked, detect_fanqie_font_id
from .outbound_service import RateLimitExceededError, sanitized_fetch
from .rank_crawler_service import _FQ_BASE, _QD_BASE, _get_cached_cookie

logger = logging.getLogger(__name__)

_POSITIVE_CUES = (
    "封神",
    "绝了",
    "神作",
    "笑死",
    "太爽",
    "真爽",
    "好爽",
    "燃起来",
    "牛逼",
    "牛批",
    "好文笔",
    "文笔好",
    "代入感",
    "伏笔",
    "反转",
    "神转折",
    "精彩",
    "好看",
    "五星",
    "强烈推荐",
    "力荐",
    "泪目",
    "写得好",
    "智商在线",
    "节奏好",
    "爽点",
    "高能",
    "惊艳",
    "名场面",
    "顶级",
    "神来之笔",
    "仙草",
    "粮草",
    "真香",
    "上头",
    "过瘾",
    "笑喷",
    "太真实",
    "绝杀",
    "好活",
)

_NEGATIVE_CUES = (
    "毒点",
    "剧毒",
    "劝退",
    "降智",
    "圣母",
    "战力崩",
    "逻辑",
    "硬伤",
    "bug",
    "水字数",
    "太水",
    "灌水",
    "拖沓",
    "尴尬",
    "尬死",
    "弃书",
    "看不下去",
    "恶心",
    "差评",
    "一星",
    "两星",
    "烂尾",
    "吃书",
    "前后矛盾",
    "莫名其妙",
    "强行",
    "脑残",
    "憋屈",
    "太慢",
    "无聊",
    "文笔差",
    "流水账",
    "缝合",
    "太毒",
    "离谱",
    "不合理",
    "智障",
    "煞笔",
    "傻逼",
    "垃圾",
    "难看",
    "主角太蠢",
    "配角降智",
)

_PLOT_HOLE_CUES = (
    "逻辑",
    "硬伤",
    "bug",
    "吃书",
    "前后矛盾",
    "不合理",
    "降智",
    "战力崩",
    "强行",
    "莫名其妙",
    "毒点",
    "劝退",
    "圣母",
    "憋屈",
    "水字数",
    "太水",
)


def _extract_csrf_token(cookie_header: str) -> str:
    if not cookie_header:
        return ""
    m = re.search(r"(?:^|;\s*)_csrfToken=([^;\s]+)", cookie_header)
    return m.group(1).strip() if m else ""


_NEGATED_NEGATIVE_RE = re.compile(
    r"(?:最不|绝不|毫不|从不|并不|也不|决不|一点不|没有|毫无|无|没|不)[会算太是]*"
    r"(?:毒点|剧毒|降智|圣母|水字数|太水|灌水|水|拖沓|拖泥带水|尴尬|敷衍|敷衍了事|废话|烂尾|吃书|憋屈|无聊|流水账|离谱|脑残|绕弯|兜圈子|套路)"
)
_QIDIAN_EMOJI_RE = re.compile(r"\[(?:fn|em|emo|face|img)=[^\]]{1,24}\]", re.IGNORECASE)


def _clean_comment_text(raw: str) -> str:
    if not raw:
        return ""
    txt = re.sub(r"<[^>]+>", " ", str(raw))
    txt = _QIDIAN_EMOJI_RE.sub("", txt)
    txt = PUA_PATTERN.sub("", txt)
    txt = re.sub(r"\s+", " ", txt).strip()
    return txt[:450]


def classify_reader_comment(text: str, rating: float = 0.0) -> str:
    """Classify a single review/comment as 'positive' | 'negative' | 'neutral'."""
    low = (text or "").lower()
    pos_hits = sum(1 for kw in _POSITIVE_CUES if kw in low)
    # Strip negated negative praise (e.g. "不拖沓", "最不敷衍", "无毒点") before counting complaints
    neg_check_text = _NEGATED_NEGATIVE_RE.sub("", low)
    neg_hits = sum(1 for kw in _NEGATIVE_CUES if kw in neg_check_text)

    # Normalize rating: Fanqie uses 1-5 or 2-10 scale; Qidian uses 1-5 stars
    norm_rating = float(rating or 0.0)
    if norm_rating > 5.0:
        norm_rating = norm_rating / 2.0

    if norm_rating > 0:
        if norm_rating <= 2.5 and pos_hits <= neg_hits + 1:
            return "negative"
        # High-score reviews (e.g. 9-10/10 or 4.5-5/5) are positive unless explicit heavy complaints exist
        if norm_rating >= 4.5 and not (neg_hits >= 2 and any(k in neg_check_text for k in ("毒点", "劝退", "弃书", "看不下去", "差评"))):
            return "positive"
        if norm_rating >= 4.0 and neg_hits == 0:
            return "positive"

    if neg_hits > pos_hits:
        return "negative"
    if pos_hits > neg_hits:
        return "positive"
    if neg_hits > 0 and pos_hits > 0:
        return "negative" if any(k in neg_check_text for k in ("毒点", "劝退", "弃书", "看不下去", "降智", "逻辑")) else "positive"
    return "neutral"


def classify_paragraph_comments(comments: List[Dict[str, Any]], comment_count: int = 0) -> str:
    """Determine paragraph verdict tag: 'highlight' | 'plot_hole' | 'controversy' | 'neutral'."""
    if not comments:
        # Never invent 'highlight' or 'plot_hole' when no actual comment text was inspected
        return "neutral"
    pos_w = 0.0
    neg_w = 0.0
    hole_w = 0.0
    for c in comments:
        txt = str(c.get("content") or "")
        low = _NEGATED_NEGATIVE_RE.sub("", txt.lower())
        likes = max(1, int(c.get("likes") or 0) + 1)
        weight = 1.0 + math.log1p(likes) * 0.5
        sent = str(c.get("sentiment") or classify_reader_comment(txt))
        if sent == "positive":
            pos_w += weight
        elif sent == "negative":
            neg_w += weight
            if any(k in low for k in _PLOT_HOLE_CUES):
                hole_w += weight
    if hole_w >= 2.0 and neg_w >= pos_w * 1.1:
        return "plot_hole"
    if neg_w >= 2.0 and pos_w >= 2.0:
        return "controversy"
    if neg_w > pos_w * 1.2 and neg_w >= 2.2:
        return "plot_hole"
    if pos_w > neg_w and (pos_w >= 1.2 or comment_count >= 8):
        return "highlight"
    return "highlight" if (comment_count >= 30 and neg_w < 1.0) else "neutral"


def flag_high_heat_for_review(comments: List[Dict[str, Any]], threshold: int = 10) -> List[int]:
    """Return indices of high-like comments that should get AI second-pass review.

    词典规则（_POSITIVE_CUES / _NEGATIVE_CUES / _PLOT_HOLE_CUES）会产生误判，
    而这些标签会驱动 trend_deconstruct_service.py 的高光样本权重
    （reader_heat / reader_verdict / exemplar heat weighting），误判会污染拆书结论。
    本函数只做高赞筛选、不改变任何现有分类行为：

    接入点：在 trend_deconstruct_service.py 消费 book_reviews / 段评 top_comments
    之前调用本函数，对返回的索引逐条跑一次轻量 LLM 复核 sentiment，用复核结果覆盖
    词典标签后再计算读者热度权重。返回的是原列表下标，便于直接定位/回写。

    Args:
        comments: 归一化后的评论列表，每项含 "likes"（或兼容 "like_count"）。
        threshold: 点赞数阈值，达到该值的评论进入复核队列（默认 10）。

    Returns:
        需要复核的评论下标列表，按原输入顺序返回。
    """
    flagged: List[int] = []
    for idx, comment in enumerate(comments or []):
        if not isinstance(comment, dict):
            continue
        likes = comment.get("likes")
        if likes is None:
            likes = comment.get("like_count", 0)
        try:
            like_count = int(likes or 0)
        except (TypeError, ValueError):
            like_count = 0
        if like_count >= threshold:
            flagged.append(idx)
    return flagged


def _make_review_id(author: str, content: str, raw_id: str = "") -> str:
    if raw_id and str(raw_id).strip():
        return str(raw_id).strip()[:64]
    digest = hashlib.sha1(f"{author}|{content[:120]}".encode("utf-8", errors="ignore")).hexdigest()[:16]
    return f"auto_{digest}"


def parse_qidian_review_summary_json(raw_text: str) -> Dict[int, int]:
    """Parse Qidian reviewSummary API JSON -> {segment_id: comment_count}."""
    if not raw_text:
        return {}
    try:
        obj = json.loads(raw_text)
    except Exception:
        return {}
    if not isinstance(obj, dict):
        return {}
    data = obj.get("data") if isinstance(obj.get("data"), dict) else obj
    raw_list = data.get("list") if isinstance(data, dict) else None
    if not isinstance(raw_list, list):
        return {}
    out: Dict[int, int] = {}
    for item in raw_list:
        if not isinstance(item, dict):
            continue
        seg_id = item.get("segmentId")
        cnt = item.get("reviewNum")
        if seg_id is None or cnt is None:
            continue
        try:
            sid = int(seg_id)
            cval = int(cnt)
        except Exception:
            continue
        if cval > 0 and (sid >= 1 or sid == -1):
            out[sid] = max(out.get(sid, 0), cval)
    return out


def parse_qidian_segment_comments_json(raw_text: str, limit: int = 8) -> List[Dict[str, Any]]:
    """Parse Qidian chapterReview/reviewList JSON into normalized comment objects."""
    if not raw_text:
        return []
    try:
        obj = json.loads(raw_text)
    except Exception:
        return []
    if not isinstance(obj, dict):
        return []
    data = obj.get("data") if isinstance(obj.get("data"), dict) else obj
    raw_list = None
    if isinstance(data, dict):
        for key in ("list", "reviewList", "items"):
            if isinstance(data.get(key), list):
                raw_list = data.get(key)
                break
    if not isinstance(raw_list, list):
        return []

    out: List[Dict[str, Any]] = []
    seen = set()
    for it in raw_list:
        if not isinstance(it, dict):
            continue
        content = _clean_comment_text(it.get("content") or it.get("body") or it.get("text") or "")
        if len(content) < 2:
            continue
        sig = content[:60]
        if sig in seen:
            continue
        seen.add(sig)
        author = str(it.get("nickName") or it.get("userName") or it.get("author") or "起点书友").strip()[:40]
        likes = 0
        for lk in ("likeCount", "agreeCount", "upCount", "quoteCount", "replyCount"):
            if it.get(lk) is not None:
                try:
                    likes = max(likes, int(it.get(lk) or 0))
                except Exception:
                    pass
        rid = _make_review_id(author, content, str(it.get("reviewId") or it.get("id") or ""))
        sent = classify_reader_comment(content)
        out.append(
            {
                "id": rid,
                "author": author,
                "content": content,
                "likes": likes,
                "sentiment": sent,
                "created_at": str(it.get("createTime") or it.get("updateTime") or "")[:24],
            }
        )
    out.sort(key=lambda x: (-int(x["likes"]), -len(x["content"])))
    return out[:limit]


def parse_qidian_book_reviews_json(raw_text: str, limit: int = 24) -> List[Dict[str, Any]]:
    """Parse Qidian book forum / comment API JSON into normalized book_reviews rows."""
    if not raw_text:
        return []
    try:
        obj = json.loads(raw_text)
    except Exception:
        return []
    if not isinstance(obj, dict):
        return []
    data = obj.get("data") if isinstance(obj.get("data"), dict) else obj
    raw_list = None
    if isinstance(data, dict):
        for key in ("threadList", "rateList", "commentList", "list", "items"):
            if isinstance(data.get(key), list) and data.get(key):
                raw_list = data.get(key)
                break
    if not isinstance(raw_list, list):
        return []

    out: List[Dict[str, Any]] = []
    seen = set()
    for it in raw_list:
        if not isinstance(it, dict):
            continue
        title = _clean_comment_text(it.get("subject") or it.get("title") or "")[:80]
        body = _clean_comment_text(it.get("body") or it.get("content") or it.get("desc") or "")
        content = body if body else title
        if len(content) < 4:
            continue
        if title and title not in content and len(content) < 380:
            full_text = f"【{title}】{content}"
        else:
            full_text = content
        sig = full_text[:70]
        if sig in seen:
            continue
        seen.add(sig)
        author = str(it.get("userName") or it.get("nickName") or it.get("authorName") or "起点书友").strip()[:40]
        likes = 0
        for lk in ("likeCount", "postCount", "replyCount", "agreeCount", "views"):
            if it.get(lk) is not None:
                try:
                    val = int(it.get(lk) or 0)
                    if lk == "views":
                        val = val // 20
                    likes = max(likes, val)
                except Exception:
                    pass
        rating = 0.0
        for rk in ("rate", "score", "star", "rating"):
            if it.get(rk) is not None:
                try:
                    rating = float(it.get(rk) or 0.0)
                    break
                except Exception:
                    pass
        rid = _make_review_id(author, full_text, str(it.get("threadId") or it.get("id") or it.get("rateId") or ""))
        sent = classify_reader_comment(full_text, rating=rating)
        is_essence = bool(it.get("isEssence") or it.get("isDigest") or it.get("isFine"))
        is_top = bool(it.get("isTop") or it.get("isStick"))
        reply_cnt = int(it.get("postCount") or it.get("replyCount") or 0)
        badges: List[str] = []
        if is_essence:
            badges.append("加精")
        if is_top:
            badges.append("置顶")
        if reply_cnt >= 5:
            badges.append(f"{reply_cnt}回复")
        badge_prefix = f"[{'·'.join(badges)}] " if badges else ""
        out.append(
            {
                "review_id": rid,
                "author": author,
                "rating": rating,
                "likes": likes,
                "sentiment": sent,
                "title": title,
                "content": f"{badge_prefix}{full_text}"[:450],
                "created_at": str(it.get("lastReplyTime") or it.get("createTime") or "")[:24],
            }
        )
    out.sort(key=lambda x: (-int(x["likes"]), -len(x["content"])))
    return out[:limit]


def _extract_fanqie_comment_text(item: Dict[str, Any]) -> str:
    """Extract comment body text across all known Fanqie UGC v1 / v / web JSON schemas."""
    nested_dicts = [
        item,
        item.get("common") if isinstance(item.get("common"), dict) else {},
        item.get("content") if isinstance(item.get("content"), dict) else {},
        item.get("comment_info") if isinstance(item.get("comment_info"), dict) else {},
        item.get("book_comment_info") if isinstance(item.get("book_comment_info"), dict) else {},
        item.get("expand") if isinstance(item.get("expand"), dict) else {},
        item.get("data") if isinstance(item.get("data"), dict) else {},
    ]
    for d in nested_dicts:
        if not isinstance(d, dict):
            continue
        # Handle nested content object inside common/comment_info (e.g. common.content.text)
        c_sub = d.get("content")
        if isinstance(c_sub, dict) and isinstance(c_sub.get("text"), str) and len(c_sub["text"].strip()) >= 4:
            return c_sub["text"]
        for key in ("text", "content", "comment", "body", "review_content"):
            val = d.get(key)
            if isinstance(val, str) and len(val.strip()) >= 4:
                return val
    return ""


def parse_fanqie_book_reviews_payload(raw_text: str, raw_html: str = "", limit: int = 24) -> List[Dict[str, Any]]:
    """Parse Fanqie UGC v1/v comment JSON or book page __INITIAL_STATE__ SSR comments with PUA decoding."""
    fq_font = detect_fanqie_font_id(raw_html or raw_text, context="detail")
    candidates: List[Dict[str, Any]] = []

    def _dec(s: str) -> str:
        if not s:
            return ""
        decoded = decode_fanqie_checked(
            str(s),
            html=raw_html or raw_text,
            font_id=fq_font,
            context="detail",
            allow_dynamic=bool(raw_html),
            logger_obj=logger,
        )
        return _clean_comment_text(decoded)

    def _collect_from_obj(obj: Any) -> None:
        stack: List[Any] = [obj]
        while stack:
            cur = stack.pop()
            if isinstance(cur, dict):
                for list_key in (
                    "comment",
                    "comment_list",
                    "commentList",
                    "comments",
                    "hot_comment_list",
                    "hot_comments",
                    "common_list",
                    "data_list",
                    "review_list",
                    "list",
                    "items",
                ):
                    lst = cur.get(list_key)
                    if isinstance(lst, list) and lst and isinstance(lst[0], dict):
                        for item in lst:
                            if not isinstance(item, dict):
                                continue
                            # Skip TOC chapter or book card objects accidentally matched in generic 'list'
                            if item.get("itemId") or item.get("chapterId") or item.get("cN") or item.get("bookName"):
                                continue
                            raw_txt = _extract_fanqie_comment_text(item)
                            if not raw_txt or len(raw_txt.strip()) < 4:
                                continue
                            candidates.append(item)
                for v in cur.values():
                    if isinstance(v, (dict, list)):
                        stack.append(v)
            elif isinstance(cur, list):
                for v in cur:
                    if isinstance(v, (dict, list)):
                        stack.append(v)

    if raw_text and raw_text.strip().startswith(("{", "[")):
        try:
            _collect_from_obj(json.loads(raw_text))
        except Exception:
            pass

    if not candidates and raw_html and "__INITIAL_STATE__" in raw_html:
        m = re.search(r"window\.__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>", raw_html)
        if m:
            try:
                _collect_from_obj(json.loads(m.group(1)))
            except Exception:
                pass

    out: List[Dict[str, Any]] = []
    seen = set()
    for it in candidates:
        common = it.get("common") if isinstance(it.get("common"), dict) else {}
        cinfo = it.get("comment_info") if isinstance(it.get("comment_info"), dict) else {}
        expand = it.get("expand") if isinstance(it.get("expand"), dict) else {}
        user_obj: Dict[str, Any] = {}
        for holder in (it, common, cinfo, expand):
            for uk in ("user_info", "user", "author_info"):
                if isinstance(holder.get(uk), dict) and holder.get(uk):
                    user_obj = holder[uk]
                    break
            if user_obj:
                break

        raw_txt = _extract_fanqie_comment_text(it)
        content = _dec(raw_txt)
        if len(content) < 4:
            continue
        sig = content[:70]
        if sig in seen:
            continue
        seen.add(sig)
        raw_author = (
            user_obj.get("user_name")
            or user_obj.get("name")
            or user_obj.get("nick_name")
            or user_obj.get("nickname")
            or it.get("user_name")
            or it.get("userName")
            or it.get("nick_name")
            or common.get("user_name")
            or "番茄书友"
        )
        author = (_dec(str(raw_author)) or "番茄书友")[:40]
        likes = 0
        for holder in (it, common, cinfo, expand):
            for lk in ("digg_count", "diggCount", "like_count", "likeCount", "agree_count", "praise_count"):
                v = holder.get(lk)
                if v is not None:
                    try:
                        likes = max(likes, int(v or 0))
                    except Exception:
                        pass
        rating = 0.0
        for holder in (it, common, cinfo, expand):
            for rk in ("score", "book_score", "rating", "star", "user_score"):
                v = holder.get(rk)
                if v is not None and str(v).strip() not in ("", "0", "0.0"):
                    try:
                        rating = float(v)
                        break
                    except Exception:
                        pass
            if rating > 0:
                break
        raw_id = str(
            it.get("comment_id")
            or it.get("commentId")
            or common.get("comment_id")
            or cinfo.get("comment_id")
            or it.get("id")
            or ""
        )
        rid = _make_review_id(author, content, raw_id)
        sent = classify_reader_comment(content, rating=rating)
        raw_ts = (
            it.get("create_time")
            or it.get("createTime")
            or common.get("create_timestamp")
            or common.get("create_time")
            or ""
        )
        # Extract reader progress / reading duration & reply count so AI can distinguish Ch3 drops vs Ch300 burnout
        progress_hint = ""
        for holder in (it, common, cinfo, expand):
            for pk in ("read_progress", "reading_progress", "read_duration_text", "read_time_text", "user_read_info"):
                pv = holder.get(pk)
                if isinstance(pv, str) and pv.strip():
                    progress_hint = _dec(pv)[:24]
                    break
                if isinstance(pv, (int, float)) and pv > 0:
                    progress_hint = f"已读{int(pv)}%" if pk.endswith("progress") and pv <= 100 else f"已读{int(pv)}分钟"
                    break
            if progress_hint:
                break
        fq_replies = 0
        for holder in (it, common, cinfo, expand):
            for rpk in ("reply_count", "replyCount", "sub_comment_count"):
                if holder.get(rpk) is not None:
                    try:
                        fq_replies = max(fq_replies, int(holder.get(rpk) or 0))
                    except Exception:
                        pass
        fq_badges: List[str] = []
        if progress_hint:
            fq_badges.append(progress_hint)
        if fq_replies >= 3:
            fq_badges.append(f"{fq_replies}回复")
        fq_prefix = f"[{'·'.join(fq_badges)}] " if fq_badges else ""
        out.append(
            {
                "review_id": rid,
                "author": author,
                "rating": rating,
                "likes": likes,
                "sentiment": sent,
                "title": "",
                "content": f"{fq_prefix}{content}"[:450],
                "created_at": str(raw_ts)[:24],
            }
        )

    # Fallback DOM parse if HTML has visible review cards
    if not out and raw_html:
        soup = BeautifulSoup(raw_html, "html.parser")
        for node in soup.select("[class*='comment-item'], [class*='review-item']"):
            txt_node = node.select_one("[class*='content'], p")
            content = _dec(txt_node.get_text(" ", strip=True) if txt_node else node.get_text(" ", strip=True))
            if len(content) < 8 or content[:70] in seen:
                continue
            seen.add(content[:70])
            rid = _make_review_id("番茄书友", content)
            out.append(
                {
                    "review_id": rid,
                    "author": "番茄书友",
                    "rating": 0.0,
                    "likes": 0,
                    "sentiment": classify_reader_comment(content),
                    "title": "",
                    "content": content[:450],
                    "created_at": "",
                }
            )
            if len(out) >= limit:
                break

    out.sort(key=lambda x: (-int(x["likes"]), -len(x["content"])))
    return out[:limit]


def _save_book_reviews(book_key: str, platform: str, reviews: List[Dict[str, Any]], replace_all: bool = False) -> int:
    if not book_key or not reviews:
        return 0
    now = datetime.now().isoformat(timespec="seconds")
    saved = 0
    with db_session() as conn:
        if replace_all:
            conn.execute("DELETE FROM book_reviews WHERE book_key = ?", (book_key,))
        for r in reviews:
            content = str(r.get("content") or "").strip()
            if not content:
                continue
            rid = str(r.get("review_id") or _make_review_id(str(r.get("author") or ""), content))
            conn.execute(
                """
                INSERT INTO book_reviews (
                    book_key, platform, review_id, author, rating, likes, sentiment, title, content, created_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(book_key, review_id) DO UPDATE SET
                    author = excluded.author,
                    rating = excluded.rating,
                    likes = excluded.likes,
                    sentiment = excluded.sentiment,
                    title = excluded.title,
                    content = excluded.content,
                    created_at = excluded.created_at
                """,
                (
                    book_key,
                    platform,
                    rid,
                    str(r.get("author") or "")[:40],
                    float(r.get("rating") or 0.0),
                    int(r.get("likes") or 0),
                    str(r.get("sentiment") or classify_reader_comment(content, float(r.get("rating") or 0.0))),
                    str(r.get("title") or "")[:80],
                    content[:450],
                    str(r.get("created_at") or now)[:24],
                ),
            )
            saved += 1
    return saved


def load_persisted_book_reviews(book_key: str, limit: int = 200) -> List[Dict[str, Any]]:
    if not book_key:
        return []
    with db_session() as conn:
        rows = conn.execute(
            """
            SELECT review_id, author, rating, likes, sentiment, title, content, created_at
            FROM book_reviews
            WHERE book_key = ?
            ORDER BY likes DESC, id ASC
            LIMIT ?
            """,
            (book_key, max(1, min(500, int(limit)))),
        ).fetchall()
    out: List[Dict[str, Any]] = []
    for r in rows:
        d = dict(r)
        # Re-normalize sentiment dynamically so legacy misclassified 10-score reviews self-heal on read
        d["content"] = _clean_comment_text(str(d.get("content") or ""))
        d["sentiment"] = classify_reader_comment(d["content"], rating=float(d.get("rating") or 0.0))
        out.append(d)
    return out


def _summarize_review_sentiments(reviews: List[Dict[str, Any]]) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]]]:
    pos = [r for r in reviews if r.get("sentiment") == "positive"]
    neg = [r for r in reviews if r.get("sentiment") == "negative"]
    return pos, neg


def refresh_reviews_payload_sentiments(reviews_payload: Optional[Dict[str, Any]]) -> None:
    """Recompute positive/negative counts and top buckets after in-place sentiment overrides."""
    if not isinstance(reviews_payload, dict):
        return
    reviews = reviews_payload.get("reviews")
    if not isinstance(reviews, list):
        return
    pos, neg = _summarize_review_sentiments(reviews)
    reviews_payload["positive_count"] = len(pos)
    reviews_payload["negative_count"] = len(neg)
    reviews_payload["top_positive"] = pos[:12]
    reviews_payload["top_negative"] = neg[:12]


def apply_reviewed_paragraph_sentiments(
    book_key: str,
    para_comments_by_ch: Dict[int, List[Dict[str, Any]]],
    updated_chapters: Optional[set[int]] = None,
) -> None:
    """Reclassify paragraph verdicts after comment sentiments are updated and persist to DB."""
    if not para_comments_by_ch:
        return
    target_chapters = (
        sorted(updated_chapters) if updated_chapters is not None else sorted(para_comments_by_ch.keys())
    )
    for ch_num in target_chapters:
        p_rows = para_comments_by_ch.get(ch_num) or []
        if not p_rows:
            continue
        for pr in p_rows:
            top_list = pr.get("top_comments") or []
            cnt = int(pr.get("comment_count") or 0)
            pr["sentiment"] = classify_paragraph_comments(top_list, cnt)
        if book_key and ch_num > 0:
            ch_id = str(p_rows[0].get("chapter_id") or "")
            _save_chapter_paragraph_comments(book_key, ch_num, ch_id, p_rows, replace_chapter=False)


def _format_reviews_response(
    book_key: str,
    platform: str,
    reviews: List[Dict[str, Any]],
    notice: str = "",
    has_more: bool = False,
    next_offset: int = 0,
    total_remote: int = 0,
) -> Dict[str, Any]:
    pos, neg = _summarize_review_sentiments(reviews)
    rated = [float(r["rating"]) for r in reviews if float(r.get("rating") or 0) > 0]
    avg_rating = round(sum(rated) / len(rated), 2) if rated else 0.0
    return {
        "book_key": book_key,
        "platform": platform,
        "total_count": len(reviews),
        "total_remote": max(int(total_remote or 0), len(reviews)),
        "positive_count": len(pos),
        "negative_count": len(neg),
        "avg_rating": avg_rating,
        "has_more": bool(has_more),
        "next_offset": int(next_offset or len(reviews)),
        "notice": notice,
        "reviews": reviews,
        "top_positive": pos[:12],
        "top_negative": neg[:12],
    }


def _extract_remote_review_total(raw_body: str) -> Tuple[int, Optional[bool]]:
    """Extract (total_remote_count, has_more_hint) from Fanqie/Qidian review API JSON."""
    if not raw_body or not raw_body.strip().startswith("{"):
        return 0, None
    try:
        j = json.loads(raw_body)
        d = j.get("data") if isinstance(j, dict) and isinstance(j.get("data"), dict) else {}
        total = 0
        for tk in ("total", "total_count", "comment_count", "threadTotal", "reviewNum", "count"):
            if d.get(tk) is not None:
                try:
                    v = int(d.get(tk) or 0)
                    if v > total:
                        total = v
                except Exception:
                    pass
        has_more: Optional[bool] = None
        if d.get("has_more") is not None:
            has_more = bool(d.get("has_more"))
        elif d.get("hasMore") is not None:
            has_more = bool(d.get("hasMore"))
        elif d.get("isEnd") is not None:
            has_more = not bool(d.get("isEnd"))
        return total, has_more
    except Exception:
        return 0, None


_FANQIE_REVIEW_UGC_HOSTS: List[str] = [
    "https://api5-normal-sinfonlinec.fqnovel.com",
    "https://api5-normal-sinfonlineb.fqnovel.com",
    "https://changdunovel.com",
    "https://fanqienovel.com",
    "https://novel.snssdk.com",
]


async def get_or_fetch_book_reviews(
    *,
    platform: str,
    book_id: str,
    book_url: str,
    title: str,
    book_key: str,
    force_refresh: bool = False,
    offset: int = 0,
    page_size: int = 20,
    max_pages: int = 3,
    sort: str = "hot",
) -> Dict[str, Any]:
    """Fetch & cache paginated book-level reader reviews (Qidian forum/reviews & Fanqie UGC v1) via lightweight HTTP."""
    eff_offset = max(0, int(offset))
    eff_page_size = max(10, min(40, int(page_size)))
    eff_pages = max(1, min(5, int(max_pages)))
    eff_sort = "create_time" if str(sort).lower() in ("latest", "new", "time", "create_time") else "hot"

    if not force_refresh and eff_offset == 0:
        cached = load_persisted_book_reviews(book_key, limit=300)
        if cached:
            # Allow user to click "Load More" from cached state on supported platforms
            can_load_more = platform in ("fanqie", "qidian") and len(cached) < 200
            return _format_reviews_response(
                book_key,
                platform,
                cached,
                has_more=can_load_more,
                next_offset=len(cached),
            )

    bid = (book_id or "").strip()
    if not bid and book_url:
        m = re.search(r"/(?:book|page|info)/(\d+)", book_url)
        if m:
            bid = m.group(1)

    fetched: List[Dict[str, Any]] = []
    notice = ""
    remote_total = 0
    has_more_flag = False
    next_offset_val = eff_offset

    if platform == "qidian" and bid:
        target_ref = f"{_QD_BASE}/book/{bid}/"
        cookie_hdr = _get_cached_cookie(target_ref)
        csrf = _extract_csrf_token(cookie_hdr)
        hdrs: Dict[str, str] = {"Referer": target_ref, "Accept": "application/json, text/plain, */*"}
        if cookie_hdr:
            hdrs["Cookie"] = cookie_hdr
        start_page = (eff_offset // eff_page_size) + 1
        seen_ids = set()
        pages_to_pull = 1 if eff_offset > 0 else min(2, eff_pages)
        for p_idx in range(pages_to_pull):
            cur_page = start_page + p_idx
            urls = [
                f"{_QD_BASE}/ajax/bookForum/getThreadList?_csrfToken={csrf}&bookId={bid}&page={cur_page}&pageSize={eff_page_size}&sort={'time' if eff_sort == 'create_time' else 'hot'}",
                f"https://book.qidian.com/ajax/comment/index?_csrfToken={csrf}&bookId={bid}&page={cur_page}&pageSize={eff_page_size}",
            ]
            page_got = 0
            for u in urls:
                try:
                    resp = await sanitized_fetch(u, method="GET", extra_headers=hdrs)
                    if resp.get("status_code") == 200 and resp.get("body"):
                        r_tot, r_more = _extract_remote_review_total(resp["body"])
                        remote_total = max(remote_total, r_tot)
                        parsed = parse_qidian_book_reviews_json(resp["body"], limit=eff_page_size + 5)
                        if parsed:
                            for rv in parsed:
                                if rv["review_id"] not in seen_ids:
                                    seen_ids.add(rv["review_id"])
                                    fetched.append(rv)
                            page_got = len(parsed)
                            if r_more is not None:
                                has_more_flag = r_more
                            else:
                                has_more_flag = page_got >= eff_page_size
                            next_offset_val = cur_page * eff_page_size
                            break
                except RateLimitExceededError:
                    notice = "触发本地安全频控，稍后再试"
                    break
                except Exception as exc:
                    logger.debug("Qidian book review fetch skipped for %s: %s", u, exc)
            if page_got < eff_page_size or notice:
                if page_got < eff_page_size:
                    has_more_flag = False
                break
        if not fetched and not notice and eff_offset == 0:
            notice = "暂未拉取到起点书评（可能需先刷新一次起点榜单或原书页以更新会话）"

    elif platform == "fanqie" and bid:
        target_ref = f"{_FQ_BASE}/page/{bid}"
        cookie_hdr = _get_cached_cookie(target_ref)
        ugc_hdrs = {
            "Referer": target_ref,
            "Accept": "application/json, text/plain, */*",
            "Sec-Fetch-Dest": "empty",
            "Sec-Fetch-Mode": "cors",
            "Sec-Fetch-Site": "cross-site",
        }
        web_hdrs = {
            "Referer": target_ref,
            "Accept": "application/json, text/plain, */*",
        }
        if cookie_hdr:
            web_hdrs["Cookie"] = cookie_hdr
            ugc_hdrs["Cookie"] = cookie_hdr

        ugc_hosts = list(_FANQIE_REVIEW_UGC_HOSTS)
        merged_fq: List[Dict[str, Any]] = []
        seen_ids = set()
        score_summary_note = ""
        working_host = ""

        # Step 1: Probe working host at eff_offset
        for host in ugc_hosts:
            u = (
                f"{host}/reading/ugc/novel_comment/book/v1"
                f"?query_type=0&offset={eff_offset}&count={eff_page_size}&sort={eff_sort}"
                f"&need_hot_comment={'1' if eff_offset == 0 else '0'}&book_id={bid}&aid=1967"
            )
            try:
                use_hdrs = web_hdrs if host == _FQ_BASE else ugc_hdrs
                resp = await sanitized_fetch(u, method="GET", extra_headers=use_hdrs)
                if resp.get("status_code") == 200 and resp.get("body"):
                    body_txt = resp["body"]
                    r_tot, r_more = _extract_remote_review_total(body_txt)
                    remote_total = max(remote_total, r_tot)
                    parsed = parse_fanqie_book_reviews_payload(body_txt, limit=eff_page_size + 10)
                    if parsed:
                        working_host = host
                        for rv in parsed:
                            if rv["review_id"] not in seen_ids:
                                seen_ids.add(rv["review_id"])
                                merged_fq.append(rv)
                        next_offset_val = eff_offset + len(parsed)
                        has_more_flag = bool(r_more) if r_more is not None else (len(parsed) >= eff_page_size)
                        break
            except RateLimitExceededError:
                notice = "触发本地安全频控，稍后再试"
                break
            except Exception as exc:
                logger.debug("Fanqie review API skipped for %s: %s", u, exc)

        # Step 2: Pull additional pages from the SAME working host (initial load pulls up to 3 pages = ~60 reviews + latest complaints)
        if working_host and not notice:
            use_hdrs = web_hdrs if working_host == _FQ_BASE else ugc_hdrs
            extra_pages = (eff_pages - 1) if eff_offset == 0 else 1
            cur_off = next_offset_val
            for _ in range(extra_pages):
                if not has_more_flag:
                    break
                u_next = (
                    f"{working_host}/reading/ugc/novel_comment/book/v1"
                    f"?query_type=0&offset={cur_off}&count={eff_page_size}&sort={eff_sort}"
                    f"&need_hot_comment=0&book_id={bid}&aid=1967"
                )
                try:
                    resp_n = await sanitized_fetch(u_next, method="GET", extra_headers=use_hdrs)
                    if resp_n.get("status_code") == 200 and resp_n.get("body"):
                        r_tot, r_more = _extract_remote_review_total(resp_n["body"])
                        remote_total = max(remote_total, r_tot)
                        parsed_n = parse_fanqie_book_reviews_payload(resp_n["body"], limit=eff_page_size + 10)
                        added_here = 0
                        for rv in parsed_n:
                            if rv["review_id"] not in seen_ids:
                                seen_ids.add(rv["review_id"])
                                merged_fq.append(rv)
                                added_here += 1
                        cur_off += max(len(parsed_n), eff_page_size)
                        next_offset_val = cur_off
                        if added_here == 0 or (r_more is False) or len(parsed_n) < max(5, eff_page_size // 2):
                            has_more_flag = False
                            break
                        has_more_flag = True if r_more is None else bool(r_more)
                    else:
                        break
                except RateLimitExceededError:
                    break
                except Exception:
                    break

            # On initial hot load, also mix in 1 page of latest comments to capture fresh complaints/poison points
            if eff_offset == 0 and eff_sort == "hot":
                try:
                    u_latest = (
                        f"{working_host}/reading/ugc/novel_comment/book/v1"
                        f"?query_type=0&offset=0&count=20&sort=create_time&need_hot_comment=0&book_id={bid}&aid=1967"
                    )
                    resp_l = await sanitized_fetch(u_latest, method="GET", extra_headers=use_hdrs)
                    if resp_l.get("status_code") == 200 and resp_l.get("body"):
                        for rv in parse_fanqie_book_reviews_payload(resp_l["body"], limit=20):
                            if rv["review_id"] not in seen_ids:
                                seen_ids.add(rv["review_id"])
                                merged_fq.append(rv)
                except Exception:
                    pass

        if merged_fq:
            merged_fq.sort(key=lambda x: (-int(x.get("likes") or 0), -len(str(x.get("content") or ""))))
            fetched = merged_fq

        # Fallback: /book/v summary & detail SSR
        if not fetched and not notice and eff_offset == 0:
            for fallback_u in (
                f"https://novel.snssdk.com/reading/ugc/novel_comment/book/v?book_id={bid}&aid=1967",
                f"{_FQ_BASE}/api/reader/book/comment/list?book_id={bid}&offset=0&count=20&sort_type=0",
            ):
                try:
                    resp_fb = await sanitized_fetch(fallback_u, method="GET", extra_headers=ugc_hdrs)
                    if resp_fb.get("status_code") == 200 and resp_fb.get("body"):
                        btxt = resp_fb["body"]
                        parsed_fb = parse_fanqie_book_reviews_payload(btxt, limit=30)
                        if parsed_fb:
                            fetched = parsed_fb
                            break
                        if not score_summary_note and btxt.strip().startswith("{"):
                            try:
                                jobj = json.loads(btxt)
                                jdata = jobj.get("data") if isinstance(jobj.get("data"), dict) else {}
                                binfo = jdata.get("book_info") if isinstance(jdata.get("book_info"), dict) else {}
                                sc_str = str(binfo.get("score") or jdata.get("score") or "").strip()
                                ctx_str = str(jdata.get("context") or "").strip()
                                if sc_str or ctx_str:
                                    score_summary_note = f"番茄评分：{sc_str or '暂无'}（{ctx_str or '暂无公开书评正文'}）"
                            except Exception:
                                pass
                except Exception:
                    pass
        if not fetched and not notice and eff_offset == 0:
            try:
                page_resp = await sanitized_fetch(target_ref, method="GET", extra_headers=web_hdrs)
                if page_resp.get("status_code") == 200 and page_resp.get("body"):
                    fetched = parse_fanqie_book_reviews_payload("", raw_html=page_resp["body"], limit=30)
            except Exception as exc:
                logger.debug("Fanqie detail SSR reviews fallback skipped: %s", exc)
        if not fetched and not notice and eff_offset == 0:
            notice = (
                f"{score_summary_note}；当前暂无可拉取的公开文字书评。"
                if score_summary_note
                else "暂未拉取到番茄公开书评（部分新书书评不足或仅限 App 端展示，可点击「刷新」重试）"
            )
    else:
        notice = "当前平台暂不支持自动抓取书评"

    if fetched:
        _save_book_reviews(book_key, platform, fetched, replace_all=(force_refresh and eff_offset == 0))
        persisted = load_persisted_book_reviews(book_key, limit=400)
        return _format_reviews_response(
            book_key,
            platform,
            persisted,
            notice="",
            has_more=has_more_flag,
            next_offset=max(next_offset_val, len(persisted)),
            total_remote=remote_total,
        )

    existing = load_persisted_book_reviews(book_key, limit=400)
    return _format_reviews_response(
        book_key,
        platform,
        existing,
        notice=notice,
        has_more=False,
        next_offset=len(existing),
        total_remote=remote_total,
    )


def _save_chapter_paragraph_comments(
    book_key: str,
    chapter_num: int,
    chapter_id: str,
    rows: List[Dict[str, Any]],
    replace_chapter: bool = False,
) -> int:
    if not book_key or chapter_num <= 0 or not rows:
        return 0
    now = datetime.now().isoformat(timespec="seconds")
    saved = 0
    with db_session() as conn:
        if replace_chapter:
            conn.execute(
                "DELETE FROM chapter_paragraph_comments WHERE book_key = ? AND chapter_num = ?",
                (book_key, int(chapter_num)),
            )
        for r in rows:
            pidx = int(r.get("para_index", 0))
            seg_id = int(r.get("segment_id", pidx + 1 if pidx >= 0 else -1))
            cnt = int(r.get("comment_count") or 0)
            top_list = r.get("top_comments") or []
            top_json = json.dumps(top_list, ensure_ascii=False)
            sent = str(r.get("sentiment") or classify_paragraph_comments(top_list, cnt))
            conn.execute(
                """
                INSERT INTO chapter_paragraph_comments (
                    book_key, chapter_num, chapter_id, para_index, segment_id,
                    comment_count, top_comments_json, sentiment, updated_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(book_key, chapter_num, para_index) DO UPDATE SET
                    chapter_id = CASE WHEN excluded.chapter_id != '' THEN excluded.chapter_id ELSE chapter_paragraph_comments.chapter_id END,
                    segment_id = excluded.segment_id,
                    comment_count = CASE WHEN excluded.comment_count > 0 THEN excluded.comment_count ELSE chapter_paragraph_comments.comment_count END,
                    top_comments_json = CASE WHEN excluded.top_comments_json != '[]' THEN excluded.top_comments_json ELSE chapter_paragraph_comments.top_comments_json END,
                    sentiment = CASE WHEN excluded.top_comments_json != '[]' THEN excluded.sentiment ELSE chapter_paragraph_comments.sentiment END,
                    updated_at = excluded.updated_at
                """,
                (book_key, int(chapter_num), str(chapter_id or ""), pidx, seg_id, cnt, top_json, sent, now),
            )
            saved += 1
    return saved


def load_all_chapter_comments_map(book_key: str) -> Dict[int, List[Dict[str, Any]]]:
    """Load all persisted paragraph comments for a book grouped by chapter_num (for TXT+Reviews export)."""
    if not book_key:
        return {}
    with db_session() as conn:
        rows = conn.execute(
            """
            SELECT chapter_num, chapter_id, para_index, segment_id, comment_count, top_comments_json, sentiment, updated_at
            FROM chapter_paragraph_comments
            WHERE book_key = ?
            ORDER BY chapter_num ASC, para_index ASC
            """,
            (book_key,),
        ).fetchall()
    grouped: Dict[int, List[Dict[str, Any]]] = {}
    for r in rows:
        d = dict(r)
        try:
            parsed_c = json.loads(d.pop("top_comments_json", "[]") or "[]")
            d["top_comments"] = parsed_c if isinstance(parsed_c, list) else []
        except Exception:
            d["top_comments"] = []
        grouped.setdefault(int(d["chapter_num"]), []).append(d)
    return grouped


def load_persisted_chapter_comments(book_key: str, chapter_num: int) -> List[Dict[str, Any]]:
    if not book_key or chapter_num <= 0:
        return []
    with db_session() as conn:
        rows = conn.execute(
            """
            SELECT chapter_num, chapter_id, para_index, segment_id, comment_count, top_comments_json, sentiment, updated_at
            FROM chapter_paragraph_comments
            WHERE book_key = ? AND chapter_num = ?
            ORDER BY para_index ASC
            """,
            (book_key, int(chapter_num)),
        ).fetchall()
    out: List[Dict[str, Any]] = []
    for r in rows:
        d = dict(r)
        try:
            parsed_c = json.loads(d.pop("top_comments_json", "[]") or "[]")
            d["top_comments"] = parsed_c if isinstance(parsed_c, list) else []
        except Exception:
            d["top_comments"] = []
        out.append(d)
    return out


async def _fetch_qidian_segment_comments_http(
    book_id: str,
    chapter_id: str,
    segment_id: int,
    cookie_header: str,
    limit: int = 20,
    page: int = 1,
    page_size: int = 20,
    sort: str = "hot",
) -> Tuple[List[Dict[str, Any]], bool]:
    """Fetch paginated Qidian paragraph comments (hot/latest) -> (comments, has_more)."""
    csrf = _extract_csrf_token(cookie_header)
    ref = f"{_QD_BASE}/chapter/{book_id}/{chapter_id}/"
    hdrs: Dict[str, str] = {"Referer": ref, "Accept": "application/json, text/plain, */*"}
    if cookie_header:
        hdrs["Cookie"] = cookie_header
    eff_page = max(1, int(page))
    eff_size = max(10, min(50, int(page_size)))
    sort_val = "latest" if str(sort).lower() in ("latest", "new", "time") else "hot"
    sort_type = 2 if sort_val == "latest" else 1
    candidate_urls = [
        f"{_QD_BASE}/ajax/chapterReview/reviewList?_csrfToken={csrf}&bookId={book_id}&chapterId={chapter_id}&segmentId={segment_id}&type=2&page={eff_page}&pageSize={eff_size}&sort={sort_val}&sortType={sort_type}",
        f"https://read.qidian.com/ajax/chapterReview/reviewList?_csrfToken={csrf}&bookId={book_id}&chapterId={chapter_id}&segmentId={segment_id}&type=2&page={eff_page}&pageSize={eff_size}",
    ]
    for u in candidate_urls:
        try:
            resp = await sanitized_fetch(u, method="GET", extra_headers=hdrs)
            if resp.get("status_code") == 200 and resp.get("body"):
                raw_body = resp["body"]
                comments = parse_qidian_segment_comments_json(raw_body, limit=max(limit, eff_size))
                has_more = False
                try:
                    j = json.loads(raw_body)
                    d = j.get("data") if isinstance(j, dict) and isinstance(j.get("data"), dict) else {}
                    if d.get("isEnd") is not None:
                        has_more = not bool(d.get("isEnd"))
                    elif d.get("hasMore") is not None:
                        has_more = bool(d.get("hasMore"))
                    else:
                        total_cnt = int(d.get("total") or d.get("reviewNum") or 0)
                        has_more = (eff_page * eff_size < total_cnt) if total_cnt > 0 else (len(comments) >= eff_size)
                except Exception:
                    has_more = len(comments) >= eff_size
                if comments:
                    return comments, has_more
        except RateLimitExceededError:
            break
        except Exception as exc:
            logger.debug("Qidian segment comment fetch skipped (%s): %s", u, exc)
    return [], False


async def get_or_fetch_chapter_comments(
    *,
    platform: str,
    book_id: str,
    book_url: str,
    book_key: str,
    chapter_num: int,
    chapter_id: str = "",
    top_hot_paras: int = 5,
    force_refresh: bool = False,
) -> Dict[str, Any]:
    """Fetch & cache Qidian chapter paragraph comment summary + top hot paragraph comments (HTTP only)."""
    if platform == "fanqie":
        return {
            "book_key": book_key,
            "platform": platform,
            "chapter_num": chapter_num,
            "chapter_id": chapter_id,
            "supported": False,
            "total_comments": 0,
            "hot_paragraphs_count": 0,
            "notice": "番茄网页端未开放本章段评接口，已在书籍详情卡与拆书报告中提供全书热评/差评分析。",
            "paragraphs": [],
        }
    if platform != "qidian":
        return {
            "book_key": book_key,
            "platform": platform,
            "chapter_num": chapter_num,
            "chapter_id": chapter_id,
            "supported": False,
            "total_comments": 0,
            "hot_paragraphs_count": 0,
            "notice": "当前平台暂不支持章节段评抓取。",
            "paragraphs": [],
        }

    if not force_refresh:
        cached = load_persisted_chapter_comments(book_key, chapter_num)
        if cached:
            total_c = sum(int(x.get("comment_count") or 0) for x in cached)
            hot_c = sum(1 for x in cached if int(x.get("comment_count") or 0) >= 5 or bool(x.get("top_comments")))
            return {
                "book_key": book_key,
                "platform": platform,
                "chapter_num": chapter_num,
                "chapter_id": cached[0].get("chapter_id") or chapter_id,
                "supported": True,
                "total_comments": total_c,
                "hot_paragraphs_count": hot_c,
                "notice": "",
                "paragraphs": cached,
            }

    bid = (book_id or "").strip()
    if not bid and book_url:
        m = re.search(r"/book/(\d+)", book_url)
        if m:
            bid = m.group(1)

    cid = (chapter_id or "").strip()
    if not cid:
        with db_session() as conn:
            row = conn.execute(
                "SELECT chapter_id FROM deconstruct_chapters WHERE book_key = ? AND chapter_num = ? LIMIT 1",
                (book_key, int(chapter_num)),
            ).fetchone()
            if row and row["chapter_id"]:
                cid = str(row["chapter_id"]).strip()

    if not bid or not cid:
        return {
            "book_key": book_key,
            "platform": platform,
            "chapter_num": chapter_num,
            "chapter_id": cid,
            "supported": True,
            "total_comments": 0,
            "hot_paragraphs_count": 0,
            "notice": "缺少起点章节 ID，点击「重抓」同步目录后即可拉取本章说段评。",
            "paragraphs": [],
        }

    ref = f"{_QD_BASE}/chapter/{bid}/{cid}/"
    cookie_hdr = _get_cached_cookie(ref) or _get_cached_cookie(f"{_QD_BASE}/book/{bid}/")
    csrf = _extract_csrf_token(cookie_hdr)
    hdrs: Dict[str, str] = {"Referer": ref, "Accept": "application/json, text/plain, */*"}
    if cookie_hdr:
        hdrs["Cookie"] = cookie_hdr

    summary_map: Dict[int, int] = {}
    summary_urls = [
        f"{_QD_BASE}/ajax/chapterReview/reviewSummary?_csrfToken={csrf}&bookId={bid}&chapterId={cid}",
        f"https://read.qidian.com/ajax/chapterReview/reviewSummary?_csrfToken={csrf}&bookId={bid}&chapterId={cid}",
    ]
    for su in summary_urls:
        try:
            resp = await sanitized_fetch(su, method="GET", extra_headers=hdrs)
            if resp.get("status_code") == 200 and resp.get("body"):
                summary_map = parse_qidian_review_summary_json(resp["body"])
                if summary_map:
                    break
        except RateLimitExceededError:
            break
        except Exception as exc:
            logger.debug("Qidian reviewSummary skipped (%s): %s", su, exc)

    if not summary_map:
        return {
            "book_key": book_key,
            "platform": platform,
            "chapter_num": chapter_num,
            "chapter_id": cid,
            "supported": True,
            "total_comments": 0,
            "hot_paragraphs_count": 0,
            "notice": "本章暂无公开段评数据或会话未就绪。",
            "paragraphs": [],
        }

    # Fetch top comments ONLY for the top K hottest paragraphs to keep latency minimal
    ranked_segs = sorted(summary_map.items(), key=lambda kv: (-kv[1], kv[0]))
    hot_segs = [sid for sid, cnt in ranked_segs if cnt >= 2][: max(1, int(top_hot_paras))]
    sem = asyncio.Semaphore(3)

    async def _fetch_seg(sid: int) -> Tuple[int, List[Dict[str, Any]]]:
        async with sem:
            comments, _has_more = await _fetch_qidian_segment_comments_http(
                bid, cid, sid, cookie_hdr, limit=15, page=1, page_size=20, sort="hot"
            )
            return sid, comments

    fetched_seg_map: Dict[int, List[Dict[str, Any]]] = {}
    if hot_segs:
        seg_results = await asyncio.gather(*(_fetch_seg(sid) for sid in hot_segs), return_exceptions=True)
        for item in seg_results:
            if isinstance(item, tuple):
                fetched_seg_map[item[0]] = item[1]

    to_save: List[Dict[str, Any]] = []
    for sid, cnt in sorted(summary_map.items()):
        pidx = -1 if sid == -1 else max(0, sid - 1)
        top_c = fetched_seg_map.get(sid, [])
        sent = classify_paragraph_comments(top_c, cnt)
        to_save.append(
            {
                "para_index": pidx,
                "segment_id": sid,
                "comment_count": cnt,
                "top_comments": top_c,
                "sentiment": sent,
            }
        )

    _save_chapter_paragraph_comments(book_key, chapter_num, cid, to_save, replace_chapter=force_refresh)
    persisted = load_persisted_chapter_comments(book_key, chapter_num)
    total_c = sum(int(x.get("comment_count") or 0) for x in persisted)
    hot_c = sum(1 for x in persisted if int(x.get("comment_count") or 0) >= 5 or bool(x.get("top_comments")))
    return {
        "book_key": book_key,
        "platform": platform,
        "chapter_num": chapter_num,
        "chapter_id": cid,
        "supported": True,
        "total_comments": total_c,
        "hot_paragraphs_count": hot_c,
        "notice": "",
        "paragraphs": persisted,
    }


async def get_or_fetch_single_paragraph_comments(
    *,
    platform: str,
    book_id: str,
    book_url: str,
    book_key: str,
    chapter_num: int,
    para_index: int,
    segment_id: int = 0,
    chapter_id: str = "",
    page: int = 1,
    page_size: int = 20,
    sort: str = "hot",
    force_refresh: bool = False,
) -> Dict[str, Any]:
    """On-demand paginated fetch of comments for a single paragraph (supports hot/latest & load more)."""
    eff_page = max(1, int(page))
    eff_size = max(10, min(50, int(page_size)))
    eff_sort = "latest" if str(sort).lower() in ("latest", "new", "time") else "hot"
    if platform != "qidian":
        return {
            "para_index": para_index,
            "segment_id": segment_id,
            "comment_count": 0,
            "sentiment": "neutral",
            "top_comments": [],
            "page": eff_page,
            "sort": eff_sort,
            "has_more": False,
        }

    existing_rows = load_persisted_chapter_comments(book_key, chapter_num)
    matched = next((r for r in existing_rows if int(r["para_index"]) == int(para_index)), None)
    existing_cnt = int(matched.get("comment_count") or 0) if matched else 0
    existing_list = list(matched.get("top_comments") or []) if matched else []

    # Return cached page-1 hot list directly ONLY when it already has enough items (or covers all comments)
    if (
        eff_page == 1
        and eff_sort == "hot"
        and not force_refresh
        and matched
        and existing_list
        and (len(existing_list) >= min(eff_size, max(1, existing_cnt)) or len(existing_list) >= 15)
    ):
        return {
            **matched,
            "page": 1,
            "sort": "hot",
            "has_more": existing_cnt > len(existing_list),
        }

    bid = (book_id or "").strip()
    if not bid and book_url:
        m = re.search(r"/book/(\d+)", book_url)
        if m:
            bid = m.group(1)

    cid = (chapter_id or (matched.get("chapter_id") if matched else "") or "").strip()
    if not cid:
        with db_session() as conn:
            row = conn.execute(
                "SELECT chapter_id FROM deconstruct_chapters WHERE book_key = ? AND chapter_num = ? LIMIT 1",
                (book_key, int(chapter_num)),
            ).fetchone()
            if row and row["chapter_id"]:
                cid = str(row["chapter_id"]).strip()

    eff_seg = int(segment_id) if segment_id != 0 else (int(matched["segment_id"]) if matched else (para_index + 1 if para_index >= 0 else -1))
    if not bid or not cid:
        base = matched or {"para_index": para_index, "segment_id": eff_seg, "comment_count": 0, "sentiment": "neutral", "top_comments": []}
        return {**base, "page": eff_page, "sort": eff_sort, "has_more": False}

    ref = f"{_QD_BASE}/chapter/{bid}/{cid}/"
    cookie_hdr = _get_cached_cookie(ref) or _get_cached_cookie(f"{_QD_BASE}/book/{bid}/")
    comments, api_has_more = await _fetch_qidian_segment_comments_http(
        bid,
        cid,
        eff_seg,
        cookie_hdr,
        limit=eff_size,
        page=eff_page,
        page_size=eff_size,
        sort=eff_sort,
    )
    cnt = max(existing_cnt, len(comments))

    # Persist merged hot comments up to 60 entries in SQLite for fast subsequent opens
    merged_to_store = existing_list
    if eff_sort == "hot" and comments:
        seen_c = set()
        merged: List[Dict[str, Any]] = []
        src_order = comments if (eff_page == 1 and force_refresh) else (existing_list + comments)
        for cm in src_order:
            key_sig = str(cm.get("id") or cm.get("content", "")[:40])
            if key_sig not in seen_c:
                seen_c.add(key_sig)
                merged.append(cm)
        merged.sort(key=lambda x: (-int(x.get("likes") or 0), -len(str(x.get("content") or ""))))
        merged_to_store = merged[:60]

    sent = classify_paragraph_comments(merged_to_store if merged_to_store else comments, cnt)
    if (eff_sort == "hot" and comments) or matched:
        _save_chapter_paragraph_comments(
            book_key,
            chapter_num,
            cid,
            [
                {
                    "para_index": para_index,
                    "segment_id": eff_seg,
                    "comment_count": cnt,
                    "top_comments": merged_to_store if merged_to_store else comments,
                    "sentiment": sent,
                }
            ],
            replace_chapter=False,
        )

    returned_list = comments if comments else (existing_list if eff_page == 1 else [])
    has_more = bool(api_has_more) and len(returned_list) > 0
    if not has_more and cnt > 0 and eff_page * eff_size < cnt and len(returned_list) >= eff_size:
        has_more = True
    return {
        "para_index": para_index,
        "segment_id": eff_seg,
        "comment_count": cnt,
        "top_comments": returned_list,
        "sentiment": sent,
        "page": eff_page,
        "sort": eff_sort,
        "has_more": has_more,
    }


def score_chapter_reader_heat(book_key: str, chapter_nums: Optional[List[int]] = None) -> Dict[int, int]:
    """Return {chapter_num: total_paragraph_comment_count} for weighting exemplar chapter selection."""
    if not book_key:
        return {}
    with db_session() as conn:
        if chapter_nums:
            placeholders = ",".join("?" for _ in chapter_nums)
            rows = conn.execute(
                f"""
                SELECT chapter_num, SUM(comment_count) AS total_heat
                FROM chapter_paragraph_comments
                WHERE book_key = ? AND chapter_num IN ({placeholders})
                GROUP BY chapter_num
                """,
                [book_key, *[int(x) for x in chapter_nums]],
            ).fetchall()
        else:
            rows = conn.execute(
                """
                SELECT chapter_num, SUM(comment_count) AS total_heat
                FROM chapter_paragraph_comments
                WHERE book_key = ?
                GROUP BY chapter_num
                """,
                (book_key,),
            ).fetchall()
    return {int(r["chapter_num"]): int(r["total_heat"] or 0) for r in rows}


def annotate_exemplar_with_reader_heat(
    book_key: str,
    chapter_num: int,
    excerpt: str,
    chapter_content: str,
) -> Tuple[int, str, bool]:
    """Compute (reader_heat, reader_verdict, is_plot_hole) for an extracted exemplar based on paragraph comments."""
    if not book_key or chapter_num <= 0 or not excerpt:
        return 0, "", False
    para_rows = load_persisted_chapter_comments(book_key, chapter_num)
    if not para_rows:
        return 0, "", False

    paras = [p.strip() for p in re.split(r"\n+", chapter_content or "") if p.strip()]
    norm_ex = re.sub(r"\s+", "", excerpt)
    matched_rows: List[Dict[str, Any]] = []
    for pr in para_rows:
        pidx = int(pr["para_index"])
        if 0 <= pidx < len(paras):
            norm_p = re.sub(r"\s+", "", paras[pidx])
            if len(norm_p) >= 8 and (norm_p[:24] in norm_ex or norm_ex[:24] in norm_p or norm_p[-20:] in norm_ex):
                matched_rows.append(pr)

    if not matched_rows:
        return 0, "", False

    matched_rows.sort(key=lambda x: -int(x.get("comment_count") or 0))
    peak = matched_rows[0]
    total_heat = sum(int(x.get("comment_count") or 0) for x in matched_rows)
    peak_sent = str(peak.get("sentiment") or "neutral")
    top_c = peak.get("top_comments") or []
    quote = str(top_c[0].get("content") or "")[:36] if top_c else ""

    if peak_sent == "plot_hole":
        verdict = f"读者吐槽雷区 · {total_heat}条段评" + (f"「{quote}」" if quote else "")
        return -total_heat, verdict[:120], True
    if peak_sent == "controversy":
        verdict = f"读者争议焦点 · {total_heat}条段评" + (f"「{quote}」" if quote else "")
        return max(1, total_heat // 2), verdict[:120], False

    verdict = f"读者实测高光 · {total_heat}条段评" + (f"「{quote}」" if quote else "")
    return total_heat, verdict[:120], False


def build_reader_feedback_digest_for_deconstruct(
    *,
    chapters: List[Dict[str, Any]],
    book_reviews_payload: Optional[Dict[str, Any]],
    para_comments_by_ch: Dict[int, List[Dict[str, Any]]],
) -> Tuple[str, Dict[str, int]]:
    """Build a compact high-signal reader feedback digest for the LLM deconstruction prompt & return stats."""
    lines: List[str] = []
    reviews = (book_reviews_payload or {}).get("reviews") or []
    top_pos = (book_reviews_payload or {}).get("top_positive") or []
    top_neg = (book_reviews_payload or {}).get("top_negative") or []

    if reviews:
        avg_r = (book_reviews_payload or {}).get("avg_rating") or 0
        rating_hint = f"，样本均分 {avg_r}" if avg_r else ""
        lines.append(
            f"【全书读者书评抽样（共 {len(reviews)} 条：好评 {len(top_pos)} / 吐槽差评 {len(top_neg)}{rating_hint}）】"
        )
        if top_pos:
            lines.append("▸ 读者点赞焦点：")
            for rv in top_pos[:4]:
                lines.append(f"  - [赞{rv.get('likes', 0)}] {str(rv.get('content', ''))[:110]}")
        if top_neg:
            lines.append("▸ 读者差评/毒点吐槽（重点复盘避坑）：")
            for rv in top_neg[:4]:
                lines.append(f"  - [赞{rv.get('likes', 0)}] {str(rv.get('content', ''))[:110]}")

    ch_map = {int(c["chapter_num"]): c for c in chapters}
    total_para_comments = 0
    hot_paras_count = 0
    para_lines: List[str] = []

    for ch_num in sorted(para_comments_by_ch.keys()):
        p_rows = para_comments_by_ch[ch_num]
        if not p_rows:
            continue
        total_para_comments += sum(int(x.get("comment_count") or 0) for x in p_rows)
        hot_rows = sorted(
            [x for x in p_rows if int(x.get("comment_count") or 0) >= 2],
            key=lambda x: -int(x.get("comment_count") or 0),
        )[:3]
        if not hot_rows:
            continue
        hot_paras_count += len(hot_rows)
        ch_obj = ch_map.get(ch_num) or {}
        paras = [p.strip() for p in re.split(r"\n+", str(ch_obj.get("content") or "")) if p.strip()]
        for hr in hot_rows:
            pidx = int(hr["para_index"])
            excerpt_hint = paras[pidx][:48] if 0 <= pidx < len(paras) else "章末评论"
            sent = str(hr.get("sentiment") or "neutral")
            tag_lbl = "高光热赞" if sent == "highlight" else "逻辑/毒点吐槽" if sent == "plot_hole" else "争议热议" if sent == "controversy" else "热议"
            top_c = hr.get("top_comments") or []
            c_snip = " / ".join(str(c.get("content") or "")[:45] for c in top_c[:2])
            para_lines.append(
                f"  - 第{ch_num}章第{pidx + 1}段[{tag_lbl}·{hr.get('comment_count', 0)}评]「{excerpt_hint}…」→ 读者：{c_snip or '（高热度段落）'}"
            )

    if para_lines:
        lines.append(f"【章节段落「本章说」热点定位（累计 {total_para_comments} 条段评）】")
        lines.extend(para_lines[:14])

    stats = {
        "reviews_count": len(reviews),
        "positive_count": len(top_pos),
        "negative_count": len(top_neg),
        "hot_paragraphs_count": hot_paras_count,
        "total_para_comments": total_para_comments,
    }
    return "\n".join(lines), stats
