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
  bool _fetchingBoard = false;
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
    _loadBooks();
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

  Future<void> _loadRankItems(MobileRankList list) async {
    if (list.id == null) return;
    final items = await _db.listRankItems(list.id!, fallbackPlatform: list.platform);
    if (mounted) {
      setState(() {
        _selectedRankList = list;
        _rankItems = items;
        _selectedRankItemKeys.clear();
      });
    }
  }

  String _rankItemKey(MobileRankItem it) => '${it.platform}:${it.bookId.isNotEmpty ? it.bookId : it.title}';

  Future<void> _selectPresetBoard(PresetRankBoard board, {bool autoFetch = true}) async {
    setState(() {
      _boardPlatformTab = board.platform;
      _expandedBoardGroupKey = board.groupKey;
      _selectedBoardId = board.id;
      _rankError = '';
    });
    final cached = _rankLists
        .where((rl) => rl.sourceUrl == board.url || rl.sourceName == board.name)
        .firstOrNull;
    if (cached != null) {
      await _loadRankItems(cached);
      return;
    }
    if (autoFetch) {
      await _scanSelectedBoard();
    }
  }

  Future<void> _scanSelectedBoard() async {
    if (_fetchingBoard) return;
    final board = RankCrawlerMobileService.presetBoards.firstWhere(
      (b) => b.id == _selectedBoardId,
      orElse: () => RankCrawlerMobileService.presetBoards.first,
    );
    setState(() {
      _fetchingBoard = true;
      _rankError = '';
    });
    try {
      final listId = await _crawler.fetchAndSaveBoard(board, _db, topN: _rankTopN);
      await _loadBooks();
      final matched = _rankLists.where((r) => r.id == listId).firstOrNull;
      if (matched != null) {
        await _loadRankItems(matched);
      }
      _showSnack('已扫榜：${board.name}（${_rankItems.length} 本）');
    } catch (e) {
      if (mounted) {
        setState(() => _rankError = e.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted) setState(() => _fetchingBoard = false);
    }
  }

  Future<void> _searchKeywordBoard({String? platformOverride}) async {
    if (_fetchingBoard) return;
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
    setState(() {
      _boardPlatformTab = pf;
      _fetchingBoard = true;
      _rankError = '';
    });
    try {
      final listId = await _crawler.fetchAndSaveBoard(board, _db, topN: _rankTopN);
      await _loadBooks();
      final matched = _rankLists.where((r) => r.id == listId).firstOrNull;
      if (matched != null) {
        await _loadRankItems(matched);
      }
      _showSnack('搜索完成：$title（${_rankItems.length} 本）');
    } catch (e) {
      if (mounted) {
        setState(() => _rankError = e.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted) setState(() => _fetchingBoard = false);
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
    final picked = await _storage.pickTextFile();
    if (picked == null || picked.content.trim().isEmpty || !mounted) return;
    final defaultTitle = picked.name.replaceAll(RegExp(r'\.(txt|md)$', caseSensitive: false), '');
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
      footerBuilder: (ctx, isDialog) => Wrap(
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
              label: const Text('阅读原文/导出', style: TextStyle(fontSize: 12)),
            ),
          if (bookUrl.isNotEmpty)
            OutlinedButton.icon(
              onPressed: () => _openExternalUrl(bookUrl),
              icon: const Icon(Icons.open_in_new, size: 14),
              label: const Text('打开原网页', style: TextStyle(fontSize: 12)),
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
        final border = AppTheme.borderOf(ctx);
        final canvas = AppTheme.canvasOf(ctx);
        final cardBg = AppTheme.cardOf(ctx);

        Widget sectionCard(String heading, List<Widget> children) => Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: canvas,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(heading, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: ink)),
                  const SizedBox(height: 6),
                  ...children,
                ],
              ),
            );

        return SingleChildScrollView(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (verdict.isNotEmpty)
                sectionCard('核心商业判断', [
                  SelectableText(verdict, style: TextStyle(fontSize: 12.5, height: 1.55, color: ink)),
                ]),
              if (pkg != null)
                sectionCard('商业包装与金手指', [
                  if ((pkg['title_formula'] ?? '').toString().isNotEmpty)
                    Text('• 书名钩子：${pkg['title_formula']}', style: const TextStyle(fontSize: 12, height: 1.5)),
                  if ((pkg['logline'] ?? '').toString().isNotEmpty)
                    Text('• 一句话卖点：${pkg['logline']}', style: const TextStyle(fontSize: 12, height: 1.5)),
                  if ((pkg['target_audience'] ?? '').toString().isNotEmpty)
                    Text('• 受众画像：${pkg['target_audience']}', style: const TextStyle(fontSize: 12, height: 1.5)),
                  if ((pkg['goldfinger_grade'] ?? '').toString().isNotEmpty)
                    Text('• 金手指评级：${pkg['goldfinger_grade']}', style: const TextStyle(fontSize: 12, height: 1.5)),
                  if ((pkg['goldfinger_loop'] ?? '').toString().isNotEmpty)
                    Text('• 变现闭环：${pkg['goldfinger_loop']}', style: const TextStyle(fontSize: 12, height: 1.5)),
                ]),
              if (g3 != null)
                sectionCard('黄金三章手术', [
                  if ((g3['ch1'] ?? '').toString().isNotEmpty)
                    Padding(padding: const EdgeInsets.only(bottom: 4), child: Text('第1章：${g3['ch1']}', style: const TextStyle(fontSize: 12, height: 1.5))),
                  if ((g3['ch2'] ?? '').toString().isNotEmpty)
                    Padding(padding: const EdgeInsets.only(bottom: 4), child: Text('第2章：${g3['ch2']}', style: const TextStyle(fontSize: 12, height: 1.5))),
                  if ((g3['ch3'] ?? '').toString().isNotEmpty)
                    Text('第3章：${g3['ch3']}', style: const TextStyle(fontSize: 12, height: 1.5)),
                ]),
              if (pacing != null)
                sectionCard('爽点节奏与期待感阶梯', [
                  if ((pacing['climax_cycle'] ?? '').toString().isNotEmpty)
                    Text('• 爽点周期：${pacing['climax_cycle']}', style: const TextStyle(fontSize: 12, height: 1.5)),
                  if ((pacing['expectation_ladder'] ?? '').toString().isNotEmpty)
                    Text('• 期待感阶梯：${pacing['expectation_ladder']}', style: const TextStyle(fontSize: 12, height: 1.5)),
                  if ((pacing['reaction_chain'] ?? '').toString().isNotEmpty)
                    Text('• 群像反应链：${pacing['reaction_chain']}', style: const TextStyle(fontSize: 12, height: 1.5)),
                ]),
              if (beats.isNotEmpty)
                sectionCard('逐章节拍 (${beats.length} 节)', [
                  ...beats.whereType<Map>().take(25).map(
                        (bt) => Container(
                          margin: const EdgeInsets.only(bottom: 6),
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(color: cardBg, borderRadius: BorderRadius.circular(7), border: Border.all(color: border)),
                          child: Text(
                            '第${bt['chapter_num'] ?? ''}章 [${bt['role'] ?? ''}]\n冲突：${bt['conflict'] ?? ''}\n爽点：${bt['payoff'] ?? ''}  |  钩子：${bt['hook'] ?? ''}',
                            style: const TextStyle(fontSize: 11.5, height: 1.45),
                          ),
                        ),
                      ),
                ]),
              if (dnaRules.isNotEmpty)
                sectionCard('文风 DNA 硬规', [
                  ...dnaRules.map((r) => Text('• $r', style: const TextStyle(fontSize: 12, height: 1.5))),
                ]),
              if (formulas.isNotEmpty)
                sectionCard('可复用仿写公式与避坑', [
                  ...formulas.map((f) => Text('• $f', style: const TextStyle(fontSize: 12, height: 1.5))),
                ]),
              if (feedbackAudit != null &&
                  ((feedbackAudit['sentiment_summary'] ?? '').toString().trim().isNotEmpty ||
                      auditHighlights.isNotEmpty ||
                      auditPoisons.isNotEmpty))
                sectionCard('读者实测口碑与毒点复盘', [
                  if ((feedbackAudit['sentiment_summary'] ?? '').toString().trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text((feedbackAudit['sentiment_summary'] ?? '').toString().trim(), style: const TextStyle(fontSize: 12, height: 1.5)),
                    ),
                  if (auditHighlights.isNotEmpty) ...[
                    const Text('▸ 读者实测高光', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF10B981))),
                    const SizedBox(height: 3),
                    ...auditHighlights.whereType<Map>().take(6).map(
                          (hl) => Padding(
                            padding: const EdgeInsets.only(bottom: 3),
                            child: Text(
                              '• ${hl['chapter_num'] != null ? '第${hl['chapter_num']}章 ' : ''}${hl['excerpt_hint'] ?? ''}：${hl['why_it_works'] ?? ''}',
                              style: const TextStyle(fontSize: 11.5, height: 1.45),
                            ),
                          ),
                        ),
                    const SizedBox(height: 6),
                  ],
                  if (auditPoisons.isNotEmpty) ...[
                    const Text('▸ 读者吐槽毒点与避坑', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFFF43F5E))),
                    const SizedBox(height: 3),
                    ...auditPoisons.whereType<Map>().take(6).map(
                          (pp) => Padding(
                            padding: const EdgeInsets.only(bottom: 3),
                            child: Text(
                              '• ${(pp['location'] ?? '').toString().isNotEmpty ? '[${pp['location']}] ' : ''}${pp['issue'] ?? ''}${(pp['avoidance_rule'] ?? '').toString().isNotEmpty ? ' → 避坑：${pp['avoidance_rule']}' : ''}',
                              style: const TextStyle(fontSize: 11.5, height: 1.45),
                            ),
                          ),
                        ),
                  ],
                ]),
            ],
          ),
        );
      },
      footerBuilder: (ctx, isDialog) => Wrap(
        spacing: 8,
        runSpacing: 6,
        alignment: WrapAlignment.end,
        children: [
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
              label: const Text('阅读原文/导出', style: TextStyle(fontSize: 12)),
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
              icon: const Icon(Icons.open_in_new, size: 14),
              label: const Text('打开原网页', style: TextStyle(fontSize: 12)),
            ),
          if (isDialog)
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('关闭', style: TextStyle(fontSize: 12)),
            ),
        ],
      ),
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
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                        decoration: BoxDecoration(
                          color: canvas,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (item.statsText.isNotEmpty)
                              Text(item.statsText, style: TextStyle(fontSize: 12, color: ink, height: 1.45)),
                            if (liveLatest.isNotEmpty && !item.statsText.contains(liveLatest)) ...[
                              if (item.statsText.isNotEmpty) const SizedBox(height: 3),
                              Text('最新更新：$liveLatest', style: TextStyle(fontSize: 11.5, color: muted)),
                            ],
                          ],
                        ),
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
    final picked = await _storage.pickTextFile(extensions: const ['json']);
    if (picked == null) return;
    try {
      final decoded = jsonDecode(picked.content) as Map<String, dynamic>;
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

  Future<void> _showFanqieAppBoardsSheet() async {
    var selGender = '1';
    var selCat = '0';
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final ink = AppTheme.inkOf(ctx);
          final muted = AppTheme.mutedOf(ctx);
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.layers_outlined, size: 18, color: AppTheme.fanqieOrange),
                      const SizedBox(width: 8),
                      Expanded(child: Text('番茄APP官方 14 榜（极速 JSON 直连）', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: ink))),
                      SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(value: '1', label: Text('男频', style: TextStyle(fontSize: 11))),
                          ButtonSegment(value: '0', label: Text('女频', style: TextStyle(fontSize: 11))),
                        ],
                        selected: {selGender},
                        onSelectionChanged: (s) => setSheetState(() => selGender = s.first),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: MobileIntelLogService.fanqieAppCategories.map((c) {
                        final active = selCat == c['id'];
                        return Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text(c['name']!, style: const TextStyle(fontSize: 11.5)),
                            visualDensity: VisualDensity.compact,
                            selected: active,
                            selectedColor: AppTheme.fanqieOrange.withAlpha(36),
                            onSelected: (_) => setSheetState(() => selCat = c['id']!),
                          ),
                        );
                      }).toList(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 320,
                    child: ListView.separated(
                      itemCount: MobileIntelLogService.fanqieAppBoards.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (_, i) {
                        final b = MobileIntelLogService.fanqieAppBoards[i];
                        final algo = b['algo_type'].toString();
                        final bName = b['name'].toString();
                        final catName = MobileIntelLogService.fanqieAppCategories
                            .firstWhere((c) => c['id'] == selCat, orElse: () => {'name': '全部'})['name']!;
                        return ListTile(
                          dense: true,
                          title: Text('番茄APP·$bName', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: ink)),
                          subtitle: Text('${b['desc']} · ${selGender == '1' ? '男频' : '女频'} / $catName', style: TextStyle(fontSize: 11.5, color: muted)),
                          trailing: const Icon(Icons.chevron_right, size: 18),
                          onTap: () async {
                            Navigator.pop(ctx);
                            final u = MobileIntelLogService.buildFanqieAppRankUrl(
                              algoType: algo,
                              categoryId: selCat,
                              cellGender: selGender,
                              limit: (b['limit'] as num?)?.toInt() ?? 30,
                            );
                            final fullTitle = '番茄APP·${selGender == '1' ? '男频' : '女频'}$bName${catName == '全部' ? '' : '·$catName'}';
                            setState(() {
                              _boardPlatformTab = 'fanqie';
                              _fetchingBoard = true;
                              _rankError = '';
                            });
                            try {
                              final preset = PresetRankBoard(
                                id: 'fqapp_${algo}_${selGender}_$selCat',
                                platform: 'fanqie',
                                groupKey: 'fq_app',
                                groupLabel: '番茄APP榜单',
                                name: fullTitle,
                                shortName: bName,
                                path: '/app/$algo',
                                fullUrl: u,
                              );
                              final lid = await _crawler.fetchAndSaveBoard(preset, _db, topN: 30);
                              await _loadBooks();
                              final matched = _rankLists.where((r) => r.id == lid).firstOrNull;
                              if (matched != null) await _loadRankItems(matched);
                              _showSnack('已加载 $fullTitle（${_rankItems.length} 本）');
                            } catch (e) {
                              if (mounted) setState(() => _rankError = e.toString().replaceFirst('Exception: ', ''));
                            } finally {
                              if (mounted) setState(() => _fetchingBoard = false);
                            }
                          },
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

  Future<void> _showDroughtSquareSheet() async {
    final svc = MobileIntelLogService.instance;
    var data = await svc.listDroughtTopics(sortBy: 'heat', limit: 60);
    if (!mounted) return;
    bool busy = false;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final topics = ((data['topics'] as List?) ?? const []).cast<Map<String, dynamic>>();
          final ink = AppTheme.inkOf(ctx);
          final muted = AppTheme.mutedOf(ctx);
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(ctx).size.height * 0.78,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.local_fire_department_rounded, size: 18, color: AppTheme.fanqieOrange),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text('番茄书荒广场（已收录 ${data['total'] ?? 0} 条）', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: ink)),
                        ),
                        FilledButton.icon(
                          onPressed: busy
                              ? null
                              : () async {
                                  setSheetState(() => busy = true);
                                  await svc.fetchAndRecordDroughtSquare();
                                  data = await svc.listDroughtTopics(sortBy: 'heat', limit: 60);
                                  setSheetState(() => busy = false);
                                },
                          icon: busy
                              ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                              : const Icon(Icons.refresh, size: 15),
                          label: const Text('立即采集', style: TextStyle(fontSize: 12)),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Expanded(
                      child: topics.isEmpty
                          ? Center(child: Text('点击右上角「立即采集」拉取最新读者求书话题', style: TextStyle(fontSize: 12.5, color: muted)))
                          : ListView.separated(
                              itemCount: topics.length,
                              separatorBuilder: (_, __) => const Divider(height: 1),
                              itemBuilder: (_, i) {
                                final t = topics[i];
                                final desc = (t['description'] ?? '').toString();
                                return ListTile(
                                  contentPadding: const EdgeInsets.symmetric(vertical: 4),
                                  title: Text('${i + 1}. ${t['title'] ?? ''}', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: ink)),
                                  subtitle: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      if (desc.isNotEmpty)
                                        Text(desc, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11.5, color: muted)),
                                      const SizedBox(height: 3),
                                      Text(
                                        '拯救 ${t['saved_count_text'] ?? t['saved_count'] ?? 0} · 帖子 ${t['post_count_text'] ?? t['post_count'] ?? 0} · 刷出 ${t['seen_count'] ?? 1} 次',
                                        style: const TextStyle(fontSize: 11, color: AppTheme.fanqieOrange),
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
            ),
          );
        },
      ),
    );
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
                        child: SelectableText(
                          (brief['report_md'] ?? '').toString(),
                          style: TextStyle(fontSize: 12.5, height: 1.6, color: ink),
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
                      label: const Text('导入 TXT/MD', style: TextStyle(fontSize: 12)),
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
                      (2, '拆书${_bookReports.isNotEmpty ? '(${_bookReports.length})' : ''}'),
                      (3, '风向'),
                      (1, '融书'),
                      (0, '参考书库 (${_books.length})'),
                    ],
                    selected: _subTab,
                    onChanged: (v) => setState(() => _subTab = v),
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
                      child: Row(children: [Icon(Icons.upload_file, size: 17), SizedBox(width: 8), Text('导入 TXT/MD 参考书', style: TextStyle(fontSize: 13))]),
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
        builder: (pageCtx) => StatefulBuilder(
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
    );
    pageSearchCtrl.dispose();
  }

  Widget _buildPhoneRagLibrary() {
    final surface = AppTheme.surfaceOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);

    return Container(
      color: surface,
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
                      message: '导入 TXT / MD 标杆网文，自动切章入库，支持多维检索与全书拆解。',
                      action: EditorialPillButton(
                        label: '导入 TXT / MD',
                        icon: Icons.upload_file_outlined,
                        primary: true,
                        onTap: _importBook,
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.only(bottom: 24),
                    itemCount: _books.length,
                    separatorBuilder: (_, __) => Divider(height: 0.6, thickness: 0.6, indent: 16, color: border),
                    itemBuilder: (ctx, i) {
                      final b = _books[i];
                      final busy = _analyzingBookId == b.id;
                      final ratio = b.totalChunks > 0 ? (b.deepAnalyzedChunks / b.totalChunks).clamp(0.0, 1.0) : 0.0;
                      final charLbl = b.totalChars >= 10000
                          ? '${(b.totalChars / 10000).toStringAsFixed(1)}万字'
                          : '${b.totalChars}字';
                      return InkWell(
                        onTap: () => _openPhoneRagChunksPage(b),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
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
                          style: const TextStyle(fontSize: 11, color: Colors.grey),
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
                ? const Center(child: Text('暂无切片数据', style: TextStyle(color: Colors.grey)))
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
                  if (it.statsText.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      it.statsText,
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

    return InkWell(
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
      child: Container(
        color: checked ? platColor.withAlpha(14) : surface,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_phoneBatchMode)
              Padding(
                padding: const EdgeInsets.only(right: 6, top: 24),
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
            // 56x76 clean cover with crisp micro rank tag
            Stack(
              children: [
                Container(
                  width: 56,
                  height: 76,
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
                          width: 56,
                          height: 76,
                          errorBuilder: (_, __, ___) => Text(
                            it.rankNum.toString().padLeft(2, '0'),
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: platColor),
                          ),
                        )
                      : Text(
                          it.rankNum.toString().padLeft(2, '0'),
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: platColor),
                        ),
                ),
                Positioned(
                  top: 0,
                  left: 0,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(
                      color: it.rankNum <= 3 ? platColor : const Color(0xCC141413),
                      borderRadius: const BorderRadius.only(
                        topLeft: Radius.circular(6),
                        bottomRight: Radius.circular(6),
                      ),
                    ),
                    child: Text(
                      '${it.rankNum}',
                      style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: Colors.white),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(width: 12),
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
                          style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: ink, letterSpacing: -0.1),
                        ),
                      ),
                      if (matchedRep != null) ...[
                        const SizedBox(width: 5),
                        const EditorialBadge(label: '已拆', color: AppTheme.emeraldAccent),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    [
                      if (it.author.isNotEmpty) it.author,
                      if (it.category.isNotEmpty) it.category,
                      if (it.statsText.isNotEmpty) it.statsText,
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: muted),
                  ),
                  if (it.synopsis.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(
                      it.synopsis.replaceAll('\n', ' '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, height: 1.45, color: AppTheme.secondaryInkOf(context)),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      EditorialPillButton(
                        label: busy ? '拆书中…' : (matchedRep != null ? '续拆' : 'AI 拆书'),
                        icon: Icons.auto_awesome,
                        primary: true,
                        accentColor: platColor,
                        loading: busy,
                        onTap: (_deconstructingItemKey != null || _batchDeconstructing)
                            ? null
                            : () => _deconstructMobileRankItem(it),
                      ),
                      if (it.bookId.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        EditorialPillButton(
                          label: '阅读',
                          onTap: () => _openChapterReader(
                            platform: it.platform,
                            bookId: it.bookId,
                            title: it.title,
                            author: it.author,
                            category: it.category,
                            bookUrl: itUrl,
                          ),
                        ),
                      ],
                      if (matchedRep != null) ...[
                        const SizedBox(width: 6),
                        EditorialPillButton(
                          label: '报告',
                          onTap: () => _showFullReportModal(matchedRep),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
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
    final filteredItems = _rankItems.where((it) {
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
                          label: const Text('番茄小说网', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                          visualDensity: VisualDensity.compact,
                          selected: _boardPlatformTab == 'fanqie',
                          selectedColor: const Color(0xFFFA6725).withAlpha(36),
                          onSelected: (_) {
                            final first = RankCrawlerMobileService.presetBoards.firstWhere((b) => b.platform == 'fanqie');
                            _selectPresetBoard(first, autoFetch: true);
                          },
                        ),
                        ChoiceChip(
                          label: const Text('起点中文网', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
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
                        label: const Text('番茄', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600)),
                        visualDensity: VisualDensity.compact,
                        selected: _keywordSearchPlatform == 'fanqie',
                        selectedColor: const Color(0xFFFA6725).withAlpha(36),
                        onSelected: (_) => setState(() => _keywordSearchPlatform = 'fanqie'),
                      ),
                      const SizedBox(width: 6),
                      ChoiceChip(
                        label: const Text('起点', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600)),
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

    // Small screen (< 840dp): Ultra-clean Qidian/Fanqie style 1-row board bar + flat hairline list
    return Container(
      color: surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(14, 7, 10, 7),
            decoration: BoxDecoration(
              color: surface,
              border: Border(bottom: BorderSide(color: border, width: 0.7)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    // Minimal platform inline switcher (番茄 / 起点)
                    for (final p in const [('fanqie', '番茄', AppTheme.fanqieOrange), ('qidian', '起点', AppTheme.qidianCrimson)])
                      GestureDetector(
                        onTap: () {
                          if (_boardPlatformTab == p.$1) return;
                          final first = RankCrawlerMobileService.presetBoards.firstWhere((b) => b.platform == p.$1);
                          _selectPresetBoard(first, autoFetch: true);
                        },
                        child: Padding(
                          padding: const EdgeInsets.only(right: 10, top: 3, bottom: 3),
                          child: Text(
                            p.$2,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: _boardPlatformTab == p.$1 ? FontWeight.w700 : FontWeight.w500,
                              color: _boardPlatformTab == p.$1 ? p.$3 : muted,
                            ),
                          ),
                        ),
                      ),
                    Container(width: 0.8, height: 13, color: border),
                    const SizedBox(width: 10),
                    Expanded(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: _showPhoneBoardPickerSheet,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  _selectedRankList?.sourceName.isNotEmpty == true ? _selectedRankList!.sourceName : activePreset.shortName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: ink),
                                ),
                              ),
                              const SizedBox(width: 2),
                              Icon(Icons.keyboard_arrow_down_rounded, size: 16, color: muted),
                            ],
                          ),
                        ),
                      ),
                    ),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => setState(() {
                        _phoneRankSearchOpen = !_phoneRankSearchOpen;
                        if (!_phoneRankSearchOpen && _rankSearchCtrl.text.isNotEmpty) {
                          _rankSearchCtrl.clear();
                        }
                      }),
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Icon(
                          _phoneRankSearchOpen ? Icons.search_off_rounded : Icons.search_rounded,
                          size: 18,
                          color: _phoneRankSearchOpen ? accentColor : muted,
                        ),
                      ),
                    ),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: _fetchingBoard ? null : _scanSelectedBoard,
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: _fetchingBoard
                            ? SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(strokeWidth: 2, color: accentColor),
                              )
                            : Icon(Icons.refresh_rounded, size: 18, color: accentColor),
                      ),
                    ),
                    PopupMenuButton<String>(
                      padding: EdgeInsets.zero,
                      onSelected: (v) {
                        if (v == 'search_board') {
                          setState(() {
                            _showKeywordBoardBar = !_showKeywordBoardBar;
                            if (_showKeywordBoardBar) {
                              _keywordSearchPlatform = _boardPlatformTab == 'qidian' ? 'qidian' : 'fanqie';
                            }
                          });
                        }
                        if (v == 'fanqie_app') _showFanqieAppBoardsSheet();
                        if (v == 'drought_square') _showDroughtSquareSheet();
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
                        PopupMenuItem(
                          value: 'fanqie_app',
                          child: const Text('番茄APP 14 榜（极速直连）', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                        ),
                        PopupMenuItem(
                          value: 'drought_square',
                          child: const Text('番茄书荒广场（读者求书风向）', style: TextStyle(fontSize: 13)),
                        ),
                        PopupMenuItem(
                          value: 'daily_briefing',
                          child: const Text('今日主编晨报 / 蓝海速览', style: TextStyle(fontSize: 13)),
                        ),
                        const PopupMenuDivider(),
                        PopupMenuItem(
                          value: 'search_board',
                          child: Text(_showKeywordBoardBar ? '收起关键词搜榜' : '搜索题材榜单（起点/番茄）', style: const TextStyle(fontSize: 13)),
                        ),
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
                        width: 28,
                        height: 28,
                        child: Icon(Icons.tune_rounded, size: 17, color: muted),
                      ),
                    ),
                  ],
                ),
                if (_showKeywordBoardBar) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      for (final p in const [
                        ('fanqie', '番茄', AppTheme.fanqieOrange),
                        ('qidian', '起点', AppTheme.qidianCrimson),
                      ])
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text(p.$2, style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600)),
                            visualDensity: VisualDensity.compact,
                            selected: _keywordSearchPlatform == p.$1,
                            selectedColor: p.$3.withAlpha(36),
                            onSelected: (_) => setState(() => _keywordSearchPlatform = p.$1),
                          ),
                        ),
                      Expanded(
                        child: Container(
                          height: 34,
                          decoration: BoxDecoration(
                            color: AppTheme.cardOf(context),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: TextField(
                            controller: _keywordBoardCtrl,
                            onSubmitted: (_) => _searchKeywordBoard(),
                            style: TextStyle(fontSize: 12.5, color: ink),
                            decoration: InputDecoration(
                              hintText: '搜题材关键词…',
                              hintStyle: TextStyle(fontSize: 12, color: muted),
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              filled: false,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: _fetchingBoard ? null : () => _searchKeywordBoard(),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                          decoration: BoxDecoration(
                            color: _keywordSearchPlatform == 'qidian'
                                ? AppTheme.qidianCrimson
                                : AppTheme.fanqieOrange,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: const Text('搜榜', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.white)),
                        ),
                      ),
                    ],
                  ),
                ],
                if (_phoneRankSearchOpen) ...[
                  const SizedBox(height: 6),
                  Container(
                    height: 34,
                    margin: const EdgeInsets.only(right: 4),
                    decoration: BoxDecoration(
                      color: AppTheme.cardOf(context),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: TextField(
                      controller: _rankSearchCtrl,
                      autofocus: true,
                      onChanged: (_) => setState(() {}),
                      style: TextStyle(fontSize: 12.5, color: ink),
                      decoration: InputDecoration(
                        hintText: '搜索当前榜书名或作者…',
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
            child: filteredItems.isEmpty
                ? Center(
                    child: EditorialEmptyState(
                      icon: Icons.radar_rounded,
                      title: _fetchingBoard ? '正在高速扫榜…' : '暂无榜单数据',
                      message: _fetchingBoard
                          ? '正在抓取《${activePreset.name}》，请稍候…'
                          : '点击上方榜单名切换分类，或点右上角刷新开始扫榜。',
                      action: _fetchingBoard
                          ? null
                          : EditorialPillButton(
                              label: '立即扫榜',
                              icon: Icons.refresh_rounded,
                              primary: true,
                              accentColor: accentColor,
                              onTap: _scanSelectedBoard,
                            ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.only(bottom: 24),
                    itemCount: filteredItems.length,
                    separatorBuilder: (_, __) => Divider(height: 0.6, thickness: 0.6, indent: 82, color: border),
                    itemBuilder: (_, i) => _buildRankBookCard(filteredItems[i], reportByTitle),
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

  Widget _buildFusionView() {
    final chipBorder = AppTheme.borderOf(context);
    final chipInk = AppTheme.inkOf(context);
    final chipCard = AppTheme.cardOf(context);
    final chipCanvas = AppTheme.canvasOf(context);
    final muted = AppTheme.mutedOf(context);
    final hasAnySources = _bookReports.isNotEmpty || _books.isNotEmpty;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('多本融合选题工坊（七分八股三分创新）', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Text(
                '勾选 2–5 本已拆书报告或本地参考书，调用 T1 架构模型生成 3 套差异化新书方案。',
                style: TextStyle(fontSize: 12, color: muted),
              ),
              const SizedBox(height: 12),
              if (!hasAnySources)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(
                      '暂无可融合作品。请点击上方「拉取云端拆书」同步拆书报告，或在「榜单扫榜」拆书 / 「参考书库」导入本地小说。',
                      style: TextStyle(color: muted, fontSize: 12.5, height: 1.5),
                    ),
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
                (p) => Card(
                  margin: const EdgeInsets.only(bottom: 10),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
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
                                style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: AppTheme.inkOf(context)),
                              ),
                            ),
                            FilledButton(
                              onPressed: () async {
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
                              child: const Text('一键立项', style: TextStyle(fontSize: 12)),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(p.logline, style: const TextStyle(fontSize: 13)),
                        const SizedBox(height: 6),
                        Text('金手指：${p.goldfinger}', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                        Text('融合拆解：${p.fusionNotes}', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                      ],
                    ),
                  ),
                ),
              ),
            ],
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
        color: surface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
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
                        padding: const EdgeInsets.only(right: 12, top: 4, bottom: 4),
                        child: Text(
                          entry.$2,
                          style: TextStyle(
                            fontSize: 13,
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
                        color: cardBg,
                        borderRadius: BorderRadius.circular(999),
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
                  : ListView.separated(
                      padding: const EdgeInsets.only(bottom: 24),
                      itemCount: filteredReports.length,
                      separatorBuilder: (_, __) => Divider(height: 0.6, thickness: 0.6, indent: 76, color: border),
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

                        return InkWell(
                          onTap: () => parsed != null ? _showFullReportModal(rec) : _showReportDetailModal(rec),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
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
                                const SizedBox(width: 12),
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
                                              style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: ink),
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
                                        style: TextStyle(fontSize: 11.5, color: muted),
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
        color: AppTheme.surfaceOf(context),
        child: ListView.separated(
          padding: const EdgeInsets.only(bottom: 24),
          itemCount: _windReports.length,
          separatorBuilder: (_, __) => Divider(height: 0.6, thickness: 0.6, indent: 16, color: border),
          itemBuilder: (ctx, i) {
            final w = _windReports[i];
            final platColor = w.platform == 'qidian'
                ? AppTheme.qidianCrimson
                : w.platform == 'fanqie'
                    ? AppTheme.fanqieOrange
                    : muted;
            final excerpt = w.reportMd.replaceAll(RegExp(r'[#*`>\-]+'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
            return InkWell(
              onTap: () => presentAdaptiveDetail(
                context: context,
                title: w.title,
                subtitle: '样本 ${w.bookCount} 本（已深拆 ${w.deconstructedCount} 本） · ${w.createdAt}',
                bodyBuilder: (pCtx, _) => Container(
                  color: AppTheme.surfaceOf(pCtx),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(18, 16, 18, 32),
                    child: SelectableText(
                      w.reportMd,
                      style: TextStyle(fontSize: 14, height: 1.82, color: AppTheme.inkOf(pCtx)),
                    ),
                  ),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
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
                            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: ink),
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
                      style: TextStyle(fontSize: 11.5, color: muted),
                    ),
                    if (excerpt.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        excerpt,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.5, height: 1.5, color: AppTheme.secondaryInkOf(context)),
                      ),
                    ],
                  ],
                ),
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
                          SelectableText(
                            w.reportMd,
                            style: const TextStyle(fontSize: 12, height: 1.6),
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
