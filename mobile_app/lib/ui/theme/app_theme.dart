import 'package:flutter/material.dart';

class MoshuThemePreset {
  final String id;
  final String name;
  final String subtitle;
  final Brightness brightness;
  final Color canvas;
  final Color surface;
  final Color card;
  final Color border;
  final Color ink;
  final Color secondaryInk;
  final Color muted;
  final Color accent;
  final Color accentSoft;
  final Color onPrimary;

  const MoshuThemePreset({
    required this.id,
    required this.name,
    required this.subtitle,
    required this.brightness,
    required this.canvas,
    required this.surface,
    required this.card,
    required this.border,
    required this.ink,
    required this.secondaryInk,
    required this.muted,
    required this.accent,
    required this.accentSoft,
    required this.onPrimary,
  });

  bool get isDark => brightness == Brightness.dark;
}

class AppTheme {
  static final ValueNotifier<ThemeMode> themeModeNotifier = ValueNotifier<ThemeMode>(ThemeMode.light);
  static final ValueNotifier<String> themePresetNotifier = ValueNotifier<String>('editorial');

  static const List<MoshuThemePreset> presets = [
    MoshuThemePreset(
      id: 'editorial',
      name: '素纸墨韵',
      subtitle: '暖白纸底 · 桌面同源',
      brightness: Brightness.light,
      canvas: Color(0xFFF5F3EE),
      surface: Color(0xFFFFFFFF),
      card: Color(0xFFECE9E2),
      border: Color(0xFFE4E0D8),
      ink: Color(0xFF1A1917),
      secondaryInk: Color(0xFF4F4C46),
      muted: Color(0xFF7A766E),
      accent: Color(0xFFB45309),
      accentSoft: Color(0x1AB45309),
      onPrimary: Color(0xFFFFFFFF),
    ),
    MoshuThemePreset(
      id: 'mist',
      name: '月白松烟',
      subtitle: '清冷淡蓝 · 理性高效',
      brightness: Brightness.light,
      canvas: Color(0xFFF2F5F9),
      surface: Color(0xFFFFFFFF),
      card: Color(0xFFE7EDF4),
      border: Color(0xFFD9E1EB),
      ink: Color(0xFF111827),
      secondaryInk: Color(0xFF475569),
      muted: Color(0xFF738296),
      accent: Color(0xFF2E5A88),
      accentSoft: Color(0x1A2E5A88),
      onPrimary: Color(0xFFFFFFFF),
    ),
    MoshuThemePreset(
      id: 'cinnabar',
      name: '朱砂宣纸',
      subtitle: '古籍宣纸 · 印泥点睛',
      brightness: Brightness.light,
      canvas: Color(0xFFF6F1E8),
      surface: Color(0xFFFCFBF8),
      card: Color(0xFFECE4D7),
      border: Color(0xFFE1D6C5),
      ink: Color(0xFF1C1917),
      secondaryInk: Color(0xFF534942),
      muted: Color(0xFF81756B),
      accent: Color(0xFFA62C2B),
      accentSoft: Color(0x1AA62C2B),
      onPrimary: Color(0xFFFFFFFF),
    ),
    MoshuThemePreset(
      id: 'celadon',
      name: '青瓷竹影',
      subtitle: '低饱和青 · 长时护眼',
      brightness: Brightness.light,
      canvas: Color(0xFFF1F5F2),
      surface: Color(0xFFFAFCFA),
      card: Color(0xFFE5EEE7),
      border: Color(0xFFD5E1D7),
      ink: Color(0xFF16241D),
      secondaryInk: Color(0xFF44594E),
      muted: Color(0xFF6F8478),
      accent: Color(0xFF2D6A4F),
      accentSoft: Color(0x1A2D6A4F),
      onPrimary: Color(0xFFFFFFFF),
    ),
    MoshuThemePreset(
      id: 'obsidian',
      name: '墨夜石墨',
      subtitle: '纯中性黑 · 深夜码字',
      brightness: Brightness.dark,
      canvas: Color(0xFF0C0C0D),
      surface: Color(0xFF161619),
      card: Color(0xFF202026),
      border: Color(0xFF2E2E36),
      ink: Color(0xFFF4F4F5),
      secondaryInk: Color(0xFFC2C2CB),
      muted: Color(0xFF8E8E99),
      accent: Color(0xFFE5A03E),
      accentSoft: Color(0x2AE5A03E),
      onPrimary: Color(0xFF0C0C0D),
    ),
  ];

  static MoshuThemePreset presetById(String id) {
    for (final p in presets) {
      if (p.id == id) return p;
    }
    return presets.first;
  }

  static String _lastLightPresetId = 'editorial';

  static void setPreset(String id) {
    final p = presetById(id);
    if (!p.isDark) {
      _lastLightPresetId = p.id;
    }
    themePresetNotifier.value = p.id;
    themeModeNotifier.value = p.isDark ? ThemeMode.dark : ThemeMode.light;
  }

  static void toggleDarkMode() {
    if (isDark) {
      setPreset(_lastLightPresetId);
    } else {
      setPreset('obsidian');
    }
  }

  static bool get isDark =>
      themeModeNotifier.value == ThemeMode.dark || presetById(themePresetNotifier.value).isDark;

  // Editorial Light (Paper & Ink) palette — aligned with Web/Desktop workbench
  static const Color bgPrimary = Color(0xFFF5F3EE);    // Warm paper canvas
  static const Color bgSurface = Color(0xFFFFFFFF);    // Pure white surface
  static const Color bgCard = Color(0xFFECE9E2);       // Subtle tonal card
  static const Color borderSubtle = Color(0xFFE4E0D8); // Hairline border
  static const Color amberAccent = Color(0xFF1A1917);  // Monochrome ink primary
  static const Color skyAccent = Color(0xFF2563EB);    // Clean slate blue
  static const Color emeraldAccent = Color(0xFF059669);// Deep readable emerald
  static const Color violetAccent = Color(0xFF6D28D9); // Deep readable violet
  static const Color inkPrimary = Color(0xFF1A1917);   // Primary ink
  static const Color inkSecondary = Color(0xFF4F4C46); // Secondary body ink
  static const Color inkMuted = Color(0xFF7A766E);     // Muted caption ink

  // Platform & Semantic accents (1:1 synced with Desktop/Web workbench)
  static const Color fanqieOrange = Color(0xFFFA6725);
  static const Color qidianCrimson = Color(0xFFBF2C24);
  static const Color dangerRose = Color(0xFFE11D48);
  static const Color warmAmber = Color(0xFFB45309);
  static const Color sepiaOuter = Color(0xFFEFE9DC);
  static const Color sepiaCard = Color(0xFFF8F4EA);
  static const Color sepiaInk = Color(0xFF2B2216);
  static const Color sepiaBody = Color(0xFF3A2F21);
  static const Color sepiaBorder = Color(0xFFE4DBC8);
  static const Color sageReaderBg = Color(0xFFDCE8DC);
  static const Color sageReaderInk = Color(0xFF1E2D24);
  static const Color sageReaderSub = Color(0xFF566E5E);

  // Graphite Dark palette — aligned with Web/Desktop dark mode
  static const Color darkBgPrimary = Color(0xFF0C0C0D);
  static const Color darkBgSurface = Color(0xFF161619);
  static const Color darkBgCard = Color(0xFF202026);
  static const Color darkBorderSubtle = Color(0xFF2E2E36);
  static const Color darkInputFill = Color(0xFF1B1B20);
  static const Color darkInputBorder = Color(0xFF383842);
  static const Color darkInkPrimary = Color(0xFFF4F4F5);
  static const Color darkInkSecondary = Color(0xFFA1A1AA);

  static bool isDarkContext(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;

  static MoshuThemePreset presetOf(BuildContext context) {
    if (isDarkContext(context)) {
      return presetById('obsidian');
    }
    final cur = presetById(themePresetNotifier.value);
    return cur.isDark ? presetById(_lastLightPresetId) : cur;
  }

  static Color canvasOf(BuildContext context) => presetOf(context).canvas;

  static Color surfaceOf(BuildContext context) => presetOf(context).surface;

  static Color cardOf(BuildContext context) => presetOf(context).card;

  static Color borderOf(BuildContext context) => presetOf(context).border;

  static Color inkOf(BuildContext context) => presetOf(context).ink;

  static Color secondaryInkOf(BuildContext context) => presetOf(context).secondaryInk;

  static Color mutedOf(BuildContext context) => presetOf(context).muted;

  static Color accentOf(BuildContext context) => presetOf(context).accent;

  static Color accentSoftOf(BuildContext context) => presetOf(context).accentSoft;

  static Color onAccentOf(BuildContext context) => presetOf(context).onPrimary;

  static ThemeData themeForPreset(String id) {
    final p = presetById(id);
    if (p.isDark) return graphiteDarkTheme();
    return _buildLightFromPreset(p);
  }

  static ThemeData lightTheme() => _buildLightFromPreset(presetById(_lastLightPresetId));

  static ThemeData _buildLightFromPreset(MoshuThemePreset p) {
    final base = ThemeData.light(useMaterial3: true);
    return base.copyWith(
      scaffoldBackgroundColor: p.canvas,
      canvasColor: p.surface,
      dividerColor: p.border,
      colorScheme: ColorScheme.light(
        primary: p.ink,
        secondary: p.accent,
        secondaryContainer: p.accentSoft,
        onSecondary: const Color(0xFFFFFFFF),
        onSecondaryContainer: p.ink,
        surface: p.surface,
        surfaceTint: Colors.transparent,
        surfaceContainerLowest: p.surface,
        surfaceContainerLow: p.canvas,
        surfaceContainer: p.surface,
        surfaceContainerHigh: p.card,
        surfaceContainerHighest: p.card,
        onPrimary: p.onPrimary,
        onSurface: p.ink,
        onSurfaceVariant: p.secondaryInk,
        outline: p.border,
        outlineVariant: p.border,
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: p.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 3,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: p.border, width: 0.8),
        ),
        textStyle: TextStyle(fontSize: 13, color: p.ink),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return p.ink;
            return p.surface;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return p.onPrimary;
            return p.secondaryInk;
          }),
          side: WidgetStatePropertyAll(BorderSide(color: p.border, width: 1)),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          textStyle: const WidgetStatePropertyAll(
            TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
          visualDensity: VisualDensity.compact,
        ),
      ),
      chipTheme: base.chipTheme.copyWith(
        color: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return p.accentSoft;
          if (states.contains(WidgetState.disabled)) return p.card;
          return p.surface;
        }),
        backgroundColor: p.surface,
        selectedColor: p.accentSoft,
        secondarySelectedColor: p.accentSoft,
        disabledColor: p.card,
        surfaceTintColor: Colors.transparent,
        checkmarkColor: p.accent,
        showCheckmark: false,
        side: WidgetStateBorderSide.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return BorderSide(color: p.accent, width: 1.15);
          }
          return BorderSide(color: p.border, width: 0.85);
        }),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        labelStyle: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: p.ink),
        secondaryLabelStyle: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: p.accent),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: p.accent,
        linearTrackColor: p.border,
      ),
      dividerTheme: DividerThemeData(
        color: p.border,
        thickness: 0.8,
        space: 1,
      ),
      cardTheme: CardThemeData(
        color: p.surface,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: p.border, width: 0.8),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: p.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: p.border, width: 1),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: p.ink,
          foregroundColor: p.onPrimary,
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: p.ink,
          backgroundColor: p.surface,
          side: BorderSide(color: p.border),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: p.secondaryInk,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: p.surface,
        isDense: true,
        hintStyle: TextStyle(color: p.muted, fontSize: 13),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: p.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: p.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: p.ink, width: 1.2),
        ),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: p.surface,
        foregroundColor: p.ink,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: p.surface,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStatePropertyAll(p.surface),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return p.ink;
          return p.border;
        }),
        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: p.accent,
        inactiveTrackColor: p.border,
        thumbColor: p.ink,
        overlayColor: p.ink.withAlpha(22),
        trackHeight: 3,
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return p.ink;
          return Colors.transparent;
        }),
        checkColor: WidgetStatePropertyAll(p.surface),
        side: BorderSide(color: p.muted, width: 1.4),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      ),
      navigationBarTheme: NavigationBarThemeData(
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final sel = states.contains(WidgetState.selected);
          return TextStyle(
            fontSize: 10.5,
            fontWeight: sel ? FontWeight.w700 : FontWeight.w500,
            color: sel ? p.ink : p.muted,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: p.ink,
        contentTextStyle: TextStyle(color: p.onPrimary, fontSize: 13),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    );
  }

  static ThemeData graphiteDarkTheme() {
    final base = ThemeData.dark(useMaterial3: true);
    const darkAccent = Color(0xFFE5A03E);
    const darkAccentSoft = Color(0x2AE5A03E);
    return base.copyWith(
      scaffoldBackgroundColor: darkBgPrimary,
      canvasColor: darkBgSurface,
      dividerColor: darkBorderSubtle,
      colorScheme: const ColorScheme.dark(
        primary: darkInkPrimary,
        secondary: darkAccent,
        secondaryContainer: darkAccentSoft,
        onSecondary: darkBgPrimary,
        onSecondaryContainer: darkInkPrimary,
        surface: darkBgSurface,
        surfaceTint: Colors.transparent,
        surfaceContainerLowest: darkBgPrimary,
        surfaceContainerLow: darkBgSurface,
        surfaceContainer: darkBgSurface,
        surfaceContainerHigh: darkBgCard,
        surfaceContainerHighest: darkBgCard,
        onPrimary: darkBgPrimary,
        onSurface: darkInkPrimary,
        onSurfaceVariant: darkInkSecondary,
        outline: darkBorderSubtle,
        outlineVariant: darkBorderSubtle,
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: darkBgSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 4,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: const BorderSide(color: darkBorderSubtle, width: 0.8),
        ),
        textStyle: const TextStyle(fontSize: 13, color: darkInkPrimary),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return darkInkPrimary;
            return darkBgSurface;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return darkBgPrimary;
            return darkInkSecondary;
          }),
          side: const WidgetStatePropertyAll(BorderSide(color: darkBorderSubtle, width: 1)),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          textStyle: const WidgetStatePropertyAll(
            TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
          visualDensity: VisualDensity.compact,
        ),
      ),
      chipTheme: base.chipTheme.copyWith(
        color: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return darkAccentSoft;
          if (states.contains(WidgetState.disabled)) return darkBgPrimary;
          return darkBgSurface;
        }),
        backgroundColor: darkBgSurface,
        selectedColor: darkAccentSoft,
        secondarySelectedColor: darkAccentSoft,
        disabledColor: darkBgPrimary,
        surfaceTintColor: Colors.transparent,
        checkmarkColor: darkAccent,
        showCheckmark: false,
        side: WidgetStateBorderSide.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return const BorderSide(color: darkAccent, width: 1.15);
          }
          return const BorderSide(color: darkInputBorder, width: 0.85);
        }),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        labelStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: darkInkPrimary),
        secondaryLabelStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: darkAccent),
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: Color(0xFFE5A03E),
        linearTrackColor: darkBorderSubtle,
      ),
      dividerTheme: const DividerThemeData(
        color: darkBorderSubtle,
        thickness: 0.8,
        space: 1,
      ),
      cardTheme: CardThemeData(
        color: darkBgSurface,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: const BorderSide(color: darkBorderSubtle, width: 0.8),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: darkBgSurface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: darkBorderSubtle, width: 1),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: darkInkPrimary,
          foregroundColor: darkBgPrimary,
          disabledBackgroundColor: const Color(0xFF23232A),
          disabledForegroundColor: const Color(0xFF6E6E78),
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: darkInkPrimary,
          backgroundColor: darkInputFill,
          disabledForegroundColor: const Color(0xFF6E6E78),
          side: const BorderSide(color: darkInputBorder, width: 0.9),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: darkInkSecondary,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      textSelectionTheme: const TextSelectionThemeData(
        cursorColor: Color(0xFFE5A03E),
        selectionColor: Color(0x3DE5A03E),
        selectionHandleColor: Color(0xFFE5A03E),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: darkInputFill,
        isDense: true,
        labelStyle: const TextStyle(color: Color(0xFFA8A8B3), fontSize: 13),
        floatingLabelStyle: const TextStyle(color: darkInkPrimary, fontSize: 12.5, fontWeight: FontWeight.w600),
        hintStyle: const TextStyle(color: Color(0xFF72727D), fontSize: 13),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: darkInputBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: darkInputBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Color(0xFFE5A03E), width: 1.25),
        ),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: darkBgSurface,
        foregroundColor: darkInkPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: darkBgSurface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return darkBgPrimary;
          return darkInkSecondary;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return darkInkPrimary;
          return darkBorderSubtle;
        }),
        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: darkInkPrimary,
        inactiveTrackColor: darkBorderSubtle,
        thumbColor: darkInkPrimary,
        overlayColor: darkInkPrimary.withAlpha(24),
        trackHeight: 3,
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return darkInkPrimary;
          return Colors.transparent;
        }),
        checkColor: const WidgetStatePropertyAll(darkBgPrimary),
        side: const BorderSide(color: darkInkSecondary, width: 1.4),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      ),
      navigationBarTheme: NavigationBarThemeData(
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final sel = states.contains(WidgetState.selected);
          return TextStyle(
            fontSize: 11,
            fontWeight: sel ? FontWeight.w700 : FontWeight.w500,
            color: sel ? darkInkPrimary : darkInkSecondary,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: darkBgCard,
        contentTextStyle: const TextStyle(color: darkInkPrimary, fontSize: 13),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    );
  }

  /// Kept for backward compatibility; defaults to Editorial Light theme.
  static ThemeData darkTheme() => lightTheme();
}
