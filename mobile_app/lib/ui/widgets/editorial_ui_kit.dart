import 'package:flutter/material.dart';
import '../theme/app_theme.dart';

/// Minimalist Paper & Ink Phone UI Kit (< 840dp).
/// Flat pure surfaces, 0.6px hairlines, Qidian/Fanqie/Bear mobile editorial typography.

class PhoneTopBar extends StatelessWidget {
  final Widget leading;
  final List<Widget> actions;
  final Widget? bottom;

  const PhoneTopBar({
    super.key,
    required this.leading,
    this.actions = const [],
    this.bottom,
  });

  @override
  Widget build(BuildContext context) {
    final surface = AppTheme.surfaceOf(context);
    final border = AppTheme.borderOf(context);
    return Container(
      decoration: BoxDecoration(
        color: surface,
        border: Border(bottom: BorderSide(color: border, width: 0.7)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: 48,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                children: [
                  Expanded(child: leading),
                  if (actions.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    ...actions,
                  ],
                ],
              ),
            ),
          ),
          if (bottom != null) bottom!,
        ],
      ),
    );
  }
}

class EditorialUnderlineTabs<T> extends StatelessWidget {
  final List<(T value, String label)> items;
  final T selected;
  final ValueChanged<T> onChanged;
  final Color? activeColor;
  final bool scrollable;
  final EdgeInsetsGeometry padding;

  const EditorialUnderlineTabs({
    super.key,
    required this.items,
    required this.selected,
    required this.onChanged,
    this.activeColor,
    this.scrollable = true,
    this.padding = const EdgeInsets.symmetric(horizontal: 14),
  });

  @override
  Widget build(BuildContext context) {
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final accent = activeColor ?? ink;

    Widget buildItem(T value, String label) {
      final isSel = value == selected;
      return GestureDetector(
        onTap: () => onChanged(value),
        behavior: HitTestBehavior.opaque,
        child: Padding(
          padding: EdgeInsets.only(right: scrollable ? 18 : 0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Text(
                  label,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: isSel ? 14.5 : 13.5,
                    fontWeight: isSel ? FontWeight.w700 : FontWeight.w500,
                    color: isSel ? accent : muted,
                    letterSpacing: -0.1,
                  ),
                ),
              ),
              AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                height: 2,
                width: isSel ? 20 : 0,
                decoration: BoxDecoration(
                  color: accent,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final row = Row(
      mainAxisSize: scrollable ? MainAxisSize.min : MainAxisSize.max,
      children: [
        for (final item in items)
          if (scrollable) buildItem(item.$1, item.$2) else Expanded(child: Center(child: buildItem(item.$1, item.$2))),
      ],
    );

    if (!scrollable) {
      return Padding(padding: padding, child: row);
    }
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: padding,
      child: row,
    );
  }
}

class EditorialPillButton extends StatelessWidget {
  final String label;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool primary;
  final Color? accentColor;
  final bool loading;

  const EditorialPillButton({
    super.key,
    required this.label,
    this.icon,
    this.onTap,
    this.primary = false,
    this.accentColor,
    this.loading = false,
  });

  @override
  Widget build(BuildContext context) {
    final ink = AppTheme.inkOf(context);
    final card = AppTheme.cardOf(context);
    final border = AppTheme.borderOf(context);
    final bg = primary ? (accentColor ?? ink) : card;
    final fg = primary ? (accentColor != null ? Colors.white : AppTheme.onAccentOf(context)) : ink;
    final disabled = onTap == null;

    return Material(
      color: disabled ? bg.withAlpha(110) : bg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(999),
        side: primary ? BorderSide.none : BorderSide(color: border, width: 0.7),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (loading) ...[
                SizedBox(
                  width: 11,
                  height: 11,
                  child: CircularProgressIndicator(strokeWidth: 1.8, color: fg),
                ),
                const SizedBox(width: 5),
              ] else if (icon != null) ...[
                Icon(icon, size: 13, color: disabled ? fg.withAlpha(140) : fg),
                const SizedBox(width: 4),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: disabled ? fg.withAlpha(140) : fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class EditorialSectionHeader extends StatelessWidget {
  final String title;
  final String? badge;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;

  const EditorialSectionHeader({
    super.key,
    required this.title,
    this.badge,
    this.trailing,
    this.padding = const EdgeInsets.fromLTRB(16, 16, 16, 6),
  });

  @override
  Widget build(BuildContext context) {
    final muted = AppTheme.mutedOf(context);
    return Padding(
      padding: padding,
      child: Row(
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: muted,
              letterSpacing: 0.2,
            ),
          ),
          if (badge != null && badge!.isNotEmpty) ...[
            const SizedBox(width: 6),
            Text(
              badge!,
              style: TextStyle(fontSize: 11.5, color: muted.withAlpha(180)),
            ),
          ],
          const Spacer(),
          if (trailing != null) trailing!,
        ],
      ),
    );
  }
}

/// Hairline-bordered pure-surface container matching Desktop `rounded-xl border border-slate-800 bg-slate-900`.
class EditorialCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;
  final VoidCallback? onTap;
  final Color? backgroundColor;
  final Color? borderColor;
  final double radius;

  const EditorialCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(14),
    this.margin,
    this.onTap,
    this.backgroundColor,
    this.borderColor,
    this.radius = 14,
  });

  @override
  Widget build(BuildContext context) {
    final surface = backgroundColor ?? AppTheme.surfaceOf(context);
    final border = borderColor ?? AppTheme.borderOf(context);
    final inner = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: border, width: 1),
      ),
      child: child,
    );

    if (onTap == null) {
      return margin != null ? Padding(padding: margin!, child: inner) : inner;
    }

    final clickable = Material(
      color: surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(color: border, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(padding: padding, child: child),
      ),
    );
    return margin != null ? Padding(padding: margin!, child: clickable) : clickable;
  }
}

/// Crisp editorial segmented control matching Desktop's pill switchers (`bg-slate-950 p-0.5`).
class EditorialSegmentedControl<T> extends StatelessWidget {
  final List<(T value, String label)> items;
  final T selected;
  final ValueChanged<T> onChanged;
  final bool scrollable;
  final Color? activeColor;

  const EditorialSegmentedControl({
    super.key,
    required this.items,
    required this.selected,
    required this.onChanged,
    this.scrollable = false,
    this.activeColor,
  });

  @override
  Widget build(BuildContext context) {
    final trackBg = AppTheme.cardOf(context);
    final border = AppTheme.borderOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final activeBg = activeColor ?? ink;
    final activeFg = activeColor != null ? Colors.white : AppTheme.onAccentOf(context);

    Widget buildPill(T value, String label, {bool expanded = false}) {
      final isSelected = value == selected;
      final child = GestureDetector(
        onTap: () => onChanged(value),
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: isSelected ? activeBg : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
              color: isSelected ? activeFg : muted,
            ),
          ),
        ),
      );
      return expanded ? Expanded(child: child) : child;
    }

    if (scrollable) {
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: trackBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final item in items) buildPill(item.$1, item.$2, expanded: false),
            ],
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: trackBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: border),
      ),
      child: Row(
        children: [
          for (final item in items) buildPill(item.$1, item.$2, expanded: true),
        ],
      ),
    );
  }
}

/// Micro pill badge with crisp contrast.
class EditorialBadge extends StatelessWidget {
  final String label;
  final Color? color;
  final bool filled;

  const EditorialBadge({
    super.key,
    required this.label,
    this.color,
    this.filled = false,
  });

  @override
  Widget build(BuildContext context) {
    final c = color ?? AppTheme.mutedOf(context);
    final card = AppTheme.cardOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: filled ? c : (color != null ? c.withAlpha(20) : card),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: filled ? Colors.white : (color ?? AppTheme.secondaryInkOf(context)),
        ),
      ),
    );
  }
}

/// Clean flat iOS/Editorial navigation row (no clunky icon boxes, hairline separator).
class EditorialActionTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final String? trailingText;
  final Color? trailingColor;
  final VoidCallback onTap;
  final bool showDivider;

  const EditorialActionTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.trailingText,
    this.trailingColor,
    required this.onTap,
    this.showDivider = false,
  });

  @override
  Widget build(BuildContext context) {
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    final border = AppTheme.borderOf(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
            child: Row(
              children: [
                Icon(icon, size: 19, color: ink),
                const SizedBox(width: 13),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: ink),
                      ),
                      if (subtitle.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: muted),
                        ),
                      ],
                    ],
                  ),
                ),
                if (trailingText != null && trailingText!.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Text(
                    trailingText!,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: trailingColor ?? muted,
                    ),
                  ),
                ],
                const SizedBox(width: 3),
                Icon(Icons.chevron_right_rounded, size: 18, color: muted.withAlpha(180)),
              ],
            ),
          ),
        ),
        if (showDivider) Divider(height: 0.7, thickness: 0.7, indent: 48, color: border),
      ],
    );
  }
}

/// Airy, borderless editorial empty state (pure typography + subtle icon, no heavy card box).
class EditorialEmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String message;
  final Widget? action;

  const EditorialEmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 44),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 32, color: muted.withAlpha(150)),
          const SizedBox(height: 12),
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: ink),
          ),
          const SizedBox(height: 6),
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: muted, height: 1.6),
          ),
          if (action != null) ...[
            const SizedBox(height: 16),
            action!,
          ],
        ],
      ),
    );
  }
}
