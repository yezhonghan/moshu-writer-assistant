"""Fanqie rank HTML, search metadata/API/JS builders, PUA decoding, and SEO plain-text parser."""

from datetime import datetime
import json
import logging
import re
import time
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import parse_qsl, quote, unquote, urlparse

from bs4 import BeautifulSoup

from .fanqie_font_decoder import (
    PUA_PATTERN,
    decode_fanqie_checked as _shared_decode_fanqie_checked,
    detect_fanqie_font_id,
)
from .rank_parser_common import (
    _FQ_BASE,
    _extract_fanqie_cover_map,
    _extract_search_keyword,
    _format_cn_count,
    _normalize_img_url,
    _normalize_title,
    _parse_cn_int_metric,
    _parse_float_metric,
    _strip_inline_highlight_tags,
    _update_url_query,
)

logger = logging.getLogger(__name__)

_FANQIE_SEARCH_SORTS: List[Tuple[str, str]] = [
    ("相关", "相关"),
    ("最新", "最新"),
    ("最热", "最热"),
]
_FANQIE_SEARCH_FILTER_GROUPS: List[Tuple[str, str, List[str]]] = [
    ("fq_time", "更新时间", ["全部", "过去三十分钟", "今天", "本周", "本月", "今年"]),
    ("fq_words", "字数", ["全部", "30万字以下", "30-50万", "50-100万", "100-200万"]),
    ("fq_status", "状态", ["全部", "已完结", "连载中"]),
]

_FQ_QUERY_TYPE_MAP: Dict[str, str] = {"相关": "0", "最新": "1", "最热": "2"}
_FQ_TIME_FILTER_MAP: Dict[str, str] = {
    "全部": "127",
    "过去三十分钟": "0",
    "今天": "1",
    "本周": "2",
    "本月": "3",
    "今年": "4",
}
_FQ_WORDS_FILTER_MAP: Dict[str, str] = {
    "全部": "127",
    "30万字以下": "0",
    "30-50万": "1",
    "50-100万": "2",
    "100-200万": "3",
    "200万以上": "4",
}
_FQ_STATUS_FILTER_MAP: Dict[str, str] = {"全部": "127", "已完结": "0", "连载中": "1"}



def _build_fanqie_warm_tab_fetch_js(params: Dict[str, str], top_n: int) -> str:
    """Build in-page Promise.all fetch script executed inside the warm signed Fanqie search tab."""
    kw = params.get("keyword") or ""
    qt = _FQ_QUERY_TYPE_MAP.get(params.get("fq_sort") or "相关", "0")
    ft = _FQ_TIME_FILTER_MAP.get(params.get("fq_time") or "全部", "127")
    fw = _FQ_WORDS_FILTER_MAP.get(params.get("fq_words") or "全部", "127")
    fs = _FQ_STATUS_FILTER_MAP.get(params.get("fq_status") or "全部", "127")
    filter_str = f"{ft},{fw},{fs},127"
    pages_needed = 2 if top_n > 10 else 1
    cfg_json = json.dumps(
        {
            "kw": kw,
            "query_type": qt,
            "filter": filter_str,
            "pages": pages_needed,
        },
        ensure_ascii=False,
    )
    return f"""(async () => {{
  const cfg = {cfg_json};
  const basePath = '/api/author/search/search_book/v1';
  const makeUrl = (pageIdx) =>
    basePath +
    '?filter=' + encodeURIComponent(cfg.filter) +
    '&page_count=10&page_index=' + pageIdx +
    '&query_type=' + encodeURIComponent(cfg.query_type) +
    '&query_word=' + encodeURIComponent(cfg.kw);
  const fetchOne = async (pageIdx) => {{
    const u = makeUrl(pageIdx);
    const ctrl = typeof AbortController === 'function' ? new AbortController() : null;
    const timer = ctrl ? setTimeout(() => ctrl.abort(), 3200) : null;
    try {{
      const r = await window.fetch(u, {{
        method: 'GET',
        credentials: 'include',
        headers: {{ Accept: 'application/json, text/plain, */*' }},
        ...(ctrl ? {{ signal: ctrl.signal }} : {{}}),
      }});
      const text = await r.text();
      return {{ status: r.status, text }};
    }} catch (e) {{
      return {{ status: 0, text: '', err: String(e || '') }};
    }} finally {{
      if (timer) clearTimeout(timer);
    }}
  }};
  const tasks = [];
  for (let i = 0; i < cfg.pages; i++) tasks.push(fetchOne(i));
  const results = await Promise.all(tasks);
  return JSON.stringify({{
    ok: results.some((x) => x.status === 200 && x.text && x.text.trim().startsWith('{{')),
    pages: results.map((x) => x.text || ''),
    statuses: results.map((x) => x.status || 0),
    filter: cfg.filter,
    query_type: cfg.query_type,
  }});
}})()"""


def _parse_fanqie_search_params(url: str) -> Dict[str, str]:
    parsed = urlparse(url)
    qs = dict(parse_qsl(parsed.query, keep_blank_values=False))
    kw = _extract_search_keyword(url, "fanqie")
    sort_val = (qs.get("fq_sort") or "相关").strip()
    if sort_val not in ("相关", "最新", "最热"):
        sort_val = "相关"
    time_val = (qs.get("fq_time") or "全部").strip()
    words_val = (qs.get("fq_words") or "全部").strip()
    status_val = (qs.get("fq_status") or "全部").strip()
    return {
        "keyword": kw,
        "base_url": f"{_FQ_BASE}/search/{quote(kw)}" if kw else url.split("?")[0],
        "fq_sort": sort_val,
        "fq_time": time_val,
        "fq_words": words_val,
        "fq_status": status_val,
    }


def build_fanqie_search_meta(url: str, total_text: str = "") -> Dict[str, Any]:
    params = _parse_fanqie_search_params(url)
    base_url = params["base_url"]
    cur_state = {
        "fq_sort": "" if params["fq_sort"] == "相关" else params["fq_sort"],
        "fq_time": "" if params["fq_time"] == "全部" else params["fq_time"],
        "fq_words": "" if params["fq_words"] == "全部" else params["fq_words"],
        "fq_status": "" if params["fq_status"] == "全部" else params["fq_status"],
    }

    def _make_url(override: Dict[str, Optional[str]]) -> str:
        merged: Dict[str, Optional[str]] = {k: (v or None) for k, v in cur_state.items()}
        merged.update(override)
        return _update_url_query(base_url, merged)

    sorts = [
        {
            "label": lbl,
            "value": val,
            "url": _make_url({"fq_sort": None if val == "相关" else val}),
            "active": params["fq_sort"] == val,
        }
        for val, lbl in _FANQIE_SEARCH_SORTS
    ]
    groups = []
    selected = []
    for key, grp_label, opts in _FANQIE_SEARCH_FILTER_GROUPS:
        cur_v = params[key]
        group_opts = []
        for opt in opts:
            is_act = cur_v == opt
            group_opts.append(
                {
                    "label": opt,
                    "value": opt,
                    "url": _make_url({key: None if opt == "全部" else opt}),
                    "active": is_act,
                }
            )
            if is_act and opt != "全部":
                selected.append(
                    {
                        "label": f"{grp_label}: {opt}",
                        "remove_url": _make_url({key: None}),
                    }
                )
        groups.append({"key": key, "label": grp_label, "options": group_opts})

    return {
        "platform": "fanqie",
        "keyword": params["keyword"],
        "total_text": total_text,
        "reset_url": base_url,
        "selected": selected,
        "groups": groups,
        "sorts": sorts,
    }


def _parse_fanqie_search_api_json(
    raw_json: str,
    top_n: int = 20,
    *,
    html: str = "",
    font_id: str = "",
    warn_threshold: float = 0.15,
) -> Tuple[List[Dict[str, Any]], str]:
    """Parse Fanqie /api/author/search/search_book/v1 JSON response."""
    items: List[Dict[str, Any]] = []
    total_text = ""
    if not raw_json or not raw_json.strip().startswith("{"):
        return items, total_text
    try:
        payload = json.loads(raw_json)
    except Exception:
        return items, total_text
    data = payload.get("data") if isinstance(payload, dict) else None
    if not isinstance(data, dict):
        return items, total_text
    total_cnt = data.get("total_count") or data.get("total")
    if total_cnt is not None:
        try:
            total_text = f"共 {int(total_cnt)} 项相关的结果"
        except Exception:
            pass
    raw_list = (
        data.get("search_book_data_list")
        or data.get("book_list")
        or data.get("list")
        or []
    )
    if not isinstance(raw_list, list):
        return items, total_text

    def _dec(v: Any) -> str:
        return decode_fanqie_checked(
            _strip_inline_highlight_tags(v),
            html=html,
            font_id=font_id,
            context="rank",
            warn_threshold=warn_threshold,
        ).strip()

    seen_ids = set()
    for row in raw_list:
        if len(items) >= top_n:
            break
        if not isinstance(row, dict):
            continue
        bid = str(row.get("book_id") or row.get("bookId") or "").strip()
        title = _dec(row.get("book_name") or row.get("bookName") or row.get("title") or "")
        if not bid or not title or bid in seen_ids:
            continue
        seen_ids.add(bid)

        author = _dec(row.get("author") or row.get("author_name") or "")
        raw_cat = _dec(row.get("category") or row.get("category_name") or "")
        cat_parts = [p.strip() for p in re.split(r"[,，·|/、]+", raw_cat) if p.strip()] if raw_cat else []
        category = cat_parts[0] if cat_parts else raw_cat
        synopsis = _dec(row.get("abstract") or row.get("book_abstract") or row.get("desc") or "")
        cover = _normalize_img_url(
            str(
                row.get("thumb_url")
                or row.get("thumb_uri")
                or row.get("thumbUri")
                or row.get("cover_url")
                or row.get("cover")
                or ""
            )
        )
        cs = row.get("creation_status") if row.get("creation_status") is not None else row.get("creationStatus")
        status_lbl = "已完结" if str(cs) in ("0", "2") else "连载中" if str(cs) == "1" else ""
        raw_wc_dec = _dec(row.get("word_count") or row.get("word_number") or "")
        wc_str = _format_cn_count(raw_wc_dec, suffix="字")
        word_num = _parse_cn_int_metric(raw_wc_dec)
        rc_raw = _dec(row.get("read_count") or row.get("readCount") or "")
        rc_str = _format_cn_count(rc_raw)
        read_num = _parse_cn_int_metric(rc_raw)
        score_raw = _dec(row.get("score") or "")
        score_num = _parse_float_metric(score_raw)
        serial_count = _parse_cn_int_metric(_dec(row.get("serial_count") or row.get("chapter_number") or row.get("chapter_count") or ""))
        avg_ch_words = int(round(word_num / serial_count)) if (word_num > 0 and serial_count > 0) else 0
        bookshelf_num = _parse_cn_int_metric(
            _dec(row.get("all_bookshelf_count") or row.get("add_bookshelf_count") or row.get("shelf_count") or row.get("collect_count") or "")
        )
        role = _dec(row.get("role") or "")[:40]
        raw_upd_ts = (
            row.get("last_chapter_time")
            or row.get("last_publish_time")
            or row.get("last_chapter_update_time")
            or row.get("update_time")
            or 0
        )
        try:
            update_ts = int(float(str(raw_upd_ts).strip()))
            if update_ts > 10**12:
                update_ts //= 1000
        except Exception:
            update_ts = 0
        raw_create_ts = row.get("create_time") or row.get("first_online_time") or 0
        create_ts = 0
        if raw_create_ts:
            try:
                create_ts = int(float(str(raw_create_ts).strip()))
                if create_ts > 10**12:
                    create_ts //= 1000
            except Exception:
                try:
                    create_ts = int(datetime.fromisoformat(str(raw_create_ts).strip().replace("Z", "+00:00")).timestamp())
                except Exception:
                    create_ts = 0
        first_ch_id = str(row.get("first_chapter_id") or "").strip()
        last_ch_id = str(row.get("last_chapter_id") or "").strip()
        last_ch = _dec(row.get("last_chapter_title") or row.get("lastChapterTitle") or "")

        stats_parts: List[str] = []
        if status_lbl:
            stats_parts.append(status_lbl)
        if wc_str:
            stats_parts.append(wc_str)
        if rc_str:
            stats_parts.append(f"{rc_str}人在读")
        if last_ch:
            stats_parts.append(f"最近更新：{last_ch[:40]}")

        tags_list: List[str] = []
        for cp in cat_parts:
            if cp and cp not in tags_list and len(tags_list) < 8:
                tags_list.append(cp)
        if status_lbl and status_lbl not in tags_list and len(tags_list) < 8:
            tags_list.append(status_lbl)
        raw_tags = row.get("tags")
        if isinstance(raw_tags, str) and raw_tags.strip():
            for t in re.split(r"[,，·\s]+", raw_tags.strip()):
                dt = _dec(t)
                if dt and dt not in tags_list and len(tags_list) < 8:
                    tags_list.append(dt)
        elif isinstance(raw_tags, list):
            for t in raw_tags:
                dt = _dec(t)
                if dt and dt not in tags_list and len(tags_list) < 8:
                    tags_list.append(dt)

        detail_payload = json.dumps(
            {
                "tags": tags_list,
                "word_count": wc_str,
                "word_num": word_num,
                "read_count": rc_str,
                "read_num": read_num,
                "bookshelf_num": bookshelf_num,
                "score": score_raw,
                "score_num": score_num,
                "serial_count": serial_count,
                "avg_chapter_words": avg_ch_words,
                "update_ts": update_ts,
                "create_ts": create_ts,
                "first_chapter_id": first_ch_id,
                "last_chapter_id": last_ch_id,
                "role": role,
                "status": status_lbl,
                "latest_chapter": last_ch[:100],
                "author": author[:40],
                "cover_url": cover,
                "detail_enriched": bool(synopsis and not synopsis.endswith(("...", "…", "……"))),
            },
            ensure_ascii=False,
        )
        items.append(
            {
                "rank_num": len(items) + 1,
                "title": title[:60],
                "author": author[:40],
                "category": category[:30],
                "synopsis": synopsis[:1500],
                "book_id": bid,
                "book_url": f"{_FQ_BASE}/page/{bid}",
                "cover_url": cover,
                "stats_text": " · ".join(stats_parts)[:180],
                "detail_json": detail_payload,
            }
        )
    return items, total_text


def _build_fanqie_search_post_ready_js(params: Dict[str, str], top_n: int) -> str:
    """Build CDP async script to apply Fanqie sort/filters, paginate if needed, and extract search cards."""
    cfg_json = json.dumps(
        {
            "sort": params.get("fq_sort") or "相关",
            "time": params.get("fq_time") or "全部",
            "words": params.get("fq_words") or "全部",
            "status": params.get("fq_status") or "全部",
            "topN": max(1, min(30, int(top_n))),
        },
        ensure_ascii=False,
    )
    return f"""(async () => {{
  const cfg = {cfg_json};
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const norm = (s) => (s || '').replace(/\\s+/g, ' ').trim();
  const isVisible = (el) => {{
    if (!el) return false;
    const rect = el.getBoundingClientRect();
    return rect.width > 0 && rect.height > 0;
  }};
  const getBookIds = () => {{
    const ids = [];
    const seen = new Set();
    for (const a of document.querySelectorAll('a[href*="/page/"]')) {{
      const m = (a.getAttribute('href') || '').match(/\\/page\\/(\\d+)/);
      if (m && !seen.has(m[1])) {{
        seen.add(m[1]);
        ids.push(m[1]);
      }}
    }}
    return ids;
  }};
  const getXhrCount = () => (Array.isArray(window.__moshu_fq_search_resps) ? window.__moshu_fq_search_resps.length : 0);
  const countCapturedBooks = (startIdx = 0) => {{
    if (!Array.isArray(window.__moshu_fq_search_resps)) return 0;
    const ids = new Set();
    for (const r of window.__moshu_fq_search_resps.slice(startIdx)) {{
      try {{
        const obj = JSON.parse(r.text || '{{}}');
        const list = (obj.data && (obj.data.search_book_data_list || obj.data.book_list || obj.data.list)) || [];
        for (const it of list) {{
          const bid = it && (it.book_id || it.bookId);
          if (bid) ids.add(String(bid));
        }}
      }} catch (_) {{}}
    }}
    return ids.size;
  }};
  const waitListChange = async (prevSig, prevXhrLen, maxMs = 1500) => {{
    const t0 = Date.now();
    while (Date.now() - t0 < maxMs) {{
      await sleep(30);
      if (getXhrCount() > prevXhrLen) {{
        await sleep(15);
        return true;
      }}
      const ids = getBookIds();
      const bodyTxt = (document.body && document.body.innerText) || '';
      const tm = bodyTxt.match(/共\\s*(\\d+)\\s*项/);
      const sig = ids.slice(0, 3).join(',') + '|' + (tm ? tm[1] : '');
      if (sig && sig !== prevSig && (ids.length > 0 || (tm && tm[1] === '0'))) {{
        await sleep(20);
        return true;
      }}
    }}
    return false;
  }};
  const findClickableByExactText = (root, text) => {{
    const cands = [];
    for (const el of (root || document).querySelectorAll('a, button, span, div, li')) {{
      if (!isVisible(el)) continue;
      if (norm(el.innerText) !== text) continue;
      if (el.children.length > 2) continue;
      cands.push(el);
    }}
    if (!cands.length) return null;
    cands.sort((a, b) => a.innerHTML.length - b.innerHTML.length);
    return cands[0];
  }};
  const clickFilterOption = async (rowLabel, optText) => {{
    if (!optText || optText === '全部') return;
    const prevSig = getBookIds().slice(0, 3).join(',') + '|' + (((document.body.innerText || '').match(/共\\s*(\\d+)\\s*项/) || [])[1] || '');
    const prevXhr = getXhrCount();
    let rowEl = null;
    for (const el of document.querySelectorAll('div, li, section')) {{
      if (!isVisible(el)) continue;
      const t = norm(el.innerText);
      if (t.includes(rowLabel) && t.includes(optText) && t.length < 220) {{
        if (!rowEl || t.length < norm(rowEl.innerText).length) rowEl = el;
      }}
    }}
    const target = findClickableByExactText(rowEl || document, optText);
    if (target) {{
      target.click();
      await waitListChange(prevSig, prevXhr, 1800);
    }}
  }};

  const waitInitialBooks = async (maxMs = 650) => {{
    const t0 = Date.now();
    while (Date.now() - t0 < maxMs) {{
      if (getXhrCount() > 0 || getBookIds().length > 0 || window.__moshu_fq_search_empty_confirmed) return true;
      await sleep(30);
    }}
    return getXhrCount() > 0 || getBookIds().length > 0;
  }};
  await waitInitialBooks(650);

  const hasCustomFilter =
    (cfg.sort && cfg.sort !== '相关') ||
    (cfg.time && cfg.time !== '全部') ||
    (cfg.words && cfg.words !== '全部') ||
    (cfg.status && cfg.status !== '全部');

  if (cfg.sort && cfg.sort !== '相关') {{
    const prevSig = getBookIds().slice(0, 3).join(',') + '|' + (((document.body.innerText || '').match(/共\\s*(\\d+)\\s*项/) || [])[1] || '');
    const prevXhr = getXhrCount();
    const sortEl = findClickableByExactText(document, cfg.sort);
    if (sortEl) {{
      sortEl.click();
      await waitListChange(prevSig, prevXhr, 1900);
    }}
  }}

  const needFilter = (cfg.time && cfg.time !== '全部') || (cfg.words && cfg.words !== '全部') || (cfg.status && cfg.status !== '全部');
  if (needFilter) {{
    if (!findClickableByExactText(document, '已完结') && !findClickableByExactText(document, '30-50万')) {{
      for (const el of document.querySelectorAll('button, span, div, a')) {{
        if (!isVisible(el)) continue;
        const t = norm(el.innerText);
        if ((t === '筛选' || t.startsWith('筛选')) && t.length <= 6 && el.children.length <= 2) {{
          el.click();
          await sleep(80);
          break;
        }}
      }}
    }}
    await clickFilterOption('更新时间', cfg.time);
    await clickFilterOption('字数', cfg.words);
    await clickFilterOption('状态', cfg.status);
  }}
  const activeStartXhrIdx = hasCustomFilter ? Math.max(0, getXhrCount() - 1) : 0;

  const extractCurrentPage = () => {{
    const out = [];
    const seen = new Set();
    const anchors = Array.from(document.querySelectorAll('a[href*="/page/"]'));
    for (const a of anchors) {{
      const href = a.getAttribute('href') || '';
      const m = href.match(/\\/page\\/(\\d+)/);
      if (!m) continue;
      const bid = m[1];
      if (seen.has(bid)) continue;

      let card = a;
      for (let d = 0; d < 7 && card && card.parentElement; d++) {{
        const p = card.parentElement;
        const pt = norm(p.innerText);
        const pageLinks = new Set(
          Array.from(p.querySelectorAll('a[href*="/page/"]'))
            .map((x) => ((x.getAttribute('href') || '').match(/\\/page\\/(\\d+)/) || [])[1])
            .filter(Boolean)
        );
        if (pageLinks.size > 1) break;
        card = p;
        if (pt.includes('作者') || pt.includes('最近更新') || pt.includes('立即阅读')) {{
          if (pt.length >= 30) break;
        }}
      }}
      if (!card) continue;

      let title = '';
      for (const ta of card.querySelectorAll('a[href*="/page/"]')) {{
        const t = norm(ta.innerText);
        if (t && t.length >= 2 && t.length <= 60 && !/^(立即阅读|开始阅读|加入书架|继续阅读)$/.test(t)) {{
          title = t;
          break;
        }}
      }}
      if (!title) {{
        const h = card.querySelector('h1, h2, h3, h4, [class*="title"]');
        if (h) title = norm(h.innerText);
      }}
      if (!title || title.length < 2) continue;

      let coverUrl = '';
      for (const img of card.querySelectorAll('img')) {{
        const src = img.getAttribute('data-src') || img.getAttribute('data-original') || img.getAttribute('src') || '';
        if (src && !src.startsWith('data:') && !/svg|placeholder|default|loading/i.test(src)) {{
          coverUrl = src.startsWith('//') ? ('https:' + src) : src;
          break;
        }}
      }}

      const lines = (card.innerText || '').split(/\\n+/).map((x) => norm(x)).filter(Boolean);
      let author = '';
      let category = '';
      let statsParts = [];
      let synopsis = '';
      for (const ln of lines) {{
        if (ln === title || ln === '立即阅读' || ln === '开始阅读') continue;
        if (/^作者[：:]/.test(ln)) {{
          const mAuth = ln.match(/^作者[：:]\\s*(.+)$/);
          if (mAuth) author = mAuth[1].trim();
          continue;
        }}
        if (/(?:已完结|连载中)/.test(ln) && ln.length < 60 && !category) {{
          const segs = ln.split(/[·|]/).map((x) => x.trim()).filter(Boolean);
          for (const s of segs) {{
            if (s === '已完结' || s === '连载中') statsParts.push(s);
            else if (!category) category = s;
          }}
          continue;
        }}
        if (/(?:万字|人在读|万人在读)/.test(ln) && ln.length < 60) {{
          statsParts.push(ln);
          continue;
        }}
        if (/^最近更新/.test(ln)) {{
          statsParts.push(ln.replace(/>\\s*$/, '').trim());
          continue;
        }}
        if (/^\\d{{4}}-\\d{{2}}-\\d{{2}}/.test(ln)) continue;
        if (ln.length > synopsis.length && ln.length >= 12) {{
          synopsis = ln;
        }}
      }}

      seen.add(bid);
      out.push({{
        book_id: bid,
        title,
        author,
        category,
        synopsis,
        cover_url: coverUrl,
        stats_text: statsParts.join(' · '),
      }});
    }}
    return out;
  }};

  const allItems = [];
  const seenIds = new Set();
  const appendPage = () => {{
    for (const it of extractCurrentPage()) {{
      if (!seenIds.has(it.book_id)) {{
        seenIds.add(it.book_id);
        allItems.push(it);
      }}
    }}
  }};

  appendPage();

  const curCount = Math.max(allItems.length, countCapturedBooks(activeStartXhrIdx));
  if (cfg.topN > 10 && curCount >= 8 && curCount < cfg.topN) {{
    const prevSig = getBookIds().slice(0, 3).join(',') + '|p1';
    const prevXhr = getXhrCount();
    let nextBtn = null;
    for (const el of document.querySelectorAll('button, a, li, span, div')) {{
      if (!isVisible(el) || el.children.length > 2) continue;
      const t = norm(el.innerText);
      const cls = String(el.className || '');
      const pCls = String(el.parentElement ? el.parentElement.className : '');
      if (t === '2' && /page|pagin|arco|byte|muye/i.test(cls + ' ' + pCls)) {{
        nextBtn = el;
        break;
      }}
      if (t === '下一页') {{
        nextBtn = el;
        break;
      }}
    }}
    if (nextBtn) {{
      nextBtn.click();
      await waitListChange(prevSig, prevXhr, 1900);
      appendPage();
    }}
  }}

  const bodyTxt = (document.body && document.body.innerText) || '';
  const totalMatch = bodyTxt.match(/共\\s*\\d+\\s*项相关的结果|共\\s*\\d+\\s*项/);
  const captured = Array.isArray(window.__moshu_fq_search_resps)
    ? window.__moshu_fq_search_resps.slice(activeStartXhrIdx).map((x) => x.text)
    : [];
  const xhrEmptyConfirmed = Boolean(window.__moshu_fq_search_empty_confirmed);
  const isEmpty = allItems.length === 0 && captured.length === 0 && (xhrEmptyConfirmed || /共\\s*0\\s*项|没有找到相关|暂无搜索结果/.test(bodyTxt));
  return JSON.stringify({{
    items: allItems.slice(0, cfg.topN),
    captured_jsons: captured,
    total_text: totalMatch ? norm(totalMatch[0]) : '',
    is_empty: isEmpty,
    xhr_empty_confirmed: xhrEmptyConfirmed,
  }});
}})()"""


def decode_fanqie_checked(
    raw: Any,
    *,
    html: str = "",
    font_id: str = "",
    context: str = "rank",
    warn_threshold: float = 0.15,
) -> str:
    """Fanqie PUA decode with quality gate and dynamic font fallback."""
    return _shared_decode_fanqie_checked(
        raw,
        html=html,
        font_id=font_id,
        context=context,
        warn_threshold=warn_threshold,
        logger_obj=logger,
    )


def parse_fanqie_rank_html(html: str, top_n: int = 20) -> List[Dict[str, Any]]:
    """Structured DOM / __INITIAL_STATE__ extractor for Fanqie rank pages (with PUA font decoding, cover & stats)."""
    items: List[Dict[str, Any]] = []
    seen_titles = set()
    fq_font = detect_fanqie_font_id(html, context="rank")

    def _fq(raw: Any) -> str:
        cleaned = _strip_inline_highlight_tags(raw)
        return decode_fanqie_checked(cleaned, html=html, font_id=fq_font, context="rank")

    state_match = re.search(r"window\.__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>", html)
    if state_match:
        try:
            state_data = json.loads(state_match.group(1))
            stack: List[Any] = [state_data]
            while stack and len(items) < top_n:
                cur = stack.pop()
                if isinstance(cur, dict):
                    bname = cur.get("bookName") or cur.get("book_name") or cur.get("title")
                    bid = cur.get("bookId") or cur.get("book_id")
                    if bname and bid and isinstance(bname, str):
                        clean_name = _fq(bname)
                        if clean_name and len(clean_name) >= 2 and clean_name not in seen_titles:
                            seen_titles.add(clean_name)
                            cover = _normalize_img_url(
                                str(
                                    cur.get("thumbUri")
                                    or cur.get("thumb_uri")
                                    or cur.get("thumbUrl")
                                    or cur.get("thumb_url")
                                    or cur.get("coverUrl")
                                    or cur.get("cover")
                                    or ""
                                )
                            )
                            stats_parts = []
                            rc = cur.get("readCount") or cur.get("read_count")
                            wc = cur.get("wordNumber") or cur.get("word_number") or cur.get("word_count")
                            score_val = _fq(cur.get("score") or "")
                            score_num = _parse_float_metric(score_val)
                            wc_str = ""
                            word_num = 0
                            read_num = 0
                            if rc:
                                raw_rc = _fq(rc)
                                read_num = _parse_cn_int_metric(raw_rc)
                                stats_parts.append(f"在读 {raw_rc}")
                            if wc:
                                raw_wc = _fq(wc)
                                word_num = _parse_cn_int_metric(raw_wc)
                                wc_str = raw_wc if raw_wc.endswith("字") else f"{raw_wc}字"
                                stats_parts.append(wc_str)
                            raw_syn = _fq(cur.get("abstract") or cur.get("book_abstract") or cur.get("desc") or "")
                            raw_cat = _fq(cur.get("category") or cur.get("categoryName") or cur.get("category_name") or "")[:30]
                            raw_status = ""
                            cs = cur.get("creationStatus") if cur.get("creationStatus") is not None else cur.get("creation_status")
                            if str(cs) in ("0", "2"):
                                raw_status = "已完结"
                            elif str(cs) == "1":
                                raw_status = "连载中"
                            raw_tags: List[str] = []
                            if raw_cat:
                                raw_tags.append(raw_cat)
                            if raw_status:
                                raw_tags.append(raw_status)
                            if score_val and score_val not in ("0", "0.0"):
                                raw_tags.append(f"{score_val}分")
                            extra_tags = cur.get("tags") or cur.get("tagList")
                            if isinstance(extra_tags, str) and extra_tags.strip():
                                for tg in re.split(r"[,，·|/、\s]+", extra_tags.strip()):
                                    dtg = _fq(tg)
                                    if dtg and dtg not in raw_tags and len(raw_tags) < 8:
                                        raw_tags.append(dtg)
                            elif isinstance(extra_tags, list):
                                for tg in extra_tags:
                                    dtg = _fq(tg.get("Name") or tg.get("name") or "" if isinstance(tg, dict) else tg)
                                    if dtg and dtg not in raw_tags and len(raw_tags) < 8:
                                        raw_tags.append(dtg)
                            fq_serial = _parse_cn_int_metric(_fq(cur.get("serialCount") or cur.get("serial_count") or cur.get("chapterNumber") or ""))
                            fq_avg_ch = int(round(word_num / fq_serial)) if (word_num > 0 and fq_serial > 0) else 0
                            fq_shelf = _parse_cn_int_metric(_fq(cur.get("addBookshelfCount") or cur.get("add_bookshelf_count") or cur.get("shelfCount") or ""))
                            fq_role = _fq(cur.get("role") or "")[:40]
                            raw_fq_ut = cur.get("lastChapterUpdateTime") or cur.get("last_chapter_update_time") or cur.get("updateTime") or 0
                            try:
                                fq_ut = int(float(str(raw_fq_ut).strip()))
                                if fq_ut > 10**12:
                                    fq_ut //= 1000
                            except Exception:
                                fq_ut = 0
                            raw_fq_ct = cur.get("createTime") or cur.get("create_time") or 0
                            try:
                                fq_ct = int(float(str(raw_fq_ct).strip()))
                                if fq_ct > 10**12:
                                    fq_ct //= 1000
                            except Exception:
                                fq_ct = 0
                            detail_payload = json.dumps(
                                {
                                    "tags": raw_tags[:8],
                                    "word_count": wc_str,
                                    "word_num": word_num,
                                    "read_num": read_num,
                                    "bookshelf_num": fq_shelf,
                                    "score": score_val,
                                    "score_num": score_num,
                                    "serial_count": fq_serial,
                                    "avg_chapter_words": fq_avg_ch,
                                    "update_ts": fq_ut,
                                    "create_ts": fq_ct,
                                    "role": fq_role,
                                    "status": raw_status,
                                    "latest_chapter": _fq(cur.get("lastChapterTitle") or cur.get("last_chapter_title") or "")[:100],
                                    "detail_enriched": bool(raw_syn and not raw_syn.endswith(("...", "…", "……"))),
                                },
                                ensure_ascii=False,
                            )
                            items.append(
                                {
                                    "rank_num": len(items) + 1,
                                    "title": clean_name[:60],
                                    "author": _fq(cur.get("author") or cur.get("authorName") or cur.get("author_name") or "")[:40],
                                    "category": raw_cat,
                                    "synopsis": raw_syn[:1500],
                                    "book_id": str(bid),
                                    "book_url": f"{_FQ_BASE}/page/{bid}",
                                    "cover_url": cover,
                                    "stats_text": " · ".join(stats_parts)[:180],
                                    "detail_json": detail_payload,
                                }
                            )
                    for v in cur.values():
                        if isinstance(v, (dict, list)):
                            stack.append(v)
                elif isinstance(cur, list):
                    for v in reversed(cur):
                        if isinstance(v, (dict, list)):
                            stack.append(v)
        except Exception:
            pass

    if items:
        return items[:top_n]

    cover_map = _extract_fanqie_cover_map(html)
    soup = BeautifulSoup(html, "html.parser")
    card_nodes = soup.select(
        ".rank-book-item, .muye-rank-book-list-item, [class*='rank-book-item'], "
        ".search-book-item, .muye-search-book-item, [class*='search-book-item'], .search-book-list .book-item"
    )
    for card in card_nodes:
        if len(items) >= top_n:
            break
        title_a = None
        title = ""
        for cand_a in card.select(".title a, .book-title a, .book-info-title a, [class*='title'] a, a[href*='/page/']"):
            cand_t = _fq(cand_a.get_text("", strip=True))
            if cand_t and 2 <= len(cand_t) <= 50:
                title_a = cand_a
                title = cand_t
                break
        if not title_a or not title or title in seen_titles:
            continue
        href = str(title_a.get("href") or "")
        if "/page/" not in href:
            alt_a = card.select_one("a[href*='/page/']")
            if alt_a:
                href = str(alt_a.get("href") or "")
        m = re.search(r"/page/(\d+)", href)
        bid = m.group(1) if m else ""
        cover_url = cover_map.get(bid, "")
        if not cover_url:
            for img_el in card.select("img"):
                for attr in ("data-src", "data-original", "data-lazy-src", "src"):
                    cand = _normalize_img_url(str(img_el.get(attr) or ""))
                    if cand:
                        cover_url = cand
                        break
                if cover_url:
                    break
        author_el = card.select_one(".author, [class*='author']")
        desc_el = card.select_one(".desc, .abstract, [class*='desc'], [class*='abstract']")
        cat_el = card.select_one(".category, .tag, [class*='category']")
        footer_el = card.select_one(".book-item-footer, .footer, [class*='footer'], [class*='status'], [class*='count']")
        footer_text = _fq(footer_el.get_text(" | ", strip=True) if footer_el else "")
        seen_titles.add(title)
        items.append(
            {
                "rank_num": len(items) + 1,
                "title": title[:60],
                "author": _fq(author_el.get_text(strip=True) if author_el else "").replace("作者：", "").strip()[:40],
                "category": _fq(cat_el.get_text(strip=True) if cat_el else "")[:30],
                "synopsis": _fq(desc_el.get_text(" ", strip=True) if desc_el else "")[:600],
                "book_id": bid,
                "book_url": f"{_FQ_BASE}/page/{bid}" if bid else "",
                "cover_url": cover_url,
                "stats_text": footer_text[:180],
            }
        )

    if items:
        return items[:top_n]

    for a in soup.select("a[href*='/page/']"):
        if len(items) >= top_n:
            break
        if len(a.find_all(["p", "div"])) >= 2:
            continue
        title = _fq(a.get_text(strip=True))
        if not title or len(title) < 2 or len(title) > 40 or title in seen_titles:
            continue
        href = str(a.get("href") or "")
        m = re.search(r"/page/(\d+)", href)
        if not m:
            continue
        bid = m.group(1)
        container = a.parent.parent if (a.parent and a.parent.parent) else a.parent
        img_el = container.select_one("img") if container else None
        cover_url = _normalize_img_url(str(img_el.get("src") or "") if img_el else "")
        parent_text = _fq(container.get_text(" ", strip=True) if container else "")
        seen_titles.add(title)
        items.append(
            {
                "rank_num": len(items) + 1,
                "title": title[:60],
                "author": "",
                "category": "",
                "synopsis": parent_text.replace(title, "").strip()[:180],
                "book_id": bid,
                "book_url": f"{_FQ_BASE}/page/{bid}",
                "cover_url": cover_url,
                "stats_text": "",
            }
        )

    return items[:top_n]


def _parse_fanqie_mobile_search_json(raw_json: str) -> List[Dict[str, Any]]:
    """Extract normalized book candidates (with numeric word_num/read_num/update_ts) from Fanqie App search JSON."""
    if not raw_json or not raw_json.strip().startswith("{"):
        return []
    try:
        payload = json.loads(raw_json)
    except Exception:
        return []
    if not isinstance(payload, dict):
        return []

    items: List[Dict[str, Any]] = []
    seen_ids = set()
    stack: List[Any] = [payload]
    visited = 0
    while stack and visited < 5000:
        cur = stack.pop()
        visited += 1
        if isinstance(cur, list):
            for elem in reversed(cur):
                if isinstance(elem, (dict, list)):
                    stack.append(elem)
            continue
        if not isinstance(cur, dict):
            continue

        bid = str(cur.get("book_id") or cur.get("bookId") or "").strip()
        raw_name = cur.get("book_name") or cur.get("bookName")
        if bid and raw_name and isinstance(raw_name, str) and bid not in seen_ids:
            title = decode_fanqie_checked(_strip_inline_highlight_tags(raw_name), context="rank").strip()
            if title and len(title) >= 1:
                seen_ids.add(bid)
                author = decode_fanqie_checked(
                    _strip_inline_highlight_tags(cur.get("author") or cur.get("author_name") or ""),
                    context="rank",
                ).strip()
                category = decode_fanqie_checked(
                    _strip_inline_highlight_tags(cur.get("category") or cur.get("category_name") or ""),
                    context="rank",
                ).strip()
                synopsis = decode_fanqie_checked(
                    _strip_inline_highlight_tags(
                        cur.get("book_abstract_v2") or cur.get("abstract") or cur.get("book_abstract") or cur.get("desc") or ""
                    ),
                    context="rank",
                ).strip()
                cover = _normalize_img_url(
                    str(
                        cur.get("thumb_url")
                        or cur.get("thumb_uri")
                        or cur.get("thumbUri")
                        or cur.get("cover_url")
                        or ""
                    )
                )
                cs = cur.get("creation_status") if cur.get("creation_status") is not None else cur.get("creationStatus")
                status_lbl = "已完结" if str(cs) in ("0", "2") else "连载中" if str(cs) == "1" else ""
                raw_wc = cur.get("word_number") or cur.get("word_count") or ""
                try:
                    word_num = int(float(str(raw_wc).strip()))
                except Exception:
                    word_num = 0
                wc_str = _format_cn_count(raw_wc, suffix="字")
                raw_rc = cur.get("read_count") or cur.get("readCount") or ""
                try:
                    read_num = int(float(str(raw_rc).strip()))
                except Exception:
                    read_num = 0
                rc_str = _format_cn_count(raw_rc)
                score_raw = str(cur.get("score") or "").strip()
                score_num = _parse_float_metric(score_raw)
                score_count = _parse_cn_int_metric(cur.get("score_count") or cur.get("comment_count") or 0)
                serial_count = _parse_cn_int_metric(cur.get("serial_count") or cur.get("chapter_number") or 0)
                avg_ch_words = int(round(word_num / serial_count)) if (word_num > 0 and serial_count > 0) else 0
                bookshelf_num = _parse_cn_int_metric(
                    cur.get("all_bookshelf_count") or cur.get("add_bookshelf_count") or cur.get("shelf_count") or 0
                )
                role_str = decode_fanqie_checked(_strip_inline_highlight_tags(cur.get("role") or ""), context="rank").strip()[:40]
                last_ch = decode_fanqie_checked(
                    _strip_inline_highlight_tags(cur.get("last_chapter_title") or cur.get("lastChapterTitle") or ""),
                    context="rank",
                ).strip()
                raw_ts = (
                    cur.get("last_chapter_time")
                    or cur.get("last_publish_time")
                    or cur.get("last_chapter_update_time")
                    or cur.get("update_time")
                    or 0
                )
                try:
                    update_ts = int(float(str(raw_ts).strip()))
                    if update_ts > 10**12:
                        update_ts = update_ts // 1000
                except Exception:
                    update_ts = 0

                stats_parts: List[str] = []
                if status_lbl:
                    stats_parts.append(status_lbl)
                if wc_str:
                    stats_parts.append(wc_str)
                if rc_str:
                    stats_parts.append(f"{rc_str}人在读")
                if score_raw and score_raw not in ("0", "0.0"):
                    stats_parts.append(f"{score_raw}分")
                if last_ch:
                    stats_parts.append(f"最近更新：{last_ch[:40]}")

                tags_list: List[str] = []
                if category:
                    tags_list.append(category)
                if status_lbl:
                    tags_list.append(status_lbl)
                if score_raw and score_raw not in ("0", "0.0"):
                    tags_list.append(f"{score_raw}分")
                raw_tags = cur.get("tags") or cur.get("tag_list")
                if isinstance(raw_tags, str) and raw_tags.strip():
                    for tg in re.split(r"[,，·|/、\s]+", raw_tags.strip()):
                        dtg = decode_fanqie_checked(tg, context="rank").strip()
                        if dtg and dtg not in tags_list and len(tags_list) < 8:
                            tags_list.append(dtg)
                elif isinstance(raw_tags, list):
                    for tg in raw_tags:
                        dtg = decode_fanqie_checked(str(tg.get("Name") or tg.get("name") or "") if isinstance(tg, dict) else str(tg), context="rank").strip()
                        if dtg and dtg not in tags_list and len(tags_list) < 8:
                            tags_list.append(dtg)

                detail_payload = json.dumps(
                    {
                        "tags": tags_list,
                        "word_count": wc_str,
                        "word_num": word_num,
                        "read_count": rc_str,
                        "read_num": read_num,
                        "bookshelf_num": bookshelf_num,
                        "score": score_raw,
                        "score_num": score_num,
                        "score_count": score_count,
                        "serial_count": serial_count,
                        "avg_chapter_words": avg_ch_words,
                        "update_ts": update_ts,
                        "role": role_str,
                        "status": status_lbl,
                        "latest_chapter": last_ch[:100],
                        "author": author[:40],
                        "cover_url": cover,
                        "detail_enriched": bool(synopsis and not synopsis.endswith(("...", "…", "……"))),
                    },
                    ensure_ascii=False,
                )
                items.append(
                    {
                        "rank_num": len(items) + 1,
                        "title": title[:60],
                        "author": author[:40],
                        "category": category[:30],
                        "synopsis": synopsis[:1500],
                        "book_id": bid,
                        "book_url": f"{_FQ_BASE}/page/{bid}",
                        "cover_url": cover,
                        "stats_text": " · ".join(stats_parts)[:180],
                        "detail_json": detail_payload,
                        "_word_num": word_num,
                        "_read_num": read_num,
                        "_update_ts": update_ts,
                        "_status": status_lbl,
                    }
                )
        for v in cur.values():
            if isinstance(v, (dict, list)):
                stack.append(v)
    return items


def _apply_fanqie_search_filters_and_sort(
    raw_items: List[Dict[str, Any]],
    params: Dict[str, str],
    top_n: int,
) -> List[Dict[str, Any]]:
    """Apply Fanqie search UI filters (更新时间/字数/状态) & sort (相关/最新/最热) deterministically."""
    now_ts = int(time.time())
    time_f = params.get("fq_time") or "全部"
    words_f = params.get("fq_words") or "全部"
    status_f = params.get("fq_status") or "全部"
    sort_f = params.get("fq_sort") or "相关"

    time_window_sec = {
        "过去三十分钟": 1800,
        "今天": 86400,
        "本周": 7 * 86400,
        "本月": 30 * 86400,
        "今年": 365 * 86400,
    }.get(time_f, 0)

    filtered: List[Dict[str, Any]] = []
    for it in raw_items:
        if status_f != "全部" and it.get("_status") and it.get("_status") != status_f:
            continue
        wn = int(it.get("_word_num") or 0)
        if words_f == "30万字以下" and wn > 0 and wn >= 300000:
            continue
        elif words_f == "30-50万" and wn > 0 and not (300000 <= wn <= 500000):
            continue
        elif words_f == "50-100万" and wn > 0 and not (500000 <= wn <= 1000000):
            continue
        elif words_f == "100-200万" and wn > 0 and not (1000000 <= wn <= 2000000):
            continue
        if time_window_sec > 0:
            uts = int(it.get("_update_ts") or 0)
            if uts > 0 and (now_ts - uts) > time_window_sec:
                continue
        filtered.append(it)

    if sort_f == "最新":
        filtered.sort(key=lambda x: int(x.get("_update_ts") or 0), reverse=True)
    elif sort_f == "最热":
        filtered.sort(key=lambda x: int(x.get("_read_num") or 0), reverse=True)

    cleaned: List[Dict[str, Any]] = []
    for idx, it in enumerate(filtered[:top_n], start=1):
        row = {k: v for k, v in it.items() if not k.startswith("_")}
        row["rank_num"] = idx
        cleaned.append(row)
    return cleaned


_FANQIE_BOGUS_AUTHOR_TOKENS = (
    "番茄",
    "番茄小说",
    "完整版在线免费阅读",
    "完整版",
    "免费阅读",
    "在线阅读",
    "最新章节",
    "小说官网",
    "未知作者",
)


def _is_bogus_fanqie_author(author: str, title: str = "") -> bool:
    """Reject empty, PUA-corrupted, SEO boilerplate, or title-echo strings mistakenly parsed as author."""
    au = (author or "").strip()
    if not au:
        return True
    if PUA_PATTERN.search(au):
        return True
    if au in _FANQIE_BOGUS_AUTHOR_TOKENS or any(
        tok in au for tok in ("完整版", "免费阅读", "在线阅读", "最新章节", "小说官网")
    ):
        return True
    na = _normalize_title(au)
    nt = _normalize_title(title)
    if not na:
        return True
    if nt and (na == nt or (len(nt) >= 4 and (nt in na or (na in nt and len(na) >= len(nt) - 2)))):
        return True
    return False


_FQ_SEO_PREFIX_RE = re.compile(
    r"^番茄小说提供(?:《[^》]{1,60}》|[^。！!？?\n]{1,70}?(?:完整版在线免费阅读|在线免费阅读|完整版在线阅读|在线阅读))[^。！!？?\n]{0,60}[。！!？?]\s*(?:精彩小说尽在番茄小说网[。.]?\s*)?"
)


def _strip_fanqie_seo_prefix(text: str) -> str:
    if not text:
        return ""
    return _FQ_SEO_PREFIX_RE.sub("", text.strip()).strip()


def _is_incomplete_fanqie_synopsis(syn: str) -> bool:
    s = (syn or "").strip()
    if not s or len(s) < 35:
        return True
    if s.startswith("番茄小说提供") or "精彩小说尽在番茄小说网" in s:
        return True
    if s.endswith(("...", "…", "……")):
        return True
    return False


def _extract_fanqie_page_seo_plain(html: str, book_id: str = "") -> Dict[str, Any]:
    """Fast regex + __INITIAL_STATE__ plain-text UTF-8 extractor for Fanqie `/page/{id}` (zero BeautifulSoup)."""
    out: Dict[str, Any] = {
        "title": "",
        "author": "",
        "synopsis": "",
        "synopsis_from_meta": False,
        "cover_url": "",
        "tags": [],
        "word_count": "",
        "word_num": 0,
        "read_num": 0,
        "bookshelf_num": 0,
        "score_num": 0.0,
        "serial_count": 0,
        "avg_chapter_words": 0,
        "update_ts": 0,
        "create_ts": 0,
        "role": "",
        "status": "",
    }
    if not html:
        return out

    # 1. Inspect window.__INITIAL_STATE__ first (cleanest cover_url, tags, authorName, wordNumber)
    if "__INITIAL_STATE__" in html:
        m_st = re.search(r"window\.__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>", html)
        if m_st:
            try:
                st_obj = json.loads(m_st.group(1))
                stack: List[Any] = [st_obj]
                seen_tags: set[str] = set()
                while stack:
                    cur = stack.pop()
                    if isinstance(cur, dict):
                        if not out["title"]:
                            bn = str(cur.get("bookName") or cur.get("book_name") or "").strip()
                            if bn and not PUA_PATTERN.search(bn):
                                out["title"] = bn[:60]
                        if not out["author"]:
                            an = str(cur.get("authorName") or cur.get("author") or cur.get("author_name") or "").strip()
                            if an and not _is_bogus_fanqie_author(an, out["title"]):
                                out["author"] = an[:40]
                        if not out["cover_url"]:
                            cov = _normalize_img_url(
                                str(
                                    cur.get("thumbUri")
                                    or cur.get("thumb_uri")
                                    or cur.get("thumbUrl")
                                    or cur.get("thumb_url")
                                    or cur.get("coverUrl")
                                    or cur.get("cover")
                                    or ""
                                )
                            )
                            if cov:
                                out["cover_url"] = cov
                        if not out["synopsis"]:
                            ab = str(cur.get("abstract") or cur.get("bookAbstract") or cur.get("book_abstract") or "").strip()
                            if ab and not PUA_PATTERN.search(ab):
                                out["synopsis"] = ab[:1500]
                        if not out["word_num"] and cur.get("wordNumber"):
                            wn_raw = str(cur.get("wordNumber") or "")
                            if not PUA_PATTERN.search(wn_raw):
                                wn = _parse_cn_int_metric(wn_raw)
                                if wn > 0:
                                    out["word_num"] = wn
                                    out["word_count"] = _format_cn_count(wn, suffix="字")
                        if not out["read_num"] and cur.get("readCount"):
                            rc_raw = str(cur.get("readCount") or "")
                            if not PUA_PATTERN.search(rc_raw):
                                out["read_num"] = _parse_cn_int_metric(rc_raw)
                        if not out["score_num"] and cur.get("score"):
                            sc_raw = str(cur.get("score") or "")
                            if not PUA_PATTERN.search(sc_raw):
                                out["score_num"] = _parse_float_metric(sc_raw)
                        if not out["serial_count"] and (cur.get("chapterTotal") or cur.get("serialCount") or cur.get("serial_count")):
                            sc_n = str(cur.get("chapterTotal") or cur.get("serialCount") or cur.get("serial_count") or "")
                            if not PUA_PATTERN.search(sc_n):
                                out["serial_count"] = _parse_cn_int_metric(sc_n)
                        if not out["bookshelf_num"] and (cur.get("addBookshelfCount") or cur.get("add_bookshelf_count") or cur.get("shelfCount")):
                            bs_n = str(cur.get("addBookshelfCount") or cur.get("add_bookshelf_count") or cur.get("shelfCount") or "")
                            if not PUA_PATTERN.search(bs_n):
                                out["bookshelf_num"] = _parse_cn_int_metric(bs_n)
                        if not out["role"] and cur.get("role"):
                            rl_s = str(cur.get("role") or "").strip()
                            if rl_s and not PUA_PATTERN.search(rl_s):
                                out["role"] = rl_s[:40]
                        if not out["update_ts"] and (cur.get("lastPublishTime") or cur.get("lastChapterUpdateTime") or cur.get("updateTime")):
                            try:
                                ut_v = int(float(str(cur.get("lastPublishTime") or cur.get("lastChapterUpdateTime") or cur.get("updateTime"))))
                                if ut_v > 10**12:
                                    ut_v //= 1000
                                if ut_v >= 10**9:
                                    out["update_ts"] = ut_v
                            except Exception:
                                pass
                        if not out["create_ts"] and (cur.get("createTime") or cur.get("create_time")):
                            try:
                                ct_v = int(float(str(cur.get("createTime") or cur.get("create_time"))))
                                if ct_v > 10**12:
                                    ct_v //= 1000
                                if ct_v >= 10**9:
                                    out["create_ts"] = ct_v
                            except Exception:
                                pass
                        if not out["status"] and cur.get("creationStatus") is not None:
                            cs = str(cur.get("creationStatus"))
                            if cs in ("0", "2"):
                                out["status"] = "已完结"
                            elif cs == "1":
                                out["status"] = "连载中"
                        raw_tgs = cur.get("tags") or cur.get("categoryV2")
                        if isinstance(raw_tgs, str) and raw_tgs.strip() and not PUA_PATTERN.search(raw_tgs):
                            for tg in re.split(r"[,，·|/、\s]+", raw_tgs.strip()):
                                tg = tg.strip()
                                if tg and len(tg) <= 14 and tg not in seen_tags and len(out["tags"]) < 8:
                                    seen_tags.add(tg)
                                    out["tags"].append(tg)
                        elif isinstance(raw_tgs, list):
                            for tg in raw_tgs:
                                tv = str(tg.get("Name") or tg.get("name") or "") if isinstance(tg, dict) else str(tg)
                                tv = tv.strip()
                                if tv and len(tv) <= 14 and not PUA_PATTERN.search(tv) and tv not in seen_tags and len(out["tags"]) < 8:
                                    seen_tags.add(tv)
                                    out["tags"].append(tv)
                        for v in cur.values():
                            if isinstance(v, (dict, list)):
                                stack.append(v)
                    elif isinstance(cur, list):
                        for v in cur:
                            if isinstance(v, (dict, list)):
                                stack.append(v)
            except Exception:
                pass

    # 2. Fast regex for DOM `.author-name-text` (leaf node first) then `.author-name`
    if not out["author"]:
        for au_pat in (
            r'<(?:span|div|a)[^>]+class=["\'][^"\']*author-name-text[^"\']*["\'][^>]*>([^<]{1,80})</(?:span|div|a)>',
            r'<(?:span|div|a)[^>]+class=["\'][^"\']*author-name[^"\']*["\'][^>]*>([\s\S]{1,180}?)</(?:span|div|a)>',
        ):
            m_dom_au = re.search(au_pat, html, re.IGNORECASE)
            if not m_dom_au:
                continue
            cand_au = re.sub(r"<[^>]+>", "", m_dom_au.group(1)).replace("作者：", "").replace("作者:", "").strip()
            if cand_au:
                cand_au = decode_fanqie_checked(cand_au, html=html, context="detail", warn_threshold=1.0).strip()
                if not _is_bogus_fanqie_author(cand_au, out["title"]):
                    out["author"] = cand_au[:40]
                    break

    # 3. SEO <title> extraction (strictly rejects title-echo as author)
    m_t = re.search(r"<title[^>]*>([\s\S]*?)</title>", html, re.IGNORECASE)
    if m_t:
        t_raw = re.sub(r"\s+", " ", m_t.group(1)).strip()
        if not out["title"]:
            m_bk = re.search(r"《([^《》]{1,60})》", t_raw)
            if m_bk and not PUA_PATTERN.search(m_bk.group(1)):
                out["title"] = m_bk.group(1).strip()
            elif "_" in t_raw:
                cand = t_raw.split("_")[0].replace("完整版在线免费阅读", "").replace("在线阅读", "").strip("《》 ")
                if cand and not PUA_PATTERN.search(cand):
                    out["title"] = cand[:60]
        if not out["author"]:
            m_au = re.search(r"_([^_\-|/]{1,30}?)(?:小说|著|作品|_番茄|番茄)", t_raw)
            if m_au:
                au = m_au.group(1).strip()
                if not _is_bogus_fanqie_author(au, out["title"]):
                    out["author"] = au[:40]

    # 4. Meta description (synopsis + fallback `作者：xxx`)
    m_desc = re.search(
        r"""<meta[^>]+(?:name|property)=["'](?:description|og:description)["'][^>]+content=["']([^"']{8,1600})["']""",
        html,
        re.IGNORECASE,
    )
    if not m_desc:
        m_desc = re.search(
            r"""<meta[^>]+content=["']([^"']{8,1600})["'][^>]+(?:name|property)=["'](?:description|og:description)["']""",
            html,
            re.IGNORECASE,
        )
    if m_desc:
        d_raw = re.sub(r"\s+", " ", m_desc.group(1)).strip()
        if not out["author"]:
            m_meta_au = re.search(r"作者[：:]\s*([^\s，。、；;！!？?《》]{1,30})", d_raw)
            if m_meta_au and not _is_bogus_fanqie_author(m_meta_au.group(1), out["title"]):
                out["author"] = m_meta_au.group(1).strip()[:40]
        d_clean = _strip_fanqie_seo_prefix(d_raw)
        if d_clean and not PUA_PATTERN.search(d_clean) and len(d_clean) > len(out["synopsis"]):
            out["synopsis"] = d_clean[:1500]
            out["synopsis_from_meta"] = True

    # 5. Real cover fallback via inline cover_map or og:image (never SSR placeholder)
    if not out["cover_url"]:
        cov_map = _extract_fanqie_cover_map(html)
        if book_id and cov_map.get(book_id):
            out["cover_url"] = cov_map[book_id]
        elif cov_map:
            out["cover_url"] = next(iter(cov_map.values()))
    if not out["cover_url"]:
        m_og = re.search(
            r"""<meta[^>]+(?:property|name)=["']og:image["'][^>]+content=["']([^"']+)["']""",
            html,
            re.IGNORECASE,
        )
        if not m_og:
            m_og = re.search(
                r"""<meta[^>]+content=["']([^"']+)["'][^>]+(?:property|name)=["']og:image["']""",
                html,
                re.IGNORECASE,
            )
        if m_og:
            out["cover_url"] = _normalize_img_url(m_og.group(1))

    if out["word_num"] > 0 and out["serial_count"] > 0 and not out["avg_chapter_words"]:
        out["avg_chapter_words"] = int(round(out["word_num"] / out["serial_count"]))

    return out
