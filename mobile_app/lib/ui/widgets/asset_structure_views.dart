import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../../models/app_models.dart';
import '../../services/asset_structure_parser.dart';
import '../../services/local_db_service.dart';
import '../theme/app_theme.dart';
import 'editorial_ui_kit.dart';

Color relationKindColor(BuildContext context, RelationKind kind) {
  return switch (kind) {
    RelationKind.hostile => AppTheme.qidianCrimson,
    RelationKind.ally => AppTheme.emeraldAccent,
    RelationKind.interest => AppTheme.warmAmber,
    RelationKind.secret => AppTheme.violetAccent,
    RelationKind.neutral => AppTheme.mutedOf(context),
  };
}

Color _stanceColor(BuildContext context, String stance) {
  if (stance.contains('正')) return AppTheme.emeraldAccent;
  if (stance.contains('反')) return AppTheme.qidianCrimson;
  if (stance.contains('中')) return AppTheme.warmAmber;
  return AppTheme.mutedOf(context);
}

Future<void> _openMarkdownDetailSheet(BuildContext context, String title, String markdown) {
  final surface = AppTheme.surfaceOf(context);
  final border = AppTheme.borderOf(context);
  final ink = AppTheme.inkOf(context);
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: surface,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
    builder: (ctx) => DraggableScrollableSheet(
      initialChildSize: 0.72,
      minChildSize: 0.4,
      maxChildSize: 0.94,
      expand: false,
      builder: (_, scrollCtrl) => Column(
        children: [
          Container(
            margin: const EdgeInsets.only(top: 10, bottom: 6),
            width: 36,
            height: 4,
            decoration: BoxDecoration(color: border, borderRadius: BorderRadius.circular(2)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 4, 12, 10),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    stripMdInline(title),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: ink),
                  ),
                ),
                IconButton(onPressed: () => Navigator.pop(ctx), icon: Icon(Icons.close, size: 20, color: AppTheme.mutedOf(ctx))),
              ],
            ),
          ),
          Divider(height: 1, thickness: 0.7, color: border),
          Expanded(
            child: SingleChildScrollView(
              controller: scrollCtrl,
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 28),
              child: EditorialMarkdownView(data: markdown, fontSize: 14, lineHeight: 1.75),
            ),
          ),
        ],
      ),
    ),
  );
}

class WorldOutlineView extends StatelessWidget {
  final String markdown;
  final String searchQuery;

  const WorldOutlineView({super.key, required this.markdown, this.searchQuery = ''});

  Widget _buildNode(BuildContext context, AssetOutlineNode node, int depth) {
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final border = AppTheme.borderOf(context);
    final surface = AppTheme.surfaceOf(context);
    final filteredKids = node.children.where((c) => c.matchesQuery(searchQuery)).toList();
    final preview = node.bodyLines
        .map(stripMdInline)
        .where((l) => l.isNotEmpty && !l.startsWith('|'))
        .take(2)
        .join(' · ');
    final isMatch = searchQuery.trim().isNotEmpty && node.title.toLowerCase().contains(searchQuery.trim().toLowerCase());

    return Padding(
      padding: EdgeInsets.only(left: depth > 0 ? 12 : 0, bottom: depth == 0 ? 8 : 4),
      child: Container(
        decoration: BoxDecoration(
          color: surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: isMatch ? AppTheme.accentOf(context) : border, width: isMatch ? 1.2 : 0.7),
        ),
        child: filteredKids.isEmpty
            ? InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => _openMarkdownDetailSheet(context, node.title, node.fullMarkdown),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(node.title, style: TextStyle(fontSize: depth == 0 ? 14 : 13.2, fontWeight: FontWeight.w700, color: ink)),
                            if (preview.isNotEmpty) ...[
                              const SizedBox(height: 3),
                              Text(preview, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: muted, height: 1.4)),
                            ],
                          ],
                        ),
                      ),
                      Icon(Icons.chevron_right_rounded, size: 18, color: muted),
                    ],
                  ),
                ),
              )
            : Theme(
                data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
                child: ExpansionTile(
                  initiallyExpanded: depth == 0 || searchQuery.trim().isNotEmpty,
                  tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                  childrenPadding: const EdgeInsets.fromLTRB(6, 0, 10, 10),
                  title: GestureDetector(
                    onTap: () => _openMarkdownDetailSheet(context, node.title, node.fullMarkdown),
                    child: Text(node.title, style: TextStyle(fontSize: depth == 0 ? 14.2 : 13.2, fontWeight: FontWeight.w700, color: ink)),
                  ),
                  subtitle: preview.isEmpty
                      ? null
                      : Text(preview, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11.5, color: muted)),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                        tooltip: '查看全文',
                        onPressed: () => _openMarkdownDetailSheet(context, node.title, node.fullMarkdown),
                        icon: Icon(Icons.open_in_new_rounded, size: 16, color: muted),
                      ),
                      const Icon(Icons.expand_more_rounded, size: 18),
                    ],
                  ),
                  children: [for (final k in filteredKids) _buildNode(context, k, depth + 1)],
                ),
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final nodes = parseWorldOutline(markdown).where((n) => n.matchesQuery(searchQuery)).toList();
    if (markdown.trim().isEmpty) {
      return EditorialEmptyState(icon: Icons.public_outlined, title: '世界观为空', message: '切换到「编辑」编写或点击 AI 补全设定');
    }
    if (nodes.isEmpty) {
      return EditorialEmptyState(icon: Icons.search_off_rounded, title: '未找到匹配条目', message: '试试清空筛选关键词');
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
      itemCount: nodes.length,
      itemBuilder: (ctx, i) => _buildNode(ctx, nodes[i], 0),
    );
  }
}

class CharacterCardsView extends StatelessWidget {
  final int projectId;
  final String markdown;
  final String searchQuery;
  final List<Map<String, dynamic>> relationOverrides;
  final VoidCallback onOverridesChanged;

  const CharacterCardsView({
    super.key,
    required this.projectId,
    required this.markdown,
    this.searchQuery = '',
    this.relationOverrides = const [],
    required this.onOverridesChanged,
  });

  void _openGraph(BuildContext context, List<CharacterCardItem> cards) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RelationGraphScreen(
          projectId: projectId,
          markdown: markdown,
          initialCards: cards,
          initialOverrides: relationOverrides,
          onOverridesChanged: onOverridesChanged,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final allCards = parseCharacterCards(markdown, overrides: relationOverrides);
    final cards = allCards.where((c) => c.matchesQuery(searchQuery)).toList();
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final surface = AppTheme.surfaceOf(context);
    final border = AppTheme.borderOf(context);

    if (markdown.trim().isEmpty) {
      return EditorialEmptyState(icon: Icons.people_outline_rounded, title: '人物卡为空', message: '切换到「编辑」编写或点击 AI 补全设定');
    }
    if (allCards.isEmpty) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
        child: EditorialMarkdownView(data: markdown, fontSize: 14, lineHeight: 1.75),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
      children: [
        EditorialCard(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          onTap: () => _openGraph(context, allCards),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(color: AppTheme.accentSoftOf(context), borderRadius: BorderRadius.circular(9)),
                alignment: Alignment.center,
                child: Icon(Icons.hub_outlined, size: 18, color: AppTheme.accentOf(context)),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('打开交互关系网', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink)),
                    Text('${allCards.length} 位角色 · 缩放拖拽查看敌对/盟友/利益/秘密连线，支持增改隐藏', style: TextStyle(fontSize: 11, color: muted)),
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, size: 18, color: muted),
            ],
          ),
        ),
        const SizedBox(height: 10),
        if (cards.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 32),
            child: Center(child: Text('未找到匹配角色', style: TextStyle(fontSize: 13, color: muted))),
          ),
        for (final c in cards) ...[
          Container(
            margin: const EdgeInsets.only(bottom: 9),
            decoration: BoxDecoration(color: surface, borderRadius: BorderRadius.circular(12), border: Border.all(color: border, width: 0.7)),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => _openMarkdownDetailSheet(context, c.name, c.rawMarkdown),
              child: Padding(
                padding: const EdgeInsets.all(13),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(c.name, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: ink)),
                        const SizedBox(width: 7),
                        EditorialBadge(label: c.stance, color: _stanceColor(context, c.stance)),
                        if (c.role.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Expanded(child: Text(c.role, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11.5, color: muted))),
                        ] else
                          const Spacer(),
                        Icon(Icons.chevron_right_rounded, size: 17, color: muted),
                      ],
                    ),
                    if (c.traits.isNotEmpty) ...[
                      const SizedBox(height: 7),
                      Wrap(
                        spacing: 5,
                        runSpacing: 5,
                        children: c.traits.map((tr) => Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(color: AppTheme.cardOf(context), borderRadius: BorderRadius.circular(5)),
                          child: Text(tr, style: TextStyle(fontSize: 11, color: AppTheme.secondaryInkOf(context))),
                        )).toList(),
                      ),
                    ],
                    if (c.summary.isNotEmpty) ...[
                      const SizedBox(height: 7),
                      Text(c.summary, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, height: 1.5, color: AppTheme.secondaryInkOf(context))),
                    ],
                    if (c.relations.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 5,
                        children: c.relations.take(5).map((r) {
                          final peer = r.from == c.name ? r.to : r.from;
                          final col = relationKindColor(context, r.kind);
                          return Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                            decoration: BoxDecoration(
                              color: col.withAlpha(20),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: col.withAlpha(90), width: 0.7),
                            ),
                            child: Text('$peer · ${r.label}', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: col)),
                          );
                        }).toList(),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _RelationEdgesPainter extends CustomPainter {
  final Map<String, Offset> positions;
  final List<RelationEdge> edges;
  final String? selectedNode;
  final Color Function(RelationKind) colorOf;
  final Color labelBg;

  _RelationEdgesPainter({
    required this.positions,
    required this.edges,
    required this.selectedNode,
    required this.colorOf,
    required this.labelBg,
  });

  void _drawDashedLine(Canvas canvas, Offset p1, Offset p2, Paint paint) {
    const dash = 8.0;
    const gap = 5.0;
    final total = (p2 - p1).distance;
    if (total <= 0) return;
    final dir = (p2 - p1) / total;
    var dist = 0.0;
    while (dist < total) {
      final end = math.min(dist + dash, total);
      canvas.drawLine(p1 + dir * dist, p1 + dir * end, paint);
      dist += dash + gap;
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    for (final e in edges) {
      final a = positions[e.from];
      final b = positions[e.to];
      if (a == null || b == null) continue;
      final focused = selectedNode == null || e.from == selectedNode || e.to == selectedNode;
      final baseCol = colorOf(e.kind);
      final paint = Paint()
        ..color = baseCol.withAlpha(focused ? 220 : 55)
        ..strokeWidth = focused ? 2.1 : 1.1
        ..style = PaintingStyle.stroke;
      if (relationKindIsDashed(e.kind)) {
        _drawDashedLine(canvas, a, b, paint);
      } else {
        canvas.drawLine(a, b, paint);
      }
      if (focused) {
        final mid = Offset((a.dx + b.dx) / 2, (a.dy + b.dy) / 2);
        final tp = TextPainter(
          text: TextSpan(text: e.label, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: baseCol)),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: 110);
        final rect = Rect.fromCenter(center: mid, width: tp.width + 10, height: tp.height + 4);
        canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(6)), Paint()..color = labelBg);
        tp.paint(canvas, Offset(mid.dx - tp.width / 2, mid.dy - tp.height / 2));
      }
    }
  }

  @override
  bool shouldRepaint(covariant _RelationEdgesPainter oldDelegate) =>
      oldDelegate.edges != edges || oldDelegate.selectedNode != selectedNode || oldDelegate.positions != positions;
}

class RelationGraphScreen extends StatefulWidget {
  final int projectId;
  final String markdown;
  final List<CharacterCardItem> initialCards;
  final List<Map<String, dynamic>> initialOverrides;
  final VoidCallback onOverridesChanged;

  const RelationGraphScreen({
    super.key,
    required this.projectId,
    required this.markdown,
    required this.initialCards,
    required this.initialOverrides,
    required this.onOverridesChanged,
  });

  @override
  State<RelationGraphScreen> createState() => _RelationGraphScreenState();
}

class _RelationGraphScreenState extends State<RelationGraphScreen> {
  late List<Map<String, dynamic>> _overrides;
  String? _selectedNode;

  @override
  void initState() {
    super.initState();
    _overrides = List<Map<String, dynamic>>.from(widget.initialOverrides);
  }

  List<RelationEdge> _currentEdges(List<String> names) =>
      parseRelationEdges(widget.markdown, overrides: _overrides, knownNames: names);

  Future<void> _persistOverrides(List<Map<String, dynamic>> next) async {
    setState(() => _overrides = next);
    await LocalDbService.instance.saveRelationOverrides(widget.projectId, next);
    widget.onOverridesChanged();
  }

  Future<void> _openEdgeEditor({required String from, String? to, RelationEdge? existing, required List<String> allNames}) async {
    final peers = allNames.where((n) => n != from).toList();
    var target = to ?? existing?.to ?? (peers.isNotEmpty ? peers.first : '');
    if (target == from && existing != null) target = existing.from;
    final labelCtrl = TextEditingController(text: existing?.label ?? '');
    var kind = existing?.kind ?? RelationKind.ally;
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppTheme.surfaceOf(context),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => Padding(
          padding: EdgeInsets.fromLTRB(18, 16, 18, MediaQuery.of(ctx).viewInsets.bottom + 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(existing == null ? '新增关系连线（$from）' : '编辑关系（${existing.from} ↔ ${existing.to}）', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: AppTheme.inkOf(ctx))),
              const SizedBox(height: 12),
              if (existing == null && peers.isNotEmpty)
                DropdownButtonFormField<String>(
                  initialValue: target.isNotEmpty ? target : peers.first,
                  decoration: const InputDecoration(labelText: '目标角色', isDense: true),
                  items: peers.map((n) => DropdownMenuItem(value: n, child: Text(n))).toList(),
                  onChanged: (v) => setSheet(() => target = v ?? target),
                ),
              const SizedBox(height: 10),
              TextField(controller: labelCtrl, decoration: const InputDecoration(labelText: '关系标签（如：宿敌/盟友/利益交换/暗中保护）', isDense: true)),
              const SizedBox(height: 12),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: RelationKind.values.map((k) => ChoiceChip(
                  label: Text(relationKindLabel(k), style: const TextStyle(fontSize: 12)),
                  selected: kind == k,
                  onSelected: (_) => setSheet(() => kind = k),
                )).toList(),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  if (existing != null)
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('隐藏此线', style: TextStyle(color: AppTheme.dangerRose)),
                    ),
                  const Spacer(),
                  EditorialPillButton(label: '取消', onTap: () => Navigator.pop(ctx)),
                  const SizedBox(width: 8),
                  EditorialPillButton(label: '保存', primary: true, onTap: () => Navigator.pop(ctx, true)),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (ok == null) {
      labelCtrl.dispose();
      return;
    }
    final edgeId = existing?.id ?? RelationEdge.makeEdgeId(from, target);
    final next = _overrides.where((m) => (m['id'] ?? '').toString() != edgeId).toList();
    if (ok == false && existing != null) {
      next.add(RelationEdge(id: edgeId, from: existing.from, to: existing.to, label: existing.label, kind: existing.kind, isHidden: true).toOverrideMap());
    } else if (ok == true && target.isNotEmpty) {
      final lbl = labelCtrl.text.trim().isEmpty ? relationKindLabel(kind) : labelCtrl.text.trim();
      next.add(RelationEdge(id: edgeId, from: from, to: target, label: lbl, kind: kind, isCustom: true).toOverrideMap());
    }
    labelCtrl.dispose();
    await _persistOverrides(next);
  }

  void _openNodeSheet(String name, List<RelationEdge> allEdges, List<String> allNames) {
    setState(() => _selectedNode = name);
    final connected = allEdges.where((e) => e.from == name || e.to == name).toList();
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppTheme.surfaceOf(context),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text('$name · 1-hop 关系（${connected.length}）', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: AppTheme.inkOf(ctx)))),
                EditorialPillButton(
                  label: '新增关系',
                  icon: Icons.add,
                  primary: true,
                  onTap: () {
                    Navigator.pop(ctx);
                    _openEdgeEditor(from: name, allNames: allNames);
                  },
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (connected.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 16),
                child: Text('暂无显式连线，点击右上角「新增关系」添加', style: TextStyle(fontSize: 13, color: AppTheme.mutedOf(ctx))),
              )
            else
              for (final e in connected)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(relationKindIsDashed(e.kind) ? Icons.more_horiz : Icons.horizontal_rule_rounded, color: relationKindColor(ctx, e.kind)),
                  title: Text(e.from == name ? e.to : e.from, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: AppTheme.inkOf(ctx))),
                  subtitle: Text('${relationKindLabel(e.kind)} · ${e.label}', style: TextStyle(fontSize: 12, color: relationKindColor(ctx, e.kind))),
                  trailing: IconButton(
                    icon: Icon(Icons.edit_outlined, size: 18, color: AppTheme.mutedOf(ctx)),
                    onPressed: () {
                      Navigator.pop(ctx);
                      _openEdgeEditor(from: e.from, to: e.to, existing: e, allNames: allNames);
                    },
                  ),
                ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final names = <String>{for (final c in widget.initialCards) c.name};
    final edges = _currentEdges(names.toList());
    for (final e in edges) {
      names.add(e.from);
      names.add(e.to);
    }
    final nodeList = names.toList();
    const canvasSize = Size(900, 900);
    final center = Offset(canvasSize.width / 2, canvasSize.height / 2);
    final radius = math.min(330.0, 140.0 + nodeList.length * 18.0);
    final positions = <String, Offset>{};
    for (var i = 0; i < nodeList.length; i++) {
      final angle = (2 * math.pi * i) / math.max(1, nodeList.length) - math.pi / 2;
      positions[nodeList[i]] = Offset(center.dx + radius * math.cos(angle), center.dy + radius * math.sin(angle));
    }
    final stanceByName = {for (final c in widget.initialCards) c.name: c.stance};

    return Scaffold(
      backgroundColor: AppTheme.canvasOf(context),
      appBar: AppBar(
        title: const Text('交互关系网', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        backgroundColor: AppTheme.surfaceOf(context),
        foregroundColor: AppTheme.inkOf(context),
        elevation: 0,
        actions: [
          if (_selectedNode != null)
            TextButton(onPressed: () => setState(() => _selectedNode = null), child: const Text('显示全部')),
          if (nodeList.length >= 2)
            IconButton(
              tooltip: '新增关系',
              onPressed: () => _openEdgeEditor(from: _selectedNode ?? nodeList.first, allNames: nodeList),
              icon: const Icon(Icons.add_link_rounded),
            ),
        ],
      ),
      body: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            color: AppTheme.surfaceOf(context),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [RelationKind.hostile, RelationKind.ally, RelationKind.interest, RelationKind.secret].map((k) {
                  final col = relationKindColor(context, k);
                  return Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: Row(
                      children: [
                        Container(width: 14, height: 2.5, color: col),
                        const SizedBox(width: 4),
                        Text('${relationKindLabel(k)}${relationKindIsDashed(k) ? '(虚线)' : '(实线)'}', style: TextStyle(fontSize: 11, color: col, fontWeight: FontWeight.w600)),
                      ],
                    ),
                  );
                }).toList(),
              ),
            ),
          ),
          Expanded(
            child: InteractiveViewer(
              constrained: false,
              boundaryMargin: const EdgeInsets.all(260),
              minScale: 0.45,
              maxScale: 2.6,
              child: SizedBox(
                width: canvasSize.width,
                height: canvasSize.height,
                child: Stack(
                  children: [
                    CustomPaint(
                      size: canvasSize,
                      painter: _RelationEdgesPainter(
                        positions: positions,
                        edges: edges,
                        selectedNode: _selectedNode,
                        colorOf: (k) => relationKindColor(context, k),
                        labelBg: AppTheme.surfaceOf(context).withAlpha(235),
                      ),
                    ),
                    for (final name in nodeList)
                      Positioned(
                        left: positions[name]!.dx - 44,
                        top: positions[name]!.dy - 24,
                        child: GestureDetector(
                          onTap: () => _openNodeSheet(name, edges, nodeList),
                          child: Container(
                            width: 88,
                            height: 48,
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            decoration: BoxDecoration(
                              color: AppTheme.surfaceOf(context),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: _selectedNode == name ? AppTheme.accentOf(context) : _stanceColor(context, stanceByName[name] ?? ''),
                                width: _selectedNode == name ? 2.4 : 1.4,
                              ),
                              boxShadow: const [BoxShadow(color: Color(0x14000000), blurRadius: 6, offset: Offset(0, 2))],
                            ),
                            child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: AppTheme.inkOf(context))),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class DualTimelineView extends StatelessWidget {
  final String markdown;
  final String searchQuery;

  const DualTimelineView({super.key, required this.markdown, this.searchQuery = ''});

  Widget _laneBox(BuildContext context, String label, String body, Color color) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: color.withAlpha(14),
        borderRadius: BorderRadius.circular(9),
        border: Border(left: BorderSide(color: color, width: 3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: color)),
          const SizedBox(height: 4),
          Text(body, style: TextStyle(fontSize: 12.8, height: 1.55, color: AppTheme.inkOf(context))),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final entries = parseDualTimeline(markdown).where((e) => e.matchesQuery(searchQuery)).toList();
    if (markdown.trim().isEmpty) {
      return EditorialEmptyState(icon: Icons.timeline_rounded, title: '总纲为空', message: '切换到「编辑」编写或点击 AI 补全设定');
    }
    if (entries.isEmpty) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
        child: EditorialMarkdownView(data: markdown, fontSize: 14, lineHeight: 1.75),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
      itemCount: entries.length,
      itemBuilder: (ctx, i) {
        final e = entries[i];
        return Container(
          margin: const EdgeInsets.only(bottom: 10),
          decoration: BoxDecoration(
            color: AppTheme.surfaceOf(ctx),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppTheme.borderOf(ctx), width: 0.7),
          ),
          child: Theme(
            data: Theme.of(ctx).copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              initiallyExpanded: i < 2 || searchQuery.trim().isNotEmpty,
              tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
              childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
              leading: Container(
                width: 26,
                height: 26,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: AppTheme.accentSoftOf(ctx), borderRadius: BorderRadius.circular(7)),
                child: Text('${i + 1}', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.accentOf(ctx))),
              ),
              title: Text(e.title, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: AppTheme.inkOf(ctx))),
              children: [
                if (e.skyLine.isNotEmpty) _laneBox(ctx, '天线 · 世界暗流', e.skyLine, AppTheme.violetAccent),
                if (e.skyLine.isNotEmpty && e.earthLine.isNotEmpty) const SizedBox(height: 8),
                if (e.earthLine.isNotEmpty) _laneBox(ctx, '地线 · 主角主线', e.earthLine, AppTheme.accentOf(ctx)),
                if (e.skyLine.isEmpty && e.earthLine.isEmpty && e.summary.isNotEmpty)
                  Text(e.summary, style: TextStyle(fontSize: 12.8, height: 1.55, color: AppTheme.secondaryInkOf(ctx))),
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: () => _openMarkdownDetailSheet(ctx, e.title, e.rawMarkdown),
                    icon: const Icon(Icons.open_in_new_rounded, size: 14),
                    label: const Text('查看本段原文', style: TextStyle(fontSize: 12)),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class VolumeStoryCardsView extends StatelessWidget {
  final String markdown;
  final String searchQuery;
  final List<Chapter> chapters;
  final ValueChanged<int?> onJumpToChapter;

  const VolumeStoryCardsView({
    super.key,
    required this.markdown,
    this.searchQuery = '',
    required this.chapters,
    required this.onJumpToChapter,
  });

  @override
  Widget build(BuildContext context) {
    final cards = parseVolumeStoryCards(markdown).where((c) => c.matchesQuery(searchQuery)).toList();
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final accent = AppTheme.accentOf(context);
    if (markdown.trim().isEmpty) {
      return EditorialEmptyState(icon: Icons.layers_outlined, title: '分卷细纲为空', message: '切换到「编辑」编写或点击 AI 补全设定');
    }
    if (cards.isEmpty) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
        child: EditorialMarkdownView(data: markdown, fontSize: 14, lineHeight: 1.75),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
      itemCount: cards.length,
      itemBuilder: (ctx, i) {
        final c = cards[i];
        return Column(
          children: [
            Container(
              decoration: BoxDecoration(
                color: AppTheme.surfaceOf(ctx),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppTheme.borderOf(ctx), width: 0.7),
              ),
              padding: const EdgeInsets.all(13),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(color: accent, borderRadius: BorderRadius.circular(6)),
                        child: Text('卡 ${c.code}', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.onAccentOf(ctx))),
                      ),
                      const SizedBox(width: 8),
                      Expanded(child: Text(c.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: ink))),
                    ],
                  ),
                  const SizedBox(height: 7),
                  Wrap(
                    spacing: 6,
                    runSpacing: 5,
                    children: [
                      if (c.chapterRange.isNotEmpty) EditorialBadge(label: c.chapterRange, color: accent),
                      if (c.scale.isNotEmpty) EditorialBadge(label: '体量 ${c.scale}', color: muted),
                    ],
                  ),
                  if (c.payoffItems.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text('下幕变现物品', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: muted)),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 5,
                      runSpacing: 5,
                      children: c.payoffItems.map((it) => Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                        decoration: BoxDecoration(color: AppTheme.warmAmber.withAlpha(20), borderRadius: BorderRadius.circular(6)),
                        child: Text(it, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: AppTheme.warmAmber)),
                      )).toList(),
                    ),
                  ],
                  if (c.outlineRows.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Theme(
                      data: Theme.of(ctx).copyWith(dividerColor: Colors.transparent),
                      child: ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        childrenPadding: EdgeInsets.zero,
                        title: Text('章节细纲（${c.outlineRows.length} 条）', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppTheme.secondaryInkOf(ctx))),
                        children: [
                          for (final r in c.outlineRows)
                            ListTile(
                              dense: true,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 2),
                              title: Text('${r.label} · ${r.summary}', maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.3, color: ink)),
                              trailing: Icon(Icons.edit_note_rounded, size: 18, color: accent),
                              onTap: () => onJumpToChapter(r.chapterNum ?? c.startChapter),
                            ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      TextButton.icon(
                        onPressed: () => _openMarkdownDetailSheet(ctx, c.title, c.rawMarkdown),
                        icon: const Icon(Icons.article_outlined, size: 15),
                        label: const Text('全文', style: TextStyle(fontSize: 12)),
                      ),
                      const Spacer(),
                      EditorialPillButton(
                        label: c.startChapter != null ? '跳到第${c.startChapter}章' : '去写作台',
                        icon: Icons.edit_outlined,
                        primary: true,
                        onTap: () => onJumpToChapter(c.startChapter),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (i < cards.length - 1)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Icon(Icons.arrow_downward_rounded, size: 20, color: muted.withAlpha(180)),
              ),
          ],
        );
      },
    );
  }
}

Future<void> showSnapshotDiffSheet({
  required BuildContext context,
  required int projectId,
  required String assetType,
  required String assetLabel,
  required String currentContent,
  required Future<void> Function(String restoredContent) onRestore,
}) async {
  final db = LocalDbService.instance;
  var snaps = await db.listAssetSnapshots(projectId: projectId, assetType: assetType, limit: 28);
  if (!context.mounted) return;
  int? selectedId = snaps.isNotEmpty ? (snaps.first['id'] as num?)?.toInt() : null;

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppTheme.surfaceOf(context),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheet) {
        final border = AppTheme.borderOf(ctx);
        final ink = AppTheme.inkOf(ctx);
        final muted = AppTheme.mutedOf(ctx);
        final selectedSnap = snaps.cast<Map<String, dynamic>?>().firstWhere(
          (s) => (s?['id'] as num?)?.toInt() == selectedId,
          orElse: () => null,
        );
        final snapText = (selectedSnap?['content'] ?? '').toString();
        final diff = selectedSnap == null ? const <DiffSegment>[] : computeParagraphDiff(snapText, currentContent);
        final addedCount = diff.where((d) => d.type == DiffSegmentType.added).length;
        final removedCount = diff.where((d) => d.type == DiffSegmentType.removed).length;

        return DraggableScrollableSheet(
          initialChildSize: 0.78,
          minChildSize: 0.45,
          maxChildSize: 0.94,
          expand: false,
          builder: (_, scrollCtrl) => Column(
            children: [
              Container(margin: const EdgeInsets.only(top: 10, bottom: 6), width: 36, height: 4, decoration: BoxDecoration(color: border, borderRadius: BorderRadius.circular(2))),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 12, 8),
                child: Row(
                  children: [
                    Expanded(child: Text('$assetLabel · 历史快照（${snaps.length}/28）', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: ink))),
                    EditorialPillButton(
                      label: '存快照',
                      icon: Icons.bookmark_add_outlined,
                      onTap: currentContent.trim().isEmpty
                          ? null
                          : () async {
                              await db.saveAssetSnapshot(projectId: projectId, assetType: assetType, content: currentContent, reason: 'manual');
                              final fresh = await db.listAssetSnapshots(projectId: projectId, assetType: assetType, limit: 28);
                              setSheet(() {
                                snaps = fresh;
                                selectedId = fresh.isNotEmpty ? (fresh.first['id'] as num?)?.toInt() : null;
                              });
                            },
                    ),
                    IconButton(onPressed: () => Navigator.pop(ctx), icon: Icon(Icons.close, size: 20, color: muted)),
                  ],
                ),
              ),
              if (snaps.isNotEmpty)
                SizedBox(
                  height: 44,
                  child: ListView.separated(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    scrollDirection: Axis.horizontal,
                    itemCount: snaps.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 6),
                    itemBuilder: (_, i) {
                      final s = snaps[i];
                      final id = (s['id'] as num?)?.toInt();
                      final ts = (s['created_at'] ?? '').toString();
                      final shortTs = ts.length >= 16 ? ts.substring(5, 16) : ts;
                      return ChoiceChip(
                        label: Text('${s['title'] ?? '快照'} · $shortTs', style: const TextStyle(fontSize: 11)),
                        selected: id == selectedId,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) => setSheet(() => selectedId = id),
                      );
                    },
                  ),
                ),
              Divider(height: 12, thickness: 0.7, color: border),
              if (selectedSnap != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Row(
                    children: [
                      Text('当前对比快照：', style: TextStyle(fontSize: 11.5, color: muted)),
                      Text('+$addedCount 段', style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppTheme.emeraldAccent)),
                      const SizedBox(width: 8),
                      Text('-$removedCount 段', style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppTheme.dangerRose)),
                      const Spacer(),
                      EditorialPillButton(
                        label: '恢复此快照',
                        icon: Icons.restore_rounded,
                        primary: true,
                        onTap: () async {
                          final restored = await db.restoreAssetSnapshotWithBackup(
                            projectId: projectId,
                            assetType: assetType,
                            snapshotId: selectedId!,
                            currentContent: currentContent,
                          );
                          if (restored != null) {
                            await onRestore(restored);
                            if (ctx.mounted) Navigator.pop(ctx);
                          }
                        },
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: snaps.isEmpty
                    ? EditorialEmptyState(icon: Icons.history_rounded, title: '暂无历史快照', message: '点击右上角「存快照」，AI 覆盖前也会自动留存')
                    : ListView.builder(
                        controller: scrollCtrl,
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                        itemCount: diff.length,
                        itemBuilder: (_, i) {
                          final d = diff[i];
                          final bg = d.type == DiffSegmentType.added
                              ? AppTheme.emeraldAccent.withAlpha(24)
                              : (d.type == DiffSegmentType.removed ? AppTheme.dangerRose.withAlpha(24) : Colors.transparent);
                          final fg = d.type == DiffSegmentType.added
                              ? AppTheme.emeraldAccent
                              : (d.type == DiffSegmentType.removed ? AppTheme.dangerRose : AppTheme.secondaryInkOf(ctx));
                          final prefix = d.type == DiffSegmentType.added ? '+ ' : (d.type == DiffSegmentType.removed ? '- ' : '  ');
                          return Container(
                            margin: const EdgeInsets.only(bottom: 4),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(6)),
                            child: Text('$prefix${d.text}', style: TextStyle(fontSize: 12.6, height: 1.5, color: fg)),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    ),
  );
}

Future<void> showCrossProjectSearchSheet({
  required BuildContext context,
  int? activeProjectId,
  required void Function(Map<String, dynamic> hit) onSelectHit,
}) async {
  final db = LocalDbService.instance;
  final ctrl = TextEditingController();
  var hits = <Map<String, dynamic>>[];
  var scopeFilter = 'all';
  var onlyCurrent = false;
  var searching = false;

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppTheme.surfaceOf(context),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheet) {
        Future<void> runSearch(String q) async {
          if (q.trim().isEmpty) {
            setSheet(() => hits = const []);
            return;
          }
          setSheet(() => searching = true);
          final rows = await db.searchAcrossProject(query: q, projectId: onlyCurrent ? activeProjectId : null, limit: 60);
          setSheet(() {
            hits = rows;
            searching = false;
          });
        }

        final visible = scopeFilter == 'all' ? hits : hits.where((h) => h['scope'] == scopeFilter).toList();
        final border = AppTheme.borderOf(ctx);
        final ink = AppTheme.inkOf(ctx);
        final muted = AppTheme.mutedOf(ctx);

        return DraggableScrollableSheet(
          initialChildSize: 0.82,
          minChildSize: 0.48,
          maxChildSize: 0.94,
          expand: false,
          builder: (_, scrollCtrl) => Column(
            children: [
              Container(margin: const EdgeInsets.only(top: 10, bottom: 6), width: 36, height: 4, decoration: BoxDecoration(color: border, borderRadius: BorderRadius.circular(2))),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 12, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: ctrl,
                        autofocus: true,
                        textInputAction: TextInputAction.search,
                        onSubmitted: runSearch,
                        onChanged: (v) {
                          if (v.trim().length >= 2) runSearch(v);
                          if (v.trim().isEmpty) setSheet(() => hits = const []);
                        },
                        decoration: InputDecoration(
                          hintText: '跨项目检索章节 / 设定 / 快照…',
                          prefixIcon: const Icon(Icons.search_rounded, size: 19),
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(vertical: 10),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide(color: border)),
                        ),
                      ),
                    ),
                    IconButton(onPressed: () => Navigator.pop(ctx), icon: Icon(Icons.close, size: 20, color: muted)),
                  ],
                ),
              ),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    for (final item in const [('all', '全部'), ('chapter', '章节'), ('asset', '设定'), ('snapshot', '快照')])
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: Text(item.$2, style: const TextStyle(fontSize: 11.5)),
                          selected: scopeFilter == item.$1,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => setSheet(() => scopeFilter = item.$1),
                        ),
                      ),
                    if (activeProjectId != null)
                      FilterChip(
                        label: const Text('仅本书', style: TextStyle(fontSize: 11.5)),
                        selected: onlyCurrent,
                        visualDensity: VisualDensity.compact,
                        onSelected: (v) {
                          setSheet(() => onlyCurrent = v);
                          runSearch(ctrl.text);
                        },
                      ),
                  ],
                ),
              ),
              Divider(height: 12, thickness: 0.7, color: border),
              Expanded(
                child: searching
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : visible.isEmpty
                        ? EditorialEmptyState(icon: Icons.manage_search_rounded, title: ctrl.text.trim().isEmpty ? '输入关键词开始检索' : '未找到匹配结果', message: '本地 SQLite 零 token 检索章节正文、细纲、设定集与历史快照')
                        : ListView.separated(
                            controller: scrollCtrl,
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                            itemCount: visible.length,
                            separatorBuilder: (_, __) => Divider(height: 1, thickness: 0.6, color: border),
                            itemBuilder: (_, i) {
                              final h = visible[i];
                              final sc = (h['scope'] ?? '').toString();
                              final badge = sc == 'chapter' ? '章节' : (sc == 'snapshot' ? '快照' : '设定');
                              final col = sc == 'chapter' ? AppTheme.accentOf(ctx) : (sc == 'snapshot' ? AppTheme.violetAccent : AppTheme.emeraldAccent);
                              return ListTile(
                                contentPadding: const EdgeInsets.symmetric(vertical: 4),
                                title: Row(
                                  children: [
                                    EditorialBadge(label: badge, color: col),
                                    const SizedBox(width: 6),
                                    Expanded(child: Text((h['title'] ?? '').toString(), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink))),
                                  ],
                                ),
                                subtitle: Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: Text((h['snippet'] ?? '').toString(), maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, height: 1.45, color: muted)),
                                ),
                                onTap: () {
                                  Navigator.pop(ctx);
                                  onSelectHit(h);
                                },
                              );
                            },
                          ),
              ),
            ],
          ),
        );
      },
    ),
  );
  ctrl.dispose();
}

Future<void> showChapterElementsSheet({
  required BuildContext context,
  required String chapterTitle,
  required ChapterElementsReport report,
}) {
  Widget chipGroup(BuildContext ctx, String label, List<ChapterElementItem> items, Color color) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('$label（${items.length}）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.mutedOf(ctx))),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: items.map((it) => Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(color: color.withAlpha(18), borderRadius: BorderRadius.circular(7), border: Border.all(color: color.withAlpha(75), width: 0.7)),
              child: Text('${it.name}${it.count > 1 ? ' ×${it.count}' : ''}', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color)),
            )).toList(),
          ),
        ],
      ),
    );
  }

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppTheme.surfaceOf(context),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
    builder: (ctx) => DraggableScrollableSheet(
      initialChildSize: 0.68,
      minChildSize: 0.4,
      maxChildSize: 0.92,
      expand: false,
      builder: (_, scrollCtrl) => Column(
        children: [
          Container(margin: const EdgeInsets.only(top: 10, bottom: 6), width: 36, height: 4, decoration: BoxDecoration(color: AppTheme.borderOf(ctx), borderRadius: BorderRadius.circular(2))),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 4, 12, 8),
            child: Row(
              children: [
                Expanded(child: Text('本章要素（零 token）· $chapterTitle', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: AppTheme.inkOf(ctx)))),
                IconButton(onPressed: () => Navigator.pop(ctx), icon: Icon(Icons.close, size: 20, color: AppTheme.mutedOf(ctx))),
              ],
            ),
          ),
          Divider(height: 1, thickness: 0.7, color: AppTheme.borderOf(ctx)),
          Expanded(
            child: ListView(
              controller: scrollCtrl,
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 28),
              children: [
                if (report.continuityPrevEnd.isNotEmpty || report.continuityCurrStart.isNotEmpty) ...[
                  Container(
                    padding: const EdgeInsets.all(11),
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(color: AppTheme.cardOf(ctx), borderRadius: BorderRadius.circular(10)),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('衔接条', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppTheme.accentOf(ctx))),
                        if (report.continuityPrevEnd.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text('上章收尾：${report.continuityPrevEnd}', style: TextStyle(fontSize: 12.2, height: 1.45, color: AppTheme.secondaryInkOf(ctx))),
                        ],
                        if (report.continuityCurrStart.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text('本章起笔：${report.continuityCurrStart}', style: TextStyle(fontSize: 12.2, height: 1.45, color: AppTheme.inkOf(ctx))),
                        ],
                      ],
                    ),
                  ),
                ],
                if (report.warnings.isNotEmpty) ...[
                  Text('冲突预警（${report.warnings.length}）', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.dangerRose)),
                  const SizedBox(height: 6),
                  for (final w in report.warnings)
                    Container(
                      margin: const EdgeInsets.only(bottom: 7),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(color: AppTheme.dangerRose.withAlpha(16), borderRadius: BorderRadius.circular(9), border: Border.all(color: AppTheme.dangerRose.withAlpha(80), width: 0.7)),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(w.title, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: AppTheme.dangerRose)),
                          const SizedBox(height: 2),
                          Text(w.detail, style: TextStyle(fontSize: 11.8, color: AppTheme.secondaryInkOf(ctx))),
                        ],
                      ),
                    ),
                  const SizedBox(height: 10),
                ],
                chipGroup(ctx, '人物（已过滤功法/境界词）', report.people, AppTheme.accentOf(ctx)),
                chipGroup(ctx, '地点', report.places, AppTheme.emeraldAccent),
                chipGroup(ctx, '物品 / 功法', report.items, AppTheme.warmAmber),
                if (report.events.isNotEmpty) ...[
                  Text('关键事件（${report.events.length}）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.mutedOf(ctx))),
                  const SizedBox(height: 6),
                  for (final ev in report.events)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 5),
                      child: Text('· $ev', style: TextStyle(fontSize: 12.6, height: 1.45, color: AppTheme.inkOf(ctx))),
                    ),
                ],
                if (report.people.isEmpty && report.places.isEmpty && report.items.isEmpty && report.events.isEmpty && report.warnings.isEmpty)
                  EditorialEmptyState(icon: Icons.fact_check_outlined, title: '暂无可提取要素', message: '先写下本章细纲或正文片段再查看'),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
