import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../models/app_models.dart';
import '../../services/llm_client_service.dart';
import '../../services/local_db_service.dart';
import '../../services/mobile_intel_log_service.dart';
import '../../services/object_storage_service.dart';
import '../../services/remote_db_service.dart';
import '../../services/storage_export_service.dart';
import '../theme/app_theme.dart';
import '../widgets/adaptive_shell.dart';
import '../widgets/editorial_ui_kit.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _db = LocalDbService.instance;
  final _llm = LlmClientService.instance;
  final _obj = ObjectStorageService.instance;
  final _remote = RemoteDbService.instance;
  final _storage = StorageExportService.instance;
  final _logsSvc = MobileIntelLogService.instance;

  Map<String, dynamic>? _logsData;
  String _logLevelFilter = 'all';
  String _logSortBy = 'recent';
  bool _logsLoading = false;

  final _t2Url = TextEditingController();
  final _t2Key = TextEditingController();
  final _t2Model = TextEditingController();

  final _t1Url = TextEditingController();
  final _t1Key = TextEditingController();
  final _t1Model = TextEditingController();

  final _t3Url = TextEditingController();
  final _t3Key = TextEditingController();
  final _t3Model = TextEditingController();

  final _remoteUrlCtrl = TextEditingController();
  final _remoteKeyCtrl = TextEditingController();
  final _objEndpointCtrl = TextEditingController();
  final _objBucketCtrl = TextEditingController();
  final _objRegionCtrl = TextEditingController(text: 'auto');
  final _objKeyCtrl = TextEditingController();
  final _objSecretCtrl = TextEditingController();

  String _storageDirPath = '';
  String _storageMode = 'local';
  String _objProvider = 's3';
  String _activeSection = 'all'; // 'all' | 'models' | 'storage'
  bool _autoSyncMarkdown = true;
  bool _complianceEnabled = true;
  bool _reviewsInAiEnabled = true;

  static const _providerPresets = [
    (label: 'DeepSeek', url: 'https://api.deepseek.com/v1', model: 'deepseek-chat'),
    (label: '通义 Qwen-Plus', url: 'https://dashscope.aliyuncs.com/compatible-mode/v1', model: 'qwen-plus'),
    (label: 'Kimi Moonshot', url: 'https://api.moonshot.cn/v1', model: 'moonshot-v1-32k'),
    (label: '智谱 GLM-4', url: 'https://open.bigmodel.cn/api/paas/v4', model: 'glm-4-plus'),
  ];
  String _testStatus = '';
  String _remoteStatus = '';
  String _objStatus = '';
  bool _testing = false;
  bool _syncingRemote = false;
  bool _testingObj = false;
  bool _backupBusy = false;
  final Map<String, bool> _revealedKeys = {};

  @override
  void initState() {
    super.initState();
    _initAsync();
  }

  Future<void> _initAsync() async {
    await _load();
    await _loadSystemLogs(silent: true);
  }

  Future<void> _loadSystemLogs({bool silent = false}) async {
    if (_logsLoading) return;
    if (!silent) setState(() => _logsLoading = true);
    try {
      final res = await _logsSvc.listLogs(
        level: _logLevelFilter == 'all' ? '' : _logLevelFilter,
        sortBy: _logSortBy,
        limit: 80,
      );
      if (mounted) setState(() => _logsData = res);
    } finally {
      if (!silent && mounted) setState(() => _logsLoading = false);
    }
  }

  Future<void> _exportSystemLogsFile(String fmt) async {
    try {
      final exp = await _logsSvc.exportLogs(
        fmt: fmt,
        level: _logLevelFilter == 'all' ? '' : _logLevelFilter,
        limit: 500,
      );
      final saved = await _storage.savePlainTextFile(
        filename: exp.filename,
        content: exp.content,
        customDirPath: _storageDirPath,
      );
      _showSnack('诊断日志已导出至：\n$saved');
    } catch (e) {
      _showSnack('导出日志失败: $e');
    }
  }

  @override
  void dispose() {
    _t2Url.dispose();
    _t2Key.dispose();
    _t2Model.dispose();
    _t1Url.dispose();
    _t1Key.dispose();
    _t1Model.dispose();
    _t3Url.dispose();
    _t3Key.dispose();
    _t3Model.dispose();
    _remoteUrlCtrl.dispose();
    _remoteKeyCtrl.dispose();
    _objEndpointCtrl.dispose();
    _objBucketCtrl.dispose();
    _objRegionCtrl.dispose();
    _objKeyCtrl.dispose();
    _objSecretCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final s = await _db.getSettings();
    if (!mounted) return;
    setState(() {
      _t2Url.text = s.llmBaseUrl;
      _t2Key.text = s.llmApiKey;
      _t2Model.text = s.llmModel;
      _t1Url.text = s.architectBaseUrl;
      _t1Key.text = s.architectApiKey;
      _t1Model.text = s.architectModel;
      _t3Url.text = s.fastBaseUrl;
      _t3Key.text = s.fastApiKey;
      _t3Model.text = s.fastModel;
      _storageDirPath = s.storageDirPath;
      _storageMode = s.storageMode;
      _remoteUrlCtrl.text = s.remoteDbUrl;
      _remoteKeyCtrl.text = s.remoteDbKey;
      _objProvider = s.objProvider;
      _objEndpointCtrl.text = s.objEndpoint;
      _objBucketCtrl.text = s.objBucket;
      _objRegionCtrl.text = s.objRegion;
      _objKeyCtrl.text = s.objAccessKey;
      _objSecretCtrl.text = s.objSecretKey;
      _autoSyncMarkdown = s.autoSyncMarkdown;
      _complianceEnabled = s.complianceEnabled;
      _reviewsInAiEnabled = s.reviewsInAiEnabled;
    });
  }

  AppSettings _collectSettings() => AppSettings(
        llmBaseUrl: _t2Url.text.trim(),
        llmApiKey: _t2Key.text.trim(),
        llmModel: _t2Model.text.trim(),
        architectBaseUrl: _t1Url.text.trim(),
        architectApiKey: _t1Key.text.trim(),
        architectModel: _t1Model.text.trim(),
        fastBaseUrl: _t3Url.text.trim(),
        fastApiKey: _t3Key.text.trim(),
        fastModel: _t3Model.text.trim(),
        storageDirPath: _storageDirPath,
        storageMode: _storageMode,
        remoteDbUrl: _remoteUrlCtrl.text.trim(),
        remoteDbKey: _remoteKeyCtrl.text.trim(),
        objProvider: _objProvider,
        objEndpoint: _objEndpointCtrl.text.trim(),
        objBucket: _objBucketCtrl.text.trim(),
        objRegion: _objRegionCtrl.text.trim().isEmpty ? 'auto' : _objRegionCtrl.text.trim(),
        objAccessKey: _objKeyCtrl.text.trim(),
        objSecretKey: _objSecretCtrl.text.trim(),
        autoSyncMarkdown: _autoSyncMarkdown,
        complianceEnabled: _complianceEnabled,
        reviewsInAiEnabled: _reviewsInAiEnabled,
      );

  Future<void> _save() async {
    await _db.saveSettings(_collectSettings());
    _showSnack('已保存模型与本地存储设置');
  }

  Future<void> _testTier(String tier) async {
    setState(() {
      _testing = true;
      _testStatus = '正在校验 $tier 连通性...';
    });
    try {
      final s = _collectSettings();
      await _db.saveSettings(s);
      final res = await _llm.testConnectivity(s, tier);
      if (mounted) setState(() => _testStatus = res);
    } catch (e) {
      if (mounted) setState(() => _testStatus = '校验失败: $e');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _pickFolder() async {
    final picked = await _storage.pickStorageDirectory();
    if (picked == null || picked.trim().isEmpty) return;
    setState(() => _storageDirPath = picked.trim());
    await _db.saveSettings(_collectSettings());
    _showSnack('已设置存储文件夹：$picked');
  }

  Future<void> _exportFullBackup() async {
    if (_backupBusy) return;
    setState(() => _backupBusy = true);
    try {
      final data = await _db.exportFullBackupJson();
      final path = await _storage.exportFullBackupGz(
        backupData: data,
        customDirPath: _storageDirPath,
      );
      _showSnack('Schema v4 全量压缩备份已导出至：\n$path');
    } catch (e) {
      _showSnack('导出全量备份失败: $e');
    } finally {
      if (mounted) setState(() => _backupBusy = false);
    }
  }

  Future<void> _importFullBackup() async {
    if (_backupBusy) return;
    final picked = await _storage.pickBinaryFile(extensions: const ['gz', 'json']);
    if (picked == null || picked.bytes.isEmpty || !mounted) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认导入全量备份恢复', style: TextStyle(fontSize: 16)),
        content: Text(
          '即将导入「${picked.name}」并合并到本地数据库。\n\n'
          '• 同名作品的设定、章节与卷记忆将以备份内容为准更新；\n'
          '• 本机模型 API Key 与同步配置不会被覆盖。',
          style: const TextStyle(fontSize: 13, height: 1.5),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认恢复')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _backupBusy = true);
    try {
      final res = await _db.importFullBackupBytes(picked.bytes);
      _showSnack(
        '已恢复全量数据：${res['projects_count'] ?? 0} 部作品、${res['chapters_count'] ?? 0} 章节、${res['rag_books_count'] ?? 0} 本参考书（本地模型配置保持不变）',
      );
    } catch (e) {
      _showSnack('导入全量备份失败: $e');
    } finally {
      if (mounted) setState(() => _backupBusy = false);
    }
  }

  Future<void> _testAllTiers() async {
    setState(() {
      _testing = true;
      _testStatus = '正在并发校验 T2 / T1 / T3 全部挡位连通性...';
    });
    try {
      final s = _collectSettings();
      await _db.saveSettings(s);
      final results = <String>[];
      for (final tier in const ['writer', 'architect', 'fast']) {
        try {
          final reply = await _llm.testConnectivity(s, tier);
          results.add('$tier: ✓ $reply');
        } catch (e) {
          results.add('$tier: ✗ ${e.toString().replaceFirst('Exception: ', '')}');
        }
      }
      if (mounted) {
        setState(() => _testStatus = results.join('\n'));
      }
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 3)));
  }

  String _storageModeLabel(String mode) => switch (mode) {
        'object_storage' => '对象存储云同步',
        'remote_backend' => '远程后端数据库',
        'supabase' => 'Supabase 远程库',
        _ => '纯本地离线',
      };

  Widget _buildSecretRevealButton(String keyName, {VoidCallback? onLocalChange}) {
    final revealed = _revealedKeys[keyName] ?? false;
    return IconButton(
      tooltip: revealed ? '隐藏密钥' : '显示密钥',
      icon: Icon(
        revealed ? Icons.visibility_off_outlined : Icons.visibility_outlined,
        size: 18,
      ),
      onPressed: () {
        setState(() {
          _revealedKeys[keyName] = !revealed;
        });
        onLocalChange?.call();
      },
    );
  }

  Future<void> _pushPhoneSettingsSubPage({
    required String title,
    required String subtitle,
    required Widget Function(BuildContext ctx, StateSetter setPageState) contentBuilder,
    bool showSaveAction = true,
  }) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (pageCtx) => StatefulBuilder(
          builder: (sCtx, setPageState) {
            final surface = AppTheme.surfaceOf(sCtx);
            final border = AppTheme.borderOf(sCtx);
            final ink = AppTheme.inkOf(sCtx);
            final muted = AppTheme.mutedOf(sCtx);
            return Scaffold(
              backgroundColor: AppTheme.canvasOf(sCtx),
              appBar: AppBar(
                titleSpacing: 0,
                backgroundColor: surface,
                foregroundColor: ink,
                bottom: PreferredSize(
                  preferredSize: const Size.fromHeight(0.8),
                  child: Divider(height: 0.8, color: border),
                ),
                title: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: ink)),
                    Text(subtitle, style: TextStyle(fontSize: 11, color: muted)),
                  ],
                ),
                actions: showSaveAction
                    ? [
                        Padding(
                          padding: const EdgeInsets.only(right: 10),
                          child: FilledButton(
                            onPressed: () async {
                              await _save();
                              if (mounted) setState(() {});
                            },
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                              minimumSize: Size.zero,
                            ),
                            child: const Text('保存', style: TextStyle(fontSize: 12)),
                          ),
                        ),
                      ]
                    : null,
              ),
              body: SafeArea(
                top: false,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(14, 14, 14, 32),
                  child: contentBuilder(sCtx, setPageState),
                ),
              ),
            );
          },
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  Widget _buildPhoneSettingsHub() {
    final canvas = AppTheme.canvasOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);

    final hasWriterKey = _t2Key.text.trim().isNotEmpty;
    final writerModelName = _t2Model.text.trim().isNotEmpty ? _t2Model.text.trim() : '未设置模型';
    final objConfigured = _objEndpointCtrl.text.trim().isNotEmpty && _objBucketCtrl.text.trim().isNotEmpty;

    Widget groupedBand(List<Widget> children) => EditorialCard(
          margin: const EdgeInsets.symmetric(horizontal: 12),
          padding: EdgeInsets.zero,
          radius: 10,
          child: Column(children: children),
        );

    return Container(
      color: canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PhoneTopBar(
            leading: Text('设置', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: ink, letterSpacing: -0.2)),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: 32),
              children: [
                const EditorialSectionHeader(title: '外观与创作偏好'),
                groupedBand([
                  ValueListenableBuilder<String>(
                    valueListenable: AppTheme.themePresetNotifier,
                    builder: (context, presetId, _) {
                      final activePreset = AppTheme.presetById(presetId);
                      return Padding(
                        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  activePreset.isDark ? Icons.dark_mode_outlined : Icons.palette_outlined,
                                  size: 18,
                                  color: AppTheme.accentOf(context),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text('高定配色主题', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: ink)),
                                ),
                                Text(
                                  activePreset.name,
                                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppTheme.accentOf(context)),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            const MoshuThemePickerList(compact: true),
                          ],
                        ),
                      );
                    },
                  ),
                  Divider(height: 0.7, thickness: 0.7, indent: 14, endIndent: 14, color: border),
                  SwitchListTile(
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                    title: Text('平台违禁词本地风控', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: ink)),
                    subtitle: Text('码字体检时自动扫描平台合规红线', style: TextStyle(fontSize: 11.5, color: muted)),
                    value: _complianceEnabled,
                    onChanged: (v) async {
                      setState(() => _complianceEnabled = v);
                      await _db.saveSettings(_collectSettings());
                    },
                  ),
                  Divider(height: 0.7, thickness: 0.7, indent: 14, endIndent: 14, color: border),
                  SwitchListTile(
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                    title: Text('读者评论参与拆书与生成', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: ink)),
                    subtitle: Text('关闭后仍可正常浏览与导出 TXT+书评', style: TextStyle(fontSize: 11.5, color: muted)),
                    value: _reviewsInAiEnabled,
                    onChanged: (v) async {
                      setState(() => _reviewsInAiEnabled = v);
                      await _db.saveSettings(_collectSettings());
                    },
                  ),
                ]),
                const EditorialSectionHeader(title: '模型与跨端数据'),
                groupedBand([
                  EditorialActionTile(
                    icon: Icons.hub_outlined,
                    title: 'AI 模型路由（T2 / T1 / T3）',
                    subtitle: hasWriterKey ? '主力：$writerModelName' : '外接 OpenAI 兼容接口（DeepSeek / Qwen 等）',
                    trailingText: hasWriterKey ? '已配置' : '待配置',
                    trailingColor: hasWriterKey ? AppTheme.emeraldAccent : AppTheme.warmAmber,
                    showDivider: true,
                    onTap: () => _pushPhoneSettingsSubPage(
                      title: 'AI 模型路由配置',
                      subtitle: 'T2 创作主力 · T1 架构旗舰 · T3 极速批处理',
                      contentBuilder: (ctx, setPageState) => Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _buildTierCard(
                            title: 'T2 主力创作档（必填 · 正文扩写 / 续写）',
                            tierKey: 'writer',
                            urlCtrl: _t2Url,
                            modelCtrl: _t2Model,
                            keyCtrl: _t2Key,
                            showPresets: true,
                            onLocalChange: () => setPageState(() {}),
                          ),
                          const SizedBox(height: 12),
                          _buildTierCard(
                            title: 'T1 旗舰架构档（可选 · 留空复用 T2）',
                            tierKey: 'architect',
                            urlCtrl: _t1Url,
                            modelCtrl: _t1Model,
                            keyCtrl: _t1Key,
                            onLocalChange: () => setPageState(() {}),
                          ),
                          const SizedBox(height: 12),
                          _buildTierCard(
                            title: 'T3 极速批处理档（可选 · 留空复用 T2）',
                            tierKey: 'fast',
                            urlCtrl: _t3Url,
                            modelCtrl: _t3Model,
                            keyCtrl: _t3Key,
                            onLocalChange: () => setPageState(() {}),
                          ),
                          const SizedBox(height: 12),
                          OutlinedButton.icon(
                            onPressed: _testing
                                ? null
                                : () async {
                                    await _testAllTiers();
                                    setPageState(() {});
                                  },
                            style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 11)),
                            icon: _testing
                                ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                                : const Icon(Icons.wifi_tethering, size: 17),
                            label: const Text('一键校验全部挡位连通性', style: TextStyle(fontSize: 13)),
                          ),
                          if (_testStatus.isNotEmpty) ...[
                            const SizedBox(height: 10),
                            EditorialCard(
                              backgroundColor: AppTheme.cardOf(ctx),
                              padding: const EdgeInsets.all(12),
                              child: SelectableText(_testStatus, style: TextStyle(fontSize: 12, height: 1.55, color: AppTheme.inkOf(ctx))),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  EditorialActionTile(
                    icon: Icons.cloud_sync_outlined,
                    title: '云端同步与对象存储',
                    subtitle: objConfigured ? 'Bucket: ${_objBucketCtrl.text.trim()}' : 'S3 / 阿里云OSS / R2 / Supabase 跨端同步',
                    trailingText: _storageModeLabel(_storageMode),
                    trailingColor: _storageMode == 'local' ? muted : AppTheme.emeraldAccent,
                    showDivider: true,
                    onTap: () => _pushPhoneSettingsSubPage(
                      title: '云端同步与对象存储',
                      subtitle: '支持 S3 / OSS / R2 / Supabase 无损合并同步',
                      contentBuilder: (ctx, setPageState) => Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          EditorialCard(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('当前同步模式', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: AppTheme.inkOf(ctx))),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final entry in const [
                                      ('local', '纯本地 SQLite'),
                                      ('object_storage', '对象存储云同步（推荐）'),
                                      ('remote_backend', '远程后端服务'),
                                      ('supabase', 'Supabase REST'),
                                    ])
                                      ChoiceChip(
                                        label: Text(entry.$2, style: const TextStyle(fontSize: 11.5)),
                                        selected: _storageMode == entry.$1,
                                        onSelected: (_) {
                                          setState(() => _storageMode = entry.$1);
                                          setPageState(() {});
                                        },
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 12),
                          _buildObjectStorageCard(onStateUpdated: () => setPageState(() {})),
                          if (_storageMode != 'local' && _storageMode != 'object_storage') ...[
                            const SizedBox(height: 12),
                            _buildRemoteDbCard(onStateUpdated: () => setPageState(() {})),
                          ],
                        ],
                      ),
                    ),
                  ),
                  EditorialActionTile(
                    icon: Icons.inventory_2_outlined,
                    title: '本地备份与跨端迁移',
                    subtitle: _storageDirPath.isEmpty ? '默认文档目录 · Schema v4 全量备份' : _storageDirPath,
                    showDivider: true,
                    onTap: () => _pushPhoneSettingsSubPage(
                      title: '本地备份与跨端迁移',
                      subtitle: '导出目录 · 全量压缩备份 · 配置 JSON 迁移',
                      contentBuilder: (ctx, setPageState) => Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _buildLocalBackupCard(onStateUpdated: () => setPageState(() {})),
                          const SizedBox(height: 12),
                          _buildConfigMigrateCard(onStateUpdated: () => setPageState(() {})),
                        ],
                      ),
                    ),
                  ),
                  EditorialActionTile(
                    icon: Icons.bug_report_outlined,
                    title: '系统错误与解析日志',
                    subtitle: '自动捕获报错、解析异常与 >1s 慢请求，支持脱敏导出',
                    trailingText: '${(_logsData?['all_total'] as num?)?.toInt() ?? 0} 条',
                    trailingColor: (((_logsData?['level_counts'] as Map?)?['ERROR'] as num?)?.toInt() ?? 0) > 0
                        ? AppTheme.dangerRose
                        : muted,
                    showDivider: false,
                    onTap: () async {
                      await _loadSystemLogs();
                      if (!mounted) return;
                      _pushPhoneSettingsSubPage(
                        title: '系统诊断日志',
                        subtitle: '自动脱敏密钥 · 支持导出 .md / .json / .log 排查问题',
                        showSaveAction: false,
                        contentBuilder: (ctx, setPageState) => _buildSystemLogsCard(
                          onStateUpdated: () => setPageState(() {}),
                        ),
                      );
                    },
                  ),
                ]),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 22, 20, 8),
                  child: Text(
                    '墨枢长篇创作台 · 100% 本地 SQLite 离线运行',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 11.5, color: muted.withAlpha(180)),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildConfigMigrateCard({VoidCallback? onStateUpdated}) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('配置文件导入 / 导出（跨端迁移）', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            Text('可将模型路由、远程库与对象存储配置导出为 JSON，或在 Web/手机/平板间一键导入。', style: TextStyle(fontSize: 11.5, color: AppTheme.mutedOf(context))),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: () async {
                    final s = _collectSettings();
                    await _db.saveSettings(s);
                    final expMap = s.toSettingsMap()
                      ..['pg_dsn'] = s.remoteDbUrl
                      ..['embedding_mode'] = (await _db.getSettingValue('embedding_mode')) ?? 'local_hybrid'
                      ..['embedding_base_url'] = (await _db.getSettingValue('embedding_base_url')) ?? ''
                      ..['embedding_api_key'] = (await _db.getSettingValue('embedding_api_key')) ?? ''
                      ..['embedding_model'] = (await _db.getSettingValue('embedding_model')) ?? '';
                    final path = await _storage.exportConfigJson(
                      settingsMap: expMap,
                      customDirPath: _storageDirPath,
                    );
                    _showSnack('配置已导出至：\n$path');
                  },
                  icon: const Icon(Icons.download, size: 16),
                  label: const Text('导出配置 (.json)', style: TextStyle(fontSize: 12)),
                ),
                FilledButton.icon(
                  onPressed: () async {
                    final picked = await _storage.pickTextFile(extensions: const ['json']);
                    if (picked == null) return;
                    try {
                      final parsed = jsonDecode(picked.content) as Map<String, dynamic>;
                      final rawMap = parsed['settings'] is Map
                          ? Map<String, dynamic>.from(parsed['settings'] as Map)
                          : parsed;
                      final normMap = AppSettings.normalizeImportedMap(rawMap);
                      await _db.saveSettings(AppSettings.fromMap(normMap));
                      for (final ek in const ['embedding_mode', 'embedding_base_url', 'embedding_api_key', 'embedding_model']) {
                        if (normMap.containsKey(ek)) {
                          await _db.setSettingValue(ek, normMap[ek]!);
                        }
                      }
                      await _load();
                      onStateUpdated?.call();
                      _showSnack('配置导入成功，已立即生效！');
                    } catch (e) {
                      _showSnack('配置导入失败: $e');
                    }
                  },
                  icon: const Icon(Icons.upload_file, size: 16),
                  label: const Text('导入配置 (.json)', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildObjectStorageCard({VoidCallback? onStateUpdated}) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('对象存储 (S3 / 阿里云OSS / R2 / MinIO / Supabase)', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
            const SizedBox(height: 10),
            EditorialSegmentedControl<String>(
              items: const [
                ('s3', 'S3 兼容（OSS/R2/COS）'),
                ('supabase_storage', 'Supabase Storage'),
              ],
              selected: _objProvider == 'supabase_storage' ? 'supabase_storage' : 's3',
              onChanged: (v) {
                setState(() => _objProvider = v);
                onStateUpdated?.call();
              },
            ),
            const SizedBox(height: 8),
            TextField(controller: _objEndpointCtrl, decoration: const InputDecoration(labelText: 'Endpoint URL')),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(child: TextField(controller: _objBucketCtrl, decoration: const InputDecoration(labelText: 'Bucket'))),
                const SizedBox(width: 8),
                Expanded(child: TextField(controller: _objRegionCtrl, decoration: const InputDecoration(labelText: 'Region (如 auto)'))),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _objKeyCtrl,
              obscureText: !(_revealedKeys['obj_key'] ?? false),
              decoration: InputDecoration(
                labelText: 'Access Key / Supabase Key',
                suffixIcon: _buildSecretRevealButton('obj_key', onLocalChange: onStateUpdated),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _objSecretCtrl,
              obscureText: !(_revealedKeys['obj_secret'] ?? false),
              decoration: InputDecoration(
                labelText: 'Secret Key（Supabase 可留空）',
                suffixIcon: _buildSecretRevealButton('obj_secret', onLocalChange: onStateUpdated),
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: _testingObj
                      ? null
                      : () async {
                          setState(() {
                            _testingObj = true;
                            _objStatus = '正在上传测试文件...';
                          });
                          onStateUpdated?.call();
                          try {
                            final s = _collectSettings();
                            if (s.storageMode != 'object_storage') {
                              s.storageMode = 'object_storage';
                              _storageMode = 'object_storage';
                            }
                            await _db.saveSettings(s);
                            final url = await _obj.uploadBytes(
                              settings: s,
                              objectKey: 'moshu_writer_probe.txt',
                              data: utf8.encode('moshu-writer-app object storage ok'),
                              contentType: 'text/plain; charset=utf-8',
                            );
                            if (mounted) setState(() => _objStatus = '对象存储上传成功：$url');
                          } catch (e) {
                            if (mounted) setState(() => _objStatus = '上传失败: $e');
                          } finally {
                            if (mounted) setState(() => _testingObj = false);
                            onStateUpdated?.call();
                          }
                        },
                  icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                  label: const Text('测试对象存储上传', style: TextStyle(fontSize: 12)),
                ),
                FilledButton.icon(
                  onPressed: _testingObj
                      ? null
                      : () async {
                          setState(() {
                            _testingObj = true;
                            _objStatus = '正在上传全库到对象存储...';
                          });
                          onStateUpdated?.call();
                          try {
                            final s = _collectSettings();
                            if (s.storageMode != 'object_storage') {
                              s.storageMode = 'object_storage';
                              _storageMode = 'object_storage';
                            }
                            await _db.saveSettings(s);
                            final cnt = await _obj.pushWorkspaceToCloud(s, _db);
                            if (mounted) setState(() => _objStatus = '已上传 $cnt 部作品到对象存储（sync/moshu_cloud_sync.json）');
                          } catch (e) {
                            if (mounted) setState(() => _objStatus = '云同步上传失败: $e');
                          } finally {
                            if (mounted) setState(() => _testingObj = false);
                            onStateUpdated?.call();
                          }
                        },
                  icon: const Icon(Icons.sync, size: 16),
                  label: const Text('上传全库到对象存储', style: TextStyle(fontSize: 12)),
                ),
                OutlinedButton.icon(
                  onPressed: _testingObj
                      ? null
                      : () async {
                          final ok = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              title: const Text('确认从云端拉取合并', style: TextStyle(fontSize: 16)),
                              content: const Text(
                                '即将从对象存储拉取 sync/moshu_cloud_sync.json、参考书库与拆书榜单并合并到本地，同名作品与章节将以云端版本为准更新。',
                                style: TextStyle(fontSize: 13, height: 1.5),
                              ),
                              actions: [
                                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
                                FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认拉取')),
                              ],
                            ),
                          );
                          if (ok != true || !mounted) return;
                          setState(() {
                            _testingObj = true;
                            _objStatus = '正在从对象存储拉取并合并...';
                          });
                          onStateUpdated?.call();
                          try {
                            final s = _collectSettings();
                            if (s.storageMode != 'object_storage') {
                              s.storageMode = 'object_storage';
                              _storageMode = 'object_storage';
                            }
                            await _db.saveSettings(s);
                            final cnt = await _obj.pullWorkspaceFromCloud(s, _db);
                            var disc = const <String, int>{};
                            try {
                              disc = await _obj.pullAllDiscoveryFromCloud(s, _db);
                            } catch (_) {}
                            final ragCnt = disc['rag_books'] ?? 0;
                            final repCnt = disc['book_reports'] ?? 0;
                            final rankCnt = disc['rank_lists'] ?? 0;
                            if (mounted) {
                              setState(() => _objStatus =
                                  '已从对象存储拉取并合并 $cnt 部作品、$ragCnt 本参考书、$repCnt 份拆书、$rankCnt 个榜单到本地');
                            }
                          } catch (e) {
                            if (mounted) setState(() => _objStatus = '云同步拉取失败: $e');
                          } finally {
                            if (mounted) setState(() => _testingObj = false);
                            onStateUpdated?.call();
                          }
                        },
                  icon: const Icon(Icons.cloud_download_outlined, size: 16),
                  label: const Text('从对象存储拉取到本地', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
            if (_objStatus.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(_objStatus, style: TextStyle(fontSize: 11.5, color: AppTheme.secondaryInkOf(context))),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildRemoteDbCard({VoidCallback? onStateUpdated}) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('远程数据库连接', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
            const SizedBox(height: 10),
            TextField(
              controller: _remoteUrlCtrl,
              decoration: InputDecoration(
                labelText: _storageMode == 'supabase'
                    ? 'Supabase / PostgREST URL (如 https://xxx.supabase.co)'
                    : '远程服务端地址 (如 http://192.168.1.10:8000)',
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _remoteKeyCtrl,
              obscureText: !(_revealedKeys['remote_key'] ?? false),
              decoration: InputDecoration(
                labelText: _storageMode == 'supabase'
                    ? 'Supabase API Key / Bearer Token'
                    : '认证 Token（可选）',
                suffixIcon: _buildSecretRevealButton('remote_key', onLocalChange: onStateUpdated),
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: _syncingRemote
                      ? null
                      : () async {
                          setState(() {
                            _syncingRemote = true;
                            _remoteStatus = '正在连接远程数据库...';
                          });
                          onStateUpdated?.call();
                          try {
                            final s = _collectSettings();
                            await _db.saveSettings(s);
                            final msg = await _remote.testConnection(s);
                            if (mounted) setState(() => _remoteStatus = msg);
                          } catch (e) {
                            if (mounted) setState(() => _remoteStatus = '连接失败: $e');
                          } finally {
                            if (mounted) setState(() => _syncingRemote = false);
                            onStateUpdated?.call();
                          }
                        },
                  icon: const Icon(Icons.cloud_done_outlined, size: 16),
                  label: const Text('测试远程连接', style: TextStyle(fontSize: 12)),
                ),
                FilledButton.icon(
                  onPressed: _syncingRemote
                      ? null
                      : () async {
                          setState(() {
                            _syncingRemote = true;
                            _remoteStatus = '正在上传本地数据到远程数据库...';
                          });
                          onStateUpdated?.call();
                          try {
                            final s = _collectSettings();
                            await _db.saveSettings(s);
                            final cnt = await _remote.pushLocalToRemote(s, _db);
                            if (mounted) setState(() => _remoteStatus = '已同步 $cnt 部作品到远程数据库');
                          } catch (e) {
                            if (mounted) setState(() => _remoteStatus = '上传失败: $e');
                          } finally {
                            if (mounted) setState(() => _syncingRemote = false);
                            onStateUpdated?.call();
                          }
                        },
                  icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                  label: const Text('上传本地到远程', style: TextStyle(fontSize: 12)),
                ),
                OutlinedButton.icon(
                  onPressed: _syncingRemote
                      ? null
                      : () async {
                          setState(() {
                            _syncingRemote = true;
                            _remoteStatus = '正在从远程数据库拉取...';
                          });
                          onStateUpdated?.call();
                          try {
                            final s = _collectSettings();
                            await _db.saveSettings(s);
                            final cnt = await _remote.pullRemoteToLocal(s, _db);
                            if (mounted) setState(() => _remoteStatus = '已从远程拉取并更新 $cnt 部作品到本地');
                          } catch (e) {
                            if (mounted) setState(() => _remoteStatus = '拉取失败: $e');
                          } finally {
                            if (mounted) setState(() => _syncingRemote = false);
                            onStateUpdated?.call();
                          }
                        },
                  icon: const Icon(Icons.cloud_download_outlined, size: 16),
                  label: const Text('从远程拉取到本地', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
            if (_remoteStatus.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(_remoteStatus, style: TextStyle(fontSize: 12, color: AppTheme.secondaryInkOf(context))),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildLocalBackupCard({VoidCallback? onStateUpdated}) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('存储文件夹与全量数据备份 / 恢复（Schema v4 · 跨端互通）', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
            const SizedBox(height: 4),
            Text(
              '支持直接导入桌面/Web 端导出的 .json.gz 或 .json 全量业务备份，恢复作品、章节、卷记忆与参考书库（不动本机 API 配置）。',
              style: TextStyle(fontSize: 11.5, color: AppTheme.mutedOf(context)),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: Text(
                    _storageDirPath.isEmpty ? '当前使用 App 默认文档目录' : '自定义目录：$_storageDirPath',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: () async {
                    await _pickFolder();
                    onStateUpdated?.call();
                  },
                  icon: const Icon(Icons.folder_open, size: 16),
                  label: const Text('选择文件夹', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
            const SizedBox(height: 6),
            SwitchListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('保存章节时自动同步 Markdown / 全本 TXT 到该目录', style: TextStyle(fontSize: 12)),
              value: _autoSyncMarkdown,
              onChanged: (v) {
                setState(() => _autoSyncMarkdown = v);
                onStateUpdated?.call();
              },
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: _backupBusy
                      ? null
                      : () async {
                          await _exportFullBackup();
                          onStateUpdated?.call();
                        },
                  icon: const Icon(Icons.download, size: 16),
                  label: Text(_backupBusy ? '处理中...' : '导出全量备份 (.json.gz)', style: const TextStyle(fontSize: 12)),
                ),
                OutlinedButton.icon(
                  onPressed: _backupBusy
                      ? null
                      : () async {
                          await _importFullBackup();
                          onStateUpdated?.call();
                        },
                  icon: const Icon(Icons.restore, size: 16),
                  label: const Text('导入全量恢复 (.json.gz / .json)', style: TextStyle(fontSize: 12)),
                ),
                if (_storageDirPath.isNotEmpty)
                  TextButton(
                    onPressed: () {
                      setState(() => _storageDirPath = '');
                      onStateUpdated?.call();
                    },
                    child: const Text('恢复默认目录', style: TextStyle(fontSize: 12)),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isWide = MediaQuery.of(context).size.width >= kPadBreakpoint;
    if (!isWide) {
      return _buildPhoneSettingsHub();
    }
    final surface = AppTheme.surfaceOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final showModels = !isWide || _activeSection == 'all' || _activeSection == 'models';
    final showStorage = !isWide || _activeSection == 'all' || _activeSection == 'storage';
    final showLogs = !isWide || _activeSection == 'all' || _activeSection == 'logs';

    final scrollBody = SingleChildScrollView(
      padding: EdgeInsets.all(isWide ? 20 : 14),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 880),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!isWide) ...[
                Row(
                  children: [
                    const Expanded(
                      child: Text('存储、外观与模型设置', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
                    ),
                    FilledButton.icon(
                      onPressed: _save,
                      style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
                      icon: const Icon(Icons.save, size: 15),
                      label: const Text('保存', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'App 100% 本地运行（内置 SQLite），外接任意 OpenAI 兼容接口即可使用 AI 能力。',
                  style: TextStyle(fontSize: 11.5, color: AppTheme.mutedOf(context)),
                ),
                const SizedBox(height: 12),
              ],
              if (showModels) ...[
                _buildTierCard(
                  title: 'T2 主力创作档（必填 · 正文扩写 / 续写）',
                  tierKey: 'writer',
                  urlCtrl: _t2Url,
                  modelCtrl: _t2Model,
                  keyCtrl: _t2Key,
                  showPresets: true,
                ),
                const SizedBox(height: 10),
                _buildTierCard(
                  title: 'T1 旗舰架构档（可选 · 灵感抽卡 / 多本融合 / 世界观总纲，留空复用 T2）',
                  tierKey: 'architect',
                  urlCtrl: _t1Url,
                  modelCtrl: _t1Model,
                  keyCtrl: _t1Key,
                ),
                const SizedBox(height: 10),
                _buildTierCard(
                  title: 'T3 极速批处理档（可选 · 半成品反推，留空复用 T2）',
                  tierKey: 'fast',
                  urlCtrl: _t3Url,
                  modelCtrl: _t3Model,
                  keyCtrl: _t3Key,
                ),
                if (_testStatus.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: border),
                      color: surface,
                    ),
                    child: Text(_testStatus, style: const TextStyle(fontSize: 12, height: 1.5)),
                  ),
                ],
                const SizedBox(height: 12),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    child: Column(
                      children: [
                        SwitchListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: const Text('开启平台违禁词/敏感词本地风控扫描', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500)),
                          value: _complianceEnabled,
                          onChanged: (v) => setState(() => _complianceEnabled = v),
                        ),
                        Divider(height: 1, color: border),
                        SwitchListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: const Text('读者评论参与拆书分析与小说生成', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500)),
                          subtitle: const Text(
                            '关闭后 AI 拆书与写作参考不再注入书评/段评，但仍可随时浏览与导出 TXT+书评',
                            style: TextStyle(fontSize: 10.5),
                          ),
                          value: _reviewsInAiEnabled,
                          onChanged: (v) => setState(() => _reviewsInAiEnabled = v),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (showStorage) ...[
                ValueListenableBuilder<ThemeMode>(
                  valueListenable: AppTheme.themeModeNotifier,
                  builder: (context, mode, _) {
                    final isDark = mode == ThemeMode.dark;
                    return Card(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                        child: Row(
                          children: [
                            Icon(
                              isDark ? Icons.dark_mode_outlined : Icons.light_mode_outlined,
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('界面外观主题', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                                  Text(
                                    isDark ? '当前：墨夜深色（Graphite Dark）' : '当前：素纸浅色（Editorial Light）',
                                    style: TextStyle(fontSize: 11, color: AppTheme.mutedOf(context)),
                                  ),
                                ],
                              ),
                            ),
                            SegmentedButton<ThemeMode>(
                              segments: const [
                                ButtonSegment(value: ThemeMode.light, label: Text('素纸', style: TextStyle(fontSize: 12))),
                                ButtonSegment(value: ThemeMode.dark, label: Text('墨夜', style: TextStyle(fontSize: 12))),
                              ],
                              selected: {mode},
                              onSelectionChanged: (sel) async {
                                final next = sel.first;
                                final presetId = next == ThemeMode.dark ? 'obsidian' : 'editorial';
                                AppTheme.setPreset(presetId);
                                await _db.setSettingValue('ui_theme_preset', presetId);
                                await _db.setSettingValue('ui_theme_mode', next == ThemeMode.dark ? 'dark' : 'light');
                              },
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 12),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('配置文件导入 / 导出（跨端迁移）', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 6),
                        Text('可将模型路由、远程库与对象存储配置导出为 JSON，或在 Web/手机/平板间一键导入。', style: TextStyle(fontSize: 11, color: AppTheme.mutedOf(context))),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            OutlinedButton.icon(
                              onPressed: () async {
                                final s = _collectSettings();
                                await _db.saveSettings(s);
                                final path = await _storage.exportConfigJson(
                                  settingsMap: s.toSettingsMap(),
                                  customDirPath: _storageDirPath,
                                );
                                _showSnack('配置已导出至：\n$path');
                              },
                              icon: const Icon(Icons.download, size: 16),
                              label: const Text('导出配置 (.json)', style: TextStyle(fontSize: 12)),
                            ),
                            FilledButton.icon(
                              onPressed: () async {
                                final picked = await _storage.pickTextFile(extensions: const ['json']);
                                if (picked == null) return;
                                try {
                                  final parsed = jsonDecode(picked.content) as Map<String, dynamic>;
                                  final rawMap = parsed['settings'] is Map
                                      ? Map<String, dynamic>.from(parsed['settings'] as Map)
                                      : parsed;
                                  final strMap = rawMap.map((k, v) => MapEntry(k.toString(), v.toString()));
                                  await _db.saveSettings(AppSettings.fromMap(strMap));
                                  await _load();
                                  _showSnack('配置导入成功，已立即生效！');
                                } catch (e) {
                                  _showSnack('配置导入失败: $e');
                                }
                              },
                              icon: const Icon(Icons.upload_file, size: 16),
                              label: const Text('导入配置 (.json)', style: TextStyle(fontSize: 12)),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('对象存储 (S3 / 阿里云OSS / R2 / MinIO / Supabase)', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 8),
                        DropdownButtonFormField<String>(
                          initialValue: _objProvider,
                          isExpanded: true,
                          decoration: const InputDecoration(labelText: '对象存储类型'),
                          items: const [
                            DropdownMenuItem(value: 's3', child: Text('S3 兼容（阿里云OSS / 腾讯云COS / R2 / MinIO）')),
                            DropdownMenuItem(value: 'supabase_storage', child: Text('Supabase Storage')),
                          ],
                          onChanged: (v) => setState(() => _objProvider = v ?? 's3'),
                        ),
                        const SizedBox(height: 8),
                        TextField(controller: _objEndpointCtrl, decoration: const InputDecoration(labelText: 'Endpoint URL')),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(child: TextField(controller: _objBucketCtrl, decoration: const InputDecoration(labelText: 'Bucket'))),
                            const SizedBox(width: 8),
                            Expanded(child: TextField(controller: _objRegionCtrl, decoration: const InputDecoration(labelText: 'Region (如 auto)'))),
                          ],
                        ),
                        const SizedBox(height: 8),
                        TextField(controller: _objKeyCtrl, obscureText: true, decoration: const InputDecoration(labelText: 'Access Key / Supabase Key')),
                        const SizedBox(height: 8),
                        TextField(controller: _objSecretCtrl, obscureText: true, decoration: const InputDecoration(labelText: 'Secret Key（Supabase 可留空）')),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            OutlinedButton.icon(
                              onPressed: _testingObj
                                  ? null
                                  : () async {
                                      setState(() {
                                        _testingObj = true;
                                        _objStatus = '正在上传测试文件...';
                                      });
                                      try {
                                        final s = _collectSettings();
                                        await _db.saveSettings(s);
                                        final url = await _obj.uploadBytes(
                                          settings: s,
                                          objectKey: 'moshu_writer_probe.txt',
                                          data: utf8.encode('moshu-writer-app object storage ok'),
                                          contentType: 'text/plain; charset=utf-8',
                                        );
                                        if (mounted) setState(() => _objStatus = '对象存储上传成功：$url');
                                      } catch (e) {
                                        if (mounted) setState(() => _objStatus = '上传失败: $e');
                                      } finally {
                                        if (mounted) setState(() => _testingObj = false);
                                      }
                                    },
                              icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                              label: const Text('测试对象存储上传', style: TextStyle(fontSize: 12)),
                            ),
                            FilledButton.icon(
                              onPressed: _testingObj
                                  ? null
                                  : () async {
                                      setState(() {
                                        _testingObj = true;
                                        _objStatus = '正在上传全库到对象存储...';
                                      });
                                      try {
                                        final s = _collectSettings();
                                        await _db.saveSettings(s);
                                        final cnt = await _obj.pushWorkspaceToCloud(s, _db);
                                        if (mounted) setState(() => _objStatus = '已上传 $cnt 部作品到对象存储（sync/moshu_cloud_sync.json）');
                                      } catch (e) {
                                        if (mounted) setState(() => _objStatus = '云同步上传失败: $e');
                                      } finally {
                                        if (mounted) setState(() => _testingObj = false);
                                      }
                                    },
                              icon: const Icon(Icons.sync, size: 16),
                              label: const Text('上传全库到对象存储', style: TextStyle(fontSize: 12)),
                            ),
                            OutlinedButton.icon(
                              onPressed: _testingObj
                                  ? null
                                  : () async {
                                      final ok = await showDialog<bool>(
                                        context: context,
                                        builder: (ctx) => AlertDialog(
                                          title: const Text('确认从云端拉取合并', style: TextStyle(fontSize: 16)),
                                          content: const Text(
                                            '即将从对象存储拉取 sync/moshu_cloud_sync.json 并合并到本地，同名作品与章节将以云端版本为准更新。',
                                            style: TextStyle(fontSize: 13, height: 1.5),
                                          ),
                                          actions: [
                                            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
                                            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认拉取')),
                                          ],
                                        ),
                                      );
                                      if (ok != true || !mounted) return;
                                      setState(() {
                                        _testingObj = true;
                                        _objStatus = '正在从对象存储拉取并合并...';
                                      });
                                      try {
                                        final s = _collectSettings();
                                        await _db.saveSettings(s);
                                        final cnt = await _obj.pullWorkspaceFromCloud(s, _db);
                                        if (mounted) setState(() => _objStatus = '已从对象存储拉取并合并 $cnt 部作品到本地');
                                      } catch (e) {
                                        if (mounted) setState(() => _objStatus = '云同步拉取失败: $e');
                                      } finally {
                                        if (mounted) setState(() => _testingObj = false);
                                      }
                                    },
                              icon: const Icon(Icons.cloud_download_outlined, size: 16),
                              label: const Text('从对象存储拉取到本地', style: TextStyle(fontSize: 12)),
                            ),
                          ],
                        ),
                        if (_objStatus.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Text(_objStatus, style: TextStyle(fontSize: 11, color: AppTheme.secondaryInkOf(context))),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('数据存储模式与远程数据库同步', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final entry in const [
                              ('local', '纯本地 SQLite（离线）'),
                              ('object_storage', '对象存储云同步（推荐 · 0~5元/年）'),
                              ('remote_backend', '远程后端数据库 (/api/projects)'),
                              ('supabase', '远程 PostgreSQL (Supabase REST)'),
                            ])
                              ChoiceChip(
                                label: Text(entry.$2, style: const TextStyle(fontSize: 11)),
                                selected: _storageMode == entry.$1,
                                onSelected: (_) => setState(() => _storageMode = entry.$1),
                              ),
                          ],
                        ),
                        if (_storageMode != 'local' && _storageMode != 'object_storage') ...[
                          const SizedBox(height: 10),
                          TextField(
                            controller: _remoteUrlCtrl,
                            decoration: InputDecoration(
                              labelText: _storageMode == 'supabase'
                                  ? 'Supabase / PostgREST URL (如 https://xxx.supabase.co)'
                                  : '远程服务端地址 (如 http://192.168.1.10:8000)',
                            ),
                          ),
                          const SizedBox(height: 8),
                          TextField(
                            controller: _remoteKeyCtrl,
                            obscureText: true,
                            decoration: InputDecoration(
                              labelText: _storageMode == 'supabase'
                                  ? 'Supabase API Key / Bearer Token'
                                  : '认证 Token（可选）',
                            ),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              OutlinedButton.icon(
                                onPressed: _syncingRemote
                                    ? null
                                    : () async {
                                        setState(() {
                                          _syncingRemote = true;
                                          _remoteStatus = '正在连接远程数据库...';
                                        });
                                        try {
                                          final s = _collectSettings();
                                          await _db.saveSettings(s);
                                          final msg = await _remote.testConnection(s);
                                          if (mounted) setState(() => _remoteStatus = msg);
                                        } catch (e) {
                                          if (mounted) setState(() => _remoteStatus = '连接失败: $e');
                                        } finally {
                                          if (mounted) setState(() => _syncingRemote = false);
                                        }
                                      },
                                icon: const Icon(Icons.cloud_done_outlined, size: 16),
                                label: const Text('测试远程连接', style: TextStyle(fontSize: 12)),
                              ),
                              FilledButton.icon(
                                onPressed: _syncingRemote
                                    ? null
                                    : () async {
                                        setState(() {
                                          _syncingRemote = true;
                                          _remoteStatus = '正在上传本地数据到远程数据库...';
                                        });
                                        try {
                                          final s = _collectSettings();
                                          await _db.saveSettings(s);
                                          final cnt = await _remote.pushLocalToRemote(s, _db);
                                          if (mounted) setState(() => _remoteStatus = '已同步 $cnt 部作品到远程数据库');
                                        } catch (e) {
                                          if (mounted) setState(() => _remoteStatus = '上传失败: $e');
                                        } finally {
                                          if (mounted) setState(() => _syncingRemote = false);
                                        }
                                      },
                                icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                                label: const Text('上传本地到远程', style: TextStyle(fontSize: 12)),
                              ),
                              OutlinedButton.icon(
                                onPressed: _syncingRemote
                                    ? null
                                    : () async {
                                        setState(() {
                                          _syncingRemote = true;
                                          _remoteStatus = '正在从远程数据库拉取...';
                                        });
                                        try {
                                          final s = _collectSettings();
                                          await _db.saveSettings(s);
                                          final cnt = await _remote.pullRemoteToLocal(s, _db);
                                          if (mounted) setState(() => _remoteStatus = '已从远程拉取并更新 $cnt 部作品到本地');
                                        } catch (e) {
                                          if (mounted) setState(() => _remoteStatus = '拉取失败: $e');
                                        } finally {
                                          if (mounted) setState(() => _syncingRemote = false);
                                        }
                                      },
                                icon: const Icon(Icons.cloud_download_outlined, size: 16),
                                label: const Text('从远程拉取到本地', style: TextStyle(fontSize: 12)),
                              ),
                            ],
                          ),
                          if (_remoteStatus.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Text(_remoteStatus, style: TextStyle(fontSize: 12, color: AppTheme.secondaryInkOf(context))),
                          ],
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('存储文件夹与全量数据备份 / 恢复（Schema v4 · 跨端互通）', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 4),
                        Text(
                          '支持直接导入桌面/Web 端导出的 .json.gz 或 .json 全量业务备份，恢复作品、章节、卷记忆与参考书库（不动本机 API 配置）。',
                          style: TextStyle(fontSize: 11, color: AppTheme.mutedOf(context)),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                _storageDirPath.isEmpty ? '当前使用 App 默认文档目录' : '自定义目录：$_storageDirPath',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                            const SizedBox(width: 8),
                            OutlinedButton.icon(
                              onPressed: _pickFolder,
                              icon: const Icon(Icons.folder_open, size: 16),
                              label: const Text('选择文件夹', style: TextStyle(fontSize: 12)),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        SwitchListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: const Text('保存章节时自动同步 Markdown / 全本 TXT 到该目录', style: TextStyle(fontSize: 12)),
                          value: _autoSyncMarkdown,
                          onChanged: (v) => setState(() => _autoSyncMarkdown = v),
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilledButton.icon(
                              onPressed: _backupBusy ? null : _exportFullBackup,
                              icon: const Icon(Icons.download, size: 16),
                              label: Text(_backupBusy ? '处理中...' : '导出全量备份 (.json.gz)', style: const TextStyle(fontSize: 12)),
                            ),
                            OutlinedButton.icon(
                              onPressed: _backupBusy ? null : _importFullBackup,
                              icon: const Icon(Icons.restore, size: 16),
                              label: const Text('导入全量恢复 (.json.gz / .json)', style: TextStyle(fontSize: 12)),
                            ),
                            if (_storageDirPath.isNotEmpty)
                              TextButton(
                                onPressed: () => setState(() => _storageDirPath = ''),
                                child: const Text('恢复默认目录', style: TextStyle(fontSize: 12)),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (showLogs) ...[
                _buildSystemLogsCard(),
                const SizedBox(height: 12),
              ],
              if (!isWide) ...[
                const SizedBox(height: 14),
                FilledButton.icon(
                  onPressed: _save,
                  icon: const Icon(Icons.save, size: 16),
                  label: const Text('保存全部配置'),
                ),
              ],
            ],
          ),
        ),
      ),
    );

    if (!isWide) return scrollBody;

    // Large screen (>= 840dp): Desktop SettingsView sticky header bar + segmented section filter
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          decoration: BoxDecoration(
            color: surface,
            border: Border(bottom: BorderSide(color: border)),
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 880),
              child: Wrap(
                spacing: 12,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('模型路由与跨端存储设置', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.bold, color: ink)),
                      Text(
                        '三档模型分流 · 对象存储云同步 · 跨端无损备份',
                        style: TextStyle(fontSize: 11, color: muted),
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      for (final sec in const [
                        ('all', '全部'),
                        ('models', '模型路由'),
                        ('storage', '云端同步'),
                        ('logs', '系统日志'),
                      ])
                        ChoiceChip(
                          label: Text(sec.$2, style: const TextStyle(fontSize: 11.5)),
                          visualDensity: VisualDensity.compact,
                          selected: _activeSection == sec.$1,
                          onSelected: (_) {
                            setState(() => _activeSection = sec.$1);
                            if (sec.$1 == 'logs' || sec.$1 == 'all') _loadSystemLogs();
                          },
                        ),
                      OutlinedButton.icon(
                        onPressed: _testing ? null : _testAllTiers,
                        style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7)),
                        icon: _testing
                            ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.wifi, size: 15),
                        label: const Text('校验全挡位', style: TextStyle(fontSize: 12)),
                      ),
                      FilledButton.icon(
                        onPressed: _save,
                        style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8)),
                        icon: const Icon(Icons.save, size: 15),
                        label: const Text('保存配置', style: TextStyle(fontSize: 12)),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
        Expanded(child: scrollBody),
      ],
    );
  }

  Widget _buildSystemLogsCard({VoidCallback? onStateUpdated}) {
    final items = ((_logsData?['items'] as List?) ?? const []).cast<Map<String, dynamic>>();
    final lvCounts = (_logsData?['level_counts'] as Map?) ?? const {};
    final total = (_logsData?['all_total'] as num?)?.toInt() ?? 0;
    final errCnt = ((lvCounts['ERROR'] as num?)?.toInt() ?? 0) + ((lvCounts['CRITICAL'] as num?)?.toInt() ?? 0);
    final warnCnt = (lvCounts['WARNING'] as num?)?.toInt() ?? 0;
    final parseCnt = (lvCounts['PARSE'] as num?)?.toInt() ?? 0;
    final slowCnt = (lvCounts['SLOW'] as num?)?.toInt() ?? 0;
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final border = AppTheme.borderOf(context);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.bug_report_outlined, size: 18, color: AppTheme.warmAmber),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '系统错误、解析异常与慢请求日志（共 $total 条）',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: ink),
                  ),
                ),
                IconButton(
                  icon: _logsLoading
                      ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.refresh, size: 18),
                  onPressed: () async {
                    await _loadSystemLogs();
                    onStateUpdated?.call();
                  },
                ),
              ],
            ),
            Text(
              '错误 $errCnt · 警告 $warnCnt · 解析 $parseCnt · 慢请求(>1s) $slowCnt（已自动脱敏密钥与 Cookie）',
              style: TextStyle(fontSize: 11.5, color: muted),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final lv in const [('all', '全部'), ('ERROR', '错误'), ('WARNING', '警告'), ('PARSE', '解析'), ('SLOW', '慢请求')])
                  ChoiceChip(
                    label: Text(lv.$2, style: const TextStyle(fontSize: 11)),
                    visualDensity: VisualDensity.compact,
                    selected: _logLevelFilter == lv.$1,
                    onSelected: (_) async {
                      setState(() => _logLevelFilter = lv.$1);
                      await _loadSystemLogs();
                      onStateUpdated?.call();
                    },
                  ),
                ChoiceChip(
                  label: Text(_logSortBy == 'slowest' ? '按耗时最慢' : '按最新时间', style: const TextStyle(fontSize: 11)),
                  visualDensity: VisualDensity.compact,
                  selected: _logSortBy == 'slowest',
                  onSelected: (_) async {
                    setState(() => _logSortBy = _logSortBy == 'slowest' ? 'recent' : 'slowest');
                    await _loadSystemLogs();
                    onStateUpdated?.call();
                  },
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: () => _exportSystemLogsFile('md'),
                  icon: const Icon(Icons.description_outlined, size: 15),
                  label: const Text('导出诊断报告 (.md)', style: TextStyle(fontSize: 11.5)),
                ),
                OutlinedButton(
                  onPressed: () => _exportSystemLogsFile('log'),
                  child: const Text('导出 .log', style: TextStyle(fontSize: 11.5)),
                ),
                OutlinedButton(
                  onPressed: items.isEmpty
                      ? null
                      : () {
                          final summary = items
                              .take(10)
                              .map((it) => '#${it['id']} [${it['level']}] ${it['created_at']} (${it['source']}) ${it['message']}')
                              .join('\n');
                          Clipboard.setData(ClipboardData(text: summary));
                          _showSnack('已复制最近 ${items.take(10).length} 条日志摘要');
                        },
                  child: const Text('复制近10条', style: TextStyle(fontSize: 11.5)),
                ),
                TextButton(
                  onPressed: total == 0
                      ? null
                      : () async {
                          final deleted = await _logsSvc.clearLogs();
                          await _loadSystemLogs();
                          onStateUpdated?.call();
                          _showSnack('已清空 $deleted 条系统日志');
                        },
                  child: const Text('清空日志', style: TextStyle(fontSize: 11.5, color: AppTheme.dangerRose)),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (items.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 16),
                child: Center(
                  child: Text('当前筛选条件下暂无异常日志，运行平稳。', style: TextStyle(fontSize: 12, color: muted)),
                ),
              )
            else
              Column(
                children: items.take(25).map((it) {
                  final lv = (it['level'] ?? 'ERROR').toString();
                  final det = (it['detail'] ?? '').toString();
                  final badgeColor = lv == 'ERROR' || lv == 'CRITICAL'
                      ? AppTheme.dangerRose
                      : lv == 'PARSE'
                          ? AppTheme.warmAmber
                          : lv == 'SLOW'
                              ? Colors.lightBlueAccent
                              : muted;
                  return Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                              decoration: BoxDecoration(
                                color: badgeColor.withAlpha(32),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(lv, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: badgeColor)),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                '${it['source'] ?? ''}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 10.5, color: muted),
                              ),
                            ),
                            Text('${it['created_at'] ?? ''}', style: TextStyle(fontSize: 10, color: muted)),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text('${it['message'] ?? ''}', style: TextStyle(fontSize: 12, color: ink, height: 1.4)),
                        if (det.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            det.length > 260 ? '${det.substring(0, 260)}...' : det,
                            style: TextStyle(fontSize: 10.5, color: muted, fontFamily: 'monospace'),
                          ),
                        ],
                      ],
                    ),
                  );
                }).toList(),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildTierCard({
    required String title,
    required String tierKey,
    required TextEditingController urlCtrl,
    required TextEditingController modelCtrl,
    required TextEditingController keyCtrl,
    bool showPresets = false,
    VoidCallback? onLocalChange,
  }) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: AppTheme.inkOf(context)),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: _testing
                      ? null
                      : () async {
                          await _testTier(tierKey);
                          onLocalChange?.call();
                        },
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    minimumSize: Size.zero,
                  ),
                  child: const Text('测试连通', style: TextStyle(fontSize: 11)),
                ),
              ],
            ),
            if (showPresets) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('快捷填充：', style: TextStyle(fontSize: 11, color: AppTheme.mutedOf(context))),
                  for (final p in _providerPresets)
                    ActionChip(
                      label: Text(p.label, style: const TextStyle(fontSize: 11)),
                      visualDensity: VisualDensity.compact,
                      onPressed: () {
                        setState(() {
                          urlCtrl.text = p.url;
                          modelCtrl.text = p.model;
                        });
                        onLocalChange?.call();
                      },
                    ),
                ],
              ),
            ],
            const SizedBox(height: 10),
            TextField(
              controller: urlCtrl,
              decoration: InputDecoration(
                labelText: tierKey == 'writer'
                    ? 'Base URL (如 https://api.deepseek.com/v1)'
                    : 'Base URL（留空复用 T2 主力模型）',
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: modelCtrl,
              decoration: InputDecoration(
                labelText: switch (tierKey) {
                  'architect' => 'Model（如 deepseek-reasoner，留空复用 T2）',
                  'fast' => 'Model（如 qwen-flash，留空复用 T2）',
                  _ => 'Model (如 deepseek-chat)',
                },
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: keyCtrl,
              obscureText: !(_revealedKeys[tierKey] ?? false),
              decoration: InputDecoration(
                labelText: tierKey == 'writer' ? 'API Key' : 'API Key（留空复用 T2）',
                suffixIcon: _buildSecretRevealButton(tierKey, onLocalChange: onLocalChange),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
