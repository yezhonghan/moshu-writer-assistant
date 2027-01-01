import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:http/http.dart' as http;
import '../models/app_models.dart';
import 'desktop_bridge_store.dart';
import 'local_db_service.dart';
import 'mobile_intel_log_service.dart';
import 'sync_codec.dart';

class ObjectStorageService {
  ObjectStorageService._();
  static final ObjectStorageService instance = ObjectStorageService._();

  static const String cloudSyncKey = 'sync/moshu_cloud_sync.json';
  static const String marketSyncKey = 'sync/moshu_market_sync.json.xz';
  static const Set<String> _hotTombTypes = {'project', 'chapter', 'trope_formula', 'ai_history'};
  static const Set<String> _marketTombTypes = {'rank_list', 'book_report', 'wind_report', 'competitor_watch'};
  static const String ragSyncKey = 'sync/moshu_rag_sync.json.gz';
  static const String ragJsonKey = 'rag/moshu_rag_library.json';
  static const String deconstructCacheSyncKey = 'sync/moshu_deconstruct_cache.json.gz';
  static const String usageSyncKey = 'sync/moshu_usage_sync.json.gz';
  static const String ragManifestKey = 'sync/rag_manifest.json.xz';
  static const String ragShardPrefix = 'sync/rag_books/';

  static String scopeKey(AppSettings s) => '${s.objProvider.trim().toLowerCase()}|${s.objEndpoint.trim().replaceAll(RegExp(r'/+$'), '').toLowerCase()}|${s.objBucket.trim()}';

  /// Incremented whenever background startup cloud pull completes so mounted screens refresh automatically.
  final ValueNotifier<int> syncRevision = ValueNotifier<int>(0);

  Future<({String url, String etag, int size})> Function(AppSettings settings, String objectKey, List<int> data, String contentType)? debugUploadOverride;
  Future<({bool notModified, List<int> bytes, String etag})> Function(AppSettings settings, String objectKey, String ifNoneMatch)? debugDownloadOverride;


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

  Future<bool>? _autoPullFuture;
  bool _autoPushInFlight = false;
  DateTime? _lastAutoPushAt;

  /// Auto-pull from cloud object storage silently in background (fails softly if offline).
  Future<bool> autoPullOnStartup(LocalDbService db, {Duration timeout = const Duration(seconds: 15)}) {
    final existing = _autoPullFuture;
    if (existing != null) { return existing; }
    final fut = () async {
      try {
        final s = await db.getSettings();
        if (!s.autoCloudSync || !isConfigured(s)) { return false; }
        await () async {
          await pullWorkspaceFromCloud(s, db);
          try { await pullAllDiscoveryFromCloud(s, db); } catch (_) {}
          try { await pullDeconstructCacheFromCloud(s); } catch (_) {}
          try { await pullLlmUsageFromCloud(s); } catch (_) {}
        }().timeout(timeout);
        syncRevision.value++;
        return true;
      } catch (_) { return false; }
    }();
    _autoPullFuture = fut;
    fut.whenComplete(() { if (identical(_autoPullFuture, fut)) { _autoPullFuture = null; } });
    return fut;
  }

  /// Auto-push workspace (hot+cold with 304 snapshot reuse) + sharded RAG silently on background/close.
  Future<bool> autoPushOnShutdown(LocalDbService db, {Duration timeout = const Duration(seconds: 18), bool force = false}) async {
    if (_autoPushInFlight) { return false; }
    final now = DateTime.now();
    if (!force && _lastAutoPushAt != null && now.difference(_lastAutoPushAt!).inSeconds < 12) { return false; }
    _autoPushInFlight = true;
    try {
      final pullFut = _autoPullFuture;
      if (pullFut != null) {
        try { await pullFut.timeout(const Duration(seconds: 6)); } catch (_) { return false; }
      }
      final s = await db.getSettings();
      if (!s.autoCloudSync || !isConfigured(s)) { return false; }
      await () async {
        await pushWorkspaceToCloud(s, db);
        try { await pushRagLibraryToCloud(s, db); } catch (_) {}
        try { await pushDeconstructCacheToCloud(s); } catch (_) {}
        try { await pushLlmUsageToCloud(s); } catch (_) {}
      }().timeout(timeout);
      _lastAutoPushAt = DateTime.now();
      return true;
    } catch (_) { return false; } finally { _autoPushInFlight = false; }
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

  Future<({String url, String etag, int size})> uploadBytesWithMeta({required AppSettings settings, required String objectKey, required List<int> data, String contentType = 'application/octet-stream'}) async {
    if (debugUploadOverride != null) return debugUploadOverride!(settings, objectKey, data, contentType);
    final endpoint = settings.objEndpoint.trim().replaceAll(RegExp(r'/+$'), '');
    final bucket = settings.objBucket.trim();
    final key = objectKey.replaceFirst(RegExp(r'^/+'), '');
    if (endpoint.isEmpty || bucket.isEmpty) throw Exception('请先在「设置」中配置对象存储 Endpoint 与 Bucket');
    if (settings.objProvider == 'supabase_storage') {
      final apiKey = settings.objAccessKey.trim();
      if (apiKey.isEmpty) throw Exception('Supabase Storage 需填写 API Key');
      final encodedKey = key.split('/').map(Uri.encodeComponent).join('/');
      final url = Uri.parse('$endpoint/storage/v1/object/$bucket/$encodedKey');
      final res = await http.post(url, headers: {'Authorization': 'Bearer $apiKey', 'apikey': apiKey, 'Content-Type': contentType, 'x-upsert': 'true'}, body: data).timeout(const Duration(seconds: 120));
      if (res.statusCode < 200 || res.statusCode >= 300) throw Exception('Supabase Storage 上传失败 (${res.statusCode}): ${res.body}');
      return (url: url.toString(), etag: (res.headers['etag'] ?? '').trim(), size: data.length);
    }
    final accessKey = settings.objAccessKey.trim();
    final secretKey = settings.objSecretKey.trim();
    if (accessKey.isEmpty || secretKey.isEmpty) throw Exception('S3 兼容存储需填写 Access Key 与 Secret Key');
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
    final canonicalHeaders = 'content-type:$contentType\nhost:$host\nx-amz-content-sha256:$payloadHash\nx-amz-date:$amzDate\n';
    const signedHeaders = 'content-type;host;x-amz-content-sha256;x-amz-date';
    final canonicalRequest = 'PUT\n$canonicalUri\n\n$canonicalHeaders\n$signedHeaders\n$payloadHash';
    final scope = '$dateStamp/$region/s3/aws4_request';
    final stringToSign = 'AWS4-HMAC-SHA256\n$amzDate\n$scope\n${sha256.convert(utf8.encode(canonicalRequest))}';
    final sKey = _signingKey(secretKey, dateStamp, region, 's3');
    final signature = Hmac(sha256, sKey).convert(utf8.encode(stringToSign)).toString();
    final res = await http.put(targetUri, headers: {'Content-Type': contentType, 'x-amz-content-sha256': payloadHash, 'x-amz-date': amzDate, 'Authorization': 'AWS4-HMAC-SHA256 Credential=$accessKey/$scope, SignedHeaders=$signedHeaders, Signature=$signature'}, body: data).timeout(const Duration(seconds: 120));
    if (res.statusCode < 200 || res.statusCode >= 300) throw Exception('对象存储上传失败 (${res.statusCode}): ${res.body}');
    return (url: targetUri.toString(), etag: (res.headers['etag'] ?? '').trim(), size: data.length);
  }

  Future<String> uploadBytes({required AppSettings settings, required String objectKey, required List<int> data, String contentType = 'application/octet-stream'}) async {
    final res = await uploadBytesWithMeta(settings: settings, objectKey: objectKey, data: data, contentType: contentType);
    return res.url;
  }

  Future<({bool notModified, List<int> bytes, String etag})> downloadBytesConditional({required AppSettings settings, required String objectKey, String ifNoneMatch = ''}) async {
    if (debugDownloadOverride != null) return debugDownloadOverride!(settings, objectKey, ifNoneMatch.trim());
    final endpoint = settings.objEndpoint.trim().replaceAll(RegExp(r'/+$'), '');
    final bucket = settings.objBucket.trim();
    final key = objectKey.replaceFirst(RegExp(r'^/+'), '');
    if (endpoint.isEmpty || bucket.isEmpty) throw Exception('请先在「设置」中配置对象存储 Endpoint 与 Bucket');
    final etagReq = ifNoneMatch.trim();
    if (settings.objProvider == 'supabase_storage') {
      final apiKey = settings.objAccessKey.trim();
      if (apiKey.isEmpty) throw Exception('Supabase Storage 需填写 API Key');
      final encodedKey = key.split('/').map(Uri.encodeComponent).join('/');
      final url = Uri.parse('$endpoint/storage/v1/object/$bucket/$encodedKey');
      final hdrs = <String, String>{'Authorization': 'Bearer $apiKey', 'apikey': apiKey, if (etagReq.isNotEmpty) 'If-None-Match': etagReq};
      final res = await http.get(url, headers: hdrs).timeout(const Duration(seconds: 120));
      if (res.statusCode == 304) return (notModified: true, bytes: const <int>[], etag: (res.headers['etag'] ?? etagReq).trim());
      if (res.statusCode != 200) throw Exception('Supabase Storage 下载失败 (${res.statusCode}): ${res.body}');
      return (notModified: false, bytes: res.bodyBytes, etag: (res.headers['etag'] ?? '').trim());
    }
    final accessKey = settings.objAccessKey.trim();
    final secretKey = settings.objSecretKey.trim();
    if (accessKey.isEmpty || secretKey.isEmpty) throw Exception('S3 兼容存储需填写 Access Key 与 Secret Key');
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
    final canonicalHeaders = 'host:$host\nx-amz-content-sha256:$payloadHash\nx-amz-date:$amzDate\n';
    const signedHeaders = 'host;x-amz-content-sha256;x-amz-date';
    final canonicalRequest = 'GET\n$canonicalUri\n\n$canonicalHeaders\n$signedHeaders\n$payloadHash';
    final scope = '$dateStamp/$region/s3/aws4_request';
    final stringToSign = 'AWS4-HMAC-SHA256\n$amzDate\n$scope\n${sha256.convert(utf8.encode(canonicalRequest))}';
    final sKey = _signingKey(secretKey, dateStamp, region, 's3');
    final signature = Hmac(sha256, sKey).convert(utf8.encode(stringToSign)).toString();
    final hdrs = <String, String>{'x-amz-content-sha256': payloadHash, 'x-amz-date': amzDate, 'Authorization': 'AWS4-HMAC-SHA256 Credential=$accessKey/$scope, SignedHeaders=$signedHeaders, Signature=$signature', if (etagReq.isNotEmpty) 'If-None-Match': etagReq};
    final res = await http.get(targetUri, headers: hdrs).timeout(const Duration(seconds: 120));
    if (res.statusCode == 304) return (notModified: true, bytes: const <int>[], etag: (res.headers['etag'] ?? etagReq).trim());
    if (res.statusCode != 200) throw Exception('对象存储下载失败 (${res.statusCode}): ${res.body}');
    return (notModified: false, bytes: res.bodyBytes, etag: (res.headers['etag'] ?? '').trim());
  }

  Future<List<int>> downloadBytes({required AppSettings settings, required String objectKey}) async {
    final res = await downloadBytesConditional(settings: settings, objectKey: objectKey);
    return res.bytes;
  }

  /// Lossless Schema v4 Read-Modify-Write merger with deletion tombstone propagation:
  /// preserves desktop/web-only tables while bidirectionally merging projects, chapters,
  /// book deconstruction reports, wind reports & rank lists without regressing newer/deeper items.
  static Map<String, dynamic> mergeWorkspacePayload(
    Map<String, dynamic>? existingRemote,
    List<Map<String, dynamic>> localEntries, {
    List<Map<String, dynamic>> localTombstones = const [],
    List<Map<String, dynamic>> localBookReports = const [],
    List<Map<String, dynamic>> localWindReports = const [],
    List<Map<String, dynamic>> localRankLists = const [],
    List<Map<String, dynamic>> localAiHistory = const [],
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

    // Bidirectionally merge & tombstone-prune global discovery collections so mobile edits/scrapes upload cleanly
    final remoteReportsRaw = (merged['book_deconstruct_reports'] as List?) ?? const [];
    final reportByKey = <String, Map<String, dynamic>>{};
    final reportOrder = <String>[];
    for (final raw in remoteReportsRaw) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      final rawKey = (m['book_key'] ?? '').toString().trim();
      final plat = (m['platform'] ?? 'custom').toString().trim();
      final bid = (m['book_id'] ?? '').toString().trim();
      final title = (m['title'] ?? '').toString().trim();
      final bkey = rawKey.isNotEmpty
          ? rawKey
          : (title.isNotEmpty ? '$plat:${bid.isNotEmpty ? bid : title}' : '');
      if (bkey.isNotEmpty &&
          LocalDbService.isTombstoned(tombMap, 'book_report', bkey, m['updated_at'] ?? m['created_at'])) {
        continue;
      }
      final mapKey = bkey.isNotEmpty ? bkey : '__anon_${reportOrder.length}';
      reportByKey[mapKey] = m;
      if (!reportOrder.contains(mapKey)) reportOrder.add(mapKey);
    }
    for (final raw in localBookReports) {
      final m = Map<String, dynamic>.from(raw);
      final bkey = (m['book_key'] ?? '').toString().trim();
      if (bkey.isEmpty) continue;
      if (LocalDbService.isTombstoned(tombMap, 'book_report', bkey, m['updated_at'] ?? m['created_at'])) {
        continue;
      }
      tombMap.remove(('book_report', bkey));
      final ex = reportByKey[bkey];
      if (ex == null) {
        reportByKey[bkey] = m;
        reportOrder.add(bkey);
      } else if (LocalDbService.shouldReplaceBookReport(
        inStatus: m['status'],
        inChapters: m['chapters_analyzed'],
        inUpdated: m['updated_at'] ?? m['created_at'],
        inReportJson: m['report_json'],
        exStatus: ex['status'],
        exChapters: ex['chapters_analyzed'],
        exUpdated: ex['updated_at'] ?? ex['created_at'],
        exReportJson: ex['report_json'],
      )) {
        reportByKey[bkey] = {
          ...ex,
          ...m,
          if (ex['exemplars'] != null && (m['exemplars'] == null || (m['exemplars'] is List && (m['exemplars'] as List).isEmpty)))
            'exemplars': ex['exemplars'],
          if (((m['rag_book_id'] as num?)?.toInt() ?? 0) == 0 && ((ex['rag_book_id'] as num?)?.toInt() ?? 0) != 0)
            'rag_book_id': ex['rag_book_id'],
          if ((m['created_at'] ?? '').toString().isEmpty && (ex['created_at'] ?? '').toString().isNotEmpty)
            'created_at': ex['created_at'],
        };
      }
    }
    if (existingRemote?.containsKey('book_deconstruct_reports') == true || localBookReports.isNotEmpty) {
      merged['book_deconstruct_reports'] = [for (final k in reportOrder) reportByKey[k]!];
    }

    final remoteWindsRaw = (merged['trend_wind_reports'] as List?) ?? const [];
    final windByTitle = <String, Map<String, dynamic>>{};
    final windOrder = <String>[];
    for (final raw in remoteWindsRaw) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      final t = (m['title'] ?? '').toString().trim();
      final c = (m['created_at'] ?? '').toString().trim();
      final ts = m['updated_at'] ?? c;
      if (t.isEmpty) continue;
      if (LocalDbService.isTombstoned(tombMap, 'wind_report', '$t||$c', ts) ||
          LocalDbService.isTombstoned(tombMap, 'wind_report', t, ts)) {
        continue;
      }
      windByTitle[t] = m;
      if (!windOrder.contains(t)) windOrder.add(t);
    }
    for (final raw in localWindReports) {
      final m = Map<String, dynamic>.from(raw);
      final t = (m['title'] ?? '').toString().trim();
      final c = (m['created_at'] ?? '').toString().trim();
      final ts = m['updated_at'] ?? c;
      if (t.isEmpty) continue;
      if (LocalDbService.isTombstoned(tombMap, 'wind_report', '$t||$c', ts) ||
          LocalDbService.isTombstoned(tombMap, 'wind_report', t, ts)) {
        continue;
      }
      tombMap.remove(('wind_report', '$t||$c'));
      tombMap.remove(('wind_report', t));
      final ex = windByTitle[t];
      if (ex == null) {
        windByTitle[t] = m;
        windOrder.add(t);
      } else if (_isIncomingNewerOrEqual(ts, ex['updated_at'] ?? ex['created_at'])) {
        windByTitle[t] = {
          ...ex,
          ...m,
          if (((m['source_list_id'] as num?)?.toInt() ?? 0) == 0 && ((ex['source_list_id'] as num?)?.toInt() ?? 0) != 0)
            'source_list_id': ex['source_list_id'],
        };
      }
    }
    if (existingRemote?.containsKey('trend_wind_reports') == true || localWindReports.isNotEmpty) {
      merged['trend_wind_reports'] = [for (final k in windOrder) windByTitle[k]!];
    }

    final remoteRanksRaw = (merged['rank_lists'] as List?) ?? const [];
    final rankByKey = <String, Map<String, dynamic>>{};
    final rankOrder = <String>[];
    for (final raw in remoteRanksRaw) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      final meta = m['list'] is Map ? (m['list'] as Map) : m;
      final plat = (meta['platform'] ?? 'custom').toString().trim();
      final sname = (meta['source_name'] ?? '').toString().trim();
      final ts = meta['created_at'];
      if (sname.isEmpty) continue;
      if (LocalDbService.isTombstoned(tombMap, 'rank_list', '$plat||$sname', ts) ||
          LocalDbService.isTombstoned(tombMap, 'rank_list', sname, ts)) {
        continue;
      }
      final rk = '$plat||$sname';
      rankByKey[rk] = m;
      if (!rankOrder.contains(rk)) rankOrder.add(rk);
    }
    for (final raw in localRankLists) {
      final m = Map<String, dynamic>.from(raw);
      final plat = (m['platform'] ?? 'custom').toString().trim();
      final sname = (m['source_name'] ?? '').toString().trim();
      final ts = m['created_at'];
      if (sname.isEmpty) continue;
      final rk = '$plat||$sname';
      if (LocalDbService.isTombstoned(tombMap, 'rank_list', rk, ts) ||
          LocalDbService.isTombstoned(tombMap, 'rank_list', sname, ts)) {
        continue;
      }
      tombMap.remove(('rank_list', rk));
      tombMap.remove(('rank_list', sname));
      final ex = rankByKey[rk];
      if (ex == null) {
        rankByKey[rk] = m;
        rankOrder.add(rk);
      } else {
        final exMeta = ex['list'] is Map ? (ex['list'] as Map) : ex;
        final localItems = (m['items'] as List?) ?? const [];
        if (localItems.isNotEmpty && _isIncomingNewerOrEqual(ts, exMeta['created_at'])) {
          rankByKey[rk] = {
            ...ex,
            ...m,
            if ((m['trend_report'] ?? '').toString().isEmpty && (ex['trend_report'] ?? '').toString().isNotEmpty)
              'trend_report': ex['trend_report'],
          };
        }
      }
    }
    if (existingRemote?.containsKey('rank_lists') == true || localRankLists.isNotEmpty) {
      merged['rank_lists'] = [for (final k in rankOrder) rankByKey[k]!];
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

    // Bidirectionally merge durable AI generation history with `ai_history` tombstones
    final remoteHistRaw = (merged['ai_generation_history'] as List?) ?? const [];
    final histByUid = <String, Map<String, dynamic>>{};
    final histOrder = <String>[];
    for (final raw in remoteHistRaw) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      final ruid = (m['record_uid'] ?? '').toString().trim();
      if (ruid.isEmpty) continue;
      if (LocalDbService.isTombstoned(tombMap, 'ai_history', ruid, m['created_at'])) continue;
      histByUid[ruid] = m;
      if (!histOrder.contains(ruid)) histOrder.add(ruid);
    }
    for (final raw in localAiHistory) {
      final m = Map<String, dynamic>.from(raw);
      final ruid = (m['record_uid'] ?? '').toString().trim();
      if (ruid.isEmpty) continue;
      if (LocalDbService.isTombstoned(tombMap, 'ai_history', ruid, m['created_at'])) continue;
      tombMap.remove(('ai_history', ruid));
      final ex = histByUid[ruid];
      if (ex == null) {
        histByUid[ruid] = m;
        histOrder.add(ruid);
      } else if (_isIncomingNewerOrEqual(m['created_at'], ex['created_at'])) {
        histByUid[ruid] = {...ex, ...m};
      }
    }
    if (existingRemote?.containsKey('ai_generation_history') == true || localAiHistory.isNotEmpty) {
      merged['ai_generation_history'] = [for (final k in histOrder) histByUid[k]!];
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

  Future<Map<String, dynamic>?> _loadRemoteWithSnapshotCache(AppSettings settings, LocalDbService db, String objectKey) async {
    final sc = scopeKey(settings);
    final cached = await db.getCloudSyncCache(sc, objectKey);
    final rawSnap = cached?['snapshot_blob'];
    final snapBytes = rawSnap is List<int> && rawSnap.isNotEmpty ? rawSnap : null;
    final etagReq = snapBytes != null ? (cached?['etag'] ?? '').toString().trim() : '';
    try {
      final res = await downloadBytesConditional(settings: settings, objectKey: objectKey, ifNoneMatch: etagReq);
      if (res.notModified && snapBytes != null) { return SyncCodec.unpack(snapBytes); }
      final decoded = SyncCodec.unpack(res.bytes);
      await db.upsertCloudSyncCache(sc, objectKey, etag: res.etag, snapshotBlob: res.bytes, compressedSize: res.bytes.length);
      return decoded;
    } catch (e) {
      if (!isCloudObjectMissingError(e)) { rethrow; }
      return null;
    }
  }

  Future<int> pushMarketToCloud(AppSettings settings, LocalDbService db, {bool force = false, Map<String, dynamic>? legacyRemoteFallback}) async {
    final sc = scopeKey(settings);
    final existingRemote = (await _loadRemoteWithSnapshotCache(settings, db, marketSyncKey)) ?? legacyRemoteFallback;
    if (existingRemote != null && existingRemote['tombstones'] is List && (existingRemote['tombstones'] as List).isNotEmpty) {
      final mt = await db.mergeIncomingTombstones(existingRemote['tombstones'], entityTypes: _marketTombTypes.toList());
      await db.applyCoreTombstonesToLocalDb(mt);
    }
    final localBookReports = (await db.listBookReports()).map((r) => <String, dynamic>{'book_key': r.bookKey, 'platform': r.platform, 'book_id': r.bookId, 'book_url': r.bookUrl, 'title': r.title, 'author': r.author, 'category': r.category, 'cover_url': r.coverUrl, 'synopsis': r.synopsis, 'stats_text': r.statsText, 'tags_json': jsonEncode(r.tags), 'chapters_analyzed': r.chaptersAnalyzed, 'source_mode': r.sourceMode, 'report_json': r.reportJson, 'status': r.status, 'updated_at': r.updatedAt}).toList();
    final localWindReports = (await db.listWindReports()).map((w) => <String, dynamic>{'title': w.title, 'platform': w.platform, 'category_name': w.categoryName, 'book_count': w.bookCount, 'deconstructed_count': w.deconstructedCount, 'report_md': w.reportMd, 'created_at': w.createdAt, 'updated_at': w.updatedAt}).toList();
    final localRankLists = <Map<String, dynamic>>[];
    for (final rl in (await db.listRankLists()).take(40)) {
      if (rl.id == null) continue;
      final rItems = await db.listRankItems(rl.id!, fallbackPlatform: rl.platform);
      localRankLists.add({'source_name': rl.sourceName, 'url': rl.sourceUrl, 'source_url': rl.sourceUrl, 'platform': rl.platform, 'top_n': rItems.length, 'status_code': 200, 'notice': '', 'trend_report': '', 'created_at': rl.createdAt, 'items': rItems.map((it) => <String, dynamic>{'rank_num': it.rankNum, 'title': it.title, 'author': it.author, 'category': it.category, 'synopsis': it.synopsis, 'book_id': it.bookId, 'book_url': it.bookUrl, 'cover_url': it.coverUrl, 'stats_text': it.statsText, 'detail_json': it.detailJson, 'updated_at': rl.createdAt}).toList()});
    }
    final mktTombs = await db.loadSyncTombstones(entityTypes: _marketTombTypes.toList());
    final ma = mergeWorkspacePayload(existingRemote, const [], localTombstones: mktTombs, localBookReports: localBookReports, localWindReports: localWindReports, localRankLists: localRankLists);
    final mkt = <String, dynamic>{'schema_version': 4, 'synced_at': ma['synced_at'], 'projects': const [], 'rank_lists': ma['rank_lists'] ?? const [], 'book_deconstruct_reports': ma['book_deconstruct_reports'] ?? const [], 'trend_wind_reports': ma['trend_wind_reports'] ?? const [], 'competitor_watchlist': ma['competitor_watchlist'] ?? const [], 'daily_market_briefings': ma['daily_market_briefings'] ?? const [], 'drought_square': ma['drought_square'] ?? const {'topics': [], 'history': []}, 'tombstones': (ma['tombstones'] as List? ?? const []).where((t) => t is Map && _marketTombTypes.contains((t['entity_type'] ?? '').toString())).toList()};
    final packed = SyncCodec.pack(mkt, codec: 'bz2', slim: true);
    final cached = await db.getCloudSyncCache(sc, marketSyncKey);
    if (!force && cached != null && (cached['payload_sha256'] ?? '').toString() == packed.contentSha256) { return localBookReports.length + localRankLists.length; }
    final upRes = await uploadBytesWithMeta(settings: settings, objectKey: marketSyncKey, data: packed.bytes, contentType: packed.contentType);
    await db.upsertCloudSyncCache(sc, marketSyncKey, etag: upRes.etag, payloadSha256: packed.contentSha256, compressedSize: upRes.size, snapshotBlob: packed.bytes);
    return localBookReports.length + localRankLists.length;
  }

  Future<int> pushWorkspaceToCloud(AppSettings settings, LocalDbService db, {bool force = false}) async {
    final sc = scopeKey(settings);
    final existingRemote = await _loadRemoteWithSnapshotCache(settings, db, cloudSyncKey);
    if (existingRemote != null && existingRemote['tombstones'] is List && (existingRemote['tombstones'] as List).isNotEmpty) {
      final mt = await db.mergeIncomingTombstones(existingRemote['tombstones'], entityTypes: _hotTombTypes.toList());
      await db.applyCoreTombstonesToLocalDb(mt);
    }
    final projects = await db.listProjects();
    final entries = <Map<String, dynamic>>[];
    for (final p in projects) {
      final chs = p.id != null ? await db.listChapters(p.id!) : <Chapter>[];
      final vms = p.id != null ? await db.listVolumeMemories(p.id!) : <VolumeMemory>[];
      entries.add({'project': p.toDbMap(), 'chapters': chs.map((c) => c.toDbMap()).toList(), 'volume_memories': vms.map((v) => v.toDbMap()).toList()});
    }
    final localAiHistory = await db.listAiHistory(limit: 200);
    final hotTombs = await db.loadSyncTombstones(entityTypes: _hotTombTypes.toList());
    final merged = mergeWorkspacePayload(existingRemote, entries, localTombstones: hotTombs, localAiHistory: localAiHistory);
    merged['market_split'] = true;
    for (final coldK in const ['rank_lists', 'book_deconstruct_reports', 'trend_wind_reports', 'competitor_watchlist', 'daily_market_briefings', 'drought_square']) { merged.remove(coldK); }
    merged['tombstones'] = (merged['tombstones'] as List? ?? const []).where((t) => t is Map && _hotTombTypes.contains((t['entity_type'] ?? '').toString())).toList();
    final packed = SyncCodec.pack(merged, codec: 'bz2', slim: true);
    final cached = await db.getCloudSyncCache(sc, cloudSyncKey);
    if (force || cached == null || (cached['payload_sha256'] ?? '').toString() != packed.contentSha256) {
      final upRes = await uploadBytesWithMeta(settings: settings, objectKey: cloudSyncKey, data: packed.bytes, contentType: packed.contentType);
      await db.upsertCloudSyncCache(sc, cloudSyncKey, etag: upRes.etag, payloadSha256: packed.contentSha256, compressedSize: upRes.size, snapshotBlob: packed.bytes);
    }
    await pushMarketToCloud(settings, db, force: force, legacyRemoteFallback: existingRemote);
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
            lockedFieldsJson: (pMap['locked_fields_json'] ?? '[]').toString(),
            dirtyFieldsJson: (pMap['dirty_fields_json'] ?? '{}').toString(),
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
              lockedFieldsJson: (pMap['locked_fields_json'] ?? existing.lockedFieldsJson).toString(),
              dirtyFieldsJson: (pMap['dirty_fields_json'] ?? existing.dirtyFieldsJson).toString(),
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
              isLocked: (rc['is_locked'] as num?)?.toInt() ?? 0,
              outlineLocked: (rc['outline_locked'] as num?)?.toInt() ?? 0,
              contentLocked: (rc['content_locked'] as num?)?.toInt() ?? 0,
              dirtyFlag: (rc['dirty_flag'] as num?)?.toInt() ?? 0,
              dirtyReason: (rc['dirty_reason'] ?? '').toString(),
              dirtySource: (rc['dirty_source'] ?? '').toString(),
              dirtyUpdatedAt: (rc['dirty_updated_at'] ?? '').toString(),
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
              exCh.storyLocation == inLoc &&
              exCh.isLocked == ((rc['is_locked'] as num?)?.toInt() ?? exCh.isLocked) &&
              exCh.outlineLocked == ((rc['outline_locked'] as num?)?.toInt() ?? exCh.outlineLocked) &&
              exCh.contentLocked == ((rc['content_locked'] as num?)?.toInt() ?? exCh.contentLocked) &&
              exCh.dirtyFlag == ((rc['dirty_flag'] as num?)?.toInt() ?? exCh.dirtyFlag);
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
                  isLocked: (rc['is_locked'] as num?)?.toInt() ?? exCh.isLocked,
                  outlineLocked: (rc['outline_locked'] as num?)?.toInt() ?? exCh.outlineLocked,
                  contentLocked: (rc['content_locked'] as num?)?.toInt() ?? exCh.contentLocked,
                  dirtyFlag: (rc['dirty_flag'] as num?)?.toInt() ?? exCh.dirtyFlag,
                  dirtyReason: (rc['dirty_reason'] ?? exCh.dirtyReason).toString(),
                  dirtySource: (rc['dirty_source'] ?? exCh.dirtySource).toString(),
                  dirtyUpdatedAt: (rc['dirty_updated_at'] ?? exCh.dirtyUpdatedAt).toString(),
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
                isLocked: (rc['is_locked'] as num?)?.toInt() ?? exCh.isLocked,
                outlineLocked: (rc['outline_locked'] as num?)?.toInt() ?? exCh.outlineLocked,
                contentLocked: (rc['content_locked'] as num?)?.toInt() ?? exCh.contentLocked,
                dirtyFlag: (rc['dirty_flag'] as num?)?.toInt() ?? exCh.dirtyFlag,
                dirtyReason: (rc['dirty_reason'] ?? exCh.dirtyReason).toString(),
                dirtySource: (rc['dirty_source'] ?? exCh.dirtySource).toString(),
                dirtyUpdatedAt: (rc['dirty_updated_at'] ?? exCh.dirtyUpdatedAt).toString(),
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
    final rawAiHistory = decoded['ai_generation_history'];
    if (rawAiHistory is List) {
      await db.upsertAiHistoryFromCloud(rawAiHistory, tombMap: tombMap);
    } else if (tombMap.keys.any((k) => k.$1 == 'ai_history')) {
      await db.upsertAiHistoryFromCloud(const [], tombMap: tombMap);
    }
    return {
      'projects': pulled,
      'updated_chapters': updatedChapters,
      'skipped_chapters': skippedChapters,
      'conflicts_preserved': conflictsPreserved,
      'tombstones_deleted': tombDeleted,
    };
  }

  Future<int> pullWorkspaceFromCloud(AppSettings settings, LocalDbService db, {bool force = false}) async {
    final sc = scopeKey(settings);
    final cached = force ? null : await db.getCloudSyncCache(sc, cloudSyncKey);
    final etagReq = (cached?['etag'] ?? '').toString().trim();
    final res = await downloadBytesConditional(settings: settings, objectKey: cloudSyncKey, ifNoneMatch: etagReq);
    if (res.notModified) return 0;
    final decoded = SyncCodec.unpack(res.bytes);
    final stats = await applyWorkspaceBundle(decoded, db);
    await db.upsertCloudSyncCache(sc, cloudSyncKey, etag: res.etag, payloadSha256: SyncCodec.computeCanonicalContentHash(decoded), compressedSize: res.bytes.length, snapshotBlob: res.bytes);
    return stats['projects'] ?? 0;
  }

  Future<String> uploadSingleRagBook(AppSettings settings, LocalDbService db, int bookId) async {
    final data = await db.exportRagBookJson(bookId);
    final title = (data['book']?['title'] ?? 'book_$bookId').toString();
    final safe = title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    final packed = SyncCodec.pack(data, codec: 'bz2', slim: true);
    return uploadBytes(settings: settings, objectKey: 'rag/${safe}_rag_chunks.json.bz2', data: packed.bytes, contentType: packed.contentType);
  }

  Future<int> pushRagLibraryToCloud(AppSettings settings, LocalDbService db, {bool force = false}) async {
    final sc = scopeKey(settings);
    Map<String, dynamic>? remoteManifest;
    try {
      final mRes = await downloadBytesConditional(settings: settings, objectKey: ragManifestKey);
      if (mRes.bytes.isNotEmpty) remoteManifest = SyncCodec.unpack(mRes.bytes);
    } catch (e) {
      if (!isCloudObjectMissingError(e)) rethrow;
      remoteManifest = null;
    }
    final tombMap = await db.mergeIncomingTombstones(remoteManifest?['tombstones'], respectLocalTombstones: true, entityTypes: const ['rag_book']);
    await db.applyRagTombstonesToLocalDb(tombMap);
    final books = await db.listRagBooks();
    final remoteBooks = remoteManifest?['books'] is Map ? Map<String, dynamic>.from(remoteManifest!['books'] as Map) : <String, dynamic>{};
    final manifestBooks = <String, Map<String, dynamic>>{};
    final localSids = <String>{};
    int pushedBooks = 0;
    for (final b in books) {
      if (b.id == null) continue;
      final title = b.title.trim();
      if (title.isEmpty) continue;
      final exported = await db.exportRagBookJson(b.id!);
      final sid = SyncCodec.ragShardId(title);
      localSids.add(sid);
      final shardKey = '$ragShardPrefix$sid.xz';
      final shardPayload = <String, dynamic>{'schema_version': 2, 'book': exported['book'], 'chunks': exported['chunks'] ?? const []};
      final packed = SyncCodec.pack(shardPayload, codec: 'bz2', slim: true);
      final remMeta = remoteBooks[sid] is Map ? Map<String, dynamic>.from(remoteBooks[sid] as Map) : null;
      final cached = await db.getCloudSyncCache(sc, shardKey);
      final sameRemote = remMeta != null && (remMeta['shard_sha256'] ?? '').toString() == packed.contentSha256;
      final sameCache = remoteManifest != null && cached != null && (cached['payload_sha256'] ?? '').toString() == packed.contentSha256;
      if (force || (!sameRemote && !sameCache)) {
        final upRes = await uploadBytesWithMeta(settings: settings, objectKey: shardKey, data: packed.bytes, contentType: packed.contentType);
        await db.upsertCloudSyncCache(sc, shardKey, etag: upRes.etag, payloadSha256: packed.contentSha256, compressedSize: upRes.size);
      }
      final bMap = exported['book'] is Map ? exported['book'] as Map : const {};
      manifestBooks[sid] = {'title': title, 'author': (bMap['author'] ?? '').toString(), 'file_hash': (bMap['file_hash'] ?? '').toString(), 'total_chunks': ((exported['chunks'] as List?) ?? const []).length, 'total_chars': (bMap['total_chars'] as num?)?.toInt() ?? 0, 'shard_key': shardKey, 'shard_sha256': packed.contentSha256, 'compressed_size': packed.bytes.length, 'created_at': (bMap['created_at'] ?? '').toString()};
      pushedBooks++;
    }
    remoteBooks.forEach((sid, rawMeta) {
      if (localSids.contains(sid) || rawMeta is! Map) return;
      final rmeta = Map<String, dynamic>.from(rawMeta);
      final rtitle = (rmeta['title'] ?? '').toString().trim();
      if (rtitle.isNotEmpty && !LocalDbService.isTombstoned(tombMap, 'rag_book', rtitle, rmeta['created_at'])) manifestBooks[sid] = rmeta;
    });
    final ragTombstones = await db.loadSyncTombstones(entityTypes: const ['rag_book']);
    final manifestPayload = <String, dynamic>{'schema_version': 2, 'synced_at': DateTime.now().toIso8601String(), 'books': manifestBooks, 'tombstones': ragTombstones};
    final mPacked = SyncCodec.pack(manifestPayload, codec: 'bz2', slim: true);
    final mCached = await db.getCloudSyncCache(sc, ragManifestKey);
    if (force || mCached == null || (mCached['payload_sha256'] ?? '').toString() != mPacked.contentSha256) {
      final mUp = await uploadBytesWithMeta(settings: settings, objectKey: ragManifestKey, data: mPacked.bytes, contentType: mPacked.contentType);
      await db.upsertCloudSyncCache(sc, ragManifestKey, etag: mUp.etag, payloadSha256: mPacked.contentSha256, compressedSize: mUp.size);
    }
    return pushedBooks;
  }


  /// Sync lightweight AI usage & cost logs (`sync/moshu_usage_sync.json.gz`) with composite-key deduplication.
  Future<int> pullLlmUsageFromCloud(AppSettings settings, {bool force = false}) async {
    final sc = scopeKey(settings);
    final cached = force ? null : await LocalDbService.instance.getCloudSyncCache(sc, usageSyncKey);
    final dl = await downloadBytesConditional(settings: settings, objectKey: usageSyncKey, ifNoneMatch: (cached?['etag'] ?? '').toString());
    if (dl.notModified) return 0;
    final decoded = SyncCodec.unpack(dl.bytes);
    if (decoded['llm_usage_logs'] is! List) return 0;
    final incoming = decoded['llm_usage_logs'] as List;
    if (incoming.isEmpty) return 0;
    final database = await MobileIntelLogService.instance.readyDb();
    final exRows = await database.query(
      'llm_usage_logs',
      columns: ['created_at', 'scene', 'model', 'prompt_tokens', 'completion_tokens', 'latency_ms'],
    );
    final seen = <String>{
      for (final r in exRows)
        '${r['created_at']}|${r['scene']}|${r['model']}|${r['prompt_tokens']}|${r['completion_tokens']}|${r['latency_ms']}',
    };
    int added = 0;
    final batch = database.batch();
    for (final raw in incoming) {
      if (raw is! Map) continue;
      final createdAt = (raw['created_at'] ?? '').toString().trim();
      if (createdAt.isEmpty) continue;
      final sig =
          '$createdAt|${raw['scene'] ?? ''}|${raw['model'] ?? ''}|${(raw['prompt_tokens'] as num?)?.toInt() ?? 0}|${(raw['completion_tokens'] as num?)?.toInt() ?? 0}|${(raw['latency_ms'] as num?)?.toInt() ?? 0}';
      if (seen.contains(sig)) continue;
      seen.add(sig);
      batch.insert('llm_usage_logs', {
        'tier': (raw['tier'] ?? 'writer').toString(),
        'model': (raw['model'] ?? '').toString(),
        'call_type': (raw['call_type'] ?? 'chat').toString(),
        'scene': (raw['scene'] ?? '').toString(),
        'scene_label': (raw['scene_label'] ?? '').toString(),
        'scene_category': (raw['scene_category'] ?? '').toString(),
        'scene_detail': (raw['scene_detail'] ?? '').toString(),
        'latency_ms': (raw['latency_ms'] as num?)?.toInt() ?? 0,
        'prompt_tokens': (raw['prompt_tokens'] as num?)?.toInt() ?? 0,
        'completion_tokens': (raw['completion_tokens'] as num?)?.toInt() ?? 0,
        'cached_tokens': (raw['cached_tokens'] as num?)?.toInt() ?? 0,
        'cache_creation_tokens': (raw['cache_creation_tokens'] as num?)?.toInt() ?? 0,
        'reasoning_tokens': (raw['reasoning_tokens'] as num?)?.toInt() ?? 0,
        'total_tokens': (raw['total_tokens'] as num?)?.toInt() ?? 0,
        'usage_estimated': (raw['usage_estimated'] as num?)?.toInt() ?? 0,
        'raw_usage_json': (raw['raw_usage_json'] ?? '').toString(),
        'ok': raw['ok'] is num ? (raw['ok'] as num).toInt() : 1,
        'error_msg': (raw['error_msg'] ?? '').toString(),
        'created_at': createdAt,
      });
      added++;
    }
    if (added > 0) {
      await batch.commit(noResult: true);
    }
    await LocalDbService.instance.upsertCloudSyncCache(sc, usageSyncKey, etag: dl.etag, payloadSha256: SyncCodec.computeCanonicalContentHash(decoded), compressedSize: dl.bytes.length);
    return added;
  }

  Future<int> pushLlmUsageToCloud(AppSettings settings) async {
    try {
      await pullLlmUsageFromCloud(settings);
    } catch (e) {
      if (!isCloudObjectMissingError(e)) rethrow;
    }
    final database = await MobileIntelLogService.instance.readyDb();
    final rows = await database.query(
      'llm_usage_logs',
      columns: [
        'tier', 'model', 'call_type', 'scene', 'scene_label', 'scene_category', 'scene_detail',
        'latency_ms', 'prompt_tokens', 'completion_tokens', 'cached_tokens',
        'cache_creation_tokens', 'reasoning_tokens', 'total_tokens',
        'usage_estimated', 'raw_usage_json', 'ok', 'error_msg', 'created_at',
      ],
      orderBy: 'created_at DESC, id DESC',
      limit: 20000,
    );
    final packed = SyncCodec.pack({'schema_version': 1, 'synced_at': DateTime.now().toIso8601String(), 'llm_usage_logs': rows}, codec: 'bz2', slim: true);
    final sc = scopeKey(settings);
    final cached = await LocalDbService.instance.getCloudSyncCache(sc, usageSyncKey);
    if (cached != null && (cached['payload_sha256'] ?? '').toString() == packed.contentSha256) return rows.length;
    final upRes = await uploadBytesWithMeta(settings: settings, objectKey: usageSyncKey, data: packed.bytes, contentType: packed.contentType);
    await LocalDbService.instance.upsertCloudSyncCache(sc, usageSyncKey, etag: upRes.etag, payloadSha256: packed.contentSha256, compressedSize: upRes.size);
    return rows.length;
  }

  /// Merge scraped deconstruction chapters, book reviews & paragraph comments from `sync/moshu_deconstruct_cache.json.gz`.
  Future<Map<String, int>> pullDeconstructCacheFromCloud(AppSettings settings, {bool force = false}) async {
    final sc = scopeKey(settings);
    final cached = force ? null : await LocalDbService.instance.getCloudSyncCache(sc, deconstructCacheSyncKey);
    final dl = await downloadBytesConditional(settings: settings, objectKey: deconstructCacheSyncKey, ifNoneMatch: (cached?['etag'] ?? '').toString());
    if (dl.notModified) return const {'deconstruct_chapters': 0, 'book_reviews': 0, 'para_comments': 0};
    final decoded = SyncCodec.unpack(dl.bytes);
    final res = await applyDeconstructCachePayload(decoded);
    await LocalDbService.instance.upsertCloudSyncCache(sc, deconstructCacheSyncKey, etag: dl.etag, payloadSha256: SyncCodec.computeCanonicalContentHash(decoded), compressedSize: dl.bytes.length);
    return res;
  }

  Future<Map<String, int>> applyDeconstructCachePayload(Map<String, dynamic> payload) async {
    final database = await DesktopBridgeStore.instance.readyDb();
    final now = DateTime.now().toIso8601String().substring(0, 19);
    int chCount = 0;
    int rvCount = 0;
    int pcCount = 0;

    final rawChs = payload['deconstruct_chapters'];
    if (rawChs is List) {
      for (final raw in rawChs) {
        if (raw is! Map) continue;
        final bkey = (raw['book_key'] ?? '').toString().trim();
        final content = (raw['content'] ?? '').toString();
        if (bkey.isEmpty || content.trim().isEmpty) continue;
        final chNum = (raw['chapter_num'] as num?)?.toInt() ?? 1;
        final inCc = (raw['char_count'] as num?)?.toInt() ?? content.length;
        final createdAt = (raw['created_at'] ?? now).toString();
        final ex = await database.query(
          'deconstruct_chapters',
          columns: ['id', 'char_count', 'created_at'],
          where: 'book_key = ? AND chapter_num = ?',
          whereArgs: [bkey, chNum],
          limit: 1,
        );
        if (ex.isEmpty) {
          await database.insert('deconstruct_chapters', {
            'book_key': bkey,
            'chapter_num': chNum,
            'chapter_id': (raw['chapter_id'] ?? '').toString(),
            'title': (raw['title'] ?? '第$chNum章').toString(),
            'content': content,
            'char_count': inCc,
            'source_mode': (raw['source_mode'] ?? 'online_free_chapters').toString(),
            'created_at': createdAt,
          });
          chCount++;
        } else if (inCc > ((ex.first['char_count'] as num?)?.toInt() ?? 0) ||
            _isIncomingNewerOrEqual(createdAt, ex.first['created_at'])) {
          await database.update(
            'deconstruct_chapters',
            {
              if ((raw['chapter_id'] ?? '').toString().isNotEmpty) 'chapter_id': raw['chapter_id'].toString(),
              if ((raw['title'] ?? '').toString().isNotEmpty) 'title': raw['title'].toString(),
              'content': content,
              'char_count': inCc,
              if ((raw['source_mode'] ?? '').toString().isNotEmpty) 'source_mode': raw['source_mode'].toString(),
              'created_at': createdAt,
            },
            where: 'id = ?',
            whereArgs: [ex.first['id']],
          );
          chCount++;
        }
      }
    }

    final rawRvs = payload['book_reviews'];
    if (rawRvs is List) {
      for (final raw in rawRvs) {
        if (raw is! Map) continue;
        final bkey = (raw['book_key'] ?? '').toString().trim();
        final rid = (raw['review_id'] ?? '').toString().trim();
        final content = (raw['content'] ?? '').toString();
        if (bkey.isEmpty || rid.isEmpty || content.trim().isEmpty) continue;
        final inLikes = (raw['likes'] as num?)?.toInt() ?? 0;
        final ex = await database.query(
          'book_reviews',
          columns: ['id', 'likes'],
          where: 'book_key = ? AND review_id = ?',
          whereArgs: [bkey, rid],
          limit: 1,
        );
        if (ex.isEmpty) {
          await database.insert('book_reviews', {
            'book_key': bkey,
            'platform': (raw['platform'] ?? 'custom').toString(),
            'review_id': rid,
            'author': (raw['author'] ?? '').toString(),
            'rating': (raw['rating'] as num?)?.toDouble() ?? 0.0,
            'likes': inLikes,
            'sentiment': (raw['sentiment'] ?? 'neutral').toString(),
            'title': (raw['title'] ?? '').toString(),
            'content': content,
            'created_at': (raw['created_at'] ?? now).toString(),
          });
          rvCount++;
        } else if (inLikes >= ((ex.first['likes'] as num?)?.toInt() ?? 0)) {
          await database.update(
            'book_reviews',
            {
              'likes': inLikes,
              'sentiment': (raw['sentiment'] ?? 'neutral').toString(),
              if ((raw['title'] ?? '').toString().isNotEmpty) 'title': raw['title'].toString(),
              'content': content,
            },
            where: 'id = ?',
            whereArgs: [ex.first['id']],
          );
          rvCount++;
        }
      }
    }

    final rawPcs = payload['chapter_paragraph_comments'];
    if (rawPcs is List) {
      for (final raw in rawPcs) {
        if (raw is! Map) continue;
        final bkey = (raw['book_key'] ?? '').toString().trim();
        if (bkey.isEmpty) continue;
        final chNum = (raw['chapter_num'] as num?)?.toInt() ?? 1;
        final pIdx = (raw['para_index'] as num?)?.toInt() ?? 0;
        final inCnt = (raw['comment_count'] as num?)?.toInt() ?? 0;
        final inUpd = (raw['updated_at'] ?? now).toString();
        final ex = await database.query(
          'chapter_paragraph_comments',
          columns: ['id', 'comment_count', 'updated_at'],
          where: 'book_key = ? AND chapter_num = ? AND para_index = ?',
          whereArgs: [bkey, chNum, pIdx],
          limit: 1,
        );
        if (ex.isEmpty) {
          await database.insert('chapter_paragraph_comments', {
            'book_key': bkey,
            'chapter_num': chNum,
            'chapter_id': (raw['chapter_id'] ?? '').toString(),
            'para_index': pIdx,
            'segment_id': (raw['segment_id'] as num?)?.toInt() ?? 0,
            'comment_count': inCnt,
            'top_comments_json': (raw['top_comments_json'] ?? '[]').toString(),
            'sentiment': (raw['sentiment'] ?? 'neutral').toString(),
            'updated_at': inUpd,
          });
          pcCount++;
        } else if (inCnt > ((ex.first['comment_count'] as num?)?.toInt() ?? 0) ||
            _isIncomingNewerOrEqual(inUpd, ex.first['updated_at'])) {
          await database.update(
            'chapter_paragraph_comments',
            {
              if ((raw['chapter_id'] ?? '').toString().isNotEmpty) 'chapter_id': raw['chapter_id'].toString(),
              'comment_count': inCnt,
              'top_comments_json': (raw['top_comments_json'] ?? '[]').toString(),
              'sentiment': (raw['sentiment'] ?? 'neutral').toString(),
              'updated_at': inUpd,
            },
            where: 'id = ?',
            whereArgs: [ex.first['id']],
          );
          pcCount++;
        }
      }
    }

    return {
      'deconstruct_chapters': chCount,
      'book_reviews': rvCount,
      'para_comments': pcCount,
    };
  }

  Future<Map<String, int>> pushDeconstructCacheToCloud(AppSettings settings) async {
    try {
      await pullDeconstructCacheFromCloud(settings);
    } catch (e) {
      if (!isCloudObjectMissingError(e)) rethrow;
    }
    final database = await DesktopBridgeStore.instance.readyDb();
    final chs = await database.query(
      'deconstruct_chapters',
      columns: ['book_key', 'chapter_num', 'chapter_id', 'title', 'content', 'char_count', 'source_mode', 'created_at'],
      orderBy: 'book_key ASC, chapter_num ASC',
    );
    final rvs = await database.query(
      'book_reviews',
      columns: ['book_key', 'platform', 'review_id', 'author', 'rating', 'likes', 'sentiment', 'title', 'content', 'created_at'],
      orderBy: 'book_key ASC, likes DESC',
    );
    final pcs = await database.query(
      'chapter_paragraph_comments',
      columns: ['book_key', 'chapter_num', 'chapter_id', 'para_index', 'segment_id', 'comment_count', 'top_comments_json', 'sentiment', 'updated_at'],
      orderBy: 'book_key ASC, chapter_num ASC, para_index ASC',
    );
    final packed = SyncCodec.pack({'schema_version': 1, 'synced_at': DateTime.now().toIso8601String(), 'deconstruct_chapters': chs, 'book_reviews': rvs, 'chapter_paragraph_comments': pcs}, codec: 'bz2', slim: true);
    final sc = scopeKey(settings);
    final cached = await LocalDbService.instance.getCloudSyncCache(sc, deconstructCacheSyncKey);
    if (cached == null || (cached['payload_sha256'] ?? '').toString() != packed.contentSha256) {
      final upRes = await uploadBytesWithMeta(settings: settings, objectKey: deconstructCacheSyncKey, data: packed.bytes, contentType: packed.contentType);
      await LocalDbService.instance.upsertCloudSyncCache(sc, deconstructCacheSyncKey, etag: upRes.etag, payloadSha256: packed.contentSha256, compressedSize: upRes.size);
    }
    return {
      'deconstruct_chapters': chs.length,
      'book_reviews': rvs.length,
      'para_comments': pcs.length,
    };
  }

  Future<int> pullRagLibraryFromCloud(AppSettings settings, LocalDbService db, {bool force = false}) async {
    final sc = scopeKey(settings);
    final mCached = force ? null : await db.getCloudSyncCache(sc, ragManifestKey);
    ({bool notModified, List<int> bytes, String etag}) mRes;
    try {
      mRes = await downloadBytesConditional(settings: settings, objectKey: ragManifestKey, ifNoneMatch: (mCached?['etag'] ?? '').toString());
    } catch (e) {
      if (isCloudObjectMissingError(e)) {
        for (final legacyKey in const [ragSyncKey, ragJsonKey]) {
          try {
            final lCached = force ? null : await db.getCloudSyncCache(sc, legacyKey);
            final lRes = await downloadBytesConditional(settings: settings, objectKey: legacyKey, ifNoneMatch: (lCached?['etag'] ?? '').toString());
            if (lRes.notModified) return 0;
            final payload = SyncCodec.unpack(lRes.bytes);
            final cnt = await db.importRagPayloadJson(payload);
            await db.upsertCloudSyncCache(sc, legacyKey, etag: lRes.etag, payloadSha256: SyncCodec.computeCanonicalContentHash(payload), compressedSize: lRes.bytes.length);
            return cnt;
          } catch (_) {
            continue;
          }
        }
        rethrow;
      }
      rethrow;
    }
    if (mRes.notModified) return 0;
    final manifest = SyncCodec.unpack(mRes.bytes);
    final tombMap = await db.mergeIncomingTombstones(manifest['tombstones'], respectLocalTombstones: true, entityTypes: const ['rag_book']);
    await db.applyRagTombstonesToLocalDb(tombMap);
    final booksMap = manifest['books'] is Map ? Map<String, dynamic>.from(manifest['books'] as Map) : const <String, dynamic>{};
    int imported = 0;
    for (final kv in booksMap.entries) {
      if (kv.value is! Map) continue;
      final meta = Map<String, dynamic>.from(kv.value as Map);
      final title = (meta['title'] ?? '').toString().trim();
      if (title.isEmpty || LocalDbService.isTombstoned(tombMap, 'rag_book', title, meta['created_at'])) continue;
      final shardKey = (meta['shard_key'] ?? '$ragShardPrefix${kv.key}.xz').toString();
      final remSha = (meta['shard_sha256'] ?? '').toString().trim();
      final hasLocal = await db.hasRagBookTitle(title);
      final sCached = await db.getCloudSyncCache(sc, shardKey);
      if (!force && hasLocal && remSha.isNotEmpty && sCached != null && (sCached['payload_sha256'] ?? '').toString() == remSha) continue;
      final sRes = await downloadBytesConditional(settings: settings, objectKey: shardKey, ifNoneMatch: (force || !hasLocal) ? '' : (sCached?['etag'] ?? '').toString());
      if (sRes.notModified) continue;
      final shardObj = SyncCodec.unpack(sRes.bytes);
      final entry = shardObj.containsKey('book') ? shardObj : {'book': shardObj, 'chunks': shardObj['chunks'] ?? const []};
      imported += await db.importRagPayloadJson({'rag_books': [entry], 'tombstones': const []});
      await db.upsertCloudSyncCache(sc, shardKey, etag: sRes.etag, payloadSha256: remSha.isNotEmpty ? remSha : SyncCodec.computeCanonicalContentHash(shardObj), compressedSize: sRes.bytes.length);
    }
    await db.upsertCloudSyncCache(sc, ragManifestKey, etag: mRes.etag, payloadSha256: SyncCodec.computeCanonicalContentHash(manifest), compressedSize: mRes.bytes.length);
    return imported;
  }

  Future<Map<String, int>> pullAllDiscoveryFromCloud(AppSettings settings, LocalDbService db, {bool force = false}) async {
    int ragBooks = 0, bookReports = 0, windReports = 0, rankLists = 0;
    Object? lastErr;
    bool anySucceeded = false;
    try { ragBooks = await pullRagLibraryFromCloud(settings, db, force: force); anySucceeded = true; } catch (e) { lastErr = e; }
    try {
      final sc = scopeKey(settings);
      String activeKey = marketSyncKey;
      ({bool notModified, List<int> bytes, String etag}) mRes;
      try {
        final mCached = force ? null : await db.getCloudSyncCache(sc, marketSyncKey);
        mRes = await downloadBytesConditional(settings: settings, objectKey: marketSyncKey, ifNoneMatch: (mCached?['etag'] ?? '').toString());
      } catch (e) {
        if (!isCloudObjectMissingError(e)) { rethrow; }
        activeKey = cloudSyncKey;
        final cCached = force ? null : await db.getCloudSyncCache(sc, cloudSyncKey);
        mRes = await downloadBytesConditional(settings: settings, objectKey: cloudSyncKey, ifNoneMatch: (cCached?['etag'] ?? '').toString());
      }
      if (mRes.notModified) {
        anySucceeded = true;
      } else {
        final decoded = SyncCodec.unpack(mRes.bytes);
        anySucceeded = true;
        final tombMap = await db.mergeIncomingTombstones(decoded['tombstones']);
        await db.applyCoreTombstonesToLocalDb(tombMap);
        final rawReports = decoded['book_deconstruct_reports'];
        if (rawReports is List && rawReports.isNotEmpty) {
          final kept = rawReports.where((r) { if (r is! Map) { return false; } final bkey = (r['book_key'] ?? '').toString().trim(); return bkey.isEmpty || !LocalDbService.isTombstoned(tombMap, 'book_report', bkey, r['updated_at'] ?? r['created_at']); }).toList();
          if (kept.isNotEmpty) { bookReports = await db.upsertBookReportsFromCloud(kept); }
        }
        final rawWinds = decoded['trend_wind_reports'];
        if (rawWinds is List && rawWinds.isNotEmpty) {
          final kept = rawWinds.where((w) { if (w is! Map) { return false; } final t = (w['title'] ?? '').toString().trim(); final c = (w['created_at'] ?? '').toString().trim(); final ts = w['updated_at'] ?? c; return t.isEmpty || (!LocalDbService.isTombstoned(tombMap, 'wind_report', '$t||$c', ts) && !LocalDbService.isTombstoned(tombMap, 'wind_report', t, ts)); }).toList();
          if (kept.isNotEmpty) { windReports = await db.upsertWindReportsFromCloud(kept); }
        }
        final rawRanks = decoded['rank_lists'];
        if (rawRanks is List && rawRanks.isNotEmpty) {
          final kept = rawRanks.where((rl) { if (rl is! Map) { return false; } final meta = rl['list'] is Map ? (rl['list'] as Map) : rl; final plat = (meta['platform'] ?? 'custom').toString().trim(); final sname = (meta['source_name'] ?? '').toString().trim(); final ts = meta['created_at']; return sname.isEmpty || (!LocalDbService.isTombstoned(tombMap, 'rank_list', '$plat||$sname', ts) && !LocalDbService.isTombstoned(tombMap, 'rank_list', sname, ts)); }).toList();
          if (kept.isNotEmpty) { rankLists = await db.upsertRankListsFromCloud(kept); }
        }
        if (activeKey == marketSyncKey) {
          await db.upsertCloudSyncCache(sc, marketSyncKey, etag: mRes.etag, payloadSha256: SyncCodec.computeCanonicalContentHash(decoded), compressedSize: mRes.bytes.length, snapshotBlob: mRes.bytes);
        }
      }
    } catch (e) { lastErr = e; }
    if (!anySucceeded && lastErr != null) { throw lastErr; }
    return {'rag_books': ragBooks, 'book_reports': bookReports, 'wind_reports': windReports, 'rank_lists': rankLists};
  }
}
