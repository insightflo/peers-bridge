import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Launches the native Android in-app login WebView (`WebLoginActivity`) to let
/// the user complete Cloudflare Access or other browser SSO sign-ins directly
/// inside the app and returns the resulting host `Cookie` header.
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

  Future<String?> openInteractiveLogin(String hubUrl) async {
    if (!isSupported) return null;
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>('openLogin', {
        'url': hubUrl,
      });
      if (res == null || res['ok'] != true) return null;
      final cookie = (res['cookie'] ?? '').toString().trim();
      return cookie.isEmpty ? null : cookie;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
