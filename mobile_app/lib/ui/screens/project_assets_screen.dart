import 'dart:convert';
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
import '../widgets/asset_structure_views.dart';
import '../widgets/editorial_ui_kit.dart';

class ProjectAssetsScreen extends StatefulWidget {
  final int? activeProjectId;
  final bool initialDetailOpen;
  final ValueChanged<int?> onSelectProject;
  final ValueChanged<int> onJumpToWriter;
  final void Function(int projectId, int? chapterNum)? onJumpToWriterChapter;
  final VoidCallback onOpenFusion;
  final ValueChanged<bool>? onDetailOpenChanged;

  const ProjectAssetsScreen({
    super.key,
    required this.activeProjectId,
    this.initialDetailOpen = false,
    required this.onSelectProject,
    required this.onJumpToWriter,
    this.onJumpToWriterChapter,
    required this.onOpenFusion,
    this.onDetailOpenChanged,
  });

  @override
  State<ProjectAssetsScreen> createState() => _ProjectAssetsScreenState();
}

class _ProjectAssetsScreenState extends State<ProjectAssetsScreen> {
  final _db = LocalDbService.instance;
  final _llm = LlmClientService.instance;
  final _storage = StorageExportService.instance;

  List<NovelProject> _projects = [];
  NovelProject? _project;
  List<Chapter> _chapters = [];
  int _assetTab = 0; // 0: 世界观, 1: 人物卡, 2: 总纲, 3: 分卷细纲, 4: 分场景文风指纹
  final _assetCtrl = TextEditingController();
  final _styleSampleCtrl = TextEditingController();
  final _phoneSearchCtrl = TextEditingController();
  bool _phoneSearchOpen = false;
  bool _phoneDetailOpen = false;
  String _activeStyleScene = 'global';
  String _styleExtractTarget = 'all';
  bool _generatingAsset = false;
  static const _kAssetWebSearchKey = 'ui_web_search_assets';
  bool _assetWebSearch = false;
  bool _assetWebSearchLoaded = false;
  bool _assetPreviewMode = false;
  String _assetViewMode = 'structure'; // 'structure' | 'doc' | 'edit'
  final _assetSearchCtrl = TextEditingController();
  bool _assetSearchOpen = false;
  List<Map<String, dynamic>> _relationOverrides = const [];

  String get _currentAssetTypeKey => switch (_assetTab) {
        0 => 'world',
        1 => 'characters',
        2 => 'total_outline',
        3 => 'volume_outlines',
        _ => 'style_$_activeStyleScene',
      };

  String get _currentAssetLabel => switch (_assetTab) {
        0 => '世界观',
        1 => '人物卡',
        2 => '总纲',
        3 => '分卷细纲',
        _ => '文风指纹',
      };

  Future<void> _setAssetWebSearch(bool value) async {
    if (mounted) setState(() { _assetWebSearch = value; _assetWebSearchLoaded = true; });
    await _db.setSettingValue(_kAssetWebSearchKey, value ? 'true' : 'false');
  }

  Future<void> _loadViewModeAndOverrides() async {
    final mode = await _db.getAssetViewMode(_currentAssetTypeKey, fallback: _assetTab == 4 ? 'edit' : 'structure');
    final ov = _project?.id != null ? await _db.getRelationOverrides(_project!.id!) : const <Map<String, dynamic>>[];
    final ws = _assetWebSearchLoaded ? null : await _db.getSettingValue(_kAssetWebSearchKey);
    if (!mounted) return;
    setState(() {
      _assetViewMode = mode;
      _assetPreviewMode = mode == 'doc';
      _relationOverrides = ov;
      if (!_assetWebSearchLoaded) {
        _assetWebSearch = ws == 'true';
        _assetWebSearchLoaded = true;
      }
    });
  }

  Future<void> _setAssetViewMode(String mode) async {
    setState(() {
      _assetViewMode = mode;
      _assetPreviewMode = mode == 'doc';
    });
    await _db.setAssetViewMode(_currentAssetTypeKey, mode);
  }

  Future<void> _openSnapshotSheet() async {
    final p = _project;
    if (p?.id == null) return;
    await showSnapshotDiffSheet(
      context: context,
      projectId: p!.id!,
      assetType: _currentAssetTypeKey,
      assetLabel: _currentAssetLabel,
      currentContent: _assetCtrl.text,
      onRestore: (restored) async {
        _assetCtrl.text = restored;
        await _saveCurrentAsset();
        _showSnack('已恢复快照并自动创建「恢复前备份」');
      },
    );
  }

  Future<void> _openCrossSearchSheet() async {
    await showCrossProjectSearchSheet(
      context: context,
      activeProjectId: _project?.id,
      onSelectHit: (hit) async {
        final pid = (hit['projectId'] as num?)?.toInt() ?? 0;
        final scope = (hit['scope'] ?? '').toString();
        if (scope == 'chapter') {
          final chNum = (hit['chapterNum'] as num?)?.toInt();
          if (widget.onJumpToWriterChapter != null) {
            widget.onJumpToWriterChapter!(pid, chNum);
          } else {
            widget.onJumpToWriter(pid);
          }
          return;
        }
        final tab = (hit['targetTab'] as num?)?.toInt() ?? 0;
        NovelProject? found;
        for (final pr in _projects) {
          if (pr.id == pid) found = pr;
        }
        if (found != null) {
          setState(() {
            _project = found;
            _phoneDetailOpen = true;
            _assetTab = tab.clamp(0, 4);
            _syncAssetText();
          });
          widget.onSelectProject(pid);
          widget.onDetailOpenChanged?.call(true);
          await _loadViewModeAndOverrides();
          if (scope == 'snapshot' && mounted) {
            await _openSnapshotSheet();
          }
        }
      },
    );
  }

  // 5-Step Wizard state (persists across close/reopen + supports background streaming)
  int _wizStep = 1;
  int? _wizProjId;
  String _wizTitle = '';
  String _wizGenre = '都市脑洞';
  String _wizLogline = '';
  String _wizContent = '';
  String _wizLog = '';
  int? _wizGeneratingTab;
  StateSetter? _wizDialogSetState;
  final Map<int, int> _wizStepByProj = {};

  @override
  void initState() {
    super.initState();
    _phoneDetailOpen = widget.initialDetailOpen && widget.activeProjectId != null;
    ObjectStorageService.instance.syncRevision.addListener(_onCloudSyncUpdated);
    _loadProjects();
  }

  void _onCloudSyncUpdated() {
    if (!mounted) return;
    _loadProjects(preserveActiveEditor: _generatingAsset || _hasUnsavedAssetEdits);
  }

  String _persistedAssetTextFor(NovelProject? p) {
    if (p == null) return '';
    return switch (_assetTab) {
      0 => p.worldBible,
      1 => p.characterMatrix,
      2 => p.totalOutline,
      3 => p.volumeOutlines,
      _ => WebnovelEngine.parseStyleFingerprint(p.styleFingerprint)[_activeStyleScene] ?? '',
    };
  }

  bool get _hasUnsavedAssetEdits =>
      _project != null && _assetCtrl.text != _persistedAssetTextFor(_project);

  @override
  void didUpdateWidget(covariant ProjectAssetsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeProjectId != widget.activeProjectId) {
      if (widget.initialDetailOpen && widget.activeProjectId != null) {
        _phoneDetailOpen = true;
      }
      _loadProjects();
    }
  }

  @override
  void dispose() {
    ObjectStorageService.instance.syncRevision.removeListener(_onCloudSyncUpdated);
    _assetCtrl.dispose();
    _styleSampleCtrl.dispose();
    _phoneSearchCtrl.dispose();
    _assetSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadProjects({bool preserveActiveEditor = false}) async {
    final prevProjId = _project?.id;
    final hadUnsavedBefore = _hasUnsavedAssetEdits;
    final list = await _db.listProjects();
    if (!mounted) return;
    NovelProject? target;
    if (widget.activeProjectId != null) {
      for (final p in list) {
        if (p.id == widget.activeProjectId) target = p;
      }
    }
    final keepEditor = (preserveActiveEditor || hadUnsavedBefore || _generatingAsset) &&
        target != null &&
        prevProjId != null &&
        target.id == prevProjId;
    final shouldResetDetail = _phoneDetailOpen && target == null && !_generatingAsset;
    setState(() {
      _projects = list;
      if (!_generatingAsset || target != null) {
        _project = target;
      }
      if (shouldResetDetail) _phoneDetailOpen = false;
    });
    if (shouldResetDetail) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onDetailOpenChanged?.call(false);
      });
    }
    if (!keepEditor) {
      _syncAssetText();
      await _loadViewModeAndOverrides();
      if (!mounted) return;
    }
    if (target?.id != null) {
      final chs = await _db.listChapters(target!.id!);
      if (mounted) setState(() => _chapters = chs);
    } else if (!_generatingAsset && mounted) {
      setState(() => _chapters = []);
    }
  }

  void _syncAssetText() {
    _assetCtrl.text = _persistedAssetTextFor(_project);
  }

  Future<void> _saveCurrentAsset() async {
    final p = _project;
    if (p == null) return;
    final now = DateTime.now().toIso8601String().substring(0, 19);
    NovelProject updated;
    if (_assetTab == 4) {
      final scenes = WebnovelEngine.parseStyleFingerprint(p.styleFingerprint);
      scenes[_activeStyleScene] = _assetCtrl.text;
      updated = p.copyWith(
        styleFingerprint: WebnovelEngine.serializeStyleFingerprint(scenes),
        updatedAt: now,
      );
    } else {
      updated = switch (_assetTab) {
        0 => p.copyWith(worldBible: _assetCtrl.text, updatedAt: now),
        1 => p.copyWith(characterMatrix: _assetCtrl.text, updatedAt: now),
        2 => p.copyWith(totalOutline: _assetCtrl.text, updatedAt: now),
        _ => p.copyWith(volumeOutlines: _assetCtrl.text, updatedAt: now),
      };
    }
    await _db.updateProject(updated);
    setState(() => _project = updated);
    final settings = await _db.getSettings();
    if (settings.storageMode == 'object_storage' && settings.objEndpoint.trim().isNotEmpty) {
      ObjectStorageService.instance.pushWorkspaceToCloud(settings, _db).catchError((_) => 0);
    } else if (settings.storageMode != 'local' && settings.remoteDbUrl.trim().isNotEmpty) {
      RemoteDbService.instance.pushLocalToRemote(settings, _db).catchError((_) => 0);
    }
    _showSnack('设定已保存至本地数据库');
  }

  Future<void> _extractStyleWithAi() async {
    final p = _project;
    if (p == null) return;
    if (_styleSampleCtrl.text.trim().length < 50) {
      _showSnack('请先粘贴至少 50 字的标杆文风样本');
      return;
    }
    final settings = await _db.getSettings();
    final target = _styleExtractTarget;
    setState(() {
      _generatingAsset = true;
      if (target != 'all') {
        _activeStyleScene = target;
      }
      _assetCtrl.text = '';
    });
    var acc = '';
    try {
      final msgs = WebnovelEngine.buildStyleExtractMessages(_styleSampleCtrl.text, sceneType: target);
      await for (final tok in _llm.streamChatCompletion(
        settings,
        msgs,
        tier: 'architect',
        temperature: 0.5,
        scene: 'project.extract_style',
        sceneDetail: '场景:$target',
      )) {
        acc += tok;
        if (mounted) setState(() => _assetCtrl.text = acc);
      }
      final scenes = target == 'all'
          ? WebnovelEngine.parseMultiSceneExtraction(acc)
          : (WebnovelEngine.parseStyleFingerprint(p.styleFingerprint)..[target] = acc.trim());
      final serialized = WebnovelEngine.serializeStyleFingerprint(scenes);
      final updated = p.copyWith(
        styleFingerprint: serialized,
        updatedAt: DateTime.now().toIso8601String().substring(0, 19),
      );
      await _db.updateProject(updated);
      if (mounted) {
        setState(() {
          _project = updated;
          _syncAssetText();
        });
      }
      _showSnack(target == 'all' ? '全场景文风指纹已拆解并保存' : '指定场景文风指纹已提取并保存');
    } catch (e) {
      _showSnack('提取失败：$e');
    } finally {
      if (mounted) setState(() => _generatingAsset = false);
    }
  }

  Future<void> _generateAssetWithAi() async {
    final p = _project;
    if (p == null) return;
    final settings = await _db.getSettings();
    final tabName = switch (_assetTab) {
      0 => '世界观设定集（市场定位、金手指闭环、地图柱子、战力刻度尺）',
      1 => '人物卡与关系网（正/反/中三方阵营、九项人设与成长弧光）',
      2 => '天地双线总纲与黄金三章设计',
      _ => '分卷故事卡与高潮反推细纲',
    };

    final assetScene = switch (_assetTab) {
      0 => 'project.generate_world_bible',
      1 => 'project.generate_characters',
      2 => 'project.generate_total_outline',
      _ => 'project.generate_volume_outlines',
    };

    final useWebSearch = _assetWebSearch;
    setState(() {
      _generatingAsset = true;
    });
    try {
      final result = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content': '你是资深男频策划编辑，擅长构建商业网文设定集与大纲，直接输出结构清晰的 Markdown。',
          },
          {
            'role': 'user',
            'content':
                '作品：《${p.title}》（${p.genre}）\n核心梗：${p.logline}\n\n请生成【$tabName】。${_assetCtrl.text.trim().isNotEmpty ? '\n\n现有草稿参考：\n${_assetCtrl.text}' : ''}',
          },
        ],
        tier: 'architect',
        temperature: 0.7,
        scene: assetScene,
        sceneDetail: '《${p.title}》',
        enableWebSearch: useWebSearch,
      );
      if (!mounted) return;
      if (p.id != null && _assetCtrl.text.trim().isNotEmpty && _assetCtrl.text != result) {
        await _db.saveAssetSnapshot(
          projectId: p.id!,
          assetType: _currentAssetTypeKey,
          content: _assetCtrl.text,
          title: 'AI 覆盖前快照',
          reason: 'pre_ai',
        );
      }
      _assetCtrl.text = result;
      await _saveCurrentAsset();
    } catch (e) {
      _showSnack('AI 生成失败: $e');
    } finally {
      if (mounted) setState(() => _generatingAsset = false);
    }
  }

  Future<void> _exportProject() async {
    final p = _project;
    if (p == null) return;
    final settings = await _db.getSettings();
    final path = await _storage.exportProjectBundle(
      project: p,
      chapters: _chapters,
      customDirPath: settings.storageDirPath,
      includeEpub: true,
    );
    var displayPath = path;
    if (_storage.shouldUseAndroidPublicDownloads(settings.storageDirPath)) {
      final safeTitle = p.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim().isEmpty
          ? 'moshu_novel'
          : p.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
      final merged = StringBuffer()..writeln('# ${p.title}');
      if (p.logline.trim().isNotEmpty) merged.writeln('\n> ${p.logline.trim()}\n');
      for (final ch in _chapters) {
        merged.writeln('\n\n## ${ch.title}\n\n${ch.content}');
      }
      await _storage.savePlainTextFile(
        filename: '${safeTitle}_全本.txt',
        content: merged.toString(),
        customDirPath: settings.storageDirPath,
      );
      final epubBytes = _storage.buildEpubBytes(p, _chapters);
      displayPath = await _storage.saveBinaryFile(
        filename: '$safeTitle.epub',
        bytes: epubBytes,
        customDirPath: settings.storageDirPath,
      );
    }
    _showSnack('已导出 MD / 全本 TXT / EPUB 至：\n$displayPath');
  }

  Future<void> _uploadToObjectStorage() async {
    final p = _project;
    if (p == null) return;
    try {
      final settings = await _db.getSettings();
      final epubBytes = _storage.buildEpubBytes(p, _chapters);
      final safeTitle = p.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
      final url = await ObjectStorageService.instance.uploadBytes(
        settings: settings,
        objectKey: 'novels/$safeTitle/$safeTitle.epub',
        data: epubBytes,
        contentType: 'application/epub+zip',
      );
      _showSnack('已云端备份 EPUB 至对象存储：\n$url');
    } catch (e) {
      _showSnack('对象存储上传失败: $e');
    }
  }

  Future<void> _smartImportTxt() async {
    final picked = await _storage.pickTextFile();
    if (picked == null || picked.content.trim().isEmpty || !mounted) return;

    final defaultTitle = picked.name.replaceAll(RegExp(r'\.(txt|md)$', caseSensitive: false), '');
    final titleCtrl = TextEditingController(text: defaultTitle);
    final genreCtrl = TextEditingController(text: '玄幻');
    final preview = picked.content.length > 180 ? '${picked.content.substring(0, 180)}...' : picked.content;

    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    bool? confirmed;
    if (isWide) {
      confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('导入半成品小说续写', style: TextStyle(fontSize: 16)),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(controller: titleCtrl, decoration: const InputDecoration(labelText: '书名')),
                  const SizedBox(height: 10),
                  TextField(controller: genreCtrl, decoration: const InputDecoration(labelText: '题材流派（如：玄幻 / 都市脑洞）')),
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
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认导入')),
          ],
        ),
      );
    } else {
      confirmed = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (pageCtx) => Scaffold(
            appBar: AppBar(
              title: const Text('导入半成品小说', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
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
                        Text('基础信息', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppTheme.inkOf(pageCtx))),
                        const SizedBox(height: 10),
                        TextField(controller: titleCtrl, decoration: const InputDecoration(labelText: '书名')),
                        const SizedBox(height: 10),
                        TextField(controller: genreCtrl, decoration: const InputDecoration(labelText: '题材流派（如：玄幻 / 都市脑洞）')),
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
                    label: const Text('确认切章导入', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    if (confirmed != true) return;
    final chapters = WebnovelEngine.splitIntoChapters(picked.content);
    final bookTitle = titleCtrl.text.trim().isEmpty ? defaultTitle : titleCtrl.text.trim();
    final now = DateTime.now().toIso8601String().substring(0, 19);

    String genre = genreCtrl.text.trim().isEmpty ? '网文' : genreCtrl.text.trim();
    String logline = '';
    String worldBible = '';
    String charMatrix = '';

    // Optional AI reverse engineering if key is configured
    final settings = await _db.getSettings();
    if (settings.llmApiKey.trim().isNotEmpty || settings.fastApiKey.trim().isNotEmpty) {
      try {
        final sample = picked.content.length > 3000 ? picked.content.substring(0, 3000) : picked.content;
        final raw = await _llm.chatCompletion(
          settings,
          [
            {
              'role': 'system',
              'content':
                  '请根据小说片段反推立项信息，输出合法 JSON：{"genre":"题材","logline":"核心梗","world_bible":"世界观Markdown","character_matrix":"人物卡Markdown"}',
            },
            {'role': 'user', 'content': '书名：《$bookTitle》\n\n$sample'},
          ],
          tier: 'fast',
          temperature: 0.35,
          scene: 'project.smart_import',
          sceneDetail: '《$bookTitle》',
        );
        final match = RegExp(r'\{[\s\S]*\}').firstMatch(raw);
        if (match != null) {
          final j = jsonDecode(match.group(0)!) as Map<String, dynamic>;
          genre = (j['genre'] ?? genre).toString();
          logline = (j['logline'] ?? '').toString();
          worldBible = (j['world_bible'] ?? '').toString();
          charMatrix = (j['character_matrix'] ?? '').toString();
        }
      } catch (_) {}
    }

    final created = await _db.createProject(
      NovelProject(
        title: bookTitle,
        genre: genre,
        logline: logline,
        worldBible: worldBible,
        characterMatrix: charMatrix,
        createdAt: now,
        updatedAt: now,
      ),
    );

    for (int i = 0; i < chapters.length; i++) {
      await _db.createChapter(
        Chapter(
          projectId: created.id!,
          chapterNum: i + 1,
          title: chapters[i].title,
          content: chapters[i].body,
          updatedAt: now,
        ),
      );
    }

    widget.onSelectProject(created.id);
    await _loadProjects();
    _showSnack('已导入《$bookTitle》（共 ${chapters.length} 章）');
  }

  Future<void> _openCreateDialog() async {
    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    final titleCtrl = TextEditingController();
    final genreCtrl = TextEditingController(text: '玄幻');
    final loglineCtrl = TextEditingController();

    Future<void> submitCreate(BuildContext navCtx) async {
      if (titleCtrl.text.trim().isEmpty) {
        _showSnack('请先填写书名');
        return;
      }
      final now = DateTime.now().toIso8601String().substring(0, 19);
      final created = await _db.createProject(
        NovelProject(
          title: titleCtrl.text.trim(),
          genre: genreCtrl.text.trim().isEmpty ? '玄幻' : genreCtrl.text.trim(),
          logline: loglineCtrl.text.trim(),
          createdAt: now,
          updatedAt: now,
        ),
      );
      if (!navCtx.mounted) return;
      Navigator.pop(navCtx);
      widget.onSelectProject(created.id);
      await _loadProjects();
    }

    if (isWide) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => DisposableScope(
          disposables: [titleCtrl, genreCtrl, loglineCtrl],
          child: AlertDialog(
            title: const Text('快速立项新小说', style: TextStyle(fontSize: 16)),
            content: SizedBox(
              width: 440,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(controller: titleCtrl, decoration: const InputDecoration(labelText: '书名')),
                    const SizedBox(height: 10),
                    TextField(controller: genreCtrl, decoration: const InputDecoration(labelText: '题材流派')),
                    const SizedBox(height: 10),
                    TextField(
                      controller: loglineCtrl,
                      maxLines: 3,
                      decoration: const InputDecoration(labelText: '核心梗 / 金手指'),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
              FilledButton(
                onPressed: () => submitCreate(ctx),
                child: const Text('确认立项'),
              ),
            ],
          ),
        ),
      );
      return;
    }

    // Phone (< 840dp): full-screen editorial creation page (zero cramped dialog)
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (pageCtx) => DisposableScope(
          disposables: [titleCtrl, genreCtrl, loglineCtrl],
          child: StatefulBuilder(
            builder: (sCtx, setPage) {
              const quickGenres = ['玄幻', '仙侠', '都市脑洞', '西方奇幻', '历史', '悬疑诡异', '科幻末世', '轻小说'];
              return Scaffold(
                appBar: AppBar(
                  title: const Text('快速立项新小说', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
                  bottom: PreferredSize(
                    preferredSize: const Size.fromHeight(1),
                    child: Divider(height: 1, color: AppTheme.borderOf(sCtx)),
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
                            Text('作品基础设定', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: AppTheme.inkOf(sCtx))),
                            const SizedBox(height: 12),
                            TextField(
                              controller: titleCtrl,
                              autofocus: true,
                              decoration: const InputDecoration(labelText: '书名（如：我的熟练度没有上限）'),
                            ),
                            const SizedBox(height: 12),
                            TextField(
                              controller: genreCtrl,
                              decoration: const InputDecoration(labelText: '题材流派'),
                              onChanged: (_) => setPage(() {}),
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: quickGenres
                                  .map(
                                    (g) => ChoiceChip(
                                      label: Text(g, style: const TextStyle(fontSize: 11)),
                                      visualDensity: VisualDensity.compact,
                                      selected: genreCtrl.text.trim() == g,
                                      onSelected: (_) => setPage(() => genreCtrl.text = g),
                                    ),
                                  )
                                  .toList(),
                            ),
                            const SizedBox(height: 12),
                            TextField(
                              controller: loglineCtrl,
                              maxLines: 4,
                              decoration: const InputDecoration(
                                labelText: '一句话核心梗 / 金手指',
                                hintText: '概括主角处境、金手指变现闭环与开篇冲突...',
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                bottomNavigationBar: Container(
                  decoration: BoxDecoration(
                    color: AppTheme.surfaceOf(sCtx),
                    border: Border(top: BorderSide(color: AppTheme.borderOf(sCtx))),
                  ),
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: FilledButton(
                        onPressed: () => submitCreate(sCtx),
                        style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 13)),
                        child: const Text('确认立项', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  void _openGachaDialog() {
    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    Future<void> handleCreate(GachaProposal p) async {
      final now = DateTime.now().toIso8601String().substring(0, 19);
      final created = await _db.createProject(
        NovelProject(
          title: p.title,
          genre: p.genre,
          logline: '${p.logline}\n\n【金手指】${p.goldfinger}\n【开篇冲突】${p.openingConflict}',
          createdAt: now,
          updatedAt: now,
        ),
      );
      widget.onSelectProject(created.id);
      await _loadProjects();
      _showSnack('已从抽卡方案立项《${p.title}》');
    }

    if (isWide) {
      showDialog(
        context: context,
        builder: (ctx) => _GachaDialog(onCreateProject: handleCreate, fullScreen: false),
      );
    } else {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (ctx) => _GachaDialog(onCreateProject: handleCreate, fullScreen: true),
        ),
      );
    }
  }

  void _openArchitectChatDialog() {
    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    Future<void> handleCommit(Map<String, dynamic> data) async {
      final now = DateTime.now().toIso8601String().substring(0, 19);
      final created = await _db.createProject(
        NovelProject(
          title: (data['title'] ?? 'AI对话立项新书').toString(),
          genre: (data['genre'] ?? '玄幻').toString(),
          logline: (data['logline'] ?? '').toString(),
          worldBible: (data['world_bible'] ?? '').toString(),
          characterMatrix: (data['character_matrix'] ?? '').toString(),
          totalOutline: (data['total_outline'] ?? '').toString(),
          createdAt: now,
          updatedAt: now,
        ),
      );
      final golden = data['golden_chapters'];
      if (golden is List && created.id != null) {
        for (int i = 0; i < golden.length && i < 3; i++) {
          final gc = golden[i];
          if (gc is Map) {
            await _db.createChapter(
              Chapter(
                projectId: created.id!,
                chapterNum: i + 1,
                title: (gc['title'] ?? '第${i + 1}章').toString(),
                outline: (gc['outline'] ?? '').toString(),
                updatedAt: now,
              ),
            );
          }
        }
      }
      widget.onSelectProject(created.id);
      await _loadProjects();
      _showSnack('已从对话一键立项《${created.title}》');
    }

    if (isWide) {
      showDialog(
        context: context,
        builder: (ctx) => _ArchitectChatDialog(onCommitProject: handleCommit, fullScreen: false),
      );
    } else {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (ctx) => _ArchitectChatDialog(onCommitProject: handleCommit, fullScreen: true),
        ),
      );
    }
  }

  int _wizTabForStep(int step) => switch (step) {
        2 => 0,
        3 => 1,
        _ => 2,
      };

  void _resetWizard() {
    if (_generatingAsset) return;
    _wizStep = 1;
    _wizProjId = null;
    _wizTitle = '';
    _wizGenre = '都市脑洞';
    _wizLogline = '';
    _wizContent = '';
    _wizLog = '';
    _wizDialogSetState?.call(() {});
    if (mounted) setState(() {});
  }

  Future<void> _goToWizStep(
    int targetStep, {
    bool autoSaveCurrent = true,
    TextEditingController? contentCtrl,
  }) async {
    if (_generatingAsset || targetStep == _wizStep) return;
    if (targetStep >= 2 && _wizProjId == null) {
      _wizLog = '请先在第 1 步创建项目后再进入后续步骤';
      _wizDialogSetState?.call(() {});
      return;
    }
    if (autoSaveCurrent && _wizProjId != null && _wizStep >= 2 && _wizStep <= 4) {
      final currentText = contentCtrl != null ? contentCtrl.text : _wizContent;
      if (currentText.trim().isNotEmpty) {
        final tabIdx = _wizTabForStep(_wizStep);
        final list = await _db.listProjects();
        NovelProject? p;
        for (final item in list) {
          if (item.id == _wizProjId) p = item;
        }
        if (p != null) {
          final now = DateTime.now().toIso8601String().substring(0, 19);
          final updated = switch (tabIdx) {
            0 => p.copyWith(worldBible: currentText, updatedAt: now),
            1 => p.copyWith(characterMatrix: currentText, updatedAt: now),
            _ => p.copyWith(totalOutline: currentText, updatedAt: now),
          };
          await _db.updateProject(updated);
          if (mounted && _project?.id == updated.id) {
            setState(() {
              _project = updated;
              if (_assetTab == tabIdx) _assetCtrl.text = currentText;
            });
          }
        }
      }
    }
    _wizStep = targetStep;
    if (_wizProjId != null) {
      _wizStepByProj[_wizProjId!] = targetStep;
    }
    _wizLog = '';
    if (targetStep >= 2 && targetStep <= 4 && _wizProjId != null) {
      final list = await _db.listProjects();
      NovelProject? p;
      for (final item in list) {
        if (item.id == _wizProjId) p = item;
      }
      if (p != null) {
        final tabIdx = _wizTabForStep(targetStep);
        _wizContent = switch (tabIdx) {
          0 => p.worldBible,
          1 => p.characterMatrix,
          _ => p.totalOutline,
        };
      }
    }
    if (contentCtrl != null) {
      contentCtrl.text = _wizContent;
    }
    _wizDialogSetState?.call(() {});
    if (mounted) setState(() {});
  }

  Future<void> _runWizStreamGeneration({
    required bool revise,
    String instruction = '',
    TextEditingController? contentCtrl,
  }) async {
    final targetProjId = _wizProjId;
    if (targetProjId == null || _generatingAsset) return;
    final tabIdx = _wizTabForStep(_wizStep);
    final list = await _db.listProjects();
    NovelProject? p;
    for (final item in list) {
      if (item.id == targetProjId) p = item;
    }
    if (p == null) return;

    final settings = await _db.getSettings();
    final tabName = switch (tabIdx) {
      0 => '世界观设定集（市场定位、金手指闭环、地图柱子、战力刻度尺）',
      1 => '人物卡与关系网（正/反/中三方阵营、九项人设与成长弧光）',
      _ => '天地双线总纲与黄金三章设计',
    };

    if (mounted) {
      setState(() {
        _generatingAsset = true;
        _wizGeneratingTab = tabIdx;
        _assetTab = tabIdx;
        if (!revise) {
          _wizContent = '';
          _assetCtrl.text = '';
        }
      });
    }
    if (!revise && contentCtrl != null) {
      contentCtrl.text = '';
    }
    _wizLog = revise ? 'AI 正在修改本步（关闭后仍会在页面实时流式显示）...' : '正在异步流式生成（关闭后仍会在页面实时流式显示）...';
    _wizDialogSetState?.call(() {});

    final sysPrompt = revise
        ? '你是资深男频策划编辑，请严格保留设定主体结构，按作者要求修改以下内容并输出完整 Markdown。'
        : '你是资深男频策划编辑，擅长构建商业网文设定集与大纲，直接输出结构清晰的 Markdown。';
    final userPrompt = revise
        ? '书名：《${p.title}》\n现有内容：\n${contentCtrl?.text ?? _wizContent}\n\n修改意见：$instruction'
        : '书名：《${p.title}》\n流派：${p.genre}\n核心卖点：${p.logline}\n已有世界观：${p.worldBible}\n已有角色：${p.characterMatrix}\n\n请生成高质量的《$tabName》。';

    final wizScene = revise
        ? 'project.revise_asset'
        : switch (tabIdx) {
            0 => 'project.generate_world_bible',
            1 => 'project.generate_characters',
            2 => 'project.generate_total_outline',
            _ => 'project.generate_volume_outlines',
          };
    var acc = '';
    try {
      await for (final tok in _llm.streamChatCompletion(
        settings,
        [
          {'role': 'system', 'content': sysPrompt},
          {'role': 'user', 'content': userPrompt},
        ],
        tier: 'architect',
        temperature: 0.72,
        scene: wizScene,
        sceneDetail: '《${p.title}》$tabName',
      )) {
        acc += tok;
        _wizContent = acc;
        if (contentCtrl != null && _wizDialogSetState != null) {
          contentCtrl.text = acc;
        }
        _wizDialogSetState?.call(() {});
        if (mounted) {
          setState(() {
            if (_project?.id == targetProjId && _assetTab == tabIdx) {
              _assetCtrl.text = acc;
            }
          });
        }
      }

      final now = DateTime.now().toIso8601String().substring(0, 19);
      final updated = switch (tabIdx) {
        0 => p.copyWith(worldBible: acc, updatedAt: now),
        1 => p.copyWith(characterMatrix: acc, updatedAt: now),
        _ => p.copyWith(totalOutline: acc, updatedAt: now),
      };
      await _db.updateProject(updated);
      _wizLog = '生成完成并已自动保存！支持手动修改或 AI 对话调整。';
      await _loadProjects();
    } catch (e) {
      _wizLog = '生成失败：$e';
      _showSnack(_wizLog);
    } finally {
      if (mounted) {
        setState(() {
          _generatingAsset = false;
          _wizGeneratingTab = null;
        });
      }
      _wizDialogSetState?.call(() {});
    }
  }

  Future<void> _openWizardForProject(NovelProject? target) async {
    if (_generatingAsset) {
      await _openWizardDialog();
      return;
    }
    if (target != null && target.id != null) {
      final savedStep = _wizStepByProj[target.id!];
      final nextStep = savedStep ??
          (target.worldBible.trim().isEmpty
              ? 2
              : target.characterMatrix.trim().isEmpty
                  ? 3
                  : target.totalOutline.trim().isEmpty
                      ? 4
                      : 2);
      _wizProjId = target.id;
      _wizTitle = target.title;
      _wizGenre = target.genre;
      _wizLogline = target.logline;
      _wizStep = nextStep;
      _wizLog = '';
      _wizContent = switch (nextStep) {
        2 => target.worldBible,
        3 => target.characterMatrix,
        4 => target.totalOutline,
        _ => '',
      };
    }
    await _openWizardDialog();
  }

  Future<void> _openWizardDialog() async {
    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    final titleCtrl = TextEditingController(text: _wizTitle);
    final loglineCtrl = TextEditingController(text: _wizLogline);
    final contentCtrl = TextEditingController(text: _wizContent);
    final chatCtrl = TextEditingController();

    void handleCloseWizard(BuildContext navCtx) {
      _wizTitle = titleCtrl.text;
      _wizLogline = loglineCtrl.text;
      if (_wizStep >= 2 && _wizStep <= 4) {
        _wizContent = contentCtrl.text;
      }
      if (_wizProjId != null) {
        widget.onSelectProject(_wizProjId);
        if (_wizGeneratingTab != null) {
          setState(() => _assetTab = _wizGeneratingTab!);
        }
        _loadProjects();
      }
      _wizDialogSetState = null;
      Navigator.pop(navCtx);
    }

    Widget buildWizardCore(BuildContext ctx, StateSetter setDlg) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final item in const [
                  (1, '1.卖点'),
                  (2, '2.世界观'),
                  (3, '3.人物卡'),
                  (4, '4.总纲'),
                  (5, '5.完成'),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      label: Text(item.$2, style: const TextStyle(fontSize: 11.5)),
                      visualDensity: VisualDensity.compact,
                      selected: _wizStep == item.$1,
                      onSelected: (_generatingAsset || (item.$1 >= 2 && _wizProjId == null))
                          ? null
                          : (_) => _goToWizStep(item.$1, contentCtrl: contentCtrl),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          if (_wizStep == 1)
            Expanded(
              child: SingleChildScrollView(
                child: EditorialCard(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text('第 1 步 · 核心卖点与题材定位', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: AppTheme.inkOf(ctx))),
                      const SizedBox(height: 12),
                      TextField(
                        controller: titleCtrl,
                        onChanged: (v) => _wizTitle = v,
                        decoration: const InputDecoration(labelText: '书名（如：我的熟练度没有上限）'),
                      ),
                      const SizedBox(height: 12),
                      Text('题材流派', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppTheme.mutedOf(ctx))),
                      const SizedBox(height: 7),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: {
                          if (_wizGenre.isNotEmpty) _wizGenre,
                          '都市脑洞',
                          '玄幻',
                          '仙侠',
                          '历史小众切口',
                          '悬疑民俗',
                          '科幻末世',
                          '泛同人',
                        }.map((g) {
                          final active = (_wizGenre.isEmpty ? '都市脑洞' : _wizGenre) == g;
                          return ChoiceChip(
                            label: Text(g, style: const TextStyle(fontSize: 11.5)),
                            visualDensity: VisualDensity.compact,
                            selected: active,
                            onSelected: (_) => setDlg(() => _wizGenre = g),
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: loglineCtrl,
                        maxLines: 3,
                        onChanged: (v) => _wizLogline = v,
                        decoration: const InputDecoration(labelText: '一句话核心梗与金手指'),
                      ),
                      const SizedBox(height: 14),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          FilledButton(
                            onPressed: () async {
                              if (titleCtrl.text.trim().isEmpty) {
                                _showSnack('请先填写书名再进入下一步');
                                return;
                              }
                              final now = DateTime.now().toIso8601String().substring(0, 19);
                              final p = await _db.createProject(
                                NovelProject(
                                  title: titleCtrl.text.trim(),
                                  genre: _wizGenre,
                                  logline: loglineCtrl.text.trim(),
                                  createdAt: now,
                                  updatedAt: now,
                                ),
                              );
                              _wizProjId = p.id;
                              _wizContent = '';
                              contentCtrl.clear();
                              _wizStep = 2;
                            _wizLog = '已创建项目《${p.title}》，请点击下方生成世界观';
                            widget.onSelectProject(p.id);
                            await _loadProjects();
                            setDlg(() {});
                          },
                          child: const Text('创建项目并进入第 2 步'),
                        ),
                        if (_wizProjId != null)
                          OutlinedButton.icon(
                            onPressed: () async {
                              if (titleCtrl.text.trim().isNotEmpty) {
                                final list = await _db.listProjects();
                                NovelProject? cur;
                                for (final item in list) {
                                  if (item.id == _wizProjId) cur = item;
                                }
                                if (cur != null) {
                                  await _db.updateProject(
                                    cur.copyWith(
                                      title: titleCtrl.text.trim(),
                                      genre: _wizGenre,
                                      logline: loglineCtrl.text.trim(),
                                      updatedAt: DateTime.now().toIso8601String().substring(0, 19),
                                    ),
                                  );
                                  await _loadProjects();
                                }
                              }
                              await _goToWizStep(2, autoSaveCurrent: false, contentCtrl: contentCtrl);
                            },
                            icon: const Icon(Icons.chevron_right, size: 16),
                            label: const Text('保存当前项目信息并进入第 2 步'),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              ),
            ),
          if (_wizStep >= 2 && _wizStep <= 4) ...[
            Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  switch (_wizStep) {
                    2 => '第 2 步：世界观设定集',
                    3 => '第 3 步：九项人物卡',
                    _ => '第 4 步：天地双线总纲',
                  },
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppTheme.inkOf(ctx)),
                ),
                FilledButton.icon(
                  onPressed: _generatingAsset
                      ? null
                      : () => _runWizStreamGeneration(revise: false, contentCtrl: contentCtrl),
                  icon: _generatingAsset
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.auto_awesome, size: 15),
                  label: Text(_wizContent.isEmpty ? '开始生成本步' : '重新生成本步', style: const TextStyle(fontSize: 12)),
                ),
              ],
            ),
            if (_wizLog.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(_wizLog, style: const TextStyle(fontSize: 11, color: AppTheme.emeraldAccent)),
            ],
            const SizedBox(height: 8),
            Expanded(
              child: TextField(
                controller: contentCtrl,
                maxLines: null,
                expands: true,
                onChanged: (v) => _wizContent = v,
                textAlignVertical: TextAlignVertical.top,
                style: TextStyle(fontSize: 13, height: 1.65, color: AppTheme.inkOf(ctx)),
                decoration: const InputDecoration(
                  hintText: '生成的内容将实时显示在这里，支持直接手动修改…',
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: chatCtrl,
                    decoration: const InputDecoration(
                      hintText: '和 AI 对话修改本步...',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: _generatingAsset
                      ? null
                      : () async {
                          final inst = chatCtrl.text.trim();
                          if (inst.isEmpty) return;
                          chatCtrl.clear();
                          await _runWizStreamGeneration(
                            revise: true,
                            instruction: inst,
                            contentCtrl: contentCtrl,
                          );
                        },
                  child: const Text('AI修改', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              children: [
                OutlinedButton.icon(
                  onPressed: _generatingAsset
                      ? null
                      : () => _goToWizStep(_wizStep - 1, contentCtrl: contentCtrl),
                  icon: const Icon(Icons.chevron_left, size: 16),
                  label: const Text('上一步', style: TextStyle(fontSize: 12)),
                ),
                FilledButton.icon(
                  onPressed: _generatingAsset
                      ? null
                      : () => _goToWizStep(_wizStep + 1, contentCtrl: contentCtrl),
                  icon: const Icon(Icons.chevron_right, size: 16),
                  label: const Text('保存并进入下一步', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ],
          if (_wizStep == 5)
            Expanded(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('立项与建库全部完成！', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: AppTheme.emeraldAccent)),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        OutlinedButton.icon(
                          onPressed: () => _goToWizStep(4, autoSaveCurrent: false, contentCtrl: contentCtrl),
                          icon: const Icon(Icons.chevron_left, size: 16),
                          label: const Text('返回第 4 步'),
                        ),
                        FilledButton(
                          onPressed: () {
                            final id = _wizProjId;
                            _wizDialogSetState = null;
                            Navigator.pop(ctx);
                            if (id != null) widget.onJumpToWriter(id);
                          },
                          child: const Text('进入写作台开始黄金三章'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
        ],
      );
    }

    if (isWide) {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => DisposableScope(
          disposables: [titleCtrl, loglineCtrl, contentCtrl, chatCtrl],
          child: StatefulBuilder(
            builder: (ctx, setDlg) {
              _wizDialogSetState = setDlg;
              return AlertDialog(
                titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
                contentPadding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                title: Text(
                  '5步立项向导（第 $_wizStep / 5 步）',
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
                content: SizedBox(
                  width: 680,
                  height: 440,
                  child: buildWizardCore(ctx, setDlg),
                ),
                actions: [
                  if (!_generatingAsset && (_wizStep > 1 || _wizProjId != null))
                    TextButton.icon(
                      onPressed: () {
                        _resetWizard();
                        titleCtrl.clear();
                        loglineCtrl.clear();
                        contentCtrl.clear();
                        setDlg(() {});
                      },
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      icon: const Icon(Icons.restart_alt, size: 15),
                      label: const Text('重开新书', style: TextStyle(fontSize: 12)),
                    ),
                  OutlinedButton(
                    onPressed: () => handleCloseWizard(ctx),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text(
                      _generatingAsset ? '后台继续并关闭' : '关闭（保留进度）',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      );
    } else {
      // Phone (< 840dp): full-screen pushed page for 5-step wizard
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (pageCtx) => DisposableScope(
            disposables: [titleCtrl, loglineCtrl, contentCtrl, chatCtrl],
            child: StatefulBuilder(
              builder: (sCtx, setDlg) {
                _wizDialogSetState = setDlg;
                return Scaffold(
                  backgroundColor: AppTheme.canvasOf(sCtx),
                  appBar: AppBar(
                    leading: IconButton(
                      icon: const Icon(Icons.arrow_back),
                      onPressed: () => handleCloseWizard(sCtx),
                    ),
                    title: Text('5步立项向导（$_wizStep / 5）', style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
                    bottom: PreferredSize(
                      preferredSize: const Size.fromHeight(0.8),
                      child: Divider(height: 0.8, color: AppTheme.borderOf(sCtx)),
                    ),
                    actions: [
                      if (!_generatingAsset && (_wizStep > 1 || _wizProjId != null))
                        TextButton(
                          onPressed: () {
                            _resetWizard();
                            titleCtrl.clear();
                            loglineCtrl.clear();
                            contentCtrl.clear();
                            setDlg(() {});
                          },
                          child: const Text('重开', style: TextStyle(fontSize: 12)),
                        ),
                    ],
                  ),
                  body: SafeArea(
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: buildWizardCore(sCtx, setDlg),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
    }
    _wizDialogSetState = null;
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 3)));
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isPad = constraints.maxWidth >= kPadBreakpoint;
        if (isPad) {
          return Row(
            children: [
              SizedBox(width: 290, child: _buildProjectListPane()),
              VerticalDivider(width: 1, color: AppTheme.borderOf(context)),
              Expanded(child: _buildDetailPane(isPad: true)),
            ],
          );
        }
        // Phone (< 840dp): Editorial Project Hub -> Full-Screen Detail (no bottom nav bar)
        if (!_phoneDetailOpen || _project == null) {
          return _buildPhoneProjectHub();
        }
        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) _closePhoneProjectDetail();
          },
          child: _buildPhoneProjectDetail(),
        );
      },
    );
  }

  Future<void> _confirmDeleteProject(NovelProject p) async {
    if (p.id == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除作品', style: TextStyle(fontSize: 16)),
        content: Text('确定删除《${p.title}》及其全部本地章节与设定吗？此操作不可撤销。', style: const TextStyle(fontSize: 13, height: 1.5)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: AppTheme.dangerRose, foregroundColor: Colors.white),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await _db.deleteProject(p.id!);
      if (_project?.id == p.id) widget.onSelectProject(null);
      await _loadProjects();
    }
  }

  Future<void> _openPhoneStyleExtractPage() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (pageCtx) => StatefulBuilder(
          builder: (sCtx, setPage) => Scaffold(
            backgroundColor: AppTheme.canvasOf(sCtx),
            appBar: AppBar(
              title: const Text('AI 提取分场景文风指纹', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
              bottom: PreferredSize(
                preferredSize: const Size.fromHeight(0.8),
                child: Divider(height: 0.8, color: AppTheme.borderOf(sCtx)),
              ),
            ),
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(14),
              child: EditorialCard(
                padding: const EdgeInsets.all(13),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('提取目标场景', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: AppTheme.inkOf(sCtx))),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        ChoiceChip(
                          label: const Text('一键全场景 (7合1)', style: TextStyle(fontSize: 11.5)),
                          visualDensity: VisualDensity.compact,
                          selected: _styleExtractTarget == 'all',
                          onSelected: (_) {
                            setState(() => _styleExtractTarget = 'all');
                            setPage(() {});
                          },
                        ),
                        for (final m in WebnovelEngine.styleSceneMeta)
                          ChoiceChip(
                            label: Text(m['short']!, style: const TextStyle(fontSize: 11.5)),
                            visualDensity: VisualDensity.compact,
                            selected: _styleExtractTarget == m['key'],
                            onSelected: (_) {
                              setState(() => _styleExtractTarget = m['key']!);
                              setPage(() {});
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _styleSampleCtrl,
                      maxLines: 10,
                      style: TextStyle(fontSize: 13, height: 1.6, color: AppTheme.inkOf(sCtx)),
                      decoration: const InputDecoration(
                        labelText: '标杆样章正文',
                        hintText: '粘贴 500~5000 字标杆样章，AI 将量化句式节奏、场景技法与禁忌…',
                        alignLabelWithHint: true,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            bottomNavigationBar: Container(
              decoration: BoxDecoration(
                color: AppTheme.surfaceOf(sCtx),
                border: Border(top: BorderSide(color: AppTheme.borderOf(sCtx), width: 0.7)),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: FilledButton.icon(
                    onPressed: _generatingAsset
                        ? null
                        : () async {
                            Navigator.pop(sCtx);
                            await _extractStyleWithAi();
                          },
                    style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 13)),
                    icon: const Icon(Icons.fingerprint, size: 18),
                    label: Text(_styleExtractTarget == 'all' ? '一键拆解 7 场景文风指纹' : '提取该场景文风指纹', style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showPhoneCreateBookSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sCtx) {
        final ink = AppTheme.inkOf(sCtx);
        final border = AppTheme.borderOf(sCtx);
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: Text('新建作品', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: ink)),
              ),
              Divider(height: 0.7, thickness: 0.7, color: border),
              EditorialActionTile(
                icon: Icons.edit_outlined,
                title: '快速立项新小说',
                subtitle: '填写书名、题材与核心梗，立即开写',
                showDivider: true,
                onTap: () {
                  Navigator.pop(sCtx);
                  _openCreateDialog();
                },
              ),
              EditorialActionTile(
                icon: Icons.auto_fix_high_outlined,
                title: _wizProjId != null ? '5步从零开新书（进度 $_wizStep/5）' : '5步从零开新书',
                subtitle: '卖点 → 世界观 → 人物卡 → 总纲向导',
                showDivider: true,
                onTap: () {
                  Navigator.pop(sCtx);
                  _openWizardForProject(_wizProjId != _project?.id ? _project : null);
                },
              ),
              EditorialActionTile(
                icon: Icons.chat_bubble_outline,
                title: 'AI 对话立项',
                subtitle: '与策划编辑自然对话打磨并一键建库',
                showDivider: true,
                onTap: () {
                  Navigator.pop(sCtx);
                  _openArchitectChatDialog();
                },
              ),
              EditorialActionTile(
                icon: Icons.casino_outlined,
                title: '灵感抽卡工坊',
                subtitle: '选标签 + 输脑洞，一次抽取多套方案',
                showDivider: true,
                onTap: () {
                  Navigator.pop(sCtx);
                  _openGachaDialog();
                },
              ),
              EditorialActionTile(
                icon: Icons.upload_file_outlined,
                title: '导入半成品小说续写',
                subtitle: 'TXT / MD 自动切章并反推设定',
                onTap: () {
                  Navigator.pop(sCtx);
                  _smartImportTxt();
                },
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  void _openPhoneProjectDetail(NovelProject p) {
    setState(() {
      _project = p;
      _phoneDetailOpen = true;
    });
    widget.onSelectProject(p.id);
    widget.onDetailOpenChanged?.call(true);
    _loadProjects();
  }

  void _closePhoneProjectDetail() {
    setState(() => _phoneDetailOpen = false);
    widget.onDetailOpenChanged?.call(false);
  }

  /// Scheme-B Phone Bookshelf (< 840dp): Warm paper canvas + 4-tile shortcut strip + crisp 10px book cards.
  Widget _buildPhoneProjectHub() {
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);
    final card = AppTheme.cardOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final accent = AppTheme.accentOf(context);
    final q = _phoneSearchCtrl.text.trim().toLowerCase();
    final filtered = q.isEmpty
        ? _projects
        : _projects.where((p) => '${p.title} ${p.genre} ${p.logline}'.toLowerCase().contains(q)).toList();

    Widget shortcutTile({
      required IconData icon,
      required String label,
      required VoidCallback onTap,
    }) {
      return Expanded(
        child: EditorialCard(
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
          radius: 10,
          onTap: onTap,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: AppTheme.accentSoftOf(context),
                  borderRadius: BorderRadius.circular(8),
                ),
                alignment: Alignment.center,
                child: Icon(icon, size: 15, color: accent),
              ),
              const SizedBox(height: 5),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: ink),
              ),
            ],
          ),
        ),
      );
    }

    return Container(
      color: canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PhoneTopBar(
            leading: Row(
              children: [
                Container(
                  width: 24,
                  height: 24,
                  decoration: BoxDecoration(
                    color: ink,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    '墨',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.onAccentOf(context),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text('项目库', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: ink, letterSpacing: -0.2)),
                if (_projects.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                    decoration: BoxDecoration(
                      color: card,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text('${_projects.length}', style: TextStyle(fontSize: 11, color: muted, fontWeight: FontWeight.w600)),
                  ),
                ],
              ],
            ),
            actions: [
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => setState(() {
                  _phoneSearchOpen = !_phoneSearchOpen;
                  if (!_phoneSearchOpen) _phoneSearchCtrl.clear();
                }),
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Icon(
                    _phoneSearchOpen ? Icons.search_off_rounded : Icons.search_rounded,
                    size: 18,
                    color: _phoneSearchOpen ? accent : muted,
                  ),
                ),
              ),
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => showMoshuThemePickerSheet(context),
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Icon(Icons.palette_outlined, size: 18, color: muted),
                ),
              ),
              PopupMenuButton<String>(
                tooltip: '更多立项方式',
                padding: EdgeInsets.zero,
                onSelected: (v) {
                  if (v == 'chat') _openArchitectChatDialog();
                  if (v == 'import') _smartImportTxt();
                  if (v == 'sheet') _showPhoneCreateBookSheet();
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'chat', child: Text('AI 对话立项', style: TextStyle(fontSize: 13))),
                  PopupMenuItem(value: 'import', child: Text('导入半成品小说 (TXT/MD)', style: TextStyle(fontSize: 13))),
                  PopupMenuDivider(),
                  PopupMenuItem(value: 'sheet', child: Text('全部立项方式…', style: TextStyle(fontSize: 13))),
                ],
                child: SizedBox(
                  width: 30,
                  height: 30,
                  child: Icon(Icons.more_horiz_rounded, size: 19, color: muted),
                ),
              ),
            ],
          ),
          if (_phoneSearchOpen)
            Container(
              color: surface,
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
              child: Container(
                height: 34,
                decoration: BoxDecoration(
                  color: canvas,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: border, width: 0.7),
                ),
                child: TextField(
                  controller: _phoneSearchCtrl,
                  autofocus: true,
                  onChanged: (_) => setState(() {}),
                  style: TextStyle(fontSize: 12.5, color: ink),
                  decoration: InputDecoration(
                    hintText: '搜索作品名、题材或核心梗…',
                    hintStyle: TextStyle(fontSize: 12, color: muted),
                    prefixIcon: Icon(Icons.search, size: 15, color: muted),
                    suffixIcon: q.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear, size: 14),
                            padding: EdgeInsets.zero,
                            onPressed: () {
                              _phoneSearchCtrl.clear();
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
            ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 20),
              children: [
                // 3A: Compact 4-tile shortcut strip
                Row(
                  children: [
                    shortcutTile(
                      icon: Icons.casino_outlined,
                      label: '灵感抽卡',
                      onTap: _openGachaDialog,
                    ),
                    const SizedBox(width: 8),
                    shortcutTile(
                      icon: Icons.add_circle_outline_rounded,
                      label: '快速立项',
                      onTap: _openCreateDialog,
                    ),
                    const SizedBox(width: 8),
                    shortcutTile(
                      icon: Icons.auto_fix_high_outlined,
                      label: _wizProjId != null ? '向导($_wizStep/5)' : '5步向导',
                      onTap: () => _openWizardForProject(_wizProjId != _project?.id ? _project : null),
                    ),
                    const SizedBox(width: 8),
                    shortcutTile(
                      icon: Icons.merge_type_rounded,
                      label: '多本融书',
                      onTap: widget.onOpenFusion,
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (filtered.isEmpty)
                  EditorialEmptyState(
                    icon: Icons.auto_stories_outlined,
                    title: _projects.isEmpty ? '书架空空如也' : '未找到匹配作品',
                    message: _projects.isEmpty
                        ? '轻点上方「灵感抽卡」「快速立项」或「5步向导」开启你的下一部作品。'
                        : '试试更换关键词或清空搜索条件。',
                    action: _projects.isEmpty
                        ? EditorialPillButton(
                            label: '新建我的第一部作品',
                            icon: Icons.add_rounded,
                            primary: true,
                            onTap: _showPhoneCreateBookSheet,
                          )
                        : null,
                  )
                else ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(2, 0, 2, 8),
                    child: Row(
                      children: [
                        Text(
                          '进行中项目 (${filtered.length})',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: muted),
                        ),
                        const Spacer(),
                        Text(
                          '点击卡片进入设定集',
                          style: TextStyle(fontSize: 11, color: muted.withAlpha(180)),
                        ),
                      ],
                    ),
                  ),
                  for (final p in filtered) ...[
                    Builder(
                      builder: (ctx) {
                        final spineChar = p.genre.trim().isNotEmpty
                            ? p.genre.trim().substring(0, 1)
                            : (p.title.trim().isNotEmpty ? p.title.trim().substring(0, 1) : '书');
                        final dateStr = p.updatedAt.length >= 10 ? p.updatedAt.substring(0, 10) : p.updatedAt;
                        final assetDone = [
                          p.worldBible.trim().isNotEmpty,
                          p.characterMatrix.trim().isNotEmpty,
                          p.totalOutline.trim().isNotEmpty,
                          p.volumeOutlines.trim().isNotEmpty,
                        ].where((e) => e).length;
                        final assetRatio = (assetDone / 4.0).clamp(0.12, 1.0);
                        return EditorialCard(
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(12),
                          radius: 10,
                          onTap: () => _openPhoneProjectDetail(p),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              // Classic vertical literary book-spine cover
                              Container(
                                width: 44,
                                height: 62,
                                decoration: BoxDecoration(
                                  color: canvas,
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(color: border, width: 0.8),
                                ),
                                child: Stack(
                                  children: [
                                    Positioned(
                                      left: 0,
                                      top: 0,
                                      bottom: 0,
                                      child: Container(
                                        width: 4,
                                        decoration: BoxDecoration(
                                          color: accent,
                                          borderRadius: const BorderRadius.only(
                                            topLeft: Radius.circular(6),
                                            bottomLeft: Radius.circular(6),
                                          ),
                                        ),
                                      ),
                                    ),
                                    Center(
                                      child: Padding(
                                        padding: const EdgeInsets.only(left: 3),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              spineChar,
                                              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: ink),
                                            ),
                                            const SizedBox(height: 2),
                                            Container(
                                              width: 12,
                                              height: 1.5,
                                              color: accent.withAlpha(120),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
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
                                            p.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: ink),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        EditorialPillButton(
                                          label: '续写',
                                          onTap: p.id == null ? null : () => widget.onJumpToWriter(p.id!),
                                        ),
                                        PopupMenuButton<String>(
                                          padding: EdgeInsets.zero,
                                          onSelected: (v) {
                                            if (v == 'wizard') _openWizardForProject(p);
                                            if (v == 'delete') _confirmDeleteProject(p);
                                          },
                                          itemBuilder: (_) => const [
                                            PopupMenuItem(value: 'wizard', child: Text('5步向导编辑', style: TextStyle(fontSize: 13))),
                                            PopupMenuDivider(),
                                            PopupMenuItem(
                                              value: 'delete',
                                              child: Text('删除作品', style: TextStyle(fontSize: 13, color: AppTheme.dangerRose)),
                                            ),
                                          ],
                                          child: SizedBox(
                                            width: 26,
                                            height: 26,
                                            child: Icon(Icons.more_horiz, size: 17, color: muted),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      '${p.genre.isNotEmpty ? p.genre : '未分类'} · 设定 $assetDone/4 · $dateStr',
                                      style: TextStyle(fontSize: 11, color: muted),
                                    ),
                                    const SizedBox(height: 6),
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(2),
                                      child: LinearProgressIndicator(
                                        value: assetRatio,
                                        minHeight: 2.5,
                                        backgroundColor: card,
                                        valueColor: AlwaysStoppedAnimation<Color>(accent),
                                      ),
                                    ),
                                    if (p.logline.trim().isNotEmpty) ...[
                                      const SizedBox(height: 6),
                                      Text(
                                        p.logline.trim().replaceAll('\n', ' '),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 12, color: AppTheme.secondaryInkOf(ctx), height: 1.45),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Brand-new Phone Project Bible Detail (< 840dp): Underline tabs + full-bleed paper Markdown editor.
  Widget _buildPhoneProjectDetail() {
    final p = _project!;
    final surface = AppTheme.surfaceOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);

    return Container(
      color: surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PhoneTopBar(
            leading: Row(
              children: [
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: _closePhoneProjectDetail,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 8, top: 4, bottom: 4),
                    child: Icon(Icons.arrow_back_rounded, size: 20, color: ink),
                  ),
                ),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        p.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: ink),
                      ),
                      Text(
                        '${p.genre} · ${_chapters.length} 章',
                        style: TextStyle(fontSize: 11, color: muted),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            actions: [
              IconButton(
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                tooltip: '跨项目检索',
                onPressed: _openCrossSearchSheet,
                icon: Icon(Icons.search_rounded, size: 19, color: ink),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                tooltip: '历史快照与对比',
                onPressed: _openSnapshotSheet,
                icon: Icon(Icons.history_rounded, size: 19, color: ink),
              ),
              EditorialPillButton(
                label: '去码字',
                primary: true,
                onTap: () => widget.onJumpToWriter(p.id!),
              ),
              PopupMenuButton<String>(
                padding: EdgeInsets.zero,
                onSelected: (v) {
                  if (v == 'wizard') _openWizardForProject(p);
                  if (v == 'export') _exportProject();
                  if (v == 'cloud') _uploadToObjectStorage();
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'wizard', child: Text('5步向导编辑', style: TextStyle(fontSize: 13))),
                  PopupMenuItem(value: 'export', child: Text('导出 MD / TXT / EPUB', style: TextStyle(fontSize: 13))),
                  PopupMenuItem(value: 'cloud', child: Text('云端备份 EPUB', style: TextStyle(fontSize: 13))),
                ],
                child: SizedBox(
                  width: 30,
                  height: 30,
                  child: Icon(Icons.more_horiz, size: 19, color: muted),
                ),
              ),
            ],
            bottom: EditorialUnderlineTabs<int>(
              items: const [
                (0, '世界观'),
                (1, '人物卡'),
                (2, '总纲'),
                (3, '分卷'),
                (4, '文风'),
              ],
              selected: _assetTab,
              onChanged: (idx) {
                setState(() {
                  _assetTab = idx;
                  _syncAssetText();
                });
                _loadViewModeAndOverrides();
              },
            ),
          ),
          if (_assetTab == 4)
            Container(
              padding: const EdgeInsets.fromLTRB(14, 7, 14, 7),
              decoration: BoxDecoration(
                color: AppTheme.canvasOf(context),
                border: Border(bottom: BorderSide(color: border, width: 0.7)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: WebnovelEngine.styleSceneMeta.map((m) {
                          final filled = (WebnovelEngine.parseStyleFingerprint(p.styleFingerprint)[m['key']!] ?? '').trim().isNotEmpty;
                          return Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: ChoiceChip(
                              label: Text('${filled ? '● ' : ''}${m['short']}', style: const TextStyle(fontSize: 11)),
                              visualDensity: VisualDensity.compact,
                              selected: _activeStyleScene == m['key'],
                              onSelected: (_) {
                                setState(() {
                                  _activeStyleScene = m['key']!;
                                  _syncAssetText();
                                });
                              },
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  EditorialPillButton(
                    label: '样章提取',
                    icon: Icons.fingerprint,
                    onTap: _generatingAsset ? null : _openPhoneStyleExtractPage,
                  ),
                ],
              ),
            ),
          if (_generatingAsset)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              color: AppTheme.cardOf(context),
              child: Row(
                children: [
                  const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'AI 正在流式生成（已生成 ${_assetCtrl.text.length} 字）…',
                      style: TextStyle(fontSize: 12, color: ink),
                    ),
                  ),
                ],
              ),
            ),
          Container(
            padding: const EdgeInsets.fromLTRB(14, 7, 14, 7),
            decoration: BoxDecoration(
              color: AppTheme.canvasOf(context),
              border: Border(bottom: BorderSide(color: border, width: 0.7)),
            ),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: EditorialSegmentedControl<String>(
                        items: const [
                          ('structure', '结构'),
                          ('doc', '文档'),
                          ('edit', '编辑'),
                        ],
                        selected: _assetTab == 4 && _assetViewMode == 'structure' ? 'edit' : _assetViewMode,
                        onChanged: (m) => _setAssetViewMode(m),
                      ),
                    ),
                    const SizedBox(width: 8),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => setState(() {
                        _assetSearchOpen = !_assetSearchOpen;
                        if (!_assetSearchOpen) _assetSearchCtrl.clear();
                      }),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                        decoration: BoxDecoration(
                          color: _assetSearchOpen ? AppTheme.accentSoftOf(context) : surface,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: border, width: 0.7),
                        ),
                        child: Icon(Icons.filter_list_rounded, size: 17, color: _assetSearchOpen ? AppTheme.accentOf(context) : muted),
                      ),
                    ),
                  ],
                ),
                if (_assetSearchOpen) ...[
                  const SizedBox(height: 7),
                  TextField(
                    controller: _assetSearchCtrl,
                    onChanged: (_) => setState(() {}),
                    style: TextStyle(fontSize: 12.5, color: ink),
                    decoration: InputDecoration(
                      hintText: '在当前设定内检索 / 过滤…',
                      isDense: true,
                      filled: true,
                      fillColor: surface,
                      prefixIcon: const Icon(Icons.search_rounded, size: 16),
                      suffixIcon: _assetSearchCtrl.text.isNotEmpty
                          ? IconButton(icon: const Icon(Icons.close, size: 15), onPressed: () => setState(() => _assetSearchCtrl.clear()))
                          : null,
                      contentPadding: const EdgeInsets.symmetric(vertical: 8),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide(color: border)),
                    ),
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: (_assetViewMode == 'structure' && _assetTab != 4 && !_generatingAsset)
                ? switch (_assetTab) {
                    0 => WorldOutlineView(markdown: _assetCtrl.text, searchQuery: _assetSearchCtrl.text),
                    1 => CharacterCardsView(
                        projectId: p.id!,
                        markdown: _assetCtrl.text,
                        searchQuery: _assetSearchCtrl.text,
                        relationOverrides: _relationOverrides,
                        onOverridesChanged: _loadViewModeAndOverrides,
                      ),
                    2 => DualTimelineView(markdown: _assetCtrl.text, searchQuery: _assetSearchCtrl.text),
                    _ => VolumeStoryCardsView(
                        markdown: _assetCtrl.text,
                        searchQuery: _assetSearchCtrl.text,
                        chapters: _chapters,
                        onJumpToChapter: (chNum) {
                          if (widget.onJumpToWriterChapter != null) {
                            widget.onJumpToWriterChapter!(p.id!, chNum);
                          } else {
                            widget.onJumpToWriter(p.id!);
                          }
                        },
                      ),
                  }
                : _assetPreviewMode && !_generatingAsset
                ? (_assetCtrl.text.trim().isEmpty
                    ? Center(
                        child: Text(
                          '当前设定为空，请切换到「编辑」编写或点击 AI 补全',
                          style: TextStyle(fontSize: 13, color: muted),
                        ),
                      )
                    : SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(18, 14, 18, 28),
                        child: EditorialMarkdownView(
                          data: _assetCtrl.text,
                          fontSize: 14,
                          lineHeight: 1.8,
                        ),
                      ))
                : TextField(
                    controller: _assetCtrl,
                    maxLines: null,
                    expands: true,
                    textAlignVertical: TextAlignVertical.top,
                    style: TextStyle(fontSize: 14, height: 1.8, color: ink),
                    decoration: InputDecoration(
                      filled: false,
                      contentPadding: const EdgeInsets.fromLTRB(18, 14, 18, 24),
                      hintText: _assetTab == 4
                          ? '在此编辑「${WebnovelEngine.styleSceneMeta.firstWhere((m) => m['key'] == _activeStyleScene, orElse: () => {'label': '当前场景'})['label']}」文风规范，或点击上方「样章提取」自动提炼…'
                          : '在此编辑设定集 Markdown，或点击下方「AI 补全设定」…',
                      hintStyle: TextStyle(fontSize: 13.5, color: muted.withAlpha(150)),
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                    ),
                  ),
          ),
          Container(
            decoration: BoxDecoration(
              color: surface,
              border: Border(top: BorderSide(color: border, width: 0.7)),
            ),
            child: SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_assetTab != 4)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 6, 14, 0),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: _generatingAsset ? null : () => _setAssetWebSearch(!_assetWebSearch),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(width: 18, height: 18, child: Checkbox(value: _assetWebSearch, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap, visualDensity: VisualDensity.compact, onChanged: _generatingAsset ? null : (v) => _setAssetWebSearch(v == true))),
                            const SizedBox(width: 4),
                            Flexible(child: Text('联网检索（仅 DashScope/Qwen）', overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: AppTheme.mutedOf(context)))),
                          ],
                        ),
                      ),
                    ),
                  SizedBox(
                    height: 48,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: Row(
                        children: [
                          if (_assetTab != 4) ...[
                            EditorialPillButton(
                          label: _generatingAsset ? '生成中…' : 'AI 补全设定',
                          icon: Icons.auto_awesome,
                          loading: _generatingAsset,
                          onTap: _generatingAsset
                              ? null
                              : () {
                                  if (_assetPreviewMode) setState(() => _assetPreviewMode = false);
                                  _generateAssetWithAi();
                                },
                        ),
                        const SizedBox(width: 8),
                      ],
                      EditorialPillButton(
                        label: '快照',
                        icon: Icons.history_rounded,
                        onTap: _openSnapshotSheet,
                      ),
                      const Spacer(),
                      EditorialPillButton(
                        label: '保存设定',
                        icon: Icons.check_rounded,
                        primary: true,
                        onTap: _saveCurrentAsset,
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
    );
  }

  Widget _buildProjectListPane({bool includeOnboarding = false}) {
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);
    final card = AppTheme.cardOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    return Container(
      color: surface,
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              FilledButton.icon(
                onPressed: _openCreateDialog,
                style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
                icon: const Icon(Icons.add, size: 16),
                label: const Text('新建立项', style: TextStyle(fontSize: 12)),
              ),
              OutlinedButton.icon(
                onPressed: () => _openWizardForProject(_wizProjId != _project?.id ? _project : null),
                style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
                icon: const Icon(Icons.auto_fix_high, size: 16),
                label: Text(_wizProjId != null ? '5步向导($_wizStep/5)' : '5步向导', style: const TextStyle(fontSize: 12)),
              ),
              OutlinedButton.icon(
                onPressed: _openGachaDialog,
                style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
                icon: const Icon(Icons.casino_outlined, size: 16),
                label: const Text('灵感抽卡', style: TextStyle(fontSize: 12)),
              ),
              OutlinedButton.icon(
                onPressed: _smartImportTxt,
                style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
                icon: const Icon(Icons.upload_file, size: 16),
                label: const Text('导入半成品', style: TextStyle(fontSize: 12)),
              ),
              OutlinedButton.icon(
                onPressed: _openArchitectChatDialog,
                style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
                icon: const Icon(Icons.chat_bubble_outline, size: 16),
                label: const Text('AI对话立项', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text('已立项作品 (${_projects.length})', style: TextStyle(fontSize: 12, color: muted)),
          const SizedBox(height: 6),
          Expanded(
            child: _projects.isEmpty && includeOnboarding
                ? SingleChildScrollView(child: _buildOnboardingCards())
                : ListView.separated(
                    itemCount: _projects.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 6),
                    itemBuilder: (ctx, i) {
                      final p = _projects[i];
                      final selected = _project?.id == p.id;
                      return InkWell(
                        onTap: () {
                          widget.onSelectProject(p.id);
                          _loadProjects();
                        },
                        borderRadius: BorderRadius.circular(12),
                        child: Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: selected ? ink : border,
                            ),
                            color: selected ? card : canvas,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '《${p.title}》',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                                    ),
                                  ),
                                  IconButton(
                                    icon: Icon(Icons.delete_outline, size: 16, color: muted),
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(),
                                    onPressed: () async {
                                      if (p.id != null) {
                                        await _db.deleteProject(p.id!);
                                        if (_project?.id == p.id) widget.onSelectProject(null);
                                        await _loadProjects();
                                      }
                                    },
                                  ),
                                ],
                              ),
                              const SizedBox(height: 2),
                              Text(p.genre, style: TextStyle(fontSize: 11, color: AppTheme.secondaryInkOf(ctx))),
                              if (p.logline.isNotEmpty)
                                Text(
                                  p.logline,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11, color: muted),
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

  Widget _buildDetailPane({required bool isPad}) {
    final p = _project;
    if (p == null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: _buildOnboardingCards(),
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.all(isPad ? 18 : 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!isPad)
                    IconButton(
                      icon: const Icon(Icons.arrow_back),
                      onPressed: () => widget.onSelectProject(null),
                    ),
                  Flexible(
                    child: Text(
                      '《${p.title}》 · ${p.genre}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                  ),
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  OutlinedButton.icon(
                    onPressed: _exportProject,
                    icon: const Icon(Icons.drive_file_move_outlined, size: 16),
                    label: const Text('导出 MD/TXT/EPUB', style: TextStyle(fontSize: 12)),
                  ),
                  OutlinedButton.icon(
                    onPressed: _uploadToObjectStorage,
                    icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                    label: const Text('云端备份', style: TextStyle(fontSize: 12)),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _openWizardForProject(p),
                    icon: const Icon(Icons.auto_fix_high, size: 16),
                    label: const Text('5步向导编辑', style: TextStyle(fontSize: 12)),
                  ),
                  FilledButton.icon(
                    onPressed: () => widget.onJumpToWriter(p.id!),
                    icon: const Icon(Icons.edit_note, size: 16),
                    label: const Text('进入写作台', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final entry in const [
                (0, '世界观设定集'),
                (1, '人物卡与关系网'),
                (2, '天地双线总纲'),
                (3, '分卷故事卡'),
                (4, '分场景文风指纹'),
              ])
                ChoiceChip(
                  label: Text(entry.$2, style: const TextStyle(fontSize: 12)),
                  selected: _assetTab == entry.$1,
                  onSelected: (_) {
                    setState(() {
                      _assetTab = entry.$1;
                      _syncAssetText();
                    });
                  },
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (_assetTab == 4) ...[
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final m in WebnovelEngine.styleSceneMeta)
                  ChoiceChip(
                    label: Text(
                      '${(WebnovelEngine.parseStyleFingerprint(p.styleFingerprint)[m['key']!] ?? '').trim().isNotEmpty ? '● ' : ''}${m['short']}',
                      style: const TextStyle(fontSize: 11),
                    ),
                    selected: _activeStyleScene == m['key'],
                    onSelected: (_) {
                      setState(() {
                        _activeStyleScene = m['key']!;
                        _syncAssetText();
                      });
                    },
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SizedBox(
                  width: 220,
                  child: DropdownButtonFormField<String>(
                    initialValue: _styleExtractTarget,
                    isDense: true,
                    decoration: const InputDecoration(labelText: '提取目标场景', isDense: true),
                    items: [
                      const DropdownMenuItem(value: 'all', child: Text('一键全场景拆解 (7合1)', style: TextStyle(fontSize: 12))),
                      for (final m in WebnovelEngine.styleSceneMeta)
                        DropdownMenuItem(value: m['key']!, child: Text('仅提取：${m['label']}', style: TextStyle(fontSize: 12))),
                    ],
                    onChanged: (v) => setState(() => _styleExtractTarget = v ?? 'all'),
                  ),
                ),
                SizedBox(
                  width: 260,
                  child: TextField(
                    controller: _styleSampleCtrl,
                    maxLines: 2,
                    style: const TextStyle(fontSize: 12),
                    decoration: const InputDecoration(
                      hintText: '粘贴 500~5000 字标杆样章...',
                      isDense: true,
                    ),
                  ),
                ),
                FilledButton.icon(
                  onPressed: _generatingAsset ? null : _extractStyleWithAi,
                  icon: const Icon(Icons.fingerprint, size: 16),
                  label: Text(_styleExtractTarget == 'all' ? '一键拆解7场景' : '提取该场景', style: const TextStyle(fontSize: 12)),
                ),
              ],
            ),
            const SizedBox(height: 8),
          ],
          if (_generatingAsset) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                color: AppTheme.cardOf(context),
                border: Border.all(color: AppTheme.borderOf(context)),
              ),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        'AI 正在后台流式生成（已生成 ${_assetCtrl.text.length} 字）...',
                        style: TextStyle(fontSize: 12, color: AppTheme.inkOf(context)),
                      ),
                    ],
                  ),
                  if (_wizProjId == p.id)
                    OutlinedButton(
                      onPressed: _openWizardDialog,
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        minimumSize: Size.zero,
                      ),
                      child: const Text('回到 5 步向导', style: TextStyle(fontSize: 11)),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],
          Expanded(
            child: _assetPreviewMode && !_generatingAsset
                ? SingleChildScrollView(
                    padding: const EdgeInsets.all(12),
                    child: _assetCtrl.text.trim().isEmpty
                        ? Text('当前设定为空，可点击下方 AI 生成/补全。', style: TextStyle(fontSize: 13, color: AppTheme.mutedOf(context)))
                        : EditorialMarkdownView(data: _assetCtrl.text, fontSize: 13.5, lineHeight: 1.7),
                  )
                : TextField(
                    controller: _assetCtrl,
                    maxLines: null,
                    expands: true,
                    textAlignVertical: TextAlignVertical.top,
                    style: const TextStyle(fontSize: 13, height: 1.6),
                    decoration: InputDecoration(
                      hintText: _assetTab == 4
                          ? '在此编辑「${WebnovelEngine.styleSceneMeta.firstWhere((m) => m['key'] == _activeStyleScene, orElse: () => {'label': '当前场景'})['label']}」文风规范，或使用右侧样章提取…'
                          : '在此编辑设定集 Markdown，或点击下方 AI 生成...',
                    ),
                  ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (_assetTab != 4)
                InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: _generatingAsset ? null : () => _setAssetWebSearch(!_assetWebSearch),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(width: 18, height: 18, child: Checkbox(value: _assetWebSearch, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap, visualDensity: VisualDensity.compact, onChanged: _generatingAsset ? null : (v) => _setAssetWebSearch(v == true))),
                      const SizedBox(width: 4),
                      Text('联网检索', style: TextStyle(fontSize: 12, color: AppTheme.mutedOf(context))),
                    ],
                  ),
                ),
              OutlinedButton.icon(
                onPressed: _generatingAsset ? null : () => setState(() => _assetPreviewMode = !_assetPreviewMode),
                icon: Icon(_assetPreviewMode ? Icons.edit_outlined : Icons.visibility_outlined, size: 16),
                label: Text(_assetPreviewMode ? '切换编辑' : '排版预览', style: const TextStyle(fontSize: 12)),
              ),
              OutlinedButton.icon(
                onPressed: _generatingAsset ? null : _generateAssetWithAi,
                icon: _generatingAsset
                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.auto_awesome, size: 16),
                label: Text(_generatingAsset ? 'AI 生成中...' : 'AI 生成/补全此设定', style: const TextStyle(fontSize: 12)),
              ),
              FilledButton.icon(
                onPressed: _saveCurrentAsset,
                icon: const Icon(Icons.save, size: 16),
                label: const Text('保存设定', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildOnboardingCards() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Text('开始你的下一部网文长篇', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        const SizedBox(height: 6),
        Text(
          '100% 本地离线存储，支持自定义导出文件夹与外接大模型',
          style: TextStyle(fontSize: 12, color: AppTheme.mutedOf(context)),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            _OnboardCard(
              icon: Icons.auto_fix_high,
              color: AppTheme.amberAccent,
              title: '5步从零开新书',
              desc: '卖点立项 → 世界观 → 人物卡 → 总纲 → 完成建库，支持随时关闭后台流式生成',
              onTap: _openWizardDialog,
            ),
            _OnboardCard(
              icon: Icons.chat_bubble_outline,
              color: AppTheme.emeraldAccent,
              title: 'AI 对话立项（五步共创）',
              desc: '通过自然对话打磨卖点/世界观/人物/总纲/前三章，满意后一键立项',
              onTap: _openArchitectChatDialog,
            ),
            _OnboardCard(
              icon: Icons.casino_outlined,
              color: AppTheme.violetAccent,
              title: '灵感抽卡开书',
              desc: '选标签 + 输脑洞，一次抽取多套差异化新书方案',
              onTap: _openGachaDialog,
            ),
            _OnboardCard(
              icon: Icons.add_box_outlined,
              color: AppTheme.amberAccent,
              title: '快速新建作品',
              desc: '填写书名、流派与核心梗，立即开始世界观建库',
              onTap: _openCreateDialog,
            ),
            _OnboardCard(
              icon: Icons.upload_file,
              color: AppTheme.skyAccent,
              title: '导入半成品小说',
              desc: '导入 TXT/MD 自动切章入库，可反推设定与摘要',
              onTap: _smartImportTxt,
            ),
            _OnboardCard(
              icon: Icons.merge_type,
              color: AppTheme.emeraldAccent,
              title: '多本融合找灵感',
              desc: '前往拆书库勾选 2–5 本参考书杂交新书方案',
              onTap: widget.onOpenFusion,
            ),
          ],
        ),
      ],
    );
  }
}

class _OnboardCard extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String title;
  final String desc;
  final VoidCallback onTap;

  const _OnboardCard({
    required this.icon,
    required this.color,
    required this.title,
    required this.desc,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final surface = AppTheme.surfaceOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    return SizedBox(
      width: 280,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: border),
            color: surface,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, color: ink, size: 22),
              const SizedBox(height: 8),
              Text(title, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: ink)),
              const SizedBox(height: 4),
              Text(desc, style: TextStyle(fontSize: 11, color: muted, height: 1.4)),
            ],
          ),
        ),
      ),
    );
  }
}

class _GachaDialog extends StatefulWidget {
  final Future<void> Function(GachaProposal proposal) onCreateProject;
  final bool fullScreen;
  const _GachaDialog({required this.onCreateProject, this.fullScreen = false});

  @override
  State<_GachaDialog> createState() => _GachaDialogState();
}

class _GachaDialogState extends State<_GachaDialog> {
  final _db = LocalDbService.instance;
  final _llm = LlmClientService.instance;
  final _ideaCtrl = TextEditingController();
  final List<String> _selectedTags = ['熟练度面板', '苟道稳健'];
  String _genre = '';
  int _count = 3;
  bool _loading = false;
  String _error = '';
  List<GachaProposal> _results = [];

  static const _tagPool = [
    '熟练度面板',
    '词条合成',
    '模拟器',
    '无限回档',
    '幕后黑手',
    '苟道稳健',
    '极致爽感',
    '反套路',
    '群像智斗',
    '民俗诡异',
    '赛博修仙',
    '宗门经营',
    '无女主',
  ];

  @override
  void dispose() {
    _ideaCtrl.dispose();
    super.dispose();
  }

  Future<void> _draw() async {
    if (_selectedTags.isEmpty && _ideaCtrl.text.trim().isEmpty) {
      setState(() => _error = '请至少选择 1 个标签或输入一句脑洞');
      return;
    }
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final settings = await _db.getSettings();
      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content':
                '你是金牌网文策划。请按标签和脑洞抽取 $_count 套差异化新书方案，严格输出合法 JSON：{"proposals":[{"title":"书名","genre":"流派","rarity":"SSR或SR或R","hook_tags":["标签"],"logline":"核心梗","goldfinger":"金手指","opening_conflict":"前三章冲突"}]}',
          },
          {
            'role': 'user',
            'content':
                '流派：${_genre.isEmpty ? '不限' : _genre}\n标签：${_selectedTags.join('、')}\n脑洞：${_ideaCtrl.text.trim()}',
          },
        ],
        tier: 'architect',
        temperature: 0.85,
        scene: 'project.gacha_generate',
        sceneDetail: '${_genre.isEmpty ? '不限' : _genre} ($_count张)',
      );
      final match = RegExp(r'\{[\s\S]*\}').firstMatch(raw);
      if (match == null) throw Exception('未能解析 JSON');
      final decoded = jsonDecode(match.group(0)!) as Map<String, dynamic>;
      final list = (decoded['proposals'] as List?) ?? [];
      if (!mounted) return;
      setState(() {
        _results = list.map((e) => GachaProposal.fromJson(e as Map<String, dynamic>)).toList();
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);
    final card = AppTheme.cardOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final accent = AppTheme.accentOf(context);
    const genres = [
      ('', '不限流派'),
      ('都市脑洞', '都市脑洞'),
      ('玄幻高武', '玄幻高武'),
      ('仙侠修真', '仙侠修真'),
      ('悬疑民俗', '悬疑民俗'),
      ('科幻末世', '科幻末世'),
      ('历史架空', '历史架空'),
    ];

    final formBody = SingleChildScrollView(
      padding: widget.fullScreen ? const EdgeInsets.fromLTRB(14, 12, 14, 42) : EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Card 1: Genre + Count (zero clunky Material dropdowns)
          EditorialCard(
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.only(bottom: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text('题材赛道', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: ink)),
                    const Spacer(),
                    SizedBox(
                      width: 118,
                      child: EditorialSegmentedControl<int>(
                        items: const [(3, '3 套'), (4, '4 套')],
                        selected: _count,
                        onChanged: (v) => setState(() => _count = v),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: genres.map((g) {
                    final active = _genre == g.$1;
                    return GestureDetector(
                      onTap: () => setState(() => _genre = g.$1),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 140),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5.5),
                        decoration: BoxDecoration(
                          color: active ? ink : canvas,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: active ? ink : border, width: 0.8),
                        ),
                        child: Text(
                          g.$2,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                            color: active ? AppTheme.onAccentOf(context) : ink,
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ],
            ),
          ),

          // Card 2: Core Trope Tags (high-contrast editorial pills)
          EditorialCard(
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.only(bottom: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text('核心爆款标签', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: ink)),
                    const SizedBox(width: 6),
                    Text('已选 ${_selectedTags.length}', style: TextStyle(fontSize: 11, color: accent, fontWeight: FontWeight.w600)),
                    const Spacer(),
                    if (_selectedTags.isNotEmpty)
                      GestureDetector(
                        onTap: () => setState(() => _selectedTags.clear()),
                        child: Text('清空', style: TextStyle(fontSize: 11.5, color: muted)),
                      ),
                  ],
                ),
                const SizedBox(height: 9),
                Wrap(
                  spacing: 6,
                  runSpacing: 7,
                  children: _tagPool.map((t) {
                    final active = _selectedTags.contains(t);
                    return GestureDetector(
                      onTap: () {
                        setState(() {
                          if (active) {
                            _selectedTags.remove(t);
                          } else {
                            _selectedTags.add(t);
                          }
                        });
                      },
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 140),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: active ? AppTheme.accentSoftOf(context) : canvas,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: active ? accent : border,
                            width: active ? 1.1 : 0.8,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (active) ...[
                              Icon(Icons.check_rounded, size: 12.5, color: accent),
                              const SizedBox(width: 4),
                            ],
                            Text(
                              t,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                                color: active ? accent : ink,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ],
            ),
          ),

          // Card 3: Free-form brainstorm prompt
          EditorialCard(
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.only(bottom: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('碎片脑洞（可选）', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: ink)),
                const SizedBox(height: 8),
                TextField(
                  controller: _ideaCtrl,
                  maxLines: 3,
                  style: TextStyle(fontSize: 13, height: 1.55, color: ink),
                  decoration: InputDecoration(
                    hintText: '例如：主角表面是镇夜司杂役，暗地里靠解剖诡异提取词条升级…',
                    hintStyle: TextStyle(fontSize: 12, color: muted),
                    fillColor: canvas,
                    contentPadding: const EdgeInsets.all(10),
                  ),
                ),
              ],
            ),
          ),

          if (!widget.fullScreen)
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: _loading ? null : _draw,
                icon: _loading
                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(
                        Icons.auto_awesome,
                        size: 15,
                        color: AppTheme.isDarkContext(context) ? AppTheme.warmAmber : accent,
                      ),
                label: Text(_loading ? '推演中…' : '开始灵感抽卡'),
              ),
            ),

          if (_error.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(top: 6, bottom: 8),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppTheme.dangerRose.withAlpha(18),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppTheme.dangerRose.withAlpha(70)),
              ),
              child: Text(_error, style: const TextStyle(color: AppTheme.dangerRose, fontSize: 12)),
            ),

          if (_results.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(2, 4, 2, 8),
              child: Text('推演方案 (${_results.length})', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: muted)),
            ),
            ..._results.map(
              (p) => EditorialCard(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        EditorialBadge(
                          label: p.rarity,
                          color: p.rarity == 'SSR' ? accent : AppTheme.emeraldAccent,
                          filled: p.rarity == 'SSR',
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '《${p.title}》',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: ink),
                          ),
                        ),
                        const SizedBox(width: 6),
                        EditorialPillButton(
                          label: '直接立项',
                          primary: true,
                          onTap: () async {
                            await widget.onCreateProject(p);
                            if (context.mounted) Navigator.pop(context);
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(p.genre, style: TextStyle(fontSize: 11, color: muted)),
                    const SizedBox(height: 6),
                    Text(p.logline, style: TextStyle(fontSize: 12.5, height: 1.55, color: ink)),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.all(9),
                      decoration: BoxDecoration(
                        color: canvas,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: border, width: 0.7),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('金手指：${p.goldfinger}', style: TextStyle(fontSize: 11.5, height: 1.45, color: AppTheme.secondaryInkOf(context))),
                          const SizedBox(height: 4),
                          Text('前三章冲突：${p.openingConflict}', style: TextStyle(fontSize: 11.5, height: 1.45, color: muted)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );

    if (widget.fullScreen) {
      return Scaffold(
        backgroundColor: canvas,
        appBar: AppBar(
          backgroundColor: surface,
          foregroundColor: ink,
          titleSpacing: 0,
          title: Text('立项灵感抽卡工坊', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: ink)),
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(0.8),
            child: Divider(height: 0.8, color: border),
          ),
        ),
        body: formBody,
        bottomNavigationBar: Container(
          decoration: BoxDecoration(
            color: surface,
            border: Border(top: BorderSide(color: border, width: 0.7)),
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
              child: Material(
                color: _loading ? card : ink,
                borderRadius: BorderRadius.circular(10),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: _loading ? null : _draw,
                  child: SizedBox(
                    height: 44,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (_loading)
                          SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2, color: accent),
                          )
                        else
                          Icon(
                            Icons.auto_awesome,
                            size: 16,
                            color: AppTheme.isDarkContext(context) ? AppTheme.warmAmber : accent,
                          ),
                        const SizedBox(width: 6),
                        Text(
                          _loading ? '正在推演 $_count 套差异化方案…' : '开始灵感抽卡（$_count 套方案）',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: _loading ? muted : AppTheme.onAccentOf(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    return AlertDialog(
      titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
      contentPadding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
      actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      title: const Text('立项灵感抽卡工坊', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
      content: SizedBox(width: 720, child: formBody),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.pop(context),
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: const Text('关闭', style: TextStyle(fontSize: 12)),
        ),
      ],
    );
  }
}

class _ArchitectChatDialog extends StatefulWidget {
  final Future<void> Function(Map<String, dynamic> data) onCommitProject;
  final bool fullScreen;
  const _ArchitectChatDialog({required this.onCommitProject, this.fullScreen = false});

  @override
  State<_ArchitectChatDialog> createState() => _ArchitectChatDialogState();
}

class _ArchitectChatDialogState extends State<_ArchitectChatDialog> {
  final _db = LocalDbService.instance;
  final _llm = LlmClientService.instance;
  final _inputCtrl = TextEditingController();
  final List<Map<String, String>> _messages = [
    {
      'role': 'assistant',
      'content': '你好！我们可以像聊天一样打磨新书的「卖点与金手指 → 世界观 → 人物网 → 天地双线总纲 → 黄金三章」。先说说你想写什么题材或核心脑洞？',
    },
  ];
  bool _sending = false;
  bool _committing = false;
  static const _kArchWebSearchKey = 'ui_web_search_arch_chat';
  bool _webSearch = false;
  String _error = '';

  @override
  void initState() {
    super.initState();
    _loadWebSearchPref();
  }

  Future<void> _loadWebSearchPref() async {
    final ws = await _db.getSettingValue(_kArchWebSearchKey);
    if (!mounted) return;
    setState(() => _webSearch = ws == 'true');
  }

  Future<void> _setWebSearch(bool value) async {
    if (mounted) setState(() => _webSearch = value);
    await _db.setSettingValue(_kArchWebSearchKey, value ? 'true' : 'false');
  }

  @override
  void dispose() {
    _inputCtrl.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty || _sending) return;
    final useWebSearch = _webSearch;
    setState(() {
      _messages.add({'role': 'user', 'content': text});
      _inputCtrl.clear();
      _sending = true;
      _error = '';
    });
    try {
      final settings = await _db.getSettings();
      const sys = {
        'role': 'system',
        'content':
            '你是金牌网文策划编辑，通过对话引导作者完成立项五步向导（卖点金手指/世界观/人物关系/天地双线总纲/黄金三章）。保持条理清晰、精炼有建设性；聊透后提示作者可点击「对话完成 · 一键立项」。',
      };
      final reply = await _llm.chatCompletion(
        settings,
        [sys, ..._messages],
        tier: 'architect',
        temperature: 0.75,
        scene: 'project.gacha_consultant',
        sceneDetail: '立项对话',
        enableWebSearch: useWebSearch,
      );
      if (!mounted) return;
      setState(() => _messages.add({'role': 'assistant', 'content': reply}));
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _commit() async {
    if (_messages.length < 2 || _committing) return;
    setState(() {
      _committing = true;
      _error = '';
    });
    try {
      final settings = await _db.getSettings();
      final transcript = _messages
          .map((m) => '${m['role'] == 'user' ? '作者' : '策划AI'}：${m['content']}')
          .join('\n\n');
      final raw = await _llm.chatCompletion(
        settings,
        [
          {
            'role': 'system',
            'content':
                '请把以下立项对话整理成结构化 JSON：{"title":"书名","genre":"流派","logline":"核心卖点与金手指","world_bible":"世界观Markdown","character_matrix":"人物卡Markdown","total_outline":"总纲Markdown","golden_chapters":[{"title":"第1章","outline":"细纲"}]}',
          },
          {'role': 'user', 'content': transcript},
        ],
        tier: 'architect',
        temperature: 0.35,
        scene: 'project.gacha_crystallize',
        sceneDetail: '对话立项',
      );
      final match = RegExp(r'\{[\s\S]*\}').firstMatch(raw);
      if (match == null) throw Exception('未能从对话中提取立项 JSON');
      final data = jsonDecode(match.group(0)!) as Map<String, dynamic>;
      await widget.onCommitProject(data);
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _committing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final surface = AppTheme.surfaceOf(context);
    final canvas = AppTheme.canvasOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final accent = AppTheme.accentOf(context);
    final chatBody = Column(
      children: [
        Expanded(
          child: ListView.separated(
            padding: widget.fullScreen ? const EdgeInsets.fromLTRB(12, 12, 12, 14) : EdgeInsets.zero,
            itemCount: _messages.length,
            separatorBuilder: (_, __) => const SizedBox(height: 10),
            itemBuilder: (ctx, i) {
              final m = _messages[i];
              final isUser = m['role'] == 'user';
              return Align(
                alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 520),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    color: isUser ? AppTheme.accentSoftOf(ctx) : surface,
                    border: Border.all(
                      color: isUser ? accent.withAlpha(110) : border,
                      width: 0.8,
                    ),
                  ),
                  child: isUser
                      ? Text(
                          m['content'] ?? '',
                          style: TextStyle(fontSize: 13, height: 1.55, color: ink),
                        )
                      : EditorialMarkdownView(
                          data: m['content'] ?? '',
                          fontSize: 12.5,
                          lineHeight: 1.6,
                        ),
                ),
              );
            },
          ),
        ),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
            child: Text(_error, style: const TextStyle(color: AppTheme.dangerRose, fontSize: 11.5)),
          ),
        Container(
          decoration: widget.fullScreen
              ? BoxDecoration(
                  color: surface,
                  border: Border(top: BorderSide(color: border, width: 0.7)),
                )
              : null,
          padding: widget.fullScreen ? const EdgeInsets.fromLTRB(12, 6, 12, 10) : const EdgeInsets.only(top: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: _sending ? null : () => _setWebSearch(!_webSearch),
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(width: 18, height: 18, child: Checkbox(value: _webSearch, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap, visualDensity: VisualDensity.compact, onChanged: _sending ? null : (v) => _setWebSearch(v == true))),
                      const SizedBox(width: 4),
                      Flexible(child: Text('联网检索（仅 DashScope/Qwen 生效，取消勾选后关闭）', overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: AppTheme.mutedOf(context)))),
                    ],
                  ),
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                  controller: _inputCtrl,
                  style: TextStyle(fontSize: 13, color: ink),
                  decoration: const InputDecoration(hintText: '输入你的脑洞、修改意见或追问…'),
                  onSubmitted: (_) => _send(),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _sending ? null : _send,
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                  minimumSize: Size.zero,
                ),
                child: _sending
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.send_rounded, size: 17),
              ),
            ],
          ),
            ],
          ),
        ),
      ],
    );

    if (widget.fullScreen) {
      return Scaffold(
        backgroundColor: canvas,
        appBar: AppBar(
          title: const Text('AI 对话式立项工坊', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(0.8),
            child: Divider(height: 0.8, color: border),
          ),
          actions: [
            Padding(
              padding: const EdgeInsets.only(right: 10),
              child: FilledButton.icon(
                onPressed: _committing || _sending || _messages.length < 2 ? null : _commit,
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  minimumSize: Size.zero,
                ),
                icon: _committing
                    ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.check_circle_outline, size: 14),
                label: Text(_committing ? '立项中' : '一键立项', style: const TextStyle(fontSize: 11.5)),
              ),
            ),
          ],
        ),
        body: SafeArea(top: false, child: chatBody),
      );
    }

    return AlertDialog(
      titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
      contentPadding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
      actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      title: const Text('AI 对话式立项工坊', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
      content: SizedBox(width: 680, height: 420, child: chatBody),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.pop(context),
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: const Text('关闭', style: TextStyle(fontSize: 12)),
        ),
        FilledButton.icon(
          onPressed: _committing || _sending || _messages.length < 2 ? null : _commit,
          style: FilledButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          icon: _committing
              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.check_circle_outline, size: 15),
          label: Text(_committing ? '生成档案中...' : '一键立项', style: const TextStyle(fontSize: 12)),
        ),
      ],
    );
  }
}
