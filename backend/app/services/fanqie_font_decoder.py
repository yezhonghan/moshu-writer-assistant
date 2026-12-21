"""Fanqie Novel (fanqienovel.com) Unicode PUA custom-font decoder.

Fanqie encodes high-frequency Chinese characters and digits inside the Unicode
Private Use Area range U+E3E8..U+E55B (58344..58715, 372 codepoints) using
two primary custom WOFF2 font mappings:
  1. List / Rank / Title font (`e26e946d8b2ccb7` / `fKts9tCXDjS49UhH`)
  2. Reader / Chapter prose font (`dc027189e0ba4cd` / `DNMrHsV173Pd4pgy`)

This module decodes both mappings offline with zero network/OCR overhead and
supports automatic font-ID detection from HTML `@font-face` rules plus a
natural-Chinese scoring fallback when a page loads multiple or unmarked fonts.
"""

from __future__ import annotations

import logging
import re
import threading
import time
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import urljoin

logger = logging.getLogger(__name__)

CODE_ST = 0xE3E8  # 58344
CODE_ED = 0xE55B  # 58715
CODE_LEN = CODE_ED - CODE_ST + 1  # 372

PUA_PATTERN = re.compile(r"[\ue000-\uf8ff]")

# Reader / chapter prose font: dc027189e0ba4cd (also referenced as DNMrHsV173Pd4pgy)
_READER_CHARSET = (
    "D在主特家军然表场4要只v和?6别还g现儿岁??此象月3出战工相"
    "o男直失世F都平文什VO将真T那当?会立些u是十张学气大爱两命全"
    "后东性通被1它乐接而感车山公了常以何可话先pi叫轻M士w着变尔快"
    "l个说少色里安花远7难师放t报认面道S?克地度I好机U民写把万同"
    "水新没书电吃像斯5为y白几日教看但第加候作上拉住有法r事应位利你"
    "声身国问马女他Y比父xAHNsX边美对所金活回意到z从j知又内因"
    "点Q三定8Rb正或夫向德听更?得告并本q过记L让打f人就者去原满"
    "体做经K走如孩cG给使物?最笑部?员等受k行一条果动光门头见往自"
    "解成处天能于名其发总母的死手入路进心来h时力多开已许d至由很界n"
    "小与Z想代么分生口再妈望次西风种带J?实情才这?E我神格长觉间年"
    "眼无不亲关结0友信下却重己老2音字m呢明之前高PB目太e9起稜她"
    "也W用方子英每理便四数期中C外样a海们任"
)

# Rank / book-list / title font: e26e946d8b2ccb7 (also referenced as fKts9tCXDjS49UhH)
_LIST_CHARSET = (
    "体y十现快便话却月物水的放知爱万?表风理O老也p常克平几最主她s"
    "将法情o光a我呢J员太每望受教w利军已U人如变得要少斯门电m男没"
    "AK国时中走么何口小向问轻Td神下间车fG度D又大面远就写j给通"
    "起实E?它去S到道数吃们加P是无把事西多界?发新外活解孩只作前Y"
    "尔经?u心告父等Q民全这9果安?i母8r说任先和地C张战场g像c"
    "q你使?样总目x性处音头?应乐关能花I当名手4重字声力友然生代内"
    "里本回真入师象?0点R亲V种动英命ZhX做特边高有B为期自年马认"
    "出接至H正方感所明者棱F住学还分意更其n但比觉以由死家让失士L2"
    "l金叫身报听W再原山海白很见5直位第工个开岁好用都于可同3次四?"
    "日信与女笑满并部什不从或机此?了记三e些bN夫会才儿眼两美被一公"
    "来立z长对己看k许因相色后往打结格过世气7子条在书之定v拉成进带"
    "着东上想天他妈1文而路那别德6Mt行候难"
)

assert len(_READER_CHARSET) == CODE_LEN, f"READER charset length mismatch: {len(_READER_CHARSET)}"
assert len(_LIST_CHARSET) == CODE_LEN, f"LIST charset length mismatch: {len(_LIST_CHARSET)}"


def _build_trans_table(charset: str) -> Dict[int, str]:
    tbl: Dict[int, str] = {}
    for idx, ch in enumerate(charset):
        # Leave unmapped placeholder '?' as empty so it doesn't corrupt titles/prose
        tbl[CODE_ST + idx] = "" if ch == "?" else ch
    return tbl


_TRANS_READER = _build_trans_table(_READER_CHARSET)
_TRANS_LIST = _build_trans_table(_LIST_CHARSET)

_FONT_TABLE_BY_ID: Dict[str, Dict[int, str]] = {
    "dc027189e0ba4cd": _TRANS_READER,
    "dnmrhsv173pd4pgy": _TRANS_READER,
    "reader": _TRANS_READER,
    "e26e946d8b2ccb7": _TRANS_LIST,
    "fkts9tcxdjs49uhh": _TRANS_LIST,
    "list": _TRANS_LIST,
    "rank": _TRANS_LIST,
    "detail": _TRANS_LIST,
}


def fetch_dynamic_font_map(font_url: str) -> Optional[Dict[int, str]]:
    """Build a PUA-codepoint -> real-character map from a live Fanqie WOFF2/TTF font.

    Fanqie obfuscates text by remapping common CJK/digit codepoints into the
    Unicode Private Use Area. A live font's cmap usually contains both the PUA
    slots and the real Unicode slots pointing at the same glyph; inverting those
    two views yields a precise dynamic map that also covers characters the
    bundled static tables miss.

    Graceful degradation: returns ``None`` when fontTools is not installed, the
    download fails, or no usable cmap inverse can be built, so callers fall back
    to the static tables transparently. No hard dependency is added.
    """
    try:
        from fontTools.ttLib import TTFont  # type: ignore  # optional dependency
    except Exception:
        return None

    url = (font_url or "").strip()
    if not url.lower().startswith(("http://", "https://")):
        return None
    try:
        import io
        import urllib.request
        from urllib.parse import urlparse

        host = (urlparse(url).hostname or "").lower()
        # Minimal SSRF guard: reject loopback / common private ranges.
        if (
            host in ("localhost", "127.0.0.1", "::1")
            or host.startswith("192.168.")
            or host.startswith("10.")
            or (host.startswith("172.") and host[4:7].isdigit() and 16 <= int(host[4:7]) <= 31)
        ):
            return None

        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(req, timeout=8) as resp:  # noqa: S310 - scheme/host pre-checked
            raw = resp.read(4 * 1024 * 1024)
        if not raw:
            return None

        font = TTFont(io.BytesIO(raw))
        glyph_to_real: Dict[str, int] = {}
        pua_to_glyph: Dict[int, str] = {}
        for table in font["cmap"].tables:
            for cp, glyph_name in table.cmap.items():
                if 0xE000 <= cp <= 0xF8FF:
                    pua_to_glyph.setdefault(cp, glyph_name)
                elif glyph_name not in glyph_to_real:
                    glyph_to_real[glyph_name] = cp
        mapping: Dict[int, str] = {}
        for cp, glyph_name in pua_to_glyph.items():
            real_cp = glyph_to_real.get(glyph_name)
            if real_cp is not None and not (0xE000 <= real_cp <= 0xF8FF):
                mapping[cp] = chr(real_cp)
        return mapping or None
    except Exception:
        return None


_CJK_INLINE_ASCII_RE = re.compile(r"[\u4e00-\u9fff][A-Za-z][\u4e00-\u9fff]")
_SINGLE_ASCII_WORD_RE = re.compile(r"(?<![A-Za-z])[A-Za-z](?![A-Za-z])")
_CJK_CHAR_RE = re.compile(r"[\u4e00-\u9fff]")
_COMMON_CHINESE_CHARS = set("的一是在不了有和人这中大为上个国我以要他时来用们生到作地于出就分对成会可主发年动同工也能下过子说产种面而方后多定行学法所民得经十三之进着等部度家电力里如水化高自二理起小物现实加量都两体制机当使点从业本去把性好应开它合还因由其些然前外天政四日那社义事平形相全表间样与关各重新线内数正心反你明看原又么利比或但质气第向道命此变条只没结解问意建月公无系军很情者最立代想已通并提直题党程展五果料象员革位入常文总次品式活设及管特件长求老头基边流路级少图山统接知较将组见计别她手角期根论运农指几九区强放决西被干做必战先回则任取据处队南给色光门即保治北造百规热领七海口东导器压志世金增争济阶油思术极交受联什认六共权收证改清己美再采转更单风切打白教速花带安场身车例真务具万每目至达走积示议声报斗完类八离华名确才科张信马节话米整空元况今集温传土许步群广石记需段研界拉林律叫且究观越织装影算低持音众书布复容儿须际商非验连断深难近矿千周委素技备半办青省列习响约支般史感劳便团往酸历市克何除消构府称太准精值号率族维划选标写存候毛亲快效斯院查江型眼王按格养易置派层片始却专状育厂京识适属圆包火住调满县局照参红细引听该铁价严")


def detect_fanqie_font_id(html: str, context: str = "rank") -> str:
    """Detect which Fanqie custom font is referenced in the page HTML."""
    low = (html or "").lower()
    has_list = ("e26e946d8b2ccb7" in low) or ("fkts9tcxdjs49uhh" in low)
    has_reader = ("dc027189e0ba4cd" in low) or ("dnmrhsv173pd4pgy" in low)
    if has_list and not has_reader:
        return "list"
    if has_reader and not has_list:
        return "reader"
    if has_list and has_reader:
        return "auto"
    return "reader" if context == "reader" else "list"


def _score_decoded_candidate(decoded: str, pua_count: int) -> float:
    """Score naturalness of a decoded Chinese string (higher = more likely correct table)."""
    if not decoded:
        return -999.0
    # Wrong font maps common Chinese chars into random single ASCII letters embedded in CJK
    inline_ascii = len(_CJK_INLINE_ASCII_RE.findall(decoded))
    single_ascii = len(_SINGLE_ASCII_WORD_RE.findall(decoded))
    cjk_chars = _CJK_CHAR_RE.findall(decoded)
    common_hits = sum(1 for ch in cjk_chars if ch in _COMMON_CHINESE_CHARS)
    # Also reward valid numeric patterns like "81.3万" or "第10章"
    num_bonus = 2.0 * len(re.findall(r"\d+(?:\.\d+)?万|第\d+章", decoded))
    score = (
        common_hits * 1.4
        + len(cjk_chars) * 0.35
        + num_bonus
        - inline_ascii * 7.5
        - single_ascii * 3.8
    )
    if pua_count > 0:
        # Penalize heavily if too many chars vanished into unmapped placeholders
        rem_pua = len(PUA_PATTERN.findall(decoded))
        score -= rem_pua * 5.0
    return score


def decode_fanqie_text(
    text: str,
    *,
    html: str = "",
    font_id: str = "",
    context: str = "rank",
    dynamic_map: Optional[Dict[int, str]] = None,
) -> str:
    """Decode Fanqie PUA-obfuscated text back into clean Chinese/ASCII text.

    - Fast no-op when `text` contains no PUA codepoints.
    - Supports explicit `font_id` (`list`/`rank`/`reader`/font hash) or `"auto"`
      dual-table natural-Chinese scoring with context prior.
    - Optional `dynamic_map` (from :func:`fetch_dynamic_font_map`) overrides/extends
      the static tables; characters it does not cover fall back to the static table.
    - Strips any remaining unknown PUA codepoints outside U+E3E8..U+E55B.
    """
    if not text:
        return ""
    pua_hits = PUA_PATTERN.findall(text)
    if not pua_hits:
        return text

    fid = (font_id or "").strip().lower()
    if not fid:
        fid = detect_fanqie_font_id(html, context=context) if html else "auto"

    if dynamic_map:
        merged = dict(_FONT_TABLE_BY_ID.get(fid, _TRANS_LIST))
        merged.update(dynamic_map)
        decoded = text.translate(merged)
        return PUA_PATTERN.sub("", decoded)

    if fid in _FONT_TABLE_BY_ID:
        decoded = text.translate(_FONT_TABLE_BY_ID[fid])
        return PUA_PATTERN.sub("", decoded)

    # Auto mode: evaluate both tables and pick the cleaner Chinese decoding
    cand_list = PUA_PATTERN.sub("", text.translate(_TRANS_LIST))
    cand_reader = PUA_PATTERN.sub("", text.translate(_TRANS_READER))
    prior_list = 1.5 if context in ("rank", "list", "detail") else 0.0
    prior_reader = 1.5 if context == "reader" else 0.0
    score_list = _score_decoded_candidate(cand_list, len(pua_hits)) + prior_list
    score_reader = _score_decoded_candidate(cand_reader, len(pua_hits)) + prior_reader
    return cand_list if score_list >= score_reader else cand_reader


def count_unknown_pua_chars(text: str) -> int:
    """Count PUA characters outside Fanqie's known U+E3E8..U+E55B range."""
    if not text:
        return 0
    return sum(1 for ch in PUA_PATTERN.findall(text) if not (CODE_ST <= ord(ch) <= CODE_ED))


def _unknown_pua_ratio(
    text: str,
    *,
    html: str = "",
    font_id: str = "",
    context: str = "rank",
    dynamic_map: Optional[Dict[int, str]] = None,
) -> float:
    """Fraction of PUA codepoints that cannot be decoded with the chosen table(s).

    A codepoint counts as "unknown" when no active table maps it to a real
    character (the static tables leave unmapped slots empty). ``dynamic_map``,
    when supplied, is the only active table; otherwise the resolved static
    table(s) are used (both tables in ``auto`` mode).
    """
    pua_chars = PUA_PATTERN.findall(text or "")
    total = len(pua_chars)
    if not total:
        return 0.0
    if dynamic_map is not None:
        tables = [dynamic_map]
    else:
        fid = (font_id or "").strip().lower()
        if not fid:
            fid = detect_fanqie_font_id(html, context=context) if html else "auto"
        tables = [_FONT_TABLE_BY_ID[fid]] if fid in _FONT_TABLE_BY_ID else [_TRANS_LIST, _TRANS_READER]
    unknown = sum(1 for ch in pua_chars if not any(tbl.get(ord(ch)) for tbl in tables))
    return round(unknown / total, 4)


def decode_with_quality_gate(
    text: str,
    *,
    html: str = "",
    font_id: str = "",
    context: str = "rank",
    dynamic_map: Optional[Dict[int, str]] = None,
) -> Tuple[str, float]:
    """Decode Fanqie PUA text and report the fraction left undecodable.

    Returns ``(decoded_text, unknown_ratio)``. A high ``unknown_ratio`` (e.g.
    >0.15) means the chosen static/dynamic map did not cover most obfuscated
    characters, so callers should warn and treat the sample as potentially
    corrupted instead of silently dropping the unknowns.
    """
    decoded = decode_fanqie_text(
        text, html=html, font_id=font_id, context=context, dynamic_map=dynamic_map
    )
    ratio = _unknown_pua_ratio(
        text, html=html, font_id=font_id, context=context, dynamic_map=dynamic_map
    )
    return decoded, ratio


_FONT_CSS_URL_RE = re.compile(
    r"""url\(\s*["']?([^"')\s<>]+?\.(?:woff2|woff|ttf)(?:\?[^"')\s<>]*)?)["']?\s*\)""",
    re.IGNORECASE,
)
_FONT_ABS_URL_RE = re.compile(
    r"""https?://[^"')\s<>]+?\.(?:woff2|woff|ttf)(?:\?[^"')\s<>]*)?""",
    re.IGNORECASE,
)

_DYNAMIC_FONT_CACHE: Dict[str, Tuple[float, Optional[Dict[int, str]]]] = {}
_DYNAMIC_FONT_CACHE_LOCK = threading.Lock()
_DYNAMIC_FONT_CACHE_MAX = 32
_DYNAMIC_FONT_POS_TTL = 3600.0
_DYNAMIC_FONT_NEG_TTL = 300.0


def clear_dynamic_font_cache() -> None:
    """Clear the cached dynamic Fanqie font maps (useful for testing/refresh)."""
    with _DYNAMIC_FONT_CACHE_LOCK:
        _DYNAMIC_FONT_CACHE.clear()


def extract_fanqie_font_urls(
    html: str, base_url: str = "https://fanqienovel.com"
) -> List[str]:
    """Extract candidate WOFF2/WOFF/TTF font URLs from Fanqie HTML/CSS."""
    if not html:
        return []
    raw_urls: List[str] = []
    for m in _FONT_CSS_URL_RE.finditer(html):
        raw_urls.append(m.group(1).strip())
    for m in _FONT_ABS_URL_RE.finditer(html):
        raw_urls.append(m.group(0).strip())

    resolved: List[str] = []
    seen = set()
    for raw in raw_urls:
        if not raw or raw.startswith("data:"):
            continue
        if raw.startswith("//"):
            url = "https:" + raw
        elif raw.lower().startswith(("http://", "https://")):
            url = raw
        elif raw.startswith("/") and base_url:
            url = urljoin(base_url.rstrip("/") + "/", raw.lstrip("/"))
        else:
            continue
        if url not in seen:
            seen.add(url)
            resolved.append(url)
    # Prefer .woff2 over .woff/.ttf since Fanqie serves WOFF2 primarily
    resolved.sort(key=lambda u: (0 if ".woff2" in u.lower() else 1))
    return resolved


def get_cached_dynamic_font_map(
    font_url: str,
    *,
    pos_ttl_sec: float = _DYNAMIC_FONT_POS_TTL,
    neg_ttl_sec: float = _DYNAMIC_FONT_NEG_TTL,
) -> Optional[Dict[int, str]]:
    """Fetch a live Fanqie font map with bounded in-memory positive & negative TTL caching."""
    url = (font_url or "").strip()
    if not url:
        return None
    now = time.time()
    with _DYNAMIC_FONT_CACHE_LOCK:
        cached = _DYNAMIC_FONT_CACHE.get(url)
        if cached is not None:
            ts, mapping = cached
            ttl = pos_ttl_sec if mapping else neg_ttl_sec
            if now - ts < ttl:
                return mapping

    mapping = fetch_dynamic_font_map(url)
    with _DYNAMIC_FONT_CACHE_LOCK:
        if len(_DYNAMIC_FONT_CACHE) >= _DYNAMIC_FONT_CACHE_MAX:
            oldest_key = min(_DYNAMIC_FONT_CACHE, key=lambda k: _DYNAMIC_FONT_CACHE[k][0])
            _DYNAMIC_FONT_CACHE.pop(oldest_key, None)
        _DYNAMIC_FONT_CACHE[url] = (time.time(), mapping)
    return mapping


def resolve_dynamic_font_map_for_html(
    html: str,
    *,
    sample_text: str = "",
    font_id: str = "",
    context: str = "rank",
    base_url: str = "https://fanqienovel.com",
) -> Optional[Dict[int, str]]:
    """Try extracting and loading dynamic font maps referenced in HTML; pick best match."""
    urls = extract_fanqie_font_urls(html, base_url=base_url)
    if not urls:
        return None

    best_map: Optional[Dict[int, str]] = None
    best_rank: Tuple[float, float] = (1.1, float("-inf"))
    pua_count = len(PUA_PATTERN.findall(sample_text or ""))

    for url in urls[:4]:
        dyn_map = get_cached_dynamic_font_map(url)
        if not dyn_map:
            continue
        if not sample_text or pua_count == 0:
            return dyn_map
        ratio = _unknown_pua_ratio(
            sample_text, html=html, font_id=font_id, context=context, dynamic_map=dyn_map
        )
        cand = decode_fanqie_text(
            sample_text, html=html, font_id=font_id, context=context, dynamic_map=dyn_map
        )
        nat_score = _score_decoded_candidate(cand, pua_count)
        rank_key = (ratio, -nat_score)
        if rank_key < best_rank:
            best_rank = rank_key
            best_map = dyn_map
            if ratio == 0.0:
                break
    return best_map


def decode_fanqie_checked(
    raw: Any,
    *,
    html: str = "",
    font_id: str = "",
    context: str = "rank",
    warn_threshold: float = 0.15,
    allow_dynamic: bool = True,
    strip: bool = True,
    logger_obj: Optional[logging.Logger] = None,
) -> str:
    """Decode Fanqie PUA text with quality gating and automatic dynamic font fallback.

    1. Attempts zero-cost static decoding via :func:`decode_with_quality_gate`.
    2. When ``unknown_ratio > warn_threshold`` and ``html`` exposes a font URL,
       tries :func:`resolve_dynamic_font_map_for_html` (cached per font URL) and
       keeps the dynamic result whenever it lowers ``unknown_ratio``.
    3. Emits a warning if ``unknown_ratio`` remains above ``warn_threshold``.
    """
    text = str(raw or "")
    decoded, unknown_ratio = decode_with_quality_gate(
        text, html=html, font_id=font_id, context=context
    )
    if unknown_ratio > warn_threshold and allow_dynamic and html:
        dyn_map = resolve_dynamic_font_map_for_html(
            html, sample_text=text, font_id=font_id, context=context
        )
        if dyn_map:
            dyn_decoded, dyn_ratio = decode_with_quality_gate(
                text, html=html, font_id=font_id, context=context, dynamic_map=dyn_map
            )
            if dyn_ratio < unknown_ratio:
                decoded, unknown_ratio = dyn_decoded, dyn_ratio

    if unknown_ratio > warn_threshold:
        (logger_obj or logger).warning(
            "Fanqie font decode quality low (unknown_ratio=%.2f, context=%s): %s",
            unknown_ratio,
            context,
            text[:60],
        )
    return decoded.strip() if strip else decoded
