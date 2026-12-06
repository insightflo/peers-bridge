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
  final String state; // 'idle' | 'connecting' | 'listening'
  final String engine; // 'device' | 'livekit'
  final String text;
  final bool isFinal;
  final String message;
}

/// Dart bridge to Android's native `VoiceBridge` (`SpeechRecognizer`,
/// LiveKit Inference Nova-3 WebView audio bridge, and native `TextToSpeech`).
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

  Stream<VoiceEvent> get events => _events.stream;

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
            message: (args['message'] ?? '음성 인식 오류').toString(),
          ),
        );
        break;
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
}
