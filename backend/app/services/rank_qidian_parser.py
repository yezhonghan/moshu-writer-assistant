"""Qidian rank HTML, search metadata/filters, pagination, and WOFF/TTF anti-spider decoder."""

import json
import logging
import re
import struct
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import parse_qsl, quote, urlencode, urljoin, urlparse, urlunparse
import zlib

from bs4 import BeautifulSoup
import httpx

from .browser_fetch_service import get_runtime_user_agent
from .fanqie_font_decoder import PUA_PATTERN
from .rank_parser_common import (
    _QD_BASE,
    _extract_search_keyword,
    _format_cn_count,
    _is_placeholder_item,
    _normalize_img_url,
    _parse_cn_int_metric,
    _parse_float_metric,
    _update_url_query,
)

logger = logging.getLogger(__name__)

_QIDIAN_FILTER_GROUP_ORDER = ("站点", "男女生", "分类", "状态", "属性", "字数", "品质", "更新时间")
_QIDIAN_FILTER_OPTIONS_FALLBACK: Dict[str, List[str]] = {
    "分类": [
        "玄幻", "奇幻", "武侠", "仙侠", "都市", "现实", "军事", "历史",
        "游戏", "体育", "科幻", "悬疑灵异", "轻小说", "短篇",
        "古代言情", "仙侠奇缘", "现代言情", "浪漫青春", "玄幻言情", "科幻空间", "游戏竞技",
    ],
    "状态": ["连载", "完本"],
    "属性": ["免费", "VIP"],
    "字数": ["30万字以下", "30-50万", "50-100万", "100-200万", "200万以上"],
    "品质": ["签约作品", "精品小说"],
    "更新时间": ["3日内", "7日内", "半月内", "一月内"],
}
_QIDIAN_SORT_LABELS: List[str] = [
    "搜索相关性",
    "更新时间",
    "总收藏",
    "总字数",
    "周推荐票",
    "月推荐票",
    "总推荐票",
    "月票",
]


def _extract_qidian_interactive_params(url: str) -> Tuple[str, str, Dict[str, str]]:
    """Extract internal `qd_sort` and `qd_f_<group>` interactive filter params from a Qidian search URL."""
    parsed = urlparse(url)
    pairs = parse_qsl(parsed.query, keep_blank_values=False)
    qd_sort = ""
    qd_filters: Dict[str, str] = {}
    clean_pairs: List[Tuple[str, str]] = []
    for k, v in pairs:
        if k == "qd_sort":
            qd_sort = v.strip()
        elif k.startswith("qd_f_"):
            g = k[5:].strip()
            if g and v.strip():
                qd_filters[g] = v.strip()
        else:
            clean_pairs.append((k, v))
    clean_url = urlunparse((parsed.scheme, parsed.netloc, parsed.path, parsed.params, urlencode(clean_pairs, doseq=True), ""))
    return clean_url, qd_sort, qd_filters


def _build_qidian_search_post_ready_steps(qd_sort: str, qd_filters: Dict[str, str]) -> List[str]:
    """Build sequential CDP click steps for Qidian search filters & sort so full-page navigation never aborts later steps."""
    steps: List[str] = []

    for grp, val in (qd_filters or {}).items():
        if not val:
            continue
        cfg = json.dumps({"grp": grp, "val": val}, ensure_ascii=False)
        steps.append(
            f"""(async () => {{
  const cfg = {cfg};
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const norm = (s) => (s || '').replace(/[\\s↓↑▼▾×xX\\ue000-\\uf8ff]+/g, '').trim();
  const isVisible = (el) => {{
    if (!el) return false;
    const r = el.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  }};
  const getSig = () => {{
    const ids = Array.from(document.querySelectorAll('a[href*="/book/"]'))
      .map((a) => ((a.getAttribute('href') || '').match(/\\/book\\/(\\d+)/) || [])[1])
      .filter(Boolean);
    return ids.slice(0, 4).join(',') + '|' + location.href;
  }};
  let rowEl = null;
  for (const el of document.querySelectorAll('div, dl, li, p, section')) {{
    if (!isVisible(el)) continue;
    const t = norm(el.innerText);
    if (t.includes(norm(cfg.grp)) && t.includes(norm(cfg.val)) && t.length < 520) {{
      if (!rowEl || t.length < norm(rowEl.innerText).length) rowEl = el;
    }}
  }}
  const want = norm(cfg.val);
  const cands = [];
  for (const el of (rowEl || document).querySelectorAll('a, button, li, span, cite')) {{
    if (!isVisible(el)) continue;
    if (norm(el.innerText) === want && el.children.length <= 2) cands.push(el);
  }}
  cands.sort((a, b) => a.innerHTML.length - b.innerHTML.length);
  const target = cands[0] ? (cands[0].closest('a') || cands[0]) : null;
  if (!target) return 'not_found';
  const clsStr = ((target.className || '') + ' ' + (target.parentElement ? target.parentElement.className : '')).toLowerCase();
  if (/\\b(act|active|selected|on)\\b/.test(clsStr)) return 'already_active';
  const directHref = target.tagName === 'A' ? (target.getAttribute('href') || '').trim() : '';
  if (directHref && !/^javascript:|^#/i.test(directHref)) {{
    location.href = target.href;
    return 'navigating';
  }}
  const prev = getSig();
  target.click();
  const t0 = Date.now();
  while (Date.now() - t0 < 1800) {{
    await sleep(80);
    if (getSig() !== prev) {{
      await sleep(80);
      return 'changed';
    }}
  }}
  return 'clicked';
}})()"""
        )

    if qd_sort and qd_sort != "搜索相关性":
        cfg = json.dumps({"sort": qd_sort}, ensure_ascii=False)
        steps.append(
            f"""(async () => {{
  const cfg = {cfg};
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const norm = (s) => (s || '').replace(/[\\s↓↑▼▾×xX\\ue000-\\uf8ff]+/g, '').trim();
  const isVisible = (el) => {{
    if (!el) return false;
    const r = el.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  }};
  const getSig = () => {{
    const ids = Array.from(document.querySelectorAll('a[href*="/book/"]'))
      .map((a) => ((a.getAttribute('href') || '').match(/\\/book\\/(\\d+)/) || [])[1])
      .filter(Boolean);
    return ids.slice(0, 4).join(',') + '|' + location.href;
  }};
  let sortBar = null;
  for (const el of document.querySelectorAll('div, ul, p, section')) {{
    if (!isVisible(el)) continue;
    const t = norm(el.innerText);
    if (t.includes('搜索相关性') && t.includes('总收藏') && t.length < 300) {{
      if (!sortBar || t.length < norm(sortBar.innerText).length) sortBar = el;
    }}
  }}
  const want = norm(cfg.sort);
  const findIn = (root, w, allowHidden = false) => {{
    const cands = [];
    for (const el of (root || document).querySelectorAll('a, button, li, span, cite, dd')) {{
      if (!allowHidden && !isVisible(el)) continue;
      const t = norm(el.innerText || el.textContent);
      if (t === w) {{
        if (el.children.length <= 2) cands.push(el);
      }}
    }}
    cands.sort((a, b) => a.innerHTML.length - b.innerHTML.length);
    return cands[0] ? (cands[0].closest('a') || cands[0]) : null;
  }};
  const isRecomSub = want === '周推荐票' || want === '月推荐票' || want === '总推荐票' || want === '推荐票';
  const subWant = want === '推荐票' ? '周推荐票' : want;
  let target = isRecomSub ? null : findIn(sortBar || document, want, false);
  if (isRecomSub) {{
    const trigger =
      findIn(sortBar || document, '推荐票', false) ||
      findIn(sortBar || document, '周推荐票', false) ||
      findIn(sortBar || document, '月推荐票', false) ||
      findIn(sortBar || document, '总推荐票', false);
    if (trigger) {{
      const trigText = norm(trigger.innerText || trigger.textContent);
      const trigCls = ((trigger.className || '') + ' ' + (trigger.parentElement ? trigger.parentElement.className : '')).toLowerCase();
      if (trigText === subWant && /\\b(act|active|on)\\b/.test(trigCls)) {{
        return location.href;
      }}
      const wrap = trigger.closest('li, div, span') || trigger;
      for (const node of [wrap, trigger]) {{
        node.dispatchEvent(new MouseEvent('mouseenter', {{ bubbles: true }}));
        node.dispatchEvent(new MouseEvent('mouseover', {{ bubbles: true }}));
      }}
      await sleep(140);
      const subCands = [];
      for (const el of (wrap || sortBar || document).querySelectorAll('a, li, dd, span')) {{
        if (el === trigger) continue;
        if (norm(el.innerText || el.textContent) === subWant && el.children.length <= 2) {{
          subCands.push(el.closest('a') || el);
        }}
      }}
      target = subCands[0] || findIn(sortBar || document, subWant, true) || findIn(document, subWant, true);
    }} else {{
      target = findIn(sortBar || document, subWant, true) || findIn(document, subWant, true);
    }}
  }}
  if (!target) return 'not_found';
  const targetCls = ((target.className || '') + ' ' + (target.parentElement ? target.parentElement.className : '')).toLowerCase();
  if (!isRecomSub && /\\b(act|active|on)\\b/.test(targetCls)) return location.href;
  const directHref = target.tagName === 'A' ? (target.getAttribute('href') || '').trim() : '';
  if (directHref && !/^javascript:|^#/i.test(directHref)) {{
    location.href = target.href;
    return target.href;
  }}
  const prev = getSig();
  target.click();
  const t0 = Date.now();
  while (Date.now() - t0 < 1800) {{
    await sleep(80);
    if (getSig() !== prev) {{
      await sleep(80);
      return location.href;
    }}
  }}
  return location.href;
}})()"""
        )

    return steps


def _resolve_qidian_filter_href(raw_href: str, current_url: str) -> str:
    h = (raw_href or "").strip()
    if h and not h.lower().startswith(("javascript:", "#")):
        resolved = urljoin(current_url, h)
        # Keep only valid Qidian search URLs (avoid malformed links) and reset page
        if "qidian.com" in resolved.lower():
            return _update_url_query(resolved, {"page": None})
    return ""


def parse_qidian_search_meta(html: str, current_url: str, *, requested_url: str = "") -> Dict[str, Any]:
    """Extract live filter rows (站点/男女生/分类/状态/属性/字数/品质/更新时间) and sort bar from Qidian /so/ HTML.

    Prefers real DOM `<a href>` links discovered semantically (independent of fragile CSS class names);
    when a control uses JS click handlers (`javascript:` / no `href`), emits safe `qd_sort` / `qd_f_*`
    interactive parameters instead of guessing query params that could trigger HTTP 404.
    """
    eff_url = requested_url or current_url
    soup = BeautifulSoup(html or "", "html.parser")
    kw = _extract_search_keyword(eff_url, "qidian") or _extract_search_keyword(current_url, "qidian")
    base_url = f"{_QD_BASE}/so/{quote(kw)}.html" if kw else eff_url.split("?")[0]
    clean_current_url, _, _ = _extract_qidian_interactive_params(current_url)
    _, cur_qd_sort, cur_qd_filters = _extract_qidian_interactive_params(eff_url)

    # Strip already-resolved native Qidian query params from carried interactive state
    # so subsequent clicks hit fast httpx (~250ms) instead of repeating CDP steps.
    native_qs = dict(parse_qsl(urlparse(clean_current_url).query, keep_blank_values=False))
    _native_filter_key_map = {
        "分类": ("chanId", "subCateId"),
        "男女生": ("siteid",),
        "站点": ("siteid",),
        "状态": ("action",),
        "属性": ("vip",),
        "字数": ("size",),
        "更新时间": ("update",),
        "品质": ("signStatus", "tag"),
    }
    carried_qd_filters: Dict[str, str] = {
        fk: fv
        for fk, fv in cur_qd_filters.items()
        if not any(native_qs.get(nk) for nk in _native_filter_key_map.get(fk, ()))
    }
    carried_qd_sort = "" if native_qs.get("sort") else cur_qd_sort

    def _make_interactive_url(
        override_sort: Optional[str] = None,
        override_filters: Optional[Dict[str, Optional[str]]] = None,
        *,
        anchor_url: str = "",
    ) -> str:
        # Preserve native Qidian filter params already in `clean_current_url` when stacking sort/filters
        root_u = anchor_url or clean_current_url or base_url
        updates: Dict[str, Optional[str]] = {"page": None}
        next_sort = carried_qd_sort if override_sort is None else override_sort
        updates["qd_sort"] = next_sort or None
        merged_f = dict(carried_qd_filters)
        if override_filters:
            for fk, fv in override_filters.items():
                if not fv:
                    merged_f.pop(fk, None)
                else:
                    merged_f[fk] = fv
        for fk, fv in merged_f.items():
            updates[f"qd_f_{fk}"] = fv
        return _update_url_query(root_u, updates)

    selected: List[Dict[str, str]] = []
    groups: List[Dict[str, Any]] = []
    sorts: List[Dict[str, Any]] = []
    seen_group_labels = set()

    # 1. Semantic DOM discovery for filter rows (works across both legacy & vite-plugin-ssr Qidian markup)
    known_labels = set(_QIDIAN_FILTER_GROUP_ORDER)
    # 1a. Selected row ("已选")
    for el in soup.find_all(["div", "dl", "li", "p", "section"]):
        head = el.find(["h4", "h3", "dt", "em", "span", "strong", "b", "label"], recursive=False)
        if not head:
            continue
        ht = PUA_PATTERN.sub("", head.get_text(strip=True)).rstrip("：:").strip()
        if ht == "已选" and len(el.get_text(" ", strip=True)) < 260:
            for a in el.select("a"):
                raw_txt = PUA_PATTERN.sub("", a.get_text(" ", strip=True))
                txt = re.sub(r"[×xX✕✖\s]+$", "", raw_txt).strip()
                if not txt or txt in ("全部", "清除全部", "清空", "全部清除", "重置"):
                    continue
                rem_href = _resolve_qidian_filter_href(str(a.get("href") or ""), current_url)
                if rem_href and carried_qd_sort:
                    rem_href = _update_url_query(rem_href, {"qd_sort": carried_qd_sort, "page": None})
                selected.append({"label": txt, "remove_url": rem_href or base_url})
            break

    # 1b. Filter groups (站点 / 男女生 / 分类 / 状态 / 属性 / 字数 / 品质 / 更新时间)
    candidate_rows = soup.select(".select-list .work-filter, .select-list dl, .select-list li, .search-filter .row, .filter-search-wrap dl")
    if not candidate_rows:
        candidate_rows = soup.find_all(["div", "dl", "li", "p"])

    for row in candidate_rows:
        row_text_len = len(row.get_text(" ", strip=True))
        if row_text_len > 600:
            continue
        title_el = row.find(["h4", "h3", "dt", "em", "span", "strong", "b", "label"], recursive=False) or row.select_one("h4, h3, dt, .title, .label")
        if not title_el:
            continue
        glabel = PUA_PATTERN.sub("", title_el.get_text(strip=True)).rstrip("：:").strip()
        if glabel not in known_labels or glabel in seen_group_labels:
            continue
        links = [a for a in row.select("a") if a is not title_el]
        if not links:
            continue
        opts: List[Dict[str, Any]] = []
        seen_opt = set()
        for a in links:
            olabel = PUA_PATTERN.sub("", a.get_text(strip=True)).strip()
            if not olabel or len(olabel) > 16 or olabel in seen_opt or olabel in ("更多", "收起", "展开", "全部"):
                continue
            real_href = _resolve_qidian_filter_href(str(a.get("href") or ""), current_url)
            a_cls = " ".join(a.get("class") or []).lower()
            p_cls = " ".join((a.parent.get("class") or []) if a.parent and hasattr(a.parent, "get") else []).lower()
            is_act = any(tok in f"{a_cls} {p_cls}" for tok in ("act", "active", "selected", "on"))
            if cur_qd_filters.get(glabel) == olabel:
                is_act = True
            if real_href and not carried_qd_filters:
                # Directly use Qidian's native filter URL, preserving unresolved `qd_sort` only if needed
                opt_url = _update_url_query(real_href, {"qd_sort": carried_qd_sort or None, "page": None})
            else:
                opt_url = _make_interactive_url(override_filters={glabel: None if is_act else olabel})
            seen_opt.add(olabel)
            opts.append({"label": olabel, "value": olabel, "url": opt_url, "active": is_act})
            if is_act and not any(olabel in s["label"] for s in selected):
                selected.append(
                    {
                        "label": f"{glabel}: {olabel}",
                        "remove_url": _make_interactive_url(override_filters={glabel: None}),
                    }
                )
        if opts:
            seen_group_labels.add(glabel)
            groups.append({"key": f"qd_{glabel}", "label": glabel, "options": opts})

    # 2. Semantic DOM discovery for sort bar (搜索相关性 / 更新时间 / 总收藏 / 总字数 / 推荐票 / 月票)
    sort_root = soup.select_one(".sort-wrap, .tool-bar, .filter-sort, .rank-sort")
    if sort_root is None:
        best_node = None
        best_len = 10**9
        for el in soup.find_all(["div", "ul", "p", "section"]):
            txt = el.get_text(" ", strip=True)
            if len(txt) > 320 or len(txt) < 12:
                continue
            hit_cnt = sum(1 for k in ("搜索相关性", "更新时间", "总收藏", "总字数", "推荐票", "月票") if k in txt)
            if hit_cnt >= 3 and len(txt) < best_len:
                best_node = el
                best_len = len(txt)
        sort_root = best_node

    if sort_root:
        seen_sorts = set()
        raw_sorts: List[Dict[str, Any]] = []
        for a in sort_root.select("a"):
            slabel = re.sub(r"[\s▾▼↓↑\ue000-\uf8ff]+", "", a.get_text(" ", strip=True))
            if not slabel or len(slabel) > 10 or slabel in seen_sorts:
                continue
            if not any(k in slabel for k in ("相关", "更新", "收藏", "字数", "推荐", "月票")):
                continue
            real_href = _resolve_qidian_filter_href(str(a.get("href") or ""), current_url)
            a_cls = " ".join(a.get("class") or []).lower()
            p_cls = " ".join((a.parent.get("class") or []) if a.parent and hasattr(a.parent, "get") else []).lower()
            is_act = any(tok in f"{a_cls} {p_cls}" for tok in ("act", "active", "on"))
            if cur_qd_sort:
                is_act = cur_qd_sort == slabel
            if real_href and not carried_qd_filters:
                surl = real_href
            else:
                surl = _make_interactive_url(override_sort="" if slabel == "搜索相关性" else slabel)
            seen_sorts.add(slabel)
            raw_sorts.append({"label": slabel, "value": slabel, "url": surl, "active": is_act})

        # Qidian 推荐票 has 3 dimensions (周推荐票=sort=9 / 月推荐票=sort=10 / 总推荐票=sort=3);
        # emit native `sort=` URLs whenever no unresolved JS filter is pending so clicks hit fast httpx (~250ms).
        recom_dims = ("周推荐票", "月推荐票", "总推荐票")
        recom_native_sort = {"周推荐票": "9", "月推荐票": "10", "总推荐票": "3"}
        cur_native_sort = str(native_qs.get("sort") or "").strip()
        recom_dom_map: Dict[str, Dict[str, Any]] = {}
        for x in raw_sorts:
            if x["label"] in recom_dims:
                recom_dom_map[x["label"]] = x
            elif x["label"] == "周推荐":
                recom_dom_map.setdefault("周推荐票", {**x, "label": "周推荐票", "value": "周推荐票"})
            elif x["label"] == "月推荐":
                recom_dom_map.setdefault("月推荐票", {**x, "label": "月推荐票", "value": "月推荐票"})
            elif x["label"] == "总推荐":
                recom_dom_map.setdefault("总推荐票", {**x, "label": "总推荐票", "value": "总推荐票"})

        recom_emitted = False
        for s_item in raw_sorts:
            if s_item["label"] in ("推荐票", "周推荐", "月推荐", "总推荐", *recom_dims):
                if not recom_emitted:
                    recom_emitted = True
                    for sub_lbl in recom_dims:
                        dom_hit = recom_dom_map.get(sub_lbl)
                        native_code = recom_native_sort[sub_lbl]
                        is_sub_act = (cur_qd_sort == sub_lbl) or (not cur_qd_sort and cur_native_sort == native_code)
                        if dom_hit and "qd_sort=" not in str(dom_hit.get("url") or ""):
                            sorts.append({**dom_hit, "active": is_sub_act or bool(dom_hit.get("active"))})
                        elif not carried_qd_filters:
                            native_url = _update_url_query(
                                clean_current_url or base_url,
                                {"sort": native_code, "qd_sort": None, "page": None},
                            )
                            sorts.append(
                                {
                                    "label": sub_lbl,
                                    "value": sub_lbl,
                                    "url": native_url,
                                    "active": is_sub_act,
                                }
                            )
                        else:
                            sorts.append(
                                {
                                    "label": sub_lbl,
                                    "value": sub_lbl,
                                    "url": _make_interactive_url(override_sort=sub_lbl),
                                    "active": is_sub_act,
                                }
                            )
                continue
            sorts.append(s_item)

    # 3. Safe interactive fallback if HTML omitted filter/sort blocks (NEVER emits guessed `?sort=2/3/4/5`)
    if not groups:
        for glabel, opt_labels in _QIDIAN_FILTER_OPTIONS_FALLBACK.items():
            opts = []
            for olabel in opt_labels:
                is_act = cur_qd_filters.get(glabel) == olabel
                opts.append(
                    {
                        "label": olabel,
                        "value": olabel,
                        "url": _make_interactive_url(override_filters={glabel: None if is_act else olabel}),
                        "active": is_act,
                    }
                )
                if is_act and not any(olabel in s["label"] for s in selected):
                    selected.append(
                        {
                            "label": f"{glabel}: {olabel}",
                            "remove_url": _make_interactive_url(override_filters={glabel: None}),
                        }
                    )
            groups.append({"key": f"qd_{glabel}", "label": glabel, "options": opts})

    if not sorts:
        active_sort = cur_qd_sort or "搜索相关性"
        for slabel in _QIDIAN_SORT_LABELS:
            sorts.append(
                {
                    "label": slabel,
                    "value": slabel,
                    "url": _make_interactive_url(override_sort="" if slabel == "搜索相关性" else slabel),
                    "active": active_sort == slabel,
                }
            )
    elif not any(s.get("active") for s in sorts):
        sorts[0]["active"] = True

    total_text = ""
    res_tip = soup.select_one(".result-tip, .sort-wrap .count, .search-result-count")
    if res_tip:
        total_text = res_tip.get_text(" ", strip=True)[:60]
    elif kw:
        total_text = f"“{kw}”的相关作品"

    return {
        "platform": "qidian",
        "keyword": kw,
        "total_text": total_text,
        "reset_url": base_url,
        "selected": selected,
        "groups": groups,
        "sorts": sorts,
    }


def _find_qidian_next_page_url(html: str, current_url: str) -> str:
    soup = BeautifulSoup(html or "", "html.parser")
    for sel in (
        "a.lbf-pagination-next[href]",
        ".lbf-pagination-item a[data-page='2'][href]",
        ".pagination a[data-page='2'][href]",
    ):
        node = soup.select_one(sel)
        if node:
            h = str(node.get("href") or "").strip()
            if h and not h.lower().startswith(("javascript:", "#")):
                return urljoin(current_url, h)
    for a in soup.select(".lbf-pagination a[href], .pagination a[href]"):
        if a.get_text(strip=True) in ("2", "下一页"):
            h = str(a.get("href") or "").strip()
            if h and not h.lower().startswith(("javascript:", "#")):
                return urljoin(current_url, h)
    return _update_url_query(current_url, {"page": "2"})


_QD_ANTI_SPIDER_GLYPH_RE = re.compile(r"[\uE000-\uF8FF\U00018000-\U0001FFFF]")
_QD_FONT_CACHE: Dict[str, Dict[int, str]] = {}
_QD_FONT_CACHE_MAX = 64
_QD_GLYPH_NAME_TO_CHAR = {
    "zero": "0",
    "one": "1",
    "two": "2",
    "three": "3",
    "four": "4",
    "five": "5",
    "six": "6",
    "seven": "7",
    "eight": "8",
    "nine": "9",
    "period": ".",
}
_MAC_STANDARD_GLYPH_NAMES = {
    17: "period",
    19: "zero",
    20: "one",
    21: "two",
    22: "three",
    23: "four",
    24: "five",
    25: "six",
    26: "seven",
    27: "eight",
    28: "nine",
}


def _parse_woff_or_ttf_digit_map(raw: bytes) -> Dict[int, str]:
    """Pure-Python WOFF 1.0 / TTF `cmap` + `post` parser for Qidian `qd_anti_spider` number fonts."""
    if not raw or len(raw) < 44:
        return {}
    tables: Dict[bytes, bytes] = {}
    sig = raw[:4]
    try:
        if sig == b"wOFF":
            num_tables = struct.unpack_from(">H", raw, 12)[0]
            pos = 44
            for _ in range(min(num_tables, 64)):
                if pos + 20 > len(raw):
                    break
                tag, off, comp_len, orig_len, _ = struct.unpack_from(">4sIIII", raw, pos)
                pos += 20
                if tag in (b"cmap", b"post") and off + comp_len <= len(raw):
                    chunk = raw[off : off + comp_len]
                    tables[tag] = zlib.decompress(chunk) if comp_len < orig_len else chunk
        elif sig in (b"\x00\x01\x00\x00", b"OTTO", b"true"):
            num_tables = struct.unpack_from(">H", raw, 4)[0]
            pos = 12
            for _ in range(min(num_tables, 64)):
                if pos + 16 > len(raw):
                    break
                tag, _, off, length = struct.unpack_from(">4sIII", raw, pos)
                pos += 16
                if tag in (b"cmap", b"post") and off + length <= len(raw):
                    tables[tag] = raw[off : off + length]
    except Exception:
        return {}

    cmap_data = tables.get(b"cmap")
    post_data = tables.get(b"post")
    if not cmap_data or not post_data or len(cmap_data) < 4 or len(post_data) < 34:
        return {}

    # 1. Parse `post` format 2.0 (gid -> digit/period)
    gid_to_char: Dict[int, str] = {}
    try:
        post_ver = struct.unpack_from(">I", post_data, 0)[0]
        if post_ver == 0x00020000:
            num_glyphs = struct.unpack_from(">H", post_data, 32)[0]
            idx_end = 34 + num_glyphs * 2
            if idx_end <= len(post_data):
                name_indices = struct.unpack_from(f">{num_glyphs}H", post_data, 34)
                extra_names: List[str] = []
                p = idx_end
                while p < len(post_data) and len(extra_names) < 1024:
                    slen = post_data[p]
                    p += 1
                    if p + slen > len(post_data):
                        break
                    extra_names.append(post_data[p : p + slen].decode("ascii", errors="ignore"))
                    p += slen
                for gid, nidx in enumerate(name_indices):
                    gname = ""
                    if nidx < 258:
                        gname = _MAC_STANDARD_GLYPH_NAMES.get(nidx, "")
                    elif (nidx - 258) < len(extra_names):
                        gname = extra_names[nidx - 258]
                    ch = _QD_GLYPH_NAME_TO_CHAR.get(gname.lower())
                    if ch:
                        gid_to_char[gid] = ch
    except Exception:
        return {}

    if not gid_to_char:
        return {}

    # 2. Parse `cmap` subtables (format 12 for U+186A0+ and format 4 for BMP)
    cp_to_char: Dict[int, str] = {}
    try:
        num_sub = struct.unpack_from(">H", cmap_data, 2)[0]
        for i in range(min(num_sub, 32)):
            rec_off = 4 + i * 8
            if rec_off + 8 > len(cmap_data):
                break
            _, _, sub_off = struct.unpack_from(">HHI", cmap_data, rec_off)
            if sub_off + 4 > len(cmap_data):
                continue
            fmt = struct.unpack_from(">H", cmap_data, sub_off)[0]
            if fmt == 12 and sub_off + 16 <= len(cmap_data):
                num_groups = struct.unpack_from(">I", cmap_data, sub_off + 12)[0]
                gpos = sub_off + 16
                for _ in range(min(num_groups, 2048)):
                    if gpos + 12 > len(cmap_data):
                        break
                    s_cp, e_cp, s_gid = struct.unpack_from(">III", cmap_data, gpos)
                    gpos += 12
                    if e_cp >= s_cp and (e_cp - s_cp) <= 128:
                        for delta in range(e_cp - s_cp + 1):
                            ch = gid_to_char.get(s_gid + delta)
                            if ch:
                                cp_to_char[s_cp + delta] = ch
            elif fmt == 4 and sub_off + 14 <= len(cmap_data):
                seg_x2 = struct.unpack_from(">H", cmap_data, sub_off + 6)[0]
                seg_cnt = seg_x2 // 2
                end_off = sub_off + 14
                start_off = end_off + seg_x2 + 2
                delta_off = start_off + seg_x2
                range_off = delta_off + seg_x2
                if range_off + seg_x2 <= len(cmap_data):
                    for s in range(seg_cnt):
                        ec = struct.unpack_from(">H", cmap_data, end_off + s * 2)[0]
                        sc = struct.unpack_from(">H", cmap_data, start_off + s * 2)[0]
                        id_delta = struct.unpack_from(">h", cmap_data, delta_off + s * 2)[0]
                        ro = struct.unpack_from(">H", cmap_data, range_off + s * 2)[0]
                        if sc == 0xFFFF or ec < sc or (ec - sc) > 128:
                            continue
                        for cp in range(sc, ec + 1):
                            if ro == 0:
                                gid = (cp + id_delta) & 0xFFFF
                            else:
                                g_addr = range_off + s * 2 + ro + (cp - sc) * 2
                                if g_addr + 2 > len(cmap_data):
                                    continue
                                raw_gid = struct.unpack_from(">H", cmap_data, g_addr)[0]
                                gid = ((raw_gid + id_delta) & 0xFFFF) if raw_gid else 0
                            ch = gid_to_char.get(gid)
                            if ch:
                                cp_to_char[cp] = ch
    except Exception:
        pass
    return cp_to_char


def _apply_qidian_font_map_to_html(html: str, cmap: Dict[int, str]) -> str:
    if not html or not cmap:
        return html
    out = re.sub(
        r"&#(\d{4,7});",
        lambda m: cmap.get(int(m.group(1)), m.group(0)),
        html,
    )
    trans = {cp: ch for cp, ch in cmap.items() if cp >= 0xE000}
    if trans:
        out = out.translate(trans)
    return out


async def _decode_qidian_anti_spider_html(html: str) -> str:
    """Download & cache Qidian `qd_anti_spider/*.woff` font referenced in rank HTML and decode obfuscated ticket numbers."""
    if not html or "qd_anti_spider" not in html:
        return html
    font_urls = re.findall(
        r"""url\(\s*['"]?((?:https?:)?//[^'"\)\s]+qd_anti_spider/[^'"\)\s]+\.(?:woff|ttf))['"]?\s*\)""",
        html,
        re.IGNORECASE,
    )
    if not font_urls:
        return html
    # Prefer .woff (tiny ~2KB) or .ttf
    chosen_urls: List[str] = []
    seen_u = set()
    for u in font_urls:
        full_u = ("https:" + u) if u.startswith("//") else u
        if full_u not in seen_u:
            seen_u.add(full_u)
            chosen_urls.append(full_u)
    chosen_urls.sort(key=lambda u: 0 if u.lower().endswith(".woff") else 1)

    merged_map: Dict[int, str] = {}
    for fu in chosen_urls[:2]:
        cached = _QD_FONT_CACHE.get(fu)
        if cached is not None:
            merged_map.update(cached)
            if merged_map:
                break
            continue
        try:
            async with httpx.AsyncClient(timeout=4.0, follow_redirects=True) as client:
                r = await client.get(
                    fu,
                    headers={
                        "User-Agent": get_runtime_user_agent(),
                        "Referer": f"{_QD_BASE}/",
                    },
                )
            if r.status_code == 200 and r.content:
                fmap = _parse_woff_or_ttf_digit_map(r.content)
                if len(_QD_FONT_CACHE) >= _QD_FONT_CACHE_MAX:
                    _QD_FONT_CACHE.pop(next(iter(_QD_FONT_CACHE)), None)
                _QD_FONT_CACHE[fu] = fmap
                merged_map.update(fmap)
                if merged_map:
                    break
        except Exception as exc:
            logger.debug("Qidian anti-spider font fetch skipped (%s): %s", fu, exc)

    return _apply_qidian_font_map_to_html(html, merged_map) if merged_map else html


def parse_qidian_rank_html(html: str, top_n: int = 20) -> List[Dict[str, Any]]:
    """Structured DOM extractor for Qidian PC & Mobile rank/search pages (with cover & stats)."""
    soup = BeautifulSoup(html, "html.parser")
    items: List[Dict[str, Any]] = []
    seen_titles = set()

    pc_cards = soup.select(".book-img-text li, .rank-view-list li, li.res-book-item")
    for card in pc_cards:
        if len(items) >= top_n:
            break
        title_a = card.select_one(
            "h2 a, h3 a, h4 a, .book-info-title a, .book-mid-info h2 a, .book-mid-info h3 a, .book-mid-info h4 a"
        )
        if not title_a:
            continue
        title = title_a.get_text(strip=True)
        if not title or len(title) > 50 or title in seen_titles:
            continue
        href = str(title_a.get("href") or "").strip()
        bid_match = re.search(r"/book/(\d+)", href) or re.search(r"/info/(\d+)", href)
        book_id = str(card.get("data-bid") or (bid_match.group(1) if bid_match else "")).strip()
        if href.startswith("//"):
            book_url = "https:" + href
        elif href.startswith("/"):
            book_url = _QD_BASE + href
        elif href.startswith("http"):
            book_url = href
        elif book_id:
            book_url = f"{_QD_BASE}/book/{book_id}/"
        else:
            book_url = ""

        img_el = card.select_one(".book-img-box img, img")
        cover_url = ""
        if img_el:
            cover_url = _normalize_img_url(
                str(img_el.get("data-original") or img_el.get("data-src") or img_el.get("src") or "")
            )
        if not cover_url and book_id:
            cover_url = f"https://bookcover.yuewen.com/qdbimg/349573/{book_id}/180"

        author_el = card.select_one(".author a.name, a[href*='author'], .author a")
        cat_els = card.select(".author a")
        category = cat_els[1].get_text(strip=True) if len(cat_els) >= 2 else ""
        intro_el = card.select_one("p.intro, .intro")
        update_el = card.select_one("p.update, .update")
        stats_parts: List[str] = []
        qd_status = ""
        qd_word_count = ""
        qd_word_num = 0
        qd_ticket_num = 0
        qd_recommend_num = 0
        qd_latest = ""
        qd_tags: List[str] = []
        if category:
            qd_tags.append(category)
        if len(cat_els) >= 3:
            sub_cat = cat_els[2].get_text(strip=True)
            if sub_cat and len(sub_cat) <= 14 and sub_cat not in qd_tags:
                qd_tags.append(sub_cat)
        status_span = card.select_one(".author span")
        if status_span:
            st = status_span.get_text(strip=True)
            if st and len(st) <= 12:
                stats_parts.append(st)
                if st in ("连载", "连载中", "完本", "完结", "已完结"):
                    qd_status = "已完结" if "完" in st else "连载中"
        for total_p in card.select(".book-right-info .total p, .total p, .book-right-info .digital p"):
            for hidden_tag in total_p.select("style, script"):
                hidden_tag.decompose()
            tp = re.sub(r"\s+", "", total_p.get_text("", strip=True))
            tp = _QD_ANTI_SPIDER_GLYPH_RE.sub("", tp)
            # Skip broken anti-spider fragments where font decoding failed (e.g. bare "月票" with no number)
            if not tp or tp in ("月票", "推荐票", "总推荐", "周推荐", "总字数", "总点击", "点击"):
                continue
            if "@font-face" in tp or "qd_anti_spider" in tp:
                continue
            if tp not in stats_parts:
                stats_parts.append(tp[:30])
            if not qd_word_count:
                m_wc = re.search(r"(\d+(?:\.\d+)?万?字)", tp)
                if m_wc:
                    qd_word_count = m_wc.group(1)
                    qd_word_num = _parse_cn_int_metric(qd_word_count)
            if qd_ticket_num <= 0 and "月票" in tp:
                m_tk = re.search(r"(\d+(?:\.\d+)?[万亿]?)\s*月票|月票\s*(\d+(?:\.\d+)?[万亿]?)", tp)
                if m_tk:
                    qd_ticket_num = _parse_cn_int_metric(m_tk.group(1) or m_tk.group(2))
            if qd_recommend_num <= 0 and "推荐" in tp:
                m_rc = re.search(r"(\d+(?:\.\d+)?[万亿]?)\s*(?:总?推荐|周推荐|月推荐)|(?:总?推荐|推荐票)\s*(\d+(?:\.\d+)?[万亿]?)", tp)
                if m_rc:
                    qd_recommend_num = _parse_cn_int_metric(m_rc.group(1) or m_rc.group(2))
        if update_el:
            ut = update_el.get_text(" ", strip=True)
            if ut:
                stats_parts.append(ut[:50])
                qd_latest = ut[:100]
        if not qd_word_count:
            m_wc_all = re.search(r"(\d+(?:\.\d+)?万?字)", " ".join(stats_parts))
            if m_wc_all:
                qd_word_count = m_wc_all.group(1)
                qd_word_num = _parse_cn_int_metric(qd_word_count)
        if qd_status and qd_status not in qd_tags:
            qd_tags.append(qd_status)

        qd_detail_payload = json.dumps(
            {
                "tags": qd_tags[:8],
                "word_count": qd_word_count,
                "word_num": qd_word_num,
                "ticket_num": qd_ticket_num,
                "recommend_num": qd_recommend_num,
                "status": qd_status,
                "latest_chapter": qd_latest,
                "author": (author_el.get_text(strip=True) if author_el else "")[:40],
                "cover_url": cover_url,
            },
            ensure_ascii=False,
        )

        seen_titles.add(title)
        items.append(
            {
                "rank_num": len(items) + 1,
                "title": title[:60],
                "author": (author_el.get_text(strip=True) if author_el else "")[:40],
                "category": category[:30],
                "synopsis": (intro_el.get_text(" ", strip=True) if intro_el else "")[:600],
                "book_id": book_id,
                "book_url": book_url,
                "cover_url": cover_url,
                "stats_text": " · ".join(stats_parts)[:180],
                "detail_json": qd_detail_payload,
            }
        )

    if not items:
        m_cards = soup.select(".book-li, .book-layout, li.book-li")
        for card in m_cards:
            if len(items) >= top_n:
                break
            title_el = card.select_one("h4.book-title, .book-title, h2, h3")
            if not title_el:
                continue
            title = title_el.get_text(strip=True)
            if not title or len(title) > 50 or title in seen_titles:
                continue
            link_el = card if card.name == "a" else card.select_one("a[href*='/book/']")
            href = str(link_el.get("href") or "") if link_el else ""
            m = re.search(r"/book/(\d+)", href)
            bid = m.group(1) if m else ""
            book_url = f"{_QD_BASE}/book/{bid}/" if bid else ""

            img_el = card.select_one("img")
            cover_url = _normalize_img_url(
                str(img_el.get("data-src") or img_el.get("src") or "") if img_el else ""
            )
            if not cover_url and bid:
                cover_url = f"https://bookcover.yuewen.com/qdbimg/349573/{bid}/180"

            author_el = card.select_one(".book-author, .author")
            desc_el = card.select_one(".book-desc, p.intro, .desc")
            tag_els = card.select(".book-meta-r em, .tag-small, .book-meta em")
            tag_texts = [t.get_text(strip=True) for t in tag_els if t.get_text(strip=True)]
            category = tag_texts[0] if tag_texts else ""
            stats_text = " · ".join(tag_texts[1:3])
            m_wc_str = ""
            m_wn = 0
            m_status = ""
            m_tags: List[str] = []
            for tt in tag_texts:
                if "字" in tt and not m_wc_str:
                    m_wc_str = tt
                    m_wn = _parse_cn_int_metric(tt)
                elif tt in ("连载", "连载中", "完本", "完结", "已完结"):
                    m_status = "已完结" if "完" in tt else "连载中"
                elif len(tt) <= 14 and tt not in m_tags:
                    m_tags.append(tt)
            m_author = (author_el.get_text(strip=True) if author_el else "").replace("作者", "").strip()[:40]
            m_detail = json.dumps(
                {
                    "tags": m_tags[:8],
                    "word_count": m_wc_str,
                    "word_num": m_wn,
                    "status": m_status,
                    "author": m_author,
                    "cover_url": cover_url,
                },
                ensure_ascii=False,
            )

            seen_titles.add(title)
            items.append(
                {
                    "rank_num": len(items) + 1,
                    "title": title[:60],
                    "author": m_author,
                    "category": category[:30],
                    "synopsis": (desc_el.get_text(" ", strip=True) if desc_el else "")[:220],
                    "book_id": bid,
                    "book_url": book_url,
                    "cover_url": cover_url,
                    "stats_text": stats_text[:80],
                    "detail_json": m_detail,
                }
            )

    if not items:
        for a in soup.select("a[href*='/book/']"):
            if len(items) >= top_n:
                break
            if len(a.find_all(["p", "div", "h2", "h4"])) >= 2:
                continue
            title = a.get_text(strip=True)
            if not title or len(title) < 2 or len(title) > 36 or title in seen_titles:
                continue
            if any(skip in title for skip in ("书籍详情", "立即阅读", "加入书架", "免费试读", "月票", "万字")):
                continue
            href = str(a.get("href") or "")
            m = re.search(r"/book/(\d+)", href)
            if not m:
                continue
            bid = m.group(1)

            card = a.find_parent("li") or a.find_parent("article") or (a.parent.parent if (a.parent and a.parent.parent) else a.parent)
            author = ""
            category = ""
            synopsis = ""
            stats_text = ""
            cover_url = f"https://bookcover.yuewen.com/qdbimg/349573/{bid}/180"
            if card:
                author_el = card.select_one("a.name, a[href*='author'], .author a, [class*='author']")
                if author_el:
                    author = author_el.get_text(strip=True).replace("作者", "").strip()
                cat_el = card.select_one("a[href*='chanId'], a[href*='/all/'], .author a:nth-of-type(2), [class*='category'], [class*='type']")
                if cat_el:
                    ct = cat_el.get_text(strip=True)
                    if ct and ct != author and ct != title:
                        category = ct
                intro_el = card.select_one("p.intro, .intro, .book-desc, [class*='intro'], [class*='desc']")
                if intro_el:
                    synopsis = intro_el.get_text(" ", strip=True)
                upd_el = card.select_one("p.update, .update, [class*='update'], [class*='count'], [class*='total']")
                if upd_el:
                    stats_text = upd_el.get_text(" ", strip=True)
                img_el = card.select_one("img")
                if img_el:
                    cand_img = _normalize_img_url(str(img_el.get("data-original") or img_el.get("data-src") or img_el.get("src") or ""))
                    if cand_img:
                        cover_url = cand_img

            seen_titles.add(title)
            items.append(
                {
                    "rank_num": len(items) + 1,
                    "title": title[:60],
                    "author": author[:40],
                    "category": category[:30],
                    "synopsis": synopsis[:220],
                    "book_id": bid,
                    "book_url": f"{_QD_BASE}/book/{bid}/",
                    "cover_url": cover_url,
                    "stats_text": stats_text[:80],
                }
            )

    return items
