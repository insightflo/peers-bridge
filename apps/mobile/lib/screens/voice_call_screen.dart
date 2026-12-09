import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../services/voice_service.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';

/// SharedPreferences key for quick-switch voice language (`'auto'`, `'ko'`, `'en'`).
const String kVoiceLangPrefKey = 'peers_bridge.voiceLang';

/// SharedPreferences key for persisted recent voice transcripts (last 10).
const String kRecentVoiceTranscriptsPrefKey =
    'peers_bridge.recentVoiceTranscripts';

/// Maximum number of recent voice transcripts retained in persistence.
const int kMaxRecentVoiceTranscripts = 10;

/// Normalizes a raw voice language value to `'auto'`, `'ko'`, or `'en'`.
String normalizeQuickVoiceLang(String? raw) {
  final v = (raw ?? '').trim().toLowerCase();
  if (v == 'ko' || v.startsWith('ko-')) return 'ko';
  if (v == 'en' || v.startsWith('en-')) return 'en';
  return 'auto';
}

/// Loads persisted recent voice transcripts (newest first, max 10).
Future<List<String>> loadRecentVoiceTranscripts() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.get(kRecentVoiceTranscriptsPrefKey);
    if (raw is List) {
      return raw
          .map((e) => e.toString().trim())
          .where((s) => s.isNotEmpty)
          .take(kMaxRecentVoiceTranscripts)
          .toList();
    }
    if (raw is String && raw.trim().isNotEmpty) {
      final trimmed = raw.trim();
      if (trimmed.startsWith('[')) {
        final decoded = jsonDecode(trimmed);
        if (decoded is List) {
          return decoded
              .map((e) => e is Map ? (e['text'] ?? '').toString().trim() : e.toString().trim())
              .where((s) => s.isNotEmpty)
              .take(kMaxRecentVoiceTranscripts)
              .toList();
        }
      }
      return trimmed
          .split('\n')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .take(kMaxRecentVoiceTranscripts)
          .toList();
    }
  } catch (_) {}
  return const <String>[];
}

/// Prepends [text] to persisted recent voice transcripts (capped to last 10).
Future<List<String>> appendRecentVoiceTranscript(String text) async {
  final clean = text.trim();
  final existing = await loadRecentVoiceTranscripts();
  if (clean.isEmpty) return existing;
  final next = <String>[
    clean,
    ...existing.where((item) => item != clean),
  ].take(kMaxRecentVoiceTranscripts).toList();
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(kRecentVoiceTranscriptsPrefKey, next);
  } catch (_) {}
  return next;
}

/// Clears all persisted recent voice transcripts.
Future<void> clearRecentVoiceTranscripts() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(kRecentVoiceTranscriptsPrefKey);
  } catch (_) {}
}

/// Pure, timer-free accessible bar meter visualizing microphone amplitude.
class VoiceLevelMeter extends StatelessWidget {
  const VoiceLevelMeter({
    super.key,
    required this.level,
    this.active = true,
    this.muted = false,
    this.barCount = 9,
    this.height = 28,
    this.activeColor,
    this.semanticLabel,
  });

  /// Normalized audio amplitude in `[0.0, 1.0]`.
  final double level;

  /// Whether voice capture or playback is currently active.
  final bool active;

  /// Whether the microphone is muted.
  final bool muted;

  /// Number of vertical bars to render.
  final int barCount;

  /// Maximum meter height in logical pixels.
  final double height;

  /// Optional override color for active bars.
  final Color? activeColor;

  /// Optional accessibility label for screen readers.
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final clamped = muted ? 0.0 : level.clamp(0.0, 1.0);
    final pct = (clamped * 100).round();
    final safeCount = barCount.clamp(3, 15);
    final center = (safeCount - 1) / 2.0;
    final barColor = (active && !muted)
        ? (activeColor ?? (isDark ? AppColors.teal : AppColors.chatUnreadLight))
        : (isDark ? AppColors.darkBorder : AppColors.lightBorder);

    return Semantics(
      label: semanticLabel ?? 'Microphone level',
      value: muted ? 'Muted (0%)' : '$pct%',
      child: ExcludeSemantics(
        child: SizedBox(
          height: height,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              for (var i = 0; i < safeCount; i++) ...[
                if (i > 0) const SizedBox(width: 4),
                Builder(
                  builder: (_) {
                    final distNorm = center == 0
                        ? 0.0
                        : ((i - center).abs() / center).clamp(0.0, 1.0);
                    final envelope = 1.0 - (distNorm * 0.62);
                    final minBar = (height * 0.22).clamp(4.0, height);
                    final barHeight = (!active || muted)
                        ? minBar
                        : (minBar + (height - minBar) * clamped * envelope)
                            .clamp(minBar, height);
                    return Container(
                      width: 4,
                      height: barHeight,
                      decoration: BoxDecoration(
                        color: barColor.withValues(
                          alpha: (!active || muted)
                              ? 0.55
                              : (0.45 + 0.55 * envelope).clamp(0.0, 1.0),
                        ),
                        borderRadius: BorderRadius.circular(999),
                      ),
                    );
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

typedef VoiceCallTokenLoader =
    Future<VoiceCallToken> Function(
      String peerId, {
      String? roomId,
      String? language,
    });

enum _CallPhase { connecting, idle, listening, thinking, speaking, error }

class VoiceCallScreen extends StatefulWidget {
  const VoiceCallScreen({
    super.key,
    required this.controller,
    required this.peer,
    this.roomId,
    this.voiceService,
    this.callTokenLoader,
    this.simulateLiveKitForTest = false,
    this.onLiveKitControlForTest,
  });

  final HubController controller;
  final PeerInfo peer;
  final String? roomId;
  final VoiceService? voiceService;
  final VoiceCallTokenLoader? callTokenLoader;
  final bool simulateLiveKitForTest;
  final void Function(Map<String, dynamic> payload)? onLiveKitControlForTest;

  @override
  State<VoiceCallScreen> createState() => _VoiceCallScreenState();
}

class _VoiceCallScreenState extends State<VoiceCallScreen>
    with SingleTickerProviderStateMixin {
  static const _kCallTurnModePref = 'peers_bridge.call_turn_mode';

  late final AnimationController _pulseCtrl;
  Timer? _elapsedTimer;
  Timer? _pttMuteTimer;
  Duration _elapsed = Duration.zero;

  _CallPhase _phase = _CallPhase.connecting;
  bool _isTurnMode = false;
  bool _liveKitConnected = false;
  bool _pttMode = false;
  bool _pttSpeaking = false;
  bool _muted = false;
  bool _speakerOn = true;
  bool _hangingUp = false;

  String _voiceLabel = '';
  String _voiceId = '';
  String _userCaption = '';
  bool _userCaptionInterim = false;
  String _botCaption = '';
  String _systemCaption = '';
  String _noticeText = '';
  String? _errorText;
  String? _savedVoiceLang;
  List<String> _recentTranscripts = const <String>[];
  bool _recentTranscriptsOpen = false;

  // LiveKit state
  lk.Room? _room;
  lk.EventsListener<lk.RoomEvent>? _roomListener;

  // Turn-based fallback state
  StreamSubscription<VoiceEvent>? _voiceSub;
  bool _turnRecordingCloud = false;
  bool _turnRecordingDevice = false;
  bool _turnRecordingLocal = false;
  bool _turnTranscribing = false;
  bool _awaitingBotReply = false;
  int _lastSeenBotMsgId = 0;

  bool get _isTurnRecording =>
      _turnRecordingCloud || _turnRecordingDevice || _turnRecordingLocal;

  VoiceService get _voice => widget.voiceService ?? VoiceService.instance;
  String get _effectiveRoomId =>
      (widget.roomId != null && widget.roomId!.trim().isNotEmpty)
      ? widget.roomId!.trim()
      : 'direct:${widget.peer.id}';

  @override
  void initState() {
    super.initState();
    _voiceLabel =
        widget.peer.effectiveVoiceLabel ??
        widget.peer.voiceLabel ??
        widget.peer.effectiveVoiceId ??
        '';
    _voiceId =
        widget.peer.effectiveVoiceId ?? widget.peer.voiceId ?? '';

    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat(reverse: true);

    final existingMsgs = widget.controller.messagesForRoom(_effectiveRoomId);
    for (final m in existingMsgs) {
      if (m.fromId == widget.peer.id && m.id > _lastSeenBotMsgId) {
        _lastSeenBotMsgId = m.id;
      }
    }
    widget.controller.addListener(_onHubChanged);
    _voiceSub = _voice.events.listen(_onVoiceEvent);

    unawaited(_initCallFlow());
  }

  Future<void> _initCallFlow() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_kCallTurnModePref);
      final savedLang = prefs.getString(kVoiceLangPrefKey);
      final loadedTranscripts = await loadRecentVoiceTranscripts();
      if (mounted) {
        setState(() {
          if (saved == 'ptt') _pttMode = true;
          if (savedLang != null && savedLang.trim().isNotEmpty) {
            _savedVoiceLang = normalizeQuickVoiceLang(savedLang);
          }
          _recentTranscripts = loadedTranscripts;
        });
      }
    } catch (_) {}
    if (!mounted || _hangingUp) return;
    await _startCall();
  }

  Future<void> _recordTranscript(String text) async {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final next = await appendRecentVoiceTranscript(clean);
    if (mounted && !_hangingUp) {
      setState(() => _recentTranscripts = next);
    }
  }

  Future<void> _clearRecentTranscripts(AppStrings s) async {
    await clearRecentVoiceTranscripts();
    if (!mounted) return;
    setState(() {
      _recentTranscripts = const <String>[];
      _recentTranscriptsOpen = false;
    });
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(
            s.t('최근 음성 기록을 모두 지웠습니다.', 'Cleared recent voice transcripts.'),
          ),
        ),
      );
  }

  String _effectiveCallLanguage(AppStrings s) {
    final saved = _savedVoiceLang;
    if (saved == 'ko') return 'ko';
    if (saved == 'en') return 'en';
    if (saved == 'auto') return 'multi';
    return widget.controller.voiceConfig.language.isNotEmpty
        ? widget.controller.voiceConfig.language
        : s.languageCode;
  }

  @override
  void dispose() {
    _hangingUp = true;
    _elapsedTimer?.cancel();
    _pttMuteTimer?.cancel();
    _pulseCtrl.dispose();
    widget.controller.removeListener(_onHubChanged);
    _voiceSub?.cancel();
    if (_isTurnRecording || _turnTranscribing) {
      unawaited(_voice.stopStt());
    }
    unawaited(_voice.stopSpeak());
    unawaited(_cleanupLiveKit(sendHangup: false));
    super.dispose();
  }

  void _startElapsedTimer() {
    if (_elapsedTimer != null) return;
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {
        _elapsed += const Duration(seconds: 1);
      });
    });
  }

  Future<void> _setSpeakerPreference(bool enabled) async {
    try {
      await lk.AudioManager.instance.setSpeakerOutputPreferred(enabled);
    } catch (_) {
      // Ignore on unsupported platforms / test VMs without native audio plugin.
    }
  }

  Future<void> _startCall() async {
    final s = widget.controller.strings;
    final loader =
        widget.callTokenLoader ?? widget.controller.requestVoiceCallToken;
    VoiceCallToken token;
    try {
      token = await loader(
        widget.peer.id,
        roomId: _effectiveRoomId,
        language: _effectiveCallLanguage(s),
      );
    } catch (e) {
      if (!mounted || _hangingUp) return;
      _enterTurnMode(
        notice: s.t(
          '허브 통화 토큰을 받지 못해 턴제 통화로 전환했습니다.',
          'Switched to turn-based call (call token unavailable).',
        ),
        errorDetail: e.toString(),
      );
      return;
    }
    if (!mounted || _hangingUp) return;

    setState(() {
      if (token.voiceLabel.trim().isNotEmpty) {
        _voiceLabel = token.voiceLabel.trim();
      }
      if (token.voiceId.trim().isNotEmpty) {
        _voiceId = token.voiceId.trim();
      }
    });

    if (!token.isLiveKit || !token.workerOnline) {
      final notice = token.livekitEnabled && !token.workerOnline
          ? s.t(
              '음성 워커가 오프라인이라 턴제 통화로 연결되었습니다.',
              'Voice worker offline — connected in turn-based mode.',
            )
          : s.t(
              '턴제 음성 통화 모드입니다. 아래 마이크를 눌러 말씀하세요.',
              'Turn-based voice mode. Tap Speak below to talk.',
            );
      _enterTurnMode(notice: notice);
      return;
    }

    if (widget.simulateLiveKitForTest && token.isLiveKit) {
      _startElapsedTimer();
      setState(() {
        _isTurnMode = false;
        _liveKitConnected = true;
        _phase = _CallPhase.listening;
        _errorText = null;
        _noticeText = '';
      });
      if (_pttMode) {
        unawaited(_sendLiveKitControl('set_mode', extra: const {'mode': 'ptt'}));
      }
      return;
    }

    await _connectLiveKit(token);
  }

  Future<void> _connectLiveKit(VoiceCallToken token) async {
    final s = widget.controller.strings;
    final micGranted = await _voice.requestMicPermission();
    if (!mounted || _hangingUp) return;
    if (!micGranted) {
      setState(() {
        _phase = _CallPhase.error;
        _errorText = s.t(
          '마이크 권한이 필요합니다. 앱 권한 설정에서 마이크를 허용해 주세요.',
          'Microphone permission is required. Please allow mic access in settings.',
        );
      });
      return;
    }

    try {
      final room = lk.Room(
        roomOptions: const lk.RoomOptions(
          defaultAudioCaptureOptions: lk.AudioCaptureOptions(
            echoCancellation: true,
            noiseSuppression: true,
            autoGainControl: true,
          ),
        ),
      );
      final listener = room.createListener();
      _room = room;
      _roomListener = listener;

      listener.on<lk.DataReceivedEvent>(_onLiveKitData);
      listener.on<lk.RoomDisconnectedEvent>((_) {
        if (!mounted || _hangingUp) return;
        setState(() {
          _liveKitConnected = false;
          _phase = _CallPhase.error;
          _errorText = s.t(
            '실시간 음성 연결이 종료되었습니다.',
            'Real-time voice connection ended.',
          );
        });
      });

      await room.connect(token.url, token.token);
      if (!mounted || _hangingUp) {
        await _cleanupLiveKit(sendHangup: false);
        return;
      }

      await _setSpeakerPreference(_speakerOn);
      await room.localParticipant?.setMicrophoneEnabled(!_pttMode);
      if (_pttMode) {
        await _sendLiveKitControl('set_mode', extra: const {'mode': 'ptt'});
      }

      if (!mounted || _hangingUp) return;
      _startElapsedTimer();
      setState(() {
        _isTurnMode = false;
        _liveKitConnected = true;
        _pttSpeaking = false;
        _phase = _CallPhase.listening;
        _errorText = null;
        _noticeText = '';
      });
    } catch (e) {
      await _cleanupLiveKit(sendHangup: false);
      if (!mounted || _hangingUp) return;
      _enterTurnMode(
        notice: s.t(
          '실시간 WebRTC 연결에 실패해 턴제 통화로 전환했습니다.',
          'WebRTC unavailable — switched to turn-based call.',
        ),
        errorDetail: e.toString(),
      );
    }
  }

  void _enterTurnMode({String notice = '', String? errorDetail}) {
    _startElapsedTimer();
    setState(() {
      _isTurnMode = true;
      _liveKitConnected = false;
      _phase = _CallPhase.idle;
      _noticeText = notice;
      _errorText = null;
    });
    if (errorDetail != null && errorDetail.trim().isNotEmpty) {
      debugPrint('VoiceCallScreen fallback detail: $errorDetail');
    }
  }

  void _onLiveKitData(lk.DataReceivedEvent event) {
    if (!mounted || _hangingUp) return;
    if (event.topic != 'call.event') return;
    try {
      final decoded = jsonDecode(utf8.decode(event.data, allowMalformed: true));
      if (decoded is! Map<String, dynamic>) return;
      _handleLiveKitCallEvent(decoded);
    } catch (_) {
      // Ignore malformed data packets.
    }
  }

  void debugHandleLiveKitCallEvent(Map<String, dynamic> decoded) {
    if (!mounted || _hangingUp) return;
    _handleLiveKitCallEvent(decoded);
  }

  void _handleLiveKitCallEvent(Map<String, dynamic> decoded) {
    final s = widget.controller.strings;
    final type = (decoded['type'] ?? '').toString().trim();
    final text = (decoded['text'] ?? '').toString();
    final message = (decoded['message'] ?? '').toString();

    switch (type) {
      case 'ready':
        _startElapsedTimer();
        if (_pttMode) {
          unawaited(_sendLiveKitControl('set_mode', extra: const {'mode': 'ptt'}));
        }
        setState(() {
          _phase = _CallPhase.listening;
          _errorText = null;
        });
        break;
      case 'mode_changed':
        final m = (decoded['mode'] ?? '').toString().trim().toLowerCase();
        if (m == 'ptt' || m == 'auto') {
          setState(() => _pttMode = m == 'ptt');
        }
        break;
      case 'ptt_empty':
        setState(() {
          _pttSpeaking = false;
          _userCaptionInterim = false;
          _phase = _CallPhase.listening;
          _noticeText = s.t(
            '인식된 음성이 없습니다. 다시 눌러 말씀하세요.',
            'No speech detected. Tap to speak again.',
          );
        });
        break;
      case 'bot_filler':
        setState(() {
          if (_phase == _CallPhase.thinking) {
            _noticeText = '';
          }
        });
        break;
      case 'interim':
        setState(() {
          _phase = _CallPhase.listening;
          if (text.trim().isNotEmpty) {
            _userCaption = text.trim();
            _userCaptionInterim = true;
          } else {
            _userCaptionInterim = false;
          }
        });
        break;
      case 'user_sent':
        setState(() {
          _phase = _CallPhase.thinking;
          if (text.trim().isNotEmpty) {
            _userCaption = text.trim();
            _userCaptionInterim = false;
          }
        });
        if (text.trim().isNotEmpty) {
          unawaited(_recordTranscript(text.trim()));
        }
        break;
      case 'bot_thinking':
        setState(() {
          _phase = _CallPhase.thinking;
        });
        break;
      case 'bot_speaking':
        setState(() {
          _phase = _CallPhase.speaking;
          if (text.trim().isNotEmpty) {
            _botCaption = text.trim();
          }
        });
        break;
      case 'bot_done':
        setState(() {
          _phase = _CallPhase.listening;
        });
        break;
      case 'barge_in':
        setState(() {
          _phase = _CallPhase.listening;
        });
        break;
      case 'bot_resumed':
        setState(() {
          _phase = _CallPhase.speaking;
          _noticeText = s.t(
            '주변 소음 무시 · 이어서 말하고 있어요…',
            'Noise ignored · resuming reply…',
          );
          _systemCaption = s.t('▶ 이어서 안내 중', '▶ Resuming speech');
        });
        break;
      case 'mode_info':
        final fallbackReason = (decoded['fallback_reason'] ?? '').toString().trim();
        final callMode = (decoded['call_mode'] ?? '').toString().trim();
        setState(() {
          if (fallbackReason.isNotEmpty) {
            final shortReason = fallbackReason.length > 120
                ? '${fallbackReason.substring(0, 117)}…'
                : fallbackReason;
            _noticeText =
                '${s.t('Realtime 연결 실패 · 기본 파이프라인으로 전환됨', 'Realtime unavailable · using standard pipeline')} — $shortReason';
          }
          if (callMode == 'realtime') {
            _systemCaption = s.t(
              '⚡ Realtime 모드 연결됨',
              '⚡ Realtime mode connected',
            );
          }
        });
        break;
      case 'call_summary':
        final summary = (decoded['summary'] ?? '').toString().trim();
        final taskId = (decoded['task_id'] ?? '').toString().trim();
        if (summary.isNotEmpty) {
          final taskBadge = taskId.isNotEmpty
              ? '  ${s.t('📌 업무 등록됨 #$taskId', '📌 Task created #$taskId')}'
              : '';
          setState(() {
            _systemCaption = '📝 $summary$taskBadge';
          });
        }
        break;
      case 'error':
        setState(() {
          if (message.trim().isNotEmpty) {
            _errorText = message.trim();
          }
        });
        break;
    }
  }

  Future<void> _sendLiveKitControl(
    String type, {
    Map<String, dynamic>? extra,
  }) async {
    final payload = <String, dynamic>{'type': type, ...?extra};
    widget.onLiveKitControlForTest?.call(payload);
    final lp = _room?.localParticipant;
    if (lp == null) return;
    try {
      final bytes = utf8.encode(jsonEncode(payload));
      await lp.publishData(bytes, reliable: true, topic: 'call.control');
    } catch (_) {
      // Best-effort control signaling.
    }
  }

  Future<void> _setPttMode(bool enabled) async {
    if (_isTurnMode) return;
    _pttMuteTimer?.cancel();
    setState(() {
      _pttMode = enabled;
      _pttSpeaking = false;
      _noticeText = '';
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kCallTurnModePref, enabled ? 'ptt' : 'auto');
    } catch (_) {}
    if (!_liveKitConnected) return;
    await _sendLiveKitControl(
      'set_mode',
      extra: {'mode': enabled ? 'ptt' : 'auto'},
    );
    try {
      if (enabled) {
        await _room?.localParticipant?.setMicrophoneEnabled(false);
      } else if (!_muted) {
        await _room?.localParticipant?.setMicrophoneEnabled(true);
      }
    } catch (_) {}
  }

  Future<void> _toggleLiveKitPttSpeak() async {
    if (_isTurnMode || !_liveKitConnected || !_pttMode) return;
    _pttMuteTimer?.cancel();
    if (!_pttSpeaking) {
      setState(() {
        _pttSpeaking = true;
        _muted = false;
        _phase = _CallPhase.listening;
        _noticeText = '';
        _errorText = null;
      });
      await _sendLiveKitControl('ptt_start');
      try {
        await _room?.localParticipant?.setMicrophoneEnabled(true);
      } catch (e) {
        if (mounted) {
          setState(() {
            _pttSpeaking = false;
            _errorText = widget.controller.strings.t(
              '마이크 시작 실패: $e',
              'Mic error: $e',
            );
          });
        }
      }
      return;
    }

    setState(() {
      _pttSpeaking = false;
      _phase = _CallPhase.thinking;
      _noticeText = '';
    });
    await _sendLiveKitControl('ptt_commit');
    _pttMuteTimer = Timer(const Duration(milliseconds: 320), () {
      if (!mounted || _hangingUp) return;
      if (_liveKitConnected && _pttMode && !_pttSpeaking) {
        unawaited(
          Future<void>(() async {
            try {
              await _room?.localParticipant?.setMicrophoneEnabled(false);
            } catch (_) {}
          }),
        );
      }
    });
  }

  Future<void> _cancelLiveKitPttSpeak() async {
    if (_isTurnMode || !_liveKitConnected) return;
    _pttMuteTimer?.cancel();
    setState(() {
      _pttSpeaking = false;
      _userCaptionInterim = false;
      _phase = _CallPhase.listening;
      _noticeText = widget.controller.strings.t(
        '취소되었습니다. 다시 눌러 말씀하세요.',
        'Cancelled. Tap to speak again.',
      );
    });
    await _sendLiveKitControl('ptt_cancel');
    try {
      await _room?.localParticipant?.setMicrophoneEnabled(false);
    } catch (_) {}
  }

  Future<void> _cleanupLiveKit({required bool sendHangup}) async {
    final room = _room;
    final listener = _roomListener;
    _room = null;
    _roomListener = null;
    if (sendHangup && room != null) {
      try {
        final bytes = utf8.encode(jsonEncode({'type': 'hangup'}));
        await room.localParticipant?.publishData(
          bytes,
          reliable: true,
          topic: 'call.control',
        );
      } catch (_) {}
    }
    try {
      await listener?.dispose();
    } catch (_) {}
    try {
      await room?.disconnect();
    } catch (_) {}
    try {
      await room?.dispose();
    } catch (_) {}
  }

  void _onHubChanged() {
    if (!mounted || _hangingUp || !_isTurnMode) return;
    final msgs = widget.controller.messagesForRoom(_effectiveRoomId);
    ChatMessage? latestBot;
    for (final m in msgs) {
      if (m.fromId == widget.peer.id && m.id > _lastSeenBotMsgId) {
        latestBot = m;
      }
    }
    if (latestBot == null) return;
    _lastSeenBotMsgId = latestBot.id;
    final replyText = latestBot.text.trim();
    if (replyText.isEmpty) return;

    setState(() {
      _awaitingBotReply = false;
      _botCaption = replyText;
      _phase = _CallPhase.speaking;
      _errorText = null;
    });
    unawaited(_speakTurnReply(replyText));
  }

  Future<void> _speakTurnReply(String text) async {
    if (!mounted || _hangingUp) return;
    if (widget.controller.voiceConfig.ttsEnabled &&
        widget.controller.voiceConfig.ttsProvider != 'device') {
      try {
        final hasKorean = RegExp(r'[가-힣]').hasMatch(text);
        final bytes = await widget.controller.synthesizeSpeechBytes(
          text,
          language: hasKorean ? 'ko-KR' : 'en-US',
          peerId: widget.peer.id,
          voice: _voiceId.isNotEmpty ? _voiceId : null,
        );
        if (!mounted || _hangingUp || _phase != _CallPhase.speaking) return;
        final tmpFile = File(
          '${Directory.systemTemp.path}/peers_call_tts_${DateTime.now().millisecondsSinceEpoch}.mp3',
        );
        tmpFile.writeAsBytesSync(bytes);
        final played = await _voice.playAudioFile(tmpFile.path);
        if (played) return;
      } catch (_) {
        // Fall through to device TTS below.
      }
      if (!mounted || _hangingUp || _phase != _CallPhase.speaking) return;
    }

    final ok = await _voice.speak(text);
    if (!ok && mounted && !_hangingUp && _phase == _CallPhase.speaking) {
      setState(() => _phase = _CallPhase.idle);
    }
  }

  void _onVoiceEvent(VoiceEvent ev) {
    if (!mounted || _hangingUp || !_isTurnMode) return;
    switch (ev.kind) {
      case VoiceEventKind.state:
        if (ev.state == 'tts_done') {
          if (_phase == _CallPhase.speaking) {
            setState(() => _phase = _CallPhase.idle);
          }
        } else if (ev.state == 'processing' &&
            (_turnRecordingLocal || ev.engine == 'local')) {
          setState(() {
            _turnRecordingLocal = false;
            _turnTranscribing = true;
            _phase = _CallPhase.thinking;
          });
        } else if (ev.state == 'idle' &&
            (_turnRecordingDevice ||
                _turnRecordingLocal ||
                (_turnTranscribing && ev.engine == 'local'))) {
          setState(() {
            _turnRecordingDevice = false;
            _turnRecordingLocal = false;
            if (ev.engine == 'local') _turnTranscribing = false;
            if (!_awaitingBotReply &&
                (_phase == _CallPhase.listening ||
                    (_phase == _CallPhase.thinking && ev.engine == 'local'))) {
              _phase = _CallPhase.idle;
            }
          });
        } else if (ev.state == 'listening') {
          setState(() => _phase = _CallPhase.listening);
        }
        break;
      case VoiceEventKind.transcript:
        final seg = ev.text.trim();
        if (seg.isEmpty) return;
        setState(() {
          _userCaption = seg;
          _userCaptionInterim = !ev.isFinal;
        });
        if (ev.isFinal) {
          _turnRecordingDevice = false;
          _turnRecordingLocal = false;
          _turnTranscribing = false;
          unawaited(_recordTranscript(seg));
          unawaited(_sendTurnUtterance(seg));
        }
        break;
      case VoiceEventKind.error:
        setState(() {
          _turnRecordingDevice = false;
          _turnRecordingCloud = false;
          _turnRecordingLocal = false;
          _turnTranscribing = false;
          _errorText = ev.message.trim().isNotEmpty ? ev.message.trim() : null;
          if (_phase == _CallPhase.listening ||
              (_phase == _CallPhase.thinking && !_awaitingBotReply)) {
            _phase = _CallPhase.idle;
          }
        });
        break;
    }
  }

  Future<void> _sendTurnUtterance(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || !mounted || _hangingUp) return;
    final s = widget.controller.strings;
    setState(() {
      _userCaption = trimmed;
      _userCaptionInterim = false;
      _awaitingBotReply = true;
      _phase = _CallPhase.thinking;
      _errorText = null;
    });
    try {
      await widget.controller.sendRoomMessage(
        roomId: _effectiveRoomId,
        text: trimmed,
      );
    } catch (e) {
      if (!mounted || _hangingUp) return;
      setState(() {
        _awaitingBotReply = false;
        _phase = _CallPhase.idle;
        _errorText = s.t('메시지 전송 실패: $e', 'Failed to send: $e');
      });
    }
  }

  Future<void> _toggleTurnSpeak() async {
    if (!_isTurnMode || _muted || _turnTranscribing) return;
    final s = widget.controller.strings;

    if (_phase == _CallPhase.speaking) {
      await _voice.stopSpeak();
      if (mounted) setState(() => _phase = _CallPhase.idle);
    }

    if (_turnRecordingCloud) {
      setState(() {
        _turnRecordingCloud = false;
        _turnTranscribing = true;
        _phase = _CallPhase.thinking;
      });
      try {
        final path = await _voice.stopAudioRecording();
        if (path != null && path.isNotEmpty) {
          final file = File(path);
          if (file.existsSync()) {
            final bytes = file.readAsBytesSync();
            try {
              file.deleteSync();
            } catch (_) {}
            if (bytes.length >= 64) {
              final transcript = await widget.controller.transcribeAudioBytes(
                bytes,
                mimeType: 'audio/mp4',
                language: widget.controller.voiceConfig.language,
              );
              if (mounted && !_hangingUp) {
                setState(() => _turnTranscribing = false);
                if (transcript.trim().isNotEmpty) {
                  unawaited(_recordTranscript(transcript.trim()));
                  await _sendTurnUtterance(transcript.trim());
                  return;
                }
                setState(() {
                  _phase = _CallPhase.idle;
                  _errorText = s.t(
                    '음성이 인식되지 않았습니다. 다시 말씀해 주세요.',
                    'No speech detected. Please try again.',
                  );
                });
                return;
              }
            }
          }
        }
      } catch (e) {
        if (mounted && !_hangingUp) {
          setState(() {
            _errorText = s.t('음성 변환 실패: $e', 'Transcription failed: $e');
          });
        }
      } finally {
        if (mounted && !_hangingUp) {
          setState(() {
            _turnTranscribing = false;
            if (!_awaitingBotReply) _phase = _CallPhase.idle;
          });
        }
      }
      return;
    }

    if (_turnRecordingLocal) {
      setState(() {
        _turnRecordingLocal = false;
        _turnTranscribing = true;
        _phase = _CallPhase.thinking;
      });
      final ok = await _voice.stopLocalStt();
      if (!ok && mounted && !_hangingUp) {
        setState(() {
          _turnTranscribing = false;
          if (!_awaitingBotReply) _phase = _CallPhase.idle;
        });
      }
      return;
    }

    if (_turnRecordingDevice) {
      setState(() {
        _turnRecordingDevice = false;
        _phase = _CallPhase.idle;
      });
      await _voice.stopStt();
      return;
    }

    if (!_voice.isSupported) {
      setState(() {
        _errorText = s.t(
          '현재 기기에서는 음성 입력을 지원하지 않습니다.',
          'Voice input is not supported on this device.',
        );
      });
      return;
    }

    final engine = widget.controller.effectiveVoiceEngine;
    if (engine == 'local') {
      setState(() {
        _turnRecordingLocal = true;
        _phase = _CallPhase.listening;
        _errorText = null;
      });
      final cfgLang = widget.controller.voiceConfig.language.trim();
      final localLang = cfgLang.contains('-')
          ? cfgLang
          : (cfgLang == 'en' || (cfgLang != 'ko' && s.languageCode == 'en')
                ? 'en-US'
                : 'ko-KR');
      final ok = await _voice.startLocalStt(language: localLang);
      if (ok) return;
      if (!mounted || _hangingUp) return;
      setState(() {
        _turnRecordingLocal = false;
      });
      // Fall back to built-in device STT when local STT start returns false.
    } else if (widget.controller.voiceConfig.directSttEnabled &&
        engine == 'cloud') {
      setState(() {
        _turnRecordingCloud = true;
        _phase = _CallPhase.listening;
        _errorText = null;
      });
      final ok = await _voice.startAudioRecording();
      if (!ok && mounted) {
        setState(() {
          _turnRecordingCloud = false;
          _phase = _CallPhase.idle;
        });
      }
      return;
    }

    setState(() {
      _turnRecordingDevice = true;
      _phase = _CallPhase.listening;
      _errorText = null;
    });
    final ok = await _voice.startDeviceStt(language: s.languageCode);
    if (!ok && mounted) {
      setState(() {
        _turnRecordingDevice = false;
        _phase = _CallPhase.idle;
      });
    }
  }

  Future<void> _toggleMute() async {
    final nextMuted = !_muted;
    setState(() => _muted = nextMuted);
    if (_liveKitConnected && _room != null) {
      try {
        await _room?.localParticipant?.setMicrophoneEnabled(!nextMuted);
      } catch (_) {}
    } else if (_isTurnMode && nextMuted) {
      if (_isTurnRecording) {
        _turnRecordingDevice = false;
        _turnRecordingCloud = false;
        _turnRecordingLocal = false;
        await _voice.stopStt();
        if (mounted && _phase == _CallPhase.listening) {
          setState(() => _phase = _CallPhase.idle);
        }
      }
    }
  }

  Future<void> _toggleSpeaker() async {
    final nextSpeaker = !_speakerOn;
    setState(() => _speakerOn = nextSpeaker);
    await _setSpeakerPreference(nextSpeaker);
  }

  Future<void> _handleBargeIn() async {
    if (_phase != _CallPhase.speaking) return;
    if (_liveKitConnected) {
      await _sendLiveKitControl('interrupt');
      if (mounted) setState(() => _phase = _CallPhase.listening);
    } else {
      await _voice.stopSpeak();
      if (mounted) setState(() => _phase = _CallPhase.idle);
    }
  }

  Future<void> _hangUp() async {
    if (_hangingUp) return;
    _hangingUp = true;
    _elapsedTimer?.cancel();
    _pttMuteTimer?.cancel();
    if (_isTurnRecording || _turnTranscribing) {
      unawaited(_voice.stopStt());
    }
    unawaited(_voice.stopSpeak());
    await _cleanupLiveKit(sendHangup: true);
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  Color _ringColorForPhase() => switch (_phase) {
    _CallPhase.connecting => AppColors.teal,
    _CallPhase.idle => AppColors.teal,
    _CallPhase.listening => AppColors.emerald,
    _CallPhase.thinking => AppColors.cyan,
    _CallPhase.speaking => AppColors.violet,
    _CallPhase.error => AppColors.rose,
  };

  String _phaseLabel(AppStrings s) => switch (_phase) {
    _CallPhase.connecting => s.t('연결 중…', 'Connecting…'),
    _CallPhase.idle =>
      _muted
          ? s.t('음소거됨', 'Muted')
          : s.t('말할 준비 완료', 'Ready to speak'),
    _CallPhase.listening =>
      _muted
          ? s.t('음소거됨', 'Muted')
          : (!_isTurnMode && _pttMode)
          ? (_pttSpeaking
                ? s.t('말하는 중… 끝난 뒤 전송을 누르세요', 'Speaking… tap Send when done')
                : s.t('무전기 대기 · 눌러서 말씀하세요', 'PTT ready · tap to speak'))
          : s.t('듣는 중…', 'Listening…'),
    _CallPhase.thinking => s.t('생각 중…', 'Thinking…'),
    _CallPhase.speaking => s.t('말하는 중…', 'Speaking…'),
    _CallPhase.error => s.t('연결 오류', 'Connection error'),
  };

  String _formatElapsed(Duration d) {
    final mins = d.inMinutes.toString().padLeft(2, '0');
    final secs = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  String _monogram(String label) {
    final clean = label.trim();
    if (clean.isEmpty) return '?';
    final runes = clean.runes.toList();
    if (runes.length == 1) return String.fromCharCode(runes.first);
    if (runes.first >= 0xAC00 && runes.first <= 0xD7A3) {
      return String.fromCharCodes(runes.take(2));
    }
    return String.fromCharCode(runes.first).toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final ringColor = _ringColorForPhase();
    final avatarAccent = AppColors.avatarColorFor(widget.peer.id);
    final bargeInEnabled = _phase == _CallPhase.speaking;

    final bgGradient = isDark
        ? const [Color(0xFF0A0E15), Color(0xFF0E1726), Color(0xFF0A111C)]
        : const [Color(0xFFF3F7F6), Color(0xFFE6F2EF), Color(0xFFF1F5F9)];

    final transportLabel = _isTurnMode
        ? s.t('턴제 통화', 'Turn-based Call')
        : 'LiveKit WebRTC';
    final transportColor = _isTurnMode ? AppColors.cyan : AppColors.emerald;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_hangUp());
      },
      child: Scaffold(
        body: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: bgGradient,
            ),
          ),
          child: SafeArea(
            child: Column(
              children: [
                // Top transport & timer bar
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
                  child: Row(
                    children: [
                      Container(
                        key: const ValueKey('voice-call-transport-pill'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: transportColor.withValues(
                            alpha: isDark ? 0.16 : 0.12,
                          ),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: transportColor.withValues(alpha: 0.40),
                            width: 0.9,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: transportColor,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              transportLabel,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: isDark
                                    ? transportColor
                                    : Color.lerp(
                                        transportColor,
                                        Colors.black,
                                        0.32,
                                      ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Spacer(),
                      Container(
                        key: const ValueKey('voice-call-timer'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: (isDark ? AppColors.darkCard : Colors.white)
                              .withValues(alpha: isDark ? 0.72 : 0.85),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: isDark
                                ? AppColors.darkBorder
                                : AppColors.lightBorder,
                            width: 0.8,
                          ),
                        ),
                        child: Text(
                          _formatElapsed(_elapsed),
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: cs.onSurface.withValues(alpha: 0.85),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                // Main avatar, status, and live captions
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 8,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(height: 12),
                        // Pulsing ring + avatar
                        GestureDetector(
                          onTap: _isTurnMode
                              ? _toggleTurnSpeak
                              : (_liveKitConnected && _pttMode
                                    ? _toggleLiveKitPttSpeak
                                    : null),
                          child: AnimatedBuilder(
                            animation: _pulseCtrl,
                            builder: (context, child) {
                              final t = _pulseCtrl.value;
                              final isActivePulse =
                                  _phase == _CallPhase.listening ||
                                  _phase == _CallPhase.speaking ||
                                  _phase == _CallPhase.thinking ||
                                  _phase == _CallPhase.connecting;
                              final outerScale = isActivePulse
                                  ? 1.0 + (0.14 * t)
                                  : 1.02;
                              final midScale = isActivePulse
                                  ? 1.0 + (0.07 * t)
                                  : 1.0;
                              return SizedBox(
                                width: 152,
                                height: 152,
                                child: Stack(
                                  alignment: Alignment.center,
                                  children: [
                                    Transform.scale(
                                      scale: outerScale,
                                      child: Container(
                                        width: 132,
                                        height: 132,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: ringColor.withValues(
                                            alpha: isActivePulse
                                                ? (0.14 * (1.0 - t * 0.45))
                                                : 0.08,
                                          ),
                                          border: Border.all(
                                            color: ringColor.withValues(
                                              alpha: isActivePulse ? 0.35 : 0.2,
                                            ),
                                            width: 1.2,
                                          ),
                                        ),
                                      ),
                                    ),
                                    Transform.scale(
                                      scale: midScale,
                                      child: Container(
                                        width: 112,
                                        height: 112,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: ringColor.withValues(
                                            alpha: 0.18,
                                          ),
                                          border: Border.all(
                                            color: ringColor.withValues(
                                              alpha: 0.72,
                                            ),
                                            width: 2.2,
                                          ),
                                        ),
                                      ),
                                    ),
                                    child!,
                                  ],
                                ),
                              );
                            },
                            child: Container(
                              width: 92,
                              height: 92,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: [
                                    avatarAccent,
                                    Color.lerp(avatarAccent, Colors.black, 0.22)!,
                                  ],
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: ringColor.withValues(alpha: 0.35),
                                    blurRadius: 18,
                                    spreadRadius: 1,
                                  ),
                                ],
                              ),
                              alignment: Alignment.center,
                              child: Text(
                                _monogram(widget.peer.label),
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 28,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.5,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),
                        Text(
                          widget.peer.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.4,
                            color: cs.onSurface,
                          ),
                        ),
                        const SizedBox(height: 6),
                        if (_voiceLabel.isNotEmpty)
                          Container(
                            key: const ValueKey('voice-call-voice-badge'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: (isDark ? AppColors.darkCard : Colors.white)
                                  .withValues(alpha: isDark ? 0.8 : 0.9),
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: isDark
                                    ? AppColors.darkBorder
                                    : AppColors.lightBorder,
                                width: 0.8,
                              ),
                            ),
                            child: Text(
                              '🎙️ $_voiceLabel',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: cs.onSurface.withValues(alpha: 0.82),
                              ),
                            ),
                          ),
                        const SizedBox(height: 10),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                color: ringColor,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 7),
                            Text(
                              _phaseLabel(s),
                              key: const ValueKey('voice-call-phase-label'),
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                                color: isDark
                                    ? ringColor
                                    : Color.lerp(ringColor, Colors.black, 0.25),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        AnimatedBuilder(
                          animation: _pulseCtrl,
                          builder: (_, _) {
                            final isAudioActive = !_muted &&
                                (_phase == _CallPhase.listening ||
                                    _phase == _CallPhase.speaking);
                            final level = _muted
                                ? 0.0
                                : isAudioActive
                                ? (0.32 + 0.62 * _pulseCtrl.value)
                                : (_phase == _CallPhase.thinking
                                      ? (0.18 + 0.14 * _pulseCtrl.value)
                                      : 0.06);
                            return VoiceLevelMeter(
                              key: const ValueKey('voice-call-level-meter'),
                              level: level,
                              active:
                                  isAudioActive || _phase == _CallPhase.thinking,
                              muted: _muted,
                              activeColor: ringColor,
                              semanticLabel: s.t(
                                '마이크 음량 레벨',
                                'Microphone level',
                              ),
                            );
                          },
                        ),
                        if (!_isTurnMode && _liveKitConnected) ...[
                          const SizedBox(height: 12),
                          Container(
                            key: const ValueKey('voice-call-mode-toggle'),
                            padding: const EdgeInsets.all(3),
                            decoration: BoxDecoration(
                              color: (isDark ? AppColors.darkCard : Colors.white)
                                  .withValues(alpha: isDark ? 0.85 : 0.92),
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: isDark
                                    ? AppColors.darkBorder
                                    : AppColors.lightBorder,
                                width: 0.9,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _ModeSegmentButton(
                                  key: const ValueKey('voice-call-mode-auto'),
                                  label: s.t('🎙️ 자동 감지', '🎙️ Auto'),
                                  selected: !_pttMode,
                                  isDark: isDark,
                                  onTap: () => _setPttMode(false),
                                ),
                                const SizedBox(width: 2),
                                _ModeSegmentButton(
                                  key: const ValueKey('voice-call-mode-ptt'),
                                  label: s.t('📻 무전기', '📻 Push-to-Talk'),
                                  selected: _pttMode,
                                  isDark: isDark,
                                  onTap: () => _setPttMode(true),
                                ),
                              ],
                            ),
                          ),
                          if (_pttMode) ...[
                            const SizedBox(height: 12),
                            Wrap(
                              key: const ValueKey('voice-call-ptt-bar'),
                              spacing: 8,
                              runSpacing: 8,
                              alignment: WrapAlignment.center,
                              children: [
                                FilledButton.icon(
                                  key: const ValueKey('voice-call-ptt-btn'),
                                  style: FilledButton.styleFrom(
                                    backgroundColor: _pttSpeaking
                                        ? AppColors.rose
                                        : (isDark
                                              ? AppColors.actionTealDark
                                              : AppColors.lightTeal),
                                    foregroundColor: Colors.white,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 20,
                                      vertical: 11,
                                    ),
                                    shape: const StadiumBorder(),
                                  ),
                                  onPressed: _toggleLiveKitPttSpeak,
                                  icon: Icon(
                                    _pttSpeaking
                                        ? Icons.stop_rounded
                                        : Icons.mic_rounded,
                                    size: 18,
                                  ),
                                  label: Text(
                                    _pttSpeaking
                                        ? s.t('말 끝 · 전송', 'Done · Send')
                                        : s.t('눌러서 말하기', 'Tap to Speak'),
                                  ),
                                ),
                                if (_pttSpeaking)
                                  OutlinedButton.icon(
                                    key: const ValueKey(
                                      'voice-call-ptt-cancel-btn',
                                    ),
                                    style: OutlinedButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 14,
                                        vertical: 11,
                                      ),
                                      shape: const StadiumBorder(),
                                    ),
                                    onPressed: _cancelLiveKitPttSpeak,
                                    icon: const Icon(
                                      Icons.close_rounded,
                                      size: 16,
                                    ),
                                    label: Text(s.t('취소', 'Cancel')),
                                  ),
                              ],
                            ),
                          ],
                        ],

                        // Turn-based talk toggle pill
                        if (_isTurnMode) ...[
                          const SizedBox(height: 14),
                          FilledButton.icon(
                            key: const ValueKey('voice-call-turn-speak-btn'),
                            style: FilledButton.styleFrom(
                              backgroundColor: _isTurnRecording
                                  ? AppColors.rose
                                  : (isDark
                                        ? AppColors.actionTealDark
                                        : AppColors.lightTeal),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 10,
                              ),
                              shape: const StadiumBorder(),
                            ),
                            onPressed: (_muted || _turnTranscribing)
                                ? null
                                : _toggleTurnSpeak,
                            icon: Icon(
                              _isTurnRecording
                                  ? Icons.stop_rounded
                                  : Icons.mic_rounded,
                              size: 18,
                            ),
                            label: Text(
                              _turnTranscribing
                                  ? s.t('변환 중…', 'Transcribing…')
                                  : _isTurnRecording
                                  ? s.t('말하기 완료', 'Finish Speaking')
                                  : s.t('눌러서 말하기', 'Tap to Speak'),
                            ),
                          ),
                        ],

                        if (_noticeText.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Text(
                            _noticeText,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.onSurface.withValues(alpha: 0.62),
                            ),
                          ),
                        ],

                        if (_errorText != null && _errorText!.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Semantics(
                            liveRegion: true,
                            child: Container(
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: AppColors.rose.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: AppColors.rose.withValues(alpha: 0.42),
                                ),
                              ),
                              child: Text(
                                _errorText!,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: isDark
                                      ? AppColors.rose
                                      : AppColors.roseLightText,
                                ),
                              ),
                            ),
                          ),
                        ],

                        const SizedBox(height: 18),

                        // Live caption panel
                        Container(
                          key: const ValueKey('voice-call-caption-panel'),
                          width: double.infinity,
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: (isDark ? AppColors.darkCard : Colors.white)
                                .withValues(alpha: isDark ? 0.84 : 0.92),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: isDark
                                  ? AppColors.darkBorder
                                  : AppColors.lightBorder,
                              width: 0.9,
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (_userCaption.isEmpty && _botCaption.isEmpty && _systemCaption.isEmpty)
                                Center(
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 10,
                                    ),
                                    child: Text(
                                      s.t(
                                        '말씀하시면 실시간 자막이 여기에 표시됩니다.',
                                        'Live captions will appear here as you speak.',
                                      ),
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        color: cs.onSurface.withValues(
                                          alpha: 0.54,
                                        ),
                                      ),
                                    ),
                                  ),
                                )
                              else ...[
                                if (_userCaption.isNotEmpty) ...[
                                  Text(
                                    s.t('나', 'You'),
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: isDark
                                          ? AppColors.teal
                                          : AppColors.lightTeal,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    _userCaption,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      height: 1.4,
                                      fontStyle: _userCaptionInterim
                                          ? FontStyle.italic
                                          : FontStyle.normal,
                                      color: cs.onSurface.withValues(
                                        alpha: _userCaptionInterim ? 0.72 : 0.94,
                                      ),
                                    ),
                                  ),
                                ],
                                if (_systemCaption.isNotEmpty) ...[
                                  if (_userCaption.isNotEmpty)
                                    const Padding(
                                      padding: EdgeInsets.symmetric(vertical: 10),
                                      child: Divider(height: 1),
                                    ),
                                  Text(
                                    s.t('통화 안내', 'Call updates'),
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: cs.onSurface.withValues(alpha: 0.58),
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    _systemCaption,
                                    key: const ValueKey('voice-call-system-caption'),
                                    style: TextStyle(
                                      fontSize: 13,
                                      height: 1.4,
                                      color: cs.onSurface.withValues(alpha: 0.86),
                                    ),
                                  ),
                                ],
                                if (_botCaption.isNotEmpty) ...[
                                  if (_userCaption.isNotEmpty || _systemCaption.isNotEmpty)
                                    const Padding(
                                      padding: EdgeInsets.symmetric(vertical: 10),
                                      child: Divider(height: 1),
                                    ),
                                  Text(
                                    widget.peer.label,
                                    style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: AppColors.violet,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    _botCaption,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      height: 1.42,
                                      color: cs.onSurface.withValues(
                                        alpha: 0.94,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ],
                          ),
                        ),
                        if (_recentTranscripts.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          Container(
                            key: const ValueKey('voice-call-recent-card'),
                            width: double.infinity,
                            decoration: BoxDecoration(
                              color: (isDark ? AppColors.darkCard : Colors.white)
                                  .withValues(alpha: isDark ? 0.80 : 0.92),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: isDark
                                    ? AppColors.darkBorder
                                    : AppColors.lightBorder,
                                width: 0.9,
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Semantics(
                                  button: true,
                                  expanded: _recentTranscriptsOpen,
                                  label: s.t(
                                    '최근 음성 기록 ${_recentTranscripts.length}건',
                                    'Recent voice transcripts, ${_recentTranscripts.length}',
                                  ),
                                  child: InkWell(
                                    key: const ValueKey(
                                      'voice-call-recent-toggle',
                                    ),
                                    borderRadius: BorderRadius.circular(14),
                                    onTap: () => setState(
                                      () => _recentTranscriptsOpen =
                                          !_recentTranscriptsOpen,
                                    ),
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        minHeight: 48,
                                      ),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 8,
                                        ),
                                        child: Row(
                                          children: [
                                            Icon(
                                              Icons.history_rounded,
                                              size: 17,
                                              color: isDark
                                                  ? AppColors.teal
                                                  : AppColors.chatUnreadLight,
                                            ),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              child: Text(
                                                s.t(
                                                  '최근 음성 기록 (${_recentTranscripts.length})',
                                                  'Recent Transcripts (${_recentTranscripts.length})',
                                                ),
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  fontWeight: FontWeight.w700,
                                                  fontFeatures: const [
                                                    FontFeature.tabularFigures(),
                                                  ],
                                                  color: cs.onSurface,
                                                ),
                                              ),
                                            ),
                                            Icon(
                                              _recentTranscriptsOpen
                                                  ? Icons.expand_less_rounded
                                                  : Icons.expand_more_rounded,
                                              size: 20,
                                              color: cs.onSurface.withValues(
                                                alpha: 0.72,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                if (_recentTranscriptsOpen) ...[
                                  const Divider(height: 1),
                                  for (var i = 0; i < _recentTranscripts.length; i++)
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        12,
                                        4,
                                        4,
                                        4,
                                      ),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              _recentTranscripts[i],
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                color: cs.onSurface.withValues(
                                                  alpha: 0.88,
                                                ),
                                              ),
                                            ),
                                          ),
                                          IconButton(
                                            key: ValueKey(
                                              'voice-call-recent-copy-$i',
                                            ),
                                            tooltip: s.t('복사', 'Copy'),
                                            style: IconButton.styleFrom(
                                              minimumSize: const Size(48, 48),
                                              visualDensity:
                                                  VisualDensity.standard,
                                              tapTargetSize:
                                                  MaterialTapTargetSize.padded,
                                            ),
                                            icon: const Icon(
                                              Icons.copy_rounded,
                                              size: 17,
                                            ),
                                            onPressed: () {
                                              Clipboard.setData(
                                                ClipboardData(
                                                  text: _recentTranscripts[i],
                                                ),
                                              );
                                              ScaffoldMessenger.of(context)
                                                ..hideCurrentSnackBar()
                                                ..showSnackBar(
                                                  SnackBar(
                                                    duration: const Duration(
                                                      seconds: 2,
                                                    ),
                                                    content: Text(
                                                      s.t(
                                                        '음성 기록을 복사했습니다.',
                                                        'Transcript copied.',
                                                      ),
                                                    ),
                                                  ),
                                                );
                                            },
                                          ),
                                        ],
                                      ),
                                    ),
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      12,
                                      0,
                                      12,
                                      8,
                                    ),
                                    child: Align(
                                      alignment: Alignment.centerRight,
                                      child: TextButton.icon(
                                        key: const ValueKey(
                                          'voice-call-recent-clear-btn',
                                        ),
                                        style: TextButton.styleFrom(
                                          minimumSize: const Size(48, 48),
                                          visualDensity: VisualDensity.standard,
                                          tapTargetSize:
                                              MaterialTapTargetSize.padded,
                                        ),
                                        onPressed: () =>
                                            _clearRecentTranscripts(s),
                                        icon: const Icon(
                                          Icons.delete_sweep_outlined,
                                          size: 17,
                                        ),
                                        label: Text(s.t('전체 지우기', 'Clear')),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),

                // Bottom action bar
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 18),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _CallActionButton(
                        key: const ValueKey('voice-call-mute-btn'),
                        icon: _muted
                            ? Icons.mic_off_rounded
                            : Icons.mic_rounded,
                        label: _muted
                            ? s.t('음소거 해제', 'Unmute')
                            : s.t('음소거', 'Mute'),
                        active: _muted,
                        activeColor: AppColors.amber,
                        onTap: _toggleMute,
                      ),
                      _CallActionButton(
                        key: const ValueKey('voice-call-speaker-btn'),
                        icon: _speakerOn
                            ? Icons.volume_up_rounded
                            : Icons.hearing_rounded,
                        label: s.t('스피커폰', 'Speaker'),
                        active: _speakerOn,
                        activeColor: isDark
                            ? AppColors.teal
                            : AppColors.lightTeal,
                        onTap: _toggleSpeaker,
                      ),
                      _CallActionButton(
                        key: const ValueKey('voice-call-bargein-btn'),
                        icon: Icons.front_hand_rounded,
                        label: s.t('말 끊기', 'Interrupt'),
                        active: bargeInEnabled,
                        activeColor: AppColors.violet,
                        enabled: bargeInEnabled,
                        onTap: bargeInEnabled ? _handleBargeIn : null,
                      ),
                      _CallActionButton(
                        key: const ValueKey('voice-call-hangup-btn'),
                        icon: Icons.call_end_rounded,
                        label: s.t('통화 종료', 'Hang Up'),
                        isDestructive: true,
                        onTap: _hangUp,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CallActionButton extends StatelessWidget {
  const _CallActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
    this.activeColor = AppColors.teal,
    this.enabled = true,
    this.isDestructive = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool active;
  final Color activeColor;
  final bool enabled;
  final bool isDestructive;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;

    final Color bg;
    final Color fg;
    final Color border;
    if (isDestructive) {
      bg = const Color(0xFFE11D48);
      fg = Colors.white;
      border = const Color(0xFFFB7185);
    } else if (!enabled) {
      bg = (isDark ? AppColors.darkCard : Colors.white).withValues(alpha: 0.45);
      fg = cs.onSurface.withValues(alpha: 0.30);
      border = (isDark ? AppColors.darkBorder : AppColors.lightBorder)
          .withValues(alpha: 0.45);
    } else if (active) {
      bg = activeColor.withValues(alpha: isDark ? 0.24 : 0.16);
      fg = isDark
          ? activeColor
          : Color.lerp(activeColor, Colors.black, 0.24)!;
      border = activeColor.withValues(alpha: 0.55);
    } else {
      bg = (isDark ? AppColors.darkCard : Colors.white).withValues(
        alpha: isDark ? 0.90 : 0.96,
      );
      fg = cs.onSurface.withValues(alpha: 0.84);
      border = isDark ? AppColors.darkBorder : AppColors.lightBorder;
    }

    return Expanded(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: enabled ? onTap : null,
              customBorder: const CircleBorder(),
              child: Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: bg,
                  shape: BoxShape.circle,
                  border: Border.all(color: border, width: 1.1),
                ),
                alignment: Alignment.center,
                child: Icon(icon, size: 24, color: fg),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: enabled
                  ? cs.onSurface.withValues(alpha: 0.80)
                  : cs.onSurface.withValues(alpha: 0.36),
            ),
          ),
        ],
      ),
    );
  }
}

class _ModeSegmentButton extends StatelessWidget {
  const _ModeSegmentButton({
    super.key,
    required this.label,
    required this.selected,
    required this.isDark,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool isDark;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final accent = isDark ? AppColors.teal : AppColors.lightTeal;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: selected
                ? accent.withValues(alpha: isDark ? 0.22 : 0.14)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(999),
            border: selected
                ? Border.all(color: accent.withValues(alpha: 0.52), width: 0.9)
                : null,
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: selected
                  ? (isDark ? accent : Color.lerp(accent, Colors.black, 0.22))
                  : cs.onSurface.withValues(alpha: 0.62),
            ),
          ),
        ),
      ),
    );
  }
}
