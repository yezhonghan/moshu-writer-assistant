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

  const AdaptiveShell({
    super.key,
    required this.currentIndex,
    required this.onIndexChanged,
    required this.items,
    required this.body,
    this.hideChrome = false,
  });

  Future<void> _toggleTheme() async {
    final next = AppTheme.isDark ? ThemeMode.light : ThemeMode.dark;
    AppTheme.themeModeNotifier.value = next;
    try {
      await LocalDbService.instance.setSettingValue(
        'ui_theme_mode',
        next == ThemeMode.dark ? 'dark' : 'light',
      );
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final surface = theme.colorScheme.surface;
    final onSurface = theme.colorScheme.onSurface;
    final muted = isDark ? AppTheme.darkInkSecondary : AppTheme.inkMuted;
    final border = isDark ? AppTheme.darkBorderSubtle : AppTheme.borderSubtle;
    final indicator = isDark ? AppTheme.darkBgCard : AppTheme.bgCard;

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
                    indicatorColor: indicator,
                    selectedIconTheme: IconThemeData(color: onSurface),
                    unselectedIconTheme: IconThemeData(color: muted),
                    selectedLabelTextStyle: TextStyle(
                      color: onSurface,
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
                            color: surface,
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

        // Phone (< 840dp): Zero redundant global top chrome — each tab owns its own crisp 48px header,
        // paired with an ultra-clean hairline Qidian/iOS-style bottom NavigationBar (no bulky pill blob).
        return Scaffold(
          backgroundColor: theme.scaffoldBackgroundColor,
          body: SafeArea(
            bottom: false,
            child: body,
          ),
          bottomNavigationBar: Container(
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
              height: 56,
              destinations: items
                  .map(
                    (item) => NavigationDestination(
                      icon: Icon(item.icon, size: 22, color: muted.withAlpha(185)),
                      selectedIcon: Icon(item.icon, size: 22, color: onSurface),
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
