part of 'mobile_intel_log_service.dart';

// =========================================================================
// 4. MARKET INTELLIGENCE 2.0 (Overview, Watchlist, Briefings, Poison, Scorer)
// =========================================================================

List<String> _marketExtractTropes(String blob) {
  final hits = <String>[];
  for (final kw in MobileIntelLogService._tropeKeywords) {
    if (blob.contains(kw)) hits.add(kw);
  }
  return hits;
}

String _marketNormTitle(String title) =>
    title.replaceAll(RegExp(r'[\s《》【】\[\]：:·\-—_!！?？,，.。()（）]+'), '').toLowerCase();


extension MobileIntelMarketExtension on MobileIntelLogService {
  Future<List<Map<String, dynamic>>> extractPoisonRules() async {
    final db = await readyDb();
    final rows = await db.query('fanqie_drought_topics', orderBy: 'heat_score DESC', limit: 200);
    final out = <Map<String, dynamic>>[];
    for (final spec in MobileIntelLogService._poisonRules) {
      final pats = (spec['patterns'] as List).cast<String>();
      int matched = 0;
      int savedSum = 0;
      int postSum = 0;
      final samples = <Map<String, dynamic>>[];
      for (final r in rows) {
        final blob = '${r['title'] ?? ''} ${r['description'] ?? ''}'.toLowerCase();
        if (pats.any((p) => blob.contains(p.toLowerCase()))) {
          matched++;
          final sc = (r['saved_count'] as num?)?.toInt() ?? 0;
          final pc = (r['post_count'] as num?)?.toInt() ?? 0;
          savedSum += sc;
          postSum += pc;
          if (samples.length < 3) {
            samples.add({'topic_id': r['topic_id'], 'title': r['title'], 'saved_count': sc, 'post_count': pc});
          }
        }
      }
      out.add({
        'id': spec['id'],
        'label': spec['label'],
        'rule': spec['rule'],
        'matched_count': matched,
        'saved_sum': savedSum,
        'post_sum': postSum,
        'sample_topics': samples,
        'anti_keywords': spec['anti_keywords'],
      });
    }
    out.sort((a, b) => ((b['matched_count'] as int).compareTo(a['matched_count'] as int)));
    return out;
  }

  Future<Map<String, dynamic>> injectPoisonRulesToProject(int projectId, {List<String>? ruleIds}) async {
    final allRules = await extractPoisonRules();
    final chosen = (ruleIds != null && ruleIds.isNotEmpty)
        ? allRules.where((r) => ruleIds.contains(r['id'])).toList()
        : allRules.take(5).toList();
    if (chosen.isEmpty) throw Exception('请至少选择一条毒点避坑规则');
    final proj = await _db.getProject(projectId);
    if (proj == null) throw Exception('目标项目不存在');
    final now = _nowIso();
    final sb = StringBuffer()
      ..writeln('## 【市场读者毒点避坑红线】')
      ..writeln('（自动提炼自番茄书荒广场真实读者痛点，更新时间：$now；正文生成与审稿强制拦截）')
      ..writeln();
    for (int i = 0; i < chosen.length; i++) {
      final r = chosen[i];
      sb.writeln('${i + 1}. **${r['label']}**：${r['rule']}');
    }
    final sectionMd = sb.toString().trim();
    final oldWb = proj.worldBible;
    final pat = RegExp(r'##\s*【市场读者毒点避坑红线】[\s\S]*?(?=\n##\s+|$)');
    final newWb = pat.hasMatch(oldWb)
        ? oldWb.replaceFirst(pat, sectionMd).trim()
        : (oldWb.trim().isNotEmpty ? '${oldWb.trimRight()}\n\n$sectionMd' : sectionMd);
    await _db.updateProject(proj.copyWith(worldBible: newWb, updatedAt: now));

    final db = await _store.readyDb();
    final exEnt = await db.query(
      'entities',
      where: 'project_id = ? AND name = ?',
      whereArgs: [projectId, '市场读者毒点避坑红线'],
      limit: 1,
    );
    if (exEnt.isNotEmpty) {
      await db.update(
        'entities',
        {'description': sectionMd, 'status': '强制红线', 'updated_at': now},
        where: 'id = ?',
        whereArgs: [exEnt.first['id']],
      );
    } else {
      await db.insert('entities', {
        'project_id': projectId,
        'name': '市场读者毒点避坑红线',
        'aliases': '读者避坑,毒点红线',
        'category': '规则',
        'status': '强制红线',
        'trigger_keywords': chosen.map((r) => r['label'].toString().split(' / ').first).join(','),
        'description': sectionMd,
        'last_updated_chapter': 0,
        'effective_chapter': 0,
        'updated_at': now,
      });
    }
    return {
      'ok': true,
      'project_id': projectId,
      'project_title': proj.title,
      'rules_injected': chosen.length,
      'detail': '已将 ${chosen.length} 条读者毒点避坑红线注入项目《${proj.title}》的设定集',
    };
  }

  Future<Map<String, dynamic>> computeMarketIntelligence({String platform = 'all', int limit = 20}) async {
    final db = await readyDb();
    final cap = limit.clamp(5, 50);
    final platFilter = platform.trim().toLowerCase();
    final lists = await db.query('rank_lists', orderBy: 'id DESC', limit: 180);
    final droughtRows = await db.query('fanqie_drought_topics', orderBy: 'heat_score DESC, saved_count DESC', limit: 100);
    final watchRows = await db.query('competitor_watchlist');
    final reportRows = await db.query('book_deconstruct_reports', where: "status = 'done'");

    final boardsHistory = <String, List<Map<String, dynamic>>>{};
    final allBoardsHistory = <String, List<Map<String, dynamic>>>{};

    for (final rl in lists) {
      final lid = (rl['id'] as num?)?.toInt() ?? 0;
      if (lid <= 0) continue;
      final items = await db.query('rank_items', where: 'list_id = ?', whereArgs: [lid], orderBy: 'rank_num ASC');
      if (items.isEmpty) continue;
      final normU = (rl['source_url'] ?? rl['source_name'] ?? '').toString().trim();
      final p = (rl['platform'] ?? 'custom').toString().toLowerCase();
      final snap = {
        'id': lid,
        'source_name': (rl['source_name'] ?? '').toString(),
        'url': normU,
        'platform': p,
        'created_at': (rl['created_at'] ?? '').toString(),
        'items': items,
      };
      allBoardsHistory.putIfAbsent(normU, () => []).add(snap);
      if (platFilter == 'all' || p == platFilter) {
        boardsHistory.putIfAbsent(normU, () => []).add(snap);
      }
    }

    // 1. Consensus books & trope distribution
    final bookBoards = <String, Map<String, dynamic>>{};
    final tropeCounts = <String, int>{};
    final tropeSamples = <String, List<String>>{};
    final catCounts = <String, int>{};
    final catProfiles = <String, List<Map<String, dynamic>>>{};
    final comboAgg = <String, Map<String, dynamic>>{};
    final allProfiles = <Map<String, dynamic>>[];
    final qdTropeBooks = <String, List<Map<String, dynamic>>>{};
    final fqTropeBooks = <String, List<Map<String, dynamic>>>{};

    for (final entry in allBoardsHistory.entries) {
      final latest = entry.value.first;
      final plat = latest['platform'].toString();
      final items = (latest['items'] as List).cast<Map<String, dynamic>>();
      for (final it in items) {
        final title = (it['title'] ?? '').toString();
        final blob = '$title ${it['category'] ?? ''} ${(it['synopsis'] ?? '').toString()}';
        for (final tr in _marketExtractTropes(blob).toSet()) {
          final sample = {
            'title': title,
            'author': (it['author'] ?? '').toString(),
            'board_name': latest['source_name'].toString(),
            'rank_num': (it['rank_num'] as num?)?.toInt() ?? 99,
            'book_url': (it['book_url'] ?? '').toString(),
          };
          if (plat == 'qidian') {
            qdTropeBooks.putIfAbsent(tr, () => []).add(sample);
          } else if (plat == 'fanqie') {
            fqTropeBooks.putIfAbsent(tr, () => []).add(sample);
          }
        }
      }
    }

    for (final entry in boardsHistory.entries) {
      final latest = entry.value.first;
      final plat = latest['platform'].toString();
      final bName = latest['source_name'].toString();
      final items = (latest['items'] as List).cast<Map<String, dynamic>>();
      for (final it in items) {
        final bid = (it['book_id'] ?? '').toString().trim();
        final title = (it['title'] ?? '').toString().trim();
        if (title.isEmpty) continue;
        final bKey = bid.isNotEmpty ? '$plat:$bid' : '$plat:t:${_marketNormTitle(title)}';
        final rNum = (it['rank_num'] as num?)?.toInt() ?? 99;
        final rec = bookBoards.putIfAbsent(bKey, () {
          final prof = MobileIntelLogService._extractItemProfile(it, bName);
          allProfiles.add(prof);
          final cat = (it['category'] ?? '').toString().trim();
          if (cat.isNotEmpty) {
            catCounts[cat] = (catCounts[cat] ?? 0) + 1;
            catProfiles.putIfAbsent(cat, () => []).add(prof);
          }
          final pTags = (prof['tags'] as List).cast<String>();
          final blob = '$title $cat ${pTags.join(' ')} ${(it['synopsis'] ?? '').toString()}';
          final sigSet = <String>{..._marketExtractTropes(blob)};
          for (final tr in sigSet) {
            tropeCounts[tr] = (tropeCounts[tr] ?? 0) + 1;
            final sl = tropeSamples.putIfAbsent(tr, () => []);
            if (sl.length < 4) sl.add(title);
          }
          for (final tg in pTags) {
            if (tg.length >= 2 && tg.length <= 6) sigSet.add(tg);
          }
          final sigList = sigSet.toList()..sort();
          if (sigList.length >= 2) {
            for (int i = 0; i < sigList.length && i < 8; i++) {
              for (int j = i + 1; j < sigList.length && j < 8; j++) {
                final a = sigList[i];
                final b = sigList[j];
                final pk = '$a||$b';
                final ce = comboAgg.putIfAbsent(
                  pk,
                  () => {
                    'pair': [a, b],
                    'label': '$a × $b',
                    'count': 0,
                    'new_book_count': 0,
                    'word_nums': <int>[],
                    'read_nums': <int>[],
                    'scores': <double>[],
                    'sample_books': <String>[],
                  },
                );
                ce['count'] = (ce['count'] as int) + 1;
                if (prof['is_new_book'] == true) {
                  ce['new_book_count'] = (ce['new_book_count'] as int) + 1;
                }
                if ((prof['word_num'] as int) > 0) (ce['word_nums'] as List<int>).add(prof['word_num'] as int);
                if ((prof['read_num'] as int) > 0) (ce['read_nums'] as List<int>).add(prof['read_num'] as int);
                if ((prof['score_num'] as double) > 0) (ce['scores'] as List<double>).add(prof['score_num'] as double);
                final sb = ce['sample_books'] as List<String>;
                if (sb.length < 4 && !sb.contains(title)) sb.add(title);
              }
            }
          }
          return {
            'platform': plat,
            'book_id': bid,
            'book_url': (it['book_url'] ?? '').toString(),
            'title': title,
            'author': (it['author'] ?? '').toString(),
            'category': cat,
            'cover_url': (it['cover_url'] ?? '').toString(),
            'synopsis': (it['synopsis'] ?? '').toString(),
            'stats_text': (it['stats_text'] ?? '').toString(),
            'boards': <Map<String, dynamic>>[],
            'best_rank': rNum,
            'chapters_analyzed': 0,
            '_profile': prof,
          };
        });
        (rec['boards'] as List).add({'name': bName, 'rank': rNum});
        if (rNum < (rec['best_rank'] as int)) rec['best_rank'] = rNum;
      }
    }

    final consensus = bookBoards.values
        .where((b) => (b['boards'] as List).length >= 2)
        .map((b) {
          final bp = b['_profile'] is Map ? b['_profile'] as Map<String, dynamic> : const <String, dynamic>{};
          return {
            ...b,
            'board_count': (b['boards'] as List).length,
            'word_num': bp['word_num'] ?? 0,
            'read_num': bp['read_num'] ?? 0,
            'ticket_num': bp['ticket_num'] ?? 0,
            'score_num': bp['score_num'] ?? 0.0,
            'serial_count': bp['serial_count'] ?? 0,
            'avg_chapter_words': bp['avg_chapter_words'] ?? 0,
            'status': bp['status'] ?? '',
            'author_level': bp['author_level'] ?? '',
            'is_new_book': bp['is_new_book'] == true,
            'update_freshness': bp['update_freshness'] ?? 'unknown',
            'is_stalled': bp['is_stalled'] == true,
          };
        })
        .toList()
      ..sort((a, b) {
        final c = (b['board_count'] as int).compareTo(a['board_count'] as int);
        return c != 0 ? c : (a['best_rank'] as int).compareTo(b['best_rank'] as int);
      });

    // 2. Rising movers
    final movers = <Map<String, dynamic>>[];
    for (final entry in boardsHistory.entries) {
      if (entry.value.length < 2) continue;
      final cur = entry.value[0];
      final prev = entry.value[1];
      final prevMap = <String, int>{};
      for (final pit in (prev['items'] as List).cast<Map<String, dynamic>>()) {
        final k = (pit['book_id'] ?? '').toString().isNotEmpty
            ? pit['book_id'].toString()
            : _marketNormTitle((pit['title'] ?? '').toString());
        if (k.isNotEmpty) prevMap[k] = (pit['rank_num'] as num?)?.toInt() ?? 99;
      }
      for (final cit in (cur['items'] as List).cast<Map<String, dynamic>>()) {
        final k = (cit['book_id'] ?? '').toString().isNotEmpty
            ? cit['book_id'].toString()
            : _marketNormTitle((cit['title'] ?? '').toString());
        final cr = (cit['rank_num'] as num?)?.toInt() ?? 99;
        final pr = prevMap[k];
        if (pr == null && cr <= 15) {
          movers.add({
            'move_type': 'new_entry',
            'rank_delta': 0,
            'current_rank': cr,
            'previous_rank': 0,
            'board_name': cur['source_name'],
            'platform': cur['platform'],
            'title': cit['title'] ?? '',
            'author': cit['author'] ?? '',
            'category': cit['category'] ?? '',
            'book_id': cit['book_id'] ?? '',
            'book_url': cit['book_url'] ?? '',
            'cover_url': cit['cover_url'] ?? '',
            'stats_text': cit['stats_text'] ?? '',
            'cur_fetched_at': cur['created_at'],
            'prev_fetched_at': prev['created_at'],
          });
        } else if (pr != null && (pr - cr) >= 2) {
          movers.add({
            'move_type': 'riser',
            'rank_delta': pr - cr,
            'current_rank': cr,
            'previous_rank': pr,
            'board_name': cur['source_name'],
            'platform': cur['platform'],
            'title': cit['title'] ?? '',
            'author': cit['author'] ?? '',
            'category': cit['category'] ?? '',
            'book_id': cit['book_id'] ?? '',
            'book_url': cit['book_url'] ?? '',
            'cover_url': cit['cover_url'] ?? '',
            'stats_text': cit['stats_text'] ?? '',
            'cur_fetched_at': cur['created_at'],
            'prev_fetched_at': prev['created_at'],
          });
        }
      }
    }
    movers.sort((a, b) => (b['rank_delta'] as int).compareTo(a['rank_delta'] as int));

    // 3. Blue ocean gaps (with supply new-book depth & veteran-dominated detection)
    final opportunities = <Map<String, dynamic>>[];
    for (final dr in droughtRows) {
      final tTitle = (dr['title'] ?? '').toString();
      final tDesc = (dr['description'] ?? '').toString();
      final kws = _marketExtractTropes('$tTitle $tDesc').take(5).toList();
      final matchedBooks = <Map<String, dynamic>>[];
      final matchedWords = <int>[];
      int matchedNewCnt = 0;
      for (final b in bookBoards.values) {
        final bp = b['_profile'] is Map ? b['_profile'] as Map<String, dynamic> : const <String, dynamic>{};
        final bTags = bp['tags'] is List ? (bp['tags'] as List).join(' ') : '';
        final blob = '${b['title']} ${b['category']} $bTags ${b['synopsis']}';
        final hits = kws.where((kw) => blob.contains(kw)).length;
        if (hits >= (kws.length >= 2 ? 2 : 1) && kws.isNotEmpty) {
          final isNb = bp['is_new_book'] == true;
          final wn = (bp['word_num'] as num?)?.toInt() ?? 0;
          if (isNb) matchedNewCnt++;
          if (wn > 0) matchedWords.add(wn);
          final bds = b['boards'] as List;
          matchedBooks.add({
            'title': b['title'],
            'author': b['author'],
            'platform': b['platform'],
            'board_name': bds.isNotEmpty ? bds.first['name'] : '',
            'rank_num': b['best_rank'],
            'book_url': b['book_url'],
            'hit_cnt': hits,
            'word_num': wn,
            'is_new_book': isNb,
          });
        }
      }
      matchedBooks.sort((a, b) {
        final c = (b['hit_cnt'] as int).compareTo(a['hit_cnt'] as int);
        return c != 0 ? c : ((a['rank_num'] as num?)?.toInt() ?? 99).compareTo((b['rank_num'] as num?)?.toInt() ?? 99);
      });
      final supply = matchedBooks.length;
      final supplyNewRatio = supply > 0 ? double.parse((matchedNewCnt * 100.0 / supply).toStringAsFixed(1)) : 0.0;
      final supplyMedWords = MobileIntelLogService._medianInt(matchedWords);
      final veteranDominated = supply >= 2 && matchedNewCnt == 0 && supplyMedWords >= 800000;
      final savedC = (dr['saved_count'] as num?)?.toInt() ?? 0;
      final postC = (dr['post_count'] as num?)?.toInt() ?? 0;
      var gapScore = ((savedC / 10000.0) + postC * 0.4 + 10.0) / (1.0 + supply * 0.8);
      if (veteranDominated) gapScore *= 1.18;
      final signal = supply <= 2 ? 'blue_ocean' : ((supply <= 6 || veteranDominated) ? 'rising_niche' : 'red_ocean');
      final signalLabel = signal == 'blue_ocean'
          ? '高饥渴蓝海'
          : (veteranDominated ? '老书盘踞·新书机会' : (signal == 'rising_niche' ? '上升细分' : '竞争红海'));
      final droughtSampleBooks = <String>[];
      final rawEm = (dr['extra_metrics_json'] ?? '').toString().trim();
      if (rawEm.startsWith('{')) {
        try {
          final emObj = jsonDecode(rawEm);
          if (emObj is Map && emObj['sample_books'] is List) {
            for (final sb in (emObj['sample_books'] as List).take(5)) {
              final s = sb.toString().trim();
              if (s.isNotEmpty) droughtSampleBooks.add(s);
            }
          }
        } catch (_) {}
      }
      opportunities.add({
        'topic_id': dr['topic_id'],
        'title': tTitle,
        'description': tDesc,
        'saved_count': savedC,
        'saved_count_text': (dr['saved_count_text'] ?? '').toString(),
        'post_count': postC,
        'post_count_text': (dr['post_count_text'] ?? '').toString(),
        'supply_count': supply,
        'supply_new_book_count': matchedNewCnt,
        'supply_new_book_ratio_pct': supplyNewRatio,
        'supply_median_word_num': supplyMedWords,
        'supply_veteran_dominated': veteranDominated,
        'gap_score': double.parse(gapScore.toStringAsFixed(1)),
        'signal': signal,
        'signal_label': signalLabel,
        'keywords': kws,
        'matched_books': matchedBooks.take(4).toList(),
        'drought_sample_books': droughtSampleBooks,
      });
    }
    opportunities.sort((a, b) => ((b['gap_score'] as num).compareTo(a['gap_score'] as num)));

    // 4. Cross-platform arbitrage
    final arbitrage = <Map<String, dynamic>>[];
    final allTropes = {...qdTropeBooks.keys, ...fqTropeBooks.keys};
    for (final tr in allTropes) {
      final qdList = qdTropeBooks[tr] ?? const [];
      final fqList = fqTropeBooks[tr] ?? const [];
      if (qdList.length >= 2 && qdList.length >= fqList.length + 2) {
        final score = double.parse(((qdList.length * 12.0) / (1.0 + fqList.length * 0.7)).toStringAsFixed(1));
        arbitrage.add({
          'trope': tr,
          'direction': 'qidian_to_fanqie',
          'direction_label': '起点爆火 → 番茄稀缺套利',
          'source_platform': 'qidian',
          'target_platform': 'fanqie',
          'qidian_count': qdList.length,
          'fanqie_count': fqList.length,
          'drought_topics': 0,
          'drought_saved': 0,
          'arbitrage_score': score,
          'pitch_hint': '起点在榜已有 ${qdList.length} 本验证，番茄在榜仅 ${fqList.length} 本，适合改成番茄快节奏开篇切入。',
          'source_books': qdList.take(3).toList(),
          'target_books': fqList.take(2).toList(),
          'drought_samples': <String>[],
        });
      } else if (fqList.length >= 2 && fqList.length >= qdList.length + 2) {
        final score = double.parse(((fqList.length * 10.0) / (1.0 + qdList.length * 0.75)).toStringAsFixed(1));
        arbitrage.add({
          'trope': tr,
          'direction': 'fanqie_to_qidian',
          'direction_label': '番茄爆发 → 起点精品化升维',
          'source_platform': 'fanqie',
          'target_platform': 'qidian',
          'qidian_count': qdList.length,
          'fanqie_count': fqList.length,
          'drought_topics': 0,
          'drought_saved': 0,
          'arbitrage_score': score,
          'pitch_hint': '番茄在榜已有 ${fqList.length} 本高热，起点同题材仅 ${qdList.length} 本，适合强化群像与世界观切入起点付费。',
          'source_books': fqList.take(3).toList(),
          'target_books': qdList.take(2).toList(),
          'drought_samples': <String>[],
        });
      }
    }
    arbitrage.sort((a, b) => ((b['arbitrage_score'] as num).compareTo(a['arbitrage_score'] as num)));

    final totalUnique = bookBoards.isEmpty ? 1 : bookBoards.length;
    final hotTropes = tropeCounts.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    final hotCats = catCounts.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    final poisonRules = await extractPoisonRules();

    final allWords = allProfiles.map((p) => p['word_num'] as int).where((v) => v > 0).toList();
    final allReads = allProfiles.map((p) => p['read_num'] as int).where((v) => v > 0).toList();
    final allTickets = allProfiles.map((p) => p['ticket_num'] as int).where((v) => v > 0).toList();
    final allAcw = allProfiles.map((p) => p['avg_chapter_words'] as int).where((v) => v > 0).toList();
    final allScores = allProfiles.map((p) => p['score_num'] as double).where((v) => v > 0).toList();
    final newBookTotal = allProfiles.where((p) => p['is_new_book'] == true).length;
    final stalledTotal = allProfiles.where((p) => p['is_stalled'] == true).length;
    final vetAuthorTotal = allProfiles.where((p) => p['is_veteran_author'] == true).length;
    final newBookRatioPct = bookBoards.isEmpty ? 0.0 : double.parse((newBookTotal * 100.0 / totalUnique).toStringAsFixed(1));
    final highScoreRatioPct = allScores.isEmpty
        ? 0.0
        : double.parse((allScores.where((s) => s >= 9.0).length * 100.0 / allScores.length).toStringAsFixed(1));

    final minComboCnt = bookBoards.length >= 6 ? 2 : 1;
    final tropeCombos = comboAgg.values
        .where((e) => (e['count'] as int) >= minComboCnt)
        .map((e) {
          final cnt = e['count'] as int;
          final nb = e['new_book_count'] as int;
          final wns = e['word_nums'] as List<int>;
          final rns = e['read_nums'] as List<int>;
          final scs = e['scores'] as List<double>;
          return {
            'pair': e['pair'],
            'label': e['label'],
            'count': cnt,
            'share_pct': double.parse((cnt * 100.0 / totalUnique).toStringAsFixed(1)),
            'new_book_count': nb,
            'new_book_ratio_pct': double.parse((nb * 100.0 / (cnt > 0 ? cnt : 1)).toStringAsFixed(1)),
            'median_word_num': MobileIntelLogService._medianInt(wns),
            'avg_read_num': rns.isEmpty ? 0 : (rns.reduce((a, b) => a + b) / rns.length).round(),
            'avg_score': scs.isEmpty ? 0.0 : double.parse((scs.reduce((a, b) => a + b) / scs.length).toStringAsFixed(2)),
            'sample_books': e['sample_books'],
          };
        })
        .toList()
      ..sort((a, b) {
        final c = (b['count'] as int).compareTo(a['count'] as int);
        return c != 0 ? c : (b['new_book_ratio_pct'] as double).compareTo(a['new_book_ratio_pct'] as double);
      });

    final categoryHealth = hotCats.take(14).map((e) {
      final cnt = e.value;
      final profs = catProfiles[e.key] ?? const [];
      final nb = profs.where((p) => p['is_new_book'] == true).length;
      final nbPct = double.parse((nb * 100.0 / (cnt > 0 ? cnt : 1)).toStringAsFixed(1));
      final comp = profs.where((p) => p['status'] == '已完结').length;
      final compPct = double.parse((comp * 100.0 / (cnt > 0 ? cnt : 1)).toStringAsFixed(1));
      final cw = profs.map((p) => p['word_num'] as int).where((v) => v > 0).toList();
      final cr = profs.map((p) => p['read_num'] as int).where((v) => v > 0).toList();
      final ct = profs.map((p) => p['ticket_num'] as int).where((v) => v > 0).toList();
      final cacw = profs.map((p) => p['avg_chapter_words'] as int).where((v) => v > 0).toList();
      final cs = profs.map((p) => p['score_num'] as double).where((v) => v > 0).toList();
      final stalledCnt = profs.where((p) => p['is_stalled'] == true).length;
      final medW = MobileIntelLogService._medianInt(cw);
      final medR = MobileIntelLogService._medianInt(cr);
      final medT = MobileIntelLogService._medianInt(ct);
      final medAcw = MobileIntelLogService._medianInt(cacw);
      final avgS = cs.isEmpty ? 0.0 : double.parse((cs.reduce((a, b) => a + b) / cs.length).toStringAsFixed(2));
      final hsPct = cs.isEmpty ? 0.0 : double.parse((cs.where((s) => s >= 9.0).length * 100.0 / cs.length).toStringAsFixed(1));
      String sig = 'balanced';
      String lbl = '稳健均衡';
      if (nbPct >= 35.0 || (medW > 0 && medW <= 500000)) {
        sig = 'rookie_friendly';
        lbl = '新人友好';
      } else if (nbPct < 15.0 && medW >= 1000000) {
        sig = 'veteran_heavy';
        lbl = '老书盘踞';
      }
      return {
        'category': e.key,
        'count': cnt,
        'share_pct': double.parse((cnt * 100.0 / totalUnique).toStringAsFixed(1)),
        'new_book_count': nb,
        'new_book_ratio_pct': nbPct,
        'completed_count': comp,
        'completed_ratio_pct': compPct,
        'median_word_num': medW,
        'median_read_num': medR,
        'median_ticket_num': medT,
        'avg_chapter_words': medAcw,
        'stalled_ratio_pct': double.parse((stalledCnt * 100.0 / (cnt > 0 ? cnt : 1)).toStringAsFixed(1)),
        'avg_score': avgS,
        'high_score_ratio_pct': hsPct,
        'entry_signal': sig,
        'entry_label': lbl,
      };
    }).toList();

    return {
      'generated_at': _nowIso(),
      'platform': platFilter,
      'auto_scan': {
        'enabled': false,
        'interval_hours': 6,
        'last_scan_at': '',
        'last_summary': '移动端按需巡检模式（点击「立即巡检核心榜」即可一键拉取番茄APP 7 榜）',
        'core_boards_count': 7,
        'core_boards': MobileIntelLogService.fanqieAppBoards.take(7).map((b) => {'name': '番茄APP·${b['name']}', 'platform': 'fanqie'}).toList(),
        'scheduler_active': false,
        'running_now': false,
        'last_scan_ok': true,
        'last_boards_ok': 0,
        'last_boards_total': 7,
        'last_error': '',
      },
      'summary': {
        'tracked_boards': boardsHistory.length,
        'unique_books': bookBoards.length,
        'consensus_count': consensus.length,
        'movers_count': movers.length,
        'drought_topics_count': droughtRows.length,
        'blue_ocean_count': opportunities.where((o) => o['signal'] == 'blue_ocean').length,
        'arbitrage_count': arbitrage.length,
        'watchlist_count': watchRows.length,
        'deconstructed_books': reportRows.length,
        'new_book_count': newBookTotal,
        'new_book_ratio_pct': newBookRatioPct,
        'median_word_num': MobileIntelLogService._medianInt(allWords),
        'median_read_num': MobileIntelLogService._medianInt(allReads),
        'median_ticket_num': MobileIntelLogService._medianInt(allTickets),
        'avg_chapter_words_median': MobileIntelLogService._medianInt(allAcw),
        'stalled_book_count': stalledTotal,
        'veteran_author_count': vetAuthorTotal,
        'high_score_ratio_pct': highScoreRatioPct,
        'combo_count': tropeCombos.length,
      },
      'consensus_books': consensus.take(cap).toList(),
      'rising_movers': movers.take(cap).toList(),
      'blue_ocean_opportunities': opportunities.take(cap).toList(),
      'arbitrage_opportunities': arbitrage.take(cap).toList(),
      'poison_rules': poisonRules,
      'hot_tropes': hotTropes
          .take(24)
          .map((e) => {
                'trope': e.key,
                'count': e.value,
                'share_pct': double.parse((e.value * 100.0 / totalUnique).toStringAsFixed(1)),
                'sample_books': tropeSamples[e.key] ?? const [],
              })
          .toList(),
      'trope_combos': tropeCombos.take(20).toList(),
      'category_health': categoryHealth,
      'hot_categories': categoryHealth,
    };
  }

  Future<Map<String, dynamic>> runCoreRankAutoScan() async {
    int ok = 0;
    int totalBooks = 0;
    final coreAlgos = const [
      ('101', '番茄APP·男频推荐榜'),
      ('102', '番茄APP·男频黑马榜'),
      ('103', '番茄APP·男频热搜榜'),
      ('200', '番茄APP·男频巅峰榜'),
      ('104', '番茄APP·男频口碑榜'),
      ('100', '番茄APP·男频完本榜'),
      ('108', '番茄APP·男频新书榜'),
    ];
    for (final (algo, name) in coreAlgos) {
      try {
        final u = MobileIntelLogService.buildFanqieAppRankUrl(algoType: algo, categoryId: '0', cellGender: '1', limit: 30);
        final items = await fetchFanqieAppRank(u, topN: 30);
        if (items.isNotEmpty) {
          await _db.saveRankListWithItems(sourceName: name, sourceUrl: u, platform: 'fanqie', items: items);
          ok++;
          totalBooks += items.length;
        }
      } catch (_) {}
    }
    await fetchAndRecordDroughtSquare();
    final watch = await refreshWatchlist();
    await generateDailyBriefing(useLlm: false, forceRefresh: true);
    return {
      'ok': ok > 0,
      'boards_ok': ok,
      'boards_total': coreAlgos.length,
      'scanned_books': totalBooks,
      'watchlist_alerts': watch['alerts_count'] ?? 0,
      'detail': '巡检完成：$ok/${coreAlgos.length} 个番茄APP核心榜（共 $totalBooks 本），已同步书荒广场、竞品池与今日晨报',
    };
  }

  Future<List<Map<String, dynamic>>> listWatchlist() async {
    final db = await readyDb();
    final rows = await db.query('competitor_watchlist', orderBy: 'updated_at DESC');
    return rows.map((r) {
      List<dynamic> hist = [];
      try {
        final dec = jsonDecode((r['history_json'] ?? '[]').toString());
        if (dec is List) hist = dec;
      } catch (_) {}
      final m = Map<String, dynamic>.from(r);
      m.remove('history_json');
      m['history'] = hist;
      return m;
    }).toList();
  }

  Future<Map<String, dynamic>> addWatch(Map<String, dynamic> body) async {
    final title = (body['title'] ?? '').toString().trim();
    if (title.isEmpty) throw Exception('书名不能为空');
    final plat = (body['platform'] ?? 'fanqie').toString().trim().toLowerCase();
    final bid = (body['book_id'] ?? '').toString().trim();
    final bkey = bid.isNotEmpty ? '$plat:$bid' : '$plat:t:${_marketNormTitle(title)}';
    final rankNum = (body['rank_num'] as num?)?.toInt() ?? 0;
    final now = _nowIso();
    final db = await readyDb();
    final ex = await db.query('competitor_watchlist', where: 'book_key = ?', whereArgs: [bkey], limit: 1);
    int wid;
    if (ex.isNotEmpty) {
      wid = (ex.first['id'] as num).toInt();
      await db.update(
        'competitor_watchlist',
        {'updated_at': now},
        where: 'id = ?',
        whereArgs: [wid],
      );
    } else {
      final initHist = [
        {'recorded_at': now, 'rank': rankNum, 'board_name': (body['board_name'] ?? '').toString(), 'stats_text': (body['stats_text'] ?? '').toString(), 'latest_chapter': ''}
      ];
      wid = await db.insert('competitor_watchlist', {
        'book_key': bkey,
        'platform': plat,
        'book_id': bid,
        'book_url': (body['book_url'] ?? '').toString(),
        'title': title,
        'author': (body['author'] ?? '').toString(),
        'category': (body['category'] ?? '').toString(),
        'cover_url': (body['cover_url'] ?? '').toString(),
        'board_name': (body['board_name'] ?? '').toString(),
        'initial_rank': rankNum,
        'best_rank': rankNum,
        'latest_rank': rankNum,
        'latest_stats': (body['stats_text'] ?? '').toString(),
        'latest_chapter': '',
        'alert_level': 'normal',
        'alert_message': '',
        'notes': (body['notes'] ?? '').toString(),
        'history_json': jsonEncode(initHist),
        'created_at': now,
        'updated_at': now,
      });
    }
    final all = await listWatchlist();
    return all.firstWhere((e) => e['id'] == wid);
  }

  Future<bool> removeWatch(int id) async {
    final db = await readyDb();
    final rows = await db.query('competitor_watchlist', columns: ['book_key'], where: 'id = ?', whereArgs: [id], limit: 1);
    final deleted = (await db.delete('competitor_watchlist', where: 'id = ?', whereArgs: [id])) > 0;
    if (deleted && rows.isNotEmpty) {
      final bkey = (rows.first['book_key'] ?? '').toString().trim();
      if (bkey.isNotEmpty) {
        await _db.recordSyncTombstone('competitor_watch', bkey);
      }
    }
    return deleted;
  }

  Future<Map<String, dynamic>> refreshWatchlist() async {
    final db = await readyDb();
    final watched = await listWatchlist();
    final now = _nowIso();
    int alerts = 0;
    for (final w in watched) {
      final plat = (w['platform'] ?? 'fanqie').toString();
      final bid = (w['book_id'] ?? '').toString();
      final title = (w['title'] ?? '').toString();
      final targetBoard = (w['board_name'] ?? '').toString();
      List<Map<String, Object?>> hit = [];
      if (targetBoard.isNotEmpty) {
        final bRows = await db.query(
          'rank_lists',
          columns: ['id'],
          where: 'platform = ? AND source_name = ?',
          whereArgs: [plat, targetBoard],
          orderBy: 'id DESC',
          limit: 1,
        );
        if (bRows.isNotEmpty) {
          final lid = (bRows.first['id'] as num).toInt();
          hit = await db.query(
            'rank_items',
            where: bid.isNotEmpty ? 'list_id = ? AND book_id = ?' : 'list_id = ? AND title = ?',
            whereArgs: [lid, bid.isNotEmpty ? bid : title],
            orderBy: 'rank_num ASC',
            limit: 1,
          );
        }
      }
      final prevRank = (w['latest_rank'] as num?)?.toInt() ?? 0;
      final newRank = hit.isNotEmpty ? ((hit.first['rank_num'] as num?)?.toInt() ?? prevRank) : prevRank;
      var bestRank = (w['best_rank'] as num?)?.toInt() ?? 0;
      if (newRank > 0 && (bestRank == 0 || newRank < bestRank)) bestRank = newRank;
      var alertLevel = 'normal';
      var alertMsg = '';
      if (prevRank > 0 && newRank > 0 && (prevRank - newRank) >= 3) {
        alertLevel = 'surge';
        alertMsg = '冲榜异动：跃升 +${prevRank - newRank} 名（#$prevRank → #$newRank）';
        alerts++;
      } else if (newRank > 0 && newRank <= 5 && (prevRank == 0 || prevRank > 5)) {
        alertLevel = 'surge';
        alertMsg = '杀入头部 Top 5（当前 #$newRank）';
        alerts++;
      }
      final hist = List<dynamic>.from((w['history'] as List?) ?? []);
      if (hist.isEmpty || (hist.last as Map)['rank'] != newRank) {
        hist.add({'recorded_at': now, 'rank': newRank, 'board_name': targetBoard, 'stats_text': w['latest_stats'] ?? '', 'latest_chapter': w['latest_chapter'] ?? ''});
      }
      await db.update(
        'competitor_watchlist',
        {
          'best_rank': bestRank,
          'latest_rank': newRank,
          'alert_level': alertLevel,
          'alert_message': alertMsg,
          'history_json': jsonEncode(hist.length > 40 ? hist.sublist(hist.length - 40) : hist),
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [w['id']],
      );
    }
    return {'ok': true, 'updated': watched.length, 'alerts_count': alerts, 'items': await listWatchlist()};
  }

  Future<List<Map<String, dynamic>>> listDailyBriefings({int limit = 14}) async {
    final db = await readyDb();
    final rows = await db.query('daily_market_briefings', orderBy: 'brief_date DESC', limit: limit.clamp(1, 60));
    return rows.map((r) {
      Map<String, dynamic> sum = {};
      try {
        final dec = jsonDecode((r['summary_json'] ?? '{}').toString());
        if (dec is Map) sum = Map<String, dynamic>.from(dec);
      } catch (_) {}
      final m = Map<String, dynamic>.from(r);
      m.remove('summary_json');
      m['summary'] = sum;
      return m;
    }).toList();
  }

  Future<Map<String, dynamic>> generateDailyBriefing({bool useLlm = false, bool forceRefresh = false}) async {
    final db = await readyDb();
    final today = DateTime.now().toIso8601String().substring(0, 10);
    if (!forceRefresh && !useLlm) {
      final ex = await db.query('daily_market_briefings', where: 'brief_date = ?', whereArgs: [today], limit: 1);
      if (ex.isNotEmpty) {
        return (await listDailyBriefings(limit: 1)).first;
      }
    }
    final intel = await computeMarketIntelligence(platform: 'all', limit: 20);
    final summary = intel['summary'] as Map<String, dynamic>;
    final movers = (intel['rising_movers'] as List).cast<Map<String, dynamic>>();
    final arbs = (intel['arbitrage_opportunities'] as List).cast<Map<String, dynamic>>();
    final blues = (intel['blue_ocean_opportunities'] as List).cast<Map<String, dynamic>>();
    final watched = await listWatchlist();
    final watchAlerts = watched.where((w) => w['alert_level'] != 'normal').toList();

    final md = StringBuffer()
      ..writeln('# 网文主编晨报 · $today')
      ..writeln('> 大盘基线：追踪 **${summary['tracked_boards']}** 榜 / **${summary['unique_books']}** 本去重在榜书 / **${summary['drought_topics_count']}** 个书荒话题 / **${summary['consensus_count']}** 本多榜共识书。')
      ..writeln()
      ..writeln('## 1. 高饥渴蓝海机会 Top 5');
    if (blues.isEmpty) {
      md.writeln('- 暂无书荒采集样本，点击「立即巡检核心榜」自动采集。');
    } else {
      for (int i = 0; i < blues.length && i < 5; i++) {
        final b = blues[i];
        md.writeln('${i + 1}. **${b['title']}** — ${b['signal_label']} · 机会指数 ${b['gap_score']}（供给 ${b['supply_count']} 本）');
      }
    }
    md
      ..writeln()
      ..writeln('## 2. 冲榜黑马与新上榜 Top 5');
    if (movers.isEmpty) {
      md.writeln('- 需同一榜单累计 ≥2 次巡检快照后自动对比黑马跃升。');
    } else {
      for (int i = 0; i < movers.length && i < 5; i++) {
        final m = movers[i];
        md.writeln('${i + 1}. **《${m['title']}》**（${m['board_name']} · #${m['current_rank']}）');
      }
    }
    md
      ..writeln()
      ..writeln('## 3. 跨平台套利雷达 Top 3');
    if (arbs.isEmpty) {
      md.writeln('- 同时扫齐起点与番茄榜单后自动计算跨平台套利缺口。');
    } else {
      for (int i = 0; i < arbs.length && i < 3; i++) {
        final a = arbs[i];
        md.writeln('${i + 1}. **#${a['trope']}**（${a['direction_label']} · 指数 ${a['arbitrage_score']}）— ${a['pitch_hint']}');
      }
    }
    md
      ..writeln()
      ..writeln('## 4. 竞品监控池异动');
    if (watchAlerts.isEmpty) {
      md.writeln('- 当前监控池 ${watched.length} 本，暂无异常飙升预警。');
    } else {
      for (final w in watchAlerts.take(5)) {
        md.writeln('- **《${w['title']}》**：${w['alert_message']}');
      }
    }

    var reportMd = md.toString();
    var mode = 'deterministic';
    if (useLlm) {
      final settings = await _db.getSettings();
      final aiNote = await _llm.chatCompletion(
        settings,
        [
          {'role': 'system', 'content': '你是起点与番茄双平台资深网文总编，直接给出犀利可执行的内参策略。'},
          {'role': 'user', 'content': '请基于以下今日数据晨报追加一段 `## 5. 主编今日策略内参（AI 研判）`，给出 1 个建议切入题材、1 个避坑红海和 1 条连载节奏调优建议：\n\n$reportMd'},
        ],
        tier: 'architect',
        temperature: 0.45,
        scene: 'trends.morning_briefing',
        sceneDetail: today,
      );
      if (aiNote.trim().isNotEmpty) {
        reportMd = '$reportMd\n\n---\n\n${aiNote.trim()}';
        mode = 'llm_enhanced';
      }
    }

    final now = _nowIso();
    await db.insert(
      'daily_market_briefings',
      {
        'brief_date': today,
        'title': '网文主编晨报 · $today',
        'summary_json': jsonEncode(summary),
        'report_md': reportMd,
        'mode': mode,
        'created_at': now,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    return (await listDailyBriefings(limit: 1)).first;
  }

  Future<Map<String, dynamic>> scoreDraftAgainstMarket({
    required String title,
    String synopsis = '',
    String openingText = '',
    String platform = 'fanqie',
    String genre = '',
    bool useLlm = false,
  }) async {
    final t = title.trim();
    final s = synopsis.trim();
    final o = openingText.trim();
    if (t.isEmpty && s.isEmpty && o.isEmpty) {
      throw Exception('请至少填写拟定书名、简介或开篇草稿中的一项');
    }
    final intel = await computeMarketIntelligence(platform: platform, limit: 30);
    final hitTropes = _marketExtractTropes('$t $genre $s $o');
    final hasColon = t.contains('：') || t.contains(':') || t.contains('，') || t.contains('！');
    final hasNum = RegExp(r'[0-9一二三四五六七八九十百千万亿]+').hasMatch(t);
    final titleScore = t.isEmpty ? 0 : (45 + (hasColon ? 20 : 8) + (hasNum ? 15 : 5) + (hitTropes.length * 8)).clamp(20, 98);
    final demandScore = (42 + hitTropes.length * 12).clamp(30, 98);
    final diffScore = 82;
    final triggeredPoisons = <Map<String, String>>[];
    final auditBlob = '$s\n$o';
    for (final pr in MobileIntelLogService._poisonRules) {
      final kws = (pr['anti_keywords'] as List).cast<String>();
      final bad = kws.where((k) => auditBlob.contains(k)).toList();
      if (bad.isNotEmpty) {
        triggeredPoisons.add({
          'rule': pr['label'].toString(),
          'hits': bad.join('、'),
          'advice': pr['rule'].toString(),
        });
      }
    }
    final hookScore = (72 - triggeredPoisons.length * 12).clamp(25, 95);
    final totalScore = ((titleScore + demandScore + diffScore + hookScore) / 4).round();
    final suggestions = <String>[
      if (platform == 'fanqie' && t.isNotEmpty && !hasColon) '番茄书名建议使用「核心设定：开局反差/数字收益」双段式提高点击率。',
      if (triggeredPoisons.isNotEmpty) '检测到 ${triggeredPoisons.length} 处读者毒点风险，建议提前修改。',
      if (hitTropes.isEmpty) '当前卖点词较含蓄，建议前置 1-2 个高频题材/金手指钩子。',
      if (triggeredPoisons.isEmpty && hitTropes.isNotEmpty) '卖点契合度与避坑表现良好，可重点打磨第 1 章结尾断章钩子。',
    ];
    var aiReviewMd = '';
    if (useLlm) {
      final settings = await _db.getSettings();
      aiReviewMd = await _llm.chatCompletion(
        settings,
        [
          {'role': 'system', 'content': '你是起点与番茄双平台资深签约主编，擅长商业书名与简介改写。'},
          {'role': 'user', 'content': '请对标${platform == 'qidian' ? '起点' : '番茄'}诊断以下草稿并给出 3 个改写书名 + 1 版 180 字高转化简介：\n书名：$t\n题材：$genre\n简介：$s\n开篇：${o.length > 1200 ? o.substring(0, 1200) : o}'},
        ],
        tier: 'architect',
        temperature: 0.5,
        scene: 'trends.draft_benchmark',
        sceneDetail: platform,
      );
    }
    return {
      'ok': true,
      'platform': platform,
      'total_score': totalScore,
      'dimensions': {
        'title_hook': titleScore,
        'market_demand': demandScore,
        'differentiation': diffScore,
        'pacing_and_hook': hookScore,
      },
      'hit_tropes': hitTropes,
      'drought_matched_tropes': hitTropes.take(3).toList(),
      'similar_books': <Map<String, dynamic>>[],
      'triggered_poisons': triggeredPoisons,
      'opening_metrics': <String, dynamic>{},
      'suggestions': suggestions,
      'ai_review_md': aiReviewMd,
      'benchmark_sample_size': (intel['summary'] as Map)['unique_books'] ?? 0,
    };
  }
}
