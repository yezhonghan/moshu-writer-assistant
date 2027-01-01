import 'dart:convert';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';

class SyncCodec {
  static const List<int> xzMagic = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00];
  static const List<int> bz2Magic = [0x42, 0x5A, 0x68];
  static const List<int> gzipMagic = [0x1F, 0x8B];
  static const List<int> zstdMagic = [0x28, 0xB5, 0x2F, 0xFD];

  static const Map<String, String> contentTypeByCodec = {
    'xz': 'application/x-xz',
    'bz2': 'application/x-bzip2',
    'gzip': 'application/gzip',
    'none': 'application/json; charset=utf-8',
  };

  static const Map<String, Set<String>> columnarTableStrip = {
    'chunks': {'id', 'book_id', 'tokens'},
    'rag_chunks': {'id', 'book_id', 'tokens'},
    'llm_usage_logs': {'id'},
    'items': {'id', 'list_id'},
    'rank_items': {'id', 'list_id'},
    'deconstruct_chapters': {'id', 'report_id'},
    'book_reviews': {'id'},
    'chapter_paragraph_comments': {'id'},
    'versions': {'id', 'chapter_id'},
    'chapter_versions': {'id', 'chapter_id'},
    'scenes': {'id', 'project_id', 'chapter_id'},
    'chapter_scenes': {'id', 'project_id', 'chapter_id'},
    'entities': {'id', 'project_id'},
    'entity_snapshots': {'id', 'project_id', 'entity_id'},
    'relations': {'id', 'project_id', 'source_id', 'target_id'},
    'ledger': {'id', 'project_id'},
    'ledger_transactions': {'id', 'project_id'},
    'author_exemplars': {'id', 'project_id'},
    'character_voices': {'id', 'project_id'},
    'volume_memories': {'id', 'project_id'},
    'ai_generation_history': {'id', 'project_id', 'chapter_id'},
    'exemplars': {'id', 'report_id'},
    'tombstones': <String>{},
    'topics': {'id'},
    'history': {'id'},
  };

  static const Set<String> chapterStripKeys = {'id', 'project_id', 'content_hash'};

  static String ragShardId(String title) {
    return sha256.convert(utf8.encode(title.trim())).toString().substring(0, 24);
  }

  static bool _startsWith(List<int> bytes, List<int> magic) {
    if (bytes.length < magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (bytes[i] != magic[i]) return false;
    }
    return true;
  }

  static bool _isBz2(List<int> bytes) =>
      bytes.length >= 4 && _startsWith(bytes, bz2Magic) && bytes[3] >= 0x31 && bytes[3] <= 0x39;

  static String detectCodec(List<int> blob) {
    if (blob.isEmpty) return 'empty';
    if (_startsWith(blob, xzMagic)) return 'xz';
    if (_isBz2(blob)) return 'bz2';
    if (_startsWith(blob, gzipMagic)) return 'gzip';
    if (_startsWith(blob, zstdMagic)) return 'zstd';
    return 'plain';
  }

  static List<int> compressBytes(List<int> raw, {String codec = 'bz2'}) {
    switch (codec.trim().toLowerCase()) {
      case 'bz2':
        return BZip2Encoder().encodeBytes(raw, blockSize100k: 9);
      case 'gzip':
        return GZipEncoder().encodeBytes(raw, level: 9);
      case 'none':
        return raw;
      default:
        return BZip2Encoder().encodeBytes(raw, blockSize100k: 9);
    }
  }

  static List<int> decompressBytes(List<int> blob) {
    if (blob.isEmpty) return const <int>[];
    if (_startsWith(blob, xzMagic)) return XZDecoder().decodeBytes(blob);
    if (_isBz2(blob)) return BZip2Decoder().decodeBytes(blob);
    if (_startsWith(blob, gzipMagic)) return GZipDecoder().decodeBytes(blob);
    if (_startsWith(blob, zstdMagic)) return ZstdDecoder().decodeBytes(blob);
    return blob;
  }

  static bool _isScalar(dynamic val) => val == null || val is bool || val is int || val is double || val is String;
  static String _typedSig(dynamic val) {
    if (val == null) return 'n:';
    if (val is bool) return 'b:$val';
    if (val is int) return 'i:$val';
    if (val is double) return 'd:$val';
    if (val is String) return 's:$val';
    return 'o:${val.hashCode}';
  }
  static List<Map<String, dynamic>> _dedupVersions(List rows) {
    final seen = <String>{};
    final out = <Map<String, dynamic>>[];
    for (final item in rows) {
      if (item is! Map) continue;
      final m = Map<String, dynamic>.from(item);
      final h = sha256.convert(utf8.encode((m['content'] ?? '').toString())).toString();
      if (seen.add(h)) out.add(m);
    }
    return out;
  }
  static dynamic encodeColumnar(List rows, {Set<String> stripFields = const <String>{}}) {
    final cleaned = <Map<String, dynamic>>[];
    for (final row in rows) {
      if (row is! Map) continue;
      final m = <String, dynamic>{};
      row.forEach((key, val) {
        final k = key.toString();
        if (!stripFields.contains(k)) m[k] = _slimValue(val, key: k);
      });
      cleaned.add(m);
    }
    if (cleaned.length < 2) return cleaned;
    final allCols = <String>[];
    final seenCols = <String>{};
    for (final row in cleaned) {
      for (final k in row.keys) {
        if (seenCols.add(k)) allCols.add(k);
      }
    }
    final constMap = <String, dynamic>{};
    final defMap = <String, dynamic>{};
    final activeCols = <String>[];
    for (final col in allCols) {
      final vals = [for (final row in cleaned) row[col]];
      final first = vals.first;
      final firstSig = _typedSig(first);
      if (_isScalar(first) && vals.every((v) => _isScalar(v) && _typedSig(v) == firstSig)) {
        constMap[col] = first;
        continue;
      }
      activeCols.add(col);
      final hasNone = vals.any((v) => v == null);
      final counts = <String, int>{};
      final sampleBySig = <String, dynamic>{};
      for (final v in vals) {
        if (_isScalar(v)) {
          final sig = _typedSig(v);
          counts[sig] = (counts[sig] ?? 0) + 1;
          sampleBySig[sig] = v;
        }
      }
      if (counts.isNotEmpty) {
        String topSig = '';
        int topCnt = 0;
        counts.forEach((sig, cnt) {
          if (cnt > topCnt) { topCnt = cnt; topSig = sig; }
        });
        final topVal = sampleBySig[topSig];
        if (topCnt >= 2 && (topVal == null || !hasNone)) defMap[col] = topVal;
      }
    }
    final matrix = <List<dynamic>>[];
    for (final row in cleaned) {
      final outRow = <dynamic>[];
      for (final col in activeCols) {
        final v = row[col];
        if (defMap.containsKey(col) && _isScalar(v) && _typedSig(v) == _typedSig(defMap[col])) {
          outRow.add(null);
        } else {
          outRow.add(v);
        }
      }
      while (outRow.isNotEmpty && outRow.last == null) { outRow.removeLast(); }
      matrix.add(outRow);
    }
    final encoded = <String, dynamic>{'_v': 2, '_cols': activeCols, '_rows': matrix};
    if (constMap.isNotEmpty) encoded['_const'] = constMap;
    if (defMap.isNotEmpty) encoded['_def'] = defMap;
    return encoded;
  }

  static List<Map<String, dynamic>> decodeColumnar(dynamic raw) {
    if (raw is List) {
      return [for (final item in raw) if (item is Map) Map<String, dynamic>.from(_restoreValue(item) as Map)];
    }
    if (raw is! Map || raw['_v'] != 2) return const <Map<String, dynamic>>[];
    final cols = [for (final c in (raw['_cols'] as List? ?? const [])) c.toString()];
    final rows = (raw['_rows'] as List?) ?? const [];
    final constMap = raw['_const'] is Map ? Map<String, dynamic>.from(raw['_const'] as Map) : const <String, dynamic>{};
    final defMap = raw['_def'] is Map ? Map<String, dynamic>.from(raw['_def'] as Map) : const <String, dynamic>{};
    final out = <Map<String, dynamic>>[];
    for (final r in rows) {
      if (r is! List) continue;
      final item = Map<String, dynamic>.from(constMap);
      for (var i = 0; i < cols.length; i++) {
        final col = cols[i];
        dynamic val = i < r.length ? r[i] : null;
        if (val == null && defMap.containsKey(col)) val = defMap[col];
        item[col] = _restoreValue(val);
      }
      out.add(item);
    }
    return out;
  }
  static dynamic _slimValue(dynamic val, {String key = ''}) {
    if (val is List) {
      if ((key == 'versions' || key == 'chapter_versions') && val.every((x) => x is Map)) {
        return encodeColumnar(_dedupVersions(val), stripFields: columnarTableStrip[key]!);
      }
      if (columnarTableStrip.containsKey(key) && val.isNotEmpty && val.every((x) => x is Map)) {
        return encodeColumnar(val, stripFields: columnarTableStrip[key]!);
      }
      if (key == 'chapters' && val.every((x) => x is Map)) {
        return val.map((ch) {
          final m = <String, dynamic>{};
          (ch as Map).forEach((k, v) {
            final ks = k.toString();
            if (!chapterStripKeys.contains(ks)) m[ks] = _slimValue(v, key: ks);
          });
          return m;
        }).toList();
      }
      return val.map((x) => _slimValue(x)).toList();
    }
    if (val is Map) {
      final out = <String, dynamic>{};
      final stripId = key == 'project' || key == 'book';
      val.forEach((k, v) {
        final ks = k.toString();
        if (stripId && ks == 'id') return;
        out[ks] = _slimValue(v, key: ks);
      });
      return out;
    }
    return val;
  }
  static Map<String, dynamic> slimSyncPayload(Map<String, dynamic> payload) {
    final out = <String, dynamic>{};
    payload.forEach((k, v) => out[k] = _slimValue(v, key: k));
    return out;
  }
  static dynamic _restoreValue(dynamic val) {
    if (val is Map) {
      if (val['_v'] == 2 && val.containsKey('_cols') && val.containsKey('_rows')) {
        return decodeColumnar(val);
      }
      final out = <String, dynamic>{};
      val.forEach((k, v) => out[k.toString()] = _restoreValue(v));
      return out;
    }
    if (val is List) return val.map(_restoreValue).toList();
    return val;
  }
  static dynamic _sortKeysDeep(dynamic val) {
    if (val is Map) {
      final keys = val.keys.map((k) => k.toString()).toList()..sort();
      final out = <String, dynamic>{};
      for (final k in keys) { if (k == 'synced_at' || k == 'exported_at') { continue; } out[k] = _sortKeysDeep(val[k]); }
      return out;
    }
    if (val is List) return val.map(_sortKeysDeep).toList();
    return val;
  }
  static String computeCanonicalContentHash(Map<String, dynamic> payload) {
    final slimmed = slimSyncPayload(payload);
    final canonical = <String, dynamic>{};
    slimmed.forEach((k, v) {
      if (k != 'synced_at' && k != 'exported_at') canonical[k] = v;
    });
    return sha256.convert(utf8.encode(jsonEncode(_sortKeysDeep(canonical)))).toString();
  }
  static ({Uint8List bytes, String contentSha256, int rawBytesLen, String contentType}) pack(Map<String, dynamic> payload, {String codec = 'bz2', bool slim = true}) {
    final prepared = slim ? slimSyncPayload(payload) : payload;
    final canonical = <String, dynamic>{};
    prepared.forEach((k, v) {
      if (k != 'synced_at' && k != 'exported_at') canonical[k] = v;
    });
    final contentSha256 = sha256.convert(utf8.encode(jsonEncode(_sortKeysDeep(canonical)))).toString();
    final raw = utf8.encode(jsonEncode(prepared));
    final compressed = compressBytes(raw, codec: codec);
    final ctype = contentTypeByCodec[codec.trim().toLowerCase()] ?? 'application/octet-stream';
    return (bytes: Uint8List.fromList(compressed), contentSha256: contentSha256, rawBytesLen: raw.length, contentType: ctype);
  }
  static Map<String, dynamic> unpack(List<int> blob) {
    final raw = decompressBytes(blob);
    final decoded = jsonDecode(utf8.decode(raw));
    final restored = _restoreValue(decoded);
    if (restored is! Map) throw Exception('同步数据包格式无效：顶层必须为 JSON 对象');
    return Map<String, dynamic>.from(restored);
  }
}
