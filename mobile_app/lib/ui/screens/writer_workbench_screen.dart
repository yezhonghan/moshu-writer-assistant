import 'dart:async';
import 'package:flutter/material.dart';
import '../../models/app_models.dart';
import '../../services/llm_client_service.dart';
import '../../services/local_db_service.dart';
import '../../services/object_storage_service.dart';
import '../../services/remote_db_service.dart';
import '../../services/storage_export_service.dart';
import '../../services/webnovel_engine.dart';
import '../theme/app_theme.dart';
import '../widgets/adaptive_shell.dart';
import '../widgets/discovery_detail_views.dart';
import '../widgets/editorial_ui_kit.dart';

class WriterWorkbenchScreen extends StatefulWidget {
  final int? activeProjectId;
  final ValueChanged<int?> onSelectProject;
  final ValueChanged<bool> onZenModeChanged;

  const WriterWorkbenchScreen({
    super.key,
    required this.activeProjectId,
    required this.onSelectProject,
    required this.onZenModeChanged,
  });

  @override
  State<WriterWorkbenchScreen> createState() => _WriterWorkbenchScreenState();
}

class _WriterWorkbenchScreenState extends State<WriterWorkbenchScreen> {
  final _db = LocalDbService.instance;
  final _llm = LlmClientService.instance;
  final _storage = StorageExportService.instance;

  List<NovelProject> _projects = [];
  NovelProject? _project;
  List<Chapter> _chapters = [];
  Chapter? _activeChapter;

  final _titleCtrl = TextEditingController();
  final _outlineCtrl = TextEditingController();
  final _draftCtrl = TextEditingController();
  final _draftScrollCtrl = ScrollController();
  final _ragQueryCtrl = TextEditingController();
  final _instructionCtrl = TextEditingController();
  double _editorFontSize = 15.5;

  List<RagChunk> _ragResults = [];
  final List<RagChunk> _basket = [];

  PlatformStyle _platformStyle = PlatformStyle.qidianClassic;
  String _mode = 'expand_outline';
  String _searchDimension = 'all';
  double _outlineHeight = 76;
  int _targetWords = 2000;
  bool _includeWorldBible = true;
  bool _includeCharacters = true;
  bool _includeStyleFingerprint = true;
  String _styleScene = 'auto';
  bool _zenMode = false;
  bool _generating = false;
  bool _searchingRag = false;
  bool _phoneOutlineExpanded = false;
  StreamSubscription<String>? _streamSub;

  @override
  void initState() {
    super.initState();
    _loadProjects();
  }

  @override
  void didUpdateWidget(covariant WriterWorkbenchScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeProjectId != widget.activeProjectId) {
      _loadProjects();
    }
  }

  @override
  void dispose() {
    _streamSub?.cancel();
    _titleCtrl.dispose();
    _outlineCtrl.dispose();
    _draftCtrl.dispose();
    _draftScrollCtrl.dispose();
    _ragQueryCtrl.dispose();
    _instructionCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadProjects() async {
    final list = await _db.listProjects();
    if (!mounted) return;
    NovelProject? target;
    if (widget.activeProjectId != null) {
      for (final p in list) {
        if (p.id == widget.activeProjectId) target = p;
      }
    }
    target ??= list.isNotEmpty ? list.first : null;
    setState(() {
      _projects = list;
      _project = target;
    });
    if (target?.id != null) {
      await _loadChapters(target!.id!);
    } else {
      setState(() {
        _chapters = [];
        _activeChapter = null;
        _titleCtrl.text = '';
        _outlineCtrl.text = '';
        _draftCtrl.text = '';
      });
    }
  }

  Future<void> _loadChapters(int projectId) async {
    final chs = await _db.listChapters(projectId);
    if (!mounted) return;
    final current = chs.isNotEmpty ? chs.last : null;
    setState(() {
      _chapters = chs;
      _selectChapter(current);
    });
  }

  void _selectChapter(Chapter? ch) {
    _activeChapter = ch;
    _titleCtrl.text = ch?.title ?? '';
    _outlineCtrl.text = ch?.outline ?? '';
    _draftCtrl.text = ch?.content ?? '';
  }

  Future<void> _createChapter() async {
    if (_project?.id == null) {
      _showSnack('请先在「项目库」创建一个小说项目');
      return;
    }
    final nextNum = _chapters.isEmpty ? 1 : _chapters.last.chapterNum + 1;
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final created = await _db.createChapter(
      Chapter(
        projectId: _project!.id!,
        chapterNum: nextNum,
        title: '第$nextNum章 新章节',
        updatedAt: now,
      ),
    );
    await _loadChapters(_project!.id!);
    final found = _chapters.where((c) => c.id == created.id).firstOrNull;
    if (found != null) {
      setState(() => _selectChapter(found));
    }
  }

  Future<void> _saveChapter() async {
    if (_activeChapter == null) {
      if (_project?.id != null) {
        final now = DateTime.now().toIso8601String().substring(0, 19);
        final created = await _db.createChapter(
          Chapter(
            projectId: _project!.id!,
            chapterNum: _chapters.length + 1,
            title: _titleCtrl.text.trim().isEmpty ? '第1章' : _titleCtrl.text.trim(),
            outline: _outlineCtrl.text,
            content: _draftCtrl.text,
            updatedAt: now,
          ),
        );
        await _loadChapters(_project!.id!);
        setState(() => _selectChapter(created));
      } else {
        _showSnack('请先立项后再保存章节');
        return;
      }
    } else {
      final now = DateTime.now().toIso8601String().substring(0, 19);
      final updated = _activeChapter!.copyWith(
        title: _titleCtrl.text.trim().isEmpty ? _activeChapter!.title : _titleCtrl.text.trim(),
        outline: _outlineCtrl.text,
        content: _draftCtrl.text,
        updatedAt: now,
      );
      await _db.updateChapter(updated);
      if (_project?.id != null) {
        final settings = await _db.getSettings();
        if (settings.autoSyncMarkdown) {
          final allCh = await _db.listChapters(_project!.id!);
          await _storage.exportProjectBundle(
            project: _project!,
            chapters: allCh,
            customDirPath: settings.storageDirPath,
            includeEpub: false,
          );
        }
        if (settings.storageMode == 'object_storage' && settings.objEndpoint.trim().isNotEmpty) {
          ObjectStorageService.instance.pushWorkspaceToCloud(settings, _db).catchError((_) => 0);
        } else if (settings.storageMode != 'local' && settings.remoteDbUrl.trim().isNotEmpty) {
          RemoteDbService.instance.pushLocalToRemote(settings, _db).catchError((_) => 0);
        }
        await _loadChapters(_project!.id!);
      }
    }
    _showSnack('已保存至本地数据库');
  }

  Future<void> _searchRag() async {
    setState(() => _searchingRag = true);
    try {
      final res = await _db.searchRagChunks(
        _ragQueryCtrl.text,
        dimension: _searchDimension == 'all' ? null : _searchDimension,
      );
      if (!mounted) return;
      setState(() => _ragResults = res);
    } finally {
      if (mounted) setState(() => _searchingRag = false);
    }
  }

  Future<void> _runGenerate() async {
    if (_generating) {
      await _streamSub?.cancel();
      setState(() => _generating = false);
      return;
    }
    final settings = await _db.getSettings();
    final volMemories = _project?.id != null ? await _db.listVolumeMemories(_project!.id!) : <VolumeMemory>[];
    final messages = WebnovelEngine.buildWriterMessages(
      project: _project,
      mode: _mode,
      platformStyle: _platformStyle,
      instruction: _instructionCtrl.text,
      draftText: _draftCtrl.text,
      chapterOutline: _outlineCtrl.text,
      referenceChunks: _basket,
      targetWords: _targetWords,
      includeWorldBible: _includeWorldBible,
      includeCharacters: _includeCharacters,
      includeStyleFingerprint: _includeStyleFingerprint,
      styleScene: _styleScene,
      volumeMemories: volMemories,
    );

    if (_draftCtrl.text.isNotEmpty && !_draftCtrl.text.endsWith('\n')) {
      _draftCtrl.text += '\n\n';
    }

    setState(() {
      _generating = true;
    });

    final effectiveScene = _styleScene == 'auto'
        ? WebnovelEngine.inferStyleScene('${_outlineCtrl.text}\n${_instructionCtrl.text}')
        : _styleScene;
    final sampling = WebnovelEngine.getSceneSamplingParams(effectiveScene);

    final estMaxTokens = (_targetWords * 1.8).round().clamp(400, 16000);
    _streamSub = _llm
        .streamChatCompletion(
          settings,
          messages,
          tier: 'writer',
          temperature: sampling['temperature'] ?? 0.76,
          maxTokens: estMaxTokens,
          frequencyPenalty: sampling['frequency_penalty'],
          presencePenalty: sampling['presence_penalty'],
        )
        .listen(
      (token) {
        if (!mounted) return;
        setState(() {
          _draftCtrl.text += token;
        });
      },
      onError: (err) {
        if (!mounted) return;
        setState(() => _generating = false);
        _showSnack('生成失败: $err');
      },
      onDone: () {
        if (!mounted) return;
        setState(() => _generating = false);
        _showSnack('生成完成，建议运行「体检」后保存');
      },
      cancelOnError: true,
    );
  }

  void _showCheckDialog() async {
    final settings = await _db.getSettings();
    final deAi = WebnovelEngine.runDeAiCheck(_draftCtrl.text);
    final comp = WebnovelEngine.runComplianceCheck(_draftCtrl.text, enabled: settings.complianceEnabled);
    if (!mounted) return;
    final scoreColor = deAi.score >= 85
        ? AppTheme.emeraldAccent
        : deAi.score >= 60
            ? AppTheme.inkOf(context)
            : const Color(0xFFE11D48);
    final hasAnyIssue =
        deAi.hits.isNotEmpty || deAi.structuralWarnings.isNotEmpty || comp.hits.isNotEmpty;

    await presentAdaptiveDetail(
      context: context,
      title: '去AI味 3.0 结构化体检 & 风控报告',
      subtitle: '网感分 ${deAi.score}/100 · 净字数 ${deAi.totalChars}',
      maxDialogWidth: 560,
      maxDialogHeight: 620,
      bodyBuilder: (ctx, _) => SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                Chip(
                  label: Text(
                    '网感分: ${deAi.score}/100',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: scoreColor),
                  ),
                ),
                Chip(label: Text('净字数: ${deAi.totalChars}', style: const TextStyle(fontSize: 12))),
                Chip(
                  label: Text(
                    '均句 ${deAi.avgSentenceLen}字 (σ=${deAi.sentenceLenStd})',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                Chip(
                  label: Text(
                    '短段 ${(deAi.shortParaRatio * 100).round()}% · 对话 ${(deAi.dialogueRatio * 100).round()}%',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                Chip(
                  label: Text(
                    comp.passed ? '风控通过' : '风控预警 ${comp.hits.length} 处',
                    style: TextStyle(
                      fontSize: 12,
                      color: comp.passed ? AppTheme.emeraldAccent : const Color(0xFFF43F5E),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (!hasAnyIssue)
              const Text('未检测到常见 AI 套话、结构排比隐患或敏感词，行文自然！', style: TextStyle(color: AppTheme.emeraldAccent))
            else ...[
              if (deAi.structuralWarnings.isNotEmpty) ...[
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppTheme.borderOf(ctx)),
                    color: AppTheme.cardOf(ctx),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '3.0 文体结构与节奏隐患：',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppTheme.inkOf(ctx)),
                      ),
                      const SizedBox(height: 6),
                      ...deAi.structuralWarnings.map(
                        (w) => Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text('• $w', style: const TextStyle(fontSize: 12, height: 1.4)),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (deAi.hits.isNotEmpty) ...[
                const Padding(
                  padding: EdgeInsets.only(bottom: 6),
                  child: Text(
                    'AI 套壳词与心理直述命中：',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                  ),
                ),
                ...deAi.hits.map(
                  (h) => Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text('• 第${h.line}行「${h.match}」：${h.tip}', style: const TextStyle(fontSize: 12, height: 1.4)),
                  ),
                ),
              ],
              if (comp.hits.isNotEmpty) ...[
                const SizedBox(height: 6),
                const Padding(
                  padding: EdgeInsets.only(bottom: 6),
                  child: Text(
                    '2026 平台合规红线预警：',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFFF43F5E)),
                  ),
                ),
                ...comp.hits.map(
                  (h) => Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      '• [风控] 第${h.line}行「${h.match}」：${h.tip}',
                      style: const TextStyle(fontSize: 12, color: Color(0xFFF43F5E), height: 1.4),
                    ),
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
      footerBuilder: (ctx, isDialog) => Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          if (isDialog)
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
        ],
      ),
    );
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 2)));
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isPad = constraints.maxWidth >= kPadBreakpoint;
        if (isPad) {
          return _buildPadLayout();
        }
        return _buildPhoneLayout();
      },
    );
  }

  Widget _buildPadLayout() {
    if (_zenMode) {
      return _buildCenterEditor(isPad: true);
    }
    final border = AppTheme.borderOf(context);
    return Row(
      children: [
        Expanded(flex: 26, child: _buildLeftPane()),
        VerticalDivider(width: 1, color: border),
        Expanded(flex: 48, child: _buildCenterEditor(isPad: true)),
        VerticalDivider(width: 1, color: border),
        Expanded(flex: 26, child: _buildRightPane()),
      ],
    );
  }

  Future<void> _openPhoneChapterSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (sCtx, setSheet) {
          final surface = AppTheme.surfaceOf(sCtx);
          final card = AppTheme.cardOf(sCtx);
          final border = AppTheme.borderOf(sCtx);
          final ink = AppTheme.inkOf(sCtx);
          final muted = AppTheme.mutedOf(sCtx);
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(sCtx).size.height * 0.68,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                    child: Row(
                      children: [
                        Text('作品与章节目录', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: ink)),
                        const Spacer(),
                        EditorialPillButton(
                          label: '新建章节',
                          icon: Icons.add_rounded,
                          primary: true,
                          onTap: () async {
                            Navigator.pop(sCtx);
                            await _createChapter();
                          },
                        ),
                      ],
                    ),
                  ),
                  if (_projects.isNotEmpty) ...[
                    SizedBox(
                      height: 36,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        itemCount: _projects.length,
                        separatorBuilder: (_, __) => const SizedBox(width: 8),
                        itemBuilder: (_, i) {
                          final p = _projects[i];
                          final active = p.id == _project?.id;
                          return GestureDetector(
                            onTap: () async {
                              if (p.id == null || active) return;
                              widget.onSelectProject(p.id);
                              await _loadProjects();
                              if (sCtx.mounted) setSheet(() {});
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: active ? ink : card,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                p.title,
                                maxLines: 1,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                                  color: active ? AppTheme.onAccentOf(sCtx) : ink,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 10),
                  ],
                  Divider(height: 0.7, thickness: 0.7, color: border),
                  Expanded(
                    child: _chapters.isEmpty
                        ? Center(
                            child: EditorialEmptyState(
                              icon: Icons.article_outlined,
                              title: _project == null ? '暂未立项作品' : '暂无章节',
                              message: _project == null ? '请先在底部「项目库」立项一部新小说' : '点击右上角「新建章节」开始码字',
                            ),
                          )
                        : ListView.separated(
                            itemCount: _chapters.length,
                            separatorBuilder: (_, __) => Divider(height: 0.6, thickness: 0.6, indent: 16, color: border),
                            itemBuilder: (_, i) {
                              final ch = _chapters[i];
                              final selected = _activeChapter?.id == ch.id;
                              return InkWell(
                                onTap: () {
                                  setState(() => _selectChapter(ch));
                                  Navigator.pop(sCtx);
                                },
                                child: Container(
                                  color: selected ? card.withAlpha(150) : surface,
                                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
                                  child: Row(
                                    children: [
                                      SizedBox(
                                        width: 28,
                                        child: Text(
                                          ch.chapterNum.toString().padLeft(2, '0'),
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                            color: selected ? ink : muted,
                                          ),
                                        ),
                                      ),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              ch.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 14,
                                                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                                                color: ink,
                                              ),
                                            ),
                                            if (ch.outline.trim().isNotEmpty) ...[
                                              const SizedBox(height: 2),
                                              Text(
                                                ch.outline.trim(),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(fontSize: 11.5, color: muted),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Text('${ch.wordCount}字', style: TextStyle(fontSize: 11.5, color: muted)),
                                    ],
                                  ),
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

  Future<void> _openPhoneRagBasketPage() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (pageCtx) => StatefulBuilder(
          builder: (sCtx, setPage) {
            final surface = AppTheme.surfaceOf(sCtx);
            final card = AppTheme.cardOf(sCtx);
            final border = AppTheme.borderOf(sCtx);
            final ink = AppTheme.inkOf(sCtx);
            final secondaryInk = AppTheme.secondaryInkOf(sCtx);
            final muted = AppTheme.mutedOf(sCtx);

            Future<void> runSearch() async {
              setPage(() => _searchingRag = true);
              try {
                final res = await _db.searchRagChunks(
                  _ragQueryCtrl.text,
                  dimension: _searchDimension == 'all' ? null : _searchDimension,
                );
                if (mounted) {
                  setState(() => _ragResults = res);
                }
                if (sCtx.mounted) setPage(() {});
              } finally {
                if (mounted) setState(() => _searchingRag = false);
                if (sCtx.mounted) setPage(() {});
              }
            }

            return Scaffold(
              backgroundColor: surface,
              appBar: AppBar(
                titleSpacing: 0,
                backgroundColor: surface,
                foregroundColor: ink,
                bottom: PreferredSize(
                  preferredSize: const Size.fromHeight(0.7),
                  child: Divider(height: 0.7, thickness: 0.7, color: border),
                ),
                title: Text(
                  '写作参考篮${_basket.isNotEmpty ? ' (${_basket.length})' : ''}',
                  style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: ink),
                ),
                actions: [
                  if (_basket.isNotEmpty)
                    TextButton(
                      onPressed: () {
                        setState(() => _basket.clear());
                        setPage(() {});
                      },
                      child: const Text('清空', style: TextStyle(fontSize: 12.5)),
                    ),
                ],
              ),
              body: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_basket.isNotEmpty) ...[
                    Container(
                      color: AppTheme.canvasOf(sCtx),
                      padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: _basket
                            .map(
                              (b) => InputChip(
                                label: Text('《${b.bookTitle}》${b.chapterTitle}', style: const TextStyle(fontSize: 11)),
                                visualDensity: VisualDensity.compact,
                                onDeleted: () {
                                  setState(() => _basket.removeWhere((x) => x.id == b.id));
                                  setPage(() {});
                                },
                              ),
                            )
                            .toList(),
                      ),
                    ),
                    Divider(height: 0.7, thickness: 0.7, color: border),
                  ],
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: Container(
                            height: 36,
                            decoration: BoxDecoration(
                              color: card,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: TextField(
                              controller: _ragQueryCtrl,
                              style: TextStyle(fontSize: 13, color: ink),
                              onSubmitted: (_) => runSearch(),
                              decoration: InputDecoration(
                                hintText: '检索本地 RAG 参考切片...',
                                hintStyle: TextStyle(fontSize: 12.5, color: muted),
                                prefixIcon: Icon(Icons.search, size: 17, color: muted),
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                                filled: false,
                                contentPadding: const EdgeInsets.symmetric(vertical: 8),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        EditorialPillButton(
                          label: _searchingRag ? '检索中' : '检索',
                          primary: true,
                          onTap: _searchingRag ? null : runSearch,
                        ),
                      ],
                    ),
                  ),
                  SizedBox(
                    height: 32,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      children: WebnovelEngine.searchDimensions.map((d) {
                        final active = _searchDimension == d.key;
                        return Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text(d.label, style: const TextStyle(fontSize: 11)),
                            visualDensity: VisualDensity.compact,
                            selected: active,
                            onSelected: (_) {
                              setState(() => _searchDimension = d.key);
                              setPage(() {});
                            },
                          ),
                        );
                      }).toList(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Divider(height: 0.7, thickness: 0.7, color: border),
                  Expanded(
                    child: _ragResults.isEmpty
                        ? const Center(
                            child: EditorialEmptyState(
                              icon: Icons.auto_stories_outlined,
                              title: '检索参考桥段',
                              message: '输入关键词搜索本地拆书切片，轻点即可加入参考篮供 AI 续写参考。',
                            ),
                          )
                        : ListView.separated(
                            itemCount: _ragResults.length,
                            separatorBuilder: (_, __) => Divider(height: 0.6, thickness: 0.6, indent: 16, color: border),
                            itemBuilder: (_, i) {
                              final item = _ragResults[i];
                              final inBasket = _basket.any((b) => b.id == item.id);
                              return InkWell(
                                onTap: () {
                                  setState(() {
                                    if (inBasket) {
                                      _basket.removeWhere((b) => b.id == item.id);
                                    } else {
                                      _basket.add(item);
                                    }
                                  });
                                  setPage(() {});
                                },
                                child: Container(
                                  color: inBasket ? card.withAlpha(140) : surface,
                                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              '《${item.bookTitle}》${item.chapterTitle}',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: ink),
                                            ),
                                          ),
                                          Icon(
                                            inBasket ? Icons.check_circle : Icons.add_circle_outline,
                                            size: 18,
                                            color: inBasket ? ink : muted,
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        item.summary.isNotEmpty ? item.summary : item.content,
                                        maxLines: 3,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 12.5, color: secondaryInk, height: 1.55),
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
          },
        ),
      ),
    );
  }

  Future<void> _openPhoneAiComposeSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (sCtx, setSheet) {
          final border = AppTheme.borderOf(sCtx);
          final card = AppTheme.cardOf(sCtx);
          final ink = AppTheme.inkOf(sCtx);
          final muted = AppTheme.mutedOf(sCtx);
          final bottomInset = MediaQuery.of(sCtx).viewInsets.bottom;

          return SafeArea(
            child: Padding(
              padding: EdgeInsets.only(bottom: bottomInset),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.of(sCtx).size.height * 0.80),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                      child: Row(
                        children: [
                          Text('AI 创作指令', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: ink)),
                          const Spacer(),
                          Text('目标 $_targetWords 字', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: muted)),
                        ],
                      ),
                    ),
                    Divider(height: 0.7, thickness: 0.7, color: border),
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                for (final entry in const [
                                  ('expand_outline', '按章纲扩写'),
                                  ('continue', '接续草稿'),
                                  ('imitate_style', '仿写桥段'),
                                  ('beat_sheet', '节拍骨架'),
                                ])
                                  ChoiceChip(
                                    label: Text(entry.$2, style: const TextStyle(fontSize: 12)),
                                    visualDensity: VisualDensity.compact,
                                    selected: _mode == entry.$1,
                                    onSelected: (_) {
                                      setState(() => _mode = entry.$1);
                                      setSheet(() {});
                                    },
                                  ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            DropdownButtonFormField<PlatformStyle>(
                              initialValue: _platformStyle,
                              isExpanded: true,
                              decoration: const InputDecoration(labelText: '平台流派'),
                              items: PlatformStyle.values
                                  .map(
                                    (ps) => DropdownMenuItem(
                                      value: ps,
                                      child: Text('${ps.label} · ${ps.desc}', overflow: TextOverflow.ellipsis, maxLines: 1),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (v) {
                                if (v != null) {
                                  setState(() => _platformStyle = v);
                                  setSheet(() {});
                                }
                              },
                            ),
                            const SizedBox(height: 8),
                            Slider(
                              value: _targetWords.toDouble(),
                              min: 500,
                              max: 4000,
                              divisions: 7,
                              onChanged: (v) {
                                setState(() => _targetWords = v.round());
                                setSheet(() {});
                              },
                            ),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                FilterChip(
                                  label: const Text('世界观', style: TextStyle(fontSize: 11.5)),
                                  visualDensity: VisualDensity.compact,
                                  selected: _includeWorldBible,
                                  onSelected: (v) {
                                    setState(() => _includeWorldBible = v);
                                    setSheet(() {});
                                  },
                                ),
                                FilterChip(
                                  label: const Text('人物关系', style: TextStyle(fontSize: 11.5)),
                                  visualDensity: VisualDensity.compact,
                                  selected: _includeCharacters,
                                  onSelected: (v) {
                                    setState(() => _includeCharacters = v);
                                    setSheet(() {});
                                  },
                                ),
                                FilterChip(
                                  label: const Text('文风指纹', style: TextStyle(fontSize: 11.5)),
                                  visualDensity: VisualDensity.compact,
                                  selected: _includeStyleFingerprint,
                                  onSelected: (v) {
                                    setState(() => _includeStyleFingerprint = v);
                                    setSheet(() {});
                                  },
                                ),
                              ],
                            ),
                            if (_includeStyleFingerprint) ...[
                              const SizedBox(height: 10),
                              DropdownButtonFormField<String>(
                                initialValue: _styleScene,
                                isDense: true,
                                decoration: const InputDecoration(labelText: '文风场景', isDense: true),
                                items: const [
                                  DropdownMenuItem(value: 'auto', child: Text('自动匹配（按章纲/指令）', style: TextStyle(fontSize: 12))),
                                  DropdownMenuItem(value: 'battle', child: Text('战斗 / 打斗交锋', style: TextStyle(fontSize: 12))),
                                  DropdownMenuItem(value: 'dialogue', child: Text('群像对话 / 交锋', style: TextStyle(fontSize: 12))),
                                  DropdownMenuItem(value: 'thrill', child: Text('装逼打脸 / 爆发', style: TextStyle(fontSize: 12))),
                                  DropdownMenuItem(value: 'daily', child: Text('日常过渡 / 发育', style: TextStyle(fontSize: 12))),
                                  DropdownMenuItem(value: 'suspense', child: Text('悬疑诡异 / 铺垫', style: TextStyle(fontSize: 12))),
                                  DropdownMenuItem(value: 'scene', child: Text('环境 / 场景描写', style: TextStyle(fontSize: 12))),
                                  DropdownMenuItem(value: 'global', child: Text('仅全局基础与禁忌', style: TextStyle(fontSize: 12))),
                                ],
                                onChanged: (v) {
                                  setState(() => _styleScene = v ?? 'auto');
                                  setSheet(() {});
                                },
                              ),
                            ],
                            const SizedBox(height: 10),
                            TextField(
                              controller: _instructionCtrl,
                              maxLines: 3,
                              style: const TextStyle(fontSize: 13),
                              decoration: InputDecoration(
                                filled: true,
                                fillColor: card,
                                hintText: '附加写作指令（可选，如：主角拍卖会反杀，克制冷峻）',
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                      child: FilledButton.icon(
                        onPressed: () {
                          Navigator.pop(sCtx);
                          _runGenerate();
                        },
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
                        ),
                        icon: const Icon(Icons.auto_awesome, size: 17),
                        label: const Text('开始流式生成正文', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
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

  /// Brand-new Phone Writer Studio (< 840dp): Pure Bear / 作家助手 full-bleed paper canvas.
  /// Zero top segmented clutter, zero nested boxes — 90% screen dedicated to writing.
  Widget _buildPhoneLayout() {
    final cleanCount = WebnovelEngine.countCleanChars(_draftCtrl.text);
    final progress = (_targetWords > 0) ? (cleanCount / _targetWords).clamp(0.0, 1.0) : 0.0;
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);

    return Container(
      color: surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PhoneTopBar(
            leading: _zenMode
                ? Align(
                    alignment: Alignment.centerLeft,
                    child: EditorialPillButton(
                      label: '退出禅模式',
                      icon: Icons.fullscreen_exit,
                      onTap: () {
                        setState(() => _zenMode = false);
                        widget.onZenModeChanged(false);
                      },
                    ),
                  )
                : InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: _openPhoneChapterSheet,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              _project?.title ?? '选择作品',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: ink, letterSpacing: -0.2),
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(Icons.keyboard_arrow_down_rounded, size: 18, color: muted),
                        ],
                      ),
                    ),
                  ),
            actions: [
              Text(
                '$cleanCount字',
                style: TextStyle(fontSize: 12, color: muted, fontWeight: FontWeight.w500),
              ),
              const SizedBox(width: 6),
              TextButton(
                onPressed: _saveChapter,
                style: TextButton.styleFrom(
                  foregroundColor: ink,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('保存', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
              ),
              PopupMenuButton<String>(
                tooltip: '写作工具',
                padding: EdgeInsets.zero,
                onSelected: (v) async {
                  if (v == 'format') {
                    setState(() {
                      _draftCtrl.text = WebnovelEngine.formatWebnovelProse(_draftCtrl.text);
                    });
                    _showSnack('已完成网文标准排版');
                  } else if (v == 'font_inc') {
                    setState(() => _editorFontSize = (_editorFontSize + 1).clamp(13.5, 21.5));
                  } else if (v == 'font_dec') {
                    setState(() => _editorFontSize = (_editorFontSize - 1).clamp(13.5, 21.5));
                  } else if (v == 'zen') {
                    setState(() => _zenMode = !_zenMode);
                    widget.onZenModeChanged(_zenMode);
                  } else if (v == 'theme') {
                    final next = AppTheme.isDark ? ThemeMode.light : ThemeMode.dark;
                    AppTheme.themeModeNotifier.value = next;
                    try {
                      await _db.setSettingValue('ui_theme_mode', next == ThemeMode.dark ? 'dark' : 'light');
                    } catch (_) {}
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'format', child: Text('一键标准排版', style: TextStyle(fontSize: 13))),
                  PopupMenuItem(value: 'font_inc', child: Text('放大字号（${_editorFontSize.round()}pt）', style: const TextStyle(fontSize: 13))),
                  const PopupMenuItem(value: 'font_dec', child: Text('缩小字号', style: TextStyle(fontSize: 13))),
                  const PopupMenuDivider(),
                  PopupMenuItem(value: 'zen', child: Text(_zenMode ? '退出专注禅模式' : '开启专注禅模式', style: const TextStyle(fontSize: 13))),
                  PopupMenuItem(value: 'theme', child: Text(AppTheme.isDark ? '切换素纸浅色' : '切换墨夜深色', style: const TextStyle(fontSize: 13))),
                ],
                child: SizedBox(
                  width: 30,
                  height: 30,
                  child: Icon(Icons.more_horiz, size: 19, color: muted),
                ),
              ),
            ],
            bottom: LinearProgressIndicator(
              value: progress,
              minHeight: 1.5,
              backgroundColor: Colors.transparent,
            ),
          ),

          // Full-bleed paper manuscript canvas
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _titleCtrl,
                  style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700, color: ink, letterSpacing: -0.2),
                  decoration: InputDecoration(
                    filled: false,
                    hintText: '输入章节标题…',
                    hintStyle: TextStyle(fontSize: 18, fontWeight: FontWeight.w500, color: muted.withAlpha(140)),
                    contentPadding: const EdgeInsets.fromLTRB(18, 16, 18, 6),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                  ),
                ),
                // Minimal inline collapsible outline row (zero heavy box)
                InkWell(
                  onTap: () => setState(() => _phoneOutlineExpanded = !_phoneOutlineExpanded),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
                    child: Row(
                      children: [
                        Icon(Icons.notes_rounded, size: 13.5, color: muted.withAlpha(170)),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _outlineCtrl.text.trim().isNotEmpty
                                ? _outlineCtrl.text.trim().replaceAll('\n', ' ')
                                : '添加本章细纲 / 爽点目标…',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: muted),
                          ),
                        ),
                        Icon(
                          _phoneOutlineExpanded ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
                          size: 16,
                          color: muted,
                        ),
                      ],
                    ),
                  ),
                ),
                if (_phoneOutlineExpanded)
                  Container(
                    height: 100,
                    margin: const EdgeInsets.fromLTRB(18, 2, 18, 8),
                    decoration: BoxDecoration(
                      color: canvas,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: TextField(
                      controller: _outlineCtrl,
                      maxLines: null,
                      expands: true,
                      textAlignVertical: TextAlignVertical.top,
                      style: TextStyle(fontSize: 12.5, height: 1.55, color: ink),
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        filled: false,
                        hintText: '输入本章剧情节拍、冲突与章末钩子…',
                        hintStyle: TextStyle(fontSize: 12, color: muted),
                        contentPadding: const EdgeInsets.all(10),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                      ),
                    ),
                  ),
                Divider(height: 0.6, thickness: 0.6, indent: 18, endIndent: 18, color: border),
                Expanded(
                  child: TextField(
                    controller: _draftCtrl,
                    scrollController: _draftScrollCtrl,
                    maxLines: null,
                    expands: true,
                    textAlignVertical: TextAlignVertical.top,
                    style: TextStyle(fontSize: _editorFontSize, height: 1.92, color: ink, letterSpacing: 0.2),
                    decoration: InputDecoration(
                      filled: false,
                      contentPadding: const EdgeInsets.fromLTRB(18, 14, 18, 24),
                      hintText: '开始写作，或轻点右下角「AI 写作」流式续写…',
                      hintStyle: TextStyle(fontSize: 14, color: muted.withAlpha(140)),
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
              ],
            ),
          ),

          // Minimalist 44px docked writer utility bar
          Container(
            height: 46,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: surface,
              border: Border(top: BorderSide(color: border, width: 0.7)),
            ),
            child: Row(
              children: [
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: _openPhoneChapterSheet,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.format_list_bulleted_rounded, size: 17, color: ink),
                        const SizedBox(width: 4),
                        Text('目录', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: ink)),
                      ],
                    ),
                  ),
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: _openPhoneRagBasketPage,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.bookmarks_outlined, size: 16, color: ink),
                        const SizedBox(width: 4),
                        Text(
                          _basket.isEmpty ? '参考篮' : '参考(${_basket.length})',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: ink),
                        ),
                      ],
                    ),
                  ),
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: _showCheckDialog,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.shield_outlined, size: 16, color: AppTheme.emeraldAccent),
                        const SizedBox(width: 4),
                        Text('体检', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: ink)),
                      ],
                    ),
                  ),
                ),
                const Spacer(),
                EditorialPillButton(
                  label: _generating ? '停止生成' : 'AI 写作',
                  icon: _generating ? Icons.stop_rounded : Icons.auto_awesome,
                  primary: true,
                  accentColor: _generating ? AppTheme.dangerRose : null,
                  onTap: _generating ? _runGenerate : _openPhoneAiComposeSheet,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLeftPane() {
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);
    final card = AppTheme.cardOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final secondaryInk = AppTheme.secondaryInkOf(context);
    final muted = AppTheme.mutedOf(context);
    return Container(
      color: surface,
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<int>(
            initialValue: _project?.id,
            isExpanded: true,
            decoration: const InputDecoration(labelText: '当前作品'),
            items: _projects
                .where((p) => p.id != null)
                .map(
                  (p) => DropdownMenuItem<int>(
                    value: p.id!,
                    child: Text('《${p.title}》', overflow: TextOverflow.ellipsis, maxLines: 1),
                  ),
                )
                .toList(),
            onChanged: (val) {
              widget.onSelectProject(val);
              _loadProjects();
            },
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  '章节目录 (${_chapters.length})',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ink),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TextButton.icon(
                onPressed: _createChapter,
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: const Icon(Icons.add, size: 16),
                label: const Text('新章', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          SizedBox(
            height: 160,
            child: _chapters.isEmpty
                ? Center(child: Text('暂无章节', style: TextStyle(fontSize: 12, color: muted)))
                : ListView.builder(
                    itemCount: _chapters.length,
                    itemBuilder: (ctx, i) {
                      final ch = _chapters[i];
                      final selected = _activeChapter?.id == ch.id;
                      return ListTile(
                        dense: true,
                        selected: selected,
                        selectedTileColor: card,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                        title: Text(
                          ch.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                            color: selected ? ink : secondaryInk,
                          ),
                        ),
                        trailing: Text('${ch.wordCount}字', style: TextStyle(fontSize: 11, color: muted)),
                        onTap: () => setState(() => _selectChapter(ch)),
                      );
                    },
                  ),
          ),
          Divider(color: border),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _ragQueryCtrl,
                  decoration: const InputDecoration(hintText: '检索本地 RAG 参考片段...'),
                  style: const TextStyle(fontSize: 12),
                  onSubmitted: (_) => _searchRag(),
                ),
              ),
              const SizedBox(width: 6),
              IconButton.filled(
                onPressed: _searchingRag ? null : _searchRag,
                icon: const Icon(Icons.search, size: 18),
              ),
            ],
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 30,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: WebnovelEngine.searchDimensions.map((d) {
                final active = _searchDimension == d.key;
                return Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: ChoiceChip(
                    label: Text(d.label, style: const TextStyle(fontSize: 10)),
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    selected: active,
                    onSelected: (_) => setState(() => _searchDimension = d.key),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: _ragResults.isEmpty
                ? Center(
                    child: Text(
                      '输入关键词检索拆书切片，点击加入参考篮',
                      style: TextStyle(fontSize: 11, color: muted),
                      textAlign: TextAlign.center,
                    ),
                  )
                : ListView.separated(
                    itemCount: _ragResults.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 6),
                    itemBuilder: (ctx, i) {
                      final item = _ragResults[i];
                      final inBasket = _basket.any((b) => b.id == item.id);
                      return InkWell(
                        onTap: () {
                          setState(() {
                            if (inBasket) {
                              _basket.removeWhere((b) => b.id == item.id);
                            } else {
                              _basket.add(item);
                            }
                          });
                        },
                        borderRadius: BorderRadius.circular(10),
                        child: Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: inBasket ? ink : border,
                            ),
                            color: inBasket ? card : canvas,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '《${item.bookTitle}》${item.chapterTitle}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: ink),
                                    ),
                                  ),
                                  Icon(
                                    inBasket ? Icons.check_circle : Icons.add_circle_outline,
                                    size: 15,
                                    color: inBasket ? ink : muted,
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text(
                                item.summary.isNotEmpty ? item.summary : item.content,
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11, color: secondaryInk, height: 1.45),
                              ),
                              if (item.dimensions.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Wrap(
                                  spacing: 4,
                                  runSpacing: 4,
                                  children: item.dimensions.values
                                      .take(3)
                                      .map(
                                        (dv) => Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                          decoration: BoxDecoration(
                                            borderRadius: BorderRadius.circular(4),
                                            color: surface,
                                            border: Border.all(color: border),
                                          ),
                                          child: Text(
                                            dv,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(fontSize: 9, color: muted),
                                          ),
                                        ),
                                      )
                                      .toList(),
                                ),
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
  }

  Widget _buildCenterEditor({required bool isPad}) {
    final cleanCount = WebnovelEngine.countCleanChars(_draftCtrl.text);
    final progress = (_targetWords > 0) ? (cleanCount / _targetWords).clamp(0.0, 1.0) : 0.0;
    final theme = Theme.of(context);
    return Container(
      color: theme.scaffoldBackgroundColor,
      padding: EdgeInsets.symmetric(horizontal: isPad ? 18 : 10, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('$cleanCount / $_targetWords 字', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: '缩小字号',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                    icon: const Icon(Icons.text_decrease, size: 15),
                    onPressed: () => setState(() => _editorFontSize = (_editorFontSize - 1).clamp(13.5, 20.5)),
                  ),
                  IconButton(
                    tooltip: '放大字号',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                    icon: const Icon(Icons.text_increase, size: 15),
                    onPressed: () => setState(() => _editorFontSize = (_editorFontSize + 1).clamp(13.5, 20.5)),
                  ),
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  OutlinedButton.icon(
                    onPressed: () {
                      setState(() => _zenMode = !_zenMode);
                      widget.onZenModeChanged(_zenMode);
                    },
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      minimumSize: Size.zero,
                    ),
                    icon: Icon(_zenMode ? Icons.fullscreen_exit : Icons.fullscreen, size: 16),
                    label: Text(_zenMode ? '退出禅模式' : '禅模式', style: const TextStyle(fontSize: 12)),
                  ),
                  OutlinedButton.icon(
                    onPressed: () {
                      setState(() {
                        _draftCtrl.text = WebnovelEngine.formatWebnovelProse(_draftCtrl.text);
                      });
                      _showSnack('已完成网文标准排版');
                    },
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      minimumSize: Size.zero,
                    ),
                    icon: const Icon(Icons.format_align_left, size: 16),
                    label: const Text('排版', style: TextStyle(fontSize: 12)),
                  ),
                  OutlinedButton.icon(
                    onPressed: _showCheckDialog,
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      minimumSize: Size.zero,
                    ),
                    icon: const Icon(Icons.shield_outlined, size: 16, color: AppTheme.emeraldAccent),
                    label: const Text('体检', style: TextStyle(fontSize: 12)),
                  ),
                  FilledButton.icon(
                    onPressed: _saveChapter,
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      minimumSize: Size.zero,
                    ),
                    icon: const Icon(Icons.save, size: 16),
                    label: const Text('保存', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _titleCtrl,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            decoration: const InputDecoration(hintText: '章节标题（如：第1章 边陲武馆）'),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              const Expanded(
                child: Text('本章细纲 / 节拍骨架（可拖拽下沿调节高度）', style: TextStyle(fontSize: 11, color: Colors.grey), overflow: TextOverflow.ellipsis),
              ),
              TextButton(
                onPressed: () => setState(() => _outlineHeight = _outlineHeight >= 150 ? 76 : 190),
                style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6), minimumSize: Size.zero),
                child: Text(_outlineHeight >= 150 ? '收起' : '展开', style: const TextStyle(fontSize: 11)),
              ),
            ],
          ),
          SizedBox(
            height: _outlineHeight,
            child: TextField(
              controller: _outlineCtrl,
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              style: const TextStyle(fontSize: 12),
              decoration: const InputDecoration(hintText: '本章细纲 / 爽点目标（可选）'),
            ),
          ),
          GestureDetector(
            onVerticalDragUpdate: (d) {
              setState(() {
                _outlineHeight = (_outlineHeight + d.delta.dy).clamp(56.0, 320.0);
              });
            },
            child: Container(
              height: 12,
              alignment: Alignment.center,
              child: Container(
                width: 44,
                height: 3,
                decoration: BoxDecoration(
                  color: AppTheme.borderOf(context),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 2.5,
              backgroundColor: theme.dividerColor,
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: TextField(
              controller: _draftCtrl,
              scrollController: _draftScrollCtrl,
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              style: TextStyle(fontSize: _editorFontSize, height: 1.85),
              decoration: InputDecoration(
                filled: true,
                fillColor: theme.colorScheme.surface,
                contentPadding: const EdgeInsets.all(16),
                hintText: '在这里开始本地码字，或右侧选择平台流派后让 AI 续写...',
                alignLabelWithHint: true,
              ),
              onChanged: (_) => setState(() {}),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRightPane() {
    final surface = AppTheme.surfaceOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    return Container(
      color: surface,
      padding: const EdgeInsets.all(12),
      child: ListView(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '参考片段篮 (${_basket.length})',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ink),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (_basket.isNotEmpty)
                TextButton(
                  onPressed: () => setState(() => _basket.clear()),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: Size.zero,
                  ),
                  child: const Text('清空', style: TextStyle(fontSize: 11)),
                ),
            ],
          ),
          if (_basket.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text('从左侧检索并点击加入参考片段', style: TextStyle(fontSize: 11, color: muted)),
            )
          else
            ..._basket.map(
              (b) => Card(
                margin: const EdgeInsets.only(bottom: 6),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '《${b.bookTitle}》${b.chapterTitle}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 14),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: () => setState(() => _basket.removeWhere((x) => x.id == b.id)),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          Divider(color: border),
          DropdownButtonFormField<PlatformStyle>(
            initialValue: _platformStyle,
            isExpanded: true,
            decoration: const InputDecoration(labelText: '平台流派预设'),
            items: PlatformStyle.values
                .map(
                  (ps) => DropdownMenuItem(
                    value: ps,
                    child: Text('${ps.label} · ${ps.desc}', overflow: TextOverflow.ellipsis, maxLines: 1),
                  ),
                )
                .toList(),
            onChanged: (v) {
              if (v != null) setState(() => _platformStyle = v);
            },
          ),
          const SizedBox(height: 10),
          const Text('生成模式', style: TextStyle(fontSize: 12, color: Colors.grey)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final entry in const [
                ('expand_outline', '按章纲扩写'),
                ('continue', '接续草稿'),
                ('imitate_style', '仿写桥段'),
                ('beat_sheet', '节拍骨架'),
              ])
                ChoiceChip(
                  label: Text(entry.$2, style: const TextStyle(fontSize: 11)),
                  selected: _mode == entry.$1,
                  onSelected: (_) => setState(() => _mode = entry.$1),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(child: Text('目标字数', style: TextStyle(fontSize: 12, color: muted))),
              Text('$_targetWords 字', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ink)),
            ],
          ),
          Slider(
            value: _targetWords.toDouble(),
            min: 500,
            max: 4000,
            divisions: 7,
            onChanged: (v) => setState(() => _targetWords = v.round()),
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('注入世界观设定', style: TextStyle(fontSize: 12)),
            value: _includeWorldBible,
            onChanged: (v) => setState(() => _includeWorldBible = v),
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('注入人物卡与关系网', style: TextStyle(fontSize: 12)),
            value: _includeCharacters,
            onChanged: (v) => setState(() => _includeCharacters = v),
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('注入分场景文风指纹', style: TextStyle(fontSize: 12)),
            value: _includeStyleFingerprint,
            onChanged: (v) => setState(() => _includeStyleFingerprint = v),
          ),
          if (_includeStyleFingerprint)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: DropdownButtonFormField<String>(
                initialValue: _styleScene,
                isDense: true,
                decoration: const InputDecoration(
                  labelText: '当前文风场景',
                  isDense: true,
                ),
                items: const [
                  DropdownMenuItem(value: 'auto', child: Text('自动匹配（按章纲/指令）', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'battle', child: Text('战斗 / 打斗交锋', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'dialogue', child: Text('群像对话 / 交锋', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'thrill', child: Text('装逼打脸 / 爆发', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'daily', child: Text('日常过渡 / 发育', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'suspense', child: Text('悬疑诡异 / 铺垫', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'scene', child: Text('环境 / 场景描写', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: 'global', child: Text('仅全局基础与禁忌', style: TextStyle(fontSize: 12))),
                ],
                onChanged: (v) => setState(() => _styleScene = v ?? 'auto'),
              ),
            ),
          const SizedBox(height: 6),
          TextField(
            controller: _instructionCtrl,
            maxLines: 3,
            style: const TextStyle(fontSize: 12),
            decoration: const InputDecoration(hintText: '附加写作指令（例如：主角在拍卖会反杀，保持克制压迫感）'),
          ),
          const SizedBox(height: 10),
          FilledButton.icon(
            onPressed: _runGenerate,
            style: _generating
                ? FilledButton.styleFrom(
                    backgroundColor: const Color(0xFFE11D48),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  )
                : FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
            icon: Icon(_generating ? Icons.stop : Icons.auto_awesome, size: 18),
            label: Text(_generating ? '停止生成' : 'AI 流式生成正文'),
          ),
        ],
      ),
    );
  }
}
