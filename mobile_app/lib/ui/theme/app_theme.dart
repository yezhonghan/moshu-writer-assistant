import 'package:flutter/material.dart';

class AppTheme {
  static final ValueNotifier<ThemeMode> themeModeNotifier = ValueNotifier<ThemeMode>(ThemeMode.light);

  static bool get isDark => themeModeNotifier.value == ThemeMode.dark;

  // Editorial Light (Paper & Ink) palette — aligned with Web/Desktop workbench
  static const Color bgPrimary = Color(0xFFF9F9F8);    // Warm paper canvas
  static const Color bgSurface = Color(0xFFFFFFFF);    // Pure white surface
  static const Color bgCard = Color(0xFFF2F2F0);       // Subtle tonal card
  static const Color borderSubtle = Color(0xFFE5E5E2); // Hairline border
  static const Color amberAccent = Color(0xFF18181B);  // Monochrome ink primary
  static const Color skyAccent = Color(0xFF2563EB);    // Clean slate blue
  static const Color emeraldAccent = Color(0xFF059669);// Deep readable emerald
  static const Color violetAccent = Color(0xFF6D28D9); // Deep readable violet
  static const Color inkPrimary = Color(0xFF141413);   // Primary ink
  static const Color inkSecondary = Color(0xFF52524E); // Secondary body ink
  static const Color inkMuted = Color(0xFF737370);     // Muted caption ink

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

  // Graphite Dark palette — aligned with Web/Desktop dark mode
  static const Color darkBgPrimary = Color(0xFF0C0C0D);
  static const Color darkBgSurface = Color(0xFF131315);
  static const Color darkBgCard = Color(0xFF1E1E22);
  static const Color darkBorderSubtle = Color(0xFF26262B);
  static const Color darkInkPrimary = Color(0xFFF4F4F5);
  static const Color darkInkSecondary = Color(0xFFA1A1AA);

  static bool isDarkContext(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;

  static Color canvasOf(BuildContext context) =>
      isDarkContext(context) ? darkBgPrimary : bgPrimary;

  static Color surfaceOf(BuildContext context) =>
      isDarkContext(context) ? darkBgSurface : bgSurface;

  static Color cardOf(BuildContext context) =>
      isDarkContext(context) ? darkBgCard : bgCard;

  static Color borderOf(BuildContext context) =>
      isDarkContext(context) ? darkBorderSubtle : borderSubtle;

  static Color inkOf(BuildContext context) =>
      isDarkContext(context) ? darkInkPrimary : inkPrimary;

  static Color secondaryInkOf(BuildContext context) =>
      isDarkContext(context) ? darkInkSecondary : inkSecondary;

  static Color mutedOf(BuildContext context) =>
      isDarkContext(context) ? darkInkSecondary : inkMuted;

  static Color onAccentOf(BuildContext context) =>
      isDarkContext(context) ? darkBgPrimary : bgSurface;

  static ThemeData lightTheme() {
    final base = ThemeData.light(useMaterial3: true);
    return base.copyWith(
      scaffoldBackgroundColor: bgPrimary,
      dividerColor: borderSubtle,
      colorScheme: const ColorScheme.light(
        primary: inkPrimary,
        secondary: inkPrimary,
        secondaryContainer: inkPrimary,
        onSecondary: Color(0xFFFFFFFF),
        onSecondaryContainer: Color(0xFFFFFFFF),
        surface: bgSurface,
        onPrimary: Color(0xFFFFFFFF),
        onSurface: inkPrimary,
        outline: borderSubtle,
        outlineVariant: borderSubtle,
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return inkPrimary;
            return bgSurface;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return const Color(0xFFFFFFFF);
            return inkSecondary;
          }),
          side: const WidgetStatePropertyAll(BorderSide(color: borderSubtle, width: 1)),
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
        backgroundColor: bgSurface,
        selectedColor: inkPrimary,
        secondarySelectedColor: inkPrimary,
        showCheckmark: false,
        side: const BorderSide(color: borderSubtle, width: 1),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        labelStyle: const TextStyle(fontSize: 12, color: inkSecondary),
        secondaryLabelStyle: const TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: Color(0xFFFFFFFF),
        ),
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: inkPrimary,
        linearTrackColor: borderSubtle,
      ),
      dividerTheme: const DividerThemeData(
        color: borderSubtle,
        thickness: 1,
        space: 1,
      ),
      cardTheme: CardThemeData(
        color: bgSurface,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: borderSubtle, width: 1),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: bgSurface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: borderSubtle, width: 1),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: amberAccent,
          foregroundColor: const Color(0xFFFFFFFF),
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: inkPrimary,
          backgroundColor: bgSurface,
          side: const BorderSide(color: borderSubtle),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: inkSecondary,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: bgSurface,
        isDense: true,
        hintStyle: const TextStyle(color: inkMuted, fontSize: 13),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: borderSubtle),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: borderSubtle),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: inkPrimary, width: 1.2),
        ),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: bgSurface,
        foregroundColor: inkPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: bgSurface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return bgSurface;
          return bgSurface;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return inkPrimary;
          return const Color(0xFFD6D6D2);
        }),
        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: inkPrimary,
        inactiveTrackColor: borderSubtle,
        thumbColor: inkPrimary,
        overlayColor: inkPrimary.withAlpha(22),
        trackHeight: 3,
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return inkPrimary;
          return Colors.transparent;
        }),
        checkColor: const WidgetStatePropertyAll(bgSurface),
        side: const BorderSide(color: Color(0xFFA8A8A5), width: 1.4),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      ),
      navigationBarTheme: NavigationBarThemeData(
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final sel = states.contains(WidgetState.selected);
          return TextStyle(
            fontSize: 11,
            fontWeight: sel ? FontWeight.w700 : FontWeight.w500,
            color: sel ? inkPrimary : inkMuted,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: inkPrimary,
        contentTextStyle: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 13),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    );
  }

  static ThemeData graphiteDarkTheme() {
    final base = ThemeData.dark(useMaterial3: true);
    return base.copyWith(
      scaffoldBackgroundColor: darkBgPrimary,
      dividerColor: darkBorderSubtle,
      colorScheme: const ColorScheme.dark(
        primary: darkInkPrimary,
        secondary: darkInkPrimary,
        secondaryContainer: darkInkPrimary,
        onSecondary: darkBgPrimary,
        onSecondaryContainer: darkBgPrimary,
        surface: darkBgSurface,
        onPrimary: darkBgPrimary,
        onSurface: darkInkPrimary,
        outline: darkBorderSubtle,
        outlineVariant: darkBorderSubtle,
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
        backgroundColor: darkBgSurface,
        selectedColor: darkInkPrimary,
        secondarySelectedColor: darkInkPrimary,
        showCheckmark: false,
        side: const BorderSide(color: darkBorderSubtle, width: 1),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        labelStyle: const TextStyle(fontSize: 12, color: darkInkSecondary),
        secondaryLabelStyle: const TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: darkBgPrimary,
        ),
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: darkInkPrimary,
        linearTrackColor: darkBorderSubtle,
      ),
      dividerTheme: const DividerThemeData(
        color: darkBorderSubtle,
        thickness: 1,
        space: 1,
      ),
      cardTheme: CardThemeData(
        color: darkBgSurface,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: darkBorderSubtle, width: 1),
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
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: darkInkPrimary,
          backgroundColor: darkBgSurface,
          side: const BorderSide(color: darkBorderSubtle),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: darkInkSecondary,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: darkBgPrimary,
        isDense: true,
        hintStyle: const TextStyle(color: darkInkSecondary, fontSize: 13),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: darkBorderSubtle),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: darkBorderSubtle),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: darkInkPrimary, width: 1.2),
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
