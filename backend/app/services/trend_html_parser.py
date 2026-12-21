"""HTML / SSR / TOC / prose extraction & cleaning parsers for Qidian and Fanqie."""

import json
import logging
import re
from datetime import datetime
from typing import Any, Dict, List, Optional, Tuple

from bs4 import BeautifulSoup

from .fanqie_font_decoder import decode_fanqie_checked, detect_fanqie_font_id
from .rank_crawler_service import PUA_PATTERN, _FQ_BASE, _QD_BASE

logger = logging.getLogger(__name__)

_FQ_UNKNOWN_PUA_WARN_THRESHOLD = 0.15


def _decode_fq_checked(
    text: str,
    *,
    html: str = "",
    font_id: str = "",
    context: str = "rank",
) -> str:
    """Decode Fanqie PUA text with quality gate + cached dynamic font fallback."""
    return decode_fanqie_checked(
        text,
        html=html,
        font_id=font_id,
        context=context,
        warn_threshold=_FQ_UNKNOWN_PUA_WARN_THRESHOLD,
        strip=False,
        logger_obj=logger,
    )


_TOC_SKIP_TITLE_HINTS = (
    "最近更新",
    "最新更新",
    "最新章节",
    "开始阅读",
    "立即阅读",
    "继续阅读",
    "免费试读",
    "加入书架",
    "查看目录",
    "全部目录",
)

_TOC_SKIP_ANCESTOR_CLASSES = (
    "info-last",
    "page-header",
    "book-header",
    "book-info",
    "header-info",
    "book-detail-info",
    "update",
    "btn-wrap",
)

_PROSE_NOISE_CLASS_TOKENS = (
    "reader-header",
    "reader-subtitle",
    "reader-info",
    "reader-btn",
    "reader-nav",
    "reader-footer",
    "reader-toolbar",
    "reader-title",
    "chapter-header",
    "chapter-title",
    "chapter-info",
    "chapter-nav",
    "chapter-btn",
    "chapter-footer",
    "pic-desc",
    "img-desc",
    "image-desc",
    "img-caption",
    "pic-caption",
    "figcaption",
    "caption",
    "blk-img",
    "image-wrap",
    "img-wrap",
    "pic-wrap",
    "author-say",
    "author-words",
    "review-count",
    "paragraph-comment",
    "comment-btn",
    "copyright",
    "download",
    "qrcode",
    "paywall",
    "vip-limit",
    "guide-box",
    "app-guide",
    "muye-reader-btn",
    "muye-reader-subtitle",
)

_NAV_ANCHOR_TEXTS = {
    "上一章",
    "下一章",
    "目录",
    "书架",
    "加入书架",
    "返回书页",
    "返回目录",
    "报错",
    "举报",
    "投推荐票",
    "打赏",
    "投票",
    "书签",
    "下载",
    "打开app",
    "下载app",
}

_TRAILING_NOISE_LINE_RE = re.compile(
    r"^(?:上一章|下一章|上一页|下一页|目录|返回目录|返回书页|书架|加入书架|书签|报错|举报|投票|打赏|投推荐票|投月票|"
    r"本章完|（本章完）|\(本章完\)|下载番茄.*|打开番茄.*|请下载.*|扫码.*|关注.*|小提示[:：].*|喜欢.*请收藏.*)$"
)

_LEADING_META_LINE_RE = re.compile(
    r"^(?:本章字数[:：]?.*|字数[:：]?\s*\d+.*|更新时间[:：]?.*|发布时间[:：]?.*|作者[:：].*|"
    r"\d{2,5}|字|\d{2,4}[-/年]\d{1,2}(?:[-/月]\d{1,2}日?)?(?:\s+\d{1,2}:\d{2}(?::\d{2})?)?)$"
)

_PAYWALL_STUB_HINTS = (
    "请下载番茄小说",
    "下载番茄小说app",
    "打开番茄小说app阅读",
    "下载app阅读完整内容",
    "本章节为vip章节",
    "vip章节，请订阅",
    "订阅后继续阅读",
    "请登录后阅读",
    "前往app阅读后续",
)

_RELATED_VOLUME_HINTS = (
    "作品相关",
    "相关说明",
    "作者感言",
    "设定集",
    "请假",
    "公告",
    "通知",
    "致谢",
    "感谢",
    "番外",
)


def _has_skip_toc_ancestor(tag: Any) -> bool:
    cur = tag.parent
    depth = 0
    while cur is not None and depth < 5:
        cls_val = cur.get("class") if hasattr(cur, "get") else None
        if cls_val:
            joined = " ".join(cls_val).lower() if isinstance(cls_val, (list, tuple)) else str(cls_val).lower()
            if any(tok in joined for tok in _TOC_SKIP_ANCESTOR_CLASSES):
                return True
        cur = getattr(cur, "parent", None)
        depth += 1
    return False


def _is_valid_toc_title(title: str) -> bool:
    t = (title or "").strip()
    if not t or len(t) > 90:
        return False
    return not any(h in t for h in _TOC_SKIP_TITLE_HINTS)


def _is_related_volume(vol_name: str) -> bool:
    vn = (vol_name or "").strip()
    return bool(vn) and any(h in vn for h in _RELATED_VOLUME_HINTS)


def _clean_qidian_volume_name(raw_name: str) -> str:
    vn = re.sub(r"\s+", " ", (raw_name or "")).strip()
    if not vn:
        return ""
    vn = re.sub(r"\s*[·•]\s*共\s*\d+\s*章.*$", "", vn).strip()
    vn = re.sub(r"\s+(?:免费|VIP|付费)\s*$", "", vn, flags=re.IGNORECASE).strip()
    return vn


def _is_qidian_vip_volume_text(raw_vname: str, header_html: str = "") -> bool:
    upper = (raw_vname or "").upper()
    low_head = (header_html or "").lower()
    return (
        "VIP" in upper
        or "付费" in (raw_vname or "")
        or "订阅本卷" in (raw_vname or "")
        or "订阅全部" in (raw_vname or "")
        or 'class="vip"' in low_head
        or "class='vip'" in low_head
        or "vip-tag" in low_head
        or "vip-flag" in low_head
        or "volume-vip" in low_head
        or "sub-btn" in low_head
        or "chapter-locked" in low_head
        or "订阅本卷" in low_head
    )


def _is_qidian_locked_anchor(a_node: Any) -> bool:
    nodes = [a_node]
    parent_li = a_node.find_parent("li") if hasattr(a_node, "find_parent") else None
    if parent_li is not None:
        nodes.append(parent_li)
    for node in nodes:
        if node is None:
            continue
        for attr_k in ("data-isvip", "data-vip"):
            if str(node.get(attr_k) or "").strip().lower() in ("1", "true"):
                return True
        raw_html = str(node).lower()
        if any(
            tok in raw_html
            for tok in (
                "chapter-locked",
                "icon-lock",
                "icon-vip",
                "vip-lock",
                "locked-icon",
                "is-vip",
            )
        ):
            return True
    return False


def _extract_qidian_toc_entries_from_ssr(
    raw_html: str,
    book_id: str,
    max_count: int = 500,
) -> List[Dict[str, Any]]:
    """Extract ordered free/public chapter entries (with volume name & related flag) from Qidian Vite SSR JSON."""
    if not raw_html:
        return []
    candidates: List[str] = []
    for pat in (
        r'<script[^>]+id=["\']vite-plugin-ssr_pageContext["\'][^>]*>([\s\S]*?)</script>',
        r'<script[^>]+id=["\']__NEXT_DATA__["\'][^>]*>([\s\S]*?)</script>',
    ):
        m = re.search(pat, raw_html, re.IGNORECASE)
        if m:
            candidates.append(m.group(1).strip())

    entries: List[Dict[str, Any]] = []
    seen = set()
    scan_cap = max(max_count, 500)
    for raw_json in candidates:
        try:
            obj = json.loads(raw_json)
        except Exception:
            continue
        stack: List[Any] = [obj]
        inferred_bid = book_id
        while stack and len(entries) < scan_cap:
            cur = stack.pop()
            if isinstance(cur, dict):
                if not inferred_bid and cur.get("bookId"):
                    inferred_bid = str(cur.get("bookId"))
                vs = cur.get("vs")
                if isinstance(vs, list) and vs:
                    for vol in vs:
                        if not isinstance(vol, dict):
                            continue
                        raw_vname = str(vol.get("vN") or vol.get("volumeName") or "").strip()
                        if (
                            vol.get("vS") in (1, "1", True)
                            or vol.get("isVip") in (1, "1", True)
                            or _is_qidian_vip_volume_text(raw_vname)
                        ):
                            continue
                        vname = _clean_qidian_volume_name(raw_vname)
                        is_rel = _is_related_volume(raw_vname) or _is_related_volume(vname)
                        cs = vol.get("cs")
                        if not isinstance(cs, list):
                            continue
                        for ch in cs:
                            if not isinstance(ch, dict):
                                continue
                            if (
                                ch.get("sS") in (0, "0", False)
                                or ch.get("isVip") in (1, "1", True)
                                or ch.get("fS") in (1, "1", True)
                                or ch.get("vipStatus") in (1, "1", True)
                            ):
                                continue
                            cid = str(ch.get("id") or ch.get("chapterId") or "").strip()
                            cname = str(ch.get("cN") or ch.get("chapterName") or "").strip()
                            if not cid or not cname or not _is_valid_toc_title(cname):
                                continue
                            if inferred_bid:
                                full_url = f"{_QD_BASE}/chapter/{inferred_bid}/{cid}/"
                            else:
                                c_url = str(ch.get("cU") or "").strip()
                                full_url = f"{_QD_BASE}/chapter/{c_url}" if c_url else ""
                            try:
                                ch_wc = max(0, int(float(str(ch.get("cnt") or ch.get("wordsCount") or ch.get("wordCount") or 0))))
                            except Exception:
                                ch_wc = 0
                            pub_raw = str(ch.get("uT") or ch.get("updateTime") or ch.get("createTime") or "").strip()
                            if full_url and full_url not in seen:
                                seen.add(full_url)
                                entries.append(
                                    {
                                        "title": cname,
                                        "url": full_url,
                                        "chapter_id": cid,
                                        "volume": vname,
                                        "is_related": is_rel,
                                        "word_count": ch_wc,
                                        "publish_time": pub_raw[:24],
                                    }
                                )
                            if len(entries) >= scan_cap:
                                break
                        if len(entries) >= scan_cap:
                            break
                for v in cur.values():
                    if isinstance(v, (dict, list)):
                        stack.append(v)
            elif isinstance(cur, list):
                for v in reversed(cur):
                    if isinstance(v, (dict, list)):
                        stack.append(v)
        if entries:
            break
    return entries[:scan_cap]


def _extract_qidian_toc_from_ssr(raw_html: str, book_id: str, chapter_count: int) -> List[Tuple[str, str]]:
    entries = _extract_qidian_toc_entries_from_ssr(raw_html, book_id=book_id, max_count=max(chapter_count, 500))
    story = [e for e in entries if not e.get("is_related")]
    ordered = story if story else entries
    return [(e["title"], e["url"]) for e in ordered[:chapter_count]]


def _extract_fanqie_toc_entries_from_ssr(
    raw_html: str,
    fq_font: str,
    max_count: int = 500,
) -> List[Dict[str, Any]]:
    """Extract Fanqie TOC entries with volume & related-volume flags from __INITIAL_STATE__ SSR JSON."""
    if not raw_html or "__INITIAL_STATE__" not in raw_html:
        return []
    m = re.search(r"window\.__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>", raw_html)
    if not m:
        return []
    try:
        st_obj = json.loads(m.group(1))
    except Exception:
        return []

    entries: List[Dict[str, Any]] = []
    seen = set()
    stack: List[Any] = [st_obj]
    while stack and len(entries) < max_count:
        cur = stack.pop()
        if isinstance(cur, dict):
            vols = cur.get("chapterListWithVolume")
            if isinstance(vols, list) and vols:
                for v_idx, vol in enumerate(vols):
                    vname = ""
                    if isinstance(vol, dict):
                        vname = _decode_fq_checked(
                            str(vol.get("volumeName") or vol.get("title") or ""),
                            html=raw_html,
                            font_id=fq_font,
                            context="detail",
                        ).strip()
                    items = vol if isinstance(vol, list) else (vol.get("chapters") if isinstance(vol, dict) else None)
                    if not isinstance(items, list):
                        continue
                    is_rel = _is_related_volume(vname)
                    for ch in items:
                        if not isinstance(ch, dict):
                            continue
                        iid = str(ch.get("itemId") or ch.get("item_id") or "").strip()
                        title = _decode_fq_checked(
                            str(ch.get("title") or "").strip(), html=raw_html, font_id=fq_font, context="detail"
                        ).strip()
                        if not iid or not _is_valid_toc_title(title):
                            continue
                        try:
                            ch_wc = max(
                                0,
                                int(
                                    float(
                                        str(
                                            ch.get("wordCount")
                                            or ch.get("word_number")
                                            or ch.get("wordsCount")
                                            or ch.get("chapterWordNumber")
                                            or 0
                                        )
                                    )
                                ),
                            )
                        except Exception:
                            ch_wc = 0
                        raw_pt = ch.get("firstPassTime") or ch.get("first_pass_time") or ch.get("createTime") or ""
                        pub_str = ""
                        if raw_pt not in ("", None, 0, "0"):
                            try:
                                ts_v = int(float(str(raw_pt).strip()))
                                if ts_v > 10**12:
                                    ts_v //= 1000
                                if ts_v >= 1_000_000_000:
                                    pub_str = datetime.fromtimestamp(ts_v).strftime("%Y-%m-%d %H:%M")
                                else:
                                    pub_str = str(raw_pt).strip()[:24]
                            except Exception:
                                pub_str = str(raw_pt).strip()[:24]
                        full_url = f"{_FQ_BASE}/reader/{iid}"
                        if full_url not in seen:
                            seen.add(full_url)
                            entries.append(
                                {
                                    "title": title,
                                    "url": full_url,
                                    "chapter_id": iid,
                                    "volume": vname or f"第{v_idx + 1}卷",
                                    "is_related": is_rel,
                                    "word_count": ch_wc,
                                    "publish_time": pub_str,
                                }
                            )
                        if len(entries) >= max_count:
                            break
                    if len(entries) >= max_count:
                        break
            for v in cur.values():
                if isinstance(v, (dict, list)):
                    stack.append(v)
        elif isinstance(cur, list):
            for v in reversed(cur):
                if isinstance(v, (dict, list)):
                    stack.append(v)
    return entries[:max_count]


def _extract_fanqie_toc_from_ssr(raw_html: str, chapter_count: int, fq_font: str) -> List[Tuple[str, str]]:
    entries = _extract_fanqie_toc_entries_from_ssr(raw_html, fq_font=fq_font, max_count=max(chapter_count, 500))
    story = [e for e in entries if not e.get("is_related")]
    ordered = story if story else entries
    return [(e["title"], e["url"]) for e in ordered[:chapter_count]]


def _extract_toc_entries(
    soup: BeautifulSoup,
    platform: str,
    max_count: int = 500,
    raw_html: str = "",
    book_id: str = "",
    prioritize_story: bool = True,
) -> List[Dict[str, Any]]:
    entries: List[Dict[str, Any]] = []
    seen_urls = set()
    fq_font = detect_fanqie_font_id(raw_html, context="detail") if platform == "fanqie" else ""

    scan_cap = max(max_count, 500) if prioritize_story else max_count

    if platform == "qidian":
        entries = _extract_qidian_toc_entries_from_ssr(raw_html, book_id=book_id, max_count=scan_cap)
        if not entries:
            catalog_root = soup.select_one("#allCatalog, #j-catalogWrap, .catalog-content-wrap, .catalog-all") or soup
            vol_wraps = catalog_root.select(".catalog-volume, .volume-wrap, .volume, [class*='catalog-volume']")
            for vw in vol_wraps:
                vh = vw.select_one("label, h3, h2, .volume-name, [class*='volume-title']")
                raw_vname = vh.get_text(" ", strip=True) if vh else ""
                header_html = str(vh) if vh else str(vw)[:600]
                if _is_qidian_vip_volume_text(raw_vname, header_html) or vw.select_one(
                    ".vip, .vip-tag, [class*='vip-icon'], [class*='sub-btn']"
                ):
                    continue
                vname = _clean_qidian_volume_name(raw_vname)
                is_rel = _is_related_volume(raw_vname) or _is_related_volume(vname)
                for a in vw.select("a[href*='/chapter/']"):
                    if _is_qidian_locked_anchor(a):
                        continue
                    href = str(a.get("href") or "").strip()
                    title = a.get_text(" ", strip=True)
                    if not href or not _is_valid_toc_title(title):
                        continue
                    full_url = ("https:" + href) if href.startswith("//") else ((_QD_BASE + href) if href.startswith("/") else href)
                    if full_url not in seen_urls:
                        seen_urls.add(full_url)
                        m_cid = re.search(r"/chapter/\d+/(\d+)", full_url)
                        entries.append(
                            {
                                "title": title,
                                "url": full_url,
                                "chapter_id": m_cid.group(1) if m_cid else "",
                                "volume": vname,
                                "is_related": is_rel,
                            }
                        )
                    if len(entries) >= scan_cap:
                        break
                if len(entries) >= scan_cap:
                    break
            if not entries and not vol_wraps:
                low_catalog = str(catalog_root).lower()
                has_vip_markers = any(
                    tok in low_catalog for tok in ("订阅本卷", "vip-tag", "volume-vip", "chapter-locked", "icon-lock")
                )
                dir_anchors = catalog_root.select(
                    "#allCatalog a[href*='/chapter/'], #j-catalogWrap a[href*='/chapter/'], .catalog-content-wrap a[href*='/chapter/'], "
                    ".catalog-all a[href*='/chapter/'], .chapter-item a[href*='/chapter/'], li.chapter-li a[href*='/chapter/']"
                )
                cand_anchors = dir_anchors if dir_anchors else ([] if has_vip_markers else catalog_root.select("a[href*='/chapter/']"))
                for a in cand_anchors:
                    if not dir_anchors and _has_skip_toc_ancestor(a):
                        continue
                    if _is_qidian_locked_anchor(a):
                        continue
                    href = str(a.get("href") or "").strip()
                    title = a.get_text(" ", strip=True)
                    if not href or not _is_valid_toc_title(title):
                        continue
                    full_url = ("https:" + href) if href.startswith("//") else ((_QD_BASE + href) if href.startswith("/") else href)
                    if full_url not in seen_urls:
                        seen_urls.add(full_url)
                        m_cid = re.search(r"/chapter/\d+/(\d+)", full_url)
                        entries.append(
                            {
                                "title": title,
                                "url": full_url,
                                "chapter_id": m_cid.group(1) if m_cid else "",
                                "volume": "",
                                "is_related": False,
                            }
                        )
                    if len(entries) >= scan_cap:
                        break

    elif platform == "fanqie":
        entries = _extract_fanqie_toc_entries_from_ssr(raw_html, fq_font=fq_font, max_count=max_count)
        if not entries:
            dir_anchors = soup.select(
                ".page-directory-content a[href*='/reader/'], .chapter-item a[href*='/reader/'], "
                "a.chapter-item-title[href*='/reader/'], [class*='directory'] a[href*='/reader/'], "
                "[class*='chapter-list'] a[href*='/reader/']"
            )
            for a in (dir_anchors if dir_anchors else soup.select("a[href*='/reader/']")):
                if _has_skip_toc_ancestor(a):
                    continue
                href = str(a.get("href") or "").strip()
                title = _decode_fq_checked(a.get_text(" ", strip=True), html=raw_html, font_id=fq_font, context="detail").strip()
                if not href or not _is_valid_toc_title(title):
                    continue
                full_url = (_FQ_BASE + href) if href.startswith("/") else href
                if full_url not in seen_urls:
                    seen_urls.add(full_url)
                    entries.append({"title": title, "url": full_url, "volume": "", "is_related": False})
                if len(entries) >= max_count:
                    break

    if prioritize_story and entries:
        story = [e for e in entries if not e.get("is_related")]
        related = [e for e in entries if e.get("is_related")]
        if story:
            entries = story + related

    for idx, item in enumerate(entries, start=1):
        item["chapter_num"] = idx
    return entries[:max_count]


def _parse_toc_publish_ts(raw_pt: Any) -> Optional[float]:
    if raw_pt in (None, "", 0, "0"):
        return None
    if isinstance(raw_pt, (int, float)):
        ts = float(raw_pt)
        if ts > 10**12:
            ts /= 1000.0
        return ts if ts >= 1_000_000_000 else None
    s = str(raw_pt).strip()
    if not s:
        return None
    if re.fullmatch(r"\d{10,13}", s):
        ts = float(s)
        if ts > 10**12:
            ts /= 1000.0
        return ts
    for fmt in ("%Y-%m-%d %H:%M:%S", "%Y-%m-%d %H:%M", "%Y-%m-%d", "%Y/%m/%d %H:%M:%S", "%Y/%m/%d"):
        try:
            return datetime.strptime(s[:19], fmt).timestamp()
        except Exception:
            continue
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


def compute_toc_pacing_metrics(entries: List[Dict[str, Any]]) -> Dict[str, Any]:
    """Compute objective free-chapter volume, golden-3 word counts & publishing cadence from TOC metadata."""
    story = [e for e in (entries or []) if not e.get("is_related")]
    pool = story if story else list(entries or [])
    total_ch = len(pool)
    if total_ch == 0:
        return {
            "story_chapters": 0,
            "word_count_coverage": 0.0,
            "free_total_words": 0,
            "avg_chapter_words": 0,
            "golden3_words": [],
            "golden3_avg_words": 0,
            "update_span_days": 0.0,
            "avg_daily_chapters": 0.0,
            "avg_daily_words": 0,
            "cadence_label": "",
            "free_tier_hint": "",
        }

    wc_values: List[int] = []
    for e in pool:
        try:
            wc = int(e.get("word_count") or e.get("char_count") or 0)
        except Exception:
            wc = 0
        if wc > 0:
            wc_values.append(wc)

    coverage = round(len(wc_values) / max(1, total_ch), 2)
    avg_ch_words = int(round(sum(wc_values) / len(wc_values))) if wc_values else 0
    # Estimate total free words cleanly when most chapters carry word counts
    free_total_words = (
        sum(wc_values)
        if len(wc_values) == total_ch
        else int(round(avg_ch_words * total_ch))
        if (wc_values and coverage >= 0.4)
        else sum(wc_values)
    )

    g3_words: List[int] = []
    for e in pool[:3]:
        try:
            wc = int(e.get("word_count") or e.get("char_count") or 0)
        except Exception:
            wc = 0
        if wc > 0:
            g3_words.append(wc)
    g3_avg = int(round(sum(g3_words) / len(g3_words))) if g3_words else 0

    ts_list = sorted(t for t in (_parse_toc_publish_ts(e.get("publish_time")) for e in pool) if t is not None)
    span_days = 0.0
    avg_daily_ch = 0.0
    avg_daily_words = 0
    cadence_label = ""
    if len(ts_list) >= 3:
        raw_days = (ts_list[-1] - ts_list[0]) / 86400.0
        span_days = round(max(1.0, raw_days), 1)
        avg_daily_ch = round(len(ts_list) / span_days, 2)
        if avg_ch_words > 0:
            avg_daily_words = int(round(avg_daily_ch * avg_ch_words))
        if avg_daily_words >= 8000 or avg_daily_ch >= 3.5:
            cadence_label = "高爆更日万流"
        elif avg_daily_words >= 4000 or avg_daily_ch >= 1.8:
            cadence_label = "稳健双更流"
        elif avg_daily_ch >= 0.85:
            cadence_label = "精耕日更流"
        else:
            cadence_label = "低频蓄力流"
    elif avg_ch_words > 0:
        if avg_ch_words >= 3800:
            cadence_label = "大章扎实流"
        elif avg_ch_words <= 2200:
            cadence_label = "短章快节奏"
        else:
            cadence_label = "标准章长流"

    free_tier_hint = ""
    if free_total_words > 0:
        free_tier_hint = f"免费正文约 {free_total_words / 10000:.1f} 万字（{total_ch} 章 · 章均 {avg_ch_words} 字）"
    elif total_ch > 0:
        free_tier_hint = f"免费正文 {total_ch} 章"

    return {
        "story_chapters": total_ch,
        "word_count_coverage": coverage,
        "free_total_words": free_total_words,
        "avg_chapter_words": avg_ch_words,
        "golden3_words": g3_words,
        "golden3_avg_words": g3_avg,
        "update_span_days": span_days,
        "avg_daily_chapters": avg_daily_ch,
        "avg_daily_words": avg_daily_words,
        "cadence_label": cadence_label,
        "free_tier_hint": free_tier_hint,
    }


def _extract_toc_links(
    soup: BeautifulSoup,
    platform: str,
    chapter_count: int,
    raw_html: str = "",
    book_id: str = "",
) -> List[Tuple[str, str]]:
    entries = _extract_toc_entries(
        soup,
        platform,
        max_count=max(chapter_count, 500),
        raw_html=raw_html,
        book_id=book_id,
        prioritize_story=True,
    )
    story = [e for e in entries if not e.get("is_related")]
    pool = story if story else entries
    return [(e["title"], e["url"]) for e in pool[:chapter_count]]


def _strip_media_and_captions(root: Any) -> None:
    """Remove all images, picture wrappers, and adjacent image caption nodes (e.g., character portrait names)."""
    for fig in list(root.find_all(["figure", "figcaption"])):
        fig.decompose()

    for media in list(root.find_all(["img", "picture"])):
        if media.parent is None:
            continue
        alt_txt = str(media.get("alt") or media.get("title") or "").strip()
        target_to_remove = media
        parent = media.parent
        if parent is not None and parent is not root and getattr(parent, "name", "") in ("div", "p", "span", "section"):
            p_cls = " ".join(parent.get("class") or []).lower() if hasattr(parent, "get") else ""
            p_txt = parent.get_text(" ", strip=True)
            is_img_wrapper = (
                any(k in p_cls for k in ("img", "pic", "photo", "image", "figure", "illust", "media", "blk"))
                or (len(p_txt) <= 45 and not any(punc in p_txt for punc in ("。", "！", "？", "，", "“", "”")))
            )
            if is_img_wrapper:
                target_to_remove = parent

        sib = target_to_remove.next_sibling
        while sib is not None and isinstance(sib, str) and not sib.strip():
            sib = sib.next_sibling
        if sib is not None and hasattr(sib, "get"):
            s_cls = " ".join(sib.get("class") or []).lower()
            s_style = str(sib.get("style") or "").lower()
            s_txt = sib.get_text(" ", strip=True)
            looks_like_caption = (
                any(k in s_cls for k in ("desc", "caption", "img", "pic", "title", "alt", "note"))
                or ("text-align:center" in s_style.replace(" ", ""))
                or (alt_txt and s_txt == alt_txt)
                or (
                    0 < len(s_txt) <= 24
                    and not any(punc in s_txt for punc in ("。", "！", "？", "，", "；", "：", "“", "”", "…", "—"))
                )
            )
            if looks_like_caption:
                sib.decompose()

        target_to_remove.decompose()


def _prune_non_prose_nodes(root: Any) -> None:
    """Remove UI chrome, headers, footers, nav buttons, word-count bars, and illustration blocks from a prose container."""
    _strip_media_and_captions(root)

    for tag in list(
        root.find_all(
            [
                "script",
                "style",
                "noscript",
                "iframe",
                "svg",
                "video",
                "audio",
                "canvas",
                "button",
                "nav",
                "header",
                "footer",
                "form",
                "input",
                "select",
                "aside",
                "h1",
                "h2",
            ]
        )
    ):
        tag.decompose()

    for el in list(root.find_all(True)):
        if el.parent is None or el is root:
            continue
        cls_raw = el.get("class") or []
        cls_str = (" ".join(cls_raw) if isinstance(cls_raw, (list, tuple)) else str(cls_raw)).lower()
        el_id = str(el.get("id") or "").lower()
        combined = f"{cls_str} {el_id}"
        if any(tok in combined for tok in _PROSE_NOISE_CLASS_TOKENS):
            el.decompose()
            continue
        if el.name == "a":
            a_txt = el.get_text("", strip=True).lower()
            if a_txt in _NAV_ANCHOR_TEXTS or any(k in a_txt for k in ("上一章", "下一章", "下载app", "打开app")):
                el.decompose()


def _clean_prose_lines(raw_text: str, chapter_title: str = "") -> str:
    """Post-clean extracted prose lines: strip header metadata, duplicate title, and trailing prev/next buttons."""
    lines = [re.sub(r"[ \t\u3000]+", " ", ln).strip() for ln in (raw_text or "").splitlines()]
    lines = [ln for ln in lines if ln]
    if not lines:
        return ""

    norm_title = re.sub(r"\s+", "", chapter_title or "")

    while lines:
        head = lines[0]
        norm_head = re.sub(r"\s+", "", head)
        if (norm_title and (norm_head == norm_title or (len(norm_head) <= len(norm_title) + 8 and norm_title in norm_head))) or (
            len(lines) > 3 and re.match(r"^第[0-9一二三四五六七八九十百千万两]+章(?:\s|$)", head) and len(head) <= 45
        ):
            lines.pop(0)
            continue
        if _LEADING_META_LINE_RE.match(head):
            lines.pop(0)
            continue
        break

    while lines and _TRAILING_NOISE_LINE_RE.match(lines[-1]):
        lines.pop()

    cleaned = [ln for ln in lines if ln not in _NAV_ANCHOR_TEXTS and not _TRAILING_NOISE_LINE_RE.match(ln)]
    joined = "\n\n".join(cleaned).strip()

    low_joined = joined.lower()
    if len(joined) < 420 and any(h in low_joined for h in _PAYWALL_STUB_HINTS):
        return ""
    return joined


def _normalize_unclosed_p_tags(html_str: str) -> str:
    """Fix Qidian-style unclosed `<p>para1<p>para2` HTML so html.parser never nests <p> tags into O(N^2) duplicates."""
    if not html_str or "<p" not in html_str.lower():
        return html_str
    open_count = len(re.findall(r"<p(?:\s[^>]*)?>", html_str, re.IGNORECASE))
    close_count = len(re.findall(r"</p\s*>", html_str, re.IGNORECASE))
    if open_count >= 2 and close_count < open_count:
        cleaned = re.sub(r"</p\s*>", "", html_str, flags=re.IGNORECASE)
        parts = re.split(r"<p(?:\s[^>]*)?>", cleaned, flags=re.IGNORECASE)
        rebuilt = [f"<p>{seg.strip()}</p>" for seg in parts if seg and seg.strip()]
        if rebuilt:
            return "".join(rebuilt)
    return html_str


def _extract_paragraphs_from_node(node: Any) -> str:
    _prune_non_prose_nodes(node)
    for badge in list(node.select(".review-count, [class*='review-count'], .chapter-review, cite")):
        badge.decompose()
    for br in list(node.find_all("br")):
        br.replace_with("\n")

    ps = node.find_all("p")
    if len(ps) >= 3:
        paras: List[str] = []
        for p in ps:
            if p.find("p") is not None:
                direct_bits: List[str] = []
                for child in p.children:
                    if getattr(child, "name", None) == "p":
                        continue
                    if isinstance(child, str):
                        direct_bits.append(child)
                    elif hasattr(child, "get_text"):
                        direct_bits.append(child.get_text(" ", strip=True))
                txt = re.sub(r"[ \t\u3000]+", " ", "".join(direct_bits)).strip()
            else:
                txt = p.get_text("\n", strip=True)
            if txt:
                for sub in txt.splitlines():
                    sub_clean = sub.strip()
                    if sub_clean:
                        paras.append(sub_clean)
        if paras:
            return "\n".join(paras)
    return node.get_text("\n", strip=True)


def _extract_fanqie_reader_text_from_html(ch_body: str, chapter_title: str = "") -> str:
    """Extract pure chapter prose from Fanqie reader HTML (preferring clean SSR content / innermost prose node) and decode PUA font."""
    fq_font = detect_fanqie_font_id(ch_body, context="reader")
    raw_text = ""

    if "__INITIAL_STATE__" in ch_body:
        m_state = re.search(r"window\.__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>", ch_body)
        if m_state:
            try:
                st_obj = json.loads(m_state.group(1))
                stack: List[Any] = [st_obj]
                while stack:
                    cur = stack.pop()
                    if isinstance(cur, dict):
                        c_html = cur.get("content")
                        if isinstance(c_html, str) and len(c_html) >= 160 and (
                            "<p" in c_html or "\u3000" in c_html or PUA_PATTERN.search(c_html)
                        ):
                            inner_soup = BeautifulSoup(_normalize_unclosed_p_tags(c_html), "html.parser")
                            cand = _extract_paragraphs_from_node(inner_soup)
                            if len(cand) > len(raw_text):
                                raw_text = cand
                        for v in cur.values():
                            if isinstance(v, (dict, list)):
                                stack.append(v)
                    elif isinstance(cur, list):
                        for v in cur:
                            if isinstance(v, (dict, list)):
                                stack.append(v)
            except Exception:
                pass

    if len(raw_text) < 160:
        ch_soup = BeautifulSoup(ch_body, "html.parser")
        content_node = None
        for sel in (
            ".muye-reader-content-16",
            ".muye-reader-content > div",
            ".muye-reader-content",
            "article.muye-reader-content",
            "[class*='muye-reader-content']",
            ".read-content",
            "main article",
        ):
            cand_node = ch_soup.select_one(sel)
            if cand_node is not None:
                content_node = cand_node
                break
        if content_node is not None:
            raw_text = _extract_paragraphs_from_node(content_node)

    decoded = _decode_fq_checked(raw_text, html=ch_body, font_id=fq_font, context="reader")
    return _clean_prose_lines(decoded, chapter_title=chapter_title)


def _extract_qidian_reader_text_from_html(ch_body: str, chapter_title: str = "") -> str:
    """Extract pure chapter prose from Qidian PC/Mobile reader HTML (Vite SSR JSON or DOM)."""
    raw_text = ""

    for pat in (
        r'<script[^>]+id=["\']vite-plugin-ssr_pageContext["\'][^>]*>([\s\S]*?)</script>',
        r'<script[^>]+id=["\']__NEXT_DATA__["\'][^>]*>([\s\S]*?)</script>',
    ):
        m = re.search(pat, ch_body, re.IGNORECASE)
        if not m:
            continue
        try:
            obj = json.loads(m.group(1).strip())
        except Exception:
            continue
        stack: List[Any] = [obj]
        while stack:
            cur = stack.pop()
            if isinstance(cur, dict):
                ch_info = cur.get("chapterInfo") if isinstance(cur.get("chapterInfo"), dict) else cur
                c_html = ch_info.get("content")
                if isinstance(c_html, str) and len(c_html) >= 50:
                    if "<p" in c_html or "<br" in c_html or "\n" in c_html or "\u3000" in c_html:
                        inner_soup = BeautifulSoup(_normalize_unclosed_p_tags(c_html), "html.parser")
                        cand = _extract_paragraphs_from_node(inner_soup)
                        if len(cand) > len(raw_text):
                            raw_text = cand
                for v in cur.values():
                    if isinstance(v, (dict, list)):
                        stack.append(v)
            elif isinstance(cur, list):
                for v in cur:
                    if isinstance(v, (dict, list)):
                        stack.append(v)
        if len(raw_text) >= 50:
            break

    if len(raw_text) < 50:
        ch_soup = BeautifulSoup(ch_body, "html.parser")
        content_node = None
        for sel in (
            "main.content",
            ".read-content.j_readContent",
            ".read-content",
            "#chapterContent",
            "section.read-section",
            "[class*='chapter-content']",
            "[class*='read-content']",
            "main article",
        ):
            cand_node = ch_soup.select_one(sel)
            if cand_node is not None:
                content_node = cand_node
                break
        if content_node is not None:
            for badge in list(content_node.select(".review-count, [class*='review-count'], .chapter-review, cite")):
                badge.decompose()
            raw_text = _extract_paragraphs_from_node(content_node)

    return _clean_prose_lines(raw_text, chapter_title=chapter_title)


def _parse_online_chapter_body(platform: str, ch_body: str, ch_title: str) -> Tuple[str, str]:
    if platform == "fanqie":
        text = _extract_fanqie_reader_text_from_html(ch_body, chapter_title=ch_title)
        clean_title = _decode_fq_checked(ch_title, html=ch_body, context="reader").strip()
        return text, clean_title
    if platform == "qidian":
        text = _extract_qidian_reader_text_from_html(ch_body, chapter_title=ch_title)
        return text, ch_title.strip()
    ch_soup = BeautifulSoup(ch_body, "html.parser")
    content_node = ch_soup.select_one(
        ".read-content, .muye-reader-content, main article, [class*='chapter-content'], [class*='reader-content']"
    )
    raw_t = _extract_paragraphs_from_node(content_node) if content_node else ch_soup.get_text("\n", strip=True)
    return _clean_prose_lines(raw_t, chapter_title=ch_title), ch_title.strip()
