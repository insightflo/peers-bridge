import 'package:flutter/material.dart';

class AppColors {
  static const darkBg = Color(0xFF090C12);
  static const darkChrome = Color(0xFF0B101A);
  static const darkPanel = Color(0xFF0E1420);
  static const darkCard = Color(0xFF131C2B);
  static const darkBorder = Color(0xFF263248);
  static const darkBorderSubtle = Color(0xFF1B2535);
  static const darkText = Color(0xFFE8EEF8);
  static const darkSoft = Color(0xFFA9B8CF);
  static const darkMuted = Color(0xFF7C8DA6);

  // Web dashboard primary button & status pill tokens
  static const primaryBg = Color(0xFF10332F);
  static const primaryBorder = Color(0xFF28635A);
  static const primaryText = Color(0xFF9BF5E5);
  static const livePillBg = Color(0xFF0D2E26);
  static const livePillText = Color(0xFF34D399);

  // KakaoTalk-inspired messenger structure with Signal Hub (non-Kakao) palette
  static const chatBgDark = Color(0xFF0A0F18);
  static const chatBgLight = Color(0xFFEDF2F7);
  static const myBubbleDark = Color(0xFF115E59);
  static const myBubbleDarkBorder = Color(0xFF2DD4BF);
  static const myBubbleLight = Color(0xFF0F766E);
  static const peerBubbleDark = Color(0xFF162032);
  static const peerBubbleDarkBorder = Color(0xFF26344B);
  static const peerBubbleLight = Color(0xFFFFFFFF);

  static const teal = Color(0xFF2DD4BF);
  static const cyan = Color(0xFF38BDF8);
  static const amber = Color(0xFFF59E0B);
  static const rose = Color(0xFFFB7185);
  static const emerald = Color(0xFF10B981);
  static const violet = Color(0xFFA78BFA);

  static const lightBg = Color(0xFFF2F5FA);
  static const lightCard = Color(0xFFFFFFFF);
  static const lightBorder = Color(0xFFD6E0EC);
  static const lightTeal = Color(0xFF0D9488);

  static const _avatarPalette = [
    Color(0xFF0D9488), // teal
    Color(0xFF0284C7), // sky/cyan
    Color(0xFF6366F1), // indigo
    Color(0xFF8B5CF6), // violet
    Color(0xFFD97706), // amber
    Color(0xFF059669), // emerald
  ];

  static Color avatarColorFor(String seed) {
    var h = 0;
    for (final unit in seed.codeUnits) {
      h = (h * 31 + unit) & 0x7fffffff;
    }
    return _avatarPalette[h % _avatarPalette.length];
  }
}

ThemeData buildDarkTheme() {
  const scheme = ColorScheme.dark(
    primary: AppColors.teal,
    onPrimary: Color(0xFF04221F),
    secondary: AppColors.cyan,
    onSecondary: Color(0xFF041C2B),
    surface: AppColors.darkPanel,
    onSurface: AppColors.darkText,
    error: AppColors.rose,
    outline: AppColors.darkBorder,
  );
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: scheme,
    scaffoldBackgroundColor: AppColors.darkBg,
    appBarTheme: const AppBarTheme(
      backgroundColor: AppColors.darkChrome,
      foregroundColor: AppColors.darkText,
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
    ),
    cardTheme: CardThemeData(
      color: AppColors.darkCard,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: AppColors.darkBorder),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: AppColors.darkChrome,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: AppColors.darkBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: AppColors.darkBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: AppColors.teal, width: 1.5),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: AppColors.darkChrome,
      indicatorColor: AppColors.teal.withValues(alpha: 0.16),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => TextStyle(
          fontSize: 11.5,
          fontWeight: states.contains(WidgetState.selected)
              ? FontWeight.w700
              : FontWeight.w500,
          color: states.contains(WidgetState.selected)
              ? AppColors.teal
              : AppColors.darkMuted,
        ),
      ),
    ),
  );
}

ThemeData buildLightTheme() {
  const scheme = ColorScheme.light(
    primary: AppColors.lightTeal,
    onPrimary: Colors.white,
    secondary: Color(0xFF0284C7),
    surface: AppColors.lightCard,
    onSurface: Color(0xFF0F172A),
    error: Color(0xFFE11D48),
    outline: AppColors.lightBorder,
  );
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.light,
    colorScheme: scheme,
    scaffoldBackgroundColor: AppColors.lightBg,
    appBarTheme: const AppBarTheme(
      backgroundColor: AppColors.lightCard,
      foregroundColor: Color(0xFF0F172A),
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
    ),
    cardTheme: CardThemeData(
      color: AppColors.lightCard,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: AppColors.lightBorder),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: AppColors.lightBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: AppColors.lightBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: AppColors.lightTeal, width: 1.5),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: AppColors.lightCard,
      indicatorColor: AppColors.lightTeal.withValues(alpha: 0.14),
    ),
  );
}
