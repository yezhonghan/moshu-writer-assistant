import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../models/app_models.dart';
import 'bridge_http_helpers.dart';
import 'desktop_bridge_store.dart';
import 'llm_client_service.dart';
import 'local_db_service.dart';
import 'mobile_intel_log_service.dart';
import 'rank_crawler_mobile_service.dart';
import 'storage_export_service.dart';

/// Handles all `/api/trends/*` requests locally on Android using SQLite +
/// [RankCrawlerMobileService] + Android native WebView WAF bypass.
class BridgeTrendsHandler {
  final _db = LocalDbService.instance;
  final _store = DesktopBridgeStore.instance;
  final _crawler = RankCrawlerMobileService.instance;
  final _intel = MobileIntelLogService.instance;
  final _llm = LlmClientService.instance;

  final Map<String, Map<String, dynamic>> _batchJobs = {};
  final Set<String> _cancelledJobs = {};
  int _jobCounter = 0;

  String _bookKey(String platform, String bookId, String title) =>
      '$platform:${bookId.isNotEmpty ? bookId : title}';

  Map<String, dynamic> _serializeReport(SyncedBookReport r, {int cachedCount = 0}) {
    return {
      'id': r.id ?? 0,
      'book_key': r.bookKey,
      'platform': r.platform,
      'book_id': r.bookId,
      'book_url': r.resolvedBookUrl,
      'title': r.title,
      'author': r.author,
      'category': r.category,
      'cover_url': r.coverUrl,
      'synopsis': r.synopsis,
      'stats_text': r.statsText,
      'tags': r.tags,
      'cached_chapters_count': cachedCount,
      'rag_book_id': 0,
      'status': r.status,
      'progress': r.status == 'done' ? 100 : 0,
      'progress_detail': '',
      'chapters_analyzed': r.chaptersAnalyzed,
      'source_mode': r.sourceMode,
      'report_json': r.reportJson,
      'error_msg': '',
      'created_at': r.updatedAt,
      'updated_at': r.updatedAt,
    };
  }

  Map<String, dynamic> _serializeRankItem(MobileRankItem it) => {
        'id': it.id ?? 0,
        'list_id': it.listId,
        'rank_num': it.rankNum,
        'title': it.title,
        'author': it.author,
        'category': it.category,
        'synopsis': it.synopsis,
        'book_id': it.bookId,
        'book_url': it.resolvedBookUrl,
        'cover_url': it.coverUrl,
        'stats_text': it.statsText,
        'rag_book_id': 0,
        'chapters_analyzed': 0,
        'source_mode': '',
        'deconstruct_report': '',
        'detail_json': it.detailJson,
        'updated_at': '',
      };

  Future<MobileRankItem?> _findRankItemById(int itemId) async {
    final database = await _db.db;
    final rows = await database.query('rank_items', where: 'id = ?', whereArgs: [itemId], limit: 1);
    if (rows.isEmpty) return null;
    return MobileRankItem.fromDbMap(rows.first);
  }

  Future<String> _findRankListName(int listId) async {
    if (listId <= 0) return '';
    final database = await _db.db;
    final rows = await database.query('rank_lists', columns: ['source_name'], where: 'id = ?', whereArgs: [listId], limit: 1);
    if (rows.isEmpty) return '';
    return (rows.first['source_name'] ?? '').toString().trim();
  }

  Future<SyncedBookReport?> _findReportById(int reportId) async {
    final all = await _db.listBookReports();
    return all.where((r) => r.id == reportId).firstOrNull;
  }

  Future<bool> handle(HttpRequest req, String path, List<String> segs) async {
    final m = req.method;
    final res = req.response;
    final q = req.uri.queryParameters;

    // GET /api/trends/presets
    if (path == '/api/trends/presets' && m == 'GET') {
      final boards = RankCrawlerMobileService.presetBoards
          .map((b) => {
                'id': b.id,
                'platform': b.platform,
                'name': b.name,
                'url': b.url,
                'desc': b.groupLabel,
              })
          .toList();
      await BridgeHttp.sendJson(res, {'boards': boards});
      return true;
    }

    // GET /api/trends/fanqie-app/meta
    if (path == '/api/trends/fanqie-app/meta' && m == 'GET') {
      await BridgeHttp.sendJson(res, {
        'boards': MobileIntelLogService.fanqieAppBoards,
        'categories': MobileIntelLogService.fanqieAppCategories,
        'genders': MobileIntelLogService.fanqieAppGenders,
        'cell_id': MobileIntelLogService.fqAppRankCellId,
      });
      return true;
    }

    // ==================== BOOK DROUGHT SQUARE (/api/trends/drought/*) ====================
    if (path == '/api/trends/drought/topics' && m == 'GET') {
      final data = await _intel.listDroughtTopics(
        sortBy: q['sort'] ?? q['sort_by'] ?? 'heat',
        q: q['q'] ?? '',
        limit: int.tryParse(q['limit'] ?? '150') ?? 150,
        gender: q['gender'] ?? 'all',
      );
      await BridgeHttp.sendJson(res, data);
      return true;
    }
    if (segs.length == 5 && segs[2] == 'drought' && segs[3] == 'topics' && m == 'DELETE') {
      final tid = Uri.decodeComponent(segs[4]);
      final db = await _intel.readyDb();
      await db.delete('fanqie_drought_topic_history', where: 'topic_id = ?', whereArgs: [tid]);
      await db.delete('fanqie_drought_topics', where: 'topic_id = ?', whereArgs: [tid]);
      await BridgeHttp.sendJson(res, {'ok': true});
      return true;
    }
    if (path == '/api/trends/drought/fetch' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final data = await _intel.fetchAndRecordDroughtSquare(
        sourceUrl: body['source_url']?.toString(),
      );
      await BridgeHttp.sendJson(res, data);
      return true;
    }
    if (path == '/api/trends/drought/config' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final status = await _intel.updateDroughtConfig(
        enabled: body.containsKey('enabled') ? body['enabled'] == true : null,
        intervalSec: body['interval_sec'] is num
            ? (body['interval_sec'] as num).toInt()
            : int.tryParse((body['interval_sec'] ?? '').toString()),
        sourceUrl: body['source_url']?.toString(),
      );
      await BridgeHttp.sendJson(res, status);
      return true;
    }
    if (path == '/api/trends/drought/sync-cloud' && m == 'POST') {
      await BridgeHttp.sendJson(res, {'ok': true, 'detail': '请在设置页使用全库对象存储同步'});
      return true;
    }
    if (path == '/api/trends/drought/pull-cloud' && m == 'POST') {
      await BridgeHttp.sendJson(res, {'ok': true, 'detail': '请在设置页使用全库对象存储拉取'});
      return true;
    }
    if (segs.length == 6 && segs[2] == 'drought' && segs[3] == 'topics' && segs[5] == 'history' && m == 'GET') {
      final tid = Uri.decodeComponent(segs[4]);
      final lim = (int.tryParse(q['limit'] ?? '200') ?? 200).clamp(1, 500);
      final db = await _intel.readyDb();
      final rows = await db.query('fanqie_drought_topics', where: 'topic_id = ?', whereArgs: [tid], limit: 1);
      final hRows = await db.query(
        'fanqie_drought_topic_history',
        where: 'topic_id = ?',
        whereArgs: [tid],
        orderBy: 'id DESC',
        limit: lim,
      );
      final hist = hRows.isNotEmpty
          ? hRows.reversed
              .map((h) => {
                    'id': h['id'],
                    'topic_id': h['topic_id'],
                    'recorded_at': h['recorded_at'],
                    'post_count': h['post_count'],
                    'saved_count': h['saved_count'],
                    'heat_score': h['heat_score'],
                    'seen_count': h['seen_count'],
                  })
              .toList()
          : (rows.isEmpty
              ? <Map<String, dynamic>>[]
              : [
                  {
                    'recorded_at': rows.first['last_seen_at'],
                    'post_count': rows.first['post_count'],
                    'post_count_text': rows.first['post_count_text'],
                    'saved_count': rows.first['saved_count'],
                    'saved_count_text': rows.first['saved_count_text'],
                    'heat_score': rows.first['heat_score'],
                    'heat_text': rows.first['heat_text'],
                    'seen_count': rows.first['seen_count'],
                  }
                ]);
      await BridgeHttp.sendJson(res, {
        'topic_id': tid,
        if (rows.isNotEmpty) 'topic': rows.first,
        'history': hist,
      });
      return true;
    }
    if (segs.length == 6 && segs[2] == 'drought' && segs[3] == 'topics' && segs[5] == 'pitch' && m == 'POST') {
      final tid = Uri.decodeComponent(segs[4]);
      final db = await _intel.readyDb();
      final rows = await db.query('fanqie_drought_topics', where: 'topic_id = ?', whereArgs: [tid], limit: 1);
      if (rows.isEmpty) {
        await BridgeHttp.sendError(res, 404, '未找到该书荒话题');
        return true;
      }
      final t = rows.first;
      final settings = await _db.getSettings();
      final pitchMd = await _llm.chatCompletion(
        settings,
        [
          {'role': 'system', 'content': '你是番茄与起点资深签约主编，擅长将读者书荒需求直接转化为可落地的高留存网文立项方案。'},
          {
            'role': 'user',
            'content':
                '请围绕以下读者书荒诉求输出完整的开书立项包（3个备选爆款书名 + 核心卖点与金手指 + 黄金三章剧情钩子 + 毒点避坑清单）：\n标题：${t['title']}\n详情：${t['description']}\n热度：${t['saved_count_text']} · ${t['post_count_text']}',
          },
        ],
        tier: 'architect',
        temperature: 0.65,
        scene: 'trends.market_pitch',
        sceneDetail: '${t['title'] ?? ''}',
      );
      await BridgeHttp.sendJson(res, {
        'ok': true,
        'topic_id': tid,
        'topic_title': t['title'],
        'pitch_md': pitchMd,
        'generated_at': _store.nowIso(),
      });
      return true;
    }
    if (path == '/api/trends/drought/analyze' && m == 'POST') {
      final list = await _intel.listDroughtTopics(sortBy: 'heat', limit: 25);
      final topics = (list['topics'] as List).cast<Map<String, dynamic>>();
      if (topics.isEmpty) {
        await BridgeHttp.sendError(res, 400, '暂无书荒话题数据，请先点击立即采集');
        return true;
      }
      final lines = topics.take(20).map((t) => '- ${t['title']}（${t['saved_count_text']} / ${t['post_count_text']}）').join('\n');
      final settings = await _db.getSettings();
      final reportMd = await _llm.chatCompletion(
        settings,
        [
          {'role': 'system', 'content': '你是顶级网文市场总编，擅长从书荒广场高频求书帖提炼蓝海选题。'},
          {'role': 'user', 'content': '请根据以下番茄书荒广场实时高热话题输出《读者高热需求与开书选题报告》：\n$lines'},
        ],
        tier: 'architect',
        temperature: 0.5,
        scene: 'trends.drought_insight',
        sceneDetail: 'Top ${topics.length} 书荒话题',
      );
      await BridgeHttp.sendJson(res, {
        'ok': true,
        'topics_analyzed': topics.length,
        'report': reportMd,
        'report_md': reportMd,
        'generated_at': _store.nowIso(),
      });
      return true;
    }

    // ==================== MARKET INTELLIGENCE 2.0 (/api/trends/intel/*) ====================
    if (path == '/api/trends/intel/overview' && m == 'GET') {
      final data = await _intel.computeMarketIntelligence(
        platform: q['platform'] ?? 'all',
        limit: int.tryParse(q['limit'] ?? '20') ?? 20,
      );
      await BridgeHttp.sendJson(res, data);
      return true;
    }
    if (path == '/api/trends/intel/auto-scan/config') {
      final ov = await _intel.computeMarketIntelligence(limit: 5);
      await BridgeHttp.sendJson(res, ov['auto_scan']);
      return true;
    }
    if (path == '/api/trends/intel/auto-scan/run' && m == 'POST') {
      await BridgeHttp.sendJson(res, await _intel.runCoreRankAutoScan());
      return true;
    }
    if (path == '/api/trends/intel/poison-rules' && m == 'GET') {
      await BridgeHttp.sendJson(res, {'rules': await _intel.extractPoisonRules()});
      return true;
    }
    if (path == '/api/trends/intel/poison-rules/inject' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final pid = (body['project_id'] as num?)?.toInt() ?? 0;
      final rids = (body['rule_ids'] as List?)?.map((e) => e.toString()).toList();
      await BridgeHttp.sendJson(res, await _intel.injectPoisonRulesToProject(pid, ruleIds: rids));
      return true;
    }
    if (path == '/api/trends/intel/benchmark-score' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final data = await _intel.scoreDraftAgainstMarket(
        title: (body['title'] ?? '').toString(),
        synopsis: (body['synopsis'] ?? '').toString(),
        openingText: (body['opening_text'] ?? '').toString(),
        platform: (body['platform'] ?? 'fanqie').toString(),
        genre: (body['genre'] ?? '').toString(),
        useLlm: body['use_llm'] == true,
      );
      await BridgeHttp.sendJson(res, data);
      return true;
    }
    if (path == '/api/trends/intel/watchlist' && m == 'GET') {
      await BridgeHttp.sendJson(res, {'items': await _intel.listWatchlist()});
      return true;
    }
    if (path == '/api/trends/intel/watchlist' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      await BridgeHttp.sendJson(res, await _intel.addWatch(body));
      return true;
    }
    if (path == '/api/trends/intel/watchlist/refresh' && m == 'POST') {
      await BridgeHttp.sendJson(res, await _intel.refreshWatchlist());
      return true;
    }
    if (segs.length == 5 && segs[2] == 'intel' && segs[3] == 'watchlist' && m == 'DELETE') {
      final wid = int.tryParse(segs[4]) ?? 0;
      await BridgeHttp.sendJson(res, {'ok': await _intel.removeWatch(wid)});
      return true;
    }
    if (segs.length == 6 && segs[2] == 'intel' && segs[3] == 'watchlist' && segs[5] == 'deconstruct' && m == 'POST') {
      final wid = int.tryParse(segs[4]) ?? 0;
      final watched = await _intel.listWatchlist();
      final w = watched.where((e) => e['id'] == wid).firstOrNull;
      if (w == null) {
        await BridgeHttp.sendError(res, 404, '监控记录不存在');
        return true;
      }
      final body = await BridgeHttp.readJsonBody(req);
      final chCount = ((body['chapter_count'] as num?)?.toInt() ?? 10).clamp(1, 30);
      final settings = await _db.getSettings();
      final rep = await _crawler.deconstructRankItem(
        settings: settings,
        item: MobileRankItem(
          listId: 0,
          rankNum: (w['latest_rank'] as num?)?.toInt() ?? 1,
          title: (w['title'] ?? '').toString(),
          author: (w['author'] ?? '').toString(),
          category: (w['category'] ?? '').toString(),
          synopsis: '',
          bookId: (w['book_id'] ?? '').toString(),
          bookUrl: (w['book_url'] ?? '').toString(),
          coverUrl: (w['cover_url'] ?? '').toString(),
          statsText: (w['latest_stats'] ?? '').toString(),
          platform: (w['platform'] ?? 'fanqie').toString(),
        ),
        db: _db,
        chapterCount: chCount,
      );
      await BridgeHttp.sendJson(res, {
        'ok': true,
        'action': 'created',
        'report_id': rep.id ?? 0,
        'message': '已完成竞品《${rep.title}》AI 拆书（共 ${rep.chaptersAnalyzed} 章）',
      });
      return true;
    }
    if (path == '/api/trends/intel/drought-fusion' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final tid = (body['topic_id'] ?? '').toString();
      final extraFocus = (body['extra_focus'] ?? '').toString().trim();
      final db = await _intel.readyDb();
      final rows = await db.query('fanqie_drought_topics', where: 'topic_id = ?', whereArgs: [tid], limit: 1);
      if (rows.isEmpty) {
        await BridgeHttp.sendError(res, 400, '未找到对应书荒话题');
        return true;
      }
      final t = rows.first;
      final tTitle = (t['title'] ?? '').toString();
      final tDesc = (t['description'] ?? '').toString();
      final reps = await _db.listBookReports();
      final sourceTitles = <String>[];
      final sourceLines = <String>[];
      final scored = <(int, SyncedBookReport)>[];
      for (final r in reps) {
        final blob = '${r.title} ${r.category} ${r.synopsis}';
        var sc = 0;
        for (final ch in tTitle.split(RegExp(r'[\s，。、；！？/]+'))) {
          if (ch.length >= 2 && blob.contains(ch)) sc += 3;
        }
        scored.add((sc, r));
      }
      scored.sort((a, b) => b.$1.compareTo(a.$1));
      for (final item in scored.take(3)) {
        final r = item.$2;
        sourceTitles.add(r.title);
        final lines = <String>[];
        try {
          final dec = jsonDecode(r.reportJson);
          if (dec is Map) {
            final v = (dec['summary_verdict'] ?? '').toString().trim();
            if (v.isNotEmpty) lines.add('核心商业判断：${v.length > 180 ? v.substring(0, 180) : v}');
            final pkg = dec['commercial_packaging'];
            if (pkg is Map && (pkg['goldfinger_loop'] ?? '').toString().trim().isNotEmpty) {
              lines.add('金手指：${pkg['goldfinger_grade'] ?? ''} ${pkg['goldfinger_loop']}');
            }
            final pc = dec['pacing_and_expectation'];
            if (pc is Map && (pc['climax_cycle'] ?? '').toString().trim().isNotEmpty) {
              lines.add('节奏周期：${pc['climax_cycle']}');
            }
            final rfa = dec['reader_feedback_audit'];
            if (rfa is Map && rfa['poison_points'] is List) {
              final pp = (rfa['poison_points'] as List).take(4).map((e) => e is Map ? (e['issue'] ?? e['desc'] ?? '').toString().trim() : e.toString().trim()).where((e) => e.isNotEmpty).toList();
              if (pp.isNotEmpty) lines.add('读者毒点避坑：${pp.join('；')}');
            }
          }
        } catch (_) {}
        if (lines.isEmpty && r.synopsis.isNotEmpty) {
          lines.add(r.synopsis.length > 200 ? r.synopsis.substring(0, 200) : r.synopsis);
        }
        sourceLines.add('- 《${r.title}》（${r.category.isNotEmpty ? r.category : '未分类'}）：${lines.join(' | ')}');
      }
      final sourceBlock = sourceLines.isNotEmpty ? sourceLines.join('\n') : '- （暂无同题材已拆书样本，纯蓝海首创融合）';
      final settings = await _db.getSettings();
      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content':
                '你是顶级网文总编与融书架构师，擅长把『书荒广场真实读者痛点』与『多本在榜爆款的黄金三章结构』做结构化化学熔炼，产出可直接开书的商业方案。\n1. 赛道解耦：允许种田发育/悬疑推理/脑洞日常/情感拉扯/权谋博弈等多元节奏，严禁向非打脸赛道强行套用打脸、装逼或系统面板公式。\n2. 结构化化学反应（拒绝A设定+B背景生硬拼贴）：每套方案须明确主骨架来源（节奏周期与冲突引擎）、金手指/核心机制的代价与上限约束、融合后新增的原创矛盾，以及黄金三章的具体节拍。\n3. 毒点避坑：若样本提供了读者毒点，须在 fusion_notes 与 risk_audit 中给出具体规避措施。\n4. 严禁捏造留存率、追读率、均订、畅销榜排名等虚构商业指标；viability_score 须客观分布在 60-95 区间。\n严格返回合法 JSON: {"proposals":[{"title":"","genre":"","logline":"","goldfinger":"","conflict":"","fusion_notes":"","viability_score":82,"risk_audit":""}]}',
          },
          {
            'role': 'user',
            'content': '【目标书荒话题】$tTitle\n【读者具体诉求】$tDesc\n【作者附加偏好】${extraFocus.isNotEmpty ? extraFocus : '无'}\n\n【本地已匹配拆书样本】\n$sourceBlock\n\n请生成 3 套差异化定向融书开书方案 JSON。',
          },
        ],
        tier: 'architect',
        temperature: 0.65,
        scene: 'trends.drought_fusion',
        sceneDetail: tTitle,
      );
      final obj = BridgeHttp.extractJsonObject(raw);
      final props = obj['proposals'] is List ? obj['proposals'] as List : [];
      if (props.isEmpty) {
        await BridgeHttp.sendError(res, 400, '模型未返回有效融书方案，请检查模型配置');
        return true;
      }
      var historyId = 0;
      try {
        final sdb = await _store.readyDb();
        historyId = await sdb.insert('fusion_history', {
          'source_books_json': jsonEncode(sourceTitles),
          'extra_focus': '【书荒定向融书】$tTitle${extraFocus.isNotEmpty ? ' | $extraFocus' : ''}',
          'note': 'topic_id=$tid',
          'proposals_json': jsonEncode(props),
          'created_at': _store.nowIso(),
        });
      } catch (_) {}
      await BridgeHttp.sendJson(res, {
        'ok': true,
        'history_id': historyId,
        'topic_id': tid,
        'topic_title': tTitle,
        'source_books': sourceTitles,
        'proposals': props,
        'generated_at': _store.nowIso(),
      });
      return true;
    }
    if (path == '/api/trends/intel/briefings' && m == 'GET') {
      final lim = int.tryParse(q['limit'] ?? '14') ?? 14;
      var items = await _intel.listDailyBriefings(limit: lim);
      final today = DateTime.now().toIso8601String().substring(0, 10);
      if (!items.any((b) => b['brief_date'] == today)) {
        try {
          final b = await _intel.generateDailyBriefing(useLlm: false, forceRefresh: false);
          items = [b, ...items.where((x) => x['brief_date'] != today)];
        } catch (_) {}
      }
      await BridgeHttp.sendJson(res, {'briefings': items.take(lim).toList()});
      return true;
    }
    if (path == '/api/trends/intel/briefings/generate' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final b = await _intel.generateDailyBriefing(
        useLlm: body['use_llm'] == true,
        forceRefresh: body['force_refresh'] != false,
      );
      await BridgeHttp.sendJson(res, b);
      return true;
    }

    // GET/POST /api/trends/categories
    if (path == '/api/trends/categories' && m == 'GET') {
      await BridgeHttp.sendJson(res, await _crawler.getPlatformCategories(_db));
      return true;
    }
    if (path == '/api/trends/categories/sync' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final pf = (body['platform'] ?? 'all').toString();
      await BridgeHttp.sendJson(res, await _crawler.syncPlatformCategories(_db, platform: pf));
      return true;
    }

    // GET /api/trends/lists
    if (path == '/api/trends/lists' && m == 'GET') {
      final lists = await _db.listRankLists();
      final out = <Map<String, dynamic>>[];
      for (final rl in lists) {
        final items = rl.id != null ? await _db.listRankItems(rl.id!, fallbackPlatform: rl.platform) : <MobileRankItem>[];
        var searchMeta = rl.id != null ? _crawler.getSearchMetaForList(rl.id!) : null;
        if (searchMeta == null) {
          final lowUrl = rl.sourceUrl.toLowerCase();
          if (lowUrl.contains('/search/') && (rl.platform == 'fanqie' || lowUrl.contains('fanqienovel.com'))) {
            searchMeta = RankCrawlerMobileService.buildFanqieSearchMeta(rl.sourceUrl);
          } else if (lowUrl.contains('/so/') && (rl.platform == 'qidian' || lowUrl.contains('qidian.com'))) {
            searchMeta = RankCrawlerMobileService.parseQidianSearchMeta('', rl.sourceUrl);
          }
        }
        out.add({
          'id': rl.id ?? 0,
          'source_name': rl.sourceName,
          'url': rl.sourceUrl,
          'platform': rl.platform,
          'top_n': items.length,
          'status_code': 200,
          'notice': '成功扫榜 Top ${items.length}（HTTP 200）',
          'trend_report': '',
          'items': items.map(_serializeRankItem).toList(),
          if (searchMeta != null) 'search_meta': searchMeta,
          'created_at': rl.createdAt,
        });
      }
      await BridgeHttp.sendJson(res, out);
      return true;
    }

    // POST /api/trends/fetch
    if (path == '/api/trends/fetch' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final sourceName = (body['source_name'] ?? '官方榜单').toString();
      final url = (body['url'] ?? '').toString().trim();
      var platform = (body['platform'] ?? 'auto').toString();
      final topN = ((body['top_n'] as num?)?.toInt() ?? 20).clamp(1, 30);
      if (platform == 'auto') {
        if (url.contains('qidian.com')) {
          platform = 'qidian';
        } else if (url.contains('fanqienovel.com') || MobileIntelLogService.isFanqieAppRankUrl(url)) {
          platform = 'fanqie';
        } else {
          platform = 'custom';
        }
      }
      final uri = Uri.tryParse(url);
      final boardPath = uri?.path ?? '/';
      final matched = RankCrawlerMobileService.presetBoards.where((b) => b.url == url).firstOrNull;
      final board = matched ??
          PresetRankBoard(
            id: 'custom_${url.hashCode}',
            platform: platform,
            groupKey: 'custom',
            groupLabel: '自定义',
            name: sourceName,
            shortName: sourceName,
            path: boardPath,
            fullUrl: url,
          );
      try {
        final sw = Stopwatch()..start();
        final listId = await _crawler.fetchAndSaveBoard(board, _db, topN: topN);
        sw.stop();
        final items = await _db.listRankItems(listId, fallbackPlatform: platform);
        final searchMeta = _crawler.getSearchMetaForList(listId);
        await BridgeHttp.sendJson(res, {
          'id': listId,
          'source_name': board.name,
          'url': board.url,
          'platform': platform,
          'top_n': topN,
          'status_code': 200,
          'notice': '成功扫榜 Top ${items.length}（HTTP 200，耗时 ${sw.elapsedMilliseconds} ms）',
          'trend_report': '',
          'items': items.map(_serializeRankItem).toList(),
          if (searchMeta != null) 'search_meta': searchMeta,
          'created_at': _store.nowIso(),
        });
      } catch (e) {
        await BridgeHttp.sendError(res, 400, e.toString().replaceFirst('Exception: ', ''));
      }
      return true;
    }

    // POST /api/trends/ingest-raw
    if (path == '/api/trends/ingest-raw' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final url = (body['url'] ?? '').toString().trim();
      final sourceName = ((body['source_name'] ?? '').toString().trim().isNotEmpty)
          ? body['source_name'].toString().trim()
          : (url.isNotEmpty ? url : '浏览器采集榜单');
      final rawContent = (body['raw_content'] ?? '').toString().trim();
      final topN = ((body['top_n'] as num?)?.toInt() ?? 20).clamp(1, 100);
      var platform = (body['platform'] ?? 'auto').toString().trim().toLowerCase();
      if (platform.isEmpty || platform == 'auto') {
        if (url.contains('qidian.com')) {
          platform = 'qidian';
        } else if (url.contains('fanqienovel.com') || MobileIntelLogService.isFanqieAppRankUrl(url)) {
          platform = 'fanqie';
        } else {
          platform = 'custom';
        }
      }
      List<Map<String, dynamic>> itemsData = [];
      if (rawContent.isNotEmpty) {
        if (platform == 'fanqie') {
          itemsData = RankCrawlerMobileService.parseFanqieRankHtml(rawContent, topN: topN);
        } else if (platform == 'qidian') {
          itemsData = RankCrawlerMobileService.parseQidianRankHtml(rawContent, topN: topN);
        } else {
          itemsData = RankCrawlerMobileService.parseFanqieRankHtml(rawContent, topN: topN);
          if (itemsData.isEmpty) {
            itemsData = RankCrawlerMobileService.parseQidianRankHtml(rawContent, topN: topN);
          }
        }
      }
      final rawLinks = body['captured_links'];
      if (itemsData.isEmpty && rawLinks is List && rawLinks.isNotEmpty) {
        final seen = <String>{};
        for (final entry in rawLinks) {
          if (entry is! Map) continue;
          final linkTitle = (entry['title'] ?? '').toString().trim();
          final linkUrl = (entry['url'] ?? '').toString().trim();
          if (linkTitle.length < 2 || !seen.add(linkTitle)) continue;
          final bidM = RegExp(r'/(?:page|book)/(\d+)').firstMatch(linkUrl);
          itemsData.add({
            'rank_num': itemsData.length + 1,
            'title': linkTitle,
            'author': '',
            'category': '',
            'synopsis': '',
            'book_id': bidM?.group(1) ?? '',
            'book_url': linkUrl,
            'cover_url': '',
            'stats_text': '',
          });
          if (itemsData.length >= topN) break;
        }
      }
      if (itemsData.isEmpty && rawContent.isNotEmpty) {
        final lines = rawContent
            .replaceAll(RegExp(r'<[^>]+>'), '\n')
            .split('\n')
            .map((l) => l.trim())
            .where((l) => l.length >= 2 && l.length <= 45)
            .toList();
        for (final line in lines.take(topN)) {
          final cleanTitle = line.replaceFirst(RegExp(r'^\d+[\.、\s]+'), '').replaceAll(RegExp(r'[《》]'), '').trim();
          if (cleanTitle.length < 2) continue;
          itemsData.add({
            'rank_num': itemsData.length + 1,
            'title': cleanTitle,
            'author': '',
            'category': '',
            'synopsis': '',
            'book_id': '',
            'book_url': url,
            'cover_url': '',
            'stats_text': '',
          });
        }
      }
      final listId = await _db.saveRankListWithItems(
        sourceName: sourceName,
        sourceUrl: url,
        platform: platform,
        items: itemsData,
      );
      final savedItems = await _db.listRankItems(listId, fallbackPlatform: platform);
      await BridgeHttp.sendJson(res, {
        'id': listId,
        'source_name': sourceName,
        'url': url,
        'platform': platform,
        'top_n': topN,
        'status_code': 200,
        'notice': '已从采集文本解析 Top ${savedItems.length} 书籍',
        'trend_report': '',
        'items': savedItems.map(_serializeRankItem).toList(),
        'created_at': _store.nowIso(),
      });
      return true;
    }

    // GET /api/trends/lists/:id
    if (segs.length == 4 && segs[2] == 'lists' && m == 'GET') {
      final lid = int.tryParse(segs[3]) ?? 0;
      final lists = await _db.listRankLists();
      final rl = lists.where((x) => x.id == lid).firstOrNull;
      if (rl == null) {
        await BridgeHttp.sendError(res, 404, '榜单不存在');
        return true;
      }
      final items = await _db.listRankItems(lid, fallbackPlatform: rl.platform);
      final searchMeta = _crawler.getSearchMetaForList(lid);
      await BridgeHttp.sendJson(res, {
        'id': rl.id ?? 0,
        'source_name': rl.sourceName,
        'url': rl.sourceUrl,
        'platform': rl.platform,
        'top_n': items.length,
        'item_count': items.length,
        'status_code': 200,
        'notice': '成功扫榜 Top ${items.length}（HTTP 200）',
        'trend_report': '',
        'items': items.map(_serializeRankItem).toList(),
        'search_meta': searchMeta,
        'created_at': rl.createdAt,
      });
      return true;
    }

    // DELETE /api/trends/lists/:id
    if (segs.length == 4 && segs[2] == 'lists' && m == 'DELETE') {
      final lid = int.tryParse(segs[3]) ?? 0;
      if (lid > 0) await _db.deleteRankList(lid);
      await BridgeHttp.sendJson(res, {'ok': true});
      return true;
    }

    // POST /api/trends/lists/:id/batch-deconstruct
    if (segs.length == 5 && segs[2] == 'lists' && segs[4] == 'batch-deconstruct' && m == 'POST') {
      final lid = int.tryParse(segs[3]) ?? 0;
      final body = await BridgeHttp.readJsonBody(req);
      final chCount = ((body['chapter_count'] as num?)?.toInt() ?? 3).clamp(1, 30);
      final reqIds = (body['item_ids'] as List?)?.map((e) => (e as num).toInt()).toSet();
      final topN = (body['top_n'] as num?)?.toInt();
      final allItems = await _db.listRankItems(lid);
      var targets = reqIds != null && reqIds.isNotEmpty
          ? allItems.where((it) => it.id != null && reqIds.contains(it.id)).toList()
          : allItems;
      if (topN != null && topN > 0 && targets.length > topN) {
        targets = targets.take(topN).toList();
      }
      final jobId = 'batch_${DateTime.now().millisecondsSinceEpoch}_${++_jobCounter}';
      _batchJobs[jobId] = {
        'job_id': jobId,
        'list_id': lid,
        'stage': 'running',
        'progress': 2,
        'completed': 0,
        'failed': 0,
        'total': targets.length,
        'chapter_count': chCount,
        'current_book': targets.isNotEmpty ? targets.first.title : '',
        'detail': '准备批量拆解 ${targets.length} 本作品...',
        'error': null,
      };
      await _store.createTask(
        id: jobId,
        taskType: 'batch_deconstruct',
        title: '批量拆书（${targets.length} 本 · 前$chCount章）',
        detail: '正在执行批量拆书...',
      );

      unawaited(() async {
        final settings = await _db.getSettings();
        int done = 0;
        int failed = 0;
        for (int i = 0; i < targets.length; i++) {
          if (_cancelledJobs.contains(jobId) || await _store.isTaskCancelled(jobId)) {
            _batchJobs[jobId]!['stage'] = 'cancelled';
            _batchJobs[jobId]!['detail'] = '已取消（已完成 $done/${targets.length} 本）';
            await _store.updateTask(jobId, status: 'cancelled', detail: _batchJobs[jobId]!['detail'].toString());
            return;
          }
          final it = targets[i];
          final pct = (((i) / (targets.isEmpty ? 1 : targets.length)) * 100).round().clamp(5, 96);
          _batchJobs[jobId]!['current_book'] = it.title;
          _batchJobs[jobId]!['progress'] = pct;
          _batchJobs[jobId]!['detail'] = '正在拆解 ${i + 1}/${targets.length}：《${it.title}》...';
          await _store.updateTask(jobId, progress: pct, detail: _batchJobs[jobId]!['detail'].toString());
          try {
            await _crawler.deconstructRankItem(settings: settings, item: it, db: _db, chapterCount: chCount);
            done++;
          } catch (_) {
            failed++;
          }
          _batchJobs[jobId]!['completed'] = done;
          _batchJobs[jobId]!['failed'] = failed;
        }
        _batchJobs[jobId]!['stage'] = 'done';
        _batchJobs[jobId]!['progress'] = 100;
        _batchJobs[jobId]!['detail'] = '批量拆书完成：成功 $done 本${failed > 0 ? '，失败 $failed 本' : ''}';
        await _store.updateTask(jobId, status: 'done', progress: 100, detail: _batchJobs[jobId]!['detail'].toString());
      }());

      await BridgeHttp.sendJson(res, {'job_id': jobId, 'total': targets.length, 'chapter_count': chCount});
      return true;
    }

    // GET /api/trends/jobs/:id & POST /api/trends/jobs/:id/cancel
    if (segs.length >= 4 && segs[2] == 'jobs') {
      final jobId = segs[3];
      if (segs.length == 4 && m == 'GET') {
        final job = _batchJobs[jobId];
        if (job == null) {
          await BridgeHttp.sendError(res, 404, '批量任务不存在');
        } else {
          await BridgeHttp.sendJson(res, job);
        }
        return true;
      }
      if (segs.length == 5 && segs[4] == 'cancel' && m == 'POST') {
        _cancelledJobs.add(jobId);
        await _store.updateTask(jobId, status: 'cancelled', detail: '用户已取消任务');
        await BridgeHttp.sendJson(res, {'ok': true});
        return true;
      }
    }

    // GET /api/trends/reports & /reports/:id & actions
    if (path == '/api/trends/reports' && m == 'GET') {
      var list = await _db.listBookReports();
      final pf = (q['platform'] ?? '').trim();
      final kw = (q['q'] ?? '').trim().toLowerCase();
      if (pf.isNotEmpty && pf != 'all') {
        list = list.where((r) => r.platform == pf).toList();
      }
      if (kw.isNotEmpty) {
        list = list.where((r) => '${r.title} ${r.author} ${r.category}'.toLowerCase().contains(kw)).toList();
      }
      final out = <Map<String, dynamic>>[];
      for (final r in list) {
        final cached = await _store.loadCachedChapters(r.bookKey);
        out.add(_serializeReport(r, cachedCount: cached.length));
      }
      await BridgeHttp.sendJson(res, out);
      return true;
    }

    if (path == '/api/trends/reports/batch-delete' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final ids = (body['ids'] as List?)?.map((e) => (e as num).toInt()).toList() ?? [];
      for (final id in ids) {
        await _db.deleteBookReport(id);
      }
      await BridgeHttp.sendJson(res, {'ok': true, 'deleted': ids.length});
      return true;
    }

    // Wind reports
    if (path == '/api/trends/wind-reports' && m == 'GET') {
      final list = await _db.listWindReports();
      await BridgeHttp.sendJson(
        res,
        list
            .map((w) => {
                  'id': w.id ?? 0,
                  'title': w.title,
                  'platform': w.platform,
                  'category_name': w.categoryName,
                  'source_list_id': 0,
                  'book_count': w.bookCount,
                  'deconstructed_count': w.deconstructedCount,
                  'status': 'done',
                  'progress': 100,
                  'progress_detail': '',
                  'error_msg': '',
                  'report_md': w.reportMd,
                  'created_at': w.createdAt,
                  'updated_at': w.updatedAt,
                })
            .toList(),
      );
      return true;
    }
    if (path == '/api/trends/wind-reports/batch-delete' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final ids = (body['ids'] as List?)?.map((e) => (e as num).toInt()).toList() ?? [];
      for (final id in ids) {
        await _db.deleteWindReport(id);
      }
      await BridgeHttp.sendJson(res, {'ok': true, 'deleted': ids.length});
      return true;
    }
    if (segs.length == 4 && segs[2] == 'wind-reports') {
      final wid = int.tryParse(segs[3]) ?? 0;
      if (m == 'GET') {
        final all = await _db.listWindReports();
        final w = all.where((x) => x.id == wid).firstOrNull;
        if (w == null) {
          await BridgeHttp.sendError(res, 404, '榜单风向报告不存在');
          return true;
        }
        final isSummary = req.uri.queryParameters['summary'] == 'true';
        final limit = int.tryParse(req.uri.queryParameters['limit'] ?? '0') ?? 0;
        final offset = int.tryParse(req.uri.queryParameters['offset'] ?? '0') ?? 0;
        var md = w.reportMd;
        if (!isSummary && (offset > 0 || limit > 0)) {
          final start = offset.clamp(0, md.length);
          final end = limit > 0 ? (start + limit).clamp(start, md.length) : md.length;
          md = md.substring(start, end);
        }
        await BridgeHttp.sendJson(res, {
          'id': w.id ?? 0,
          'title': w.title,
          'platform': w.platform,
          'category_name': w.categoryName,
          'source_list_id': 0,
          'book_count': w.bookCount,
          'deconstructed_count': w.deconstructedCount,
          'status': 'done',
          'progress': 100,
          'progress_detail': '',
          'error_msg': '',
          'has_report_md': w.reportMd.trim().isNotEmpty,
          if (!isSummary) 'report_md': md,
          'created_at': w.createdAt,
          'updated_at': w.updatedAt,
        });
        return true;
      }
      if (m == 'DELETE') {
        await _db.deleteWindReport(wid);
        await BridgeHttp.sendJson(res, {'ok': true});
        return true;
      }
      if (m == 'PUT') {
        final body = await BridgeHttp.readJsonBody(req);
        final title = (body['title'] ?? '').toString().trim();
        final database = await _db.db;
        await database.update('trend_wind_reports', {'title': title, 'updated_at': _store.nowIso()}, where: 'id = ?', whereArgs: [wid]);
        final all = await _db.listWindReports();
        final updated = all.where((w) => w.id == wid).firstOrNull;
        await BridgeHttp.sendJson(res, {'id': wid, 'title': updated?.title ?? title, 'report_md': updated?.reportMd ?? ''});
        return true;
      }
    }

    // POST /api/trends/analyze (Generate Wind Report)
    if (path == '/api/trends/analyze' && m == 'POST') {
      final body = await BridgeHttp.readJsonBody(req);
      final listId = (body['list_id'] as num?)?.toInt();
      final lists = await _db.listRankLists();
      final rl = listId != null ? lists.where((x) => x.id == listId).firstOrNull : (lists.isNotEmpty ? lists.first : null);
      if (rl == null || rl.id == null) {
        await BridgeHttp.sendError(res, 400, '请先扫榜后再生成风向报告');
        return true;
      }
      final items = await _db.listRankItems(rl.id!, fallbackPlatform: rl.platform);
      final settings = await _db.getSettings();
      try {
        await _crawler.generateWindReport(settings: settings, list: rl, items: items, db: _db);
        final winds = await _db.listWindReports();
        final wr = winds.isNotEmpty ? winds.first : null;
        await BridgeHttp.sendJson(res, {
          'report': wr?.reportMd ?? '',
          'status': 'done',
          'book_count': wr?.bookCount ?? items.length,
          'deconstructed_count': wr?.deconstructedCount ?? 0,
          'wind_report_id': wr?.id ?? 0,
          'title': wr?.title ?? '${rl.sourceName} · 榜单风向洞察',
        });
      } catch (e) {
        await BridgeHttp.sendError(res, 500, e.toString().replaceFirst('Exception: ', ''));
      }
      return true;
    }

    // /api/trends/items/:id/... and /api/trends/reports/:id/...
    if (segs.length >= 4 && (segs[2] == 'items' || segs[2] == 'reports')) {
      final isReport = segs[2] == 'reports';
      final targetId = int.tryParse(segs[3]) ?? 0;

      // Resolve metadata for either rank_item or book_deconstruct_report
      String platform = 'custom';
      String bookId = '';
      String bookUrl = '';
      String title = '';
      String author = '';
      String category = '';
      String synopsis = '';
      String statsText = '';
      String coverUrl = '';
      MobileRankItem? rankItem;
      SyncedBookReport? reportRec;

      if (isReport) {
        reportRec = await _findReportById(targetId);
        if (reportRec == null) {
          await BridgeHttp.sendError(res, 404, '拆书报告不存在');
          return true;
        }
        platform = reportRec.platform;
        bookId = reportRec.bookId;
        bookUrl = reportRec.resolvedBookUrl;
        title = reportRec.title;
        author = reportRec.author;
        category = reportRec.category;
        synopsis = reportRec.synopsis;
        statsText = reportRec.statsText;
        coverUrl = reportRec.coverUrl;
      } else {
        rankItem = await _findRankItemById(targetId);
        if (rankItem == null) {
          await BridgeHttp.sendError(res, 404, '榜单书籍不存在');
          return true;
        }
        platform = rankItem.platform;
        bookId = rankItem.bookId;
        bookUrl = rankItem.resolvedBookUrl;
        title = rankItem.title;
        author = rankItem.author;
        category = rankItem.category;
        synopsis = rankItem.synopsis;
        statsText = rankItem.statsText;
        coverUrl = rankItem.coverUrl;
      }

      final bk = _bookKey(platform, bookId, title);

      // GET/DELETE /api/trends/reports/:id
      if (isReport && segs.length == 4) {
        if (m == 'GET') {
          final cached = await _store.loadCachedChapters(bk);
          await BridgeHttp.sendJson(res, _serializeReport(reportRec!, cachedCount: cached.length));
          return true;
        }
        if (m == 'DELETE') {
          await _db.deleteBookReport(targetId);
          await BridgeHttp.sendJson(res, {'ok': true});
          return true;
        }
      }

      final sub = segs.length >= 5 ? segs[4] : '';

      // GET /detail (Full book detail parity with Desktop: multi-line synopsis, tags, word_count, status, latest_chapter + SQLite cache)
      if (sub == 'detail' && m == 'GET') {
        final forceRefresh = q['force_refresh'] == 'true';
        final listName = rankItem != null ? await _findRankListName(rankItem.listId) : '';
        final resolvedSourceName = listName.isNotEmpty
            ? listName
            : (platform == 'qidian' ? '起点中文网' : (platform == 'fanqie' ? '番茄小说网' : '官方榜单'));

        String cleanLegacyStats(String raw) {
          var s = raw
              .replaceAll(RegExp(r'@font-face\{[^}]*\}', caseSensitive: false), '')
              .replaceAll(RegExp(r'@font-face[\s\S]*', caseSensitive: false), '')
              .replaceAll('&#183;', '·')
              .replaceAll('&middot;', '·')
              .trim();
          return s;
        }

        List<String> cleanTags(List<String> rawTags) {
          return rawTags
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty && !RegExp(r'^[·•‧・|/\\\-—.,，、\s]+$').hasMatch(e))
              .toList();
        }

        final cleanedStats = cleanLegacyStats(statsText);
        var detailCache = forceRefresh ? null : await _store.loadBookDetailCache(bk);
        final cachedSynCheck = (detailCache?['synopsis'] ?? '').toString().trim();
        final legacySingleLineFanqie = platform == 'fanqie' &&
            cachedSynCheck.isNotEmpty &&
            !cachedSynCheck.contains('\n') &&
            detailCache?['synopsis_fmt_v'] != 2;
        final cacheNeedsRefresh = detailCache == null ||
            detailCache['detail_enriched'] != true ||
            legacySingleLineFanqie ||
            (platform == 'fanqie' && RankCrawlerMobileService.isIncompleteFanqieSynopsis(cachedSynCheck)) ||
            ((detailCache['latest_chapter'] ?? '').toString().trim() == '欢迎收藏');
        if (!cacheNeedsRefresh) {
          final cachedSyn = platform == 'fanqie'
              ? RankCrawlerMobileService.stripFanqieSeoPrefix(cachedSynCheck)
              : cachedSynCheck;
          final cachedTags = cleanTags(
            (detailCache['tags'] as List?)?.map((e) => e.toString()).toList() ?? <String>[],
          );
          final cachedAuthor = (detailCache['author'] ?? '').toString().trim();
          final cachedCover = (detailCache['cover_url'] ?? '').toString().trim();
          final cachedStats = cleanLegacyStats((detailCache['stats_text'] ?? '').toString());
          await BridgeHttp.sendJson(res, {
            'item_id': targetId,
            'rank_num': rankItem?.rankNum ?? 1,
            'title': title,
            'author': author.isNotEmpty ? author : cachedAuthor,
            'category': category,
            'synopsis': cachedSyn.isNotEmpty ? cachedSyn : synopsis,
            'stats_text': cleanedStats.length >= cachedStats.length ? cleanedStats : cachedStats,
            'book_id': bookId,
            'book_url': bookUrl,
            'cover_url': coverUrl.isNotEmpty ? coverUrl : cachedCover,
            'platform': platform,
            'source_name': resolvedSourceName,
            'tags': cachedTags.isNotEmpty ? cachedTags : (category.isNotEmpty ? [category] : <String>[]),
            'word_count': (detailCache['word_count'] ?? '').toString(),
            'status': (detailCache['status'] ?? '').toString(),
            'latest_chapter': (detailCache['latest_chapter'] ?? '').toString(),
            'detail_enriched': true,
          });
          return true;
        }

        final fetched = (bookId.isNotEmpty || bookUrl.isNotEmpty)
            ? await _crawler.fetchBookDetail(platform: platform, bookId: bookId, bookUrl: bookUrl)
            : <String, dynamic>{};

        final fetchedSynRaw = (fetched['synopsis'] ?? '').toString().trim();
        final fetchedSyn = platform == 'fanqie'
            ? RankCrawlerMobileService.stripFanqieSeoPrefix(fetchedSynRaw)
            : fetchedSynRaw;
        final curSyn = platform == 'fanqie'
            ? RankCrawlerMobileService.stripFanqieSeoPrefix(synopsis)
            : synopsis;
        final looksTruncated = curSyn.endsWith('...') ||
            curSyn.endsWith('…') ||
            curSyn.length < 60 ||
            synopsis.startsWith('番茄小说提供') ||
            synopsis.contains('精彩小说尽在番茄小说网');
        final prefersFormatted = fetchedSyn.contains('\n') &&
            !curSyn.contains('\n') &&
            fetchedSyn.replaceAll(RegExp(r'\s+'), '').length >= (curSyn.replaceAll(RegExp(r'\s+'), '').length - 12);
        final fullSynopsis = fetchedSyn.isNotEmpty && (fetchedSyn.length > curSyn.length || looksTruncated || prefersFormatted)
            ? fetchedSyn
            : curSyn;

        final fetchedTags = cleanTags(
          (fetched['tags'] as List?)?.map((e) => e.toString()).toList() ?? <String>[],
        );
        final wordCount = (fetched['word_count'] ?? '').toString().trim();
        final rawRead = (fetched['read_count'] ?? '').toString().replaceAll(RegExp(r'^[|\s]+|[|\s]+$'), '').trim();
        final readCount = RegExp(r'^(在读|人在读)?[：:]?$').hasMatch(rawRead) ? '' : rawRead;
        final statusStr = (fetched['status'] ?? '').toString().trim();
        final latestChapter = (fetched['latest_chapter'] ?? '').toString().trim();
        final fetchedAuthor = (fetched['author'] ?? '').toString().trim();
        final fetchedCover = (fetched['cover_url'] ?? '').toString().trim();

        var mergedStats = RankCrawlerMobileService.cleanRankStatsText(cleanedStats);
        if ((mergedStats.isEmpty || mergedStats == '连载中' || mergedStats == '已完结') &&
            (readCount.isNotEmpty || latestChapter.isNotEmpty)) {
          final parts = <String>[
            if (statusStr.isNotEmpty) statusStr else if (mergedStats.isNotEmpty) mergedStats,
            if (readCount.isNotEmpty) (readCount.contains('在读') ? readCount : '在读：$readCount'),
            if (latestChapter.isNotEmpty) latestChapter,
          ];
          if (parts.isNotEmpty) mergedStats = RankCrawlerMobileService.cleanRankStatsText(parts.join(' · '));
        }

        final enriched = (fetchedSyn.isNotEmpty && fullSynopsis != synopsis) ||
            fetchedTags.isNotEmpty ||
            wordCount.isNotEmpty ||
            latestChapter.isNotEmpty;

        if (enriched || fetchedSyn.isNotEmpty) {
          final cacheObj = <String, dynamic>{
            'synopsis': fullSynopsis,
            'synopsis_fmt_v': 2,
            'tags': fetchedTags,
            'word_count': wordCount,
            'read_count': readCount,
            'status': statusStr,
            'latest_chapter': latestChapter,
            'author': fetchedAuthor,
            'cover_url': fetchedCover,
            'stats_text': mergedStats,
            'detail_enriched': true,
          };
          await _store.saveBookDetailCache(bk, cacheObj);
          final rankItemId = rankItem?.id;
          if (rankItemId != null && fullSynopsis.isNotEmpty) {
            try {
              final database = await _db.db;
              await database.update(
                'rank_items',
                {
                  'synopsis': fullSynopsis.length > 1500 ? fullSynopsis.substring(0, 1500) : fullSynopsis,
                  if (mergedStats.length > statsText.length) 'stats_text': mergedStats,
                },
                where: 'id = ?',
                whereArgs: [rankItemId],
              );
            } catch (_) {}
          }
        }

        final fetchNotice = (fetched['notice'] ?? '').toString().trim();
        await BridgeHttp.sendJson(res, {
          'item_id': targetId,
          'rank_num': rankItem?.rankNum ?? 1,
          'title': title,
          'author': author.isNotEmpty ? author : fetchedAuthor,
          'category': category,
          'synopsis': fullSynopsis,
          'stats_text': mergedStats,
          'book_id': bookId,
          'book_url': bookUrl,
          'cover_url': coverUrl.isNotEmpty ? coverUrl : fetchedCover,
          'platform': platform,
          'source_name': resolvedSourceName,
          'tags': fetchedTags.isNotEmpty ? fetchedTags : (category.isNotEmpty ? [category] : <String>[]),
          'word_count': wordCount,
          'status': statusStr,
          'latest_chapter': latestChapter,
          'detail_enriched': enriched,
          if (fetchNotice.isNotEmpty) 'notice': fetchNotice,
          if (fetched['risk_blocked'] == true) 'risk_blocked': true,
        });
        return true;
      }

      // GET /reviews (SQLite-cached, fast Fanqie/Qidian paginated reviews matching Desktop)
      if (sub == 'reviews' && m == 'GET') {
        final forceRefresh = q['force_refresh'] == 'true';
        final offset = int.tryParse(q['offset'] ?? '0') ?? 0;
        final sort = (q['sort'] ?? 'hot').toString();

        Map<String, dynamic> formatReviewsResp(
          List<Map<String, dynamic>> rows, {
          String notice = '',
          bool hasMore = false,
          int nextOffset = 0,
          int totalRemote = 0,
        }) {
          final pos = rows.where((r) => r['sentiment'] == 'positive').toList();
          final neg = rows.where((r) => r['sentiment'] == 'negative').toList();
          final rated = rows.map((r) => (r['rating'] as num?)?.toDouble() ?? 0.0).where((v) => v > 0).toList();
          final avgRating = rated.isEmpty
              ? 0.0
              : double.parse((rated.reduce((a, b) => a + b) / rated.length).toStringAsFixed(2));
          return {
            'book_key': bk,
            'platform': platform,
            'total_count': rows.length,
            'total_remote': totalRemote > rows.length ? totalRemote : rows.length,
            'positive_count': pos.length,
            'negative_count': neg.length,
            'avg_rating': avgRating,
            'has_more': hasMore,
            'next_offset': nextOffset > 0 ? nextOffset : rows.length,
            'notice': notice,
            'reviews': rows,
            'top_positive': pos.take(12).toList(),
            'top_negative': neg.take(12).toList(),
          };
        }

        if (!forceRefresh && offset == 0) {
          final cachedRev = await _store.loadBookReviews(bk, limit: 300);
          if (cachedRev.isNotEmpty) {
            await BridgeHttp.sendJson(
              res,
              formatReviewsResp(
                cachedRev,
                hasMore: (platform == 'fanqie' || platform == 'qidian') && cachedRev.length < 200,
                nextOffset: cachedRev.length,
                totalRemote: cachedRev.length,
              ),
            );
            return true;
          }
        }

        final page = await _crawler.fetchBookReviews(platform: platform, bookId: bookId, offset: offset, sort: sort);
        final mapped = page.reviews
            .map((r) => <String, dynamic>{
                  'review_id': r.reviewId,
                  'author': r.author,
                  'rating': r.rating,
                  'likes': r.likes,
                  'sentiment': r.sentiment,
                  'title': '',
                  'content': r.content,
                  'created_at': r.createdAt,
                })
            .toList();
        if (mapped.isNotEmpty) {
          await _store.saveBookReviews(bk, platform, mapped, replaceAll: forceRefresh && offset == 0);
          final persisted = await _store.loadBookReviews(bk, limit: 400);
          await BridgeHttp.sendJson(
            res,
            formatReviewsResp(
              persisted,
              hasMore: page.hasMore,
              nextOffset: page.nextOffset > persisted.length ? page.nextOffset : persisted.length,
              totalRemote: page.totalRemote,
            ),
          );
          return true;
        }

        final existing = await _store.loadBookReviews(bk, limit: 400);
        await BridgeHttp.sendJson(
          res,
          formatReviewsResp(
            existing,
            notice: page.notice,
            hasMore: false,
            nextOffset: existing.length,
            totalRemote: page.totalRemote,
          ),
        );
        return true;
      }

      // GET /toc (Standalone fast TOC fetch — 1 single HTTP request, zero full-chapter blocking!)
      if (sub == 'toc' && m == 'GET') {
        final forceRefresh = q['force_refresh'] == 'true';
        var tocList = await _store.loadTocCache(bk);
        // Auto-heal legacy polluted TOC caches:
        // 1) Qidian VIP-included >200 chapters
        // 2) Qidian legacy flat "正文" cache where 作品相关/感谢单章 occupied slot 1..3
        // 3) Fanqie "最近更新" mistakenly placed in slot 1
        final hasLegacyRelatedInStory = platform == 'qidian' &&
            tocList.length > 20 &&
            tocList.take(3).any((e) {
              if (e['is_related'] == true) return false;
              final vol = (e['volume'] ?? '').toString().trim();
              final t = (e['title'] ?? '').toString();
              return (vol.isEmpty || vol == '正文') &&
                  RegExp(r'感谢|致谢|请假|感言|说明|公告|预告|百盟').hasMatch(t);
            });
        final isLegacyPolluted = (platform == 'qidian' && tocList.length > 200) ||
            hasLegacyRelatedInStory ||
            (tocList.isNotEmpty && (tocList.first['title'] ?? '').toString().contains('最近更新'));
        if (tocList.isEmpty || forceRefresh || isLegacyPolluted) {
          final freshToc = await _crawler.fetchBookToc(platform: platform, bookId: bookId, maxChapters: 500);
          if (freshToc.isNotEmpty) {
            await _store.saveTocCache(bk, freshToc);
            tocList = freshToc;
          }
        }
        final cachedChapters = await _store.loadCachedChapters(bk);
        final cachedByNum = {for (final c in cachedChapters) (c['chapter_num'] as num?)?.toInt() ?? 0: c};

        if (tocList.isEmpty && cachedChapters.isNotEmpty) {
          tocList = cachedChapters
              .map((c) => <String, dynamic>{
                    'chapter_num': c['chapter_num'],
                    'chapter_id': (c['chapter_id'] ?? '').toString(),
                    'title': (c['title'] ?? '').toString(),
                    'url': '',
                    'volume': '正文',
                    'is_related': false,
                  })
              .toList();
        }

        final mismatchedNums = <int>[];
        final enrichedToc = tocList.map((entry) {
          final cnum = (entry['chapter_num'] as num?)?.toInt() ?? 0;
          final tocTitle = (entry['title'] ?? '').toString();
          final hit = cachedByNum[cnum];
          final compatible = hit != null &&
              RankCrawlerMobileService.titlesCompatible(tocTitle, (hit['title'] ?? '').toString());
          if (hit != null && !compatible && cnum > 0) {
            mismatchedNums.add(cnum);
          }
          final cachedCharCnt = compatible ? ((hit['char_count'] as num?)?.toInt() ?? 0) : 0;
          final ssrWordCnt = (entry['word_count'] as num?)?.toInt() ?? 0;
          return {
            'chapter_num': cnum,
            'title': tocTitle,
            'volume': (entry['volume'] ?? '').toString(),
            'is_related': entry['is_related'] == true,
            'cached': compatible,
            'char_count': cachedCharCnt,
            'word_count': cachedCharCnt > 0 ? cachedCharCnt : ssrWordCnt,
            'publish_time': (entry['publish_time'] ?? '').toString(),
          };
        }).toList();

        if (mismatchedNums.isNotEmpty) {
          await _store.deleteCachedChapters(bk, chapterNums: mismatchedNums);
        }

        final relatedCnt = enrichedToc.where((e) => e['is_related'] == true).length;
        final cachedCnt = enrichedToc.where((e) => e['cached'] == true).length;
        final tocPacing = RankCrawlerMobileService.computeTocPacingMetrics(enrichedToc);
        await BridgeHttp.sendJson(res, {
          'book_key': bk,
          'title': title,
          'author': author,
          'category': category,
          'stats_text': statsText,
          'platform': platform,
          'book_id': bookId,
          'book_url': bookUrl,
          'source_mode': 'online_free_chapters',
          'total_free_chapters': enrichedToc.length - relatedCnt,
          'total_toc_chapters': enrichedToc.length,
          'related_chapters_count': relatedCnt,
          'cached_chapters_count': cachedCnt,
          'toc_pacing': tocPacing,
          'toc': enrichedToc,
        });
        return true;
      }

      // GET /chapters, /chapters/download, /chapters/:cnum, /chapters/:cnum/comments
      if (sub == 'chapters') {
        // GET /chapters/download
        if (segs.length == 6 && segs[5] == 'download' && m == 'GET') {
          final fmt = (q['format'] ?? 'txt').toLowerCase() == 'md' ? 'md' : 'txt';
          final allFree = q['all_free'] == 'true';
          final chCount = int.tryParse(q['chapter_count'] ?? '20') ?? 20;
          final includeReviews = q['include_reviews'] == 'true';

          var tocList = await _store.loadTocCache(bk);
          if (tocList.isEmpty && bookId.isNotEmpty) {
            tocList = await _crawler.fetchBookToc(platform: platform, bookId: bookId, maxChapters: 500);
            if (tocList.isNotEmpty) await _store.saveTocCache(bk, tocList);
          }
          final storyToc = tocList.where((e) => e['is_related'] != true).toList();
          final pool = storyToc.isNotEmpty ? storyToc : tocList;
          final limit = allFree || chCount <= 0
              ? (pool.isNotEmpty ? pool.length.clamp(1, 300) : 100)
              : chCount.clamp(1, 300);

          var cached = await _store.loadCachedChapters(bk);
          final cachedMap = {for (final c in cached) (c['chapter_num'] as num?)?.toInt() ?? 0: c};
          if (pool.isNotEmpty && bookId.isNotEmpty) {
            final wanted = pool.take(limit).toList();
            final toFetch = wanted.where((e) {
              final cn = (e['chapter_num'] as num?)?.toInt() ?? 0;
              final hit = cachedMap[cn];
              if (hit == null) return true;
              return !RankCrawlerMobileService.titlesCompatible(
                (e['title'] ?? '').toString(),
                (hit['title'] ?? '').toString(),
              );
            }).toList();
            const batchSize = 3;
            for (int start = 0; start < toFetch.length; start += batchSize) {
              final end = (start + batchSize).clamp(0, toFetch.length);
              final slice = toFetch.sublist(start, end);
              final fetched = await Future.wait(
                slice.map((entry) async {
                  final cn = (entry['chapter_num'] as num?)?.toInt() ?? 1;
                  final cid = (entry['chapter_id'] ?? '').toString();
                  final sample = await _crawler.fetchSingleChapter(
                    platform: platform,
                    bookId: bookId,
                    chapterId: cid,
                    chapterUrl: (entry['url'] ?? '').toString(),
                    chapterNum: cn,
                    title: (entry['title'] ?? '第$cn章').toString(),
                  );
                  if (sample == null) return null;
                  return <String, dynamic>{
                    'chapter_num': sample.chapterNum,
                    'chapter_id': cid,
                    'title': sample.title,
                    'content': sample.content,
                    'char_count': sample.charCount,
                    'source_mode': 'online_free_chapters',
                  };
                }),
              );
              final nonNull = fetched.whereType<Map<String, dynamic>>().toList();
              if (nonNull.isNotEmpty) {
                await _store.saveCachedChapters(bk, nonNull);
              }
            }
            cached = await _store.loadCachedChapters(bk);
          } else if (cached.length < limit && bookId.isNotEmpty) {
            final fetched = await _crawler.fetchFreeChapters(platform: platform, bookId: bookId, maxChapters: limit);
            if (fetched.isNotEmpty) {
              await _store.saveCachedChapters(
                bk,
                fetched
                    .map((c) => {
                          'chapter_num': c.chapterNum,
                          'title': c.title,
                          'content': c.content,
                          'char_count': c.charCount,
                          'source_mode': 'online_free_chapters',
                        })
                    .toList(),
              );
              cached = await _store.loadCachedChapters(bk);
            }
          }
          final wantedNums = pool.isNotEmpty
              ? pool.take(limit).map((e) => (e['chapter_num'] as num?)?.toInt() ?? 0).toSet()
              : null;
          final chosen = wantedNums != null
              ? cached.where((c) => wantedNums.contains((c['chapter_num'] as num?)?.toInt() ?? 0)).toList()
              : (allFree ? cached : cached.take(limit).toList());
          if (chosen.isEmpty) {
            await BridgeHttp.sendError(res, 404, '暂未拉取到本书公开免费章节');
            return true;
          }
          List<MobileBookReview> reviews = const [];
          if (includeReviews && bookId.isNotEmpty) {
            final rp = await _crawler.fetchBookReviews(platform: platform, bookId: bookId);
            reviews = rp.reviews;
          }
          final samples = chosen
              .map((c) => MobileChapterSample(
                    chapterNum: (c['chapter_num'] as num?)?.toInt() ?? 1,
                    title: (c['title'] ?? '').toString(),
                    content: (c['content'] ?? '').toString(),
                    charCount: (c['char_count'] as num?)?.toInt() ?? 0,
                  ))
              .toList();
          final txt = RankCrawlerMobileService.buildExportText(
            title: title,
            author: author,
            category: category,
            bookUrl: bookUrl,
            chapters: samples,
            reviews: reviews,
            includeReviews: includeReviews,
          );
          final safeAuthor = author.trim().isEmpty ? '未知作者' : author.trim();
          final suffix = includeReviews ? '-含书评' : '';
          final fname = '$title-$safeAuthor-${samples.length}章$suffix.$fmt';
          res.statusCode = 200;
          res.headers.contentType = ContentType('text', fmt == 'md' ? 'markdown' : 'plain', charset: 'utf-8');
          res.headers.set('Content-Disposition', "attachment; filename*=UTF-8''${Uri.encodeComponent(fname)}");
          res.add(utf8.encode(txt));
          await res.close();
          return true;
        }

        // GET /chapters (batch — fetches ONLY missing/stale free story chapters concurrently, preserving chapter_id)
        if (segs.length == 5 && m == 'GET') {
          final allFree = q['all_free'] == 'true';
          final forceFetch = q['force_fetch'] == 'true';
          final fetchIfMissing = q['fetch_if_missing'] != 'false';
          final chCount = int.tryParse(q['chapter_count'] ?? '10') ?? 10;

          var tocList = await _store.loadTocCache(bk);
          if ((tocList.isEmpty || forceFetch) && fetchIfMissing) {
            final freshToc = await _crawler.fetchBookToc(platform: platform, bookId: bookId, maxChapters: 500);
            if (freshToc.isNotEmpty) {
              await _store.saveTocCache(bk, freshToc);
              tocList = freshToc;
            }
          }

          if (forceFetch) {
            await _store.deleteCachedChapters(bk);
          }

          final storyToc = tocList.where((e) => e['is_related'] != true).toList();
          final pool = storyToc.isNotEmpty ? storyToc : tocList;
          final targetN = allFree || chCount <= 0
              ? (pool.isNotEmpty ? pool.length.clamp(1, 300) : 100)
              : chCount.clamp(1, 300);

          var cached = await _store.loadCachedChapters(bk);
          final cachedMap = {for (final c in cached) (c['chapter_num'] as num?)?.toInt() ?? 0: c};

          if (fetchIfMissing && pool.isNotEmpty) {
            final wanted = pool.take(targetN).toList();
            final toFetch = wanted.where((e) {
              final cn = (e['chapter_num'] as num?)?.toInt() ?? 0;
              if (forceFetch) return true;
              final hit = cachedMap[cn];
              if (hit == null) return true;
              return !RankCrawlerMobileService.titlesCompatible(
                (e['title'] ?? '').toString(),
                (hit['title'] ?? '').toString(),
              );
            }).toList();

            const batchSize = 3;
            for (int start = 0; start < toFetch.length; start += batchSize) {
              final end = (start + batchSize).clamp(0, toFetch.length);
              final slice = toFetch.sublist(start, end);
              final fetched = await Future.wait(
                slice.map((entry) async {
                  final cn = (entry['chapter_num'] as num?)?.toInt() ?? 1;
                  final cid = (entry['chapter_id'] ?? '').toString();
                  final sample = await _crawler.fetchSingleChapter(
                    platform: platform,
                    bookId: bookId,
                    chapterId: cid,
                    chapterUrl: (entry['url'] ?? '').toString(),
                    chapterNum: cn,
                    title: (entry['title'] ?? '第$cn章').toString(),
                  );
                  if (sample == null) return null;
                  return <String, dynamic>{
                    'chapter_num': sample.chapterNum,
                    'chapter_id': cid,
                    'title': sample.title,
                    'content': sample.content,
                    'char_count': sample.charCount,
                    'source_mode': 'online_free_chapters',
                  };
                }),
              );
              final nonNull = fetched.whereType<Map<String, dynamic>>().toList();
              if (nonNull.isNotEmpty) {
                await _store.saveCachedChapters(bk, nonNull);
              }
            }
            cached = await _store.loadCachedChapters(bk);
          }

          final tocTitleByNum = {
            for (final e in tocList) (e['chapter_num'] as num?)?.toInt() ?? 0: (e['title'] ?? '').toString()
          };
          final validCached = tocList.isEmpty
              ? cached
              : cached.where((c) {
                  final cn = (c['chapter_num'] as num?)?.toInt() ?? 0;
                  final exp = tocTitleByNum[cn];
                  if (exp == null) return false;
                  return RankCrawlerMobileService.titlesCompatible(exp, (c['title'] ?? '').toString());
                }).toList();
          final wantedNums = pool.isNotEmpty
              ? pool.take(targetN).map((e) => (e['chapter_num'] as num?)?.toInt() ?? 0).toSet()
              : null;
          final slice = (!fetchIfMissing || wantedNums == null)
              ? (allFree ? validCached : validCached.take(targetN).toList())
              : validCached.where((c) => wantedNums.contains((c['chapter_num'] as num?)?.toInt() ?? 0)).toList();
          final totalChars = slice.fold<int>(0, (s, c) => s + ((c['char_count'] as num?)?.toInt() ?? 0));
          await BridgeHttp.sendJson(res, {
            'book_key': bk,
            'title': title,
            'author': author,
            'category': category,
            'stats_text': statsText,
            'platform': platform,
            'book_id': bookId,
            'book_url': bookUrl,
            'source_mode': 'online_free_chapters',
            'all_free': allFree,
            'chapters_count': slice.length,
            'total_chars': totalChars,
            'chapters': slice,
          });
          return true;
        }

        // GET /chapters/:cnum (On-demand single-chapter fast fetch — 1 single HTTP request!)
        if (segs.length == 6 && m == 'GET') {
          final cnum = int.tryParse(segs[5]) ?? 1;
          final forceFetch = q['force_fetch'] == 'true';
          var tocList = await _store.loadTocCache(bk);
          final cachedTocEntry = tocList.where((e) => (e['chapter_num'] as num?)?.toInt() == cnum).firstOrNull;
          final expectedTitle = (cachedTocEntry?['title'] ?? '').toString();

          var cached = await _store.loadCachedChapters(bk);
          var hit = cached.where((c) => (c['chapter_num'] as num?)?.toInt() == cnum).firstOrNull;
          final hitMismatch = hit != null &&
              expectedTitle.isNotEmpty &&
              !RankCrawlerMobileService.titlesCompatible(expectedTitle, (hit['title'] ?? '').toString());
          if (hit == null || forceFetch || hitMismatch) {
            if (tocList.isEmpty || forceFetch) {
              final freshToc = await _crawler.fetchBookToc(platform: platform, bookId: bookId, maxChapters: 500);
              if (freshToc.isNotEmpty) {
                await _store.saveTocCache(bk, freshToc);
                tocList = freshToc;
              }
            }
            final tocEntry = tocList.where((e) => (e['chapter_num'] as num?)?.toInt() == cnum).firstOrNull;
            if (tocEntry != null) {
              final cid = (tocEntry['chapter_id'] ?? '').toString();
              final sample = await _crawler.fetchSingleChapter(
                platform: platform,
                bookId: bookId,
                chapterId: cid,
                chapterUrl: (tocEntry['url'] ?? '').toString(),
                chapterNum: cnum,
                title: (tocEntry['title'] ?? '第$cnum章').toString(),
              );
              if (sample != null) {
                await _store.saveCachedChapters(bk, [
                  {
                    'chapter_num': sample.chapterNum,
                    'chapter_id': cid,
                    'title': sample.title,
                    'content': sample.content,
                    'char_count': sample.charCount,
                    'source_mode': 'online_free_chapters',
                  }
                ]);
                cached = await _store.loadCachedChapters(bk);
                hit = cached.where((c) => (c['chapter_num'] as num?)?.toInt() == cnum).firstOrNull;
              } else if (hitMismatch) {
                hit = null;
              }
            } else if (hitMismatch) {
              hit = null;
            }
          }
          if (hit == null) {
            await BridgeHttp.sendError(res, 404, '暂未抓到第 $cnum 章正文');
            return true;
          }
          await BridgeHttp.sendJson(res, {
            'book_key': bk,
            'source_mode': 'online_free_chapters',
            'chapter': hit,
          });
          return true;
        }

        // GET /chapters/:cnum/comments & /chapters/:cnum/comments/:paraIndex (Qidian real paragraph comments)
        if (segs.length >= 7 && segs[6] == 'comments' && m == 'GET') {
          final cnum = int.tryParse(segs[5]) ?? 1;
          final forceRefresh = q['force_refresh'] == 'true';

          // Resolve chapter_id from cached chapters or TOC cache
          Future<String> resolveChapterId() async {
            final cachedCh = await _store.loadCachedChapters(bk);
            final chHit = cachedCh.where((c) => (c['chapter_num'] as num?)?.toInt() == cnum).firstOrNull;
            final fromCh = (chHit?['chapter_id'] ?? '').toString().trim();
            if (fromCh.isNotEmpty) return fromCh;
            final tocList = await _store.loadTocCache(bk);
            final tocHit = tocList.where((e) => (e['chapter_num'] as num?)?.toInt() == cnum).firstOrNull;
            return (tocHit?['chapter_id'] ?? '').toString().trim();
          }

          // Sub-route: GET /chapters/:cnum/comments/:paraIndex (single paragraph paginated comments)
          if (segs.length == 8) {
            final paraIdx = int.tryParse(segs[7]) ?? 0;
            final segIdParam = int.tryParse(q['segment_id'] ?? '0') ?? 0;
            final page = (int.tryParse(q['page'] ?? '1') ?? 1).clamp(1, 50);
            final pageSize = (int.tryParse(q['page_size'] ?? '20') ?? 20).clamp(10, 50);
            final sort = (q['sort'] ?? 'hot').toString() == 'latest' ? 'latest' : 'hot';

            if (platform != 'qidian') {
              await BridgeHttp.sendJson(res, {
                'para_index': paraIdx,
                'segment_id': segIdParam,
                'comment_count': 0,
                'sentiment': 'neutral',
                'top_comments': <dynamic>[],
                'page': page,
                'sort': sort,
                'has_more': false,
              });
              return true;
            }

            final existingRows = await _store.loadChapterComments(bk, cnum);
            final matched = existingRows.where((r) => (r['para_index'] as num?)?.toInt() == paraIdx).firstOrNull;
            final existingCnt = (matched?['comment_count'] as num?)?.toInt() ?? 0;
            final existingList = (matched?['top_comments'] as List?)?.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList() ?? [];
            final effSeg = segIdParam != 0
                ? segIdParam
                : ((matched?['segment_id'] as num?)?.toInt() ?? (paraIdx >= 0 ? paraIdx + 1 : -1));

            if (page == 1 &&
                sort == 'hot' &&
                !forceRefresh &&
                matched != null &&
                existingList.isNotEmpty &&
                (existingList.length >= (existingCnt > 0 ? (existingCnt < pageSize ? existingCnt : pageSize) : 1) ||
                    existingList.length >= 15)) {
              await BridgeHttp.sendJson(res, {
                ...matched,
                'page': 1,
                'sort': 'hot',
                'has_more': existingCnt > existingList.length,
              });
              return true;
            }

            final cid = ((matched?['chapter_id'] ?? '').toString().trim().isNotEmpty)
                ? matched!['chapter_id'].toString().trim()
                : await resolveChapterId();
            if (bookId.isEmpty || cid.isEmpty) {
              await BridgeHttp.sendJson(res, {
                'para_index': paraIdx,
                'segment_id': effSeg,
                'comment_count': existingCnt,
                'sentiment': matched?['sentiment'] ?? 'neutral',
                'top_comments': existingList,
                'page': page,
                'sort': sort,
                'has_more': false,
              });
              return true;
            }

            final fetched = await _crawler.fetchQidianSegmentComments(
              bookId: bookId,
              chapterId: cid,
              segmentId: effSeg,
              page: page,
              pageSize: pageSize,
              sort: sort,
            );
            final cnt = existingCnt > fetched.comments.length ? existingCnt : fetched.comments.length;
            final sent = RankCrawlerMobileService.classifyParagraphComments(
              fetched.comments.isNotEmpty ? fetched.comments : existingList,
              cnt,
            );

            if (sort == 'hot' && fetched.comments.isNotEmpty) {
              final seenC = <String>{};
              final merged = <Map<String, dynamic>>[];
              final src = (page == 1 && forceRefresh) ? fetched.comments : [...existingList, ...fetched.comments];
              for (final cm in src) {
                final k = (cm['id'] ?? cm['content'] ?? '').toString();
                if (seenC.add(k)) merged.add(cm);
              }
              merged.sort((a, b) => (((b['likes'] as num?)?.toInt() ?? 0) - ((a['likes'] as num?)?.toInt() ?? 0)));
              await _store.saveChapterComments(
                bk,
                cnum,
                cid,
                [
                  {
                    'para_index': paraIdx,
                    'segment_id': effSeg,
                    'comment_count': cnt,
                    'top_comments': merged.take(60).toList(),
                    'sentiment': sent,
                  }
                ],
                replaceChapter: false,
              );
            }

            final returned = fetched.comments.isNotEmpty ? fetched.comments : (page == 1 ? existingList : const <Map<String, dynamic>>[]);
            final hasMore = fetched.hasMore || (cnt > 0 && page * pageSize < cnt && returned.length >= pageSize);
            await BridgeHttp.sendJson(res, {
              'para_index': paraIdx,
              'segment_id': effSeg,
              'comment_count': cnt,
              'sentiment': sent,
              'top_comments': returned,
              'page': page,
              'sort': sort,
              'has_more': hasMore,
            });
            return true;
          }

          // Chapter-level paragraph comments summary: GET /chapters/:cnum/comments
          if (platform == 'fanqie') {
            await BridgeHttp.sendJson(res, {
              'book_key': bk,
              'platform': platform,
              'chapter_num': cnum,
              'chapter_id': '',
              'supported': false,
              'total_comments': 0,
              'hot_paragraphs_count': 0,
              'notice': '番茄网页端未开放本章段评接口，已在书籍详情卡与拆书报告中提供全书热评/差评分析。',
              'paragraphs': <dynamic>[],
            });
            return true;
          }
          if (platform != 'qidian') {
            await BridgeHttp.sendJson(res, {
              'book_key': bk,
              'platform': platform,
              'chapter_num': cnum,
              'chapter_id': '',
              'supported': false,
              'total_comments': 0,
              'hot_paragraphs_count': 0,
              'notice': '当前平台暂不支持章节段评抓取。',
              'paragraphs': <dynamic>[],
            });
            return true;
          }

          if (!forceRefresh) {
            final cachedCmts = await _store.loadChapterComments(bk, cnum);
            if (cachedCmts.isNotEmpty) {
              final totalC = cachedCmts.fold<int>(0, (s, x) => s + ((x['comment_count'] as num?)?.toInt() ?? 0));
              final hotC = cachedCmts.where((x) => ((x['comment_count'] as num?)?.toInt() ?? 0) >= 5 || (x['top_comments'] as List).isNotEmpty).length;
              await BridgeHttp.sendJson(res, {
                'book_key': bk,
                'platform': platform,
                'chapter_num': cnum,
                'chapter_id': (cachedCmts.first['chapter_id'] ?? '').toString(),
                'supported': true,
                'total_comments': totalC,
                'hot_paragraphs_count': hotC,
                'notice': '',
                'paragraphs': cachedCmts,
              });
              return true;
            }
          }

          final cid = await resolveChapterId();
          if (bookId.isEmpty || cid.isEmpty) {
            await BridgeHttp.sendJson(res, {
              'book_key': bk,
              'platform': platform,
              'chapter_num': cnum,
              'chapter_id': cid,
              'supported': true,
              'total_comments': 0,
              'hot_paragraphs_count': 0,
              'notice': '缺少起点章节 ID，点击「重抓」同步目录后即可拉取本章说段评。',
              'paragraphs': <dynamic>[],
            });
            return true;
          }

          final fetchedRows = await _crawler.fetchQidianChapterComments(bookId: bookId, chapterId: cid, topHotParas: 5);
          if (fetchedRows.isEmpty) {
            await BridgeHttp.sendJson(res, {
              'book_key': bk,
              'platform': platform,
              'chapter_num': cnum,
              'chapter_id': cid,
              'supported': true,
              'total_comments': 0,
              'hot_paragraphs_count': 0,
              'notice': '本章暂无公开段评数据或会话未就绪，可点击刷新重试。',
              'paragraphs': <dynamic>[],
            });
            return true;
          }

          await _store.saveChapterComments(bk, cnum, cid, fetchedRows, replaceChapter: forceRefresh);
          final persisted = await _store.loadChapterComments(bk, cnum);
          final totalC = persisted.fold<int>(0, (s, x) => s + ((x['comment_count'] as num?)?.toInt() ?? 0));
          final hotC = persisted.where((x) => ((x['comment_count'] as num?)?.toInt() ?? 0) >= 5 || (x['top_comments'] as List).isNotEmpty).length;
          await BridgeHttp.sendJson(res, {
            'book_key': bk,
            'platform': platform,
            'chapter_num': cnum,
            'chapter_id': cid,
            'supported': true,
            'total_comments': totalC,
            'hot_paragraphs_count': hotC,
            'notice': '',
            'paragraphs': persisted,
          });
          return true;
        }
      }

      // POST /comments/prefetch
      if (sub == 'comments' && segs.length == 6 && segs[5] == 'prefetch' && m == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        final fmt = (body['format'] ?? 'txt').toString();
        final chCount = (body['chapter_count'] as num?)?.toInt() ?? 20;
        final allFree = body['all_free'] == true;
        final tid = 'prefetch_${DateTime.now().millisecondsSinceEpoch}';
        final dlUrl =
            '/api/trends/${isReport ? 'reports' : 'items'}/$targetId/chapters/download?format=$fmt&chapter_count=$chCount&all_free=$allFree&include_reviews=true&skip_prefetch=true';
        final safeAuthor = author.trim().isEmpty ? '未知作者' : author.trim();
        final fname = '$title-$safeAuthor-${allFree ? '全部' : chCount}章-含书评.$fmt';
        await _store.createTask(id: tid, taskType: 'export_comments_prefetch', title: '导出《$title》TXT+书评');
        await _store.updateTask(
          tid,
          status: 'done',
          progress: 100,
          detail: '《$title》书评与正文已就绪，点击即可下载',
          result: {'download_url': dlUrl, 'filename': fname},
        );
        await BridgeHttp.sendJson(res, {'task_id': tid, 'status': 'done', 'title': '导出《$title》TXT+书评'});
        return true;
      }

      // POST /deconstruct or /continue or /retry
      if ((sub == 'deconstruct' || sub == 'continue' || sub == 'retry') && m == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        final existing = reportRec ??
            await _db.findExistingBookReport(
              platform: platform,
              bookId: bookId,
              title: title,
              author: author,
            );
        if (sub == 'retry' && existing != null && existing.status == 'done' && existing.chaptersAnalyzed > 0) {
          await BridgeHttp.sendError(
            res,
            400,
            '《${existing.title}》已拆至第 ${existing.chaptersAnalyzed} 章，同一本书不能从头重拆，请从第 ${existing.chaptersAnalyzed + 1} 章起继续追加。',
          );
          return true;
        }
        final settings = await _db.getSettings();
        if (sub == 'continue') {
          if (existing == null) {
            await BridgeHttp.sendError(res, 404, '未找到可续拆的历史报告');
            return true;
          }
          final addN = ((body['add_chapters'] ?? body['chapter_count']) as num?)?.toInt() ?? 5;
          try {
            final rep = await _crawler.continueBookReport(
              settings: settings,
              existingReport: existing,
              db: _db,
              addChapters: addN,
            );
            await BridgeHttp.sendJson(res, {
              'item_id': targetId,
              'report_id': rep.id ?? existing.id ?? targetId,
              'status': 'done',
              'action': 'continued',
              'title': rep.title,
              'chapter_count': rep.chaptersAnalyzed,
            });
          } catch (e) {
            await BridgeHttp.sendError(res, 500, e.toString().replaceFirst('Exception: ', ''));
          }
          return true;
        }

        final chCount = ((body['chapter_count'] ?? body['add_chapters']) as num?)?.toInt() ?? 3;
        if (existing != null && existing.status == 'done' && existing.chaptersAnalyzed >= chCount && existing.reportJson.trim().isNotEmpty) {
          await BridgeHttp.sendJson(res, {
            'item_id': targetId,
            'report_id': existing.id ?? targetId,
            'status': 'done',
            'already_deconstructed': true,
            'reused_existing': true,
            'action': 'reused_existing',
            'title': existing.title,
            'chapter_count': existing.chaptersAnalyzed,
            'next_start_chapter': existing.chaptersAnalyzed + 1,
            'message': '《${existing.title}》此前已拆至第 ${existing.chaptersAnalyzed} 章，不能重复重拆；请直接续拆第 ${existing.chaptersAnalyzed + 1} 章起内容。',
          });
          return true;
        }

        final effectiveItem = rankItem ??
            MobileRankItem(
              listId: 0,
              rankNum: 1,
              title: title,
              author: author,
              category: category,
              synopsis: synopsis,
              bookId: bookId,
              bookUrl: bookUrl,
              coverUrl: coverUrl,
              statsText: statsText,
              platform: platform,
            );
        try {
          final prevCh = existing?.chaptersAnalyzed ?? 0;
          final rep = await _crawler.deconstructRankItem(
            settings: settings,
            item: effectiveItem,
            db: _db,
            chapterCount: chCount,
          );
          await BridgeHttp.sendJson(res, {
            'item_id': targetId,
            'report_id': rep.id ?? targetId,
            'status': 'done',
            'action': prevCh > 0 ? 'continued' : 'created',
            'start_chapter': prevCh > 0 ? prevCh + 1 : 1,
            'end_chapter': rep.chaptersAnalyzed,
            'title': rep.title,
            'chapter_count': rep.chaptersAnalyzed,
          });
        } catch (e) {
          await BridgeHttp.sendError(res, 500, e.toString().replaceFirst('Exception: ', ''));
        }
        return true;
      }

      // POST /apply-to-project
      if (sub == 'apply-to-project' && m == 'POST' && reportRec != null) {
        final body = await BridgeHttp.readJsonBody(req);
        final pid = (body['project_id'] as num?)?.toInt() ?? 0;
        final proj = await _db.getProject(pid);
        if (proj == null) {
          await BridgeHttp.sendError(res, 404, '目标项目不存在');
          return true;
        }
        await _db.updateProject(proj.copyWith(benchmarkReportId: reportRec.id ?? 0, updatedAt: _store.nowIso()));
        await BridgeHttp.sendJson(res, {
          'ok': true,
          'project_id': pid,
          'report_id': reportRec.id ?? 0,
          'report_title': reportRec.title,
          'detail': '已将《${reportRec.title}》绑定为对标拆书标杆',
        });
        return true;
      }

      // POST /save-formula
      if (sub == 'save-formula' && m == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        final db = await _store.readyDb();
        final now = _store.nowIso();
        final id = await db.insert('trope_formulas', {
          'title': (body['title'] ?? '$title 拆书公式').toString(),
          'category': (body['category'] ?? '榜单拆书公式').toString(),
          'source_book': title,
          'steps_md': (body['steps_md'] ?? '').toString(),
          'tags_json': jsonEncode([if (category.isNotEmpty) category]),
          'created_at': now,
        });
        await BridgeHttp.sendJson(res, {
          'id': id,
          'title': (body['title'] ?? '$title 拆书公式').toString(),
          'category': (body['category'] ?? '榜单拆书公式').toString(),
          'source_book': title,
          'steps_md': (body['steps_md'] ?? '').toString(),
          'tags': [if (category.isNotEmpty) category],
          'created_at': now,
        });
        return true;
      }

      // POST /bind-rag
      if (sub == 'bind-rag' && m == 'POST') {
        final body = await BridgeHttp.readJsonBody(req);
        await BridgeHttp.sendJson(res, {
          'ok': true,
          'item_id': targetId,
          'rag_book_id': (body['rag_book_id'] as num?)?.toInt() ?? 0,
        });
        return true;
      }

      // POST /api/trends/items/:id/upload-text
      if (!isReport && sub == 'upload-text' && m == 'POST') {
        final mp = await BridgeHttp.readMultipart(req);
        final bytes = mp.fileBytes ?? <int>[];
        if (bytes.isEmpty) {
          await BridgeHttp.sendError(res, 400, '上传文件为空');
          return true;
        }
        final fileName = (mp.fileName ?? '$title.txt').trim();
        final rawText = StorageExportService.instance.extractTextFromFileBytes(fileName, bytes);
        if (rawText.trim().isEmpty) {
          await BridgeHttp.sendError(res, 400, '未能从上传文件中提取出可读正文');
          return true;
        }
        final existingBooks = await _db.listRagBooks();
        for (final eb in existingBooks) {
          if (eb.title == title && eb.id != null) {
            await _db.deleteRagBook(eb.id!);
          }
        }
        final book = await _db.importRagBook(
          title: title.isNotEmpty ? title : fileName.replaceAll(RegExp(r'\.(txt|md|epub)$', caseSensitive: false), ''),
          author: author,
          fileName: fileName,
          rawText: rawText,
        );
        await BridgeHttp.sendJson(res, {
          'ok': true,
          'item_id': targetId,
          'rag_book_id': book.id ?? 0,
          'book': book.toDbMap(),
        });
        return true;
      }

      // POST /api/trends/reports/:id/sync-to-rag
      if (isReport && sub == 'sync-to-rag' && m == 'POST' && reportRec != null) {
        final cached = await _store.loadCachedChapters(bk);
        if (cached.isEmpty) {
          await BridgeHttp.sendError(res, 400, '该拆书报告暂无已缓存的正文章节，请先抓取/拆解真实章节后再同步入库');
          return true;
        }
        final blocks = <String>[];
        for (final ch in cached) {
          var ct = (ch['title'] ?? '').toString().trim();
          final cn = (ch['chapter_num'] as num?)?.toInt() ?? 0;
          if (!RegExp(r'^第[零一二三四五六七八九十百千万0-9]+[章节回集幕]').hasMatch(ct)) {
            ct = '第$cn章 $ct'.trim();
          }
          final body = (ch['content'] ?? '').toString().trim();
          if (body.isNotEmpty) {
            blocks.add('$ct\n\n$body');
          }
        }
        if (blocks.isEmpty) {
          await BridgeHttp.sendError(res, 400, '已缓存章节正文为空');
          return true;
        }
        final existingBooks = await _db.listRagBooks();
        for (final eb in existingBooks) {
          if (eb.title == title && eb.id != null) {
            await _db.deleteRagBook(eb.id!);
          }
        }
        final book = await _db.importRagBook(
          title: title,
          author: author,
          fileName: '${title}_deconstruct.txt',
          rawText: blocks.join('\n\n'),
        );
        await BridgeHttp.sendJson(res, {
          'ok': true,
          'report_id': targetId,
          'rag_book_id': book.id ?? 0,
          'chapters_synced': blocks.length,
          'book': book.toDbMap(),
        });
        return true;
      }
    }

    return false;
  }
}
