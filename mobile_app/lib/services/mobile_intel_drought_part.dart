part of 'mobile_intel_log_service.dart';

// =========================================================================
// 3. FANQIE BOOK DROUGHT SQUARE (番茄书荒广场)
// =========================================================================

String _droughtCleanDesc(Object? raw) {
  final s = (raw ?? '').toString().trim();
  if (s.isEmpty) return '';
  if (s.startsWith('{') || s.contains('topic_content') || s.contains('<div') || s.contains('<p>')) {
    final m = RegExp(r'''\\?["']data\\?["']\s*:\s*\\?["']([\s\S]*?)\\?["']\s*(?:,|})''').firstMatch(s);
    final htmlPart = m != null ? m.group(1)! : s;
    final stripped = htmlPart
        .replaceAll(r'\n', ' ')
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll(RegExp(r'&nbsp;', caseSensitive: false), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (stripped.isNotEmpty && !stripped.startsWith('{') && !stripped.contains("'topic_title'")) {
      return stripped.length > 400 ? stripped.substring(0, 400) : stripped;
    }
    return '';
  }
  return s.length > 400 ? s.substring(0, 400) : s;
}

int _droughtParseCnInt(Object? raw) {
  if (raw is num) return raw.toInt();
  final s = (raw ?? '').toString().replaceAll(',', '').trim();
  if (s.isEmpty) return 0;
  final m = RegExp(r'(\d+(?:\.\d+)?)\s*([万亿])?').firstMatch(s);
  if (m == null) return 0;
  final v = double.tryParse(m.group(1) ?? '') ?? 0;
  final unit = m.group(2) ?? '';
  if (unit == '亿') return (v * 100000000).round();
  if (unit == '万') return (v * 10000).round();
  return v.round();
}

int _droughtParseTsInt(Object? raw) {
  if (raw == null || raw is bool) return 0;
  if (raw is num) {
    final n = raw.toInt();
    return n > 1000000000000 ? n ~/ 1000 : (n >= 1000000000 ? n : 0);
  }
  final s = raw.toString().trim();
  if (s.isEmpty) return 0;
  final n = num.tryParse(s);
  if (n != null) {
    final iv = n.toInt();
    return iv > 1000000000000 ? iv ~/ 1000 : (iv >= 1000000000 ? iv : 0);
  }
  final dt = DateTime.tryParse(s);
  return dt != null ? dt.millisecondsSinceEpoch ~/ 1000 : 0;
}

String _droughtNormalizeGender(Object? rawText, Object? rawCode) {
  final txt = (rawText ?? '').toString().trim();
  if (txt.contains('男')) return '男频';
  if (txt.contains('女')) return '女频';
  if (txt == '通用' || txt == '综合' || txt == '全部') return '通用';
  final code = rawCode == null ? '' : rawCode.toString().trim();
  if (code == '1') return '男频';
  if (code == '0' && txt.isNotEmpty) return '女频';
  return '';
}

Map<String, dynamic>? _droughtExtractTopic(Map rawMap) {
  final merged = <String, dynamic>{};
  for (final e in rawMap.entries) {
    merged[e.key.toString()] = e.value;
  }

  void mergeSub(Object? sub) {
    dynamic v = sub;
    if (v is String && (v.trimLeft().startsWith('{') || v.trimLeft().startsWith('['))) {
      try {
        v = jsonDecode(v);
      } catch (_) {}
    }
    if (v is List && v.isNotEmpty && v.first is Map) {
      v = v.first;
    }
    if (v is Map) {
      for (final e in v.entries) {
        final k = e.key.toString();
        final existing = merged[k];
        if (!merged.containsKey(k) || existing == null || existing == '' || existing == 0) {
          merged[k] = e.value;
        }
      }
    }
  }

  for (final subK in const [
    'topic_data',
    'topic_desc',
    'topicDesc',
    'topic_info',
    'topic',
    'forum_data',
    'forum_info',
    'forum_topic',
    'post_data',
    'cell_item',
    'cell_info',
    'item_info',
    'detail',
    'raw_data',
    'extra_data',
    'extra',
    'extra_info',
    'stat',
    'stats',
    'counter',
    'display_info',
  ]) {
    if (rawMap.containsKey(subK)) mergeSub(rawMap[subK]);
  }
  if (merged.containsKey('review_feature')) {
    mergeSub(merged['review_feature']);
  }

  String pickStr(List<String> keys) {
    for (final k in keys) {
      final v = merged[k];
      if (v is String) {
        final s = v.trim();
        if (s.isNotEmpty && !s.startsWith('http://') && !s.startsWith('https://') && !s.startsWith('dragon')) {
          return s;
        }
      }
    }
    return '';
  }

  final tid = (merged['topic_id'] ?? merged['topicId'] ?? merged['forum_id'] ?? '').toString().trim();
  final title = pickStr(const ['topic_title', 'topic_name', 'topicTitle', 'title', 'name', 'forum_name']);
  if (title.length < 2 || title.length > 120) return null;

  final cardTips = (merged['card_tips'] ?? '').toString();
  final hasSignal = tid.isNotEmpty ||
      merged.containsKey('topic_title') ||
      merged.containsKey('comment_count') ||
      merged.containsKey('post_count') ||
      merged.containsKey('read_book_count') ||
      merged.containsKey('saved_count') ||
      cardTips.contains('书荒') ||
      cardTips.contains('帖子');
  if (!hasSignal) return null;

  final effId = (tid.isNotEmpty && tid != '0') ? tid : 'hash_${title.hashCode.abs()}';

  String desc = '';
  for (final dk in const ['pure_content', 'topic_content', 'description', 'desc', 'content', 'sub_title', 'skeleton']) {
    final cand = _droughtCleanDesc(merged[dk]);
    if (cand.isNotEmpty && cand != title) {
      desc = cand;
      break;
    }
  }

  int postCnt = 0;
  for (final pk in const ['post_count', 'post_cnt', 'comment_count', 'discuss_count', 'reply_count', 'article_count', 'book_count']) {
    final v = _droughtParseCnInt(merged[pk]);
    if (v > 0) {
      postCnt = v;
      break;
    }
  }
  if (postCnt == 0 && cardTips.isNotEmpty) {
    final mp = RegExp(r'(\d+(?:\.\d+)?\s*[万亿]?)\s*(?:个|篇|条)?帖子').firstMatch(cardTips);
    if (mp != null) postCnt = _droughtParseCnInt(mp.group(1));
  }

  int savedCnt = 0;
  for (final sk in const [
    'read_book_count',
    'save_count',
    'saved_count',
    'save_book_drought_cnt',
    'save_book_drought_count',
    'help_count',
    'rescue_count',
    'participate_count',
  ]) {
    final v = _droughtParseCnInt(merged[sk]);
    if (v > 0) {
      savedCnt = v;
      break;
    }
  }
  if (savedCnt == 0 && cardTips.isNotEmpty) {
    final ms = RegExp(r'拯救了?\s*(\d+(?:\.\d+)?\s*[万亿]?)').firstMatch(cardTips);
    if (ms != null) savedCnt = _droughtParseCnInt(ms.group(1));
  }

  double heat = 0.0;
  for (final hk in const ['heat', 'heat_score', 'hot_score', 'hot_value', 'visit_count', 'show_pv']) {
    final v = _droughtParseCnInt(merged[hk]);
    if (v > 0) {
      heat = v.toDouble();
      break;
    }
  }
  if (heat <= 0) {
    heat = (savedCnt + postCnt * 15).toDouble();
  }

  final extra = <String, dynamic>{};
  final salvation7d = _droughtParseCnInt(merged['salvation_count_7d']);
  final pv1d = _droughtParseCnInt(merged['show_pv_1d']);
  final pv2d = _droughtParseCnInt(merged['show_pv_2d']);
  final pv7d = _droughtParseCnInt(merged['show_pv_7d']);
  final pv14d = _droughtParseCnInt(merged['show_pv_14d']);
  final withBookCnt = _droughtParseCnInt(merged['with_book_count']);
  if (salvation7d > 0) extra['salvation_count_7d'] = salvation7d;
  if (pv1d > 0) extra['show_pv_1d'] = pv1d;
  if (pv2d > 0) extra['show_pv_2d'] = pv2d;
  if (pv7d > 0) extra['show_pv_7d'] = pv7d;
  if (pv14d > 0) extra['show_pv_14d'] = pv14d;
  if (pv1d > 0 && pv7d > 0) {
    extra['pv_daily_accel'] = double.parse((pv1d / (pv7d / 7.0 < 1 ? 1.0 : pv7d / 7.0)).toStringAsFixed(2));
  }
  if (pv7d > 0 && pv14d > pv7d) {
    extra['pv_week_wow_ratio'] = double.parse((pv7d / (pv14d - pv7d)).toStringAsFixed(2));
  }
  if (withBookCnt > 0) {
    extra['with_book_count'] = withBookCnt;
    if (postCnt > 0) {
      final r = (withBookCnt * 100.0 / postCnt).clamp(0.0, 100.0);
      extra['with_book_ratio_pct'] = double.parse(r.toStringAsFixed(1));
    }
  }
  final tGender = _droughtNormalizeGender(merged['topic_gender'], merged['gender']);
  if (tGender.isNotEmpty) extra['topic_gender'] = tGender;

  final rawRet = merged['retain_1day_rate_for_supress_unlimited_booklist'] ?? merged['retain_1day_rate'];
  if (rawRet != null && rawRet.toString().trim().isNotEmpty) {
    final rv = double.tryParse(rawRet.toString().trim());
    if (rv != null && rv > 0) {
      extra['retain_1day_pct'] = double.parse((rv <= 1.0 ? rv * 100.0 : rv).toStringAsFixed(2));
    }
  }
  if (merged['hot_book_ids'] is List) {
    final hids = (merged['hot_book_ids'] as List)
        .map((e) => e.toString().trim())
        .where((s) => s.isNotEmpty && s != '0')
        .take(10)
        .toList();
    if (hids.isNotEmpty) extra['hot_book_ids'] = hids;
  }
  if (merged['server_topic_tags'] is List) {
    final stags = <String>[];
    for (final st in (merged['server_topic_tags'] as List).take(8)) {
      final tn = (st is Map ? (st['tag_name'] ?? st['name'] ?? st['title'] ?? st['text'] ?? '') : st).toString().trim();
      if (tn.isNotEmpty && tn.length <= 20 && !RegExp(r'^#?\d+$').hasMatch(tn) && !stags.contains(tn)) {
        stags.add(tn);
      }
    }
    if (stags.isNotEmpty) extra['server_topic_tags'] = stags;
  }
  final sampleBooks = <String>[];
  for (final bk in const ['book_list', 'books', 'book_data', 'recommend_books']) {
    if (merged[bk] is List) {
      for (final b in (merged[bk] as List).take(5)) {
        if (b is Map) {
          final bn = (b['book_name'] ?? b['bookName'] ?? b['title'] ?? '').toString().trim();
          if (bn.isNotEmpty && bn != title && !sampleBooks.contains(bn)) sampleBooks.add(bn);
        }
      }
    }
  }
  if (sampleBooks.isNotEmpty) extra['sample_books'] = sampleBooks;
  final cov = (merged['topic_cover'] ?? merged['cover_url'] ?? merged['picture'] ?? '').toString().trim();
  if (cov.startsWith('http://') || cov.startsWith('https://')) extra['topic_cover'] = cov;

  final cTs = _droughtParseTsInt(merged['create_time']);
  if (cTs > 0) extra['create_time'] = cTs;
  final rTs = _droughtParseTsInt(merged['newest_reply_time'] ?? merged['last_add_comment_time']);
  if (rTs > 0) extra['newest_reply_time'] = rTs;
  if (['1', 'true', 'True'].contains((merged['high_single_intent'] ?? '').toString().trim())) {
    extra['high_single_intent'] = true;
  }
  if (['1', 'true', 'True'].contains((merged['is_low_info_v2'] ?? '').toString().trim()) ||
      ['1', 'true', 'True'].contains((merged['no_intention'] ?? '').toString().trim())) {
    extra['is_low_info'] = true;
  }

  final rawUrl = (merged['share_url'] ?? merged['topic_url'] ?? merged['h5_url'] ?? '').toString().trim();
  final topicUrl = rawUrl.startsWith('http')
      ? rawUrl
      : 'https://reading.snssdk.com/wap/topic-share.html?topic_id=$effId&book_id=11111&offset=0&count=10&sort=smart_hot&service_id=6&session_id=0&aid=1967';

  return {
    'topic_id': effId,
    'title': title,
    'description': desc,
    'post_count': postCnt,
    'post_count_text': postCnt > 0 ? MobileIntelLogService._fmtCnNum(postCnt, suffix: '篇') : '0篇',
    'saved_count': savedCnt,
    'saved_count_text': savedCnt > 0 ? MobileIntelLogService._fmtCnNum(savedCnt, suffix: '人') : '0人',
    'heat_score': heat,
    'heat_text': MobileIntelLogService._fmtCnNum(heat.round()),
    'topic_url': topicUrl,
    'extra_metrics_json': jsonEncode(extra),
  };
}

List<Map<String, dynamic>> _parseDroughtSquareJsonImpl(String body) {
  if (!body.trimLeft().startsWith('{')) return [];
  final dynamic payload;
  try {
    payload = jsonDecode(body);
  } catch (_) {
    return [];
  }
  final outMap = <String, Map<String, dynamic>>{};

  void addCandidate(Map raw) {
    final parsed = _droughtExtractTopic(raw);
    if (parsed == null) return;
    final tid = parsed['topic_id'].toString();
    final prev = outMap[tid];
    if (prev == null) {
      outMap[tid] = parsed;
    } else {
      if ((parsed['saved_count'] as int) > (prev['saved_count'] as int)) {
        prev['saved_count'] = parsed['saved_count'];
        prev['saved_count_text'] = parsed['saved_count_text'];
      }
      if ((parsed['post_count'] as int) > (prev['post_count'] as int)) {
        prev['post_count'] = parsed['post_count'];
        prev['post_count_text'] = parsed['post_count_text'];
      }
      if ((parsed['description'] as String).length > (prev['description'] as String).length) {
        prev['description'] = parsed['description'];
      }
    }
  }

  // 1. Primary path: live Fanqie `data.cell_view.topic_data` & `data.cell_view.cell_data`
  if (payload is Map) {
    final data = payload['data'];
    if (data is Map) {
      final cv = data['cell_view'] is Map ? data['cell_view'] as Map : data;
      for (final listKey in const ['topic_data', 'cell_data', 'topics', 'list']) {
        final arr = cv[listKey];
        if (arr is List) {
          for (final item in arr) {
            if (item is Map) addCandidate(item);
          }
        }
      }
    }
  }

  // 2. Recursive fallback if primary arrays were empty
  if (outMap.isEmpty) {
    final stack = <dynamic>[payload];
    int visited = 0;
    while (stack.isNotEmpty && visited < 4000) {
      final cur = stack.removeLast();
      visited++;
      if (cur is List) {
        for (final el in cur.reversed) {
          if (el is Map || el is List) stack.add(el);
        }
        continue;
      }
      if (cur is! Map) continue;
      if (cur.containsKey('topic_desc') || cur.containsKey('topic_title') || cur.containsKey('topic_id')) {
        addCandidate(cur);
      }
      for (final v in cur.values) {
        if (v is Map || v is List) {
          stack.add(v);
        } else if (v is String && v.trimLeft().startsWith('{') && v.length > 20 && v.length < 40000) {
          try {
            final nested = jsonDecode(v);
            if (nested is Map || nested is List) stack.add(nested);
          } catch (_) {}
        }
      }
    }
  }
  return outMap.values.toList();
}


extension MobileIntelDroughtExtension on MobileIntelLogService {
  Future<Map<String, dynamic>> fetchAndRecordDroughtSquare({String? sourceUrl}) async {
    final db = await readyDb();
    final savedUrl = await _db.getSettingValue('drought_source_url');
    final targetUrl = (sourceUrl ?? '').trim().isNotEmpty
        ? sourceUrl!.trim()
        : ((savedUrl ?? '').trim().isNotEmpty ? savedUrl!.trim() : MobileIntelLogService.fqDroughtDefaultUrl);
    final now = _nowIso();
    _totalDroughtPolls++;
    final client = http.Client();
    try {
      Future<http.Response> getOnce(String u) => client.get(
            Uri.parse(u),
            headers: const {'User-Agent': 'Mozilla/5.0', 'Accept': 'application/json, text/plain, */*'},
          ).timeout(const Duration(seconds: 12));

      var resp = await getOnce(targetUrl);
      var body = utf8.decode(resp.bodyBytes, allowMalformed: true);
      if (resp.statusCode != 200 || body.trim().isEmpty) {
        throw Exception('书荒接口返回 HTTP ${resp.statusCode}');
      }
      var topics = _parseDroughtSquareJsonImpl(body);
      if (topics.isEmpty && !targetUrl.contains('change_type=')) {
        final retryUrl = targetUrl.contains('?') ? '$targetUrl&change_type=1' : '$targetUrl?change_type=1';
        try {
          final r2 = await getOnce(retryUrl);
          if (r2.statusCode == 200 && r2.bodyBytes.isNotEmpty) {
            final b2 = utf8.decode(r2.bodyBytes, allowMalformed: true);
            final t2 = _parseDroughtSquareJsonImpl(b2);
            if (t2.isNotEmpty) {
              resp = r2;
              body = b2;
              topics = t2;
            }
          }
        } catch (_) {}
      }
      if (topics.isEmpty) {
        await recordLog(
          '移动端书荒广场解析出 0 条话题（HTTP ${resp.statusCode}）',
          level: 'PARSE',
          category: 'parse_error',
          source: 'MobileIntelLogService.fetchAndRecordDroughtSquare',
          detail: body.length > 2000 ? body.substring(0, 2000) : body,
          context: {'source_url': targetUrl},
        );
      }
      int newCnt = 0;
      int updCnt = 0;
      for (final t in topics) {
        final tid = t['topic_id'].toString();
        final ex = await db.query('fanqie_drought_topics', where: 'topic_id = ?', whereArgs: [tid], limit: 1);
        if (ex.isEmpty) {
          newCnt++;
          await db.insert('fanqie_drought_topics', {
            ...t,
            'seen_count': 1,
            'post_delta': 0,
            'saved_delta': 0,
            'first_seen_at': now,
            'last_seen_at': now,
          });
        } else {
          updCnt++;
          final prev = ex.first;
          final prevPost = (prev['post_count'] as num?)?.toInt() ?? 0;
          final prevSaved = (prev['saved_count'] as num?)?.toInt() ?? 0;
          final newPost = (t['post_count'] as num?)?.toInt() ?? 0;
          final newSaved = (t['saved_count'] as num?)?.toInt() ?? 0;
          final newExtra = (t['extra_metrics_json'] ?? '{}').toString();
          await db.update(
            'fanqie_drought_topics',
            {
              'title': t['title'],
              'description': (t['description'] as String).isNotEmpty ? t['description'] : prev['description'],
              'post_count': newPost > prevPost ? newPost : prevPost,
              'post_count_text': (t['post_count_text'] as String).isNotEmpty ? t['post_count_text'] : prev['post_count_text'],
              'saved_count': newSaved > prevSaved ? newSaved : prevSaved,
              'saved_count_text': (t['saved_count_text'] as String).isNotEmpty ? t['saved_count_text'] : prev['saved_count_text'],
              'heat_score': ((t['heat_score'] as num?)?.toDouble() ?? 0) > ((prev['heat_score'] as num?)?.toDouble() ?? 0)
                  ? t['heat_score']
                  : prev['heat_score'],
              'heat_text': (t['heat_text'] as String).isNotEmpty ? t['heat_text'] : prev['heat_text'],
              'extra_metrics_json': newExtra.length > 2 ? newExtra : (prev['extra_metrics_json'] ?? '{}'),
              'seen_count': ((prev['seen_count'] as num?)?.toInt() ?? 1) + 1,
              'post_delta': newPost > prevPost ? (newPost - prevPost) : ((prev['post_delta'] as num?)?.toInt() ?? 0),
              'saved_delta': newSaved > prevSaved ? (newSaved - prevSaved) : ((prev['saved_delta'] as num?)?.toInt() ?? 0),
              'last_seen_at': now,
            },
            where: 'topic_id = ?',
            whereArgs: [tid],
          );
        }
        // First+last plateau deduplication for history snapshots (zero bloat)
        final effPost = (t['post_count'] as num?)?.toInt() ?? 0;
        final effSaved = (t['saved_count'] as num?)?.toInt() ?? 0;
        final effHeat = ((t['heat_score'] as num?)?.toDouble() ?? 0.0).round();
        final lastTwo = await db.query(
          'fanqie_drought_topic_history',
          columns: ['id', 'post_count', 'saved_count', 'heat_score'],
          where: 'topic_id = ?',
          whereArgs: [tid],
          orderBy: 'id DESC',
          limit: 2,
        );
        final canRoll = lastTwo.length == 2 &&
            ((lastTwo[0]['post_count'] as num?)?.toInt() ?? 0) == effPost &&
            ((lastTwo[0]['saved_count'] as num?)?.toInt() ?? 0) == effSaved &&
            ((lastTwo[0]['heat_score'] as num?)?.toDouble() ?? 0.0).round() == effHeat &&
            ((lastTwo[1]['post_count'] as num?)?.toInt() ?? 0) == effPost &&
            ((lastTwo[1]['saved_count'] as num?)?.toInt() ?? 0) == effSaved &&
            ((lastTwo[1]['heat_score'] as num?)?.toDouble() ?? 0.0).round() == effHeat;
        if (canRoll) {
          await db.update(
            'fanqie_drought_topic_history',
            {'recorded_at': now},
            where: 'id = ?',
            whereArgs: [lastTwo[0]['id']],
          );
        } else {
          await db.insert('fanqie_drought_topic_history', {
            'topic_id': tid,
            'recorded_at': now,
            'post_count': effPost,
            'saved_count': effSaved,
            'heat_score': (t['heat_score'] as num?)?.toDouble() ?? 0.0,
            'seen_count': ex.isEmpty ? 1 : (((ex.first['seen_count'] as num?)?.toInt() ?? 1) + 1),
          });
        }
      }
      _lastDroughtFetchAt = now;
      _lastDroughtFetchOk = topics.isNotEmpty;
      _lastDroughtFetchCount = topics.length;
      _lastDroughtNewCount = newCnt;
      _lastDroughtUpdatedCount = updCnt;
      _lastDroughtError = topics.isEmpty ? '书荒接口未解析出话题数据' : '';
      return {
        'ok': topics.isNotEmpty,
        'fetched_at': now,
        'status_code': resp.statusCode,
        'fetched_count': topics.length,
        'new_count': newCnt,
        'updated_count': updCnt,
        if (topics.isEmpty) 'error': _lastDroughtError,
      };
    } catch (e) {
      _lastDroughtFetchAt = now;
      _lastDroughtFetchOk = false;
      _lastDroughtFetchCount = 0;
      _lastDroughtNewCount = 0;
      _lastDroughtUpdatedCount = 0;
      _lastDroughtError = e.toString().replaceFirst('Exception: ', '');
      await recordLog(
        '移动端书荒广场采集失败：$_lastDroughtError',
        level: 'WARNING',
        category: 'crawler',
        source: 'MobileIntelLogService.fetchAndRecordDroughtSquare',
      );
      return {'ok': false, 'fetched_at': now, 'fetched_count': 0, 'new_count': 0, 'updated_count': 0, 'error': _lastDroughtError};
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> listDroughtTopics({
    String sortBy = 'heat',
    String q = '',
    int limit = 150,
    String gender = 'all',
  }) async {
    await _loadDroughtConfigIfNeeded();
    final db = await readyDb();
    final sortNorm = sortBy.trim().toLowerCase();
    final genderNorm = gender.trim().toLowerCase();
    final orderSql = switch (sortNorm) {
      'saved' => 'saved_count DESC, heat_score DESC',
      'posts' => 'post_count DESC, heat_score DESC',
      'delta' || 'velocity' || 'rising' => '(saved_delta + post_delta * 15) DESC, heat_score DESC',
      'hunger' => 'CASE WHEN post_count > 0 THEN CAST(saved_count AS REAL) / post_count ELSE 0 END DESC, saved_count DESC',
      'seen' => 'seen_count DESC, heat_score DESC',
      'recent' => 'last_seen_at DESC',
      _ => 'heat_score DESC, saved_count DESC',
    };
    final where = q.trim().isEmpty ? null : '(title LIKE ? OR description LIKE ?)';
    final args = q.trim().isEmpty ? null : ['%${q.trim()}%', '%${q.trim()}%'];
    final cap = limit.clamp(1, 300);
    final fetchCap = (sortNorm == 'salvation_7d' || sortNorm == 'retain' || sortNorm == 'velocity' || genderNorm != 'all')
        ? (cap > 300 ? cap : 300)
        : cap;
    final rows = await db.query(
      'fanqie_drought_topics',
      where: where,
      whereArgs: args,
      orderBy: orderSql,
      limit: fetchCap,
    );
    final totalRes = await db.rawQuery('SELECT COUNT(*) AS c, COALESCE(SUM(post_count), 0) AS sp, COALESCE(SUM(saved_count), 0) AS ss FROM fanqie_drought_topics');
    final total = (totalRes.first['c'] as num?)?.toInt() ?? 0;
    final sumPosts = (totalRes.first['sp'] as num?)?.toInt() ?? 0;
    final sumSaved = (totalRes.first['ss'] as num?)?.toInt() ?? 0;
    final histRes = await db.rawQuery('SELECT COUNT(*) AS c FROM fanqie_drought_topic_history');
    final totalHist = (histRes.first['c'] as num?)?.toInt() ?? 0;

    final tids = rows.map((r) => r['topic_id'].toString()).toList();
    final sparkMap = <String, List<Map<String, dynamic>>>{for (final t in tids) t: []};
    if (tids.isNotEmpty) {
      final ph = List.filled(tids.length, '?').join(',');
      final hRows = await db.rawQuery(
        'SELECT topic_id, recorded_at, post_count, saved_count, heat_score FROM fanqie_drought_topic_history WHERE topic_id IN ($ph) ORDER BY id DESC LIMIT ?',
        [...tids, (tids.length * 24).clamp(24, 2400)],
      );
      for (final hr in hRows.reversed) {
        final bucket = sparkMap[hr['topic_id'].toString()];
        if (bucket != null && bucket.length < 24) {
          bucket.add({
            'recorded_at': hr['recorded_at'],
            'post_count': (hr['post_count'] as num?)?.toInt() ?? 0,
            'saved_count': (hr['saved_count'] as num?)?.toInt() ?? 0,
            'heat_score': (hr['heat_score'] as num?)?.toDouble() ?? 0.0,
          });
        }
      }
    }

    int maleCnt = 0;
    int femaleCnt = 0;
    final citedAgg = <String, Map<String, dynamic>>{};
    final topicsOut = <Map<String, dynamic>>[];

    for (final r in rows) {
      final tid = r['topic_id'].toString();
      var extra = <String, dynamic>{};
      final rawEm = (r['extra_metrics_json'] ?? '').toString().trim();
      if (rawEm.startsWith('{')) {
        try {
          final dec = jsonDecode(rawEm);
          if (dec is Map) extra = Map<String, dynamic>.from(dec);
        } catch (_) {}
      }
      final tGender = (extra['topic_gender'] ?? '').toString().trim();
      if (tGender == '男频') maleCnt++;
      if (tGender == '女频') femaleCnt++;

      final pCnt = (r['post_count'] as num?)?.toInt() ?? 0;
      final sCnt = (r['saved_count'] as num?)?.toInt() ?? 0;
      final hSc = (r['heat_score'] as num?)?.toDouble() ?? 0.0;
      if (extra['sample_books'] is List) {
        for (final sb in (extra['sample_books'] as List).take(5)) {
          final bn = sb.toString().trim();
          if (bn.length >= 2) {
            final ent = citedAgg.putIfAbsent(bn, () => {'title': bn, 'topic_count': 0, 'total_saved': 0});
            ent['topic_count'] = (ent['topic_count'] as int) + 1;
            ent['total_saved'] = (ent['total_saved'] as int) + sCnt;
          }
        }
      }

      if ((genderNorm == 'male' || genderNorm == '男' || genderNorm == '男频') && tGender != '男频') continue;
      if ((genderNorm == 'female' || genderNorm == '女' || genderNorm == '女频') && tGender != '女频') continue;

      final salvation7d = (extra['salvation_count_7d'] as num?)?.toInt() ?? 0;
      final pv1d = (extra['show_pv_1d'] as num?)?.toInt() ?? 0;
      final pv2d = (extra['show_pv_2d'] as num?)?.toInt() ?? 0;
      final pv7d = (extra['show_pv_7d'] as num?)?.toInt() ?? 0;
      final pv14d = (extra['show_pv_14d'] as num?)?.toInt() ?? 0;
      final pvWow = (extra['pv_week_wow_ratio'] as num?)?.toDouble() ?? 0.0;
      final pvAccel = (extra['pv_daily_accel'] as num?)?.toDouble() ?? 0.0;
      final retain1d = (extra['retain_1day_pct'] as num?)?.toDouble() ?? 0.0;
      final withBookCnt = (extra['with_book_count'] as num?)?.toInt() ?? 0;
      final withBookRatio = (extra['with_book_ratio_pct'] as num?)?.toDouble() ?? 0.0;
      final savePerPost = (pCnt > 0 && sCnt > 0) ? double.parse((sCnt / pCnt).toStringAsFixed(1)) : 0.0;

      String trendStage = 'steady';
      String trendLabel = '稳定长青';
      if (salvation7d >= 3000 || (pvWow >= 1.35 && pv7d >= 5000) || (pvAccel >= 1.5 && pv1d >= 2000)) {
        trendStage = 'exploding';
        trendLabel = '极速爆发';
      } else if (salvation7d >= 500 || (pvWow >= 1.12 && pv7d >= 2000)) {
        trendStage = 'rising';
        trendLabel = '持续升温';
      } else if (pvWow > 0 && pvWow <= 0.80) {
        trendStage = 'cooling';
        trendLabel = '热度趋缓';
      }

      topicsOut.add({
        'topic_id': tid,
        'title': r['title'] ?? '',
        'description': r['description'] ?? '',
        'post_count': pCnt,
        'post_count_text': r['post_count_text'] ?? '',
        'saved_count': sCnt,
        'saved_count_text': r['saved_count_text'] ?? '',
        'heat_score': hSc,
        'heat_text': r['heat_text'] ?? '',
        'topic_url': r['topic_url'] ?? '',
        'extra_metrics': extra,
        'seen_count': (r['seen_count'] as num?)?.toInt() ?? 1,
        'first_seen_at': r['first_seen_at'] ?? '',
        'last_seen_at': r['last_seen_at'] ?? '',
        'first_post_count': pCnt,
        'first_saved_count': sCnt,
        'post_delta': (r['post_delta'] as num?)?.toInt() ?? 0,
        'saved_delta': (r['saved_delta'] as num?)?.toInt() ?? 0,
        'save_per_post': savePerPost,
        'trend_stage': trendStage,
        'trend_label': trendLabel,
        'topic_gender': tGender,
        'salvation_count_7d': salvation7d,
        'show_pv_1d': pv1d,
        'show_pv_2d': pv2d,
        'show_pv_7d': pv7d,
        'show_pv_14d': pv14d,
        'pv_week_wow_ratio': pvWow,
        'pv_daily_accel': pvAccel,
        'retain_1day_pct': retain1d,
        'with_book_count': withBookCnt,
        'with_book_ratio_pct': withBookRatio,
        'hot_book_ids': (extra['hot_book_ids'] is List) ? extra['hot_book_ids'] : const <String>[],
        'server_topic_tags': (extra['server_topic_tags'] is List)
            ? (extra['server_topic_tags'] as List)
                .map((e) => e.toString().trim())
                .where((s) => s.isNotEmpty && !RegExp(r'^#?\d+$').hasMatch(s))
                .toList()
            : const <String>[],
        'recent_history': sparkMap[tid] ?? const <Map<String, dynamic>>[],
      });
    }

    if (sortNorm == 'salvation_7d' || sortNorm == 'velocity') {
      topicsOut.sort((a, b) {
        final d1 = (b['salvation_count_7d'] as int).compareTo(a['salvation_count_7d'] as int);
        if (d1 != 0) return d1;
        return (b['heat_score'] as double).compareTo(a['heat_score'] as double);
      });
    } else if (sortNorm == 'retain') {
      topicsOut.sort((a, b) {
        final d1 = (b['retain_1day_pct'] as double).compareTo(a['retain_1day_pct'] as double);
        if (d1 != 0) return d1;
        return (b['salvation_count_7d'] as int).compareTo(a['salvation_count_7d'] as int);
      });
    }
    final clipped = topicsOut.take(cap).toList();
    final topCited = citedAgg.values.toList()
      ..sort((a, b) {
        final c = (b['topic_count'] as int).compareTo(a['topic_count'] as int);
        return c != 0 ? c : (b['total_saved'] as int).compareTo(a['total_saved'] as int);
      });

    final savedUrl = await _db.getSettingValue('drought_source_url');
    return {
      'total': total,
      'topics': clipped,
      'summary': {
        'total_topics': total,
        'total_history_points': totalHist,
        'total_posts_sum': sumPosts,
        'total_saved_sum': sumSaved,
        'exploding_count': clipped.where((x) => x['trend_stage'] == 'exploding').length,
        'rising_count': clipped.where((x) => x['trend_stage'] == 'rising').length,
        'male_count': maleCnt,
        'female_count': femaleCnt,
        'top_cited_books': topCited.take(12).toList(),
      },
      'status': {
        'enabled': _droughtAutoEnabled,
        'interval_sec': _droughtIntervalSec,
        'source_url': (savedUrl ?? '').isNotEmpty ? savedUrl : MobileIntelLogService.fqDroughtDefaultUrl,
        'scheduler_active': _droughtTimer != null && _droughtTimer!.isActive,
        'poller_active': _droughtTimer != null && _droughtTimer!.isActive,
        'total_polls': _totalDroughtPolls,
        'last_fetch_at': _lastDroughtFetchAt,
        'last_fetch_ok': _lastDroughtFetchOk,
        'last_fetch_count': _lastDroughtFetchCount,
        'last_new_count': _lastDroughtNewCount,
        'last_updated_count': _lastDroughtUpdatedCount,
        'last_error': _lastDroughtError,
        'last_cloud_sync_at': '',
        'last_cloud_sync_status': '',
        'stored_topics_count': total,
      },
    };
  }

}
