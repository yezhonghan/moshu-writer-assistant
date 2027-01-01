import 'dart:typed_data';
import 'dart:convert';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import '../models/app_models.dart';
import 'webnovel_engine.dart';
import 'sync_codec.dart';

class LocalDbService {
  LocalDbService._();
  static final LocalDbService instance = LocalDbService._();
  static int _aiHistoryUidSeq = 0;

  Database? _db;
  Future<Database>? _dbInitFuture;
  Database? _discoveryEnsuredForDb;
  Future<void>? _discoveryEnsureFuture;

  Future<Database> get db async {
    if (_db != null) return _db!;
    if (_dbInitFuture != null) return _dbInitFuture!;
    final future = () async {
      final dir = await getApplicationDocumentsDirectory();
      final dbPath = p.join(dir.path, 'moshu_writer_local.db');
      final opened = await openDatabase(
      dbPath,
      version: 4,
      onConfigure: (database) async {
        await database.execute('PRAGMA foreign_keys = ON');
        try {
          await database.rawQuery('PRAGMA journal_mode = WAL');
          await database.execute('PRAGMA synchronous = NORMAL');
        } catch (_) {}
      },
      onCreate: _onCreate,
      onOpen: (database) async {
        await ensureColumns(database, 'projects', const [
          ['locked_fields_json', "ALTER TABLE projects ADD COLUMN locked_fields_json TEXT DEFAULT '[]'"],
          ['dirty_fields_json', "ALTER TABLE projects ADD COLUMN dirty_fields_json TEXT DEFAULT '{}'"],
        ]);
        await ensureColumns(database, 'chapters', const [
          ['story_day', "ALTER TABLE chapters ADD COLUMN story_day TEXT DEFAULT ''"],
          ['story_location', "ALTER TABLE chapters ADD COLUMN story_location TEXT DEFAULT ''"],
          ['content_hash', "ALTER TABLE chapters ADD COLUMN content_hash TEXT DEFAULT ''"],
          ['is_locked', 'ALTER TABLE chapters ADD COLUMN is_locked INTEGER DEFAULT 0'],
          ['outline_locked', 'ALTER TABLE chapters ADD COLUMN outline_locked INTEGER DEFAULT 0'],
          ['content_locked', 'ALTER TABLE chapters ADD COLUMN content_locked INTEGER DEFAULT 0'],
          ['dirty_flag', 'ALTER TABLE chapters ADD COLUMN dirty_flag INTEGER DEFAULT 0'],
          ['dirty_reason', "ALTER TABLE chapters ADD COLUMN dirty_reason TEXT DEFAULT ''"],
          ['dirty_source', "ALTER TABLE chapters ADD COLUMN dirty_source TEXT DEFAULT ''"],
          ['dirty_updated_at', "ALTER TABLE chapters ADD COLUMN dirty_updated_at TEXT DEFAULT ''"],
        ]);
        await database.execute(
          'CREATE INDEX IF NOT EXISTS idx_chapters_proj_num ON chapters(project_id, chapter_num)',
        );
        await database.execute(
          'CREATE INDEX IF NOT EXISTS idx_rag_chunks_book_idx ON rag_chunks(book_id, chunk_index)',
        );
        await database.execute(
          'CREATE INDEX IF NOT EXISTS idx_volume_memories_proj ON volume_memories(project_id, chapter_start)',
        );
        await _ensureDiscoveryTables(database);
      },
      onUpgrade: (database, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await database.execute("ALTER TABLE rag_books ADD COLUMN deep_analyzed_chunks INTEGER DEFAULT 0");
          await database.execute("ALTER TABLE rag_books ADD COLUMN book_report TEXT DEFAULT ''");
          await database.execute("ALTER TABLE rag_chunks ADD COLUMN dimensions_json TEXT DEFAULT '{}'");
        }
        if (oldVersion < 3) {
          try {
            await database.execute("ALTER TABLE projects ADD COLUMN benchmark_report_id INTEGER DEFAULT 0");
          } catch (_) {}
          await database.execute('''
            CREATE TABLE IF NOT EXISTS volume_memories (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              project_id INTEGER NOT NULL,
              volume_index INTEGER DEFAULT 1,
              chapter_start INTEGER NOT NULL,
              chapter_end INTEGER NOT NULL,
              summary TEXT NOT NULL,
              open_foreshadows TEXT DEFAULT '',
              updated_at TEXT NOT NULL,
              FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
            )
          ''');
        }
        if (oldVersion < 4) {
          for (final ddl in const [
            "ALTER TABLE chapters ADD COLUMN story_day TEXT DEFAULT ''",
            "ALTER TABLE chapters ADD COLUMN story_location TEXT DEFAULT ''",
            "ALTER TABLE chapters ADD COLUMN content_hash TEXT DEFAULT ''",
          ]) {
            try {
              await database.execute(ddl);
            } catch (_) {}
          }
        }
      },
    );
      _db = opened;
      return opened;
    }();
    _dbInitFuture = future;
    try {
      return await future;
    } finally {
      _dbInitFuture = null;
    }
  }

  /// Exposed for unit/widget tests using in-memory sqflite_common_ffi.
  void injectTestDb(Database testDb) {
    _db = testDb;
    _dbInitFuture = null;
    _discoveryEnsuredForDb = null;
    _discoveryEnsureFuture = null;
  }

  static Future<void> ensureColumns(Database database, String table, List<List<String>> defs) async {
    final cols = await database.rawQuery('PRAGMA table_info($table)');
    final colNames = {for (final c in cols) (c['name'] ?? '').toString()};
    for (final entry in defs) {
      if (!colNames.contains(entry[0])) {
        try {
          await database.execute(entry[1]);
        } catch (_) {}
      }
    }
  }

  static Future<void> createSchema(Database database) => _onCreate(database, 1);

  static Future<void> _onCreate(Database database, int version) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    await database.execute('''
      CREATE TABLE IF NOT EXISTS projects (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        genre TEXT NOT NULL,
        logline TEXT DEFAULT '',
        outline_style TEXT DEFAULT 'chronicle',
        world_bible TEXT DEFAULT '',
        character_matrix TEXT DEFAULT '',
        total_outline TEXT DEFAULT '',
        volume_outlines TEXT DEFAULT '',
        style_fingerprint TEXT DEFAULT '',
        benchmark_report_id INTEGER DEFAULT 0,
        locked_fields_json TEXT DEFAULT '[]',
        dirty_fields_json TEXT DEFAULT '{}',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await database.execute('''
      CREATE TABLE IF NOT EXISTS volume_memories (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER NOT NULL,
        volume_index INTEGER DEFAULT 1,
        chapter_start INTEGER NOT NULL,
        chapter_end INTEGER NOT NULL,
        summary TEXT NOT NULL,
        open_foreshadows TEXT DEFAULT '',
        updated_at TEXT NOT NULL,
        FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
      )
    ''');
    await database.execute('''
      CREATE TABLE IF NOT EXISTS chapters (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER NOT NULL,
        chapter_num INTEGER NOT NULL,
        title TEXT NOT NULL,
        outline TEXT DEFAULT '',
        content TEXT DEFAULT '',
        summary TEXT DEFAULT '',
        story_day TEXT DEFAULT '',
        story_location TEXT DEFAULT '',
        content_hash TEXT DEFAULT '',
        word_count INTEGER DEFAULT 0,
        is_locked INTEGER DEFAULT 0,
        outline_locked INTEGER DEFAULT 0,
        content_locked INTEGER DEFAULT 0,
        dirty_flag INTEGER DEFAULT 0,
        dirty_reason TEXT DEFAULT '',
        dirty_source TEXT DEFAULT '',
        dirty_updated_at TEXT DEFAULT '',
        updated_at TEXT NOT NULL,
        FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
      )
    ''');
    await database.execute('''
      CREATE TABLE IF NOT EXISTS rag_books (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        author TEXT DEFAULT '',
        file_name TEXT NOT NULL,
        total_chunks INTEGER DEFAULT 0,
        total_chars INTEGER DEFAULT 0,
        deep_analyzed_chunks INTEGER DEFAULT 0,
        book_report TEXT DEFAULT '',
        created_at TEXT NOT NULL
      )
    ''');
    await database.execute('''
      CREATE TABLE IF NOT EXISTS rag_chunks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        book_id INTEGER NOT NULL,
        chapter_title TEXT DEFAULT '',
        chunk_index INTEGER NOT NULL,
        content TEXT NOT NULL,
        summary TEXT DEFAULT '',
        tags TEXT DEFAULT '[]',
        dimensions_json TEXT DEFAULT '{}',
        char_count INTEGER DEFAULT 0,
        FOREIGN KEY (book_id) REFERENCES rag_books(id) ON DELETE CASCADE
      )
    ''');
    await _ensureDiscoveryTables(database);
  }

  static Future<void> _ensureDiscoveryTables(Database database) async {
    final batch = database.batch();
    batch.execute('''
      CREATE TABLE IF NOT EXISTS book_deconstruct_reports (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        book_key TEXT UNIQUE NOT NULL,
        platform TEXT DEFAULT 'custom',
        book_id TEXT DEFAULT '',
        book_url TEXT DEFAULT '',
        title TEXT NOT NULL,
        author TEXT DEFAULT '',
        category TEXT DEFAULT '',
        cover_url TEXT DEFAULT '',
        synopsis TEXT DEFAULT '',
        stats_text TEXT DEFAULT '',
        tags_json TEXT DEFAULT '[]',
        chapters_analyzed INTEGER DEFAULT 0,
        source_mode TEXT DEFAULT '',
        report_json TEXT DEFAULT '',
        status TEXT DEFAULT 'done',
        updated_at TEXT NOT NULL
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS trend_wind_reports (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        platform TEXT DEFAULT 'custom',
        category_name TEXT DEFAULT '',
        book_count INTEGER DEFAULT 0,
        deconstructed_count INTEGER DEFAULT 0,
        report_md TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS rank_lists (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        source_name TEXT NOT NULL,
        source_url TEXT DEFAULT '',
        platform TEXT DEFAULT 'custom',
        item_count INTEGER DEFAULT 0,
        created_at TEXT NOT NULL
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS rank_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        list_id INTEGER NOT NULL,
        rank_num INTEGER DEFAULT 1,
        title TEXT NOT NULL,
        author TEXT DEFAULT '',
        category TEXT DEFAULT '',
        synopsis TEXT DEFAULT '',
        book_id TEXT DEFAULT '',
        book_url TEXT DEFAULT '',
        cover_url TEXT DEFAULT '',
        stats_text TEXT DEFAULT '',
        detail_json TEXT DEFAULT '',
        platform TEXT DEFAULT 'custom',
        FOREIGN KEY (list_id) REFERENCES rank_lists(id) ON DELETE CASCADE
      )
    ''');
    batch.execute(
      'CREATE INDEX IF NOT EXISTS idx_rank_items_list ON rank_items(list_id, rank_num)',
    );
    batch.execute('''
      CREATE TABLE IF NOT EXISTS fanqie_book_plain_cache (
        book_id TEXT PRIMARY KEY,
        title TEXT DEFAULT '',
        author TEXT DEFAULT '',
        category TEXT DEFAULT '',
        synopsis TEXT DEFAULT '',
        cover_url TEXT DEFAULT '',
        detail_json TEXT DEFAULT '{}',
        updated_at TEXT NOT NULL
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS sync_tombstones (
        entity_type TEXT NOT NULL,
        entity_key TEXT NOT NULL,
        deleted_at TEXT NOT NULL,
        PRIMARY KEY (entity_type, entity_key)
      )
    ''');
    batch.execute(
      'CREATE INDEX IF NOT EXISTS idx_sync_tombstones_deleted ON sync_tombstones(deleted_at DESC)',
    );
    batch.execute('''
      CREATE TABLE IF NOT EXISTS ai_generation_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        record_uid TEXT UNIQUE NOT NULL,
        project_id INTEGER DEFAULT 0,
        project_title TEXT DEFAULT '',
        chapter_id INTEGER DEFAULT 0,
        chapter_num INTEGER DEFAULT 0,
        kind TEXT NOT NULL,
        title TEXT DEFAULT '',
        content TEXT NOT NULL,
        meta_json TEXT DEFAULT '{}',
        created_at TEXT NOT NULL
      )
    ''');
    batch.execute(
      'CREATE INDEX IF NOT EXISTS idx_ai_gen_hist_lookup ON ai_generation_history(kind, project_id, chapter_id, id DESC)',
    );
    batch.execute('''
      CREATE TABLE IF NOT EXISTS cloud_sync_cache (
        scope_key TEXT NOT NULL,
        object_key TEXT NOT NULL,
        etag TEXT DEFAULT '',
        payload_sha256 TEXT DEFAULT '',
        compressed_size INTEGER DEFAULT 0,
        snapshot_blob BLOB,
        updated_at TEXT NOT NULL,
        PRIMARY KEY (scope_key, object_key)
      )
    ''');
    await batch.commit(noResult: true);
    for (final ddl in const [
      "ALTER TABLE book_deconstruct_reports ADD COLUMN cover_url TEXT DEFAULT ''",
      "ALTER TABLE book_deconstruct_reports ADD COLUMN synopsis TEXT DEFAULT ''",
      "ALTER TABLE rank_items ADD COLUMN detail_json TEXT DEFAULT ''",
      "ALTER TABLE cloud_sync_cache ADD COLUMN snapshot_blob BLOB",
    ]) {
      try {
        await database.execute(ddl);
      } catch (_) {}
    }
  }

  // ---------------- Settings ----------------
  Future<AppSettings> getSettings() async {
    final database = await db;
    final rows = await database.query('settings');
    final map = <String, String>{};
    for (final r in rows) {
      map[r['key'] as String] = r['value'] as String;
    }
    return AppSettings.fromMap(map);
  }

  Future<void> saveSettings(AppSettings settings) async {
    final database = await db;
    final batch = database.batch();
    settings.toSettingsMap().forEach((k, v) {
      batch.insert(
        'settings',
        {'key': k, 'value': v},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
    await batch.commit(noResult: true);
  }

  Future<String?> getSettingValue(String key) async {
    final database = await db;
    final rows = await database.query('settings', where: 'key = ?', whereArgs: [key], limit: 1);
    if (rows.isEmpty) { return null; }
    return rows.first['value']?.toString();
  }

  Future<void> _ensureCloudSyncCacheTable(Database database) async {
    await database.execute("CREATE TABLE IF NOT EXISTS cloud_sync_cache (scope_key TEXT NOT NULL, object_key TEXT NOT NULL, etag TEXT DEFAULT '', payload_sha256 TEXT DEFAULT '', compressed_size INTEGER DEFAULT 0, snapshot_blob BLOB, updated_at TEXT NOT NULL, PRIMARY KEY (scope_key, object_key))");
    try { await database.execute("ALTER TABLE cloud_sync_cache ADD COLUMN snapshot_blob BLOB"); } catch (_) {}
  }

  Future<Map<String, dynamic>?> getCloudSyncCache(String scopeKey, String objectKey) async {
    final database = await db;
    await _ensureCloudSyncCacheTable(database);
    final rows = await database.query('cloud_sync_cache', where: 'scope_key = ? AND object_key = ?', whereArgs: [scopeKey, objectKey], limit: 1);
    return rows.isEmpty ? null : Map<String, dynamic>.from(rows.first);
  }

  Future<void> upsertCloudSyncCache(String scopeKey, String objectKey, {String? etag, String? payloadSha256, int? compressedSize, List<int>? snapshotBlob}) async {
    final database = await db;
    await _ensureCloudSyncCacheTable(database);
    final ex = await getCloudSyncCache(scopeKey, objectKey);
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final effBlob = snapshotBlob != null ? Uint8List.fromList(snapshotBlob) : ex?['snapshot_blob'];
    await database.insert('cloud_sync_cache', {'scope_key': scopeKey, 'object_key': objectKey, 'etag': etag ?? (ex?['etag'] ?? '').toString(), 'payload_sha256': payloadSha256 ?? (ex?['payload_sha256'] ?? '').toString(), 'compressed_size': compressedSize ?? ((ex?['compressed_size'] as num?)?.toInt() ?? 0), 'snapshot_blob': effBlob, 'updated_at': now}, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  Future<bool> hasRagBookTitle(String title) async {
    final database = await db;
    final rows = await database.query('rag_books', columns: ['id'], where: 'title = ?', whereArgs: [title], limit: 1);
    return rows.isNotEmpty;
  }

  Future<void> setSettingValue(String key, String value) async {
    final database = await db;
    await database.insert(
      'settings',
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // ---------------- Sync Deletion Tombstones (Cross-Device Cloud Delete) ----------------
  static const int _tombstoneRetentionDays = 90;

  static String normSyncTs(Object? raw) {
    final s = (raw ?? '').toString().trim();
    if (s.length >= 19 && s[4] == '-' && s[7] == '-') {
      return s.substring(0, 19).replaceFirst(' ', 'T');
    }
    return s;
  }

  static bool isSyncTsNewerOrEqual(Object? incomingTs, Object? localTs) {
    final inc = normSyncTs(incomingTs);
    final loc = normSyncTs(localTs);
    if (loc.isEmpty) return true;
    if (inc.isEmpty) return false;
    return inc.compareTo(loc) >= 0;
  }

  static bool isTombstoned(
    Map<(String, String), String> tombMap,
    String entityType,
    String entityKey,
    Object? itemTs,
  ) {
    final delTs = tombMap[(entityType, entityKey)];
    if (delTs == null || delTs.isEmpty) return false;
    final it = normSyncTs(itemTs);
    if (it.isEmpty) return true;
    return delTs.compareTo(it) >= 0;
  }

  Future<void> recordSyncTombstone(String entityType, String entityKey, {String? deletedAt}) async {
    final et = entityType.trim();
    final ek = entityKey.trim();
    if (et.isEmpty || ek.isEmpty) return;
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final ts = normSyncTs(deletedAt).isNotEmpty
        ? normSyncTs(deletedAt)
        : DateTime.now().toIso8601String().substring(0, 19);
    await database.rawInsert(
      '''
      INSERT INTO sync_tombstones (entity_type, entity_key, deleted_at)
      VALUES (?, ?, ?)
      ON CONFLICT(entity_type, entity_key) DO UPDATE SET
        deleted_at = CASE WHEN excluded.deleted_at > sync_tombstones.deleted_at
                          THEN excluded.deleted_at ELSE sync_tombstones.deleted_at END
      ''',
      [et, ek, ts],
    );
  }

  Future<void> clearSyncTombstone(String entityType, String entityKey) async {
    final et = entityType.trim();
    final ek = entityKey.trim();
    if (et.isEmpty || ek.isEmpty) return;
    try {
      final database = await db;
      await _ensureDiscoveryTablesOnce(database);
      await database.delete(
        'sync_tombstones',
        where: 'entity_type = ? AND entity_key = ?',
        whereArgs: [et, ek],
      );
    } catch (_) {}
  }

  Future<List<Map<String, String>>> loadSyncTombstones({List<String>? entityTypes}) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final cutoff = DateTime.now()
        .subtract(const Duration(days: _tombstoneRetentionDays))
        .toIso8601String()
        .substring(0, 19);
    try {
      await database.delete('sync_tombstones', where: 'deleted_at < ?', whereArgs: [cutoff]);
    } catch (_) {}
    List<Map<String, Object?>> rows;
    if (entityTypes != null && entityTypes.isNotEmpty) {
      final clean = entityTypes.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
      if (clean.isEmpty) return const [];
      final ph = List.filled(clean.length, '?').join(',');
      rows = await database.rawQuery(
        'SELECT entity_type, entity_key, deleted_at FROM sync_tombstones WHERE entity_type IN ($ph) ORDER BY deleted_at DESC LIMIT 5000',
        clean,
      );
    } else {
      rows = await database.rawQuery(
        'SELECT entity_type, entity_key, deleted_at FROM sync_tombstones ORDER BY deleted_at DESC LIMIT 5000',
      );
    }
    return rows
        .map((r) => {
              'entity_type': (r['entity_type'] ?? '').toString(),
              'entity_key': (r['entity_key'] ?? '').toString(),
              'deleted_at': (r['deleted_at'] ?? '').toString(),
            })
        .toList();
  }

  Future<Map<(String, String), String>> mergeIncomingTombstones(
    dynamic rawTombstones, {
    bool respectLocalTombstones = true,
    List<String>? entityTypes,
  }) async {
    final allowed = entityTypes?.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    final incomingMap = <(String, String), String>{};
    if (rawTombstones is List) {
      for (final item in rawTombstones) {
        if (item is! Map) continue;
        final et = (item['entity_type'] ?? '').toString().trim();
        final ek = (item['entity_key'] ?? '').toString().trim();
        final dt = normSyncTs(item['deleted_at']);
        if (et.isEmpty || ek.isEmpty || dt.isEmpty) continue;
        if (allowed != null && !allowed.contains(et)) continue;
        await recordSyncTombstone(et, ek, deletedAt: dt);
        final prev = incomingMap[(et, ek)] ?? '';
        if (dt.compareTo(prev) > 0) incomingMap[(et, ek)] = dt;
      }
    }
    if (!respectLocalTombstones) return incomingMap;
    final effMap = <(String, String), String>{...incomingMap};
    final local = await loadSyncTombstones(entityTypes: entityTypes);
    for (final t in local) {
      final k = (t['entity_type'] ?? '', t['entity_key'] ?? '');
      final dt = normSyncTs(t['deleted_at']);
      if (dt.compareTo(effMap[k] ?? '') > 0) effMap[k] = dt;
    }
    return effMap;
  }

  Future<int> applyCoreTombstonesToLocalDb(Map<(String, String), String> tombMap) async {
    if (tombMap.isEmpty) return 0;
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    int deleted = 0;
    for (final entry in tombMap.entries) {
      final et = entry.key.$1;
      final ek = entry.key.$2;
      final delTs = entry.value;
      if (delTs.isEmpty) continue;
      if (et == 'project') {
        final rows = await database.query('projects', columns: ['id', 'updated_at'], where: 'title = ?', whereArgs: [ek]);
        for (final r in rows) {
          if (isSyncTsNewerOrEqual(delTs, r['updated_at'])) {
            await database.delete('projects', where: 'id = ?', whereArgs: [r['id']]);
            deleted++;
          }
        }
      } else if (et == 'chapter') {
        final sep = ek.lastIndexOf('::');
        if (sep <= 0) continue;
        final pTitle = ek.substring(0, sep);
        final chNum = int.tryParse(ek.substring(sep + 2));
        if (chNum == null) continue;
        final prows = await database.query('projects', columns: ['id'], where: 'title = ?', whereArgs: [pTitle]);
        for (final pr in prows) {
          final crows = await database.query(
            'chapters',
            columns: ['id', 'updated_at'],
            where: 'project_id = ? AND chapter_num = ?',
            whereArgs: [pr['id'], chNum],
          );
          for (final cr in crows) {
            if (isSyncTsNewerOrEqual(delTs, cr['updated_at'])) {
              await database.delete('chapters', where: 'id = ?', whereArgs: [cr['id']]);
              deleted++;
            }
          }
        }
      } else if (et == 'book_report') {
        final rows = await database.query(
          'book_deconstruct_reports',
          columns: ['id', 'updated_at'],
          where: 'book_key = ?',
          whereArgs: [ek],
        );
        for (final r in rows) {
          if (isSyncTsNewerOrEqual(delTs, r['updated_at'])) {
            await database.delete('book_deconstruct_reports', where: 'id = ?', whereArgs: [r['id']]);
            deleted++;
          }
        }
      } else if (et == 'wind_report') {
        final sep = ek.lastIndexOf('||');
        final rows = sep > 0
            ? await database.query(
                'trend_wind_reports',
                columns: ['id', 'updated_at', 'created_at'],
                where: 'title = ? AND created_at = ?',
                whereArgs: [ek.substring(0, sep), ek.substring(sep + 2)],
              )
            : await database.query(
                'trend_wind_reports',
                columns: ['id', 'updated_at', 'created_at'],
                where: 'title = ?',
                whereArgs: [ek],
              );
        for (final r in rows) {
          if (isSyncTsNewerOrEqual(delTs, r['updated_at'] ?? r['created_at'])) {
            await database.delete('trend_wind_reports', where: 'id = ?', whereArgs: [r['id']]);
            deleted++;
          }
        }
      } else if (et == 'rank_list') {
        final sep = ek.indexOf('||');
        final rows = sep > 0
            ? await database.query(
                'rank_lists',
                columns: ['id', 'created_at'],
                where: 'platform = ? AND source_name = ?',
                whereArgs: [ek.substring(0, sep), ek.substring(sep + 2)],
              )
            : await database.query(
                'rank_lists',
                columns: ['id', 'created_at'],
                where: 'source_name = ?',
                whereArgs: [ek],
              );
        for (final r in rows) {
          if (isSyncTsNewerOrEqual(delTs, r['created_at'])) {
            await database.delete('rank_items', where: 'list_id = ?', whereArgs: [r['id']]);
            await database.delete('rank_lists', where: 'id = ?', whereArgs: [r['id']]);
            deleted++;
          }
        }
      } else if (et == 'trope_formula') {
        try {
          final rows = await database.query('trope_formulas', columns: ['id', 'created_at'], where: 'title = ?', whereArgs: [ek]);
          for (final r in rows) {
            if (isSyncTsNewerOrEqual(delTs, r['created_at'])) {
              await database.delete('trope_formulas', where: 'id = ?', whereArgs: [r['id']]);
              deleted++;
            }
          }
        } catch (_) {}
      } else if (et == 'competitor_watch') {
        try {
          final rows = await database.query('competitor_watchlist', columns: ['id', 'updated_at'], where: 'book_key = ?', whereArgs: [ek]);
          for (final r in rows) {
            if (isSyncTsNewerOrEqual(delTs, r['updated_at'])) {
              await database.delete('competitor_watchlist', where: 'id = ?', whereArgs: [r['id']]);
              deleted++;
            }
          }
        } catch (_) {}
      } else if (et == 'ai_history') {
        try {
          final rows = await database.query('ai_generation_history', columns: ['id', 'created_at'], where: 'record_uid = ?', whereArgs: [ek]);
          for (final r in rows) {
            if (isSyncTsNewerOrEqual(delTs, r['created_at'])) {
              await database.delete('ai_generation_history', where: 'id = ?', whereArgs: [r['id']]);
              deleted++;
            }
          }
        } catch (_) {}
      }
    }
    return deleted;
  }

  Future<int> applyRagTombstonesToLocalDb(Map<(String, String), String> tombMap) async {
    if (tombMap.isEmpty) return 0;
    final database = await db;
    int deleted = 0;
    for (final entry in tombMap.entries) {
      if (entry.key.$1 != 'rag_book' || entry.value.isEmpty) continue;
      final rows = await database.query('rag_books', columns: ['id', 'created_at'], where: 'title = ?', whereArgs: [entry.key.$2]);
      for (final r in rows) {
        if (isSyncTsNewerOrEqual(entry.value, r['created_at'])) {
          await database.delete('rag_books', where: 'id = ?', whereArgs: [r['id']]);
          deleted++;
        }
      }
    }
    return deleted;
  }

  // ---------------- Projects ----------------
  Future<List<NovelProject>> listProjects() async {
    final database = await db;
    final rows = await database.query('projects', orderBy: 'updated_at DESC');
    return rows.map(NovelProject.fromDbMap).toList();
  }

  Future<NovelProject?> getProject(int id) async {
    final database = await db;
    final rows = await database.query('projects', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return NovelProject.fromDbMap(rows.first);
  }

  Future<NovelProject> createProject(NovelProject project) async {
    final database = await db;
    final id = await database.insert('projects', project.toDbMap());
    await clearSyncTombstone('project', project.title);
    return project.copyWith(id: id);
  }

  Future<void> updateProject(NovelProject project) async {
    if (project.id == null) return;
    final database = await db;
    final oldRows = await database.query('projects', columns: ['title'], where: 'id = ?', whereArgs: [project.id], limit: 1);
    final oldTitle = oldRows.isNotEmpty ? (oldRows.first['title'] ?? '').toString().trim() : '';
    final newTitle = project.title.trim();
    List<int> chNums = const [];
    if (oldTitle.isNotEmpty && newTitle.isNotEmpty && oldTitle != newTitle) {
      final chRows = await database.query('chapters', columns: ['chapter_num'], where: 'project_id = ?', whereArgs: [project.id]);
      chNums = chRows.map((r) => (r['chapter_num'] as num?)?.toInt()).whereType<int>().toList();
    }
    await database.update(
      'projects',
      project.toDbMap(),
      where: 'id = ?',
      whereArgs: [project.id],
    );
    if (oldTitle.isNotEmpty && newTitle.isNotEmpty && oldTitle != newTitle) {
      await recordSyncTombstone('project', oldTitle);
      await clearSyncTombstone('project', newTitle);
      for (final cn in chNums) {
        await recordSyncTombstone('chapter', '$oldTitle::$cn');
        await clearSyncTombstone('chapter', '$newTitle::$cn');
      }
    }
  }

  Future<void> deleteProject(int id) async {
    final database = await db;
    final rows = await database.query('projects', columns: ['title'], where: 'id = ?', whereArgs: [id], limit: 1);
    final chRows = await database.query('chapters', columns: ['chapter_num'], where: 'project_id = ?', whereArgs: [id]);
    await database.delete('projects', where: 'id = ?', whereArgs: [id]);
    if (rows.isNotEmpty) {
      final title = (rows.first['title'] ?? '').toString().trim();
      if (title.isNotEmpty) {
        await recordSyncTombstone('project', title);
        for (final cr in chRows) {
          final cn = (cr['chapter_num'] as num?)?.toInt();
          if (cn != null) {
            await recordSyncTombstone('chapter', '$title::$cn');
          }
        }
      }
    }
  }

  // ---------------- Chapters ----------------
  Future<List<Chapter>> listChapters(int projectId) async {
    final database = await db;
    final rows = await database.query(
      'chapters',
      where: 'project_id = ?',
      whereArgs: [projectId],
      orderBy: 'chapter_num ASC, id ASC',
    );
    return rows.map(Chapter.fromDbMap).toList();
  }

  Future<Chapter> createChapter(Chapter chapter) async {
    final database = await db;
    final wc = WebnovelEngine.countCleanChars(chapter.content);
    final hash = Chapter.computeContentHash(chapter.content);
    final withWc = chapter.copyWith(wordCount: wc, contentHash: hash);
    final id = await database.insert('chapters', withWc.toDbMap());
    final prows = await database.query('projects', columns: ['title'], where: 'id = ?', whereArgs: [chapter.projectId], limit: 1);
    if (prows.isNotEmpty) {
      final pTitle = (prows.first['title'] ?? '').toString().trim();
      if (pTitle.isNotEmpty) {
        await clearSyncTombstone('chapter', '$pTitle::${chapter.chapterNum}');
      }
    }
    return withWc.copyWith(id: id);
  }

  Future<void> updateChapter(Chapter chapter) async {
    if (chapter.id == null) return;
    final database = await db;
    final wc = WebnovelEngine.countCleanChars(chapter.content);
    final hash = Chapter.computeContentHash(chapter.content);
    await database.update(
      'chapters',
      chapter.copyWith(wordCount: wc, contentHash: hash).toDbMap(),
      where: 'id = ?',
      whereArgs: [chapter.id],
    );
  }

  Future<void> deleteChapter(int id) async {
    final database = await db;
    final rows = await database.rawQuery(
      'SELECT c.chapter_num, p.title AS project_title FROM chapters c JOIN projects p ON p.id = c.project_id WHERE c.id = ? LIMIT 1',
      [id],
    );
    await database.delete('chapters', where: 'id = ?', whereArgs: [id]);
    if (rows.isNotEmpty) {
      final pTitle = (rows.first['project_title'] ?? '').toString().trim();
      final cNum = (rows.first['chapter_num'] as num?)?.toInt();
      if (pTitle.isNotEmpty && cNum != null) {
        await recordSyncTombstone('chapter', '$pTitle::$cNum');
      }
    }
  }

  // ---------------- Volume Memories (L2 Rolling Memory) ----------------
  Future<List<VolumeMemory>> listVolumeMemories(int projectId) async {
    final database = await db;
    final rows = await database.query(
      'volume_memories',
      where: 'project_id = ?',
      whereArgs: [projectId],
      orderBy: 'chapter_start ASC, id ASC',
    );
    return rows.map(VolumeMemory.fromDbMap).toList();
  }

  Future<void> replaceVolumeMemories(int projectId, List<VolumeMemory> memories) async {
    final database = await db;
    await database.delete('volume_memories', where: 'project_id = ?', whereArgs: [projectId]);
    if (memories.isEmpty) return;
    final batch = database.batch();
    for (final vm in memories) {
      batch.insert('volume_memories', {
        'project_id': projectId,
        'volume_index': vm.volumeIndex,
        'chapter_start': vm.chapterStart,
        'chapter_end': vm.chapterEnd,
        'summary': vm.summary,
        'open_foreshadows': vm.openForeshadows,
        'updated_at': vm.updatedAt,
      });
    }
    await batch.commit(noResult: true);
  }

  // ---------------- RAG Books & Chunks ----------------
  Future<List<RagBook>> listRagBooks() async {
    final database = await db;
    final rows = await database.query('rag_books', orderBy: 'created_at DESC');
    return rows.map(RagBook.fromDbMap).toList();
  }

  Future<RagBook> importRagBook({
    required String title,
    required String author,
    required String fileName,
    required String rawText,
  }) async {
    final database = await db;
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final chunks = WebnovelEngine.chunkNovelText(rawText);
    final totalChars = WebnovelEngine.countCleanChars(rawText);

    final bookId = await database.insert('rag_books', {
      'title': title,
      'author': author,
      'file_name': fileName,
      'total_chunks': chunks.length,
      'total_chars': totalChars,
      'created_at': now,
    });

    final batch = database.batch();
    for (int i = 0; i < chunks.length; i++) {
      final c = chunks[i];
      batch.insert('rag_chunks', {
        'book_id': bookId,
        'chapter_title': c.chapterTitle,
        'chunk_index': i,
        'content': c.content,
        'summary': c.summary,
        'tags': jsonEncode(c.tags),
        'dimensions_json': jsonEncode(c.dimensions),
        'char_count': WebnovelEngine.countCleanChars(c.content),
      });
    }
    await batch.commit(noResult: true);
    await clearSyncTombstone('rag_book', title);

    return RagBook(
      id: bookId,
      title: title,
      author: author,
      fileName: fileName,
      totalChunks: chunks.length,
      totalChars: totalChars,
      createdAt: now,
    );
  }

  Future<void> deleteRagBook(int bookId) async {
    final database = await db;
    final rows = await database.query('rag_books', columns: ['title'], where: 'id = ?', whereArgs: [bookId], limit: 1);
    await database.delete('rag_books', where: 'id = ?', whereArgs: [bookId]);
    if (rows.isNotEmpty) {
      final title = (rows.first['title'] ?? '').toString().trim();
      if (title.isNotEmpty) {
        await recordSyncTombstone('rag_book', title);
      }
    }
  }

  Future<List<RagChunk>> listBookChunks(int bookId, {int limit = 60}) async {
    final database = await db;
    final rows = await database.rawQuery(
      '''
      SELECT c.*, b.title AS book_title
      FROM rag_chunks c
      JOIN rag_books b ON c.book_id = b.id
      WHERE c.book_id = ?
      ORDER BY c.chunk_index ASC
      LIMIT ?
      ''',
      [bookId, limit],
    );
    return rows.map(_mapChunk).toList();
  }

  Future<List<RagChunk>> getRagChunksByIds(List<int> ids) async {
    final cleanIds = ids.where((e) => e > 0).take(10).toList();
    if (cleanIds.isEmpty) return const [];
    final database = await db;
    final placeholders = List.filled(cleanIds.length, '?').join(',');
    final rows = await database.rawQuery(
      '''
      SELECT c.*, b.title AS book_title
      FROM rag_chunks c
      JOIN rag_books b ON c.book_id = b.id
      WHERE c.id IN ($placeholders)
      ''',
      cleanIds,
    );
    return rows.map(_mapChunk).toList();
  }

  Future<List<RagChunk>> searchRagChunks(String query, {int? bookId, String? dimension, int topK = 12}) async {
    final database = await db;
    final terms = WebnovelEngine.extractSearchTerms(query);
    final whereParts = <String>[];
    final args = <Object?>[];

    if (bookId != null) {
      whereParts.add('c.book_id = ?');
      args.add(bookId);
    }

    if (terms.isNotEmpty) {
      final orParts = <String>[];
      for (final t in terms.take(8)) {
        orParts.add('(c.content LIKE ? OR c.chapter_title LIKE ? OR c.tags LIKE ? OR c.dimensions_json LIKE ?)');
        final pat = '%$t%';
        args.addAll([pat, pat, pat, pat]);
      }
      whereParts.add('(${orParts.join(' OR ')})');
    }

    final whereClause = whereParts.isEmpty ? '' : 'WHERE ${whereParts.join(' AND ')}';
    final rows = await database.rawQuery(
      '''
      SELECT c.*, b.title AS book_title
      FROM rag_chunks c
      JOIN rag_books b ON c.book_id = b.id
      $whereClause
      LIMIT 80
      ''',
      args,
    );

    final mapped = rows.map((r) {
      final ch = _mapChunk(r);
      final score = WebnovelEngine.scoreChunk(query, terms, ch, dimension: dimension);
      return RagChunk(
        id: ch.id,
        bookId: ch.bookId,
        bookTitle: ch.bookTitle,
        chapterTitle: ch.chapterTitle,
        chunkIndex: ch.chunkIndex,
        content: ch.content,
        summary: ch.summary,
        tags: ch.tags,
        dimensions: ch.dimensions,
        charCount: ch.charCount,
        score: score,
      );
    }).toList();

    mapped.sort((a, b) => b.score.compareTo(a.score));
    return mapped.take(topK).toList();
  }

  Future<List<RagChunk>> listPendingAnalyzeChunks(int bookId, {int limit = 20}) async {
    final database = await db;
    final rows = await database.rawQuery(
      '''
      SELECT c.*, b.title AS book_title
      FROM rag_chunks c
      JOIN rag_books b ON c.book_id = b.id
      WHERE c.book_id = ? AND (c.dimensions_json IS NULL OR c.dimensions_json = '{}' OR c.dimensions_json = '')
      ORDER BY c.chunk_index ASC
      LIMIT ?
      ''',
      [bookId, limit],
    );
    return rows.map(_mapChunk).toList();
  }

  Future<void> updateChunkAnalysis({
    required int chunkId,
    required int bookId,
    required String summary,
    required List<String> tags,
    required Map<String, String> dimensions,
  }) async {
    final database = await db;
    await database.update(
      'rag_chunks',
      {
        'summary': summary,
        'tags': jsonEncode(tags),
        'dimensions_json': jsonEncode(dimensions),
      },
      where: 'id = ?',
      whereArgs: [chunkId],
    );
    await database.rawUpdate(
      "UPDATE rag_books SET deep_analyzed_chunks = (SELECT COUNT(*) FROM rag_chunks WHERE book_id = ? AND dimensions_json != '{}') WHERE id = ?",
      [bookId, bookId],
    );
  }

  Future<void> updateBookReport(int bookId, String reportJson) async {
    final database = await db;
    await database.update(
      'rag_books',
      {'book_report': reportJson},
      where: 'id = ?',
      whereArgs: [bookId],
    );
  }

  Future<Map<String, dynamic>> exportRagBookJson(int bookId) async {
    final database = await db;
    final bRows = await database.query('rag_books', where: 'id = ?', whereArgs: [bookId]);
    if (bRows.isEmpty) throw Exception('参考书不存在');
    final book = bRows.first;
    final chunks = await database.query(
      'rag_chunks',
      where: 'book_id = ?',
      whereArgs: [bookId],
      orderBy: 'chunk_index ASC',
    );
    return {
      'book': {
        'title': book['title'],
        'author': book['author'],
        'file_name': book['file_name'],
        'total_chunks': book['total_chunks'],
        'total_chars': book['total_chars'],
        'deep_analyzed_chunks': book['deep_analyzed_chunks'],
        'book_report': book['book_report'],
        'created_at': book['created_at'],
      },
      'chunks': chunks
          .map((c) => {
                'chapter_title': c['chapter_title'],
                'chunk_index': c['chunk_index'],
                'content': c['content'],
                'summary': c['summary'],
                'tags': c['tags'],
                'dimensions_json': c['dimensions_json'],
                'char_count': c['char_count'],
              })
          .toList(),
    };
  }

  Future<int> importRagPayloadJson(
    Map<String, dynamic> payload, {
    bool respectLocalTombstones = true,
  }) async {
    final database = await db;
    final tombMap = await mergeIncomingTombstones(
      payload['tombstones'],
      respectLocalTombstones: respectLocalTombstones,
      entityTypes: const ['rag_book'],
    );
    await applyRagTombstonesToLocalDb(tombMap);
    // Support desktop/web Schema v2/v3 (`rag_books`), legacy (`books`), and single-book payloads
    final List entries = payload['rag_books'] is List
        ? (payload['rag_books'] as List)
        : payload['books'] is List
            ? (payload['books'] as List)
            : [payload];
    int count = 0;
    final now = DateTime.now().toIso8601String().substring(0, 19);

    for (final rawEntry in entries) {
      if (rawEntry is! Map) continue;
      final b = (rawEntry['book'] is Map ? rawEntry['book'] : rawEntry) as Map;
      final chunks = (rawEntry['chunks'] as List?) ?? [];
      final title = (b['title'] ?? '导入参考书').toString().trim();
      if (title.isEmpty) continue;
      if (isTombstoned(tombMap, 'rag_book', title, b['created_at'])) continue;
      if (!respectLocalTombstones || tombMap.containsKey(('rag_book', title))) {
        await clearSyncTombstone('rag_book', title);
      }

      final existing = await database.query('rag_books', where: 'title = ?', whereArgs: [title]);
      if (existing.isNotEmpty) {
        await database.delete('rag_books', where: 'id = ?', whereArgs: [existing.first['id']]);
      }

      int totalChars = (b['total_chars'] as num?)?.toInt() ?? 0;
      if (totalChars <= 0 && chunks.isNotEmpty) {
        for (final c in chunks) {
          if (c is Map) {
            totalChars += (c['char_count'] as num?)?.toInt() ??
                WebnovelEngine.countCleanChars((c['content'] ?? '').toString());
          }
        }
      }

      final bookId = await database.insert('rag_books', {
        'title': title,
        'author': (b['author'] ?? '').toString(),
        'file_name': (b['file_name'] ?? '$title.json').toString(),
        'total_chunks': chunks.length,
        'total_chars': totalChars,
        'deep_analyzed_chunks': (b['deep_analyzed_chunks'] as num?)?.toInt() ?? 0,
        'book_report': (b['book_report'] ?? '').toString(),
        'created_at': (b['created_at'] ?? now).toString(),
      });

      final batch = database.batch();
      for (int i = 0; i < chunks.length; i++) {
        final c = chunks[i];
        if (c is! Map) continue;
        final rawTags = c['tags'];
        final tagsStr = rawTags is List ? jsonEncode(rawTags) : (rawTags ?? '[]').toString();
        final rawDims = c['dimensions_json'] ?? c['dimensions'];
        final dimsStr = rawDims is Map ? jsonEncode(rawDims) : (rawDims ?? '{}').toString();
        final content = (c['content'] ?? '').toString();

        batch.insert('rag_chunks', {
          'book_id': bookId,
          'chapter_title': (c['chapter_title'] ?? '').toString(),
          'chunk_index': (c['chunk_index'] as num?)?.toInt() ?? i,
          'content': content,
          'summary': (c['summary'] ?? '').toString(),
          'tags': tagsStr,
          'dimensions_json': dimsStr,
          'char_count': (c['char_count'] as num?)?.toInt() ?? WebnovelEngine.countCleanChars(content),
        });
      }
      await batch.commit(noResult: true);
      count++;
    }
    return count;
  }

  RagChunk _mapChunk(Map<String, Object?> r) {
    List<String> tags = [];
    try {
      tags = (jsonDecode((r['tags'] as String?) ?? '[]') as List).map((e) => e.toString()).toList();
    } catch (_) {}
    Map<String, String> dims = {};
    try {
      final raw = jsonDecode((r['dimensions_json'] as String?) ?? '{}');
      if (raw is Map) {
        dims = raw.map((k, v) => MapEntry(k.toString(), v.toString()));
      }
    } catch (_) {}
    return RagChunk(
      id: r['id'] as int?,
      bookId: (r['book_id'] as int?) ?? 0,
      bookTitle: (r['book_title'] as String?) ?? '',
      chapterTitle: (r['chapter_title'] as String?) ?? '',
      chunkIndex: (r['chunk_index'] as int?) ?? 0,
      content: (r['content'] as String?) ?? '',
      summary: (r['summary'] as String?) ?? '',
      tags: tags,
      dimensions: dims,
      charCount: (r['char_count'] as int?) ?? 0,
    );
  }

  /// Export full local business database as portable Schema v3 JSON (excluding `settings` for cross-device safety).
  Future<Map<String, dynamic>> exportFullBackupJson() async {
    final projects = await listProjects();
    final books = await listRagBooks();

    final projectEntries = <Map<String, dynamic>>[];
    for (final proj in projects) {
      final chapters = await listChapters(proj.id!);
      final volMemories = await listVolumeMemories(proj.id!);
      projectEntries.add({
        'project': proj.toDbMap(),
        'chapters': chapters.map((c) => c.toDbMap()).toList(),
        'volume_memories': volMemories.map((v) => v.toDbMap()).toList(),
      });
    }

    final ragEntries = <Map<String, dynamic>>[];
    for (final b in books) {
      if (b.id != null) {
        ragEntries.add(await exportRagBookJson(b.id!));
      }
    }
    final aiHistory = await listAiHistory(limit: 500);

    return {
      'app': 'moshu_writer_full_data',
      'schema_version': 4,
      'exported_at': DateTime.now().toIso8601String(),
      'projects': projectEntries,
      'rag_books': ragEntries,
      'ai_generation_history': aiHistory,
    };
  }

  /// Import desktop/web/mobile full backup (`.json.gz` or `.json`) without touching local `settings`.
  Future<Map<String, int>> importFullBackupBytes(List<int> rawBytes) async {
    if (rawBytes.isEmpty) throw Exception('备份文件为空');
    final bundle = SyncCodec.unpack(rawBytes);
    if (bundle['projects'] is! List) {
      throw Exception('备份文件格式无效：缺少 projects 字段');
    }

    final localProjects = await listProjects();
    final localByTitle = {for (final p in localProjects) p.title: p};
    int projectsCount = 0;
    int chaptersCount = 0;
    final now = DateTime.now().toIso8601String().substring(0, 19);

    for (final raw in bundle['projects'] as List) {
      if (raw is! Map) continue;
      final pMap = raw['project'];
      if (pMap is! Map) continue;
      final title = (pMap['title'] ?? '').toString().trim();
      if (title.isEmpty) continue;

      final existing = localByTitle[title];
      int localPid;
      if (existing == null) {
        final created = await createProject(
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
            updatedAt: (pMap['updated_at'] ?? now).toString(),
          ),
        );
        localPid = created.id!;
      } else {
        await updateProject(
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
            updatedAt: now,
          ),
        );
        localPid = existing.id!;
      }
      await clearSyncTombstone('project', title);
      projectsCount++;

      final localChs = await listChapters(localPid);
      final localByNum = {for (final c in localChs) c.chapterNum: c};
      for (final rc in (raw['chapters'] as List?) ?? const []) {
        if (rc is! Map) continue;
        final cNum = (rc['chapter_num'] as num?)?.toInt() ?? 1;
        final exCh = localByNum[cNum];
        if (exCh == null) {
          final contentStr = (rc['content'] ?? '').toString();
          final rawHash = (rc['content_hash'] ?? '').toString().trim();
          await createChapter(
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
              isLocked: (rc['is_locked'] as num?)?.toInt() ?? 0,
              outlineLocked: (rc['outline_locked'] as num?)?.toInt() ?? 0,
              contentLocked: (rc['content_locked'] as num?)?.toInt() ?? 0,
              dirtyFlag: (rc['dirty_flag'] as num?)?.toInt() ?? 0,
              dirtyReason: (rc['dirty_reason'] ?? '').toString(),
              dirtySource: (rc['dirty_source'] ?? '').toString(),
              dirtyUpdatedAt: (rc['dirty_updated_at'] ?? '').toString(),
              updatedAt: now,
            ),
          );
        } else {
          final contentStr = (rc['content'] ?? exCh.content).toString();
          final rawHash = (rc['content_hash'] ?? '').toString().trim();
          await updateChapter(
            exCh.copyWith(
              title: (rc['title'] ?? exCh.title).toString(),
              outline: (rc['outline'] ?? exCh.outline).toString(),
              content: contentStr,
              summary: (rc['summary'] ?? exCh.summary).toString(),
              storyDay: (rc['story_day'] ?? exCh.storyDay).toString(),
              storyLocation: (rc['story_location'] ?? exCh.storyLocation).toString(),
              contentHash: rawHash.isNotEmpty ? rawHash : Chapter.computeContentHash(contentStr),
              isLocked: (rc['is_locked'] as num?)?.toInt() ?? exCh.isLocked,
              outlineLocked: (rc['outline_locked'] as num?)?.toInt() ?? exCh.outlineLocked,
              contentLocked: (rc['content_locked'] as num?)?.toInt() ?? exCh.contentLocked,
              dirtyFlag: (rc['dirty_flag'] as num?)?.toInt() ?? exCh.dirtyFlag,
              dirtyReason: (rc['dirty_reason'] ?? exCh.dirtyReason).toString(),
              dirtySource: (rc['dirty_source'] ?? exCh.dirtySource).toString(),
              dirtyUpdatedAt: (rc['dirty_updated_at'] ?? exCh.dirtyUpdatedAt).toString(),
              updatedAt: now,
            ),
          );
        }
        await clearSyncTombstone('chapter', '$title::$cNum');
        chaptersCount++;
      }

      final vmList = (raw['volume_memories'] as List?) ?? const [];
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
        await replaceVolumeMemories(localPid, parsedVms);
      }
    }

    int ragBooksCount = 0;
    if (bundle['rag_books'] is List && (bundle['rag_books'] as List).isNotEmpty) {
      ragBooksCount = await importRagPayloadJson(
        {'rag_books': bundle['rag_books']},
        respectLocalTombstones: false,
      );
    }

    int reportsCount = 0;
    if (bundle['book_deconstruct_reports'] is List && (bundle['book_deconstruct_reports'] as List).isNotEmpty) {
      final rawReps = bundle['book_deconstruct_reports'] as List;
      reportsCount = await upsertBookReportsFromCloud(rawReps);
      for (final rawRep in rawReps) {
        if (rawRep is! Map) continue;
        final bkey = (rawRep['book_key'] ?? '').toString().trim();
        if (bkey.isNotEmpty) await clearSyncTombstone('book_report', bkey);
      }
    }

    int windCount = 0;
    if (bundle['trend_wind_reports'] is List && (bundle['trend_wind_reports'] as List).isNotEmpty) {
      final rawWinds = bundle['trend_wind_reports'] as List;
      windCount = await upsertWindReportsFromCloud(rawWinds);
      for (final rawW in rawWinds) {
        if (rawW is! Map) continue;
        final wt = (rawW['title'] ?? '').toString().trim();
        final wc = (rawW['created_at'] ?? '').toString().trim();
        if (wt.isNotEmpty) {
          await clearSyncTombstone('wind_report', wt);
          if (wc.isNotEmpty) await clearSyncTombstone('wind_report', '$wt||$wc');
        }
      }
    }

    int aiHistoryCount = 0;
    if (bundle['ai_generation_history'] is List && (bundle['ai_generation_history'] as List).isNotEmpty) {
      final rawAiHist = bundle['ai_generation_history'] as List;
      aiHistoryCount = await upsertAiHistoryFromCloud(rawAiHist, tombMap: const {});
      for (final rawAh in rawAiHist) {
        if (rawAh is! Map) continue;
        final ruid = (rawAh['record_uid'] ?? '').toString().trim();
        if (ruid.isNotEmpty) await clearSyncTombstone('ai_history', ruid);
      }
    }

    return {
      'projects_count': projectsCount,
      'chapters_count': chaptersCount,
      'rag_books_count': ragBooksCount,
      'book_reports_count': reportsCount,
      'wind_reports_count': windCount,
      'ai_history_count': aiHistoryCount,
    };
  }

  // ---------------- Synced Book Deconstruct Reports & Wind Reports ----------------
  Future<void> _ensureDiscoveryTablesOnce(Database database) async {
    if (identical(_discoveryEnsuredForDb, database)) return;
    if (_discoveryEnsureFuture != null) {
      await _discoveryEnsureFuture;
      return;
    }
    final future = () async {
      await _ensureDiscoveryTables(database);
      _discoveryEnsuredForDb = database;
    }();
    _discoveryEnsureFuture = future;
    try {
      await future;
    } finally {
      _discoveryEnsureFuture = null;
    }
  }

  /// Protect completed / deeper deconstruction reports from being regressed by older or shallower copies.
  static bool shouldReplaceBookReport({
    required Object? inStatus,
    required Object? inChapters,
    required Object? inUpdated,
    required Object? inReportJson,
    required Object? exStatus,
    required Object? exChapters,
    required Object? exUpdated,
    required Object? exReportJson,
  }) {
    final inSt = (inStatus ?? 'done').toString().trim().toLowerCase();
    final exSt = (exStatus ?? 'done').toString().trim().toLowerCase();
    final inDone = inSt == 'done' && (inReportJson ?? '').toString().trim().isNotEmpty;
    final exDone = exSt == 'done' && (exReportJson ?? '').toString().trim().isNotEmpty;
    if (exDone && !inDone) return false;
    if (inDone && !exDone) return true;
    final inCh = inChapters is num ? inChapters.toInt() : (int.tryParse('${inChapters ?? 0}') ?? 0);
    final exCh = exChapters is num ? exChapters.toInt() : (int.tryParse('${exChapters ?? 0}') ?? 0);
    if (inCh != exCh) return inCh > exCh;
    return isSyncTsNewerOrEqual(inUpdated, exUpdated);
  }

  Future<int> upsertBookReportsFromCloud(List rawReports) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final now = DateTime.now().toIso8601String().substring(0, 19);
    int count = 0;
    for (final raw in rawReports) {
      if (raw is! Map) continue;
      final title = (raw['title'] ?? '').toString().trim();
      if (title.isEmpty) continue;
      final platform = (raw['platform'] ?? 'custom').toString();
      final bookId = (raw['book_id'] ?? '').toString();
      final rawKey = (raw['book_key'] ?? '').toString().trim();
      final bookKey = rawKey.isNotEmpty ? rawKey : '$platform:${bookId.isNotEmpty ? bookId : title}';
      final rawTags = raw['tags_json'] ?? raw['tags'];
      final tagsJson = rawTags is List ? jsonEncode(rawTags) : (rawTags ?? '[]').toString();
      final reportJsonRaw = raw['report_json'];
      final reportJson = reportJsonRaw is Map ? jsonEncode(reportJsonRaw) : (reportJsonRaw ?? '').toString();
      final inChapters = (raw['chapters_analyzed'] as num?)?.toInt() ?? 0;
      final inStatus = (raw['status'] ?? 'done').toString();
      final inUpdated = (raw['updated_at'] ?? now).toString();

      final existingRows = await database.query(
        'book_deconstruct_reports',
        columns: ['id', 'status', 'chapters_analyzed', 'updated_at', 'report_json'],
        where: 'book_key = ?',
        whereArgs: [bookKey],
        limit: 1,
      );
      if (existingRows.isNotEmpty) {
        final ex = existingRows.first;
        if (!shouldReplaceBookReport(
          inStatus: inStatus,
          inChapters: inChapters,
          inUpdated: inUpdated,
          inReportJson: reportJson,
          exStatus: ex['status'],
          exChapters: ex['chapters_analyzed'],
          exUpdated: ex['updated_at'],
          exReportJson: ex['report_json'],
        )) {
          continue;
        }
        await database.update(
          'book_deconstruct_reports',
          {
            'platform': platform,
            'book_id': bookId,
            'book_url': (raw['book_url'] ?? '').toString(),
            'title': title,
            'author': (raw['author'] ?? '').toString(),
            'category': (raw['category'] ?? '').toString(),
            'cover_url': (raw['cover_url'] ?? '').toString(),
            'synopsis': (raw['synopsis'] ?? '').toString(),
            'stats_text': (raw['stats_text'] ?? '').toString(),
            'tags_json': tagsJson,
            'chapters_analyzed': inChapters,
            'source_mode': (raw['source_mode'] ?? '').toString(),
            'report_json': reportJson,
            'status': inStatus,
            'updated_at': inUpdated,
          },
          where: 'id = ?',
          whereArgs: [ex['id']],
        );
      } else {
        await database.insert(
          'book_deconstruct_reports',
          {
            'book_key': bookKey,
            'platform': platform,
            'book_id': bookId,
            'book_url': (raw['book_url'] ?? '').toString(),
            'title': title,
            'author': (raw['author'] ?? '').toString(),
            'category': (raw['category'] ?? '').toString(),
            'cover_url': (raw['cover_url'] ?? '').toString(),
            'synopsis': (raw['synopsis'] ?? '').toString(),
            'stats_text': (raw['stats_text'] ?? '').toString(),
            'tags_json': tagsJson,
            'chapters_analyzed': inChapters,
            'source_mode': (raw['source_mode'] ?? '').toString(),
            'report_json': reportJson,
            'status': inStatus,
            'updated_at': inUpdated,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await clearSyncTombstone('book_report', bookKey);
      count++;
    }
    return count;
  }

  static String normalizeBookToken(String val) {
    return val.replaceAll(RegExp(r'[《》【】\[\]\s：:·\-—_]+'), '').trim().toLowerCase();
  }

  Future<SyncedBookReport?> findExistingBookReport({
    String platform = '',
    String bookId = '',
    String title = '',
    String author = '',
  }) async {
    final all = await listBookReports();
    if (all.isEmpty) return null;
    final effPlat = (platform.isNotEmpty ? platform : 'custom').trim().toLowerCase();
    final effBid = bookId.trim();
    final normTitle = normalizeBookToken(title);
    final normAuthor = normalizeBookToken(author);

    final ordered = [...all]
      ..sort((a, b) {
        int rank(SyncedBookReport r) => r.status == 'done' ? 0 : (r.status == 'running' ? 1 : 2);
        final cmp = rank(a).compareTo(rank(b));
        if (cmp != 0) return cmp;
        return b.chaptersAnalyzed.compareTo(a.chaptersAnalyzed);
      });

    if (effBid.isNotEmpty && effPlat != 'custom' && effPlat != 'local_rag') {
      for (final r in ordered) {
        if (r.platform.trim().toLowerCase() == effPlat && r.bookId.trim() == effBid) {
          return r;
        }
      }
    }
    if (normTitle.isNotEmpty) {
      for (final r in ordered) {
        if (normalizeBookToken(r.title) != normTitle) continue;
        final rp = r.platform.trim().toLowerCase();
        if (!(rp == effPlat || rp == 'local_rag' || effPlat == 'local_rag')) continue;
        final ra = normalizeBookToken(r.author);
        if (normAuthor.isNotEmpty && ra.isNotEmpty && normAuthor != ra && !normAuthor.contains(ra) && !ra.contains(normAuthor)) {
          continue;
        }
        return r;
      }
    }
    return null;
  }

  Future<List<SyncedBookReport>> listBookReports() async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final rows = await database.query(
      'book_deconstruct_reports',
      orderBy: 'updated_at DESC, id DESC',
    );
    return rows.map(SyncedBookReport.fromDbMap).toList();
  }

  Future<void> deleteBookReport(int id) async {
    final database = await db;
    final rows = await database.query('book_deconstruct_reports', columns: ['book_key'], where: 'id = ?', whereArgs: [id], limit: 1);
    await database.delete('book_deconstruct_reports', where: 'id = ?', whereArgs: [id]);
    if (rows.isNotEmpty) {
      final bkey = (rows.first['book_key'] ?? '').toString().trim();
      if (bkey.isNotEmpty) {
        await recordSyncTombstone('book_report', bkey);
      }
    }
  }

  Future<int> upsertWindReportsFromCloud(List rawWinds) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final now = DateTime.now().toIso8601String().substring(0, 19);
    int count = 0;
    for (final raw in rawWinds) {
      if (raw is! Map) continue;
      final title = (raw['title'] ?? '').toString().trim();
      final reportMd = (raw['report_md'] ?? '').toString();
      if (title.isEmpty || reportMd.trim().isEmpty) continue;
      final existing = await database.query(
        'trend_wind_reports',
        where: 'title = ?',
        whereArgs: [title],
      );
      final data = {
        'title': title,
        'platform': (raw['platform'] ?? 'custom').toString(),
        'category_name': (raw['category_name'] ?? '').toString(),
        'book_count': (raw['book_count'] as num?)?.toInt() ?? 0,
        'deconstructed_count': (raw['deconstructed_count'] as num?)?.toInt() ?? 0,
        'report_md': reportMd,
        'created_at': (raw['created_at'] ?? now).toString(),
        'updated_at': (raw['updated_at'] ?? now).toString(),
      };
      if (existing.isEmpty) {
        await database.insert('trend_wind_reports', data);
      } else {
        if (!isSyncTsNewerOrEqual(data['updated_at'], existing.first['updated_at'] ?? existing.first['created_at'])) {
          continue;
        }
        await database.update(
          'trend_wind_reports',
          data,
          where: 'id = ?',
          whereArgs: [existing.first['id']],
        );
      }
      await clearSyncTombstone('wind_report', title);
      final cAt = (data['created_at'] ?? '').toString().trim();
      if (cAt.isNotEmpty) {
        await clearSyncTombstone('wind_report', '$title||$cAt');
      }
      count++;
    }
    return count;
  }

  Future<List<SyncedWindReport>> listWindReports() async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final rows = await database.query(
      'trend_wind_reports',
      orderBy: 'updated_at DESC, id DESC',
    );
    return rows.map(SyncedWindReport.fromDbMap).toList();
  }

  Future<void> deleteWindReport(int id) async {
    final database = await db;
    final rows = await database.query('trend_wind_reports', columns: ['title', 'created_at'], where: 'id = ?', whereArgs: [id], limit: 1);
    await database.delete('trend_wind_reports', where: 'id = ?', whereArgs: [id]);
    if (rows.isNotEmpty) {
      final title = (rows.first['title'] ?? '').toString().trim();
      final createdAt = (rows.first['created_at'] ?? '').toString().trim();
      if (title.isNotEmpty) {
        await recordSyncTombstone('wind_report', createdAt.isNotEmpty ? '$title||$createdAt' : title);
      }
    }
  }

  // ---------------- Mobile Rank Lists & Items ----------------
  Future<int> saveRankListWithItems({
    required String sourceName,
    required String sourceUrl,
    required String platform,
    required List<Map<String, dynamic>> items,
    String? createdAt,
  }) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final now = (createdAt ?? '').trim().isNotEmpty ? createdAt!.trim() : DateTime.now().toIso8601String().substring(0, 19);

    // Replace existing list with identical source_name + platform to avoid duplicates
    final existing = await database.query(
      'rank_lists',
      where: 'source_name = ? AND platform = ?',
      whereArgs: [sourceName, platform],
    );
    int listId;
    if (existing.isNotEmpty) {
      listId = existing.first['id'] as int;
      await database.update(
        'rank_lists',
        {
          'source_url': sourceUrl,
          'item_count': items.length,
          'created_at': now,
        },
        where: 'id = ?',
        whereArgs: [listId],
      );
      await database.delete('rank_items', where: 'list_id = ?', whereArgs: [listId]);
    } else {
      listId = await database.insert('rank_lists', {
        'source_name': sourceName,
        'source_url': sourceUrl,
        'platform': platform,
        'item_count': items.length,
        'created_at': now,
      });
    }

    final batch = database.batch();
    for (int i = 0; i < items.length; i++) {
      final it = items[i];
      final title = (it['title'] ?? '').toString().trim();
      if (title.isEmpty) continue;
      batch.insert('rank_items', {
        'list_id': listId,
        'rank_num': (it['rank_num'] as num?)?.toInt() ?? (i + 1),
        'title': title,
        'author': (it['author'] ?? '').toString(),
        'category': (it['category'] ?? '').toString(),
        'synopsis': (it['synopsis'] ?? '').toString(),
        'book_id': (it['book_id'] ?? '').toString(),
        'book_url': (it['book_url'] ?? '').toString(),
        'cover_url': (it['cover_url'] ?? '').toString(),
        'stats_text': (it['stats_text'] ?? '').toString(),
        'detail_json': (it['detail_json'] ?? '').toString(),
        'platform': platform,
      });
    }
    await batch.commit(noResult: true);
    await clearSyncTombstone('rank_list', '$platform||$sourceName');
    await clearSyncTombstone('rank_list', sourceName);
    return listId;
  }

  Future<int> upsertRankListsFromCloud(List rawLists) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    int count = 0;
    for (final raw in rawLists) {
      if (raw is! Map) continue;
      final listMeta = raw['list'] is Map ? Map<String, dynamic>.from(raw['list'] as Map) : Map<String, dynamic>.from(raw);
      final sourceName = (listMeta['source_name'] ?? '').toString().trim();
      if (sourceName.isEmpty) continue;
      final platform = (listMeta['platform'] ?? 'custom').toString();
      final sourceUrl = (listMeta['source_url'] ?? listMeta['url'] ?? '').toString();
      final createdAt = (listMeta['created_at'] ?? '').toString();
      final rawItems = (raw['items'] as List?) ?? const [];
      final mappedItems = rawItems.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
      if (mappedItems.isEmpty) continue;
      final ex = await database.query(
        'rank_lists',
        columns: ['id', 'created_at'],
        where: 'source_name = ? AND platform = ?',
        whereArgs: [sourceName, platform],
        limit: 1,
      );
      if (ex.isNotEmpty && createdAt.trim().isNotEmpty && !isSyncTsNewerOrEqual(createdAt, ex.first['created_at'])) {
        continue;
      }
      await saveRankListWithItems(
        sourceName: sourceName,
        sourceUrl: sourceUrl,
        platform: platform,
        items: mappedItems,
        createdAt: createdAt,
      );
      count++;
    }
    return count;
  }

  Future<List<MobileRankList>> listRankLists() async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final rows = await database.query('rank_lists', orderBy: 'created_at DESC, id DESC');
    return rows.map(MobileRankList.fromDbMap).toList();
  }

  Future<List<MobileRankItem>> listRankItems(int listId, {String fallbackPlatform = 'custom'}) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final rows = await database.query(
      'rank_items',
      where: 'list_id = ?',
      whereArgs: [listId],
      orderBy: 'rank_num ASC, id ASC',
    );
    return rows.map((r) => MobileRankItem.fromDbMap(r, fallbackPlatform: fallbackPlatform)).toList();
  }

  Future<void> deleteRankList(int listId) async {
    final database = await db;
    final rows = await database.query('rank_lists', columns: ['platform', 'source_name'], where: 'id = ?', whereArgs: [listId], limit: 1);
    await database.delete('rank_items', where: 'list_id = ?', whereArgs: [listId]);
    await database.delete('rank_lists', where: 'id = ?', whereArgs: [listId]);
    if (rows.isNotEmpty) {
      final plat = (rows.first['platform'] ?? 'custom').toString().trim();
      final sname = (rows.first['source_name'] ?? '').toString().trim();
      if (sname.isNotEmpty) {
        await recordSyncTombstone('rank_list', '$plat||$sname');
      }
    }
  }

  // ---------------- Fanqie 7-day SQLite Plain-Text Cache (matches Desktop `fanqie_book_plain_cache`) ----------------
  Future<Map<String, Map<String, dynamic>>> loadFanqiePlainCache(
    List<String> bookIds, {
    int maxAgeDays = 7,
  }) async {
    final cleanIds = bookIds.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet().toList();
    if (cleanIds.isEmpty) return {};
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final placeholders = List.filled(cleanIds.length, '?').join(',');
    final rows = await database.rawQuery(
      'SELECT book_id, title, author, category, synopsis, cover_url, detail_json, updated_at '
      'FROM fanqie_book_plain_cache WHERE book_id IN ($placeholders)',
      cleanIds,
    );
    final now = DateTime.now();
    final out = <String, Map<String, dynamic>>{};
    final puaRe = RegExp(r'[\uE000-\uF8FF]');
    for (final r in rows) {
      final bid = (r['book_id'] ?? '').toString().trim();
      final title = (r['title'] ?? '').toString().trim();
      final updatedRaw = (r['updated_at'] ?? '').toString().trim();
      if (bid.isEmpty || title.isEmpty || puaRe.hasMatch(title)) continue;
      if (updatedRaw.isNotEmpty) {
        final dt = DateTime.tryParse(updatedRaw);
        if (dt != null && now.difference(dt).inDays >= maxAgeDays) continue;
      }
      var det = <String, dynamic>{};
      final rawDet = (r['detail_json'] ?? '').toString().trim();
      if (rawDet.startsWith('{')) {
        try {
          final parsed = jsonDecode(rawDet);
          if (parsed is Map) det = Map<String, dynamic>.from(parsed);
        } catch (_) {}
      }
      out[bid] = {
        ...det,
        'title': title,
        'author': (r['author'] ?? '').toString().trim(),
        'category': (r['category'] ?? '').toString().trim(),
        'synopsis': (r['synopsis'] ?? '').toString().trim(),
        'cover_url': (r['cover_url'] ?? '').toString().trim(),
        'updated_at': updatedRaw,
      };
    }
    return out;
  }

  Future<void> saveFanqiePlainCache(Map<String, Map<String, dynamic>> records) async {
    if (records.isEmpty) return;
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final nowIso = DateTime.now().toIso8601String().substring(0, 19);
    final puaRe = RegExp(r'[\uE000-\uF8FF]');
    final batch = database.batch();
    int writes = 0;
    for (final entry in records.entries) {
      final bid = entry.key.trim();
      final meta = entry.value;
      final title = (meta['title'] ?? '').toString().trim();
      if (bid.isEmpty || title.isEmpty || puaRe.hasMatch(title)) continue;
      final syn = (meta['synopsis'] ?? '').toString().trim();
      final author = (meta['author'] ?? '').toString().trim();
      final category = (meta['category'] ?? '').toString().trim();
      final cover = (meta['cover_url'] ?? '').toString().trim();
      final detClean = <String, dynamic>{};
      for (final k in const ['tags', 'word_count', 'read_count', 'status', 'latest_chapter']) {
        if (meta[k] != null) detClean[k] = meta[k];
      }
      batch.rawInsert(
        '''
        INSERT INTO fanqie_book_plain_cache (book_id, title, author, category, synopsis, cover_url, detail_json, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(book_id) DO UPDATE SET
          title = excluded.title,
          author = CASE WHEN excluded.author != '' THEN excluded.author ELSE fanqie_book_plain_cache.author END,
          category = CASE WHEN excluded.category != '' THEN excluded.category ELSE fanqie_book_plain_cache.category END,
          synopsis = CASE WHEN excluded.synopsis != '' THEN excluded.synopsis ELSE fanqie_book_plain_cache.synopsis END,
          cover_url = CASE WHEN excluded.cover_url != '' THEN excluded.cover_url ELSE fanqie_book_plain_cache.cover_url END,
          detail_json = CASE WHEN excluded.detail_json != '{}' THEN excluded.detail_json ELSE fanqie_book_plain_cache.detail_json END,
          updated_at = excluded.updated_at
        ''',
        [
          bid,
          title.length > 60 ? title.substring(0, 60) : title,
          author.length > 40 ? author.substring(0, 40) : author,
          category.length > 30 ? category.substring(0, 30) : category,
          syn.length > 1500 ? syn.substring(0, 1500) : syn,
          cover,
          jsonEncode(detClean),
          nowIso,
        ],
      );
      writes++;
    }
    if (writes > 0) {
      await batch.commit(noResult: true);
    }
  }

  // ---------------- Durable AI Generation History ----------------
  Future<Map<String, dynamic>> saveAiHistory({
    required String kind,
    required Object content,
    String title = '',
    int projectId = 0,
    int chapterId = 0,
    Map<String, dynamic>? meta,
    String? recordUid,
    int maxPerScope = 30,
  }) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final cleanKind = kind.trim();
    final contentStr = content is String ? content : jsonEncode(content);
    if (cleanKind.isEmpty || contentStr.trim().isEmpty) return const {};

    var pid = projectId;
    final cid = chapterId;
    var pTitle = '';
    var cNum = 0;
    if (pid > 0) {
      final pRows = await database.query('projects', columns: ['title'], where: 'id = ?', whereArgs: [pid], limit: 1);
      if (pRows.isNotEmpty) pTitle = (pRows.first['title'] ?? '').toString();
    }
    if (cid > 0) {
      final cRows = await database.query(
        'chapters',
        columns: ['chapter_num', 'project_id'],
        where: 'id = ?',
        whereArgs: [cid],
        limit: 1,
      );
      if (cRows.isNotEmpty) {
        cNum = (cRows.first['chapter_num'] as num?)?.toInt() ?? 0;
        if (pid <= 0) {
          pid = (cRows.first['project_id'] as num?)?.toInt() ?? 0;
          if (pid > 0) {
            final pRows = await database.query('projects', columns: ['title'], where: 'id = ?', whereArgs: [pid], limit: 1);
            if (pRows.isNotEmpty) pTitle = (pRows.first['title'] ?? '').toString();
          }
        }
      }
    }
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final uid = (recordUid ?? '').trim().isNotEmpty
        ? recordUid!.trim()
        : '${DateTime.now().microsecondsSinceEpoch}_${++_aiHistoryUidSeq}_${cleanKind.hashCode.abs()}';
    final metaStr = jsonEncode(meta ?? const <String, dynamic>{});
    await database.rawInsert(
      '''
      INSERT INTO ai_generation_history (
        record_uid, project_id, project_title, chapter_id, chapter_num,
        kind, title, content, meta_json, created_at
      )
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(record_uid) DO UPDATE SET
        title = excluded.title,
        content = excluded.content,
        meta_json = excluded.meta_json,
        created_at = excluded.created_at
      ''',
      [uid, pid, pTitle, cid, cNum, cleanKind, title.length > 160 ? title.substring(0, 160) : title, contentStr, metaStr, now],
    );
    await clearSyncTombstone('ai_history', uid);
    if (maxPerScope > 0) {
      await database.rawDelete(
        '''
        DELETE FROM ai_generation_history
        WHERE kind = ? AND project_id = ? AND chapter_id = ?
          AND id NOT IN (
            SELECT id FROM ai_generation_history
            WHERE kind = ? AND project_id = ? AND chapter_id = ?
            ORDER BY created_at DESC, id DESC
            LIMIT ?
          )
        ''',
        [cleanKind, pid, cid, cleanKind, pid, cid, maxPerScope],
      );
    }
    final rows = await database.query('ai_generation_history', where: 'record_uid = ?', whereArgs: [uid], limit: 1);
    return rows.isNotEmpty ? Map<String, dynamic>.from(rows.first) : const {};
  }

  Future<List<Map<String, dynamic>>> listAiHistory({
    String kind = '',
    int? projectId,
    int? chapterId,
    int limit = 30,
  }) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final clauses = <String>[];
    final args = <Object?>[];
    if (kind.trim().isNotEmpty) {
      clauses.add('kind = ?');
      args.add(kind.trim());
    }
    if (projectId != null) {
      clauses.add('project_id = ?');
      args.add(projectId);
    }
    if (chapterId != null) {
      clauses.add('chapter_id = ?');
      args.add(chapterId);
    }
    final rows = await database.query(
      'ai_generation_history',
      where: clauses.isEmpty ? null : clauses.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'created_at DESC, id DESC',
      limit: limit.clamp(1, 200),
    );
    return rows.map((r) {
      final m = Map<String, dynamic>.from(r);
      try {
        m['meta'] = jsonDecode((m['meta_json'] ?? '{}').toString());
      } catch (_) {
        m['meta'] = const <String, dynamic>{};
      }
      return m;
    }).toList();
  }

  Future<bool> deleteAiHistory(int id) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final rows = await database.query('ai_generation_history', columns: ['record_uid'], where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return false;
    final uid = (rows.first['record_uid'] ?? '').toString().trim();
    final removed = await database.delete('ai_generation_history', where: 'id = ?', whereArgs: [id]);
    if (uid.isNotEmpty) {
      await recordSyncTombstone('ai_history', uid);
    }
    return removed > 0;
  }

  Future<int> upsertAiHistoryFromCloud(
    List rawItems, {
    Map<(String, String), String> tombMap = const {},
  }) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final projs = await listProjects();
    final pidByTitle = <String, int>{for (final p in projs) if (p.id != null) p.title: p.id!};
    int count = 0;
    for (final raw in rawItems) {
      if (raw is! Map) continue;
      final ruid = (raw['record_uid'] ?? '').toString().trim();
      final kind = (raw['kind'] ?? '').toString().trim();
      final content = (raw['content'] ?? '').toString();
      if (ruid.isEmpty || kind.isEmpty || content.trim().isEmpty) continue;
      final createdAt = (raw['created_at'] ?? now).toString();
      if (isTombstoned(tombMap, 'ai_history', ruid, createdAt)) continue;
      final pTitle = (raw['project_title'] ?? '').toString().trim();
      final cNum = (raw['chapter_num'] as num?)?.toInt() ?? 0;
      final resolvedPid = pTitle.isNotEmpty ? (pidByTitle[pTitle] ?? 0) : 0;
      int resolvedCid = 0;
      if (resolvedPid > 0 && cNum > 0) {
        final chs = await database.query(
          'chapters',
          columns: ['id'],
          where: 'project_id = ? AND chapter_num = ?',
          whereArgs: [resolvedPid, cNum],
          limit: 1,
        );
        if (chs.isNotEmpty) resolvedCid = (chs.first['id'] as num?)?.toInt() ?? 0;
      }
      final ex = await database.query(
        'ai_generation_history',
        columns: ['id', 'created_at'],
        where: 'record_uid = ?',
        whereArgs: [ruid],
        limit: 1,
      );
      if (ex.isEmpty) {
        await database.insert('ai_generation_history', {
          'record_uid': ruid,
          'project_id': resolvedPid,
          'project_title': pTitle,
          'chapter_id': resolvedCid,
          'chapter_num': cNum,
          'kind': kind,
          'title': (raw['title'] ?? '').toString(),
          'content': content,
          'meta_json': (raw['meta_json'] ?? '{}').toString(),
          'created_at': createdAt,
        });
        count++;
      } else if (isSyncTsNewerOrEqual(createdAt, ex.first['created_at'])) {
        await database.update(
          'ai_generation_history',
          {
            if (resolvedPid > 0) 'project_id': resolvedPid,
            if (pTitle.isNotEmpty) 'project_title': pTitle,
            if (resolvedCid > 0) 'chapter_id': resolvedCid,
            if (cNum > 0) 'chapter_num': cNum,
            'title': (raw['title'] ?? '').toString(),
            'content': content,
            'meta_json': (raw['meta_json'] ?? '{}').toString(),
            'created_at': createdAt,
          },
          where: 'id = ?',
          whereArgs: [ex.first['id']],
        );
        count++;
      }
    }
    // Prune local ai_generation_history rows deleted via newer cloud tombstones
    for (final entry in tombMap.entries) {
      if (entry.key.$1 != 'ai_history') continue;
      final ruid = entry.key.$2;
      final delTs = entry.value;
      final ex = await database.query(
        'ai_generation_history',
        columns: ['id', 'created_at'],
        where: 'record_uid = ?',
        whereArgs: [ruid],
        limit: 1,
      );
      if (ex.isNotEmpty && isSyncTsNewerOrEqual(delTs, ex.first['created_at'])) {
        await database.delete('ai_generation_history', where: 'id = ?', whereArgs: [ex.first['id']]);
      }
    }
    return count;
  }

  // ---------------- Asset Snapshots (zero-token, capped at 28) ----------------
  Future<Map<String, dynamic>> saveAssetSnapshot({
    required int projectId,
    required String assetType,
    required String content,
    String title = '',
    String reason = 'manual',
    int maxPerItem = 28,
  }) async {
    if (content.trim().isEmpty) return const {};
    final cleanType = assetType.trim();
    final kind = 'asset_snapshot:$cleanType';
    final label = title.trim().isNotEmpty ? title.trim() : (reason == 'pre_restore' ? '恢复前备份' : (reason == 'pre_ai' ? 'AI 覆盖前快照' : '手动快照'));
    return saveAiHistory(
      kind: kind,
      content: content,
      title: label,
      projectId: projectId,
      chapterId: 0,
      meta: {'asset_type': cleanType, 'reason': reason, 'chars': content.length},
      maxPerScope: maxPerItem,
    );
  }

  static List<String> _snapshotKindAliases(String assetType) {
    final clean = assetType.trim();
    if (clean == 'world' || clean == 'world_bible') {
      return const ['asset_snapshot:world', 'asset_snapshot:world_bible'];
    }
    if (clean == 'characters' || clean == 'character_matrix') {
      return const ['asset_snapshot:characters', 'asset_snapshot:character_matrix'];
    }
    return ['asset_snapshot:$clean'];
  }

  Future<List<Map<String, dynamic>>> listAssetSnapshots({
    required int projectId,
    required String assetType,
    int limit = 28,
  }) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final kinds = _snapshotKindAliases(assetType);
    final ph = List.filled(kinds.length, '?').join(',');
    final rows = await database.query(
      'ai_generation_history',
      where: 'project_id = ? AND chapter_id = 0 AND kind IN ($ph)',
      whereArgs: [projectId, ...kinds],
      orderBy: 'created_at DESC, id DESC',
      limit: limit.clamp(1, 200),
    );
    return rows.map((r) {
      final m = Map<String, dynamic>.from(r);
      try {
        m['meta'] = jsonDecode((m['meta_json'] ?? '{}').toString());
      } catch (_) {
        m['meta'] = const <String, dynamic>{};
      }
      return m;
    }).toList();
  }

  Future<String?> restoreAssetSnapshotWithBackup({
    required int projectId,
    required String assetType,
    required int snapshotId,
    required String currentContent,
    int maxPerItem = 28,
  }) async {
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final rows = await database.query(
      'ai_generation_history',
      where: 'id = ? AND project_id = ?',
      whereArgs: [snapshotId, projectId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final targetContent = (rows.first['content'] ?? '').toString();
    if (currentContent.trim().isNotEmpty && currentContent != targetContent) {
      await saveAssetSnapshot(
        projectId: projectId,
        assetType: assetType,
        content: currentContent,
        title: '恢复前备份',
        reason: 'pre_restore',
        maxPerItem: maxPerItem,
      );
    }
    return targetContent;
  }

  // ---------------- View Mode & Relation Graph Overrides ----------------
  Future<String> getAssetViewMode(String assetType, {String fallback = 'structure'}) async {
    final v = await getSettingValue('asset_view_mode_${assetType.trim()}');
    if (v == 'structure' || v == 'doc' || v == 'edit') return v!;
    return fallback;
  }

  Future<void> setAssetViewMode(String assetType, String mode) {
    final clean = (mode == 'doc' || mode == 'edit') ? mode : 'structure';
    return setSettingValue('asset_view_mode_${assetType.trim()}', clean);
  }

  Future<List<Map<String, dynamic>>> getRelationOverrides(int projectId) async {
    final raw = await getSettingValue('project_rel_overrides_$projectId');
    if (raw == null || raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
      }
    } catch (_) {}
    return const [];
  }

  Future<void> saveRelationOverrides(int projectId, List<Map<String, dynamic>> overrides) {
    return setSettingValue('project_rel_overrides_$projectId', jsonEncode(overrides));
  }

  // ---------------- Zero-Token Cross-Project Search ----------------
  static String _buildSnippet(String text, String needle) {
    final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (flat.isEmpty) return '';
    final lower = flat.toLowerCase();
    final pos = lower.indexOf(needle.toLowerCase());
    if (pos < 0) return flat.length > 72 ? '${flat.substring(0, 72)}…' : flat;
    final start = (pos - 22).clamp(0, flat.length);
    final end = (pos + needle.length + 38).clamp(0, flat.length);
    final prefix = start > 0 ? '…' : '';
    final suffix = end < flat.length ? '…' : '';
    return '$prefix${flat.substring(start, end)}$suffix';
  }

  Future<List<Map<String, dynamic>>> searchAcrossProject({
    required String query,
    int? projectId,
    int limit = 50,
  }) async {
    final needle = query.trim();
    if (needle.isEmpty) return const [];
    final database = await db;
    await _ensureDiscoveryTablesOnce(database);
    final likeArg = String.fromCharCode(37) + needle + String.fromCharCode(37);
    final results = <Map<String, dynamic>>[];

    final projRows = projectId != null
        ? await database.query('projects', where: 'id = ?', whereArgs: [projectId])
        : await database.query('projects', orderBy: 'updated_at DESC');
    final pTitleById = <int, String>{};
    for (final p in projRows) {
      final pid = (p['id'] as num?)?.toInt() ?? 0;
      final pTitle = (p['title'] ?? '').toString();
      pTitleById[pid] = pTitle;
      const fields = [
        ('world_bible', '世界观', 0),
        ('character_matrix', '人物卡', 1),
        ('total_outline', '总纲', 2),
        ('volume_outlines', '分卷细纲', 3),
        ('style_fingerprint', '文风指纹', 4),
      ];
      for (final f in fields) {
        final val = (p[f.$1] ?? '').toString();
        if (val.toLowerCase().contains(needle.toLowerCase())) {
          results.add({
            'scope': 'asset',
            'projectId': pid,
            'projectTitle': pTitle,
            'targetTab': f.$3,
            'title': '${f.$2} · $pTitle',
            'snippet': _buildSnippet(val, needle),
          });
        }
      }
    }

    final chWhere = projectId != null
        ? 'project_id = ? AND (title LIKE ? OR outline LIKE ? OR content LIKE ?)'
        : '(title LIKE ? OR outline LIKE ? OR content LIKE ?)';
    final chArgs = projectId != null ? [projectId, likeArg, likeArg, likeArg] : [likeArg, likeArg, likeArg];
    final chRows = await database.query(
      'chapters',
      where: chWhere,
      whereArgs: chArgs,
      orderBy: 'updated_at DESC, chapter_num DESC',
      limit: limit,
    );
    for (final c in chRows) {
      final pid = (c['project_id'] as num?)?.toInt() ?? 0;
      final cTitle = (c['title'] ?? '').toString();
      final outline = (c['outline'] ?? '').toString();
      final draft = (c['content'] ?? '').toString();
      final src = draft.toLowerCase().contains(needle.toLowerCase())
          ? draft
          : (outline.toLowerCase().contains(needle.toLowerCase()) ? outline : cTitle);
      results.add({
        'scope': 'chapter',
        'projectId': pid,
        'projectTitle': pTitleById[pid] ?? '',
        'chapterId': (c['id'] as num?)?.toInt() ?? 0,
        'chapterNum': (c['chapter_num'] as num?)?.toInt() ?? 0,
        'title': '第${c['chapter_num']}章 $cTitle',
        'snippet': _buildSnippet(src, needle),
      });
    }

    final snapWhere = projectId != null
        ? 'project_id = ? AND (title LIKE ? OR content LIKE ?)'
        : '(title LIKE ? OR content LIKE ?)';
    final snapArgs = projectId != null ? [projectId, likeArg, likeArg] : [likeArg, likeArg];
    final snapRows = await database.query(
      'ai_generation_history',
      where: snapWhere,
      whereArgs: snapArgs,
      orderBy: 'created_at DESC, id DESC',
      limit: limit,
    );
    for (final s in snapRows) {
      final kind = (s['kind'] ?? '').toString();
      if (!kind.startsWith('asset_snapshot:')) continue;
      final pid = (s['project_id'] as num?)?.toInt() ?? 0;
      final at = kind.replaceFirst('asset_snapshot:', '');
      final tab = switch (at) {
        'world' || 'world_bible' => 0,
        'characters' || 'character_matrix' => 1,
        'total_outline' => 2,
        'volume_outlines' => 3,
        _ => 4,
      };
      results.add({
        'scope': 'snapshot',
        'projectId': pid,
        'projectTitle': (s['project_title'] ?? pTitleById[pid] ?? '').toString(),
        'targetTab': tab,
        'snapshotId': (s['id'] as num?)?.toInt() ?? 0,
        'title': '快照 · ${(s['title'] ?? '').toString()} (${(s['created_at'] ?? '').toString()})',
        'snippet': _buildSnippet((s['content'] ?? '').toString(), needle),
      });
    }
    return results.take(limit).toList();
  }
}
