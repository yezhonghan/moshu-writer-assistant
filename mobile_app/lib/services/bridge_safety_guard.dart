import 'dart:convert';
import '../models/app_models.dart';
import 'asset_structure_parser.dart';
import 'desktop_bridge_store.dart';
import 'local_db_service.dart';
import 'webnovel_engine.dart';

class BridgeLockedException implements Exception {
  final String message;
  BridgeLockedException(this.message);
  @override
  String toString() => message;
}

class BridgePostCheckException implements Exception {
  final String message;
  final List<Map<String, String>> issues;
  BridgePostCheckException(this.message, this.issues);
}

class BridgeNotFoundException implements Exception {
  final String message;
  BridgeNotFoundException(this.message);
  @override
  String toString() => message;
}

/// Zero-token offline parity layer for Safety Guard, Snapshots Restore,
/// Chapter Elements Analyzer, and Character Relationship Graph on the mobile bridge.
class BridgeSafetyGuard {
  BridgeSafetyGuard._();
  static final BridgeSafetyGuard instance = BridgeSafetyGuard._();

  final _db = LocalDbService.instance;
  final _store = DesktopBridgeStore.instance;

  static const List<String> assetFields = [
    'world_bible',
    'character_matrix',
    'total_outline',
    'volume_outlines',
    'style_fingerprint',
  ];

  static const Map<String, String> assetLabels = {
    'world_bible': '世界观设定集',
    'character_matrix': '人物卡与关系网',
    'total_outline': '天地双线总纲',
    'volume_outlines': '分卷故事卡与细纲',
    'style_fingerprint': '文风指纹与禁忌',
  };

  static const Map<String, List<String>> _downstreamAssets = {
    'world_bible': ['character_matrix', 'total_outline', 'volume_outlines'],
    'character_matrix': ['total_outline', 'volume_outlines'],
    'total_outline': ['volume_outlines'],
    'volume_outlines': [],
    'style_fingerprint': [],
  };

  static const List<String> _anchorKeywords = [
    '债期', '债务', '偿还', '欠债', '还债', '寿元', '寿命', '期限', '余额',
    '银两', '灵石', '金币', '铜板', '积分', '倒计时',
  ];

  static final _numUnitRx = RegExp(
    r'(\d+(?:\.\d+)?|[一二三四五六七八九十百千万两半]+)\s*(天|日|月|个月|年|两|枚|文|块|积分|灵石|金币|银两|岁|章)',
  );
  static final _volHeadingRx = RegExp(r'^#{1,3}\s*第\s*[\d一二三四五六七八九十百]+\s*卷', multiLine: true);
  static final _storyCardRx = RegExp(r'(故事卡|卷纲|分卷|阶段\s*\d+)', multiLine: true);

  List<String> parseLockedFields(String? raw) {
    try {
      final decoded = jsonDecode((raw == null || raw.isEmpty) ? '[]' : raw);
      if (decoded is List) {
        final out = <String>[];
        for (final item in decoded) {
          final k = item.toString().trim();
          if (assetFields.contains(k) && !out.contains(k)) out.add(k);
        }
        return out;
      }
    } catch (_) {}
    return [];
  }

  bool isFieldLocked(String? rawLockedJson, String fieldName) =>
      parseLockedFields(rawLockedJson).contains(fieldName.trim());

  Map<String, Map<String, String>> parseDirtyFields(String? raw) {
    try {
      final decoded = jsonDecode((raw == null || raw.isEmpty) ? '{}' : raw);
      if (decoded is Map) {
        final out = <String, Map<String, String>>{};
        decoded.forEach((k, v) {
          final key = k.toString();
          if (assetFields.contains(key) && v is Map) {
            out[key] = {
              'source': (v['source'] ?? '').toString(),
              'reason': (v['reason'] ?? '').toString(),
              'updated_at': (v['updated_at'] ?? '').toString(),
            };
          }
        });
        return out;
      }
    } catch (_) {}
    return {};
  }

  String? checkChapterLockReason(Chapter ch, List<String> modifyingFields) {
    final mod = modifyingFields.toSet();
    if (ch.isLocked != 0 && mod.intersection({'outline', 'content', 'title', 'chapter_num'}).isNotEmpty) {
      return '第${ch.chapterNum}章已定稿锁定，禁止覆盖或修改（请先解锁）';
    }
    if (ch.outlineLocked != 0 && mod.contains('outline')) {
      return '第${ch.chapterNum}章细纲已锁定，禁止覆盖或修改（请先解锁）';
    }
    if (ch.contentLocked != 0 && mod.intersection({'content', 'title'}).isNotEmpty) {
      return '第${ch.chapterNum}章正文已锁定，禁止覆盖或修改（请先解锁）';
    }
    return null;
  }

  String projectAssetValue(NovelProject p, String field) => switch (field) {
        'world_bible' => p.worldBible,
        'character_matrix' => p.characterMatrix,
        'total_outline' => p.totalOutline,
        'volume_outlines' => p.volumeOutlines,
        'style_fingerprint' => p.styleFingerprint,
        _ => '',
      };

  NovelProject withProjectAssetValue(NovelProject p, String field, String value, String now) => switch (field) {
        'world_bible' => p.copyWith(worldBible: value, updatedAt: now),
        'character_matrix' => p.copyWith(characterMatrix: value, updatedAt: now),
        'total_outline' => p.copyWith(totalOutline: value, updatedAt: now),
        'volume_outlines' => p.copyWith(volumeOutlines: value, updatedAt: now),
        'style_fingerprint' => p.copyWith(styleFingerprint: value, updatedAt: now),
        _ => p,
      };

  // ---------------- Layer 1: Locks ----------------

  Future<Map<String, dynamic>> setLock(
    int pid, {
    required String targetType,
    int targetId = 0,
    String field = '',
    required bool locked,
    String scope = 'all',
  }) async {
    final now = _store.nowIso();
    final db = await _store.readyDb();
    if (targetType == 'asset') {
      final clean = field.trim();
      if (!assetFields.contains(clean)) {
        throw ArgumentError('不支持锁定的资产字段: $clean');
      }
      final proj = await _db.getProject(pid);
      if (proj == null) throw BridgeNotFoundException('小说项目不存在');
      final locks = parseLockedFields(proj.lockedFieldsJson);
      if (locked && !locks.contains(clean)) {
        locks.add(clean);
      } else if (!locked) {
        locks.remove(clean);
      }
      final nextJson = jsonEncode(locks);
      await _db.updateProject(proj.copyWith(lockedFieldsJson: nextJson, updatedAt: now));
      return {'ok': true, 'target_type': 'asset', 'field': clean, 'locked': locked, 'locked_fields': locks};
    }

    if (targetType == 'chapter') {
      final rows = await db.query('chapters', where: 'id = ? AND project_id = ?', whereArgs: [targetId, pid], limit: 1);
      if (rows.isEmpty) throw BridgeNotFoundException('章节不存在');
      final val = locked ? 1 : 0;
      if (scope == 'outline') {
        await db.update('chapters', {'outline_locked': val, 'updated_at': now}, where: 'id = ? AND project_id = ?', whereArgs: [targetId, pid]);
      } else if (scope == 'content') {
        await db.update('chapters', {'content_locked': val, 'updated_at': now}, where: 'id = ? AND project_id = ?', whereArgs: [targetId, pid]);
      } else {
        await db.update(
          'chapters',
          {'is_locked': val, 'outline_locked': val, 'content_locked': val, 'updated_at': now},
          where: 'id = ? AND project_id = ?',
          whereArgs: [targetId, pid],
        );
      }
      final updated = (await db.query(
        'chapters',
        columns: ['id', 'chapter_num', 'title', 'is_locked', 'outline_locked', 'content_locked'],
        where: 'id = ?',
        whereArgs: [targetId],
      ))
          .firstOrNull;
      return {'ok': true, 'target_type': 'chapter', 'chapter': updated ?? const {}};
    }

    if (targetType == 'entity') {
      final rows = await db.query('entities', where: 'id = ? AND project_id = ?', whereArgs: [targetId, pid], limit: 1);
      if (rows.isEmpty) throw BridgeNotFoundException('实体不存在');
      await db.update('entities', {'is_locked': locked ? 1 : 0, 'updated_at': now}, where: 'id = ? AND project_id = ?', whereArgs: [targetId, pid]);
      final updated = (await db.query('entities', columns: ['id', 'name', 'is_locked'], where: 'id = ?', whereArgs: [targetId])).firstOrNull;
      return {'ok': true, 'target_type': 'entity', 'entity': updated ?? const {}};
    }

    throw ArgumentError('不支持的锁定类型: $targetType');
  }

  // ---------------- Layer 2 & 3: Impact Scan & POST Self-Check ----------------

  Future<List<String>> _extractScanTerms(
    int pid, {
    required String targetType,
    required String targetKey,
    required String sourceText,
    List<String> extraKeywords = const [],
  }) async {
    final db = await _store.readyDb();
    final terms = <String>[];
    final seen = <String>{};
    void addTerm(String t) {
      final c = t.trim();
      if (c.length >= 2 && seen.add(c)) terms.add(c);
    }

    for (final kw in extraKeywords) {
      addTerm(kw);
    }
    if (targetType == 'entity' && targetKey.isNotEmpty) {
      final eid = int.tryParse(targetKey);
      if (eid != null) {
        final er = (await db.query('entities', columns: ['name', 'aliases', 'trigger_keywords'], where: 'id = ? AND project_id = ?', whereArgs: [eid, pid], limit: 1)).firstOrNull;
        if (er != null) {
          addTerm((er['name'] ?? '').toString());
          for (final col in ['aliases', 'trigger_keywords']) {
            for (final part in (er[col] ?? '').toString().split(RegExp(r'[,，;；、\s]+'))) {
              addTerm(part);
            }
          }
        }
      } else {
        addTerm(targetKey);
      }
    }
    final entRows = await db.query(
      'entities',
      columns: ['name'],
      where: 'project_id = ? AND COALESCE(is_archived, 0) = 0',
      whereArgs: [pid],
      orderBy: 'length(name) DESC',
      limit: 40,
    );
    for (final r in entRows) {
      final nm = (r['name'] ?? '').toString().trim();
      if (nm.length >= 2 && (sourceText.isEmpty || sourceText.contains(nm))) {
        addTerm(nm);
      }
    }
    for (final kw in _anchorKeywords) {
      if (sourceText.contains(kw)) addTerm(kw);
    }
    return terms.take(24).toList();
  }

  String _snippet(String text, String term) {
    final idx = text.indexOf(term);
    if (idx < 0) return '';
    final s = (idx - 24).clamp(0, text.length);
    final e = (idx + term.length + 24).clamp(0, text.length);
    return text.substring(s, e).replaceAll('\n', ' ').trim();
  }

  Future<Map<String, dynamic>> scanImpact(
    int pid, {
    required String targetType,
    String targetKey = '',
    String newText = '',
    List<String> keywords = const [],
  }) async {
    final proj = await _db.getProject(pid);
    if (proj == null) throw BridgeNotFoundException('小说项目不存在');
    final db = await _store.readyDb();
    final chapters = await _db.listChapters(pid);

    String oldSource = '';
    if (targetType == 'asset' && assetFields.contains(targetKey)) {
      oldSource = projectAssetValue(proj, targetKey);
    } else if (targetType == 'chapter_outline') {
      final cid = int.tryParse(targetKey);
      if (cid != null) {
        oldSource = chapters.where((c) => c.id == cid).firstOrNull?.outline ?? '';
      }
    }
    final terms = await _extractScanTerms(
      pid,
      targetType: targetType,
      targetKey: targetKey,
      sourceText: '$oldSource\n$newText'.trim(),
      extraKeywords: keywords,
    );

    final lockedFields = parseLockedFields(proj.lockedFieldsJson).toSet();
    final affectedAssets = <Map<String, dynamic>>[];
    final affectedChapters = <Map<String, dynamic>>[];
    final affectedEntities = <Map<String, dynamic>>[];

    if (targetType == 'asset') {
      for (final df in (_downstreamAssets[targetKey] ?? const <String>[])) {
        final txt = projectAssetValue(proj, df);
        if (txt.trim().isEmpty) continue;
        final matched = terms.where(txt.contains).take(6).toList();
        if (matched.isNotEmpty || df == 'total_outline' || df == 'volume_outlines') {
          affectedAssets.add({
            'field': df,
            'label': assetLabels[df] ?? df,
            'is_locked': lockedFields.contains(df),
            'matched_terms': matched,
            'char_count': WebnovelEngine.countCleanChars(txt),
          });
        }
      }
    } else if (targetType == 'entity') {
      for (final df in const ['character_matrix', 'total_outline', 'volume_outlines']) {
        final txt = projectAssetValue(proj, df);
        final matched = terms.where(txt.contains).take(6).toList();
        if (matched.isNotEmpty) {
          affectedAssets.add({
            'field': df,
            'label': assetLabels[df] ?? df,
            'is_locked': lockedFields.contains(df),
            'matched_terms': matched,
            'char_count': WebnovelEngine.countCleanChars(txt),
          });
        }
      }
    }

    final srcCid = int.tryParse(targetKey);
    final sourceChNum = (targetType == 'chapter_outline' && srcCid != null)
        ? (chapters.where((c) => c.id == srcCid).firstOrNull?.chapterNum ?? 0)
        : 0;
    final broadAsset = targetType == 'asset' && const ['world_bible', 'total_outline', 'volume_outlines'].contains(targetKey);

    for (final ch in chapters) {
      if (targetType == 'chapter_outline') {
        if (sourceChNum > 0 && ch.chapterNum < sourceChNum) continue;
        if (ch.id == srcCid && ch.content.trim().isEmpty) continue;
      }
      final matched = terms.where((t) => ch.outline.contains(t) || ch.content.contains(t)).take(6).toList();
      final hitSameProse = targetType == 'chapter_outline' && ch.id == srcCid && ch.content.trim().isNotEmpty;
      if (matched.isNotEmpty || hitSameProse || (broadAsset && (ch.outline.trim().isNotEmpty || ch.content.trim().isNotEmpty) && terms.isEmpty)) {
        final blob = ch.content.isNotEmpty ? ch.content : ch.outline;
        final snip = matched.isNotEmpty ? _snippet(blob, matched.first) : (blob.length > 50 ? blob.substring(0, 50) : blob).replaceAll('\n', ' ');
        affectedChapters.add({
          'id': ch.id ?? 0,
          'chapter_num': ch.chapterNum,
          'title': ch.title.isNotEmpty ? ch.title : '第${ch.chapterNum}章',
          'has_outline': ch.outline.trim().isNotEmpty,
          'has_content': ch.content.trim().isNotEmpty,
          'is_locked': ch.isLocked != 0 || ch.outlineLocked != 0 || ch.contentLocked != 0,
          'matched_terms': matched,
          'snippet': snip,
        });
      }
    }

    if (targetType == 'asset' && (targetKey == 'world_bible' || targetKey == 'character_matrix')) {
      final erows = await db.query(
        'entities',
        columns: ['id', 'name', 'category', 'description', 'is_locked'],
        where: 'project_id = ? AND COALESCE(is_archived, 0) = 0',
        whereArgs: [pid],
        orderBy: 'id ASC',
      );
      for (final er in erows) {
        final blob = '${er['name'] ?? ''} ${er['description'] ?? ''}';
        final matched = terms.where(blob.contains).take(4).toList();
        if (matched.isNotEmpty) {
          affectedEntities.add({
            'id': (er['id'] as num?)?.toInt() ?? 0,
            'name': (er['name'] ?? '').toString(),
            'category': (er['category'] ?? '').toString(),
            'is_locked': ((er['is_locked'] as num?)?.toInt() ?? 0) != 0,
            'matched_terms': matched,
          });
        }
      }
    }

    final lockedCount = affectedAssets.where((x) => x['is_locked'] == true).length +
        affectedChapters.where((x) => x['is_locked'] == true).length +
        affectedEntities.where((x) => x['is_locked'] == true).length;

    return {
      'target_type': targetType,
      'target_key': targetKey,
      'terms_scanned': terms,
      'affected_assets': affectedAssets,
      'affected_chapters': affectedChapters,
      'affected_entities': affectedEntities,
      'summary': {
        'assets_count': affectedAssets.length,
        'chapters_count': affectedChapters.length,
        'entities_count': affectedEntities.length,
        'locked_count': lockedCount,
        'total_count': affectedAssets.length + affectedChapters.length + affectedEntities.length,
      },
    };
  }

  Map<String, Set<String>> _extractAnchorValues(String text) {
    final res = <String, Set<String>>{};
    for (final line in text.split('\n')) {
      for (final kw in _anchorKeywords) {
        if (!line.contains(kw)) continue;
        for (final m in _numUnitRx.allMatches(line)) {
          res.putIfAbsent(kw, () => <String>{}).add('${m.group(1)}${m.group(2)}');
        }
      }
    }
    return res;
  }

  Future<Map<String, dynamic>> runPostCheck(
    int pid, {
    required String targetType,
    String targetKey = '',
    String oldText = '',
    String newText = '',
  }) async {
    final db = await _store.readyDb();
    final proj = await _db.getProject(pid);
    final issues = <Map<String, String>>[];
    final oldLen = WebnovelEngine.countCleanChars(oldText);
    final newLen = WebnovelEngine.countCleanChars(newText);

    if (oldLen >= 80 && newLen == 0) {
      issues.add({
        'code': 'EMPTY_OVERWRITE',
        'severity': 'block',
        'message': '禁止用空内容直接覆盖已有定稿文本',
        'detail': '原字数 $oldLen → 新字数 0',
      });
    } else if (oldLen >= 200 && newLen < (oldLen * 0.25).round().clamp(30, 999999)) {
      issues.add({
        'code': 'SEVERE_SHRINKAGE',
        'severity': 'warn',
        'message': '内容字数骤降超过 75%，请确认不是 AI 截断或空壳回退',
        'detail': '原字数 $oldLen → 新字数 $newLen',
      });
    }

    final phTodo = RegExp(r'\b(TODO|TBD|FIXME|XXX)\b', caseSensitive: false).firstMatch(newText);
    final phZh = RegExp(r'(待补充|待完善|待填写|待定稿|此处省略|略去不表|【待填】|\[待填\])').firstMatch(newText);
    final phMatch = phTodo ?? phZh;
    if (phMatch != null) {
      issues.add({
        'code': 'PLACEHOLDER_DETECTED',
        'severity': 'warn',
        'message': '检测到占位符或省略表达：${phMatch.group(0)}',
        'detail': '落盘前建议补全具体设定或情节，避免占位符污染下游',
      });
    }

    if (oldText.trim().isNotEmpty && const ['asset', 'chapter_outline', 'chapter_content'].contains(targetType)) {
      final lockedEnts = await db.query(
        'entities',
        columns: ['name'],
        where: 'project_id = ? AND COALESCE(is_archived, 0) = 0 AND COALESCE(is_locked, 0) = 1',
        whereArgs: [pid],
      );
      final missing = <String>[];
      for (final r in lockedEnts) {
        final nm = (r['name'] ?? '').toString().trim();
        if (nm.length >= 2 && oldText.contains(nm) && !newText.contains(nm)) {
          missing.add(nm);
        }
      }
      if (missing.isNotEmpty) {
        issues.add({
          'code': 'LOCKED_ENTITY_DROPPED',
          'severity': 'block',
          'message': '检测到已锁定实体被删改/丢失：${missing.take(8).join('、')}',
          'detail': '请保留已锁定核心角色/设定名，或先在设定库中解锁对应实体',
        });
      }
    }

    if (targetType == 'asset' && targetKey == 'volume_outlines' && oldText.trim().isNotEmpty) {
      final oldVols = _volHeadingRx.allMatches(oldText).length;
      final newVols = _volHeadingRx.allMatches(newText).length;
      if (oldVols >= 2 && newVols < oldVols) {
        issues.add({
          'code': 'VOLUME_COUNT_DROP',
          'severity': 'warn',
          'message': '分卷标题数量从 $oldVols 下降到 $newVols',
          'detail': '请确认是否误删了已有分卷或故事卡',
        });
      }
      final oldCards = _storyCardRx.allMatches(oldText).length;
      final newCards = _storyCardRx.allMatches(newText).length;
      if (oldCards >= 3 && newCards < (oldCards * 0.6).round()) {
        issues.add({
          'code': 'STORY_CARD_DROP',
          'severity': 'warn',
          'message': '故事卡/阶段锚点数量明显减少（$oldCards → $newCards）',
          'detail': '建议核对是否丢失后续卷规划',
        });
      }
    }

    if (proj != null && newText.trim().isNotEmpty) {
      final refAnchors = <String, Set<String>>{};
      for (final lf in parseLockedFields(proj.lockedFieldsJson)) {
        if (targetType == 'asset' && lf == targetKey) continue;
        _extractAnchorValues(projectAssetValue(proj, lf)).forEach((kw, vals) {
          refAnchors.putIfAbsent(kw, () => <String>{}).addAll(vals);
        });
      }
      final newAnchors = _extractAnchorValues(newText);
      final conflicts = <String>[];
      newAnchors.forEach((kw, nvals) {
        final rvals = refAnchors[kw];
        if (rvals != null && rvals.isNotEmpty && rvals.intersection(nvals).isEmpty) {
          conflicts.add('$kw（锁定值 ${(rvals.toList()..sort()).take(3).join('/')} vs 新值 ${(nvals.toList()..sort()).take(3).join('/')}）');
        }
      });
      if (conflicts.isNotEmpty) {
        issues.add({
          'code': 'CORE_VALUE_CONFLICT',
          'severity': 'warn',
          'message': '检测到核心数值/时间线/债期与已锁定设定不一致',
          'detail': conflicts.take(4).join('；'),
        });
      }
    }

    final hasBlock = issues.any((i) => i['severity'] == 'block');
    final hasWarn = issues.any((i) => i['severity'] == 'warn');
    return {'ok': !hasBlock, 'level': hasBlock ? 'block' : (hasWarn ? 'warn' : 'pass'), 'issues': issues};
  }

  // ---------------- Layer 4 & 5: Batch Snapshots & Dirty Flags ----------------

  Future<Map<String, dynamic>> markDownstreamDirty(
    int pid, {
    required String sourceType,
    required String sourceKey,
    String sourceLabel = '',
    String newText = '',
  }) async {
    final proj = await _db.getProject(pid);
    if (proj == null) return {'assets_marked': 0, 'chapters_marked': 0, 'entities_marked': 0};
    final db = await _store.readyDb();
    final impact = await scanImpact(pid, targetType: sourceType, targetKey: sourceKey, newText: newText);
    final now = _store.nowIso();
    final label = sourceLabel.isNotEmpty ? sourceLabel : (assetLabels[sourceKey] ?? sourceKey);
    final reason = '上游「$label」已更新，未自动覆盖下游内容';
    final sourceTag = '$sourceType:$sourceKey';

    final dirtyFields = parseDirtyFields(proj.dirtyFieldsJson);
    final aList = (impact['affected_assets'] as List).whereType<Map>();
    for (final item in aList) {
      dirtyFields[item['field'].toString()] = {'source': sourceTag, 'reason': reason, 'updated_at': now};
    }
    if (aList.isNotEmpty) {
      await _db.updateProject(proj.copyWith(dirtyFieldsJson: jsonEncode(dirtyFields)));
    }
    final cList = (impact['affected_chapters'] as List).whereType<Map>();
    for (final ch in cList) {
      await db.update(
        'chapters',
        {'dirty_flag': 1, 'dirty_reason': reason, 'dirty_source': sourceTag, 'dirty_updated_at': now},
        where: 'id = ? AND project_id = ?',
        whereArgs: [ch['id'], pid],
      );
    }
    final eList = (impact['affected_entities'] as List).whereType<Map>();
    for (final ent in eList) {
      await db.update(
        'entities',
        {'dirty_flag': 1, 'dirty_reason': reason, 'dirty_source': sourceTag, 'dirty_updated_at': now},
        where: 'id = ? AND project_id = ?',
        whereArgs: [ent['id'], pid],
      );
    }
    return {'assets_marked': aList.length, 'chapters_marked': cList.length, 'entities_marked': eList.length};
  }

  Future<Map<String, dynamic>> clearDirty(
    int pid, {
    String targetType = 'all',
    int targetId = 0,
    String field = '',
  }) async {
    final db = await _store.readyDb();
    final proj = await _db.getProject(pid);
    if (targetType == 'all') {
      if (proj != null) await _db.updateProject(proj.copyWith(dirtyFieldsJson: '{}'));
      await db.update('chapters', {'dirty_flag': 0, 'dirty_reason': '', 'dirty_source': '', 'dirty_updated_at': ''}, where: 'project_id = ?', whereArgs: [pid]);
      await db.update('entities', {'dirty_flag': 0, 'dirty_reason': '', 'dirty_source': '', 'dirty_updated_at': ''}, where: 'project_id = ?', whereArgs: [pid]);
      return {'ok': true, 'cleared': 'all'};
    }
    if (targetType == 'asset' && proj != null) {
      final df = parseDirtyFields(proj.dirtyFieldsJson)..remove(field.trim());
      await _db.updateProject(proj.copyWith(dirtyFieldsJson: jsonEncode(df)));
      return {'ok': true, 'cleared': 'asset', 'field': field};
    }
    if (targetType == 'chapter') {
      await db.update('chapters', {'dirty_flag': 0, 'dirty_reason': '', 'dirty_source': '', 'dirty_updated_at': ''}, where: 'id = ? AND project_id = ?', whereArgs: [targetId, pid]);
      return {'ok': true, 'cleared': 'chapter', 'target_id': targetId};
    }
    if (targetType == 'entity') {
      await db.update('entities', {'dirty_flag': 0, 'dirty_reason': '', 'dirty_source': '', 'dirty_updated_at': ''}, where: 'id = ? AND project_id = ?', whereArgs: [targetId, pid]);
      return {'ok': true, 'cleared': 'entity', 'target_id': targetId};
    }
    throw ArgumentError('不支持的清除类型: $targetType');
  }

  Future<Map<String, dynamic>> createBatchSnapshot(
    int pid, {
    String label = '',
    String trigger = '手存',
    List<int>? chapterIds,
  }) async {
    final proj = await _db.getProject(pid);
    if (proj == null) throw BridgeNotFoundException('小说项目不存在');
    final allChs = await _db.listChapters(pid);
    final chs = (chapterIds != null && chapterIds.isNotEmpty)
        ? allChs.where((c) => c.id != null && chapterIds.contains(c.id)).toList()
        : allChs;
    final assets = {for (final f in assetFields) f: projectAssetValue(proj, f)};
    final payload = {
      'version': 1,
      'project_id': pid,
      'created_at': _store.nowIso(),
      'assets': assets,
      'locked_fields': parseLockedFields(proj.lockedFieldsJson),
      'dirty_fields': parseDirtyFields(proj.dirtyFieldsJson),
      'chapters': chs.map((c) => c.toDbMap()).toList(),
    };
    final title = label.trim().isNotEmpty ? label.trim() : '$trigger · 批次双BIOS快照（${chs.length}章）';
    final totalChars = assets.values.fold<int>(0, (s, v) => s + WebnovelEngine.countCleanChars(v)) +
        chs.fold<int>(0, (s, c) => s + WebnovelEngine.countCleanChars(c.outline) + WebnovelEngine.countCleanChars(c.content));
    return _db.saveAiHistory(
      kind: 'batch_snapshot',
      content: payload,
      title: title.length > 160 ? title.substring(0, 160) : title,
      projectId: pid,
      meta: {
        'trigger': trigger.length > 16 ? trigger.substring(0, 16) : trigger,
        'chapter_count': chs.length,
        'char_count': totalChars,
        'asset_fields': assetFields,
      },
      maxPerScope: 20,
    );
  }

  Future<List<Map<String, dynamic>>> listBatchSnapshots(int pid, {int limit = 20}) async {
    final rows = await _db.listAiHistory(kind: 'batch_snapshot', projectId: pid, limit: limit);
    return rows
        .map((r) => {
              'id': r['id'],
              'record_uid': r['record_uid'],
              'project_id': r['project_id'],
              'title': r['title'],
              'created_at': r['created_at'],
              'meta': r['meta'] ?? const {},
            })
        .toList();
  }

  Future<Map<String, dynamic>> restoreBatchSnapshot(int historyId) async {
    final db = await _store.readyDb();
    final row = (await db.query('ai_generation_history', where: 'id = ? AND kind = ?', whereArgs: [historyId, 'batch_snapshot'], limit: 1)).firstOrNull;
    if (row == null) throw BridgeNotFoundException('批次快照不存在');
    final data = jsonDecode((row['content'] ?? '{}').toString()) as Map<String, dynamic>;
    final pid = (row['project_id'] as num?)?.toInt() ?? (data['project_id'] as num?)?.toInt() ?? 0;
    if (pid <= 0) throw ArgumentError('快照缺少项目 ID');
    final proj = await _db.getProject(pid);
    if (proj == null) throw BridgeNotFoundException('对应小说项目不存在');

    final backup = await createBatchSnapshot(pid, label: '恢复前备份 · 回滚自快照#$historyId', trigger: '恢复前备份');
    final now = _store.nowIso();
    final assets = (data['assets'] as Map?) ?? const {};
    await _db.updateProject(proj.copyWith(
      worldBible: (assets['world_bible'] ?? '').toString(),
      characterMatrix: (assets['character_matrix'] ?? '').toString(),
      totalOutline: (assets['total_outline'] ?? '').toString(),
      volumeOutlines: (assets['volume_outlines'] ?? '').toString(),
      styleFingerprint: (assets['style_fingerprint'] ?? '').toString(),
      lockedFieldsJson: jsonEncode(data['locked_fields'] ?? const []),
      dirtyFieldsJson: jsonEncode(data['dirty_fields'] ?? const {}),
      updatedAt: now,
    ));
    int restoredChapters = 0;
    for (final rawCh in (data['chapters'] as List?) ?? const []) {
      if (rawCh is! Map) continue;
      final ch = Chapter.fromDbMap(Map<String, Object?>.from(rawCh)).copyWith(projectId: pid, updatedAt: now);
      if ((ch.id ?? 0) <= 0) continue;
      final ex = await db.query('chapters', columns: ['id'], where: 'id = ? AND project_id = ?', whereArgs: [ch.id, pid], limit: 1);
      if (ex.isNotEmpty) {
        await _db.updateChapter(ch);
      } else {
        await db.insert('chapters', ch.toDbMap());
      }
      restoredChapters++;
    }
    return {'ok': true, 'project_id': pid, 'restored_chapters': restoredChapters, 'backup_snapshot': backup};
  }

  Future<Map<String, dynamic>> getGuardStatus(int pid) async {
    final proj = await _db.getProject(pid);
    if (proj == null) throw BridgeNotFoundException('小说项目不存在');
    final db = await _store.readyDb();
    final chs = await _db.listChapters(pid);
    final entRows = await db.query(
      'entities',
      columns: ['id', 'name', 'category', 'is_locked', 'dirty_flag', 'dirty_reason', 'dirty_source', 'dirty_updated_at'],
      where: 'project_id = ? AND COALESCE(is_archived, 0) = 0',
      whereArgs: [pid],
      orderBy: 'id ASC',
    );
    final lockedFields = parseLockedFields(proj.lockedFieldsJson);
    final dirtyFields = parseDirtyFields(proj.dirtyFieldsJson);
    final lockedChapters = chs
        .where((c) => c.isLocked != 0 || c.outlineLocked != 0 || c.contentLocked != 0)
        .map((c) => {'id': c.id, 'chapter_num': c.chapterNum, 'title': c.title, 'is_locked': c.isLocked, 'outline_locked': c.outlineLocked, 'content_locked': c.contentLocked})
        .toList();
    final dirtyChapters = chs
        .where((c) => c.dirtyFlag != 0)
        .map((c) => {'id': c.id, 'chapter_num': c.chapterNum, 'title': c.title, 'dirty_flag': c.dirtyFlag, 'dirty_reason': c.dirtyReason, 'dirty_source': c.dirtySource, 'dirty_updated_at': c.dirtyUpdatedAt})
        .toList();
    final lockedEntities = entRows.where((e) => ((e['is_locked'] as num?)?.toInt() ?? 0) != 0).toList();
    final dirtyEntities = entRows.where((e) => ((e['dirty_flag'] as num?)?.toInt() ?? 0) != 0).toList();

    return {
      'project_id': pid,
      'locked_fields': lockedFields,
      'dirty_fields': dirtyFields,
      'locked_chapters': lockedChapters,
      'dirty_chapters': dirtyChapters,
      'locked_entities': lockedEntities,
      'dirty_entities': dirtyEntities,
      'summary': {
        'locked_total': lockedFields.length + lockedChapters.length + lockedEntities.length,
        'dirty_total': dirtyFields.length + dirtyChapters.length + dirtyEntities.length,
      },
      'recent_snapshots': await listBatchSnapshots(pid, limit: 10),
    };
  }

  // ---------------- Single Snapshot Restore (POST /ai-history/:id/restore) ----------------

  Future<Map<String, dynamic>> restoreSingleSnapshot(int historyId) async {
    final db = await _store.readyDb();
    final snap = (await db.query('ai_generation_history', where: 'id = ?', whereArgs: [historyId], limit: 1)).firstOrNull;
    if (snap == null) throw ArgumentError('快照记录不存在');
    final kind = (snap['kind'] ?? '').toString().trim();
    var pid = (snap['project_id'] as num?)?.toInt() ?? 0;
    final cid = (snap['chapter_id'] as num?)?.toInt() ?? 0;
    final targetText = (snap['content'] ?? '').toString();
    final now = _store.nowIso();
    Map<String, dynamic> backupItem = const {};

    if (kind == 'chapter_snapshot:content' || kind == 'chapter_prose_snapshot') {
      if (cid <= 0) throw ArgumentError('快照缺少章节 ID');
      final crow = (await db.query('chapters', where: 'id = ?', whereArgs: [cid], limit: 1)).firstOrNull;
      if (crow == null) throw ArgumentError('对应章节不存在');
      final ch = Chapter.fromDbMap(crow);
      final lockErr = checkChapterLockReason(ch, ['content']);
      if (lockErr != null) throw BridgeLockedException(lockErr);
      pid = pid > 0 ? pid : ch.projectId;
      if (ch.content.trim().isNotEmpty && ch.content.trim() != targetText.trim()) {
        backupItem = await _db.saveAiHistory(
          kind: 'chapter_snapshot:content',
          content: ch.content,
          title: '恢复前备份 · 第${ch.chapterNum}章正文',
          projectId: pid,
          chapterId: cid,
          meta: {'trigger': '恢复前备份', 'char_count': WebnovelEngine.countCleanChars(ch.content)},
        );
      }
      await _db.updateChapter(ch.copyWith(content: targetText, updatedAt: now));
      return {'ok': true, 'target_type': 'chapter_content', 'project_id': pid, 'chapter_id': cid, 'content': targetText, 'word_count': WebnovelEngine.countCleanChars(targetText), 'backup_item': backupItem};
    }

    if (kind == 'chapter_snapshot:outline' || kind == 'chapter_outline_snapshot') {
      if (cid <= 0) throw ArgumentError('快照缺少章节 ID');
      final crow = (await db.query('chapters', where: 'id = ?', whereArgs: [cid], limit: 1)).firstOrNull;
      if (crow == null) throw ArgumentError('对应章节不存在');
      final ch = Chapter.fromDbMap(crow);
      final lockErr = checkChapterLockReason(ch, ['outline']);
      if (lockErr != null) throw BridgeLockedException(lockErr);
      pid = pid > 0 ? pid : ch.projectId;
      if (ch.outline.trim().isNotEmpty && ch.outline.trim() != targetText.trim()) {
        backupItem = await _db.saveAiHistory(
          kind: 'chapter_snapshot:outline',
          content: ch.outline,
          title: '恢复前备份 · 第${ch.chapterNum}章细纲',
          projectId: pid,
          chapterId: cid,
          meta: {'trigger': '恢复前备份', 'char_count': WebnovelEngine.countCleanChars(ch.outline)},
        );
      }
      await _db.updateChapter(ch.copyWith(outline: targetText, updatedAt: now));
      return {'ok': true, 'target_type': 'chapter_outline', 'project_id': pid, 'chapter_id': cid, 'content': targetText, 'backup_item': backupItem};
    }

    if (kind.startsWith('asset_snapshot:')) {
      var field = kind.split(':').skip(1).join(':').trim();
      if (field == 'world') field = 'world_bible';
      if (field == 'characters') field = 'character_matrix';
      if (!assetFields.contains(field)) throw ArgumentError('不支持恢复的资产类型: $field');
      final proj = await _db.getProject(pid);
      if (proj == null) throw ArgumentError('对应小说项目不存在');
      if (isFieldLocked(proj.lockedFieldsJson, field)) {
        throw BridgeLockedException('「${assetLabels[field] ?? field}」已定稿锁定，禁止恢复覆盖（请先解锁）');
      }
      final cur = projectAssetValue(proj, field);
      if (cur.trim().isNotEmpty && cur.trim() != targetText.trim()) {
        backupItem = await _db.saveAiHistory(
          kind: 'asset_snapshot:$field',
          content: cur,
          title: '恢复前备份 · ${assetLabels[field] ?? field}',
          projectId: pid,
          meta: {'trigger': '恢复前备份', 'char_count': WebnovelEngine.countCleanChars(cur)},
        );
      }
      await _db.updateProject(withProjectAssetValue(proj, field, targetText, now));
      return {'ok': true, 'target_type': 'asset', 'field': field, 'project_id': pid, 'content': targetText, 'backup_item': backupItem};
    }

    throw ArgumentError('该历史记录类型不支持一键恢复: $kind');
  }

  // ---------------- Zero-token Chapter Elements (GET /chapters/:cid/elements) ----------------

  Future<Map<String, dynamic>> analyzeChapterElements(int pid, int cid) async {
    final proj = await _db.getProject(pid);
    if (proj == null) throw BridgeNotFoundException('小说项目不存在');
    final chs = await _db.listChapters(pid);
    final ch = chs.where((c) => c.id == cid).firstOrNull;
    if (ch == null) throw BridgeNotFoundException('章节不存在');

    final db = await _store.readyDb();
    final entRows = await db.query(
      'entities',
      columns: ['name', 'category'],
      where: 'project_id = ? AND COALESCE(is_archived, 0) = 0',
      whereArgs: [pid],
    );
    final knownChars = <String>{
      ...parseCharacterCards(proj.characterMatrix).map((c) => c.name),
      for (final r in entRows)
        if ((r['category'] ?? '').toString().contains('角') || (r['category'] ?? '').toString().toLowerCase().contains('char'))
          (r['name'] ?? '').toString(),
    }..removeWhere((s) => s.trim().length < 2);

    final prevDraft = chs.where((c) => c.chapterNum < ch.chapterNum).lastOrNull?.content ?? '';
    final report = extractChapterElements(
      draft: ch.content,
      outline: ch.outline,
      prevDraft: prevDraft,
      knownCharacters: knownChars.toList(),
    );

    List<Map<String, dynamic>> toGroup(List<ChapterElementItem> items, String cat, String source) => items
        .map((it) {
          final oc = RegExp(RegExp.escape(it.name)).allMatches(ch.outline).length;
          final cc = RegExp(RegExp.escape(it.name)).allMatches(ch.content).length;
          final snipSrc = cc > 0 ? ch.content : ch.outline;
          return {
            'name': it.name,
            'category': cat,
            'source': source,
            'outline_count': oc,
            'content_count': cc,
            'total_count': oc + cc,
            'snippet': _snippet(snipSrc, it.name),
          };
        })
        .toList();

    final events = report.events
        .map((ev) => {'name': ev, 'category': 'events', 'source': 'outline', 'outline_count': 1, 'content_count': 0, 'total_count': 1, 'snippet': ev})
        .toList();

    final storyCards = parseVolumeStoryCards(proj.volumeOutlines);
    final matchedCard = storyCards.where((c) {
      final s = c.startChapter ?? 0;
      final e = c.endChapter ?? s;
      return s > 0 && ch.chapterNum >= s && ch.chapterNum <= e;
    }).firstOrNull;

    return {
      'project_id': pid,
      'chapter_id': cid,
      'chapter_num': ch.chapterNum,
      'groups': {
        'characters': toGroup(report.people, 'characters', 'character_matrix'),
        'locations': toGroup(report.places, 'locations', 'inline'),
        'items': toGroup(report.items, 'items', 'inline'),
        'events': events,
      },
      'candidates': const [],
      'conflicts': report.warnings
          .map((w) => {
                'kind': w.kind == 'number_repeat' ? 'repeated_number' : 'stale_name',
                'severity': w.kind == 'number_repeat' ? 'info' : 'warn',
                'term': w.title,
                'count': 1,
                'message': '${w.title}：${w.detail}',
                'snippet': '',
              })
          .toList(),
      'continuity': matchedCard == null
          ? null
          : {
              'stage_title': matchedCard.title,
              'stage_range': matchedCard.chapterRange,
              'monetize_item': matchedCard.payoffItems.join('、'),
              'hook_summary': matchedCard.outlineRows.isNotEmpty && matchedCard.outlineRows.last.summary.isNotEmpty
                  ? matchedCard.outlineRows.last.summary
                  : report.continuityPrevEnd,
            },
    };
  }

  // ---------------- Character Network Graph API Parity ----------------

  String _kindStr(RelationKind k) => switch (k) {
        RelationKind.hostile => 'hostile',
        RelationKind.ally => 'ally',
        RelationKind.interest => 'interest',
        RelationKind.secret => 'secret',
        RelationKind.neutral => 'neutral',
      };

  String _kindZh(RelationKind k) => switch (k) {
        RelationKind.hostile => '敌对',
        RelationKind.ally => '盟友',
        RelationKind.interest => '利益',
        RelationKind.secret => '暗线',
        RelationKind.neutral => '关联',
      };

  Future<Map<String, dynamic>> buildCharacterGraph(int pid, {int chapterNum = 9999}) async {
    final proj = await _db.getProject(pid);
    if (proj == null) {
      return {
        'nodes': const [],
        'edges': const [],
        'stats': {
          'total_nodes': 0, 'core_nodes': 0, 'total_edges': 0,
          'hostile_count': 0, 'ally_count': 0, 'interest_count': 0,
          'secret_count': 0, 'manual_count': 0, 'parsed_count': 0,
        },
      };
    }
    final db = await _store.readyDb();
    final entRows = await db.query(
      'entities',
      where: 'project_id = ? AND COALESCE(is_archived, 0) = 0 AND effective_chapter <= ?',
      whereArgs: [pid, chapterNum],
    );
    final relRows = await db.rawQuery(
      '''
      SELECT r.id, r.source_id, r.target_id, r.relation_type, r.description, r.effective_chapter,
             s.name AS source_name, t.name AS target_name
      FROM entity_relations r
      JOIN entities s ON r.source_id = s.id
      JOIN entities t ON r.target_id = t.id
      WHERE r.project_id = ? AND r.effective_chapter <= ? AND COALESCE(s.is_archived, 0) = 0 AND COALESCE(t.is_archived, 0) = 0
      ORDER BY r.id ASC
      ''',
      [pid, chapterNum],
    );
    final chs = (await _db.listChapters(pid)).where((c) => c.chapterNum <= chapterNum).toList();
    final overrides = await _db.getRelationOverrides(pid);
    final hiddenKeys = overrides
        .where((o) => o['isHidden'] == true)
        .map((o) => (o['id'] ?? '').toString())
        .where((s) => s.isNotEmpty)
        .toSet();

    final cards = parseCharacterCards(proj.characterMatrix);
    final parsedEdges = parseRelationEdges(
      proj.characterMatrix,
      knownNames: cards.map((c) => c.name).toList(),
    );

    final entByName = <String, Map<String, Object?>>{
      for (final r in entRows) (r['name'] ?? '').toString().trim(): r,
    };
    final nodeMap = <String, Map<String, dynamic>>{};

    for (final c in cards) {
      final ent = entByName[c.name];
      final isProt = c.role.contains('主角') || c.stance.contains('主角');
      nodeMap[c.name] = {
        'id': c.name,
        'entity_id': (ent?['id'] as num?)?.toInt(),
        'name': c.name,
        'category': (ent?['category'] ?? 'character').toString(),
        'status': (ent?['status'] ?? '').toString(),
        'is_core': isProt || c.role.contains('核心') || c.role.contains('反派') || c.role.contains('女主') || c.relations.isNotEmpty,
        'is_protagonist': isProt,
        'stance': c.stance,
        'power_level': '',
        'stage_label': c.role,
        'description': c.summary.isNotEmpty ? c.summary : (ent?['description'] ?? '').toString(),
        'appeared_chapters': <int>[],
        'mention_count': 0,
        'degree': 0,
      };
    }

    for (final r in entRows) {
      final nm = (r['name'] ?? '').toString().trim();
      final cat = (r['category'] ?? '').toString().toLowerCase();
      if (nm.isEmpty || nodeMap.containsKey(nm)) continue;
      if (cat.contains('char') || cat.contains('person') || cat.contains('人') || cat.contains('角')) {
        nodeMap[nm] = {
          'id': nm,
          'entity_id': (r['id'] as num?)?.toInt(),
          'name': nm,
          'category': (r['category'] ?? 'character').toString(),
          'status': (r['status'] ?? '').toString(),
          'is_core': false,
          'is_protagonist': false,
          'stance': '',
          'power_level': '',
          'stage_label': '',
          'description': (r['description'] ?? '').toString(),
          'appeared_chapters': <int>[],
          'mention_count': 0,
          'degree': 0,
        };
      }
    }

    final finalEdges = <Map<String, dynamic>>[];
    final manualPairs = <(String, String)>{};
    for (final r in relRows) {
      final sn = (r['source_name'] ?? '').toString().trim();
      final tn = (r['target_name'] ?? '').toString().trim();
      if (sn.isEmpty || tn.isEmpty || sn == tn) continue;
      for (final end in [sn, tn]) {
        nodeMap.putIfAbsent(end, () => {
          'id': end,
          'entity_id': (entByName[end]?['id'] as num?)?.toInt(),
          'name': end,
          'category': 'character',
          'status': '',
          'is_core': false,
          'is_protagonist': false,
          'stance': '',
          'power_level': '',
          'stage_label': '',
          'description': (entByName[end]?['description'] ?? '').toString(),
          'appeared_chapters': <int>[],
          'mention_count': 0,
          'degree': 0,
        });
      }
      final rt = (r['relation_type'] ?? '').toString();
      final desc = (r['description'] ?? '').toString();
      final kind = classifyRelationKind('$rt $desc');
      final kindStr = _kindStr(kind);
      manualPairs.add((sn, tn));
      final ek = '$sn->$tn::$rt';
      finalEdges.add({
        'id': 'rel:${r['id']}',
        'source': sn,
        'target': tn,
        'source_name': sn,
        'target_name': tn,
        'label': rt.isNotEmpty ? rt : '关联',
        'relation_type': rt,
        'semantic_kind': kindStr,
        'description': desc,
        'directed': true,
        'is_dashed': kindStr == 'secret',
        'is_manual': true,
        'origin': 'db',
        'relation_id': (r['id'] as num?)?.toInt(),
        'edge_key': ek,
        'effective_chapter': (r['effective_chapter'] as num?)?.toInt() ?? 0,
      });
    }

    for (var i = 0; i < parsedEdges.length; i++) {
      final pe = parsedEdges[i];
      if (manualPairs.contains((pe.from, pe.to))) continue;
      final ek = pe.id;
      if (hiddenKeys.contains(ek) || hiddenKeys.contains('${pe.from}->${pe.to}::${pe.label}')) continue;
      final kindStr = _kindStr(pe.kind);
      for (final end in [pe.from, pe.to]) {
        nodeMap.putIfAbsent(end, () => {
          'id': end,
          'entity_id': (entByName[end]?['id'] as num?)?.toInt(),
          'name': end,
          'category': 'character',
          'status': '',
          'is_core': false,
          'is_protagonist': false,
          'stance': '',
          'power_level': '',
          'stage_label': '',
          'description': '',
          'appeared_chapters': <int>[],
          'mention_count': 0,
          'degree': 0,
        });
      }
      finalEdges.add({
        'id': 'parsed:$i:$ek',
        'source': pe.from,
        'target': pe.to,
        'source_name': pe.from,
        'target_name': pe.to,
        'label': pe.label,
        'relation_type': _kindZh(pe.kind),
        'semantic_kind': kindStr,
        'description': pe.label,
        'directed': true,
        'is_dashed': kindStr == 'secret',
        'is_manual': false,
        'origin': 'matrix',
        'relation_id': null,
        'edge_key': ek,
        'effective_chapter': 0,
      });
    }

    for (final ch in chs) {
      final blob = '${ch.title}\n${ch.outline}\n${ch.content}';
      if (blob.trim().isEmpty) continue;
      for (final entry in nodeMap.entries) {
        if (entry.key.length < 2) continue;
        final cnt = RegExp(RegExp.escape(entry.key)).allMatches(blob).length;
        if (cnt > 0) {
          (entry.value['appeared_chapters'] as List<int>).add(ch.chapterNum);
          entry.value['mention_count'] = (entry.value['mention_count'] as int) + cnt;
        }
      }
    }

    for (final e in finalEdges) {
      final s = e['source'].toString();
      final t = e['target'].toString();
      if (nodeMap.containsKey(s)) nodeMap[s]!['degree'] = (nodeMap[s]!['degree'] as int) + 1;
      if (nodeMap.containsKey(t)) nodeMap[t]!['degree'] = (nodeMap[t]!['degree'] as int) + 1;
    }
    for (final node in nodeMap.values) {
      if ((node['degree'] as int) >= 3) node['is_core'] = true;
    }

    final nodesSorted = nodeMap.values.toList()
      ..sort((a, b) {
        if (a['is_protagonist'] != b['is_protagonist']) return (a['is_protagonist'] == true) ? -1 : 1;
        if (a['is_core'] != b['is_core']) return (a['is_core'] == true) ? -1 : 1;
        final deg = (b['degree'] as int).compareTo(a['degree'] as int);
        if (deg != 0) return deg;
        final men = (b['mention_count'] as int).compareTo(a['mention_count'] as int);
        return men != 0 ? men : a['name'].toString().compareTo(b['name'].toString());
      });

    return {
      'nodes': nodesSorted,
      'edges': finalEdges,
      'stats': {
        'total_nodes': nodesSorted.length,
        'core_nodes': nodesSorted.where((n) => n['is_core'] == true).length,
        'total_edges': finalEdges.length,
        'hostile_count': finalEdges.where((e) => e['semantic_kind'] == 'hostile').length,
        'ally_count': finalEdges.where((e) => e['semantic_kind'] == 'ally').length,
        'interest_count': finalEdges.where((e) => e['semantic_kind'] == 'interest').length,
        'secret_count': finalEdges.where((e) => e['semantic_kind'] == 'secret').length,
        'manual_count': finalEdges.where((e) => e['is_manual'] == true).length,
        'parsed_count': finalEdges.where((e) => e['is_manual'] != true).length,
      },
    };
  }

  Future<Map<String, dynamic>> upsertCharacterEdgeByName(
    int pid, {
    required String sourceName,
    required String targetName,
    required String relationType,
    String description = '',
    int effectiveChapter = 0,
    int? relationId,
  }) async {
    final sn = sourceName.trim();
    final tn = targetName.trim();
    final rt = relationType.trim().isNotEmpty ? relationType.trim() : '关联';
    final desc = description.trim();
    if (sn.isEmpty || tn.isEmpty || sn == tn) {
      throw ArgumentError('source_name 和 target_name 不能为空且不能相同');
    }
    final db = await _store.readyDb();
    final now = _store.nowIso();

    Future<int> ensureEnt(String name) async {
      final ex = (await db.query('entities', columns: ['id'], where: 'project_id = ? AND name = ?', whereArgs: [pid, name], limit: 1)).firstOrNull;
      if (ex != null) return (ex['id'] as num).toInt();
      return db.insert('entities', {
        'project_id': pid,
        'name': name,
        'aliases': '',
        'category': 'character',
        'status': 'active',
        'trigger_keywords': '',
        'description': '',
        'last_updated_chapter': 1,
        'effective_chapter': effectiveChapter,
        'updated_at': now,
      });
    }

    final srcId = await ensureEnt(sn);
    final dstId = await ensureEnt(tn);
    Map<String, dynamic>? row;
    if (relationId != null) {
      await db.update(
        'entity_relations',
        {'source_id': srcId, 'target_id': dstId, 'relation_type': rt, 'description': desc, 'effective_chapter': effectiveChapter},
        where: 'id = ? AND project_id = ?',
        whereArgs: [relationId, pid],
      );
      row = (await db.query('entity_relations', where: 'id = ? AND project_id = ?', whereArgs: [relationId, pid])).firstOrNull;
    } else {
      final id = await db.insert('entity_relations', {
        'project_id': pid,
        'source_id': srcId,
        'target_id': dstId,
        'relation_type': rt,
        'description': desc,
        'effective_chapter': effectiveChapter,
        'created_at': now,
      });
      row = (await db.query('entity_relations', where: 'id = ?', whereArgs: [id])).firstOrNull;
    }
    return row ?? {'ok': true};
  }

  Future<Map<String, dynamic>> hideParsedEdge(int pid, String edgeKey) async {
    final ek = edgeKey.trim();
    if (ek.isEmpty) throw ArgumentError('edge_key 不能为空');
    final ov = await _db.getRelationOverrides(pid);
    final next = ov.where((e) => (e['id'] ?? '').toString() != ek).toList()
      ..add({'id': ek, 'from': '_hidden', 'to': '_edge', 'label': '', 'kind': 'ally', 'isHidden': true});
    await _db.saveRelationOverrides(pid, next);
    return {'ok': true, 'hidden_count': next.where((e) => e['isHidden'] == true).length};
  }
}
