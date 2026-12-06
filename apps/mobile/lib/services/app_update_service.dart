import 'package:flutter/services.dart';

class AppUpdateInstallResult {
  const AppUpdateInstallResult({
    required this.ok,
    required this.message,
    this.needsPermission = false,
    this.fallbackToBrowser = false,
  });

  final bool ok;
  final String message;
  final bool needsPermission;
  final bool fallbackToBrowser;
}

/// Handles app update handoff.
///
/// To stay compliant with Google Play Protect and avoid the high-risk
/// `REQUEST_INSTALL_PACKAGES` permission, production Android builds default to
/// opening the official GitHub Release APK link in the external browser
/// (`fallbackToBrowser: true`). Tests may still inject `isAndroidOverride: true`
/// to exercise custom updaters.
class AppUpdateService {
  AppUpdateService({MethodChannel? channel, bool? isAndroidOverride})
    : _channel = channel ?? const MethodChannel(channelName),
      _isAndroidOverride = isAndroidOverride;

  static const channelName = 'si.insightflo.peers_bridge/app_updater';

  final MethodChannel _channel;
  final bool? _isAndroidOverride;

  bool get isSupported => _isAndroidOverride ?? false;

  Future<AppUpdateInstallResult> downloadAndInstall(
    String apkUrl, {
    void Function(double? fraction, int receivedBytes, int totalBytes)?
    onProgress,
  }) async {
    if (!isSupported) {
      return const AppUpdateInstallResult(
        ok: false,
        message: '브라우저에서 다운로드합니다.',
        fallbackToBrowser: true,
      );
    }

    _channel.setMethodCallHandler((call) async {
      if (call.method == 'progress' && call.arguments is Map) {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        final pct = (args['percent'] as num?)?.toInt() ?? -1;
        final recv = (args['received'] as num?)?.toInt() ?? 0;
        final total = (args['total'] as num?)?.toInt() ?? -1;
        onProgress?.call(
          pct >= 0 ? (pct / 100.0).clamp(0.0, 1.0) : null,
          recv,
          total,
        );
      }
    });

    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'downloadAndInstall',
        {'url': apkUrl},
      );
      if (res == null) {
        return const AppUpdateInstallResult(
          ok: false,
          message: '업데이트 응답이 비어 있습니다.',
          fallbackToBrowser: true,
        );
      }
      return AppUpdateInstallResult(
        ok: res['ok'] == true,
        needsPermission: res['needsPermission'] == true,
        message: (res['message'] ?? '').toString(),
      );
    } on MissingPluginException {
      return const AppUpdateInstallResult(
        ok: false,
        message: '인앱 업데이터를 사용할 수 없어 브라우저로 이동합니다.',
        fallbackToBrowser: true,
      );
    } on PlatformException catch (e) {
      return AppUpdateInstallResult(
        ok: false,
        message: e.message ?? '업데이트 중 오류가 발생했습니다.',
      );
    } finally {
      _channel.setMethodCallHandler(null);
    }
  }
}
