import 'package:flutter/material.dart';
import '../../services/local_db_service.dart';
import '../../services/rank_crawler_mobile_service.dart';
import '../../services/storage_export_service.dart';
import '../theme/app_theme.dart';
import 'adaptive_shell.dart';
import 'editorial_ui_kit.dart';

/// Presents detail content adaptively:
/// - Large screens (tablet >= 840dp): Desktop-aligned wide Dialog modal.
/// - Small screens (phone < 840dp): Native full-screen pushed page with AppBar back button (no cramped popups).
Future<void> presentAdaptiveDetail({
  required BuildContext context,
  required String title,
  String? subtitle,
  Widget? headerTrailing,
  required Widget Function(BuildContext ctx, bool isDialog) bodyBuilder,
  Widget? Function(BuildContext ctx, bool isDialog)? footerBuilder,
  double maxDialogWidth = 760,
  double maxDialogHeight = 760,
  bool immersivePhone = false,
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
                  Builder(
                    builder: (fCtx) {
                      final fWidget = footerBuilder(fCtx, true);
                      if (fWidget == null) return const SizedBox.shrink();
                      return Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        decoration: BoxDecoration(border: Border(top: BorderSide(color: border))),
                        child: fWidget,
                      );
                    },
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
        if (immersivePhone) {
          return Scaffold(
            backgroundColor: AppTheme.canvasOf(pageCtx),
            body: bodyBuilder(pageCtx, false),
          );
        }
        final border = AppTheme.borderOf(pageCtx);
        final surface = AppTheme.surfaceOf(pageCtx);
        final ink = AppTheme.inkOf(pageCtx);
        final phoneFooter = footerBuilder?.call(pageCtx, false);
        return Scaffold(
          backgroundColor: AppTheme.canvasOf(pageCtx),
          appBar: AppBar(
            titleSpacing: 0,
            backgroundColor: surface,
            foregroundColor: ink,
            bottom: PreferredSize(
              preferredSize: const Size.fromHeight(0.8),
              child: Divider(height: 0.8, thickness: 0.8, color: border),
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
          bottomNavigationBar: phoneFooter == null
              ? null
              : Container(
                  decoration: BoxDecoration(
                    color: surface,
                    border: Border(top: BorderSide(color: border, width: 0.7)),
                  ),
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: phoneFooter,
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
  final bool initialExpanded;

  const MobileBookReviewsSection({
    super.key,
    required this.platform,
    required this.bookId,
    this.initialExpanded = false,
  });

  @override
  State<MobileBookReviewsSection> createState() => _MobileBookReviewsSectionState();
}

class _MobileBookReviewsSectionState extends State<MobileBookReviewsSection> {
  late bool _expanded;
  bool _loading = false;
  bool _loadingMore = false;
  String _sort = 'hot';
  String _filter = 'all';
  List<MobileBookReview> _reviews = [];
  bool _hasMore = false;
  int _nextOffset = 0;
  int _totalRemote = 0;
  String _notice = '';

  @override
  void initState() {
    super.initState();
    _expanded = widget.initialExpanded;
    if (_expanded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _fetch(reset: true);
      });
    }
  }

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

class _ReaderLine {
  final String text;
  final bool paragraphEnd;
  final int paraIndex;
  const _ReaderLine(this.text, {this.paragraphEnd = false, this.paraIndex = -1});
}

class _ReaderPageSlice {
  final bool hasTitle;
  final List<_ReaderLine> lines;
  const _ReaderPageSlice({required this.hasTitle, required this.lines});
}

class _MobileChapterReaderBodyState extends State<MobileChapterReaderBody> {
  int _exportLimit = 10;
  int _activeIndex = 0;
  int _pageIndex = 0;
  bool _loading = true;
  bool _loadingChapter = false;
  bool _exporting = false;
  bool _hudVisible = false;
  bool _hudSettingsOpen = false;
  bool _serifFont = false;
  String _paperTheme = 'theme'; // 'theme' | 'paper' | 'sepia' | 'sage' | 'ink'
  double _fontSize = 16.5;
  List<Map<String, dynamic>> _toc = [];
  final Map<int, MobileChapterSample> _chapterCache = {};
  final Set<int> _fetchingIdx = {};
  final Map<int, List<Map<String, dynamic>>> _chapterCommentsCache = {};
  final Set<int> _fetchingCommentsIdx = {};
  final _scrollCtrl = ScrollController();

  String _pageCacheKey = '';
  List<_ReaderPageSlice> _cachedPages = const [];

  @override
  void initState() {
    super.initState();
    _paperTheme = 'theme';
    _load();
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _toc = [];
      _chapterCache.clear();
      _fetchingIdx.clear();
      _activeIndex = 0;
      _pageIndex = 0;
      _pageCacheKey = '';
    });
    final fullToc = await RankCrawlerMobileService.instance.fetchBookToc(
      platform: widget.platform,
      bookId: widget.bookId,
      maxChapters: 500,
    );
    if (!mounted) return;
    final storyToc = fullToc.where((e) => e['is_related'] != true).toList();
    final toc = storyToc.isNotEmpty ? storyToc : fullToc;
    if (toc.isEmpty) {
      // Fallback: try fetching first 3 free chapters directly if TOC endpoint returned empty
      final fallback = await RankCrawlerMobileService.instance.fetchFreeChapters(
        platform: widget.platform,
        bookId: widget.bookId,
        maxChapters: 3,
      );
      if (!mounted) return;
      final synthToc = <Map<String, dynamic>>[];
      for (int i = 0; i < fallback.length; i++) {
        final ch = fallback[i];
        synthToc.add({
          'chapter_num': ch.chapterNum,
          'chapter_id': '',
          'title': ch.title,
          'url': '',
          'volume': '正文',
          'word_count': ch.charCount,
        });
        _chapterCache[i] = ch;
      }
      setState(() {
        _toc = synthToc;
        _activeIndex = 0;
        _pageIndex = 0;
        _pageCacheKey = '';
        _loading = false;
      });
      return;
    }

    setState(() {
      _toc = toc;
      _loading = false;
    });
    await _ensureChapterLoaded(0);
    _prefetchChapter(1);
    _loadChapterCommentsIfNeeded(0);
  }

  Future<void> _loadChapterCommentsIfNeeded(int idx) async {
    if (widget.platform != 'qidian') return;
    if (idx < 0 || idx >= _toc.length) return;
    if (_chapterCommentsCache.containsKey(idx) || _fetchingCommentsIdx.contains(idx)) return;
    final cid = (_toc[idx]['chapter_id'] ?? '').toString().trim();
    if (cid.isEmpty) return;
    _fetchingCommentsIdx.add(idx);
    try {
      final rows = await RankCrawlerMobileService.instance.fetchQidianChapterComments(
        bookId: widget.bookId,
        chapterId: cid,
        topHotParas: 6,
      );
      if (!mounted) return;
      setState(() {
        _chapterCommentsCache[idx] = rows;
      });
    } catch (_) {
    } finally {
      _fetchingCommentsIdx.remove(idx);
    }
  }

  int _totalChapterCommentCount(int idx) {
    final rows = _chapterCommentsCache[idx];
    if (rows == null || rows.isEmpty) return 0;
    int sum = 0;
    for (final r in rows) {
      sum += (r['comment_count'] as num?)?.toInt() ?? 0;
    }
    return sum;
  }

  Map<String, dynamic>? _commentInfoForPara(int chapterIdx, int paraIdx) {
    final rows = _chapterCommentsCache[chapterIdx];
    if (rows == null || rows.isEmpty) return null;
    for (final r in rows) {
      if ((r['para_index'] as num?)?.toInt() == paraIdx) return r;
    }
    return null;
  }

  Future<void> _openSegmentCommentsSheet({
    required int chapterIdx,
    required int segmentId,
    required String paraPreview,
    List<Map<String, dynamic>> initialComments = const [],
    int totalHint = 0,
  }) async {
    if (chapterIdx < 0 || chapterIdx >= _toc.length) return;
    final cid = (_toc[chapterIdx]['chapter_id'] ?? '').toString().trim();
    if (cid.isEmpty) return;
    var sort = 'hot';
    var page = 1;
    var comments = List<Map<String, dynamic>>.from(initialComments);
    var hasMore = totalHint > comments.length || comments.length >= 15;
    var loading = comments.isEmpty;
    var initialLoadStarted = false;
    var reqSeq = 0;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (sCtx, setSheet) {
          final ink = AppTheme.inkOf(sCtx);
          final muted = AppTheme.mutedOf(sCtx);
          final border = AppTheme.borderOf(sCtx);
          final canvas = AppTheme.canvasOf(sCtx);
          final accent = AppTheme.accentOf(sCtx);

          Future<void> fetchSeg({required bool reset}) async {
            final mySeq = ++reqSeq;
            setSheet(() => loading = true);
            try {
              final nextPage = reset ? 1 : page + 1;
              final res = await RankCrawlerMobileService.instance.fetchQidianSegmentComments(
                bookId: widget.bookId,
                chapterId: cid,
                segmentId: segmentId,
                page: nextPage,
                pageSize: 20,
                sort: sort,
              );
              if (!sCtx.mounted || mySeq != reqSeq) return;
              setSheet(() {
                if (reset) {
                  comments = List<Map<String, dynamic>>.from(res.comments);
                  page = 1;
                } else {
                  final seen = comments.map((e) => (e['id'] ?? '').toString()).toSet();
                  for (final c in res.comments) {
                    if (seen.add((c['id'] ?? '').toString())) comments.add(c);
                  }
                  page = nextPage;
                }
                hasMore = res.hasMore;
                loading = false;
              });
            } catch (_) {
              if (sCtx.mounted && mySeq == reqSeq) setSheet(() => loading = false);
            }
          }

          if (!initialLoadStarted && comments.isEmpty) {
            initialLoadStarted = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (sCtx.mounted) {
                fetchSeg(reset: true);
              }
            });
          }

          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(sCtx).size.height * 0.72,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                    child: Row(
                      children: [
                        Icon(Icons.chat_bubble_outline_rounded, size: 17, color: accent),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            segmentId == -1 ? '本章章评 ($totalHint)' : '段落热评 ($totalHint)',
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: ink),
                          ),
                        ),
                        for (final sm in const [('hot', '最热'), ('latest', '最新')])
                          Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: ChoiceChip(
                              label: Text(sm.$2, style: const TextStyle(fontSize: 11)),
                              visualDensity: VisualDensity.compact,
                              selected: sort == sm.$1,
                              onSelected: (_) {
                                if (sort == sm.$1) return;
                                sort = sm.$1;
                                fetchSeg(reset: true);
                              },
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (paraPreview.isNotEmpty)
                    Container(
                      margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                      decoration: BoxDecoration(
                        color: canvas,
                        borderRadius: BorderRadius.circular(8),
                        border: Border(left: BorderSide(color: accent, width: 2.5)),
                      ),
                      child: Text(
                        paraPreview,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: muted, height: 1.45),
                      ),
                    ),
                  Divider(height: 0.7, color: border),
                  Expanded(
                    child: loading && comments.isEmpty
                        ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                        : comments.isEmpty
                            ? Center(child: Text('暂无该段公开段评', style: TextStyle(fontSize: 12.5, color: muted)))
                            : ListView.separated(
                                padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
                                itemCount: comments.length + (hasMore ? 1 : 0),
                                separatorBuilder: (_, __) => Divider(height: 14, thickness: 0.6, color: border),
                                itemBuilder: (_, i) {
                                  if (i >= comments.length) {
                                    return Center(
                                      child: OutlinedButton(
                                        onPressed: loading ? null : () => fetchSeg(reset: false),
                                        child: Text(loading ? '加载中…' : '加载更多段评', style: const TextStyle(fontSize: 12)),
                                      ),
                                    );
                                  }
                                  final c = comments[i];
                                  final likes = (c['likes'] as num?)?.toInt() ?? 0;
                                  final sent = (c['sentiment'] ?? 'neutral').toString();
                                  return Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              (c['author'] ?? '书友').toString(),
                                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: muted),
                                            ),
                                          ),
                                          if (sent == 'negative')
                                            const Padding(
                                              padding: EdgeInsets.only(right: 6),
                                              child: Text('吐槽', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: AppTheme.dangerRose)),
                                            ),
                                          if (likes > 0)
                                            Text('赞 $likes', style: TextStyle(fontSize: 11, color: muted)),
                                        ],
                                      ),
                                      const SizedBox(height: 4),
                                      SelectableText(
                                        (c['content'] ?? '').toString(),
                                        style: TextStyle(fontSize: 13, height: 1.55, color: ink),
                                      ),
                                    ],
                                  );
                                },
                              ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _openReaderCommentsSheet() async {
    final isQidian = widget.platform == 'qidian';
    if (isQidian && !_chapterCommentsCache.containsKey(_activeIndex)) {
      _loadChapterCommentsIfNeeded(_activeIndex);
    }
    var tab = isQidian ? 'chapter' : 'book';
    final activeCh = _chapterCache[_activeIndex];
    final paras = (activeCh?.content ?? '')
        .replaceAll('\r\n', '\n')
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (sCtx, setSheet) {
          final ink = AppTheme.inkOf(sCtx);
          final muted = AppTheme.mutedOf(sCtx);
          final border = AppTheme.borderOf(sCtx);
          final canvas = AppTheme.canvasOf(sCtx);
          final accent = AppTheme.accentOf(sCtx);
          final chRows = List<Map<String, dynamic>>.from(_chapterCommentsCache[_activeIndex] ?? const [])
            ..sort((a, b) => ((b['comment_count'] as num?)?.toInt() ?? 0).compareTo((a['comment_count'] as num?)?.toInt() ?? 0));
          final loadingCh = _fetchingCommentsIdx.contains(_activeIndex);

          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(sCtx).size.height * 0.78,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                    child: Row(
                      children: [
                        Icon(Icons.forum_outlined, size: 17, color: accent),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            '阅读评论 · ${widget.title}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: ink),
                          ),
                        ),
                        if (isQidian)
                          IconButton(
                            tooltip: '刷新本章段评',
                            visualDensity: VisualDensity.compact,
                            icon: Icon(Icons.refresh_rounded, size: 18, color: muted),
                            onPressed: () async {
                              _chapterCommentsCache.remove(_activeIndex);
                              setSheet(() {});
                              await _loadChapterCommentsIfNeeded(_activeIndex);
                              if (sCtx.mounted) setSheet(() {});
                            },
                          ),
                      ],
                    ),
                  ),
                  if (isQidian)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Row(
                        children: [
                          ChoiceChip(
                            label: Text('本章段评/章评 (${chRows.length})', style: const TextStyle(fontSize: 11.5)),
                            visualDensity: VisualDensity.compact,
                            selected: tab == 'chapter',
                            onSelected: (_) => setSheet(() => tab = 'chapter'),
                          ),
                          const SizedBox(width: 8),
                          ChoiceChip(
                            label: const Text('全书书评与毒点', style: TextStyle(fontSize: 11.5)),
                            visualDensity: VisualDensity.compact,
                            selected: tab == 'book',
                            onSelected: (_) => setSheet(() => tab = 'book'),
                          ),
                        ],
                      ),
                    ),
                  Divider(height: 0.7, color: border),
                  Expanded(
                    child: tab == 'chapter' && isQidian
                        ? (loadingCh && chRows.isEmpty
                            ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                            : chRows.isEmpty
                                ? Center(
                                    child: Padding(
                                      padding: const EdgeInsets.all(24),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text('暂未拉取到本章公开段评，可切换查看「全书书评与毒点」。', textAlign: TextAlign.center, style: TextStyle(fontSize: 12.5, color: muted, height: 1.5)),
                                          const SizedBox(height: 12),
                                          OutlinedButton(
                                            onPressed: () => setSheet(() => tab = 'book'),
                                            child: const Text('查看全书书评', style: TextStyle(fontSize: 12)),
                                          ),
                                        ],
                                      ),
                                    ),
                                  )
                                : ListView.separated(
                                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
                                    itemCount: chRows.length,
                                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                                    itemBuilder: (_, i) {
                                      final row = chRows[i];
                                      final pidx = (row['para_index'] as num?)?.toInt() ?? -1;
                                      final sid = (row['segment_id'] as num?)?.toInt() ?? -1;
                                      final cnt = (row['comment_count'] as num?)?.toInt() ?? 0;
                                      final topC = ((row['top_comments'] as List?) ?? const []).whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
                                      final paraText = (pidx >= 0 && pidx < paras.length) ? paras[pidx] : (sid == -1 ? '本章章末总评' : '第 ${pidx + 1} 段');
                                      return InkWell(
                                        borderRadius: BorderRadius.circular(10),
                                        onTap: () {
                                          Navigator.pop(sCtx);
                                          _openSegmentCommentsSheet(
                                            chapterIdx: _activeIndex,
                                            segmentId: sid,
                                            paraPreview: paraText,
                                            initialComments: topC,
                                            totalHint: cnt,
                                          );
                                        },
                                        child: Container(
                                          padding: const EdgeInsets.all(11),
                                          decoration: BoxDecoration(
                                            color: canvas,
                                            borderRadius: BorderRadius.circular(10),
                                            border: Border.all(color: border, width: 0.7),
                                          ),
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                    decoration: BoxDecoration(
                                                      color: AppTheme.accentSoftOf(sCtx),
                                                      borderRadius: BorderRadius.circular(5),
                                                    ),
                                                    child: Text(
                                                      sid == -1 ? '章评 · $cnt条' : '第${pidx + 1}段 · $cnt条',
                                                      style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: accent),
                                                    ),
                                                  ),
                                                  const Spacer(),
                                                  Text('查看全部 ›', style: TextStyle(fontSize: 11, color: muted)),
                                                ],
                                              ),
                                              const SizedBox(height: 5),
                                              Text(
                                                paraText,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(fontSize: 12, color: muted, height: 1.45),
                                              ),
                                              if (topC.isNotEmpty) ...[
                                                const SizedBox(height: 6),
                                                Text(
                                                  '「${topC.first['author'] ?? '书友'}」${topC.first['content'] ?? ''}',
                                                  maxLines: 2,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(fontSize: 12.5, color: ink, height: 1.45),
                                                ),
                                              ],
                                            ],
                                          ),
                                        ),
                                      );
                                    },
                                  ))
                        : SingleChildScrollView(
                            padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
                            child: MobileBookReviewsSection(
                              platform: widget.platform,
                              bookId: widget.bookId,
                              initialExpanded: true,
                            ),
                          ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<MobileChapterSample?> _ensureChapterLoaded(int idx, {bool silent = false}) async {
    if (idx < 0 || idx >= _toc.length) return null;
    if (_chapterCache.containsKey(idx)) return _chapterCache[idx];
    if (_fetchingIdx.contains(idx)) return null;
    _fetchingIdx.add(idx);
    if (!silent && mounted) {
      setState(() => _loadingChapter = true);
    }
    try {
      final entry = _toc[idx];
      final sample = await RankCrawlerMobileService.instance.fetchSingleChapter(
        platform: widget.platform,
        bookId: widget.bookId,
        chapterId: (entry['chapter_id'] ?? '').toString(),
        chapterUrl: (entry['url'] ?? '').toString(),
        chapterNum: (entry['chapter_num'] as num?)?.toInt() ?? (idx + 1),
        title: (entry['title'] ?? '第${idx + 1}章').toString(),
      );
      if (!mounted) return sample;
      if (sample != null) {
        setState(() {
          _chapterCache[idx] = sample;
          if (idx == _activeIndex) _pageCacheKey = '';
        });
      }
      return sample;
    } finally {
      _fetchingIdx.remove(idx);
      if (!silent && mounted) {
        setState(() => _loadingChapter = false);
      }
    }
  }

  void _prefetchChapter(int idx) {
    if (idx < 0 || idx >= _toc.length || _chapterCache.containsKey(idx) || _fetchingIdx.contains(idx)) return;
    _ensureChapterLoaded(idx, silent: true);
  }

  Future<void> _selectChapterIndex(int idx, {bool startAtLastPage = false}) async {
    if (idx < 0 || idx >= _toc.length) return;
    setState(() {
      _activeIndex = idx;
      _pageIndex = startAtLastPage ? 9999 : 0;
      _pageCacheKey = '';
    });
    if (_scrollCtrl.hasClients) {
      _scrollCtrl.animateTo(0, duration: const Duration(milliseconds: 220), curve: Curves.easeOut);
    }
    if (!_chapterCache.containsKey(idx)) {
      await _ensureChapterLoaded(idx);
    }
    _prefetchChapter(idx + 1);
    _loadChapterCommentsIfNeeded(idx);
  }

  List<_ReaderPageSlice> _computePages({
    required MobileChapterSample chapter,
    required double maxWidth,
    required double maxHeight,
    required TextScaler textScaler,
  }) {
    final key =
        '${_activeIndex}_${chapter.title}_${chapter.charCount}_${_fontSize.toStringAsFixed(1)}_${_serifFont}_${maxWidth.floor()}_${maxHeight.floor()}_${textScaler.scale(10).round()}';
    if (_pageCacheKey == key && _cachedPages.isNotEmpty) {
      return _cachedPages;
    }

    final rawParas = chapter.content
        .replaceAll('\r\n', '\n')
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();

    final bodyStyle = TextStyle(
      fontSize: _fontSize,
      height: 1.85,
      fontFamily: _serifFont ? 'serif' : null,
      letterSpacing: 0.25,
    );

    final allLines = <_ReaderLine>[];
    final safeW = (maxWidth - 2.0).clamp(120.0, 2000.0);

    for (int pIdx = 0; pIdx < rawParas.length; pIdx++) {
      final para = rawParas[pIdx];
      final indented = para.startsWith('　') ? para : '　　$para';
      final tp = TextPainter(
        text: TextSpan(text: indented, style: bodyStyle),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
      )..layout(maxWidth: safeW);

      int pos = 0;
      final pLines = <String>[];
      while (pos < indented.length) {
        final range = tp.getLineBoundary(TextPosition(offset: pos));
        final end = range.end > pos ? range.end : pos + 1;
        pLines.add(indented.substring(pos, end));
        pos = end;
      }
      if (pLines.isEmpty) {
        pLines.add(indented);
      }
      for (int i = 0; i < pLines.length; i++) {
        allLines.add(_ReaderLine(pLines[i], paragraphEnd: i == pLines.length - 1, paraIndex: pIdx));
      }
    }

    if (allLines.isEmpty) {
      final fallback = [const _ReaderPageSlice(hasTitle: true, lines: [])];
      _pageCacheKey = key;
      _cachedPages = fallback;
      return fallback;
    }

    // Measure exact single-line height
    final probe = TextPainter(
      text: TextSpan(text: '墨枢排版测高', style: bodyStyle),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
    )..layout(maxWidth: safeW);
    final lineH = probe.height > 0 ? probe.height : (_fontSize * 1.85);
    const paraGap = 9.0;

    // Measure title block height on page 0
    final titleTp = TextPainter(
      text: TextSpan(
        text: chapter.title,
        style: TextStyle(
          fontSize: _fontSize + 4.5,
          fontWeight: FontWeight.w700,
          height: 1.35,
          fontFamily: _serifFont ? 'serif' : null,
        ),
      ),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
    )..layout(maxWidth: safeW);
    final titleBlockH = titleTp.height + 16.0;

    final pages = <_ReaderPageSlice>[];
    int startIdx = 0;
    int guard = 0;
    while (startIdx < allLines.length && guard < 400) {
      guard++;
      final isFirst = pages.isEmpty;
      final budget = (maxHeight - (isFirst ? titleBlockH : 0.0) - 4.0).clamp(lineH, 4000.0);
      double used = 0.0;
      int endIdx = startIdx;
      while (endIdx < allLines.length) {
        final extra = allLines[endIdx].paragraphEnd ? paraGap : 0.0;
        if (endIdx > startIdx && used + lineH > budget) {
          break;
        }
        used += lineH + extra;
        endIdx++;
      }
      if (endIdx <= startIdx) endIdx = startIdx + 1;
      pages.add(_ReaderPageSlice(
        hasTitle: isFirst,
        lines: allLines.sublist(startIdx, endIdx),
      ));
      if (endIdx >= allLines.length) break;
      // Strict 1-line overlap continuity: last line of previous page becomes first line of next page
      startIdx = (endIdx - startIdx >= 2) ? (endIdx - 1) : endIdx;
    }

    _pageCacheKey = key;
    _cachedPages = pages;
    return pages;
  }

  /// Full-screen TOC page showing ALL chapters fetched from book catalog (pinned to active chapter at top).
  Future<void> _showTocSheet() async {
    if (_toc.isEmpty) return;
    final searchCtrl = TextEditingController();
    bool reversed = false;
    const double itemExtent = 54.0;
    final listCtrl = ScrollController(
      initialScrollOffset: _activeIndex > 0 ? _activeIndex * itemExtent : 0.0,
    );

    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (pageCtx) => DisposableScope(
          disposables: [searchCtrl, listCtrl],
          child: StatefulBuilder(
            builder: (sCtx, setPage) {
            final surface = AppTheme.surfaceOf(sCtx);
            final canvas = AppTheme.canvasOf(sCtx);
            final card = AppTheme.cardOf(sCtx);
            final border = AppTheme.borderOf(sCtx);
            final ink = AppTheme.inkOf(sCtx);
            final muted = AppTheme.mutedOf(sCtx);
            final accent = AppTheme.accentOf(sCtx);

            final q = searchCtrl.text.trim().toLowerCase();
            final indexed = [
              for (int i = 0; i < _toc.length; i++) (i, _toc[i]),
            ];
            final ordered = reversed ? indexed.reversed.toList() : indexed;
            final shown = q.isEmpty
                ? ordered
                : ordered
                    .where((e) => (e.$2['title'] ?? '').toString().toLowerCase().contains(q))
                    .toList();

            void jumpToCurrent() {
              final pos = shown.indexWhere((e) => e.$1 == _activeIndex);
              if (pos >= 0 && listCtrl.hasClients) {
                final target = (pos * itemExtent).clamp(0.0, listCtrl.position.maxScrollExtent);
                listCtrl.animateTo(
                  target,
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                );
              }
            }

            return Scaffold(
              backgroundColor: canvas,
              appBar: AppBar(
                backgroundColor: surface,
                foregroundColor: ink,
                titleSpacing: 0,
                title: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '《${widget.title}》全本目录',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: ink),
                    ),
                    Text(
                      '共 ${_toc.length} 章 · 当前第 ${_activeIndex + 1} 章 · 点击任意章按需加载',
                      style: TextStyle(fontSize: 11, color: muted),
                    ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: jumpToCurrent,
                    style: TextButton.styleFrom(
                      foregroundColor: accent,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: Size.zero,
                    ),
                    child: const Text('定位当前', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  ),
                ],
                bottom: PreferredSize(
                  preferredSize: const Size.fromHeight(0.8),
                  child: Divider(height: 0.8, color: border),
                ),
              ),
              body: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    color: surface,
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: Container(
                            height: 34,
                            decoration: BoxDecoration(
                              color: canvas,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: border, width: 0.7),
                            ),
                            child: TextField(
                              controller: searchCtrl,
                              onChanged: (_) => setPage(() {}),
                              style: TextStyle(fontSize: 12.5, color: ink),
                              decoration: InputDecoration(
                                hintText: '搜索全部 ${_toc.length} 章节名…',
                                hintStyle: TextStyle(fontSize: 12, color: muted),
                                prefixIcon: Icon(Icons.search, size: 15, color: muted),
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                                filled: false,
                                contentPadding: const EdgeInsets.symmetric(vertical: 7),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => setPage(() => reversed = !reversed),
                          child: Container(
                            height: 34,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color: card,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: border, width: 0.7),
                            ),
                            alignment: Alignment.center,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.swap_vert_rounded, size: 15, color: ink),
                                const SizedBox(width: 3),
                                Text(reversed ? '倒序' : '正序', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: ink)),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Divider(height: 0.7, color: border),
                  Expanded(
                    child: ListView.builder(
                      controller: listCtrl,
                      itemExtent: itemExtent,
                      padding: const EdgeInsets.only(bottom: 24),
                      itemCount: shown.length,
                      itemBuilder: (_, idx) {
                        final entry = shown[idx];
                        final realIdx = entry.$1;
                        final row = entry.$2;
                        final titleStr = (row['title'] ?? '第${realIdx + 1}章').toString();
                        final cached = _chapterCache[realIdx];
                        final wc = cached?.charCount ?? ((row['word_count'] as num?)?.toInt() ?? 0);
                        final active = realIdx == _activeIndex;
                        return InkWell(
                          onTap: () {
                            Navigator.pop(sCtx);
                            _selectChapterIndex(realIdx);
                          },
                          child: Container(
                            decoration: BoxDecoration(
                              color: active ? AppTheme.accentSoftOf(sCtx) : surface,
                              border: Border(bottom: BorderSide(color: border, width: 0.6)),
                            ),
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            child: Row(
                              children: [
                                SizedBox(
                                  width: 34,
                                  child: Text(
                                    '${realIdx + 1}'.padLeft(2, '0'),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                      color: active ? accent : muted,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    titleStr,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                                      color: active ? accent : ink,
                                    ),
                                  ),
                                ),
                                if (active)
                                  Container(
                                    margin: const EdgeInsets.only(left: 6),
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                    decoration: BoxDecoration(
                                      color: accent.withAlpha(24),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text('当前', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: accent)),
                                  )
                                else if (cached != null)
                                  Container(
                                    margin: const EdgeInsets.only(left: 6),
                                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                                    decoration: BoxDecoration(
                                      color: AppTheme.emeraldAccent.withAlpha(20),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: const Text('已缓存', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: AppTheme.emeraldAccent)),
                                  ),
                                if (wc > 0) ...[
                                  const SizedBox(width: 8),
                                  Text('$wc字', style: TextStyle(fontSize: 11, color: muted)),
                                ],
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        ),
        ),
      ),
    );
  }

  Future<void> _export({required bool includeReviews}) async {
    if (_toc.isEmpty || _exporting) return;
    setState(() => _exporting = true);
    try {
      final settings = await LocalDbService.instance.getSettings();
      final targetCount = _exportLimit.clamp(1, _toc.length);
      final toExport = <MobileChapterSample>[];
      // Reuse cached chapters where available, batch fetch missing ones
      final missingIndices = <int>[];
      for (int i = 0; i < targetCount; i++) {
        if (!_chapterCache.containsKey(i)) missingIndices.add(i);
      }
      if (missingIndices.isNotEmpty) {
        widget.onToast('正在抓取前 $targetCount 章准备导出…');
        for (int start = 0; start < missingIndices.length; start += 3) {
          final batch = missingIndices.sublist(start, (start + 3).clamp(0, missingIndices.length));
          await Future.wait(batch.map((idx) => _ensureChapterLoaded(idx, silent: true)));
        }
      }
      for (int i = 0; i < targetCount; i++) {
        final s = _chapterCache[i];
        if (s != null) toExport.add(s);
      }
      if (toExport.isEmpty) {
        widget.onToast('未能拉取到可导出的免费章节');
        return;
      }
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
        chapters: toExport,
        reviews: reviews,
        includeReviews: includeReviews,
      );
      final authorPart = widget.author.trim().isEmpty ? '未知作者' : widget.author.trim();
      final suffix = includeReviews ? '-含书评' : '';
      final fname = '${widget.title}-$authorPart-${toExport.length}章$suffix.txt';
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

    final accent = AppTheme.accentOf(context);
    final (Color readerOuter, Color readerCard, Color readerTitle, Color readerBody, Color readerSub, Color readerBorder) =
        switch (_paperTheme) {
      'theme' => (
          canvas,
          surface,
          ink,
          AppTheme.secondaryInkOf(context),
          muted,
          border,
        ),
      'sepia' => (
          AppTheme.sepiaOuter,
          AppTheme.sepiaCard,
          AppTheme.sepiaInk,
          AppTheme.sepiaBody,
          const Color(0xFF7E6E58),
          AppTheme.sepiaBorder,
        ),
      'sage' => (
          AppTheme.sageReaderBg,
          AppTheme.sageReaderBg,
          AppTheme.sageReaderInk,
          AppTheme.sageReaderInk,
          AppTheme.sageReaderSub,
          const Color(0xFFC5D6C7),
        ),
      'ink' => (
          const Color(0xFF0C0C0D),
          const Color(0xFF131315),
          const Color(0xFFF4F4F5),
          const Color(0xFFD4D4D8),
          const Color(0xFF8B8B94),
          const Color(0xFF25252A),
        ),
      _ => (
          const Color(0xFFF9F9F8),
          const Color(0xFFFFFFFF),
          const Color(0xFF141413),
          const Color(0xFF262624),
          const Color(0xFF737370),
          const Color(0xFFE8E8E4),
        ),
    };

    // Phone (< 840dp): Immersive full-screen 3-zone paginated reader (Qidian/Fanqie style)
    if (!isWide) {
      final readerBg = _paperTheme == 'theme' ? canvas : readerCard;
      final hudSurface = _paperTheme == 'ink' ? const Color(0xFF18181C) : surface;
      final hudInk = _paperTheme == 'ink' ? const Color(0xFFF4F4F5) : ink;
      final hudMuted = _paperTheme == 'ink' ? const Color(0xFF9A9AA3) : muted;
      final hudBorder = _paperTheme == 'ink' ? const Color(0xFF2B2B32) : border;

      final activeEntry = _toc.isNotEmpty && _activeIndex < _toc.length ? _toc[_activeIndex] : null;
      final activeCh = _chapterCache[_activeIndex];
      final activeTitle = activeCh?.title ?? (activeEntry?['title'] ?? '第${_activeIndex + 1}章').toString();

      if (_loading || _toc.isEmpty) {
        return Container(
          color: readerBg,
          child: SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: 44,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Row(
                      children: [
                        IconButton(
                          icon: Icon(Icons.arrow_back_ios_new_rounded, size: 18, color: readerTitle),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                        Expanded(
                          child: Text(
                            widget.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: readerTitle),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: Center(
                    child: _loading
                        ? Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.2)),
                              const SizedBox(height: 12),
                              Text(
                                widget.platform == 'qidian'
                                    ? '正在拉取起点全本目录（高速通道）…'
                                    : '正在拉取全本目录与正文…',
                                style: TextStyle(fontSize: 12.5, color: readerSub),
                              ),
                            ],
                          )
                        : Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  widget.platform == 'qidian'
                                      ? '暂未拉取到起点目录（可能触发站点临时验证或网络较慢），请点击重试。'
                                      : '暂未拉取到本书目录，请检查网络后重试。',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(fontSize: 12.5, color: readerSub, height: 1.6),
                                ),
                                const SizedBox(height: 14),
                                FilledButton.icon(
                                  onPressed: _load,
                                  icon: const Icon(Icons.refresh, size: 15),
                                  label: const Text('重新拉取目录', style: TextStyle(fontSize: 12.5)),
                                ),
                              ],
                            ),
                          ),
                  ),
                ),
              ],
            ),
          ),
        );
      }

      if (activeCh == null) {
        return Container(
          color: readerBg,
          child: SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: 44,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Row(
                      children: [
                        IconButton(
                          icon: Icon(Icons.arrow_back_ios_new_rounded, size: 18, color: readerTitle),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                        Expanded(
                          child: Text(
                            activeTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: readerTitle),
                          ),
                        ),
                        TextButton(
                          onPressed: _showTocSheet,
                          child: Text('全本目录(${_toc.length})', style: TextStyle(fontSize: 12, color: accent)),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: Center(
                    child: _loadingChapter
                        ? Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.2)),
                              const SizedBox(height: 12),
                              Text('正在按需加载《$activeTitle》…', style: TextStyle(fontSize: 12.5, color: readerSub)),
                            ],
                          )
                        : Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '该章节暂不可免费试读（可能为 VIP 章节或网络波动）。',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(fontSize: 12.5, color: readerSub, height: 1.6),
                                ),
                                const SizedBox(height: 14),
                                Wrap(
                                  spacing: 8,
                                  children: [
                                    OutlinedButton(
                                      onPressed: _showTocSheet,
                                      child: const Text('换一章阅读', style: TextStyle(fontSize: 12)),
                                    ),
                                    FilledButton.icon(
                                      onPressed: () => _ensureChapterLoaded(_activeIndex),
                                      icon: const Icon(Icons.refresh, size: 15),
                                      label: const Text('重试加载本章', style: TextStyle(fontSize: 12)),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                  ),
                ),
              ],
            ),
          ),
        );
      }

      final now = DateTime.now();
      final clockStr = '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';

      return Container(
        color: readerBg,
        child: SafeArea(
          child: LayoutBuilder(
            builder: (ctx, box) {
              const topMetaH = 30.0;
              const bottomMetaH = 26.0;
              const vPad = 14.0;
              const hPad = 18.0;
              final availH = (box.maxHeight - topMetaH - bottomMetaH - vPad * 2).clamp(160.0, 2000.0);
              final availW = (box.maxWidth - hPad * 2).clamp(140.0, 1200.0);
              final pages = _computePages(
                chapter: activeCh,
                maxWidth: availW,
                maxHeight: availH,
                textScaler: MediaQuery.textScalerOf(ctx),
              );
              final safePageIdx = _pageIndex.clamp(0, pages.length - 1);
              if (safePageIdx != _pageIndex) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) setState(() => _pageIndex = safePageIdx);
                });
              }
              final slice = pages[safePageIdx];
              final overallPct = (((_activeIndex + ((safePageIdx + 1) / pages.length)) / _toc.length) * 100)
                  .clamp(0.1, 100.0)
                  .toStringAsFixed(1);

              void goPrev() {
                if (_hudVisible) {
                  setState(() => _hudVisible = false);
                  return;
                }
                if (safePageIdx > 0) {
                  setState(() => _pageIndex = safePageIdx - 1);
                } else if (_activeIndex > 0) {
                  _selectChapterIndex(_activeIndex - 1, startAtLastPage: true);
                } else {
                  widget.onToast('已经是第一章第一页');
                }
              }

              void goNext() {
                if (_hudVisible) {
                  setState(() => _hudVisible = false);
                  return;
                }
                if (safePageIdx < pages.length - 1) {
                  setState(() => _pageIndex = safePageIdx + 1);
                } else if (_activeIndex < _toc.length - 1) {
                  _selectChapterIndex(_activeIndex + 1);
                } else {
                  widget.onToast('已是目录最后一章');
                }
              }

              final bodyTextStyle = TextStyle(
                fontSize: _fontSize,
                height: 1.85,
                fontFamily: _serifFont ? 'serif' : null,
                color: readerBody,
                letterSpacing: 0.25,
              );

              return Stack(
                children: [
                  // Full-screen reading surface
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Minimal top micro header (< 书名 on left, chapter progress on right)
                      SizedBox(
                        height: topMetaH,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          child: Row(
                            children: [
                              InkWell(
                                borderRadius: BorderRadius.circular(6),
                                onTap: () => Navigator.of(context).pop(),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.chevron_left_rounded, size: 16, color: readerSub),
                                      ConstrainedBox(
                                        constraints: BoxConstraints(maxWidth: box.maxWidth * 0.56),
                                        child: Text(
                                          widget.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 11.5, color: readerSub, fontWeight: FontWeight.w500),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              const Spacer(),
                              Text(
                                '${activeCh.charCount}字',
                                style: TextStyle(fontSize: 10.5, color: readerSub.withAlpha(190)),
                              ),
                            ],
                          ),
                        ),
                      ),
                      // Paginated content area wrapped with 3-zone touch handler so inline comment badges remain tappable
                      Expanded(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onHorizontalDragEnd: (details) {
                            final v = details.primaryVelocity ?? 0;
                            if (v < -180) goNext();
                            if (v > 180) goPrev();
                          },
                          onTapUp: (details) {
                            final x = details.localPosition.dx;
                            final w = box.maxWidth;
                            if (x < w * 0.30) {
                              goPrev();
                            } else if (x > w * 0.70) {
                              goNext();
                            } else {
                              setState(() {
                                _hudVisible = !_hudVisible;
                                if (!_hudVisible) _hudSettingsOpen = false;
                              });
                            }
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: hPad, vertical: vPad),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (slice.hasTitle) ...[
                                  Text(
                                    activeCh.title,
                                    style: TextStyle(
                                      fontSize: _fontSize + 4.5,
                                      fontWeight: FontWeight.w700,
                                      height: 1.35,
                                      fontFamily: _serifFont ? 'serif' : null,
                                      color: readerTitle,
                                    ),
                                  ),
                                  const SizedBox(height: 14),
                                ],
                                for (int i = 0; i < slice.lines.length; i++) ...[
                                  Builder(
                                    builder: (_) {
                                      final line = slice.lines[i];
                                      final cInfo = line.paragraphEnd && widget.platform == 'qidian'
                                          ? _commentInfoForPara(_activeIndex, line.paraIndex)
                                          : null;
                                      final cCnt = (cInfo?['comment_count'] as num?)?.toInt() ?? 0;
                                      if (cCnt <= 0) {
                                        return Text(
                                          line.text,
                                          maxLines: 1,
                                          softWrap: false,
                                          overflow: TextOverflow.clip,
                                          style: bodyTextStyle,
                                        );
                                      }
                                      return Row(
                                        crossAxisAlignment: CrossAxisAlignment.center,
                                        children: [
                                          Flexible(
                                            child: Text(
                                              line.text,
                                              maxLines: 1,
                                              softWrap: false,
                                              overflow: TextOverflow.clip,
                                              style: bodyTextStyle,
                                            ),
                                          ),
                                          const SizedBox(width: 5),
                                          GestureDetector(
                                            onTap: () {
                                              final sid = (cInfo?['segment_id'] as num?)?.toInt() ?? (line.paraIndex + 1);
                                              final topC = ((cInfo?['top_comments'] as List?) ?? const [])
                                                  .whereType<Map>()
                                                  .map((e) => Map<String, dynamic>.from(e))
                                                  .toList();
                                              _openSegmentCommentsSheet(
                                                chapterIdx: _activeIndex,
                                                segmentId: sid,
                                                paraPreview: line.text.trim(),
                                                initialComments: topC,
                                                totalHint: cCnt,
                                              );
                                            },
                                            child: Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                              decoration: BoxDecoration(
                                                color: accent.withAlpha(24),
                                                borderRadius: BorderRadius.circular(5),
                                                border: Border.all(color: accent.withAlpha(90), width: 0.6),
                                              ),
                                              child: Text(
                                                '$cCnt',
                                                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: accent),
                                              ),
                                            ),
                                          ),
                                        ],
                                      );
                                    },
                                  ),
                                  if (slice.lines[i].paragraphEnd && i < slice.lines.length - 1)
                                    const SizedBox(height: 9),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                      // Minimal bottom micro footer (page x/y · pct% · clock)
                      SizedBox(
                        height: bottomMetaH,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: Row(
                            children: [
                              Text(
                                '${safePageIdx + 1}/${pages.length}  $overallPct%',
                                style: TextStyle(fontSize: 10.5, color: readerSub.withAlpha(200)),
                              ),
                              const Spacer(),
                              Text(
                                clockStr,
                                style: TextStyle(fontSize: 10.5, color: readerSub.withAlpha(200)),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),

                  // Floating Top HUD (shown on center tap)
                  if (_hudVisible)
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                        decoration: BoxDecoration(
                          color: hudSurface,
                          border: Border(bottom: BorderSide(color: hudBorder, width: 0.7)),
                        ),
                        child: Row(
                          children: [
                            IconButton(
                              icon: Icon(Icons.arrow_back_ios_new_rounded, size: 17, color: hudInk),
                              visualDensity: VisualDensity.compact,
                              onPressed: () => Navigator.of(context).pop(),
                            ),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    widget.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: hudInk),
                                  ),
                                  Text(
                                    activeCh.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 11, color: hudMuted),
                                  ),
                                ],
                              ),
                            ),
                            PopupMenuButton<String>(
                              enabled: !_exporting,
                              color: hudSurface,
                              onSelected: (v) {
                                if (v == 'txt') _export(includeReviews: false);
                                if (v == 'txt_rev') _export(includeReviews: true);
                                if (v == 'c3' || v == 'c10' || v == 'c20') {
                                  final n = int.parse(v.substring(1));
                                  setState(() => _exportLimit = n);
                                }
                              },
                              itemBuilder: (_) => [
                                PopupMenuItem(value: 'txt', child: Text('下载前 $_exportLimit 章纯正文 TXT', style: TextStyle(fontSize: 13, color: hudInk))),
                                PopupMenuItem(value: 'txt_rev', child: Text('下载前 $_exportLimit 章 TXT + 书评', style: TextStyle(fontSize: 13, color: hudInk))),
                                const PopupMenuDivider(),
                                PopupMenuItem(value: 'c3', child: Text('导出范围：前 3 章${_exportLimit == 3 ? ' ✓' : ''}', style: TextStyle(fontSize: 13, color: hudInk))),
                                PopupMenuItem(value: 'c10', child: Text('导出范围：前 10 章${_exportLimit == 10 ? ' ✓' : ''}', style: TextStyle(fontSize: 13, color: hudInk))),
                                PopupMenuItem(value: 'c20', child: Text('导出范围：前 20 章${_exportLimit == 20 ? ' ✓' : ''}', style: TextStyle(fontSize: 13, color: hudInk))),
                              ],
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                decoration: BoxDecoration(
                                  color: hudInk,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  _exporting ? '导出中…' : '导出',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: _paperTheme == 'ink' ? const Color(0xFF0C0C0D) : AppTheme.onAccentOf(context),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),

                  // Clean 2-layer Floating Bottom HUD (Qidian/WeRead style: chapter progress + 4 icon actions; collapsible typography drawer)
                  if (_hudVisible)
                    Positioned(
                      bottom: 0,
                      left: 0,
                      right: 0,
                      child: Container(
                        decoration: BoxDecoration(
                          color: hudSurface,
                          border: Border(top: BorderSide(color: hudBorder, width: 0.7)),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // Collapsible Typography & Paper Panel (shown only when 「排版」 tapped)
                            if (_hudSettingsOpen) ...[
                              Padding(
                                padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    Row(
                                      children: [
                                        Text('字号', style: TextStyle(fontSize: 11.5, color: hudMuted, fontWeight: FontWeight.w600)),
                                        const SizedBox(width: 10),
                                        Container(
                                          decoration: BoxDecoration(
                                            color: hudBorder.withAlpha(65),
                                            borderRadius: BorderRadius.circular(8),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              InkWell(
                                                borderRadius: BorderRadius.circular(8),
                                                onTap: () => setState(() {
                                                  _fontSize = (_fontSize - 1).clamp(13.5, 22.5);
                                                  _pageCacheKey = '';
                                                }),
                                                child: Padding(
                                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                                                  child: Text('A-', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: hudInk)),
                                                ),
                                              ),
                                              Text('${_fontSize.round()}', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: hudMuted)),
                                              InkWell(
                                                borderRadius: BorderRadius.circular(8),
                                                onTap: () => setState(() {
                                                  _fontSize = (_fontSize + 1).clamp(13.5, 22.5);
                                                  _pageCacheKey = '';
                                                }),
                                                child: Padding(
                                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                                                  child: Text('A+', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: hudInk)),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        const Spacer(),
                                        Container(
                                          padding: const EdgeInsets.all(2),
                                          decoration: BoxDecoration(
                                            color: hudBorder.withAlpha(65),
                                            borderRadius: BorderRadius.circular(8),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              for (final f in const [(false, '黑体'), (true, '宋体')])
                                                GestureDetector(
                                                  onTap: () {
                                                    if (_serifFont == f.$1) return;
                                                    setState(() {
                                                      _serifFont = f.$1;
                                                      _pageCacheKey = '';
                                                    });
                                                  },
                                                  child: Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                                    decoration: BoxDecoration(
                                                      color: _serifFont == f.$1 ? hudSurface : Colors.transparent,
                                                      borderRadius: BorderRadius.circular(6),
                                                    ),
                                                    child: Text(
                                                      f.$2,
                                                      style: TextStyle(
                                                        fontSize: 11.5,
                                                        fontWeight: _serifFont == f.$1 ? FontWeight.w700 : FontWeight.w500,
                                                        color: _serifFont == f.$1 ? hudInk : hudMuted,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 12),
                                    Row(
                                      children: [
                                        Text('纸色', style: TextStyle(fontSize: 11.5, color: hudMuted, fontWeight: FontWeight.w600)),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Row(
                                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                            children: [
                                              for (final sw in [
                                                ('theme', '跟随', canvas, ink),
                                                ('paper', '素纸', const Color(0xFFFFFFFF), const Color(0xFF1A1917)),
                                                ('sepia', '暖黄', AppTheme.sepiaCard, AppTheme.sepiaInk),
                                                ('sage', '护眼', AppTheme.sageReaderBg, AppTheme.sageReaderInk),
                                                ('ink', '墨夜', const Color(0xFF151518), const Color(0xFFF4F4F5)),
                                              ])
                                                GestureDetector(
                                                  onTap: () => setState(() => _paperTheme = sw.$1),
                                                  child: Column(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      Container(
                                                        width: 30,
                                                        height: 30,
                                                        decoration: BoxDecoration(
                                                          color: sw.$3,
                                                          shape: BoxShape.circle,
                                                          border: Border.all(
                                                            color: _paperTheme == sw.$1 ? accent : hudBorder,
                                                            width: _paperTheme == sw.$1 ? 2.2 : 1.0,
                                                          ),
                                                        ),
                                                        alignment: Alignment.center,
                                                        child: _paperTheme == sw.$1
                                                            ? Icon(Icons.check_rounded, size: 15, color: sw.$4)
                                                            : null,
                                                      ),
                                                      const SizedBox(height: 3),
                                                      Text(
                                                        sw.$2,
                                                        style: TextStyle(
                                                          fontSize: 10,
                                                          fontWeight: _paperTheme == sw.$1 ? FontWeight.w700 : FontWeight.w500,
                                                          color: _paperTheme == sw.$1 ? accent : hudMuted,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              Divider(height: 0.7, color: hudBorder),
                            ],
                            // Layer 1: Compact Chapter Progress Scrubber
                            Padding(
                              padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                              child: Row(
                                children: [
                                  InkWell(
                                    borderRadius: BorderRadius.circular(6),
                                    onTap: _activeIndex > 0 ? () => _selectChapterIndex(_activeIndex - 1) : null,
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                      child: Text(
                                        '上一章',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: _activeIndex > 0 ? hudInk : hudMuted.withAlpha(110),
                                        ),
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: _toc.length > 1
                                        ? SliderTheme(
                                            data: SliderTheme.of(ctx).copyWith(
                                              trackHeight: 2.5,
                                              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                                              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                                              activeTrackColor: accent,
                                              inactiveTrackColor: hudBorder,
                                              thumbColor: accent,
                                            ),
                                            child: Slider(
                                              value: _activeIndex.toDouble().clamp(0, (_toc.length - 1).toDouble()),
                                              min: 0,
                                              max: (_toc.length - 1).toDouble(),
                                              onChanged: (v) {
                                                final next = v.round();
                                                if (next != _activeIndex) {
                                                  _selectChapterIndex(next);
                                                }
                                              },
                                            ),
                                          )
                                        : Center(
                                            child: Text(
                                              '第 ${_activeIndex + 1} / ${_toc.length} 章',
                                              style: TextStyle(fontSize: 11.5, color: hudMuted),
                                            ),
                                          ),
                                  ),
                                  InkWell(
                                    borderRadius: BorderRadius.circular(6),
                                    onTap: _activeIndex < _toc.length - 1 ? () => _selectChapterIndex(_activeIndex + 1) : null,
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                      child: Text(
                                        '下一章',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: _activeIndex < _toc.length - 1 ? hudInk : hudMuted.withAlpha(110),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            // Layer 2: 4 Crisp Icon+Label Actions (目录 | 评论 | 排版 | 夜间)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(8, 2, 8, 8),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(8),
                                      onTap: () {
                                        setState(() {
                                          _hudVisible = false;
                                          _hudSettingsOpen = false;
                                        });
                                        _showTocSheet();
                                      },
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(vertical: 6),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(Icons.format_list_bulleted_rounded, size: 19, color: hudInk),
                                            const SizedBox(height: 2),
                                            Text('目录 (${_toc.length})', style: TextStyle(fontSize: 10.5, color: hudMuted, fontWeight: FontWeight.w500)),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(8),
                                      onTap: () {
                                        setState(() => _hudSettingsOpen = false);
                                        _openReaderCommentsSheet();
                                      },
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(vertical: 6),
                                        child: Builder(
                                          builder: (_) {
                                            final cSum = _totalChapterCommentCount(_activeIndex);
                                            return Column(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(Icons.forum_outlined, size: 18.5, color: cSum > 0 ? accent : hudInk),
                                                const SizedBox(height: 2),
                                                Text(
                                                  cSum > 0 ? '评论($cSum)' : '评论',
                                                  style: TextStyle(
                                                    fontSize: 10.5,
                                                    color: cSum > 0 ? accent : hudMuted,
                                                    fontWeight: cSum > 0 ? FontWeight.w700 : FontWeight.w500,
                                                  ),
                                                ),
                                              ],
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(8),
                                      onTap: () => setState(() => _hudSettingsOpen = !_hudSettingsOpen),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(vertical: 6),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(Icons.text_fields_rounded, size: 19, color: _hudSettingsOpen ? accent : hudInk),
                                            const SizedBox(height: 2),
                                            Text(
                                              '排版',
                                              style: TextStyle(
                                                fontSize: 10.5,
                                                color: _hudSettingsOpen ? accent : hudMuted,
                                                fontWeight: _hudSettingsOpen ? FontWeight.w700 : FontWeight.w500,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(8),
                                      onTap: () => setState(() {
                                        _paperTheme = _paperTheme == 'ink' ? 'theme' : 'ink';
                                      }),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(vertical: 6),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(
                                              _paperTheme == 'ink' ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
                                              size: 18.5,
                                              color: hudInk,
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              _paperTheme == 'ink' ? '日间' : '夜间',
                                              style: TextStyle(fontSize: 10.5, color: hudMuted, fontWeight: FontWeight.w500),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      );
    }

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
                            label: Text('导出前$n章', style: const TextStyle(fontSize: 11)),
                            visualDensity: VisualDensity.compact,
                            selected: _exportLimit == n,
                            onSelected: (_) => setState(() => _exportLimit = n),
                          ),
                      ],
                    ),
                    Wrap(
                      spacing: 6,
                      children: [
                        OutlinedButton.icon(
                          onPressed: _toc.isEmpty || _exporting ? null : () => _export(includeReviews: false),
                          style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4), minimumSize: Size.zero),
                          icon: const Icon(Icons.download, size: 14),
                          label: const Text('下载 TXT', style: TextStyle(fontSize: 11.5)),
                        ),
                        FilledButton.icon(
                          onPressed: _toc.isEmpty || _exporting ? null : () => _export(includeReviews: true),
                          style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4), minimumSize: Size.zero),
                          icon: const Icon(Icons.forum_outlined, size: 14),
                          label: const Text('TXT+书评', style: TextStyle(fontSize: 11.5)),
                        ),
                      ],
                    ),
                  ],
                )
              : const SizedBox.shrink(),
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
                        ? '正在拉取起点全本目录（高速通道）...'
                        : '正在拉取全本目录...',
                    style: TextStyle(fontSize: 12.5, color: muted),
                  ),
                ],
              ),
            ),
          )
        else if (_toc.isEmpty)
          Expanded(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.platform == 'qidian'
                          ? '暂未拉取到起点目录（可能触发站点临时验证或网络较慢），请点击重试。'
                          : '暂未拉取到本书目录，请检查网络后重试。',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.5, color: muted, height: 1.6),
                    ),
                    const SizedBox(height: 14),
                    FilledButton.icon(
                      onPressed: _load,
                      icon: const Icon(Icons.refresh, size: 15),
                      label: const Text('重新抓取目录', style: TextStyle(fontSize: 12.5)),
                    ),
                  ],
                ),
              ),
            ),
          )
        else ...[
          SizedBox(
            height: 40,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              itemCount: _toc.length,
              separatorBuilder: (_, __) => const SizedBox(width: 6),
              itemBuilder: (_, i) => ChoiceChip(
                label: Text((_toc[i]['title'] ?? '第${i + 1}章').toString(), style: const TextStyle(fontSize: 11)),
                visualDensity: VisualDensity.compact,
                selected: _activeIndex == i,
                onSelected: (_) => _selectChapterIndex(i),
              ),
            ),
          ),
          Divider(height: 1, color: border),
          Expanded(
            child: Container(
              color: readerOuter,
              child: _chapterCache[_activeIndex] == null
                  ? Center(
                      child: _loadingChapter
                          ? const CircularProgressIndicator(strokeWidth: 2.2)
                          : FilledButton.icon(
                              onPressed: () => _ensureChapterLoaded(_activeIndex),
                              icon: const Icon(Icons.refresh, size: 15),
                              label: const Text('加载本章正文', style: TextStyle(fontSize: 12.5)),
                            ),
                    )
                  : SingleChildScrollView(
                      controller: _scrollCtrl,
                      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
                        decoration: BoxDecoration(
                          color: readerCard,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: readerBorder),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              _chapterCache[_activeIndex]!.title,
                              textAlign: TextAlign.left,
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w700,
                                color: readerTitle,
                                height: 1.35,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              '${widget.title}${widget.author.isNotEmpty ? ' · ${widget.author}' : ''} · ${_chapterCache[_activeIndex]!.charCount} 字',
                              textAlign: TextAlign.left,
                              style: TextStyle(fontSize: 11.5, color: readerSub),
                            ),
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              child: Divider(height: 1, color: readerBorder),
                            ),
                            SelectableText(
                              _chapterCache[_activeIndex]!.content,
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
        ],
      ],
    );
  }
}
