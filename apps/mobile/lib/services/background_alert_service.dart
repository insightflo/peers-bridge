import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class AppPermissionStatus {
  const AppPermissionStatus({
    required this.notificationsGranted,
    required this.micGranted,
    required this.batteryOptimizationIgnored,
    required this.backgroundServiceRunning,
  });

  final bool notificationsGranted;
  final bool micGranted;
  final bool batteryOptimizationIgnored;
  final bool backgroundServiceRunning;

  factory AppPermissionStatus.fromMap(Map<Object?, Object?> map) {
    return AppPermissionStatus(
      notificationsGranted: map['notificationsGranted'] == true,
      micGranted: map['micGranted'] == true,
      batteryOptimizationIgnored: map['batteryOptimizationIgnored'] == true,
      backgroundServiceRunning: map['backgroundServiceRunning'] == true,
    );
  }
}

class BackgroundAlertService {
  BackgroundAlertService({MethodChannel? channel, bool? isAndroidOverride})
    : _channel = channel ?? const MethodChannel(channelName),
      _isAndroidOverride = isAndroidOverride;

  static const channelName = 'si.insightflo.peers_bridge/bg_alerts';

  final MethodChannel _channel;
  final bool? _isAndroidOverride;

  bool get _isAndroid =>
      _isAndroidOverride ??
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  Future<bool> start({
    required String url,
    required String token,
    required String hubName,
    String? myPeerId,
    String? cfClientId,
    String? cfClientSecret,
    String? cookie,
    String? userAgent,
  }) async {
    if (!_isAndroid) return false;
    try {
      final result = await _channel.invokeMethod<bool>('start', {
        'url': url,
        'token': token,
        'hubName': hubName,
        'myPeerId': myPeerId ?? '',
        if (cfClientId != null && cfClientId.trim().isNotEmpty)
          'cfClientId': cfClientId.trim(),
        if (cfClientSecret != null && cfClientSecret.trim().isNotEmpty)
          'cfClientSecret': cfClientSecret.trim(),
        if (cookie != null && cookie.trim().isNotEmpty) 'cookie': cookie.trim(),
        if (userAgent != null && userAgent.trim().isNotEmpty)
          'userAgent': userAgent.trim(),
      });
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> stop() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<void>('stop');
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  Future<bool> isRunning() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('isRunning') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<AppPermissionStatus?> getPermissionStatus() async {
    if (!_isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'getPermissionStatus',
      );
      if (raw == null) return null;
      return AppPermissionStatus.fromMap(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<bool> openAppDetailsSettings() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('openAppDetailsSettings') ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> openNotificationSettings() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('openNotificationSettings') ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> openBatterySettings() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('openBatterySettings') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
