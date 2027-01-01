import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../models/app_models.dart';
import '../../services/llm_client_service.dart';
import '../../services/local_db_service.dart';
import '../../services/mobile_intel_log_service.dart';
import '../../services/object_storage_service.dart';
import '../../services/rank_crawler_mobile_service.dart';
import '../../services/storage_export_service.dart';
import '../../services/sync_codec.dart';
import '../../services/webnovel_engine.dart';
import '../theme/app_theme.dart';
import '../widgets/adaptive_shell.dart';
import '../widgets/discovery_detail_views.dart';
import '../widgets/editorial_ui_kit.dart';

class DiscoveryHubScreen extends StatefulWidget {
  final int initialTab;
  final ValueChanged<int> onProjectCreated;

  const DiscoveryHubScreen({
    super.key,
    this.initialTab = 0,
    required this.onProjectCreated,
  });

  @override
  State<DiscoveryHubScreen> createState() => _DiscoveryHubScreenState();
}

class _DiscoveryHubScreenState extends State<DiscoveryHubScreen> {
  static const _externalUrlChannel = MethodChannel('com.moshu.writer/external_url');

  final _db = LocalDbService.instance;
  final _llm = LlmClientService.instance;
  final _storage = StorageExportService.instance;
  final _crawler = RankCrawlerMobileService.instance;

  late int _subTab;
  List<RagBook> _books = [];
  RagBook? _selectedBook;
  List<RagChunk> _chunks = [];
  List<SyncedBookReport> _bookReports = [];
  List<SyncedWindReport> _windReports = [];
  final Set<int> _expandedWindReportIds = {};
  final _searchCtrl = TextEditingController();
  String _searchDimension = 'all';
  int? _analyzingBookId;
  String _analyzeStatus = '';
  bool _cancelAnalyze = false;
  double _analyzeProgress = 0;
  bool _macroLoading = false;

  // Book report filter/search state (Desktop-aligned)
  String _reportPlatformFilter = 'all';
  final _reportSearchCtrl = TextEditingController();

  // Rank board scanning state
  List<MobileRankList> _rankLists = [];
  MobileRankList? _selectedRankList;
  List<MobileRankItem> _rankItems = [];
  String _boardPlatformTab = 'fanqie';
  String _expandedBoardGroupKey = 'male_read';
  String _selectedBoardId = RankCrawlerMobileService.presetBoards.first.id;
  int _deconstructChapters = 3;
  int _rankTopN = 20;
  final _rankSearchCtrl = TextEditingController();
  final Set<String> _selectedRankItemKeys = {};
  bool _batchDeconstructing = false;
  String _batchProgressText = '';
  bool _showHistoryBar = false;
  bool _phoneBatchMode = false;
  bool _phoneRankSearchOpen = false;
  bool _phoneRankSidebarCollapsed = false;
  String _phoneRankChannel = 'fanqie'; // 'fanqie' | 'qidian' | 'fanqie_app' | 'drought' | 'search'
  int? _lastSearchListId;
  String _fqAppGender = '1';
  String _fqAppCat = '0';
  String _fqAppAlgo = '101';
  String _droughtSortBy = 'heat';
  int _droughtTotalCount = 0;
  bool _droughtLoading = false;
  bool _fetchingBoard = false;
  int _boardFetchSeq = 0;

  // Market Intelligence 2.0 sub-tab state (subTab == 5)
  String _intelSubTab = 'briefing'; // 'briefing' | 'blue_ocean' | 'poison' | 'drought'
  bool _intelLoading = false;
  Map<String, dynamic>? _intelOverview;
  Map<String, dynamic>? _intelBriefing;
  List<Map<String, dynamic>> _intelDroughtTopics = const [];
  List<Map<String, dynamic>> _intelPoisonRules = const [];
  String? _deconstructingItemKey;
  bool _generatingWind = false;
  String _rankError = '';
  final _keywordBoardCtrl = TextEditingController();
  bool _showKeywordBoardBar = false;
  String _keywordSearchPlatform = 'fanqie';

  // Fusion state (supports BOTH local RAG books AND synced/deconstructed book reports)
  final List<int> _fusionIds = [];
  final List<int> _fusionReportIds = [];
  final _fusionFocusCtrl = TextEditingController();
  bool _fusing = false;
  List<FusionProposal> _proposals = [];
  String _fusionError = '';

  @override
  void initState() {
    super.initState();
    _subTab = widget.initialTab;
    ObjectStorageService.instance.syncRevision.addListener(_onCloudSyncUpdated);
    _loadBooks();
  }

  void _onCloudSyncUpdated() {
    if (mounted) _loadBooks();
  }

  @override
  void didUpdateWidget(covariant DiscoveryHubScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTab != widget.initialTab) {
      setState(() => _subTab = widget.initialTab);
    }
  }

  @override
  void dispose() {
    ObjectStorageService.instance.syncRevision.removeListener(_onCloudSyncUpdated);
    _searchCtrl.dispose();
    _reportSearchCtrl.dispose();
    _rankSearchCtrl.dispose();
    _keywordBoardCtrl.dispose();
    _fusionFocusCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadBooks() async {
    final list = await _db.listRagBooks();
    final reports = await _db.listBookReports();
    final winds = await _db.listWindReports();
    final ranks = await _db.listRankLists();
    if (!mounted) return;
    MobileRankList? nextRank = _selectedRankList;
    if (nextRank != null) {
      nextRank = ranks.where((r) => r.id == nextRank!.id).firstOrNull;
    }
    nextRank ??= ranks.isNotEmpty ? ranks.first : null;

    setState(() {
      _books = list;
      _bookReports = reports;
      _windReports = winds;
      _rankLists = ranks;
      _selectedRankList = nextRank;
      if (_selectedBook == null && list.isNotEmpty) {
        _selectedBook = list.first;
      }
      final validBookIds = list.map((b) => b.id).whereType<int>().toSet();
      _fusionIds.removeWhere((id) => !validBookIds.contains(id));
      final validRepIds = reports.map((r) => r.id).whereType<int>().toSet();
      _fusionReportIds.removeWhere((id) => !validRepIds.contains(id));
    });
    if (_selectedBook?.id != null) {
      await _loadBookChunks(_selectedBook!.id!);
    }
    if (nextRank?.id != null) {
      await _loadRankItems(nextRank!);
    } else if (mounted) {
      setState(() => _rankItems = []);
    }
  }

  Future<void> _loadRankItems(MobileRankList list, {int? expectedSeq}) async {
    if (list.id == null) return;
    final items = await _db.listRankItems(list.id!, fallbackPlatform: list.platform);
    if (!mounted || (expectedSeq != null && expectedSeq != _boardFetchSeq)) return;
    setState(() {
      _selectedRankList = list;
      _rankItems = items;
      _selectedRankItemKeys.clear();
    });
  }

  String _rankItemKey(MobileRankItem it) => '${it.platform}:${it.bookId.isNotEmpty ? it.bookId : it.title}';

  Future<void> _selectPresetBoard(PresetRankBoard board, {bool autoFetch = true}) async {
    final cached = _rankLists
        .where((rl) => rl.sourceUrl == board.url || rl.sourceName == board.name)
        .firstOrNull;
    if (cached != null) {
      final reqSeq = ++_boardFetchSeq;
      setState(() {
        _boardPlatformTab = board.platform;
        _expandedBoardGroupKey = board.groupKey;
        _selectedBoardId = board.id;
        _fetchingBoard = false;
        _rankError = '';
      });
      await _loadRankItems(cached, expectedSeq: reqSeq);
      return;
    }
    if (!autoFetch) {
      ++_boardFetchSeq;
    }
    setState(() {
      _boardPlatformTab = board.platform;
      _expandedBoardGroupKey = board.groupKey;
      _selectedBoardId = board.id;
      if (!autoFetch) _fetchingBoard = false;
      _rankError = '';
      _selectedRankList = null;
      _rankItems = [];
    });
    if (autoFetch) {
      await _scanSelectedBoard(forceBoard: board);
    }
  }

  Future<void> _scanSelectedBoard({PresetRankBoard? forceBoard}) async {
    final board = forceBoard ??
        RankCrawlerMobileService.presetBoards.firstWhere(
          (b) => b.id == _selectedBoardId,
          orElse: () => RankCrawlerMobileService.presetBoards.first,
        );
    final reqSeq = ++_boardFetchSeq;
    setState(() {
      _fetchingBoard = true;
      _rankError = '';
    });
    try {
      final listId = await _crawler.fetchAndSaveBoard(board, _db, topN: _rankTopN);
      if (!mounted || reqSeq != _boardFetchSeq) return;
      await _loadBooks();
      if (!mounted || reqSeq != _boardFetchSeq) return;
      final matched = _rankLists.where((r) => r.id == listId).firstOrNull;
      if (matched != null) {
        await _loadRankItems(matched, expectedSeq: reqSeq);
      }
      if (!mounted || reqSeq != _boardFetchSeq) return;
      _showSnack('已扫榜：${board.name}（${_rankItems.length} 本）');
    } catch (e) {
      if (mounted && reqSeq == _boardFetchSeq) {
        setState(() => _rankError = e.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted && reqSeq == _boardFetchSeq) setState(() => _fetchingBoard = false);
    }
  }

  Future<void> _searchKeywordBoard({String? platformOverride}) async {
    final kw = _keywordBoardCtrl.text.trim();
    if (kw.isEmpty) {
      _showSnack('请输入要搜索的题材或关键词');
      return;
    }
    final pf = platformOverride ?? _keywordSearchPlatform;
    final encoded = Uri.encodeComponent(kw);
    final fullUrl = pf == 'qidian'
        ? '${RankCrawlerMobileService.qdPcHost}/so/$encoded.html'
        : '${RankCrawlerMobileService.fqHost}/search/$encoded';
    final path = pf == 'qidian' ? '/so/$encoded.html' : '/search/$encoded';
    final title = pf == 'qidian' ? '起点搜索·$kw' : '番茄搜索·$kw';
    final board = PresetRankBoard(
      id: 'search_${pf}_${kw.hashCode}',
      platform: pf,
      groupKey: 'search',
      groupLabel: '搜索榜单',
      name: title,
      shortName: title,
      path: path,
      fullUrl: fullUrl,
    );
    final reqSeq = ++_boardFetchSeq;
    setState(() {
      _boardPlatformTab = pf;
      _fetchingBoard = true;
      _rankError = '';
    });
    try {
      final listId = await _crawler.fetchAndSaveBoard(board, _db, topN: _rankTopN);
      if (!mounted || reqSeq != _boardFetchSeq) return;
      await _loadBooks();
      if (!mounted || reqSeq != _boardFetchSeq) return;
      final matched = _rankLists.where((r) => r.id == listId).firstOrNull;
      if (matched != null) {
        if (mounted) setState(() => _lastSearchListId = matched.id);
        await _loadRankItems(matched, expectedSeq: reqSeq);
      }
      if (!mounted || reqSeq != _boardFetchSeq) return;
      _showSnack('搜索完成：$title（${_rankItems.length} 本）');
    } catch (e) {
      if (mounted && reqSeq == _boardFetchSeq) {
        setState(() => _rankError = e.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted && reqSeq == _boardFetchSeq) setState(() => _fetchingBoard = false);
    }
  }

  Future<void> _batchDeconstructSelectedItems(List<MobileRankItem> visibleItems) async {
    if (_batchDeconstructing || _deconstructingItemKey != null) return;
    final targets = visibleItems.where((it) => _selectedRankItemKeys.contains(_rankItemKey(it))).toList();
    if (targets.isEmpty) {
      _showSnack('请先勾选至少 1 本待拆书籍');
      return;
    }
    setState(() {
      _batchDeconstructing = true;
      _batchProgressText = '准备批量拆书（0/${targets.length}）...';
    });
    int okCount = 0;
    int skippedCount = 0;
    try {
      final settings = await _db.getSettings();
      for (int i = 0; i < targets.length; i++) {
        if (!mounted) break;
        final it = targets[i];
        setState(() {
          _deconstructingItemKey = _rankItemKey(it);
          _batchProgressText = '正在拆解 ${i + 1}/${targets.length}：《${it.title}》（前$_deconstructChapters章）...';
        });
        try {
          final pre = await _db.findExistingBookReport(
            platform: it.platform,
            bookId: it.bookId,
            title: it.title,
            author: it.author,
          );
          if (pre != null && pre.status == 'done' && pre.chaptersAnalyzed >= _deconstructChapters) {
            skippedCount++;
          } else {
            await _crawler.deconstructRankItem(
              settings: settings,
              item: it,
              db: _db,
              chapterCount: _deconstructChapters,
            );
            okCount++;
          }
        } catch (_) {}
      }
      await _loadBooks();
      if (mounted) {
        setState(() => _selectedRankItemKeys.clear());
      }
      final skipNote = skippedCount > 0 ? '，复用跳过已拆 $skippedCount 本' : '';
      _showSnack('批量拆书完成：新增/追加 $okCount/${targets.length} 本$skipNote');
    } finally {
      if (mounted) {
        setState(() {
          _batchDeconstructing = false;
          _deconstructingItemKey = null;
          _batchProgressText = '';
        });
      }
    }
  }

  Future<void> _deconstructMobileRankItem(MobileRankItem item) async {
    final key = '${item.platform}:${item.bookId.isNotEmpty ? item.bookId : item.title}';
    if (_deconstructingItemKey != null) return;
    setState(() => _deconstructingItemKey = key);
    try {
      final settings = await _db.getSettings();
      final existing = await _db.findExistingBookReport(
        platform: item.platform,
        bookId: item.bookId,
        title: item.title,
        author: item.author,
      );
      final SyncedBookReport report;
      if (existing != null && existing.status == 'done' && existing.chaptersAnalyzed > 0) {
        report = await _crawler.continueBookReport(
          settings: settings,
          existingReport: existing,
          db: _db,
          addChapters: _deconstructChapters,
        );
        await _loadBooks();
        _showSnack('《${item.title}》已衔接前 ${existing.chaptersAnalyzed} 章记录，续拆追加至第 ${report.chaptersAnalyzed} 章');
      } else {
        report = await _crawler.deconstructRankItem(
          settings: settings,
          item: item,
          db: _db,
          chapterCount: _deconstructChapters,
        );
        await _loadBooks();
        _showSnack('《${item.title}》拆书完成！已保存到拆书报告');
      }
      if (mounted) {
        await _showFullReportModal(report);
      }
    } catch (e) {
      _showSnack('拆书失败: ${e.toString().replaceFirst('Exception: ', '')}');
    } finally {
      if (mounted) setState(() => _deconstructingItemKey = null);
    }
  }

  Future<void> _openChapterReader({
    required String platform,
    required String bookId,
    required String title,
    required String author,
    required String category,
    required String bookUrl,
  }) async {
    if (!mounted) return;
    await presentAdaptiveDetail(
      context: context,
      title: '《$title》· 原文阅读',
      subtitle: [if (author.isNotEmpty) author, if (category.isNotEmpty) category].join(' · '),
      maxDialogWidth: 880,
      maxDialogHeight: 780,
      immersivePhone: true,
      bodyBuilder: (ctx, _) => MobileChapterReaderBody(
        platform: platform,
        bookId: bookId,
        title: title,
        author: author,
        category: category,
        bookUrl: bookUrl,
        onToast: _showSnack,
      ),
    );
  }

  Future<void> _generateMobileWindReport() async {
    final list = _selectedRankList;
    if (list == null || _rankItems.isEmpty || _generatingWind) return;
    setState(() => _generatingWind = true);
    try {
      final settings = await _db.getSettings();
      await _crawler.generateWindReport(
        settings: settings,
        list: list,
        items: _rankItems,
        db: _db,
      );
      await _loadBooks();
      _showSnack('榜单风向洞察已生成，已切换至「榜单风向」查看');
      if (mounted) setState(() => _subTab = 3);
    } catch (e) {
      _showSnack('生成风向失败: ${e.toString().replaceFirst('Exception: ', '')}');
    } finally {
      if (mounted) setState(() => _generatingWind = false);
    }
  }

  Future<void> _loadBookChunks(int bookId) async {
    final list = await _db.listBookChunks(bookId);
    if (mounted) setState(() => _chunks = list);
  }

  Future<void> _importBook() async {
    final picked = await _storage.pickTextFile(extensions: const ['txt', 'md', 'epub']);
    if (picked == null || picked.content.trim().isEmpty || !mounted) return;
    final defaultTitle = picked.name.replaceAll(RegExp(r'\.(txt|md|epub)$', caseSensitive: false), '');
    final titleCtrl = TextEditingController(text: defaultTitle);
    final authorCtrl = TextEditingController();
    final preview = picked.content.length > 180 ? '${picked.content.substring(0, 180)}...' : picked.content;

    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    bool? confirmed;
    if (isWide) {
      confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('导入本地参考书 (RAG)', style: TextStyle(fontSize: 16)),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(controller: titleCtrl, decoration: const InputDecoration(labelText: '书名')),
                  const SizedBox(height: 10),
                  TextField(controller: authorCtrl, decoration: const InputDecoration(labelText: '作者（可选）')),
                  const SizedBox(height: 12),
                  Text('编码识别预览（确认无乱码）：', style: TextStyle(fontSize: 11, color: AppTheme.mutedOf(ctx))),
                  const SizedBox(height: 4),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppTheme.canvasOf(ctx),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: AppTheme.borderOf(ctx)),
                    ),
                    child: Text(preview, style: const TextStyle(fontSize: 11, height: 1.5)),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认切片导入')),
          ],
        ),
      );
    } else {
      confirmed = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (pageCtx) => Scaffold(
            appBar: AppBar(
              title: const Text('导入本地参考书 (RAG)', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
              bottom: PreferredSize(
                preferredSize: const Size.fromHeight(1),
                child: Divider(height: 1, color: AppTheme.borderOf(pageCtx)),
              ),
            ),
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  EditorialCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('参考书信息', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: AppTheme.inkOf(pageCtx))),
                        const SizedBox(height: 12),
                        TextField(controller: titleCtrl, decoration: const InputDecoration(labelText: '书名')),
                        const SizedBox(height: 10),
                        TextField(controller: authorCtrl, decoration: const InputDecoration(labelText: '作者（可选）')),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  EditorialCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('编码识别预览（确认无乱码）', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: AppTheme.inkOf(pageCtx))),
                        const SizedBox(height: 8),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: AppTheme.canvasOf(pageCtx),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: AppTheme.borderOf(pageCtx)),
                          ),
                          child: Text(preview, style: TextStyle(fontSize: 12, height: 1.6, color: AppTheme.inkOf(pageCtx))),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            bottomNavigationBar: Container(
              decoration: BoxDecoration(
                color: AppTheme.surfaceOf(pageCtx),
                border: Border(top: BorderSide(color: AppTheme.borderOf(pageCtx))),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: FilledButton.icon(
                    onPressed: () => Navigator.pop(pageCtx, true),
                    style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 13)),
                    icon: const Icon(Icons.upload_file, size: 17),
                    label: const Text('确认切片导入', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    if (confirmed != true) return;
    final finalTitle = titleCtrl.text.trim().isEmpty ? defaultTitle : titleCtrl.text.trim();
    final finalAuthor = authorCtrl.text.trim();

    final book = await _db.importRagBook(
      title: finalTitle,
      author: finalAuthor,
      fileName: picked.name,
      rawText: picked.content,
    );
    await _loadBooks();
    setState(() => _selectedBook = book);
    if (book.id != null) await _loadBookChunks(book.id!);
    _showSnack('已导入《$finalTitle》（${book.totalChunks} 切片）');
  }

  Future<void> _searchChunks() async {
    final res = await _db.searchRagChunks(
      _searchCtrl.text,
      bookId: _selectedBook?.id,
      dimension: _searchDimension == 'all' ? null : _searchDimension,
      topK: 30,
    );
    if (mounted) setState(() => _chunks = res);
  }

  Future<void> _deepAnalyzeBook(RagBook book, {required bool all}) async {
    if (book.id == null || _analyzingBookId != null) return;
    final remaining = (book.totalChunks - book.deepAnalyzedChunks).clamp(1, book.totalChunks);
    final targetTotal = all ? remaining : 15;
    setState(() {
      _analyzingBookId = book.id;
      _cancelAnalyze = false;
      _analyzeProgress = 0;
      _analyzeStatus = all ? '准备全本拆解《${book.title}》...' : '正在拆解 15 切片...';
    });
    int doneCount = 0;
    try {
      while (true) {
        if (_cancelAnalyze) break;
        // Re-read settings on every batch so model changes take effect immediately
        final settings = await _db.getSettings();
        final pending = await _db.listPendingAnalyzeChunks(book.id!, limit: 15);
        if (pending.isEmpty) break;

        final itemsText = pending
            .asMap()
            .entries
            .map((e) => '[${e.key}] ${e.value.content.length > 320 ? e.value.content.substring(0, 320) : e.value.content}')
            .join('\n\n');
        final raw = await _llm.chatCompletion(
          settings,
          [
            {
              'role': 'user',
              'content':
                  '你是资深网文拆书编辑。请多维度拆解以下 ${pending.length} 个片段，返回 JSON 数组：[{"summary":"25字梗概","tags":["战斗"],"dims":{"characters":"人物","scene":"场景","action":"打斗","emotion":"情绪","expression":"微表情","plot":"情节","items":"物品","dialogue_style":"台词","sensory":"感官","technique":"技法"}}]\n\n$itemsText',
            }
          ],
          tier: 'fast',
          temperature: 0.2,
          scene: 'rag.chunk_deep_analyze',
          sceneDetail: '《${book.title}》(${pending.length}片)',
        );
        final match = RegExp(r'\[[\s\S]*\]').firstMatch(raw);
        if (match == null) break;
        final list = jsonDecode(match.group(0)!) as List;
        for (int i = 0; i < list.length && i < pending.length; i++) {
          final item = list[i];
          if (item is! Map) continue;
          final ch = pending[i];
          final summary = (item['summary'] ?? ch.summary).toString();
          final tags = (item['tags'] as List?)?.map((e) => e.toString()).toList() ?? ch.tags;
          final rawDims = item['dims'];
          final dims = <String, String>{};
          if (rawDims is Map) {
            rawDims.forEach((k, v) {
              final s = v.toString().trim();
              if (s.isNotEmpty) dims[k.toString()] = s;
            });
          }
          if (ch.id != null) {
            await _db.updateChunkAnalysis(
              chunkId: ch.id!,
              bookId: book.id!,
              summary: summary,
              tags: tags,
              dimensions: dims,
            );
            doneCount++;
          }
        }
        if (!mounted) return;
        setState(() {
          _analyzeProgress = (doneCount / targetTotal).clamp(0.0, 1.0);
          _analyzeStatus = _cancelAnalyze
              ? '已终止拆书（已保存 $doneCount 切片）'
              : '《${book.title}》拆解中：$doneCount / $targetTotal 切片 (${(_analyzeProgress * 100).round()}%)';
        });
        if (!all || _cancelAnalyze) break;
      }
      await _loadBooks();
      if (_selectedBook?.id == book.id) await _loadBookChunks(book.id!);
      _showSnack(_cancelAnalyze ? '已手动终止拆书，已保存 $doneCount 个切片' : '拆解完成，本次更新 $doneCount 个切片');
    } catch (e) {
      _showSnack('拆解失败: $e');
    } finally {
      if (mounted) {
        setState(() {
          _analyzingBookId = null;
          _cancelAnalyze = false;
          _analyzeStatus = '';
        });
      }
    }
  }

  Future<void> _generateMacroReport(RagBook book) async {
    if (book.id == null || _macroLoading) return;
    setState(() => _macroLoading = true);
    try {
      final settings = await _db.getSettings();
      final allChunks = await _db.listBookChunks(book.id!, limit: 120);
      if (allChunks.isEmpty) throw Exception('暂无切片数据');
      final n = allChunks.length;
      final idxs = <int>{
        for (int i = 0; i < n && i < 4; i++) i,
        if (n > 6) n ~/ 3,
        if (n > 8) (n * 2) ~/ 3,
        if (n > 4) n - 1,
      };
      final sampleText = idxs
          .map((i) => '[${allChunks[i].chapterTitle}] ${allChunks[i].content.length > 450 ? allChunks[i].content.substring(0, 450) : allChunks[i].content}')
          .join('\n\n---\n\n');

      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content':
                '你是资深网文拆书编辑。请输出全书深度拆书报告，严格返回合法 JSON：{"story_overview":"讲了什么故事与卖点","deconstruction_dimensions":{"genre_positioning":"题材切口","pov_and_hook":"视角与钩子","thrill_mechanism":"爽点机制","pacing_rhythm":"节奏规律"},"world_bible":"世界观与金手指","character_cards":[{"name":"角色名","role":"定位","personality":"性格","desire_and_flaw":"欲望与缺陷","ability":"能力","arc":"弧光"}],"character_relations":"人物关系网","golden_three_chapters":"黄金三章拆解","plot_and_pacing":"情节节奏","style_and_techniques":"文风与技法"}',
          },
          {'role': 'user', 'content': '书名：《${book.title}》\n\n$sampleText'},
        ],
        tier: 'architect',
        temperature: 0.45,
        scene: 'rag.book_report',
        sceneDetail: '《${book.title}》',
      );
      final match = RegExp(r'\{[\s\S]*\}').firstMatch(raw);
      if (match == null) throw Exception('未能解析拆书报告 JSON');
      await _db.updateBookReport(book.id!, match.group(0)!);
      await _loadBooks();
      final refreshed = _books.where((b) => b.id == book.id).firstOrNull;
      if (mounted && refreshed != null) {
        setState(() => _selectedBook = refreshed);
      }
      _showSnack('全书拆书报告已生成');
    } catch (e) {
      _showSnack('生成失败: $e');
    } finally {
      if (mounted) setState(() => _macroLoading = false);
    }
  }

  int get _totalFusionSelected => _fusionIds.length + _fusionReportIds.length;

  Future<void> _runFusion() async {
    if (_totalFusionSelected < 2) {
      setState(() => _fusionError = '请至少勾选 2 本拆书报告或本地参考书');
      return;
    }
    setState(() {
      _fusing = true;
      _fusionError = '';
    });
    try {
      final settings = await _db.getSettings();
      final samples = <String>[];
      for (final rid in _fusionReportIds) {
        final rec = _bookReports.where((r) => r.id == rid).firstOrNull;
        if (rec == null) continue;
        Map<String, dynamic>? parsed;
        if (rec.reportJson.isNotEmpty) {
          try {
            final dec = jsonDecode(rec.reportJson);
            if (dec is Map) parsed = Map<String, dynamic>.from(dec);
          } catch (_) {}
        }
        final verdict = (parsed?['summary_verdict'] ?? '').toString().trim();
        final pkg = parsed?['commercial_packaging'] is Map
            ? Map<String, dynamic>.from(parsed!['commercial_packaging'] as Map)
            : null;
        final formulas = parsed?['reusable_formulas'] is List ? (parsed!['reusable_formulas'] as List).take(2).join('；') : '';
        final parts = <String>[
          if (rec.category.isNotEmpty) '分类：${rec.category}',
          if (verdict.isNotEmpty) '核心定调：$verdict',
          if (pkg != null && (pkg['goldfinger_loop'] ?? '').toString().isNotEmpty) '金手指闭环：${pkg['goldfinger_loop']}',
          if (formulas.isNotEmpty) '可复用公式：$formulas',
          if (rec.synopsis.isNotEmpty && verdict.isEmpty) '简介：${rec.synopsis.length > 180 ? rec.synopsis.substring(0, 180) : rec.synopsis}',
        ];
        samples.add('【拆书报告】《${rec.title}》：\n${parts.join('\n')}');
      }
      for (final bid in _fusionIds) {
        final book = _books.where((b) => b.id == bid).firstOrNull;
        final chs = await _db.listBookChunks(bid, limit: 3);
        final text = chs
            .map((c) => '[${c.chapterTitle}] ${c.summary.isNotEmpty ? c.summary : (c.content.length > 160 ? c.content.substring(0, 160) : c.content)}')
            .join('\n');
        samples.add('【参考书】《${book?.title ?? '参考书'}》：\n$text');
      }

      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content':
                '你是金牌网文策划。请融合以下多本拆书报告/参考书的核心爽点、金手指与叙事结构，输出 3 套差异化新书选题，严格输出合法 JSON：{"proposals":[{"title":"书名","genre":"流派","logline":"核心卖点","goldfinger":"金手指","conflict":"核心冲突","fusion_notes":"融合拆解"}]}',
          },
          {
            'role': 'user',
            'content': '额外偏好：${_fusionFocusCtrl.text.trim()}\n\n${samples.join('\n\n')}',
          },
        ],
        tier: 'architect',
        temperature: 0.75,
        scene: 'rag.fuse_books',
        sceneDetail: '融合$_totalFusionSelected本样本',
      );
      final match = RegExp(r'\{[\s\S]*\}').firstMatch(raw);
      if (match == null) throw Exception('未能解析融合选题 JSON');
      final decoded = jsonDecode(match.group(0)!) as Map<String, dynamic>;
      final list = (decoded['proposals'] as List?) ?? [];
      if (!mounted) return;
      setState(() {
        _proposals = list.map((e) => FusionProposal.fromJson(e as Map<String, dynamic>)).toList();
      });
    } catch (e) {
      if (mounted) setState(() => _fusionError = e.toString());
    } finally {
      if (mounted) setState(() => _fusing = false);
    }
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 2)));
  }

  Future<void> _openExternalUrl(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) return;
    bool opened = false;
    try {
      final res = await _externalUrlChannel.invokeMethod<bool>('openUrl', {'url': url});
      opened = res == true;
    } catch (_) {
      opened = false;
    }
    if (!opened) {
      await Clipboard.setData(ClipboardData(text: url));
      _showSnack('已复制原书链接，可在浏览器中粘贴打开');
    }
  }

  String _sourceModeLabel(String mode) {
    if (mode == 'local_rag_fulltext') return '本地全文实拆';
    if (mode == 'online_free_chapters') return '在线免费章实拆';
    if (mode == 'metadata_only') return '仅简介推演';
    return mode.isNotEmpty ? mode : '榜单拆书';
  }

  Future<void> _showRagBookDetailModal(RagBook book) async {
    if (!mounted) return;
    Map<String, dynamic>? macroReport;
    if (book.bookReport.isNotEmpty) {
      try {
        final dec = jsonDecode(book.bookReport);
        if (dec is Map) macroReport = Map<String, dynamic>.from(dec);
      } catch (_) {}
    }
    final overview = (macroReport?['story_overview'] ?? '').toString().trim();
    final charLabel = book.totalChars > 0 ? '${(book.totalChars / 10000).toStringAsFixed(1)} 万字' : '—';

    await presentAdaptiveDetail(
      context: context,
      title: '《${book.title}》',
      subtitle: '作者：${book.author.isNotEmpty ? book.author : '未知作者'} · 导入于 ${book.createdAt}',
      maxDialogWidth: 560,
      maxDialogHeight: 620,
      bodyBuilder: (ctx, _) {
        final ink = AppTheme.inkOf(ctx);
        final muted = AppTheme.mutedOf(ctx);
        final border = AppTheme.borderOf(ctx);
        final canvas = AppTheme.canvasOf(ctx);
        final cardBg = AppTheme.cardOf(ctx);

        Widget metricBox(String label, String val) => Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: canvas,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: TextStyle(fontSize: 10, color: muted)),
                    const SizedBox(height: 2),
                    Text(val, style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: ink)),
                  ],
                ),
              ),
            );

        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: cardBg,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: border),
                  ),
                  child: Text('本地参考书库 (RAG)', style: TextStyle(fontSize: 10.5, color: muted)),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  metricBox('切片总数', '${book.totalChunks} 块'),
                  const SizedBox(width: 8),
                  metricBox('总字数', charLabel),
                  const SizedBox(width: 8),
                  metricBox('已深拆切片', '${book.deepAnalyzedChunks} 块'),
                ],
              ),
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: canvas,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: border),
                ),
                child: Text('源文件：${book.fileName}', style: TextStyle(fontSize: 11.5, color: ink)),
              ),
              if (overview.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text('全书概览', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: ink)),
                const SizedBox(height: 4),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: canvas,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: border),
                  ),
                  child: SelectableText(overview, style: TextStyle(fontSize: 12, height: 1.55, color: ink)),
                ),
              ],
            ],
          ),
        );
      },
      footerBuilder: (ctx, isDialog) => Wrap(
        spacing: 8,
        runSpacing: 6,
        alignment: WrapAlignment.end,
        children: [
          if (_subTab != 0)
            OutlinedButton(
              onPressed: () {
                Navigator.pop(ctx);
                setState(() {
                  _selectedBook = book;
                  _subTab = 0;
                });
                if (book.id != null) _loadBookChunks(book.id!);
              },
              child: const Text('查看切片', style: TextStyle(fontSize: 12)),
            ),
          if (_subTab != 2)
            FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                setState(() {
                  _selectedBook = book;
                  _subTab = 2;
                });
              },
              child: const Text('查看拆书报告', style: TextStyle(fontSize: 12)),
            ),
          if (isDialog)
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('关闭', style: TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  Future<void> _showReportDetailModal(SyncedBookReport rec) async {
    if (!mounted) return;
    Map<String, dynamic>? parsed;
    if (rec.reportJson.isNotEmpty) {
      try {
        final dec = jsonDecode(rec.reportJson);
        if (dec is Map) parsed = Map<String, dynamic>.from(dec);
      } catch (_) {}
    }
    final verdict = (parsed?['summary_verdict'] ?? '').toString().trim();
    final bookUrl = rec.resolvedBookUrl;
    final platLabel = rec.platform == 'qidian'
        ? '起点中文网'
        : rec.platform == 'fanqie'
            ? '番茄小说网'
            : '自定义榜单';
    final platColor = rec.platform == 'qidian'
        ? const Color(0xFFBF2C24)
        : rec.platform == 'fanqie'
            ? const Color(0xFFFA6725)
            : AppTheme.mutedOf(context);
    final tags = (rec.tags.isNotEmpty ? rec.tags : (rec.category.isNotEmpty ? [rec.category] : <String>[]))
        .take(8)
        .toList();

    await presentAdaptiveDetail(
      context: context,
      title: '《${rec.title}》',
      subtitle: [
        rec.author.isNotEmpty ? rec.author : '未知作者',
        if (rec.category.isNotEmpty) rec.category,
        if (rec.bookId.isNotEmpty) 'ID ${rec.bookId}',
      ].join(' · '),
      maxDialogWidth: 680,
      maxDialogHeight: 740,
      bodyBuilder: (ctx, _) {
        final ink = AppTheme.inkOf(ctx);
        final muted = AppTheme.mutedOf(ctx);
        final border = AppTheme.borderOf(ctx);
        final canvas = AppTheme.canvasOf(ctx);
        final cardBg = AppTheme.cardOf(ctx);

        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 72,
                    height: 96,
                    decoration: BoxDecoration(
                      color: canvas,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: border),
                    ),
                    clipBehavior: Clip.antiAlias,
                    alignment: Alignment.center,
                    child: rec.coverUrl.isNotEmpty
                        ? Image.network(
                            rec.coverUrl,
                            fit: BoxFit.cover,
                            width: 72,
                            height: 96,
                            errorBuilder: (_, __, ___) => Padding(
                              padding: const EdgeInsets.all(6),
                              child: Text(rec.title, maxLines: 3, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: TextStyle(fontSize: 10, color: muted)),
                            ),
                          )
                        : Padding(
                            padding: const EdgeInsets.all(6),
                            child: Text(rec.title, maxLines: 3, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: TextStyle(fontSize: 10, color: muted)),
                          ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 5,
                          runSpacing: 4,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(color: platColor.withAlpha(30), borderRadius: BorderRadius.circular(5)),
                              child: Text(platLabel, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: platColor)),
                            ),
                            ...tags.map(
                              (tg) => Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(color: cardBg, borderRadius: BorderRadius.circular(5), border: Border.all(color: border)),
                                child: Text(tg, style: TextStyle(fontSize: 10.5, color: ink)),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '拆解进度：已拆前 ${rec.chaptersAnalyzed} 章 · ${_sourceModeLabel(rec.sourceMode)}',
                          style: TextStyle(fontSize: 11.5, color: muted),
                        ),
                        if (rec.statsText.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                            decoration: BoxDecoration(color: canvas, borderRadius: BorderRadius.circular(7), border: Border.all(color: border)),
                            child: Text(rec.statsText, style: TextStyle(fontSize: 11.5, height: 1.45, color: ink)),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
              if (rec.synopsis.trim().isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('作品简介', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: ink)),
                const SizedBox(height: 4),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: canvas, borderRadius: BorderRadius.circular(8), border: Border.all(color: border)),
                  child: SelectableText(rec.synopsis.trim(), style: TextStyle(fontSize: 12, height: 1.55, color: ink)),
                ),
              ],
              if (verdict.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('核心商业定调', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: ink)),
                const SizedBox(height: 4),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: canvas, borderRadius: BorderRadius.circular(8), border: Border.all(color: border)),
                  child: SelectableText(verdict, style: TextStyle(fontSize: 12, height: 1.55, color: ink)),
                ),
              ],
              if (rec.bookId.isNotEmpty && (rec.platform == 'fanqie' || rec.platform == 'qidian')) ...[
                const SizedBox(height: 12),
                MobileBookReviewsSection(platform: rec.platform, bookId: rec.bookId),
              ],
            ],
          ),
        );
      },
      footerBuilder: (ctx, isDialog) {
        if (isDialog) {
          return Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              if (parsed != null)
                FilledButton(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _showFullReportModal(rec);
                  },
                  child: const Text('展开拆书报告', style: TextStyle(fontSize: 12)),
                ),
              if (rec.bookId.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _openChapterReader(
                      platform: rec.platform,
                      bookId: rec.bookId,
                      title: rec.title,
                      author: rec.author,
                      category: rec.category,
                      bookUrl: bookUrl,
                    );
                  },
                  icon: const Icon(Icons.menu_book_outlined, size: 14),
                  label: const Text('试读/导出', style: TextStyle(fontSize: 12)),
                ),
              if (bookUrl.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: () => _openExternalUrl(bookUrl),
                  icon: const Icon(Icons.open_in_new_rounded, size: 14),
                  label: const Text('打开原网页', style: TextStyle(fontSize: 12)),
                ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('关闭', style: TextStyle(fontSize: 12)),
              ),
            ],
          );
        }
        return Row(
          children: [
            if (parsed != null)
              Expanded(
                child: FilledButton(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _showFullReportModal(rec);
                  },
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                    minimumSize: Size.zero,
                  ),
                  child: const Text('展开拆书报告', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                ),
              ),
            if (parsed != null && rec.bookId.isNotEmpty) const SizedBox(width: 8),
            if (rec.bookId.isNotEmpty)
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _openChapterReader(
                      platform: rec.platform,
                      bookId: rec.bookId,
                      title: rec.title,
                      author: rec.author,
                      category: rec.category,
                      bookUrl: bookUrl,
                    );
                  },
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                    minimumSize: Size.zero,
                  ),
                  icon: const Icon(Icons.menu_book_outlined, size: 15),
                  label: const Text('试读/导出', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                ),
              ),
            if (bookUrl.isNotEmpty) ...[
              const SizedBox(width: 8),
              Tooltip(
                message: '打开原网页',
                child: OutlinedButton(
                  onPressed: () => _openExternalUrl(bookUrl),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
                    minimumSize: Size.zero,
                  ),
                  child: const Icon(Icons.open_in_new_rounded, size: 16),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  Future<void> _showFullReportModal(SyncedBookReport rec) async {
    if (!mounted) return;
    Map<String, dynamic>? parsed;
    if (rec.reportJson.isNotEmpty) {
      try {
        final dec = jsonDecode(rec.reportJson);
        if (dec is Map) parsed = Map<String, dynamic>.from(dec);
      } catch (_) {}
    }
    final verdict = (parsed?['summary_verdict'] ?? '').toString().trim();
    final pkg = parsed?['commercial_packaging'] is Map
        ? Map<String, dynamic>.from(parsed!['commercial_packaging'] as Map)
        : null;
    final g3 = parsed?['golden_three_chapters'] is Map
        ? Map<String, dynamic>.from(parsed!['golden_three_chapters'] as Map)
        : null;
    final pacing = parsed?['pacing_and_expectation'] is Map
        ? Map<String, dynamic>.from(parsed!['pacing_and_expectation'] as Map)
        : null;
    final beats = parsed?['chapter_beats'] is List ? parsed!['chapter_beats'] as List : const [];
    final dnaRules = parsed?['style_dna_rules'] is List ? parsed!['style_dna_rules'] as List : const [];
    final sceneDnaRaw = parsed?['scene_style_dna'] is Map
        ? Map<String, dynamic>.from(parsed!['scene_style_dna'] as Map)
        : const <String, dynamic>{};
    final sceneDnaEntries = const [
      ('global', '全局基调'),
      ('battle', '战斗交锋'),
      ('dialogue', '群像对话'),
      ('thrill', '爆发反转'),
      ('daily', '日常发育'),
      ('suspense', '悬疑压迫'),
      ('scene', '环境交互'),
    ]
        .where((e) => (sceneDnaRaw[e.$1] ?? '').toString().trim().isNotEmpty)
        .map((e) => (e.$2, sceneDnaRaw[e.$1].toString().trim()))
        .toList();
    final formulas = parsed?['reusable_formulas'] is List ? parsed!['reusable_formulas'] as List : const [];
    final feedbackAudit = parsed?['reader_feedback_audit'] is Map
        ? Map<String, dynamic>.from(parsed!['reader_feedback_audit'] as Map)
        : null;
    final auditHighlights = feedbackAudit?['validated_highlights'] is List
        ? feedbackAudit!['validated_highlights'] as List
        : const [];
    final auditPoisons = feedbackAudit?['poison_points'] is List
        ? feedbackAudit!['poison_points'] as List
        : const [];
    final bookUrl = rec.resolvedBookUrl;
    final platLabel = rec.platform == 'qidian'
        ? '起点'
        : rec.platform == 'fanqie'
            ? '番茄'
            : '自定义';

    await presentAdaptiveDetail(
      context: context,
      title: '《${rec.title}》· 拆书报告',
      subtitle: [
        '$platLabel · 前${rec.chaptersAnalyzed}章',
        if (rec.author.isNotEmpty) rec.author,
        if (rec.category.isNotEmpty) rec.category,
      ].join(' · '),
      maxDialogWidth: 860,
      maxDialogHeight: 760,
      bodyBuilder: (ctx, _) {
        final ink = AppTheme.inkOf(ctx);
        final secondary = AppTheme.secondaryInkOf(ctx);
        final muted = AppTheme.mutedOf(ctx);
        final border = AppTheme.borderOf(ctx);
        final canvas = AppTheme.canvasOf(ctx);
        final accent = AppTheme.accentOf(ctx);

        Widget sectionCard(String heading, List<Widget> children) => EditorialCard(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(13),
              radius: 10,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 3,
                        height: 13,
                        margin: const EdgeInsets.only(right: 7),
                        decoration: BoxDecoration(color: accent, borderRadius: BorderRadius.circular(2)),
                      ),
                      Expanded(
                        child: Text(heading, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 9),
                  ...children,
                ],
              ),
            );

        Widget kvRow(String label, String val) => Padding(
              padding: const EdgeInsets.only(bottom: 7),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: accent)),
                  const SizedBox(height: 2),
                  Text(val, style: TextStyle(fontSize: 12.5, height: 1.55, color: secondary)),
                ],
              ),
            );

        return Container(
          color: canvas,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (verdict.isNotEmpty)
                  sectionCard('核心商业判断', [
                    SelectableText(verdict, style: TextStyle(fontSize: 13, height: 1.65, color: ink)),
                  ]),
                if (pkg != null)
                  sectionCard('商业包装与金手指', [
                    if ((pkg['title_formula'] ?? '').toString().isNotEmpty)
                      kvRow('书名钩子', '${pkg['title_formula']}'),
                    if ((pkg['logline'] ?? '').toString().isNotEmpty)
                      kvRow('一句话卖点', '${pkg['logline']}'),
                    if ((pkg['target_audience'] ?? '').toString().isNotEmpty)
                      kvRow('受众画像', '${pkg['target_audience']}'),
                    if ((pkg['goldfinger_grade'] ?? '').toString().isNotEmpty)
                      kvRow('金手指评级', '${pkg['goldfinger_grade']}'),
                    if ((pkg['goldfinger_loop'] ?? '').toString().isNotEmpty)
                      kvRow('变现闭环', '${pkg['goldfinger_loop']}'),
                  ]),
                if (g3 != null)
                  sectionCard('黄金三章手术', [
                    if ((g3['ch1'] ?? '').toString().isNotEmpty) kvRow('第 1 章', '${g3['ch1']}'),
                    if ((g3['ch2'] ?? '').toString().isNotEmpty) kvRow('第 2 章', '${g3['ch2']}'),
                    if ((g3['ch3'] ?? '').toString().isNotEmpty) kvRow('第 3 章', '${g3['ch3']}'),
                  ]),
                if (pacing != null)
                  sectionCard('爽点节奏与期待感阶梯', [
                    if ((pacing['climax_cycle'] ?? '').toString().isNotEmpty)
                      kvRow('爽点周期', '${pacing['climax_cycle']}'),
                    if ((pacing['expectation_ladder'] ?? '').toString().isNotEmpty)
                      kvRow('期待感阶梯', '${pacing['expectation_ladder']}'),
                    if ((pacing['reaction_chain'] ?? '').toString().isNotEmpty)
                      kvRow('群像反应链', '${pacing['reaction_chain']}'),
                  ]),
                if (beats.isNotEmpty)
                  sectionCard('逐章节拍 (${beats.length} 节)', [
                    ...beats.whereType<Map>().take(25).map(
                          (bt) => Container(
                            margin: const EdgeInsets.only(bottom: 7),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: canvas,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: border, width: 0.7),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Text(
                                      '第${bt['chapter_num'] ?? ''}章',
                                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: ink),
                                    ),
                                    if ((bt['role'] ?? '').toString().isNotEmpty) ...[
                                      const SizedBox(width: 6),
                                      EditorialBadge(label: '${bt['role']}', color: accent),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  [
                                    if ((bt['setup_cost'] ?? '').toString().trim().isNotEmpty) '压抑代价：${bt['setup_cost']}',
                                    if ((bt['info_asymmetry'] ?? '').toString().trim().isNotEmpty) '信息差：${bt['info_asymmetry']}',
                                    '冲突：${bt['conflict'] ?? ''}',
                                    '爽点：${bt['payoff'] ?? ''}',
                                    '钩子：${bt['hook'] ?? ''}',
                                  ].join('\n'),
                                  style: TextStyle(fontSize: 12, height: 1.5, color: secondary),
                                ),
                              ],
                            ),
                          ),
                        ),
                  ]),
                if (sceneDnaEntries.isNotEmpty)
                  sectionCard('分场景文风 DNA (${sceneDnaEntries.length})', [
                    for (final entry in sceneDnaEntries) kvRow(entry.$1, entry.$2),
                  ]),
                if (dnaRules.isNotEmpty)
                  sectionCard('文风 DNA 硬规', [
                    for (final r in dnaRules)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 5),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 7, right: 7),
                              child: Container(width: 4, height: 4, decoration: BoxDecoration(color: accent, shape: BoxShape.circle)),
                            ),
                            Expanded(child: Text('$r', style: TextStyle(fontSize: 12.5, height: 1.55, color: secondary))),
                          ],
                        ),
                      ),
                  ]),
                if (formulas.isNotEmpty)
                  sectionCard('可复用仿写公式与避坑', [
                    for (final f in formulas)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 5),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 7, right: 7),
                              child: Container(width: 4, height: 4, decoration: BoxDecoration(color: muted, shape: BoxShape.circle)),
                            ),
                            Expanded(child: Text('$f', style: TextStyle(fontSize: 12.5, height: 1.55, color: secondary))),
                          ],
                        ),
                      ),
                  ]),
                if (feedbackAudit != null &&
                    ((feedbackAudit['sentiment_summary'] ?? '').toString().trim().isNotEmpty ||
                        auditHighlights.isNotEmpty ||
                        auditPoisons.isNotEmpty))
                  sectionCard('读者实测口碑与毒点复盘', [
                    if ((feedbackAudit['sentiment_summary'] ?? '').toString().trim().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text((feedbackAudit['sentiment_summary'] ?? '').toString().trim(), style: TextStyle(fontSize: 12.5, height: 1.55, color: ink)),
                      ),
                    if (auditHighlights.isNotEmpty) ...[
                      const Text('▸ 读者实测高光', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.emeraldAccent)),
                      const SizedBox(height: 4),
                      ...auditHighlights.whereType<Map>().take(6).map(
                            (hl) => Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: Text(
                                '• ${hl['chapter_num'] != null ? '第${hl['chapter_num']}章 ' : ''}${hl['excerpt_hint'] ?? ''}：${hl['why_it_works'] ?? ''}',
                                style: TextStyle(fontSize: 12, height: 1.5, color: secondary),
                              ),
                            ),
                          ),
                      const SizedBox(height: 6),
                    ],
                    if (auditPoisons.isNotEmpty) ...[
                      const Text('▸ 读者吐槽毒点与避坑', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.dangerRose)),
                      const SizedBox(height: 4),
                      ...auditPoisons.whereType<Map>().take(6).map(
                            (pp) => Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: Text(
                                '• ${(pp['location'] ?? '').toString().isNotEmpty ? '[${pp['location']}] ' : ''}${pp['issue'] ?? ''}${(pp['avoidance_rule'] ?? '').toString().isNotEmpty ? ' → 避坑：${pp['avoidance_rule']}' : ''}',
                                style: TextStyle(fontSize: 12, height: 1.5, color: secondary),
                              ),
                            ),
                          ),
                    ],
                  ]),
              ],
            ),
          ),
        );
      },
      footerBuilder: (ctx, isDialog) {
        if (isDialog) {
          return Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              if (rec.bookId.isNotEmpty)
                FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _openChapterReader(
                      platform: rec.platform,
                      bookId: rec.bookId,
                      title: rec.title,
                      author: rec.author,
                      category: rec.category,
                      bookUrl: bookUrl,
                    );
                  },
                  icon: const Icon(Icons.menu_book_outlined, size: 14),
                  label: const Text('试读/导出', style: TextStyle(fontSize: 12)),
                ),
              if (rec.id != null)
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    setState(() {
                      if (!_fusionReportIds.contains(rec.id) && _totalFusionSelected < 5) {
                        _fusionReportIds.add(rec.id!);
                      }
                      _subTab = 1;
                    });
                  },
                  icon: const Icon(Icons.auto_awesome, size: 14),
                  label: const Text('加入融书', style: TextStyle(fontSize: 12)),
                ),
              if (bookUrl.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: () => _openExternalUrl(bookUrl),
                  icon: const Icon(Icons.open_in_new_rounded, size: 14),
                  label: const Text('打开原网页', style: TextStyle(fontSize: 12)),
                ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('关闭', style: TextStyle(fontSize: 12)),
              ),
            ],
          );
        }
        return Row(
          children: [
            if (rec.bookId.isNotEmpty)
              Expanded(
                child: FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _openChapterReader(
                      platform: rec.platform,
                      bookId: rec.bookId,
                      title: rec.title,
                      author: rec.author,
                      category: rec.category,
                      bookUrl: bookUrl,
                    );
                  },
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                    minimumSize: Size.zero,
                  ),
                  icon: const Icon(Icons.menu_book_outlined, size: 15),
                  label: const Text('试读/导出', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                ),
              ),
            if (rec.bookId.isNotEmpty && rec.id != null) const SizedBox(width: 8),
            if (rec.id != null)
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    setState(() {
                      if (!_fusionReportIds.contains(rec.id) && _totalFusionSelected < 5) {
                        _fusionReportIds.add(rec.id!);
                      }
                      _subTab = 1;
                    });
                  },
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                    minimumSize: Size.zero,
                  ),
                  icon: const Icon(Icons.auto_awesome, size: 15),
                  label: const Text('加入融书', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                ),
              ),
            if (bookUrl.isNotEmpty) ...[
              const SizedBox(width: 8),
              Tooltip(
                message: '打开原网页',
                child: OutlinedButton(
                  onPressed: () => _openExternalUrl(bookUrl),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
                    minimumSize: Size.zero,
                  ),
                  child: const Icon(Icons.open_in_new_rounded, size: 16),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  Future<void> _showRankItemDetailModal(MobileRankItem item) async {
    if (!mounted) return;
    final bookUrl = item.resolvedBookUrl;
    final platLabel = item.platform == 'qidian'
        ? '起点中文网'
        : item.platform == 'fanqie'
            ? '番茄小说网'
            : '网文榜单';
    final platColor = item.platform == 'qidian'
        ? AppTheme.qidianCrimson
        : item.platform == 'fanqie'
            ? AppTheme.fanqieOrange
            : AppTheme.mutedOf(context);
    final matchedRep = _bookReports.where((r) => r.title == item.title || (item.bookId.isNotEmpty && r.bookId == item.bookId)).firstOrNull;

    String liveSynopsis = item.synopsis;
    List<String> liveTags = item.category.isNotEmpty ? [item.category] : <String>[];
    String liveWordCount = '';
    String liveStatus = '';
    String liveLatest = '';
    bool syncingDetail = false;
    bool detailSynced = false;

    await presentAdaptiveDetail(
      context: context,
      title: '#${item.rankNum} 《${item.title}》',
      subtitle: [
        platLabel,
        item.author.isNotEmpty ? item.author : '未知作者',
        if (item.category.isNotEmpty) item.category,
      ].join(' · '),
      maxDialogWidth: 680,
      maxDialogHeight: 740,
      bodyBuilder: (ctx, _) {
        return StatefulBuilder(
          builder: (sCtx, setDetailState) {
            final ink = AppTheme.inkOf(sCtx);
            final muted = AppTheme.mutedOf(sCtx);
            final border = AppTheme.borderOf(sCtx);
            final canvas = AppTheme.canvasOf(sCtx);

            Future<void> syncOriginalDetail() async {
              if (syncingDetail || (item.bookId.isEmpty && bookUrl.isEmpty)) return;
              setDetailState(() => syncingDetail = true);
              try {
                final fetched = await _crawler.fetchBookDetail(
                  platform: item.platform,
                  bookId: item.bookId,
                  bookUrl: bookUrl,
                );
                if (!sCtx.mounted) return;
                final fSyn = (fetched['synopsis'] ?? '').toString().trim();
                final fTags = (fetched['tags'] as List?)?.map((e) => e.toString()).where((e) => e.isNotEmpty).toList() ?? <String>[];
                final fWc = (fetched['word_count'] ?? '').toString().trim();
                final fSt = (fetched['status'] ?? '').toString().trim();
                final fLast = (fetched['latest_chapter'] ?? '').toString().trim();
                setDetailState(() {
                  if (fSyn.isNotEmpty) liveSynopsis = fSyn;
                  if (fTags.isNotEmpty) liveTags = fTags;
                  if (fWc.isNotEmpty) liveWordCount = fWc;
                  if (fSt.isNotEmpty) liveStatus = fSt;
                  if (fLast.isNotEmpty) liveLatest = fLast;
                  detailSynced = fSyn.isNotEmpty || fTags.isNotEmpty || fWc.isNotEmpty;
                });
              } finally {
                if (sCtx.mounted) setDetailState(() => syncingDetail = false);
              }
            }

            return Container(
              color: AppTheme.surfaceOf(sCtx),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 78,
                          height: 106,
                          decoration: BoxDecoration(
                            color: canvas,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: border, width: 0.7),
                          ),
                          clipBehavior: Clip.antiAlias,
                          alignment: Alignment.center,
                          child: item.coverUrl.isNotEmpty
                              ? Image.network(
                                  item.coverUrl,
                                  fit: BoxFit.cover,
                                  width: 78,
                                  height: 106,
                                  errorBuilder: (_, __, ___) => Text('#${item.rankNum}', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: platColor)),
                                )
                              : Text('#${item.rankNum}', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: platColor)),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 5,
                                runSpacing: 5,
                                children: [
                                  EditorialBadge(label: platLabel, color: platColor),
                                  if (liveStatus.isNotEmpty) EditorialBadge(label: liveStatus),
                                  if (liveWordCount.isNotEmpty) EditorialBadge(label: liveWordCount),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Text(
                                item.author.isNotEmpty ? item.author : '未知作者',
                                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: ink),
                              ),
                              if (liveTags.isNotEmpty) ...[
                                const SizedBox(height: 7),
                                Wrap(
                                  spacing: 5,
                                  runSpacing: 5,
                                  children: liveTags.take(6).map((t) => EditorialBadge(label: t)).toList(),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (item.statsText.isNotEmpty || liveLatest.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      Builder(
                        builder: (_) {
                          final cleanStats = RankCrawlerMobileService.cleanRankStatsText(
                            item.statsText,
                            category: item.category,
                          );
                          if (cleanStats.isEmpty && liveLatest.isEmpty) return const SizedBox.shrink();
                          return Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                            decoration: BoxDecoration(
                              color: canvas,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (cleanStats.isNotEmpty)
                                  Text(cleanStats, style: TextStyle(fontSize: 12, color: ink, height: 1.45)),
                                if (liveLatest.isNotEmpty && !cleanStats.contains(liveLatest)) ...[
                                  if (cleanStats.isNotEmpty) const SizedBox(height: 3),
                                  Text('最新更新：$liveLatest', style: TextStyle(fontSize: 11.5, color: muted)),
                                ],
                              ],
                            ),
                          );
                        },
                      ),
                    ],
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      child: Divider(height: 0.7, thickness: 0.7, color: border),
                    ),
                    Row(
                      children: [
                        Text('作品简介', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: ink)),
                        const Spacer(),
                        if (detailSynced)
                          const Text('已同步原站', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: AppTheme.emeraldAccent))
                        else if (item.bookId.isNotEmpty || bookUrl.isNotEmpty)
                          InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: syncingDetail ? null : syncOriginalDetail,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (syncingDetail)
                                    const SizedBox(width: 11, height: 11, child: CircularProgressIndicator(strokeWidth: 1.8))
                                  else
                                    Icon(Icons.sync_rounded, size: 13.5, color: muted),
                                  const SizedBox(width: 4),
                                  Text(syncingDetail ? '同步中…' : '同步完整信息', style: TextStyle(fontSize: 11.5, color: muted)),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SelectableText(
                      liveSynopsis.isNotEmpty ? liveSynopsis : '暂无简介，可点击上方「同步完整信息」或「打开原网页」查看。',
                      style: TextStyle(fontSize: 13.5, height: 1.78, color: ink),
                    ),
                    if (item.bookId.isNotEmpty && (item.platform == 'fanqie' || item.platform == 'qidian')) ...[
                      const SizedBox(height: 18),
                      MobileBookReviewsSection(platform: item.platform, bookId: item.bookId),
                    ],
                  ],
                ),
              ),
            );
          },
        );
      },
      footerBuilder: (ctx, isDialog) {
        if (!isDialog) {
          // Phone full-screen bottom bar: primary CTA + clean secondary buttons
          return Row(
            children: [
              Expanded(
                flex: 3,
                child: FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _deconstructMobileRankItem(item);
                  },
                  style: FilledButton.styleFrom(
                    backgroundColor: platColor,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 11),
                  ),
                  icon: const Icon(Icons.auto_awesome, size: 15),
                  label: Text(
                    matchedRep != null ? '续拆后续 (+$_deconstructChapters章)' : 'AI 拆书 (前$_deconstructChapters章)',
                    style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              if (item.bookId.isNotEmpty) ...[
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      _openChapterReader(
                        platform: item.platform,
                        bookId: item.bookId,
                        title: item.title,
                        author: item.author,
                        category: item.category,
                        bookUrl: bookUrl,
                      );
                    },
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 11)),
                    icon: const Icon(Icons.menu_book_outlined, size: 15),
                    label: const Text('阅读原文', style: TextStyle(fontSize: 12.5)),
                  ),
                ),
              ],
              if (matchedRep != null || bookUrl.isNotEmpty) ...[
                const SizedBox(width: 6),
                PopupMenuButton<String>(
                  icon: const Icon(Icons.more_horiz, size: 20),
                  padding: EdgeInsets.zero,
                  onSelected: (v) {
                    if (v == 'report' && matchedRep != null) {
                      Navigator.pop(ctx);
                      _showFullReportModal(matchedRep);
                    } else if (v == 'web' && bookUrl.isNotEmpty) {
                      _openExternalUrl(bookUrl);
                    }
                  },
                  itemBuilder: (_) => [
                    if (matchedRep != null)
                      const PopupMenuItem(value: 'report', child: Text('查看拆书报告', style: TextStyle(fontSize: 13))),
                    if (bookUrl.isNotEmpty)
                      const PopupMenuItem(value: 'web', child: Text('打开原网页', style: TextStyle(fontSize: 13))),
                  ],
                ),
              ],
            ],
          );
        }
        return Wrap(
          spacing: 8,
          runSpacing: 6,
          alignment: WrapAlignment.end,
          children: [
            FilledButton.icon(
              onPressed: () {
                Navigator.pop(ctx);
                _deconstructMobileRankItem(item);
              },
              icon: const Icon(Icons.auto_awesome, size: 14),
              label: Text(
                matchedRep != null ? '续拆后续 (+$_deconstructChapters章)' : 'AI 拆书 (前$_deconstructChapters章)',
                style: const TextStyle(fontSize: 12),
              ),
            ),
            if (matchedRep != null)
              OutlinedButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  _showFullReportModal(matchedRep);
                },
                child: const Text('查看拆书报告', style: TextStyle(fontSize: 12)),
              ),
            if (item.bookId.isNotEmpty)
              OutlinedButton.icon(
                onPressed: () {
                  Navigator.pop(ctx);
                  _openChapterReader(
                    platform: item.platform,
                    bookId: item.bookId,
                    title: item.title,
                    author: item.author,
                    category: item.category,
                    bookUrl: bookUrl,
                  );
                },
                icon: const Icon(Icons.menu_book_outlined, size: 14),
                label: const Text('阅读原文/导出', style: TextStyle(fontSize: 12)),
              ),
            if (bookUrl.isNotEmpty)
              OutlinedButton.icon(
                onPressed: () => _openExternalUrl(bookUrl),
                icon: const Icon(Icons.open_in_new, size: 14),
                label: const Text('打开原网页', style: TextStyle(fontSize: 12)),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('关闭', style: TextStyle(fontSize: 12)),
            ),
          ],
        );
      },
    );
  }

  Future<void> _importRagJsonFile() async {
    final picked = await _storage.pickBinaryFile(extensions: const ['json', 'gz', 'xz', 'bz2']);
    if (picked == null || picked.bytes.isEmpty) return;
    try {
      final decoded = SyncCodec.unpack(picked.bytes);
      final cnt = await _db.importRagPayloadJson(decoded);
      await _loadBooks();
      _showSnack('已导入 $cnt 本参考书切片！');
    } catch (e) {
      _showSnack('导入切片失败: $e');
    }
  }

  Future<void> _pushRagToCloud() async {
    try {
      final s = await _db.getSettings();
      final cnt = await ObjectStorageService.instance.pushRagLibraryToCloud(s, _db);
      _showSnack('已上传全库 $cnt 本书切片到对象存储！');
    } catch (e) {
      _showSnack('上传失败: $e');
    }
  }

  Future<void> _pullDiscoveryFromCloud() async {
    try {
      final s = await _db.getSettings();
      final res = await ObjectStorageService.instance.pullAllDiscoveryFromCloud(s, _db);
      await _loadBooks();
      _showSnack(
        '已从云端拉取 ${res['rag_books'] ?? 0} 本参考书、${res['book_reports'] ?? 0} 份拆书、${res['wind_reports'] ?? 0} 份风向、${res['rank_lists'] ?? 0} 个榜单！',
      );
    } catch (e) {
      _showSnack('拉取失败: $e');
    }
  }

  Future<void> _showDailyBriefingSheet() async {
    final svc = MobileIntelLogService.instance;
    var brief = await svc.generateDailyBriefing(useLlm: false, forceRefresh: false);
    if (!mounted) return;
    bool busy = false;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final ink = AppTheme.inkOf(ctx);
          final muted = AppTheme.mutedOf(ctx);
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(ctx).size.height * 0.8,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.newspaper_rounded, size: 18, color: AppTheme.fanqieOrange),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text('${brief['title'] ?? '今日主编晨报'}', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: ink)),
                        ),
                        OutlinedButton(
                          onPressed: busy
                              ? null
                              : () async {
                                  setSheetState(() => busy = true);
                                  await svc.runCoreRankAutoScan();
                                  brief = await svc.generateDailyBriefing(useLlm: false, forceRefresh: true);
                                  setSheetState(() => busy = false);
                                },
                          child: Text(busy ? '巡检中...' : '一键巡检刷新', style: const TextStyle(fontSize: 11.5)),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: SingleChildScrollView(
                        child: EditorialMarkdownView(
                          data: (brief['report_md'] ?? '').toString(),
                          fontSize: 13,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton.icon(
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: (brief['report_md'] ?? '').toString()));
                            _showSnack('已复制今日主编晨报');
                          },
                          icon: Icon(Icons.copy, size: 15, color: muted),
                          label: const Text('复制晨报'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final surface = AppTheme.surfaceOf(context);
    final border = AppTheme.borderOf(context);
    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    final tabChips = [
      ChoiceChip(
        label: Text('榜单扫榜 (${_rankLists.length})', style: const TextStyle(fontSize: 12)),
        visualDensity: VisualDensity.compact,
        selected: _subTab == 4,
        onSelected: (_) => setState(() => _subTab = 4),
      ),
      ChoiceChip(
        label: const Text('市场情报', style: TextStyle(fontSize: 12)),
        visualDensity: VisualDensity.compact,
        selected: _subTab == 5,
        onSelected: (_) {
          setState(() => _subTab = 5);
          if (_intelOverview == null && !_intelLoading) _loadMarketIntel();
        },
      ),
      ChoiceChip(
        label: Text('拆书报告 (${_bookReports.length})', style: const TextStyle(fontSize: 12)),
        visualDensity: VisualDensity.compact,
        selected: _subTab == 2,
        onSelected: (_) => setState(() => _subTab = 2),
      ),
      ChoiceChip(
        label: Text('榜单风向 (${_windReports.length})', style: const TextStyle(fontSize: 12)),
        visualDensity: VisualDensity.compact,
        selected: _subTab == 3,
        onSelected: (_) => setState(() => _subTab = 3),
      ),
      ChoiceChip(
        label: const Text('多本融合选题', style: TextStyle(fontSize: 12)),
        visualDensity: VisualDensity.compact,
        selected: _subTab == 1,
        onSelected: (_) => setState(() => _subTab = 1),
      ),
      ChoiceChip(
        label: Text('参考书库 (${_books.length})', style: const TextStyle(fontSize: 12)),
        visualDensity: VisualDensity.compact,
        selected: _subTab == 0,
        onSelected: (_) => setState(() => _subTab = 0),
      ),
    ];

    return Column(
      children: [
        if (isWide) ...[
          Container(
            color: surface,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Wrap(spacing: 6, runSpacing: 6, children: tabChips),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    OutlinedButton.icon(
                      onPressed: _importRagJsonFile,
                      style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6)),
                      icon: const Icon(Icons.file_open_outlined, size: 15),
                      label: const Text('导入切片', style: TextStyle(fontSize: 11)),
                    ),
                    OutlinedButton.icon(
                      onPressed: _pushRagToCloud,
                      style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6)),
                      icon: const Icon(Icons.cloud_upload_outlined, size: 15),
                      label: const Text('上传全库切片', style: TextStyle(fontSize: 11)),
                    ),
                    OutlinedButton.icon(
                      onPressed: _pullDiscoveryFromCloud,
                      style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6)),
                      icon: const Icon(Icons.cloud_download_outlined, size: 15),
                      label: const Text('拉取云端拆书', style: TextStyle(fontSize: 11)),
                    ),
                    FilledButton.icon(
                      onPressed: _importBook,
                      style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
                      icon: const Icon(Icons.upload_file, size: 16),
                      label: const Text('导入 TXT/MD/EPUB', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Divider(height: 1, color: border),
        ] else
          Container(
            decoration: BoxDecoration(
              color: surface,
              border: Border(bottom: BorderSide(color: border, width: 0.7)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: EditorialUnderlineTabs<int>(
                    items: [
                      (4, '榜单'),
                      (5, '情报'),
                      (2, '拆书${_bookReports.isNotEmpty ? '(${_bookReports.length})' : ''}'),
                      (3, '风向'),
                      (1, '融书'),
                      (0, '书库(${_books.length})'),
                    ],
                    selected: _subTab,
                    onChanged: (v) {
                      setState(() => _subTab = v);
                      if (v == 5 && _intelOverview == null && !_intelLoading) {
                        _loadMarketIntel();
                      }
                    },
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: '云同步与导入工具',
                  icon: Icon(Icons.more_vert, size: 19, color: AppTheme.mutedOf(context)),
                  padding: EdgeInsets.zero,
                  onSelected: (val) {
                    if (val == 'pull') {
                      _pullDiscoveryFromCloud();
                    } else if (val == 'push') {
                      _pushRagToCloud();
                    } else if (val == 'import_txt') {
                      _importBook();
                    } else if (val == 'import_json') {
                      _importRagJsonFile();
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: 'pull',
                      child: Row(children: [Icon(Icons.cloud_download_outlined, size: 17), SizedBox(width: 8), Text('拉取云端拆书与榜单', style: TextStyle(fontSize: 13))]),
                    ),
                    PopupMenuItem(
                      value: 'push',
                      child: Row(children: [Icon(Icons.cloud_upload_outlined, size: 17), SizedBox(width: 8), Text('上传全库切片', style: TextStyle(fontSize: 13))]),
                    ),
                    PopupMenuDivider(),
                    PopupMenuItem(
                      value: 'import_txt',
                      child: Row(children: [Icon(Icons.upload_file, size: 17), SizedBox(width: 8), Text('导入 TXT / MD / EPUB', style: TextStyle(fontSize: 13))]),
                    ),
                    PopupMenuItem(
                      value: 'import_json',
                      child: Row(children: [Icon(Icons.file_open_outlined, size: 17), SizedBox(width: 8), Text('导入切片 JSON', style: TextStyle(fontSize: 13))]),
                    ),
                  ],
                ),
              ],
            ),
          ),
        Expanded(
          child: _subTab == 4
              ? _buildRankBoardView()
              : _subTab == 5
                  ? _buildMarketIntelView()
                  : _subTab == 0
                      ? _buildRagView()
                      : _subTab == 2
                          ? _buildBookReportView()
                          : _subTab == 3
                              ? _buildWindReportsView()
                              : _buildFusionView(),
        ),
      ],
    );
  }

  Widget _buildRagView() {
    final card = AppTheme.cardOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    return Column(
      children: [
        if (_analyzingBookId != null)
          Container(
            color: card,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _analyzeStatus,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: ink, fontWeight: FontWeight.w600),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: _cancelAnalyze ? null : () => setState(() => _cancelAnalyze = true),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFFE11D48),
                        side: const BorderSide(color: Color(0xFFE11D48)),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                        minimumSize: Size.zero,
                      ),
                      child: Text(_cancelAnalyze ? '终止中...' : '终止拆书', style: const TextStyle(fontSize: 11)),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                LinearProgressIndicator(
                  value: _analyzeProgress > 0 ? _analyzeProgress : null,
                  minHeight: 5,
                  borderRadius: BorderRadius.circular(4),
                ),
              ],
            ),
          ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final isPad = constraints.maxWidth >= kPadBreakpoint;
              if (isPad) {
                return Row(
                  children: [
                    SizedBox(width: 280, child: _buildBookList()),
                    VerticalDivider(width: 1, color: border),
                    Expanded(child: _buildChunksPane()),
                  ],
                );
              }
              return _buildPhoneRagLibrary();
            },
          ),
        ),
      ],
    );
  }

  Future<void> _openPhoneRagChunksPage(RagBook? book) async {
    if (book != null) {
      setState(() => _selectedBook = book);
      if (book.id != null) {
        await _loadBookChunks(book.id!);
      }
    }
    if (!mounted) return;
    final pageSearchCtrl = TextEditingController(text: _searchCtrl.text);
    String pageDim = _searchDimension;
    List<RagChunk> pageChunks = List<RagChunk>.from(_chunks);
    if (book == null && pageChunks.isEmpty) {
      pageChunks = await _db.searchRagChunks(pageSearchCtrl.text, dimension: pageDim == 'all' ? null : pageDim, topK: 40);
    }
    if (!mounted) {
      pageSearchCtrl.dispose();
      return;
    }

    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (pageCtx) => DisposableScope(
          disposables: [pageSearchCtrl],
          child: StatefulBuilder(
            builder: (sCtx, setPage) {
            final surface = AppTheme.surfaceOf(sCtx);
            final canvas = AppTheme.canvasOf(sCtx);
            final border = AppTheme.borderOf(sCtx);
            final ink = AppTheme.inkOf(sCtx);
            final muted = AppTheme.mutedOf(sCtx);

            Future<void> doSearch() async {
              final res = await _db.searchRagChunks(
                pageSearchCtrl.text,
                bookId: book?.id,
                dimension: pageDim == 'all' ? null : pageDim,
                topK: 40,
              );
              if (sCtx.mounted) setPage(() => pageChunks = res);
            }

            return Scaffold(
              backgroundColor: canvas,
              appBar: AppBar(
                titleSpacing: 0,
                backgroundColor: surface,
                foregroundColor: ink,
                bottom: PreferredSize(
                  preferredSize: const Size.fromHeight(1),
                  child: Divider(height: 1, color: border),
                ),
                title: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      book != null ? '《${book.title}》' : '全库切片检索',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: ink),
                    ),
                    Text(
                      book != null ? '${book.totalChunks} 切片 · 已深拆 ${book.deepAnalyzedChunks}' : '当前命中 ${pageChunks.length} 条片段',
                      style: TextStyle(fontSize: 11, color: muted),
                    ),
                  ],
                ),
                actions: [
                  if (book != null)
                    IconButton(
                      tooltip: '书籍详情',
                      icon: const Icon(Icons.info_outline, size: 19),
                      onPressed: () => _showRagBookDetailModal(book),
                    ),
                ],
              ),
              body: Column(
                children: [
                  Container(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                    decoration: BoxDecoration(
                      color: surface,
                      border: Border(bottom: BorderSide(color: border)),
                    ),
                    child: Column(
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: pageSearchCtrl,
                                style: const TextStyle(fontSize: 13),
                                decoration: const InputDecoration(
                                  hintText: '检索桥段 / 技法 / 标签 / 关键词...',
                                  prefixIcon: Icon(Icons.search, size: 17),
                                ),
                                onSubmitted: (_) => doSearch(),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton(
                              onPressed: doSearch,
                              style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10)),
                              child: const Text('检索', style: TextStyle(fontSize: 12.5)),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        SizedBox(
                          height: 32,
                          child: ListView(
                            scrollDirection: Axis.horizontal,
                            children: WebnovelEngine.searchDimensions.map((d) {
                              return Padding(
                                padding: const EdgeInsets.only(right: 6),
                                child: ChoiceChip(
                                  label: Text(d.label, style: const TextStyle(fontSize: 11)),
                                  visualDensity: VisualDensity.compact,
                                  selected: pageDim == d.key,
                                  onSelected: (_) {
                                    setPage(() => pageDim = d.key);
                                    doSearch();
                                  },
                                ),
                              );
                            }).toList(),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: pageChunks.isEmpty
                        ? const Padding(
                            padding: EdgeInsets.all(16),
                            child: Center(
                              child: EditorialEmptyState(
                                icon: Icons.find_in_page_outlined,
                                title: '暂无匹配切片',
                                message: '换个关键词或维度标签试试看。',
                              ),
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.all(12),
                            itemCount: pageChunks.length,
                            separatorBuilder: (_, __) => const SizedBox(height: 8),
                            itemBuilder: (cCtx, i) {
                              final c = pageChunks[i];
                              return EditorialCard(
                                padding: const EdgeInsets.all(13),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            book != null ? c.chapterTitle : '《${c.bookTitle}》· ${c.chapterTitle}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: ink),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        EditorialBadge(label: '${c.charCount}字'),
                                      ],
                                    ),
                                    if (c.tags.isNotEmpty || c.dimensions.isNotEmpty) ...[
                                      const SizedBox(height: 6),
                                      Wrap(
                                        spacing: 4,
                                        runSpacing: 4,
                                        children: [
                                          ...c.tags.take(4).map((t) => EditorialBadge(label: t)),
                                          ...c.dimensions.entries.take(3).map((e) => EditorialBadge(label: '${e.key}: ${e.value}')),
                                        ],
                                      ),
                                    ],
                                    const SizedBox(height: 8),
                                    SelectableText(
                                      c.content,
                                      style: TextStyle(fontSize: 12.5, height: 1.65, color: ink),
                                    ),
                                  ],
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

  Widget _buildPhoneRagLibrary() {
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);

    return Container(
      color: canvas,
      child: Column(
        children: [
          Container(
            height: 44,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: surface,
              border: Border(bottom: BorderSide(color: border, width: 0.7)),
            ),
            child: Row(
              children: [
                Text(
                  '本地书库 (${_books.length})',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: muted),
                ),
                const Spacer(),
                if (_books.isNotEmpty) ...[
                  TextButton.icon(
                    onPressed: () => _openPhoneRagChunksPage(null),
                    style: TextButton.styleFrom(
                      foregroundColor: ink,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: const Icon(Icons.search, size: 15),
                    label: const Text('全库搜', style: TextStyle(fontSize: 12)),
                  ),
                  const SizedBox(width: 4),
                ],
                EditorialPillButton(
                  label: '导入书源',
                  icon: Icons.add_rounded,
                  primary: true,
                  onTap: _importBook,
                ),
              ],
            ),
          ),
          Expanded(
            child: _books.isEmpty
                ? Center(
                    child: EditorialEmptyState(
                      icon: Icons.library_books_outlined,
                      title: '本地参考书库为空',
                      message: '导入 TXT / MD / EPUB 标杆网文，自动切章入库，支持多维检索与全书拆解。',
                      action: EditorialPillButton(
                        label: '导入 TXT / MD / EPUB',
                        icon: Icons.upload_file_outlined,
                        primary: true,
                        onTap: _importBook,
                      ),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
                    itemCount: _books.length,
                    itemBuilder: (ctx, i) {
                      final b = _books[i];
                      final busy = _analyzingBookId == b.id;
                      final ratio = b.totalChunks > 0 ? (b.deepAnalyzedChunks / b.totalChunks).clamp(0.0, 1.0) : 0.0;
                      final charLbl = b.totalChars >= 10000
                          ? '${(b.totalChars / 10000).toStringAsFixed(1)}万字'
                          : '${b.totalChars}字';
                      return EditorialCard(
                        margin: const EdgeInsets.only(bottom: 9),
                        padding: const EdgeInsets.all(12),
                        radius: 10,
                        onTap: () => _openPhoneRagChunksPage(b),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '《${b.title}》',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: ink),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Text(charLbl, style: TextStyle(fontSize: 11.5, color: muted)),
                                const SizedBox(width: 4),
                                PopupMenuButton<String>(
                                  padding: EdgeInsets.zero,
                                  onSelected: (v) async {
                                    if (v == 'analyze15') {
                                      _deepAnalyzeBook(b, all: false);
                                    } else if (v == 'analyzeAll') {
                                      _deepAnalyzeBook(b, all: true);
                                    } else if (v == 'detail') {
                                      _showRagBookDetailModal(b);
                                    } else if (v == 'export' && b.id != null) {
                                      final s = await _db.getSettings();
                                      final data = await _db.exportRagBookJson(b.id!);
                                      final path = await _storage.exportRagBookJsonFile(
                                        data: data,
                                        title: b.title,
                                        customDirPath: s.storageDirPath,
                                      );
                                      _showSnack('已导出切片至：\n$path');
                                    } else if (v == 'upload' && b.id != null) {
                                      try {
                                        final s = await _db.getSettings();
                                        final url = await ObjectStorageService.instance.uploadSingleRagBook(s, _db, b.id!);
                                        _showSnack('已上传《${b.title}》切片到对象存储：$url');
                                      } catch (e) {
                                        _showSnack('上传失败: $e');
                                      }
                                    } else if (v == 'delete' && b.id != null) {
                                      await _db.deleteRagBook(b.id!);
                                      if (_selectedBook?.id == b.id) _selectedBook = null;
                                      await _loadBooks();
                                    }
                                  },
                                  itemBuilder: (_) => const [
                                    PopupMenuItem(value: 'analyze15', child: Text('AI 拆解 15 切片', style: TextStyle(fontSize: 13))),
                                    PopupMenuItem(value: 'analyzeAll', child: Text('AI 全部拆解', style: TextStyle(fontSize: 13))),
                                    PopupMenuItem(value: 'detail', child: Text('查看书籍概览', style: TextStyle(fontSize: 13))),
                                    PopupMenuDivider(),
                                    PopupMenuItem(value: 'export', child: Text('导出切片 JSON', style: TextStyle(fontSize: 13))),
                                    PopupMenuItem(value: 'upload', child: Text('上传切片到云端', style: TextStyle(fontSize: 13))),
                                    PopupMenuDivider(),
                                    PopupMenuItem(value: 'delete', child: Text('删除参考书', style: TextStyle(fontSize: 13, color: AppTheme.dangerRose))),
                                  ],
                                  child: SizedBox(
                                    width: 28,
                                    height: 28,
                                    child: Icon(Icons.more_horiz, size: 18, color: muted),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '${b.totalChunks} 切片 · 已深拆 ${b.deepAnalyzedChunks} (${(ratio * 100).round()}%)',
                                        style: TextStyle(fontSize: 11.5, color: muted),
                                      ),
                                      const SizedBox(height: 5),
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(2),
                                        child: LinearProgressIndicator(
                                          value: ratio,
                                          minHeight: 2.5,
                                          backgroundColor: border,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 12),
                                EditorialPillButton(
                                  label: busy ? '拆解中' : '浏览切片',
                                  loading: busy,
                                  onTap: () => _openPhoneRagChunksPage(b),
                                ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildBookList() {
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);
    final card = AppTheme.cardOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    return Container(
      color: surface,
      padding: const EdgeInsets.all(10),
      child: _books.isEmpty
          ? Center(child: Text('暂无参考书，请点击右上角导入 TXT/MD', style: TextStyle(fontSize: 12, color: muted)))
          : ListView.separated(
              itemCount: _books.length,
              separatorBuilder: (_, __) => const SizedBox(height: 6),
              itemBuilder: (ctx, i) {
                final b = _books[i];
                final selected = _selectedBook?.id == b.id;
                final busy = _analyzingBookId == b.id;
                return InkWell(
                  onTap: () {
                    setState(() => _selectedBook = b);
                    if (b.id != null) _loadBookChunks(b.id!);
                  },
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(10),
                      color: selected ? card : canvas,
                      border: Border.all(color: selected ? ink : border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: InkWell(
                                  onTap: () => _showRagBookDetailModal(b),
                                  borderRadius: BorderRadius.circular(4),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(vertical: 1),
                                    child: Text(
                                      '《${b.title}》',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: ink,
                                        decoration: TextDecoration.underline,
                                        decorationColor: border,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline, size: 16),
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(),
                              onPressed: () async {
                                if (b.id != null) {
                                  await _db.deleteRagBook(b.id!);
                                  if (_selectedBook?.id == b.id) _selectedBook = null;
                                  await _loadBooks();
                                }
                              },
                            ),
                          ],
                        ),
                        Text(
                          '${b.totalChunks} 切片 · 已拆 ${b.deepAnalyzedChunks} · ${b.totalChars} 字',
                          style: TextStyle(fontSize: 11, color: AppTheme.mutedOf(context)),
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            OutlinedButton(
                              onPressed: _analyzingBookId != null ? null : () => _deepAnalyzeBook(b, all: false),
                              style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2), minimumSize: Size.zero),
                              child: Text(busy ? '拆解中...' : '拆15片', style: const TextStyle(fontSize: 10)),
                            ),
                            FilledButton(
                              onPressed: _analyzingBookId != null ? null : () => _deepAnalyzeBook(b, all: true),
                              style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2), minimumSize: Size.zero),
                              child: const Text('全部拆解', style: TextStyle(fontSize: 10)),
                            ),
                            OutlinedButton(
                              onPressed: b.id == null
                                  ? null
                                  : () async {
                                      final s = await _db.getSettings();
                                      final data = await _db.exportRagBookJson(b.id!);
                                      final path = await _storage.exportRagBookJsonFile(
                                        data: data,
                                        title: b.title,
                                        customDirPath: s.storageDirPath,
                                      );
                                      _showSnack('已导出切片至：\n$path');
                                    },
                              style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2), minimumSize: Size.zero),
                              child: const Text('导出切片', style: TextStyle(fontSize: 10)),
                            ),
                            OutlinedButton(
                              onPressed: b.id == null
                                  ? null
                                  : () async {
                                      try {
                                        final s = await _db.getSettings();
                                        final url = await ObjectStorageService.instance.uploadSingleRagBook(s, _db, b.id!);
                                        _showSnack('已上传《${b.title}》切片到对象存储：$url');
                                      } catch (e) {
                                        _showSnack('上传失败: $e');
                                      }
                                    },
                              style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2), minimumSize: Size.zero),
                              child: const Text('上传切片', style: TextStyle(fontSize: 10)),
                            ),
                          ],
                        ),
                        if (busy && _analyzeStatus.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(_analyzeStatus, style: TextStyle(fontSize: 10, color: muted)),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }

  Widget _buildChunksPane() {
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchCtrl,
                  decoration: const InputDecoration(hintText: '在本地书库中检索桥段 / 标签 / 关键词...'),
                  onSubmitted: (_) => _searchChunks(),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _searchChunks,
                icon: const Icon(Icons.search, size: 16),
                label: const Text('检索'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 32,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: WebnovelEngine.searchDimensions.map((d) {
                final active = _searchDimension == d.key;
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: Text(d.label, style: const TextStyle(fontSize: 11)),
                    visualDensity: VisualDensity.compact,
                    selected: active,
                    onSelected: (_) => setState(() => _searchDimension = d.key),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: _chunks.isEmpty
                ? Center(child: Text('暂无切片数据', style: TextStyle(color: AppTheme.mutedOf(context))))
                : ListView.separated(
                    itemCount: _chunks.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (ctx, i) {
                      final c = _chunks[i];
                      return Card(
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Row(
                                      children: [
                                        Flexible(
                                          child: InkWell(
                                            onTap: () {
                                              final matchedBook = _books.where((bk) => bk.id == c.bookId).firstOrNull ??
                                                  _books.where((bk) => bk.title == c.bookTitle).firstOrNull;
                                              if (matchedBook != null) {
                                                _showRagBookDetailModal(matchedBook);
                                              }
                                            },
                                            borderRadius: BorderRadius.circular(4),
                                            child: Text(
                                              '《${c.bookTitle}》',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.w600,
                                                color: AppTheme.inkOf(ctx),
                                                decoration: TextDecoration.underline,
                                                decorationColor: AppTheme.borderOf(ctx),
                                              ),
                                            ),
                                          ),
                                        ),
                                        Flexible(
                                          child: Text(
                                            ' · ${c.chapterTitle}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(fontSize: 12, color: AppTheme.mutedOf(ctx)),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Text('${c.charCount}字', style: TextStyle(fontSize: 11, color: AppTheme.mutedOf(ctx))),
                                ],
                              ),
                              if (c.tags.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 4,
                                  runSpacing: 4,
                                  children: c.tags
                                      .map(
                                        (t) => Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            borderRadius: BorderRadius.circular(6),
                                            color: AppTheme.cardOf(ctx),
                                            border: Border.all(color: AppTheme.borderOf(ctx)),
                                          ),
                                          child: Text(t, style: TextStyle(fontSize: 10, color: AppTheme.inkOf(ctx))),
                                        ),
                                      )
                                      .toList(),
                                ),
                              ],
                              if (c.dimensions.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Wrap(
                                  spacing: 4,
                                  runSpacing: 4,
                                  children: c.dimensions.entries
                                      .map(
                                        (e) => Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            borderRadius: BorderRadius.circular(6),
                                            color: AppTheme.canvasOf(ctx),
                                            border: Border.all(color: AppTheme.borderOf(ctx)),
                                          ),
                                          child: Text('${e.key}: ${e.value}', style: TextStyle(fontSize: 10, color: AppTheme.mutedOf(ctx))),
                                        ),
                                      )
                                      .toList(),
                                ),
                              ],
                              const SizedBox(height: 6),
                              Text(c.content, style: const TextStyle(fontSize: 12, height: 1.55)),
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
  }

  Future<void> _showPhoneBoardPickerSheet() async {
    var sheetPlatform = _boardPlatformTab;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (sCtx, setModalState) {
            final boards = RankCrawlerMobileService.presetBoards.where((b) => b.platform == sheetPlatform).toList();
            final groups = <String, List<PresetRankBoard>>{};
            for (final b in boards) {
              groups.putIfAbsent(b.groupLabel, () => []).add(b);
            }
            final accent = sheetPlatform == 'qidian' ? AppTheme.qidianCrimson : AppTheme.fanqieOrange;
            return SafeArea(
              child: SizedBox(
                height: MediaQuery.of(sCtx).size.height * 0.70,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                      child: EditorialSegmentedControl<String>(
                        items: const [('fanqie', '番茄小说网'), ('qidian', '起点中文网')],
                        selected: sheetPlatform,
                        activeColor: accent,
                        onChanged: (v) => setModalState(() => sheetPlatform = v),
                      ),
                    ),
                    Divider(height: 1, color: AppTheme.borderOf(sCtx)),
                    Expanded(
                      child: ListView(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                        children: groups.entries.map((entry) {
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                EditorialSectionHeader(title: entry.key, badge: '${entry.value.length} 榜'),
                                Wrap(
                                  spacing: 7,
                                  runSpacing: 7,
                                  children: entry.value.map((b) {
                                    final active = b.id == _selectedBoardId;
                                    return ChoiceChip(
                                      label: Text(b.shortName, style: const TextStyle(fontSize: 12)),
                                      visualDensity: VisualDensity.compact,
                                      selected: active,
                                      selectedColor: accent,
                                      labelStyle: TextStyle(
                                        fontSize: 12,
                                        fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                                        color: active ? Colors.white : AppTheme.inkOf(sCtx),
                                      ),
                                      onSelected: (_) {
                                        setState(() {
                                          _boardPlatformTab = sheetPlatform;
                                          _phoneRankChannel = sheetPlatform;
                                          _showKeywordBoardBar = false;
                                          _expandedBoardGroupKey = b.groupKey;
                                          _selectedBoardId = b.id;
                                        });
                                        Navigator.pop(sCtx);
                                        _selectPresetBoard(b, autoFetch: true);
                                      },
                                    );
                                  }).toList(),
                                ),
                              ],
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _showPhoneHistorySheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (sCtx, setSheet) {
          final ink = AppTheme.inkOf(sCtx);
          final muted = AppTheme.mutedOf(sCtx);
          final border = AppTheme.borderOf(sCtx);
          final card = AppTheme.cardOf(sCtx);
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(sCtx).size.height * 0.56,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                    child: Row(
                      children: [
                        Text('已扫历史榜单', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: ink)),
                        const SizedBox(width: 6),
                        EditorialBadge(label: '${_rankLists.length} 份'),
                      ],
                    ),
                  ),
                  Divider(height: 1, color: border),
                  Expanded(
                    child: _rankLists.isEmpty
                        ? const Padding(
                            padding: EdgeInsets.all(20),
                            child: Center(
                              child: EditorialEmptyState(
                                icon: Icons.history_rounded,
                                title: '暂无历史榜单',
                                message: '扫榜后会自动缓存在本地 SQLite，随时免等待回看。',
                              ),
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.all(12),
                            itemCount: _rankLists.length,
                            separatorBuilder: (_, __) => const SizedBox(height: 6),
                            itemBuilder: (_, i) {
                              final rl = _rankLists[i];
                              final active = _selectedRankList?.id == rl.id;
                              final platColor = rl.platform == 'qidian' ? AppTheme.qidianCrimson : AppTheme.fanqieOrange;
                              return EditorialCard(
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                backgroundColor: active ? card : AppTheme.surfaceOf(sCtx),
                                borderColor: active ? ink : border,
                                radius: 11,
                                onTap: () {
                                  Navigator.pop(sCtx);
                                  setState(() {
                                    _phoneRankChannel = rl.platform == 'qidian' ? 'qidian' : 'fanqie';
                                    _showKeywordBoardBar = false;
                                  });
                                  _loadRankItems(rl);
                                },
                                child: Row(
                                  children: [
                                    EditorialBadge(
                                      label: rl.platform == 'qidian' ? '起点' : '番茄',
                                      color: platColor,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            rl.sourceName,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: ink),
                                          ),
                                          Text(
                                            '${rl.itemCount} 本 · ${rl.createdAt.length >= 16 ? rl.createdAt.substring(0, 16) : rl.createdAt}',
                                            style: TextStyle(fontSize: 11, color: muted),
                                          ),
                                        ],
                                      ),
                                    ),
                                    IconButton(
                                      icon: Icon(Icons.delete_outline, size: 18, color: muted),
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                                      onPressed: rl.id == null
                                          ? null
                                          : () async {
                                              await _db.deleteRankList(rl.id!);
                                              await _loadBooks();
                                              if (sCtx.mounted) setSheet(() {});
                                            },
                                    ),
                                  ],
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
      ),
    );
  }

  Widget _buildRankSidebar(List<PresetRankBoard> platformBoards) {
    final surface = AppTheme.surfaceOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final isQidian = _boardPlatformTab == 'qidian';
    final accentColor = isQidian ? const Color(0xFFBF2C24) : const Color(0xFFFA6725);

    final groups = <String, List<PresetRankBoard>>{};
    for (final b in platformBoards) {
      groups.putIfAbsent(b.groupKey, () => []).add(b);
    }
    if (!groups.containsKey(_expandedBoardGroupKey) && groups.isNotEmpty) {
      _expandedBoardGroupKey = groups.keys.first;
    }

    return Container(
      width: 216,
      color: surface,
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        children: groups.entries.map((entry) {
          final grpKey = entry.key;
          final grpBoards = entry.value;
          final grpLabel = isQidian
              ? (grpKey == 'qd_hot' ? '人气榜单' : '新书榜单')
              : grpBoards.first.groupLabel;
          final expanded = isQidian || _expandedBoardGroupKey == grpKey;
          return Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: isQidian
                      ? null
                      : () => setState(() => _expandedBoardGroupKey = expanded ? '' : grpKey),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            grpLabel,
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: ink),
                          ),
                        ),
                        if (!isQidian)
                          Icon(expanded ? Icons.expand_less : Icons.expand_more, size: 15, color: muted),
                      ],
                    ),
                  ),
                ),
                if (expanded) ...[
                  const SizedBox(height: 2),
                  ...grpBoards.map((b) {
                    final active = b.id == _selectedBoardId;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(7),
                        onTap: _fetchingBoard ? null : () => _selectPresetBoard(b, autoFetch: true),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                          decoration: BoxDecoration(
                            color: active ? accentColor.withAlpha(24) : Colors.transparent,
                            borderRadius: BorderRadius.circular(7),
                          ),
                          child: Text(
                            b.shortName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: active ? FontWeight.w600 : FontWeight.normal,
                              color: active ? accentColor : ink,
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                ],
              ],
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildDesktopRankBookRow(MobileRankItem it, Map<String, SyncedBookReport> reportByTitle) {
    final muted = AppTheme.mutedOf(context);
    final ink = AppTheme.inkOf(context);
    final border = AppTheme.borderOf(context);
    final cardBg = AppTheme.cardOf(context);
    final canvas = AppTheme.canvasOf(context);
    final itemKey = _rankItemKey(it);
    final checked = _selectedRankItemKeys.contains(itemKey);
    final busy = _deconstructingItemKey == itemKey;
    final matchedRep = reportByTitle[it.title];
    final itUrl = it.resolvedBookUrl;
    final platColor = it.platform == 'qidian'
        ? const Color(0xFFBF2C24)
        : it.platform == 'fanqie'
            ? const Color(0xFFFA6725)
            : ink;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: checked ? platColor.withAlpha(150) : border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Checkbox(
            value: checked,
            visualDensity: VisualDensity.compact,
            onChanged: (v) {
              setState(() {
                if (v == true) {
                  _selectedRankItemKeys.add(itemKey);
                } else {
                  _selectedRankItemKeys.remove(itemKey);
                }
              });
            },
          ),
          const SizedBox(width: 4),
          Stack(
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () => _showRankItemDetailModal(it),
                child: Container(
                  width: 60,
                  height: 82,
                  decoration: BoxDecoration(
                    color: canvas,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: border),
                  ),
                  clipBehavior: Clip.antiAlias,
                  alignment: Alignment.center,
                  child: it.coverUrl.isNotEmpty
                      ? Image.network(
                          it.coverUrl,
                          fit: BoxFit.cover,
                          width: 60,
                          height: 82,
                          errorBuilder: (_, __, ___) => Text('#${it.rankNum}', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: platColor)),
                        )
                      : Text('#${it.rankNum}', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: platColor)),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: it.rankNum <= 3 ? platColor : const Color(0xCC1E293B),
                    borderRadius: const BorderRadius.only(topLeft: Radius.circular(6), bottomRight: Radius.circular(6)),
                  ),
                  child: Text(
                    '${it.rankNum}',
                    style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.white),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(width: 14),
          Expanded(
            child: InkWell(
              onTap: () => _showRankItemDetailModal(it),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          '《${it.title}》',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.bold, color: ink),
                        ),
                      ),
                      if (itUrl.isNotEmpty) ...[
                        const SizedBox(width: 5),
                        InkWell(
                          onTap: () => _openExternalUrl(itUrl),
                          child: Icon(Icons.open_in_new, size: 13.5, color: muted),
                        ),
                      ],
                      if (matchedRep != null) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            color: const Color(0xFF10B981).withAlpha(24),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: const Text('已拆书', style: TextStyle(fontSize: 10, color: Color(0xFF10B981), fontWeight: FontWeight.w600)),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    [
                      it.author.isNotEmpty ? it.author : '未知作者',
                      if (it.category.isNotEmpty) it.category,
                    ].join('  |  '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: muted),
                  ),
                  if (it.synopsis.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(
                      it.synopsis,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, height: 1.45, color: ink.withAlpha(220)),
                    ),
                  ],
                  if (RankCrawlerMobileService.cleanRankStatsText(it.statsText, category: it.category).isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      RankCrawlerMobileService.cleanRankStatsText(it.statsText, category: it.category),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: muted),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(width: 14),
          SizedBox(
            width: 120,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                FilledButton.icon(
                  onPressed: (_deconstructingItemKey != null || _batchDeconstructing)
                      ? null
                      : () => _deconstructMobileRankItem(it),
                  style: FilledButton.styleFrom(
                    backgroundColor: platColor,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                    minimumSize: const Size(0, 32),
                  ),
                  icon: busy
                      ? const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.auto_awesome, size: 13),
                  label: Text(busy ? '拆书中...' : (matchedRep != null ? '续拆后续' : 'AI 拆书'), style: const TextStyle(fontSize: 11.5)),
                ),
                const SizedBox(height: 5),
                OutlinedButton.icon(
                  onPressed: it.bookId.isEmpty
                      ? null
                      : () => _openChapterReader(
                            platform: it.platform,
                            bookId: it.bookId,
                            title: it.title,
                            author: it.author,
                            category: it.category,
                            bookUrl: itUrl,
                          ),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    minimumSize: const Size(0, 30),
                  ),
                  icon: const Icon(Icons.menu_book_outlined, size: 13),
                  label: const Text('阅读/下载', style: TextStyle(fontSize: 11)),
                ),
                const SizedBox(height: 4),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    InkWell(
                      onTap: () => _showRankItemDetailModal(it),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        child: Text('简介详情', style: TextStyle(fontSize: 10.5, color: muted)),
                      ),
                    ),
                    Text('·', style: TextStyle(fontSize: 10.5, color: muted)),
                    if (matchedRep != null)
                      InkWell(
                        onTap: () => _showFullReportModal(matchedRep),
                        child: const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          child: Text('看报告', style: TextStyle(fontSize: 10.5, color: Color(0xFF10B981), fontWeight: FontWeight.w600)),
                        ),
                      )
                    else
                      InkWell(
                        onTap: itUrl.isEmpty ? null : () => _openExternalUrl(itUrl),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          child: Text('原网页', style: TextStyle(fontSize: 10.5, color: muted)),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Qidian / Fanqie style minimalist flat hairline ranking row (zero bulky card border).
  Widget _buildRankBookCard(MobileRankItem it, Map<String, SyncedBookReport> reportByTitle) {
    final surface = AppTheme.surfaceOf(context);
    final muted = AppTheme.mutedOf(context);
    final ink = AppTheme.inkOf(context);
    final border = AppTheme.borderOf(context);
    final canvas = AppTheme.canvasOf(context);
    final itemKey = _rankItemKey(it);
    final checked = _selectedRankItemKeys.contains(itemKey);
    final busy = _deconstructingItemKey == itemKey;
    final matchedRep = reportByTitle[it.title];
    final itUrl = it.resolvedBookUrl;
    final platColor = it.platform == 'qidian'
        ? AppTheme.qidianCrimson
        : it.platform == 'fanqie'
            ? AppTheme.fanqieOrange
            : ink;

    return EditorialCard(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      radius: 10,
      backgroundColor: checked ? platColor.withAlpha(18) : surface,
      borderColor: checked ? platColor.withAlpha(120) : border,
      onTap: () {
        if (_phoneBatchMode) {
          setState(() {
            if (checked) {
              _selectedRankItemKeys.remove(itemKey);
            } else {
              _selectedRankItemKeys.add(itemKey);
            }
          });
          return;
        }
        _showRankItemDetailModal(it);
      },
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_phoneBatchMode)
            Padding(
              padding: const EdgeInsets.only(right: 6, top: 20),
              child: SizedBox(
                width: 22,
                height: 22,
                child: Checkbox(
                  value: checked,
                  visualDensity: VisualDensity.compact,
                  onChanged: (v) {
                    setState(() {
                      if (v == true) {
                        _selectedRankItemKeys.add(itemKey);
                      } else {
                        _selectedRankItemKeys.remove(itemKey);
                      }
                    });
                  },
                ),
              ),
            ),
          // 48x66 clean cover with crisp micro rank tag
          Stack(
            children: [
              Container(
                width: 48,
                height: 66,
                decoration: BoxDecoration(
                  color: canvas,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: border, width: 0.7),
                ),
                clipBehavior: Clip.antiAlias,
                alignment: Alignment.center,
                child: it.coverUrl.isNotEmpty
                    ? Image.network(
                        it.coverUrl,
                        fit: BoxFit.cover,
                        width: 48,
                        height: 66,
                        errorBuilder: (_, __, ___) => Text(
                          it.rankNum.toString().padLeft(2, '0'),
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: platColor),
                        ),
                      )
                    : Text(
                        it.rankNum.toString().padLeft(2, '0'),
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: platColor),
                      ),
              ),
              Positioned(
                top: 0,
                left: 0,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 4.5, vertical: 1),
                  decoration: BoxDecoration(
                    color: it.rankNum <= 3 ? platColor : const Color(0xCC141413),
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(6),
                      bottomRight: Radius.circular(6),
                    ),
                  ),
                  child: Text(
                    '${it.rankNum}',
                    style: const TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: Colors.white),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '《${it.title}》',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink, letterSpacing: -0.1),
                      ),
                    ),
                    if (matchedRep != null) ...[
                      const SizedBox(width: 4),
                      const EditorialBadge(label: '已拆', color: AppTheme.emeraldAccent),
                    ],
                  ],
                ),
                const SizedBox(height: 2.5),
                Builder(
                  builder: (_) {
                    final cleanStats = RankCrawlerMobileService.cleanRankStatsText(
                      it.statsText,
                      category: it.category,
                    );
                    return Text(
                      [
                        if (it.author.isNotEmpty) it.author,
                        if (it.category.isNotEmpty) it.category,
                        if (cleanStats.isNotEmpty) cleanStats,
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: muted),
                    );
                  },
                ),
                if (it.synopsis.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    it.synopsis.replaceAll('\n', ' '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, height: 1.4, color: AppTheme.secondaryInkOf(context)),
                  ),
                ],
                const SizedBox(height: 7),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    EditorialPillButton(
                      label: busy ? '拆书中…' : (matchedRep != null ? '续拆' : '拆书'),
                      icon: Icons.auto_awesome,
                      primary: true,
                      accentColor: platColor,
                      loading: busy,
                      onTap: (_deconstructingItemKey != null || _batchDeconstructing)
                          ? null
                          : () => _deconstructMobileRankItem(it),
                    ),
                    if (it.bookId.isNotEmpty)
                      EditorialPillButton(
                        label: '试读',
                        onTap: () => _openChapterReader(
                          platform: it.platform,
                          bookId: it.bookId,
                          title: it.title,
                          author: it.author,
                          category: it.category,
                          bookUrl: itUrl,
                        ),
                      ),
                    if (matchedRep != null)
                      EditorialPillButton(
                        label: '报告',
                        onTap: () => _showFullReportModal(matchedRep),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRankBoardView() {
    final muted = AppTheme.mutedOf(context);
    final ink = AppTheme.inkOf(context);
    final border = AppTheme.borderOf(context);
    final surface = AppTheme.surfaceOf(context);
    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    final isQidian = _boardPlatformTab == 'qidian';
    final accentColor = isQidian ? const Color(0xFFBF2C24) : const Color(0xFFFA6725);

    final platformBoards = RankCrawlerMobileService.presetBoards.where((b) => b.platform == _boardPlatformTab).toList();
    if (!platformBoards.any((b) => b.id == _selectedBoardId) && platformBoards.isNotEmpty) {
      _selectedBoardId = platformBoards.first.id;
    }
    final activePreset = RankCrawlerMobileService.presetBoards.firstWhere(
      (b) => b.id == _selectedBoardId,
      orElse: () => RankCrawlerMobileService.presetBoards.first,
    );
    final reportByTitle = <String, SyncedBookReport>{};
    for (final r in _bookReports) {
      if (r.platform == 'local_rag') reportByTitle[r.title] = r;
    }
    for (final r in _bookReports) {
      if (r.platform == _boardPlatformTab) reportByTitle[r.title] = r;
    }

    final query = _rankSearchCtrl.text.trim().toLowerCase();
    final isPhoneUnsearched = !isWide &&
        _phoneRankChannel == 'search' &&
        !(_selectedRankList != null && _selectedRankList!.id == _lastSearchListId);
    final filteredItems = isPhoneUnsearched
        ? <MobileRankItem>[]
        : _rankItems.where((it) {
            if (query.isEmpty) return true;
            return '${it.title} ${it.author} ${it.category} ${it.synopsis}'.toLowerCase().contains(query);
          }).take(_rankTopN).toList();

    final allSelected = filteredItems.isNotEmpty &&
        filteredItems.every((it) => _selectedRankItemKeys.contains(_rankItemKey(it)));
    final selectedCount = filteredItems.where((it) => _selectedRankItemKeys.contains(_rankItemKey(it))).length;

    if (isWide) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Desktop-aligned Row 1 & Row 2 control bar (matches TrendsView.tsx)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            decoration: BoxDecoration(
              color: surface,
              border: Border(bottom: BorderSide(color: border)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    // Platform Switcher (Tomato orange / Qidian red)
                    Wrap(
                      spacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        ChoiceChip(
                          label: Text(
                            '番茄小说网',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: _boardPlatformTab == 'fanqie' ? AppTheme.fanqieOrange : ink,
                            ),
                          ),
                          visualDensity: VisualDensity.compact,
                          selected: _boardPlatformTab == 'fanqie',
                          selectedColor: const Color(0xFFFA6725).withAlpha(36),
                          onSelected: (_) {
                            final first = RankCrawlerMobileService.presetBoards.firstWhere((b) => b.platform == 'fanqie');
                            _selectPresetBoard(first, autoFetch: true);
                          },
                        ),
                        ChoiceChip(
                          label: Text(
                            '起点中文网',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: _boardPlatformTab == 'qidian' ? AppTheme.qidianCrimson : ink,
                            ),
                          ),
                          visualDensity: VisualDensity.compact,
                          selected: _boardPlatformTab == 'qidian',
                          selectedColor: const Color(0xFFBF2C24).withAlpha(36),
                          onSelected: (_) {
                            final first = RankCrawlerMobileService.presetBoards.firstWhere((b) => b.platform == 'qidian');
                            _selectPresetBoard(first, autoFetch: true);
                          },
                        ),
                        ChoiceChip(
                          avatar: const Icon(Icons.travel_explore_rounded, size: 14),
                          label: const Text('搜索榜单', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                          visualDensity: VisualDensity.compact,
                          selected: _showKeywordBoardBar,
                          onSelected: (_) {
                            setState(() {
                              _showKeywordBoardBar = !_showKeywordBoardBar;
                              if (_showKeywordBoardBar) {
                                _keywordSearchPlatform = _boardPlatformTab == 'qidian' ? 'qidian' : 'fanqie';
                              }
                            });
                          },
                        ),
                      ],
                    ),
                    // Search + Top10/20 + Sync Refresh + Wind + History
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        SizedBox(
                          width: 210,
                          height: 32,
                          child: TextField(
                            controller: _rankSearchCtrl,
                            onChanged: (_) => setState(() {}),
                            style: const TextStyle(fontSize: 12),
                            decoration: InputDecoration(
                              hintText: '搜索书名或作者...',
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                              prefixIcon: const Icon(Icons.search, size: 15),
                              suffixIcon: query.isNotEmpty
                                  ? IconButton(
                                      icon: const Icon(Icons.clear, size: 13),
                                      padding: EdgeInsets.zero,
                                      onPressed: () {
                                        _rankSearchCtrl.clear();
                                        setState(() {});
                                      },
                                    )
                                  : null,
                            ),
                          ),
                        ),
                        for (final n in const [10, 20])
                          ChoiceChip(
                            label: Text('Top $n', style: const TextStyle(fontSize: 11)),
                            visualDensity: VisualDensity.compact,
                            selected: _rankTopN == n,
                            onSelected: (_) {
                              if (_rankTopN == n) return;
                              setState(() => _rankTopN = n);
                            },
                          ),
                        OutlinedButton.icon(
                          onPressed: _fetchingBoard ? null : _scanSelectedBoard,
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            minimumSize: Size.zero,
                          ),
                          icon: _fetchingBoard
                              ? const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Icon(Icons.refresh, size: 14),
                          label: Text(_fetchingBoard ? '刷新中...' : '同步刷新', style: const TextStyle(fontSize: 11.5)),
                        ),
                        if (_selectedRankList != null && _rankItems.isNotEmpty)
                          OutlinedButton.icon(
                            onPressed: _generatingWind ? null : _generateMobileWindReport,
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              minimumSize: Size.zero,
                            ),
                            icon: _generatingWind
                                ? const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2))
                                : const Icon(Icons.trending_up, size: 14),
                            label: Text(_generatingWind ? '生成中...' : '查看风向', style: const TextStyle(fontSize: 11.5)),
                          ),
                        OutlinedButton.icon(
                          onPressed: () => setState(() => _showHistoryBar = !_showHistoryBar),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            minimumSize: Size.zero,
                          ),
                          icon: const Icon(Icons.history, size: 14),
                          label: Text('历史榜单 (${_rankLists.length})', style: const TextStyle(fontSize: 11.5)),
                        ),
                      ],
                    ),
                  ],
                ),
                if (_showKeywordBoardBar) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      ChoiceChip(
                        label: Text(
                          '番茄',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: _keywordSearchPlatform == 'fanqie' ? AppTheme.fanqieOrange : ink,
                          ),
                        ),
                        visualDensity: VisualDensity.compact,
                        selected: _keywordSearchPlatform == 'fanqie',
                        selectedColor: const Color(0xFFFA6725).withAlpha(36),
                        onSelected: (_) => setState(() => _keywordSearchPlatform = 'fanqie'),
                      ),
                      const SizedBox(width: 6),
                      ChoiceChip(
                        label: Text(
                          '起点',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: _keywordSearchPlatform == 'qidian' ? AppTheme.qidianCrimson : ink,
                          ),
                        ),
                        visualDensity: VisualDensity.compact,
                        selected: _keywordSearchPlatform == 'qidian',
                        selectedColor: const Color(0xFFBF2C24).withAlpha(36),
                        onSelected: (_) => setState(() => _keywordSearchPlatform = 'qidian'),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: SizedBox(
                          height: 34,
                          child: TextField(
                            controller: _keywordBoardCtrl,
                            onSubmitted: (_) => _searchKeywordBoard(),
                            style: const TextStyle(fontSize: 12),
                            decoration: const InputDecoration(
                              hintText: '输入题材关键词（如：克苏鲁、苟道修仙、规则怪谈）…',
                              isDense: true,
                              contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                              prefixIcon: Icon(Icons.search, size: 15),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: _fetchingBoard ? null : () => _searchKeywordBoard(),
                        style: FilledButton.styleFrom(
                          backgroundColor: _keywordSearchPlatform == 'qidian'
                              ? const Color(0xFFBF2C24)
                              : const Color(0xFFFA6725),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          minimumSize: Size.zero,
                        ),
                        icon: _fetchingBoard
                            ? const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                            : const Icon(Icons.search, size: 14),
                        label: Text('搜索 Top $_rankTopN', style: const TextStyle(fontSize: 12)),
                      ),
                    ],
                  ),
                ],
                if (_showHistoryBar && _rankLists.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 34,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: _rankLists.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 6),
                      itemBuilder: (ctx, i) {
                        final rl = _rankLists[i];
                        final active = _selectedRankList?.id == rl.id;
                        return InputChip(
                          label: Text('${rl.sourceName} (${rl.itemCount})', style: const TextStyle(fontSize: 11)),
                          visualDensity: VisualDensity.compact,
                          selected: active,
                          onSelected: (_) => _loadRankItems(rl),
                          onDeleted: rl.id == null
                              ? null
                              : () async {
                                  await _db.deleteRankList(rl.id!);
                                  await _loadBooks();
                                },
                        );
                      },
                    ),
                  ),
                ],
              ],
            ),
          ),
          // Desktop 2-column body: Left Official Board Menu + Right Batch Toolbar & Wide Book Rows
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildRankSidebar(platformBoards),
                VerticalDivider(width: 1, color: border),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Batch Selection & Deconstruct Toolbar (1:1 aligned with desktop screenshot)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                        decoration: BoxDecoration(
                          color: surface,
                          border: Border(bottom: BorderSide(color: border)),
                        ),
                        child: Wrap(
                          spacing: 10,
                          runSpacing: 6,
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Wrap(
                              spacing: 8,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                InkWell(
                                  borderRadius: BorderRadius.circular(6),
                                  onTap: filteredItems.isEmpty
                                      ? null
                                      : () {
                                          setState(() {
                                            if (allSelected) {
                                              _selectedRankItemKeys.clear();
                                            } else {
                                              for (final it in filteredItems) {
                                                _selectedRankItemKeys.add(_rankItemKey(it));
                                              }
                                            }
                                          });
                                        },
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Checkbox(
                                        value: allSelected,
                                        visualDensity: VisualDensity.compact,
                                        onChanged: filteredItems.isEmpty
                                            ? null
                                            : (v) {
                                                setState(() {
                                                  if (v == true) {
                                                    for (final it in filteredItems) {
                                                      _selectedRankItemKeys.add(_rankItemKey(it));
                                                    }
                                                  } else {
                                                    _selectedRankItemKeys.clear();
                                                  }
                                                });
                                              },
                                      ),
                                      Text(
                                        '全选 ($selectedCount/${filteredItems.length})',
                                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ink),
                                      ),
                                    ],
                                  ),
                                ),
                                Text('拆书章数:', style: TextStyle(fontSize: 11.5, color: muted)),
                                for (final n in const [3, 10, 20])
                                  ChoiceChip(
                                    label: Text('前$n章', style: const TextStyle(fontSize: 11)),
                                    visualDensity: VisualDensity.compact,
                                    selected: _deconstructChapters == n,
                                    onSelected: (_) => setState(() => _deconstructChapters = n),
                                  ),
                              ],
                            ),
                            FilledButton.icon(
                              onPressed: (_batchDeconstructing || selectedCount == 0)
                                  ? null
                                  : () => _batchDeconstructSelectedItems(filteredItems),
                              style: FilledButton.styleFrom(
                                backgroundColor: accentColor,
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                minimumSize: Size.zero,
                              ),
                              icon: _batchDeconstructing
                                  ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                                  : const Icon(Icons.auto_awesome, size: 14),
                              label: Text(
                                _batchDeconstructing
                                    ? _batchProgressText
                                    : '批量拆书（已选 $selectedCount 本 · 前$_deconstructChapters章）',
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(14),
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 920),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (_rankError.isNotEmpty)
                                    Container(
                                      margin: const EdgeInsets.only(bottom: 10),
                                      padding: const EdgeInsets.all(10),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFFF43F5E).withAlpha(18),
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(color: const Color(0xFFF43F5E).withAlpha(80)),
                                      ),
                                      child: Text(_rankError, style: const TextStyle(fontSize: 11.5, color: Color(0xFFE11D48), height: 1.45)),
                                    ),
                                  if (filteredItems.isEmpty)
                                    Card(
                                      child: Padding(
                                        padding: const EdgeInsets.all(28),
                                        child: Text(
                                          _fetchingBoard
                                              ? '正在通过网络/WebView 抓取《${activePreset.name}》...'
                                              : '暂无榜单条目。点击左侧任意官方榜单即可自动拉取，或点击顶栏「拉取云端拆书」同步桌面端数据。',
                                          textAlign: TextAlign.center,
                                          style: TextStyle(fontSize: 12.5, color: muted, height: 1.6),
                                        ),
                                      ),
                                    )
                                  else
                                    ...filteredItems.map((it) => _buildDesktopRankBookRow(it, reportByTitle)),
                                ],
                              ),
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
        ],
      );
    }

    // Small screen (< 840dp): 5 dedicated inline channels (番茄 / 起点 / APP14 / 书荒 / 搜榜).
    // Left vertical board sidebar ONLY appears on 番茄 / 起点 / APP14; 书荒 and 搜榜 render full-width inline.
    final canvas = AppTheme.canvasOf(context);
    final card = AppTheme.cardOf(context);
    final accent = AppTheme.accentOf(context);
    final isApp14 = _phoneRankChannel == 'fanqie_app';
    final isDrought = _phoneRankChannel == 'drought';
    final isSearch = _phoneRankChannel == 'search';
    final showSidebar = !isDrought && !isSearch;
    final activeChannelColor = _phoneRankChannel == 'qidian'
        ? AppTheme.qidianCrimson
        : (isSearch && _keywordSearchPlatform == 'qidian')
            ? AppTheme.qidianCrimson
            : AppTheme.fanqieOrange;

    Widget channelPill({
      required String id,
      required String label,
      required Color color,
      required VoidCallback onTap,
    }) {
      final active = _phoneRankChannel == id;
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: GestureDetector(
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
            decoration: BoxDecoration(
              color: active ? color.withAlpha(24) : card,
              borderRadius: BorderRadius.circular(7),
              border: Border.all(
                color: active ? color : border,
                width: active ? 1.0 : 0.7,
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                color: active ? color : ink,
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      color: canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
            decoration: BoxDecoration(
              color: surface,
              border: Border(bottom: BorderSide(color: border, width: 0.7)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            channelPill(
                              id: 'fanqie',
                              label: '番茄',
                              color: AppTheme.fanqieOrange,
                              onTap: () {
                                final prevChannel = _phoneRankChannel;
                                setState(() {
                                  _phoneRankChannel = 'fanqie';
                                  _showKeywordBoardBar = false;
                                });
                                if (_boardPlatformTab != 'fanqie' || prevChannel != 'fanqie') {
                                  final target = RankCrawlerMobileService.presetBoards.firstWhere(
                                    (b) => b.platform == 'fanqie' && b.id == _selectedBoardId,
                                    orElse: () => RankCrawlerMobileService.presetBoards
                                        .firstWhere((b) => b.platform == 'fanqie'),
                                  );
                                  _selectPresetBoard(target, autoFetch: true);
                                }
                              },
                            ),
                            channelPill(
                              id: 'qidian',
                              label: '起点',
                              color: AppTheme.qidianCrimson,
                              onTap: () {
                                final prevChannel = _phoneRankChannel;
                                setState(() {
                                  _phoneRankChannel = 'qidian';
                                  _showKeywordBoardBar = false;
                                });
                                if (_boardPlatformTab != 'qidian' || prevChannel != 'qidian') {
                                  final target = RankCrawlerMobileService.presetBoards.firstWhere(
                                    (b) => b.platform == 'qidian' && b.id == _selectedBoardId,
                                    orElse: () => RankCrawlerMobileService.presetBoards
                                        .firstWhere((b) => b.platform == 'qidian'),
                                  );
                                  _selectPresetBoard(target, autoFetch: true);
                                }
                              },
                            ),
                            channelPill(
                              id: 'fanqie_app',
                              label: 'APP14',
                              color: AppTheme.fanqieOrange,
                              onTap: () {
                                final switching = _phoneRankChannel != 'fanqie_app';
                                setState(() {
                                  _phoneRankChannel = 'fanqie_app';
                                  _showKeywordBoardBar = false;
                                });
                                if (switching) {
                                  _fetchFanqieAppBoardInline();
                                }
                              },
                            ),
                            channelPill(
                              id: 'drought',
                              label: '书荒',
                              color: accent,
                              onTap: () {
                                setState(() {
                                  _phoneRankChannel = 'drought';
                                  _showKeywordBoardBar = false;
                                  _phoneRankSearchOpen = false;
                                });
                                _loadDroughtInline(fetchFresh: false);
                              },
                            ),
                            channelPill(
                              id: 'search',
                              label: '搜榜',
                              color: accent,
                              onTap: () {
                                setState(() {
                                  _phoneRankChannel = 'search';
                                  _showKeywordBoardBar = true;
                                  _phoneRankSearchOpen = false;
                                  _keywordSearchPlatform = _boardPlatformTab == 'qidian' ? 'qidian' : 'fanqie';
                                });
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    if (!isDrought && !isSearch)
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => setState(() {
                          _phoneRankSearchOpen = !_phoneRankSearchOpen;
                          if (!_phoneRankSearchOpen && _rankSearchCtrl.text.isNotEmpty) {
                            _rankSearchCtrl.clear();
                          }
                        }),
                        child: Padding(
                          padding: const EdgeInsets.all(5),
                          child: Icon(
                            _phoneRankSearchOpen ? Icons.search_off_rounded : Icons.search_rounded,
                            size: 17.5,
                            color: _phoneRankSearchOpen ? activeChannelColor : muted,
                          ),
                        ),
                      ),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: (_fetchingBoard || _droughtLoading)
                          ? null
                          : () {
                              if (isDrought) {
                                _loadDroughtInline(fetchFresh: true);
                              } else if (isApp14) {
                                _fetchFanqieAppBoardInline();
                              } else if (isSearch) {
                                _searchKeywordBoard();
                              } else {
                                _scanSelectedBoard();
                              }
                            },
                      child: Padding(
                        padding: const EdgeInsets.all(5),
                        child: (_fetchingBoard || _droughtLoading)
                            ? SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2, color: activeChannelColor),
                              )
                            : Icon(Icons.refresh_rounded, size: 17.5, color: activeChannelColor),
                      ),
                    ),
                    PopupMenuButton<String>(
                      padding: EdgeInsets.zero,
                      onSelected: (v) {
                        if (v == 'board_picker') _showPhoneBoardPickerSheet();
                        if (v == 'daily_briefing') _showDailyBriefingSheet();
                        if (v == 'history') _showPhoneHistorySheet();
                        if (v == 'wind') _generateMobileWindReport();
                        if (v == 'batch') {
                          setState(() {
                            _phoneBatchMode = !_phoneBatchMode;
                            if (!_phoneBatchMode) _selectedRankItemKeys.clear();
                          });
                        }
                        if (v == 'ch3' || v == 'ch10' || v == 'ch20') {
                          setState(() => _deconstructChapters = int.parse(v.substring(2)));
                        }
                      },
                      itemBuilder: (_) => [
                        const PopupMenuItem(value: 'board_picker', child: Text('按分组选官方榜…', style: TextStyle(fontSize: 13))),
                        const PopupMenuItem(value: 'daily_briefing', child: Text('今日主编晨报 / 蓝海速览', style: TextStyle(fontSize: 13))),
                        PopupMenuItem(value: 'history', child: Text('历史榜单（${_rankLists.length} 份）', style: const TextStyle(fontSize: 13))),
                        PopupMenuItem(
                          value: 'batch',
                          child: Text(_phoneBatchMode ? '退出批量拆书' : '开启批量拆书勾选', style: const TextStyle(fontSize: 13)),
                        ),
                        if (_selectedRankList != null && _rankItems.isNotEmpty)
                          PopupMenuItem(
                            value: 'wind',
                            enabled: !_generatingWind,
                            child: Text(_generatingWind ? '正在生成风向报告…' : '生成本榜风向洞察', style: const TextStyle(fontSize: 13)),
                          ),
                        const PopupMenuDivider(),
                        PopupMenuItem(value: 'ch3', child: Text('拆书范围：前 3 章${_deconstructChapters == 3 ? ' ✓' : ''}', style: const TextStyle(fontSize: 13))),
                        PopupMenuItem(value: 'ch10', child: Text('拆书范围：前 10 章${_deconstructChapters == 10 ? ' ✓' : ''}', style: const TextStyle(fontSize: 13))),
                        PopupMenuItem(value: 'ch20', child: Text('拆书范围：前 20 章${_deconstructChapters == 20 ? ' ✓' : ''}', style: const TextStyle(fontSize: 13))),
                      ],
                      child: SizedBox(
                        width: 26,
                        height: 26,
                        child: Icon(Icons.tune_rounded, size: 17, color: muted),
                      ),
                    ),
                  ],
                ),
                // Inline APP14 filter strip (Gender + Category — no BottomSheet)
                if (isApp14) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          color: canvas,
                          borderRadius: BorderRadius.circular(7),
                          border: Border.all(color: border, width: 0.7),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final g in const [('1', '男频'), ('0', '女频')])
                              GestureDetector(
                                onTap: () {
                                  if (_fqAppGender == g.$1) return;
                                  _fetchFanqieAppBoardInline(gender: g.$1);
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                                  decoration: BoxDecoration(
                                    color: _fqAppGender == g.$1 ? ink : Colors.transparent,
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                  child: Text(
                                    g.$2,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: _fqAppGender == g.$1 ? FontWeight.w700 : FontWeight.w500,
                                      color: _fqAppGender == g.$1 ? AppTheme.onAccentOf(context) : muted,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: MobileIntelLogService.fanqieAppCategories.map((c) {
                              final active = _fqAppCat == c['id'];
                              return Padding(
                                padding: const EdgeInsets.only(right: 5),
                                child: GestureDetector(
                                  onTap: () {
                                    if (active) return;
                                    _fetchFanqieAppBoardInline(catId: c['id']!);
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: active ? AppTheme.fanqieOrange.withAlpha(24) : canvas,
                                      borderRadius: BorderRadius.circular(7),
                                      border: Border.all(
                                        color: active ? AppTheme.fanqieOrange : border,
                                        width: active ? 1.0 : 0.7,
                                      ),
                                    ),
                                    child: Text(
                                      c['name']!,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                                        color: active ? AppTheme.fanqieOrange : ink,
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            }).toList(),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                // Inline Keyword Search Bar (only in 搜榜 channel, high contrast, zero sidebar)
                if (isSearch) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      for (final p in const [
                        ('fanqie', '番茄', AppTheme.fanqieOrange),
                        ('qidian', '起点', AppTheme.qidianCrimson),
                      ])
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: GestureDetector(
                            onTap: () => setState(() => _keywordSearchPlatform = p.$1),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6.5),
                              decoration: BoxDecoration(
                                color: _keywordSearchPlatform == p.$1 ? p.$3.withAlpha(24) : canvas,
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: _keywordSearchPlatform == p.$1 ? p.$3 : border,
                                  width: _keywordSearchPlatform == p.$1 ? 1.1 : 0.7,
                                ),
                              ),
                              child: Text(
                                p.$2,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: _keywordSearchPlatform == p.$1 ? FontWeight.w700 : FontWeight.w500,
                                  color: _keywordSearchPlatform == p.$1 ? p.$3 : ink,
                                ),
                              ),
                            ),
                          ),
                        ),
                      Expanded(
                        child: Container(
                          height: 34,
                          decoration: BoxDecoration(
                            color: canvas,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: border, width: 0.7),
                          ),
                          child: TextField(
                            controller: _keywordBoardCtrl,
                            onSubmitted: (_) => _searchKeywordBoard(),
                            style: TextStyle(fontSize: 12.5, color: ink),
                            decoration: InputDecoration(
                              hintText: '输入书名、题材或脑洞关键词…',
                              hintStyle: TextStyle(fontSize: 12, color: muted),
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              filled: false,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      EditorialPillButton(
                        label: '搜榜',
                        primary: true,
                        accentColor: _keywordSearchPlatform == 'qidian'
                            ? AppTheme.qidianCrimson
                            : AppTheme.fanqieOrange,
                        loading: _fetchingBoard,
                        onTap: _fetchingBoard ? null : () => _searchKeywordBoard(),
                      ),
                    ],
                  ),
                ],
                if (_phoneRankSearchOpen && !isDrought && !isSearch) ...[
                  const SizedBox(height: 6),
                  Container(
                    height: 34,
                    margin: const EdgeInsets.only(right: 4),
                    decoration: BoxDecoration(
                      color: canvas,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: border, width: 0.7),
                    ),
                    child: TextField(
                      controller: _rankSearchCtrl,
                      autofocus: true,
                      onChanged: (_) => setState(() {}),
                      style: TextStyle(fontSize: 12.5, color: ink),
                      decoration: InputDecoration(
                        hintText: '筛当前榜书名或作者…',
                        hintStyle: TextStyle(fontSize: 12, color: muted),
                        prefixIcon: Icon(Icons.search, size: 15, color: muted),
                        suffixIcon: query.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.clear, size: 14),
                                padding: EdgeInsets.zero,
                                onPressed: () {
                                  _rankSearchCtrl.clear();
                                  setState(() {});
                                },
                              )
                            : null,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        filled: false,
                        contentPadding: const EdgeInsets.symmetric(vertical: 7),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (_rankError.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              color: AppTheme.dangerRose.withAlpha(16),
              child: Text(_rankError, style: const TextStyle(fontSize: 12, color: AppTheme.dangerRose, height: 1.4)),
            ),
          Expanded(
            child: isDrought
                ? _buildPhoneInlineDroughtView()
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Collapsible left vertical rank sidebar (ONLY for 番茄 / 起点 / APP14)
                      if (showSidebar && !_phoneRankSidebarCollapsed) ...[
                        Container(
                          width: 74,
                          color: surface,
                          child: Column(
                            children: [
                              Expanded(
                                child: isApp14
                                    ? ListView.builder(
                                        padding: const EdgeInsets.symmetric(vertical: 4),
                                        itemCount: MobileIntelLogService.fanqieAppBoards.length,
                                        itemBuilder: (_, idx) {
                                          final b = MobileIntelLogService.fanqieAppBoards[idx];
                                          final algo = b['algo_type'].toString();
                                          final bName = b['name'].toString();
                                          final active = _fqAppAlgo == algo;
                                          return InkWell(
                                            onTap: () => _fetchFanqieAppBoardInline(algoType: algo),
                                            child: Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
                                              decoration: BoxDecoration(
                                                color: active ? canvas : surface,
                                                border: Border(
                                                  left: BorderSide(
                                                    color: active ? AppTheme.fanqieOrange : Colors.transparent,
                                                    width: 2.5,
                                                  ),
                                                ),
                                              ),
                                              child: Text(
                                                bName,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  height: 1.25,
                                                  fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                                                  color: active ? AppTheme.fanqieOrange : muted,
                                                ),
                                              ),
                                            ),
                                          );
                                        },
                                      )
                                    : ListView.builder(
                                        padding: const EdgeInsets.fromLTRB(0, 4, 0, 28),
                                        itemCount: platformBoards.length,
                                        itemBuilder: (_, idx) {
                                          final b = platformBoards[idx];
                                          final active = b.id == _selectedBoardId;
                                          final showGroupHeader = idx == 0 || platformBoards[idx - 1].groupKey != b.groupKey;
                                          return Column(
                                            crossAxisAlignment: CrossAxisAlignment.stretch,
                                            children: [
                                              if (showGroupHeader)
                                                Container(
                                                  margin: EdgeInsets.only(top: idx == 0 ? 2 : 8, bottom: 2),
                                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3.5),
                                                  decoration: BoxDecoration(
                                                    color: canvas,
                                                    border: Border(
                                                      top: idx == 0 ? BorderSide.none : BorderSide(color: border, width: 0.5),
                                                      bottom: BorderSide(color: border, width: 0.5),
                                                    ),
                                                  ),
                                                  child: Text(
                                                    b.groupLabel,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 9.5,
                                                      fontWeight: FontWeight.w700,
                                                      color: accentColor,
                                                    ),
                                                  ),
                                                ),
                                              InkWell(
                                                onTap: () => _selectPresetBoard(b, autoFetch: true),
                                                child: Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
                                                  decoration: BoxDecoration(
                                                    color: active ? canvas : surface,
                                                    border: Border(
                                                      left: BorderSide(
                                                        color: active ? accentColor : Colors.transparent,
                                                        width: 2.5,
                                                      ),
                                                    ),
                                                  ),
                                                  child: Text(
                                                    b.shortName,
                                                    maxLines: 2,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 11.5,
                                                      height: 1.25,
                                                      fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                                                      color: active ? accentColor : muted,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ],
                                          );
                                        },
                                      ),
                              ),
                              Divider(height: 0.7, color: border),
                              InkWell(
                                onTap: () => setState(() => _phoneRankSidebarCollapsed = true),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 8),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(Icons.keyboard_double_arrow_left_rounded, size: 14, color: muted),
                                      const SizedBox(width: 2),
                                      Text('收起', style: TextStyle(fontSize: 11, color: muted)),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        VerticalDivider(width: 0.7, thickness: 0.7, color: border),
                      ],
                      // Right (or full-width on 搜榜) book list pane
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (showSidebar && _phoneRankSidebarCollapsed)
                              Container(
                                color: surface,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                child: Row(
                                  children: [
                                    InkWell(
                                      borderRadius: BorderRadius.circular(6),
                                      onTap: () => setState(() => _phoneRankSidebarCollapsed = false),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                                        decoration: BoxDecoration(
                                          color: card,
                                          borderRadius: BorderRadius.circular(6),
                                          border: Border.all(color: border, width: 0.7),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text('展开榜单', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: ink)),
                                            Icon(Icons.chevron_right_rounded, size: 14, color: muted),
                                          ],
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        _selectedRankList?.sourceName.isNotEmpty == true
                                            ? _selectedRankList!.sourceName
                                            : activePreset.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ink),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            Expanded(
                              child: filteredItems.isEmpty
                                  ? Center(
                                      child: EditorialEmptyState(
                                        icon: isSearch ? Icons.search_rounded : Icons.radar_rounded,
                                        title: _fetchingBoard
                                            ? '正在高速拉取…'
                                            : (isSearch ? '输入关键词开始搜榜' : '暂无榜单数据'),
                                        message: _fetchingBoard
                                            ? '正在抓取最新书单，请稍候…'
                                            : (isSearch
                                                ? '在上方输入书名、题材或脑洞关键词，即可实时搜索番茄/起点全站书单。'
                                                : '点左侧任意榜单自动拉取，或点右上角刷新开始扫榜。'),
                                        action: _fetchingBoard || isSearch
                                            ? null
                                            : EditorialPillButton(
                                                label: '立即扫榜',
                                                icon: Icons.refresh_rounded,
                                                primary: true,
                                                accentColor: activeChannelColor,
                                                onTap: isApp14 ? () => _fetchFanqieAppBoardInline() : _scanSelectedBoard,
                                              ),
                                      ),
                                    )
                                  : ListView.builder(
                                      padding: EdgeInsets.fromLTRB(showSidebar ? 9 : 12, 8, showSidebar ? 9 : 12, 20),
                                      itemCount: filteredItems.length,
                                      itemBuilder: (_, i) => _buildRankBookCard(filteredItems[i], reportByTitle),
                                    ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
          ),
          if (_phoneBatchMode && filteredItems.isNotEmpty)
            Container(
              height: 48,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: surface,
                border: Border(top: BorderSide(color: border, width: 0.7)),
              ),
              child: Row(
                children: [
                  TextButton(
                    onPressed: () {
                      setState(() {
                        if (allSelected) {
                          _selectedRankItemKeys.clear();
                        } else {
                          for (final it in filteredItems) {
                            _selectedRankItemKeys.add(_rankItemKey(it));
                          }
                        }
                      });
                    },
                    style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: Size.zero),
                    child: Text(allSelected ? '取消全选' : '全选 (${filteredItems.length})', style: const TextStyle(fontSize: 12)),
                  ),
                  const Spacer(),
                  EditorialPillButton(
                    label: _batchDeconstructing ? _batchProgressText : '批量拆书 ($selectedCount 本 · 前$_deconstructChapters章)',
                    icon: Icons.auto_awesome,
                    primary: true,
                    accentColor: accentColor,
                    loading: _batchDeconstructing,
                    onTap: (_batchDeconstructing || selectedCount == 0)
                        ? null
                        : () => _batchDeconstructSelectedItems(filteredItems),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _fetchFanqieAppBoardInline({String? algoType, String? gender, String? catId}) async {
    final nextAlgo = algoType ?? _fqAppAlgo;
    final nextGender = gender ?? _fqAppGender;
    final nextCat = catId ?? _fqAppCat;
    final b = MobileIntelLogService.fanqieAppBoards.firstWhere(
      (e) => e['algo_type'].toString() == nextAlgo,
      orElse: () => MobileIntelLogService.fanqieAppBoards.first,
    );
    final bName = b['name'].toString();
    final catName = MobileIntelLogService.fanqieAppCategories
        .firstWhere((c) => c['id'] == nextCat, orElse: () => {'name': '全部'})['name']!;
    final u = MobileIntelLogService.buildFanqieAppRankUrl(
      algoType: nextAlgo,
      categoryId: nextCat,
      cellGender: nextGender,
      limit: (b['limit'] as num?)?.toInt() ?? 30,
    );
    final fullTitle = '番茄APP·${nextGender == '1' ? '男频' : '女频'}$bName${catName == '全部' ? '' : '·$catName'}';
    final reqSeq = ++_boardFetchSeq;
    setState(() {
      _fqAppAlgo = nextAlgo;
      _fqAppGender = nextGender;
      _fqAppCat = nextCat;
      _boardPlatformTab = 'fanqie';
      _fetchingBoard = true;
      _rankError = '';
    });
    try {
      final preset = PresetRankBoard(
        id: 'fqapp_${nextAlgo}_${nextGender}_$nextCat',
        platform: 'fanqie',
        groupKey: 'fq_app',
        groupLabel: '番茄APP榜单',
        name: fullTitle,
        shortName: bName,
        path: '/app/$nextAlgo',
        fullUrl: u,
      );
      final lid = await _crawler.fetchAndSaveBoard(preset, _db, topN: 30);
      if (!mounted || reqSeq != _boardFetchSeq) return;
      await _loadBooks();
      if (!mounted || reqSeq != _boardFetchSeq) return;
      final matched = _rankLists.where((r) => r.id == lid).firstOrNull;
      if (matched != null) await _loadRankItems(matched, expectedSeq: reqSeq);
      if (!mounted || reqSeq != _boardFetchSeq) return;
      _showSnack('已加载 $fullTitle（${_rankItems.length} 本）');
    } catch (e) {
      if (mounted && reqSeq == _boardFetchSeq) {
        setState(() => _rankError = e.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted && reqSeq == _boardFetchSeq) setState(() => _fetchingBoard = false);
    }
  }

  Future<void> _loadDroughtInline({bool fetchFresh = false}) async {
    if (_droughtLoading) return;
    setState(() => _droughtLoading = true);
    try {
      final svc = MobileIntelLogService.instance;
      Map<String, dynamic>? fetchRes;
      if (fetchFresh) {
        fetchRes = await svc.fetchAndRecordDroughtSquare();
      }
      final res = await svc.listDroughtTopics(sortBy: _droughtSortBy, limit: 100);
      if (!mounted) return;
      final list = ((res['topics'] as List?) ?? const []).cast<Map<String, dynamic>>();
      final totalCnt = (res['total'] as num?)?.toInt() ?? list.length;
      setState(() {
        _intelDroughtTopics = list;
        _droughtTotalCount = totalCnt;
      });
      if (fetchFresh) {
        final fCnt = (fetchRes?['fetched_count'] as num?)?.toInt() ?? 0;
        final newCnt = (fetchRes?['new_count'] as num?)?.toInt() ?? 0;
        _showSnack('书荒已采集 $fCnt 条（新增 $newCnt 条 · 累计收录 $totalCnt 条）');
      }
    } catch (e) {
      if (mounted) _showSnack('加载书荒广场失败: $e');
    } finally {
      if (mounted) setState(() => _droughtLoading = false);
    }
  }

  Future<void> _showDroughtTopicDetailPage(Map<String, dynamic> topic) async {
    final tid = (topic['topic_id'] ?? '').toString().trim();
    final title = (topic['title'] ?? '').toString().trim();
    final desc = (topic['description'] ?? '').toString().trim();
    final topicUrl = (topic['topic_url'] ?? '').toString().trim();
    final extra = topic['extra_metrics'] is Map
        ? Map<String, dynamic>.from(topic['extra_metrics'] as Map)
        : <String, dynamic>{};

    // Load full history points from SQLite for trend chart
    List<Map<String, dynamic>> historyPoints = ((topic['recent_history'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    if (tid.isNotEmpty) {
      try {
        final db = await MobileIntelLogService.instance.readyDb();
        final hRows = await db.query(
          'fanqie_drought_topic_history',
          where: 'topic_id = ?',
          whereArgs: [tid],
          orderBy: 'id DESC',
          limit: 30,
        );
        if (hRows.isNotEmpty) {
          historyPoints = hRows.reversed.map((e) => Map<String, dynamic>.from(e)).toList();
        }
      } catch (_) {}
    }
    if (!mounted) return;

    String pitchMd = '';
    bool pitching = false;
    String pitchError = '';

    String fmtCompact(int n) {
      if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)}万';
      return '$n';
    }

    final savedText = (topic['saved_count_text'] ?? '').toString().isNotEmpty
        ? topic['saved_count_text'].toString()
        : fmtCompact((topic['saved_count'] as num?)?.toInt() ?? 0);
    final postText = (topic['post_count_text'] ?? '').toString().isNotEmpty
        ? topic['post_count_text'].toString()
        : fmtCompact((topic['post_count'] as num?)?.toInt() ?? 0);
    final savePerPost = (topic['save_per_post'] as num?)?.toDouble() ?? 0.0;
    final salvation7d = (topic['salvation_count_7d'] as num?)?.toInt() ?? (extra['salvation_count_7d'] as num?)?.toInt() ?? 0;
    final pv1d = (topic['show_pv_1d'] as num?)?.toInt() ?? (extra['show_pv_1d'] as num?)?.toInt() ?? 0;
    final pv7d = (topic['show_pv_7d'] as num?)?.toInt() ?? (extra['show_pv_7d'] as num?)?.toInt() ?? 0;
    final pvWow = (topic['pv_week_wow_ratio'] as num?)?.toDouble() ?? (extra['pv_week_wow_ratio'] as num?)?.toDouble() ?? 0.0;
    final pvAccel = (topic['pv_daily_accel'] as num?)?.toDouble() ?? (extra['pv_daily_accel'] as num?)?.toDouble() ?? 0.0;
    final retain1d = (topic['retain_1day_pct'] as num?)?.toDouble() ?? (extra['retain_1day_pct'] as num?)?.toDouble() ?? 0.0;
    final withBookRatio = (topic['with_book_ratio_pct'] as num?)?.toDouble() ?? (extra['with_book_ratio_pct'] as num?)?.toDouble() ?? 0.0;
    final trendLabel = (topic['trend_label'] ?? '稳定长青').toString();
    final trendStage = (topic['trend_stage'] ?? 'steady').toString();
    final gender = (topic['topic_gender'] ?? extra['topic_gender'] ?? '').toString().trim();
    final tags = ((topic['server_topic_tags'] ?? extra['server_topic_tags']) as List? ?? const [])
        .map((e) => e.toString().trim())
        .where((s) => s.isNotEmpty)
        .toList();
    final sampleBooks = ((extra['sample_books']) as List? ?? const [])
        .map((e) => e.toString().trim())
        .where((s) => s.isNotEmpty)
        .toList();
    final savedDelta = (topic['saved_delta'] as num?)?.toInt() ?? 0;
    final postDelta = (topic['post_delta'] as num?)?.toInt() ?? 0;
    final seenCnt = (topic['seen_count'] as num?)?.toInt() ?? 1;
    final firstSeen = (topic['first_seen_at'] ?? '').toString();
    final lastSeen = (topic['last_seen_at'] ?? '').toString();

    final trendColor = switch (trendStage) {
      'exploding' => AppTheme.dangerRose,
      'rising' => AppTheme.fanqieOrange,
      'cooling' => AppTheme.mutedOf(context),
      _ => AppTheme.emeraldAccent,
    };

    void searchKeyword(BuildContext closeCtx, String kw) {
      Navigator.pop(closeCtx);
      final cleanKw = kw.replaceAll(RegExp(r'[！!？?，,。.：:【】\[\]()（）《》]'), ' ').trim();
      _keywordBoardCtrl.text = cleanKw.length > 12 ? cleanKw.substring(0, 12) : cleanKw;
      setState(() {
        _subTab = 4;
        _phoneRankChannel = 'search';
        _showKeywordBoardBar = true;
        _keywordSearchPlatform = 'fanqie';
      });
      _searchKeywordBoard();
    }

    await presentAdaptiveDetail(
      context: context,
      title: '书荒话题深度洞察',
      subtitle: '$trendLabel${gender.isNotEmpty ? ' · $gender' : ''} · 刷出 $seenCnt 次',
      maxDialogWidth: 720,
      maxDialogHeight: 760,
      bodyBuilder: (ctx, _) => StatefulBuilder(
        builder: (sCtx, setBody) {
          final ink = AppTheme.inkOf(sCtx);
          final secondary = AppTheme.secondaryInkOf(sCtx);
          final muted = AppTheme.mutedOf(sCtx);
          final border = AppTheme.borderOf(sCtx);
          final canvas = AppTheme.canvasOf(sCtx);
          final accent = AppTheme.accentOf(sCtx);

          Future<void> runPitch() async {
            if (pitching) return;
            setBody(() {
              pitching = true;
              pitchError = '';
            });
            try {
              final settings = await _db.getSettings();
              final res = await LlmClientService.instance.chatCompletion(
                settings,
                [
                  {'role': 'system', 'content': '你是番茄与起点资深签约主编，擅长将读者书荒需求直接转化为可落地的高留存网文立项方案。'},
                  {
                    'role': 'user',
                    'content':
                        '请围绕以下读者书荒诉求输出完整的开书立项包（3个备选爆款书名 + 核心卖点与金手指 + 黄金三章剧情钩子 + 毒点避坑清单）：\n标题：$title\n详情：$desc\n热度：拯救 $savedText · 帖子 $postText · 饥渴比 ${savePerPost.toStringAsFixed(1)} · 趋势 $trendLabel${tags.isNotEmpty ? '\n标签：${tags.join('、')}' : ''}${sampleBooks.isNotEmpty ? '\n读者提及样书：${sampleBooks.join('、')}' : ''}',
                  },
                ],
                tier: 'architect',
                temperature: 0.65,
                scene: 'trends.market_pitch',
                sceneDetail: title,
              );
              if (sCtx.mounted) {
                setBody(() {
                  pitchMd = res;
                  pitching = false;
                });
              }
            } catch (e) {
              if (sCtx.mounted) {
                setBody(() {
                  pitchError = e.toString().replaceFirst('Exception: ', '');
                  pitching = false;
                });
              }
            }
          }

          final metrics = <(String, String, String?)>[
            ('拯救人数', savedText, savedDelta > 0 ? '+${fmtCompact(savedDelta)}' : null),
            ('求书帖子', postText, postDelta > 0 ? '+$postDelta' : null),
            ('饥渴比', savePerPost > 0 ? '${savePerPost.toStringAsFixed(1)} 人/帖' : '-', '越高越缺粮'),
            ('7日拯救', salvation7d > 0 ? fmtCompact(salvation7d) : '-', null),
            ('1日曝光PV', pv1d > 0 ? fmtCompact(pv1d) : '-', pvAccel > 0 ? '日速 ${pvAccel}x' : null),
            ('7日曝光PV', pv7d > 0 ? fmtCompact(pv7d) : '-', pvWow > 0 ? '周环比 ${pvWow}x' : null),
            ('次日留存', retain1d > 0 ? '${retain1d.toStringAsFixed(1)}%' : '-', null),
            ('带书帖占比', withBookRatio > 0 ? '${withBookRatio.toStringAsFixed(1)}%' : '-', null),
          ];

          final maxHeat = historyPoints.fold<double>(
            1.0,
            (prev, e) {
              final v = (e['heat_score'] as num?)?.toDouble() ?? 0.0;
              return v > prev ? v : prev;
            },
          );

          return Container(
            color: canvas,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 1. Topic Header & Tags
                  EditorialCard(
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(13),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            EditorialBadge(label: trendLabel, color: trendColor, filled: trendStage == 'exploding'),
                            if (gender.isNotEmpty) EditorialBadge(label: gender, color: accent),
                            for (final tg in tags.take(6)) EditorialBadge(label: '#$tg'),
                          ],
                        ),
                        const SizedBox(height: 8),
                        SelectableText(
                          title,
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: ink, height: 1.35),
                        ),
                        if (desc.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          SelectableText(
                            desc,
                            style: TextStyle(fontSize: 13, color: secondary, height: 1.6),
                          ),
                        ],
                        const SizedBox(height: 8),
                        Text(
                          '首次捕捉 ${firstSeen.length >= 16 ? firstSeen.substring(0, 16) : firstSeen} · 最近刷出 ${lastSeen.length >= 16 ? lastSeen.substring(0, 16) : lastSeen}',
                          style: TextStyle(fontSize: 11, color: muted),
                        ),
                      ],
                    ),
                  ),

                  // 2. 8-Metric Intelligence Grid
                  EditorialCard(
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(width: 3, height: 13, margin: const EdgeInsets.only(right: 7), decoration: BoxDecoration(color: AppTheme.fanqieOrange, borderRadius: BorderRadius.circular(2))),
                            Text('核心需求与流量指标', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: ink)),
                          ],
                        ),
                        const SizedBox(height: 10),
                        GridView.builder(
                          shrinkWrap: true,
                          physics: const NeverScrollableScrollPhysics(),
                          itemCount: metrics.length,
                          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 2,
                            mainAxisSpacing: 8,
                            crossAxisSpacing: 8,
                            childAspectRatio: 2.35,
                          ),
                          itemBuilder: (_, idx) {
                            final m = metrics[idx];
                            return Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                              decoration: BoxDecoration(
                                color: canvas,
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: border, width: 0.7),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Row(
                                    children: [
                                      Text(m.$1, style: TextStyle(fontSize: 10.5, color: muted)),
                                      if (m.$3 != null) ...[
                                        const Spacer(),
                                        Text(m.$3!, style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: AppTheme.fanqieOrange)),
                                      ],
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    m.$2,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: ink),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ),

                  // 3. Historical Snapshot Trend Bars
                  if (historyPoints.isNotEmpty)
                    EditorialCard(
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(width: 3, height: 13, margin: const EdgeInsets.only(right: 7), decoration: BoxDecoration(color: accent, borderRadius: BorderRadius.circular(2))),
                              Text('历史热度快照 (${historyPoints.length} 期)', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: ink)),
                            ],
                          ),
                          const SizedBox(height: 10),
                          SizedBox(
                            height: 68,
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: historyPoints.map((pt) {
                                final h = (pt['heat_score'] as num?)?.toDouble() ?? 0.0;
                                final frac = (h / maxHeat).clamp(0.14, 1.0);
                                return Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 2),
                                    child: Container(
                                      height: 64 * frac,
                                      decoration: BoxDecoration(
                                        color: AppTheme.fanqieOrange.withAlpha(185),
                                        borderRadius: const BorderRadius.vertical(top: Radius.circular(3)),
                                      ),
                                    ),
                                  ),
                                );
                              }).toList(),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                ((historyPoints.first['recorded_at'] ?? '').toString().length >= 16)
                                    ? (historyPoints.first['recorded_at'] as String).substring(5, 16)
                                    : (historyPoints.first['recorded_at'] ?? '').toString(),
                                style: TextStyle(fontSize: 10.5, color: muted),
                              ),
                              Text(
                                ((historyPoints.last['recorded_at'] ?? '').toString().length >= 16)
                                    ? (historyPoints.last['recorded_at'] as String).substring(5, 16)
                                    : (historyPoints.last['recorded_at'] ?? '').toString(),
                                style: TextStyle(fontSize: 10.5, color: muted),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),

                  // 4. Sample / Cited Books mentioned by readers
                  if (sampleBooks.isNotEmpty)
                    EditorialCard(
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('读者提及对标样书（点书名直搜）', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: ink)),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: sampleBooks.map((bn) {
                              return EditorialPillButton(
                                label: '《$bn》',
                                icon: Icons.search_rounded,
                                onTap: () => searchKeyword(sCtx, bn),
                              );
                            }).toList(),
                          ),
                        ],
                      ),
                    ),

                  // 5. AI Book Pitch Generator Card
                  EditorialCard(
                    padding: const EdgeInsets.all(13),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.auto_awesome, size: 16, color: accent),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text('AI 开书立项包（针对此书荒需求）', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink)),
                            ),
                            if (pitchMd.isNotEmpty)
                              TextButton.icon(
                                onPressed: () {
                                  Clipboard.setData(ClipboardData(text: pitchMd));
                                  _showSnack('已复制立项方案');
                                },
                                icon: Icon(Icons.copy, size: 14, color: muted),
                                label: Text('复制', style: TextStyle(fontSize: 11.5, color: muted)),
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        if (pitchError.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Text(pitchError, style: const TextStyle(fontSize: 12, color: AppTheme.dangerRose)),
                          ),
                        if (pitchMd.isEmpty)
                          FilledButton.icon(
                            onPressed: pitching ? null : runPitch,
                            icon: pitching
                                ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                                : Icon(Icons.auto_awesome, size: 15, color: AppTheme.isDarkContext(sCtx) ? AppTheme.warmAmber : accent),
                            label: Text(pitching ? '正在生成爆款立项包…' : '一键生成 3 书名 + 金手指 + 黄金三章'),
                          )
                        else ...[
                          EditorialMarkdownView(data: pitchMd, fontSize: 12.5, lineHeight: 1.65),
                          const SizedBox(height: 10),
                          OutlinedButton.icon(
                            onPressed: pitching ? null : runPitch,
                            icon: const Icon(Icons.refresh_rounded, size: 15),
                            label: Text(pitching ? '重新推演中…' : '重新生成立项包', style: const TextStyle(fontSize: 12)),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
      footerBuilder: (ctx, isDialog) => Row(
        children: [
          Expanded(
            child: FilledButton.icon(
              onPressed: () => searchKeyword(ctx, title),
              style: FilledButton.styleFrom(
                backgroundColor: AppTheme.fanqieOrange,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 10),
              ),
              icon: const Icon(Icons.search_rounded, size: 15),
              label: const Text('按此需求搜同类书', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
            ),
          ),
          if (topicUrl.isNotEmpty) ...[
            const SizedBox(width: 8),
            Tooltip(
              message: '打开原书荒话题页',
              child: OutlinedButton(
                onPressed: () => _openExternalUrl(topicUrl),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  minimumSize: Size.zero,
                ),
                child: const Icon(Icons.open_in_new_rounded, size: 16),
              ),
            ),
          ],
          if (isDialog) ...[
            const SizedBox(width: 8),
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭', style: TextStyle(fontSize: 12))),
          ],
        ],
      ),
    );
  }

  Widget _buildPhoneInlineDroughtView() {
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final displayCount = _droughtTotalCount > 0 ? _droughtTotalCount : _intelDroughtTopics.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(12, 7, 10, 7),
          decoration: BoxDecoration(
            color: surface,
            border: Border(bottom: BorderSide(color: border, width: 0.7)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(Icons.local_fire_department_rounded, size: 15, color: AppTheme.fanqieOrange),
                  const SizedBox(width: 5),
                  Text(
                    '番茄书荒广场 ($displayCount)',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: ink),
                  ),
                  const Spacer(),
                  EditorialPillButton(
                    label: _droughtLoading ? '采集中…' : '立即采集',
                    icon: Icons.refresh_rounded,
                    primary: true,
                    accentColor: AppTheme.fanqieOrange,
                    loading: _droughtLoading,
                    onTap: _droughtLoading ? null : () => _loadDroughtInline(fetchFresh: true),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final s in const [
                      ('heat', '最热'),
                      ('recent', '最新'),
                      ('hunger', '高饥渴'),
                      ('salvation_7d', '7日飙升'),
                    ])
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: GestureDetector(
                          onTap: () {
                            if (_droughtSortBy == s.$1) return;
                            setState(() => _droughtSortBy = s.$1);
                            _loadDroughtInline(fetchFresh: false);
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              color: _droughtSortBy == s.$1 ? AppTheme.fanqieOrange.withAlpha(22) : canvas,
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: _droughtSortBy == s.$1 ? AppTheme.fanqieOrange : border,
                                width: 0.7,
                              ),
                            ),
                            child: Text(
                              s.$2,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: _droughtSortBy == s.$1 ? FontWeight.w700 : FontWeight.w500,
                                color: _droughtSortBy == s.$1 ? AppTheme.fanqieOrange : muted,
                              ),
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
        Expanded(
          child: _droughtLoading && _intelDroughtTopics.isEmpty
              ? const Center(child: CircularProgressIndicator(strokeWidth: 2.2))
              : _intelDroughtTopics.isEmpty
                  ? Center(
                      child: EditorialEmptyState(
                        icon: Icons.local_fire_department_outlined,
                        title: '暂无书荒求书数据',
                        message: '点击右上角「立即采集」抓取番茄书荒广场最新高饥渴读者求书贴。',
                        action: EditorialPillButton(
                          label: '立即采集书荒',
                          icon: Icons.refresh_rounded,
                          primary: true,
                          accentColor: AppTheme.fanqieOrange,
                          onTap: () => _loadDroughtInline(fetchFresh: true),
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
                      itemCount: _intelDroughtTopics.length,
                      itemBuilder: (_, i) {
                        final t = _intelDroughtTopics[i];
                        final title = (t['title'] ?? '').toString().trim();
                        final desc = (t['description'] ?? '').toString().trim();
                        final trendLbl = (t['trend_label'] ?? '').toString().trim();
                        final trendStage = (t['trend_stage'] ?? 'steady').toString();
                        final gender = (t['topic_gender'] ?? '').toString().trim();
                        final savePerPost = (t['save_per_post'] as num?)?.toDouble() ?? 0.0;
                        final isTop3 = i < 3;
                        return EditorialCard(
                          margin: const EdgeInsets.only(bottom: 9),
                          padding: const EdgeInsets.all(12),
                          radius: 10,
                          onTap: () => _showDroughtTopicDetailPage(t),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Container(
                                    width: 20,
                                    height: 20,
                                    margin: const EdgeInsets.only(top: 1, right: 7),
                                    decoration: BoxDecoration(
                                      color: isTop3 ? AppTheme.fanqieOrange : canvas,
                                      borderRadius: BorderRadius.circular(5),
                                      border: isTop3 ? null : Border.all(color: border, width: 0.7),
                                    ),
                                    alignment: Alignment.center,
                                    child: Text(
                                      '${i + 1}',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                        color: isTop3 ? Colors.white : muted,
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: Text(
                                      title,
                                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink, height: 1.35),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Icon(Icons.chevron_right_rounded, size: 17, color: muted),
                                ],
                              ),
                              if (desc.isNotEmpty) ...[
                                const SizedBox(height: 5),
                                Text(
                                  desc,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 12, color: AppTheme.secondaryInkOf(context), height: 1.45),
                                ),
                              ],
                              const SizedBox(height: 7),
                              Wrap(
                                spacing: 5,
                                runSpacing: 4,
                                children: [
                                  if (trendLbl.isNotEmpty)
                                    EditorialBadge(
                                      label: trendLbl,
                                      color: trendStage == 'exploding'
                                          ? AppTheme.dangerRose
                                          : trendStage == 'rising'
                                              ? AppTheme.fanqieOrange
                                              : AppTheme.emeraldAccent,
                                    ),
                                  if (gender.isNotEmpty) EditorialBadge(label: gender),
                                  if (savePerPost >= 50)
                                    EditorialBadge(label: '饥渴 ${savePerPost.toStringAsFixed(0)}人/帖', color: AppTheme.fanqieOrange),
                                ],
                              ),
                              const SizedBox(height: 7),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '拯救 ${t['saved_count_text'] ?? t['saved_count'] ?? 0} · 帖子 ${t['post_count_text'] ?? t['post_count'] ?? 0} · 刷出 ${t['seen_count'] ?? 1} 次',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: AppTheme.fanqieOrange),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  EditorialPillButton(
                                    label: '搜同类',
                                    icon: Icons.search_rounded,
                                    onTap: () {
                                      final cleanKw = title
                                          .replaceAll(RegExp(r'[！!？?，,。.：:【】\[\]()（）]'), ' ')
                                          .trim();
                                      _keywordBoardCtrl.text = cleanKw.length > 10 ? cleanKw.substring(0, 10) : cleanKw;
                                      setState(() {
                                        _phoneRankChannel = 'search';
                                        _showKeywordBoardBar = true;
                                        _keywordSearchPlatform = 'fanqie';
                                      });
                                      _searchKeywordBoard();
                                    },
                                  ),
                                ],
                              ),
                            ],
                          ),
                        );
                      },
                    ),
        ),
      ],
    );
  }

  Future<void> _loadMarketIntel({bool forceRefresh = false}) async {
    if (_intelLoading) return;
    setState(() => _intelLoading = true);
    try {
      final svc = MobileIntelLogService.instance;
      if (forceRefresh) {
        await svc.runCoreRankAutoScan();
      }
      final results = await Future.wait([
        svc.computeMarketIntelligence(platform: 'all', limit: 20),
        svc.generateDailyBriefing(useLlm: false, forceRefresh: forceRefresh),
        svc.listDroughtTopics(sortBy: 'heat', limit: 40),
        svc.extractPoisonRules(),
      ]);
      if (!mounted) return;
      final droughtMap = results[2] as Map<String, dynamic>;
      setState(() {
        _intelOverview = results[0] as Map<String, dynamic>;
        _intelBriefing = results[1] as Map<String, dynamic>;
        _intelDroughtTopics = ((droughtMap['topics'] as List?) ?? const []).cast<Map<String, dynamic>>();
        _intelPoisonRules = (results[3] as List).cast<Map<String, dynamic>>();
      });
    } catch (e) {
      _showSnack('加载市场情报失败: $e');
    } finally {
      if (mounted) setState(() => _intelLoading = false);
    }
  }

  Widget _buildMarketIntelView() {
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final accent = AppTheme.accentOf(context);

    final summary = (_intelOverview?['summary'] as Map?) ?? const {};
    final blueOceans = ((_intelOverview?['blue_ocean_opportunities'] as List?) ?? const []).cast<Map<String, dynamic>>();
    final hotTropes = ((_intelOverview?['hot_tropes'] as List?) ?? const []).cast<Map<String, dynamic>>();

    return Container(
      color: canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
            decoration: BoxDecoration(
              color: surface,
              border: Border(bottom: BorderSide(color: border, width: 0.7)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final item in const [
                          ('briefing', '主编晨报'),
                          ('blue_ocean', '蓝海机会'),
                          ('poison', '毒点红线'),
                          ('drought', '书荒广场'),
                        ])
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: GestureDetector(
                              onTap: () => setState(() => _intelSubTab = item.$1),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                                decoration: BoxDecoration(
                                  color: _intelSubTab == item.$1 ? AppTheme.accentSoftOf(context) : canvas,
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(
                                    color: _intelSubTab == item.$1 ? accent : border,
                                    width: _intelSubTab == item.$1 ? 1.0 : 0.7,
                                  ),
                                ),
                                child: Text(
                                  item.$2,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: _intelSubTab == item.$1 ? FontWeight.w700 : FontWeight.w500,
                                    color: _intelSubTab == item.$1 ? accent : ink,
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Tooltip(
                  message: '巡检刷新全部情报',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: _intelLoading ? null : () => _loadMarketIntel(forceRefresh: true),
                    child: Container(
                      height: 30,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      decoration: BoxDecoration(
                        color: canvas,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: border, width: 0.7),
                      ),
                      alignment: Alignment.center,
                      child: _intelLoading
                          ? SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(strokeWidth: 2, color: accent),
                            )
                          : Icon(Icons.refresh_rounded, size: 16, color: accent),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: _intelLoading && _intelOverview == null
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2.2))
                : ListView(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
                    children: [
                      if (_intelSubTab == 'briefing') ...[
                        Row(
                          children: [
                            for (final stat in [
                              ('追踪榜', '${summary['tracked_boards'] ?? 0}'),
                              ('样本书', '${summary['unique_books'] ?? 0}'),
                              ('蓝海点', '${summary['blue_ocean_count'] ?? 0}'),
                              ('书荒贴', '${summary['drought_topics_count'] ?? 0}'),
                            ])
                              Expanded(
                                child: EditorialCard(
                                  margin: const EdgeInsets.symmetric(horizontal: 3),
                                  padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 6),
                                  radius: 9,
                                  child: Column(
                                    children: [
                                      Text(stat.$2, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: accent)),
                                      const SizedBox(height: 2),
                                      Text(stat.$1, style: TextStyle(fontSize: 10.5, color: muted)),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        EditorialCard(
                          padding: const EdgeInsets.all(13),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  Icon(Icons.newspaper_rounded, size: 16, color: accent),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      (_intelBriefing?['title'] ?? '今日主编晨报').toString(),
                                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: ink),
                                    ),
                                  ),
                                  TextButton.icon(
                                    onPressed: () {
                                      final md = (_intelBriefing?['report_md'] ?? '').toString();
                                      if (md.isEmpty) return;
                                      Clipboard.setData(ClipboardData(text: md));
                                      _showSnack('已复制主编晨报');
                                    },
                                    icon: Icon(Icons.copy, size: 14, color: muted),
                                    label: Text('复制', style: TextStyle(fontSize: 11.5, color: muted)),
                                  ),
                                ],
                              ),
                              Divider(height: 12, color: border),
                              EditorialMarkdownView(
                                data: (_intelBriefing?['report_md'] ?? '暂无晨报数据，点击右上角刷新按钮一键抓取核心榜单并生成今日晨报。').toString(),
                                fontSize: 13,
                              ),
                            ],
                          ),
                        ),
                      ] else if (_intelSubTab == 'blue_ocean') ...[
                        if (hotTropes.isNotEmpty) ...[
                          EditorialCard(
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('高频热梗分布', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: ink)),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: hotTropes.take(12).map((t) {
                                    return EditorialBadge(
                                      label: '${t['trope'] ?? ''} (${t['count'] ?? 0})',
                                      color: accent,
                                    );
                                  }).toList(),
                                ),
                              ],
                            ),
                          ),
                        ],
                        if (blueOceans.isEmpty)
                          EditorialEmptyState(
                            icon: Icons.explore_outlined,
                            title: '暂无蓝海机会信号',
                            message: '请先在「榜单」或点击「巡检刷新」采集多份榜单及书荒广场数据。',
                          )
                        else
                          for (final op in blueOceans.take(15))
                            EditorialCard(
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.all(12),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          (op['topic_title'] ?? op['title'] ?? op['keyword'] ?? '蓝海赛道').toString(),
                                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink),
                                        ),
                                      ),
                                      EditorialBadge(
                                        label: op['signal'] == 'blue_ocean' ? '高饥渴蓝海' : '热点赛道',
                                        color: AppTheme.emeraldAccent,
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 5),
                                  Text(
                                    '需求热度 ${op['demand_score'] ?? op['heat_score'] ?? '-'} · 竞品供给 ${op['supply_count'] ?? 0} 本',
                                    style: TextStyle(fontSize: 11.5, color: muted),
                                  ),
                                ],
                              ),
                            ),
                      ] else if (_intelSubTab == 'poison') ...[
                        if (_intelPoisonRules.isEmpty)
                          const EditorialEmptyState(
                            icon: Icons.shield_outlined,
                            title: '暂无提炼毒点规则',
                            message: '采集书荒广场数据后将自动汇总高频读者避坑红线。',
                          )
                        else
                          for (final r in _intelPoisonRules)
                            EditorialCard(
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.all(12),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          (r['label'] ?? '').toString(),
                                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink),
                                        ),
                                      ),
                                      EditorialBadge(
                                        label: '命中 ${r['matched_count'] ?? 0} 帖',
                                        color: AppTheme.dangerRose,
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 5),
                                  Text(
                                    (r['rule'] ?? '').toString(),
                                    style: TextStyle(fontSize: 12, height: 1.5, color: AppTheme.secondaryInkOf(context)),
                                  ),
                                ],
                              ),
                            ),
                      ] else ...[
                        Row(
                          children: [
                            Text('书荒求书热度榜 (${_intelDroughtTopics.length})', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: ink)),
                            const Spacer(),
                            EditorialPillButton(
                              label: '立即采集书荒',
                              icon: Icons.local_fire_department_rounded,
                              primary: true,
                              accentColor: AppTheme.fanqieOrange,
                              onTap: _intelLoading
                                  ? null
                                  : () async {
                                      setState(() => _intelLoading = true);
                                      try {
                                        await MobileIntelLogService.instance.fetchAndRecordDroughtSquare();
                                        final res = await MobileIntelLogService.instance.listDroughtTopics(sortBy: 'heat', limit: 40);
                                        if (mounted) {
                                          setState(() {
                                            _intelDroughtTopics = ((res['topics'] as List?) ?? const []).cast<Map<String, dynamic>>();
                                          });
                                        }
                                        _showSnack('书荒广场数据已刷新');
                                      } catch (e) {
                                        _showSnack('采集失败: $e');
                                      } finally {
                                        if (mounted) setState(() => _intelLoading = false);
                                      }
                                    },
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        if (_intelDroughtTopics.isEmpty)
                          const EditorialEmptyState(
                            icon: Icons.local_fire_department_outlined,
                            title: '暂无书荒广场记录',
                            message: '点击右上角「立即采集书荒」获取最新读者求书风向。',
                          )
                        else
                          for (int i = 0; i < _intelDroughtTopics.length; i++)
                            Builder(
                              builder: (_) {
                                final t = _intelDroughtTopics[i];
                                final desc = (t['description'] ?? '').toString().trim();
                                return EditorialCard(
                                  margin: const EdgeInsets.only(bottom: 8),
                                  padding: const EdgeInsets.all(11),
                                  onTap: () => _showDroughtTopicDetailPage(t),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              '${i + 1}. ${t['title'] ?? ''}',
                                              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink),
                                            ),
                                          ),
                                          Icon(Icons.chevron_right_rounded, size: 17, color: muted),
                                        ],
                                      ),
                                      if (desc.isNotEmpty) ...[
                                        const SizedBox(height: 4),
                                        Text(
                                          desc,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 11.5, color: muted, height: 1.45),
                                        ),
                                      ],
                                      const SizedBox(height: 6),
                                      Text(
                                        '拯救 ${t['saved_count_text'] ?? t['saved_count'] ?? 0} · 帖子 ${t['post_count_text'] ?? t['post_count'] ?? 0} · 刷出 ${t['seen_count'] ?? 1} 次',
                                        style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: AppTheme.fanqieOrange),
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildFusionView() {
    final chipBorder = AppTheme.borderOf(context);
    final chipInk = AppTheme.inkOf(context);
    final chipCard = AppTheme.cardOf(context);
    final chipCanvas = AppTheme.canvasOf(context);
    final muted = AppTheme.mutedOf(context);
    final hasAnySources = _bookReports.isNotEmpty || _books.isNotEmpty;

    return Container(
      color: chipCanvas,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 960),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                EditorialCard(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(13),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('多本融合选题工坊（七分八股三分创新）', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: chipInk)),
                      const SizedBox(height: 4),
                      Text(
                        '勾选 2–5 本已拆书报告或本地参考书，调用 T1 架构模型生成 3 套差异化新书方案。',
                        style: TextStyle(fontSize: 12, color: muted, height: 1.45),
                      ),
                    ],
                  ),
                ),
                if (!hasAnySources)
                  EditorialCard(
                    padding: const EdgeInsets.all(18),
                    child: Text(
                      '暂无可融合作品。请点击右上角菜单「拉取云端拆书」同步拆书报告，或在「榜单」拆书 / 「书库」导入本地小说。',
                      style: TextStyle(color: muted, fontSize: 12.5, height: 1.55),
                    ),
                  )
              else ...[
                if (_bookReports.isNotEmpty) ...[
                  Text('拆书报告库 (${_bookReports.length}) — 直接勾选即可融书', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: chipInk)),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: _bookReports.where((r) => r.id != null).map((rec) {
                      final checked = _fusionReportIds.contains(rec.id);
                      final platLbl = rec.platform == 'qidian'
                          ? '起点'
                          : rec.platform == 'fanqie'
                              ? '番茄'
                              : '拆书';
                      return Material(
                        color: checked ? chipCard : chipCanvas,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                          side: BorderSide(color: checked ? chipInk : chipBorder),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: () {
                            setState(() {
                              if (!checked && _totalFusionSelected < 5) {
                                _fusionReportIds.add(rec.id!);
                              } else if (checked) {
                                _fusionReportIds.remove(rec.id!);
                              }
                            });
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  checked ? Icons.check_box : Icons.check_box_outline_blank,
                                  size: 16,
                                  color: checked ? chipInk : muted,
                                ),
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                  decoration: BoxDecoration(
                                    color: chipCard,
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(color: chipBorder),
                                  ),
                                  child: Text(platLbl, style: TextStyle(fontSize: 9.5, color: muted)),
                                ),
                                const SizedBox(width: 5),
                                Flexible(
                                  child: InkWell(
                                    onTap: () => _showReportDetailModal(rec),
                                    borderRadius: BorderRadius.circular(4),
                                    child: Text(
                                      '《${rec.title}》',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: checked ? FontWeight.w600 : FontWeight.normal,
                                        color: chipInk,
                                        decoration: TextDecoration.underline,
                                        decorationColor: chipBorder,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ],
                if (_books.isNotEmpty) ...[
                  if (_bookReports.isNotEmpty) const SizedBox(height: 14),
                  Text('本地参考书库 (${_books.length})', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: chipInk)),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: _books.where((b) => b.id != null).map((b) {
                      final checked = _fusionIds.contains(b.id);
                      return Material(
                        color: checked ? chipCard : chipCanvas,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                          side: BorderSide(color: checked ? chipInk : chipBorder),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: () {
                            setState(() {
                              if (!checked && _totalFusionSelected < 5) {
                                _fusionIds.add(b.id!);
                              } else if (checked) {
                                _fusionIds.remove(b.id!);
                              }
                            });
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  checked ? Icons.check_box : Icons.check_box_outline_blank,
                                  size: 16,
                                  color: checked ? chipInk : muted,
                                ),
                                const SizedBox(width: 6),
                                Flexible(
                                  child: InkWell(
                                    onTap: () => _showRagBookDetailModal(b),
                                    borderRadius: BorderRadius.circular(4),
                                    child: Text(
                                      '《${b.title}》',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: checked ? FontWeight.w600 : FontWeight.normal,
                                        color: chipInk,
                                        decoration: TextDecoration.underline,
                                        decorationColor: chipBorder,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ],
              const SizedBox(height: 12),
              TextField(
                controller: _fusionFocusCtrl,
                decoration: const InputDecoration(hintText: '可选融合偏好（如：苟道升级 + 民俗诡异）'),
              ),
              const SizedBox(height: 12),
              if (MediaQuery.of(context).size.width >= kPadBreakpoint)
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.icon(
                    onPressed: _fusing ? null : _runFusion,
                    icon: _fusing
                        ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.auto_awesome, size: 16),
                    label: Text(_fusing ? '正在融合选题...' : '生成 3 套融合方案 ($_totalFusionSelected/5)'),
                  ),
                )
              else
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _fusing ? null : _runFusion,
                    style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 13)),
                    icon: _fusing
                        ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.auto_awesome, size: 16),
                    label: Text(_fusing ? '正在融合选题...' : '生成 3 套融合方案 ($_totalFusionSelected/5)', style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                  ),
                ),
              if (_fusionError.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(_fusionError, style: const TextStyle(color: Color(0xFFF43F5E), fontSize: 12)),
                ),
              const SizedBox(height: 14),
              ..._proposals.map(
                (p) => EditorialCard(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(13),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '《${p.title}》 · ${p.genre}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: AppTheme.inkOf(context)),
                            ),
                          ),
                          const SizedBox(width: 8),
                          EditorialPillButton(
                            label: '一键立项',
                            primary: true,
                            onTap: () async {
                              final now = DateTime.now().toIso8601String().substring(0, 19);
                              final created = await _db.createProject(
                                NovelProject(
                                  title: p.title,
                                  genre: p.genre,
                                  logline: '${p.logline}\n\n【金手指】${p.goldfinger}\n【核心冲突】${p.conflict}\n【融合拆解】${p.fusionNotes}',
                                  createdAt: now,
                                  updatedAt: now,
                                ),
                              );
                              if (created.id != null) widget.onProjectCreated(created.id!);
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(p.logline, style: TextStyle(fontSize: 12.5, height: 1.55, color: AppTheme.inkOf(context))),
                      const SizedBox(height: 7),
                      Text('金手指：${p.goldfinger}', style: TextStyle(fontSize: 12, height: 1.45, color: AppTheme.secondaryInkOf(context))),
                      const SizedBox(height: 3),
                      Text('融合拆解：${p.fusionNotes}', style: TextStyle(fontSize: 12, height: 1.45, color: muted)),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }

  Widget _buildBookReportView() {
    final b = _selectedBook;
    final muted = AppTheme.mutedOf(context);
    final ink = AppTheme.inkOf(context);
    final border = AppTheme.borderOf(context);
    final cardBg = AppTheme.cardOf(context);
    final canvas = AppTheme.canvasOf(context);
    Map<String, dynamic>? localMacroReport;
    if (b != null && b.bookReport.isNotEmpty) {
      try {
        localMacroReport = jsonDecode(b.bookReport) as Map<String, dynamic>;
      } catch (_) {}
    }

    if (_bookReports.isEmpty && b == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            '暂无拆书报告。\n可在「榜单扫榜」直接 AI 拆书，或点击上方「拉取云端拆书」同步电脑端拆书报告。',
            textAlign: TextAlign.center,
            style: TextStyle(color: muted, fontSize: 12.5, height: 1.6),
          ),
        ),
      );
    }

    final q = _reportSearchCtrl.text.trim().toLowerCase();
    final filteredReports = _bookReports.where((rec) {
      if (_reportPlatformFilter != 'all' && rec.platform != _reportPlatformFilter) return false;
      if (q.isNotEmpty) {
        final hay = '${rec.title} ${rec.author} ${rec.category} ${rec.tags.join(' ')}'.toLowerCase();
        if (!hay.contains(q)) return false;
      }
      return true;
    }).toList();

    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    if (!isWide) {
      final surface = AppTheme.surfaceOf(context);
      return Container(
        color: canvas,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              decoration: BoxDecoration(
                color: surface,
                border: Border(bottom: BorderSide(color: border, width: 0.7)),
              ),
              child: Row(
                children: [
                  for (final entry in const [('all', '全部'), ('qidian', '起点'), ('fanqie', '番茄')])
                    GestureDetector(
                      onTap: () => setState(() => _reportPlatformFilter = entry.$1),
                      child: Padding(
                        padding: const EdgeInsets.only(right: 11, top: 4, bottom: 4),
                        child: Text(
                          entry.$2,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: _reportPlatformFilter == entry.$1 ? FontWeight.w700 : FontWeight.w500,
                            color: _reportPlatformFilter == entry.$1 ? ink : muted,
                          ),
                        ),
                      ),
                    ),
                  Expanded(
                    child: Container(
                      height: 32,
                      decoration: BoxDecoration(
                        color: canvas,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: border, width: 0.7),
                      ),
                      child: TextField(
                        controller: _reportSearchCtrl,
                        onChanged: (_) => setState(() {}),
                        style: TextStyle(fontSize: 12, color: ink),
                        decoration: InputDecoration(
                          hintText: '搜索报告…',
                          hintStyle: TextStyle(fontSize: 11.5, color: muted),
                          prefixIcon: Icon(Icons.search, size: 15, color: muted),
                          suffixIcon: q.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(Icons.clear, size: 13),
                                  padding: EdgeInsets.zero,
                                  onPressed: () {
                                    _reportSearchCtrl.clear();
                                    setState(() {});
                                  },
                                )
                              : null,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          filled: false,
                          contentPadding: const EdgeInsets.symmetric(vertical: 6),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: filteredReports.isEmpty
                  ? const Center(
                      child: EditorialEmptyState(
                        icon: Icons.description_outlined,
                        title: '暂无匹配拆书报告',
                        message: '可在「榜单」点击任意书籍直接 AI 拆书，或在右上角菜单拉取云端拆书。',
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
                      itemCount: filteredReports.length,
                      itemBuilder: (ctx, i) {
                        final rec = filteredReports[i];
                        Map<String, dynamic>? parsed;
                        if (rec.reportJson.isNotEmpty) {
                          try {
                            final dec = jsonDecode(rec.reportJson);
                            if (dec is Map) parsed = Map<String, dynamic>.from(dec);
                          } catch (_) {}
                        }
                        final platLabel = rec.platform == 'qidian'
                            ? '起点'
                            : rec.platform == 'fanqie'
                                ? '番茄'
                                : '自定义';
                        final platColor = rec.platform == 'qidian'
                            ? AppTheme.qidianCrimson
                            : rec.platform == 'fanqie'
                                ? AppTheme.fanqieOrange
                                : muted;
                        final verdict = (parsed?['summary_verdict'] ?? '').toString().trim();
                        final inFusion = rec.id != null && _fusionReportIds.contains(rec.id);

                        return EditorialCard(
                          margin: const EdgeInsets.only(bottom: 9),
                          padding: const EdgeInsets.all(11),
                          radius: 10,
                          onTap: () => parsed != null ? _showFullReportModal(rec) : _showReportDetailModal(rec),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                width: 48,
                                height: 66,
                                decoration: BoxDecoration(
                                  color: canvas,
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(color: border, width: 0.7),
                                ),
                                clipBehavior: Clip.antiAlias,
                                alignment: Alignment.center,
                                child: rec.coverUrl.isNotEmpty
                                    ? Image.network(
                                        rec.coverUrl,
                                        fit: BoxFit.cover,
                                        width: 48,
                                        height: 66,
                                        errorBuilder: (_, __, ___) => Text(platLabel, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: platColor)),
                                      )
                                    : Text(platLabel, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: platColor)),
                              ),
                              const SizedBox(width: 11),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            '《${rec.title}》',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: ink),
                                          ),
                                        ),
                                        PopupMenuButton<String>(
                                          padding: EdgeInsets.zero,
                                          onSelected: (v) async {
                                            if (v == 'detail') {
                                              _showReportDetailModal(rec);
                                            } else if (v == 'delete' && rec.id != null) {
                                              await _db.deleteBookReport(rec.id!);
                                              await _loadBooks();
                                            }
                                          },
                                          itemBuilder: (_) => const [
                                            PopupMenuItem(value: 'detail', child: Text('书籍详情与书评', style: TextStyle(fontSize: 13))),
                                            PopupMenuDivider(),
                                            PopupMenuItem(value: 'delete', child: Text('删除报告', style: TextStyle(fontSize: 13, color: AppTheme.dangerRose))),
                                          ],
                                          child: SizedBox(
                                            width: 26,
                                            height: 26,
                                            child: Icon(Icons.more_horiz, size: 17, color: muted),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      [
                                        '$platLabel·前${rec.chaptersAnalyzed}章',
                                        if (rec.author.isNotEmpty) rec.author,
                                        if (rec.category.isNotEmpty) rec.category,
                                      ].join(' · '),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 11, color: muted),
                                    ),
                                    if (verdict.isNotEmpty) ...[
                                      const SizedBox(height: 5),
                                      Text(
                                        verdict,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 12, height: 1.45, color: AppTheme.secondaryInkOf(ctx)),
                                      ),
                                    ],
                                    const SizedBox(height: 7),
                                    Row(
                                      children: [
                                        EditorialPillButton(
                                          label: '完整报告',
                                          primary: true,
                                          onTap: parsed == null ? null : () => _showFullReportModal(rec),
                                        ),
                                        const SizedBox(width: 6),
                                        if (rec.id != null)
                                          EditorialPillButton(
                                            label: inFusion ? '已在融书' : '加入融书',
                                            onTap: () {
                                              setState(() {
                                                if (!inFusion && _totalFusionSelected < 5) {
                                                  _fusionReportIds.add(rec.id!);
                                                }
                                                _subTab = 1;
                                              });
                                            },
                                          ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      );
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.all(14),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1080),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_bookReports.isNotEmpty) ...[
                if (MediaQuery.of(context).size.width >= kPadBreakpoint)
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Wrap(
                        spacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            '拆书报告库 (${filteredReports.length}/${_bookReports.length})',
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: ink),
                          ),
                          const SizedBox(width: 4),
                          for (final entry in const [
                            ('all', '全部'),
                            ('qidian', '起点'),
                            ('fanqie', '番茄'),
                          ])
                            ChoiceChip(
                              label: Text(entry.$2, style: const TextStyle(fontSize: 11)),
                              visualDensity: VisualDensity.compact,
                              selected: _reportPlatformFilter == entry.$1,
                              onSelected: (_) => setState(() => _reportPlatformFilter = entry.$1),
                            ),
                        ],
                      ),
                      SizedBox(
                        width: 240,
                        height: 36,
                        child: TextField(
                          controller: _reportSearchCtrl,
                          onChanged: (_) => setState(() {}),
                          style: const TextStyle(fontSize: 12),
                          decoration: InputDecoration(
                            hintText: '搜索书名 / 作者 / 分类...',
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                            prefixIcon: const Icon(Icons.search, size: 16),
                            suffixIcon: q.isNotEmpty
                                ? IconButton(
                                    icon: const Icon(Icons.clear, size: 14),
                                    onPressed: () {
                                      _reportSearchCtrl.clear();
                                      setState(() {});
                                    },
                                  )
                                : null,
                          ),
                        ),
                      ),
                    ],
                  )
                else
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      EditorialSectionHeader(
                        title: '拆书报告库',
                        badge: '${filteredReports.length}/${_bookReports.length}',
                      ),
                      EditorialSegmentedControl<String>(
                        items: const [('all', '全部平台'), ('qidian', '起点'), ('fanqie', '番茄')],
                        selected: _reportPlatformFilter,
                        onChanged: (v) => setState(() => _reportPlatformFilter = v),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _reportSearchCtrl,
                        onChanged: (_) => setState(() {}),
                        style: const TextStyle(fontSize: 12.5),
                        decoration: InputDecoration(
                          hintText: '搜索书名 / 作者 / 分类...',
                          isDense: true,
                          prefixIcon: const Icon(Icons.search, size: 16),
                          suffixIcon: q.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(Icons.clear, size: 14),
                                  onPressed: () {
                                    _reportSearchCtrl.clear();
                                    setState(() {});
                                  },
                                )
                              : null,
                        ),
                      ),
                    ],
                  ),
                const SizedBox(height: 12),
                if (filteredReports.isEmpty)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Text('当前筛选条件下暂无匹配的拆书报告。', style: TextStyle(color: muted, fontSize: 12)),
                    ),
                  )
                else
                  LayoutBuilder(
                    builder: (ctx, cons) {
                      final cols = cons.maxWidth >= 760 ? 2 : 1;
                      const spacing = 10.0;
                      final cardW = cols == 1 ? cons.maxWidth : (cons.maxWidth - spacing) / 2;
                      return Wrap(
                        spacing: spacing,
                        runSpacing: spacing,
                        children: filteredReports.map((rec) {
                          Map<String, dynamic>? parsed;
                          if (rec.reportJson.isNotEmpty) {
                            try {
                              final dec = jsonDecode(rec.reportJson);
                              if (dec is Map) parsed = Map<String, dynamic>.from(dec);
                            } catch (_) {}
                          }
                          final platLabel = rec.platform == 'qidian'
                              ? '起点'
                              : rec.platform == 'fanqie'
                                  ? '番茄'
                                  : '自定义';
                          final platColor = rec.platform == 'qidian'
                              ? const Color(0xFFBF2C24)
                              : rec.platform == 'fanqie'
                                  ? const Color(0xFFFA6725)
                                  : muted;
                          final verdict = (parsed?['summary_verdict'] ?? '').toString().trim();
                          final recUrl = rec.resolvedBookUrl;
                          final inFusion = rec.id != null && _fusionReportIds.contains(rec.id);

                          return SizedBox(
                            width: cardW,
                            child: Card(
                              margin: EdgeInsets.zero,
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Container(
                                          width: 48,
                                          height: 64,
                                          decoration: BoxDecoration(
                                            color: canvas,
                                            borderRadius: BorderRadius.circular(6),
                                            border: Border.all(color: border),
                                          ),
                                          clipBehavior: Clip.antiAlias,
                                          alignment: Alignment.center,
                                          child: rec.coverUrl.isNotEmpty
                                              ? Image.network(
                                                  rec.coverUrl,
                                                  fit: BoxFit.cover,
                                                  width: 48,
                                                  height: 64,
                                                  errorBuilder: (_, __, ___) => Text(
                                                    platLabel,
                                                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: platColor),
                                                  ),
                                                )
                                              : Text(
                                                  platLabel,
                                                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: platColor),
                                                ),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Flexible(
                                                    child: InkWell(
                                                      onTap: () => _showReportDetailModal(rec),
                                                      borderRadius: BorderRadius.circular(4),
                                                      child: Text(
                                                        '《${rec.title}》',
                                                        maxLines: 1,
                                                        overflow: TextOverflow.ellipsis,
                                                        style: TextStyle(
                                                          fontSize: 14,
                                                          fontWeight: FontWeight.bold,
                                                          color: ink,
                                                          decoration: TextDecoration.underline,
                                                          decorationColor: border,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                  if (recUrl.isNotEmpty) ...[
                                                    const SizedBox(width: 4),
                                                    InkWell(
                                                      onTap: () => _openExternalUrl(recUrl),
                                                      borderRadius: BorderRadius.circular(6),
                                                      child: Padding(
                                                        padding: const EdgeInsets.all(2),
                                                        child: Icon(Icons.open_in_new, size: 13.5, color: muted),
                                                      ),
                                                    ),
                                                  ],
                                                ],
                                              ),
                                              const SizedBox(height: 4),
                                              Wrap(
                                                spacing: 5,
                                                runSpacing: 4,
                                                crossAxisAlignment: WrapCrossAlignment.center,
                                                children: [
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                                    decoration: BoxDecoration(
                                                      color: platColor.withAlpha(24),
                                                      borderRadius: BorderRadius.circular(4),
                                                    ),
                                                    child: Text(
                                                      '$platLabel · 前${rec.chaptersAnalyzed}章',
                                                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: platColor),
                                                    ),
                                                  ),
                                                  if (rec.author.isNotEmpty)
                                                    Text(rec.author, style: TextStyle(fontSize: 11, color: muted)),
                                                  if (rec.category.isNotEmpty)
                                                    Text('· ${rec.category}', style: TextStyle(fontSize: 11, color: muted)),
                                                ],
                                              ),
                                              if (rec.statsText.isNotEmpty) ...[
                                                const SizedBox(height: 3),
                                                Text(
                                                  rec.statsText,
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(fontSize: 10.5, color: muted),
                                                ),
                                              ],
                                            ],
                                          ),
                                        ),
                                        IconButton(
                                          icon: Icon(Icons.delete_outline, size: 16, color: muted),
                                          padding: EdgeInsets.zero,
                                          constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                                          onPressed: rec.id == null
                                              ? null
                                              : () async {
                                                  await _db.deleteBookReport(rec.id!);
                                                  await _loadBooks();
                                                },
                                        ),
                                      ],
                                    ),
                                    if (verdict.isNotEmpty) ...[
                                      const SizedBox(height: 8),
                                      Container(
                                        width: double.infinity,
                                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                                        decoration: BoxDecoration(
                                          color: cardBg,
                                          borderRadius: BorderRadius.circular(7),
                                          border: Border.all(color: border),
                                        ),
                                        child: Text(
                                          verdict,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 11.5, height: 1.45),
                                        ),
                                      ),
                                    ],
                                    const SizedBox(height: 8),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 6,
                                      children: [
                                        FilledButton(
                                          onPressed: parsed == null ? null : () => _showFullReportModal(rec),
                                          style: FilledButton.styleFrom(
                                            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                                            minimumSize: Size.zero,
                                          ),
                                          child: const Text('完整报告', style: TextStyle(fontSize: 11.5)),
                                        ),
                                        OutlinedButton(
                                          onPressed: () => _showReportDetailModal(rec),
                                          style: OutlinedButton.styleFrom(
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                            minimumSize: Size.zero,
                                          ),
                                          child: const Text('详情', style: TextStyle(fontSize: 11.5)),
                                        ),
                                        if (rec.id != null)
                                          OutlinedButton(
                                            onPressed: () {
                                              setState(() {
                                                if (!inFusion && _totalFusionSelected < 5) {
                                                  _fusionReportIds.add(rec.id!);
                                                }
                                                _subTab = 1;
                                              });
                                            },
                                            style: OutlinedButton.styleFrom(
                                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                              minimumSize: Size.zero,
                                            ),
                                            child: Text(inFusion ? '已在融书' : '加入融书', style: const TextStyle(fontSize: 11.5)),
                                          ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        }).toList(),
                      );
                    },
                  ),
                if (b != null) const SizedBox(height: 16),
              ],
              if (b != null) ...[
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text('本地参考书 · ', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                        InkWell(
                          onTap: () => _showRagBookDetailModal(b),
                          borderRadius: BorderRadius.circular(4),
                          child: Text(
                            '《${b.title}》',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.bold,
                              color: ink,
                              decoration: TextDecoration.underline,
                              decorationColor: border,
                            ),
                          ),
                        ),
                        const Text('全书拆书报告', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                      ],
                    ),
                    FilledButton.icon(
                      onPressed: _macroLoading ? null : () => _generateMacroReport(b),
                      icon: _macroLoading
                          ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.auto_awesome, size: 16),
                      label: Text(_macroLoading ? 'T1 拆解中...' : (localMacroReport != null ? '重新生成报告' : '生成全书拆书报告')),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                if (localMacroReport == null)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        '尚未生成《${b.title}》本地全书拆书报告，点击上方按钮可一键拆解。',
                        style: TextStyle(color: muted, fontSize: 12),
                      ),
                    ),
                  )
                else ...[
                  _reportSection('一、讲了一个什么样的故事', (localMacroReport['story_overview'] ?? '').toString()),
                  _reportSection('二、反推世界观设定集与金手指', (localMacroReport['world_bible'] ?? '').toString()),
                  if (localMacroReport['character_cards'] is List) ...[
                    Text('三、核心人物卡矩阵', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: ink)),
                    const SizedBox(height: 6),
                    ...(localMacroReport['character_cards'] as List).whereType<Map>().map(
                          (ch) => Card(
                            margin: const EdgeInsets.only(bottom: 8),
                            child: Padding(
                              padding: const EdgeInsets.all(10),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('${ch['name'] ?? ''} · ${ch['role'] ?? ''}', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                                  Text('性格：${ch['personality'] ?? ''}', style: TextStyle(fontSize: 11, color: AppTheme.secondaryInkOf(context))),
                                  Text('欲望与缺陷：${ch['desire_and_flaw'] ?? ''}', style: const TextStyle(fontSize: 11)),
                                  Text('能力：${ch['ability'] ?? ''} | 弧光：${ch['arc'] ?? ''}', style: TextStyle(fontSize: 11, color: muted)),
                                ],
                              ),
                            ),
                          ),
                        ),
                    const SizedBox(height: 8),
                  ],
                  _reportSection('四、人物关系网与阵营冲突', (localMacroReport['character_relations'] ?? '').toString()),
                  _reportSection('五、黄金三章与开篇结构', (localMacroReport['golden_three_chapters'] ?? '').toString()),
                  _reportSection('六、情节推进与节奏结构', (localMacroReport['plot_and_pacing'] ?? '').toString()),
                  _reportSection('七、文风指纹与可复用技法', (localMacroReport['style_and_techniques'] ?? '').toString()),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildWindReportsView() {
    final muted = AppTheme.mutedOf(context);
    final ink = AppTheme.inkOf(context);
    final border = AppTheme.borderOf(context);
    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    if (_windReports.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: const EditorialEmptyState(
              icon: Icons.trending_up_rounded,
              title: '暂无榜单风向报告',
              message: '在「榜单扫榜」点右上角趋势图标即可实时生成，或在右上角菜单「拉取云端拆书与榜单」同步电脑端报告。',
            ),
          ),
        ),
      );
    }
    if (!isWide) {
      return Container(
        color: AppTheme.canvasOf(context),
        child: ListView.builder(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
          itemCount: _windReports.length,
          itemBuilder: (ctx, i) {
            final w = _windReports[i];
            final platColor = w.platform == 'qidian'
                ? AppTheme.qidianCrimson
                : w.platform == 'fanqie'
                    ? AppTheme.fanqieOrange
                    : muted;
            final excerpt = w.reportMd.replaceAll(RegExp(r'[#*`>\-]+'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
            return EditorialCard(
              margin: const EdgeInsets.only(bottom: 9),
              padding: const EdgeInsets.all(12),
              radius: 10,
              onTap: () => presentAdaptiveDetail(
                context: context,
                title: w.title,
                subtitle: '样本 ${w.bookCount} 本（已深拆 ${w.deconstructedCount} 本） · ${w.createdAt}',
                bodyBuilder: (pCtx, _) => Container(
                  color: AppTheme.canvasOf(pCtx),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 28),
                    child: EditorialCard(
                      padding: const EdgeInsets.all(14),
                      child: EditorialMarkdownView(
                        data: w.reportMd,
                        fontSize: 13.5,
                        lineHeight: 1.72,
                      ),
                    ),
                  ),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      EditorialBadge(
                        label: w.platform == 'qidian' ? '起点' : (w.platform == 'fanqie' ? '番茄' : '风向'),
                        color: platColor,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          w.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: ink),
                        ),
                      ),
                      IconButton(
                        icon: Icon(Icons.delete_outline, size: 17, color: muted),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                        onPressed: w.id == null
                            ? null
                            : () async {
                                await _db.deleteWindReport(w.id!);
                                await _loadBooks();
                              },
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '样本 ${w.bookCount} 本 · 深拆 ${w.deconstructedCount} 本 · ${w.createdAt.length >= 16 ? w.createdAt.substring(0, 16) : w.createdAt}',
                    style: TextStyle(fontSize: 11, color: muted),
                  ),
                  if (excerpt.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      excerpt,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, height: 1.48, color: AppTheme.secondaryInkOf(context)),
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.all(14),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ..._windReports.map((w) {
                final isOpen = w.id != null && _expandedWindReportIds.contains(w.id);
                return Card(
                  margin: const EdgeInsets.only(bottom: 10),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: InkWell(
                                onTap: w.id == null
                                    ? null
                                    : () => setState(() {
                                          if (isOpen) {
                                            _expandedWindReportIds.remove(w.id);
                                          } else {
                                            _expandedWindReportIds.add(w.id!);
                                          }
                                        }),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(w.title, style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: ink)),
                                    const SizedBox(height: 2),
                                    Text(
                                      '样本 ${w.bookCount} 本（已深拆 ${w.deconstructedCount} 本） · ${w.createdAt}',
                                      style: TextStyle(fontSize: 11, color: muted),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            IconButton(
                              icon: Icon(isOpen ? Icons.expand_less : Icons.expand_more, size: 18),
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                              onPressed: w.id == null
                                  ? null
                                  : () => setState(() {
                                        if (isOpen) {
                                          _expandedWindReportIds.remove(w.id);
                                        } else {
                                          _expandedWindReportIds.add(w.id!);
                                        }
                                      }),
                            ),
                            IconButton(
                              icon: Icon(Icons.delete_outline, size: 17, color: muted),
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                              onPressed: w.id == null
                                  ? null
                                  : () async {
                                      await _db.deleteWindReport(w.id!);
                                      await _loadBooks();
                                    },
                            ),
                          ],
                        ),
                        if (isOpen) ...[
                          const SizedBox(height: 8),
                          Divider(height: 1, color: border),
                          const SizedBox(height: 8),
                          EditorialMarkdownView(
                            data: w.reportMd,
                            fontSize: 12.5,
                            lineHeight: 1.65,
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              }),
            ],
          ),
        ),
      ),
    );
  }

  Widget _reportSection(String title, String content) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: AppTheme.inkOf(context))),
            const SizedBox(height: 6),
            Text(content, style: const TextStyle(fontSize: 12, height: 1.55)),
          ],
        ),
      ),
    );
  }
}
