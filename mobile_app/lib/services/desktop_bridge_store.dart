import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import 'local_db_service.dart';

/// Extended SQLite tables used by the offline Android Desktop Bridge Server
/// so the embedded Desktop React frontend has 100% persistent storage parity
/// on top of the exact same `moshu_writer_local.db` used by the Flutter phone UI.
class DesktopBridgeStore {
  DesktopBridgeStore._();
  static final DesktopBridgeStore instance = DesktopBridgeStore._();

  Database? _ensuredDb;
  Future<Database>? _readyFuture;

  Future<Database> readyDb() async {
    final database = await LocalDbService.instance.db;
    if (_ensuredDb == database) return database;
    if (_readyFuture != null) return _readyFuture!;
    final future = () async {
      await _ensureTables(database);
      _ensuredDb = database;
      return database;
    }();
    _readyFuture = future;
    try {
      return await future;
    } finally {
      _readyFuture = null;
    }
  }

  Future<void> _ensureTables(Database db) async {
    final batch = db.batch();
    batch.execute('''
      CREATE TABLE IF NOT EXISTS entities (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER NOT NULL,
        name TEXT NOT NULL,
        aliases TEXT DEFAULT '',
        category TEXT DEFAULT '角色',
        status TEXT DEFAULT '活跃',
        trigger_keywords TEXT DEFAULT '',
        description TEXT DEFAULT '',
        last_updated_chapter INTEGER DEFAULT 1,
        effective_chapter INTEGER DEFAULT 1,
        is_archived INTEGER DEFAULT 0,
        is_locked INTEGER DEFAULT 0,
        dirty_flag INTEGER DEFAULT 0,
        dirty_reason TEXT DEFAULT '',
        dirty_source TEXT DEFAULT '',
        dirty_updated_at TEXT DEFAULT '',
        updated_at TEXT NOT NULL,
        FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS entity_relations (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER NOT NULL,
        source_id INTEGER NOT NULL,
        target_id INTEGER NOT NULL,
        relation_type TEXT DEFAULT '关联',
        description TEXT DEFAULT '',
        effective_chapter INTEGER DEFAULT 1,
        created_at TEXT NOT NULL,
        FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS ledger_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER NOT NULL,
        item_name TEXT NOT NULL,
        category TEXT DEFAULT '其他',
        numeric_value REAL DEFAULT 0,
        unit TEXT DEFAULT '',
        text_value TEXT DEFAULT '',
        notes TEXT DEFAULT '',
        updated_at TEXT NOT NULL,
        FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS ledger_transactions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER NOT NULL,
        chapter_num INTEGER DEFAULT 0,
        item_name TEXT NOT NULL,
        category TEXT DEFAULT '其他',
        delta_value REAL DEFAULT 0,
        balance_after REAL DEFAULT 0,
        unit TEXT DEFAULT '',
        text_value TEXT DEFAULT '',
        reason TEXT DEFAULT '',
        created_at TEXT NOT NULL,
        FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS chapter_scenes (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER NOT NULL,
        chapter_id INTEGER NOT NULL,
        scene_order INTEGER DEFAULT 1,
        title TEXT DEFAULT '',
        pov TEXT DEFAULT '',
        location TEXT DEFAULT '',
        conflict TEXT DEFAULT '',
        target_words INTEGER DEFAULT 800,
        content TEXT DEFAULT '',
        status TEXT DEFAULT 'draft',
        updated_at TEXT NOT NULL,
        FOREIGN KEY (chapter_id) REFERENCES chapters(id) ON DELETE CASCADE
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS chapter_versions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        chapter_id INTEGER NOT NULL,
        label TEXT DEFAULT '自动备份',
        content TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (chapter_id) REFERENCES chapters(id) ON DELETE CASCADE
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS trope_formulas (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        category TEXT DEFAULT '榜单拆书公式',
        source_book TEXT DEFAULT '',
        steps_md TEXT NOT NULL,
        tags_json TEXT DEFAULT '[]',
        created_at TEXT NOT NULL
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS gacha_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        genre TEXT DEFAULT '',
        tags_json TEXT DEFAULT '[]',
        idea TEXT DEFAULT '',
        note TEXT DEFAULT '',
        proposals_json TEXT DEFAULT '[]',
        created_at TEXT NOT NULL
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS fusion_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        source_books_json TEXT DEFAULT '[]',
        extra_focus TEXT DEFAULT '',
        note TEXT DEFAULT '',
        proposals_json TEXT DEFAULT '[]',
        created_at TEXT NOT NULL
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS author_exemplars (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER NOT NULL,
        scene_type TEXT DEFAULT 'global',
        label TEXT NOT NULL,
        excerpt TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS character_voices (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER NOT NULL,
        name TEXT NOT NULL,
        speech_pattern TEXT DEFAULT '',
        catchphrases TEXT DEFAULT '',
        taboos TEXT DEFAULT '',
        address_map_json TEXT DEFAULT '{}',
        sample_lines_json TEXT DEFAULT '[]',
        updated_at TEXT NOT NULL,
        FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS deconstruct_chapters (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        book_key TEXT NOT NULL,
        chapter_num INTEGER NOT NULL,
        chapter_id TEXT DEFAULT '',
        title TEXT NOT NULL,
        content TEXT NOT NULL,
        char_count INTEGER DEFAULT 0,
        source_mode TEXT DEFAULT 'online_free_chapters',
        created_at TEXT NOT NULL,
        UNIQUE(book_key, chapter_num)
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS background_tasks (
        id TEXT PRIMARY KEY,
        task_type TEXT NOT NULL,
        title TEXT NOT NULL,
        status TEXT DEFAULT 'running',
        progress INTEGER DEFAULT 0,
        detail TEXT DEFAULT '',
        result_json TEXT DEFAULT '',
        error_msg TEXT DEFAULT '',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS book_toc_cache (
        book_key TEXT PRIMARY KEY,
        toc_json TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS chapter_paragraph_comments (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        book_key TEXT NOT NULL,
        chapter_num INTEGER NOT NULL,
        chapter_id TEXT DEFAULT '',
        para_index INTEGER NOT NULL,
        segment_id INTEGER DEFAULT 0,
        comment_count INTEGER DEFAULT 0,
        top_comments_json TEXT DEFAULT '[]',
        sentiment TEXT DEFAULT 'neutral',
        updated_at TEXT NOT NULL,
        UNIQUE(book_key, chapter_num, para_index)
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS book_reviews (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        book_key TEXT NOT NULL,
        platform TEXT DEFAULT 'custom',
        review_id TEXT NOT NULL,
        author TEXT DEFAULT '',
        rating REAL DEFAULT 0,
        likes INTEGER DEFAULT 0,
        sentiment TEXT DEFAULT 'neutral',
        title TEXT DEFAULT '',
        content TEXT NOT NULL,
        created_at TEXT DEFAULT '',
        UNIQUE(book_key, review_id)
      )
    ''');
    batch.execute('''
      CREATE TABLE IF NOT EXISTS book_detail_cache (
        book_key TEXT PRIMARY KEY,
        detail_json TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await batch.commit(noResult: true);
    await LocalDbService.ensureColumns(db, 'entities', const [
      ['is_archived', 'ALTER TABLE entities ADD COLUMN is_archived INTEGER DEFAULT 0'],
      ['is_locked', 'ALTER TABLE entities ADD COLUMN is_locked INTEGER DEFAULT 0'],
      ['dirty_flag', 'ALTER TABLE entities ADD COLUMN dirty_flag INTEGER DEFAULT 0'],
      ['dirty_reason', "ALTER TABLE entities ADD COLUMN dirty_reason TEXT DEFAULT ''"],
      ['dirty_source', "ALTER TABLE entities ADD COLUMN dirty_source TEXT DEFAULT ''"],
      ['dirty_updated_at', "ALTER TABLE entities ADD COLUMN dirty_updated_at TEXT DEFAULT ''"],
    ]);
  }

  String nowIso() => DateTime.now().toIso8601String().substring(0, 19);

  // ---------------- Background Tasks ----------------
  Future<Map<String, dynamic>> createTask({
    required String id,
    required String taskType,
    required String title,
    String detail = '任务已创建...',
    int progress = 5,
  }) async {
    final db = await readyDb();
    final now = nowIso();
    final rec = {
      'id': id,
      'task_type': taskType,
      'title': title,
      'status': 'running',
      'progress': progress,
      'detail': detail,
      'result_json': '',
      'error_msg': '',
      'created_at': now,
      'updated_at': now,
    };
    await db.insert('background_tasks', rec, conflictAlgorithm: ConflictAlgorithm.replace);
    return {...rec, 'result': null};
  }

  Future<void> updateTask(
    String id, {
    String? status,
    int? progress,
    String? detail,
    Map<String, dynamic>? result,
    String? errorMsg,
  }) async {
    final db = await readyDb();
    final upd = <String, Object?>{'updated_at': nowIso()};
    if (status != null) upd['status'] = status;
    if (progress != null) upd['progress'] = progress.clamp(0, 100);
    if (detail != null) upd['detail'] = detail;
    if (result != null) upd['result_json'] = jsonEncode(result);
    if (errorMsg != null) upd['error_msg'] = errorMsg;
    await db.update('background_tasks', upd, where: 'id = ?', whereArgs: [id]);
  }

  Future<List<Map<String, dynamic>>> listTasks({String status = 'all', int limit = 40}) async {
    final db = await readyDb();
    final rows = status != 'all'
        ? await db.query('background_tasks', where: 'status = ?', whereArgs: [status], orderBy: 'updated_at DESC', limit: limit)
        : await db.query('background_tasks', orderBy: 'updated_at DESC', limit: limit);
    return rows.map((r) {
      dynamic parsed;
      final rj = (r['result_json'] ?? '').toString();
      if (rj.isNotEmpty) {
        try {
          parsed = jsonDecode(rj);
        } catch (_) {}
      }
      return {...r, 'result': parsed};
    }).toList();
  }

  Future<bool> isTaskCancelled(String id) async {
    final db = await readyDb();
    final rows = await db.query('background_tasks', columns: ['status'], where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return false;
    return rows.first['status'] == 'cancelled';
  }

  // ---------------- Cached Free Chapters ----------------
  Future<List<Map<String, dynamic>>> loadCachedChapters(String bookKey) async {
    final db = await readyDb();
    final rows = await db.query(
      'deconstruct_chapters',
      where: 'book_key = ?',
      whereArgs: [bookKey],
      orderBy: 'chapter_num ASC',
    );
    return rows.map((r) => Map<String, dynamic>.from(r)).toList();
  }

  Future<void> saveCachedChapters(String bookKey, List<Map<String, dynamic>> chapters) async {
    if (chapters.isEmpty) return;
    final db = await readyDb();
    final now = nowIso();
    final batch = db.batch();
    for (final c in chapters) {
      batch.insert(
        'deconstruct_chapters',
        {
          'book_key': bookKey,
          'chapter_num': c['chapter_num'] ?? 1,
          'chapter_id': (c['chapter_id'] ?? '').toString(),
          'title': (c['title'] ?? '').toString(),
          'content': (c['content'] ?? '').toString(),
          'char_count': c['char_count'] ?? 0,
          'source_mode': (c['source_mode'] ?? 'online_free_chapters').toString(),
          'created_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  Future<void> deleteCachedChapters(String bookKey, {List<int>? chapterNums}) async {
    if (bookKey.isEmpty) return;
    final db = await readyDb();
    if (chapterNums == null || chapterNums.isEmpty) {
      await db.delete('deconstruct_chapters', where: 'book_key = ?', whereArgs: [bookKey]);
      await db.delete('chapter_paragraph_comments', where: 'book_key = ?', whereArgs: [bookKey]);
      return;
    }
    final batch = db.batch();
    for (final cn in chapterNums) {
      batch.delete('deconstruct_chapters', where: 'book_key = ? AND chapter_num = ?', whereArgs: [bookKey, cn]);
      batch.delete('chapter_paragraph_comments', where: 'book_key = ? AND chapter_num = ?', whereArgs: [bookKey, cn]);
    }
    await batch.commit(noResult: true);
  }

  // ---------------- Cached TOC ----------------
  Future<List<Map<String, dynamic>>> loadTocCache(String bookKey) async {
    if (bookKey.isEmpty) return [];
    final db = await readyDb();
    final rows = await db.query('book_toc_cache', where: 'book_key = ?', whereArgs: [bookKey], limit: 1);
    if (rows.isEmpty) return [];
    try {
      final decoded = jsonDecode((rows.first['toc_json'] ?? '[]').toString());
      if (decoded is List) {
        return decoded.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
      }
    } catch (_) {}
    return [];
  }

  Future<void> saveTocCache(String bookKey, List<Map<String, dynamic>> toc) async {
    if (bookKey.isEmpty || toc.isEmpty) return;
    final db = await readyDb();
    await db.insert(
      'book_toc_cache',
      {
        'book_key': bookKey,
        'toc_json': jsonEncode(toc),
        'updated_at': nowIso(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // ---------------- Cached Chapter Paragraph Comments ----------------
  Future<List<Map<String, dynamic>>> loadChapterComments(String bookKey, int chapterNum) async {
    if (bookKey.isEmpty || chapterNum <= 0) return [];
    final db = await readyDb();
    final rows = await db.query(
      'chapter_paragraph_comments',
      where: 'book_key = ? AND chapter_num = ?',
      whereArgs: [bookKey, chapterNum],
      orderBy: 'para_index ASC',
    );
    return rows.map((r) {
      List<dynamic> topList = const [];
      try {
        final dec = jsonDecode((r['top_comments_json'] ?? '[]').toString());
        if (dec is List) topList = dec;
      } catch (_) {}
      return {
        'chapter_num': r['chapter_num'],
        'chapter_id': (r['chapter_id'] ?? '').toString(),
        'para_index': r['para_index'],
        'segment_id': r['segment_id'],
        'comment_count': r['comment_count'],
        'sentiment': (r['sentiment'] ?? 'neutral').toString(),
        'top_comments': topList,
      };
    }).toList();
  }

  Future<void> saveChapterComments(
    String bookKey,
    int chapterNum,
    String chapterId,
    List<Map<String, dynamic>> rows, {
    bool replaceChapter = false,
  }) async {
    if (bookKey.isEmpty || chapterNum <= 0 || rows.isEmpty) return;
    final db = await readyDb();
    final now = nowIso();
    if (replaceChapter) {
      await db.delete(
        'chapter_paragraph_comments',
        where: 'book_key = ? AND chapter_num = ?',
        whereArgs: [bookKey, chapterNum],
      );
    }
    final batch = db.batch();
    for (final r in rows) {
      batch.insert(
        'chapter_paragraph_comments',
        {
          'book_key': bookKey,
          'chapter_num': chapterNum,
          'chapter_id': chapterId,
          'para_index': (r['para_index'] as num?)?.toInt() ?? 0,
          'segment_id': (r['segment_id'] as num?)?.toInt() ?? 0,
          'comment_count': (r['comment_count'] as num?)?.toInt() ?? 0,
          'top_comments_json': jsonEncode(r['top_comments'] ?? const []),
          'sentiment': (r['sentiment'] ?? 'neutral').toString(),
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  // ---------------- Cached Book Reviews ----------------
  Future<List<Map<String, dynamic>>> loadBookReviews(String bookKey, {int limit = 200}) async {
    if (bookKey.isEmpty) return [];
    final db = await readyDb();
    final rows = await db.query(
      'book_reviews',
      where: 'book_key = ?',
      whereArgs: [bookKey],
      orderBy: 'likes DESC, id ASC',
      limit: limit,
    );
    return rows.map((r) => Map<String, dynamic>.from(r)).toList();
  }

  Future<void> saveBookReviews(
    String bookKey,
    String platform,
    List<Map<String, dynamic>> reviews, {
    bool replaceAll = false,
  }) async {
    if (bookKey.isEmpty || reviews.isEmpty) return;
    final db = await readyDb();
    if (replaceAll) {
      await db.delete('book_reviews', where: 'book_key = ?', whereArgs: [bookKey]);
    }
    final batch = db.batch();
    for (final r in reviews) {
      final content = (r['content'] ?? '').toString().trim();
      if (content.isEmpty) continue;
      batch.insert(
        'book_reviews',
        {
          'book_key': bookKey,
          'platform': platform,
          'review_id': (r['review_id'] ?? content.hashCode.toString()).toString(),
          'author': (r['author'] ?? '').toString(),
          'rating': (r['rating'] as num?)?.toDouble() ?? 0.0,
          'likes': (r['likes'] as num?)?.toInt() ?? 0,
          'sentiment': (r['sentiment'] ?? 'neutral').toString(),
          'title': (r['title'] ?? '').toString(),
          'content': content,
          'created_at': (r['created_at'] ?? '').toString(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  // ---------------- Cached Enriched Book Details ----------------
  Future<Map<String, dynamic>?> loadBookDetailCache(String bookKey) async {
    if (bookKey.isEmpty) return null;
    final db = await readyDb();
    final rows = await db.query('book_detail_cache', where: 'book_key = ?', whereArgs: [bookKey], limit: 1);
    if (rows.isEmpty) return null;
    try {
      final dec = jsonDecode((rows.first['detail_json'] ?? '{}').toString());
      if (dec is Map) return Map<String, dynamic>.from(dec);
    } catch (_) {}
    return null;
  }

  Future<void> saveBookDetailCache(String bookKey, Map<String, dynamic> detail) async {
    if (bookKey.isEmpty || detail.isEmpty) return;
    final db = await readyDb();
    await db.insert(
      'book_detail_cache',
      {
        'book_key': bookKey,
        'detail_json': jsonEncode(detail),
        'updated_at': nowIso(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }
}
