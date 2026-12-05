import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Opens the native Android [MediaViewerActivity] with the hub's Cloudflare
/// Access cookie synced so videos, audio, and images play cleanly inside the app.
class MediaViewerService {
  MediaViewerService({MethodChannel? channel, bool? isAndroidOverride})
    : _channel = channel ?? _defaultChannel,
      _isAndroidOverride = isAndroidOverride;

  static const MethodChannel _defaultChannel = MethodChannel(
    'si.insightflo.peers_bridge/media_viewer',
  );

  static final MediaViewerService instance = MediaViewerService();

  final MethodChannel _channel;
  final bool? _isAndroidOverride;

  bool get isSupported =>
      _isAndroidOverride ??
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  Future<bool> openMedia({
    required String url,
    required String downloadUrl,
    required String title,
    required String kind, // 'video' | 'audio' | 'image' | 'file'
    String cookie = '',
    String cfClientId = '',
    String cfClientSecret = '',
  }) async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('openMedia', {
        'url': url,
        'downloadUrl': downloadUrl,
        'title': title,
        'kind': kind,
        'cookie': cookie,
        'cfClientId': cfClientId,
        'cfClientSecret': cfClientSecret,
      });
      return ok ?? true;
    } on MissingPluginException {
      return false;
    }
  }
}
