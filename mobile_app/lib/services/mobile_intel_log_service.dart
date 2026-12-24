import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';
import 'desktop_bridge_store.dart';
import 'llm_client_service.dart';
import 'local_db_service.dart';
import 'rank_crawler_mobile_service.dart';


part 'mobile_intel_drought_part.dart';
part 'mobile_intel_market_part.dart';
part 'mobile_intel_usage_part.dart';
/// Unified Android offline service providing full parity with Desktop/Web backend for:
/// 1. System diagnostic logs (ERROR / PARSE / SLOW / WARNING, secret redaction, unread badge, md/json/log export)
/// 2. Fanqie App 14 official rank boards (direct JSON API, zero WebView overhead)
/// 3. Fanqie Book Drought Square (live polling, rich-text skeleton cleaning, SQLite aggregation)
/// 4. Market Intelligence 2.0 (consensus, movers, blue-ocean, cross-platform arbitrage, poison rules injection,
///    draft benchmark scorer, competitor watchlist, targeted drought fusion & daily editorial morning briefing).
class MobileIntelLogService {
  MobileIntelLogService._();
  static final MobileIntelLogService instance = MobileIntelLogService._();

  final _db = LocalDbService.instance;
  final _store = DesktopBridgeStore.instance;
  final _llm = LlmClientService.instance;

  Database? _ensuredDb;
  Future<Database>? _readyFuture;
  static const int _maxDbLogRows = 2000;
  int _usageWriteCounter = 0;

  static const String fqApiHost = 'https://' 'api5-normal-sinfonlinea.' 'fqnovel.com';
  static const String fqAppRankApiUrl = '$fqApiHost/reading/bookapi/bookmall/cell/change/v1';
  static const String fqAppRankCellId = '7098235271900037133';
  static const String fqDroughtDefaultUrl =
      '$fqApiHost/reading/bookapi/bookmall/cell/change/v1?cell_id=6914906572011339784&aid=1967';
  static const String fqWebBase = 'https://' 'fanqienovel.com';

  String _lastDroughtFetchAt = '';
  bool _lastDroughtFetchOk = true;
  int _lastDroughtFetchCount = 0;
  int _lastDroughtNewCount = 0;
  int _lastDroughtUpdatedCount = 0;
  String _lastDroughtError = '';
  int _totalDroughtPolls = 0;
  bool _droughtAutoEnabled = false;
  int _droughtIntervalSec = 60;
  Timer? _droughtTimer;
  bool _droughtPollInFlight = false;
  bool _droughtConfigLoaded = false;

  Future<void> _loadDroughtConfigIfNeeded() async {
    if (_droughtConfigLoaded) return;
    _droughtConfigLoaded = true;
    try {
      final en = (await _db.getSettingValue('drought_auto_enabled') ?? '').trim().toLowerCase();
      _droughtAutoEnabled = en == '1' || en == 'true';
      final iv = int.tryParse((await _db.getSettingValue('drought_interval_sec') ?? '').trim());
      if (iv != null && iv >= 30 && iv <= 3600) {
        _droughtIntervalSec = iv;
      }
    } catch (_) {}
  }

  void _syncDroughtTimer() {
    _droughtTimer?.cancel();
    _droughtTimer = null;
    if (!_droughtAutoEnabled) return;
    final sec = _droughtIntervalSec.clamp(30, 3600);
    _droughtTimer = Timer.periodic(Duration(seconds: sec), (_) {
      if (_droughtPollInFlight || !_droughtAutoEnabled) return;
      _droughtPollInFlight = true;
      fetchAndRecordDroughtSquare().whenComplete(() {
        _droughtPollInFlight = false;
      });
    });
  }

  Future<void> initDroughtSchedulerIfEnabled() async {
    await _loadDroughtConfigIfNeeded();
    if (_droughtAutoEnabled) {
      _syncDroughtTimer();
    }
  }

  Future<Map<String, dynamic>> updateDroughtConfig({
    bool? enabled,
    int? intervalSec,
    String? sourceUrl,
  }) async {
    await _loadDroughtConfigIfNeeded();
    if (sourceUrl != null && sourceUrl.trim().isNotEmpty) {
      await _db.setSettingValue('drought_source_url', sourceUrl.trim());
    }
    if (intervalSec != null) {
      _droughtIntervalSec = intervalSec.clamp(30, 3600);
      await _db.setSettingValue('drought_interval_sec', '$_droughtIntervalSec');
    }
    if (enabled != null) {
      _droughtAutoEnabled = enabled;
      await _db.setSettingValue('drought_auto_enabled', enabled ? 'true' : 'false');
    }
    _syncDroughtTimer();
    final list = await listDroughtTopics(limit: 1);
    return Map<String, dynamic>.from(list['status'] as Map);
  }

  static const List<Map<String, dynamic>> fanqieAppBoards = [
    {'algo_type': '101', 'name': '推荐榜', 'desc': '根据阅读热度排行', 'limit': 30},
    {'algo_type': '100', 'name': '完本榜', 'desc': '根据完本人气排行', 'limit': 30},
    {'algo_type': '200', 'name': '巅峰榜', 'desc': '根据全站综合在读排行', 'limit': 30},
    {'algo_type': '201', 'name': '听书榜', 'desc': '根据听书热门排行', 'limit': 30},
    {'algo_type': '104', 'name': '口碑榜', 'desc': '根据高口碑在读排行', 'limit': 30},
    {'algo_type': '111', 'name': '阅读榜', 'desc': '根据实时阅读人数排行', 'limit': 30},
    {'algo_type': '205', 'name': '作者榜', 'desc': '热门签约作者排行（最多 50 位）', 'limit': 50, 'is_author_rank': true},
    {'algo_type': '115', 'name': '高分榜', 'desc': '根据读者评分排行', 'limit': 30},
    {'algo_type': '109', 'name': '追更榜', 'desc': '根据追更热度排行', 'limit': 30},
    {'algo_type': '110', 'name': '热评榜', 'desc': '根据热评互动排行', 'limit': 30},
    {'algo_type': '102', 'name': '黑马榜', 'desc': '根据新粉丝增速排行', 'limit': 30},
    {'algo_type': '103', 'name': '热搜榜', 'desc': '根据站内搜索热度排行', 'limit': 30},
    {'algo_type': '146', 'name': '人气榜', 'desc': '根据综合人气在读排行', 'limit': 30},
    {'algo_type': '108', 'name': '新书榜', 'desc': '新书潜力热度排行', 'limit': 30},
  ];

  static const List<Map<String, String>> fanqieAppCategories = [
    {'id': '0', 'name': '全部'},
    {'id': '37', 'name': '穿越'},
    {'id': '19', 'name': '系统'},
    {'id': '1', 'name': '都市'},
    {'id': '3', 'name': '现代言情'},
    {'id': '7', 'name': '玄幻'},
    {'id': '5', 'name': '古代言情'},
    {'id': '36', 'name': '重生'},
    {'id': '452', 'name': '架空'},
    {'id': '511', 'name': '东方玄幻'},
    {'id': '522', 'name': '打脸'},
    {'id': '259', 'name': '奇幻仙侠'},
    {'id': '262', 'name': '都市脑洞'},
    {'id': '8', 'name': '科幻末世'},
    {'id': '257', 'name': '玄幻脑洞'},
    {'id': '1079', 'name': '衍生'},
  ];

  static const List<Map<String, String>> fanqieAppGenders = [
    {'id': '1', 'name': '主榜/男频'},
    {'id': '0', 'name': '女频'},
  ];

  static const List<String> _tropeKeywords = [
    '系统', '重生', '穿越', '无敌', '末世', '废土', '囤货', '规则怪谈', '克苏鲁', '诡异',
    '高武', '修仙', '凡人', '苟道', '长生', '种田', '基建', '领主', '幕后', '群像',
    '无女主', '单女主', '高智商', '智斗', '杀伐果断', '反派', '迪化', '面板', '模拟', '无限流',
    '御兽', '灵气复苏', '诸天', '同人', '四合院', '年代', '神豪', '都市异能', '鉴宝', '巫师',
    '家族', '权谋', '历史', '三国', '大明', '大唐', '星际', '机甲', '赛博', '游戏降临',
    '全民转职', '求生', '公路求生', '海岛求生', '迷雾求生', '副本', '直播', '国运', '搞笑', '沙雕',
  ];

  static final List<Map<String, dynamic>> _poisonRules = [
    {
      'id': 'no_saint',
      'label': '严禁圣母心 / 强行原谅仇人',
      'patterns': ['无圣母', '不圣母', '不要圣母', '反圣母', '杀伐果断', '狠辣', '绝不心软'],
      'rule': '主角面对背叛、陷害或生死仇敌时严禁圣母心泛滥或强行感化放生，必须以牙还牙、利益优先、干脆利落处理。',
      'anti_keywords': ['原谅他', '放你一马', '于心不忍', '得饶人处且饶人', '圣母'],
    },
    {
      'id': 'high_iq',
      'label': '严禁降智反派与弱智误会',
      'patterns': ['高智商', '智商在线', '不降智', '不要降智', '智斗', '逻辑严密', '带脑子', '不无脑'],
      'rule': '反派与配角必须具备正常逻辑与利益动机，禁止为强行装逼制造降智挑衅或一句话就能说清的弱智误会。',
      'anti_keywords': ['找死', '区区蝼蚁', '给我废了他', '不听解释'],
    },
    {
      'id': 'no_romance',
      'label': '无女主 / 绝不恋爱脑舔狗',
      'patterns': ['无女主', '无cp', '无CP', '不要女主', '不舔狗', '不恋爱脑', '事业批', '独狼'],
      'rule': '全书保持高浓度事业线与升级主线，主角严禁因美色降智、当舔狗或被感情线拖慢核心节奏。',
      'anti_keywords': ['舔狗', '为了她放弃', '一时心软', '英雄救美'],
    },
    {
      'id': 'fast_pacing',
      'label': '拒绝慢热注水 / 黄金开篇快兑现',
      'patterns': ['不水', '节奏快', '开局', '爽文', '不拖沓', '停不下来', '熬夜看', '通宵'],
      'rule': '前3章必须完成世界观切入、核心冲突与金手指首次兑现，严禁大段静态背景说明书和无推进日常水字数。',
      'anti_keywords': ['话分两头', '说起这片大陆', '几千年前'],
    },
    {
      'id': 'no_harem',
      'label': '拒绝无脑种马后宫 / 单女主或纯爽',
      'patterns': ['单女主', '无后宫', '不后宫', '不要后宫', '纯爱', '1v1'],
      'rule': '女性角色须有独立弧光与功能价值，严禁见一个收一个的花瓶工具人后宫写法。',
      'anti_keywords': ['收入后宫', '投怀送抱', '绝色佳人'],
    },
    {
      'id': 'no_suppression',
      'label': '拒绝憋屈压战力 / 爽点延迟不过章',
      'patterns': ['无敌', '不憋屈', '不窝囊', '爽到底', '碾压', '打脸', '不吃瘪', '一路横推'],
      'rule': '主角遭遇打压与羞辱后必须在 1-2 章内完成实质性反击兑现，严禁连续多章吃哑巴亏或人为强行封印战力。',
      'anti_keywords': ['忍气吞声', '暂避锋芒', '只能作罢', '暗自发誓'],
    },
    {
      'id': 'original_cheat',
      'label': '金手指规则清晰 / 拒绝套壳泛滥系统',
      'patterns': ['无系统', '不要系统', '非系统', '原创金手指', '克制', '设定严谨', '升级体系'],
      'rule': '核心外挂或成长机制必须有清晰的代价、边界与推演逻辑，严禁随口开挂或无代价数值膨胀导致战力崩坏。',
      'anti_keywords': ['叮，恭喜宿主', '系统商城无限'],
    },
    {
      'id': 'strong_emotion',
      'label': '情绪张力拉满 / 拒绝平淡白开水',
      'patterns': ['虐到', '意难平', '燃', '热血', '搞笑', '沙雕', '反转', '群像'],
      'rule': '每章必须锚定一个明确的情绪峰谷（压迫→反杀 / 悬念→反转 / 痛点→共鸣），避免平铺直叙的流水账。',
      'anti_keywords': ['平静地度过', '无事发生', '转眼过去了几天'],
    },
  ];

  static const List<String> _slowExcludedPrefixes = [
    '/api/settings/logs',
    '/api/settings/test',
    '/api/settings/object-storage/sync-',
    '/api/settings/pg/',
    '/api/writer/',
    '/api/rag/fuse-books',
    '/api/projects/gacha-',
  ];

  static const List<String> _slowExcludedSubstrings = [
    'deconstruct',
    '/analyze',
    '/pitch',
    '/drought-fusion',
    '/benchmark-score',
    '/briefings/generate',
    '/auto-scan/run',
    '/sync-categories',
    '/categories/sync',
    '/generate',
    '/outline',
    '/bible',
    '/refine',
    '/polish',
    '/stream',
    '/director',
    '/audit',
    '/export',
    '/import',
  ];

  static bool isSlowLogExcludedPath(String path) {
    final p = path.trim().toLowerCase();
    if (!p.startsWith('/api/')) return true;
    for (final pref in _slowExcludedPrefixes) {
      if (p.startsWith(pref)) return true;
    }
    for (final sub in _slowExcludedSubstrings) {
      if (p.contains(sub)) return true;
    }
    return false;
  }

  Future<Database> readyDb() async {
    final database = await _db.db;
    if (_ensuredDb == database) return database;
    if (_readyFuture != null) return _readyFuture!;
    final future = () async {
      final batch = database.batch();
      batch.execute('''
        CREATE TABLE IF NOT EXISTS system_logs (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          created_at TEXT NOT NULL,
          level TEXT DEFAULT 'ERROR',
          category TEXT DEFAULT 'system',
          source TEXT DEFAULT '',
          message TEXT NOT NULL,
          detail TEXT DEFAULT '',
          context_json TEXT DEFAULT '{}'
        )
      ''');
      batch.execute(
        'CREATE INDEX IF NOT EXISTS idx_sys_logs_created ON system_logs(created_at DESC)',
      );
      batch.execute('''
        CREATE TABLE IF NOT EXISTS fanqie_drought_topics (
          topic_id TEXT PRIMARY KEY,
          title TEXT NOT NULL,
          description TEXT DEFAULT '',
          post_count INTEGER DEFAULT 0,
          post_count_text TEXT DEFAULT '',
          saved_count INTEGER DEFAULT 0,
          saved_count_text TEXT DEFAULT '',
          heat_score REAL DEFAULT 0,
          heat_text TEXT DEFAULT '',
          topic_url TEXT DEFAULT '',
          extra_metrics_json TEXT DEFAULT '{}',
          seen_count INTEGER DEFAULT 1,
          post_delta INTEGER DEFAULT 0,
          saved_delta INTEGER DEFAULT 0,
          first_seen_at TEXT NOT NULL,
          last_seen_at TEXT NOT NULL
        )
      ''');
      batch.execute('''
        CREATE TABLE IF NOT EXISTS fanqie_drought_topic_history (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          topic_id TEXT NOT NULL,
          recorded_at TEXT NOT NULL,
          post_count INTEGER DEFAULT 0,
          saved_count INTEGER DEFAULT 0,
          heat_score REAL DEFAULT 0,
          seen_count INTEGER DEFAULT 1
        )
      ''');
      batch.execute(
        'CREATE INDEX IF NOT EXISTS idx_drought_hist_topic_time ON fanqie_drought_topic_history(topic_id, recorded_at DESC)',
      );
      batch.execute('''
        CREATE TABLE IF NOT EXISTS competitor_watchlist (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          book_key TEXT NOT NULL UNIQUE,
          platform TEXT DEFAULT 'fanqie',
          book_id TEXT DEFAULT '',
          book_url TEXT DEFAULT '',
          title TEXT NOT NULL,
          author TEXT DEFAULT '',
          category TEXT DEFAULT '',
          cover_url TEXT DEFAULT '',
          board_name TEXT DEFAULT '',
          initial_rank INTEGER DEFAULT 0,
          best_rank INTEGER DEFAULT 0,
          latest_rank INTEGER DEFAULT 0,
          latest_stats TEXT DEFAULT '',
          latest_chapter TEXT DEFAULT '',
          alert_level TEXT DEFAULT 'normal',
          alert_message TEXT DEFAULT '',
          notes TEXT DEFAULT '',
          history_json TEXT DEFAULT '[]',
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      batch.execute('''
        CREATE TABLE IF NOT EXISTS daily_market_briefings (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          brief_date TEXT NOT NULL UNIQUE,
          title TEXT NOT NULL,
          summary_json TEXT DEFAULT '{}',
          report_md TEXT NOT NULL,
          mode TEXT DEFAULT 'deterministic',
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      batch.execute('''
        CREATE TABLE IF NOT EXISTS llm_usage_logs (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          tier TEXT DEFAULT 'writer',
          model TEXT DEFAULT '',
          call_type TEXT DEFAULT 'chat',
          scene TEXT DEFAULT '',
          scene_label TEXT DEFAULT '',
          scene_category TEXT DEFAULT '',
          scene_detail TEXT DEFAULT '',
          latency_ms INTEGER DEFAULT 0,
          prompt_tokens INTEGER DEFAULT 0,
          completion_tokens INTEGER DEFAULT 0,
          cached_tokens INTEGER DEFAULT 0,
          cache_creation_tokens INTEGER DEFAULT 0,
          reasoning_tokens INTEGER DEFAULT 0,
          total_tokens INTEGER DEFAULT 0,
          usage_estimated INTEGER DEFAULT 0,
          raw_usage_json TEXT DEFAULT '',
          ok INTEGER DEFAULT 1,
          error_msg TEXT DEFAULT '',
          created_at TEXT NOT NULL
        )
      ''');
      batch.execute(
        'CREATE INDEX IF NOT EXISTS idx_llm_usage_created ON llm_usage_logs(created_at DESC)',
      );
      batch.execute(
        'CREATE INDEX IF NOT EXISTS idx_llm_usage_scene ON llm_usage_logs(scene, created_at)',
      );
      batch.execute(
        'CREATE INDEX IF NOT EXISTS idx_llm_usage_model ON llm_usage_logs(model, created_at)',
      );
      await batch.commit(noResult: true);
      // Safe schema migration for existing installs missing `extra_metrics_json` / `raw_usage_json`
      try {
        final cols = await database.rawQuery('PRAGMA table_info(fanqie_drought_topics)');
        final hasExtra = cols.any((r) => (r['name'] ?? '').toString() == 'extra_metrics_json');
        if (!hasExtra) {
          await database.execute("ALTER TABLE fanqie_drought_topics ADD COLUMN extra_metrics_json TEXT DEFAULT '{}'");
        }
      } catch (_) {}
      try {
        final uCols = await database.rawQuery('PRAGMA table_info(llm_usage_logs)');
        final hasRawU = uCols.any((r) => (r['name'] ?? '').toString() == 'raw_usage_json');
        if (!hasRawU) {
          await database.execute("ALTER TABLE llm_usage_logs ADD COLUMN raw_usage_json TEXT DEFAULT ''");
        }
      } catch (_) {}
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

  String _nowIso() => DateTime.now().toIso8601String().substring(0, 19);

  // =========================================================================
  // 1. SYSTEM DIAGNOSTIC LOGS (Error / Parse / Slow Request + Redaction)
  // =========================================================================

  static String sanitizeLogText(Object? raw, {int maxLen = 8000}) {
    if (raw == null) return '';
    var s = raw.toString();
    if (s.length > maxLen) {
      s = '${s.substring(0, maxLen)}\n... [truncated, total ${s.length} chars]';
    }
    s = s.replaceAllMapped(
      RegExp(r'(Bearer\s+)[A-Za-z0-9._\-]{8,}', caseSensitive: false),
      (m) => '${m.group(1)}***REDACTED***',
    );
    s = s.replaceAll(RegExp(r'\bsk-[A-Za-z0-9_\-]{12,}\b'), '***REDACTED_KEY***');
    s = s.replaceAllMapped(
      RegExp(
        r'''((?:api_?key|secret_?key|access_?key|password|passwd|token|authorization)\s*[:=]\s*['"]?)([^'"\s,;}{]{4,})''',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}***REDACTED***',
    );
    s = s.replaceAllMapped(
      RegExp(r'(postgres(?:ql)?://[^:\s/]+:)([^@\s/]+)(@)', caseSensitive: false),
      (m) => '${m.group(1)}***REDACTED***${m.group(3)}',
    );
    s = s.replaceAllMapped(
      RegExp(r'(Cookie\s*[:=]\s*)([^\r\n]{12,})', caseSensitive: false),
      (m) => '${m.group(1)}***REDACTED_COOKIE***',
    );
    return s;
  }

  static Map<String, dynamic> _sanitizeContext(Map<String, dynamic>? ctx) {
    if (ctx == null || ctx.isEmpty) return <String, dynamic>{};
    const secretMarkers = ['password', 'secret', 'api_key', 'apikey', 'access_key', 'token', 'cookie', 'authorization', 'dsn'];
    final out = <String, dynamic>{};
    for (final e in ctx.entries.take(35)) {
      final kl = e.key.toLowerCase();
      if (secretMarkers.any((m) => kl.contains(m))) {
        out[e.key] = (e.value == null || e.value.toString().isEmpty) ? '' : '***REDACTED***';
      } else if (e.value is num || e.value is bool) {
        out[e.key] = e.value;
      } else {
        out[e.key] = sanitizeLogText(e.value, maxLen: 1000);
      }
    }
    return out;
  }

  Future<int> recordLog(
    String message, {
    String level = 'ERROR',
    String category = '',
    String source = 'mobile_app',
    String detail = '',
    Map<String, dynamic>? context,
  }) async {
    try {
      final db = await readyDb();
      final now = _nowIso();
      var lv = level.trim().toUpperCase();
      if (!const {'DEBUG', 'INFO', 'WARNING', 'PARSE', 'SLOW', 'ERROR', 'CRITICAL'}.contains(lv)) {
        lv = 'ERROR';
      }
      var cat = category.trim().toLowerCase();
      if (cat.isEmpty) {
        final blob = '${source.toLowerCase()} ${message.toLowerCase()}';
        if (blob.contains('parse') || blob.contains('解析') || blob.contains('json') || blob.contains('乱码')) {
          cat = 'parse_error';
          if (lv == 'WARNING') lv = 'PARSE';
        } else if (lv == 'SLOW' || blob.contains('慢请求')) {
          cat = 'slow_request';
        } else if (source.contains('crawler') || source.contains('rank') || source.contains('drought')) {
          cat = 'crawler';
        } else if (source.contains('llm')) {
          cat = 'llm';
        } else {
          cat = 'system';
        }
      }
      final cleanMsg = sanitizeLogText(message, maxLen: 1200).trim();
      final cleanDetail = sanitizeLogText(detail, maxLen: 10000);
      final cleanCtx = _sanitizeContext(context);
      final id = await db.insert('system_logs', {
        'created_at': now,
        'level': lv,
        'category': cat,
        'source': source.length > 100 ? source.substring(0, 100) : source,
        'message': cleanMsg.isEmpty ? '未知系统错误' : cleanMsg,
        'detail': cleanDetail,
        'context_json': jsonEncode(cleanCtx),
      });
      if (id % 50 == 0) {
        await db.execute(
          'DELETE FROM system_logs WHERE id NOT IN (SELECT id FROM system_logs ORDER BY id DESC LIMIT ?)',
          [_maxDbLogRows],
        );
      }
      return id;
    } catch (_) {
      return 0;
    }
  }

  Future<Map<String, dynamic>> listLogs({
    String level = '',
    String category = '',
    String q = '',
    String sortBy = 'recent',
    int limit = 120,
    int offset = 0,
  }) async {
    final db = await readyDb();
    final cap = limit.clamp(1, 500);
    final off = offset < 0 ? 0 : offset;
    final where = <String>[];
    final args = <Object?>[];
    if (level.isNotEmpty && level.toLowerCase() != 'all') {
      where.add('UPPER(level) = ?');
      args.add(level.trim().toUpperCase());
    }
    if (category.isNotEmpty && category.toLowerCase() != 'all') {
      where.add('LOWER(category) = ?');
      args.add(category.trim().toLowerCase());
    }
    if (q.trim().isNotEmpty) {
      final like = '%${q.trim()}%';
      where.add('(message LIKE ? OR source LIKE ? OR detail LIKE ? OR context_json LIKE ?)');
      args.addAll([like, like, like, like]);
    }
    final whereSql = where.isEmpty ? null : where.join(' AND ');
    final cntRows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM system_logs${whereSql == null ? '' : ' WHERE $whereSql'}',
      args,
    );
    final total = (cntRows.first['c'] as num?)?.toInt() ?? 0;
    final fetchCap = sortBy == 'slowest' ? (cap * 3).clamp(1, 500) : cap;
    final fetchOff = sortBy == 'slowest' ? 0 : off;
    final rows = await db.query(
      'system_logs',
      where: whereSql,
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'id DESC',
      limit: fetchCap,
      offset: fetchOff,
    );

    final lvRows = await db.rawQuery('SELECT UPPER(level) AS lv, COUNT(*) AS c FROM system_logs GROUP BY UPPER(level)');
    final catRows = await db.rawQuery('SELECT LOWER(category) AS cat, COUNT(*) AS c FROM system_logs GROUP BY LOWER(category)');
    final allRows = await db.rawQuery('SELECT COUNT(*) AS c, COALESCE(MAX(id), 0) AS mid FROM system_logs');
    final allTotal = (allRows.first['c'] as num?)?.toInt() ?? 0;
    final latestId = (allRows.first['mid'] as num?)?.toInt() ?? 0;

    final items = rows.map((r) {
      Map<String, dynamic> ctx = {};
      try {
        final dec = jsonDecode((r['context_json'] ?? '{}').toString());
        if (dec is Map) ctx = Map<String, dynamic>.from(dec);
      } catch (_) {}
      double elapsedMs = 0.0;
      for (final k in const ['elapsed_ms', 'total_ms']) {
        final v = ctx[k];
        if (v is num) {
          elapsedMs = v.toDouble();
          break;
        }
      }
      return {
        'id': (r['id'] as num?)?.toInt() ?? 0,
        'created_at': (r['created_at'] ?? '').toString(),
        'level': (r['level'] ?? 'ERROR').toString(),
        'category': (r['category'] ?? 'system').toString(),
        'source': (r['source'] ?? '').toString(),
        'message': (r['message'] ?? '').toString(),
        'detail': (r['detail'] ?? '').toString(),
        'context': ctx,
        'elapsed_ms': elapsedMs,
      };
    }).toList();

    if (sortBy == 'slowest') {
      items.sort((a, b) {
        final cmp = ((b['elapsed_ms'] as num?)?.toDouble() ?? 0).compareTo(
          (a['elapsed_ms'] as num?)?.toDouble() ?? 0,
        );
        if (cmp != 0) return cmp;
        return ((b['id'] as num?)?.toInt() ?? 0).compareTo((a['id'] as num?)?.toInt() ?? 0);
      });
    }
    final sliced = sortBy == 'slowest' ? items.skip(off).take(cap).toList() : items;

    final levelCounts = <String, int>{};
    for (final r in lvRows) {
      levelCounts[(r['lv'] ?? '').toString()] = (r['c'] as num?)?.toInt() ?? 0;
    }
    final catCounts = <String, int>{};
    for (final r in catRows) {
      catCounts[(r['cat'] ?? '').toString()] = (r['c'] as num?)?.toInt() ?? 0;
    }

    return {
      'total': total,
      'all_total': allTotal,
      'latest_id': latestId,
      'level_counts': levelCounts,
      'category_counts': catCounts,
      'log_file_path': 'SQLite: moshu_writer_local.db / system_logs',
      'log_file_size': allTotal * 256,
      'items': sliced,
    };
  }

  Future<Map<String, dynamic>> getUnreadAlerts({int sinceId = 0}) async {
    final db = await readyDb();
    final rows = await db.rawQuery(
      '''
      SELECT
        COUNT(*) AS unread_count,
        COALESCE(MAX(id), 0) AS latest_alert_id,
        SUM(CASE WHEN UPPER(level) IN ('ERROR', 'CRITICAL') THEN 1 ELSE 0 END) AS error_count,
        SUM(CASE WHEN UPPER(level) = 'PARSE' OR LOWER(category) = 'parse_error' THEN 1 ELSE 0 END) AS parse_count
      FROM system_logs
      WHERE id > ? AND (UPPER(level) IN ('ERROR', 'CRITICAL', 'PARSE') OR LOWER(category) = 'parse_error')
      ''',
      [sinceId < 0 ? 0 : sinceId],
    );
    final maxRow = await db.rawQuery('SELECT COALESCE(MAX(id), 0) AS mid FROM system_logs');
    final r = rows.first;
    return {
      'unread_count': (r['unread_count'] as num?)?.toInt() ?? 0,
      'error_count': (r['error_count'] as num?)?.toInt() ?? 0,
      'parse_count': (r['parse_count'] as num?)?.toInt() ?? 0,
      'latest_alert_id': (r['latest_alert_id'] as num?)?.toInt() ?? 0,
      'latest_id': (maxRow.first['mid'] as num?)?.toInt() ?? 0,
    };
  }

  Future<int> clearLogs() async {
    final db = await readyDb();
    return db.delete('system_logs');
  }

  Future<({String content, String contentType, String filename})> exportLogs({
    String fmt = 'md',
    String level = '',
    String category = '',
    String q = '',
    int limit = 500,
  }) async {
    final data = await listLogs(level: level, category: category, q: q, limit: limit);
    final items = (data['items'] as List).cast<Map<String, dynamic>>();
    final ts = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '')
        .replaceAll('-', '')
        .split('.')
        .first;
    final cleanFmt = fmt.trim().toLowerCase();
    final env = {
      'exported_at': _nowIso(),
      'app': 'moshu-writer-assistant (Android)',
      'os': '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      'total_matched': data['total'],
      'exported_count': items.length,
      'level_counts': data['level_counts'],
      'category_counts': data['category_counts'],
    };

    if (cleanFmt == 'json') {
      return (
        content: const JsonEncoder.withIndent('  ').convert({'environment': env, 'logs': items}),
        contentType: 'application/json; charset=utf-8',
        filename: 'moshu_mobile_logs_$ts.json',
      );
    }

    if (cleanFmt == 'log' || cleanFmt == 'txt') {
      final sb = StringBuffer()
        ..writeln('=== moshu-writer-assistant Mobile Diagnostic Log (${env['exported_at']}) ===')
        ..writeln('OS: ${env['os']} | Matched: ${items.length}/${data['total']}')
        ..writeln('Level Counts: ${jsonEncode(data['level_counts'])}')
        ..writeln('=' * 72)
        ..writeln();
      for (final it in items) {
        sb.writeln('[${it['created_at']}] [${it['level']}] [${it['category']}] (${it['source']}) #${it['id']} ${it['message']}');
        if ((it['context'] as Map).isNotEmpty) {
          sb.writeln('  context: ${jsonEncode(it['context'])}');
        }
        final det = (it['detail'] ?? '').toString();
        if (det.isNotEmpty) {
          for (final ln in det.split('\n')) {
            sb.writeln('  | $ln');
          }
        }
        sb.writeln();
      }
      return (
        content: sb.toString(),
        contentType: 'text/plain; charset=utf-8',
        filename: 'moshu_mobile_logs_$ts.log',
      );
    }

    final md = StringBuffer()
      ..writeln('# 移动端系统错误与解析异常诊断报告 (${env['exported_at']})')
      ..writeln()
      ..writeln('## 环境与统计摘要')
      ..writeln('- **平台**：`${env['os']}`')
      ..writeln('- **导出条数**：`${items.length}` / 匹配 `${data['total']}`（全库 `${data['all_total']}`）')
      ..writeln('- **级别分布**：`${jsonEncode(data['level_counts'])}`')
      ..writeln('- **分类分布**：`${jsonEncode(data['category_counts'])}`')
      ..writeln()
      ..writeln('---')
      ..writeln();
    if (items.isEmpty) {
      md.writeln('（当前筛选条件下暂无异常日志记录）');
    } else {
      for (final it in items) {
        md
          ..writeln('### #${it['id']} [${it['level']}] [${it['category']}] ${it['created_at']}')
          ..writeln('- **来源**：`${it['source']}`')
          ..writeln('- **摘要**：${it['message']}');
        if ((it['context'] as Map).isNotEmpty) {
          md
            ..writeln('- **上下文**：')
            ..writeln('```json')
            ..writeln(const JsonEncoder.withIndent('  ').convert(it['context']))
            ..writeln('```');
        }
        final det = (it['detail'] ?? '').toString();
        if (det.isNotEmpty) {
          md
            ..writeln('- **详情 / 堆栈**：')
            ..writeln('```text')
            ..writeln(det)
            ..writeln('```');
        }
        md.writeln();
      }
    }
    return (
      content: md.toString(),
      contentType: 'text/markdown; charset=utf-8',
      filename: 'moshu_mobile_diagnostic_$ts.md',
    );
  }

  // =========================================================================
  // 2. FANQIE APP 14 OFFICIAL RANK BOARDS (Direct JSON API)
  // =========================================================================

  static bool isFanqieAppRankUrl(String url) {
    final low = url.toLowerCase();
    return low.contains('fqnovel.com') &&
        low.contains('bookmall') &&
        (low.contains(fqAppRankCellId) || low.contains('algo_type='));
  }

  static String buildFanqieAppRankUrl({
    String algoType = '101',
    String categoryId = '0',
    String cellGender = '1',
    int limit = 30,
  }) {
    final uri = Uri.parse(fqAppRankApiUrl).replace(queryParameters: {
      'cell_id': fqAppRankCellId,
      'aid': '1967',
      'change_type': '1',
      'algo_type': algoType,
      'support_gender_list': 'true',
      'category_id': categoryId,
      'cell_gender': cellGender,
      'offset': '0',
      'limit': limit.clamp(1, 50).toString(),
    });
    return uri.toString();
  }

  static int _parseCnMetricInt(Object? raw) {
    if (raw == null) return 0;
    if (raw is num) {
      final r = raw.round();
      return r < 0 ? 0 : r;
    }
    final s = _stripInlineTags(raw).replaceAll(',', '').trim();
    if (s.isEmpty) return 0;
    final m = RegExp(r'(\d+(?:\.\d+)?)\s*([万亿wWkK]?)').firstMatch(s);
    if (m == null) return 0;
    var val = double.tryParse(m.group(1) ?? '') ?? 0.0;
    final u = (m.group(2) ?? '').toLowerCase();
    if (u == '万' || u == 'w') {
      val *= 10000;
    } else if (u == '亿') {
      val *= 100000000;
    } else if (u == 'k') {
      val *= 1000;
    }
    return val.round() < 0 ? 0 : val.round();
  }

  static int _medianInt(List<int> vals) {
    final clean = vals.where((v) => v > 0).toList()..sort();
    if (clean.isEmpty) return 0;
    final mid = clean.length ~/ 2;
    if (clean.length.isOdd) return clean[mid];
    return ((clean[mid - 1] + clean[mid]) / 2.0).round();
  }

  static Map<String, dynamic> _extractItemProfile(Map<String, dynamic> it, String boardName) {
    Map<String, dynamic> det = {};
    final rawDet = it['detail_json'];
    if (rawDet is Map) {
      det = rawDet.map((k, v) => MapEntry(k.toString(), v));
    } else if (rawDet is String && rawDet.trimLeft().startsWith('{')) {
      try {
        final dec = jsonDecode(rawDet);
        if (dec is Map) det = dec.map((k, v) => MapEntry(k.toString(), v));
      } catch (_) {}
    }
    final statsText = (it['stats_text'] ?? '').toString();
    var wordNum = _parseCnMetricInt(det['word_num'] ?? det['word_count']);
    if (wordNum <= 0 && statsText.isNotEmpty) {
      final m = RegExp(r'(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*字').firstMatch(statsText);
      if (m != null) wordNum = _parseCnMetricInt(m.group(1));
    }
    var readNum = _parseCnMetricInt(det['read_num'] ?? det['read_count']);
    if (readNum <= 0 && statsText.isNotEmpty) {
      final m = RegExp(r'(?:在读\s*(\d+(?:\.\d+)?\s*[万亿wWkK]?)|(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*人?在读)').firstMatch(statsText);
      if (m != null) readNum = _parseCnMetricInt(m.group(1) ?? m.group(2));
    }
    var ticketNum = _parseCnMetricInt(det['ticket_num']);
    if (ticketNum <= 0 && statsText.contains('月票')) {
      final m = RegExp(r'(\d+(?:\.\d+)?\s*[万亿wWkK]?)\s*月票|月票\s*(\d+(?:\.\d+)?\s*[万亿wWkK]?)').firstMatch(statsText);
      if (m != null) ticketNum = _parseCnMetricInt(m.group(1) ?? m.group(2));
    }
    final serialCount = _parseCnMetricInt(det['serial_count']);
    var avgChapterWords = _parseCnMetricInt(det['avg_chapter_words']);
    if (avgChapterWords <= 0 && wordNum > 0 && serialCount > 0) {
      avgChapterWords = (wordNum / serialCount).round();
    }
    var updateTs = _parseCnMetricInt(det['update_ts']);
    if (updateTs > 1000000000000) updateTs = updateTs ~/ 1000;
    final authorLevel = (det['author_level'] ?? '').toString().trim();
    final isVeteranAuthor = authorLevel.contains('白金') || authorLevel.contains('大神');
    var scoreNum = double.tryParse((det['score_num'] ?? det['score'] ?? '').toString().replaceAll('分', '').trim()) ?? 0.0;
    if (scoreNum <= 0 && statsText.isNotEmpty) {
      final m = RegExp(r'(\d\.\d)\s*分').firstMatch(statsText);
      if (m != null) scoreNum = double.tryParse(m.group(1) ?? '') ?? 0.0;
    }
    if (scoreNum < 1.0 || scoreNum > 10.0) scoreNum = 0.0;
    var status = (det['status'] ?? '').toString().trim();
    if (status.isEmpty) {
      if (statsText.contains('完结') || statsText.contains('完本')) {
        status = '已完结';
      } else if (statsText.contains('连载')) {
        status = '连载中';
      }
    }
    const skipTags = {'连载中', '已完结', '完结', '完本', '连载', '免费', 'vip', '签约', '签约作品', '新书', '全部'};
    final cleanTags = <String>[];
    final seenT = <String>{};
    if (det['tags'] is List) {
      for (final rawT in det['tags'] as List) {
        final t = rawT.toString().trim();
        if (t.length < 2 || t.length > 10) continue;
        if (skipTags.contains(t.toLowerCase()) || RegExp(r'^\d+(?:\.\d+)?分?$').hasMatch(t)) continue;
        if (seenT.add(t)) cleanTags.add(t);
      }
    }
    final isNewBoard = boardName.contains('新书榜') || boardName.contains('新锐榜') || boardName.contains('黑马榜');
    final isNewBook = (wordNum > 0 && wordNum <= 300000) || (wordNum == 0 && isNewBoard && status != '已完结');
    var updateFreshness = status == '已完结' ? 'completed' : 'unknown';
    var isStalled = false;
    if (status != '已完结' && updateTs >= 1000000000) {
      final daysAgo = ((DateTime.now().millisecondsSinceEpoch ~/ 1000) - updateTs) ~/ 86400;
      if (daysAgo <= 7) {
        updateFreshness = 'active_7d';
      } else if (daysAgo <= 30) {
        updateFreshness = 'recent_30d';
      } else {
        updateFreshness = 'stalled_30d+';
        isStalled = true;
      }
    }
    return {
      'word_num': wordNum,
      'read_num': readNum,
      'ticket_num': ticketNum,
      'serial_count': serialCount,
      'avg_chapter_words': avgChapterWords,
      'score_num': scoreNum,
      'status': status,
      'author_level': authorLevel,
      'is_veteran_author': isVeteranAuthor,
      'update_ts': updateTs,
      'update_freshness': updateFreshness,
      'is_stalled': isStalled,
      'tags': cleanTags.take(8).toList(),
      'is_new_book': isNewBook,
    };
  }

  static String _fmtCnNum(Object? raw, {String suffix = ''}) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty) return '';
    if (s.contains('万') || s.contains('亿')) {
      return (suffix.isEmpty || s.endsWith(suffix)) ? s : '$s$suffix';
    }
    final n = double.tryParse(s);
    if (n == null || n <= 0) return '';
    if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)}万$suffix';
    return '${n.toInt()}$suffix';
  }

  static String _stripInlineTags(Object? raw) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty) return '';
    final clean = s.replaceAll(RegExp(r'</?(?:em|span|b|strong|mark|cite|font)\b[^>]*>', caseSensitive: false), '');
    return RankCrawlerMobileService.decodeFanqiePua(clean, context: 'rank').trim();
  }

  static const Map<String, List<String>> _newBookAggCategories = {
    '1': ['262', '257', '1', '7', '8', '37', '259', '452'],
    '0': ['3', '5', '37', '36', '452', '8'],
  };

  Future<(int statusCode, String body, List<Map<String, dynamic>> items)> _fetchSingleFanqieAppRankPage(
    http.Client client,
    String url, {
    required String algoType,
    required int topN,
  }) async {
    final uri = Uri.parse(url);
    final resp = await client.get(
      uri,
      headers: const {
        'User-Agent': 'Mozilla/5.0',
        'Accept': 'application/json, text/plain, */*',
      },
    ).timeout(const Duration(seconds: 12));
    if (resp.statusCode != 200) {
      return (resp.statusCode, '', <Map<String, dynamic>>[]);
    }
    final bodyStr = utf8.decode(resp.bodyBytes, allowMalformed: true);
    final parsed = parseFanqieAppRankJson(bodyStr, algoType: algoType, topN: algoType == '205' ? 50 : topN);
    return (resp.statusCode, bodyStr, parsed);
  }

  Future<List<Map<String, dynamic>>> fetchFanqieAppRank(String url, {int topN = 30}) async {
    final uri = Uri.parse(url);
    final algoType = uri.queryParameters['algo_type'] ?? '101';
    final categoryId = uri.queryParameters['category_id'] ?? '0';
    final cellGender = uri.queryParameters['cell_gender'] ?? '1';
    final isAuthorRank = algoType == '205';
    final effTopN = isAuthorRank ? 50 : topN.clamp(1, 50);
    final client = http.Client();
    try {
      final (statusCode, bodyStr, parsed) = await _fetchSingleFanqieAppRankPage(
        client,
        url,
        algoType: algoType,
        topN: effTopN,
      );
      if (statusCode != 200) {
        await recordLog(
          '番茄APP榜单接口返回 HTTP $statusCode',
          level: 'ERROR',
          category: 'crawler',
          source: 'MobileIntelLogService.fetchFanqieAppRank',
          context: {'url': url, 'status_code': statusCode},
        );
        throw Exception('番茄APP榜单请求失败（HTTP $statusCode）');
      }
      if (parsed.isNotEmpty) return parsed;

      // Fanqie App 新书榜 (algo_type=108) is a sub_algo_type board: category_id=0 returns empty cell_data
      // + static_configs DSL templates, while specific category_ids return live new-book rankings.
      if (algoType == '108' && (categoryId.isEmpty || categoryId == '0')) {
        final subCats = _newBookAggCategories[cellGender] ?? _newBookAggCategories['1']!;
        final subLists = await Future.wait(
          subCats.map((cid) async {
            try {
              final subUrl = buildFanqieAppRankUrl(
                algoType: '108',
                categoryId: cid,
                cellGender: cellGender,
                limit: 15,
              );
              final res = await _fetchSingleFanqieAppRankPage(client, subUrl, algoType: '108', topN: 15);
              return res.$3;
            } catch (_) {
              return <Map<String, dynamic>>[];
            }
          }),
        );
        final nonEmpty = subLists.where((l) => l.isNotEmpty).toList();
        if (nonEmpty.isNotEmpty) {
          final merged = <Map<String, dynamic>>[];
          final seen = <String>{};
          final maxDepth = nonEmpty.map((l) => l.length).reduce((a, b) => a > b ? a : b);
          for (int slot = 0; slot < maxDepth && merged.length < effTopN; slot++) {
            final slotItems = <(int, Map<String, dynamic>)>[];
            for (final lst in nonEmpty) {
              if (slot >= lst.length) continue;
              final it = lst[slot];
              final key = (it['book_id'] ?? '').toString().isNotEmpty
                  ? (it['book_id'] ?? '').toString()
                  : 'title:${it['title'] ?? ''}';
              if (seen.contains(key)) continue;
              int readN = 0;
              try {
                final det = jsonDecode((it['detail_json'] ?? '{}').toString());
                if (det is Map) readN = (det['read_num'] as num?)?.toInt() ?? 0;
              } catch (_) {}
              slotItems.add((readN, it));
            }
            slotItems.sort((a, b) => b.$1.compareTo(a.$1));
            for (final (_, it) in slotItems) {
              final key = (it['book_id'] ?? '').toString().isNotEmpty
                  ? (it['book_id'] ?? '').toString()
                  : 'title:${it['title'] ?? ''}';
              if (!seen.add(key)) continue;
              final copy = Map<String, dynamic>.from(it);
              copy['rank_num'] = merged.length + 1;
              merged.add(copy);
              if (merged.length >= effTopN) break;
            }
          }
          if (merged.isNotEmpty) return merged;
        }
      }

      final schemaHint = _summarizeFanqiePayloadSchema(bodyStr);
      await recordLog(
        '番茄APP榜单解析出 0 条作品（algo_type=$algoType）· $schemaHint',
        level: 'PARSE',
        category: 'parse_error',
        source: 'MobileIntelLogService.fetchFanqieAppRank',
        detail: bodyStr.length > 2000 ? bodyStr.substring(0, 2000) : bodyStr,
        context: {'url': url, 'schema': schemaHint},
      );
      return parsed;
    } finally {
      client.close();
    }
  }

  static const List<String> _appRankListKeys = [
    'cell_data',
    'cell_book_data',
    'book_data',
    'book_list',
    'books',
    'card_list',
    'cards',
    'items',
    'sub_cell_data',
    'sub_cells',
    'cell_list',
    'rank_list',
    'tab_data',
    'tabs',
    'group_list',
    'modules',
    'data_list',
    'list',
  ];

  static const Set<String> _bookSignalKeys = {
    'book_id',
    'bookId',
    'author',
    'author_name',
    'authorName',
    'word_number',
    'word_count',
    'wordNumber',
    'book_abstract_v2',
    'abstract',
    'read_count',
    'readCount',
    'thumb_url',
    'thumb_uri',
    'thumbUri',
    'creation_status',
    'creationStatus',
    'rank_score',
    'sub_info',
    'score',
    'serial_count',
    'last_chapter_title',
  };

  static const Set<String> _skipRecursiveKeys = {
    'cell_url',
    'url',
    'schema',
    'schema_url',
    'jump_url',
    'share_url',
    'open_url',
    'web_url',
    'h5_url',
    'icon',
    'icon_url',
    'filter_list',
    'category_list',
    'gender_list',
    'static_configs',
    'rank_with_category_data',
    'sub_info_list',
    'style',
    'biz_config_ctx_info',
    'rootElement',
    'ConfigValue',
    'reportMapper',
    'paramsMapper',
    'schemaParamMapper',
    'extraParamsMapper',
    'displayEvent',
    'tapEvent',
    'longPressEvent',
    'componentConfig',
    'labelConfig',
    'layoutConfig',
    'imageConfig',
  };

  static bool _isTemplatePlaceholder(Object? raw) {
    if (raw is! String) return true;
    final s = raw.trim();
    if (s.isEmpty) return true;
    if (s.startsWith('{') || s.startsWith('[') || s.startsWith('#') || s.startsWith(r'$')) return true;
    if (s.contains("'key':") || s.contains('"key":') || s.contains('#book_name') || s.contains('#book_id')) return true;
    return false;
  }

  static String _scalarStr(Object? raw) {
    if (raw is String) return raw;
    if (raw is num) return raw.toString();
    return '';
  }

  static dynamic _tryDecodeNestedJson(Object? raw) {
    if (raw is! String) return null;
    final s = raw.trim();
    if (s.length < 2 || (s[0] != '{' && s[0] != '[')) return null;
    try {
      return jsonDecode(s);
    } catch (_) {
      return null;
    }
  }

  static String _summarizeFanqiePayloadSchema(String rawJson) {
    try {
      final payload = jsonDecode(rawJson);
      if (payload is! Map) return 'root=${payload.runtimeType}';
      final parts = <String>['root_keys=${payload.keys.take(10).toList()}'];
      final data = payload['data'];
      if (data is Map) {
        parts.add('data_keys=${data.keys.take(12).toList()}');
        final cv = data['cell_view'];
        if (cv is Map) {
          parts.add('show_type=${cv['show_type']}');
          parts.add('cell_view_keys=${cv.keys.take(15).toList()}');
          final listLens = <String, int>{};
          for (final e in cv.entries) {
            if (e.value is List) {
              final l = e.value as List;
              listLens['${e.key}'] = l.length;
              if (l.isNotEmpty && l.first is Map) {
                final firstM = l.first as Map;
                parts.add('${e.key}[0]_keys=${firstM.keys.take(12).toList()}');
              }
            }
          }
          if (listLens.isNotEmpty) parts.add('cv_lists=$listLens');
        }
      }
      return parts.join(' | ');
    } catch (_) {
      return 'JSON解析失败';
    }
  }

  static List<(Map, Map)> _collectEntryBookPairs(Map entry, {int depth = 0}) {
    final out = <(Map, Map)>[];
    if (depth > 4) return out;
    for (final bk in const ['book_data', 'cell_book_data', 'book_list', 'books']) {
      dynamic rawB = entry[bk];
      if (rawB is String) rawB = _tryDecodeNestedJson(rawB);
      if (rawB is List) {
        for (final el in rawB) {
          dynamic cur = el;
          if (cur is String) cur = _tryDecodeNestedJson(cur);
          if (cur is Map) {
            final inner = cur['book_info'] ?? cur['book'] ?? cur;
            if (inner is Map) out.add((inner, entry));
          }
        }
      } else if (rawB is Map) {
        final inner = rawB['book_info'] ?? rawB['book'] ?? rawB;
        if (inner is Map) out.add((inner, entry));
      }
    }
    if (out.isNotEmpty) return out;
    for (final sk in const ['book_info', 'book', 'item_data']) {
      dynamic rawS = entry[sk];
      if (rawS is String) rawS = _tryDecodeNestedJson(rawS);
      if (rawS is Map &&
          (rawS['book_name'] != null || rawS['bookName'] != null || rawS['book_id'] != null || rawS['bookId'] != null)) {
        out.add((rawS, entry));
      }
    }
    if (out.isNotEmpty) return out;
    for (final nk in const ['cell_data', 'sub_cell_data', 'sub_cells', 'cell_list', 'card_list', 'cards', 'items', 'rank_list', 'tab_data', 'modules', 'list']) {
      dynamic rawN = entry[nk];
      if (rawN is String) rawN = _tryDecodeNestedJson(rawN);
      if (rawN is List) {
        for (final sub in rawN) {
          dynamic cur = sub;
          if (cur is String) cur = _tryDecodeNestedJson(cur);
          if (cur is Map) out.addAll(_collectEntryBookPairs(cur, depth: depth + 1));
        }
      } else if (rawN is Map) {
        out.addAll(_collectEntryBookPairs(rawN, depth: depth + 1));
      }
    }
    if (out.isNotEmpty) return out;
    if (entry['book_name'] != null || entry['bookName'] != null || entry['title'] != null) {
      out.add((entry, entry));
    }
    return out;
  }

  static Map<String, dynamic>? _normalizeSingleAppRankBook(
    Map book,
    Map entry, {
    required bool isAuthor,
    required Set<String> seen,
    required int rankNum,
  }) {
    final rawBid = book['book_id'] ?? book['bookId'];
    var bid = _scalarStr(rawBid).trim();
    if (bid.toLowerCase() == 'none' || (bid.isNotEmpty && _isTemplatePlaceholder(bid))) bid = '';
    final rawTitle = book['book_name'] ?? book['bookName'] ?? book['title'];
    if (rawTitle is! String || _isTemplatePlaceholder(rawTitle)) return null;
    final title = _stripInlineTags(rawTitle);
    if (title.isEmpty || _isTemplatePlaceholder(title)) return null;
    if (!isAuthor && bid.isNotEmpty && !RegExp(r'^[A-Za-z0-9_\-]{3,32}$').hasMatch(bid)) {
      bid = '';
    }
    final dkey = bid.isNotEmpty ? bid : 'author:$title';
    if (!seen.add(dkey)) return null;

    var author = _stripInlineTags(_scalarStr(book['author'] ?? book['author_name'] ?? book['authorName']));
    if (author.isNotEmpty && _isTemplatePlaceholder(author)) author = '';
    var category = _stripInlineTags(_scalarStr(book['category'] ?? book['category_name'] ?? book['categoryName']));
    if (category.isNotEmpty && _isTemplatePlaceholder(category)) category = '';
    final synopsis = _stripInlineTags(_scalarStr(book['book_abstract_v2'] ?? book['abstract'] ?? book['desc']));
    var cover = _scalarStr(book['thumb_url'] ?? book['thumb_uri'] ?? book['thumbUri'] ?? book['avatar_url'] ?? book['cover_url']).trim();
    if (cover.startsWith('//')) cover = 'https:$cover';
    if (!cover.startsWith('http')) cover = '';

    final cs = (book['creation_status'] ?? book['creationStatus'] ?? '').toString();
    final statusLbl = cs == '1' ? '连载' : ((cs == '0' || cs == '2') ? '完结' : '');
    final statusFull = statusLbl == '连载' ? '连载中' : (statusLbl == '完结' ? '已完结' : '');
    final rankScore = _stripInlineTags(book['rank_score'] ?? entry['rank_score'] ?? '');
    final subInfo = _stripInlineTags(book['sub_info'] ?? book['read_cnt_text'] ?? entry['sub_info'] ?? '');
    final scoreRaw = _stripInlineTags(book['score'] ?? '');
    final scoreNum = double.tryParse(scoreRaw) ?? 0.0;
    final rawWordVal = book['word_number'] ?? book['word_count'] ?? book['wordNumber'];
    final wordNum = _parseCnMetricInt(rawWordVal);
    final wordStr = _fmtCnNum(rawWordVal, suffix: '字');
    final readRaw = (book['read_count'] ?? book['readCount'] ?? '').toString().trim();
    var readNum = _parseCnMetricInt(readRaw);
    if (readNum <= 0 && subInfo.contains('在读')) {
      readNum = _parseCnMetricInt(subInfo);
    }
    if (readNum <= 0 && (rankScore.contains('在读') || rankScore.contains('人气'))) {
      readNum = _parseCnMetricInt(rankScore);
    }
    final readStr = _fmtCnNum(book['read_count'] ?? book['readCount'], suffix: '人在读');
    final serialCount = _parseCnMetricInt(book['serial_count'] ?? book['chapter_number'] ?? 0);
    final avgChapterWords = (wordNum > 0 && serialCount > 0) ? (wordNum / serialCount).round() : 0;
    final bookshelfNum = _parseCnMetricInt(book['add_bookshelf_count'] ?? book['shelf_count'] ?? book['collect_count'] ?? 0);
    var updateTs = _parseCnMetricInt(book['last_chapter_update_time'] ?? book['update_time'] ?? 0);
    if (updateTs > 1000000000000) updateTs = updateTs ~/ 1000;
    var createTs = _parseCnMetricInt(book['create_time'] ?? book['first_online_time'] ?? 0);
    if (createTs > 1000000000000) createTs = createTs ~/ 1000;
    final role = _stripInlineTags(book['role'] ?? '');
    final lastCh = _stripInlineTags(book['last_chapter_title'] ?? '');

    final tagsList = <String>[];
    void addTag(Object? rawT) {
      final t = _stripInlineTags(rawT);
      if (t.isEmpty || t.length > 16 || tagsList.contains(t) || tagsList.length >= 8) return;
      tagsList.add(t);
    }

    if (category.isNotEmpty) addTag(category);
    if (statusFull.isNotEmpty) addTag(statusFull);
    if (scoreRaw.isNotEmpty && scoreRaw != '0' && scoreRaw != '0.0') addTag('$scoreRaw分');
    for (final tk in const ['tags', 'tag_list', 'category_v2', 'pure_category_tags']) {
      final rawT = book[tk];
      if (rawT is String && rawT.trim().isNotEmpty) {
        final st = rawT.trim();
        if (st.startsWith('[')) {
          try {
            final arr = jsonDecode(st);
            if (arr is List) {
              for (final el in arr) {
                addTag(el is Map ? (el['Name'] ?? el['name'] ?? el['tag_name'] ?? '') : el);
              }
              continue;
            }
          } catch (_) {}
        }
        for (final seg in st.split(RegExp(r'[,，·|/、\s]+'))) {
          addTag(seg);
        }
      } else if (rawT is List) {
        for (final el in rawT) {
          addTag(el is Map ? (el['Name'] ?? el['name'] ?? el['tag_name'] ?? '') : el);
        }
      }
    }

    final detailObj = {
      'tags': tagsList,
      'word_count': wordStr,
      'word_num': wordNum,
      'status': statusFull,
      'score': scoreRaw,
      'score_num': scoreNum,
      'read_count': readRaw,
      'read_num': readNum,
      'bookshelf_num': bookshelfNum,
      'serial_count': serialCount,
      'avg_chapter_words': avgChapterWords,
      'update_ts': updateTs,
      'create_ts': createTs,
      'latest_chapter': lastCh.length > 100 ? lastCh.substring(0, 100) : lastCh,
      'role': role.length > 40 ? role.substring(0, 40) : role,
      'rank_score': rankScore,
      'sub_info': subInfo,
      'author': isAuthor ? title : author,
      'cover_url': cover,
      'is_author_rank': isAuthor || bid.isEmpty,
      'detail_enriched': synopsis.isNotEmpty || isAuthor,
    };

    final statsParts = <String>[
      if (category.isNotEmpty && !isAuthor) category,
      if (statusLbl.isNotEmpty && !isAuthor) statusLbl,
      if (rankScore.isNotEmpty) rankScore else if (subInfo.isNotEmpty) subInfo else if (readStr.isNotEmpty) readStr,
      if (scoreRaw.isNotEmpty && scoreRaw != '0' && scoreRaw != '0.0') '$scoreRaw分',
      if (wordStr.isNotEmpty) wordStr,
    ];

    return {
      'rank_num': rankNum,
      'title': title.length > 60 ? title.substring(0, 60) : title,
      'author': author.length > 40 ? author.substring(0, 40) : author,
      'category': category.length > 30 ? category.substring(0, 30) : category,
      'synopsis': synopsis.length > 1500 ? synopsis.substring(0, 1500) : synopsis,
      'book_id': bid,
      'book_url': bid.isNotEmpty ? '$fqWebBase/page/$bid' : '',
      'cover_url': cover,
      'stats_text': statsParts.join(' · '),
      'detail_json': jsonEncode(detailObj),
    };
  }

  static List<Map<String, dynamic>> parseFanqieAppRankJson(
    String rawJson, {
    String algoType = '',
    int topN = 30,
  }) {
    if (!rawJson.trimLeft().startsWith('{')) return [];
    final dynamic payload;
    try {
      payload = jsonDecode(rawJson);
    } catch (_) {
      return [];
    }
    if (payload is! Map) return [];
    final data = payload['data'];
    if (data is! Map) return [];

    final isAuthor = algoType == '205';
    final cap = topN.clamp(1, 50);
    final items = <Map<String, dynamic>>[];
    final seen = <String>{};

    // Priority 1: Structured containers (`cell_view` or `data`)
    final cellView = data['cell_view'] is Map ? data['cell_view'] as Map : data;
    final containers = <Map>[cellView, if (!identical(cellView, data)) data];

    for (final container in containers) {
      if (items.length >= cap) break;
      for (final listKey in _appRankListKeys) {
        dynamic rawList = container[listKey];
        if (rawList is String) rawList = _tryDecodeNestedJson(rawList);
        if (rawList is! List || rawList.isEmpty) continue;
        for (final entry in rawList) {
          if (items.length >= cap) break;
          dynamic cur = entry;
          if (cur is String) cur = _tryDecodeNestedJson(cur);
          if (cur is! Map) continue;
          for (final (book, parent) in _collectEntryBookPairs(cur)) {
            if (items.length >= cap) break;
            final norm = _normalizeSingleAppRankBook(
              book,
              parent,
              isAuthor: isAuthor,
              seen: seen,
              rankNum: items.length + 1,
            );
            if (norm != null) items.add(norm);
          }
        }
        if (items.isNotEmpty) return items;
      }
    }

    // Priority 2: Bounded DFS fallback for unfamiliar Fanqie cell layouts (e.g. show_type=511 新书榜)
    final stack = <(dynamic, Map)>[(data, const {})];
    int visited = 0;
    while (stack.isNotEmpty && visited < 15000 && items.length < cap) {
      final (cur, parent) = stack.removeLast();
      visited++;
      if (cur is String) {
        final nested = _tryDecodeNestedJson(cur);
        if (nested != null) stack.add((nested, parent));
        continue;
      }
      if (cur is List) {
        for (int i = cur.length - 1; i >= 0; i--) {
          final el = cur[i];
          if (el is Map || el is List || el is String) stack.add((el, parent));
        }
        continue;
      }
      if (cur is! Map) continue;

      final rawName = cur['book_name'] ?? cur['bookName'];
      final hasName = rawName is String && !_isTemplatePlaceholder(rawName);
      final hasSignal = _bookSignalKeys.any((k) {
        if (!cur.containsKey(k)) return false;
        final v = cur[k];
        if (v is num) return true;
        if (v is String) return !_isTemplatePlaceholder(v);
        return false;
      });
      if (hasName && hasSignal) {
        final norm = _normalizeSingleAppRankBook(
          cur,
          parent,
          isAuthor: isAuthor,
          seen: seen,
          rankNum: items.length + 1,
        );
        if (norm != null) {
          items.add(norm);
          continue;
        }
      }

      final entries = cur.entries.toList();
      for (int i = entries.length - 1; i >= 0; i--) {
        final e = entries[i];
        if (_skipRecursiveKeys.contains(e.key.toString())) continue;
        final v = e.value;
        if (v is Map || v is List) {
          stack.add((v, cur));
        } else if (v is String && v.length >= 2) {
          final t = v.trimLeft();
          if (t.startsWith('{') || t.startsWith('[')) stack.add((v, cur));
        }
      }
    }
    return items;
  }


  static List<Map<String, dynamic>> parseDroughtSquareJson(String body) =>
      _parseDroughtSquareJsonImpl(body);
}
