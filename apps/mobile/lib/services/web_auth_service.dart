import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class WebAuthSession {
  const WebAuthSession({
    required this.cookie,
    this.userAgent = '',
    this.finalOrigin = '',
  });

  final String cookie;
  final String userAgent;
  final String finalOrigin;
}

/// Launches the native Android in-app login WebView (`WebLoginActivity`) to let
/// the user complete Cloudflare Access or other browser SSO sign-ins directly
/// inside the app and returns the resulting host `Cookie` header (plus matching
/// `User-Agent` and upgraded HTTPS origin when available).
class WebAuthService {
  WebAuthService({MethodChannel? channel, bool? isAndroidOverride})
    : _channel = channel ?? const MethodChannel(channelName),
      _isAndroidOverride = isAndroidOverride;

  static const channelName = 'si.insightflo.peers_bridge/web_auth';

  final MethodChannel _channel;
  final bool? _isAndroidOverride;

  bool get isSupported =>
      _isAndroidOverride ??
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  Future<WebAuthSession?> _invokeNativeLogin(String hubUrl) async {
    if (!isSupported) return null;
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>('openLogin', {
        'url': hubUrl,
      });
      if (res == null || res['ok'] != true) return null;
      final cookie = (res['cookie'] ?? '').toString().trim();
      if (cookie.isEmpty) return null;
      return WebAuthSession(
        cookie: cookie,
        userAgent: (res['userAgent'] ?? '').toString().trim(),
        finalOrigin: (res['finalOrigin'] ?? '').toString().trim(),
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Legacy string-only entrypoint retained for callers/tests overriding it.
  Future<String?> openInteractiveLogin(String hubUrl) async {
    final session = await _invokeNativeLogin(hubUrl);
    return session?.cookie;
  }

  /// Structured login entrypoint returning `cookie`, `userAgent`, and
  /// `finalOrigin` (e.g. when `http://` upgraded to `https://`).
  Future<WebAuthSession?> openInteractiveLoginSession(String hubUrl) async {
    // Subclasses in tests may override only `openInteractiveLogin`; respect
    // that automatically when `runtimeType != WebAuthService`.
    if (runtimeType != WebAuthService) {
      final cookie = await openInteractiveLogin(hubUrl);
      if (cookie == null || cookie.trim().isEmpty) return null;
      return WebAuthSession(cookie: cookie.trim());
    }
    return _invokeNativeLogin(hubUrl);
  }
}
