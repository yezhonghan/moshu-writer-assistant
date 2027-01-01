import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:moshu_writer_app/models/app_models.dart';
import 'package:moshu_writer_app/services/local_db_service.dart';
import 'package:moshu_writer_app/services/object_storage_service.dart';
import 'package:moshu_writer_app/services/sync_codec.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('SyncCodec lossless columnar, BZip2/GZip roundtrip, and Python XZ cross-decode', () {
    final pyXzBytes = base64Decode('/Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4AREATRdAD2IimZ0AadfeKTcr5f+6tJPlst7YnYE0cfR1x6K8UVEy5bpuKu/k5bnumuS6CzZQJKf3xo913R9UcdQs2E0gYCHLBTra1wRDUySemUvz4hlVxA0wJjoOf0FgMw2YhhqgMFa4/YwvtQqrCuolWOsiQ25tGVzuj/jvxl+cA/pydkFd1tGbIpDMJPwoS5be3OHbIVUp6sdNUHx4+n4zYwYIRkJBRjk0Za09V4se5iCWCj2NPaJ0Clx7o/N+BZVGACV8fJ/uJyZPp5E6blV7kt0wuhIPvxT2x7yb2zMTfHkDU1XlJlwp1SIF0DJas4K0N2pO1BwMYxZULhE3Ytv4hrliAbU6fjGUfr6MTWrYNC4nHfSAd8755+d9IraRznKGN2L1LGvoFONsMpg88TgWPFYm54RI1igANz7A6SqFvSSAAHQAsUIAAAe1CvkscRn+wIAAAAABFla');
    expect(SyncCodec.detectCodec(pyXzBytes), 'xz');
    final decodedPy = SyncCodec.unpack(pyXzBytes);
    expect((decodedPy['projects'] as List).first['project']['title'], '跨端XZ测试');
    expect((decodedPy['projects'] as List).first['project']['logline'], '');
    expect((decodedPy['llm_usage_logs'] as List)[1]['ok'], 0);
    expect((decodedPy['llm_usage_logs'] as List)[1]['error_msg'], 'timeout');
    expect((decodedPy['llm_usage_logs'] as List)[0]['model'], 'deepseek');

    final packed = SyncCodec.pack(decodedPy, codec: 'bz2');
    expect(SyncCodec.detectCodec(packed.bytes), 'bz2');
    final roundtrip = SyncCodec.unpack(packed.bytes);
    expect((roundtrip['llm_usage_logs'] as List)[1]['ok'], 0);
    final hash2 = SyncCodec.computeCanonicalContentHash({...decodedPy, 'synced_at': '2026-12-31T23:59:59'});
    expect(packed.contentSha256, hash2);
  });

  test('ObjectStorageService ETag 304, SHA-256 skip, and sharded RAG sync', () async {
    final tmpDir = await Directory.systemTemp.createTemp('moshu_sync_test_');
    final dbPath = '${tmpDir.path}/test.db';
    final rawDb = await databaseFactoryFfi.openDatabase(dbPath, options: OpenDatabaseOptions(version: 1, onCreate: (d, v) => LocalDbService.createSchema(d)));
    final db = LocalDbService.instance;
    db.injectTestDb(rawDb);
    final obj = ObjectStorageService.instance;
    final settings = AppSettings(storageMode: 'object_storage', objProvider: 's3', objEndpoint: 'https://r2.test', objBucket: 'moshu', objAccessKey: 'ak', objSecretKey: 'sk');
    final store = <String, ({List<int> bytes, String etag})>{};
    final puts = <String>[];
    int downloads200 = 0;
    int downloads304 = 0;
    obj.debugUploadOverride = (s, k, data, ctype) async {
      final etag = 'e_${data.length}_${puts.length}';
      store[k] = (bytes: List<int>.from(data), etag: etag);
      puts.add(k);
      return (url: 'https://r2.test/moshu/$k', etag: etag, size: data.length);
    };
    obj.debugDownloadOverride = (s, k, inm) async {
      final entry = store[k];
      if (entry == null) throw Exception('对象存储下载失败 (404): NoSuchKey');
      if (inm.isNotEmpty && inm == entry.etag) { downloads304++; return (notModified: true, bytes: const <int>[], etag: entry.etag); }
      downloads200++;
      return (notModified: false, bytes: entry.bytes, etag: entry.etag);
    };
    try {
      await db.createProject(NovelProject(title: '苍穹剑影', genre: '玄幻', createdAt: '2026-12-30T10:00:00', updatedAt: '2026-12-30T10:00:00'));
      await db.importRagPayloadJson({'rag_books': [{'book': {'title': '参考甲', 'author': '作者甲'}, 'chunks': [{'chunk_index': 0, 'content': '高燃打斗桥段' * 15}]}]});
      await obj.pushWorkspaceToCloud(settings, db);
      expect(SyncCodec.detectCodec(store[ObjectStorageService.cloudSyncKey]!.bytes), 'bz2');
      await obj.pushRagLibraryToCloud(settings, db);
      expect(store.containsKey(ObjectStorageService.ragManifestKey), isTrue);
      expect(store.containsKey(ObjectStorageService.ragJsonKey), isFalse);
      puts.clear();
      await obj.pushWorkspaceToCloud(settings, db);
      await obj.pushRagLibraryToCloud(settings, db);
      expect(puts, isEmpty);
      final d304Before = downloads304;
      final pulled0 = await obj.pullWorkspaceFromCloud(settings, db);
      final rag0 = await obj.pullRagLibraryFromCloud(settings, db);
      expect(pulled0, 0);
      expect(rag0, 0);
      expect(downloads200, greaterThanOrEqualTo(0));
      expect(downloads304, greaterThanOrEqualTo(d304Before + 2));
    } finally {
      obj.debugUploadOverride = null;
      obj.debugDownloadOverride = null;
      await rawDb.close();
      if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
    }
  });

  test('ObjectStorageService pushRagLibraryToCloud aborts on non-404 manifest error', () async {
    final tmpDir = await Directory.systemTemp.createTemp('moshu_sync_non404_');
    final rawDb = await databaseFactoryFfi.openDatabase('${tmpDir.path}/test.db', options: OpenDatabaseOptions(version: 1, onCreate: (d, v) => LocalDbService.createSchema(d)));
    final db = LocalDbService.instance;
    db.injectTestDb(rawDb);
    final obj = ObjectStorageService.instance;
    final settings = AppSettings(storageMode: 'object_storage', objProvider: 's3', objEndpoint: 'https://r2.test', objBucket: 'moshu', objAccessKey: 'ak', objSecretKey: 'sk');
    final puts = <String>[];
    obj.debugUploadOverride = (s, k, data, ctype) async { puts.add(k); return (url: 'u', etag: 'e', size: data.length); };
    obj.debugDownloadOverride = (s, k, inm) async { throw Exception('对象存储下载失败 (500): InternalError'); };
    try {
      await db.importRagPayloadJson({'rag_books': [{'book': {'title': '本地书', 'author': '作者'}, 'chunks': [{'chunk_index': 0, 'content': '正文'}]}]});
      await expectLater(obj.pushRagLibraryToCloud(settings, db), throwsException);
      expect(puts, isEmpty);
    } finally {
      obj.debugUploadOverride = null;
      obj.debugDownloadOverride = null;
      await rawDb.close();
      if (await tmpDir.exists()) { await tmpDir.delete(recursive: true); }
    }
  });

  test('ObjectStorageService pullRagLibraryFromCloud self-heals after mid-shard failure', () async {
    final tmpDir = await Directory.systemTemp.createTemp('moshu_sync_heal_');
    final rawDb = await databaseFactoryFfi.openDatabase('${tmpDir.path}/test.db', options: OpenDatabaseOptions(version: 1, onCreate: (d, v) => LocalDbService.createSchema(d)));
    final db = LocalDbService.instance;
    db.injectTestDb(rawDb);
    final obj = ObjectStorageService.instance;
    final settings = AppSettings(storageMode: 'object_storage', objProvider: 's3', objEndpoint: 'https://r2.test', objBucket: 'moshu', objAccessKey: 'ak', objSecretKey: 'sk');
    final s1Id = SyncCodec.ragShardId('自愈书甲');
    final s2Id = SyncCodec.ragShardId('自愈书乙');
    final s1Key = '${ObjectStorageService.ragShardPrefix}$s1Id.xz';
    final s2Key = '${ObjectStorageService.ragShardPrefix}$s2Id.xz';
    final s1Pack = SyncCodec.pack({'schema_version': 2, 'book': {'title': '自愈书甲', 'author': 'A'}, 'chunks': [{'chunk_index': 0, 'content': '内容甲'}]}, codec: 'bz2');
    final s2Pack = SyncCodec.pack({'schema_version': 2, 'book': {'title': '自愈书乙', 'author': 'B'}, 'chunks': [{'chunk_index': 0, 'content': '内容乙'}]}, codec: 'bz2');
    final mPack = SyncCodec.pack({'schema_version': 2, 'books': {s1Id: {'title': '自愈书甲', 'shard_key': s1Key, 'shard_sha256': s1Pack.contentSha256}, s2Id: {'title': '自愈书乙', 'shard_key': s2Key, 'shard_sha256': s2Pack.contentSha256}}, 'tombstones': const []}, codec: 'bz2');
    final store = <String, ({List<int> bytes, String etag})>{ObjectStorageService.ragManifestKey: (bytes: mPack.bytes, etag: 'm1'), s1Key: (bytes: s1Pack.bytes, etag: 'e1'), s2Key: (bytes: s2Pack.bytes, etag: 'e2')};
    var failS2 = true;
    var downloads304 = 0;
    obj.debugDownloadOverride = (s, k, inm) async {
      if (k == s2Key && failS2) { throw Exception('对象存储下载失败 (503): transient'); }
      final entry = store[k];
      if (entry == null) { throw Exception('对象存储下载失败 (404): NoSuchKey'); }
      if (inm.isNotEmpty && inm == entry.etag) { downloads304++; return (notModified: true, bytes: const <int>[], etag: entry.etag); }
      return (notModified: false, bytes: entry.bytes, etag: entry.etag);
    };
    try {
      await expectLater(obj.pullRagLibraryFromCloud(settings, db), throwsException);
      expect(await db.getCloudSyncCache(ObjectStorageService.scopeKey(settings), ObjectStorageService.ragManifestKey), isNull);
      expect(await db.hasRagBookTitle('自愈书甲'), isTrue);
      expect(await db.hasRagBookTitle('自愈书乙'), isFalse);
      failS2 = false;
      final c2 = await obj.pullRagLibraryFromCloud(settings, db);
      expect(c2, 1);
      expect(await db.hasRagBookTitle('自愈书乙'), isTrue);
      final d304Before = downloads304;
      final c3 = await obj.pullRagLibraryFromCloud(settings, db);
      expect(c3, 0);
      expect(downloads304, d304Before + 1);
    } finally {
      obj.debugDownloadOverride = null;
      await rawDb.close();
      if (await tmpDir.exists()) { await tmpDir.delete(recursive: true); }
    }
  });

  test('ObjectStorageService hot/cold split and 304 RMW snapshot reuse', () async {
    final tmpDir = await Directory.systemTemp.createTemp('moshu_sync_split_');
    final rawDb = await databaseFactoryFfi.openDatabase('${tmpDir.path}/test.db', options: OpenDatabaseOptions(version: 1, onCreate: (d, v) => LocalDbService.createSchema(d)));
    final db = LocalDbService.instance; db.injectTestDb(rawDb); final obj = ObjectStorageService.instance;
    final settings = AppSettings(storageMode: 'object_storage', objProvider: 's3', objEndpoint: 'https://r2.test', objBucket: 'moshu', objAccessKey: 'ak', objSecretKey: 'sk');
    final store = <String, ({List<int> bytes, String etag})>{}; final puts = <String>[]; var dl200 = 0; var dl304 = 0;
    obj.debugUploadOverride = (s, k, data, ctype) async { final etag = 'e_${data.length}_${puts.length}'; store[k] = (bytes: List<int>.from(data), etag: etag); puts.add(k); return (url: 'u/$k', etag: etag, size: data.length); };
    obj.debugDownloadOverride = (s, k, inm) async { final e = store[k]; if (e == null) { throw Exception('对象存储下载失败 (404): NoSuchKey'); } if (inm.isNotEmpty && inm == e.etag) { dl304++; return (notModified: true, bytes: const <int>[], etag: e.etag); } dl200++; return (notModified: false, bytes: e.bytes, etag: e.etag); };
    try {
      final proj = await db.createProject(NovelProject(title: '热冷测试书', genre: '玄幻', createdAt: '2026-12-30T10:00:00', updatedAt: '2026-12-30T10:00:00'));
      await db.createChapter(Chapter(projectId: proj.id!, chapterNum: 1, title: '第一章', content: '初稿内容', updatedAt: '2026-12-30T10:01:00'));
      await db.upsertRankListsFromCloud([{'platform': 'qidian', 'source_name': '月票榜', 'created_at': '2026-12-30T10:00:00', 'items': [{'rank_num': 1, 'title': '榜一', 'author': '作者'}]}]);
      await obj.pushWorkspaceToCloud(settings, db);
      expect(store.containsKey(ObjectStorageService.marketSyncKey), isTrue);
      expect(SyncCodec.unpack(store[ObjectStorageService.cloudSyncKey]!.bytes).containsKey('rank_lists'), isFalse);
      puts.clear(); final dl200Before = dl200; final dl304Before = dl304;
      await db.createChapter(Chapter(projectId: proj.id!, chapterNum: 2, title: '第二章', content: '新增章节', updatedAt: '2026-12-30T10:05:00'));
      await obj.pushWorkspaceToCloud(settings, db);
      expect(dl200, dl200Before); expect(dl304, greaterThanOrEqualTo(dl304Before + 2));
      expect(puts, [ObjectStorageService.cloudSyncKey]);
    } finally { obj.debugUploadOverride = null; obj.debugDownloadOverride = null; await rawDb.close(); if (await tmpDir.exists()) { await tmpDir.delete(recursive: true); } }
  });
}
