import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../screens/voice_call_screen.dart';
import '../services/voice_service.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import 'bot_voice_picker_sheet.dart';

/// Opens a modal bottom sheet allowing the user to configure and test on-device
/// local STT (Cohere Transcribe 2.0 Nano), cloud STT (Deepgram Nova-3, Groq
/// Whisper, OpenAI Whisper, or legacy LiveKit), and custom Cloud TTS.
Future<void> showVoiceSettingsSheet(
  BuildContext context,
  HubController controller,
) async {
  await controller.refreshVoiceConfig();
  unawaited(controller.refreshLocalSttStatus(preserveOnUnavailable: true));
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => _VoiceSettingsSheetBody(
      controller: controller,
      hostMessenger: ScaffoldMessenger.maybeOf(context),
    ),
  );
}

class _VoiceSettingsSheetBody extends StatefulWidget {
  const _VoiceSettingsSheetBody({
    required this.controller,
    required this.hostMessenger,
  });

  final HubController controller;
  final ScaffoldMessengerState? hostMessenger;

  @override
  State<_VoiceSettingsSheetBody> createState() =>
      _VoiceSettingsSheetBodyState();
}

class _VoiceSettingsSheetBodyState extends State<_VoiceSettingsSheetBody> {
  late String _provider;
  late final TextEditingController _directKeyCtrl;
  late final TextEditingController _directModelCtrl;
  late final TextEditingController _urlCtrl;
  late final TextEditingController _keyCtrl;
  late final TextEditingController _secretCtrl;
  late final TextEditingController _modelCtrl;
  late String _language;
  late String _quickVoiceLang;
  late String _enginePref;
  List<String> _recentTranscripts = const <String>[];

  late String _ttsProvider;
  late final TextEditingController _ttsKeyCtrl;
  late final TextEditingController _ttsVoiceCtrl;
  late final TextEditingController _ttsModelCtrl;

  bool _saving = false;
  bool _testing = false;
  bool _testingTts = false;
  bool _testingLiveKit = false;
  bool _localActionBusy = false;
  bool _showLocalDownloadHint = false;
  String? _errorMsg;
  VoiceTestResult? _testResult;
  VoiceTestResult? _ttsTestResult;
  VoiceTestResult? _lkTestResult;

  static String _defaultDirectModel(String provider) {
    switch (provider) {
      case 'elevenlabs':
        return 'scribe_v2';
      case 'groq':
        return 'whisper-large-v3-turbo';
      case 'openai':
        return 'gpt-4o-mini-transcribe';
      default:
        return 'nova-3';
    }
  }

  static String _defaultTtsModel(String provider) {
    switch (provider) {
      case 'elevenlabs':
        return 'eleven_multilingual_v2';
      case 'google':
        return 'ko-KR-Neural2-A';
      case 'deepgram':
        return 'aura-2-thalia-en';
      default:
        return 'gpt-4o-mini-tts';
    }
  }

  static String _defaultTtsVoice(String provider) {
    switch (provider) {
      case 'elevenlabs':
        return '21m00Tcm4TlvDq8ikWAM';
      case 'google':
        return 'ko-KR-Neural2-A';
      case 'deepgram':
        return 'aura-2-thalia-en';
      default:
        return 'coral';
    }
  }

  @override
  void initState() {
    super.initState();
    final cfg = widget.controller.voiceConfig;
    const validProviders = [
      'deepgram',
      'elevenlabs',
      'groq',
      'openai',
      'livekit',
    ];
    if (validProviders.contains(cfg.provider)) {
      _provider = cfg.provider;
    } else if (validProviders.contains(cfg.directProvider)) {
      _provider = cfg.directProvider;
    } else {
      _provider = 'deepgram';
    }
    _directKeyCtrl = TextEditingController();
    _directModelCtrl = TextEditingController(
      text: cfg.directModel.isNotEmpty
          ? cfg.directModel
          : _defaultDirectModel(_provider),
    );
    _urlCtrl = TextEditingController(text: cfg.url);
    _keyCtrl = TextEditingController();
    _secretCtrl = TextEditingController();
    _modelCtrl = TextEditingController(
      text: cfg.model.isNotEmpty ? cfg.model : 'deepgram/nova-3',
    );
    _language = const ['ko', 'multi', 'en'].contains(cfg.language)
        ? cfg.language
        : 'ko';
    _quickVoiceLang = normalizeQuickVoiceLang(_language);
    _enginePref = switch (widget.controller.voiceEnginePref) {
      'device' => 'device',
      'local' => 'local',
      _ => 'auto',
    };
    widget.controller.addListener(_onControllerChanged);
    unawaited(_loadVoiceSheetPrefs());

    const validTts = ['device', 'openai', 'elevenlabs', 'google', 'deepgram'];
    _ttsProvider = validTts.contains(cfg.ttsProvider)
        ? cfg.ttsProvider
        : 'device';
    _ttsKeyCtrl = TextEditingController();
    _ttsVoiceCtrl = TextEditingController(
      text: cfg.ttsVoice.isNotEmpty
          ? cfg.ttsVoice
          : (_ttsProvider != 'device' ? _defaultTtsVoice(_ttsProvider) : ''),
    );
    _ttsModelCtrl = TextEditingController(
      text: cfg.ttsModel.isNotEmpty
          ? cfg.ttsModel
          : (_ttsProvider != 'device' ? _defaultTtsModel(_ttsProvider) : ''),
    );
  }

  void _onControllerChanged() {
    if (!mounted) return;
    setState(() {
      if (widget.controller.voiceEnginePref == 'local' &&
          widget.controller.isLocalSttReady) {
        _enginePref = 'local';
        _showLocalDownloadHint = false;
      }
      if (widget.controller.localSttStatus.isBusy) {
        _showLocalDownloadHint = false;
      }
    });
  }

  Future<void> _loadVoiceSheetPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedLang = prefs.getString(kVoiceLangPrefKey);
      final transcripts = await loadRecentVoiceTranscripts();
      if (!mounted) return;
      setState(() {
        if (savedLang != null && savedLang.trim().isNotEmpty) {
          final norm = normalizeQuickVoiceLang(savedLang);
          _quickVoiceLang = norm;
          _language = norm == 'auto' ? 'multi' : norm;
        }
        _recentTranscripts = transcripts;
      });
    } catch (_) {}
  }

  Future<void> _selectQuickVoiceLang(String lang) async {
    final norm = normalizeQuickVoiceLang(lang);
    setState(() {
      _quickVoiceLang = norm;
      _language = norm == 'auto' ? 'multi' : norm;
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(kVoiceLangPrefKey, norm);
    } catch (_) {}
  }

  Future<void> _copyTranscript(AppStrings s, String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context) ?? widget.hostMessenger;
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(s.t('음성 기록을 복사했습니다.', 'Copied voice transcript.')),
        ),
      );
  }

  Future<void> _clearTranscripts(AppStrings s) async {
    await clearRecentVoiceTranscripts();
    if (!mounted) return;
    setState(() => _recentTranscripts = const <String>[]);
    final messenger = ScaffoldMessenger.maybeOf(context) ?? widget.hostMessenger;
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(
            s.t('최근 음성 기록을 모두 지웠습니다.', 'Cleared recent voice transcripts.'),
          ),
        ),
      );
  }

  Widget _buildQuickLanguageSection(AppStrings s, bool isDark) {
    final accent = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    const options = <({String id, String label, String koSemantics, String enSemantics})>[
      (
        id: 'auto',
        label: 'Auto',
        koSemantics: '음성 인식 언어: 자동 감지',
        enSemantics: 'Voice language: Auto',
      ),
      (
        id: 'ko',
        label: '한국어',
        koSemantics: '음성 인식 언어: 한국어',
        enSemantics: 'Voice language: Korean',
      ),
      (
        id: 'en',
        label: 'English',
        koSemantics: '음성 인식 언어: 영어',
        enSemantics: 'Voice language: English',
      ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          s.t('🌐 빠른 언어 전환', '🌐 Quick Language Switch'),
          style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 6),
        Wrap(
          key: const ValueKey('voice-lang-quick-switch'),
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final opt in options)
              Semantics(
                selected: _quickVoiceLang == opt.id,
                label: s.t(opt.koSemantics, opt.enSemantics),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  child: ChoiceChip(
                    key: ValueKey('voice-lang-chip-${opt.id}'),
                    visualDensity: VisualDensity.standard,
                    materialTapTargetSize: MaterialTapTargetSize.padded,
                    showCheckmark: false,
                    shape: const StadiumBorder(),
                    label: Text(
                      opt.label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: _quickVoiceLang == opt.id ? accent : null,
                      ),
                    ),
                    selected: _quickVoiceLang == opt.id,
                    onSelected: (_) => unawaited(_selectQuickVoiceLang(opt.id)),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildRecentTranscriptsSection(AppStrings s, bool isDark) {
    final cardBg = isDark ? AppColors.darkCard : const Color(0xFFF8FAFC);
    final cardBorder = isDark ? AppColors.darkBorder : AppColors.lightBorder;
    final muted = isDark ? AppColors.darkSoft : AppColors.slateLightText;
    final accent = isDark ? AppColors.teal : AppColors.chatUnreadLight;

    return Container(
      key: const ValueKey('voice-recent-transcripts-card'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      s.t('📝 최근 음성 기록', '📝 Recent Transcripts'),
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: isDark ? 0.16 : 0.12),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '${_recentTranscripts.length}/$kMaxRecentVoiceTranscripts',
                        key: const ValueKey('voice-recent-transcripts-count'),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: accent,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (_recentTranscripts.isNotEmpty)
                Semantics(
                  button: true,
                  label: s.t('최근 음성 기록 지우기', 'Clear recent voice transcripts'),
                  child: TextButton.icon(
                    key: const ValueKey('voice-transcripts-clear-btn'),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: () => _clearTranscripts(s),
                    icon: const Icon(Icons.delete_sweep_outlined, size: 17),
                    label: Text(s.t('지우기', 'Clear')),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          if (_recentTranscripts.isEmpty)
            Text(
              s.t(
                '최근 인식된 음성 기록이 없습니다.',
                'No recent voice transcripts yet.',
              ),
              style: TextStyle(fontSize: 12, color: muted),
            )
          else
            Column(
              children: [
                for (var i = 0; i < _recentTranscripts.length; i++) ...[
                  if (i > 0) const Divider(height: 1),
                  Row(
                    children: [
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Text(
                            _recentTranscripts[i],
                            key: ValueKey('voice-transcript-text-$i'),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12.5, height: 1.35),
                          ),
                        ),
                      ),
                      Semantics(
                        button: true,
                        label: s.t('음성 기록 복사', 'Copy transcript'),
                        child: IconButton(
                          key: ValueKey('voice-transcript-copy-$i'),
                          tooltip: s.t('복사', 'Copy'),
                          style: IconButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          icon: Icon(
                            Icons.copy_rounded,
                            size: 17,
                            color: accent,
                          ),
                          onPressed: () =>
                              _copyTranscript(s, _recentTranscripts[i]),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _directKeyCtrl.dispose();
    _directModelCtrl.dispose();
    _urlCtrl.dispose();
    _keyCtrl.dispose();
    _secretCtrl.dispose();
    _modelCtrl.dispose();
    _ttsKeyCtrl.dispose();
    _ttsVoiceCtrl.dispose();
    _ttsModelCtrl.dispose();
    super.dispose();
  }

  Future<void> _runSttTest() async {
    setState(() {
      _testing = true;
      _errorMsg = null;
      _testResult = null;
    });
    try {
      final res = _provider == 'livekit'
          ? await widget.controller.testVoiceConfig(
              provider: 'livekit',
              url: _urlCtrl.text,
              apiKey: _keyCtrl.text,
              apiSecret: _secretCtrl.text,
              model: _modelCtrl.text,
              language: _language,
            )
          : await widget.controller.testVoiceConfig(
              provider: _provider,
              directApiKey: _directKeyCtrl.text,
              directModel: _directModelCtrl.text,
              language: _language,
            );
      if (!mounted) return;
      setState(() {
        _testResult = res;
        _testing = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMsg = e.toString();
        _testing = false;
      });
    }
  }

  Future<void> _runTtsTest() async {
    setState(() {
      _testingTts = true;
      _errorMsg = null;
      _ttsTestResult = null;
    });
    try {
      final res = await widget.controller.testTtsConfig(
        ttsProvider: _ttsProvider,
        ttsApiKey: _ttsKeyCtrl.text,
        ttsModel: _ttsModelCtrl.text,
        ttsVoice: _ttsVoiceCtrl.text,
        sttProvider: _provider,
        directApiKey: _directKeyCtrl.text,
      );
      if (!mounted) return;
      setState(() {
        _ttsTestResult = res;
        _testingTts = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMsg = e.toString();
        _testingTts = false;
      });
    }
  }

  Future<void> _runLiveKitTest() async {
    setState(() {
      _testingLiveKit = true;
      _errorMsg = null;
      _lkTestResult = null;
    });
    try {
      final res = await widget.controller.testVoiceConfig(
        provider: 'livekit',
        url: _urlCtrl.text,
        apiKey: _keyCtrl.text,
        apiSecret: _secretCtrl.text,
        model: _modelCtrl.text,
        language: _language,
      );
      if (!mounted) return;
      setState(() {
        _lkTestResult = res;
        _testingLiveKit = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMsg = e.toString();
        _testingLiveKit = false;
      });
    }
  }

  Widget _statusChip(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.35), width: 0.8),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }

  Widget _sectionHeader(String title, {String? badge, Color? badgeColor}) {
    return Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.1,
            ),
          ),
        ),
        if (badge != null && badgeColor != null) _statusChip(badge, badgeColor),
      ],
    );
  }

  static String _formatMb(int bytes) {
    final mb = bytes / (1024 * 1024);
    if (mb >= 100) return '${mb.toStringAsFixed(0)} MB';
    return '${mb.toStringAsFixed(1)} MB';
  }

  Future<void> _startLocalModelDownload() async {
    setState(() {
      _localActionBusy = true;
      _showLocalDownloadHint = false;
    });
    try {
      await widget.controller.downloadLocalSttModel();
    } finally {
      if (mounted) setState(() => _localActionBusy = false);
    }
  }

  Future<void> _cancelLocalModelDownload() async {
    setState(() => _localActionBusy = true);
    try {
      await widget.controller.cancelLocalSttDownload();
    } finally {
      if (mounted) setState(() => _localActionBusy = false);
    }
  }

  Future<void> _enableLocalDefault(AppStrings s) async {
    setState(() => _localActionBusy = true);
    try {
      final ok = await widget.controller.enableLocalSttAsDefault();
      if (!mounted) return;
      if (ok) {
        setState(() {
          _enginePref = 'local';
          _showLocalDownloadHint = false;
        });
        widget.hostMessenger?.showSnackBar(
          SnackBar(
            content: Text(
              s.t(
                '로컬 AI (Cohere Transcribe 2.0 Nano)를 기본 음성 입력 엔진으로 설정했습니다.',
                'Local AI (Cohere Transcribe 2.0 Nano) set as default STT engine.',
              ),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _localActionBusy = false);
    }
  }

  Future<void> _confirmDeleteLocalModel(
    BuildContext context,
    AppStrings s,
    LocalSttModelStatus status,
  ) async {
    final sizeLabel = status.diskBytes > 0
        ? _formatMb(status.diskBytes)
        : '284 MB';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text(
          s.t('로컬 STT 모델 삭제', 'Delete Local STT Model'),
        ),
        content: Text(
          s.t(
            '기기에 저장된 Cohere Transcribe 2.0 Nano 모델($sizeLabel)을 삭제하시겠습니까? 오프라인 음성 인식을 다시 쓰려면 재다운로드가 필요합니다.',
            'Delete the on-device Cohere Transcribe 2.0 Nano model ($sizeLabel)? You will need to download it again to use offline STT.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: Text(s.t('취소', 'Cancel')),
          ),
          FilledButton(
            key: const Key('local-stt-delete-confirm-btn'),
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFBE123C),
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: Text(s.t('삭제', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _localActionBusy = true);
    try {
      await widget.controller.deleteLocalSttModel();
      if (!mounted) return;
      if (_enginePref == 'local' && !widget.controller.isLocalSttReady) {
        setState(() => _enginePref = 'auto');
      }
    } finally {
      if (mounted) setState(() => _localActionBusy = false);
    }
  }

  Widget _buildLocalCohereSttCard({
    required BuildContext context,
    required AppStrings s,
    required LocalSttModelStatus status,
    required bool isDark,
    required bool disabled,
  }) {
    final cardBg = isDark ? AppColors.darkCard : const Color(0xFFF8FAFC);
    final cardBorder = isDark ? AppColors.darkBorder : AppColors.lightBorder;
    final titleColor = isDark ? AppColors.darkText : AppColors.lightText;
    final subtitleColor = isDark ? AppColors.darkSoft : const Color(0xFF475569);
    final accentColor = isDark ? AppColors.teal : AppColors.lightTeal;

    final readyBg = isDark ? AppColors.livePillBg : const Color(0xFFDCFCE7);
    final readyBorder = isDark
        ? AppColors.primaryBorder
        : const Color(0xFF15803D).withValues(alpha: 0.35);
    final readyFg = isDark ? const Color(0xFF6EE7B7) : const Color(0xFF065F46);

    final activeBg = isDark ? AppColors.primaryBg : const Color(0xFFD8F3EE);
    final activeBorder = isDark
        ? AppColors.primaryBorder
        : AppColors.lightTeal.withValues(alpha: 0.45);
    final activeFg = isDark ? AppColors.primaryText : const Color(0xFF0A4F48);

    final errorBg = isDark ? const Color(0xFF2C131B) : const Color(0xFFFFF1F2);
    final errorBorder = isDark
        ? const Color(0xFF9F1239)
        : const Color(0xFFFDA4AF);
    final errorFg = isDark ? const Color(0xFFFDA4AF) : const Color(0xFF9F1239);

    final deleteFg = isDark ? const Color(0xFFFDA4AF) : const Color(0xFFBE123C);
    final deleteBorder = isDark
        ? const Color(0xFF9F1239)
        : const Color(0xFFFDA4AF);
    final primaryBtnStyle = FilledButton.styleFrom(
      backgroundColor: isDark ? AppColors.teal : AppColors.chatUnreadLight,
      foregroundColor: isDark ? AppColors.darkBg : Colors.white,
      iconColor: isDark ? AppColors.darkBg : Colors.white,
    );

    final bool isBusyState = status.isBusy;
    final bool isErrorState =
        !isBusyState &&
        !status.installed &&
        (status.phase == 'error' || status.error != null);

    final int pct = (status.progress.clamp(0.0, 1.0) * 100).round();
    final String progressDetail;
    if (status.phase == 'unpacking') {
      progressDetail = s.t(
        '압축 해제 · 무결성 검증 중...',
        'Unpacking · verifying integrity…',
      );
    } else if (status.bytesTotal > 0) {
      progressDetail =
          '${_formatMb(status.bytesDownloaded)} / ${_formatMb(status.bytesTotal)}';
    } else if (status.bytesDownloaded > 0) {
      progressDetail = _formatMb(status.bytesDownloaded);
    } else {
      progressDetail = s.t('모델 다운로드 중…', 'Downloading model…');
    }

    final String diskLabel = status.diskBytes > 0
        ? _formatMb(status.diskBytes)
        : '~284 MB';

    return Container(
      key: const Key('local-cohere-stt-card'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ExcludeSemantics(
                child: Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.memory_rounded,
                    size: 18,
                    color: accentColor,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  s.t(
                    '온디바이스 로컬 STT (Cohere Transcribe 2.0 Nano)',
                    'On-Device Local STT (Cohere Transcribe 2.0 Nano)',
                  ),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    height: 1.3,
                    color: titleColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            s.t(
              '휴대폰 내 오프라인 음성인식 · 한국어 포함 14개국 · 1회 다운로드(약 284 MB)',
              'Offline on-device speech recognition · 14 languages incl. Korean · one-time download (~284 MB)',
            ),
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: subtitleColor,
            ),
          ),
          const SizedBox(height: 10),
          if (isBusyState) ...[
            Semantics(
              label: s.t('로컬 STT 모델 다운로드 진행률', 'Local STT model download progress'),
              value: '$pct%',
              child: ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: status.progress.clamp(0.0, 1.0),
                  minHeight: 7,
                  color: accentColor,
                  backgroundColor: isDark
                      ? AppColors.darkBorder
                      : const Color(0xFFE2E8F0),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    progressDetail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: subtitleColor,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '$pct%',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: titleColor,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                key: const Key('local-stt-cancel-btn'),
                onPressed: disabled ? null : _cancelLocalModelDownload,
                icon: const Icon(Icons.close_rounded, size: 16),
                label: Text(s.t('다운로드 취소', 'Cancel')),
              ),
            ),
          ] else if (status.installed) ...[
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: readyBg,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: readyBorder),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ExcludeSemantics(
                        child: Icon(
                          Icons.check_circle_rounded,
                          size: 13,
                          color: readyFg,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          s.t(
                            '설치 완료 · 오프라인 준비됨',
                            'Installed · Ready offline',
                          ),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: readyFg,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Text(
                  diskLabel,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: subtitleColor,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (_enginePref == 'local')
                  Container(
                    key: const Key('local-stt-active-indicator'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: activeBg,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: activeBorder),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ExcludeSemantics(
                          child: Icon(
                            Icons.verified_rounded,
                            size: 15,
                            color: activeFg,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          s.t('로컬 기본 엔진 사용 중', 'Active Default Engine'),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: activeFg,
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  FilledButton.icon(
                    key: const Key('local-stt-use-default-btn'),
                    style: primaryBtnStyle,
                    onPressed: disabled ? null : () => _enableLocalDefault(s),
                    icon: const Icon(Icons.bolt_rounded, size: 16),
                    label: Text(
                      s.t('로컬 기본 엔진으로 사용', 'Use as Default Engine'),
                    ),
                  ),
                OutlinedButton.icon(
                  key: const Key('local-stt-delete-btn'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: deleteFg,
                    side: BorderSide(color: deleteBorder),
                  ),
                  onPressed: disabled
                      ? null
                      : () => _confirmDeleteLocalModel(context, s, status),
                  icon: const Icon(Icons.delete_outline_rounded, size: 16),
                  label: Text(s.t('삭제', 'Delete')),
                ),
              ],
            ),
          ] else if (isErrorState) ...[
            Semantics(
              liveRegion: true,
              child: Container(
                key: const Key('local-stt-error-banner'),
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: errorBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: errorBorder),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ExcludeSemantics(
                      child: Icon(
                        Icons.error_outline_rounded,
                        size: 16,
                        color: errorFg,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        status.error ??
                            s.t(
                              '모델 다운로드 중 오류가 발생했습니다.',
                              'Failed to download the model.',
                            ),
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.35,
                          fontWeight: FontWeight.w500,
                          color: errorFg,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const Key('local-stt-retry-btn'),
                style: primaryBtnStyle,
                onPressed: disabled ? null : _startLocalModelDownload,
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: Text(s.t('다시 시도', 'Retry')),
              ),
            ),
          ] else ...[
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const Key('local-stt-download-btn'),
                style: primaryBtnStyle,
                onPressed: disabled ? null : _startLocalModelDownload,
                icon: const Icon(Icons.download_rounded, size: 16),
                label: Text(
                  s.t('모델 다운로드 (284 MB)', 'Download Model (284 MB)'),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cur = widget.controller.voiceConfig;
    final localStatus = widget.controller.localSttStatus;
    final busy = _saving || _testing || _testingTts || _testingLiveKit;
    final isLiveKit = _provider == 'livekit';
    final isCloudTts = _ttsProvider != 'device';

    final bool localActive = widget.controller.effectiveVoiceEngine == 'local';
    final bool directReady = cur.directSttEnabled && cur.provider != 'livekit';
    final Color emeraldReadable = isDark
        ? AppColors.emerald
        : const Color(0xFF047857);
    final Color mutedReadable = isDark
        ? AppColors.darkSoft
        : const Color(0xFF475569);
    final badgeColor = localActive
        ? emeraldReadable
        : directReady
        ? emeraldReadable
        : (cur.livekitEnabled
              ? (cur.workerOnline ? emeraldReadable : AppColors.amber)
              : mutedReadable);
    final badgeLabel = localActive
        ? s.t('로컬 AI 준비됨', 'Local AI Ready')
        : directReady
        ? '${cur.shortLabel} ${s.t('준비됨', 'Ready')}'
        : (cur.livekitEnabled
              ? (cur.workerOnline
                    ? s.t('LiveKit 준비됨', 'LiveKit Ready')
                    : s.t('통화 서버 대기 중', 'Call server offline'))
              : s.t('기본 STT', 'Device STT'));

    final directKeyLabel = switch (_provider) {
      'elevenlabs' => s.t(
        'ElevenLabs API Key (비우면 TTS 키 공유)',
        'ElevenLabs API Key (optional if shared with TTS)',
      ),
      'groq' => 'Groq API Key',
      'openai' => 'OpenAI API Key',
      _ => 'Deepgram API Key',
    };
    final directKeyPlaceholder = switch (_provider) {
      'elevenlabs' => 'sk_xxxxxxxx…',
      'groq' => 'gsk_xxxxxxxx…',
      'openai' => 'sk-xxxxxxxx…',
      _ => 'dg_xxxxxxxx…',
    };
    final sameDirectSaved =
        cur.directApiKeySet && cur.directProvider == _provider;
    final canShareElevenLabsTtsKey =
        _provider == 'elevenlabs' &&
        cur.ttsApiKeySet &&
        cur.ttsProvider == 'elevenlabs';

    final ttsKeyLabel = switch (_ttsProvider) {
      'elevenlabs' => 'ElevenLabs API Key',
      'google' => 'Google Cloud TTS API Key',
      'deepgram' => s.t(
        'Deepgram API Key (비우면 STT 키 공유)',
        'Deepgram API Key (optional if shared with STT)',
      ),
      _ => s.t(
        'OpenAI API Key (비우면 STT 키 공유)',
        'OpenAI API Key (optional if shared with STT)',
      ),
    };
    final ttsKeyPlaceholder = switch (_ttsProvider) {
      'elevenlabs' => 'sk_xxxxxxxx…',
      'google' => 'AIzaSyxxxxxx…',
      'deepgram' => 'dg_xxxxxxxx…',
      _ => 'sk-xxxxxxxx…',
    };
    final sameTtsSaved = cur.ttsApiKeySet && cur.ttsProvider == _ttsProvider;

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          20,
          18,
          20,
          MediaQuery.of(context).viewInsets.bottom + 18,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      s.t(
                        '🎙️ 음성 · TTS · 실시간 통화 설정',
                        '🎙️ Voice · TTS · LiveKit Call',
                      ),
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _statusChip('STT: $badgeLabel', badgeColor),
                  _statusChip(
                    'TTS: ${cur.ttsEnabled ? cur.ttsShortLabel : s.t('기본', 'Device')}',
                    cur.ttsEnabled ? AppColors.emerald : AppColors.darkMuted,
                  ),
                  _statusChip(
                    '${s.t('통화', 'Call')}: ${cur.livekitEnabled ? (cur.workerOnline ? s.t('LiveKit 온라인', 'LiveKit Ready') : s.t('통화 서버 대기 중', 'Call server offline')) : s.t('턴제', 'Turn')}',
                    cur.livekitEnabled
                        ? (cur.workerOnline
                              ? AppColors.emerald
                              : AppColors.amber)
                        : AppColors.darkMuted,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                s.t(
                  'STT(음성 입력), TTS(ElevenLabs 등 봇 목소리), LiveKit(양방향 실시간 통화)을 각각 독립적으로 설정하고 저장할 수 있습니다.',
                  'Configure STT (voice input), TTS (ElevenLabs per-bot voices), and LiveKit (full-duplex calls) independently in one place.',
                ),
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.darkMuted,
                ),
              ),
              const SizedBox(height: 14),
              _sectionHeader(
                s.t('1. 🎙️ 음성 입력 (STT)', '1. 🎙️ Voice Input (STT)'),
                badge: badgeLabel,
                badgeColor: badgeColor,
              ),
              const SizedBox(height: 8),
              _buildQuickLanguageSection(s, isDark),
              const SizedBox(height: 10),
              DropdownButtonFormField<String>(
                key: const ValueKey('voice-provider-select'),
                initialValue: _provider,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: s.t('음성 인식 서비스', 'Speech recognition service'),
                ),
                items: [
                  DropdownMenuItem(
                    value: 'deepgram',
                    child: Text(
                      s.t(
                        'Deepgram Nova-3 (추천 · 바로 사용 가능)',
                        'Deepgram Nova-3 (Recommended · Ready to use)',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'elevenlabs',
                    child: Text(
                      s.t(
                        'ElevenLabs Scribe v2 (한국어 고정밀 · TTS 키 공유)',
                        'ElevenLabs Scribe v2 (High accuracy · Shares TTS key)',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'groq',
                    child: Text(
                      s.t(
                        'Groq Whisper Large v3 (무료·초고속)',
                        'Groq Whisper Large v3 (Fast · Free tier)',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'openai',
                    child: Text(
                      s.t(
                        'OpenAI Whisper (바로 사용 가능)',
                        'OpenAI Whisper (Ready to use)',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'livekit',
                    child: Text(
                      s.t(
                        'LiveKit Inference (고급 · 통화 서버 필요)',
                        'LiveKit Inference (Advanced · Call server)',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                onChanged: (v) {
                  if (v == null || v == _provider) return;
                  setState(() {
                    _provider = v;
                    _testResult = null;
                    _errorMsg = null;
                    if (v != 'livekit') {
                      _directModelCtrl.text = _defaultDirectModel(v);
                    }
                  });
                },
              ),
              const SizedBox(height: 10),
              if (!isLiveKit) ...[
                TextField(
                  key: const ValueKey('voice-direct-key'),
                  controller: _directKeyCtrl,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: directKeyLabel,
                    hintText: sameDirectSaved
                        ? s.t(
                            '저장됨 (${cur.directApiKeyHint}) — 변경 시 입력',
                            'Saved (${cur.directApiKeyHint}) — enter to replace',
                          )
                        : (canShareElevenLabsTtsKey
                              ? s.t(
                                  'TTS ElevenLabs 키 자동 공유됨 (${cur.ttsApiKeyHint})',
                                  'Reusing ElevenLabs TTS key (${cur.ttsApiKeyHint})',
                                )
                              : directKeyPlaceholder),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: TextField(
                        key: const ValueKey('voice-direct-model'),
                        controller: _directModelCtrl,
                        decoration: InputDecoration(
                          labelText: s.t('STT 모델', 'STT Model'),
                          hintText: _defaultDirectModel(_provider),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: DropdownButtonFormField<String>(
                        key: ValueKey('voice-lang-dropdown-$_language'),
                        initialValue: _language,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: s.t('언어', 'Language'),
                        ),
                        items: [
                          DropdownMenuItem(
                            value: 'ko',
                            child: Text(
                              s.t('한국어', 'Korean'),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          DropdownMenuItem(
                            value: 'multi',
                            child: Text(
                              s.t('다국어', 'Multi'),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          DropdownMenuItem(
                            value: 'en',
                            child: Text(
                              s.t('영어', 'English'),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                        onChanged: (v) {
                          if (v != null) {
                            unawaited(_selectQuickVoiceLang(v));
                          }
                        },
                      ),
                    ),
                  ],
                ),
              ] else ...[
                Text(
                  s.t(
                    '아래 "3. 📞 실시간 통화 (LiveKit)" 섹션의 URL · API Key · Secret을 그대로 사용합니다.',
                    'Uses the LiveKit URL · API Key · Secret configured in Section 3 below.',
                  ),
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppColors.darkMuted,
                  ),
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  key: ValueKey('voice-lk-lang-dropdown-$_language'),
                  initialValue: _language,
                  decoration: InputDecoration(
                    labelText: s.t('인식 언어', 'Recognition Language'),
                  ),
                  items: [
                    DropdownMenuItem(
                      value: 'ko',
                      child: Text(s.t('한국어', 'Korean')),
                    ),
                    DropdownMenuItem(
                      value: 'multi',
                      child: Text(s.t('다국어', 'Multi')),
                    ),
                    DropdownMenuItem(
                      value: 'en',
                      child: Text(s.t('영어', 'English')),
                    ),
                  ],
                  onChanged: (v) {
                    if (v != null) {
                      unawaited(_selectQuickVoiceLang(v));
                    }
                  },
                ),
              ],
              const SizedBox(height: 12),
              Semantics(
                label: s.t('음성 입력 엔진 선택', 'Select speech recognition engine'),
                child: SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<String>(
                    key: const Key('voice-engine-selector'),
                    showSelectedIcon: false,
                    style: const ButtonStyle(
                      visualDensity: VisualDensity.compact,
                      padding: WidgetStatePropertyAll(
                        EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                      ),
                    ),
                    segments: [
                      ButtonSegment(
                        value: 'auto',
                        label: Text(
                          s.t('자동', 'Auto'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      ButtonSegment(
                        value: 'local',
                        label: Text(
                          s.t('로컬 AI', 'Local AI'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      ButtonSegment(
                        value: 'device',
                        label: Text(
                          s.t('기기 기본', 'Device'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                    selected: {_enginePref},
                    onSelectionChanged: (sel) {
                      final next = sel.first;
                      if (next == 'local' && !localStatus.installed) {
                        setState(() {
                          _showLocalDownloadHint = true;
                        });
                        return;
                      }
                      setState(() {
                        _enginePref = next;
                        _showLocalDownloadHint = false;
                      });
                    },
                  ),
                ),
              ),
              if (_showLocalDownloadHint ||
                  (_enginePref == 'local' && !localStatus.installed)) ...[
                const SizedBox(height: 8),
                Semantics(
                  liveRegion: true,
                  child: Container(
                    key: const Key('local-stt-download-hint'),
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: isDark
                          ? const Color(0xFF282112)
                          : const Color(0xFFFFFBEB),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: isDark
                            ? const Color(0xFF854D0E)
                            : const Color(0xFFF59E0B),
                      ),
                    ),
                    child: Text(
                      s.t(
                        '로컬 AI를 사용하려면 아래에서 Cohere Transcribe 2.0 Nano 모델을 먼저 다운로드해 주세요.',
                        'Download the Cohere Transcribe 2.0 Nano model below to use Local AI.',
                      ),
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.35,
                        fontWeight: FontWeight.w500,
                        color: isDark
                            ? const Color(0xFFFDE68A)
                            : const Color(0xFF92400E),
                      ),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              _buildLocalCohereSttCard(
                context: context,
                s: s,
                status: localStatus,
                isDark: isDark,
                disabled: busy || _localActionBusy,
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  key: const ValueKey('voice-lk-test'),
                  onPressed: busy ? null : _runSttTest,
                  icon: _testing
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.cable_rounded, size: 16),
                  label: Text(
                    _testing
                        ? s.t('STT 연결 테스트 중…', 'Testing STT connection…')
                        : s.t('🔌 STT 연결 테스트', '🔌 Test STT Connection'),
                  ),
                ),
              ),
              if (_testResult != null) ...[
                const SizedBox(height: 8),
                _VoiceTestResultCard(
                  cardKey: const ValueKey('voice-lk-test-result'),
                  result: _testResult!,
                  strings: s,
                ),
              ],
              const SizedBox(height: 12),
              _buildRecentTranscriptsSection(s, isDark),
              const Divider(height: 24),
              _sectionHeader(
                s.t(
                  '2. 🔊 음성 읽기 · 봇 목소리 (TTS)',
                  '2. 🔊 Voice Output · Bot Voices (TTS)',
                ),
                badge: cur.ttsEnabled ? cur.ttsShortLabel : s.t('기본', 'Device'),
                badgeColor: cur.ttsEnabled
                    ? AppColors.emerald
                    : AppColors.darkMuted,
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                key: const ValueKey('voice-tts-provider-select'),
                initialValue: _ttsProvider,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: s.t('🔊 음성 읽기 (TTS) 제공자', '🔊 Voice Output (TTS)'),
                ),
                items: [
                  DropdownMenuItem(
                    value: 'device',
                    child: Text(
                      s.t('디바이스 기본 내장 TTS (무료)', 'Built-in Device TTS (Free)'),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'openai',
                    child: Text(
                      s.t(
                        'OpenAI TTS (gpt-4o-mini-tts · 한국어 자연스러움)',
                        'OpenAI TTS (gpt-4o-mini-tts · Natural Korean)',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'elevenlabs',
                    child: Text(
                      s.t('ElevenLabs (다국어 고품질)', 'ElevenLabs (Multilingual)'),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'google',
                    child: Text(
                      s.t(
                        'Google Cloud TTS (Neural2 · 한국어)',
                        'Google Cloud TTS (Neural2)',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: 'deepgram',
                    child: Text(
                      s.t(
                        'Deepgram Aura (영어 중심 · STT 키 공유)',
                        'Deepgram Aura (English · Shares STT key)',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                onChanged: (v) {
                  if (v == null || v == _ttsProvider) return;
                  setState(() {
                    _ttsProvider = v;
                    _ttsTestResult = null;
                    if (v != 'device') {
                      _ttsModelCtrl.text = _defaultTtsModel(v);
                      _ttsVoiceCtrl.text = _defaultTtsVoice(v);
                    }
                  });
                },
              ),
              if (isCloudTts) ...[
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('voice-tts-key'),
                  controller: _ttsKeyCtrl,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: ttsKeyLabel,
                    hintText: sameTtsSaved
                        ? (cur.ttsReusingSttKey
                              ? s.t(
                                  'STT 키 자동 공유됨 (${cur.ttsApiKeyHint})',
                                  'Reusing STT key (${cur.ttsApiKeyHint})',
                                )
                              : s.t(
                                  '저장됨 (${cur.ttsApiKeyHint}) — 변경 시 입력',
                                  'Saved (${cur.ttsApiKeyHint}) — enter to replace',
                                ))
                        : ttsKeyPlaceholder,
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('voice-tts-voice'),
                        controller: _ttsVoiceCtrl,
                        decoration: InputDecoration(
                          labelText: s.t('음성 (Voice/ID)', 'Voice / ID'),
                          hintText: _defaultTtsVoice(_ttsProvider),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('voice-tts-model'),
                        controller: _ttsModelCtrl,
                        decoration: InputDecoration(
                          labelText: s.t('TTS 모델', 'TTS Model'),
                          hintText: _defaultTtsModel(_ttsProvider),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    key: const ValueKey('voice-tts-test'),
                    onPressed: busy ? null : _runTtsTest,
                    icon: _testingTts
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.volume_up_rounded, size: 16),
                    label: Text(
                      _testingTts
                          ? s.t('TTS 연결 테스트 중…', 'Testing TTS connection…')
                          : s.t('🔊 TTS 연결 테스트', '🔊 Test TTS Connection'),
                    ),
                  ),
                ),
                if (_ttsTestResult != null) ...[
                  const SizedBox(height: 8),
                  _VoiceTestResultCard(
                    cardKey: const ValueKey('voice-tts-test-result'),
                    result: _ttsTestResult!,
                    strings: s,
                  ),
                ],
              ],
              Builder(
                builder: (ctx) {
                  final scheme = Theme.of(ctx).colorScheme;
                  final bots = widget.controller.peers
                      .where((p) => !p.isHuman && !p.isHost)
                      .toList();
                  if (bots.isEmpty) return const SizedBox.shrink();
                  return Container(
                    key: const ValueKey('voice-per-bot-section'),
                    margin: const EdgeInsets.only(top: 12),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(
                        alpha: 0.35,
                      ),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(alpha: 0.5),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          s.t('🎭 봇별 목소리 지정', '🎭 Per-Bot Voices'),
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          s.t(
                            '각 봇을 눌러 ElevenLabs/클라우드 목소리를 개별 지정하고 미리 들어볼 수 있습니다.',
                            'Tap any bot to assign and preview its distinct TTS/call voice.',
                          ),
                          style: const TextStyle(
                            fontSize: 11,
                            color: AppColors.darkMuted,
                          ),
                        ),
                        const SizedBox(height: 8),
                        for (final bot in bots)
                          ListTile(
                            key: ValueKey('voice-sheet-bot-${bot.id}'),
                            dense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 0,
                            ),
                            leading: Icon(
                              Icons.record_voice_over_outlined,
                              size: 18,
                              color: bot.isOnline
                                  ? AppColors.teal
                                  : AppColors.darkMuted,
                            ),
                            title: Text(
                              bot.label,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: AppColors.teal.withValues(
                                      alpha: 0.14,
                                    ),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    (bot.voiceLabel?.trim().isNotEmpty == true
                                                ? bot.voiceLabel!.trim()
                                                : (bot.effectiveVoiceLabel
                                                          ?.trim() ??
                                                      ''))
                                            .isNotEmpty
                                        ? (bot.voiceLabel?.trim().isNotEmpty ==
                                                  true
                                              ? bot.voiceLabel!.trim()
                                              : (bot.effectiveVoiceLabel
                                                        ?.trim() ??
                                                    ''))
                                        : s.t('자동 배정', 'Auto'),
                                    style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.teal,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                const Icon(Icons.chevron_right, size: 16),
                              ],
                            ),
                            onTap: () async {
                              final changed = await showBotVoicePickerSheet(
                                ctx,
                                widget.controller,
                                bot,
                              );
                              if (changed && mounted) setState(() {});
                            },
                          ),
                      ],
                    ),
                  );
                },
              ),
              const Divider(height: 24),
              _sectionHeader(
                s.t(
                  '3. 📞 실시간 통화 (LiveKit WebRTC)',
                  '3. 📞 Real-Time Calls (LiveKit WebRTC)',
                ),
                badge: cur.livekitEnabled
                    ? (cur.workerOnline
                          ? s.t('통화 준비됨', 'Ready')
                          : s.t('통화 서버 대기 중', 'Call server offline'))
                    : s.t('선택 · 미설정', 'Optional'),
                badgeColor: cur.livekitEnabled
                    ? (cur.workerOnline ? AppColors.emerald : AppColors.amber)
                    : AppColors.darkMuted,
              ),
              const SizedBox(height: 6),
              Text(
                s.t(
                  '실시간 통화 서버(LiveKit)가 연결되면 봇과 자연스럽게 양방향 통화를 할 수 있습니다. 미설정 시에도 기본 턴제 통화가 자동으로 동작합니다.',
                  'Connect a LiveKit call server for natural two-way voice calls with interruption support. Standard turn-based calls work automatically even without it.',
                ),
                style: const TextStyle(
                  fontSize: 11.5,
                  color: AppColors.darkMuted,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('voice-lk-url'),
                controller: _urlCtrl,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'LiveKit URL',
                  hintText: 'wss://your-project.livekit.cloud',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('voice-lk-key'),
                controller: _keyCtrl,
                decoration: InputDecoration(
                  labelText: 'LiveKit API Key',
                  hintText: cur.apiKeySet
                      ? s.t(
                          '저장됨 (${cur.apiKeyHint}) — 변경 시 입력',
                          'Saved (${cur.apiKeyHint}) — enter to replace',
                        )
                      : 'APIxxxxxxxxxxxx',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('voice-lk-secret'),
                controller: _secretCtrl,
                obscureText: true,
                decoration: InputDecoration(
                  labelText: 'LiveKit API Secret',
                  hintText: cur.apiSecretSet
                      ? s.t('저장됨 — 변경 시에만 입력', 'Saved — enter only to replace')
                      : 'API Secret',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('voice-lk-model'),
                controller: _modelCtrl,
                decoration: InputDecoration(
                  labelText: s.t('LiveKit 통화 STT 모델', 'LiveKit Call STT Model'),
                  hintText: 'deepgram/nova-3 또는 elevenlabs/scribe_v2_realtime',
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  ActionChip(
                    key: const ValueKey('voice-lk-preset-deepgram'),
                    label: const Text(
                      'deepgram/nova-3',
                      style: TextStyle(fontSize: 11.5),
                    ),
                    visualDensity: VisualDensity.compact,
                    onPressed: busy
                        ? null
                        : () => setState(() {
                            _modelCtrl.text = 'deepgram/nova-3';
                          }),
                  ),
                  ActionChip(
                    key: const ValueKey('voice-lk-preset-elevenlabs'),
                    label: const Text(
                      'elevenlabs/scribe_v2_realtime',
                      style: TextStyle(fontSize: 11.5),
                    ),
                    visualDensity: VisualDensity.compact,
                    onPressed: busy
                        ? null
                        : () => setState(() {
                            _modelCtrl.text = 'elevenlabs/scribe_v2_realtime';
                          }),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  key: const ValueKey('voice-call-lk-test'),
                  onPressed: busy ? null : _runLiveKitTest,
                  icon: _testingLiveKit
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.call_rounded, size: 16),
                  label: Text(
                    _testingLiveKit
                        ? s.t(
                            'LiveKit 연결 테스트 중…',
                            'Testing LiveKit connection…',
                          )
                        : s.t(
                            '📞 LiveKit 통화 연결 테스트',
                            '📞 Test LiveKit Connection',
                          ),
                  ),
                ),
              ),
              if (_lkTestResult != null) ...[
                const SizedBox(height: 8),
                _VoiceTestResultCard(
                  cardKey: const ValueKey('voice-call-lk-test-result'),
                  result: _lkTestResult!,
                  strings: s,
                ),
              ],
              if (_errorMsg != null) ...[
                const SizedBox(height: 10),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _errorMsg!,
                    style: TextStyle(
                      fontSize: 12,
                      color: isDark ? AppColors.rose : AppColors.roseLightText,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: busy
                          ? null
                          : () async {
                              setState(() {
                                _saving = true;
                                _errorMsg = null;
                                _testResult = null;
                                _ttsTestResult = null;
                              });
                              try {
                                await widget.controller.clearVoiceConfig();
                                _directKeyCtrl.clear();
                                _urlCtrl.clear();
                                _keyCtrl.clear();
                                _secretCtrl.clear();
                                _ttsKeyCtrl.clear();
                                setState(() => _ttsProvider = 'device');
                                widget.hostMessenger?.showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      s.t(
                                        '음성 STT·TTS 키 설정을 초기화했습니다.',
                                        'Cleared STT & TTS credentials.',
                                      ),
                                    ),
                                  ),
                                );
                              } catch (e) {
                                if (mounted) {
                                  setState(() => _errorMsg = e.toString());
                                }
                              } finally {
                                if (mounted) setState(() => _saving = false);
                              }
                            },
                      child: Text(s.t('초기화', 'Reset')),
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        TextButton(
                          style: TextButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          onPressed: busy
                              ? null
                              : () => Navigator.of(context).pop(),
                          child: Text(s.t('닫기', 'Close')),
                        ),
                        FilledButton(
                          key: const ValueKey('voice-lk-save'),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          onPressed: busy
                              ? null
                              : () async {
                                  setState(() {
                                    _saving = true;
                                    _errorMsg = null;
                                  });
                                  try {
                                    await widget.controller.setVoiceEnginePref(
                                      _enginePref,
                                    );
                                    final saved = await widget.controller
                                        .saveVoiceConfig(
                                          provider: _provider,
                                          directApiKey: isLiveKit
                                              ? ''
                                              : _directKeyCtrl.text,
                                          directModel: isLiveKit
                                              ? ''
                                              : _directModelCtrl.text,
                                          url: _urlCtrl.text,
                                          apiKey: _keyCtrl.text,
                                          apiSecret: _secretCtrl.text,
                                          model: _modelCtrl.text,
                                          language: _language,
                                          ttsProvider: _ttsProvider,
                                          ttsApiKey: _ttsKeyCtrl.text,
                                          ttsModel: _ttsModelCtrl.text,
                                          ttsVoice: _ttsVoiceCtrl.text,
                                        );
                                    if (!context.mounted) return;
                                    Navigator.of(context).pop();
                                    widget.hostMessenger?.showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          saved.hasCloudStt || saved.ttsEnabled
                                              ? s.t(
                                                  '음성 설정이 저장되었습니다 (${saved.shortLabel} / ${saved.ttsShortLabel}).',
                                                  'Saved voice settings (${saved.shortLabel} / ${saved.ttsShortLabel}).',
                                                )
                                              : s.t(
                                                  '음성 설정이 저장되었습니다.',
                                                  'Saved voice settings.',
                                                ),
                                        ),
                                      ),
                                    );
                                  } catch (e) {
                                    if (mounted) {
                                      setState(() {
                                        _errorMsg = e.toString();
                                        _saving = false;
                                      });
                                    }
                                  }
                                },
                          child: Text(
                            _saving
                                ? s.t('저장 중…', 'Saving…')
                                : s.t('저장', 'Save'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _VoiceTestResultCard extends StatelessWidget {
  const _VoiceTestResultCard({
    required this.cardKey,
    required this.result,
    required this.strings,
  });

  final Key cardKey;
  final VoiceTestResult result;
  final AppStrings strings;

  @override
  Widget build(BuildContext context) {
    final Color accent;
    final IconData icon;
    if (result.ok) {
      accent = AppColors.emerald;
      icon = Icons.check_circle_outline_rounded;
    } else if (result.serverAuthOk) {
      accent = AppColors.amber;
      icon = Icons.warning_amber_rounded;
    } else {
      accent = AppColors.rose;
      icon = Icons.error_outline_rounded;
    }

    final headline = result.ok
        ? strings.t(
            '연결 성공 (${result.latencyMs}ms)',
            'Connected (${result.latencyMs}ms)',
          )
        : (result.serverAuthOk
              ? strings.t(
                  '키 인증 성공 (${result.latencyMs}ms) · 통화 서버 대기 중',
                  'Server auth OK (${result.latencyMs}ms) · Call server offline',
                )
              : strings.t('연결 실패', 'Connection failed'));

    return Container(
      key: cardKey,
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: accent.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: accent),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  headline,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: accent,
                  ),
                ),
                if (result.detail.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    result.detail,
                    style: const TextStyle(fontSize: 11.5, height: 1.35),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
