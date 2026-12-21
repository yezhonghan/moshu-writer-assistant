import 'dart:convert';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import '../models/app_models.dart';
import 'local_db_service.dart';

class ObjectStorageService {
  ObjectStorageService._();
  static final ObjectStorageService instance = ObjectStorageService._();

  static const String cloudSyncKey = 'sync/moshu_cloud_sync.json';
  static const String ragSyncKey = 'sync/moshu_rag_sync.json.gz';
  static const String ragJsonKey = 'rag/moshu_rag_library.json';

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

  /// Lossless Schema v4 Read-Modify-Write merger: preserves desktop/web-only tables
  /// (`entities`, `entity_snapshots`, `relations`, `ledger`, `ledger_transactions`,
  /// `author_exemplars`, `character_voices`, `chapter_scenes`, `chapter_versions`,
  /// `trope_formulas`, `rank_lists`, `book_deconstruct_reports` + `exemplars`, `trend_wind_reports`,
  /// `gacha_history`, `fusion_history`) as well as chapter V4 fields (`story_day`, `story_location`,
  /// `content_hash`) and remote-only projects & chapters.
  static Map<String, dynamic> mergeWorkspacePayload(
    Map<String, dynamic>? existingRemote,
    List<Map<String, dynamic>> localEntries,
  ) {
    final merged = existingRemote != null
        ? Map<String, dynamic>.from(existingRemote)
        : <String, dynamic>{};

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
      handledTitles.add(title);

      final remoteEntry = remoteByTitle[title];
      if (remoteEntry == null) {
        final newChapters = <Map<String, dynamic>>[];
        for (final lc in (localEntry['chapters'] as List?) ?? const []) {
          if (lc is! Map) continue;
          final chMap = Map<String, dynamic>.from(lc);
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

      // Preserve all desktop/web-only per-project tables
      // (`entities`, `entity_snapshots`, `relations`, `ledger`, `ledger_transactions`, `author_exemplars`, `character_voices`, etc.)
      final combinedEntry = Map<String, dynamic>.from(remoteEntry);
      final remoteProj = Map<String, dynamic>.from((remoteEntry['project'] as Map?) ?? const {});
      combinedEntry['project'] = {...remoteProj, ...localProj};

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
        final localContent = (localCh['content'] ?? '').toString();
        final localHashRaw = (localCh['content_hash'] ?? '').toString().trim();
        final effHash = localHashRaw.isNotEmpty ? localHashRaw : Chapter.computeContentHash(localContent);
        final localDay = (localCh['story_day'] ?? '').toString();
        final localLoc = (localCh['story_location'] ?? '').toString();

        final remoteCh = remoteChByNum[cNum];
        if (remoteCh != null) {
          final remoteDay = (remoteCh['story_day'] ?? '').toString();
          final remoteLoc = (remoteCh['story_location'] ?? '').toString();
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
            'story_day': localDay,
            'story_location': localLoc,
            'content_hash': effHash,
          });
        }
      }
      for (final kv in remoteChByNum.entries) {
        if (!seenChNums.contains(kv.key)) {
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

    // Retain remote-only projects so mobile never deletes desktop-only works
    for (final title in remoteOrder) {
      if (!handledTitles.contains(title)) {
        final rem = remoteByTitle[title];
        if (rem != null) mergedProjects.add(rem);
      }
    }

    merged['schema_version'] = 4;
    merged['synced_at'] = DateTime.now().toIso8601String();
    merged['projects'] = mergedProjects;
    return merged;
  }

  Future<int> pushWorkspaceToCloud(AppSettings settings, LocalDbService db) async {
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

    // Read-Modify-Write: download existing remote bundle first to preserve schema v3/v4 tables
    Map<String, dynamic>? existingRemote;
    try {
      final rawBytes = await downloadBytes(
        settings: settings,
        objectKey: cloudSyncKey,
      );
      final decoded = jsonDecode(utf8.decode(_maybeGunzip(rawBytes)));
      if (decoded is Map<String, dynamic>) {
        existingRemote = decoded;
      }
    } catch (_) {
      // First-time cloud sync or file not created yet
      existingRemote = null;
    }

    final merged = mergeWorkspacePayload(existingRemote, entries);
    final payload = jsonEncode(merged);
    await uploadBytes(
      settings: settings,
      objectKey: cloudSyncKey,
      data: utf8.encode(payload),
      contentType: 'application/json; charset=utf-8',
    );
    return projects.length;
  }

  Future<int> pullWorkspaceFromCloud(AppSettings settings, LocalDbService db) async {
    final bytes = await downloadBytes(
      settings: settings,
      objectKey: cloudSyncKey,
    );
    final decoded = jsonDecode(utf8.decode(_maybeGunzip(bytes))) as Map<String, dynamic>;
    final entries = (decoded['projects'] as List?) ?? [];
    final localProjects = await db.listProjects();
    final localByTitle = {for (final p in localProjects) p.title: p};
    int pulled = 0;

    for (final raw in entries) {
      if (raw is! Map) continue;
      final pMap = raw['project'];
      if (pMap is! Map) continue;
      final title = (pMap['title'] ?? '').toString();
      if (title.isEmpty) continue;
      final now = DateTime.now().toIso8601String().substring(0, 19);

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
            updatedAt: (pMap['updated_at'] ?? now).toString(),
          ),
        );
        localPid = created.id!;
      } else {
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
            updatedAt: now,
          ),
        );
        localPid = existing.id!;
      }

      final localChs = await db.listChapters(localPid);
      final localByNum = {for (final c in localChs) c.chapterNum: c};
      final chList = (raw['chapters'] as List?) ?? [];
      for (final rc in chList) {
        if (rc is! Map) continue;
        final cNum = (rc['chapter_num'] as num?)?.toInt() ?? 1;
        final exCh = localByNum[cNum];
        if (exCh == null) {
          final contentStr = (rc['content'] ?? '').toString();
          final rawHash = (rc['content_hash'] ?? '').toString().trim();
          await db.createChapter(
            Chapter(
              projectId: localPid,
              chapterNum: cNum,
              title: (rc['title'] ?? '第$cNum章').toString(),
              outline: (rc['outline'] ?? '').toString(),
              content: contentStr,
              summary: (rc['summary'] ?? '').toString(),
              storyDay: (rc['story_day'] ?? '').toString(),
              storyLocation: (rc['story_location'] ?? '').toString(),
              contentHash: rawHash.isNotEmpty ? rawHash : Chapter.computeContentHash(contentStr),
              updatedAt: now,
            ),
          );
        } else {
          final contentStr = (rc['content'] ?? exCh.content).toString();
          final rawHash = (rc['content_hash'] ?? '').toString().trim();
          await db.updateChapter(
            exCh.copyWith(
              title: (rc['title'] ?? exCh.title).toString(),
              outline: (rc['outline'] ?? exCh.outline).toString(),
              content: contentStr,
              summary: (rc['summary'] ?? exCh.summary).toString(),
              storyDay: (rc['story_day'] ?? exCh.storyDay).toString(),
              storyLocation: (rc['story_location'] ?? exCh.storyLocation).toString(),
              contentHash: rawHash.isNotEmpty ? rawHash : Chapter.computeContentHash(contentStr),
              updatedAt: now,
            ),
          );
        }
      }
      final vmList = (raw['volume_memories'] as List?) ?? [];
      if (vmList.isNotEmpty) {
        final parsedVms = <VolumeMemory>[];
        for (final rvm in vmList) {
          if (rvm is! Map) continue;
          final summary = (rvm['summary'] ?? '').toString().trim();
          if (summary.isEmpty) continue;
          parsedVms.add(
            VolumeMemory(
              projectId: localPid,
              volumeIndex: (rvm['volume_index'] as num?)?.toInt() ?? 1,
              chapterStart: (rvm['chapter_start'] as num?)?.toInt() ?? 1,
              chapterEnd: (rvm['chapter_end'] as num?)?.toInt() ?? 1,
              summary: summary,
              openForeshadows: (rvm['open_foreshadows'] ?? '').toString(),
              updatedAt: (rvm['updated_at'] ?? now).toString(),
            ),
          );
        }
        await db.replaceVolumeMemories(localPid, parsedVms);
      }
      pulled++;
    }

    // Also pull synced commercial book deconstruction reports & trend wind reports from core cloud bundle
    final rawReports = decoded['book_deconstruct_reports'];
    if (rawReports is List && rawReports.isNotEmpty) {
      await db.upsertBookReportsFromCloud(rawReports);
    }
    final rawWinds = decoded['trend_wind_reports'];
    if (rawWinds is List && rawWinds.isNotEmpty) {
      await db.upsertWindReportsFromCloud(rawWinds);
    }
    return pulled;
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

    // Also read-modify-write the desktop/web gzipped RAG bundle (`sync/moshu_rag_sync.json.gz`)
    final mergedForV3 = <Map<String, dynamic>>[...localList];
    try {
      final remoteGz = await downloadBytes(
        settings: settings,
        objectKey: ragSyncKey,
      );
      final remoteJson = jsonDecode(utf8.decode(_maybeGunzip(remoteGz)));
      if (remoteJson is Map && remoteJson['rag_books'] is List) {
        for (final rb in remoteJson['rag_books'] as List) {
          if (rb is Map) {
            final t = (rb['book'] is Map ? rb['book']['title'] : rb['title'])?.toString() ?? '';
            if (t.isNotEmpty && !localTitles.contains(t)) {
              mergedForV3.add(Map<String, dynamic>.from(rb));
            }
          }
        }
      }
    } catch (_) {
      // No existing gzip bundle yet
    }

    final nowIso = DateTime.now().toIso8601String();
    final gzPayloadBytes = GZipEncoder().encode(
      utf8.encode(jsonEncode({'schema_version': 3, 'synced_at': nowIso, 'rag_books': mergedForV3})),
    );
    await uploadBytes(
      settings: settings,
      objectKey: ragSyncKey,
      data: gzPayloadBytes,
      contentType: 'application/gzip',
    );

    // Keep RAG JSON key in sync
    final legacyPayload = jsonEncode({'synced_at': nowIso, 'books': mergedForV3});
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
        final rawReports = decoded['book_deconstruct_reports'];
        if (rawReports is List && rawReports.isNotEmpty) {
          bookReports = await db.upsertBookReportsFromCloud(rawReports);
        }
        final rawWinds = decoded['trend_wind_reports'];
        if (rawWinds is List && rawWinds.isNotEmpty) {
          windReports = await db.upsertWindReportsFromCloud(rawWinds);
        }
        final rawRanks = decoded['rank_lists'];
        if (rawRanks is List && rawRanks.isNotEmpty) {
          rankLists = await db.upsertRankListsFromCloud(rawRanks);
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
