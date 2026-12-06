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

  // KakaoTalk-inspired messenger structure with Peers Bridge Signal Teal palette
  // (intentionally distinct from Kakao yellow #FEE500 / sky-blue #B2C7D9).
  static const chatBgDark = Color(0xFF171D26);
  static const chatHeaderDark = Color(0xFF121821);
  static const chatBgLight = Color(0xFFDAE6E4);
  static const chatHeaderLight = Color(0xFFD0DFDC);
  static const myBubbleDark = Color(0xFF138A7E);
  static const myBubbleDarkBorder = Color(0xFF2DD4BF);
  static const myBubbleLight = Color(0xFF0D9488);
  static const peerBubbleDark = Color(0xFF263042);
  static const peerBubbleDarkBorder = Color(0xFF334158);
  static const peerBubbleLight = Color(0xFFFFFFFF);
  static const chatUnreadDark = Color(0xFF5EEAD4);
  static const chatUnreadLight = Color(0xFF0F766E);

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
    Color(0xFF0284C7), // ocean blue
    Color(0xFF4F46E5), // indigo
    Color(0xFF7C3AED), // violet
    Color(0xFFD97706), // amber
    Color(0xFF059669), // emerald
    Color(0xFFDB2777), // magenta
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
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: AppColors.darkBorderSubtle),
      ),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: AppColors.darkPanel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: AppColors.darkPanel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: AppColors.darkChrome,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: AppColors.darkBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: AppColors.darkBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: AppColors.teal, width: 1.5),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      height: 64,
      backgroundColor: AppColors.darkChrome,
      surfaceTintColor: Colors.transparent,
      indicatorColor: AppColors.teal.withValues(alpha: 0.16),
      indicatorShape: const StadiumBorder(),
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
      elevation: 0.6,
      shadowColor: const Color(0x180F172A),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: AppColors.lightBorder.withValues(alpha: 0.72),
          width: 0.8,
        ),
      ),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: AppColors.lightCard,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: AppColors.lightCard,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: AppColors.lightBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: AppColors.lightBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: AppColors.lightTeal, width: 1.5),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      height: 64,
      backgroundColor: AppColors.lightCard,
      surfaceTintColor: Colors.transparent,
      indicatorColor: AppColors.lightTeal.withValues(alpha: 0.14),
      indicatorShape: const StadiumBorder(),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => TextStyle(
          fontSize: 11.5,
          fontWeight: states.contains(WidgetState.selected)
              ? FontWeight.w700
              : FontWeight.w500,
          color: states.contains(WidgetState.selected)
              ? AppColors.lightTeal
              : const Color(0xFF64748B),
        ),
      ),
    ),
  );
}
