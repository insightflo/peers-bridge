import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

class PlayStoreUpdateStatus {
  const PlayStoreUpdateStatus({
    this.checked = false,
    this.available = false,
    this.downloaded = false,
    this.availableVersionCode,
    this.flexibleAllowed = false,
    this.immediateAllowed = false,
    this.error,
  });

  final bool checked;
  final bool available;
  final bool downloaded;
  final int? availableVersionCode;
  final bool flexibleAllowed;
  final bool immediateAllowed;
  final String? error;

  PlayStoreUpdateStatus copyWith({
    bool? checked,
    bool? available,
    bool? downloaded,
    int? availableVersionCode,
    bool? flexibleAllowed,
    bool? immediateAllowed,
    String? error,
  }) => PlayStoreUpdateStatus(
    checked: checked ?? this.checked,
    available: available ?? this.available,
    downloaded: downloaded ?? this.downloaded,
    availableVersionCode: availableVersionCode ?? this.availableVersionCode,
    flexibleAllowed: flexibleAllowed ?? this.flexibleAllowed,
    immediateAllowed: immediateAllowed ?? this.immediateAllowed,
    error: error ?? this.error,
  );
}

class PlayStoreUpdateActionResult {
  const PlayStoreUpdateActionResult({
    required this.ok,
    this.started = false,
    this.completed = false,
    this.fallbackToStore = false,
    this.message = '',
  });

  final bool ok;
  final bool started;
  final bool completed;
  final bool fallbackToStore;
  final String message;
}

/// Official Google Play In-App Updates client (`PlayUpdateBridge.kt`).
///
/// Active only on Play Store builds (`DISTRIBUTION=play`) so app updates are
/// driven exclusively by what is actually live on Google Play.
class PlayStoreUpdateService {
  PlayStoreUpdateService({MethodChannel? channel, bool? isAndroidOverride})
    : _channel = channel ?? const MethodChannel(channelName),
      _isAndroidOverride = isAndroidOverride {
    if (isSupported) {
      _channel.setMethodCallHandler(_handleNativeCall);
    }
  }

  static const channelName = 'si.insightflo.peers_bridge/play_update';

  final MethodChannel _channel;
  final bool? _isAndroidOverride;
  final StreamController<void> _downloadedController =
      StreamController<void>.broadcast();

  bool get isSupported => _isAndroidOverride ?? Platform.isAndroid;
  Stream<void> get onUpdateDownloaded => _downloadedController.stream;

  Future<void> _handleNativeCall(MethodCall call) async {
    if (call.method == 'onUpdateDownloaded' && !_downloadedController.isClosed) {
      _downloadedController.add(null);
    }
  }

  Future<PlayStoreUpdateStatus> checkUpdate() async {
    if (!isSupported) {
      return const PlayStoreUpdateStatus(checked: true, available: false);
    }
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>('checkUpdate');
      if (res == null) {
        return const PlayStoreUpdateStatus(checked: true, available: false);
      }
      return PlayStoreUpdateStatus(
        checked: true,
        available: res['available'] == true,
        downloaded: res['downloaded'] == true,
        availableVersionCode: (res['availableVersionCode'] as num?)?.toInt(),
        flexibleAllowed: res['flexibleAllowed'] == true,
        immediateAllowed: res['immediateAllowed'] == true,
        error: res['ok'] == false ? (res['error'] ?? '').toString() : null,
      );
    } on MissingPluginException {
      return const PlayStoreUpdateStatus(checked: true, available: false);
    } on PlatformException catch (e) {
      return PlayStoreUpdateStatus(
        checked: true,
        available: false,
        error: e.message,
      );
    }
  }

  Future<PlayStoreUpdateActionResult> startUpdate() async {
    if (!isSupported) {
      return const PlayStoreUpdateActionResult(
        ok: false,
        fallbackToStore: true,
      );
    }
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>('startUpdate');
      if (res == null) {
        return const PlayStoreUpdateActionResult(
          ok: false,
          fallbackToStore: true,
        );
      }
      return PlayStoreUpdateActionResult(
        ok: res['ok'] == true,
        started: res['started'] == true,
        completed: res['completed'] == true,
        fallbackToStore: res['fallbackToStore'] == true,
        message: (res['message'] ?? '').toString(),
      );
    } on MissingPluginException {
      return const PlayStoreUpdateActionResult(
        ok: false,
        fallbackToStore: true,
      );
    } on PlatformException catch (e) {
      return PlayStoreUpdateActionResult(
        ok: false,
        fallbackToStore: true,
        message: e.message ?? '',
      );
    }
  }

  Future<bool> completeUpdate() async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('completeUpdate');
      return ok == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  void dispose() {
    if (isSupported) {
      _channel.setMethodCallHandler(null);
    }
    if (!_downloadedController.isClosed) {
      _downloadedController.close();
    }
  }
}
