import 'dart:io';
import 'package:flutter/material.dart';
import 'services/local_db_service.dart';
import 'ui/screens/discovery_hub_screen.dart';
import 'ui/screens/project_assets_screen.dart';
import 'ui/screens/settings_screen.dart';
import 'ui/screens/writer_workbench_screen.dart';
import 'ui/theme/app_theme.dart';
import 'ui/widgets/adaptive_shell.dart';
import 'ui/widgets/desktop_webview_shell.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final savedTheme = await LocalDbService.instance.getSettingValue('ui_theme_mode');
    if (savedTheme == 'dark') {
      AppTheme.themeModeNotifier.value = ThemeMode.dark;
    }
  } catch (_) {}
  runApp(const MoshuWriterApp());
}

class MoshuWriterApp extends StatelessWidget {
  /// On real Android large screens (>= 840dp), defaults to true so the exact Desktop React UI
  /// runs offline via [DesktopWebViewShell]. Can be overridden in widget tests.
  final bool? useDesktopWebViewOnLargeScreen;

  const MoshuWriterApp({super.key, this.useDesktopWebViewOnLargeScreen});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: AppTheme.themeModeNotifier,
      builder: (context, mode, _) {
        return MaterialApp(
          title: '墨枢作家助手',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.lightTheme(),
          darkTheme: AppTheme.graphiteDarkTheme(),
          themeMode: mode,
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

class _MainWorkspacePageState extends State<MainWorkspacePage> {
  int _navIndex = 0;
  int _discoveryInitialTab = 0;
  int? _activeProjectId;
  bool _zenMode = false;

  static const _navItems = [
    NavItem(label: '写作台', icon: Icons.edit_note),
    NavItem(label: '项目库', icon: Icons.book_outlined),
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
          0 => WriterWorkbenchScreen(
              activeProjectId: _activeProjectId,
              onSelectProject: (id) => setState(() => _activeProjectId = id),
              onZenModeChanged: (z) => setState(() => _zenMode = z),
            ),
          1 => ProjectAssetsScreen(
              activeProjectId: _activeProjectId,
              onSelectProject: (id) => setState(() => _activeProjectId = id),
              onJumpToWriter: (pid) => setState(() {
                _activeProjectId = pid;
                _navIndex = 0;
              }),
              onOpenFusion: () => setState(() {
                _discoveryInitialTab = 1;
                _navIndex = 2;
              }),
            ),
          2 => DiscoveryHubScreen(
              initialTab: _discoveryInitialTab,
              onProjectCreated: (pid) => setState(() {
                _activeProjectId = pid;
                _navIndex = 1;
              }),
            ),
          _ => const SettingsScreen(),
        };

        return AdaptiveShell(
          currentIndex: _navIndex,
          onIndexChanged: (i) => setState(() {
            _navIndex = i;
            if (i != 0) _zenMode = false;
          }),
          items: _navItems,
          hideChrome: _zenMode && _navIndex == 0,
          body: body,
        );
      },
    );
  }
}
