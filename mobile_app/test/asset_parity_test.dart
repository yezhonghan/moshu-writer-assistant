import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:moshu_writer_app/models/app_models.dart';
import 'package:moshu_writer_app/services/asset_structure_parser.dart';
import 'package:moshu_writer_app/services/bridge_handlers_projects_rag.dart';
import 'package:moshu_writer_app/services/bridge_safety_guard.dart';
import 'package:moshu_writer_app/services/local_db_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

  test('World outline, dual timeline, and volume story cards parse cleanly', () {
    const worldMd = '# **世界观总纲**\n简介内容\n## 战力体系\n### 炼气境\n基础吐纳';
    final nodes = parseWorldOutline(worldMd);
    expect(nodes.length, 1);
    expect(nodes.first.title, '世界观总纲');
    expect(nodes.first.title.contains('**'), false);
    expect(nodes.first.children.first.children.first.title, '炼气境');

    const outlineMd = '## 第一卷 青云起势\n- 天线（世界暗流）：宗门暗中争夺秘境密钥。\n- 地线（主角主线）：林尘自底层考核逆袭。';
    final timeline = parseDualTimeline(outlineMd);
    expect(timeline.length, 1);
    expect(timeline.first.skyLine, contains('秘境密钥'));
    expect(timeline.first.earthLine, contains('林尘'));

    const volMd = '## 故事卡 A 考核立威\n第1-10章\n体量：10章\n下幕变现物品：青玉令牌、残缺丹方\n- 第1章：外门测试受阻\n- 第2章：反杀内门管事\n## 故事卡 B 黑市暗涌\n第11-20章';
    final cards = parseVolumeStoryCards(volMd);
    expect(cards.length, 2);
    expect(cards.first.code, 'A');
    expect(cards.first.chapterRange, '第1-10章');
    expect(cards.first.startChapter, 1);
    expect(cards.first.payoffItems, containsAll(['青玉令牌', '残缺丹方']));
    expect(cards.first.outlineRows.length, 2);
    expect(cards[1].code, 'B');
  });

  test('Character relation semantic classification and override add/edit/hide', () {
    expect(classifyRelationKind('宿敌追杀'), RelationKind.hostile);
    expect(classifyRelationKind('师徒挚友'), RelationKind.ally);
    expect(classifyRelationKind('利益交易'), RelationKind.interest);
    expect(classifyRelationKind('暗中秘密卧底'), RelationKind.secret);
    expect(relationKindIsDashed(RelationKind.interest), true);
    expect(relationKindIsDashed(RelationKind.hostile), false);

    const charMd = '## 正方阵营\n### 林尘\n- 定位：主角\n- 性格：冷静、果断\n## 反方阵营\n### 赵烈\n- 定位：反派\n- 林尘 -> 赵烈：宿敌';
    final cards = parseCharacterCards(charMd);
    expect(cards.length, 2);
    final edges = parseRelationEdges(charMd);
    expect(edges.length, 1);
    expect(edges.first.kind, RelationKind.hostile);

    final hidden = applyRelationOverrides(edges, [
      RelationEdge(id: edges.first.id, from: '林尘', to: '赵烈', label: '宿敌', kind: RelationKind.hostile, isHidden: true).toOverrideMap(),
      const RelationEdge(id: 'custom_1', from: '林尘', to: '苏青', label: '秘密合作', kind: RelationKind.secret, isCustom: true).toOverrideMap(),
    ]);
    expect(hidden.length, 1);
    expect(hidden.first.to, '苏青');
    expect(hidden.first.kind, RelationKind.secret);
  });

  test('Snapshot save caps at 28, restores with pre-restore backup, and diffs paragraphs', () async {
    final db = LocalDbService.instance;
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final proj = await db.createProject(NovelProject(title: '测试书', genre: '仙侠', worldBible: 'v1', createdAt: now, updatedAt: now));
    for (var i = 1; i <= 32; i++) {
      await db.saveAssetSnapshot(projectId: proj.id!, assetType: 'world', content: '版本内容 $i', title: '快照$i');
    }
    final snaps = await db.listAssetSnapshots(projectId: proj.id!, assetType: 'world', limit: 50);
    expect(snaps.length, 28);

    final restored = await db.restoreAssetSnapshotWithBackup(
      projectId: proj.id!,
      assetType: 'world',
      snapshotId: (snaps.last['id'] as num).toInt(),
      currentContent: '当前最新正文内容',
    );
    expect(restored, isNotNull);
    final afterSnaps = await db.listAssetSnapshots(projectId: proj.id!, assetType: 'world', limit: 50);
    expect(afterSnaps.any((s) => s['title'] == '恢复前备份'), true);

    final diff = computeParagraphDiff('第一段\n旧第二段', '第一段\n新第二段');
    expect(diff.where((d) => d.type == DiffSegmentType.removed).length, 1);
    expect(diff.where((d) => d.type == DiffSegmentType.added).length, 1);
  });

  test('Cross-project search finds chapters, assets, and snapshots with snippets', () async {
    final db = LocalDbService.instance;
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final proj = await db.createProject(NovelProject(title: '星海长歌', genre: '玄幻', worldBible: '核心禁地是玄冰古殿', createdAt: now, updatedAt: now));
    await db.createChapter(Chapter(projectId: proj.id!, chapterNum: 3, title: '夜探古殿', outline: '潜入玄冰古殿取宝', content: '风雪之中，林尘踏入玄冰古殿。', updatedAt: now));
    await db.saveAssetSnapshot(projectId: proj.id!, assetType: 'world', content: '旧版玄冰古殿设定', title: '旧版世界观');

    final hits = await db.searchAcrossProject(query: '玄冰古殿', limit: 20);
    expect(hits.any((h) => h['scope'] == 'asset'), true);
    expect(hits.any((h) => h['scope'] == 'chapter'), true);
    expect(hits.any((h) => h['scope'] == 'snapshot'), true);
    expect(hits.every((h) => (h['snippet'] ?? '').toString().contains('玄冰古殿')), true);
  });

  test('Chapter elements filters skills, flags rename and repeated numbers, cleans continuity strip', () {
    const prevDraft = '| 章节 | 核心 |\n| --- | --- |\n林尘收起玉简，转身踏入风雪。';
    const draft = '林尘施展九阳神功与御剑术，在青云城取出1200块灵石。林辰开口问道：“当真只有1200块灵石？”林尘冷哼一声，又数了1200块灵石。';
    final report = extractChapterElements(draft: draft, prevDraft: prevDraft, knownCharacters: ['林尘', '林辰', '九阳神功']);
    final peopleNames = report.people.map((e) => e.name).toList();
    expect(peopleNames.contains('林尘'), true);
    expect(peopleNames.contains('九阳神功'), false);
    expect(peopleNames.contains('御剑术'), false);
    expect(report.warnings.any((w) => w.kind == 'number_repeat' && w.title.contains('1200块')), true);
    expect(report.continuityPrevEnd.contains('| --- |'), false);
    expect(report.continuityPrevEnd, contains('风雪'));
  });

  test('Book Fusion anti-cloning constraints and safe truncation are enforced', () {
    expect(BridgeProjectsRagHandler.fuseBooksSystemPrompt, contains('原创去重/严禁照搬'));
    expect(BridgeProjectsRagHandler.fuseBooksSystemPrompt, contains('risk_audit'));
    expect(BridgeProjectsRagHandler.fusionRefineSystemPrompt, contains('原创去重/严禁照搬'));
    expect(BridgeProjectsRagHandler.fusionRefineSystemPrompt, contains('主动改写'));

    final longStr = '甲' * 300;
    final reportJson = jsonEncode({
      'commercial_packaging': {'logline': longStr, 'goldfinger_grade': 'S', 'goldfinger_loop': longStr},
      'world_and_characters': {'protagonist_profile': longStr, 'world_hook': longStr},
      'pacing_and_expectation': {'climax_cycle': longStr},
      'reusable_formulas': [longStr],
    });
    final lines = BridgeProjectsRagHandler.extractFusionReportLines(reportJson);
    expect(lines.any((l) => l.startsWith('原型参考（仅抽象功能，禁照搬姓名/原设定）：') && l.length <= 185), true);
    expect(lines.any((l) => l.startsWith('世界框架参考（仅抽象层级与约束，禁照搬专名/地图）：') && l.length <= 190), true);
    expect(lines.any((l) => l.startsWith('节奏周期：') && l.length <= 190), true);
    expect(lines.any((l) => l.startsWith('可复用公式：') && l.length <= 130), true);
  });

  test('webnovel_engine.dart default craft examples contain no hardcoded story nouns', () {
    final src = File('lib/services/webnovel_engine.dart').readAsStringSync();
    expect(src.contains('static Map<String, List<String>> _trackCraftExamples = {};'), true);
    expect(src.contains('static List<(String, String)> _positiveCraftExamples = [];'), true);
    const banned = ['茶碗', '掌柜', '周管事', '少算了三成', '柴房', '林虎', '林越', '院墙', '油灯', '短刀', '蜜蜂', '血糯米', '九重劲', '两块钱豆浆', '王叔', '张大人', '三十万两', '挂钟停在十一点五十九分', '北境风大'];
    for (final kw in banned) {
      expect(src.contains(kw), false, reason: 'Found stale anchor noun: $kw');
    }
  });

  test('Snapshot kind aliases map between mobile keys and asset field keys', () async {
    final db = LocalDbService.instance;
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final proj = await db.createProject(NovelProject(title: '别名快照测试', genre: '玄幻', createdAt: now, updatedAt: now));

    await db.saveAssetSnapshot(projectId: proj.id!, assetType: 'world_bible', content: '来自Bridge的世界观快照', title: 'Bridge快照');
    final viaMobile = await db.listAssetSnapshots(projectId: proj.id!, assetType: 'world', limit: 20);
    expect(viaMobile.any((r) => r['content'] == '来自Bridge的世界观快照'), true);

    await db.saveAssetSnapshot(projectId: proj.id!, assetType: 'world', content: '来自Mobile的世界观快照', title: 'Mobile快照');
    final viaAssetKey = await db.listAssetSnapshots(projectId: proj.id!, assetType: 'world_bible', limit: 20);
    expect(viaAssetKey.any((r) => r['content'] == '来自Mobile的世界观快照'), true);
  });

  test('BridgeSafetyGuard locks, impact scan, post-check, batch snapshots, elements, and character graph work offline', () async {
    final db = LocalDbService.instance;
    final guard = BridgeSafetyGuard.instance;
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final proj = await db.createProject(NovelProject(
      title: '护栏全链路',
      genre: '仙侠',
      worldBible: '青州宗门设定。主角债期30天，灵石500枚。沈清河掌管藏经阁。',
      characterMatrix: '## 正方阵营\n### 林砚\n- 定位：主角\n## 2.5 核心人物关系边清单\n林砚 → 沈清河｜盟友｜暗中交易',
      totalOutline: '总纲：林砚在30天内偿还500枚灵石，与沈清河达成协议。',
      volumeOutlines: '## 故事卡 A 风起青州\n第1-5章\n下幕变现物品：青玉令\n## 故事卡 B 暗流涌动\n第6-10章\n故事卡3',
      createdAt: now,
      updatedAt: now,
    ));
    final pid = proj.id!;
    final ch1 = await db.createChapter(Chapter(
      projectId: pid,
      chapterNum: 1,
      title: '入门立契',
      outline: '林砚查验30天债期。',
      content: '林砚数出500枚灵石递给沈清河。| 栏位 |\n| --- |\n林砚收起玉牌。',
      updatedAt: now,
    ));
    final ch2 = await db.createChapter(Chapter(
      projectId: pid,
      chapterNum: 2,
      title: '黑市交易',
      outline: '沈清河提及藏经阁旧规。',
      content: '林砚与沈清河共赴黑市，林砚拿出500枚灵石，沈清河又添了500枚灵石，掌柜验过这500枚灵石。',
      updatedAt: now,
    ));

    // Lock asset & chapter scopes
    final lAsset = await guard.setLock(pid, targetType: 'asset', field: 'world_bible', locked: true);
    expect(lAsset['locked'], true);
    final reloaded = await db.getProject(pid);
    expect(guard.isFieldLocked(reloaded!.lockedFieldsJson, 'world_bible'), true);

    await guard.setLock(pid, targetType: 'chapter', targetId: ch1.id!, scope: 'outline', locked: true);
    final ch1Locked = (await db.listChapters(pid)).firstWhere((c) => c.id == ch1.id);
    expect(guard.checkChapterLockReason(ch1Locked, ['outline']), isNotNull);
    expect(guard.checkChapterLockReason(ch1Locked, ['content']), isNull);

    // Pre-overwrite snapshot & single snapshot lock enforcement
    final snapRow = await db.saveAiHistory(
      kind: 'asset_snapshot:world_bible',
      content: '旧版被锁定世界观',
      title: '锁定恢复测试',
      projectId: pid,
    );
    final snapId = (snapRow['id'] as num).toInt();
    await expectLater(guard.restoreSingleSnapshot(snapId), throwsA(isA<BridgeLockedException>()));
    await guard.setLock(pid, targetType: 'asset', field: 'world_bible', locked: false);
    final restoredSingle = await guard.restoreSingleSnapshot(snapId);
    expect(restoredSingle['ok'], true);
    expect((await db.getProject(pid))!.worldBible, '旧版被锁定世界观');

    // Impact & Dirty flags & PostCheck
    final impact = await guard.scanImpact(pid, targetType: 'asset', targetKey: 'world_bible', newText: '债期60天，沈清河叛宗');
    expect((impact['affected_chapters'] as List).isNotEmpty, true);
    final dirtyRes = await guard.markDownstreamDirty(pid, sourceType: 'asset', sourceKey: 'world_bible', newText: '债期60天，沈清河');
    expect((dirtyRes['chapters_marked'] as int) >= 1, true);
    final status = await guard.getGuardStatus(pid);
    expect((status['summary']['dirty_total'] as int) >= 1, true);
    await guard.clearDirty(pid, targetType: 'all');
    expect((await guard.getGuardStatus(pid))['summary']['dirty_total'], 0);

    final blockEmpty = await guard.runPostCheck(pid, targetType: 'chapter_content', oldText: '甲' * 100, newText: '');
    expect(blockEmpty['ok'], false);

    // Batch snapshot create + restore
    final bSnap = await guard.createBatchSnapshot(pid, label: '护栏节点');
    expect(bSnap['id'], isNotNull);
    await db.updateProject((await db.getProject(pid))!.copyWith(worldBible: '意外破坏内容', updatedAt: now));
    final bRestore = await guard.restoreBatchSnapshot((bSnap['id'] as num).toInt());
    expect(bRestore['ok'], true);
    expect((await db.getProject(pid))!.worldBible, '旧版被锁定世界观');

    // Chapter elements parity
    final elements = await guard.analyzeChapterElements(pid, ch2.id!);
    expect((elements['conflicts'] as List).any((w) => w['kind'] == 'repeated_number'), true);
    final continuity = elements['continuity'] as Map<String, dynamic>?;
    expect(continuity, isNotNull);
    expect((continuity!['hook_summary'] as String).contains('| --- |'), false);

    // Character graph parity
    final graph = await guard.buildCharacterGraph(pid);
    expect((graph['nodes'] as List).any((n) => n['name'] == '林砚'), true);
    expect((graph['edges'] as List).isNotEmpty, true);
    final addedEdge = await guard.upsertCharacterEdgeByName(pid, sourceName: '林砚', targetName: '苏青', relationType: '同门', description: '共探秘境');
    expect(addedEdge['relation_type'], '同门');
  });
}
