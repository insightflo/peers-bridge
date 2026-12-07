import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import 'bot_voice_picker_sheet.dart';

/// Opens a modal bottom sheet allowing the user to configure and test cloud STT
/// (Deepgram Nova-3, Groq Whisper, OpenAI Whisper, or legacy LiveKit) and
/// custom Cloud TTS (OpenAI TTS, ElevenLabs, Google Cloud TTS, Deepgram Aura).
Future<void> showVoiceSettingsSheet(
  BuildContext context,
  HubController controller,
) async {
  await controller.refreshVoiceConfig();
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
  late String _enginePref;

  late String _ttsProvider;
  late final TextEditingController _ttsKeyCtrl;
  late final TextEditingController _ttsVoiceCtrl;
  late final TextEditingController _ttsModelCtrl;

  bool _saving = false;
  bool _testing = false;
  bool _testingTts = false;
  bool _testingLiveKit = false;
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
    _enginePref = widget.controller.voiceEnginePref == 'device'
        ? 'device'
        : 'auto';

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

  @override
  void dispose() {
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

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final cur = widget.controller.voiceConfig;
    final busy = _saving || _testing || _testingTts || _testingLiveKit;
    final isLiveKit = _provider == 'livekit';
    final isCloudTts = _ttsProvider != 'device';

    final bool directReady = cur.directSttEnabled && cur.provider != 'livekit';
    final badgeColor = directReady
        ? AppColors.emerald
        : (cur.livekitEnabled
              ? (cur.workerOnline ? AppColors.emerald : AppColors.amber)
              : AppColors.darkMuted);
    final badgeLabel = directReady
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
                        initialValue: _language,
                        decoration: InputDecoration(
                          labelText: s.t('언어', 'Language'),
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
                          if (v != null) setState(() => _language = v);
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
                    if (v != null) setState(() => _language = v);
                  },
                ),
              ],
              const SizedBox(height: 12),
              SegmentedButton<String>(
                segments: [
                  ButtonSegment(
                    value: 'auto',
                    label: Text(
                      s.t('자동 (클라우드 STT 우선)', 'Auto (Cloud STT first)'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  ButtonSegment(
                    value: 'device',
                    label: Text(
                      s.t('디바이스 기본만', 'Device STT only'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
                selected: {_enginePref},
                onSelectionChanged: (sel) =>
                    setState(() => _enginePref = sel.first),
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
                Text(
                  _errorMsg!,
                  style: const TextStyle(fontSize: 12, color: AppColors.rose),
                ),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  TextButton(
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
                  const Spacer(),
                  TextButton(
                    onPressed: busy ? null : () => Navigator.of(context).pop(),
                    child: Text(s.t('닫기', 'Close')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const ValueKey('voice-lk-save'),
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
                      _saving ? s.t('저장 중…', 'Saving…') : s.t('저장', 'Save'),
                    ),
                  ),
                ],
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
