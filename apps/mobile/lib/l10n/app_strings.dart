import 'dart:ui';

import 'package:flutter/widgets.dart';

import '../state/hub_controller.dart';

/// User-selectable UI language for the mobile app.
///
/// - [AppLanguage.system]: follows the device locale (`ko` → Korean, anything
///   else → English).
/// - [AppLanguage.ko]: forces Korean.
/// - [AppLanguage.en]: forces English.
enum AppLanguage { system, ko, en }

extension AppLanguageStorage on AppLanguage {
  String get storageValue => switch (this) {
    AppLanguage.system => 'system',
    AppLanguage.ko => 'ko',
    AppLanguage.en => 'en',
  };
}

AppLanguage parseAppLanguage(
  String? raw, {
  AppLanguage fallback = AppLanguage.ko,
}) {
  return switch (raw?.trim().toLowerCase()) {
    'system' => AppLanguage.system,
    'ko' => AppLanguage.ko,
    'en' => AppLanguage.en,
    _ => fallback,
  };
}

/// Lightweight bilingual (KO/EN) string helper.
///
/// Resolves [AppLanguage] against the active device/platform [Locale] without
/// requiring `flutter_localizations` delegates. Use `s.t('한국어', 'English')`
/// across screens and controllers.
class AppStrings {
  const AppStrings({required this.isEnglish});

  const AppStrings.ko() : isEnglish = false;

  const AppStrings.en() : isEnglish = true;

  final bool isEnglish;

  bool get isKorean => !isEnglish;

  String get languageCode => isEnglish ? 'en' : 'ko';

  /// Returns [en] when English is active, otherwise [ko].
  String t(String ko, String en) => isEnglish ? en : ko;

  /// Resolves [lang] using [systemLocale] (falling back to
  /// [PlatformDispatcher.instance.locale] when omitted).
  factory AppStrings.forLanguage(AppLanguage lang, [Locale? systemLocale]) {
    switch (lang) {
      case AppLanguage.ko:
        return const AppStrings.ko();
      case AppLanguage.en:
        return const AppStrings.en();
      case AppLanguage.system:
        final resolved = systemLocale ?? PlatformDispatcher.instance.locale;
        final isKo = resolved.languageCode.toLowerCase() == 'ko';
        return AppStrings(isEnglish: !isKo);
    }
  }

  /// Resolves strings for the given [context] and optional [controller].
  factory AppStrings.of(BuildContext context, [HubController? controller]) {
    final lang = controller?.appLanguage ?? AppLanguage.ko;
    final injectedLocale = controller?.injectedSystemLocale;
    final sysLocale =
        injectedLocale ??
        View.maybeOf(context)?.platformDispatcher.locale ??
        PlatformDispatcher.instance.locale;
    return AppStrings.forLanguage(lang, sysLocale);
  }
}
