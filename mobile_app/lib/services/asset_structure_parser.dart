import 'dart:math' as math;

String stripMdInline(String raw) {
  var s = raw.trim();
  s = s.replaceAllMapped(RegExp(r'\*\*([^*]+)\*\*'), (m) => m.group(1) ?? '');
  s = s.replaceAllMapped(RegExp(r'__([^_]+)__'), (m) => m.group(1) ?? '');
  s = s.replaceAllMapped(RegExp(r'`([^`]+)`'), (m) => m.group(1) ?? '');
  s = s.replaceAll('**', '').replaceAll('__', '');
  s = s.replaceAll(RegExp(r'^#{1,6}\s+'), '');
  s = s.replaceAll(RegExp(r'^>\s*'), '');
  return s.trim();
}

class AssetOutlineNode {
  final int level;
  final String title;
  final List<String> bodyLines;
  final List<AssetOutlineNode> children;
  final String rawMarkdown;

  AssetOutlineNode({
    required this.level,
    required this.title,
    List<String>? bodyLines,
    List<AssetOutlineNode>? children,
    this.rawMarkdown = '',
  })  : bodyLines = bodyLines ?? [],
        children = children ?? [];

  String get fullMarkdown {
    if (rawMarkdown.trim().isNotEmpty) return rawMarkdown.trim();
    final buf = StringBuffer();
    buf.writeln('${'#' * math.min(math.max(level, 1), 4)} $title');
    if (bodyLines.isNotEmpty) {
      buf.writeln();
      for (final line in bodyLines) {
        buf.writeln(line);
      }
    }
    for (final c in children) {
      buf.writeln();
      buf.writeln(c.fullMarkdown);
    }
    return buf.toString().trim();
  }

  bool matchesQuery(String q) {
    final needle = q.trim().toLowerCase();
    if (needle.isEmpty) return true;
    if (title.toLowerCase().contains(needle)) return true;
    if (bodyLines.any((l) => l.toLowerCase().contains(needle))) return true;
    return children.any((c) => c.matchesQuery(needle));
  }
}

List<AssetOutlineNode> parseWorldOutline(String markdown) {
  final text = markdown.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();
  if (text.isEmpty) return const [];
  final lines = text.split('\n');
  final headingRe = RegExp(r'^(#{1,4})\s+(.+)$');
  final roots = <AssetOutlineNode>[];
  final stack = <AssetOutlineNode>[];
  final rawByNode = <AssetOutlineNode, StringBuffer>{};

  void appendLine(String line) {
    if (stack.isEmpty) {
      final fallback = AssetOutlineNode(level: 1, title: '总述');
      roots.add(fallback);
      stack.add(fallback);
      rawByNode[fallback] = StringBuffer();
    }
    final cur = stack.last;
    if (line.trim().isNotEmpty || cur.bodyLines.isNotEmpty) {
      cur.bodyLines.add(line);
    }
    for (final n in stack) {
      rawByNode[n]?.writeln(line);
    }
  }

  for (final raw in lines) {
    final m = headingRe.firstMatch(raw.trim());
    if (m != null) {
      final level = m.group(1)!.length;
      final title = stripMdInline(m.group(2)!);
      final node = AssetOutlineNode(level: level, title: title.isEmpty ? '未命名条目' : title);
      while (stack.isNotEmpty && stack.last.level >= level) {
        stack.removeLast();
      }
      if (stack.isEmpty) {
        roots.add(node);
      } else {
        stack.last.children.add(node);
      }
      stack.add(node);
      final sb = StringBuffer()..writeln(raw);
      rawByNode[node] = sb;
      for (var i = 0; i < stack.length - 1; i++) {
        rawByNode[stack[i]]?.writeln(raw);
      }
    } else {
      appendLine(raw);
    }
  }

  AssetOutlineNode finalize(AssetOutlineNode n) {
    final raw = (rawByNode[n]?.toString() ?? '').trim();
    return AssetOutlineNode(
      level: n.level,
      title: n.title,
      bodyLines: n.bodyLines,
      children: n.children.map(finalize).toList(),
      rawMarkdown: raw,
    );
  }

  return roots.map(finalize).toList();
}

enum RelationKind { hostile, ally, interest, secret, neutral }

RelationKind classifyRelationKind(String label) {
  final s = label.trim();
  if (s.isEmpty) return RelationKind.neutral;
  if (RegExp(r'敌|仇|恨|杀|叛|死敌|宿敌|反目|逼迫|威胁|压迫|克星|对立|陷害|争锋').hasMatch(s)) {
    return RelationKind.hostile;
  }
  if (RegExp(r'盟|友|师|徒|亲|伴|护|忠|信|救|弟|兄|姐|妹|父|母|妻|夫|恩|靠山|知己|战友').hasMatch(s)) {
    return RelationKind.ally;
  }
  if (RegExp(r'利|交易|合作|利用|试探|雇|债|筹码|共赢|竞争|买卖|牵制|索取|交换|契约').hasMatch(s)) {
    return RelationKind.interest;
  }
  if (RegExp(r'秘|暗|潜|隐|真相|身世|卧底|幕后|悬|未知|怀疑|疑点|谜|伪装|密谋').hasMatch(s)) {
    return RelationKind.secret;
  }
  return RelationKind.neutral;
}

String relationKindLabel(RelationKind kind) => switch (kind) {
      RelationKind.hostile => '敌对',
      RelationKind.ally => '盟友',
      RelationKind.interest => '利益',
      RelationKind.secret => '秘密',
      RelationKind.neutral => '关联',
    };

bool relationKindIsDashed(RelationKind kind) =>
    kind == RelationKind.interest || kind == RelationKind.secret;

class RelationEdge {
  final String id;
  final String from;
  final String to;
  final String label;
  final RelationKind kind;
  final bool isCustom;
  final bool isHidden;

  const RelationEdge({
    required this.id,
    required this.from,
    required this.to,
    required this.label,
    required this.kind,
    this.isCustom = false,
    this.isHidden = false,
  });

  Map<String, dynamic> toOverrideMap() => {
        'id': id,
        'from': from,
        'to': to,
        'label': label,
        'kind': kind.name,
        'hidden': isHidden,
        'custom': isCustom,
      };

  static RelationKind _kindByName(String? raw, String label) {
    for (final k in RelationKind.values) {
      if (k.name == raw) return k;
    }
    return classifyRelationKind(label);
  }

  factory RelationEdge.fromOverrideMap(Map<String, dynamic> m) {
    final from = (m['from'] ?? '').toString().trim();
    final to = (m['to'] ?? '').toString().trim();
    final label = (m['label'] ?? '').toString().trim();
    final rawKind = (m['kind'] ?? '').toString().trim();
    final hidden = m['hidden'] == true;
    final id = (m['id'] ?? '').toString().trim().isNotEmpty
        ? m['id'].toString().trim()
        : makeEdgeId(from, to);
    return RelationEdge(
      id: id,
      from: from,
      to: to,
      label: label.isEmpty ? '关联' : label,
      kind: _kindByName(rawKind, label),
      isCustom: m['custom'] != false,
      isHidden: hidden,
    );
  }

  static String makeEdgeId(String a, String b) {
    final list = [a.trim(), b.trim()]..sort();
    return '${list[0]}__${list[1]}';
  }
}

class CharacterCardItem {
  final String name;
  final String stance;
  final String role;
  final List<String> traits;
  final String summary;
  final String rawMarkdown;
  final List<RelationEdge> relations;

  const CharacterCardItem({
    required this.name,
    required this.stance,
    this.role = '',
    this.traits = const [],
    this.summary = '',
    this.rawMarkdown = '',
    this.relations = const [],
  });

  bool matchesQuery(String q) {
    final needle = q.trim().toLowerCase();
    if (needle.isEmpty) return true;
    if (name.toLowerCase().contains(needle)) return true;
    if (stance.toLowerCase().contains(needle)) return true;
    if (role.toLowerCase().contains(needle)) return true;
    if (summary.toLowerCase().contains(needle)) return true;
    if (traits.any((t) => t.toLowerCase().contains(needle))) return true;
    if (relations.any((r) => r.to.toLowerCase().contains(needle) || r.label.toLowerCase().contains(needle))) {
      return true;
    }
    return false;
  }
}

String _normalizeStance(String raw) {
  final s = raw.trim();
  if (RegExp(r'反派|敌|反方|黑道|宿敌|魔').hasMatch(s)) return '反方';
  if (RegExp(r'中立|灰色|神秘|摇摆|第三方|中').hasMatch(s)) return '中立';
  if (RegExp(r'主角|正派|正方|盟友|男主|女主|正').hasMatch(s)) return '正方';
  return '配角';
}

bool _looksLikeCharacterHeader(String title) {
  final clean = stripMdInline(title);
  if (clean.isEmpty || clean.length > 28) return false;
  if (RegExp(r'关系网|关系图|人物矩阵|阵营总览|总览|目录|附录|说明|成长弧光|命名规则|出场表|索引').hasMatch(clean)) {
    return false;
  }
  return true;
}

List<String> splitOutsideParens(String input, {String sepPattern = r'[；;、,，]'}) {
  final sepRe = RegExp(sepPattern);
  final out = <String>[];
  final buf = StringBuffer();
  var depth = 0;
  for (var i = 0; i < input.length; i++) {
    final ch = input[i];
    if (ch == '（' || ch == '(') {
      depth++;
      buf.write(ch);
    } else if (ch == '）' || ch == ')') {
      depth = depth > 0 ? depth - 1 : 0;
      buf.write(ch);
    } else if (depth == 0 && sepRe.hasMatch(ch)) {
      final part = buf.toString().trim();
      if (part.isNotEmpty) out.add(part);
      buf.clear();
    } else {
      buf.write(ch);
    }
  }
  final tail = buf.toString().trim();
  if (tail.isNotEmpty) out.add(tail);
  return out;
}

bool _isJunkRelationChip(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return true;
  if (RegExp(r'^[—\-–_~·•/|]+$').hasMatch(s)) return true;
  if (s == '无' || s == '暂无' || s == '待定' || s == '四阶关系' || s == '主角关系') return true;
  return false;
}

String _normalizeCharKey(String name) {
  return name.replaceAll(RegExp(r'[·•\s（()）]'), '').trim();
}

String formatChapterDisplayTitle(int chapterNum, String? rawTitle) {
  final t = (rawTitle ?? '').trim();
  if (t.isEmpty || RegExp('^第\\s*$chapterNum\\s*章\$').hasMatch(t)) {
    return '第$chapterNum章（待命名）';
  }
  if (t.startsWith('第$chapterNum章')) return t;
  return '第$chapterNum章 · $t';
}

({String name, String subtitle}) _extractCharNameAndSubtitle(String raw) {
  var s = stripMdInline(raw).trim();
  s = s.replaceAll(RegExp(r'^\d+(?:\.\d+)*[、.\s]+'), '');
  s = s.replaceAll(RegExp(r'^[一二三四五六七八九十]+[、.．]\s*'), '');
  s = s.replaceAll(RegExp(r'^(主角|男主|女主|反派|配角|长辈|引路人|核心)[：:\s]+'), '');
  String subtitle = '';
  final parenMatch = RegExp(r'^([^（(]+?)\s*[（(]([^）)]+)[）)]').firstMatch(s);
  if (parenMatch != null) {
    s = parenMatch.group(1)!.trim();
    subtitle = parenMatch.group(2)!.trim();
  } else {
    s = s.split(RegExp(r'[：:|｜]')).first.trim();
  }
  // Preserve middle dot · inside Western/fantasy names like 霍峥·沃伦 / 巴洛·格雷 / 苏绮·林
  s = s.replaceAll(RegExp(r'^[·•]+|[·•]+$'), '').trim();
  return (name: s, subtitle: subtitle);
}

String _cleanCharName(String raw) {
  return _extractCharNameAndSubtitle(raw).name;
}

List<RelationEdge> applyRelationOverrides(
  List<RelationEdge> baseEdges,
  List<Map<String, dynamic>> overrides,
) {
  final byId = <String, RelationEdge>{};
  for (final e in baseEdges) {
    byId[e.id] = e;
  }
  for (final raw in overrides) {
    final ov = RelationEdge.fromOverrideMap(raw);
    if (ov.from.isEmpty || ov.to.isEmpty || ov.from == ov.to) continue;
    if (ov.isHidden) {
      byId.remove(ov.id);
    } else {
      byId[ov.id] = ov;
    }
  }
  return byId.values.toList();
}

List<RelationEdge> parseRelationEdges(
  String markdown, {
  List<Map<String, dynamic>> overrides = const [],
  List<String> knownNames = const [],
}) {
  final text = markdown.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final edges = <String, RelationEdge>{};

  void addEdge(String from, String to, String label) {
    final a = _cleanCharName(from);
    final b = _cleanCharName(to);
    final cleanLabel = stripMdInline(label);
    if (a.isEmpty || b.isEmpty || a == b) return;
    if (a.length > 8 || b.length > 8) return;
    if (RegExp(r'关系|阵营|角色|人物|对象|备注|标签|类型').hasMatch(a) ||
        RegExp(r'关系|阵营|角色|人物|对象|备注|标签|类型').hasMatch(b)) {
      return;
    }
    final id = RelationEdge.makeEdgeId(a, b);
    edges[id] = RelationEdge(
      id: id,
      from: a,
      to: b,
      label: cleanLabel.isEmpty ? '关联' : cleanLabel,
      kind: classifyRelationKind(cleanLabel),
    );
  }

  // Explicit arrow lines: A -> B：敌对 / A ↔ B (盟友)
  final arrowRe = RegExp(
    r'(?:^|\n)\s*(?:[-*+]\s*)?\**([\u4e00-\u9fff]{2,6})\**\s*(?:->|→|↔|<-|—>|<->)\s*\**([\u4e00-\u9fff]{2,6})\**\s*(?:[：:（(\[|｜]\s*([^\n）)\]]+))?',
  );
  for (final m in arrowRe.allMatches(text)) {
    addEdge(m.group(1)!, m.group(2)!, m.group(3) ?? '');
  }

  // Markdown table rows: | A | B | 关系 | 备注 |
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (!line.startsWith('|') || !line.endsWith('|')) continue;
    if (RegExp(r'^\|[\s:\-|]+\|$').hasMatch(line)) continue;
    final cells = line.substring(1, line.length - 1).split('|').map(stripMdInline).toList();
    if (cells.length >= 3) {
      final c0 = cells[0];
      final c1 = cells[1];
      final c2 = cells[2];
      if (RegExp(r'^[\u4e00-\u9fff]{2,5}$').hasMatch(c0) &&
          RegExp(r'^[\u4e00-\u9fff]{2,5}$').hasMatch(c1)) {
        addEdge(c0, c1, c2);
      }
    }
  }

  // Inline prose mentions when known character names are provided: 与[林尘]为敌
  if (knownNames.length >= 2) {
    final sections = text.split(RegExp(r'(?=^#{2,4}\s+)', multiLine: true));
    for (final sec in sections) {
      final firstLine = sec.trim().split('\n').first;
      final owner = _cleanCharName(firstLine);
      if (!knownNames.contains(owner)) continue;
      for (final other in knownNames) {
        if (other == owner || other.length < 2) continue;
        final relRe = RegExp('(?:与|和|对|被|向|跟)${RegExp.escape(other)}[^。；\n]{0,18}');
        final hit = relRe.firstMatch(sec);
        if (hit != null) {
          final snippet = hit.group(0)!.replaceAll(RegExp(r'^(与|和|对|被|向|跟)'), '').replaceFirst(other, '').trim();
          final label = snippet.replaceAll(RegExp(r'^[：:，,、是成为的]+'), '').trim();
          if (label.isNotEmpty) {
            addEdge(owner, other, label.length > 12 ? label.substring(0, 12) : label);
          }
        }
      }
    }
  }

  return applyRelationOverrides(edges.values.toList(), overrides);
}

List<CharacterCardItem> parseCharacterCards(
  String markdown, {
  List<Map<String, dynamic>> overrides = const [],
}) {
  final text = markdown.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();
  if (text.isEmpty) return const [];

  final rawCards = <CharacterCardItem>[];
  final sections = text.split(RegExp(r'(?=^#{2,4}\s+)', multiLine: true));
  String currentStance = '配角';

  for (final sec in sections) {
    final lines = sec.trim().split('\n');
    if (lines.isEmpty) continue;
    final header = lines.first.trim();
    if (!header.startsWith('#')) continue;
    final level = RegExp(r'^(#+)').firstMatch(header)?.group(1)?.length ?? 2;
    final headerTitle = stripMdInline(header);

    if (level == 2 && RegExp(r'正方|正派|主角阵营|反方|反派|敌对阵营|中立|第三方|配角').hasMatch(headerTitle)) {
      currentStance = _normalizeStance(headerTitle);
      // If the h2 itself also carries a character name after colon, keep processing.
      if (!RegExp(r'[：:]').hasMatch(headerTitle) && headerTitle.length <= 12) continue;
    }
    if (!_looksLikeCharacterHeader(headerTitle)) continue;

    final extracted = _extractCharNameAndSubtitle(headerTitle);
    final name = extracted.name;
    if (name.isEmpty || name.length > 10) continue;
    final traits = <String>[];
    final summaryParts = <String>[];
    var stance = currentStance;
    var role = extracted.subtitle;

    for (final rawLine in lines.skip(1)) {
      final l = stripMdInline(rawLine).replaceAll(RegExp(r'^[-*+]\s+'), '').trim();
      if (l.isEmpty) continue;
      if (RegExp(r'^(阵营|立场)[：:]').hasMatch(l)) {
        stance = _normalizeStance(l.replaceFirst(RegExp(r'^(阵营|立场)[：:]'), ''));
      } else if (RegExp(r'^(定位|身份|职责|角色定位)[：:]').hasMatch(l)) {
        role = l.replaceFirst(RegExp(r'^(定位|身份|职责|角色定位)[：:]'), '').trim();
      } else if (RegExp(r'^(性格|标签|特质|关键词|人设标签)[：:]').hasMatch(l)) {
        final rawTraits = l.replaceFirst(RegExp(r'^(性格|标签|特质|关键词|人设标签)[：:]'), '').trim();
        for (final t in rawTraits.split(RegExp(r'[、，,/｜|；;]'))) {
          final ct = t.trim();
          if (ct.isNotEmpty && ct.length <= 10 && traits.length < 6) traits.add(ct);
        }
      } else if (summaryParts.length < 2 && !l.startsWith('|')) {
        summaryParts.add(l);
      }
    }
    if (RegExp(r'(?:^|[（(\s·｜|])主角(?:$|[）)\s·｜|])').hasMatch(headerTitle) ||
        RegExp(r'(?:^|[（(\s·｜|])主角(?:$|[）)\s·｜|])').hasMatch(role)) {
      stance = '主角';
    } else if (headerTitle.contains('反派') || role.contains('反派')) {
      stance = '反方';
    }
    final normKey = _normalizeCharKey(name);
    if (rawCards.any((c) => _normalizeCharKey(c.name) == normKey)) continue;

    rawCards.add(CharacterCardItem(
      name: name,
      stance: stance,
      role: role,
      traits: traits,
      summary: summaryParts.join(' '),
      rawMarkdown: sec.trim(),
    ));
  }

  // Also parse 角色池 markdown table rows with isSelfProtagonist guard & dedupe
  final tableLines = text.split('\n');
  List<String> headers = [];
  for (var i = 0; i < tableLines.length; i++) {
    final line = tableLines[i].trim();
    if (!line.startsWith('|') || !line.endsWith('|')) {
      headers = [];
      continue;
    }
    final cells = line.split('|').map((c) => stripMdInline(c).trim()).toList();
    if (cells.length >= 2 && cells.first.isEmpty) cells.removeAt(0);
    if (cells.isNotEmpty && cells.last.isEmpty) cells.removeLast();
    if (cells.length < 2) continue;
    if (cells.every((c) => RegExp(r'^:?-{2,}:?$').hasMatch(c))) continue;
    if (headers.isEmpty) {
      headers = cells;
      continue;
    }
    if (!headers.first.contains('角色') && !headers.first.contains('姓名') && !headers.first.contains('名称')) {
      continue;
    }
    final parsedRow = _extractCharNameAndSubtitle(cells[0]);
    if (parsedRow.name.isEmpty || parsedRow.name.length > 14) continue;
    String colOf(RegExp re) {
      for (var ci = 1; ci < headers.length && ci < cells.length; ci++) {
        if (re.hasMatch(headers[ci])) return cells[ci];
      }
      return '';
    }
    final anchorVal = colOf(RegExp(r'源头|牵出|关联|出场'));
    final relVal = colOf(RegExp(r'当前关系阶段|关系阶段|关系|羁绊'));
    final powerVal = colOf(RegExp(r'战力|实力|境界'));
    final nodeVal = colOf(RegExp(r'复出|藏着用|节点|特征|说明'));
    final isSelfProt = RegExp(r'^[—\-–\s]*[（(]主角[）)]$').hasMatch(anchorVal);
    final key = _normalizeCharKey(parsedRow.name);
    if (rawCards.any((c) => _normalizeCharKey(c.name) == key)) {
      continue;
    }
    final stance = isSelfProt ? '主角' : _normalizeStance('$relVal $powerVal');
    final parts = <String>[];
    if (anchorVal.isNotEmpty && !RegExp(r'^[—\-–_~]+$').hasMatch(anchorVal)) parts.add('关联：$anchorVal');
    if (relVal.isNotEmpty && !RegExp(r'^[—\-–_~]+$').hasMatch(relVal)) parts.add('阶段：$relVal');
    if (powerVal.isNotEmpty && !RegExp(r'^[—\-–_~]+$').hasMatch(powerVal)) parts.add('战力：$powerVal');
    if (nodeVal.isNotEmpty && !RegExp(r'^[—\-–_~]+$').hasMatch(nodeVal)) parts.add('节点：$nodeVal');
    final traits = splitOutsideParens(relVal).where((t) => !_isJunkRelationChip(t)).take(4).toList();
    rawCards.add(CharacterCardItem(
      name: parsedRow.name,
      stance: stance,
      role: parsedRow.subtitle.isNotEmpty ? parsedRow.subtitle : (isSelfProt ? '主角' : '角色池'),
      traits: traits,
      summary: parts.join(' ｜ '),
      rawMarkdown: line,
    ));
  }

  final names = rawCards.map((c) => c.name).toList();
  final allEdges = parseRelationEdges(text, overrides: overrides, knownNames: names);

  return rawCards.map((c) {
    final rels = allEdges.where((e) => e.from == c.name || e.to == c.name).toList();
    return CharacterCardItem(
      name: c.name,
      stance: c.stance,
      role: c.role,
      traits: c.traits,
      summary: c.summary,
      rawMarkdown: c.rawMarkdown,
      relations: rels,
    );
  }).toList();
}

class VolumeTimelineEntry {
  final String title;
  final String skyLine;
  final String earthLine;
  final String summary;
  final String rawMarkdown;

  const VolumeTimelineEntry({
    required this.title,
    required this.skyLine,
    required this.earthLine,
    this.summary = '',
    this.rawMarkdown = '',
  });

  bool matchesQuery(String q) {
    final needle = q.trim().toLowerCase();
    if (needle.isEmpty) return true;
    return title.toLowerCase().contains(needle) ||
        skyLine.toLowerCase().contains(needle) ||
        earthLine.toLowerCase().contains(needle) ||
        summary.toLowerCase().contains(needle) ||
        rawMarkdown.toLowerCase().contains(needle);
  }
}

List<VolumeTimelineEntry> parseDualTimeline(String markdown) {
  final text = markdown.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();
  if (text.isEmpty) return const [];

  final sections = text.split(RegExp(r'(?=^#{1,3}\s+)', multiLine: true));
  final entries = <VolumeTimelineEntry>[];

  for (final sec in sections) {
    final lines = sec.trim().split('\n');
    if (lines.isEmpty) continue;
    final header = stripMdInline(lines.first);
    if (header.isEmpty) continue;
    final bodyLines = lines.skip(1).toList();
    final skyBuf = <String>[];
    final earthBuf = <String>[];
    final extraBuf = <String>[];
    var mode = 'none';

    for (final raw in bodyLines) {
      final t = raw.trim();
      if (t.isEmpty) continue;
      if (t.startsWith('|') && t.endsWith('|')) {
        if (RegExp(r'^\|[\s:\-|]+\|$').hasMatch(t)) continue;
        final cells = t.substring(1, t.length - 1).split('|').map(stripMdInline).toList();
        if (cells.length >= 2) {
          if (cells.length >= 3 && (cells[0].contains('卷') || cells[0].contains('阶段'))) {
            final vTitle = cells[0];
            final sky = cells[1];
            final earth = cells[2];
            if (!vTitle.contains('卷次') && !vTitle.contains('卷名') && vTitle != '阶段') {
              entries.add(VolumeTimelineEntry(
                title: vTitle,
                skyLine: sky,
                earthLine: earth,
                rawMarkdown: t,
              ));
            }
            continue;
          }
          final k = cells[0];
          final v = cells.skip(1).join(' / ');
          if (k.contains('天线') || k.contains('暗流') || k.contains('世界线')) {
            skyBuf.add(v);
          } else if (k.contains('地线') || k.contains('主线') || k.contains('主角线')) {
            earthBuf.add(v);
          }
          continue;
        }
      }
      final clean = stripMdInline(t).replaceAll(RegExp(r'^[-*+]\s+'), '').trim();
      if (RegExp(r'^(天线|世界暗流|暗线|宏观线)').hasMatch(clean)) {
        mode = 'sky';
        skyBuf.add(clean.replaceFirst(RegExp(r'^(天线|世界暗流|暗线|宏观线)[^：:]*[：:]?\s*'), '').trim());
      } else if (RegExp(r'^(地线|主角主线|明线|个人线)').hasMatch(clean)) {
        mode = 'earth';
        earthBuf.add(clean.replaceFirst(RegExp(r'^(地线|主角主线|明线|个人线)[^：:]*[：:]?\s*'), '').trim());
      } else {
        if (mode == 'sky') {
          skyBuf.add(clean);
        } else if (mode == 'earth') {
          earthBuf.add(clean);
        } else {
          extraBuf.add(clean);
        }
      }
    }
    if (skyBuf.isNotEmpty || earthBuf.isNotEmpty || (header.contains('卷') || header.contains('黄金三章'))) {
      entries.add(VolumeTimelineEntry(
        title: header,
        skyLine: skyBuf.where((e) => e.isNotEmpty).join('\n'),
        earthLine: earthBuf.where((e) => e.isNotEmpty).join('\n'),
        summary: extraBuf.take(3).join(' '),
        rawMarkdown: sec.trim(),
      ));
    }
  }
  return entries;
}

class StoryOutlineRow {
  final int? chapterNum;
  final String label;
  final String summary;

  const StoryOutlineRow({
    this.chapterNum,
    required this.label,
    required this.summary,
  });
}

class StoryCardItem {
  final String code;
  final String title;
  final String chapterRange;
  final int? startChapter;
  final int? endChapter;
  final String scale;
  final List<String> payoffItems;
  final List<StoryOutlineRow> outlineRows;
  final String rawMarkdown;

  const StoryCardItem({
    required this.code,
    required this.title,
    this.chapterRange = '',
    this.startChapter,
    this.endChapter,
    this.scale = '',
    this.payoffItems = const [],
    this.outlineRows = const [],
    this.rawMarkdown = '',
  });

  bool matchesQuery(String q) {
    final needle = q.trim().toLowerCase();
    if (needle.isEmpty) return true;
    if (title.toLowerCase().contains(needle)) return true;
    if (code.toLowerCase().contains(needle)) return true;
    if (chapterRange.toLowerCase().contains(needle)) return true;
    if (scale.toLowerCase().contains(needle)) return true;
    if (payoffItems.any((i) => i.toLowerCase().contains(needle))) return true;
    if (outlineRows.any((r) => r.label.toLowerCase().contains(needle) || r.summary.toLowerCase().contains(needle))) {
      return true;
    }
    return rawMarkdown.toLowerCase().contains(needle);
  }
}

List<StoryCardItem> parseVolumeStoryCards(String markdown) {
  final text = markdown.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();
  if (text.isEmpty) return const [];

  final sections = text.split(RegExp(r'(?=^#{2,4}\s+)', multiLine: true));
  final cards = <StoryCardItem>[];
  final rangeRe = RegExp(r'第\s*(\d+)\s*(?:[-~～至到]\s*第?\s*(\d+))?\s*章');
  final chLineRe = RegExp(r'^[-*+]?\s*(?:第\s*(\d+)\s*章)[：:·\s]*(.*)$');
  const letters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ';

  for (final sec in sections) {
    final lines = sec.trim().split('\n');
    if (lines.isEmpty) continue;
    final header = stripMdInline(lines.first);
    if (header.isEmpty) continue;
    if (!lines.first.trim().startsWith('#')) continue;
    if (RegExp(r'^(总览|说明|附录|目录)$').hasMatch(header)) continue;

    final cardMatch = RegExp(r'故事卡\s*([A-Za-z0-9]+)').firstMatch(header);
    final code = cardMatch != null
        ? cardMatch.group(1)!.toUpperCase()
        : (cards.length < letters.length ? letters[cards.length] : '${cards.length + 1}');

    final rangeMatch = rangeRe.firstMatch(sec);
    final startCh = rangeMatch != null ? int.tryParse(rangeMatch.group(1)!) : null;
    final endCh = rangeMatch != null && rangeMatch.group(2) != null
        ? int.tryParse(rangeMatch.group(2)!)
        : startCh;
    final rangeText = rangeMatch != null
        ? (endCh != null && endCh != startCh ? '第$startCh-$endCh章' : '第$startCh章')
        : '';

    var scale = '';
    final payoffItems = <String>[];
    final outlineRows = <StoryOutlineRow>[];

    for (final raw in lines.skip(1)) {
      final t = raw.trim();
      if (t.isEmpty) continue;
      final clean = stripMdInline(t).replaceAll(RegExp(r'^[-*+]\s+'), '').trim();
      if (RegExp(r'^(体量|规模|篇幅|预计篇幅)[：:]').hasMatch(clean)) {
        scale = clean.replaceFirst(RegExp(r'^(体量|规模|篇幅|预计篇幅)[：:]'), '').trim();
        continue;
      }
      if (RegExp(r'^(下幕变现物品|变现物品|收获|战利品|核心回报|钩子物品)[：:]').hasMatch(clean)) {
        final rawItems = clean.replaceFirst(RegExp(r'^(下幕变现物品|变现物品|收获|战利品|核心回报|钩子物品)[：:]'), '').trim();
        for (final it in rawItems.split(RegExp(r'[、，,/｜|；;]'))) {
          final ci = it.trim();
          if (ci.isNotEmpty && ci.length <= 20) payoffItems.add(ci);
        }
        continue;
      }
      final cm = chLineRe.firstMatch(clean);
      if (cm != null) {
        final n = int.tryParse(cm.group(1)!);
        final rest = cm.group(2)!.trim();
        outlineRows.add(StoryOutlineRow(
          chapterNum: n,
          label: '第$n章',
          summary: rest.isEmpty ? '章节细纲' : rest,
        ));
        continue;
      }
      if (t.startsWith('|') && t.endsWith('|') && !RegExp(r'^\|[\s:\-|]+\|$').hasMatch(t)) {
        final cells = t.substring(1, t.length - 1).split('|').map(stripMdInline).toList();
        if (cells.length >= 2) {
          final m = RegExp(r'(\d+)').firstMatch(cells[0]);
          if (cells[0].contains('章') && m != null) {
            final n = int.tryParse(m.group(1)!);
            outlineRows.add(StoryOutlineRow(
              chapterNum: n,
              label: cells[0],
              summary: cells.skip(1).join(' · '),
            ));
          }
        }
      }
    }

    cards.add(StoryCardItem(
      code: code,
      title: header,
      chapterRange: rangeText,
      startChapter: startCh,
      endChapter: endCh,
      scale: scale,
      payoffItems: payoffItems,
      outlineRows: outlineRows,
      rawMarkdown: sec.trim(),
    ));
  }
  return cards;
}

enum DiffSegmentType { same, added, removed }

class DiffSegment {
  final DiffSegmentType type;
  final String text;

  const DiffSegment({required this.type, required this.text});
}

List<DiffSegment> computeParagraphDiff(String beforeText, String afterText) {
  final a = beforeText
      .replaceAll('\r\n', '\n')
      .split('\n')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  final b = afterText
      .replaceAll('\r\n', '\n')
      .split('\n')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  if (a.isEmpty && b.isEmpty) return const [];

  final m = a.length;
  final n = b.length;
  // Cap DP table for very huge docs to keep mobile UI instant.
  if (m * n > 90000) {
    final bSet = b.toSet();
    final aSet = a.toSet();
    return [
      for (final line in a)
        if (!bSet.contains(line)) DiffSegment(type: DiffSegmentType.removed, text: line),
      for (final line in b)
        if (!aSet.contains(line)) DiffSegment(type: DiffSegmentType.added, text: line),
    ];
  }

  final dp = List.generate(m + 1, (_) => List<int>.filled(n + 1, 0));
  for (var i = m - 1; i >= 0; i--) {
    for (var j = n - 1; j >= 0; j--) {
      if (a[i] == b[j]) {
        dp[i][j] = dp[i + 1][j + 1] + 1;
      } else {
        dp[i][j] = math.max(dp[i + 1][j], dp[i][j + 1]);
      }
    }
  }

  final out = <DiffSegment>[];
  var i = 0, j = 0;
  while (i < m && j < n) {
    if (a[i] == b[j]) {
      out.add(DiffSegment(type: DiffSegmentType.same, text: a[i]));
      i++;
      j++;
    } else if (dp[i + 1][j] >= dp[i][j + 1]) {
      out.add(DiffSegment(type: DiffSegmentType.removed, text: a[i]));
      i++;
    } else {
      out.add(DiffSegment(type: DiffSegmentType.added, text: b[j]));
      j++;
    }
  }
  while (i < m) {
    out.add(DiffSegment(type: DiffSegmentType.removed, text: a[i++]));
  }
  while (j < n) {
    out.add(DiffSegment(type: DiffSegmentType.added, text: b[j++]));
  }
  return out;
}

class ChapterElementItem {
  final String name;
  final int count;
  const ChapterElementItem({required this.name, required this.count});
}

class ChapterConflictWarning {
  final String kind; // 'rename' | 'number_repeat'
  final String title;
  final String detail;
  const ChapterConflictWarning({required this.kind, required this.title, required this.detail});
}

class ChapterElementsReport {
  final List<ChapterElementItem> people;
  final List<ChapterElementItem> places;
  final List<ChapterElementItem> items;
  final List<String> events;
  final List<ChapterConflictWarning> warnings;
  final String continuityPrevEnd;
  final String continuityCurrStart;

  const ChapterElementsReport({
    this.people = const [],
    this.places = const [],
    this.items = const [],
    this.events = const [],
    this.warnings = const [],
    this.continuityPrevEnd = '',
    this.continuityCurrStart = '',
  });
}

final _skillSuffixRe = RegExp(r'(神功|剑法|刀法|拳法|掌法|功法|心法|剑诀|秘术|秘法|步法|身法|阵法|丹方|神通|绝学|禁术|领域|术|诀|经|典|境|期|重|层|阶)$');
final _nonPersonExact = <String>{
  '主角', '自己', '众人', '所有人', '大家', '他们', '她们', '我们', '你们', '那人', '此人',
  '对方', '旁人', '老者', '少年', '少女', '男子', '女子', '弟子', '长老', '掌门', '师父',
  '师兄', '师姐', '师弟', '师妹', '灵气', '灵力', '真气', '神识', '魂力', '气血', '修为',
  '功法', '阵法', '秘境', '丹药', '法宝', '飞剑', '宗门', '家族', '天下', '世界', '系统',
  '面板', '属性', '技能', '任务', '奖励', '时候', '突然', '然后', '不过', '如果', '已经',
  '虽然', '但是', '因为', '所以', '而且', '或者', '还是', '可以', '不能', '没有', '不是',
  '一个', '一些', '一声', '一道', '一阵', '一下', '目光', '脸色', '声音', '身影', '气息',
};

String _cleanContinuityLine(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return '';
  if (RegExp(r'^\|[\s:\-|]+\|$').hasMatch(s)) return '';
  if (RegExp(r'^(#{1,6}\s+|---+$|\*\*\*$|=+$)').hasMatch(s)) return '';
  if (s.startsWith('|') && s.endsWith('|')) {
    final cells = s.substring(1, s.length - 1).split('|').map(stripMdInline).where((c) => c.isNotEmpty).toList();
    if (cells.isEmpty) return '';
    if (cells.every((c) => RegExp(r'^(章节|标题|核心|目标|冲突|钩子|备注|阶段|内容|事件)$').hasMatch(c))) return '';
    s = cells.join(' · ');
  }
  return stripMdInline(s);
}

(String, String) buildContinuityStrip(String prevDraft, String currentDraft) {
  final prevLines = prevDraft.replaceAll('\r\n', '\n').split('\n').map(_cleanContinuityLine).where((e) => e.length >= 4).toList();
  final currLines = currentDraft.replaceAll('\r\n', '\n').split('\n').map(_cleanContinuityLine).where((e) => e.length >= 4).toList();
  final prevEnd = prevLines.isNotEmpty ? prevLines.last : '';
  final currStart = currLines.isNotEmpty ? currLines.first : '';
  return (
    prevEnd.length > 72 ? '...${prevEnd.substring(prevEnd.length - 72)}' : prevEnd,
    currStart.length > 72 ? '${currStart.substring(0, 72)}...' : currStart,
  );
}

ChapterElementsReport extractChapterElements({
  required String draft,
  String outline = '',
  String prevDraft = '',
  List<String> knownCharacters = const [],
}) {
  final combined = '$draft\n$outline';
  final peopleCount = <String, int>{};
  final placeCount = <String, int>{};
  final itemCount = <String, int>{};
  final events = <String>[];

  bool isValidPerson(String w) {
    final s = w.trim();
    if (s.length < 2 || s.length > 4) return false;
    if (_nonPersonExact.contains(s)) return false;
    if (_skillSuffixRe.hasMatch(s)) return false;
    if (RegExp(r'(城|镇|村|峰|谷|山|殿|阁|楼|塔|宗|派|院|府|坊|林|海|域|界|狱|窟|厅|室|房|街|巷)$').hasMatch(s)) return false;
    if (RegExp(r'(剑|刀|枪|斧|锤|钟|鼎|塔|印|符|丹|药|石|晶|珠|镜|玉|佩|环|戒|书|卷|图|盒|瓶|袋)$').hasMatch(s)) return false;
    return true;
  }

  // 1) Known characters from project character cards (highest precision)
  for (final rawName in knownCharacters) {
    final name = rawName.trim();
    if (name.length < 2 || _skillSuffixRe.hasMatch(name)) continue;
    final c = RegExp(RegExp.escape(name)).allMatches(combined).length;
    if (c > 0) peopleCount[name] = c;
  }

  // 2) Contextual person extraction (dialogue / action verbs), excluding skills
  final verbPersonRe = RegExp(r'([\u4e00-\u9fff]{2,3})(?:道|说|问|笑|冷哼|皱眉|开口|低声|沉声|点头|摇头|转身|抬头|看着|盯着|喝道|喊道)');
  for (final m in verbPersonRe.allMatches(draft)) {
    final cand = m.group(1)!;
    if (isValidPerson(cand) && !peopleCount.containsKey(cand)) {
      final c = RegExp(RegExp.escape(cand)).allMatches(draft).length;
      if (c >= 1) peopleCount[cand] = c;
    }
  }

  // 3) Places
  final placeRe = RegExp(r'([\u4e00-\u9fff]{2,5}(?:城|镇|村|峰|谷|殿|阁|楼|宗|派|院|府|坊|秘境|遗迹|黑市|广场|大殿|议事厅|练武场))');
  for (final m in placeRe.allMatches(combined)) {
    final pl = m.group(1)!;
    if (pl.startsWith('这') || pl.startsWith('那') || pl.startsWith('在') || pl.startsWith('到')) continue;
    placeCount[pl] = (placeCount[pl] ?? 0) + 1;
  }

  // 4) Items / artifacts / skills / pills
  final itemRe = RegExp(r'([\u4e00-\u9fff]{2,5}(?:丹|药|剑|刀|玉简|令牌|灵石|符箓|阵盘|法宝|丹方|残页|古镜|宝盒|秘籍|功法|剑诀|神通))');
  for (final m in itemRe.allMatches(combined)) {
    final it = m.group(1)!;
    if (it.startsWith('这') || it.startsWith('那') || it.startsWith('一') || it.startsWith('把')) continue;
    itemCount[it] = (itemCount[it] ?? 0) + 1;
  }

  // 5) Events (from outline bullets or high-action draft sentences)
  final eventSource = outline.trim().isNotEmpty ? outline : draft;
  for (final raw in eventSource.replaceAll('\r\n', '\n').split('\n')) {
    final clean = _cleanContinuityLine(raw).replaceAll(RegExp(r'^[-*+]\s+'), '').trim();
    if (clean.length < 6) continue;
    if (RegExp(r'(突破|斩杀|击退|伏击|交易|结盟|背叛|潜入|揭露|夺取|拍卖|考核|比试|围攻|救下|签约|逼宫|危机|反转|现身|开启)').hasMatch(clean)) {
      final ev = clean.length > 42 ? '${clean.substring(0, 42)}...' : clean;
      if (!events.contains(ev)) events.add(ev);
      if (events.length >= 6) break;
    }
  }

  // 6) Conflict warnings: genuine rename conflicts + repeated exact numbers (>=3x)
  final warnings = <ChapterConflictWarning>[];
  final seenRename = <String>{};
  for (final name in peopleCount.keys) {
    if (name.length == 2) continue;
    final surname = name[0];
    for (final other in peopleCount.keys) {
      if (other == name || other.length != name.length || other[0] != surname) continue;
      // Same surname, 3-char names differing by exactly 1 trailing char (possible typo/rename)
      if (name.length == 3 && name[1] == other[1] && name[2] != other[2]) {
        final pair = ([name, other]..sort()).join('|');
        if (seenRename.add(pair)) {
          warnings.add(ChapterConflictWarning(
            kind: 'rename',
            title: '疑似重名/改名：$name 与 $other',
            detail: '同姓且中间字相同，若非两人请统一称呼。',
          ));
        }
      }
    }
  }
  // Explicit rename markers in draft/outline
  for (final m in RegExp(r'([\u4e00-\u9fff]{2,4})(?:原名|又称|改名|化名)(?:为)?([\u4e00-\u9fff]{2,4})').allMatches(combined)) {
    final a = m.group(1)!;
    final b = m.group(2)!;
    final pair = ([a, b]..sort()).join('|');
    if (a != b && seenRename.add(pair)) {
      warnings.add(ChapterConflictWarning(
        kind: 'rename',
        title: '别名/改名记录：$a ↔ $b',
        detail: '文中同时出现原名与新名，注意视角一致性。',
      ));
    }
  }

  // Repeated exact numbers >= 3x (skip trivial 1-digit counters like 1个/2次)
  final numCounts = <String, int>{};
  final numRe = RegExp(r'(?<!第)(\d{2,}(?:\.\d+)?(?:块|枚|颗|张|件|柄|两|银|灵石|元|万|千|百|次|天|年|月|日|时辰|公里|里|米|丈|成|%|倍))');
  for (final m in numRe.allMatches(draft)) {
    final tok = m.group(1)!;
    numCounts[tok] = (numCounts[tok] ?? 0) + 1;
  }
  final repeatedNums = numCounts.entries.where((e) => e.value >= 3).toList()..sort((a, b) => b.value.compareTo(a.value));
  for (final e in repeatedNums.take(5)) {
    warnings.add(ChapterConflictWarning(
      kind: 'number_repeat',
      title: '精确数字重复：「${e.key}」×${e.value}',
      detail: '同一数字在本章重复出现 ${e.value} 次，建议核对是否账目冲突或刻意强调。',
    ));
  }

  List<ChapterElementItem> sortTop(Map<String, int> map, int cap) {
    final entries = map.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    return entries.take(cap).map((e) => ChapterElementItem(name: e.key, count: e.value)).toList();
  }

  final (prevEnd, currStart) = buildContinuityStrip(prevDraft, draft.isNotEmpty ? draft : outline);
  return ChapterElementsReport(
    people: sortTop(peopleCount, 12),
    places: sortTop(placeCount, 10),
    items: sortTop(itemCount, 12),
    events: events,
    warnings: warnings,
    continuityPrevEnd: prevEnd,
    continuityCurrStart: currStart,
  );
}
