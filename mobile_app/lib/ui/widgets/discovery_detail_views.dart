import 'package:flutter/material.dart';
import '../../services/local_db_service.dart';
import '../../services/rank_crawler_mobile_service.dart';
import '../../services/storage_export_service.dart';
import '../theme/app_theme.dart';
import 'adaptive_shell.dart';

/// Presents detail content adaptively:
/// - Large screens (tablet >= 840dp): Desktop-aligned wide Dialog modal.
/// - Small screens (phone < 840dp): Native full-screen pushed page with AppBar back button (no cramped popups).
Future<void> presentAdaptiveDetail({
  required BuildContext context,
  required String title,
  String? subtitle,
  Widget? headerTrailing,
  required Widget Function(BuildContext ctx, bool isDialog) bodyBuilder,
  Widget Function(BuildContext ctx, bool isDialog)? footerBuilder,
  double maxDialogWidth = 760,
  double maxDialogHeight = 760,
}) async {
  final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
  if (isWide) {
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final ink = AppTheme.inkOf(ctx);
        final muted = AppTheme.mutedOf(ctx);
        final border = AppTheme.borderOf(ctx);
        final cardBg = AppTheme.cardOf(ctx);
        return Dialog(
          insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxDialogWidth, maxHeight: maxDialogHeight),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
                  decoration: BoxDecoration(
                    color: cardBg,
                    border: Border(bottom: BorderSide(color: border)),
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.bold, color: ink),
                            ),
                            if (subtitle != null && subtitle.isNotEmpty) ...[
                              const SizedBox(height: 2),
                              Text(
                                subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11, color: muted),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (headerTrailing != null) headerTrailing,
                      IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                ),
                Flexible(child: bodyBuilder(ctx, true)),
                if (footerBuilder != null)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(border: Border(top: BorderSide(color: border))),
                    child: footerBuilder(ctx, true),
                  ),
              ],
            ),
          ),
        );
      },
    );
    return;
  }

  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (pageCtx) {
        final border = AppTheme.borderOf(pageCtx);
        final surface = AppTheme.surfaceOf(pageCtx);
        final ink = AppTheme.inkOf(pageCtx);
        return Scaffold(
          appBar: AppBar(
            titleSpacing: 0,
            backgroundColor: surface,
            foregroundColor: ink,
            bottom: PreferredSize(
              preferredSize: const Size.fromHeight(1),
              child: Divider(height: 1, thickness: 1, color: border),
            ),
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: ink),
                ),
                if (subtitle != null && subtitle.isNotEmpty)
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: AppTheme.mutedOf(pageCtx)),
                  ),
              ],
            ),
            actions: [if (headerTrailing != null) headerTrailing],
          ),
          body: bodyBuilder(pageCtx, false),
          bottomNavigationBar: footerBuilder == null
              ? null
              : Container(
                  decoration: BoxDecoration(
                    color: surface,
                    border: Border(top: BorderSide(color: border)),
                  ),
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: footerBuilder(pageCtx, false),
                    ),
                  ),
                ),
        );
      },
    ),
  );
}

/// Paginated reader reviews widget (shared by Tablet modals & Phone full-screen detail pages).
class MobileBookReviewsSection extends StatefulWidget {
  final String platform;
  final String bookId;

  const MobileBookReviewsSection({
    super.key,
    required this.platform,
    required this.bookId,
  });

  @override
  State<MobileBookReviewsSection> createState() => _MobileBookReviewsSectionState();
}

class _MobileBookReviewsSectionState extends State<MobileBookReviewsSection> {
  bool _expanded = false;
  bool _loading = false;
  bool _loadingMore = false;
  String _sort = 'hot';
  String _filter = 'all';
  List<MobileBookReview> _reviews = [];
  bool _hasMore = false;
  int _nextOffset = 0;
  int _totalRemote = 0;
  String _notice = '';

  Future<void> _fetch({bool reset = true}) async {
    if (reset) {
      setState(() {
        _loading = true;
        _notice = '';
      });
    } else {
      setState(() => _loadingMore = true);
    }
    try {
      final page = await RankCrawlerMobileService.instance.fetchBookReviews(
        platform: widget.platform,
        bookId: widget.bookId,
        offset: reset ? 0 : _nextOffset,
        sort: _sort,
      );
      if (!mounted) return;
      setState(() {
        if (reset) {
          _reviews = List<MobileBookReview>.from(page.reviews);
        } else {
          final seen = _reviews.map((r) => r.reviewId).toSet();
          for (final r in page.reviews) {
            if (seen.add(r.reviewId)) _reviews.add(r);
          }
        }
        _hasMore = page.hasMore;
        _nextOffset = page.nextOffset;
        _totalRemote = page.totalRemote > _totalRemote ? page.totalRemote : _totalRemote;
        _notice = page.notice;
      });
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadingMore = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final border = AppTheme.borderOf(context);
    final canvas = AppTheme.canvasOf(context);
    final cardBg = AppTheme.cardOf(context);

    final posCount = _reviews.where((r) => r.sentiment == 'positive').length;
    final negCount = _reviews.where((r) => r.sentiment == 'negative').length;
    final filtered = _filter == 'positive'
        ? _reviews.where((r) => r.sentiment == 'positive').toList()
        : _filter == 'negative'
            ? _reviews.where((r) => r.sentiment == 'negative').toList()
            : _reviews;

    return Container(
      decoration: BoxDecoration(
        color: canvas,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () {
              final next = !_expanded;
              setState(() => _expanded = next);
              if (next && _reviews.isEmpty && !_loading) {
                _fetch(reset: true);
              }
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Icon(Icons.forum_outlined, size: 15, color: muted),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _reviews.isNotEmpty
                          ? '读者真实书评与差评速览 (${_reviews.length} 条 · 好评 $posCount / 吐槽 $negCount)'
                          : '读者真实书评与差评速览',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: ink),
                    ),
                  ),
                  if (_expanded)
                    IconButton(
                      icon: _loading
                          ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2))
                          : Icon(Icons.refresh, size: 16, color: muted),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                      onPressed: _loading ? null : () => _fetch(reset: true),
                    ),
                  Text(_expanded ? '收起' : '展开查看', style: TextStyle(fontSize: 11.5, color: muted)),
                ],
              ),
            ),
          ),
          if (_expanded) ...[
            Divider(height: 1, color: border),
            Padding(
              padding: const EdgeInsets.all(10),
              child: _loading && _reviews.isEmpty
                  ? const Padding(
                      padding: EdgeInsets.symmetric(vertical: 14),
                      child: Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))),
                    )
                  : _reviews.isEmpty
                      ? Text(
                          _notice.isNotEmpty ? _notice : '暂未拉取到公开书评，可点击右上角刷新重试。',
                          style: TextStyle(fontSize: 12, color: muted, height: 1.5),
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Wrap(
                                  spacing: 4,
                                  children: [
                                    for (final f in [
                                      ('all', '全部 (${_reviews.length})'),
                                      ('positive', '好评 ($posCount)'),
                                      ('negative', '毒点吐槽 ($negCount)'),
                                    ])
                                      ChoiceChip(
                                        label: Text(f.$2, style: const TextStyle(fontSize: 10.5)),
                                        visualDensity: VisualDensity.compact,
                                        selected: _filter == f.$1,
                                        onSelected: (_) => setState(() => _filter = f.$1),
                                      ),
                                  ],
                                ),
                                Wrap(
                                  spacing: 4,
                                  children: [
                                    for (final sm in [('hot', '最热'), ('latest', '最新')])
                                      ChoiceChip(
                                        label: Text(sm.$2, style: const TextStyle(fontSize: 10.5)),
                                        visualDensity: VisualDensity.compact,
                                        selected: _sort == sm.$1,
                                        onSelected: (_) {
                                          if (_sort == sm.$1) return;
                                          setState(() => _sort = sm.$1);
                                          _fetch(reset: true);
                                        },
                                      ),
                                  ],
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            if (filtered.isEmpty)
                              Text('当前筛选分类下暂无书评。', style: TextStyle(fontSize: 12, color: muted))
                            else
                              ...filtered.map((rv) {
                                final isPos = rv.sentiment == 'positive';
                                final isNeg = rv.sentiment == 'negative';
                                final badgeColor = isNeg
                                    ? const Color(0xFFF43F5E)
                                    : isPos
                                        ? const Color(0xFF10B981)
                                        : muted;
                                return Container(
                                  margin: const EdgeInsets.only(bottom: 7),
                                  padding: const EdgeInsets.all(9),
                                  decoration: BoxDecoration(
                                    color: cardBg,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: border),
                                  ),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Wrap(
                                              spacing: 6,
                                              crossAxisAlignment: WrapCrossAlignment.center,
                                              children: [
                                                Text(rv.author, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: ink)),
                                                Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                                  decoration: BoxDecoration(
                                                    color: badgeColor.withAlpha(24),
                                                    borderRadius: BorderRadius.circular(4),
                                                    border: Border.all(color: badgeColor.withAlpha(90)),
                                                  ),
                                                  child: Text(
                                                    isNeg ? '吐槽/毒点' : isPos ? '好评' : '中评',
                                                    style: TextStyle(fontSize: 9.5, color: badgeColor, fontWeight: FontWeight.w600),
                                                  ),
                                                ),
                                                if (rv.rating > 0)
                                                  Text('${rv.rating.toStringAsFixed(rv.rating == rv.rating.roundToDouble() ? 0 : 1)}分',
                                                      style: const TextStyle(fontSize: 10.5, color: Color(0xFFF59E0B))),
                                              ],
                                            ),
                                          ),
                                          if (rv.likes > 0)
                                            Text('赞 ${rv.likes}', style: TextStyle(fontSize: 10.5, color: muted)),
                                        ],
                                      ),
                                      const SizedBox(height: 5),
                                      SelectableText(rv.content, style: TextStyle(fontSize: 12, height: 1.5, color: ink)),
                                    ],
                                  ),
                                );
                              }),
                            if (_hasMore)
                              OutlinedButton(
                                onPressed: _loadingMore ? null : () => _fetch(reset: false),
                                child: Text(
                                  _loadingMore
                                      ? '正在加载更多书评...'
                                      : '加载更多书评（已加载 ${_reviews.length} 条${_totalRemote > _reviews.length ? ' / 共 $_totalRemote+ 条' : ''}）',
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                              ),
                          ],
                        ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Online Free Chapter Reader + Pure TXT / TXT+书评 export (shared by Tablet & Phone).
class MobileChapterReaderBody extends StatefulWidget {
  final String platform;
  final String bookId;
  final String title;
  final String author;
  final String category;
  final String bookUrl;
  final ValueChanged<String> onToast;

  const MobileChapterReaderBody({
    super.key,
    required this.platform,
    required this.bookId,
    required this.title,
    required this.author,
    required this.category,
    required this.bookUrl,
    required this.onToast,
  });

  @override
  State<MobileChapterReaderBody> createState() => _MobileChapterReaderBodyState();
}

class _MobileChapterReaderBodyState extends State<MobileChapterReaderBody> {
  int _chapterLimit = 3;
  int _activeIndex = 0;
  bool _loading = true;
  bool _exporting = false;
  String _paperTheme = 'paper'; // 'paper' | 'sepia' | 'ink'
  double _fontSize = 16.0;
  List<MobileChapterSample> _chapters = [];
  final _scrollCtrl = ScrollController();

  @override
  void initState() {
    super.initState();
    _paperTheme = AppTheme.isDark ? 'ink' : 'paper';
    _load();
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final list = await RankCrawlerMobileService.instance.fetchFreeChapters(
      platform: widget.platform,
      bookId: widget.bookId,
      maxChapters: _chapterLimit,
    );
    if (!mounted) return;
    setState(() {
      _chapters = list;
      if (_activeIndex >= list.length) _activeIndex = 0;
      _loading = false;
    });
  }

  void _selectChapterIndex(int idx) {
    if (idx < 0 || idx >= _chapters.length) return;
    setState(() => _activeIndex = idx);
    if (_scrollCtrl.hasClients) {
      _scrollCtrl.animateTo(0, duration: const Duration(milliseconds: 220), curve: Curves.easeOut);
    }
  }

  Future<void> _showTocSheet() async {
    if (_chapters.isEmpty) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sCtx) {
        final ink = AppTheme.inkOf(sCtx);
        final muted = AppTheme.mutedOf(sCtx);
        final border = AppTheme.borderOf(sCtx);
        final card = AppTheme.cardOf(sCtx);
        return SafeArea(
          child: SizedBox(
            height: MediaQuery.of(sCtx).size.height * 0.62,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: Row(
                    children: [
                      Text('已加载免费正文（${_chapters.length} 章）', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: ink)),
                      const Spacer(),
                      for (final n in const [3, 10, 20])
                        Padding(
                          padding: const EdgeInsets.only(left: 4),
                          child: ChoiceChip(
                            label: Text('前$n章', style: const TextStyle(fontSize: 11)),
                            visualDensity: VisualDensity.compact,
                            selected: _chapterLimit == n,
                            onSelected: (_) {
                              Navigator.pop(sCtx);
                              if (_chapterLimit != n) {
                                setState(() => _chapterLimit = n);
                                _load();
                              }
                            },
                          ),
                        ),
                    ],
                  ),
                ),
                Divider(height: 1, color: border),
                Expanded(
                  child: ListView.separated(
                    padding: const EdgeInsets.all(12),
                    itemCount: _chapters.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 4),
                    itemBuilder: (_, i) {
                      final ch = _chapters[i];
                      final active = i == _activeIndex;
                      return Material(
                        color: active ? card : Colors.transparent,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                          side: BorderSide(color: active ? ink : Colors.transparent),
                        ),
                        child: ListTile(
                          dense: true,
                          title: Text(
                            ch.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                              color: ink,
                            ),
                          ),
                          trailing: Text('${ch.charCount}字', style: TextStyle(fontSize: 11, color: muted)),
                          onTap: () {
                            Navigator.pop(sCtx);
                            _selectChapterIndex(i);
                          },
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _export({required bool includeReviews}) async {
    if (_chapters.isEmpty || _exporting) return;
    setState(() => _exporting = true);
    try {
      final settings = await LocalDbService.instance.getSettings();
      List<MobileBookReview> reviews = const [];
      if (includeReviews) {
        final revPage = await RankCrawlerMobileService.instance.fetchBookReviews(
          platform: widget.platform,
          bookId: widget.bookId,
        );
        reviews = revPage.reviews;
      }
      final txt = RankCrawlerMobileService.buildExportText(
        title: widget.title,
        author: widget.author,
        category: widget.category,
        bookUrl: widget.bookUrl,
        chapters: _chapters,
        reviews: reviews,
        includeReviews: includeReviews,
      );
      final authorPart = widget.author.trim().isEmpty ? '未知作者' : widget.author.trim();
      final suffix = includeReviews ? '-含书评' : '';
      final fname = '${widget.title}-$authorPart-${_chapters.length}章$suffix.txt';
      final path = await StorageExportService.instance.savePlainTextFile(
        filename: fname,
        content: txt,
        customDirPath: settings.storageDirPath,
      );
      widget.onToast('已导出至：$path');
    } catch (e) {
      widget.onToast('导出失败：$e');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final border = AppTheme.borderOf(context);
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);

    final (Color readerOuter, Color readerCard, Color readerTitle, Color readerBody, Color readerSub, Color readerBorder) =
        switch (_paperTheme) {
      'sepia' => (
          AppTheme.sepiaOuter,
          AppTheme.sepiaCard,
          AppTheme.sepiaInk,
          AppTheme.sepiaBody,
          const Color(0xFF7E6E58),
          AppTheme.sepiaBorder,
        ),
      'ink' => (
          const Color(0xFF0C0C0D),
          const Color(0xFF141416),
          const Color(0xFFF4F4F5),
          const Color(0xFFD4D4D8),
          const Color(0xFF8B8B94),
          const Color(0xFF25252A),
        ),
      _ => (
          const Color(0xFFF5F5F2),
          const Color(0xFFFFFFFF),
          const Color(0xFF141413),
          const Color(0xFF262624),
          const Color(0xFF737370),
          const Color(0xFFE8E8E4),
        ),
    };

    return Column(
      children: [
        Container(
          padding: EdgeInsets.symmetric(horizontal: isWide ? 14 : 12, vertical: 8),
          decoration: BoxDecoration(
            color: surface,
            border: Border(bottom: BorderSide(color: border)),
          ),
          child: isWide
              ? Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    Wrap(
                      spacing: 4,
                      children: [
                        for (final n in const [3, 10, 20])
                          ChoiceChip(
                            label: Text('前$n章', style: const TextStyle(fontSize: 11)),
                            visualDensity: VisualDensity.compact,
                            selected: _chapterLimit == n,
                            onSelected: (_) {
                              if (_chapterLimit == n) return;
                              setState(() => _chapterLimit = n);
                              _load();
                            },
                          ),
                      ],
                    ),
                    Wrap(
                      spacing: 6,
                      children: [
                        OutlinedButton.icon(
                          onPressed: _chapters.isEmpty || _exporting ? null : () => _export(includeReviews: false),
                          style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4), minimumSize: Size.zero),
                          icon: const Icon(Icons.download, size: 14),
                          label: const Text('下载 TXT', style: TextStyle(fontSize: 11.5)),
                        ),
                        FilledButton.icon(
                          onPressed: _chapters.isEmpty || _exporting ? null : () => _export(includeReviews: true),
                          style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4), minimumSize: Size.zero),
                          icon: const Icon(Icons.forum_outlined, size: 14),
                          label: const Text('TXT+书评', style: TextStyle(fontSize: 11.5)),
                        ),
                      ],
                    ),
                  ],
                )
              : Row(
                  children: [
                    // Paper theme pills (aligned with Desktop ChapterReaderModal)
                    Container(
                      padding: const EdgeInsets.all(2),
                      decoration: BoxDecoration(
                        color: canvas,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: border),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final t in const [('paper', '素纸'), ('sepia', '宣纸'), ('ink', '墨夜')])
                            GestureDetector(
                              onTap: () => setState(() => _paperTheme = t.$1),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                decoration: BoxDecoration(
                                  color: _paperTheme == t.$1 ? ink : Colors.transparent,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  t.$2,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: _paperTheme == t.$1 ? FontWeight.w600 : FontWeight.w500,
                                    color: _paperTheme == t.$1 ? AppTheme.onAccentOf(context) : muted,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    // Font size controls
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => setState(() => _fontSize = (_fontSize - 1).clamp(13.0, 22.0)),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                        child: Text('A-', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ink)),
                      ),
                    ),
                    Text('${_fontSize.round()}', style: TextStyle(fontSize: 11, color: muted)),
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => setState(() => _fontSize = (_fontSize + 1).clamp(13.0, 22.0)),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                        child: Text('A+', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ink)),
                      ),
                    ),
                    const Spacer(),
                    PopupMenuButton<String>(
                      tooltip: '导出与抓取范围',
                      enabled: !_exporting,
                      onSelected: (v) {
                        if (v == 'txt') _export(includeReviews: false);
                        if (v == 'txt_rev') _export(includeReviews: true);
                        if (v == 'c3' || v == 'c10' || v == 'c20') {
                          final n = int.parse(v.substring(1));
                          if (_chapterLimit != n) {
                            setState(() => _chapterLimit = n);
                            _load();
                          }
                        }
                      },
                      itemBuilder: (_) => [
                        const PopupMenuItem(value: 'txt', child: Text('下载纯正文 TXT', style: TextStyle(fontSize: 13))),
                        const PopupMenuItem(value: 'txt_rev', child: Text('下载 TXT + 书评', style: TextStyle(fontSize: 13))),
                        const PopupMenuDivider(),
                        PopupMenuItem(value: 'c3', child: Text('抓取前 3 章${_chapterLimit == 3 ? ' ✓' : ''}', style: const TextStyle(fontSize: 13))),
                        PopupMenuItem(value: 'c10', child: Text('抓取前 10 章${_chapterLimit == 10 ? ' ✓' : ''}', style: const TextStyle(fontSize: 13))),
                        PopupMenuItem(value: 'c20', child: Text('抓取前 20 章${_chapterLimit == 20 ? ' ✓' : ''}', style: const TextStyle(fontSize: 13))),
                      ],
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                        decoration: BoxDecoration(
                          color: ink,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_exporting)
                              SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(strokeWidth: 1.8, color: AppTheme.onAccentOf(context)),
                              )
                            else
                              Icon(Icons.download_rounded, size: 13.5, color: AppTheme.onAccentOf(context)),
                            const SizedBox(width: 4),
                            Text('导出', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: AppTheme.onAccentOf(context))),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
        ),
        if (_loading)
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.2)),
                  const SizedBox(height: 12),
                  Text(
                    widget.platform == 'qidian'
                        ? '正在拉取起点免费正文（自动走高速通道）...'
                        : '正在拉取免费章节正文...',
                    style: TextStyle(fontSize: 12.5, color: muted),
                  ),
                ],
              ),
            ),
          )
        else if (_chapters.isEmpty)
          Expanded(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.platform == 'qidian'
                          ? '暂未拉取到起点公开免费章节（可能触发站点临时验证或网络较慢），请点击重试。'
                          : '暂未拉取到本书公开免费章节，请检查网络后重试。',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.5, color: muted, height: 1.6),
                    ),
                    const SizedBox(height: 14),
                    FilledButton.icon(
                      onPressed: _load,
                      icon: const Icon(Icons.refresh, size: 15),
                      label: const Text('重新抓取章节', style: TextStyle(fontSize: 12.5)),
                    ),
                  ],
                ),
              ),
            ),
          )
        else ...[
          if (isWide) ...[
            SizedBox(
              height: 40,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                itemCount: _chapters.length,
                separatorBuilder: (_, __) => const SizedBox(width: 6),
                itemBuilder: (_, i) => ChoiceChip(
                  label: Text(_chapters[i].title, style: const TextStyle(fontSize: 11)),
                  visualDensity: VisualDensity.compact,
                  selected: _activeIndex == i,
                  onSelected: (_) => _selectChapterIndex(i),
                ),
              ),
            ),
            Divider(height: 1, color: border),
          ],
          Expanded(
            child: Container(
              color: readerOuter,
              child: SingleChildScrollView(
                controller: _scrollCtrl,
                padding: EdgeInsets.symmetric(horizontal: isWide ? 24 : 12, vertical: isWide ? 18 : 14),
                child: Container(
                  padding: EdgeInsets.symmetric(horizontal: isWide ? 28 : 18, vertical: isWide ? 24 : 22),
                  decoration: BoxDecoration(
                    color: readerCard,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: readerBorder),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        _chapters[_activeIndex].title,
                        textAlign: isWide ? TextAlign.left : TextAlign.center,
                        style: TextStyle(
                          fontSize: isWide ? 18 : 18.5,
                          fontWeight: FontWeight.w700,
                          color: readerTitle,
                          height: 1.35,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '${widget.title}${widget.author.isNotEmpty ? ' · ${widget.author}' : ''} · ${_chapters[_activeIndex].charCount} 字',
                        textAlign: isWide ? TextAlign.left : TextAlign.center,
                        style: TextStyle(fontSize: 11.5, color: readerSub),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        child: Divider(height: 1, color: readerBorder),
                      ),
                      SelectableText(
                        _chapters[_activeIndex].content,
                        style: TextStyle(
                          fontSize: _fontSize,
                          height: 1.9,
                          color: readerBody,
                          letterSpacing: 0.2,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (!isWide)
            Container(
              decoration: BoxDecoration(
                color: surface,
                border: Border(top: BorderSide(color: border)),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Row(
                    children: [
                      OutlinedButton.icon(
                        onPressed: _activeIndex > 0 ? () => _selectChapterIndex(_activeIndex - 1) : null,
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                          minimumSize: Size.zero,
                        ),
                        icon: const Icon(Icons.chevron_left, size: 16),
                        label: const Text('上一章', style: TextStyle(fontSize: 12)),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: _showTocSheet,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                            decoration: BoxDecoration(
                              color: canvas,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: border),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(Icons.format_list_bulleted, size: 15, color: ink),
                                const SizedBox(width: 5),
                                Text(
                                  '目录 ${_activeIndex + 1}/${_chapters.length}',
                                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ink),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: _activeIndex < _chapters.length - 1 ? () => _selectChapterIndex(_activeIndex + 1) : null,
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                          minimumSize: Size.zero,
                        ),
                        icon: const Icon(Icons.chevron_right, size: 16),
                        label: const Text('下一章', style: TextStyle(fontSize: 12)),
                      ),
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
