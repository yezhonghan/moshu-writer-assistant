import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'services/local_db_service.dart';
import 'services/object_storage_service.dart';
import 'services/webnovel_engine.dart';
import 'ui/screens/discovery_hub_screen.dart';
import 'ui/screens/project_assets_screen.dart';
import 'ui/screens/settings_screen.dart';
import 'ui/screens/writer_workbench_screen.dart';
import 'ui/theme/app_theme.dart';
import 'ui/widgets/adaptive_shell.dart';
import 'ui/widgets/desktop_webview_shell.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await WebnovelEngine.ensureRulesLoaded();
  try {
    final savedPreset = await LocalDbService.instance.getSettingValue('ui_theme_preset');
    if (savedPreset != null && savedPreset.trim().isNotEmpty) {
      AppTheme.setPreset(savedPreset.trim());
    } else {
      final savedTheme = await LocalDbService.instance.getSettingValue('ui_theme_mode');
      if (savedTheme == 'dark') {
        AppTheme.setPreset('obsidian');
      }
    }
  } catch (_) {}
  // Startup cloud sync runs silently in background after first frame so app opens immediately.
  runApp(const MoshuWriterApp());
}

class MoshuWriterApp extends StatelessWidget {
  /// On real Android large screens (>= 840dp), defaults to true so the exact Desktop React UI
  /// runs offline via [DesktopWebViewShell]. Can be overridden in widget tests.
  final bool? useDesktopWebViewOnLargeScreen;

  const MoshuWriterApp({super.key, this.useDesktopWebViewOnLargeScreen});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: AppTheme.themePresetNotifier,
      builder: (context, presetId, _) {
        final preset = AppTheme.presetById(presetId);
        return MaterialApp(
          title: '墨枢作家助手',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.themeForPreset(preset.isDark ? 'editorial' : presetId),
          darkTheme: AppTheme.graphiteDarkTheme(),
          themeMode: preset.isDark ? ThemeMode.dark : ThemeMode.light,
          home: MainWorkspacePage(
            useDesktopWebViewOnLargeScreen: useDesktopWebViewOnLargeScreen,
          ),
        );
      },
    );
  }
}

class MainWorkspacePage extends StatefulWidget {
  final bool? useDesktopWebViewOnLargeScreen;

  const MainWorkspacePage({super.key, this.useDesktopWebViewOnLargeScreen});

  @override
  State<MainWorkspacePage> createState() => _MainWorkspacePageState();
}

class _MainWorkspacePageState extends State<MainWorkspacePage> with WidgetsBindingObserver {
  int _navIndex = 0; // Default Home: 项目库 (0) -> 写作台 (1) -> 拆书库 (2) -> 设置 (3)
  int _discoveryInitialTab = 4; // Default to 榜单 for high-frequency rank scanning
  int? _activeProjectId;
  int? _targetChapterNum;
  bool _zenMode = false;
  bool _inProjectDetail = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(ObjectStorageService.instance.autoPullOnStartup(LocalDbService.instance));
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!Platform.environment.containsKey('FLUTTER_TEST') &&
        (state == AppLifecycleState.paused || state == AppLifecycleState.detached)) {
      unawaited(ObjectStorageService.instance.autoPushOnShutdown(LocalDbService.instance));
    }
  }

  static const _navItems = [
    NavItem(label: '项目库', icon: Icons.book_outlined),
    NavItem(label: '写作台', icon: Icons.edit_note),
    NavItem(label: '拆书库', icon: Icons.explore_outlined),
    NavItem(label: '设置', icon: Icons.settings_outlined),
  ];

  @override
  Widget build(BuildContext context) {
    final enableDesktopWebView = widget.useDesktopWebViewOnLargeScreen ?? Platform.isAndroid;

    return LayoutBuilder(
      builder: (context, constraints) {
        // Android large screen (>= 840dp): 100% identical Desktop React UI running fully offline
        if (enableDesktopWebView && constraints.maxWidth >= kPadBreakpoint) {
          return const DesktopWebViewShell();
        }

        final body = switch (_navIndex) {
          0 => ProjectAssetsScreen(
              activeProjectId: _activeProjectId,
              initialDetailOpen: _inProjectDetail,
              onSelectProject: (id) => setState(() => _activeProjectId = id),
              onDetailOpenChanged: (open) => setState(() => _inProjectDetail = open),
              onJumpToWriter: (pid) => setState(() {
                _activeProjectId = pid;
                _targetChapterNum = null;
                _inProjectDetail = false;
                _navIndex = 1;
              }),
              onJumpToWriterChapter: (pid, chNum) => setState(() {
                _activeProjectId = pid;
                _targetChapterNum = chNum;
                _inProjectDetail = false;
                _navIndex = 1;
              }),
              onOpenFusion: () => setState(() {
                _discoveryInitialTab = 1;
                _inProjectDetail = false;
                _navIndex = 2;
              }),
            ),
          1 => WriterWorkbenchScreen(
              activeProjectId: _activeProjectId,
              targetChapterNum: _targetChapterNum,
              onSelectProject: (id) => setState(() => _activeProjectId = id),
              onZenModeChanged: (z) => setState(() => _zenMode = z),
            ),
          2 => DiscoveryHubScreen(
              initialTab: _discoveryInitialTab,
              onProjectCreated: (pid) => setState(() {
                _activeProjectId = pid;
                _inProjectDetail = true;
                _navIndex = 0;
              }),
            ),
          _ => const SettingsScreen(),
        };

        return AdaptiveShell(
          currentIndex: _navIndex,
          onIndexChanged: (i) => setState(() {
            _navIndex = i;
            if (i != 1) _zenMode = false;
            if (i != 0) _inProjectDetail = false;
          }),
          items: _navItems,
          hideChrome: _zenMode && _navIndex == 1,
          hideBottomBar: _inProjectDetail && _navIndex == 0,
          body: body,
        );
      },
    );
  }
}
