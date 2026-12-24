import 'dart:convert';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:http/http.dart' as http;
import '../models/app_models.dart';
import 'desktop_bridge_store.dart';
import 'local_db_service.dart';

class ObjectStorageService {
  ObjectStorageService._();
  static final ObjectStorageService instance = ObjectStorageService._();

  static const String cloudSyncKey = 'sync/moshu_cloud_sync.json';
  static const String ragSyncKey = 'sync/moshu_rag_sync.json.gz';
  static const String ragJsonKey = 'rag/moshu_rag_library.json';

  /// Incremented whenever background startup cloud pull completes so mounted screens refresh automatically.
  final ValueNotifier<int> syncRevision = ValueNotifier<int>(0);

  bool _autoPushInFlight = false;
  Future<bool>? _autoPullFuture;
  DateTime? _lastAutoPushAt;

  static bool isCloudObjectMissingError(Object err) {
    final low = err.toString().toLowerCase();
    return low.contains('(404)') ||
        low.contains(' 404') ||
        low.contains('nosuchkey') ||
        low.contains('not_found') ||
        low.contains('object not found') ||
        low.contains('the specified key does not exist');
  }

  static bool isConfigured(AppSettings settings) {
    final ep = settings.objEndpoint.trim();
    final bucket = settings.objBucket.trim();
    final ak = settings.objAccessKey.trim();
    final sk = settings.objSecretKey.trim();
    if (ep.isEmpty || bucket.isEmpty || ak.isEmpty) return false;
    if (settings.objProvider == 'supabase_storage') {
      return true;
    }
    return sk.isNotEmpty;
  }

  /// Auto-pull from cloud object storage silently in background (fails softly if offline).
  Future<bool> autoPullOnStartup(
    LocalDbService db, {
    Duration timeout = const Duration(seconds: 15),
  }) {
    final existing = _autoPullFuture;
    if (existing != null) return existing;
    final fut = () async {
      try {
        final s = await db.getSettings();
        if (!s.autoCloudSync || !isConfigured(s)) return false;
        await () async {
          // Core bundle (`sync/moshu_cloud_sync.json`) already contains projects, chapters,
          // deconstruction reports, wind reports, rank lists & tombstones, so download it once only.
          await pullWorkspaceFromCloud(s, db);
          try {
            await pullRagLibraryFromCloud(s, db);
          } catch (_) {}
        }()
            .timeout(timeout);
        syncRevision.value++;
        return true;
      } catch (_) {
        return false;
      }
    }();
    _autoPullFuture = fut;
    fut.whenComplete(() {
      if (identical(_autoPullFuture, fut)) _autoPullFuture = null;
    });
    return fut;
  }

  /// Auto-push full workspace + RAG library silently when app backgrounds / closes.
  /// Waits briefly if startup silent pull is still in flight; aborts push on timeout to protect cloud.
  Future<bool> autoPushOnShutdown(
    LocalDbService db, {
    Duration timeout = const Duration(seconds: 18),
    bool force = false,
  }) async {
    if (_autoPushInFlight) return false;
    final now = DateTime.now();
    if (!force && _lastAutoPushAt != null && now.difference(_lastAutoPushAt!).inSeconds < 12) {
      return false;
    }
    _autoPushInFlight = true;
    try {
      final pullFut = _autoPullFuture;
      if (pullFut != null) {
        try {
          await pullFut.timeout(const Duration(seconds: 6));
        } catch (_) {
          // Startup pull still running past wait budget: abort shutdown push to avoid race or stale overwrite.
          return false;
        }
      }
      final s = await db.getSettings();
      if (!s.autoCloudSync || !isConfigured(s)) return false;
      await () async {
        await pushWorkspaceToCloud(s, db);
        try {
          await pushRagLibraryToCloud(s, db);
        } catch (_) {}
      }()
          .timeout(timeout);
      _lastAutoPushAt = DateTime.now();
      return true;
    } catch (_) {
      return false;
    } finally {
      _autoPushInFlight = false;
    }
  }

  Future<List<int>> downloadBytesWithFallback({
    required AppSettings settings,
    required List<String> objectKeys,
  }) async {
    Object? primaryErr;
    for (final key in objectKeys) {
      try {
        return await downloadBytes(settings: settings, objectKey: key);
      } catch (e) {
        primaryErr ??= e;
      }
    }
    throw primaryErr ?? Exception('无法从对象存储下载任何匹配文件');
  }

  List<int> _hmac(List<int> key, String msg) => Hmac(sha256, key).convert(utf8.encode(msg)).bytes;

  List<int> _signingKey(String secret, String dateStamp, String region, String service) {
    final kDate = _hmac(utf8.encode('AWS4$secret'), dateStamp);
    final kRegion = _hmac(kDate, region);
    final kService = _hmac(kRegion, service);
    return _hmac(kService, 'aws4_request');
  }

  Future<String> uploadBytes({
    required AppSettings settings,
    required String objectKey,
    required List<int> data,
    String contentType = 'application/octet-stream',
  }) async {
    final endpoint = settings.objEndpoint.trim().replaceAll(RegExp(r'/+$'), '');
    final bucket = settings.objBucket.trim();
    final key = objectKey.replaceFirst(RegExp(r'^/+'), '');
    if (endpoint.isEmpty || bucket.isEmpty) {
      throw Exception('请先在「设置」中配置对象存储 Endpoint 与 Bucket');
    }

    if (settings.objProvider == 'supabase_storage') {
      final apiKey = settings.objAccessKey.trim();
      if (apiKey.isEmpty) throw Exception('Supabase Storage 需填写 API Key');
      final encodedKey = key.split('/').map(Uri.encodeComponent).join('/');
      final url = Uri.parse('$endpoint/storage/v1/object/$bucket/$encodedKey');
      final res = await http
          .post(
            url,
            headers: {
              'Authorization': 'Bearer $apiKey',
              'apikey': apiKey,
              'Content-Type': contentType,
              'x-upsert': 'true',
            },
            body: data,
          )
          .timeout(const Duration(seconds: 120));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw Exception('Supabase Storage 上传失败 (${res.statusCode}): ${res.body}');
      }
      return url.toString();
    }

    // S3-compatible AWS SigV4
    final accessKey = settings.objAccessKey.trim();
    final secretKey = settings.objSecretKey.trim();
    if (accessKey.isEmpty || secretKey.isEmpty) {
      throw Exception('S3 兼容存储需填写 Access Key 与 Secret Key');
    }
    final parsed = Uri.parse(endpoint);
    final host = parsed.hasPort ? '${parsed.host}:${parsed.port}' : parsed.host;
    final basePath = parsed.path.replaceAll(RegExp(r'/+$'), '');
    final encodedKey = key.split('/').map(Uri.encodeComponent).join('/');
    final canonicalUri = '$basePath/$bucket/$encodedKey';
    final targetUri = Uri.parse('${parsed.scheme}://$host$canonicalUri');

    final now = DateTime.now().toUtc();
    String p2(int n) => n.toString().padLeft(2, '0');
    final dateStamp = '${now.year}${p2(now.month)}${p2(now.day)}';
    final amzDate = '${dateStamp}T${p2(now.hour)}${p2(now.minute)}${p2(now.second)}Z';
    final payloadHash = sha256.convert(data).toString();
    final region = settings.objRegion.trim().isEmpty ? 'auto' : settings.objRegion.trim();

    final canonicalHeaders = 'content-type:$contentType\n'
        'host:$host\n'
        'x-amz-content-sha256:$payloadHash\n'
        'x-amz-date:$amzDate\n';
    const signedHeaders = 'content-type;host;x-amz-content-sha256;x-amz-date';
    final canonicalRequest = 'PUT\n$canonicalUri\n\n$canonicalHeaders\n$signedHeaders\n$payloadHash';
    final scope = '$dateStamp/$region/s3/aws4_request';
    final stringToSign =
        'AWS4-HMAC-SHA256\n$amzDate\n$scope\n${sha256.convert(utf8.encode(canonicalRequest))}';
    final sKey = _signingKey(secretKey, dateStamp, region, 's3');
    final signature = Hmac(sha256, sKey).convert(utf8.encode(stringToSign)).toString();

    final res = await http
        .put(
          targetUri,
          headers: {
            'Content-Type': contentType,
            'x-amz-content-sha256': payloadHash,
            'x-amz-date': amzDate,
            'Authorization':
                'AWS4-HMAC-SHA256 Credential=$accessKey/$scope, SignedHeaders=$signedHeaders, Signature=$signature',
          },
          body: data,
        )
        .timeout(const Duration(seconds: 120));

    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('对象存储上传失败 (${res.statusCode}): ${res.body}');
    }
    return targetUri.toString();
  }

  Future<List<int>> downloadBytes({
    required AppSettings settings,
    required String objectKey,
  }) async {
    final endpoint = settings.objEndpoint.trim().replaceAll(RegExp(r'/+$'), '');
    final bucket = settings.objBucket.trim();
    final key = objectKey.replaceFirst(RegExp(r'^/+'), '');
    if (endpoint.isEmpty || bucket.isEmpty) {
      throw Exception('请先在「设置」中配置对象存储 Endpoint 与 Bucket');
    }

    if (settings.objProvider == 'supabase_storage') {
      final apiKey = settings.objAccessKey.trim();
      if (apiKey.isEmpty) throw Exception('Supabase Storage 需填写 API Key');
      final encodedKey = key.split('/').map(Uri.encodeComponent).join('/');
      final url = Uri.parse('$endpoint/storage/v1/object/$bucket/$encodedKey');
      final res = await http.get(
        url,
        headers: {
          'Authorization': 'Bearer $apiKey',
          'apikey': apiKey,
        },
      ).timeout(const Duration(seconds: 120));
      if (res.statusCode != 200) {
        throw Exception('Supabase Storage 下载失败 (${res.statusCode}): ${res.body}');
      }
      return res.bodyBytes;
    }

    final accessKey = settings.objAccessKey.trim();
    final secretKey = settings.objSecretKey.trim();
    if (accessKey.isEmpty || secretKey.isEmpty) {
      throw Exception('S3 兼容存储需填写 Access Key 与 Secret Key');
    }
    final parsed = Uri.parse(endpoint);
    final host = parsed.hasPort ? '${parsed.host}:${parsed.port}' : parsed.host;
    final basePath = parsed.path.replaceAll(RegExp(r'/+$'), '');
    final encodedKey = key.split('/').map(Uri.encodeComponent).join('/');
    final canonicalUri = '$basePath/$bucket/$encodedKey';
    final targetUri = Uri.parse('${parsed.scheme}://$host$canonicalUri');

    final now = DateTime.now().toUtc();
    String p2(int n) => n.toString().padLeft(2, '0');
    final dateStamp = '${now.year}${p2(now.month)}${p2(now.day)}';
    final amzDate = '${dateStamp}T${p2(now.hour)}${p2(now.minute)}${p2(now.second)}Z';
    final payloadHash = sha256.convert(const <int>[]).toString();
    final region = settings.objRegion.trim().isEmpty ? 'auto' : settings.objRegion.trim();

    final canonicalHeaders = 'host:$host\n'
        'x-amz-content-sha256:$payloadHash\n'
        'x-amz-date:$amzDate\n';
    const signedHeaders = 'host;x-amz-content-sha256;x-amz-date';
    final canonicalRequest = 'GET\n$canonicalUri\n\n$canonicalHeaders\n$signedHeaders\n$payloadHash';
    final scope = '$dateStamp/$region/s3/aws4_request';
    final stringToSign =
        'AWS4-HMAC-SHA256\n$amzDate\n$scope\n${sha256.convert(utf8.encode(canonicalRequest))}';
    final sKey = _signingKey(secretKey, dateStamp, region, 's3');
    final signature = Hmac(sha256, sKey).convert(utf8.encode(stringToSign)).toString();

    final res = await http.get(
      targetUri,
      headers: {
        'x-amz-content-sha256': payloadHash,
        'x-amz-date': amzDate,
        'Authorization':
            'AWS4-HMAC-SHA256 Credential=$accessKey/$scope, SignedHeaders=$signedHeaders, Signature=$signature',
      },
    ).timeout(const Duration(seconds: 120));

    if (res.statusCode != 200) {
      throw Exception('对象存储下载失败 (${res.statusCode}): ${res.body}');
    }
    return res.bodyBytes;
  }

  static List<int> _maybeGunzip(List<int> bytes) {
    if (bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
      return GZipDecoder().decodeBytes(bytes);
    }
    return bytes;
  }

  /// Lossless Schema v4 Read-Modify-Write merger with deletion tombstone propagation:
  /// preserves desktop/web-only tables while removing items covered by newer tombstones.
  static Map<String, dynamic> mergeWorkspacePayload(
    Map<String, dynamic>? existingRemote,
    List<Map<String, dynamic>> localEntries, {
    List<Map<String, dynamic>> localTombstones = const [],
  }) {
    final merged = existingRemote != null
        ? Map<String, dynamic>.from(existingRemote)
        : <String, dynamic>{};

    // Merge remote & local deletion tombstones (latest deleted_at wins per (entity_type, entity_key))
    final tombMap = <(String, String), String>{};
    final cutoff = DateTime.now().subtract(const Duration(days: 90)).toIso8601String().substring(0, 19);
    void ingestTombList(dynamic rawList) {
      if (rawList is! List) return;
      for (final item in rawList) {
        if (item is! Map) continue;
        final et = (item['entity_type'] ?? '').toString().trim();
        final ek = (item['entity_key'] ?? '').toString().trim();
        final dt = LocalDbService.normSyncTs(item['deleted_at']);
        if (et.isEmpty || ek.isEmpty || dt.isEmpty || dt.compareTo(cutoff) < 0) continue;
        final prev = tombMap[(et, ek)] ?? '';
        if (dt.compareTo(prev) > 0) tombMap[(et, ek)] = dt;
      }
    }

    ingestTombList(existingRemote?['tombstones']);
    ingestTombList(localTombstones);

    final remoteProjectsRaw = (merged['projects'] as List?) ?? const [];
    final remoteByTitle = <String, Map<String, dynamic>>{};
    final remoteOrder = <String>[];
    for (final raw in remoteProjectsRaw) {
      if (raw is! Map) continue;
      final entryMap = Map<String, dynamic>.from(raw);
      final pMap = entryMap['project'];
      if (pMap is! Map) continue;
      final title = (pMap['title'] ?? '').toString();
      if (title.isEmpty) continue;
      remoteByTitle[title] = entryMap;
      if (!remoteOrder.contains(title)) remoteOrder.add(title);
    }

    final mergedProjects = <Map<String, dynamic>>[];
    final handledTitles = <String>{};

    for (final localEntry in localEntries) {
      final localProj = Map<String, dynamic>.from((localEntry['project'] as Map?) ?? const {});
      final title = (localProj['title'] ?? '').toString();
      if (title.isEmpty) continue;
      final localProjTs = localProj['updated_at'] ?? localProj['created_at'];
      if (LocalDbService.isTombstoned(tombMap, 'project', title, localProjTs)) {
        handledTitles.add(title);
        continue;
      }
      tombMap.remove(('project', title));
      handledTitles.add(title);

      final remoteEntry = remoteByTitle[title];
      if (remoteEntry == null) {
        final newChapters = <Map<String, dynamic>>[];
        for (final lc in (localEntry['chapters'] as List?) ?? const []) {
          if (lc is! Map) continue;
          final chMap = Map<String, dynamic>.from(lc);
          final cNum = (chMap['chapter_num'] as num?)?.toInt() ?? 1;
          if (LocalDbService.isTombstoned(tombMap, 'chapter', '$title::$cNum', chMap['updated_at'])) {
            continue;
          }
          tombMap.remove(('chapter', '$title::$cNum'));
          final cStr = (chMap['content'] ?? '').toString();
          final rawH = (chMap['content_hash'] ?? '').toString().trim();
          chMap['content_hash'] = rawH.isNotEmpty ? rawH : Chapter.computeContentHash(cStr);
          chMap['story_day'] = (chMap['story_day'] ?? '').toString();
          chMap['story_location'] = (chMap['story_location'] ?? '').toString();
          newChapters.add(chMap);
        }
        mergedProjects.add({...localEntry, 'chapters': newChapters});
        continue;
      }

      // Preserve all desktop/web-only per-project tables and compare updated_at so stale mobile metadata never clobbers newer cloud edits
      final combinedEntry = Map<String, dynamic>.from(remoteEntry);
      final remoteProj = Map<String, dynamic>.from((remoteEntry['project'] as Map?) ?? const {});
      final localProjNewer = _isIncomingNewerOrEqual(localProj['updated_at'], remoteProj['updated_at']);
      if (localProjNewer) {
        combinedEntry['project'] = {...remoteProj, ...localProj};
      } else {
        final mergedProj = <String, dynamic>{...localProj, ...remoteProj};
        for (final fk in const [
          'logline',
          'world_bible',
          'character_matrix',
          'total_outline',
          'volume_outlines',
          'style_fingerprint',
        ]) {
          final remVal = (remoteProj[fk] ?? '').toString().trim();
          final locVal = (localProj[fk] ?? '').toString().trim();
          if (remVal.isEmpty && locVal.isNotEmpty) {
            mergedProj[fk] = localProj[fk];
          }
        }
        if (((remoteProj['benchmark_report_id'] as num?)?.toInt() ?? 0) == 0 &&
            ((localProj['benchmark_report_id'] as num?)?.toInt() ?? 0) != 0) {
          mergedProj['benchmark_report_id'] = localProj['benchmark_report_id'];
        }
        combinedEntry['project'] = mergedProj;
      }

      // Merge chapters by chapter_num while preserving remote scenes, versions & V4 chapter metadata
      final remoteChByNum = <int, Map<String, dynamic>>{};
      for (final rc in (remoteEntry['chapters'] as List?) ?? const []) {
        if (rc is! Map) continue;
        final cNum = (rc['chapter_num'] as num?)?.toInt();
        if (cNum != null) remoteChByNum[cNum] = Map<String, dynamic>.from(rc);
      }

      final mergedChapters = <Map<String, dynamic>>[];
      final seenChNums = <int>{};
      for (final lc in (localEntry['chapters'] as List?) ?? const []) {
        if (lc is! Map) continue;
        final localCh = Map<String, dynamic>.from(lc);
        final cNum = (localCh['chapter_num'] as num?)?.toInt() ?? 1;
        seenChNums.add(cNum);
        if (LocalDbService.isTombstoned(tombMap, 'chapter', '$title::$cNum', localCh['updated_at'])) {
          continue;
        }
        tombMap.remove(('chapter', '$title::$cNum'));
        final localContent = (localCh['content'] ?? '').toString();
        final localHashRaw = (localCh['content_hash'] ?? '').toString().trim();
        final effHash = localHashRaw.isNotEmpty ? localHashRaw : Chapter.computeContentHash(localContent);
        final localDay = (localCh['story_day'] ?? '').toString();
        final localLoc = (localCh['story_location'] ?? '').toString();

        final remoteCh = remoteChByNum[cNum];
        if (remoteCh != null) {
          final remoteDay = (remoteCh['story_day'] ?? '').toString();
          final remoteLoc = (remoteCh['story_location'] ?? '').toString();
          final remoteContent = (remoteCh['content'] ?? '').toString();
          final remoteHashRaw = (remoteCh['content_hash'] ?? '').toString().trim();
          final remoteEffHash = remoteHashRaw.isNotEmpty ? remoteHashRaw : Chapter.computeContentHash(remoteContent);
          final localChNewer = _isIncomingNewerOrEqual(localCh['updated_at'], remoteCh['updated_at']);
          if (localChNewer || remoteContent.trim().isEmpty) {
            mergedChapters.add({
              ...remoteCh,
              ...localCh,
              'story_day': localDay.isNotEmpty ? localDay : remoteDay,
              'story_location': localLoc.isNotEmpty ? localLoc : remoteLoc,
              'content_hash': effHash,
              if (remoteCh['scenes'] != null) 'scenes': remoteCh['scenes'],
              if (remoteCh['versions'] != null) 'versions': remoteCh['versions'],
            });
          } else {
            mergedChapters.add({
              ...localCh,
              ...remoteCh,
              'story_day': remoteDay.isNotEmpty ? remoteDay : localDay,
              'story_location': remoteLoc.isNotEmpty ? remoteLoc : localLoc,
              'content_hash': remoteEffHash,
              if (remoteCh['scenes'] != null) 'scenes': remoteCh['scenes'],
              if (remoteCh['versions'] != null) 'versions': remoteCh['versions'],
            });
          }
        } else {
          mergedChapters.add({
            ...localCh,
            'story_day': localDay,
            'story_location': localLoc,
            'content_hash': effHash,
          });
        }
      }
      for (final kv in remoteChByNum.entries) {
        if (!seenChNums.contains(kv.key)) {
          if (LocalDbService.isTombstoned(tombMap, 'chapter', '$title::${kv.key}', kv.value['updated_at'])) {
            continue;
          }
          mergedChapters.add(kv.value);
        }
      }
      mergedChapters.sort(
        (a, b) => ((a['chapter_num'] as num?)?.toInt() ?? 0).compareTo((b['chapter_num'] as num?)?.toInt() ?? 0),
      );
      combinedEntry['chapters'] = mergedChapters;

      final localVms = (localEntry['volume_memories'] as List?) ?? const [];
      if (localVms.isNotEmpty) {
        combinedEntry['volume_memories'] = localVms;
      }

      mergedProjects.add(combinedEntry);
    }

    // Retain remote-only projects unless explicitly tombstoned
    for (final title in remoteOrder) {
      if (!handledTitles.contains(title)) {
        final rem = remoteByTitle[title];
        if (rem != null) {
          final remProj = rem['project'] is Map ? Map<String, dynamic>.from(rem['project'] as Map) : const <String, dynamic>{};
          if (LocalDbService.isTombstoned(tombMap, 'project', title, remProj['updated_at'] ?? remProj['created_at'])) {
            continue;
          }
          // Also prune individually tombstoned chapters inside remote-only project
          final remChs = (rem['chapters'] as List?) ?? const [];
          final keptChs = <dynamic>[];
          for (final rc in remChs) {
            if (rc is Map) {
              final cNum = (rc['chapter_num'] as num?)?.toInt();
              if (cNum != null && LocalDbService.isTombstoned(tombMap, 'chapter', '$title::$cNum', rc['updated_at'])) {
                continue;
              }
            }
            keptChs.add(rc);
          }
          mergedProjects.add({...rem, 'chapters': keptChs});
        }
      }
    }

    // Prune tombstoned global collections in remote bundle so deletions propagate to cloud
    if (merged['book_deconstruct_reports'] is List) {
      merged['book_deconstruct_reports'] = (merged['book_deconstruct_reports'] as List).where((raw) {
        if (raw is! Map) return true;
        final bkey = (raw['book_key'] ?? '').toString().trim();
        if (bkey.isEmpty) return true;
        return !LocalDbService.isTombstoned(tombMap, 'book_report', bkey, raw['updated_at'] ?? raw['created_at']);
      }).toList();
    }
    if (merged['trend_wind_reports'] is List) {
      merged['trend_wind_reports'] = (merged['trend_wind_reports'] as List).where((raw) {
        if (raw is! Map) return true;
        final t = (raw['title'] ?? '').toString().trim();
        final c = (raw['created_at'] ?? '').toString().trim();
        final ts = raw['updated_at'] ?? c;
        if (t.isEmpty) return true;
        return !LocalDbService.isTombstoned(tombMap, 'wind_report', '$t||$c', ts) &&
            !LocalDbService.isTombstoned(tombMap, 'wind_report', t, ts);
      }).toList();
    }
    if (merged['rank_lists'] is List) {
      merged['rank_lists'] = (merged['rank_lists'] as List).where((raw) {
        if (raw is! Map) return true;
        final meta = raw['list'] is Map ? (raw['list'] as Map) : raw;
        final plat = (meta['platform'] ?? 'custom').toString().trim();
        final sname = (meta['source_name'] ?? '').toString().trim();
        final ts = meta['created_at'];
        if (sname.isEmpty) return true;
        return !LocalDbService.isTombstoned(tombMap, 'rank_list', '$plat||$sname', ts) &&
            !LocalDbService.isTombstoned(tombMap, 'rank_list', sname, ts);
      }).toList();
    }
    if (merged['trope_formulas'] is List) {
      merged['trope_formulas'] = (merged['trope_formulas'] as List).where((raw) {
        if (raw is! Map) return true;
        final t = (raw['title'] ?? '').toString().trim();
        if (t.isEmpty) return true;
        return !LocalDbService.isTombstoned(tombMap, 'trope_formula', t, raw['created_at']);
      }).toList();
    }
    if (merged['competitor_watchlist'] is List) {
      merged['competitor_watchlist'] = (merged['competitor_watchlist'] as List).where((raw) {
        if (raw is! Map) return true;
        final bkey = (raw['book_key'] ?? '').toString().trim();
        if (bkey.isEmpty) return true;
        return !LocalDbService.isTombstoned(tombMap, 'competitor_watch', bkey, raw['updated_at'] ?? raw['created_at']);
      }).toList();
    }

    merged['schema_version'] = 4;
    merged['synced_at'] = DateTime.now().toIso8601String();
    merged['projects'] = mergedProjects;
    merged['tombstones'] = tombMap.entries
        .map((e) => {
              'entity_type': e.key.$1,
              'entity_key': e.key.$2,
              'deleted_at': e.value,
            })
        .toList();
    return merged;
  }

  Future<int> pushWorkspaceToCloud(AppSettings settings, LocalDbService db) async {
    // Read-Modify-Write: download existing remote bundle first to preserve schema v3/v4 tables
    // and apply remote deletion tombstones before exporting local rows.
    Map<String, dynamic>? existingRemote;
    try {
      final rawBytes = await downloadBytes(
        settings: settings,
        objectKey: cloudSyncKey,
      );
      final decoded = jsonDecode(utf8.decode(_maybeGunzip(rawBytes)));
      if (decoded is Map<String, dynamic>) {
        existingRemote = decoded;
        if (decoded['tombstones'] is List && (decoded['tombstones'] as List).isNotEmpty) {
          final mergedTombs = await db.mergeIncomingTombstones(decoded['tombstones']);
          await db.applyCoreTombstonesToLocalDb(mergedTombs);
        }
      }
    } catch (e) {
      // Only treat explicit 404 / NoSuchKey as first-time empty cloud; abort push on network/auth errors
      // so desktop-only tables and remote projects are never accidentally wiped.
      if (!isCloudObjectMissingError(e)) {
        rethrow;
      }
      existingRemote = null;
    }

    final projects = await db.listProjects();
    final entries = <Map<String, dynamic>>[];
    for (final p in projects) {
      final chs = p.id != null ? await db.listChapters(p.id!) : <Chapter>[];
      final vms = p.id != null ? await db.listVolumeMemories(p.id!) : <VolumeMemory>[];
      entries.add({
        'project': p.toDbMap(),
        'chapters': chs.map((c) => c.toDbMap()).toList(),
        'volume_memories': vms.map((v) => v.toDbMap()).toList(),
      });
    }

    final localTombstones = await db.loadSyncTombstones();
    final merged = mergeWorkspacePayload(
      existingRemote,
      entries,
      localTombstones: localTombstones,
    );
    final payload = jsonEncode(merged);
    await uploadBytes(
      settings: settings,
      objectKey: cloudSyncKey,
      data: utf8.encode(payload),
      contentType: 'application/json; charset=utf-8',
    );
    return projects.length;
  }

  static String _normIsoTs(Object? raw) {
    final s = (raw ?? '').toString().trim();
    if (s.length >= 19 && s[4] == '-' && s[7] == '-') {
      return s.substring(0, 19).replaceFirst(' ', 'T');
    }
    return s;
  }

  static bool _isIncomingNewerOrEqual(Object? incomingTs, Object? localTs) {
    final inc = _normIsoTs(incomingTs);
    final loc = _normIsoTs(localTs);
    if (loc.isEmpty) return true;
    if (inc.isEmpty) return false;
    return inc.compareTo(loc) >= 0;
  }

  Future<void> _saveConflictSnapshotDedup(
    int chapterId,
    String label,
    String content,
    String createdAt,
  ) async {
    if (content.trim().isEmpty) return;
    try {
      final rawDb = await DesktopBridgeStore.instance.readyDb();
      final existing = await rawDb.query(
        'chapter_versions',
        columns: ['content'],
        where: 'chapter_id = ?',
        whereArgs: [chapterId],
        orderBy: 'id DESC',
        limit: 12,
      );
      final targetHash = Chapter.computeContentHash(content);
      for (final r in existing) {
        if (Chapter.computeContentHash((r['content'] ?? '').toString()) == targetHash) {
          return;
        }
      }
      await rawDb.insert('chapter_versions', {
        'chapter_id': chapterId,
        'label': label,
        'content': content,
        'created_at': createdAt,
      });
    } catch (_) {}
  }

  /// Apply a decoded `sync/moshu_cloud_sync.json` bundle incrementally into local SQLite.
  /// Compares `updated_at` and `content_hash` so newer local edits are never silently clobbered
  /// and divergent chapters preserve conflict snapshots into `chapter_versions`.
  Future<Map<String, int>> applyWorkspaceBundle(
    Map<String, dynamic> decoded,
    LocalDbService db, {
    bool respectLocalTombstones = true,
  }) async {
    final tombMap = await db.mergeIncomingTombstones(
      decoded['tombstones'],
      respectLocalTombstones: respectLocalTombstones,
    );
    final tombDeleted = await db.applyCoreTombstonesToLocalDb(tombMap);

    final entries = (decoded['projects'] as List?) ?? [];
    final localProjects = await db.listProjects();
    final localByTitle = {for (final p in localProjects) p.title: p};
    int pulled = 0;
    int updatedChapters = 0;
    int skippedChapters = 0;
    int conflictsPreserved = 0;

    for (final raw in entries) {
      if (raw is! Map) continue;
      final pMap = raw['project'];
      if (pMap is! Map) continue;
      final title = (pMap['title'] ?? '').toString();
      if (title.isEmpty) continue;
      final now = DateTime.now().toIso8601String().substring(0, 19);
      final inProjUpd = (pMap['updated_at'] ?? pMap['created_at'] ?? now).toString();
      if (LocalDbService.isTombstoned(tombMap, 'project', title, inProjUpd)) {
        continue;
      }
      if (tombMap.containsKey(('project', title))) {
        await db.clearSyncTombstone('project', title);
      }

      final existing = localByTitle[title];
      int localPid;
      if (existing == null) {
        final created = await db.createProject(
          NovelProject(
            title: title,
            genre: (pMap['genre'] ?? '玄幻').toString(),
            logline: (pMap['logline'] ?? '').toString(),
            outlineStyle: (pMap['outline_style'] ?? 'chronicle').toString(),
            worldBible: (pMap['world_bible'] ?? '').toString(),
            characterMatrix: (pMap['character_matrix'] ?? '').toString(),
            totalOutline: (pMap['total_outline'] ?? '').toString(),
            volumeOutlines: (pMap['volume_outlines'] ?? '').toString(),
            styleFingerprint: (pMap['style_fingerprint'] ?? '').toString(),
            benchmarkReportId: (pMap['benchmark_report_id'] as num?)?.toInt() ?? 0,
            createdAt: (pMap['created_at'] ?? now).toString(),
            updatedAt: inProjUpd,
          ),
        );
        localPid = created.id!;
      } else {
        localPid = existing.id!;
        if (_isIncomingNewerOrEqual(inProjUpd, existing.updatedAt)) {
          await db.updateProject(
            existing.copyWith(
              genre: (pMap['genre'] ?? existing.genre).toString(),
              logline: (pMap['logline'] ?? existing.logline).toString(),
              outlineStyle: (pMap['outline_style'] ?? existing.outlineStyle).toString(),
              worldBible: (pMap['world_bible'] ?? existing.worldBible).toString(),
              characterMatrix: (pMap['character_matrix'] ?? existing.characterMatrix).toString(),
              totalOutline: (pMap['total_outline'] ?? existing.totalOutline).toString(),
              volumeOutlines: (pMap['volume_outlines'] ?? existing.volumeOutlines).toString(),
              styleFingerprint: (pMap['style_fingerprint'] ?? existing.styleFingerprint).toString(),
              benchmarkReportId: (pMap['benchmark_report_id'] as num?)?.toInt() ?? existing.benchmarkReportId,
              updatedAt: inProjUpd,
            ),
          );
        } else {
          // Preserve newer local metadata; backfill only empty fields from remote
          await db.updateProject(
            existing.copyWith(
              logline: existing.logline.isNotEmpty ? existing.logline : (pMap['logline'] ?? '').toString(),
              worldBible: existing.worldBible.isNotEmpty ? existing.worldBible : (pMap['world_bible'] ?? '').toString(),
              characterMatrix: existing.characterMatrix.isNotEmpty
                  ? existing.characterMatrix
                  : (pMap['character_matrix'] ?? '').toString(),
              totalOutline:
                  existing.totalOutline.isNotEmpty ? existing.totalOutline : (pMap['total_outline'] ?? '').toString(),
              volumeOutlines: existing.volumeOutlines.isNotEmpty
                  ? existing.volumeOutlines
                  : (pMap['volume_outlines'] ?? '').toString(),
              styleFingerprint: existing.styleFingerprint.isNotEmpty
                  ? existing.styleFingerprint
                  : (pMap['style_fingerprint'] ?? '').toString(),
              benchmarkReportId: existing.benchmarkReportId != 0
                  ? existing.benchmarkReportId
                  : ((pMap['benchmark_report_id'] as num?)?.toInt() ?? 0),
              updatedAt: existing.updatedAt,
            ),
          );
        }
      }

      final localChs = await db.listChapters(localPid);
      final localByNum = {for (final c in localChs) c.chapterNum: c};
      final chList = (raw['chapters'] as List?) ?? [];
      for (final rc in chList) {
        if (rc is! Map) continue;
        final cNum = (rc['chapter_num'] as num?)?.toInt() ?? 1;
        final exCh = localByNum[cNum];
        final inTitle = (rc['title'] ?? '第$cNum章').toString();
        final inOutline = (rc['outline'] ?? '').toString();
        final inContent = (rc['content'] ?? '').toString();
        final inSummary = (rc['summary'] ?? '').toString();
        final inDay = (rc['story_day'] ?? '').toString();
        final inLoc = (rc['story_location'] ?? '').toString();
        final inUpd = (rc['updated_at'] ?? now).toString();
        final chTombKey = '$title::$cNum';
        if (LocalDbService.isTombstoned(tombMap, 'chapter', chTombKey, inUpd)) {
          skippedChapters++;
          continue;
        }
        if (tombMap.containsKey(('chapter', chTombKey))) {
          await db.clearSyncTombstone('chapter', chTombKey);
        }
        final rawHash = (rc['content_hash'] ?? '').toString().trim();
        final inHash = rawHash.isNotEmpty ? rawHash : Chapter.computeContentHash(inContent);

        if (exCh == null) {
          await db.createChapter(
            Chapter(
              projectId: localPid,
              chapterNum: cNum,
              title: inTitle,
              outline: inOutline,
              content: inContent,
              summary: inSummary,
              storyDay: inDay,
              storyLocation: inLoc,
              contentHash: inHash,
              updatedAt: inUpd,
            ),
          );
          updatedChapters++;
        } else {
          final localHash = exCh.contentHash.isNotEmpty
              ? exCh.contentHash
              : Chapter.computeContentHash(exCh.content);
          final sameMeta = exCh.title == inTitle &&
              exCh.outline == inOutline &&
              exCh.summary == inSummary &&
              exCh.storyDay == inDay &&
              exCh.storyLocation == inLoc;
          if (localHash == inHash && sameMeta) {
            skippedChapters++;
          } else if (exCh.content.trim().isNotEmpty && inContent.trim().isNotEmpty && localHash != inHash) {
            if (_isIncomingNewerOrEqual(inUpd, exCh.updatedAt)) {
              if (exCh.id != null) {
                await _saveConflictSnapshotDedup(exCh.id!, '[同步冲突保留 · $now]', exCh.content, now);
                conflictsPreserved++;
              }
              await db.updateChapter(
                exCh.copyWith(
                  title: inTitle,
                  outline: inOutline,
                  content: inContent,
                  summary: inSummary,
                  storyDay: inDay,
                  storyLocation: inLoc,
                  contentHash: inHash,
                  updatedAt: inUpd,
                ),
              );
              updatedChapters++;
            } else {
              if (exCh.id != null) {
                await _saveConflictSnapshotDedup(exCh.id!, '[远端冲突备份 · $now]', inContent, now);
                conflictsPreserved++;
              }
              skippedChapters++;
            }
          } else if (_isIncomingNewerOrEqual(inUpd, exCh.updatedAt) || exCh.content.trim().isEmpty) {
            final effContent = inContent.isNotEmpty ? inContent : exCh.content;
            await db.updateChapter(
              exCh.copyWith(
                title: inTitle,
                outline: inOutline.isNotEmpty ? inOutline : exCh.outline,
                content: effContent,
                summary: inSummary.isNotEmpty ? inSummary : exCh.summary,
                storyDay: inDay.isNotEmpty ? inDay : exCh.storyDay,
                storyLocation: inLoc.isNotEmpty ? inLoc : exCh.storyLocation,
                contentHash: inContent.isNotEmpty ? inHash : localHash,
                updatedAt: inUpd,
              ),
            );
            updatedChapters++;
          } else {
            skippedChapters++;
          }
        }
      }
      final vmList = (raw['volume_memories'] as List?) ?? [];
      if (vmList.isNotEmpty) {
        final existingVms = await db.listVolumeMemories(localPid);
        final mergedVmMap = <String, VolumeMemory>{
          for (final vm in existingVms) '${vm.volumeIndex}:${vm.chapterStart}:${vm.chapterEnd}': vm,
        };
        for (final rvm in vmList) {
          if (rvm is! Map) continue;
          final summary = (rvm['summary'] ?? '').toString().trim();
          if (summary.isEmpty) continue;
          final cand = VolumeMemory(
            projectId: localPid,
            volumeIndex: (rvm['volume_index'] as num?)?.toInt() ?? 1,
            chapterStart: (rvm['chapter_start'] as num?)?.toInt() ?? 1,
            chapterEnd: (rvm['chapter_end'] as num?)?.toInt() ?? 1,
            summary: summary,
            openForeshadows: (rvm['open_foreshadows'] ?? '').toString(),
            updatedAt: (rvm['updated_at'] ?? now).toString(),
          );
          final k = '${cand.volumeIndex}:${cand.chapterStart}:${cand.chapterEnd}';
          final prev = mergedVmMap[k];
          if (prev == null || _isIncomingNewerOrEqual(cand.updatedAt, prev.updatedAt)) {
            mergedVmMap[k] = cand;
          }
        }
        await db.replaceVolumeMemories(localPid, mergedVmMap.values.toList());
      }
      pulled++;
    }

    // Also pull synced commercial book deconstruction reports & trend wind reports from core cloud bundle
    final rawReports = decoded['book_deconstruct_reports'];
    if (rawReports is List && rawReports.isNotEmpty) {
      final filteredReports = rawReports.where((r) {
        if (r is! Map) return false;
        final bkey = (r['book_key'] ?? '').toString().trim();
        return bkey.isEmpty || !LocalDbService.isTombstoned(tombMap, 'book_report', bkey, r['updated_at'] ?? r['created_at']);
      }).toList();
      if (filteredReports.isNotEmpty) {
        await db.upsertBookReportsFromCloud(filteredReports);
      }
    }
    final rawWinds = decoded['trend_wind_reports'];
    if (rawWinds is List && rawWinds.isNotEmpty) {
      final filteredWinds = rawWinds.where((w) {
        if (w is! Map) return false;
        final t = (w['title'] ?? '').toString().trim();
        final c = (w['created_at'] ?? '').toString().trim();
        final ts = w['updated_at'] ?? c;
        return t.isEmpty ||
            (!LocalDbService.isTombstoned(tombMap, 'wind_report', '$t||$c', ts) &&
                !LocalDbService.isTombstoned(tombMap, 'wind_report', t, ts));
      }).toList();
      if (filteredWinds.isNotEmpty) {
        await db.upsertWindReportsFromCloud(filteredWinds);
      }
    }
    final rawRanks = decoded['rank_lists'];
    if (rawRanks is List && rawRanks.isNotEmpty) {
      final filteredRanks = rawRanks.where((rl) {
        if (rl is! Map) return false;
        final meta = rl['list'] is Map ? (rl['list'] as Map) : rl;
        final plat = (meta['platform'] ?? 'custom').toString().trim();
        final sname = (meta['source_name'] ?? '').toString().trim();
        final ts = meta['created_at'];
        return sname.isEmpty ||
            (!LocalDbService.isTombstoned(tombMap, 'rank_list', '$plat||$sname', ts) &&
                !LocalDbService.isTombstoned(tombMap, 'rank_list', sname, ts));
      }).toList();
      if (filteredRanks.isNotEmpty) {
        await db.upsertRankListsFromCloud(filteredRanks);
      }
    }
    return {
      'projects': pulled,
      'updated_chapters': updatedChapters,
      'skipped_chapters': skippedChapters,
      'conflicts_preserved': conflictsPreserved,
      'tombstones_deleted': tombDeleted,
    };
  }

  Future<int> pullWorkspaceFromCloud(AppSettings settings, LocalDbService db) async {
    final bytes = await downloadBytes(
      settings: settings,
      objectKey: cloudSyncKey,
    );
    final decoded = jsonDecode(utf8.decode(_maybeGunzip(bytes))) as Map<String, dynamic>;
    final stats = await applyWorkspaceBundle(decoded, db);
    return stats['projects'] ?? 0;
  }

  Future<String> uploadSingleRagBook(AppSettings settings, LocalDbService db, int bookId) async {
    final data = await db.exportRagBookJson(bookId);
    final title = (data['book']?['title'] ?? 'book_$bookId').toString();
    final safe = title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    return uploadBytes(
      settings: settings,
      objectKey: 'rag/${safe}_rag_chunks.json',
      data: utf8.encode(jsonEncode(data)),
      contentType: 'application/json; charset=utf-8',
    );
  }

  Future<int> pushRagLibraryToCloud(AppSettings settings, LocalDbService db) async {
    // Download remote gzip bundle first so remote tombstones are merged & tombstoned books are pruned
    Map<String, dynamic>? remoteRagJson;
    try {
      final remoteGz = await downloadBytes(
        settings: settings,
        objectKey: ragSyncKey,
      );
      final decoded = jsonDecode(utf8.decode(_maybeGunzip(remoteGz)));
      if (decoded is Map) {
        remoteRagJson = Map<String, dynamic>.from(decoded);
      }
    } catch (e) {
      // Only treat explicit 404 / NoSuchKey as no remote RAG bundle yet; rethrow on network/auth errors.
      if (!isCloudObjectMissingError(e)) {
        rethrow;
      }
      remoteRagJson = null;
    }

    final tombMap = await db.mergeIncomingTombstones(
      remoteRagJson?['tombstones'],
      respectLocalTombstones: true,
      entityTypes: const ['rag_book'],
    );
    await db.applyRagTombstonesToLocalDb(tombMap);

    final books = await db.listRagBooks();
    final localList = <Map<String, dynamic>>[];
    final localTitles = <String>{};
    for (final b in books) {
      if (b.id != null) {
        final exported = await db.exportRagBookJson(b.id!);
        localList.add(exported);
        localTitles.add(b.title);
      }
    }

    final mergedForV3 = <Map<String, dynamic>>[...localList];
    if (remoteRagJson != null && remoteRagJson['rag_books'] is List) {
      for (final rb in remoteRagJson['rag_books'] as List) {
        if (rb is Map) {
          final bObj = rb['book'] is Map ? (rb['book'] as Map) : rb;
          final t = (bObj['title'] ?? '').toString();
          if (t.isNotEmpty &&
              !localTitles.contains(t) &&
              !LocalDbService.isTombstoned(tombMap, 'rag_book', t, bObj['created_at'])) {
            mergedForV3.add(Map<String, dynamic>.from(rb));
          }
        }
      }
    }

    final ragTombstones = await db.loadSyncTombstones(entityTypes: const ['rag_book']);
    final nowIso = DateTime.now().toIso8601String();
    final gzPayloadBytes = GZipEncoder().encode(
      utf8.encode(
        jsonEncode({
          'schema_version': 3,
          'synced_at': nowIso,
          'rag_books': mergedForV3,
          'tombstones': ragTombstones,
        }),
      ),
    );
    await uploadBytes(
      settings: settings,
      objectKey: ragSyncKey,
      data: gzPayloadBytes,
      contentType: 'application/gzip',
    );

    // Keep RAG JSON key in sync
    final legacyPayload = jsonEncode({
      'synced_at': nowIso,
      'books': mergedForV3,
      'tombstones': ragTombstones,
    });
    await uploadBytes(
      settings: settings,
      objectKey: ragJsonKey,
      data: utf8.encode(legacyPayload),
      contentType: 'application/json; charset=utf-8',
    );
    return localList.length;
  }

  Future<int> pullRagLibraryFromCloud(AppSettings settings, LocalDbService db) async {
    // Prefer gzip bundle (`sync/moshu_rag_sync.json.gz`), falling back to JSON (`rag/moshu_rag_library.json`)
    final bytes = await downloadBytesWithFallback(
      settings: settings,
      objectKeys: const [ragSyncKey, ragJsonKey],
    );
    final payload = jsonDecode(utf8.decode(_maybeGunzip(bytes))) as Map<String, dynamic>;
    return db.importRagPayloadJson(payload);
  }

  /// Pull ALL discovery / deconstruction assets from cloud object storage:
  /// 1) RAG reference books & chunks (`sync/moshu_rag_sync.json.gz` / `rag/moshu_rag_library.json`)
  /// 2) Rank book deconstruction reports & trend wind reports (`sync/moshu_cloud_sync.json`)
  Future<Map<String, int>> pullAllDiscoveryFromCloud(AppSettings settings, LocalDbService db) async {
    int ragBooks = 0;
    int bookReports = 0;
    int windReports = 0;
    int rankLists = 0;
    Object? lastErr;
    bool anySucceeded = false;

    try {
      ragBooks = await pullRagLibraryFromCloud(settings, db);
      anySucceeded = true;
    } catch (e) {
      lastErr = e;
    }

    try {
      final coreBytes = await downloadBytes(
        settings: settings,
        objectKey: cloudSyncKey,
      );
      final decoded = jsonDecode(utf8.decode(_maybeGunzip(coreBytes)));
      if (decoded is Map<String, dynamic>) {
        anySucceeded = true;
        final tombMap = await db.mergeIncomingTombstones(decoded['tombstones']);
        await db.applyCoreTombstonesToLocalDb(tombMap);
        final rawReports = decoded['book_deconstruct_reports'];
        if (rawReports is List && rawReports.isNotEmpty) {
          final keptReports = rawReports.where((r) {
            if (r is! Map) return false;
            final bkey = (r['book_key'] ?? '').toString().trim();
            return bkey.isEmpty ||
                !LocalDbService.isTombstoned(tombMap, 'book_report', bkey, r['updated_at'] ?? r['created_at']);
          }).toList();
          if (keptReports.isNotEmpty) {
            bookReports = await db.upsertBookReportsFromCloud(keptReports);
          }
        }
        final rawWinds = decoded['trend_wind_reports'];
        if (rawWinds is List && rawWinds.isNotEmpty) {
          final keptWinds = rawWinds.where((w) {
            if (w is! Map) return false;
            final t = (w['title'] ?? '').toString().trim();
            final c = (w['created_at'] ?? '').toString().trim();
            final ts = w['updated_at'] ?? c;
            return t.isEmpty ||
                (!LocalDbService.isTombstoned(tombMap, 'wind_report', '$t||$c', ts) &&
                    !LocalDbService.isTombstoned(tombMap, 'wind_report', t, ts));
          }).toList();
          if (keptWinds.isNotEmpty) {
            windReports = await db.upsertWindReportsFromCloud(keptWinds);
          }
        }
        final rawRanks = decoded['rank_lists'];
        if (rawRanks is List && rawRanks.isNotEmpty) {
          final keptRanks = rawRanks.where((rl) {
            if (rl is! Map) return false;
            final meta = rl['list'] is Map ? (rl['list'] as Map) : rl;
            final plat = (meta['platform'] ?? 'custom').toString().trim();
            final sname = (meta['source_name'] ?? '').toString().trim();
            final ts = meta['created_at'];
            return sname.isEmpty ||
                (!LocalDbService.isTombstoned(tombMap, 'rank_list', '$plat||$sname', ts) &&
                    !LocalDbService.isTombstoned(tombMap, 'rank_list', sname, ts));
          }).toList();
          if (keptRanks.isNotEmpty) {
            rankLists = await db.upsertRankListsFromCloud(keptRanks);
          }
        }
      }
    } catch (e) {
      lastErr = e;
    }

    if (!anySucceeded && lastErr != null) {
      throw lastErr;
    }
    return {
      'rag_books': ragBooks,
      'book_reports': bookReports,
      'wind_reports': windReports,
      'rank_lists': rankLists,
    };
  }
}
