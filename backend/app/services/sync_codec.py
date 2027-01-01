from collections import Counter
import bz2, gzip, hashlib, json, lzma
from typing import Any, Dict, List, Optional, Set, Tuple

XZ_MAGIC = b"\xfd7zXZ\x00"
BZ2_MAGIC = b"BZh"
GZIP_MAGIC = b"\x1f\x8b"
ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"

CONTENT_TYPE_BY_CODEC: Dict[str, str] = {
    "xz": "application/x-xz",
    "bz2": "application/x-bzip2",
    "gzip": "application/gzip",
    "none": "application/json; charset=utf-8",
}

COLUMNAR_TABLE_STRIP: Dict[str, Set[str]] = {
    "chunks": {"id", "book_id", "tokens"},
    "rag_chunks": {"id", "book_id", "tokens"},
    "llm_usage_logs": {"id"},
    "items": {"id", "list_id"},
    "rank_items": {"id", "list_id"},
    "deconstruct_chapters": {"id", "report_id"},
    "book_reviews": {"id"},
    "chapter_paragraph_comments": {"id"},
    "versions": {"id", "chapter_id"},
    "chapter_versions": {"id", "chapter_id"},
    "scenes": {"id", "project_id", "chapter_id"},
    "chapter_scenes": {"id", "project_id", "chapter_id"},
    "entities": {"id", "project_id"},
    "entity_snapshots": {"id", "project_id", "entity_id"},
    "relations": {"id", "project_id", "source_id", "target_id"},
    "ledger": {"id", "project_id"},
    "ledger_transactions": {"id", "project_id"},
    "author_exemplars": {"id", "project_id"},
    "character_voices": {"id", "project_id"},
    "volume_memories": {"id", "project_id"},
    "ai_generation_history": {"id", "project_id", "chapter_id"},
    "exemplars": {"id", "report_id"},
    "tombstones": set(),
    "topics": {"id"},
    "history": {"id"},
}

CHAPTER_STRIP_KEYS: Set[str] = {"id", "project_id", "content_hash"}

def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()

def rag_shard_id(title: str) -> str:
    return hashlib.sha256(str(title or "").strip().encode("utf-8")).hexdigest()[:24]

def _is_scalar(val: Any) -> bool:
    return val is None or isinstance(val, (bool, int, float, str))

def _typed_key(val: Any) -> Tuple[type, Any]:
    return (type(val), val)

def _dedup_versions(rows: List[Any]) -> List[Dict[str, Any]]:
    seen_hashes: Set[str] = set()
    out: List[Dict[str, Any]] = []
    for item in rows:
        if not isinstance(item, dict):
            continue
        h = hashlib.sha256(str(item.get("content") or "").encode("utf-8")).hexdigest()
        if h in seen_hashes:
            continue
        seen_hashes.add(h)
        out.append(item)
    return out

def encode_columnar(rows: List[Any], strip_fields: Optional[Set[str]] = None) -> Any:
    excluded = strip_fields or set()
    cleaned: List[Dict[str, Any]] = []
    for row in rows:
        if not isinstance(row, dict):
            continue
        cleaned.append({k: _slim_value(v, key=k) for k, v in row.items() if k not in excluded})
    if len(cleaned) < 2:
        return cleaned
    all_cols: List[str] = []
    seen_cols: Set[str] = set()
    for row in cleaned:
        for k in row.keys():
            if k not in seen_cols:
                seen_cols.add(k)
                all_cols.append(k)
    const_map: Dict[str, Any] = {}
    def_map: Dict[str, Any] = {}
    active_cols: List[str] = []
    for col in all_cols:
        vals = [row.get(col) for row in cleaned]
        first = vals[0]
        if _is_scalar(first) and all(_typed_key(v) == _typed_key(first) for v in vals):
            const_map[col] = first
            continue
        active_cols.append(col)
        has_none = any(v is None for v in vals)
        counts: Counter[Tuple[type, Any]] = Counter()
        for v in vals:
            if _is_scalar(v):
                counts[_typed_key(v)] += 1
        if counts:
            (_, top_v), top_cnt = counts.most_common(1)[0]
            if top_cnt >= 2 and (top_v is None or not has_none):
                def_map[col] = top_v
    matrix: List[List[Any]] = []
    for row in cleaned:
        out_row: List[Any] = []
        for col in active_cols:
            v = row.get(col)
            if col in def_map and _typed_key(v) == _typed_key(def_map[col]):
                out_row.append(None)
            else:
                out_row.append(v)
        while out_row and out_row[-1] is None:
            out_row.pop()
        matrix.append(out_row)
    encoded: Dict[str, Any] = {"_v": 2, "_cols": active_cols, "_rows": matrix}
    if const_map:
        encoded["_const"] = const_map
    if def_map:
        encoded["_def"] = def_map
    return encoded

def decode_columnar(raw: Any) -> List[Dict[str, Any]]:
    if isinstance(raw, list):
        return [_restore_value(item) for item in raw]
    if not isinstance(raw, dict) or raw.get("_v") != 2:
        return []
    cols = raw.get("_cols") or []
    rows = raw.get("_rows") or []
    const_map = raw.get("_const") or {}
    def_map = raw.get("_def") or {}
    out: List[Dict[str, Any]] = []
    for r in rows:
        if not isinstance(r, list):
            continue
        item: Dict[str, Any] = dict(const_map)
        for i, col in enumerate(cols):
            val = r[i] if i < len(r) else None
            if val is None and col in def_map:
                val = def_map[col]
            item[col] = _restore_value(val)
        out.append(item)
    return out

def _slim_value(val: Any, *, key: str = "") -> Any:
    if isinstance(val, list):
        if key in ("versions", "chapter_versions") and all(isinstance(x, dict) for x in val):
            return encode_columnar(_dedup_versions(val), COLUMNAR_TABLE_STRIP[key])
        if key in COLUMNAR_TABLE_STRIP and val and all(isinstance(x, dict) for x in val):
            return encode_columnar(val, COLUMNAR_TABLE_STRIP[key])
        if key == "chapters" and all(isinstance(x, dict) for x in val):
            return [{k: _slim_value(v, key=k) for k, v in ch.items() if k not in CHAPTER_STRIP_KEYS} for ch in val]
        return [_slim_value(x) for x in val]
    if isinstance(val, dict):
        if key in ("project", "book"):
            return {k: _slim_value(v, key=k) for k, v in val.items() if k != "id"}
        return {k: _slim_value(v, key=k) for k, v in val.items()}
    return val

def slim_sync_payload(payload: Dict[str, Any]) -> Dict[str, Any]:
    if not isinstance(payload, dict):
        return {}
    return {k: _slim_value(v, key=k) for k, v in payload.items()}

def _restore_value(val: Any) -> Any:
    if isinstance(val, dict):
        if val.get("_v") == 2 and "_cols" in val and "_rows" in val:
            return decode_columnar(val)
        return {k: _restore_value(v) for k, v in val.items()}
    if isinstance(val, list):
        return [_restore_value(x) for x in val]
    return val

def restore_sync_payload(payload: Any) -> Any:
    return _restore_value(payload)

def _strip_volatile(val: Any) -> Any:
    if isinstance(val, dict): return {k: _strip_volatile(v) for k, v in val.items() if k not in ("synced_at", "exported_at")}
    if isinstance(val, list): return [_strip_volatile(x) for x in val]
    return val

def compute_canonical_content_hash(payload: Dict[str, Any]) -> str:
    slimmed = slim_sync_payload(payload)
    canonical = _strip_volatile(slimmed)
    raw = json.dumps(canonical, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return sha256_hex(raw)

def compress_bytes(raw: bytes, *, codec: str = "xz", preset: int = 6) -> bytes:
    c = str(codec or "xz").strip().lower()
    if c == "xz":
        return lzma.compress(raw, format=lzma.FORMAT_XZ, preset=max(0, min(9, int(preset))))
    if c == "bz2":
        return bz2.compress(raw, compresslevel=9)
    if c == "gzip":
        return gzip.compress(raw, compresslevel=9)
    if c == "none":
        return raw
    raise ValueError(f"Unsupported sync codec: {codec}")

def decompress_bytes(blob: bytes) -> bytes:
    if not blob:
        return b""
    if blob.startswith(XZ_MAGIC):
        return lzma.decompress(blob)
    if len(blob) >= 4 and blob.startswith(BZ2_MAGIC) and 0x31 <= blob[3] <= 0x39:
        return bz2.decompress(blob)
    if blob.startswith(GZIP_MAGIC):
        return gzip.decompress(blob)
    if blob.startswith(ZSTD_MAGIC):
        import zstandard
        return zstandard.ZstdDecompressor().decompress(blob)
    return blob

def detect_codec(blob: bytes) -> str:
    if not blob:
        return "empty"
    if blob.startswith(XZ_MAGIC):
        return "xz"
    if len(blob) >= 4 and blob.startswith(BZ2_MAGIC) and 0x31 <= blob[3] <= 0x39:
        return "bz2"
    if blob.startswith(GZIP_MAGIC):
        return "gzip"
    if blob.startswith(ZSTD_MAGIC):
        return "zstd"
    return "plain"

def pack_payload(payload: Dict[str, Any], *, codec: str = "xz", preset: int = 6, slim: bool = True) -> Tuple[bytes, str, int]:
    prepared = slim_sync_payload(payload) if slim else payload
    canonical = _strip_volatile(prepared)
    content_hash = sha256_hex(json.dumps(canonical, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8"))
    raw = json.dumps(prepared, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    compressed = compress_bytes(raw, codec=codec, preset=preset)
    return compressed, content_hash, len(raw)

def unpack_payload(blob: bytes) -> Dict[str, Any]:
    raw = decompress_bytes(blob)
    obj = json.loads(raw.decode("utf-8"))
    restored = restore_sync_payload(obj)
    if not isinstance(restored, dict):
        raise ValueError("同步数据包格式无效：顶层必须为 JSON 对象")
    return restored
