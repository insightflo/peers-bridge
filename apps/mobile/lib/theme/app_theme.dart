import 'package:flutter/material.dart';

class AppColors {
  static const darkBg = Color(0xFF0A0E15);
  static const darkChrome = Color(0xFF0E141F);
  static const darkPanel = Color(0xFF121926);
  static const darkCard = Color(0xFF151E2E);
  static const darkBorder = Color(0xFF243146);
  static const darkBorderSubtle = Color(0xFF1B2536);
  static const darkText = Color(0xFFEDF2FA);
  static const darkSoft = Color(0xFFA9B8CF);
  static const darkMuted = Color(0xFF7B8CA6);

  // Web dashboard primary button & status pill tokens
  static const primaryBg = Color(0xFF10332F);
  static const primaryBorder = Color(0xFF28635A);
  static const primaryText = Color(0xFF9BF5E5);
  static const livePillBg = Color(0xFF0D2E26);
  static const livePillText = Color(0xFF34D399);

  // KakaoTalk/Web-inspired high-contrast separation with Peers Bridge Signal Mint-Teal
  // (intentionally distinct from Kakao yellow #FEE500 / sky-blue #B2C7D9).
  //
  // Document-card chat redesign (CEO target): a crisp neutral canvas with soft
  // sky-blue outgoing bubbles and full-width document-style bot replies.
  static const chatBgDark = Color(0xFF0F141B);
  static const chatHeaderDark = Color(0xFF141A23);
  static const chatBgLight = Color(0xFFF7F9FC);
  static const chatHeaderLight = Color(0xFFFFFFFF);
  static const myBubbleDark = Color(0xFF2B3D57);
  static const myBubbleDarkBorder = Color(0xFF3B5478);
  static const myBubbleLight = Color(0xFFDCEBFF);
  static const myBubbleText = Color(0xFF111827);
  static const myBubbleTextDark = Color(0xFFE9F0FB);
  static const actionTealDark = Color(0xFF138A7E);
  static const peerBubbleDark = Color(0xFF263042);
  static const peerBubbleDarkBorder = Color(0xFF334158);
  static const peerBubbleLight = Color(0xFFFFFFFF);
  static const chatUnreadDark = Color(0xFF5EEAD4);
  static const chatUnreadLight = Color(0xFF0F766E);
  static const unreadBadgeDarkBg = Color(0xFF9F1239);
  static const unreadBadgeDarkFg = Colors.white;

  // Shared document-card tokens (mobile ⇄ web ⇄ backend parity).
  static const docBlue = Color(0xFF1B73E8);
  static const docAmber = Color(0xFFF59E0B);
  static const docSurfaceLight = Color(0xFFFFFFFF);
  static const docSurfaceDark = Color(0xFF18202C);
  static const docHairlineLight = Color(0xFFE5EAF1);
  static const docHairlineDark = Color(0xFF283343);
  static const alertStripLight = Color(0xFFFFF6E5);
  static const alertStripDark = Color(0xFF2A2113);

  static const teal = Color(0xFF2DD4BF);
  static const cyan = Color(0xFF38BDF8);
  static const amber = Color(0xFFF59E0B);
  static const amberLightText = Color(0xFFB45309);
  static const rose = Color(0xFFFB7185);
  static const roseLightText = Color(0xFFBE123C);
  static const emerald = Color(0xFF10B981);
  static const emeraldLightText = Color(0xFF047857);
  static const cyanLightText = Color(0xFF0369A1);
  static const violet = Color(0xFFA78BFA);
  static const violetLightText = Color(0xFF6D28D9);
  static const slateLightText = Color(0xFF475569);

  static Color amberTextFor(Brightness brightness) =>
      brightness == Brightness.dark ? amber : amberLightText;

  static const lightBg = Color(0xFFF3F6FA);
  static const lightCard = Color(0xFFFFFFFF);
  static const lightBorder = Color(0xFFDCE4EE);
  static const lightText = Color(0xFF0F172A);
  static const lightMuted = Color(0xFF64748B);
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

class AppSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 20;
}

/// Smooth, tactile corner-radius scale (better-ui surface craft).
///
/// The scale is intentionally monotonic (`xs < sm < md < card < dialog <
/// sheet < pill`) so nesting surfaces never produce an outer radius that is
/// sharper than the inner one.
class AppRadius {
  /// Skeletons, micro tags.
  static const double xs = 8;

  /// Compact inner tiles, small badges, chips.
  static const double sm = 12;

  /// Inputs, buttons, search bars, standard inner controls.
  static const double md = 14;

  /// Cards, chat list rows, task cards, bot cards.
  static const double card = 18;

  /// Grouped containers, primary elevated surfaces, FAB.
  static const double lg = 20;

  /// Chat bubble body.
  static const double bubble = 20;

  /// The single sharp tail corner of a chat bubble.
  static const double bubbleTail = 6;

  /// Alert dialogs.
  static const double dialog = 24;

  /// Modal bottom sheet top corners.
  static const double sheet = 26;

  /// Status pills, chips, unread badges, pill toggles.
  static const double pill = 999;

  /// Concentric corner geometry: `outer = inner + padding + borderWidth`.
  ///
  /// A padded parent that wraps an inner surface must widen its own radius by
  /// the inset, otherwise the child's corners appear to pierce the parent.
  static double concentric(
    double inner, {
    required double padding,
    double border = 1,
  }) => inner + padding + border;

  /// Squircle-ish avatar radius that scales with the avatar's size.
  static double avatar(double size) => (size * 0.36).clamp(8.0, 22.0);
}

TextTheme _buildTextTheme(Color primary, Color secondary) {
  return TextTheme(
    headlineSmall: TextStyle(
      fontFamily: 'Pretendard',
      fontSize: 20,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.4,
      height: 1.3,
      color: primary,
    ),
    titleLarge: TextStyle(
      fontFamily: 'Pretendard',
      fontSize: 17,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.35,
      height: 1.3,
      color: primary,
    ),
    titleMedium: TextStyle(
      fontFamily: 'Pretendard',
      fontSize: 15,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.25,
      height: 1.35,
      color: primary,
    ),
    titleSmall: TextStyle(
      fontFamily: 'Pretendard',
      fontSize: 13.5,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.2,
      height: 1.35,
      color: primary,
    ),
    bodyLarge: TextStyle(
      fontFamily: 'Pretendard',
      fontSize: 14.5,
      fontWeight: FontWeight.w400,
      letterSpacing: -0.15,
      height: 1.45,
      color: primary,
    ),
    bodyMedium: TextStyle(
      fontFamily: 'Pretendard',
      fontSize: 13.5,
      fontWeight: FontWeight.w400,
      letterSpacing: -0.1,
      height: 1.45,
      color: primary,
    ),
    bodySmall: TextStyle(
      fontFamily: 'Pretendard',
      fontSize: 12,
      fontWeight: FontWeight.w400,
      letterSpacing: -0.05,
      height: 1.4,
      color: secondary,
    ),
    labelLarge: TextStyle(
      fontFamily: 'Pretendard',
      fontSize: 13,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.15,
      color: primary,
    ),
    labelMedium: TextStyle(
      fontFamily: 'Pretendard',
      fontSize: 11.5,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.1,
      color: secondary,
    ),
    labelSmall: TextStyle(
      fontFamily: 'Pretendard',
      fontSize: 10.5,
      fontWeight: FontWeight.w600,
      color: secondary,
    ),
  );
}

ThemeData buildDarkTheme() {
  const scheme = ColorScheme.dark(
    primary: AppColors.teal,
    onPrimary: Color(0xFF04221F),
    primaryContainer: AppColors.primaryBg,
    onPrimaryContainer: AppColors.primaryText,
    secondary: AppColors.teal,
    onSecondary: Color(0xFF04221F),
    secondaryContainer: AppColors.primaryBg,
    onSecondaryContainer: AppColors.primaryText,
    surface: AppColors.darkPanel,
    onSurface: AppColors.darkText,
    error: AppColors.rose,
    onError: AppColors.darkBg,
    outline: AppColors.darkBorder,
    outlineVariant: AppColors.darkBorderSubtle,
  );
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    fontFamily: 'Pretendard',
    colorScheme: scheme,
    textTheme: _buildTextTheme(AppColors.darkText, AppColors.darkMuted),
    scaffoldBackgroundColor: AppColors.darkBg,
    dividerTheme: const DividerThemeData(
      color: AppColors.darkBorderSubtle,
      thickness: 0.7,
      space: 1,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: AppColors.darkChrome,
      foregroundColor: AppColors.darkText,
      iconTheme: IconThemeData(color: AppColors.darkText),
      actionsIconTheme: IconThemeData(color: AppColors.darkSoft),
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
    ),
    cardTheme: CardThemeData(
      color: AppColors.darkCard,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.card),
        side: const BorderSide(color: AppColors.darkBorderSubtle, width: 0.8),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        textStyle: const TextStyle(
          fontFamily: 'Pretendard',
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        textStyle: const TextStyle(
          fontFamily: 'Pretendard',
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        textStyle: const TextStyle(
          fontFamily: 'Pretendard',
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(Size(48, 44)),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.card),
          ),
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.darkSoft,
        side: const BorderSide(color: AppColors.darkBorder, width: 0.9),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        textStyle: const TextStyle(
          fontFamily: 'Pretendard',
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: AppColors.darkCard,
      selectedColor: AppColors.primaryBg,
      disabledColor: AppColors.darkPanel,
      checkmarkColor: AppColors.primaryText,
      labelStyle: const TextStyle(
        fontFamily: 'Pretendard',
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: AppColors.darkSoft,
      ),
      secondaryLabelStyle: const TextStyle(
        fontFamily: 'Pretendard',
        fontSize: 12,
        fontWeight: FontWeight.w700,
        color: AppColors.primaryText,
      ),
      side: const BorderSide(color: AppColors.darkBorder, width: 0.8),
      shape: const StadiumBorder(),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: AppColors.teal,
      foregroundColor: AppColors.darkBg,
      elevation: 2,
      highlightElevation: 3,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.lg),
      ),
      extendedTextStyle: const TextStyle(
        fontFamily: 'Pretendard',
        fontSize: 13.5,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.2,
      ),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: AppColors.darkPanel,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(AppRadius.sheet),
        ),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: AppColors.darkPanel,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.dialog),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      dismissDirection: DismissDirection.horizontal,
      showCloseIcon: true,
      backgroundColor: AppColors.darkCard,
      actionTextColor: const Color(0xFF5EEAD4),
      disabledActionTextColor: AppColors.darkMuted,
      closeIconColor: AppColors.darkSoft,
      contentTextStyle: const TextStyle(
        fontFamily: 'Pretendard',
        fontSize: 13,
        fontWeight: FontWeight.w500,
        color: AppColors.darkText,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.card),
        side: const BorderSide(color: AppColors.darkBorder, width: 0.9),
      ),
      elevation: 4,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: AppColors.darkChrome,
      hintStyle: const TextStyle(
        fontFamily: 'Pretendard',
        color: AppColors.darkMuted,
        fontSize: 13.5,
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppColors.darkBorder, width: 0.9),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppColors.darkBorder, width: 0.9),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppColors.teal, width: 1.4),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppColors.rose, width: 0.9),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppColors.rose, width: 1.4),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      height: 64,
      backgroundColor: AppColors.darkChrome,
      surfaceTintColor: Colors.transparent,
      indicatorColor: AppColors.teal.withValues(alpha: 0.16),
      indicatorShape: const StadiumBorder(),
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          size: 22,
          color: states.contains(WidgetState.selected)
              ? AppColors.teal
              : AppColors.darkMuted,
        ),
      ),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => TextStyle(
          fontFamily: 'Pretendard',
          fontSize: 11,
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
    primaryContainer: Color(0xFFD8F3EE),
    onPrimaryContainer: Color(0xFF0A4F48),
    secondary: AppColors.lightTeal,
    onSecondary: Colors.white,
    secondaryContainer: Color(0xFFE0F5F1),
    onSecondaryContainer: Color(0xFF0D685F),
    surface: AppColors.lightCard,
    onSurface: AppColors.lightText,
    error: Color(0xFFE11D48),
    outline: AppColors.lightBorder,
    outlineVariant: Color(0xFFE8EEF5),
  );
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.light,
    fontFamily: 'Pretendard',
    colorScheme: scheme,
    textTheme: _buildTextTheme(AppColors.lightText, AppColors.lightMuted),
    scaffoldBackgroundColor: AppColors.lightBg,
    dividerTheme: const DividerThemeData(
      color: Color(0xFFE7EDF4),
      thickness: 0.7,
      space: 1,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: AppColors.lightCard,
      foregroundColor: AppColors.lightText,
      iconTheme: IconThemeData(color: AppColors.lightText),
      actionsIconTheme: IconThemeData(color: Color(0xFF334155)),
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
    ),
    cardTheme: CardThemeData(
      color: AppColors.lightCard,
      elevation: 0,
      shadowColor: const Color(0x140F172A),
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.card),
        side: const BorderSide(color: AppColors.lightBorder, width: 0.8),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        textStyle: const TextStyle(
          fontFamily: 'Pretendard',
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        textStyle: const TextStyle(
          fontFamily: 'Pretendard',
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        textStyle: const TextStyle(
          fontFamily: 'Pretendard',
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(Size(48, 44)),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.card),
          ),
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: const Color(0xFF334155),
        side: const BorderSide(color: AppColors.lightBorder, width: 0.9),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        textStyle: const TextStyle(
          fontFamily: 'Pretendard',
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: AppColors.lightCard,
      selectedColor: const Color(0xFFE0F5F1),
      disabledColor: AppColors.lightBg,
      checkmarkColor: AppColors.lightTeal,
      labelStyle: const TextStyle(
        fontFamily: 'Pretendard',
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: Color(0xFF475569),
      ),
      secondaryLabelStyle: const TextStyle(
        fontFamily: 'Pretendard',
        fontSize: 12,
        fontWeight: FontWeight.w700,
        color: Color(0xFF0D685F),
      ),
      side: const BorderSide(color: AppColors.lightBorder, width: 0.8),
      shape: const StadiumBorder(),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: AppColors.chatUnreadLight,
      foregroundColor: Colors.white,
      elevation: 2,
      highlightElevation: 3,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.lg),
      ),
      extendedTextStyle: const TextStyle(
        fontFamily: 'Pretendard',
        fontSize: 13.5,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.2,
      ),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: AppColors.lightCard,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(AppRadius.sheet),
        ),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: AppColors.lightCard,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.dialog),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      dismissDirection: DismissDirection.horizontal,
      showCloseIcon: true,
      backgroundColor: const Color(0xFF1E293B),
      actionTextColor: const Color(0xFF5EEAD4),
      disabledActionTextColor: AppColors.darkMuted,
      closeIconColor: const Color(0xFFCBD5E1),
      contentTextStyle: const TextStyle(
        fontFamily: 'Pretendard',
        fontSize: 13,
        fontWeight: FontWeight.w500,
        color: Colors.white,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.card),
        side: const BorderSide(color: Color(0xFF334155), width: 0.9),
      ),
      elevation: 4,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white,
      hintStyle: const TextStyle(
        fontFamily: 'Pretendard',
        color: AppColors.lightMuted,
        fontSize: 13.5,
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppColors.lightBorder, width: 0.9),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppColors.lightBorder, width: 0.9),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: AppColors.lightTeal, width: 1.4),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: Color(0xFFE11D48), width: 0.9),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        borderSide: const BorderSide(color: Color(0xFFE11D48), width: 1.4),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      height: 64,
      backgroundColor: AppColors.lightCard,
      surfaceTintColor: Colors.transparent,
      indicatorColor: AppColors.lightTeal.withValues(alpha: 0.14),
      indicatorShape: const StadiumBorder(),
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          size: 22,
          color: states.contains(WidgetState.selected)
              ? AppColors.lightTeal
              : AppColors.lightMuted,
        ),
      ),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => TextStyle(
          fontFamily: 'Pretendard',
          fontSize: 11,
          fontWeight: states.contains(WidgetState.selected)
              ? FontWeight.w700
              : FontWeight.w500,
          color: states.contains(WidgetState.selected)
              ? AppColors.lightTeal
              : AppColors.lightMuted,
        ),
      ),
    ),
  );
}
