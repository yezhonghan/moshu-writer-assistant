import 'dart:async';
import 'package:flutter/material.dart';
import '../../models/app_models.dart';
import '../../services/llm_client_service.dart';
import '../../services/local_db_service.dart';
import '../../services/object_storage_service.dart';
import '../../services/remote_db_service.dart';
import '../../services/storage_export_service.dart';
import '../../services/asset_structure_parser.dart';
import '../../services/webnovel_engine.dart';
import '../theme/app_theme.dart';
import '../widgets/adaptive_shell.dart';
import '../widgets/discovery_detail_views.dart';
import '../widgets/asset_structure_views.dart';
import '../widgets/editorial_ui_kit.dart';

class WriterWorkbenchScreen extends StatefulWidget {
  final int? activeProjectId;
  final int? targetChapterNum;
  final ValueChanged<int?> onSelectProject;
  final ValueChanged<bool> onZenModeChanged;

  const WriterWorkbenchScreen({
    super.key,
    required this.activeProjectId,
    this.targetChapterNum,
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
  bool _serifMode = false;
  bool _sepiaPaper = false;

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
  Stopwatch? _genSw;
  int? _genFirstTokMs;
  int _genChars = 0;
  Timer? _speedTicker;
  String _liveSpeedText = '';
  String _compactSpeedText = '';

  static Future<void>? _pendingFlush;
  Future<void>? _saveInFlight;
  Timer? _autoSaveTimer;
  bool _dirty = false;
  bool _suppressDirtyTracking = false;

  static bool _hasEditableChapterContent(String title, String outline, String draft) =>
      title.trim().isNotEmpty || outline.trim().isNotEmpty || draft.trim().isNotEmpty;

  void _markDirtyForAutoSave() {
    if (_suppressDirtyTracking) return;
    final ch = _activeChapter;
    if (ch != null &&
        _titleCtrl.text == ch.title &&
        _outlineCtrl.text == ch.outline &&
        _draftCtrl.text == ch.content) {
      _dirty = false;
      _autoSaveTimer?.cancel();
      return;
    }
    _dirty = true;
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 900), () {
      _persistCurrentChapterToLocalDb(showSnackOnSuccess: false, includeCloudAndExport: false);
    });
  }

  Future<void> _flushSnapshotToDb({
    required int? projectId,
    required Chapter? chapter,
    required String title,
    required String outline,
    required String draft,
  }) async {
    if (projectId == null) return;
    if (chapter == null) {
      if (!_hasEditableChapterContent(title, outline, draft)) return;
      final existing = await _db.listChapters(projectId);
      final nextNum = existing.isEmpty ? 1 : existing.last.chapterNum + 1;
      final now = DateTime.now().toIso8601String().substring(0, 19);
      await _db.createChapter(
        Chapter(
          projectId: projectId,
          chapterNum: nextNum,
          title: title.trim().isEmpty ? '第$nextNum章' : title.trim(),
          outline: outline,
          content: draft,
          updatedAt: now,
        ),
      );
      return;
    }
    final cleanTitle = title.trim().isEmpty ? chapter.title : title.trim();
    if (cleanTitle == chapter.title && outline == chapter.outline && draft == chapter.content) {
      return;
    }
    final now = DateTime.now().toIso8601String().substring(0, 19);
    await _db.updateChapter(
      chapter.copyWith(
        title: cleanTitle,
        outline: outline,
        content: draft,
        updatedAt: now,
      ),
    );
  }

  void _scheduleDisposeFlush({
    required int? projectId,
    required Chapter? Function() resolveChapter,
    required String title,
    required String outline,
    required String draft,
    Future<void>? waitFor,
  }) {
    final prev = _pendingFlush;
    _pendingFlush = () async {
      if (waitFor != null) {
        try {
          await waitFor;
        } catch (_) {}
      }
      if (prev != null) {
        try {
          await prev;
        } catch (_) {}
      }
      try {
        await _flushSnapshotToDb(
          projectId: projectId,
          chapter: resolveChapter(),
          title: title,
          outline: outline,
          draft: draft,
        );
      } catch (_) {}
    }();
  }

  @override
  void initState() {
    super.initState();
    _titleCtrl.addListener(_markDirtyForAutoSave);
    _outlineCtrl.addListener(_markDirtyForAutoSave);
    _draftCtrl.addListener(_markDirtyForAutoSave);
    ObjectStorageService.instance.syncRevision.addListener(_onCloudSyncUpdated);
    final pending = _pendingFlush;
    if (pending != null) {
      pending.whenComplete(() {
        if (mounted) _loadProjects();
      });
    } else {
      _loadProjects();
    }
  }

  void _onCloudSyncUpdated() {
    if (mounted && !_dirty && !_generating) {
      _loadProjects();
    }
  }

  @override
  void didUpdateWidget(covariant WriterWorkbenchScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeProjectId != widget.activeProjectId &&
        (widget.activeProjectId == null || _project?.id != widget.activeProjectId)) {
      if (_dirty &&
          _project?.id != null &&
          (_activeChapter != null ||
              _hasEditableChapterContent(_titleCtrl.text, _outlineCtrl.text, _draftCtrl.text))) {
        _dirty = false;
        _autoSaveTimer?.cancel();
        _scheduleDisposeFlush(
          projectId: _project?.id,
          resolveChapter: () => _activeChapter,
          title: _titleCtrl.text,
          outline: _outlineCtrl.text,
          draft: _draftCtrl.text,
          waitFor: _saveInFlight,
        );
        final pending = _pendingFlush;
        if (pending != null) {
          pending.whenComplete(() {
            if (mounted) _loadProjects();
          });
          return;
        }
      }
      _loadProjects();
    }
  }

  @override
  void dispose() {
    ObjectStorageService.instance.syncRevision.removeListener(_onCloudSyncUpdated);
    _streamSub?.cancel();
    _speedTicker?.cancel();
    _speedTicker = null;
    _autoSaveTimer?.cancel();
    if (_dirty &&
        _project?.id != null &&
        (_activeChapter != null ||
            _hasEditableChapterContent(_titleCtrl.text, _outlineCtrl.text, _draftCtrl.text))) {
      _dirty = false;
      _scheduleDisposeFlush(
        projectId: _project?.id,
        resolveChapter: () => _activeChapter,
        title: _titleCtrl.text,
        outline: _outlineCtrl.text,
        draft: _draftCtrl.text,
        waitFor: _saveInFlight,
      );
    }
    _titleCtrl.dispose();
    _outlineCtrl.dispose();
    _draftCtrl.dispose();
    _draftScrollCtrl.dispose();
    _ragQueryCtrl.dispose();
    _instructionCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadProjects({int? targetProjectIdOverride}) async {
    final list = await _db.listProjects();
    if (!mounted) return;
    final desiredId = targetProjectIdOverride ?? widget.activeProjectId;
    NovelProject? target;
    if (desiredId != null) {
      for (final p in list) {
        if (p.id == desiredId) target = p;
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
      _suppressDirtyTracking = true;
      try {
        setState(() {
          _chapters = [];
          _activeChapter = null;
          _dirty = false;
          _titleCtrl.text = '';
          _outlineCtrl.text = '';
          _draftCtrl.text = '';
        });
      } finally {
        _suppressDirtyTracking = false;
      }
    }
  }

  Future<void> _loadChapters(int projectId) async {
    final chs = await _db.listChapters(projectId);
    if (!mounted) return;
    Chapter? current;
    if (widget.targetChapterNum != null) {
      for (final c in chs) {
        if (c.chapterNum == widget.targetChapterNum) {
          current = c;
          break;
        }
      }
    }
    current ??= chs.isNotEmpty ? chs.last : null;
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

  Future<void> _persistCurrentChapterToLocalDb({
    bool showSnackOnSuccess = true,
    bool includeCloudAndExport = true,
  }) async {
    _autoSaveTimer?.cancel();
    if (_saveInFlight != null) {
      await _saveInFlight;
    }
    final completer = Completer<void>();
    _saveInFlight = completer.future;
    try {
      final snapshotTitle = _titleCtrl.text;
      final snapshotOutline = _outlineCtrl.text;
      final snapshotDraft = _draftCtrl.text;
      if (_activeChapter == null) {
        if (_project?.id == null) {
          if (showSnackOnSuccess) _showSnack('请先立项后再保存章节');
          return;
        }
        if (!showSnackOnSuccess &&
            !_hasEditableChapterContent(snapshotTitle, snapshotOutline, snapshotDraft)) {
          return;
        }
        final existing = await _db.listChapters(_project!.id!);
        final nextNum = existing.isEmpty ? 1 : existing.last.chapterNum + 1;
        final now = DateTime.now().toIso8601String().substring(0, 19);
        final created = await _db.createChapter(
          Chapter(
            projectId: _project!.id!,
            chapterNum: nextNum,
            title: snapshotTitle.trim().isEmpty ? '第$nextNum章' : snapshotTitle.trim(),
            outline: snapshotOutline,
            content: snapshotDraft,
            updatedAt: now,
          ),
        );
        _activeChapter = created;
        _chapters = [...existing, created];
        final unchangedSinceSnapshot =
            _titleCtrl.text == snapshotTitle &&
            _outlineCtrl.text == snapshotOutline &&
            _draftCtrl.text == snapshotDraft;
        _dirty = !unchangedSinceSnapshot;
        if (mounted) {
          if (showSnackOnSuccess && snapshotTitle.trim().isEmpty) {
            _suppressDirtyTracking = true;
            try {
              setState(() => _titleCtrl.text = created.title);
            } finally {
              _suppressDirtyTracking = false;
            }
          } else {
            setState(() {});
          }
        }
      } else {
        final now = DateTime.now().toIso8601String().substring(0, 19);
        final updated = _activeChapter!.copyWith(
          title: snapshotTitle.trim().isEmpty ? _activeChapter!.title : snapshotTitle.trim(),
          outline: snapshotOutline,
          content: snapshotDraft,
          updatedAt: now,
        );
        await _db.updateChapter(updated);
        _activeChapter = updated;
        final idx = _chapters.indexWhere((c) => c.id == updated.id);
        if (idx >= 0) _chapters[idx] = updated;
        final unchangedSinceSnapshot =
            _titleCtrl.text == snapshotTitle &&
            _outlineCtrl.text == snapshotOutline &&
            _draftCtrl.text == snapshotDraft;
        _dirty = !unchangedSinceSnapshot;
      }
      if (includeCloudAndExport && _project?.id != null) {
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
      if (showSnackOnSuccess) _showSnack('已保存至本地数据库');
    } finally {
      _saveInFlight = null;
      if (!completer.isCompleted) completer.complete();
    }
  }

  Future<void> _saveChapter() => _persistCurrentChapterToLocalDb(
        showSnackOnSuccess: true,
        includeCloudAndExport: true,
      );

  Future<void> _switchToChapterSafely(Chapter ch) async {
    if (_dirty && _activeChapter != null && _activeChapter!.id != ch.id) {
      await _persistCurrentChapterToLocalDb(showSnackOnSuccess: false, includeCloudAndExport: false);
    }
    if (!mounted) return;
    _suppressDirtyTracking = true;
    try {
      setState(() => _selectChapter(ch));
      _dirty = false;
    } finally {
      _suppressDirtyTracking = false;
    }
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

  void _refreshLiveSpeed() {
    final sw = _genSw;
    if (sw == null) return;
    final elapsedMs = sw.elapsedMilliseconds;
    final secText = '${(elapsedMs / 1000).toStringAsFixed(1)}s';
    if (_genChars <= 0 || _genFirstTokMs == null) {
      _liveSpeedText = '等待首字 $secText';
      _compactSpeedText = secText;
      return;
    }
    final decodeMs = elapsedMs - _genFirstTokMs!;
    final decodeSec = decodeMs > 250 ? decodeMs / 1000.0 : 0.25;
    final cps = _genChars / decodeSec;
    final tps = cps * 0.75; // 统一口径：与 Web streamSpeed.ts 及后端 llm_service.py 一致（tok/s ≈ 字/s × 0.75）
    _liveSpeedText =
        '${cps.toStringAsFixed(1)}字/s · ≈${tps.toStringAsFixed(1)} tok/s · $secText';
    _compactSpeedText = '${cps.toStringAsFixed(0)}字/s · ≈${tps.toStringAsFixed(0)}t/s';
  }

  void _stopLiveSpeedTracking() {
    _speedTicker?.cancel();
    _speedTicker = null;
    _genSw?.stop();
  }

  Future<void> _runGenerate() async {
    if (_generating) {
      await _streamSub?.cancel();
      _stopLiveSpeedTracking();
      setState(() => _generating = false);
      return;
    }
    final settings = await _db.getSettings();
    final volMemories = _project?.id != null ? await _db.listVolumeMemories(_project!.id!) : <VolumeMemory>[];
    // Assemble L1 immediate continuity: summaries of up to 3 preceding chapters + last 800 chars of immediately preceding chapter
    String prevSummaries = '';
    String prevChapterTail = '';
    final avoidPhrases = <String>[];
    final curChNum = _activeChapter?.chapterNum;
    if (curChNum != null && _chapters.isNotEmpty) {
      final earlier = _chapters.where((c) => c.chapterNum < curChNum).toList()
        ..sort((a, b) => a.chapterNum.compareTo(b.chapterNum));
      if (earlier.isNotEmpty) {
        final recent3 = earlier.length > 3 ? earlier.sublist(earlier.length - 3) : earlier;
        final sumLines = <String>[];
        for (final pc in recent3) {
          if (pc.summary.trim().isNotEmpty) {
            sumLines.add('第${pc.chapterNum}章《${pc.title}》：${pc.summary.trim()}');
          }
        }
        prevSummaries = sumLines.join('\n');
        final immediate = earlier.last;
        if (immediate.content.trim().isNotEmpty) {
          prevChapterTail = immediate.content.trim();
          avoidPhrases.addAll(
            WebnovelEngine.extractOverusedPhrasesLocal(immediate.content, minCount: 3, maxItems: 5),
          );
        }
      }
    }
    if (_draftCtrl.text.trim().isNotEmpty) {
      final draftAvoid = WebnovelEngine.extractOverusedPhrasesLocal(_draftCtrl.text, minCount: 3, maxItems: 5);
      for (final p in draftAvoid) {
        if (!avoidPhrases.contains(p)) avoidPhrases.add(p);
      }
    }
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
      prevSummaries: prevSummaries,
      prevChapterTail: prevChapterTail,
      avoidPhrases: avoidPhrases.take(8).toList(),
      exampleSeed: curChNum ?? 1,
    );

    final isBeatMode = _mode == 'beat_sheet';
    final targetCtrl = isBeatMode ? _outlineCtrl : _draftCtrl;
    if (isBeatMode) {
      setState(() {
        _phoneOutlineExpanded = true;
        if (_outlineHeight < 180) _outlineHeight = 190;
      });
    }
    if (targetCtrl.text.isNotEmpty && !targetCtrl.text.endsWith('\n')) {
      final seeded = '${targetCtrl.text}\n\n';
      targetCtrl.value = TextEditingValue(
        text: seeded,
        selection: TextSelection.collapsed(offset: seeded.length),
      );
    }

    _speedTicker?.cancel();
    _genSw = Stopwatch()..start();
    _genFirstTokMs = null;
    _genChars = 0;
    _refreshLiveSpeed();
    _speedTicker = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!mounted || !_generating) return;
      setState(_refreshLiveSpeed);
    });
    setState(() {
      _generating = true;
    });

    final effectiveScene = _styleScene == 'auto'
        ? WebnovelEngine.inferStyleScene('${_outlineCtrl.text}\n${_instructionCtrl.text}')
        : _styleScene;
    final sampling = WebnovelEngine.getSceneSamplingParams(effectiveScene);

    final genScene = switch (_mode) {
      'expand_outline' => 'writer.generate_expand_outline',
      'continue' => 'writer.generate_continue',
      'beat_sheet' => 'writer.generate_beat_sheet',
      'rewrite' => 'writer.generate_rewrite',
      _ => 'writer.generate',
    };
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
          scene: genScene,
          sceneDetail: '$_mode ($effectiveScene)',
        )
        .listen(
      (token) {
        if (!mounted) return;
        final sw = _genSw;
        if (sw != null && _genFirstTokMs == null && token.isNotEmpty) {
          _genFirstTokMs = sw.elapsedMilliseconds;
        }
        _genChars += token.length;
        final nextText = '${targetCtrl.text}$token';
        _dirty = true;
        setState(() {
          _refreshLiveSpeed();
          targetCtrl.value = TextEditingValue(
            text: nextText,
            selection: TextSelection.collapsed(offset: nextText.length),
          );
        });
      },
      onError: (err) {
        if (!mounted) return;
        _stopLiveSpeedTracking();
        setState(() => _generating = false);
        _showSnack('生成失败: $err');
      },
      onDone: () async {
        _stopLiveSpeedTracking();
        _refreshLiveSpeed();
        if (mounted) {
          setState(() => _generating = false);
        }
        await _persistCurrentChapterToLocalDb(showSnackOnSuccess: false, includeCloudAndExport: false);
        if (!mounted) return;
        if (isBeatMode) {
          _showSnack('节拍骨架已写入「本章细纲」并自动保存');
          return;
        }
        // Instant zero-cost local De-AI 4.0 health check (<1ms) with one-tap refine shortcut
        final deAi = WebnovelEngine.runDeAiCheck(_draftCtrl.text);
        final needsCheck = deAi.score < 82 || deAi.hits.isNotEmpty;
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              needsCheck
                  ? '生成完成并已保存 · 去AI体检 ${deAi.score}分（命中 ${deAi.hits.length} 处套壳）'
                  : '生成完成并已保存 · 去AI体检 ${deAi.score}分（状态良好）',
            ),
            duration: Duration(seconds: needsCheck ? 5 : 3),
            action: needsCheck
                ? SnackBarAction(
                    label: '一键体检',
                    onPressed: _showCheckDialog,
                  )
                : null,
          ),
        );
      },
      cancelOnError: true,
    );
  }

  void _showCheckDialog() async {
    final settings = await _db.getSettings();
    final deAi = WebnovelEngine.runDeAiCheck(_draftCtrl.text);
    final comp = WebnovelEngine.runComplianceCheck(
      _draftCtrl.text,
      enabled: settings.complianceEnabled,
      worldBible: _project?.worldBible ?? '',
    );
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
      bodyBuilder: (ctx, _) => Container(
        color: AppTheme.canvasOf(ctx),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              EditorialCard(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text('综合网感体检', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppTheme.inkOf(ctx))),
                        const Spacer(),
                        EditorialBadge(
                          label: comp.passed ? '风控通过' : '风控预警 ${comp.hits.length} 处',
                          color: comp.passed ? AppTheme.emeraldAccent : AppTheme.dangerRose,
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        EditorialBadge(label: '网感分 ${deAi.score}/100', color: scoreColor),
                        EditorialBadge(label: '净字数 ${deAi.totalChars}'),
                        EditorialBadge(label: '均句 ${deAi.avgSentenceLen}字 (σ=${deAi.sentenceLenStd})'),
                        EditorialBadge(label: '短段 ${(deAi.shortParaRatio * 100).round()}% · 对话 ${(deAi.dialogueRatio * 100).round()}%'),
                      ],
                    ),
                  ],
                ),
              ),
              if (!hasAnyIssue)
                EditorialCard(
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    children: [
                      const Icon(Icons.verified_outlined, size: 18, color: AppTheme.emeraldAccent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '未检测到常见 AI 套话、结构排比隐患或敏感词，行文自然！',
                          style: TextStyle(fontSize: 12.5, height: 1.5, color: AppTheme.inkOf(ctx)),
                        ),
                      ),
                    ],
                  ),
                )
              else ...[
                if (deAi.structuralWarnings.isNotEmpty)
                  EditorialCard(
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '3.0 文体结构与节奏隐患',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppTheme.inkOf(ctx)),
                        ),
                        const SizedBox(height: 8),
                        ...deAi.structuralWarnings.map(
                          (w) => Padding(
                            padding: const EdgeInsets.only(bottom: 5),
                            child: Text('• $w', style: TextStyle(fontSize: 12.5, height: 1.5, color: AppTheme.secondaryInkOf(ctx))),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (deAi.hits.isNotEmpty)
                  EditorialCard(
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'AI 套壳词与心理直述命中 (${deAi.hits.length})',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppTheme.inkOf(ctx)),
                        ),
                        const SizedBox(height: 8),
                        ...deAi.hits.map(
                          (h) => Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Text('• 第${h.line}行「${h.match}」：${h.tip}', style: TextStyle(fontSize: 12.5, height: 1.5, color: AppTheme.secondaryInkOf(ctx))),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (comp.activePoisonRules.isNotEmpty)
                  EditorialCard(
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '已激活本书毒点避坑红线 (${comp.activePoisonRules.length})',
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: AppTheme.inkOf(ctx)),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: comp.activePoisonRules
                              .map((r) => EditorialBadge(label: r, color: AppTheme.amberAccent))
                              .toList(),
                        ),
                      ],
                    ),
                  ),
                if (comp.hits.isNotEmpty)
                  EditorialCard(
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(12),
                    borderColor: AppTheme.dangerRose.withAlpha(90),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '2026 平台合规 & 毒点红线预警',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppTheme.dangerRose),
                        ),
                        const SizedBox(height: 8),
                        ...comp.hits.map(
                          (h) => Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Text(
                              '• [风控] 第${h.line}行「${h.match}」：${h.tip}',
                              style: const TextStyle(fontSize: 12.5, color: AppTheme.dangerRose, height: 1.5),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
      footerBuilder: (ctx, isDialog) => isDialog
          ? Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
              ],
            )
          : null,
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

  /// Full-screen Chapter Directory (zero bottom nav bar, auto-scrolls active chapter to top of viewport).
  Future<void> _openPhoneChapterSheet() async {
    final searchCtrl = TextEditingController();
    bool reversed = false;
    final activeIdx = _chapters.indexWhere((c) => c.id == _activeChapter?.id);
    const double itemExtent = 60.0;
    final listCtrl = ScrollController(
      initialScrollOffset: activeIdx > 0 ? activeIdx * itemExtent : 0.0,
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
            final ordered = reversed ? _chapters.reversed.toList() : _chapters;
            final shown = q.isEmpty
                ? ordered
                : ordered
                    .where((c) => '${c.title} ${c.outline}'.toLowerCase().contains(q))
                    .toList();

            void jumpToCurrent() {
              final idx = shown.indexWhere((c) => c.id == _activeChapter?.id);
              if (idx >= 0 && listCtrl.hasClients) {
                final target = (idx * itemExtent).clamp(0.0, listCtrl.position.maxScrollExtent);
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
                title: Text(
                  '作品与章节目录',
                  style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: ink),
                ),
                actions: [
                  if (_activeChapter != null)
                    TextButton(
                      onPressed: jumpToCurrent,
                      style: TextButton.styleFrom(
                        foregroundColor: accent,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: Size.zero,
                      ),
                      child: const Text('定位当前', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                    ),
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: EditorialPillButton(
                      label: '新建章节',
                      icon: Icons.add_rounded,
                      primary: true,
                      onTap: () async {
                        Navigator.pop(sCtx);
                        await _createChapter();
                      },
                    ),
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
                    child: Column(
                      children: [
                        if (_projects.isNotEmpty) ...[
                          SizedBox(
                            height: 32,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              itemCount: _projects.length,
                              separatorBuilder: (_, __) => const SizedBox(width: 6),
                              itemBuilder: (_, i) {
                                final p = _projects[i];
                                final active = p.id == _project?.id;
                                return GestureDetector(
                                  onTap: () async {
                                    if (p.id == null || active) return;
                                    if (_dirty && _project?.id != null) {
                                      await _persistCurrentChapterToLocalDb(
                                        showSnackOnSuccess: false,
                                        includeCloudAndExport: false,
                                      );
                                    }
                                    widget.onSelectProject(p.id);
                                    await _loadProjects(targetProjectIdOverride: p.id);
                                    if (sCtx.mounted) setPage(() {});
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 11),
                                    alignment: Alignment.center,
                                    decoration: BoxDecoration(
                                      color: active ? ink : card,
                                      borderRadius: BorderRadius.circular(8),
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
                          const SizedBox(height: 8),
                        ],
                        Row(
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
                                    hintText: '搜索章节名或细纲（共 ${_chapters.length} 章）…',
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
                      ],
                    ),
                  ),
                  Divider(height: 0.7, thickness: 0.7, color: border),
                  Expanded(
                    child: shown.isEmpty
                        ? Center(
                            child: EditorialEmptyState(
                              icon: Icons.article_outlined,
                              title: _project == null ? '暂未立项作品' : '暂无章节',
                              message: _project == null ? '请先在底部「项目库」立项一部新小说' : '点击右上角「新建章节」开始码字',
                            ),
                          )
                        : ListView.builder(
                            controller: listCtrl,
                            itemExtent: itemExtent,
                            padding: const EdgeInsets.only(bottom: 24),
                            itemCount: shown.length,
                            itemBuilder: (_, i) {
                              final ch = shown[i];
                              final selected = _activeChapter?.id == ch.id;
                              return InkWell(
                                onTap: () {
                                  Navigator.pop(sCtx);
                                  _switchToChapterSafely(ch);
                                },
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: selected ? AppTheme.accentSoftOf(sCtx) : surface,
                                    border: Border(bottom: BorderSide(color: border, width: 0.6)),
                                  ),
                                  padding: const EdgeInsets.symmetric(horizontal: 14),
                                  child: Row(
                                    children: [
                                      SizedBox(
                                        width: 30,
                                        child: Text(
                                          ch.chapterNum.toString().padLeft(2, '0'),
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                            color: selected ? accent : muted,
                                          ),
                                        ),
                                      ),
                                      Expanded(
                                        child: Column(
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              children: [
                                                Expanded(
                                                  child: Text(
                                                    ch.title,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 13.5,
                                                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                                                      color: selected ? accent : ink,
                                                    ),
                                                  ),
                                                ),
                                                if (selected) ...[
                                                  const SizedBox(width: 6),
                                                  EditorialBadge(label: '当前', color: accent),
                                                ],
                                              ],
                                            ),
                                            if (ch.outline.trim().isNotEmpty) ...[
                                              const SizedBox(height: 2),
                                              Text(
                                                ch.outline.trim(),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(fontSize: 11, color: muted),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Text('${ch.wordCount}字', style: TextStyle(fontSize: 11, color: muted)),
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

  Future<void> _openPhoneRagBasketPage() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (pageCtx) => StatefulBuilder(
          builder: (sCtx, setPage) {
            final surface = AppTheme.surfaceOf(sCtx);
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

            final canvas = AppTheme.canvasOf(sCtx);
            return Scaffold(
              backgroundColor: canvas,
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
                      color: surface,
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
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
                  Container(
                    color: surface,
                    padding: const EdgeInsets.fromLTRB(12, 9, 12, 8),
                    child: Column(
                      children: [
                        Row(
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
                                  controller: _ragQueryCtrl,
                                  style: TextStyle(fontSize: 12.5, color: ink),
                                  onSubmitted: (_) => runSearch(),
                                  decoration: InputDecoration(
                                    hintText: '检索本地 RAG 参考切片…',
                                    hintStyle: TextStyle(fontSize: 12, color: muted),
                                    prefixIcon: Icon(Icons.search, size: 16, color: muted),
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
                            EditorialPillButton(
                              label: _searchingRag ? '检索中' : '检索',
                              primary: true,
                              onTap: _searchingRag ? null : runSearch,
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        SizedBox(
                          height: 30,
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
                                  onSelected: (_) {
                                    setState(() => _searchDimension = d.key);
                                    setPage(() {});
                                  },
                                ),
                              );
                            }).toList(),
                          ),
                        ),
                      ],
                    ),
                  ),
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
                        : ListView.builder(
                            padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
                            itemCount: _ragResults.length,
                            itemBuilder: (_, i) {
                              final item = _ragResults[i];
                              final inBasket = _basket.any((b) => b.id == item.id);
                              final accent = AppTheme.accentOf(sCtx);
                              return EditorialCard(
                                margin: const EdgeInsets.only(bottom: 8),
                                padding: const EdgeInsets.all(12),
                                backgroundColor: inBasket ? AppTheme.accentSoftOf(sCtx) : surface,
                                borderColor: inBasket ? accent : border,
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
                                            style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink),
                                          ),
                                        ),
                                        Icon(
                                          inBasket ? Icons.check_circle_rounded : Icons.add_circle_outline_rounded,
                                          size: 18,
                                          color: inBasket ? accent : muted,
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
                            Text('平台流派 · ${_platformStyle.desc}', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11.5, color: muted, fontWeight: FontWeight.w600)),
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: PlatformStyle.values.map((ps) {
                                return ChoiceChip(
                                  label: Text(ps.label, style: const TextStyle(fontSize: 11.5)),
                                  visualDensity: VisualDensity.compact,
                                  selected: _platformStyle == ps,
                                  onSelected: (_) {
                                    setState(() => _platformStyle = ps);
                                    setSheet(() {});
                                  },
                                );
                              }).toList(),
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
                              Text('文风场景', style: TextStyle(fontSize: 11.5, color: muted, fontWeight: FontWeight.w600)),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: const [
                                  ('auto', '自动匹配'),
                                  ('battle', '战斗交锋'),
                                  ('dialogue', '群像对话'),
                                  ('thrill', '装逼打脸'),
                                  ('daily', '日常发育'),
                                  ('suspense', '悬疑铺垫'),
                                  ('scene', '环境描写'),
                                  ('global', '仅全局'),
                                ].map((item) {
                                  return ChoiceChip(
                                    label: Text(item.$2, style: const TextStyle(fontSize: 11)),
                                    visualDensity: VisualDensity.compact,
                                    selected: _styleScene == item.$1,
                                    onSelected: (_) {
                                      setState(() => _styleScene = item.$1);
                                      setSheet(() {});
                                    },
                                  );
                                }).toList(),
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
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        icon: Icon(
                          Icons.auto_awesome,
                          size: 16,
                          color: AppTheme.isDarkContext(sCtx) ? AppTheme.warmAmber : AppTheme.accentOf(sCtx),
                        ),
                        label: const Text('开始流式生成正文', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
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
    final isDark = AppTheme.isDarkContext(context);
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final accent = AppTheme.accentOf(context);
    final useSepia = _sepiaPaper && !isDark;
    final paperBg = useSepia ? AppTheme.sepiaCard : surface;
    final paperInk = useSepia ? AppTheme.sepiaBody : ink;
    final paperTitleInk = useSepia ? AppTheme.sepiaInk : ink;
    final paperBorder = useSepia ? AppTheme.sepiaBorder : border;

    return Container(
      color: paperBg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PhoneTopBar(
            backgroundColor: useSepia ? AppTheme.sepiaOuter : surface,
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
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              _project?.title ?? '选择作品',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: paperTitleInk, letterSpacing: -0.2),
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(Icons.keyboard_arrow_down_rounded, size: 17, color: muted),
                        ],
                      ),
                    ),
                  ),
            actions: [
              Text(
                '$cleanCount字',
                style: TextStyle(fontSize: 11.5, color: muted, fontWeight: FontWeight.w500),
              ),
              const SizedBox(width: 4),
              TextButton(
                onPressed: _saveChapter,
                style: TextButton.styleFrom(
                  foregroundColor: paperTitleInk,
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('保存', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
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
                  } else if (v == 'serif') {
                    setState(() => _serifMode = !_serifMode);
                  } else if (v == 'sepia') {
                    setState(() => _sepiaPaper = !_sepiaPaper);
                  } else if (v == 'zen') {
                    setState(() => _zenMode = !_zenMode);
                    widget.onZenModeChanged(_zenMode);
                  } else if (v == 'theme') {
                    await showMoshuThemePickerSheet(context);
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'format', child: Text('一键标准排版', style: TextStyle(fontSize: 13))),
                  PopupMenuItem(value: 'serif', child: Text(_serifMode ? '切换清爽黑体' : '切换文学宋体', style: const TextStyle(fontSize: 13))),
                  PopupMenuItem(value: 'sepia', child: Text(_sepiaPaper ? '关闭暖黄稿纸' : '开启暖黄护眼稿纸', style: const TextStyle(fontSize: 13))),
                  PopupMenuItem(value: 'font_inc', child: Text('放大字号（${_editorFontSize.round()}pt）', style: const TextStyle(fontSize: 13))),
                  const PopupMenuItem(value: 'font_dec', child: Text('缩小字号', style: TextStyle(fontSize: 13))),
                  const PopupMenuDivider(),
                  PopupMenuItem(value: 'zen', child: Text(_zenMode ? '退出专注禅模式' : '开启专注禅模式', style: const TextStyle(fontSize: 13))),
                  const PopupMenuItem(value: 'theme', child: Text('切换配色主题…', style: TextStyle(fontSize: 13))),
                ],
                child: SizedBox(
                  width: 28,
                  height: 28,
                  child: Icon(Icons.more_horiz, size: 18, color: muted),
                ),
              ),
            ],
            bottom: LinearProgressIndicator(
              value: progress,
              minHeight: 2,
              backgroundColor: Colors.transparent,
              valueColor: AlwaysStoppedAnimation<Color>(accent),
            ),
          ),

          // Full-bleed paper manuscript canvas — stretches 100% to bottom dock
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _titleCtrl,
                  style: TextStyle(
                    fontSize: 18.5,
                    fontWeight: FontWeight.w700,
                    fontFamily: _serifMode ? 'serif' : null,
                    color: paperTitleInk,
                    letterSpacing: -0.2,
                  ),
                  decoration: InputDecoration(
                    filled: false,
                    hintText: '输入章节标题…',
                    hintStyle: TextStyle(fontSize: 17.5, fontWeight: FontWeight.w500, color: muted.withAlpha(140)),
                    contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                  ),
                ),
                // Minimal inline collapsible outline row (zero wasted chrome)
                InkWell(
                  onTap: () => setState(() => _phoneOutlineExpanded = !_phoneOutlineExpanded),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
                    child: Row(
                      children: [
                        Icon(Icons.notes_rounded, size: 13.5, color: accent.withAlpha(190)),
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
                    height: 92,
                    margin: const EdgeInsets.fromLTRB(16, 2, 16, 6),
                    decoration: BoxDecoration(
                      color: useSepia ? AppTheme.sepiaOuter : canvas,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: paperBorder, width: 0.7),
                    ),
                    child: TextField(
                      controller: _outlineCtrl,
                      maxLines: null,
                      expands: true,
                      textAlignVertical: TextAlignVertical.top,
                      style: TextStyle(fontSize: 12.5, height: 1.5, color: paperInk),
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        filled: false,
                        hintText: '输入本章剧情节拍、冲突与章末钩子…',
                        hintStyle: TextStyle(fontSize: 12, color: muted),
                        contentPadding: const EdgeInsets.all(9),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                      ),
                    ),
                  ),
                Divider(height: 0.6, thickness: 0.6, indent: 16, endIndent: 16, color: paperBorder),
                Expanded(
                  child: TextField(
                    controller: _draftCtrl,
                    scrollController: _draftScrollCtrl,
                    maxLines: null,
                    expands: true,
                    textAlignVertical: TextAlignVertical.top,
                    style: TextStyle(
                      fontSize: _editorFontSize,
                      height: 1.9,
                      fontFamily: _serifMode ? 'serif' : null,
                      color: paperInk,
                      letterSpacing: 0.2,
                    ),
                    decoration: InputDecoration(
                      filled: false,
                      contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                      hintText: '开始写作，或轻点左下角「AI 写作」流式续写…',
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

          // Compact 46px docked writer utility bar (1C ink-black AI CTA with subtle amber sparkle + paper/serif toggle)
          Container(
            height: 46,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: useSepia ? AppTheme.sepiaOuter : surface,
              border: Border(top: BorderSide(color: paperBorder, width: 0.7)),
            ),
            child: Row(
              children: [
                Material(
                  color: _generating ? AppTheme.dangerRose : ink,
                  borderRadius: BorderRadius.circular(8),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: _generating ? _runGenerate : _openPhoneAiComposeSheet,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _generating ? Icons.stop_rounded : Icons.auto_awesome,
                            size: 13.5,
                            color: _generating
                                ? Colors.white
                                : (isDark ? AppTheme.warmAmber : accent),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            _generating ? '停止生成' : 'AI 写作',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: _generating ? Colors.white : AppTheme.onAccentOf(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (_generating && _compactSpeedText.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
                    decoration: BoxDecoration(
                      color: AppTheme.emeraldAccent.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: AppTheme.emeraldAccent.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Text(
                      _compactSpeedText,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: AppTheme.emeraldAccent,
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 4),
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: _openPhoneChapterSheet,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.format_list_bulleted_rounded, size: 15.5, color: paperTitleInk),
                                const SizedBox(width: 3),
                                Text('目录', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: paperTitleInk)),
                              ],
                            ),
                          ),
                        ),
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: _openPhoneRagBasketPage,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.bookmarks_outlined, size: 15, color: paperTitleInk),
                                const SizedBox(width: 3),
                                Text(
                                  _basket.isEmpty ? '参考篮' : '参考(${_basket.length})',
                                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: paperTitleInk),
                                ),
                              ],
                            ),
                          ),
                        ),
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () {
                            String prevDraft = '';
                            if (_activeChapter != null) {
                              final idx = _chapters.indexWhere((c) => c.id == _activeChapter!.id);
                              if (idx > 0) prevDraft = _chapters[idx - 1].content;
                            }
                            final knownNames = _project == null
                                ? const <String>[]
                                : parseCharacterCards(_project!.characterMatrix).map((c) => c.name).toList();
                            final report = extractChapterElements(
                              draft: _draftCtrl.text,
                              outline: _outlineCtrl.text,
                              prevDraft: prevDraft,
                              knownCharacters: knownNames,
                            );
                            showChapterElementsSheet(
                              context: context,
                              chapterTitle: _titleCtrl.text.trim().isEmpty ? '当前章' : _titleCtrl.text.trim(),
                              report: report,
                            );
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.fact_check_outlined, size: 15, color: paperTitleInk),
                                const SizedBox(width: 3),
                                Text('要素', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: paperTitleInk)),
                              ],
                            ),
                          ),
                        ),
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: _showCheckDialog,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.shield_outlined, size: 15, color: AppTheme.emeraldAccent),
                                const SizedBox(width: 3),
                                Text('体检', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: paperTitleInk)),
                              ],
                            ),
                          ),
                        ),
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () {
                            setState(() {
                              if (!_serifMode && !_sepiaPaper) {
                                _serifMode = true;
                                _sepiaPaper = true;
                              } else if (_serifMode && _sepiaPaper) {
                                _sepiaPaper = false;
                              } else {
                                _serifMode = false;
                                _sepiaPaper = false;
                              }
                            });
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.text_fields_rounded,
                                  size: 15,
                                  color: (_serifMode || _sepiaPaper) ? accent : paperTitleInk,
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  _sepiaPaper ? '暖纸·宋' : (_serifMode ? '宋体' : '纸色/宋'),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: (_serifMode || _sepiaPaper) ? FontWeight.w600 : FontWeight.w500,
                                    color: (_serifMode || _sepiaPaper) ? accent : paperTitleInk,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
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
                        onTap: () => _switchToChapterSafely(ch),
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
                  Text('$cleanCount / $_targetWords 字', style: TextStyle(fontSize: 12, color: AppTheme.mutedOf(context))),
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
              Expanded(
                child: Text('本章细纲 / 节拍骨架（可拖拽下沿调节高度）', style: TextStyle(fontSize: 11, color: AppTheme.mutedOf(context)), overflow: TextOverflow.ellipsis),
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
          Text('生成模式', style: TextStyle(fontSize: 12, color: AppTheme.mutedOf(context))),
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
            label: Text(_generating ? '停止生成${_liveSpeedText.isNotEmpty ? ' · $_liveSpeedText' : ''}' : 'AI 流式生成正文'),
          ),
        ],
      ),
    );
  }
}
