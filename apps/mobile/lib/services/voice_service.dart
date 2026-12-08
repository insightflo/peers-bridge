import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum VoiceEventKind { state, transcript, error }

class VoiceEvent {
  const VoiceEvent({
    required this.kind,
    this.state = '',
    this.engine = 'device',
    this.text = '',
    this.isFinal = false,
    this.message = '',
  });

  final VoiceEventKind kind;
  final String state; // 'idle' | 'connecting' | 'listening' | 'processing'
  final String engine; // 'device' | 'livekit' | 'local'
  final String text;
  final bool isFinal;
  final String message;
}

/// Immutable status snapshot of the on-device Cohere Transcribe 2.0 Nano
/// (ONNX) local STT model reported by Android's `VoiceBridge`.
@immutable
class LocalSttModelStatus {
  const LocalSttModelStatus({
    required this.installed,
    required this.downloading,
    required this.phase,
    required this.progress,
    required this.bytesDownloaded,
    required this.bytesTotal,
    required this.diskBytes,
    this.modelId = defaultModelId,
    this.error,
  });

  static const String defaultModelId = 'cohere-transcribe-2.0-nano';
  static const Set<String> validPhases = {
    'idle',
    'downloading',
    'unpacking',
    'ready',
    'error',
  };

  factory LocalSttModelStatus.empty() => const LocalSttModelStatus(
    installed: false,
    downloading: false,
    phase: 'idle',
    progress: 0.0,
    bytesDownloaded: 0,
    bytesTotal: 0,
    diskBytes: 0,
    modelId: defaultModelId,
    error: null,
  );

  factory LocalSttModelStatus.fromMap(Map<dynamic, dynamic> map) {
    final rawPhase = (map['phase'] ?? '').toString().trim().toLowerCase();
    final phase = validPhases.contains(rawPhase) ? rawPhase : 'idle';
    final rawProgress = (map['progress'] as num?)?.toDouble() ?? 0.0;
    final progress = rawProgress.isFinite
        ? rawProgress.clamp(0.0, 1.0).toDouble()
        : 0.0;
    final rawDownloaded = (map['bytesDownloaded'] as num?)?.toInt() ?? 0;
    final rawTotal = (map['bytesTotal'] as num?)?.toInt() ?? 0;
    final rawDisk = (map['diskBytes'] as num?)?.toInt() ?? 0;
    final rawModelId = (map['modelId'] ?? '').toString().trim();
    final rawError = map['error']?.toString().trim();

    return LocalSttModelStatus(
      installed: map['installed'] == true,
      downloading: map['downloading'] == true,
      phase: phase,
      progress: progress,
      bytesDownloaded: rawDownloaded < 0 ? 0 : rawDownloaded,
      bytesTotal: rawTotal < 0 ? 0 : rawTotal,
      diskBytes: rawDisk < 0 ? 0 : rawDisk,
      modelId: rawModelId.isNotEmpty ? rawModelId : defaultModelId,
      error: (rawError != null && rawError.isNotEmpty) ? rawError : null,
    );
  }

  final bool installed;
  final bool downloading;
  final String phase; // 'idle' | 'downloading' | 'unpacking' | 'ready' | 'error'
  final double progress; // 0.0..1.0
  final int bytesDownloaded;
  final int bytesTotal;
  final int diskBytes;
  final String modelId;
  final String? error;

  bool get isBusy =>
      downloading || phase == 'downloading' || phase == 'unpacking';

  @override
  bool operator ==(Object other) {
    return other is LocalSttModelStatus &&
        other.installed == installed &&
        other.downloading == downloading &&
        other.phase == phase &&
        other.progress == progress &&
        other.bytesDownloaded == bytesDownloaded &&
        other.bytesTotal == bytesTotal &&
        other.diskBytes == diskBytes &&
        other.modelId == modelId &&
        other.error == error;
  }

  @override
  int get hashCode => Object.hash(
    installed,
    downloading,
    phase,
    progress,
    bytesDownloaded,
    bytesTotal,
    diskBytes,
    modelId,
    error,
  );
}

/// Dart bridge to Android's native `VoiceBridge` (`SpeechRecognizer`,
/// on-device Cohere Transcribe 2.0 Nano ONNX STT, LiveKit Inference Nova-3
/// audio bridge, and native `TextToSpeech`).
class VoiceService {
  VoiceService({MethodChannel? channel, bool? isAndroidOverride})
    : _channel = channel ?? _defaultChannel,
      _isAndroidOverride = isAndroidOverride {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  static const MethodChannel _defaultChannel = MethodChannel(
    'si.insightflo.peers_bridge/voice',
  );

  static final VoiceService instance = VoiceService();

  final MethodChannel _channel;
  final bool? _isAndroidOverride;
  final StreamController<VoiceEvent> _events =
      StreamController<VoiceEvent>.broadcast();
  final StreamController<LocalSttModelStatus> _localModelProgress =
      StreamController<LocalSttModelStatus>.broadcast();

  Stream<VoiceEvent> get events => _events.stream;
  Stream<LocalSttModelStatus> get localModelProgress =>
      _localModelProgress.stream;

  bool get isSupported =>
      _isAndroidOverride ??
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    final args = (call.arguments as Map?) ?? const {};
    switch (call.method) {
      case 'onVoiceState':
        _events.add(
          VoiceEvent(
            kind: VoiceEventKind.state,
            state: (args['state'] ?? 'idle').toString(),
            engine: (args['engine'] ?? 'device').toString(),
            message: (args['message'] ?? '').toString(),
          ),
        );
        break;
      case 'onVoiceTranscript':
        _events.add(
          VoiceEvent(
            kind: VoiceEventKind.transcript,
            text: (args['text'] ?? '').toString(),
            isFinal: args['isFinal'] == true,
            engine: (args['engine'] ?? 'device').toString(),
          ),
        );
        break;
      case 'onVoiceError':
        _events.add(
          VoiceEvent(
            kind: VoiceEventKind.error,
            engine: (args['engine'] ?? 'device').toString(),
            message: (args['message'] ?? '음성 인식 오류').toString(),
          ),
        );
        break;
      case 'onLocalModelProgress':
        _localModelProgress.add(LocalSttModelStatus.fromMap(args));
        break;
    }
  }

  /// Queries the native on-device Cohere Transcribe 2.0 Nano model status.
  /// Returns `null` when the platform or plugin is unavailable so callers can
  /// optionally distinguish "plugin missing" from "uninstalled".
  Future<LocalSttModelStatus?> localModelStatusOrNull() async {
    if (!isSupported) return null;
    try {
      final raw = await _channel.invokeMethod<dynamic>('localModelStatus');
      if (raw is Map) {
        return LocalSttModelStatus.fromMap(raw);
      }
      return LocalSttModelStatus.empty();
    } on MissingPluginException {
      return null;
    }
  }

  Future<LocalSttModelStatus> localModelStatus() async {
    return (await localModelStatusOrNull()) ?? LocalSttModelStatus.empty();
  }

  Future<bool> downloadLocalModel() async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('downloadLocalModel');
      return ok ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> cancelLocalModelDownload() async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('cancelLocalModelDownload');
      return ok ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> deleteLocalModel() async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('deleteLocalModel');
      return ok ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> startLocalStt({String language = 'ko-KR'}) async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('startLocalStt', {
        'language': language,
      });
      return ok ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Stops active local STT recording and flushes buffered PCM to ONNX
  /// transcription (as opposed to [stopStt] which cancels & discards).
  Future<bool> stopLocalStt() async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('stopLocalStt');
      return ok ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> startDeviceStt({String language = 'ko'}) async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('startDeviceStt', {
        'language': language,
      });
      return ok ?? true;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> startLiveKitStt({
    required String url,
    required String token,
  }) async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('startLiveKitStt', {
        'url': url,
        'token': token,
      });
      return ok ?? true;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> startAudioRecording() async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('startAudioRecording');
      return ok ?? true;
    } on MissingPluginException {
      return false;
    }
  }

  Future<String?> stopAudioRecording() async {
    if (!isSupported) return null;
    try {
      return await _channel.invokeMethod<String?>('stopAudioRecording');
    } on MissingPluginException {
      return null;
    }
  }

  Future<void> stopStt() async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('stopStt');
    } on MissingPluginException {
      // No-op on non-Android hosts / unit tests.
    }
  }

  Future<bool> speak(String text, {String language = 'ko'}) async {
    if (!isSupported || text.trim().isEmpty) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('speak', {
        'text': text,
        'language': language,
      });
      return ok ?? true;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> playAudioFile(String path) async {
    if (!isSupported || path.trim().isEmpty) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('playAudioFile', {
        'path': path,
      });
      return ok ?? true;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> stopSpeak() async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('stopSpeak');
    } on MissingPluginException {
      // No-op.
    }
  }

  Future<bool> requestMicPermission() async {
    if (!isSupported) return true;
    try {
      final ok = await _channel.invokeMethod<bool>('requestMicPermission');
      return ok ?? true;
    } on MissingPluginException {
      return true;
    }
  }

  /// Helper for unit/widget tests to emit simulated voice events cleanly.
  @visibleForTesting
  void emitForTest(VoiceEvent event) {
    _events.add(event);
  }

  /// Helper for unit/widget tests to emit simulated local model progress.
  @visibleForTesting
  void emitLocalModelProgressForTest(LocalSttModelStatus status) {
    _localModelProgress.add(status);
  }
}
