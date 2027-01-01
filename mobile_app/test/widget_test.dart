import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:charset/charset.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moshu_writer_app/main.dart';
import 'package:moshu_writer_app/models/app_models.dart';
import 'package:moshu_writer_app/services/llm_client_service.dart';
import 'package:moshu_writer_app/services/local_db_service.dart';
import 'package:moshu_writer_app/services/local_desktop_bridge_server.dart';
import 'package:moshu_writer_app/services/mobile_intel_log_service.dart';
import 'package:moshu_writer_app/services/object_storage_service.dart';
import 'package:moshu_writer_app/services/rank_crawler_mobile_service.dart';
import 'package:moshu_writer_app/services/storage_export_service.dart';
import 'package:moshu_writer_app/services/webnovel_engine.dart';
import 'package:moshu_writer_app/ui/screens/discovery_hub_screen.dart';
import 'package:moshu_writer_app/ui/screens/project_assets_screen.dart';
import 'package:moshu_writer_app/ui/screens/writer_workbench_screen.dart';
import 'package:moshu_writer_app/ui/theme/app_theme.dart';
import 'package:moshu_writer_app/ui/widgets/desktop_webview_shell.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _DirectHttpOverrides extends HttpOverrides {}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (d, v) => LocalDbService.createSchema(d),
      ),
    );
    LocalDbService.instance.injectTestDb(db);
  });

  test('Local engine splits chapters, chunks RAG, and exports bundle to custom folder', () async {
    const sample = '第一章 武馆学徒\n林尘看着熟练度面板，嘴角微微上扬。\n\n第二章 突破\n拳风呼啸，他一拳轰碎木桩。';
    final gbkBytes = gbk.encode(sample);
    expect(StorageExportService.instance.decodeTextBytes(gbkBytes), sample);

    final chapters = WebnovelEngine.splitIntoChapters(sample);
    expect(chapters.length, 2);

    final deAi = WebnovelEngine.runDeAiCheck(sample);
    expect(deAi.hits.isNotEmpty, true);

    final book = await LocalDbService.instance.importRagBook(
      title: '测试参考书',
      author: '作者A',
      fileName: 'ref.txt',
      rawText: sample,
    );
    expect(book.totalChunks, greaterThan(0));

    final hits = await LocalDbService.instance.searchRagChunks('熟练度');
    expect(hits.isNotEmpty, true);

    final exportedRag = await LocalDbService.instance.exportRagBookJson(book.id!);
    expect((exportedRag['chunks'] as List).length, book.totalChunks);
    final reimported = await LocalDbService.instance.importRagPayloadJson(exportedRag);
    expect(reimported, 1);

    final tmpDir = await Directory.systemTemp.createTemp('moshu_export_test_');
    try {
      final now = DateTime.now().toIso8601String();
      final proj = NovelProject(
        id: 1,
        title: '测试小说',
        genre: '高武',
        logline: '熟练度面板流',
        createdAt: now,
        updatedAt: now,
      );
      final outPath = await StorageExportService.instance.exportProjectBundle(
        project: proj,
        chapters: [
          Chapter(
            id: 1,
            projectId: 1,
            chapterNum: 1,
            title: '第一章 武馆学徒',
            content: '测试正文内容',
            updatedAt: now,
          ),
        ],
        customDirPath: tmpDir.path,
        includeEpub: true,
      );
      expect(Directory(outPath).existsSync(), true);
      expect(File('$outPath${Platform.pathSeparator}测试小说.epub').existsSync(), true);
      expect(File('$outPath${Platform.pathSeparator}测试小说_全本.txt').existsSync(), true);
    } finally {
      await tmpDir.delete(recursive: true);
    }

    // Verify L2 VolumeMemory persistence, benchmarkReportId & semantic section selection
    final now2 = DateTime.now().toIso8601String().substring(0, 19);
    final createdProj = await LocalDbService.instance.createProject(
      NovelProject(
        title: '长篇记忆测试书',
        genre: '仙侠',
        worldBible: '## 1. 金手指\n斩妖加点。\n\n## 2. 历史填充\n${'无关背景描写。' * 300}\n\n## 3. 东海禁地\n东海有幽冥古船。',
        benchmarkReportId: 12,
        createdAt: now2,
        updatedAt: now2,
      ),
    );
    expect(createdProj.id, isNotNull);
    final reloaded = await LocalDbService.instance.getProject(createdProj.id!);
    expect(reloaded?.benchmarkReportId, 12);

    await LocalDbService.instance.replaceVolumeMemories(createdProj.id!, [
      VolumeMemory(
        projectId: createdProj.id!,
        volumeIndex: 1,
        chapterStart: 1,
        chapterEnd: 5,
        summary: '林渊逃出青云宗',
        openForeshadows: '古镜来源未明',
        updatedAt: now2,
      ),
    ]);
    final vms = await LocalDbService.instance.listVolumeMemories(createdProj.id!);
    expect(vms.length, 1);
    expect(vms.first.summary, '林渊逃出青云宗');

    final msgs = WebnovelEngine.buildWriterMessages(
      project: reloaded,
      mode: 'expand_outline',
      platformStyle: PlatformStyle.qidianClassic,
      instruction: '写东海幽冥古船遭遇战',
      draftText: '',
      chapterOutline: '探索幽冥古船',
      referenceChunks: const [],
      targetWords: 2000,
      includeWorldBible: true,
      includeCharacters: false,
      volumeMemories: vms,
    );
    expect(msgs.length, 2);
    expect(msgs.last['content'], contains('幽冥古船'));
    expect(msgs.last['content'], contains('林渊逃出青云宗'));
    expect(msgs.last['content'], contains('古镜来源未明'));
  });

  test('Mobile Schema v4 lossless cloud merge, gzip backup, ThinkTag filter & 3.0 local engine', () async {
    // 1. Lossless Read-Modify-Write cloud sync merge preserves desktop Schema v3 & v4 tables + chapter V4 fields
    final remoteV4 = <String, dynamic>{
      'schema_version': 4,
      'trope_formulas': [{'title': '退婚反杀流'}],
      'book_deconstruct_reports': [
        {
          'title': '爆款标杆',
          'exemplars': [{'excerpt': '刀光劈开夜雨。'}],
        }
      ],
      'projects': [
        {
          'project': {'title': '长篇同步书', 'genre': '仙侠', 'benchmark_report_id': 9},
          'entities': [{'name': '林渊', 'status': '筑基一层'}],
          'entity_snapshots': [{'entity_name': '林渊', 'chapter_num': 1, 'status': '炼气三层'}],
          'relations': [{'source_name': '林渊', 'target_name': '长老', 'relation_type': '死敌'}],
          'ledger': [{'item_name': '灵石', 'numeric_value': 500}],
          'ledger_transactions': [{'item_name': '灵石', 'delta_value': 500, 'balance_after': 500}],
          'author_exemplars': [{'scene_type': 'dialogue', 'excerpt': '杯沿磕在案几上。'}],
          'character_voices': [{'name': '林渊', 'catchphrases': '价钱不对'}],
          'chapters': [
            {
              'chapter_num': 1,
              'title': '第一章 旧标题',
              'content': '旧正文',
              'story_day': '第一天夜',
              'story_location': '青石当铺',
              'content_hash': '0123456789abcdef',
              'scenes': [{'title': '场景1'}],
              'versions': [{'label': '快照1'}],
            },
            {
              'chapter_num': 2,
              'title': '第二章 仅桌面端章节',
              'content': '桌面端续写',
            },
          ],
        },
        {
          'project': {'title': '仅桌面端新书', 'genre': '都市'},
          'chapters': [],
        },
      ],
    };
    final localEntries = <Map<String, dynamic>>[
      {
        'project': {'title': '长篇同步书', 'genre': '仙侠', 'benchmark_report_id': 9},
        'chapters': [
          {
            'chapter_num': 1,
            'title': '第一章 手机修订版',
            'content': '手机端修改正文',
            'summary': '新摘要',
            'story_day': '',
            'story_location': '',
            'content_hash': '',
          },
        ],
        'volume_memories': [],
      },
    ];
    final merged = ObjectStorageService.mergeWorkspacePayload(remoteV4, localEntries);
    expect(merged['schema_version'], 4);
    expect((merged['trope_formulas'] as List).length, 1);
    expect((merged['book_deconstruct_reports'] as List).first['exemplars'], isNotEmpty);
    final mergedProjects = merged['projects'] as List;
    expect(mergedProjects.length, 2); // Remote-only desktop project retained
    final p1 = mergedProjects.first as Map<String, dynamic>;
    expect((p1['entities'] as List).length, 1);
    expect((p1['entity_snapshots'] as List).length, 1);
    expect((p1['relations'] as List).length, 1);
    expect((p1['ledger'] as List).length, 1);
    expect((p1['ledger_transactions'] as List).length, 1);
    expect((p1['author_exemplars'] as List).length, 1);
    expect((p1['character_voices'] as List).length, 1);
    final mergedChs = p1['chapters'] as List;
    expect(mergedChs.length, 2); // Remote-only ch2 retained
    expect(mergedChs.first['title'], '第一章 手机修订版');
    expect(mergedChs.first['story_day'], '第一天夜');
    expect(mergedChs.first['story_location'], '青石当铺');
    expect(mergedChs.first['content_hash'], Chapter.computeContentHash('手机端修改正文'));
    expect((mergedChs.first['content_hash'] as String).length, 16);
    expect((mergedChs.first['scenes'] as List).length, 1);
    expect((mergedChs.first['versions'] as List).length, 1);

    // 2. Desktop RAG v3 `rag_books` format & gzip full backup import/export (settings untouched)
    final ragCount = await LocalDbService.instance.importRagPayloadJson({
      'schema_version': 3,
      'rag_books': [
        {
          'book': {'title': '桌面端同步参考书', 'author': '作者B'},
          'chunks': [
            {'chapter_title': '第1章', 'chunk_index': 0, 'content': '剑光劈开夜雨，全场鸦雀无声。'}
          ],
        }
      ],
    });
    expect(ragCount, 1);

    final backupMap = await LocalDbService.instance.exportFullBackupJson();
    expect(backupMap['schema_version'], 4);
    expect(backupMap.containsKey('settings'), false);
    final gzBytes = GZipEncoder().encode(utf8.encode(jsonEncode(backupMap)));
    final restored = await LocalDbService.instance.importFullBackupBytes(gzBytes);
    expect(restored['projects_count'], greaterThanOrEqualTo(1));
    expect(restored['rag_books_count'], greaterThanOrEqualTo(1));

    // 3. Cross-platform compliance_enabled & reviews_in_ai_enabled boolean parsing ("true"/"false" and "1"/"0")
    expect(AppSettings.fromMap({'compliance_enabled': 'true'}).complianceEnabled, true);
    expect(AppSettings.fromMap({'compliance_enabled': 'false'}).complianceEnabled, false);
    expect(AppSettings.fromMap({'compliance_enabled': '1'}).complianceEnabled, true);
    expect(AppSettings.fromMap({'compliance_enabled': '0'}).complianceEnabled, false);
    expect(AppSettings.fromMap({'reviews_in_ai_enabled': 'true'}).reviewsInAiEnabled, true);
    expect(AppSettings.fromMap({'reviews_in_ai_enabled': 'false'}).reviewsInAiEnabled, false);
    expect(AppSettings.fromMap({'reviews_in_ai_enabled': '0'}).reviewsInAiEnabled, false);
    expect(AppSettings.fromMap({}).reviewsInAiEnabled, true);

    // 4. Streaming <think> tag filter across arbitrary chunk boundaries
    final flt = ThinkTagStreamFilter();
    final filtered = ['正文前', '<thi', 'nk>内部思考</th', 'ink>正文后'].map(flt.feed).join() + flt.flush();
    expect(filtered, '正文前正文后');

    // 5. Continuous Chinese L3 section matching + global style default + 3.0 De-AI & Compliance
    final md = '## 1. 核心梗\n普通设定。\n\n## 2. 冗余\n${'无关流水账内容。' * 300}\n\n## 3. 黑市拍卖行\n入场需验血灵玉牌。';
    final pickedMd = WebnovelEngine.selectRelevantMarkdownSections(
      md,
      '主角今夜孤身潜入黑市拍卖行准备用血灵玉牌竞拍残片',
      maxChars: 800,
      alwaysIncludeHints: const ['核心梗'],
    );
    expect(pickedMd, contains('血灵玉牌'));

    final styleJson = WebnovelEngine.serializeStyleFingerprint({
      'global': '全局克制冷峻',
      'battle': '战斗短句爆破',
    });
    final resolvedNeutral = WebnovelEngine.resolveStyleForScene(styleJson, styleScene: 'auto', hintText: '普通说明');
    expect(resolvedNeutral, contains('全局克制冷峻'));
    expect(resolvedNeutral.contains('战斗短句爆破'), false);

    final aiCheck = WebnovelEngine.runDeAiCheck(
      '他缓缓抬起头，心中暗想此事不简单。\n他转过身，内心无比愤怒。\n他低声冷笑，指节发白。\n这只是开始。',
    );
    expect(aiCheck.hits.length, greaterThanOrEqualTo(3));
    expect(aiCheck.structuralWarnings, isNotEmpty);

    // Dialogue quotes must not trigger false-positive psych-tell or softening adverb hits
    final dialogueCheck = WebnovelEngine.runDeAiCheck('他推开石门：“你缓缓说，我心里暗想什么不重要。”');
    expect(dialogueCheck.hits, isEmpty);

    final comp = WebnovelEngine.runComplianceCheck('帮派成员搞黑帮火拼，现场惨烈。');
    expect(comp.passed, false);
  });

  testWidgets('OPPO Pad 4 Pro (1280x850) renders all 4 tabs without overflow', (tester) async {
    tester.view.physicalSize = const Size(1280, 850);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(const MoshuWriterApp());
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 250)));
    await tester.pumpAndSettle();

    expect(find.byType(NavigationRail), findsOneWidget);
    expect(tester.takeException(), isNull);

    for (final label in ['项目库', '拆书库', '设置', '写作台']) {
      await tester.tap(find.text(label).first);
      await tester.pump();
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 500)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 200)));
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('Android Phone (360x780) renders all 4 tabs and writer subtabs without overflow', (tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(const MoshuWriterApp());
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 250)));
    await tester.pumpAndSettle();

    // Default home tab is 项目库 with 4-tile shortcut strip
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.text('灵感抽卡'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Switch to 写作台 and verify full-screen 目录 page + AI 写作 sheet
    await tester.tap(find.text('写作台').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('目录'));
    await tester.pumpAndSettle();
    expect(find.text('作品与章节目录'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.tap(find.text('AI 写作'));
    await tester.pumpAndSettle();
    expect(find.text('AI 创作指令'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tapAt(const Offset(180, 40));
    await tester.pumpAndSettle();

    // Switch remaining bottom navigation tabs (拆书库 with collapsible sidebar & 设置 with 5 themes)
    for (final label in ['拆书库', '设置', '项目库']) {
      await tester.tap(find.text(label).last);
      await tester.pump();
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 500)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 200)));
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('DiscoveryHub opens Book Detail modal when tapping book titles in RAG & Book Reports', (tester) async {
    tester.view.physicalSize = const Size(1280, 850);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.runAsync(() async {
      final existingBooks = await LocalDbService.instance.listRagBooks();
      if (!existingBooks.any((b) => b.title == '测试参考书')) {
        await LocalDbService.instance.importRagBook(
          title: '测试参考书',
          author: '作者A',
          fileName: 'ref.txt',
          rawText: '第一章 武馆学徒\n林尘看着熟练度面板，嘴角微微上扬。',
        );
      }
      await LocalDbService.instance.upsertBookReportsFromCloud([
        {
          'book_key': 'qidian:1036010291',
          'platform': 'qidian',
          'book_id': '1036010291',
          'book_url': 'https://www.qidian.com/book/1036010291/',
          'title': '玄鉴仙族',
          'author': '季越人',
          'category': '仙侠',
          'cover_url': '',
          'synopsis': '陆江仙熬夜猝死，残魂附于青灰铜镜，开启家族修仙史诗。',
          'stats_text': '268.5万字 · 连载中',
          'tags': ['仙侠', '家族修仙'],
          'chapters_analyzed': 10,
          'source_mode': 'online_free_chapters',
          'report_json': jsonEncode({
            'summary_verdict': '群像家族修仙标杆',
            'reader_feedback_audit': {
              'sentiment_summary': '群像刻画与古典仙侠质感极佳，前期慢热需稳住节奏。',
              'validated_highlights': [
                {
                  'chapter_num': 1,
                  'excerpt_hint': '青灰铜镜沉入眉尺河底',
                  'why_it_works': '开篇意象极强，器灵视角新颖。',
                }
              ],
              'poison_points': [
                {
                  'location': '前期',
                  'issue': '人物姓名偏多容易混淆',
                  'avoidance_rule': '新角色登场必须绑定鲜明标签与利益关系。',
                }
              ],
            },
          }),
          'status': 'done',
          'updated_at': '2026-12-17T06:00:00',
        }
      ]);
      await LocalDbService.instance.saveRankListWithItems(
        sourceName: '番茄·男频阅读·西方奇幻',
        sourceUrl: 'https://fanqienovel.com/rank/1_2_1141',
        platform: 'fanqie',
        items: [
          {
            'rank_num': 1,
            'title': '人在诡异，靠第四天灾登顶至高',
            'author': '我时糕手',
            'category': '西方奇幻',
            'synopsis': '穿越到诡异横行的异界，林恩召唤玩家当信徒。',
            'book_id': '7654593151348247614',
            'book_url': 'https://fanqienovel.com/page/7654593151348247614',
            'cover_url': '',
            'stats_text': '在读 66.9万',
          }
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme(),
          home: Scaffold(
            body: DiscoveryHubScreen(
              initialTab: 0,
              onProjectCreated: (_) {},
            ),
          ),
        ),
      );
      await Future.delayed(const Duration(milliseconds: 200));
    });
    for (int i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (find.text('《测试参考书》').evaluate().isNotEmpty) break;
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 80)));
    }
    await tester.pumpAndSettle();

    // 1. Tap RAG book title -> opens RAG detail dialog
    expect(find.text('《测试参考书》'), findsAtLeastNWidgets(1));
    await tester.tap(find.text('《测试参考书》').first);
    await tester.pumpAndSettle();
    expect(find.text('本地参考书库 (RAG)'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    // 2. Switch to 拆书报告 tab (Desktop-style grid) -> tap title -> detail modal -> full report modal
    await tester.tap(find.textContaining('拆书报告 (').first);
    await tester.pumpAndSettle();
    expect(find.text('完整报告'), findsAtLeastNWidgets(1));
    expect(find.text('《玄鉴仙族》'), findsAtLeastNWidgets(1));
    await tester.tap(find.text('《玄鉴仙族》').first);
    await tester.pumpAndSettle();
    expect(find.text('作品简介'), findsOneWidget);
    expect(find.text('打开原网页'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('展开拆书报告'));
    await tester.pumpAndSettle();
    expect(find.text('读者实测口碑与毒点复盘'), findsOneWidget);
    expect(find.textContaining('新角色登场必须绑定鲜明标签'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('关闭').last);
    await tester.pumpAndSettle();

    // 3. Switch to 多本融合选题 -> synced 拆书报告库 is directly selectable for fusion
    await tester.tap(find.text('多本融合选题').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('拆书报告库 ('), findsOneWidget);
    expect(find.text('《玄鉴仙族》'), findsAtLeastNWidgets(1));
    expect(tester.takeException(), isNull);

    // 4. Switch to 榜单扫榜 -> Desktop-aligned 1:1 large-screen layout (platform switch + Top10/20 + batch bar + wide rows)
    await tester.tap(find.textContaining('榜单扫榜 (').first);
    await tester.pumpAndSettle();
    expect(find.text('同步刷新'), findsOneWidget);
    expect(find.text('Top 10'), findsOneWidget);
    expect(find.text('Top 20'), findsOneWidget);
    expect(find.textContaining('批量拆书'), findsOneWidget);
    expect(find.text('《人在诡异，靠第四天灾登顶至高》'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 5. Verify mobile rank HTML parsers, Qidian TOC/chapter parsers, 10-point review sentiment & TXT+reviews export formatting
    final fqParsed = RankCrawlerMobileService.parseFanqieRankHtml(
      '<script>window.__INITIAL_STATE__={"bookListData":[{"bookId":"999","bookName":"测试番茄书","author":"作者甲","abstract":"精彩简介"}]};</script>',
    );
    expect(fqParsed.length, 1);
    expect(fqParsed.first['title'], '测试番茄书');

    final qdParsed = RankCrawlerMobileService.parseQidianRankHtml(
      '<script id="vite-plugin-ssr_pageContext">{"records":[{"bid":"1001","bName":"测试起点书","bAuth":"作者乙","desc":"仙侠简介"}]}</script>',
    );
    expect(qdParsed.length, 1);
    expect(qdParsed.first['title'], '测试起点书');

    final qdPcCardHtml = '''
      <ul class="book-img-text">
        <li data-bid="1036010291">
          <div class="book-img-box"><img src="//bookcover.yuewen.com/qdbimg/349573/1036010291/180" /></div>
          <div class="book-mid-info">
            <h2><a href="//www.qidian.com/book/1036010291/">玄鉴仙族</a></h2>
            <p class="author"><a class="name" href="//my.qidian.com/author/1/">季越人</a><em>|</em><a href="//www.qidian.com/xianxia/">仙侠</a></p>
            <p class="intro">陆江仙熬夜猝死，残魂附于青灰铜镜，开启家族修仙史诗。</p>
            <p class="update"><a href="//www.qidian.com/chapter/1036010291/1/">最新更新 第一千章</a> · 2026-12-18</p>
          </div>
        </li>
      </ul>
    ''';
    final qdPcParsed = RankCrawlerMobileService.parseQidianRankHtml(qdPcCardHtml);
    expect(qdPcParsed.length, 1);
    expect(qdPcParsed.first['title'], '玄鉴仙族');
    expect(qdPcParsed.first['author'], '季越人');
    expect(qdPcParsed.first['category'], '仙侠');
    expect(qdPcParsed.first['synopsis'], contains('青灰铜镜'));
    expect(qdPcParsed.first['stats_text'], contains('最新更新'));

    final fqToc = RankCrawlerMobileService.parseFanqieTocHtml(
      '<script>window.__INITIAL_STATE__={"page":{"chapterListWithVolume":[{"volumeName":"第一卷","chapters":[{"itemId":"7001","title":"第1章 开篇"},{"itemId":"7002","title":"第2章 觉醒"}]}]}}</script>',
    );
    expect(fqToc.length, 2);
    expect(fqToc.first['chapter_id'], '7001');
    expect(fqToc.first['title'], '第1章 开篇');
    expect(fqToc.first['volume'], '第一卷');

    final fqBody = RankCrawlerMobileService.parseFanqieChapterHtml(
      '<script>window.__INITIAL_STATE__={"reader":{"chapterData":{"content":"<p>夜雨倾盆，青石长街空无一人。</p><p>林恩推开铁门，视线落向案头那枚泛着微光的怀表，心中已经有了决断。</p><p>下一秒，窗外雷光炸裂，整条长街亮如白昼，一道黑影自屋檐一闪而过。</p>"}}}</script>',
    );
    expect(fqBody, contains('夜雨倾盆'));
    expect(fqBody, contains('林恩推开铁门'));

    final qdRevSum = RankCrawlerMobileService.parseQidianReviewSummaryJson(
      '{"code":0,"data":{"list":[{"segmentId":1,"reviewNum":26},{"segmentId":3,"reviewNum":88},{"segmentId":-1,"reviewNum":12}]}}',
    );
    expect(qdRevSum[1], 26);
    expect(qdRevSum[3], 88);
    expect(qdRevSum[-1], 12);

    final qdSegCmts = RankCrawlerMobileService.parseQidianSegmentCommentsJson(
      '{"code":0,"data":{"isEnd":false,"list":[{"reviewId":"c1","nickName":"书友丙","content":"这段反转太精彩了，五星好评！","likeCount":52}]}}',
    );
    expect(qdSegCmts.comments.length, 1);
    expect(qdSegCmts.comments.first['author'], '书友丙');
    expect(qdSegCmts.comments.first['likes'], 52);
    expect(qdSegCmts.hasMore, true);

    final qdToc = RankCrawlerMobileService.parseQidianTocHtml(
      '<script id="vite-plugin-ssr_pageContext">{"vs":[{"vS":0,"cs":[{"id":5001,"cN":"第一章 绯红","sS":1},{"id":5002,"cN":"第二章 情况","sS":1}]}]}</script>',
      '1010868264',
    );
    expect(qdToc.length, 2);
    expect(qdToc.first['title'], '第一章 绯红');
    expect(qdToc.first['url'], contains('/chapter/1010868264/5001/'));

    // New Qidian PC DOM (#allCatalog > .catalog-volume > label + ul > li):
    // must separate 作品相关, prioritize free story chapters even with small maxChapters,
    // and strictly exclude VIP volumes & chapter-locked items.
    const qdNewPcDomHtml = '''
      <div class="book-header"><a href="/chapter/1035420986/99999/">最新更新 第一千章 大结局</a></div>
      <div id="allCatalog">
        <div class="catalog-volume">
          <label>作品相关·共2章 免费</label>
          <ul>
            <li><a href="//www.qidian.com/chapter/1035420986/101/">感谢大佬们</a></li>
            <li><a href="//www.qidian.com/chapter/1035420986/102/">百盟感谢</a></li>
          </ul>
        </div>
        <div class="catalog-volume">
          <label>第一卷 灵气微末·共3章 免费</label>
          <ul>
            <li><a href="//www.qidian.com/chapter/1035420986/201/">第一章 落霞村</a></li>
            <li><a href="//www.qidian.com/chapter/1035420986/202/">第二章 鉴中灵光</a></li>
            <li><a href="//www.qidian.com/chapter/1035420986/203/">第三章 锁章测试</a><em class="chapter-locked"></em></li>
          </ul>
        </div>
        <div class="catalog-volume">
          <label>第二卷 筑基问道·共100章 VIP</label>
          <a class="sub-btn">订阅本卷</a>
          <ul>
            <li><a href="//www.qidian.com/chapter/1035420986/301/">第一百章 VIP付费章</a><em class="chapter-locked"></em></li>
          </ul>
        </div>
      </div>
    ''';
    final qdNewToc = RankCrawlerMobileService.parseQidianTocHtml(qdNewPcDomHtml, '1035420986', maxChapters: 500);
    expect(qdNewToc.length, 4);
    expect(qdNewToc[0]['title'], '第一章 落霞村');
    expect(qdNewToc[0]['volume'], '第一卷 灵气微末');
    expect(qdNewToc[0]['is_related'], '0');
    expect(qdNewToc[1]['title'], '第二章 鉴中灵光');
    expect(qdNewToc[2]['title'], '感谢大佬们');
    expect(qdNewToc[2]['is_related'], '1');
    expect(qdNewToc.any((e) => (e['title'] ?? '').contains('VIP') || (e['title'] ?? '').contains('锁章测试')), isFalse);

    // Small maxChapters (e.g., 2) must still prioritize main story over leading 作品相关
    final qdTop2 = RankCrawlerMobileService.parseQidianTocHtml(qdNewPcDomHtml, '1035420986', maxChapters: 2);
    expect(qdTop2.length, 2);
    expect(qdTop2[0]['title'], '第一章 落霞村');
    expect(qdTop2[1]['title'], '第二章 鉴中灵光');

    // Title compatibility guard for auto-healing stale related-volume cached chapters
    expect(RankCrawlerMobileService.titlesCompatible('第一章 落霞村', '第1章 落霞村'), isTrue);
    expect(RankCrawlerMobileService.titlesCompatible('第一章 落霞村', '感谢大佬们'), isFalse);

    // Mobile Qidian catalog DOM (`<li class="chapter-bar">` volume bars) + unlabeled leading related fallback
    const qdMobileCatalogHtml = '''
      <ul class="chapter-ol">
        <li class="chapter-bar">作品相关</li>
        <li class="chapter-li"><a href="/chapter/1035420986/101/">感谢大佬们</a></li>
        <li class="chapter-li"><a href="/chapter/1035420986/102/">一些说明</a></li>
        <li class="chapter-bar">第一卷 灵气微末</li>
        <li class="chapter-li"><a href="/chapter/1035420986/201/">第一章 初入</a></li>
        <li class="chapter-li"><a href="/chapter/1035420986/202/">第二章 鉴光</a></li>
        <li class="chapter-bar">第二卷 VIP卷</li>
        <li class="chapter-li"><a href="/chapter/1035420986/301/">第八十九章 付费章</a></li>
      </ul>
    ''';
    final qdMobToc = RankCrawlerMobileService.parseQidianTocHtml(qdMobileCatalogHtml, '1035420986', maxChapters: 500);
    expect(qdMobToc.length, 4);
    expect(qdMobToc[0]['title'], '第一章 初入');
    expect(qdMobToc[0]['is_related'], '0');
    expect(qdMobToc[2]['title'], '感谢大佬们');
    expect(qdMobToc[2]['is_related'], '1');
    expect(qdMobToc.any((e) => (e['title'] ?? '').contains('付费章')), isFalse);

    // Unlabeled flat Qidian TOC with leading author thanks before 第一章 初入
    const qdFlatNoBarHtml = '''
      <ul>
        <li><a href="/chapter/1035420986/101/">感谢大佬们</a></li>
        <li><a href="/chapter/1035420986/102/">第五册预告</a></li>
        <li><a href="/chapter/1035420986/201/">第一章 初入</a></li>
        <li><a href="/chapter/1035420986/202/">第二章 鉴光</a></li>
      </ul>
    ''';
    final qdFlatToc = RankCrawlerMobileService.parseQidianTocHtml(qdFlatNoBarHtml, '1035420986', maxChapters: 500);
    expect(qdFlatToc.length, 4);
    expect(qdFlatToc[0]['title'], '第一章 初入');
    expect(qdFlatToc[0]['is_related'], '0');
    expect(qdFlatToc[2]['title'], '感谢大佬们');
    expect(qdFlatToc[2]['is_related'], '1');

    // Fanqie rank HTML card with nested `.book-item-footer` spans must keep full footer text (not truncate at 连载中)
    const fqRankCardsHtml = '''
      <div class="muye-rank-book-list">
        <div class="rank-book-item">
          <div class="title"><a href="/page/7654593151348247614">人在诡异，靠第四天灾登顶至高</a></div>
          <div class="author"><span>我时糕手</span></div>
          <div class="desc"><p>第一段简介。</p><p>第二段简介。</p></div>
          <div class="book-item-footer">
            <span class="book-item-footer-status">连载中</span>
            <span class="book-item-footer-count"><span>在读：</span><span>65.8万</span></span>
            <span class="book-item-footer-update"><span>最近更新：</span><a href="/reader/1">第498章 无冕者</a><span>2026-12-18 19:25</span></span>
          </div>
        </div>
        <div class="rank-book-item">
          <div class="title"><a href="/page/7654593151348247615">魔女金词条</a></div>
          <div class="author">南安很难安</div>
          <div class="desc">简介测试</div>
          <div class="book-item-footer"><span>连载中</span><span>在读：</span><span>33.2万</span></div>
        </div>
      </div>
    ''';
    final fqRankItems = RankCrawlerMobileService.parseFanqieRankHtml(fqRankCardsHtml, topN: 10);
    expect(fqRankItems.length, 2);
    expect(fqRankItems.first['stats_text'], contains('65.8万'));
    expect(fqRankItems.first['stats_text'], contains('第498章 无冕者'));
    expect(fqRankItems.first['synopsis'], contains('\n'));

    // Fanqie book detail HTML must preserve paragraph line breaks in synopsis + tags/word_count/status/latest_chapter
    const fqDetailHtml = '''
      <div class="page-header-info">
        <div class="info-label"><span>连载中</span><span>西方奇幻</span><span>系统</span><span>穿越</span></div>
        <div class="info-count-word"><span class="detail">107.3</span><span>万字</span></div>
        <div class="info-count-read"><span>65.8万</span><span>人在读</span></div>
        <div class="info-last"><span>最近更新：</span><a href="/reader/498">第498章 无冕者</a><span>2026-12-18 21:08</span></div>
        <span class="author-name-text">我时糕手</span>
      </div>
      <div class="page-abstract-content">
        <p>穿越到诡异横行的异界，林恩发现自己成了一尊神力枯竭的野鸡伪神。</p>
        <p>玩家A（狂热）：“快拿门板卡住它！”</p>
        <p>玩家B（兴奋）：“这触手有掉落判定！”</p>
      </div>
    ''';
    final fqDetail = RankCrawlerMobileService.parseBookDetailHtml(fqDetailHtml, 'fanqie');
    expect((fqDetail['synopsis'] as String).split('\n').length, 3);
    expect(fqDetail['tags'], containsAll(['连载中', '西方奇幻', '系统', '穿越']));
    expect(fqDetail['word_count'], '107.3万字');
    expect(fqDetail['status'], '连载中');
    expect(fqDetail['latest_chapter'], contains('第498章 无冕者'));
    expect(fqDetail['author'], '我时糕手');

    final qdBody = RankCrawlerMobileService.parseQidianChapterHtml(
      '<main class="content"><p>痛！好痛！头好痛！</p><p>周明瑞缓缓睁开眼睛，看见窗外一轮绯红的满月。</p></main>',
    );
    expect(qdBody, contains('周明瑞缓缓睁开眼睛'));

    expect(
      RankCrawlerMobileService.classifyComment('最不拖沓，最不敷衍，五星好书！', rating: 10.0),
      'positive',
    );
    final expTxt = RankCrawlerMobileService.buildExportText(
      title: '测试书',
      author: '测试作者',
      category: '玄幻',
      bookUrl: 'https://fanqienovel.com/page/999',
      chapters: const [
        MobileChapterSample(chapterNum: 1, title: '第一章 开端', content: '正文第一段。\n\n正文第二段。', charCount: 12),
      ],
      reviews: const [
        MobileBookReview(
          reviewId: 'r1',
          author: '书友甲',
          rating: 10.0,
          likes: 88,
          sentiment: 'positive',
          content: '开篇精彩，最不水字数！',
          createdAt: '',
        ),
      ],
      includeReviews: true,
    );
    expect(expTxt, contains('【读者书评与口碑精选】'));
    expect(expTxt, contains('书友甲'));
    expect(expTxt, contains('第一章 开端'));
  });

  testWidgets('Phone DiscoveryHub uses single-row top bar and pushes full-screen detail page', (tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme(),
          home: Scaffold(
            body: DiscoveryHubScreen(
              initialTab: 4,
              onProjectCreated: (_) {},
            ),
          ),
        ),
      );
      await Future.delayed(const Duration(milliseconds: 200));
    });
    for (int i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (find.text('《人在诡异，靠第四天灾登顶至高》').evaluate().isNotEmpty) break;
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 60)));
    }
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.more_vert), findsOneWidget);
    expect(find.text('《人在诡异，靠第四天灾登顶至高》'), findsOneWidget);
    await tester.tap(find.text('《人在诡异，靠第四天灾登顶至高》'));
    await tester.pumpAndSettle();

    // Small screen must push a full-screen page with AppBar instead of Dialog
    expect(find.byType(Dialog), findsNothing);
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.text('读者真实书评与差评速览'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('LocalDesktopBridgeServer serves offline Desktop APIs against shared SQLite', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final baseUrl = await LocalDesktopBridgeServer.instance.ensureStarted();
      final client = HttpClient();
      try {
        Future<(int, dynamic)> reqJson(String method, String path, {Map<String, dynamic>? body}) async {
          final uri = Uri.parse(baseUrl).resolve(path);
          final req = await client.openUrl(method, uri);
          if (body != null) {
            req.headers.contentType = ContentType.json;
            req.add(utf8.encode(jsonEncode(body)));
          }
          final res = await req.close();
          final txt = await utf8.decoder.bind(res).join();
          return (res.statusCode, txt.isNotEmpty ? jsonDecode(txt) : null);
        }

        // 1. Settings GET/PUT
        final (s1, settings) = await reqJson('GET', '/api/settings');
        expect(s1, 200);
        expect(settings, isA<Map>());

        // 2. Projects POST -> GET -> chapters POST -> PUT -> versions GET
        final (s2, created) = await reqJson('POST', '/api/projects', body: {
          'title': '离线桥接测试书',
          'genre': '玄幻',
          'logline': '本地离线测试',
          'outline_style': 'chronicle',
        });
        expect(s2, 200);
        final pid = (created as Map)['id'] as int;
        expect(pid, greaterThan(0));

        final (s3, ch) = await reqJson('POST', '/api/projects/$pid/chapters', body: {
          'chapter_num': 1,
          'title': '第一章 测试',
          'outline': '测试章纲',
          'content': '刀光一闪，他推开木门。',
        });
        expect(s3, 200);
        final cid = (ch as Map)['id'] as int;

        final (s4, updatedCh) = await reqJson('PUT', '/api/projects/$pid/chapters/$cid', body: {
          'content': '刀光一闪，他推开木门，雨水顺着檐角滴落。',
        });
        expect(s4, 200);
        expect((updatedCh as Map)['word_count'], greaterThan(10));

        final (s5, versions) = await reqJson('GET', '/api/projects/$pid/chapters/$cid/versions');
        expect(s5, 200);
        expect((versions as List).length, greaterThanOrEqualTo(1));

        // 3. Trends presets / categories / lists & Writer de-ai check & Tasks
        final (s6, cats) = await reqJson('GET', '/api/trends/categories');
        expect(s6, 200);
        expect(((cats as Map)['qidian_boards'] as List).length, greaterThanOrEqualTo(12));
        expect(cats['fanqie_groups'], isNotEmpty);

        final (s7, deAi) = await reqJson('POST', '/api/writer/de-ai-check', body: {
          'text': '他缓缓抬起头，嘴角微微上扬，心中暗想此事不简单。',
        });
        expect(s7, 200);
        expect((deAi as Map)['total_hit_count'], greaterThanOrEqualTo(2));

        final (s8, tasks) = await reqJson('GET', '/api/tasks');
        expect(s8, 200);
        expect(tasks, isA<List>());
      } finally {
        client.close(force: true);
        await LocalDesktopBridgeServer.instance.stop();
      }
    }, _DirectHttpOverrides());
  });

  testWidgets('Large screen routes to DesktopWebViewShell while phone keeps native Flutter NavigationBar', (tester) async {
    // 1. Large screen (>= 840dp) with desktop WebView mode enabled -> DesktopWebViewShell
    tester.view.physicalSize = const Size(1280, 850);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.runAsync(() async {
      await tester.pumpWidget(const MoshuWriterApp(useDesktopWebViewOnLargeScreen: true));
      await Future.delayed(const Duration(milliseconds: 180));
    });
    await tester.pumpAndSettle();
    expect(find.byType(DesktopWebViewShell), findsOneWidget);
    expect(find.byType(NavigationRail), findsNothing);
    expect(tester.takeException(), isNull);

    // 2. Small screen (< 840dp) -> native phone NavigationBar even with flag enabled
    tester.view.physicalSize = const Size(360, 780);
    await tester.runAsync(() async {
      await tester.pumpWidget(const MoshuWriterApp(useDesktopWebViewOnLargeScreen: true));
      await Future.delayed(const Duration(milliseconds: 120));
    });
    await tester.pumpAndSettle();
    expect(find.byType(DesktopWebViewShell), findsNothing);
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.runAsync(() => LocalDesktopBridgeServer.instance.stop());
  });

  testWidgets('Phone Editorial UI uses shallow full-screen pages for Settings, Project Create & RAG Chunks', (tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.runAsync(() async {
      await tester.pumpWidget(const MoshuWriterApp(useDesktopWebViewOnLargeScreen: false));
      await Future.delayed(const Duration(milliseconds: 120));
    });
    await tester.pumpAndSettle();

    // 1. Project Bookshelf -> 「快速立项」shortcut tile pushes full-screen page (no cramped AlertDialog on phone)
    await tester.runAsync(() async {
      await tester.tap(find.text('项目库').last);
      await Future.delayed(const Duration(milliseconds: 120));
    });
    await tester.pumpAndSettle();
    if (find.byIcon(Icons.arrow_back_rounded).evaluate().isNotEmpty) {
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();
    }
    expect(find.text('灵感抽卡'), findsOneWidget);
    expect(find.text('快速立项'), findsOneWidget);
    await tester.tap(find.text('快速立项').first);
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('作品基础设定'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pageBack();
    await tester.pumpAndSettle();

    // 2. Settings Hub -> 5-Theme picker + AI Model Routing pushes dedicated 2nd-level page
    await tester.tap(find.text('设置').last);
    await tester.pump();
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 250)));
    await tester.pumpAndSettle();
    expect(find.text('高定配色主题'), findsOneWidget);
    final routingTile = find.text('AI 模型路由（T2 / T1 / T3）');
    await tester.ensureVisible(routingTile);
    await tester.pumpAndSettle();
    expect(routingTile, findsOneWidget);
    await tester.tap(routingTile);
    await tester.pumpAndSettle();
    expect(find.text('AI 模型路由配置'), findsOneWidget);
    expect(find.text('一键校验全部挡位连通性'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pageBack();
    await tester.pumpAndSettle();

    // 3. Discovery Hub -> Collapsible rank sidebar & RAG Library opens full-screen chunks browser page
    await tester.tap(find.text('拆书库').last);
    await tester.pump();
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 250)));
    await tester.pumpAndSettle();
    final ragTab = find.textContaining('书库(').first;
    await tester.ensureVisible(ragTab);
    await tester.pumpAndSettle();
    await tester.tap(ragTab);
    await tester.pump();
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 200)));
    await tester.pumpAndSettle();
    if (find.text('浏览切片').evaluate().isNotEmpty) {
      await tester.tap(find.text('浏览切片').first);
      await tester.pump();
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 200)));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      expect(find.byType(AppBar), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pageBack();
      await tester.pumpAndSettle();
    }
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 200)));
    await tester.pump(const Duration(seconds: 11));
  });

  test('Mobile findExistingBookReport matches cross-board and local_rag without cross-platform collision', () async {
    final db = LocalDbService.instance;
    await db.upsertBookReportsFromCloud([
      {
        'book_key': 'qidian:qd_9988',
        'platform': 'qidian',
        'book_id': 'qd_9988',
        'title': '长生问道',
        'author': '青衫客',
        'chapters_analyzed': 4,
        'source_mode': 'online_free_chapters',
        'report_json': '{"summary_verdict":"稳健布局"}',
        'status': 'done',
      },
    ]);

    final samePlatByTitle = await db.findExistingBookReport(
      platform: 'qidian',
      bookId: '',
      title: '《长生问道》',
      author: '青衫客',
    );
    expect(samePlatByTitle, isNotNull);
    expect(samePlatByTitle!.chaptersAnalyzed, 4);

    final selfImported = await db.findExistingBookReport(
      platform: 'local_rag',
      bookId: '7',
      title: '长生问道',
      author: '',
    );
    expect(selfImported, isNotNull);
    expect(selfImported!.bookKey, 'qidian:qd_9988');

    final crossPlatform = await db.findExistingBookReport(
      platform: 'fanqie',
      bookId: 'fq_1122',
      title: '长生问道',
      author: '另一人',
    );
    expect(crossPlatform, isNull);
  });

  test('Android drought square live schema, Qidian WOFF/CSS/entity/tag/latestChapter & search meta parity', () {
    // 1. Live Fanqie drought square nested `topic_desc` + `review_feature` schema
    final liveDrought = jsonEncode({
      'data': {
        'cell_view': {
          'topic_data': [
            {
              'title': '私藏虐文，虐到不敢看第二遍',
              'topic_data': {'topic_id': '6922700425972105742'},
              'topic_desc': {
                'topic_id': '6922700425972105742',
                'topic_title': '私藏虐文，虐到不敢看第二遍',
                'pure_content': '点进来的都不会失望，留下你的书单大家相互安利种草',
                'comment_count': 4190,
                'with_book_count': 4009,
                'read_book_count': 727307,
                'gender': 0,
                'hot_book_ids': ['7001', '7002'],
                'server_topic_tags': ['虐文', '情感'],
                'review_feature': {
                  'salvation_count_7d': 566,
                  'show_pv_1d': 1513,
                  'show_pv_7d': 11352,
                  'show_pv_14d': 26367,
                  'retain_1day_rate_for_supress_unlimited_booklist': 0.0667,
                  'topic_gender': '女生向',
                },
              },
            },
          ],
        },
      },
    });
    final parsedTopics = MobileIntelLogService.parseDroughtSquareJson(liveDrought);
    expect(parsedTopics.length, 1);
    expect(parsedTopics.first['saved_count'], 727307);
    expect(parsedTopics.first['post_count'], 4190);
    expect(parsedTopics.first['description'], contains('点进来的都不会失望'));
    final extra = jsonDecode(parsedTopics.first['extra_metrics_json'] as String) as Map<String, dynamic>;
    expect(extra['topic_gender'], '女频');
    expect(extra['salvation_count_7d'], 566);
    expect(extra['server_topic_tags'], ['虐文', '情感']);

    // 2. Pure-Dart WOFF 1.0 decoder + Qidian `@font-face` & `&#183;` cleanup
    final postBuf = ByteData(42)
      ..setUint32(0, 0x00020000, Endian.big)
      ..setUint16(32, 4, Endian.big)
      ..setUint16(34, 0, Endian.big)
      ..setUint16(36, 24, Endian.big) // five
      ..setUint16(38, 21, Endian.big) // two
      ..setUint16(40, 27, Endian.big); // eight
    final cmapBuf = ByteData(40)
      ..setUint16(0, 0, Endian.big)
      ..setUint16(2, 1, Endian.big)
      ..setUint16(4, 3, Endian.big)
      ..setUint16(6, 10, Endian.big)
      ..setUint32(8, 12, Endian.big)
      ..setUint16(12, 12, Endian.big)
      ..setUint32(16, 28, Endian.big)
      ..setUint32(24, 1, Endian.big)
      ..setUint32(28, 100001, Endian.big)
      ..setUint32(32, 100003, Endian.big)
      ..setUint32(36, 1, Endian.big);
    final postBytes = postBuf.buffer.asUint8List();
    final cmapBytes = cmapBuf.buffer.asUint8List();
    final cCmap = Uint8List.fromList(const ZLibEncoder().encode(cmapBytes));
    final cPost = Uint8List.fromList(const ZLibEncoder().encode(postBytes));
    final offCmap = 44 + 40;
    final offPost = offCmap + cCmap.length;
    final totalLen = offPost + cPost.length;
    final woffHdr = ByteData(44)
      ..setUint8(0, 'w'.codeUnitAt(0))
      ..setUint8(1, 'O'.codeUnitAt(0))
      ..setUint8(2, 'F'.codeUnitAt(0))
      ..setUint8(3, 'F'.codeUnitAt(0))
      ..setUint32(4, 0x00010000, Endian.big)
      ..setUint32(8, totalLen, Endian.big)
      ..setUint16(12, 2, Endian.big);
    ByteData makeDir(String tag, int off, int clen, int olen) {
      return ByteData(20)
        ..setUint8(0, tag.codeUnitAt(0))
        ..setUint8(1, tag.codeUnitAt(1))
        ..setUint8(2, tag.codeUnitAt(2))
        ..setUint8(3, tag.codeUnitAt(3))
        ..setUint32(4, off, Endian.big)
        ..setUint32(8, clen, Endian.big)
        ..setUint32(12, olen, Endian.big);
    }

    final woffBytes = <int>[
      ...woffHdr.buffer.asUint8List(),
      ...makeDir('cmap', offCmap, cCmap.length, cmapBytes.length).buffer.asUint8List(),
      ...makeDir('post', offPost, cPost.length, postBytes.length).buffer.asUint8List(),
      ...cCmap,
      ...cPost,
    ];
    final fmap = RankCrawlerMobileService.parseQidianWoffOrTtfDigitMap(woffBytes);
    expect(fmap, {100001: '5', 100002: '2', 100003: '8'});

    const qdHtml = '''
      <ul><li data-bid="1049898328">
        <div class="book-mid-info">
          <h2><a href="//www.qidian.com/book/1049898328/">请勿高考时渡劫</a></h2>
          <p class="author"><a class="name">最白的乌鸦</a><a>都市</a><span>连载</span></p>
          <p class="intro">妖魔鬼怪与修士藏在现代社会。</p>
          <p class="update">最新更新 第三百零三章 布偶熊 &#183; 33分钟前</p>
        </div>
        <div class="total">
          <p><style>@font-face{font-family:tIFGmDHj;src:url('https://qdfepccdn.qidian.com/gtimg/qd_anti_spider/tIFGmDHj.woff');}</style><span>&#100001;&#100002;&#100003;</span>月票</p>
        </div>
      </li></ul>
    ''';
    final decodedQd = RankCrawlerMobileService.applyQidianFontMapToHtml(qdHtml, fmap);
    final qdItems = RankCrawlerMobileService.parseQidianRankHtml(decodedQd, topN: 5);
    expect(qdItems.length, 1);
    expect(qdItems.first['stats_text'], contains('528月票'));
    expect(qdItems.first['stats_text'], isNot(contains('@font-face')));
    expect(qdItems.first['stats_text'], isNot(contains('&#183;')));
    expect(qdItems.first['stats_text'], contains('· 33分钟前'));

    // 3. Qidian detail strips `·` separator tag & avoids TOC `欢迎收藏`
    const qdDetailHtml = '''
      <div class="book-attribute"><span>连载</span><span>·</span><span>签约</span><span>VIP</span><a>都市</a></div>
      <div class="update"><a class="blue" href="/chapter/1049898328/999/">第三百零三章 布偶熊</a></div>
      <div class="volume"><a href="/chapter/1049898328/1/">欢迎收藏</a></div>
      <div id="book-intro-detail">妖魔鬼怪与修士藏在现代社会。</div>
    ''';
    final det = RankCrawlerMobileService.parseBookDetailHtml(qdDetailHtml, 'qidian');
    expect((det['tags'] as List), isNot(contains('·')));
    expect((det['tags'] as List), containsAll(['连载', '签约', 'VIP', '都市']));
    expect(det['latest_chapter'], '第三百零三章 布偶熊');

    // 4. Qidian 6 filter groups (21 categories) & 8 sorts parity + balanced DOM parsing + Fanqie multi-line synopsis
    final qdMeta = RankCrawlerMobileService.parseQidianSearchMeta('', 'https://www.qidian.com/so/%E5%85%A8%E6%B0%91.html');
    final qdGroups = (qdMeta['groups'] as List).cast<Map<String, dynamic>>();
    final qdGroupLabels = qdGroups.map((g) => g['label']).toList();
    expect(qdGroupLabels, ['分类', '状态', '属性', '字数', '品质', '更新时间']);
    expect((qdGroups.first['options'] as List).length, 21);
    final qdSorts = (qdMeta['sorts'] as List).cast<Map<String, dynamic>>();
    final qdSortLabels = qdSorts.map((s) => s['label']).toList();
    expect(qdSortLabels, ['搜索相关性', '更新时间', '总收藏', '总字数', '周推荐票', '月推荐票', '总推荐票', '月票']);

    // Verify nested DOM `.work-filter` with inner <ul><li> is not prematurely truncated and `javascript:` falls back safely
    const qdNestedFilterHtml = '''
      <div class="select-list">
        <div class="work-filter">
          <h4>状态</h4>
          <ul class="row-list">
            <li><a href="javascript:" class="act">连载</a></li>
            <li><a href="/so/%E9%AB%98%E6%AD%A6.html?action=1">完本</a></li>
          </ul>
        </div>
      </div>
    ''';
    final qdDomMeta = RankCrawlerMobileService.parseQidianSearchMeta(
      qdNestedFilterHtml,
      'https://www.qidian.com/so/%E9%AB%98%E6%AD%A6.html',
    );
    final domGroups = (qdDomMeta['groups'] as List).cast<Map<String, dynamic>>();
    expect(domGroups.length, 6);
    final statusGrp = domGroups.firstWhere((g) => g['label'] == '状态');
    final statusOpts = (statusGrp['options'] as List).cast<Map<String, dynamic>>();
    expect(statusOpts.map((o) => o['label']).toList(), ['连载', '完本']);
    expect(statusOpts[1]['url'], 'https://www.qidian.com/so/%E9%AB%98%E6%AD%A6.html?action=1');

    // Verify Fanqie search JSON preserves multi-paragraph `\n` breaks
    final fqMultiLineJson = jsonEncode({
      'data': {
        'total_count': 1,
        'search_book_data_list': [
          {
            'book_id': '7111322661631822859',
            'book_name': '高武：我成为了全系武者',
            'author': '飞儿捉泥鳅',
            'category': '都市高武,系统',
            'abstract': '第一段简介。\n第二段简介。\n\n第三段简介。',
            'creation_status': '0',
            'word_count': '2608719',
            'read_count': '52622',
          }
        ],
      }
    });
    final fqParsed = RankCrawlerMobileService.parseFanqieSearchApiJson(fqMultiLineJson, topN: 10);
    expect(fqParsed.items.length, 1);
    expect(fqParsed.items.first['synopsis'], '第一段简介。\n第二段简介。\n第三段简介。');

    // Verify authoritative plain-text hydration ALWAYS overwrites rank-font-mangled search titles/synopses (no PUA runes left)
    final mangledItem = <String, dynamic>{
      'book_id': '7123456789012345678',
      'title': '理武：像M武明学着t亿vv',
      'author': '魔走',
      'synopsis': '【越就T就精彩，豪5之叫花那】源M复苏，文八外报萧凡友更受原线f城意口，字数很长但不含PUA码位。',
      'cover_url': '',
    };
    RankCrawlerMobileService.applyFanqiePlainMeta(mangledItem, {
      'title': '高武：所有武学我都会亿点点',
      'author': '真实作者',
      'synopsis': '第一段完整简介。\n第二段完整简介。',
      'cover_url': 'https://p3-reading-sign.fqnovelpic.com/test.jpg',
    });
    expect(mangledItem['title'], '高武：所有武学我都会亿点点');
    expect(mangledItem['author'], '真实作者');
    expect(mangledItem['synopsis'], '第一段完整简介。\n第二段完整简介。');

    final fqMeta = RankCrawlerMobileService.buildFanqieSearchMeta('https://fanqienovel.com/search/%E5%85%A8%E6%B0%91?fq_sort=%E6%9C%80%E7%83%AD');
    expect(fqMeta['platform'], 'fanqie');
    expect((fqMeta['groups'] as List).length, 3);
    expect(
      RankCrawlerMobileService.stripFanqieSeoPrefix(
        '番茄小说提供全民神祇，开局SSS级天赋完整版在线免费阅读，精彩小说尽在番茄小说网。【全民神祇】杨凡觉醒SSS级天赋。',
      ),
      '【全民神祇】杨凡觉醒SSS级天赋。',
    );
  });

  test('Mobile anti-risk guards: 7-day SQLite plain cache, 24 RPM host rate limit & 10-min risk circuit breaker', () async {
    final db = LocalDbService.instance;
    final crawler = RankCrawlerMobileService.instance;
    crawler.resetRateAndRiskGuardsForTest();

    // 1. 7-day SQLite plain cache round-trip & expiry filter
    await db.saveFanqiePlainCache({
      '7111322661631822859': {
        'title': '高武：我成为了全系武者',
        'author': '飞儿捉泥鳅',
        'category': '都市高武',
        'synopsis': '第一段简介。\n第二段简介。',
        'cover_url': 'https://p3-reading-sign.fqnovelpic.com/demo.jpg',
        'tags': ['已完结', '都市高武'],
        'word_count': '260.9万字',
      },
    });
    final loaded = await db.loadFanqiePlainCache(['7111322661631822859'], maxAgeDays: 7);
    expect(loaded['7111322661631822859']?['title'], '高武：我成为了全系武者');
    expect(loaded['7111322661631822859']?['synopsis'], '第一段简介。\n第二段简介。');
    expect(loaded['7111322661631822859']?['tags'], ['已完结', '都市高武']);

    // 2. Per-host sliding-window rate limiter blocks calls above RPM ceiling
    for (int i = 0; i < 3; i++) {
      expect(crawler.tryAcquireRateSlot('https://fanqienovel.com/page/$i', rpm: 3), isTrue);
    }
    expect(crawler.tryAcquireRateSlot('https://fanqienovel.com/page/99', rpm: 3), isFalse);
    // Different host remains unaffected
    expect(crawler.tryAcquireRateSlot('https://www.qidian.com/book/1/', rpm: 3), isTrue);

    // 3. Risk response detector & circuit-breaker cooldown short-circuits detail fetches
    expect(RankCrawlerMobileService.isFanqieRiskResponse(403, 'Forbidden'), isTrue);
    expect(RankCrawlerMobileService.isFanqieRiskResponse(429, 'Too Many Requests'), isTrue);
    expect(RankCrawlerMobileService.isFanqieRiskResponse(200, '<html>请完成安全验证 verifycenter</html>'), isTrue);
    expect(
      RankCrawlerMobileService.isFanqieRiskResponse(
        200,
        '<html><body>${'<div class="page-abstract-content">正常简介</div>' * 40}</body></html>',
      ),
      isFalse,
    );

    crawler.triggerFanqieRiskCooldown(minutes: 10, reason: '测试风控冷却');
    expect(crawler.isFanqieRiskCoolingDown(), isTrue);
    expect(crawler.fanqieRiskCooldownRemainingSec(), greaterThan(500));

    // Uncached Fanqie detail immediately returns risk_blocked without network/WebView
    final blocked = await crawler.fetchBookDetail(platform: 'fanqie', bookId: '9999999999999999999');
    expect(blocked['risk_blocked'], isTrue);
    expect((blocked['notice'] ?? '').toString(), contains('冷却'));

    crawler.resetRateAndRiskGuardsForTest();
  });

  test('All 5 themes enforce concrete non-white Chip label contrast & m.qidian.com mobile rank parser extracts clean titles', () {
    // 1. Regression guard: ChipThemeData.labelStyle & secondaryLabelStyle MUST have concrete non-null color
    //    (using WidgetStateTextStyle here yields null .color in RawChip DefaultTextStyle -> invisible white text!)
    for (final p in AppTheme.presets) {
      final td = AppTheme.themeForPreset(p.id);
      final ls = td.chipTheme.labelStyle;
      final sls = td.chipTheme.secondaryLabelStyle;
      expect(ls?.color, isNotNull, reason: 'Preset ${p.id} chip labelStyle.color must be concrete');
      expect(sls?.color, isNotNull, reason: 'Preset ${p.id} chip secondaryLabelStyle.color must be concrete');
      final bgLum = (td.chipTheme.backgroundColor ?? p.surface).computeLuminance();
      final fgLum = ls!.color!.computeLuminance();
      final ratio = (bgLum > fgLum ? (bgLum + 0.05) / (fgLum + 0.05) : (fgLum + 0.05) / (bgLum + 0.05));
      expect(ratio, greaterThan(4.5), reason: 'Preset ${p.id} unselected ChoiceChip contrast ratio must exceed 4.5:1');
    }

    // 2. Regression guard: m.qidian.com mobile HTML wraps <h4> title + <p class="book-desc"> inside <a class="book-layout">
    const mobileQidianHtml = '''
      <ol class="book-ol">
        <li class="book-li">
          <a href="//m.qidian.com/book/103999001/" class="book-layout">
            <img src="//bookcover.yuewen.com/qdbimg/349573/103999001/150" class="book-cover" />
            <div class="book-cell">
              <h4 class="book-title">夜无疆</h4>
              <p class="book-desc">那一天太阳落下再也没有升起，长夜降临人间，少年提灯前行。</p>
              <div class="book-meta">
                <div class="book-meta-l"><span class="book-author">辰东</span></div>
                <div class="book-meta-r"><em class="tag-small">玄幻</em><em class="tag-small">连载</em><em class="tag-small">128.5万字</em></div>
              </div>
            </div>
          </a>
        </li>
      </ol>
    ''';
    final parsedMob = RankCrawlerMobileService.parseQidianRankHtml(mobileQidianHtml, topN: 10);
    expect(parsedMob.length, 1);
    expect(parsedMob.first['title'], '夜无疆');
    expect(parsedMob.first['author'], '辰东');
    expect(parsedMob.first['category'], '玄幻');
    expect((parsedMob.first['synopsis'] ?? '').toString(), contains('长夜降临'));
    expect((parsedMob.first['stats_text'] ?? '').toString(), contains('128.5万字'));
  });

  test('EPUB/GBK decoding, lkong_writer_config normalization, beat_sheet prompt, poison rules, and stats cleanup', () {
    final storage = StorageExportService.instance;
    final sampleProj = NovelProject(
      title: '测试书',
      genre: '玄幻',
      worldBible: '## 市场读者毒点避坑红线\n- 【严禁圣母心 / 强行原谅仇人】',
      createdAt: '2026-01-01',
      updatedAt: '2026-01-01',
    );
    final epubBytes = storage.buildEpubBytes(sampleProj, [
      Chapter(projectId: 1, chapterNum: 1, title: '第一章 破局', content: '寒风吹过城门。', updatedAt: '2026-01-01'),
      Chapter(projectId: 1, chapterNum: 2, title: '第二章 反杀', content: '刀锋落定，尘埃散尽。', updatedAt: '2026-01-01'),
    ]);
    final extractedEpub = storage.extractTextFromFileBytes('sample.epub', epubBytes);
    expect(extractedEpub, contains('第一章 破局'));
    expect(extractedEpub, contains('寒风吹过城门。'));
    expect(extractedEpub, contains('第二章 反杀'));
    expect(extractedEpub, isNot(contains('<xhtml')));

    final gbkSample = gbk.encode('第一章 初入边陲\n少年握紧长刀。');
    expect(storage.extractTextFromFileBytes('gbk_novel.txt', gbkSample), contains('初入边陲'));

    final imported = AppSettings.fromImportedMap({
      'app': 'lkong_writer_settings',
      'pg_dsn': ' postgres://127.0.0.1:5432/db ',
      'obj_provider': 's3',
      'obj_endpoint': ' https://cos.ap-beijing.myqcloud.com ',
      'obj_bucket': ' novel ',
      'obj_access_key': ' AKID_TRIM ',
      'obj_secret_key': ' SECRET_TRIM ',
    });
    expect(imported.remoteDbUrl, 'postgres://127.0.0.1:5432/db');
    expect(imported.objAccessKey, 'AKID_TRIM');
    expect(imported.objSecretKey, 'SECRET_TRIM');
    expect(imported.storageMode, 'object_storage');

    final beatMsgs = WebnovelEngine.buildWriterMessages(
      project: sampleProj,
      mode: 'beat_sheet',
      platformStyle: PlatformStyle.qidianClassic,
      instruction: '',
      draftText: '',
      chapterOutline: '',
      referenceChunks: const [],
      includeWorldBible: true,
      includeCharacters: false,
      targetWords: 2000,
    );
    expect(beatMsgs.first['content'], contains('严禁撰写连贯小说正文'));
    expect(beatMsgs.last['content'], isNot(contains('请继续撰写下一段正文')));
    expect(beatMsgs.last['content'], contains('节拍'));

    final comp = WebnovelEngine.runComplianceCheck(
      '他心软了，冷哼一声：今天暂且放你一马。',
      worldBible: sampleProj.worldBible,
    );
    expect(comp.passed, false);
    expect(comp.activePoisonRules, contains('严禁圣母心 / 强行原谅仇人'));
    expect(comp.hits.map((h) => h.match), contains('放你一马'));

    expect(
      RankCrawlerMobileService.cleanRankStatsText('连载中 | 在读： | | 12.3万 | 悬疑脑洞 | 最近更新：', category: '悬疑脑洞'),
      '连载中 · 在读：12.3万',
    );
  });

  test('LocalDesktopBridgeServer handles extended v4 routes, EPUB export, poison rules, and theme sync', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final prevThemeMode = AppTheme.themeModeNotifier.value;
      final bridge = LocalDesktopBridgeServer.instance;
      final baseUrl = await bridge.ensureStarted();
      final client = HttpClient();

      Future<({int status, String body, List<int> bytes, String contentType})> reqJson(
        String method,
        String path, [
        Map<String, dynamic>? body,
      ]) async {
        final r = await client.openUrl(method, Uri.parse(baseUrl).resolve(path));
        if (body != null) {
          r.headers.contentType = ContentType.json;
          r.add(utf8.encode(jsonEncode(body)));
        }
        final resp = await r.close();
        final bytes = await resp.expand((e) => e).toList();
        final ct = resp.headers.contentType?.mimeType ?? '';
        return (status: resp.statusCode, body: utf8.decode(bytes, allowMalformed: true), bytes: bytes, contentType: ct);
      }

      try {
        // 1. Settings import (pg_dsn + embedding_mode) & embedding test
        final imp = await reqJson('POST', '/api/settings/import', {
          'settings': {
            'pg_dsn': 'postgres://127.0.0.1/moshu',
            'embedding_mode': 'local_hybrid',
            'obj_endpoint': 'https://cos.example.com',
            'obj_bucket': 'bucket1',
            'obj_access_key': ' KEY_A ',
            'obj_secret_key': ' SEC_B ',
          }
        });
        expect(imp.status, 200);
        final sGet = await reqJson('GET', '/api/settings');
        final sMap = jsonDecode(sGet.body) as Map<String, dynamic>;
        expect(sMap['embedding_mode'], 'local_hybrid');
        final embTest = await reqJson('POST', '/api/settings/test', {'tier': 'embedding'});
        expect(embTest.status, 200);
        expect(jsonDecode(embTest.body)['ok'], isTrue);

        // 2. Theme sync endpoint toggles Light <-> Dark cleanly
        final tDark = await reqJson('POST', '/api/_mobile/theme', {'theme': 'dark'});
        expect(tDark.status, 200);
        expect(AppTheme.themeModeNotifier.value, ThemeMode.dark);
        await reqJson('POST', '/api/_mobile/theme', {'theme': 'light'});
        expect(AppTheme.themeModeNotifier.value, ThemeMode.light);

        // 3. Project, chapter, scenes/assemble, pacing-radar, foreshadow-dashboard, export-epub, compliance poison check
        final projRes = await reqJson('POST', '/api/projects', {
          'title': '桥接测试书',
          'genre': '玄幻',
          'world_bible': '## 市场读者毒点避坑红线\n- 【严禁圣母心 / 强行原谅仇人】',
        });
        expect(projRes.status, 200);
        final pid = (jsonDecode(projRes.body)['id'] as num).toInt();

        final chRes = await reqJson('POST', '/api/projects/$pid/chapters', {
          'chapter_num': 1,
          'title': '第一章 测试',
          'content': '初始内容',
        });
        final cid = (jsonDecode(chRes.body)['id'] as num).toInt();

        await reqJson('POST', '/api/projects/$pid/chapters/$cid/scenes', {
          'scene_order': 1,
          'title': '场景一',
          'content': '黑夜微雨，刀光骤起。',
        });
        final asmRes = await reqJson('POST', '/api/projects/$pid/chapters/$cid/scenes/assemble', {});
        expect(asmRes.status, 200);
        expect(jsonDecode(asmRes.body)['content'], contains('刀光骤起'));

        final epubRes = await reqJson('GET', '/api/projects/$pid/export-epub');
        expect(epubRes.status, 200);
        expect(epubRes.contentType, 'application/epub+zip');
        expect(StorageExportService.instance.extractTextFromFileBytes('out.epub', epubRes.bytes), contains('刀光骤起'));

        final compRes = await reqJson('POST', '/api/writer/compliance-check', {
          'project_id': pid,
          'text': '主角犹豫半晌，竟决定放你一马。',
        });
        expect(compRes.status, 200);
        final compObj = jsonDecode(compRes.body) as Map<String, dynamic>;
        expect(compObj['passed'], isFalse);
        expect(compObj['active_poison_rules'], contains('严禁圣母心 / 强行原谅仇人'));

        // 4. Foreshadow dashboard & pacing radar
        await reqJson('POST', '/api/projects/$pid/entities', {
          'name': '神秘玉佩',
          'category': '伏笔',
          'status': '未回收',
          'last_updated_chapter': 1,
        });
        final fdRes = await reqJson('GET', '/api/projects/$pid/foreshadow-dashboard');
        expect(fdRes.status, 200);
        expect(jsonDecode(fdRes.body)['open_count'], greaterThanOrEqualTo(1));

        final prRes = await reqJson('GET', '/api/projects/$pid/pacing-radar');
        expect(prRes.status, 200);
        expect(jsonDecode(prRes.body)['total_chapters'], 1);

        // 5. RAG book export-chunks & trends ingest-raw
        final ragList = jsonDecode((await reqJson('GET', '/api/rag/books')).body) as List;
        if (ragList.isNotEmpty) {
          final bid = (ragList.first['id'] as num).toInt();
          final expChunks = await reqJson('GET', '/api/rag/books/$bid/export-chunks');
          expect(expChunks.status, 200);
          expect(jsonDecode(expChunks.body)['book'], isNotNull);
        }

        final ingestRes = await reqJson('POST', '/api/trends/ingest-raw', {
          'source_name': '测试采集榜',
          'url': 'https://fanqienovel.com/rank/1_2_258',
          'platform': 'fanqie',
          'captured_links': [
            {'title': '测试神作一号', 'url': 'https://fanqienovel.com/page/7000000000000000001'},
          ],
        });
        expect(ingestRes.status, 200);
        final ingestObj = jsonDecode(ingestRes.body) as Map<String, dynamic>;
        expect((ingestObj['items'] as List).first['title'], '测试神作一号');
      } finally {
        client.close(force: true);
        if (AppTheme.themeModeNotifier.value != prevThemeMode) {
          AppTheme.toggleDarkMode();
        }
        await bridge.stop();
      }
    }, _DirectHttpOverrides());
  });

  testWidgets('Review-push regressions: broken EPUB, OPF ../ paths, Phone initialDetailOpen, 0-chapter flush',
      (tester) async {
    // 1. Corrupt EPUB returns empty string (no binary ZIP fallback); relative OPF ../Text path resolves cleanly.
    expect(
      StorageExportService.instance.extractTextFromFileBytes('broken.epub', [0x50, 0x4b, 0x03, 0x04, 0xff, 0xfe, 0x80]),
      isEmpty,
    );
    final relArchive = Archive()
      ..addFile(ArchiveFile.string(
        'META-INF/container.xml',
        '<container version="1.0"><rootfiles><rootfile full-path="OPS/package.opf"/></rootfiles></container>',
      ))
      ..addFile(ArchiveFile.string(
        'OPS/package.opf',
        '<package><manifest><item id="c1" href="../Text/ch1.xhtml" media-type="application/xhtml+xml"/></manifest>'
        '<spine><itemref idref="c1"/></spine></package>',
      ))
      ..addFile(ArchiveFile.string(
        'Text/ch1.xhtml',
        '<html><body><p>相对路径第一章正文</p></body></html>',
      ));
    final relBytes = ZipEncoder().encode(relArchive);
    expect(
      StorageExportService.instance.extractTextFromFileBytes('rel.epub', relBytes),
      contains('相对路径第一章正文'),
    );

    // 2. Phone initialDetailOpen opens detail view directly instead of trapping on bookshelf hub.
    final created = await tester.runAsync(() async {
      return LocalDbService.instance.createProject(
        NovelProject(
          title: '融合直达测试书',
          genre: '玄幻',
          createdAt: '2026-12-22T21:20:00',
          updatedAt: '2026-12-22T21:20:00',
        ),
      );
    });
    expect(created?.id, isNotNull);

    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.themeForPreset('editorial'),
        home: Scaffold(
          body: ProjectAssetsScreen(
            activeProjectId: created!.id,
            initialDetailOpen: true,
            onSelectProject: (_) {},
            onJumpToWriter: (_) {},
            onOpenFusion: () {},
          ),
        ),
      ),
    );
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 250)));
    await tester.pumpAndSettle();
    expect(find.text('融合直达测试书'), findsWidgets);
    expect(find.text('世界观'), findsOneWidget);

    // 3. Zero-chapter WriterWorkbenchScreen flushes unsaved draft to Chapter 1 on dispose.
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.themeForPreset('editorial'),
        home: Scaffold(
          body: WriterWorkbenchScreen(
            activeProjectId: created.id,
            onSelectProject: (_) {},
            onZenModeChanged: (_) {},
          ),
        ),
      ),
    );
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 250)));
    await tester.pumpAndSettle();
    final draftField = find.byWidgetPredicate(
      (w) => w is TextField && (w.decoration?.hintText?.contains('开始写作') ?? false),
    );
    expect(draftField, findsOneWidget);
    await tester.enterText(draftField, '零章节自动落库正文内容');
    await tester.pump();
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump();
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 350)));
    await tester.pump();
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 200)));
    final savedChapters = await tester.runAsync(() => LocalDbService.instance.listChapters(created.id!));
    expect(savedChapters!.length, 1);
    expect(savedChapters.first.content, contains('零章节自动落库正文内容'));
  });

  test('Mobile V4 writer engine: 5-track genre routing, De-AI 4.0 clichés, L1 prevChapterTail & clean system/user split', () {
    // 1. 5-track genre routing
    expect(WebnovelEngine.resolveGenreTrack('悬疑诡异')['key'], 'suspense_mystery');
    expect(WebnovelEngine.resolveGenreTrack('历史权谋')['key'], 'history_intrigue');
    expect(WebnovelEngine.resolveGenreTrack('都市脑洞')['key'], 'urban_brainhole');
    expect(WebnovelEngine.resolveGenreTrack('古言甜宠')['key'], 'character_romance');
    expect(WebnovelEngine.resolveGenreTrack('传统玄幻')['key'], 'upgrade_thrill');

    // 2. De-AI 4.0 detects new-gen simile / triad clichés
    final deAi = WebnovelEngine.runDeAiCheck(
      '空气中弥漫着血腥味，寒意像一把钝刀划过。\n没有废话。没有犹豫。只有冷意。\n那一刻他突然明白了全部真相。',
    );
    expect(deAi.hits.length, greaterThanOrEqualTo(2));
    expect(deAi.structuralWarnings.any((w) => w.contains('章尾')), isTrue);
    expect(deAi.score, lessThan(80));

    // 3. buildWriterMessages keeps system compact and places worldBible + L1 prevChapterTail in user message
    final proj = NovelProject(
      id: 1,
      title: '红雾规则',
      genre: '悬疑诡异',
      logline: '医院夜班规则怪谈',
      worldBible: '## 核心规则\n午夜十二点禁止照镜子。',
      characterMatrix: '## 林深\n冷静、说话不超过十个字。',
      createdAt: '2026-12-22',
      updatedAt: '2026-12-22',
    );
    final msgs = WebnovelEngine.buildWriterMessages(
      project: proj,
      mode: 'expand_outline',
      platformStyle: PlatformStyle.fanqieFast,
      instruction: '推进二楼走廊冲突',
      draftText: '',
      chapterOutline: '推开值班室门发现病历单',
      referenceChunks: const [],
      targetWords: 1800,
      includeWorldBible: true,
      includeCharacters: true,
      prevSummaries: '第1章《值夜》：林深拿到404钥匙',
      prevChapterTail: '门把手渗出一层细密水珠，走廊尽头的灯突然熄灭。',
      exampleSeed: 2,
    );
    expect(msgs.length, 2);
    expect(msgs[1]['content'], contains('悬疑诡异'));
    expect(msgs[1]['content'], contains('单段不超过 65 字'));
    expect(msgs[0]['content']!.length, lessThan(900));
    expect(msgs[1]['content'], contains('门把手渗出一层细密水珠'));
    expect(msgs[1]['content'], contains('午夜十二点禁止照镜子'));

    // 4. RankCrawlerMobileService.parseJsonObjectRobust handles <think> + fences + trailing commas cleanly
    const malformedJson = '''
<think>先推理一下拆书结构</think>
```json
{
  "summary_verdict": "强钩子开篇",
  "style_dna_rules": ["短句爆破", "动作驱动",],
  "scene_style_dna": {"battle": "三招定胜负",},
}
```
''';
    final parsed = RankCrawlerMobileService.parseJsonObjectRobust(malformedJson);
    expect(parsed, isNotNull);
    expect(parsed!['summary_verdict'], '强钩子开篇');
    expect((parsed['style_dna_rules'] as List).length, 2);
    expect((parsed['scene_style_dna'] as Map)['battle'], '三招定胜负');

    // 5. extractOverusedPhrasesLocal catches odd-indexed repeated phrases & filters stop words
    const repeatedProse =
        '清晨院里起雾，他端起茶碗喝了两口，又不知道门外是谁，这一刻脚步声停在石阶下。\n'
        '午后账房闷热，遂端起茶碗压住火气，却不知道掌柜早走了，这一刻算盘珠子滚落一地。\n'
        '黄昏巷口风急，便端起茶碗盯着窗格，仍不知道暗桩藏在哪，这一刻灯笼被风吹得乱晃。\n'
        '深夜驿馆寂静，刚端起茶碗没再开口，更不知道密信已失窃，这一刻屋瓦上传来轻响。';
    final overused = WebnovelEngine.extractOverusedPhrasesLocal(repeatedProse, minCount: 3, maxItems: 6);
    expect(overused, contains('端起茶碗'));
    expect(overused.contains('不知道'), isFalse);
    expect(overused.contains('这一刻'), isFalse);
  });

  test('Fanqie App show_type=511 new-book parser, SSOT rules JSON loader, and incremental cloud sync merge', () async {
    // 1. Fanqie App 新书榜 (algo_type=108, show_type=511) nested sub-cells + DFS JSON-string fallback
    final nested511 = jsonEncode({
      'code': 0,
      'data': {
        'cell_view': {
          'show_type': 511,
          'cell_name': '新书榜',
          'sub_cells': [
            {
              'card_list': [
                {
                  'book_data': [
                    {
                      'book_id': '7799001122',
                      'book_name': '我在诡异世界修仙',
                      'author': '青灯客',
                      'category': '玄幻脑洞',
                      'word_number': '126000',
                      'rank_score': '980万新书热度',
                    },
                    {
                      'bookId': '7799003344',
                      'bookName': '大明开局退婚锦衣卫',
                      'authorName': '墨山河',
                      'wordNumber': '89000',
                    },
                  ],
                },
              ],
            },
          ],
        },
      },
    });
    final parsed511 = MobileIntelLogService.parseFanqieAppRankJson(nested511, algoType: '108', topN: 20);
    expect(parsed511.length, 2);
    expect(parsed511[0]['title'], '我在诡异世界修仙');
    expect(parsed511[1]['title'], '大明开局退婚锦衣卫');

    final deep511 = jsonEncode({
      'code': 0,
      'data': {
        'cell_view': {
          'show_type': 511,
          'extra_blob': jsonEncode({
            'wrapped': [
              {'book_id': '7799005566', 'book_name': '序列零号玩家', 'author': '深空行者', 'word_number': '150000'},
            ],
          }),
        },
      },
    });
    final parsedDeep = MobileIntelLogService.parseFanqieAppRankJson(deep511, algoType: '108', topN: 10);
    expect(parsedDeep.length, 1);
    expect(parsedDeep.first['title'], '序列零号玩家');

    // 2. P0 SSOT rules file loads cleanly from assets/engine_rules.json
    final rulesFile = File('assets/engine_rules.json');
    expect(rulesFile.existsSync(), isTrue);
    expect(WebnovelEngine.loadRulesFromJsonString(rulesFile.readAsStringSync()), isTrue);
    expect(WebnovelEngine.resolveGenreTrack('规则怪谈')['key'], 'suspense_mystery');
    expect(WebnovelEngine.getSceneSamplingParams('battle')['temperature'], closeTo(0.72, 0.001));

    // 3. P1a Incremental cloud sync preserves newer local chapter & skips unchanged chapters
    final db = LocalDbService.instance;
    final created = await db.createProject(
      NovelProject(
        title: '移动端增量同步测试',
        genre: '悬疑诡异',
        logline: '本地较新核心梗',
        createdAt: '2026-12-20T10:00:00',
        updatedAt: '2026-12-23T12:00:00',
      ),
    );
    await db.createChapter(
      Chapter(
        projectId: created.id!,
        chapterNum: 1,
        title: '第1章 本地新版',
        content: '本地较新的第一章正文。',
        updatedAt: '2026-12-23T12:00:00',
      ),
    );
    await db.createChapter(
      Chapter(
        projectId: created.id!,
        chapterNum: 2,
        title: '第2章 本地旧版',
        content: '本地较旧的第二章正文。',
        updatedAt: '2026-12-21T08:00:00',
      ),
    );
    final bundle = <String, dynamic>{
      'projects': [
        {
          'project': {
            'title': '移动端增量同步测试',
            'genre': '悬疑诡异',
            'logline': '远端旧核心梗',
            'world_bible': '远端补齐世界观',
            'updated_at': '2026-12-22T09:00:00',
          },
          'chapters': [
            {
              'chapter_num': 1,
              'title': '第1章 远端旧版',
              'content': '远端较旧的第一章正文。',
              'updated_at': '2026-12-22T09:00:00',
            },
            {
              'chapter_num': 2,
              'title': '第2章 远端新版',
              'content': '远端较新的第二章正文。',
              'updated_at': '2026-12-23T10:00:00',
            },
          ],
        },
      ],
    };
    final s1 = await ObjectStorageService.instance.applyWorkspaceBundle(bundle, db);
    expect(s1['conflicts_preserved'], 2);
    expect(s1['updated_chapters'], 1);
    final mergedProj = await db.getProject(created.id!);
    expect(mergedProj!.logline, '本地较新核心梗');
    expect(mergedProj.worldBible, '远端补齐世界观');
    final mergedChs = await db.listChapters(created.id!);
    expect(mergedChs.firstWhere((c) => c.chapterNum == 1).content, '本地较新的第一章正文。');
    expect(mergedChs.firstWhere((c) => c.chapterNum == 2).content, '远端较新的第二章正文。');
  });

  test('MobileIntelLogService records AI usage logs with scene/model/cache tokens and supports filter & CSV/JSON export', () async {
    final svc = MobileIntelLogService.instance;
    await svc.clearLlmMetrics();

    await svc.recordLlmUsage(
      tier: 'writer',
      model: 'deepseek-chat',
      callType: 'stream',
      latencyMs: 1450,
      promptTokens: 3000,
      completionTokens: 600,
      cachedTokens: 2100,
      cacheCreationTokens: 120,
      scene: 'writer.generate_expand_outline',
      sceneDetail: 'expand_outline (battle)',
      ok: true,
    );
    await svc.recordLlmUsage(
      tier: 'architect',
      model: 'deepseek-reasoner',
      callType: 'chat',
      latencyMs: 3200,
      promptTokens: 1500,
      completionTokens: 400,
      cachedTokens: 0,
      reasoningTokens: 280,
      scene: 'deconstruct.book_dna',
      sceneDetail: '《测试榜书》',
      ok: true,
    );

    final all = await svc.getLlmMetricsSummary(limit: 50);
    expect(all['total_calls'], 2);
    expect(all['total_prompt_tokens'], 4500);
    expect(all['total_completion_tokens'], 1000);
    expect(all['total_cached_tokens'], 2100);
    expect(all['total_cache_creation_tokens'], 120);
    expect(all['total_reasoning_tokens'], 280);
    expect(all['total_tokens'], 5500);
    expect((all['by_model'] as List).length, 2);
    expect((all['by_scene'] as List).length, 2);
    expect((all['by_day'] as List).length, 1);

    final byScene = await svc.getLlmMetricsSummary(scene: 'deconstruct.book_dna');
    expect(byScene['total_calls'], 1);
    final firstItem = (byScene['items'] as List).first as Map<String, dynamic>;
    expect(firstItem['scene_label'], '全书爆款DNA合成');
    expect(firstItem['scene_detail'], '《测试榜书》');

    final csv = await svc.exportLlmUsage(fmt: 'csv', model: 'deepseek-chat');
    expect(csv.filename.endsWith('.csv'), isTrue);
    expect(csv.content, contains('deepseek-chat'));
    expect(csv.content, contains('按纲扩写正文'));
    expect(csv.content, isNot(contains('deepseek-reasoner')));

    final jsonExp = await svc.exportLlmUsage(fmt: 'json');
    expect(jsonExp.filename.endsWith('.json'), isTrue);
    expect(jsonExp.content, contains('deconstruct.book_dna'));

    expect(await svc.clearLlmMetrics(), 2);
    expect((await svc.getLlmMetricsSummary())['total_calls'], 0);
  });

  test('Thinking mode routing, multi-rule cost evaluation (peak/off-peak & context tiers) & auto cloud sync config', () async {
    // 1. Thinking mode auto routing for DeepSeek V4/Flash & explicit Qwen enable_thinking
    final autoSettings = AppSettings(
      architectThinkingMode: 'auto',
      writerThinkingMode: 'auto',
      fastThinkingMode: 'auto',
    );
    final archCtrl = LlmClientService.resolveThinkingControl(autoSettings, 'architect', 'deepseek-flash');
    expect(archCtrl.thinkingActive, isTrue);
    expect(archCtrl.extraParams, {'thinking': {'type': 'enabled'}});

    final writerCtrl = LlmClientService.resolveThinkingControl(autoSettings, 'writer', 'deepseek-v4-flash');
    expect(writerCtrl.thinkingActive, isFalse);
    expect(writerCtrl.extraParams, {'thinking': {'type': 'disabled'}});

    final fastCtrl = LlmClientService.resolveThinkingControl(autoSettings, 'fast', 'deepseek-v4-pro');
    expect(fastCtrl.thinkingActive, isFalse);
    expect(fastCtrl.extraParams, {'thinking': {'type': 'disabled'}});

    final legacyCtrl = LlmClientService.resolveThinkingControl(autoSettings, 'writer', 'deepseek-chat');
    expect(legacyCtrl.extraParams, isNull);
    expect(legacyCtrl.thinkingActive, isNull);

    final qwenOn = LlmClientService.resolveThinkingControl(
      AppSettings(architectThinkingMode: 'enabled'),
      'architect',
      'qwen-flash',
    );
    expect(qwenOn.extraParams, {'enable_thinking': true});
    expect(qwenOn.thinkingActive, isTrue);

    final defaultCtrl = LlmClientService.resolveThinkingControl(
      AppSettings(architectThinkingMode: 'default'),
      'architect',
      'deepseek-flash',
    );
    expect(defaultCtrl.extraParams, isNull);

    // 2. Peak / off-peak & context-length tier pricing engine
    final rules = MobileIntelUsageExt.defaultLlmPricingRules();
    final dsPeak = MobileIntelUsageExt.evaluateCallCostRmb(
      model: 'deepseek-flash',
      promptTokens: 1000000,
      cachedTokens: 500000,
      cacheCreationTokens: 0,
      completionTokens: 1000000,
      reasoningTokens: 0,
      createdAt: '2026-12-24T10:30:00',
      rules: rules,
    );
    expect(dsPeak.matched, isTrue);
    expect(dsPeak.cost, closeTo(9.02, 0.001));
    expect(dsPeak.offPeakSaved, closeTo(0.0, 0.001));
    expect(dsPeak.badge, contains('高峰时段'));

    final dsOff = MobileIntelUsageExt.evaluateCallCostRmb(
      model: 'deepseek-flash',
      promptTokens: 1000000,
      cachedTokens: 500000,
      cacheCreationTokens: 0,
      completionTokens: 1000000,
      reasoningTokens: 0,
      createdAt: '2026-12-24T21:00:00',
      rules: rules,
    );
    expect(dsOff.matched, isTrue);
    expect(dsOff.cost, closeTo(4.51, 0.001));
    expect(dsOff.offPeakSaved, closeTo(4.51, 0.001));
    expect(dsOff.badge, contains('空闲时段'));

    final qwenTier2 = MobileIntelUsageExt.evaluateCallCostRmb(
      model: 'qwen-flash',
      promptTokens: 200000,
      cachedTokens: 0,
      cacheCreationTokens: 0,
      completionTokens: 10000,
      reasoningTokens: 0,
      createdAt: '2026-12-24T10:00:00',
      rules: rules,
    );
    expect(qwenTier2.matched, isTrue);
    expect(qwenTier2.cost, closeTo(0.09, 0.0001));
    expect(qwenTier2.badge, contains('128K–256K'));

    // 3. Pricing persistence & summary evaluation in SQLite
    final svc = MobileIntelLogService.instance;
    await svc.clearLlmMetrics();
    await svc.saveLlmPricingRules([
      {
        'pattern': 'custom-fast',
        'label': 'Custom',
        'currency': 'CNY',
        'inputPer1M': 1.0,
        'cachedPer1M': 0.1,
        'outputPer1M': 2.0,
      }
    ]);
    expect((await svc.loadLlmPricingRules()).first['pattern'], 'custom-fast');
    await svc.resetLlmPricingRules();
    expect((await svc.loadLlmPricingRules()).any((r) => r['pattern'] == 'deepseek-flash'), isTrue);

    await svc.recordLlmUsage(
      tier: 'architect',
      model: 'deepseek-flash',
      callType: 'chat',
      latencyMs: 900,
      promptTokens: 100000,
      completionTokens: 10000,
      cachedTokens: 50000,
      ok: true,
    );
    final summ = await svc.getLlmMetricsSummary(limit: 10);
    expect((summ['estimated_cost_rmb'] as num).toDouble(), greaterThan(0));
    final firstLog = (summ['items'] as List).first as Map<String, dynamic>;
    expect(firstLog['pricing_matched'], isTrue);
    expect(firstLog['pricing_badge'], anyOf(contains('高峰时段'), contains('空闲时段')));
    await svc.clearLlmMetrics();

    // 4. Auto cloud sync settings & object storage config detection
    final sDefault = AppSettings();
    expect(sDefault.autoCloudSync, isTrue);
    final sEmpty = AppSettings.fromMap({});
    expect(sEmpty.autoCloudSync, isTrue);
    final sOff = AppSettings.fromMap({'auto_cloud_sync': 'false', 'architect_thinking_mode': 'enabled'});
    expect(sOff.autoCloudSync, isFalse);
    expect(sOff.architectThinkingMode, 'enabled');
    expect(ObjectStorageService.isConfigured(AppSettings()), isFalse);
    expect(
      ObjectStorageService.isConfigured(
        AppSettings(
          objProvider: 's3',
          objEndpoint: 'https://oss.example.com',
          objBucket: 'moshu',
          objAccessKey: 'ak',
          objSecretKey: 'sk',
        ),
      ),
      isTrue,
    );
    expect(
      ObjectStorageService.isConfigured(
        AppSettings(
          objProvider: 'supabase_storage',
          objEndpoint: 'https://xxx.supabase.co',
          objBucket: 'moshu',
          objAccessKey: 'sb_service_key',
          objSecretKey: '',
        ),
      ),
      isTrue,
    );
    expect(
      ObjectStorageService.isConfigured(
        AppSettings(
          objProvider: 'supabase_storage',
          objEndpoint: 'https://xxx.supabase.co',
          objBucket: 'moshu',
          objAccessKey: '',
          objSecretKey: 'only_secret',
        ),
      ),
      isFalse,
    );
  });

  test('Mobile deletion tombstones propagate on mergeWorkspacePayload & applyWorkspaceBundle', () async {
    final db = LocalDbService.instance;
    final oldTs = '2026-12-20T10:00:00';
    final pKeep = await db.createProject(
      NovelProject(
        title: '移动端墓碑主书',
        genre: '玄幻',
        logline: '主线',
        createdAt: oldTs,
        updatedAt: oldTs,
      ),
    );
    final pDel = await db.createProject(
      NovelProject(
        title: '移动端墓碑待删书',
        genre: '都市',
        logline: '待删',
        createdAt: oldTs,
        updatedAt: oldTs,
      ),
    );
    final ch1 = await db.createChapter(
      Chapter(projectId: pKeep.id!, chapterNum: 1, title: '第1章', content: '保留内容', updatedAt: oldTs),
    );
    final ch2 = await db.createChapter(
      Chapter(projectId: pKeep.id!, chapterNum: 2, title: '第2章', content: '待删章节', updatedAt: oldTs),
    );
    expect(ch1.id, isNotNull);

    // Build remote payload snapshot before deletion
    final remoteBefore = <String, dynamic>{
      'schema_version': 4,
      'projects': [
        {
          'project': pKeep.toDbMap(),
          'chapters': [ch1.toDbMap(), ch2.toDbMap()],
        },
        {
          'project': pDel.toDbMap(),
          'chapters': [],
        },
      ],
      'book_deconstruct_reports': [
        {'book_key': 'qidian:tomb1', 'title': '待删拆书', 'updated_at': oldTs},
      ],
    };

    // Delete project & chapter locally -> records tombstones
    await db.deleteProject(pDel.id!);
    await db.deleteChapter(ch2.id!);
    await db.recordSyncTombstone('book_report', 'qidian:tomb1');

    final tombs = await db.loadSyncTombstones();
    expect(tombs.any((t) => t['entity_type'] == 'project' && t['entity_key'] == '移动端墓碑待删书'), isTrue);
    expect(tombs.any((t) => t['entity_type'] == 'chapter' && t['entity_key'] == '移动端墓碑主书::2'), isTrue);

    // 1. Merging for cloud push removes deleted project, chapter & book_report from remote payload
    final localEntries = [
      {
        'project': pKeep.toDbMap(),
        'chapters': [ch1.toDbMap()],
      }
    ];
    final mergedPush = ObjectStorageService.mergeWorkspacePayload(
      remoteBefore,
      localEntries,
      localTombstones: tombs,
    );
    final pushedProjTitles = (mergedPush['projects'] as List)
        .map((e) => ((e as Map)['project'] as Map)['title'])
        .toList();
    expect(pushedProjTitles, contains('移动端墓碑主书'));
    expect(pushedProjTitles, isNot(contains('移动端墓碑待删书')));
    final keepPush = (mergedPush['projects'] as List).first as Map<String, dynamic>;
    expect(((keepPush['chapters'] as List).map((c) => (c as Map)['chapter_num'])).toList(), [1]);
    expect((mergedPush['book_deconstruct_reports'] as List), isEmpty);
    expect((mergedPush['tombstones'] as List).isNotEmpty, isTrue);

    // 2. Pulling old remote bundle locally MUST NOT resurrect deleted project or chapter
    await ObjectStorageService.instance.applyWorkspaceBundle(remoteBefore, db);
    final projsAfterPull = await db.listProjects();
    expect(projsAfterPull.any((p) => p.title == '移动端墓碑待删书'), isFalse);
    final chsAfterPull = await db.listChapters(pKeep.id!);
    expect(chsAfterPull.map((c) => c.chapterNum).toList(), [1]);

    // 3. Applying remote tombstone deletes an existing local project on another device
    final remoteTombBundle = <String, dynamic>{
      'projects': [],
      'tombstones': [
        {
          'entity_type': 'project',
          'entity_key': '移动端墓碑主书',
          'deleted_at': '2026-12-30T12:00:00',
        },
      ],
    };
    final stats = await ObjectStorageService.instance.applyWorkspaceBundle(remoteTombBundle, db);
    expect(stats['tombstones_deleted'], greaterThanOrEqualTo(1));
    expect((await db.listProjects()).any((p) => p.title == '移动端墓碑主书'), isFalse);

    // 4. Recreating project clears tombstone, while cascaded chapter tombstones block old chapters
    final pCascade = await db.createProject(
      NovelProject(title: '级联墓碑测试书', genre: '都市', createdAt: oldTs, updatedAt: oldTs),
    );
    final pCascadeCh = await db.createChapter(
      Chapter(projectId: pCascade.id!, chapterNum: 1, title: '旧第1章', content: '旧内容', updatedAt: oldTs),
    );
    final cascadeBackupGz = GZipEncoder().encode(utf8.encode(jsonEncode(await db.exportFullBackupJson())));
    await db.deleteProject(pCascade.id!);
    final cascadeTombs = await db.loadSyncTombstones();
    expect(cascadeTombs.any((t) => t['entity_type'] == 'project' && t['entity_key'] == '级联墓碑测试书'), isTrue);
    expect(cascadeTombs.any((t) => t['entity_type'] == 'chapter' && t['entity_key'] == '级联墓碑测试书::1'), isTrue);

    // Local full backup restore clears old local tombstones automatically
    await db.importFullBackupBytes(cascadeBackupGz);
    final afterBackupTombs = await db.loadSyncTombstones();
    expect(afterBackupTombs.any((t) => t['entity_type'] == 'project' && t['entity_key'] == '级联墓碑测试书'), isFalse);
    expect(afterBackupTombs.any((t) => t['entity_type'] == 'chapter' && t['entity_key'] == '级联墓碑测试书::1'), isFalse);

    // Renaming a project writes tombstones for old title & chapters
    final restoredCascade = (await db.listProjects()).firstWhere((p) => p.title == '级联墓碑测试书');
    await db.updateProject(restoredCascade.copyWith(title: '级联墓碑测试书_改名'));
    final renameTombs = await db.loadSyncTombstones();
    expect(renameTombs.any((t) => t['entity_type'] == 'project' && t['entity_key'] == '级联墓碑测试书'), isTrue);
    expect(renameTombs.any((t) => t['entity_type'] == 'chapter' && t['entity_key'] == '级联墓碑测试书::1'), isTrue);
    expect(pCascadeCh.id, isNotNull);

    // 5. mergeWorkspacePayload preserves newer remote project/chapter over stale offline local edits
    final newerRemote = <String, dynamic>{
      'schema_version': 4,
      'projects': [
        {
          'project': {
            'title': '时间戳冲突测试书',
            'genre': '玄幻',
            'logline': '电脑端最新梗',
            'updated_at': '2026-12-24T18:00:00',
          },
          'chapters': [
            {
              'chapter_num': 1,
              'title': '第1章 电脑新版',
              'content': '电脑端最新正文',
              'updated_at': '2026-12-24T18:00:00',
            },
          ],
        },
      ],
    };
    final staleLocal = [
      {
        'project': {
          'title': '时间戳冲突测试书',
          'genre': '玄幻',
          'logline': '手机离线旧梗',
          'world_bible': '手机端补充世界观',
          'updated_at': '2026-12-22T09:00:00',
        },
        'chapters': [
          {
            'chapter_num': 1,
            'title': '第1章 手机旧版',
            'content': '手机端离线旧正文',
            'updated_at': '2026-12-22T09:00:00',
          },
        ],
      },
    ];
    final tsMerged = ObjectStorageService.mergeWorkspacePayload(newerRemote, staleLocal);
    final tsProjEntry = (tsMerged['projects'] as List).first as Map<String, dynamic>;
    expect((tsProjEntry['project'] as Map)['logline'], '电脑端最新梗');
    expect((tsProjEntry['project'] as Map)['world_bible'], '手机端补充世界观');
    final tsCh1 = (tsProjEntry['chapters'] as List).first as Map<String, dynamic>;
    expect(tsCh1['title'], '第1章 电脑新版');
    expect(tsCh1['content'], '电脑端最新正文');

    // 6. 404 detection helper & ValueNotifier syncRevision
    expect(ObjectStorageService.isCloudObjectMissingError(Exception('对象存储下载失败 (404): NoSuchKey')), isTrue);
    expect(ObjectStorageService.isCloudObjectMissingError(Exception('对象存储下载失败 (502): Bad Gateway')), isFalse);
    expect(ObjectStorageService.isCloudObjectMissingError(Exception('TimeoutException after 12s')), isFalse);
    expect(ObjectStorageService.instance.syncRevision.value, greaterThanOrEqualTo(0));

    // Recreate originally deleted project clears tombstone
    final recreated = await db.createProject(
      NovelProject(title: '移动端墓碑主书', genre: '玄幻', createdAt: '2026-12-31T00:00:00', updatedAt: '2026-12-31T00:00:00'),
    );
    expect(recreated.id, isNotNull);
    final tombsAfterRecreate = await db.loadSyncTombstones();
    expect(tombsAfterRecreate.any((t) => t['entity_type'] == 'project' && t['entity_key'] == '移动端墓碑主书'), isFalse);

    // 7. Book report anti-regression protection (chapters_analyzed + updated_at + done status)
    await db.upsertBookReportsFromCloud([
      {
        'book_key': 'qidian:mobile_protect20',
        'platform': 'qidian',
        'book_id': '888001',
        'title': '移动防回退拆书',
        'chapters_analyzed': 20,
        'status': 'done',
        'report_json': '{"ver":"20ch"}',
        'updated_at': '2026-12-23T12:00:00',
      }
    ]);
    await db.upsertBookReportsFromCloud([
      {
        'book_key': 'qidian:mobile_protect20',
        'platform': 'qidian',
        'book_id': '888001',
        'title': '移动防回退拆书',
        'chapters_analyzed': 10,
        'status': 'done',
        'report_json': '{"ver":"10ch_stale"}',
        'updated_at': '2026-12-24T12:00:00',
      },
      {
        'book_key': 'qidian:mobile_protect20',
        'platform': 'qidian',
        'book_id': '888001',
        'title': '移动防回退拆书',
        'chapters_analyzed': 20,
        'status': 'error',
        'report_json': '',
        'updated_at': '2026-12-25T12:00:00',
      },
    ]);
    final afterProtected = (await db.listBookReports()).firstWhere((r) => r.bookKey == 'qidian:mobile_protect20');
    expect(afterProtected.chaptersAnalyzed, 20);
    expect(afterProtected.reportJson, '{"ver":"20ch"}');

    await db.upsertBookReportsFromCloud([
      {
        'book_key': 'qidian:mobile_protect20',
        'platform': 'qidian',
        'book_id': '888001',
        'title': '移动防回退拆书',
        'chapters_analyzed': 25,
        'status': 'done',
        'report_json': '{"ver":"25ch"}',
        'updated_at': '2026-12-24T15:00:00',
      }
    ]);
    final afterUpgrade = (await db.listBookReports()).firstWhere((r) => r.bookKey == 'qidian:mobile_protect20');
    expect(afterUpgrade.chaptersAnalyzed, 25);
    expect(afterUpgrade.reportJson, '{"ver":"25ch"}');

    // 8. Bidirectional discovery merge on mobile push (book reports, wind reports, rank lists)
    final remoteDisc = <String, dynamic>{
      'schema_version': 4,
      'projects': [],
      'book_deconstruct_reports': [
        {
          'book_key': 'qidian:shared1',
          'title': '双向合并书',
          'chapters_analyzed': 10,
          'status': 'done',
          'report_json': '{"ver":"10ch"}',
          'exemplars': [{'excerpt': '桌面保留范本'}],
          'updated_at': '2026-12-23T10:00:00',
        },
        {
          'book_key': 'qidian:desktop_only',
          'title': '仅桌面拆书',
          'chapters_analyzed': 12,
          'status': 'done',
          'report_json': '{"ver":"desktop"}',
          'updated_at': '2026-12-23T10:00:00',
        },
      ],
      'trend_wind_reports': [
        {
          'title': '桌面风向',
          'report_md': '# 桌面风向',
          'created_at': '2026-12-23T10:00:00',
          'updated_at': '2026-12-23T10:00:00',
        },
      ],
      'rank_lists': [
        {
          'source_name': '起点月票榜',
          'platform': 'qidian',
          'url': 'https://qidian.com/rank',
          'created_at': '2026-12-23T10:00:00',
          'trend_report': '桌面趋势分析',
          'items': [{'rank_num': 1, 'title': '旧榜一'}],
        },
      ],
    };
    final discMerged = ObjectStorageService.mergeWorkspacePayload(
      remoteDisc,
      const [],
      localBookReports: [
        {
          'book_key': 'qidian:shared1',
          'title': '双向合并书',
          'chapters_analyzed': 18,
          'status': 'done',
          'report_json': '{"ver":"18ch_mobile"}',
          'updated_at': '2026-12-24T10:00:00',
        },
        {
          'book_key': 'fanqie:mobile_new',
          'title': '手机新拆书',
          'chapters_analyzed': 6,
          'status': 'done',
          'report_json': '{"ver":"mobile"}',
          'updated_at': '2026-12-24T11:00:00',
        },
      ],
      localWindReports: [
        {
          'title': '手机新风向',
          'report_md': '# 手机风向',
          'created_at': '2026-12-24T10:00:00',
          'updated_at': '2026-12-24T10:00:00',
        },
      ],
      localRankLists: [
        {
          'source_name': '起点月票榜',
          'platform': 'qidian',
          'url': 'https://qidian.com/rank',
          'source_url': 'https://qidian.com/rank',
          'created_at': '2026-12-24T10:00:00',
          'items': [{'rank_num': 1, 'title': '新榜一'}],
        },
        {
          'source_name': '番茄新书榜',
          'platform': 'fanqie',
          'url': 'https://fanqienovel.com/rank',
          'source_url': 'https://fanqienovel.com/rank',
          'created_at': '2026-12-24T11:00:00',
          'items': [{'rank_num': 1, 'title': '番茄黑马'}],
        },
      ],
    );
    final mReps = (discMerged['book_deconstruct_reports'] as List).cast<Map<String, dynamic>>();
    expect(mReps.length, 3);
    final sharedRep = mReps.firstWhere((r) => r['book_key'] == 'qidian:shared1');
    expect(sharedRep['chapters_analyzed'], 18);
    expect((sharedRep['exemplars'] as List).isNotEmpty, isTrue);
    expect(mReps.any((r) => r['book_key'] == 'fanqie:mobile_new'), isTrue);
    expect((discMerged['trend_wind_reports'] as List).length, 2);
    final mRanks = (discMerged['rank_lists'] as List).cast<Map<String, dynamic>>();
    expect(mRanks.length, 2);
    final qdRank = mRanks.firstWhere((r) => r['source_name'] == '起点月票榜');
    expect(qdRank['trend_report'], '桌面趋势分析');
    expect(((qdRank['items'] as List).first as Map)['title'], '新榜一');

    // 9. exportLlmUsage supports startDate/endDate range filtering
    final usageSvc = MobileIntelLogService.instance;
    await usageSvc.clearLlmMetrics();
    final rawDb = await usageSvc.readyDb();
    await rawDb.insert('llm_usage_logs', {
      'tier': 'writer',
      'model': 'deepseek-flash',
      'call_type': 'chat',
      'scene': 'writer.generate',
      'scene_label': '正文生成',
      'scene_category': '写作创作',
      'scene_detail': 'OLD_ROW',
      'latency_ms': 500,
      'prompt_tokens': 1000,
      'completion_tokens': 200,
      'total_tokens': 1200,
      'ok': 1,
      'created_at': '2026-12-10T10:00:00',
    });
    await rawDb.insert('llm_usage_logs', {
      'tier': 'writer',
      'model': 'deepseek-flash',
      'call_type': 'chat',
      'scene': 'writer.generate',
      'scene_label': '正文生成',
      'scene_category': '写作创作',
      'scene_detail': 'IN_RANGE_ROW',
      'latency_ms': 600,
      'prompt_tokens': 1000,
      'completion_tokens': 200,
      'total_tokens': 1200,
      'ok': 1,
      'created_at': '2026-12-22T10:00:00',
    });
    final filteredCsv = await usageSvc.exportLlmUsage(
      fmt: 'csv',
      startDate: '2026-12-20',
      endDate: '2026-12-24',
    );
    expect(filteredCsv.content, contains('IN_RANGE_ROW'));
    expect(filteredCsv.content, isNot(contains('OLD_ROW')));
    await usageSvc.clearLlmMetrics();

    // 10. Re-upserting a deleted book_report or wind_report clears its tombstone cleanly
    await db.recordSyncTombstone('book_report', 'qidian:recreate1', deletedAt: '2026-12-24T09:00:00');
    await db.recordSyncTombstone('wind_report', '重生成风向', deletedAt: '2026-12-24T09:00:00');
    await db.upsertBookReportsFromCloud([
      {
        'book_key': 'qidian:recreate1',
        'platform': 'qidian',
        'book_id': 'recreate1',
        'title': '重拆恢复书',
        'chapters_analyzed': 5,
        'status': 'done',
        'report_json': '{"ok":true}',
        'updated_at': '2026-12-24T10:00:00',
      },
    ]);
    await db.upsertWindReportsFromCloud([
      {
        'title': '重生成风向',
        'platform': 'fanqie',
        'report_md': '# 新风向',
        'created_at': '2026-12-24T10:00:00',
        'updated_at': '2026-12-24T10:00:00',
      },
    ]);
    final tombsAfterReupsert = await db.loadSyncTombstones();
    expect(tombsAfterReupsert.any((t) => t['entity_type'] == 'book_report' && t['entity_key'] == 'qidian:recreate1'), isFalse);
    expect(tombsAfterReupsert.any((t) => t['entity_type'] == 'wind_report' && t['entity_key'] == '重生成风向'), isFalse);
  });

  testWidgets('ProjectAssetsScreen preserves unsaved asset edits when background cloud sync fires', (tester) async {
    NovelProject? created;
    await tester.runAsync(() async {
      created = await LocalDbService.instance.createProject(
        NovelProject(
          title: '脏态保护测试书',
          genre: '玄幻',
          worldBible: '初始世界观设定',
          createdAt: '2026-12-24T10:00:00',
          updatedAt: '2026-12-24T10:00:00',
        ),
      );
    });
    expect(created?.id, isNotNull);

    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.themeForPreset('editorial'),
        home: Scaffold(
          body: ProjectAssetsScreen(
            activeProjectId: created!.id,
            initialDetailOpen: true,
            onSelectProject: (_) {},
            onJumpToWriter: (_) {},
            onOpenFusion: () {},
          ),
        ),
      ),
    );
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 250)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('编辑').first);
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 120)));
    await tester.pumpAndSettle();

    final assetField = find.byWidgetPredicate(
      (w) => w is TextField && w.controller?.text == '初始世界观设定',
    );
    expect(assetField, findsOneWidget);

    // User types unsaved edits into worldBible
    await tester.enterText(assetField, '用户正在手打未保存的新世界观');
    await tester.pump();

    // Background cloud pull updates SQLite and bumps syncRevision
    await tester.runAsync(() async {
      await LocalDbService.instance.updateProject(
        created!.copyWith(worldBible: '云端拉回的另一份设定', updatedAt: '2026-12-24T12:00:00'),
      );
    });
    await tester.runAsync(() async {
      ObjectStorageService.instance.syncRevision.value++;
      await Future.delayed(const Duration(milliseconds: 250));
    });
    await tester.pumpAndSettle();

    // Unsaved edits in editor MUST NOT be overwritten
    expect(find.text('用户正在手打未保存的新世界观'), findsOneWidget);
    expect(find.text('云端拉回的另一份设定'), findsNothing);
  });

  test('Mobile prompt prefix cache stability: static system/prefix split, dedup & block-aligned tail', () {
    // 1. splitMarkdownStaticAndDynamic: query-invariant static anchors + strict heading dedup
    final longWb = '## 1. 核心梗与金手指\n斩妖加点面板，每次斩杀可获取寿元。\n\n'
        '## 2. 冗余地理志\n${'大离王朝疆域辽阔山河壮美。' * 140}\n\n'
        '## 3. 黑市拍卖行\n入场必须验血灵玉牌，违规者当场处决。\n\n'
        '## 4. 东海幽冥船\n每月十五子时浮出水面，需持青铜罗盘登船。';
    final (st1, dy1) = WebnovelEngine.splitMarkdownStaticAndDynamic(
      longWb,
      '主角今夜潜入黑市拍卖行竞拍血灵玉牌',
      staticMaxChars: 400,
      dynamicMaxChars: 400,
      alwaysIncludeHints: const ['核心梗', '金手指'],
    );
    final (st2, dy2) = WebnovelEngine.splitMarkdownStaticAndDynamic(
      longWb,
      '主角持青铜罗盘登上东海幽冥船',
      staticMaxChars: 400,
      dynamicMaxChars: 400,
      alwaysIncludeHints: const ['核心梗', '金手指'],
    );
    expect(st1, st2);
    expect(st1, contains('核心梗与金手指'));
    expect(dy1, contains('黑市拍卖行'));
    expect(dy1.contains('核心梗与金手指'), isFalse);
    expect(dy2, contains('东海幽冥船'));
    expect(dy2.contains('核心梗与金手指'), isFalse);

    // 2. buildWriterMessages keeps system & static user prefix byte-identical across targetWords, mode & draft edits
    final styleJson = WebnovelEngine.serializeStyleFingerprint({
      'global': '全局克制冷峻，动作落到物件反馈',
      'battle': '战斗短句爆破',
      'dialogue': '对话留白带潜台词',
    });
    final proj = NovelProject(
      id: 99,
      title: '缓存前缀测试书',
      genre: '玄幻',
      logline: '斩妖加点',
      worldBible: longWb,
      characterMatrix: '## 主角林寒\n冷静克制。',
      styleFingerprint: styleJson,
      createdAt: '2026-12-24',
      updatedAt: '2026-12-24',
    );
    final m1 = WebnovelEngine.buildWriterMessages(
      project: proj,
      mode: 'expand_outline',
      platformStyle: PlatformStyle.qidianClassic,
      instruction: '推进黑市拍卖行交锋',
      draftText: '林寒踏入黑市拍卖行大厅。',
      chapterOutline: '黑市拍卖行验血灵玉牌',
      referenceChunks: const [],
      targetWords: 1200,
      includeWorldBible: true,
      includeCharacters: true,
      styleScene: 'dialogue',
      prevSummaries: '第1章：林寒离开青云宗',
      prevChapterTail: '门轴吱呀一声合上。',
      exampleSeed: 1,
    );
    final m2 = WebnovelEngine.buildWriterMessages(
      project: proj,
      mode: 'continue',
      platformStyle: PlatformStyle.qidianClassic,
      instruction: '引爆东海幽冥船恶战',
      draftText: '林寒踏入黑市拍卖行大厅。\n随后他手持青铜罗盘跃上东海幽冥船。',
      chapterOutline: '东海幽冥船遭遇战',
      referenceChunks: const [],
      targetWords: 2600,
      includeWorldBible: true,
      includeCharacters: true,
      styleScene: 'battle',
      prevSummaries: '第1章：林寒离开青云宗',
      prevChapterTail: '门轴吱呀一声合上。',
      exampleSeed: 1,
    );
    expect(m1[0]['content'], m2[0]['content']);
    const splitMarker = '【世界观按需关联设定';
    expect(m1[1]['content'], contains(splitMarker));
    expect(m2[1]['content'], contains(splitMarker));
    expect(
      m1[1]['content']!.split(splitMarker).first,
      m2[1]['content']!.split(splitMarker).first,
    );
    expect(m1[1]['content'], contains('目标约 1200 字'));
    expect(m2[1]['content'], contains('目标约 2600 字'));
    expect(m1[1]['content'], contains('对话留白带潜台词'));
    expect(m2[1]['content'], contains('战斗短句爆破'));

    // 3. sliceBlockAlignedTail pins left anchor across appends within block step
    final baseBuf = StringBuffer();
    for (int i = 0; i < 200; i++) {
      baseBuf.writeln('第${i.toString().padLeft(4, '0')}句正文推进情节内容。');
    }
    final txtA = baseBuf.toString();
    final txtB = '$txtA${'追加第一段新写正文内容。\n' * 8}';
    final txtC = '$txtB${'追加第二段新写正文内容。\n' * 8}';
    final slA = WebnovelEngine.sliceBlockAlignedTail(txtA, minKeep: 1200, maxKeep: 2000);
    final slB = WebnovelEngine.sliceBlockAlignedTail(txtB, minKeep: 1200, maxKeep: 2000);
    final slC = WebnovelEngine.sliceBlockAlignedTail(txtC, minKeep: 1200, maxKeep: 2000);
    expect(slA.length, inInclusiveRange(960, 2000));
    expect(slB.startsWith(slA), isTrue);
    expect(slC.startsWith(slA), isTrue);

    final txtFar = '$txtA${'后续大量新增正文内容推进主线剧情。\n' * 90}';
    final slFar = WebnovelEngine.sliceBlockAlignedTail(txtFar, minKeep: 1200, maxKeep: 2000);
    expect(slFar.length, inInclusiveRange(960, 2000));

    // 4. Story-first & pacing rules enforced in mobile system prompt (kept compact < 900 chars)
    expect(m1[0]['content'], contains('故事推进与六项写作底线'));
    expect(m1[0]['content'], contains('详略分寸'));
    expect(m1[0]['content']!.length, lessThan(900));
  });

  test('Mobile ai_generation_history persistence, cloud merge & tombstone deletion', () async {
    final db = LocalDbService.instance;
    final p = await db.createProject(
      NovelProject(
        title: '移动历史测试书',
        genre: '玄幻',
        createdAt: '2026-12-24T10:00:00',
        updatedAt: '2026-12-24T10:00:00',
      ),
    );
    final saved1 = await db.saveAiHistory(
      kind: 'world_audit',
      content: '移动端排雷第一版',
      title: '排雷v1',
      projectId: p.id!,
    );
    final saved2 = await db.saveAiHistory(
      kind: 'world_audit',
      content: '移动端排雷第二版',
      title: '排雷v2',
      projectId: p.id!,
    );
    final list = await db.listAiHistory(kind: 'world_audit', projectId: p.id);
    expect(list.length, 2);
    expect(list.first['content'], '移动端排雷第二版');

    // Delete saved1 writes ai_history tombstone; mergeWorkspacePayload prunes it from remote
    expect(await db.deleteAiHistory(saved1['id'] as int), isTrue);
    final tombs = await db.loadSyncTombstones();
    final merged = ObjectStorageService.mergeWorkspacePayload(
      {
        'schema_version': 4,
        'projects': [],
        'ai_generation_history': [saved1, saved2],
      },
      const [],
      localTombstones: tombs,
      localAiHistory: await db.listAiHistory(kind: 'world_audit', projectId: p.id),
    );
    final mergedHist = (merged['ai_generation_history'] as List).cast<Map<String, dynamic>>();
    expect(mergedHist.any((x) => x['record_uid'] == saved1['record_uid']), isFalse);
    expect(mergedHist.any((x) => x['record_uid'] == saved2['record_uid']), isTrue);

    // applyCoreTombstonesToLocalDb removes ai_generation_history covered by remote tombstone
    final tombDel = await db.applyCoreTombstonesToLocalDb({
      ('ai_history', saved2['record_uid'].toString()): '2099-12-31T23:59:59',
    });
    expect(tombDel, greaterThanOrEqualTo(1));
    expect((await db.listAiHistory(kind: 'world_audit', projectId: p.id)), isEmpty);

    // exportFullBackupJson & importFullBackupBytes round-trip ai_generation_history and clear tombstones
    final saved3 = await db.saveAiHistory(
      kind: 'world_audit',
      content: '备份恢复排雷记录',
      title: '排雷v3',
      projectId: p.id!,
    );
    final fullBackup = await db.exportFullBackupJson();
    expect((fullBackup['ai_generation_history'] as List).any((x) => (x as Map)['record_uid'] == saved3['record_uid']), isTrue);
    await db.deleteAiHistory(saved3['id'] as int);
    final backupGz = GZipEncoder().encode(utf8.encode(jsonEncode(fullBackup)));
    await db.importFullBackupBytes(backupGz);
    final afterRestore = await db.listAiHistory(kind: 'world_audit', projectId: p.id);
    expect(afterRestore.any((x) => x['record_uid'] == saved3['record_uid']), isTrue);

    // applyDeconstructCachePayload round-trip for chapters, reviews & paragraph comments
    final cacheStats = await ObjectStorageService.instance.applyDeconstructCachePayload({
      'deconstruct_chapters': [
        {
          'book_key': 'qidian:mob_cache_1',
          'chapter_num': 1,
          'title': '第一章',
          'content': '移动端同步缓存章节正文',
          'char_count': 11,
          'source_mode': 'online_free_chapters',
          'created_at': '2026-12-24T12:00:00',
        },
      ],
      'book_reviews': [
        {
          'book_key': 'qidian:mob_cache_1',
          'platform': 'qidian',
          'review_id': 'mrv_1',
          'author': '书友A',
          'rating': 9.0,
          'likes': 20,
          'sentiment': 'positive',
          'title': '节奏稳',
          'content': '推进很快不水字',
          'created_at': '2026-12-24T12:00:00',
        },
      ],
      'chapter_paragraph_comments': [
        {
          'book_key': 'qidian:mob_cache_1',
          'chapter_num': 1,
          'para_index': 2,
          'comment_count': 15,
          'top_comments_json': '["高能"]',
          'sentiment': 'positive',
          'updated_at': '2026-12-24T12:00:00',
        },
      ],
    });
    expect(cacheStats['deconstruct_chapters'], 1);
    expect(cacheStats['book_reviews'], 1);
    expect(cacheStats['para_comments'], 1);
  });

  test('v4.1 six-track routing, proper-noun guard, and static prefix cache stability', () {
    expect(WebnovelEngine.resolveGenreTrack('全民神域种田')['key'], equals('brainhole_farming'));
    expect(WebnovelEngine.resolveGenreTrack('历史权谋争霸')['key'], equals('history_intrigue'));
    expect(WebnovelEngine.resolveGenreTrack('玄幻')['label'], equals('经典玄幻/升级'));
    expect(WebnovelEngine.detectChapterType(chapterOutline: '词条变异与福地发育', genre: '全民地仙'), equals('脑洞发育'));

    const sample = '云霄仙府的灵脉今天又涨了一截。周屿站在云霄仙府门口数着灵石，赵明凑过来说云霄仙府的蜜蜂居然在开会。周屿笑着拍了拍赵明，转身回云霄仙府继续推演。';
    final filtered = WebnovelEngine.extractOverusedPhrasesLocal(
      sample,
      minCount: 3,
      ignoreTerms: const ['云霄仙府', '周屿', '赵明'],
    );
    expect(filtered.contains('云霄仙府'), isFalse);
    final report = WebnovelEngine.runDeAiCheck(
      sample,
      platformStyle: 'qidian_classic',
      ignoreTerms: const ['云霄仙府', '周屿', '赵明'],
    );
    expect(report.score, greaterThanOrEqualTo(95));

    final proj = NovelProject(
      id: 99,
      title: '测试演化录',
      genre: '全民地仙',
      logline: '全民开辟福地',
      worldBible: '',
      characterMatrix: '',
      styleFingerprint: '',
      createdAt: '2026-12-26T00:00:00Z',
      updatedAt: '2026-12-26T00:00:00Z',
    );
    final m1 = WebnovelEngine.buildWriterMessages(
      project: proj,
      mode: 'expand_outline',
      platformStyle: PlatformStyle.qidianClassic,
      instruction: '',
      draftText: '',
      chapterOutline: '福地变异推演',
      referenceChunks: const [],
      targetWords: 2000,
      includeWorldBible: false,
      includeCharacters: false,
    );
    final m2 = WebnovelEngine.buildWriterMessages(
      project: proj,
      mode: 'expand_outline',
      platformStyle: PlatformStyle.qidianClassic,
      instruction: '',
      draftText: '前文已写。',
      chapterOutline: '日常互怼',
      referenceChunks: const [],
      targetWords: 2500,
      includeWorldBible: false,
      includeCharacters: false,
    );
    expect(m1.first['content'], equals(m2.first['content']));
    expect(m1.first['content']!.length, lessThan(900));
    expect(m1.last['content']!.contains('脑洞人味'), isTrue);
  
    final overlapSample = '${List.filled(5, '他握紧五粒碎灵砂，那五粒碎灵砂发白。').join('\\n')}\\n${List.filled(5, '少年练成三段斗之气，三段斗之气微微震颤。').join('\\n')}';
    final overlapRes = WebnovelEngine.extractOverusedPhrasesLocal(overlapSample, minCount: 3);
    expect(overlapRes, isNot(contains('五粒碎')));
    expect(overlapRes, isNot(contains('粒碎灵')));
    expect(overlapRes, isNot(contains('段斗之')));
    expect(overlapRes.length, lessThanOrEqualTo(3));
    expect(WebnovelEngine.resolveGenreTrack('全民地仙')['outline_hint'], isNotNull);
    expect(WebnovelEngine.resolveGenreTrack('东方玄幻')['outline_hint'], isNotNull);
  });

  test('Cycle 8: applyNonOverlappingSurgicalPatches exact match, overlap guard & untouched preservation', () {
    const orig = '第一段吐槽原样保留。\n\n林渊账本写了五十四粒，实收不足十八粒，亏空三十六粒有余。\n\n结尾风声依旧。';
    final res = WebnovelEngine.applyNonOverlappingSurgicalPatches(orig, [
      {
        'issue_type': 'logic',
        'original_excerpt': '实收不足十八粒，亏空三十六粒有余。',
        'revised_excerpt': '实收十三粒碎砂，连同折耗亏空共四十一粒。',
        'reason': '统一账本口径',
      },
      {
        'issue_type': 'logic',
        'original_excerpt': '亏空三十六粒',
        'revised_excerpt': '冲突重叠补丁',
        'reason': 'overlap should be skipped',
      },
      {
        'issue_type': 'logic',
        'original_excerpt': '原文根本不存在的片段',
        'revised_excerpt': '不应写入',
        'reason': 'miss should be skipped',
      },
    ]);
    final patched = res['patched_content'] as String;
    expect((res['applied_patches'] as List).length, equals(1));
    expect(res['skipped_count'], equals(2));
    expect(patched, contains('第一段吐槽原样保留。'));
    expect(patched, contains('结尾风声依旧。'));
    expect(patched, contains('实收十三粒碎砂'));
    expect(patched, isNot(contains('冲突重叠补丁')));
    expect((res['preservation_ratio'] as double), greaterThan(0.5));
    final noop = WebnovelEngine.applyNonOverlappingSurgicalPatches(orig, const []);
    expect(noop['patched_content'], equals(orig));
    expect(noop['preservation_ratio'], equals(1.0));
  });

  test('Cycle 14: breakLongParagraphs lossless guard splits unbroken wall without mutation', () {
    const normal = '第一段正常长度。\n\n第二段也完全正常，不该被拆分。';
    expect(WebnovelEngine.breakLongParagraphs(normal), normal);
    final wall = List.filled(15, '夜色沉了下来，雨点顺着铁皮雨棚不断滚落。').join();
    expect(wall.length, greaterThan(280));
    final out = WebnovelEngine.breakLongParagraphs(wall);
    final parts = out.split('\n');
    expect(parts.length, greaterThan(1));
    expect(parts.join(), wall);
    expect(parts.every((p) => p.length <= 220), isTrue);
    final quoted = List.filled(12, '他说：“第一句话很长。第二句话也很长！”然后他停顿了一下。').join();
    final qout = WebnovelEngine.breakLongParagraphs(quoted);
    expect(qout.replaceAll('\n', ''), quoted);
    for (final seg in qout.split('\n')) {
      expect('“'.allMatches(seg).length, '”'.allMatches(seg).length);
    }
  });

  test('Cycle 18: offline repair-audit dry-run vs apply persistence', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      LlmClientService.instance.resetSharedClientForTest();
      final prev = await LocalDbService.instance.getSettings();
      final savedBase = prev.llmBaseUrl;
      final savedKey = prev.llmApiKey;
      final savedModel = prev.llmModel; final savedArch = prev.architectBaseUrl; final savedArchKey = prev.architectApiKey; final savedFast = prev.fastBaseUrl; final savedFastKey = prev.fastApiKey;
      int llmCalls = 0;
      final mockLlm = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      mockLlm.listen((HttpRequest req) async {
        llmCalls++;
        await utf8.decoder.bind(req).join();
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'choices': [{'message': {'content': jsonEncode({'patches': [{'issue_type': 'logic', 'original_excerpt': '实收不足十八粒，亏空三十六粒有余。', 'revised_excerpt': '实收十三粒碎砂，连同折耗亏空共四十一粒。', 'reason': '统一账本口径'}]})}}]}));
        await req.response.close();
      });
      final client = HttpClient();
      try {
        prev.llmBaseUrl = 'http://127.0.0.1:${mockLlm.port}/v1';
        prev.llmApiKey = 'sk-test-c18';
        prev.architectBaseUrl = ''; prev.architectApiKey = ''; prev.fastBaseUrl = ''; prev.fastApiKey = ''; prev.llmModel = 'mock-repair';
        await LocalDbService.instance.saveSettings(prev);
        final baseUrl = await LocalDesktopBridgeServer.instance.ensureStarted();
        Future<(int, dynamic)> reqJson(String m, String path, [Map<String, dynamic>? body]) async {
          final req = await client.openUrl(m, Uri.parse(baseUrl).resolve(path));
          if (body != null) {
            req.headers.contentType = ContentType.json;
            req.add(utf8.encode(jsonEncode(body)));
          }
          final res = await req.close();
          final txt = await utf8.decoder.bind(res).join();
          return (res.statusCode, txt.isNotEmpty ? jsonDecode(txt) : null);
        }
        const orig = '第一段吐槽原样保留。\n\n林渊账本写了五十四粒，实收不足十八粒，亏空三十六粒有余。\n\n结尾风声依旧。';
        final (ps, proj) = await reqJson('POST', '/api/projects', {'title': 'C18修补', 'genre': '玄幻', 'logline': '测试'});
        expect(ps, 200);
        final pid = (proj as Map)['id'] as int;
        final (cs, ch) = await reqJson('POST', '/api/projects/$pid/chapters', {'chapter_num': 1, 'title': '账本', 'outline': '核对', 'content': orig});
        expect(cs, 200);
        final cid = (ch as Map)['id'] as int;
        final ep = '/api/projects/$pid/chapters/$cid/repair-audit';
        final vEp = '/api/projects/$pid/chapters/$cid/versions';
        final hEp = '/api/projects/ai-history?kind=audit_repair&project_id=$pid&chapter_id=$cid';
        final vBefore = ((await reqJson('GET', vEp)).$2 as List).length;
        expect((((await reqJson('GET', hEp)).$2 as Map)['items'] as List), isEmpty);

        final (es, emptyRes) = await reqJson('POST', ep, {'consistency_issues': const [], 'apply': true});
        expect(es, 200);
        expect(llmCalls, 0);
        expect((emptyRes as Map)['applied_to_chapter'], isFalse);

        final issue = [{'severity': 'high', 'issue': '账本不符'}];
        final (ds, dryRes) = await reqJson('POST', ep, {'consistency_issues': issue, 'apply': false});
        expect(ds, 200, reason: dryRes.toString());
        expect(llmCalls, 1);
        expect((dryRes as Map)['patches_applied'], 1);
        expect(dryRes['applied_to_chapter'], isFalse);
        final chDry = (((await reqJson('GET', '/api/projects/$pid')).$2 as Map)['chapters'] as List).firstWhere((e) => e['id'] == cid) as Map;
        expect(chDry['content'], orig);
        expect(((await reqJson('GET', vEp)).$2 as List).length, vBefore);
        expect((((await reqJson('GET', hEp)).$2 as Map)['items'] as List), isEmpty);

        final (as1, appRes) = await reqJson('POST', ep, {'consistency_issues': issue, 'apply': true});
        expect(as1, 200);
        expect(llmCalls, 2);
        expect((appRes as Map)['applied_to_chapter'], isTrue);
        final chAfter = (((await reqJson('GET', '/api/projects/$pid')).$2 as Map)['chapters'] as List).firstWhere((e) => e['id'] == cid) as Map;
        expect(chAfter['content'] as String, contains('实收十三粒碎砂'));
        expect(chAfter['content'] as String, contains('第一段吐槽原样保留。'));
        final vAfter = ((await reqJson('GET', vEp)).$2 as List);
        expect(vAfter.length, vBefore + 1);
        final hAfter = (((await reqJson('GET', hEp)).$2 as Map)['items'] as List);
        expect(hAfter.length, 1);
      } finally {
        client.close(force: true);
        await mockLlm.close(force: true);
        prev.llmBaseUrl = savedBase;
        prev.llmApiKey = savedKey;
        prev.llmModel = savedModel; prev.architectBaseUrl = savedArch; prev.architectApiKey = savedArchKey; prev.fastBaseUrl = savedFast; prev.fastApiKey = savedFastKey;
        await LocalDbService.instance.saveSettings(prev);
      }
    }, _DirectHttpOverrides());
  });
  test('Cycle 21: mobile bridge system prompts stay static (zero dynamic \$ interpolation)', () {
    final servicesDir = Directory('lib/services');
    expect(servicesDir.existsSync(), isTrue);
    final leaks = [];
    for (final f in servicesDir.listSync(recursive: false).whereType<File>()) {
      if (!f.path.endsWith('.dart')) continue;
      final lines = f.readAsLinesSync();
      for (int i = 0; i < lines.length; i++) {
        final l = lines[i];
        if (l.contains("'role': 'system'") && l.contains('\'') && l.contains('\$')) {
          leaks.add('${f.path}:${i + 1}: ${l.trim()}');
        }
      }
    }
    expect(leaks, isEmpty, reason: 'Dynamic \$ interpolation leaked into system prompt: ${leaks.join('\\n')}');
  });
  test('Cycle 23: core WebnovelEngine helpers handle edge cases cleanly', () {
    const edges = ['', '   \n\t  ', 'a', "。", '……！？，；：“”'];
    for (final s in edges) {
      expect(WebnovelEngine.breakLongParagraphs(s), s);
      expect(WebnovelEngine.extractOverusedPhrasesLocal(s), isEmpty);
      expect(WebnovelEngine.runDeAiCheck(s).score, 100);
      expect(WebnovelEngine.resolveGenreTrack(s)['key'], isA<String>());
      expect(WebnovelEngine.detectChapterType(chapterOutline: s).isNotEmpty, isTrue);
      final msgs = WebnovelEngine.buildAuditRepairMessages(content: s, consistencyIssues: const []);
      expect(msgs.length, 2);
      expect(msgs[0]['role'], 'system');
    }
  });
  test('Cycle 27: generic suspense_mystery keywords route accurately', () {
    for (final label in const ['死亡游戏', '轮回游戏', '规则怪谈', '逃生', '刑侦', '罪案', '密室', '探案']) {
      expect(WebnovelEngine.resolveGenreTrack(label)['key'], 'suspense_mystery', reason: label);
    }
    expect(WebnovelEngine.resolveGenreTrack('全民领主种田')['key'], 'brainhole_farming');
    expect(WebnovelEngine.resolveGenreTrack('玄幻修真')['key'], 'upgrade_thrill');
  });
  test('Cycle 31: mobile inline-action adds length targets and avoids escaped newline', () {
    final src = File('lib/services/bridge_handlers_projects_rag.dart').readAsStringSync();
    expect(src.contains(r'字数目标：约 $lo~$hi 字（严禁超长发散）。'), isTrue);
    expect(src.contains(r'字数目标：约 $lo~$hi 字（紧凑反应链，严禁超长发散）。'), isTrue);
    expect(src.contains(r'操作：\$act\\n'), isFalse);
  });

  test('Cycle 32: mobile inline-action aligns action prompts, shorten_pace target, and check_conflict system', () {
    final src = File('lib/services/bridge_handlers_projects_rag.dart').readAsStringSync();
    for (final k in ['expand_detail', 'add_reaction', 'shorten_pace', 'rewrite_variants', 'check_conflict']) {
      expect(src.contains("'$k':"), isTrue);
    }
    expect(src.contains(r'字数目标：约 $lo~$hi 字（紧致短句，保留核心事实/伤势/数值，严禁丢设定）。'), isTrue);
    expect(src.contains('直接输出核查结论。'), isTrue);
    expect(src.contains(r'【任务指令】$actPrompt$lengthHint'), isTrue);
  });

  test('Cycle 33: plan-beats, beat-variants, and director-refine keep system prompts static', () {
    final src = File('lib/services/bridge_handlers_projects_rag.dart').readAsStringSync();
    expect(src.contains(r"'你是职业网文总导演兼分镜编剧。\n'"), isTrue);
    expect(src.contains(r"'你是职业网文白金作家，正在进行高质量分拍正文扩写。\n"), isTrue);
    expect(src.contains(r"'你是三席位联合职业网文审稿总监（一致性审计官 + 试读评审团 + 声纹督察）。\n'"), isTrue);
    expect(src.contains(r'正在对第 $beatIdx/$totalBeats 拍进行高质量扩写'), isFalse);
    expect(src.contains(r"赛道：${track['label']}；一致性审计官"), isFalse);
  });

  test('Cycle 34: multiline system purity scan across all lib/services/*.dart', () {
    final dir = Directory('lib/services');
    final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.dart')).toList()..sort((a, b) => a.path.compareTo(b.path));
    final blkRe = RegExp(r'[\x27\x22]role[\x27\x22]\s*:\s*[\x27\x22]system[\x27\x22].*?\},', dotAll: true);
    final dollarRe = RegExp(r'(?<!\\)\$');
    final leaks = <String>[];
    var total = 0;
    for (final f in files) {
      final content = f.readAsStringSync();
      for (final m in blkRe.allMatches(content)) {
        total++;
        if (dollarRe.hasMatch(m.group(0)!)) {
          final ln = content.substring(0, m.start).split('\n').length;
          leaks.add('${f.path}:$ln');
        }
      }
    }
    expect(total, greaterThan(20));
    expect(leaks, isEmpty);
  });

  test('Cycle 38: mobile generate-chapter-outline locks ledger currency/unit names in user prompt', () {
    final src = File('lib/services/bridge_handlers_projects_rag.dart').readAsStringSync();
    expect(src.contains('严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词'), isTrue);
    expect(src.contains('【主角数值与资产硬账本】'), isTrue);
  });

  test('Cycle 39: mobile batch-chapter-outlines locks ledger unit names when present', () {
    final src = File('lib/services/bridge_handlers_projects_rag.dart').readAsStringSync();
    expect(src.contains('【主角硬账本】'), isTrue);
    expect(src.split('严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词').length - 1, greaterThanOrEqualTo(2));
  });

  test('Cycle 41: mobile audit repair supports 去AI craft category and filters empty list cleanly', () {
    final filtered = WebnovelEngine.filterAuditRepairIssues([
      {'severity': 'low', 'category': '其他', 'issue': '忽略项'},
      {'severity': 'low', 'category': '去AI', 'issue': '替换高频套话：她顿了顿'},
      {'severity': 'medium', 'category': '其他', 'issue': '中优保留'},
    ]);
    expect(filtered.length, 2);
    expect(filtered.map((e) => e['category']).toList(), ['去AI', '其他']);
    expect(WebnovelEngine.filterAuditRepairIssues([{'severity': 'low', 'category': '其他', 'issue': '忽略'}]), isEmpty);

    final msgsA = WebnovelEngine.buildAuditRepairMessages(
      content: '他停下脚步。',
      consistencyIssues: [{'severity': 'low', 'category': '去AI', 'issue': '替换套话：她顿了顿', 'evidence': '她顿了顿'}],
      genre: '悬疑',
    );
    final msgsB = WebnovelEngine.buildAuditRepairMessages(
      content: '另一段。',
      consistencyIssues: [{'severity': 'medium', 'category': '物态伤势', 'issue': '银元重复收回'}],
      genre: '玄幻',
    );
    expect(msgsA[0]['content'], equals(msgsB[0]['content']));
    expect(msgsA[0]['content'], contains('logic|craft'));
    expect(msgsA[0]['content'], contains('去AI'));
    expect(msgsA[1]['content'], contains('她顿了顿'));
  });

  test('Cycle 44: mobile expand-beat locks ledger unit names when present', () {
    final src = File('lib/services/bridge_handlers_projects_rag.dart').readAsStringSync();
    expect(src.contains(r'$ledgerBlock'), isTrue);
    expect(src.split('严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词').length - 1, greaterThanOrEqualTo(3));
  });


  test('Cycle 47: mobile repair-audit HTTP contract filters unlisted low issues and persists 去AI craft patch', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      LlmClientService.instance.resetSharedClientForTest();
      final prev = await LocalDbService.instance.getSettings();
      final savedBase = prev.llmBaseUrl;
      final savedKey = prev.llmApiKey;
      final savedModel = prev.llmModel; final savedArch = prev.architectBaseUrl; final savedArchKey = prev.architectApiKey; final savedFast = prev.fastBaseUrl; final savedFastKey = prev.fastApiKey;
      int llmCalls = 0;
      final mockLlm = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      mockLlm.listen((HttpRequest req) async {
        llmCalls++;
        await utf8.decoder.bind(req).join();
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'choices': [{'message': {'content': jsonEncode({'patches': [{'issue_type': 'craft', 'original_excerpt': '她顿了顿，才把铜钥匙递过去。', 'revised_excerpt': '她指节在柜沿轻敲一下，才把铜钥匙递过去。', 'reason': '去AI套话'}]})}}]}));
        await req.response.close();
      });
      final client = HttpClient();
      try {
        prev.llmBaseUrl = 'http://127.0.0.1:${mockLlm.port}/v1';
        prev.llmApiKey = 'sk-test-c47';
        prev.architectBaseUrl = ''; prev.architectApiKey = ''; prev.fastBaseUrl = ''; prev.fastApiKey = ''; prev.llmModel = 'mock-repair-c47';
        await LocalDbService.instance.saveSettings(prev);
        final baseUrl = await LocalDesktopBridgeServer.instance.ensureStarted();
        Future<(int, dynamic)> reqJson(String m, String path, [Map<String, dynamic>? body]) async {
          final req = await client.openUrl(m, Uri.parse(baseUrl).resolve(path));
          if (body != null) {
            req.headers.contentType = ContentType.json;
            req.add(utf8.encode(jsonEncode(body)));
          }
          final res = await req.close();
          final txt = await utf8.decoder.bind(res).join();
          return (res.statusCode, txt.isNotEmpty ? jsonDecode(txt) : null);
        }
        const orig = '雨声敲着窗棂。\n\n她顿了顿，才把铜钥匙递过去。\n\n柜台后的钟走得很慢。';
        final (ps, proj) = await reqJson('POST', '/api/projects', {'title': 'C47去AI修补', 'genre': '悬疑', 'logline': '测试'});
        expect(ps, 200);
        final pid = (proj as Map)['id'] as int;
        final (cs, ch) = await reqJson('POST', '/api/projects/$pid/chapters', {'chapter_num': 1, 'title': '铜钥', 'outline': '交接', 'content': orig});
        expect(cs, 200);
        final cid = (ch as Map)['id'] as int;
        final ep = '/api/projects/$pid/chapters/$cid/repair-audit';
        final hEp = '/api/projects/ai-history?kind=audit_repair&project_id=$pid&chapter_id=$cid';

        final (fs, filteredRes) = await reqJson('POST', ep, {
          'consistency_issues': [{'severity': 'low', 'category': '其他', 'issue': '忽略项'}],
          'apply': true,
        });
        expect(fs, 200);
        expect(llmCalls, 0);
        expect((filteredRes as Map)['source_issues_count'], 0);
        expect(filteredRes['applied_to_chapter'], isFalse);
        expect((((await reqJson('GET', hEp)).$2 as Map)['items'] as List), isEmpty);

        final (ds, deAiRes) = await reqJson('POST', ep, {
          'consistency_issues': [{'severity': 'low', 'category': '去AI', 'issue': '替换高频套话：她顿了顿', 'evidence': '她顿了顿'}],
          'apply': true,
        });
        expect(ds, 200, reason: deAiRes.toString());
        expect(llmCalls, 1);
        expect((deAiRes as Map)['patches_applied'], 1);
        expect(deAiRes['applied_to_chapter'], isTrue);
        final chAfter = (((await reqJson('GET', '/api/projects/$pid')).$2 as Map)['chapters'] as List).firstWhere((e) => e['id'] == cid) as Map;
        expect(chAfter['content'] as String, contains('她指节在柜沿轻敲一下，才把铜钥匙递过去。'));
        expect(chAfter['content'] as String, contains('雨声敲着窗棂。'));
        final hAfter = (((await reqJson('GET', hEp)).$2 as Map)['items'] as List);
        expect(hAfter.length, 1);
        final hContent = jsonDecode(hAfter.first['content'].toString()) as Map;
        expect((hContent['applied_patches'] as List).first['issue_type'], 'craft');
      } finally {
        client.close(force: true);
        await mockLlm.close(force: true);
        prev.llmBaseUrl = savedBase;
        prev.llmApiKey = savedKey;
        prev.llmModel = savedModel; prev.architectBaseUrl = savedArch; prev.architectApiKey = savedArchKey; prev.fastBaseUrl = savedFast; prev.fastApiKey = savedFastKey;
        await LocalDbService.instance.saveSettings(prev);
      }
    }, _DirectHttpOverrides());
  });
  test('FusionProposal parses viabilityScore and riskAudit with backwards compat', () {
    final full = FusionProposal.fromJson({
      'title': '旧案账房',
      'genre': '悬疑',
      'logline': '验伪查案',
      'goldfinger': '代价验伪',
      'conflict': '连环错账',
      'fusion_notes': '主骨架A+机制B',
      'viability_score': 86,
      'risk_audit': '防止中后期战力膨胀',
    });
    expect(full.viabilityScore, 86);
    expect(full.riskAudit, '防止中后期战力膨胀');
    final legacy = FusionProposal.fromJson({
      'title': '旧版',
      'genre': '历史',
      'viability_score': '79',
    });
    expect(legacy.viabilityScore, 79);
    expect(legacy.riskAudit, '');
    final bare = FusionProposal.fromJson({'title': '极简'});
    expect(bare.viabilityScore, isNull);
    expect(bare.riskAudit, '');
  });

  test('DashScope web search is opt-in and degrades gracefully on HTTP 400', () async {
    expect(LlmClientService.isDashScopeWebSearchSupported('https://dashscope.aliyuncs.com/compatible-mode/v1', 'qwen-plus'), isTrue);
    expect(LlmClientService.isDashScopeWebSearchSupported('https://example.com/v1', 'qwen3-max'), isTrue);
    expect(LlmClientService.isDashScopeWebSearchSupported('https://api.deepseek.com/v1', 'deepseek-chat'), isFalse);

    await HttpOverrides.runWithHttpOverrides(() async {
      LlmClientService.instance.resetSharedClientForTest();
      final seenPayloads = <Map<String, dynamic>>[];
      var failFirstWithSearch = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((HttpRequest req) async {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        seenPayloads.add(body);
        if (failFirstWithSearch && body.containsKey('enable_search')) {
          req.response.statusCode = 400;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'error': {'message': "unknown parameter 'enable_search'"}}));
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        if (body['stream'] == true) {
          req.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
          req.response.write('data: {"choices":[{"delta":{"content":"ok"}}]}\n\n');
          req.response.write('data: [DONE]\n\n');
        } else {
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'choices': [{'message': {'content': 'ok'}}]}));
        }
        await req.response.close();
      });
      try {
        final dsSettings = AppSettings(
          llmBaseUrl: 'http://127.0.0.1:${server.port}/v1',
          llmApiKey: 'sk-test-search',
          llmModel: 'qwen-plus',
          writerThinkingMode: 'enabled',
        );
        final r1 = await LlmClientService.instance.chatCompletion(dsSettings, [{'role': 'user', 'content': 'hi'}]);
        expect(r1, 'ok');
        expect(seenPayloads.last.containsKey('enable_search'), isFalse);
        expect(seenPayloads.last.containsKey('search_options'), isFalse);

        failFirstWithSearch = true;
        final before = seenPayloads.length;
        final r2 = await LlmClientService.instance.chatCompletion(dsSettings, [{'role': 'user', 'content': 'search'}], temperature: 0.4, enableWebSearch: true);
        expect(r2, 'ok');
        expect(seenPayloads[before]['enable_search'], isTrue);
        expect(seenPayloads[before]['search_options'], {'search_strategy': 'standard', 'enable_source': true});
        expect(seenPayloads[before]['enable_thinking'], isTrue);
        expect(seenPayloads[before + 1].containsKey('enable_search'), isFalse);
        expect(seenPayloads[before + 1].containsKey('search_options'), isFalse);
        expect(seenPayloads[before + 1]['enable_thinking'], isTrue);
        expect(seenPayloads[before + 1]['temperature'], 0.4);

        final sBefore = seenPayloads.length;
        final streamed = await LlmClientService.instance.streamChatCompletion(dsSettings, [{'role': 'user', 'content': 'stream'}], enableWebSearch: true).join();
        expect(streamed, 'ok');
        expect(seenPayloads[sBefore]['enable_search'], isTrue);
        expect(seenPayloads[sBefore + 1].containsKey('enable_search'), isFalse);
      } finally {
        await server.close(force: true);
      }
    }, _DirectHttpOverrides());
  });

  test('Fanqie anti-stiff prose & formatting hygiene parity in WebnovelEngine', () {
    final rulesRaw = File('assets/engine_rules.json').readAsStringSync();
    expect(WebnovelEngine.loadRulesFromJsonString(rulesRaw), isTrue);

    const badDraft = '''她的声音稚嫩，像冰层下的流水，像亘古吹拂的风。
他嘴角上扬，露出一个弧度为2mm的微笑。
他心中无边的疑惑、极致的震惊、深入骨髓的不可思议，瞬间淹没了他所有思绪。
这件事不是巧合，而是陷阱；他不是外人，而是内鬼；这回不是试探，而是杀招。
炉径：五寸三分
炉壁：一寸一分
炉高：七寸五分
炉底：内凹三分
导气阵：十二道
有创造三重的，被他斩杀。
有创造五重的，被他斩杀。
有创造七重的，被他斩杀。
“你来了。”
“我来了。”
“你确定？”
“我确定。”
“那就走吧。”
“好。”
他站在门外——心里一紧——缓缓推开门——忽然停住——转身看向窗外——神色一僵。
她低着头小声说我来了，★甚至还留了空格 夹在句中,用英文逗号。
苏婉。
很慌。
想说。
她刚走到门口，
直接劈了下去。''';

    final badRep = WebnovelEngine.runDeAiCheck(badDraft);
    expect(badRep.score, lessThan(60));
    final hitMatches = badRep.hits.map((h) => h.match).toSet();
    expect(hitMatches.contains('比喻叠用'), isTrue);
    expect(hitMatches.contains('★'), isTrue);
    final warnBlob = badRep.structuralWarnings.join('\n');
    expect(warnBlob, contains('固定关联词句式偏密'));
    expect(warnBlob, contains('大段非面板参数/清单罗列'));
    expect(warnBlob, contains('短句结构高度重复'));
    expect(warnBlob, contains('纯短对白缺动作/神态/场景穿插'));
    expect(warnBlob, contains('破折号使用偏多'));
    expect(warnBlob, contains('对话标点或换段异常'));
    expect(warnBlob, contains('排版标点不统一'));
    expect(warnBlob, contains('碎片断行'));
    expect(warnBlob, contains('乱分行'));

    const goodDraft = '''【系统提示】
任务目标：守住茶馆
当前进度：第一阶段
奖励发放：银两一百
剩余时间：三柱香
状态判定：激活中
弹幕刷屏：
“前方高能！”
“快看右边！”
“这都能躲？”
“主播稳住！”
“太离谱了！”
“牛啊！”
此人衣着华丽，完全不像普通杂役，倒像是一名来往交易的客商。
外乡人湿透的衣裳贴在身上，到了茶馆门口，朝柜台勉强挤出个笑。
“劳烦问个事。”
桌后之人慢悠悠记著名册，眼皮也没抬：“镇里不接待外乡人。”''';

    final goodRep = WebnovelEngine.runDeAiCheck(goodDraft);
    expect(goodRep.score, 100);
    expect(goodRep.hits, isEmpty);
    expect(goodRep.structuralWarnings, isEmpty);

    final formatted = WebnovelEngine.formatWebnovelProse('★这里有空格 夹在中间...\n她刚走到门口，\n直接推开了木门。');
    expect(formatted.contains('★'), isFalse);
    expect(formatted.contains('...'), isFalse);
    expect(formatted, contains('这里有空格夹在中间……'));
    expect(formatted, contains('她刚走到门口，直接推开了木门。'));

    final sysMsgs = WebnovelEngine.buildWriterMessages(
      project: null,
      mode: 'expand_outline',
      platformStyle: PlatformStyle.fanqieFast,
      instruction: '',
      draftText: '',
      chapterOutline: '第1章 测试',
      referenceChunks: const [],
      targetWords: 2200,
      includeWorldBible: false,
      includeCharacters: false,
    );
    expect(sysMsgs.first['content']!.length, lessThan(900));
    expect(sysMsgs.last['content'], contains('去文风呆板与排版底线'));
    expect(sysMsgs.last['content'], contains('相邻2~3句或2~3段内严禁连续使用比喻'));
  });
}
