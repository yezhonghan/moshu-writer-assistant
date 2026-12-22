import 'package:flutter/material.dart';
import '../../services/local_db_service.dart';
import '../theme/app_theme.dart';

/// Minimalist Paper & Ink Phone UI Kit (< 840dp).
/// Flat pure surfaces, 0.6px hairlines, Qidian/Fanqie/Bear mobile editorial typography.

class PhoneTopBar extends StatelessWidget {
  final Widget leading;
  final List<Widget> actions;
  final Widget? bottom;
  final Color? backgroundColor;

  const PhoneTopBar({
    super.key,
    required this.leading,
    this.actions = const [],
    this.bottom,
    this.backgroundColor,
  });

  @override
  Widget build(BuildContext context) {
    final surface = backgroundColor ?? AppTheme.surfaceOf(context);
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
            height: 44,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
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
    final fg = primary
        ? (accentColor != null
            ? (accentColor!.computeLuminance() > 0.45 ? const Color(0xFF0C0C0D) : Colors.white)
            : AppTheme.onAccentOf(context))
        : ink;
    final disabled = onTap == null;

    return Material(
      color: disabled ? bg.withAlpha(110) : bg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: primary ? BorderSide.none : BorderSide(color: border, width: 0.7),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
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
    this.padding = const EdgeInsets.all(12),
    this.margin,
    this.onTap,
    this.backgroundColor,
    this.borderColor,
    this.radius = 10,
  });

  @override
  Widget build(BuildContext context) {
    final surface = backgroundColor ?? AppTheme.surfaceOf(context);
    final border = borderColor ?? AppTheme.borderOf(context);
    final isDark = AppTheme.isDarkContext(context);
    final softShadow = isDark
        ? const <BoxShadow>[]
        : [
            BoxShadow(
              color: Colors.black.withAlpha(8),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ];
    final inner = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: border, width: 0.8),
        boxShadow: softShadow,
      ),
      child: child,
    );

    if (onTap == null) {
      return margin != null ? Padding(padding: margin!, child: inner) : inner;
    }

    final clickable = Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        boxShadow: softShadow,
      ),
      child: Material(
        color: surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius),
          side: BorderSide(color: border, width: 0.8),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(padding: padding, child: child),
        ),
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
    final activeFg = activeColor != null
        ? (activeColor!.computeLuminance() > 0.45 ? const Color(0xFF0C0C0D) : Colors.white)
        : AppTheme.onAccentOf(context);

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
          color: filled
              ? (c.computeLuminance() > 0.45 ? const Color(0xFF0C0C0D) : Colors.white)
              : (color ?? AppTheme.secondaryInkOf(context)),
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

/// Curated 5-theme editorial swatch picker bar (used in Settings and quick theme sheet).
class MoshuThemePickerList extends StatelessWidget {
  final bool compact;
  final ValueChanged<String>? onSelected;

  const MoshuThemePickerList({
    super.key,
    this.compact = false,
    this.onSelected,
  });

  Future<void> _applyPreset(String id) async {
    AppTheme.setPreset(id);
    try {
      await LocalDbService.instance.setSettingValue('ui_theme_preset', id);
      await LocalDbService.instance.setSettingValue(
        'ui_theme_mode',
        AppTheme.presetById(id).isDark ? 'dark' : 'light',
      );
    } catch (_) {}
    onSelected?.call(id);
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: AppTheme.themePresetNotifier,
      builder: (context, activeId, _) {
        final border = AppTheme.borderOf(context);
        final ink = AppTheme.inkOf(context);
        final muted = AppTheme.mutedOf(context);
        final surface = AppTheme.surfaceOf(context);
        if (compact) {
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: AppTheme.presets.map((p) {
                final active = p.id == activeId;
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => _applyPreset(p.id),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: active ? p.accentSoft : surface,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: active ? p.accent : border,
                          width: active ? 1.2 : 0.8,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 15,
                            height: 15,
                            decoration: BoxDecoration(
                              color: p.canvas,
                              shape: BoxShape.circle,
                              border: Border.all(color: p.accent, width: 2.2),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            p.name,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                              color: active ? ink : muted,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          );
        }
        return Column(
          children: AppTheme.presets.map((p) {
            final active = p.id == activeId;
            return Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => _applyPreset(p.id),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: active ? p.accentSoft : surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: active ? p.accent : border,
                      width: active ? 1.2 : 0.8,
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          color: p.canvas,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: p.border, width: 1),
                        ),
                        alignment: Alignment.center,
                        child: Container(
                          width: 12,
                          height: 12,
                          decoration: BoxDecoration(
                            color: p.accent,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              p.name,
                              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink),
                            ),
                            Text(
                              p.subtitle,
                              style: TextStyle(fontSize: 11.5, color: muted),
                            ),
                          ],
                        ),
                      ),
                      if (active)
                        Icon(Icons.check_circle_rounded, size: 18, color: p.accent)
                      else
                        Icon(Icons.circle_outlined, size: 18, color: border),
                    ],
                  ),
                ),
              ),
            );
          }).toList(),
        );
      },
    );
  }
}

Future<void> showMoshuThemePickerSheet(BuildContext context) async {
  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (sCtx) {
      final ink = AppTheme.inkOf(sCtx);
      final muted = AppTheme.mutedOf(sCtx);
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text('高定编辑部配色主题', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: ink)),
                  const Spacer(),
                  Text('即时切换', style: TextStyle(fontSize: 11.5, color: muted)),
                ],
              ),
              const SizedBox(height: 12),
              MoshuThemePickerList(
                onSelected: (_) => Navigator.pop(sCtx),
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// Zero-dependency editorial Markdown renderer for briefings, wind reports, and analysis cards.
/// Renders headings (#/##/###), blockquotes (>), bullet & numbered lists, dividers (---),
/// and inline **bold** / `code` spans cleanly without leaking raw Markdown symbols.
class EditorialMarkdownView extends StatelessWidget {
  final String data;
  final double fontSize;
  final double lineHeight;

  const EditorialMarkdownView({
    super.key,
    required this.data,
    this.fontSize = 13.0,
    this.lineHeight = 1.65,
  });

  List<InlineSpan> _parseInline(String text, TextStyle base, Color accent, Color codeBg) {
    final spans = <InlineSpan>[];
    final exp = RegExp(r'(\*\*[^*]+\*\*|`[^`]+`)');
    int cursor = 0;
    for (final m in exp.allMatches(text)) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start), style: base));
      }
      final tok = m.group(0)!;
      if (tok.startsWith('**') && tok.endsWith('**') && tok.length > 4) {
        spans.add(
          TextSpan(
            text: tok.substring(2, tok.length - 2),
            style: base.copyWith(fontWeight: FontWeight.w700),
          ),
        );
      } else if (tok.startsWith('`') && tok.endsWith('`') && tok.length > 2) {
        spans.add(
          TextSpan(
            text: ' ${tok.substring(1, tok.length - 1)} ',
            style: base.copyWith(
              fontFamily: 'monospace',
              fontSize: (base.fontSize ?? 13) - 1,
              color: accent,
              backgroundColor: codeBg,
            ),
          ),
        );
      } else {
        spans.add(TextSpan(text: tok, style: base));
      }
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor), style: base));
    }
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final ink = AppTheme.inkOf(context);
    final secondary = AppTheme.secondaryInkOf(context);
    final muted = AppTheme.mutedOf(context);
    final border = AppTheme.borderOf(context);
    final card = AppTheme.cardOf(context);
    final accent = AppTheme.accentOf(context);
    final baseStyle = TextStyle(fontSize: fontSize, height: lineHeight, color: secondary);

    final rawLines = data.replaceAll('\r\n', '\n').split('\n');
    final widgets = <Widget>[];

    for (final raw in rawLines) {
      final line = raw.trim();
      if (line.isEmpty) {
        if (widgets.isNotEmpty) widgets.add(const SizedBox(height: 6));
        continue;
      }
      if (RegExp(r'^-{3,}$|^\*{3,}$|^_{3,}$').hasMatch(line)) {
        widgets.add(Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Divider(height: 0.8, color: border),
        ));
        continue;
      }
      if (line.startsWith('### ')) {
        widgets.add(Padding(
          padding: const EdgeInsets.only(top: 10, bottom: 4),
          child: Text(
            line.substring(4).trim(),
            style: TextStyle(fontSize: fontSize + 1, fontWeight: FontWeight.w700, color: ink, height: 1.4),
          ),
        ));
        continue;
      }
      if (line.startsWith('## ')) {
        widgets.add(Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 5),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: 3,
                height: fontSize + 2,
                margin: const EdgeInsets.only(right: 7),
                decoration: BoxDecoration(color: accent, borderRadius: BorderRadius.circular(2)),
              ),
              Expanded(
                child: Text(
                  line.substring(3).trim(),
                  style: TextStyle(fontSize: fontSize + 1.5, fontWeight: FontWeight.w700, color: ink, height: 1.35),
                ),
              ),
            ],
          ),
        ));
        continue;
      }
      if (line.startsWith('# ')) {
        widgets.add(Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 8),
          child: Text(
            line.substring(2).trim(),
            style: TextStyle(fontSize: fontSize + 3, fontWeight: FontWeight.w800, color: ink, height: 1.3),
          ),
        ));
        continue;
      }
      if (line.startsWith('> ')) {
        final content = line.substring(2).trim();
        widgets.add(Container(
          margin: const EdgeInsets.symmetric(vertical: 5),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: card.withAlpha(140),
            borderRadius: BorderRadius.circular(7),
            border: Border(left: BorderSide(color: accent, width: 2.5)),
          ),
          child: Text.rich(
            TextSpan(children: _parseInline(content, baseStyle.copyWith(fontSize: fontSize - 0.5, color: ink), accent, card)),
          ),
        ));
        continue;
      }
      final numMatch = RegExp(r'^(\d+)\.\s+(.*)$').firstMatch(line);
      if (numMatch != null) {
        final numStr = numMatch.group(1)!;
        final body = numMatch.group(2)!;
        widgets.add(Padding(
          padding: const EdgeInsets.only(bottom: 5),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 18,
                height: 18,
                margin: const EdgeInsets.only(top: 2, right: 7),
                decoration: BoxDecoration(
                  color: AppTheme.accentSoftOf(context),
                  borderRadius: BorderRadius.circular(5),
                ),
                alignment: Alignment.center,
                child: Text(
                  numStr,
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: accent),
                ),
              ),
              Expanded(
                child: Text.rich(
                  TextSpan(children: _parseInline(body, baseStyle.copyWith(color: ink), accent, card)),
                ),
              ),
            ],
          ),
        ));
        continue;
      }
      if (line.startsWith('- ') || line.startsWith('* ') || line.startsWith('• ')) {
        final body = line.substring(2).trim();
        widgets.add(Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 7, right: 7, left: 4),
                child: Container(
                  width: 4.5,
                  height: 4.5,
                  decoration: BoxDecoration(color: muted, shape: BoxShape.circle),
                ),
              ),
              Expanded(
                child: Text.rich(
                  TextSpan(children: _parseInline(body, baseStyle, accent, card)),
                ),
              ),
            ],
          ),
        ));
        continue;
      }
      widgets.add(Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text.rich(
          TextSpan(children: _parseInline(line, baseStyle, accent, card)),
        ),
      ));
    }

    return SelectionArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: widgets,
      ),
    );
  }
}

/// Disposes route-scoped controllers (TextEditingController / ScrollController)
/// inside State.dispose() AFTER Flutter finishes the route pop transition and
/// unmounts all child widgets, preventing "used after being disposed" crashes.
class DisposableScope extends StatefulWidget {
  final List<ChangeNotifier> disposables;
  final Widget child;

  const DisposableScope({
    super.key,
    required this.disposables,
    required this.child,
  });

  @override
  State<DisposableScope> createState() => _DisposableScopeState();
}

class _DisposableScopeState extends State<DisposableScope> {
  @override
  void dispose() {
    for (final d in widget.disposables) {
      d.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
