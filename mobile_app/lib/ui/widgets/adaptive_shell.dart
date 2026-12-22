import 'package:flutter/material.dart';
import '../../services/local_db_service.dart';
import '../theme/app_theme.dart';

const double kPadBreakpoint = 840.0;

class NavItem {
  final String label;
  final IconData icon;
  const NavItem({required this.label, required this.icon});
}

class AdaptiveShell extends StatelessWidget {
  final int currentIndex;
  final ValueChanged<int> onIndexChanged;
  final List<NavItem> items;
  final Widget body;
  final bool hideChrome;
  final bool hideBottomBar;

  const AdaptiveShell({
    super.key,
    required this.currentIndex,
    required this.onIndexChanged,
    required this.items,
    required this.body,
    this.hideChrome = false,
    this.hideBottomBar = false,
  });

  Future<void> _toggleTheme() async {
    AppTheme.toggleDarkMode();
    try {
      await LocalDbService.instance.setSettingValue(
        'ui_theme_preset',
        AppTheme.themePresetNotifier.value,
      );
      await LocalDbService.instance.setSettingValue(
        'ui_theme_mode',
        AppTheme.isDark ? 'dark' : 'light',
      );
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final surface = AppTheme.surfaceOf(context);
    final onSurface = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final border = AppTheme.borderOf(context);
    final indicator = AppTheme.cardOf(context);
    final accent = AppTheme.accentOf(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final isPad = constraints.maxWidth >= kPadBreakpoint;
        if (hideChrome) {
          return Scaffold(body: SafeArea(child: body));
        }

        if (isPad) {
          return Scaffold(
            body: SafeArea(
              child: Row(
                children: [
                  NavigationRail(
                    backgroundColor: surface,
                    selectedIndex: currentIndex,
                    onDestinationSelected: onIndexChanged,
                    labelType: NavigationRailLabelType.all,
                    indicatorColor: isDark ? accent.withAlpha(26) : indicator,
                    selectedIconTheme: IconThemeData(color: isDark ? accent : onSurface),
                    unselectedIconTheme: IconThemeData(color: muted),
                    selectedLabelTextStyle: TextStyle(
                      color: isDark ? accent : onSurface,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                    unselectedLabelTextStyle: TextStyle(
                      color: muted,
                      fontSize: 11,
                    ),
                    leading: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: onSurface,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          '墨',
                          style: TextStyle(
                            color: AppTheme.onAccentOf(context),
                            fontWeight: FontWeight.w700,
                            fontSize: 15,
                          ),
                        ),
                      ),
                    ),
                    trailing: Expanded(
                      child: Align(
                        alignment: Alignment.bottomCenter,
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: IconButton(
                            tooltip: isDark ? '切换至素纸浅色主题' : '切换至墨夜深色主题',
                            onPressed: _toggleTheme,
                            icon: Icon(
                              isDark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
                              size: 20,
                              color: muted,
                            ),
                          ),
                        ),
                      ),
                    ),
                    destinations: items
                        .map(
                          (item) => NavigationRailDestination(
                            icon: Icon(item.icon),
                            label: Text(item.label, overflow: TextOverflow.ellipsis),
                          ),
                        )
                        .toList(),
                  ),
                  VerticalDivider(width: 1, thickness: 1, color: border),
                  Expanded(child: body),
                ],
              ),
            ),
          );
        }

        // Phone (< 840dp): Compact hairline bottom NavigationBar with Scheme-B soft tonal highlight.
        // Secondary detail views pass hideBottomBar=true to reclaim 100% vertical viewport space.
        return Scaffold(
          backgroundColor: AppTheme.canvasOf(context),
          body: SafeArea(
            bottom: hideBottomBar,
            child: body,
          ),
          bottomNavigationBar: hideBottomBar
              ? null
              : Container(
                  decoration: BoxDecoration(
                    color: surface,
                    border: Border(top: BorderSide(color: border, width: 0.7)),
                  ),
                  child: NavigationBar(
                    backgroundColor: surface,
                    surfaceTintColor: Colors.transparent,
                    elevation: 0,
                    indicatorColor: Colors.transparent,
                    selectedIndex: currentIndex,
                    onDestinationSelected: onIndexChanged,
                    height: 52,
                    destinations: items
                        .map(
                          (item) => NavigationDestination(
                            icon: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                              child: Icon(item.icon, size: 19.5, color: muted.withAlpha(190)),
                            ),
                            selectedIcon: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
                              decoration: BoxDecoration(
                                color: isDark ? accent.withAlpha(26) : indicator,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Icon(item.icon, size: 19.5, color: isDark ? accent : onSurface),
                            ),
                            label: item.label,
                          ),
                        )
                        .toList(),
                  ),
                ),
        );
      },
    );
  }
}
