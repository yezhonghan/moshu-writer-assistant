part of 'rank_crawler_mobile_service.dart';

// =========================================================================
// Mobile AI Commercial Deconstruction, 20-Chapter Map-Reduce & Wind Reports
// =========================================================================

String _sampleChapterHeadTailImpl(String text, {int maxChars = 2200}) {
  final txt = text.trim();
  if (txt.length <= maxChars) return txt;
  final head = (maxChars * 0.55).round();
  final tail = maxChars - head;
  return '${txt.substring(0, head)}\n…[中段略去 ${txt.length - maxChars} 字]…\n${txt.substring(txt.length - tail)}';
}

Map<String, dynamic>? _parseJsonObjectRobustImpl(String raw) {
  if (raw.trim().isEmpty) return null;
  var cleaned = raw.replaceAll(RegExp(r'<think>[\s\S]*?(?:</think>|$)', caseSensitive: false), '').trim();
  final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)\s*```', caseSensitive: false).firstMatch(cleaned);
  if (fence != null) cleaned = fence.group(1)!.trim();
  final start = cleaned.indexOf('{');
  final end = cleaned.lastIndexOf('}');
  if (start < 0 || end <= start) return null;
  var slice = cleaned.substring(start, end + 1);
  try {
    final obj = jsonDecode(slice);
    if (obj is Map) return Map<String, dynamic>.from(obj);
  } catch (_) {
    try {
      slice = slice.replaceAllMapped(RegExp(r',\s*([}\]])'), (m) => m.group(1)!);
      final obj = jsonDecode(slice);
      if (obj is Map) return Map<String, dynamic>.from(obj);
    } catch (_) {}
  }
  return null;
}

extension RankCrawlerDeconstructExtension on RankCrawlerMobileService {
  Future<List<Map<String, dynamic>>> _runMobileMapReduceBeats({
    required AppSettings settings,
    required String bookTitle,
    required List<MobileChapterSample> chapters,
    String initialCarryover = '',
  }) async {
    if (chapters.length < 6) return const [];
    final beats = <Map<String, dynamic>>[];
    var carryover = initialCarryover.trim();
    if (carryover.length > 420) carryover = carryover.substring(0, 420);
    const batchSize = 4;
    for (int i = 0; i < chapters.length; i += batchSize) {
      final end = (i + batchSize).clamp(0, chapters.length);
      final slice = chapters.sublist(i, end);
      final digest = slice
          .map((c) => '=== 第 ${c.chapterNum} 章：${c.title}（约${c.charCount}字）===\n${_sampleChapterHeadTailImpl(c.content, maxChars: 2200)}')
          .join('\n\n');
      final prevNote = carryover.isNotEmpty ? '【前批伏笔与主线接力】\n$carryover\n\n' : '';
      try {
        final raw = await LlmClientService.instance.chatCompletion(
          settings,
          [
            {
              'role': 'system',
              'content':
                  '你是起点/番茄拆书专家。结合前批伏笔接力，对以下连续章节逐章提炼真实节拍（须带具体人物/道具/事件证据）。严格返回合法 JSON：\n'
                  '{"batch_carryover":"300字以内主线进度与未回收伏笔清单","beats":[{"chapter_num":1,"title":"章名","role":"剧情定位","setup_cost":"困境/代价","info_asymmetry":"信息差","conflict":"核心矛盾","payoff":"爽点或收益","hook":"章末钩子","pacing_score":8}]}',
            },
            {'role': 'user', 'content': '作品：《$bookTitle》\n$prevNote$digest'},
          ],
          tier: 'fast',
          temperature: 0.25,
          scene: 'deconstruct.chapter_batch',
          sceneDetail: '《$bookTitle》',
        );
        final obj = _parseJsonObjectRobustImpl(raw);
        if (obj != null) {
          final bList = obj['beats'];
          if (bList is List) {
            for (final b in bList) {
              if (b is Map) beats.add(Map<String, dynamic>.from(b));
            }
          }
          final cTxt = (obj['batch_carryover'] ?? '').toString().trim();
          if (cTxt.isNotEmpty) {
            carryover = cTxt.length > 420 ? cTxt.substring(0, 420) : cTxt;
          }
        }
      } catch (_) {}
    }
    beats.sort((a, b) => ((a['chapter_num'] as num?)?.toInt() ?? 0).compareTo((b['chapter_num'] as num?)?.toInt() ?? 0));
    return beats;
  }

  Future<SyncedBookReport> continueBookReport({
    required AppSettings settings,
    required SyncedBookReport existingReport,
    required LocalDbService db,
    int addChapters = 5,
  }) async {
    final addN = addChapters.clamp(1, 30);
    final existingMax = existingReport.chaptersAnalyzed;
    final startCh = existingMax + 1;
    final endCh = existingMax + addN;

    Map<String, dynamic> prevMap = {};
    if (existingReport.reportJson.trim().isNotEmpty) {
      try {
        final dec = jsonDecode(existingReport.reportJson);
        if (dec is Map) prevMap = Map<String, dynamic>.from(dec);
      } catch (_) {}
    }
    final prevBeats = (prevMap['chapter_beats'] as List?)?.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList() ?? [];

    final fetchedChs = existingReport.bookId.isNotEmpty
        ? await fetchFreeChapters(
            platform: existingReport.platform,
            bookId: existingReport.bookId,
            startChapter: startCh,
            maxChapters: addN,
          )
        : <MobileChapterSample>[];

    final prevTailJson = jsonEncode(prevBeats.length > 3 ? prevBeats.sublist(prevBeats.length - 3) : prevBeats);
    final mrBeats = fetchedChs.length >= 6
        ? await _runMobileMapReduceBeats(
            settings: settings,
            bookTitle: existingReport.title,
            chapters: fetchedChs,
            initialCarryover: prevTailJson,
          )
        : const <Map<String, dynamic>>[];

    final chaptersDigest = fetchedChs.isNotEmpty
        ? (mrBeats.isNotEmpty
            ? '\n\n【续拆前 3 章首尾精样】\n${fetchedChs.take(3).map((c) => '### 第${c.chapterNum}章 ${c.title}\n${_sampleChapterHeadTailImpl(c.content, maxChars: 2200)}').join('\n\n')}'
                '\n\n【第 $startCh–$endCh 章 Map-Reduce 逐章精拆节拍（${mrBeats.length}章）】\n${jsonEncode(mrBeats)}'
            : '\n\n【实抓第 $startCh–$endCh 章续拆样本（${fetchedChs.length}章，保留首尾钩子）】\n${fetchedChs.map((c) => '### 第${c.chapterNum}章 ${c.title}\n${_sampleChapterHeadTailImpl(c.content, maxChars: 2200)}').join('\n\n')}')
        : '\n\n（未获取到第 $startCh–$endCh 章公开正文，请承接已有前 $existingMax 章结论推演后续剧情节奏升级，并如实标注推演）';

    final raw = await LlmClientService.instance.chatCompletion(
      settings,
      [
        {
          'role': 'system',
          'content':
              '你是起点白金责编兼番茄百万爆款主编。请在已有拆书报告基础上**继续追加拆解第 $startCh–$endCh 章**（所有结论须锚定具体人物/道具/事件，禁空泛套话），严格返回合法 JSON 对象：\n'
              '{"updated_summary_verdict":"融合第1–$endCh章的升级版商业定调","new_chapter_beats":[{"chapter_num":$startCh,"title":"章名","role":"剧情定位","setup_cost":"困境/代价","info_asymmetry":"信息差","conflict":"核心矛盾","payoff":"爽点兑现","hook":"章末钩子","pacing_score":8}],"updated_pacing_and_expectation":{"climax_cycle":"更新后爽点周期","expectation_ladder":"期待感阶梯升级","reaction_chain":"群像反应链"},"new_style_dna_rules":["新增可复用文风硬规"],"scene_style_dna":{"battle":"","dialogue":"","thrill":"","suspense":""},"new_reusable_formulas":["新增可复用桥段公式"],"new_validated_highlights":[{"chapter_num":$startCh,"excerpt_hint":"高光桥段","why_it_works":"原因"}],"new_poison_points":[{"location":"第$startCh–$endCh章","issue":"新暴露毒点或节奏硬伤","avoidance_rule":"避坑硬规"}]}',
        },
        {
          'role': 'user',
          'content':
              '作品：《${existingReport.title}》（已有前 $existingMax 章定调：${prevMap['summary_verdict'] ?? '无'}）\n'
              '前序最近节拍：$prevTailJson$chaptersDigest',
        },
      ],
      tier: 'architect',
      temperature: 0.3,
      scene: 'deconstruct.book_dna_merge',
      sceneDetail: '《${existingReport.title}》第$startCh-$endCh章',
    );

    final parsed = _parseJsonObjectRobustImpl(raw);
    if (parsed == null) {
      throw Exception('模型未返回合法的续拆报告 JSON，请检查模型配置后重试');
    }

    final lowMetaNote = fetchedChs.isEmpty ? '（基于元数据推演，未经正文验证）' : '';
    final beatMap = <int, Map<String, dynamic>>{};
    for (final b in prevBeats) {
      final cn = (b['chapter_num'] as num?)?.toInt();
      if (cn != null) beatMap[cn] = b;
    }
    var newBeats = (parsed['new_chapter_beats'] as List?) ?? (parsed['chapter_beats'] as List?) ?? const [];
    if (mrBeats.isNotEmpty && newBeats.length < mrBeats.length) {
      newBeats = mrBeats;
    }
    for (int i = 0; i < newBeats.length; i++) {
      if (newBeats[i] is Map) {
        final b = Map<String, dynamic>.from(newBeats[i] as Map);
        final cn = (b['chapter_num'] as num?)?.toInt() ?? (startCh + i);
        b['chapter_num'] = cn;
        beatMap[cn] = b;
      }
    }
    final sortedKeys = beatMap.keys.toList()..sort();
    final mergedBeats = [for (final k in sortedKeys) beatMap[k]!];

    final mergedFormulas = <String>[
      for (final f in (prevMap['reusable_formulas'] as List? ?? const []))
        if ((f ?? '').toString().trim().isNotEmpty) f.toString().trim(),
    ];
    for (final f in ((parsed['new_reusable_formulas'] as List?) ?? (parsed['reusable_formulas'] as List?) ?? const [])) {
      var s = (f ?? '').toString().trim();
      if (lowMetaNote.isNotEmpty && s.isNotEmpty && !s.startsWith(lowMetaNote)) s = '$lowMetaNote$s';
      if (s.isNotEmpty && !mergedFormulas.contains(s)) mergedFormulas.add(s);
    }

    final mergedDna = <String>[
      for (final d in (prevMap['style_dna_rules'] as List? ?? const []))
        if ((d ?? '').toString().trim().isNotEmpty) d.toString().trim(),
    ];
    for (final d in ((parsed['new_style_dna_rules'] as List?) ?? (parsed['style_dna_rules'] as List?) ?? const [])) {
      var s = (d ?? '').toString().trim();
      if (lowMetaNote.isNotEmpty && s.isNotEmpty && !s.startsWith(lowMetaNote)) s = '$lowMetaNote$s';
      if (s.isNotEmpty && !mergedDna.contains(s)) mergedDna.add(s);
    }

    final mergedSceneDna = prevMap['scene_style_dna'] is Map
        ? Map<String, dynamic>.from(prevMap['scene_style_dna'] as Map)
        : <String, dynamic>{};
    if (parsed['scene_style_dna'] is Map) {
      for (final e in (parsed['scene_style_dna'] as Map).entries) {
        final key = (e.key ?? '').toString().trim();
        final v = (e.value ?? '').toString().trim();
        final existingVal = (mergedSceneDna[key] ?? '').toString().trim();
        if (key.isNotEmpty && v.isNotEmpty && existingVal.isEmpty) {
          mergedSceneDna[key] = (lowMetaNote.isNotEmpty && !v.startsWith(lowMetaNote)) ? '$lowMetaNote$v' : v;
        }
      }
    }

    final prevAudit = prevMap['reader_feedback_audit'] is Map
        ? Map<String, dynamic>.from(prevMap['reader_feedback_audit'] as Map)
        : <String, dynamic>{};
    final mergedHl = (prevAudit['validated_highlights'] as List?)?.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList() ?? [];
    for (final h in (parsed['new_validated_highlights'] as List? ?? const [])) {
      if (h is Map && (h['excerpt_hint'] ?? '').toString().trim().isNotEmpty) {
        mergedHl.add(Map<String, dynamic>.from(h));
      }
    }
    final mergedPp = (prevAudit['poison_points'] as List?)?.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList() ?? [];
    for (final p in (parsed['new_poison_points'] as List? ?? const [])) {
      if (p is Map) {
        final issue = (p['issue'] ?? '').toString().trim();
        if (issue.isNotEmpty) {
          final m = Map<String, dynamic>.from(p);
          m['issue'] = (lowMetaNote.isNotEmpty && !issue.startsWith(lowMetaNote)) ? '$lowMetaNote$issue' : issue;
          mergedPp.add(m);
        }
      }
    }
    prevAudit['validated_highlights'] = mergedHl.take(12).toList();
    prevAudit['poison_points'] = mergedPp.take(12).toList();

    final finalMax = mergedBeats.isNotEmpty
        ? mergedBeats.map((b) => (b['chapter_num'] as num?)?.toInt() ?? endCh).reduce((a, b) => a > b ? a : b)
        : endCh;
    final effEnd = finalMax > endCh ? finalMax : endCh;
    final effMode = fetchedChs.isNotEmpty ? 'online_free_chapters' : (existingReport.sourceMode.isNotEmpty ? existingReport.sourceMode : 'metadata_only');
    final merged = <String, dynamic>{
      ...prevMap,
      'book_title': existingReport.title,
      'author': existingReport.author,
      'category': existingReport.category,
      'platform': existingReport.platform,
      'source_mode': effMode,
      'requested_chapters': effEnd,
      'analyzed_chapters': effEnd,
      'summary_verdict': (parsed['updated_summary_verdict'] ?? '').toString().trim().isNotEmpty
          ? parsed['updated_summary_verdict']
          : (prevMap['summary_verdict'] ?? ''),
      'chapter_beats': mergedBeats,
      'pacing_and_expectation': parsed['updated_pacing_and_expectation'] ?? prevMap['pacing_and_expectation'],
      'style_dna_rules': mergedDna.take(8).toList(),
      'scene_style_dna': mergedSceneDna,
      'reusable_formulas': mergedFormulas,
      'reader_feedback_audit': prevAudit,
    };

    final now = DateTime.now().toIso8601String().substring(0, 19);
    await db.upsertBookReportsFromCloud([
      {
        'book_key': existingReport.bookKey,
        'platform': existingReport.platform,
        'book_id': existingReport.bookId,
        'book_url': existingReport.bookUrl,
        'title': existingReport.title,
        'author': existingReport.author,
        'category': existingReport.category,
        'cover_url': existingReport.coverUrl,
        'synopsis': existingReport.synopsis,
        'stats_text': existingReport.statsText,
        'tags': existingReport.tags,
        'chapters_analyzed': effEnd,
        'source_mode': effMode,
        'report_json': jsonEncode(merged),
        'status': 'done',
        'updated_at': now,
      }
    ]);

    final all = await db.listBookReports();
    return all.firstWhere(
      (r) => r.bookKey == existingReport.bookKey || r.title == existingReport.title,
      orElse: () => existingReport,
    );
  }

  Future<SyncedBookReport> deconstructRankItem({
    required AppSettings settings,
    required MobileRankItem item,
    required LocalDbService db,
    int chapterCount = 3,
  }) async {
    final existing = await db.findExistingBookReport(
      platform: item.platform,
      bookId: item.bookId,
      title: item.title,
      author: item.author,
    );
    if (existing != null && existing.status == 'done' && existing.chaptersAnalyzed > 0 && existing.reportJson.trim().isNotEmpty) {
      if (chapterCount <= existing.chaptersAnalyzed) {
        return existing;
      }
      return continueBookReport(
        settings: settings,
        existingReport: existing,
        db: db,
        addChapters: chapterCount - existing.chaptersAnalyzed,
      );
    }

    final platLabel = item.platform == 'qidian'
        ? '起点中文网'
        : item.platform == 'fanqie'
            ? '番茄小说网'
            : '网文榜单';

    final targetChapters = chapterCount.clamp(1, 20);
    final fetchedChs = item.bookId.isNotEmpty
        ? await fetchFreeChapters(platform: item.platform, bookId: item.bookId, maxChapters: targetChapters)
        : <MobileChapterSample>[];
    // Respect global setting: only fetch & inject reviews into AI deconstruction when reviewsInAiEnabled is true
    final revPage = (settings.reviewsInAiEnabled && item.bookId.isNotEmpty)
        ? await fetchBookReviews(platform: item.platform, bookId: item.bookId, offset: 0)
        : const MobileReviewsPage(reviews: [], hasMore: false, nextOffset: 0);

    // Map-Reduce via cheap `fast` tier when >= 6 real chapters are fetched (keeps architect prompt compact & low-cost)
    final mrBeats = fetchedChs.length >= 6
        ? await _runMobileMapReduceBeats(
            settings: settings,
            bookTitle: item.title,
            chapters: fetchedChs,
          )
        : const <Map<String, dynamic>>[];

    final chaptersDigest = fetchedChs.isNotEmpty
        ? (mrBeats.isNotEmpty
            ? '\n\n【实抓前 3 章首尾精样】\n${fetchedChs.take(3).map((c) => '### 第${c.chapterNum}章 ${c.title}\n${_sampleChapterHeadTailImpl(c.content, maxChars: 2200)}').join('\n\n')}'
                '\n\n【第 1–${fetchedChs.length} 章 Map-Reduce 逐章精拆节拍（${mrBeats.length}章）】\n${jsonEncode(mrBeats)}'
            : '\n\n【实抓前 ${fetchedChs.length} 章首尾精样（保留开篇与章末钩子）】\n${fetchedChs.map((c) => '### 第${c.chapterNum}章 ${c.title}\n${_sampleChapterHeadTailImpl(c.content, maxChars: 2200)}').join('\n\n')}')
        : '';
    final reviewsDigest = (settings.reviewsInAiEnabled && revPage.reviews.isNotEmpty)
        ? '\n\n【读者真实书评（${revPage.reviews.length}条）】\n${revPage.reviews.take(10).map((r) => '- [${r.sentiment == 'negative' ? '差评吐槽' : '好评'}${r.rating > 0 ? ' ${r.rating}分' : ''}] ${r.content.length > 140 ? r.content.substring(0, 140) : r.content}').join('\n')}'
        : '';

    final raw = await LlmClientService.instance.chatCompletion(
      settings,
      [
        {
          'role': 'system',
          'content':
              '你是起点白金责编兼番茄百万爆款主编。请对目标上榜作品执行工业级商业拆书（所有结论必须引用样本中的具体角色/道具/事件，严禁空泛套话），严格返回合法 JSON 对象（严禁输出 markdown 围栏以外的多余解释）：\n'
              '{"summary_verdict":"一句话核心商业判断","commercial_packaging":{"title_formula":"书名钩子拆解","logline":"一句话卖点","target_audience":"受众画像","goldfinger_grade":"S/A/B级与理由","goldfinger_loop":"金手指变现闭环"},"golden_three_chapters":{"ch1":"第1章手术","ch2":"第2章手术","ch3":"第3章手术"},"chapter_beats":[{"chapter_num":1,"title":"第1章","role":"立危开篇","setup_cost":"困境/代价","info_asymmetry":"信息差","conflict":"核心矛盾","payoff":"爽点兑现","hook":"章末钩子","pacing_score":8}],"style_dna_rules":["可执行文风规则1","规则2"],"scene_style_dna":{"global":"全局文风","battle":"","dialogue":"","thrill":"","daily":"","suspense":"","scene":""},"reusable_formulas":["可复用仿写公式1","避坑法则"],"reader_feedback_audit":{"sentiment_summary":"口碑与节奏风险总评","validated_highlights":[{"chapter_num":1,"excerpt_hint":"高光卖点","why_it_works":"为什么吸引读者"}],"poison_points":[{"location":"前期","issue":"潜在毒点/劝退风险","avoidance_rule":"避坑硬规"}]}}',
        },
        {
          'role': 'user',
          'content':
              '请拆解以下上榜作品（前 ${fetchedChs.isNotEmpty ? fetchedChs.length : targetChapters} 章商业结构）：\n'
              '- 平台：$platLabel（排名 #${item.rankNum}）\n'
              '- 书名：《${item.title}》\n'
              '- 作者：${item.author.isNotEmpty ? item.author : '未知'}\n'
              '- 分类：${item.category.isNotEmpty ? item.category : '未分类'}\n'
              '- 榜单数据：${item.statsText.isNotEmpty ? item.statsText : '无'}\n'
              '- 简介：${item.synopsis.isNotEmpty ? item.synopsis : '无'}$chaptersDigest$reviewsDigest',
        },
      ],
      tier: 'architect',
      temperature: 0.35,
      scene: 'deconstruct.book_dna',
      sceneDetail: '《${item.title}》',
    );

    final parsed = _parseJsonObjectRobustImpl(raw);
    if (parsed == null) {
      throw Exception('模型未返回合法的拆书报告 JSON，请检查模型配置后重试');
    }
    if (mrBeats.isNotEmpty && ((parsed['chapter_beats'] as List?)?.length ?? 0) < mrBeats.length) {
      parsed['chapter_beats'] = mrBeats;
    }
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final bookKey = '${item.platform}:${item.bookId.isNotEmpty ? item.bookId : item.title}';
    final srcMode = fetchedChs.isNotEmpty ? 'online_free_chapters' : 'metadata_only';
    if (fetchedChs.isEmpty) {
      const lowNote = '（基于元数据推演，未经正文验证）';
      for (final f in const ['reusable_formulas', 'style_dna_rules']) {
        if (parsed[f] is List) {
          parsed[f] = (parsed[f] as List)
              .map((e) => (e ?? '').toString().trim())
              .where((s) => s.isNotEmpty)
              .map((s) => s.startsWith(lowNote) ? s : '$lowNote$s')
              .toList();
        }
      }
      if (parsed['scene_style_dna'] is Map) {
        final taggedScene = <String, String>{};
        for (final e in (parsed['scene_style_dna'] as Map).entries) {
          final k = (e.key ?? '').toString().trim();
          final v = (e.value ?? '').toString().trim();
          if (k.isNotEmpty && v.isNotEmpty) {
            taggedScene[k] = v.startsWith(lowNote) ? v : '$lowNote$v';
          }
        }
        parsed['scene_style_dna'] = taggedScene;
      }
      if (parsed['reader_feedback_audit'] is Map) {
        final audit = Map<String, dynamic>.from(parsed['reader_feedback_audit'] as Map);
        if (audit['poison_points'] is List) {
          audit['poison_points'] = (audit['poison_points'] as List).whereType<Map>().map((p) {
            final m = Map<String, dynamic>.from(p);
            final issue = (m['issue'] ?? '').toString().trim();
            if (issue.isNotEmpty && !issue.startsWith(lowNote)) {
              m['issue'] = '$lowNote$issue';
            }
            return m;
          }).toList();
        }
        parsed['reader_feedback_audit'] = audit;
      }
      parsed['confidence_level'] = 'low_metadata';
    } else {
      final totalChars = fetchedChs.fold<int>(0, (s, c) => s + c.charCount);
      parsed['metrics'] = {
        'chapters_count': fetchedChs.length,
        'avg_chapter_chars': (totalChars / fetchedChs.length).round(),
      };
      parsed['confidence_level'] = 'medium_online';
    }

    await db.upsertBookReportsFromCloud([
      {
        'book_key': bookKey,
        'platform': item.platform,
        'book_id': item.bookId,
        'book_url': item.resolvedBookUrl,
        'title': item.title,
        'author': item.author,
        'category': item.category,
        'cover_url': item.coverUrl,
        'synopsis': item.synopsis,
        'stats_text': item.statsText,
        'tags': [if (item.category.isNotEmpty) item.category],
        'chapters_analyzed': fetchedChs.isNotEmpty ? fetchedChs.length : chapterCount,
        'source_mode': srcMode,
        'report_json': jsonEncode(parsed),
        'status': 'done',
        'updated_at': now,
      }
    ]);

    final all = await db.listBookReports();
    return all.firstWhere(
      (r) => r.bookKey == bookKey || r.title == item.title,
      orElse: () => SyncedBookReport(
        bookKey: bookKey,
        platform: item.platform,
        bookId: item.bookId,
        bookUrl: item.resolvedBookUrl,
        title: item.title,
        author: item.author,
        category: item.category,
        coverUrl: item.coverUrl,
        synopsis: item.synopsis,
        statsText: item.statsText,
        chaptersAnalyzed: fetchedChs.isNotEmpty ? fetchedChs.length : chapterCount,
        sourceMode: srcMode,
        reportJson: jsonEncode(parsed),
        updatedAt: now,
      ),
    );
  }

  Future<void> generateWindReport({
    required AppSettings settings,
    required MobileRankList list,
    required List<MobileRankItem> items,
    required LocalDbService db,
  }) async {
    if (items.isEmpty) throw Exception('当前榜单暂无书籍条目');
    final digest = items.take(20).map((it) {
      final syn = it.synopsis.length > 120 ? '${it.synopsis.substring(0, 120)}...' : it.synopsis;
      return '#${it.rankNum} 《${it.title}》 作者:${it.author} 分类:${it.category} ${it.statsText}\n简介:$syn';
    }).join('\n\n');

    final md = await LlmClientService.instance.chatCompletion(
      settings,
      [
        {
          'role': 'system',
          'content':
              '你是资深网文市场风向主编。请基于以下榜单 Top 20 样本，输出结构化 Markdown 榜单风向洞察报告，包含：\n'
              '1. 核心题材风向与流量密码\n2. 高频书名钩子与金手指进化规律\n3. 新书避坑与蓝海切口建议（给出 3 个可直接立项的差异化方向）',
        },
        {
          'role': 'user',
          'content': '榜单：${list.sourceName}（共 ${items.length} 本样本）\n\n$digest',
        },
      ],
      tier: 'architect',
      temperature: 0.45,
      scene: 'trends.wind_report',
      sceneDetail: list.sourceName,
    );

    final now = DateTime.now().toIso8601String().substring(0, 19);
    await db.upsertWindReportsFromCloud([
      {
        'title': '${list.sourceName} · 市场风向洞察',
        'platform': list.platform,
        'category_name': list.sourceName,
        'book_count': items.length,
        'deconstructed_count': 0,
        'report_md': md.trim(),
        'created_at': now,
        'updated_at': now,
      }
    ]);
  }
}
