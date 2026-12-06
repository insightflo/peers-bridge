import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';

/// Opens a modal bottom sheet allowing the user to configure and test LiveKit
/// Inference Deepgram Nova-3 STT credentials directly from the mobile app
/// (persisted on the hub via `PUT /api/voice/config` and shared with the web
/// dashboard).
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
  late final TextEditingController _urlCtrl;
  late final TextEditingController _keyCtrl;
  late final TextEditingController _secretCtrl;
  late final TextEditingController _modelCtrl;
  late String _language;
  late String _enginePref;
  bool _saving = false;
  bool _testing = false;
  String? _errorMsg;
  VoiceTestResult? _testResult;

  @override
  void initState() {
    super.initState();
    final cfg = widget.controller.voiceConfig;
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
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _keyCtrl.dispose();
    _secretCtrl.dispose();
    _modelCtrl.dispose();
    super.dispose();
  }

  Future<void> _runTest() async {
    setState(() {
      _testing = true;
      _errorMsg = null;
      _testResult = null;
    });
    try {
      final res = await widget.controller.testVoiceConfig(
        url: _urlCtrl.text,
        apiKey: _keyCtrl.text,
        apiSecret: _secretCtrl.text,
        model: _modelCtrl.text,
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

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final cur = widget.controller.voiceConfig;
    final busy = _saving || _testing;
    final badgeColor = cur.livekitEnabled
        ? (cur.workerOnline ? AppColors.emerald : AppColors.amber)
        : AppColors.darkMuted;
    final badgeLabel = cur.livekitEnabled
        ? (cur.workerOnline
              ? s.t('Nova-3 준비됨', 'Nova-3 Ready')
              : s.t('워커 오프라인', 'Worker Offline'))
        : s.t('기본 STT', 'Device STT');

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
                        '🎙️ 음성 입력 (LiveKit Nova-3) 설정',
                        '🎙️ Voice Input (LiveKit Nova-3)',
                      ),
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: badgeColor.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      badgeLabel,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: badgeColor,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                s.t(
                  'LiveKit 프로젝트 키를 저장하면 앱과 웹 대시보드 모두에서 Deepgram Nova-3 음성 입력이 활성화됩니다. 저장 전 [연결 테스트]로 키 인증과 STT 워커 상태를 바로 확인할 수 있습니다.',
                  'Save your LiveKit project keys to enable Deepgram Nova-3 voice input on both mobile and web. Tap Test to verify server auth and STT worker health before saving.',
                ),
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.darkMuted,
                ),
              ),
              const SizedBox(height: 12),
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
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: TextField(
                      controller: _modelCtrl,
                      decoration: InputDecoration(
                        labelText: s.t('STT 모델', 'STT Model'),
                        hintText: 'deepgram/nova-3',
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
              const SizedBox(height: 12),
              SegmentedButton<String>(
                segments: [
                  ButtonSegment(
                    value: 'auto',
                    label: Text(
                      s.t('자동 (Nova-3 우선)', 'Auto (Nova-3 first)'),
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
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  key: const ValueKey('voice-lk-test'),
                  onPressed: busy ? null : _runTest,
                  icon: _testing
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.cable_rounded, size: 16),
                  label: Text(
                    _testing
                        ? s.t('연결 및 STT 워커 테스트 중…', 'Testing LiveKit & worker…')
                        : s.t('🔌 LiveKit 연결 테스트', '🔌 Test LiveKit Connection'),
                  ),
                ),
              ),
              if (_testResult != null) ...[
                const SizedBox(height: 10),
                _VoiceTestResultCard(result: _testResult!, strings: s),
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
                            });
                            try {
                              await widget.controller.clearVoiceConfig();
                              _urlCtrl.clear();
                              _keyCtrl.clear();
                              _secretCtrl.clear();
                              widget.hostMessenger?.showSnackBar(
                                SnackBar(
                                  content: Text(
                                    s.t(
                                      'LiveKit 키 설정을 초기화했습니다.',
                                      'Cleared LiveKit credentials.',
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
                    onPressed: busy
                        ? null
                        : () => Navigator.of(context).pop(),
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
                                    url: _urlCtrl.text,
                                    apiKey: _keyCtrl.text,
                                    apiSecret: _secretCtrl.text,
                                    model: _modelCtrl.text,
                                    language: _language,
                                  );
                              if (!context.mounted) return;
                              Navigator.of(context).pop();
                              widget.hostMessenger?.showSnackBar(
                                SnackBar(
                                  content: Text(
                                    saved.livekitEnabled
                                        ? s.t(
                                            'LiveKit Nova-3 설정이 저장되었습니다.',
                                            'Saved LiveKit Nova-3 settings.',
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
      ),
    );
  }
}

class _VoiceTestResultCard extends StatelessWidget {
  const _VoiceTestResultCard({required this.result, required this.strings});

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
            '연결 성공 (${result.latencyMs}ms · 워커 온라인)',
            'Connected (${result.latencyMs}ms · worker online)',
          )
        : (result.serverAuthOk
              ? strings.t(
                  '키 인증 성공 (${result.latencyMs}ms) · STT 워커 오프라인',
                  'Server auth OK (${result.latencyMs}ms) · STT worker offline',
                )
              : strings.t('LiveKit 연결 실패', 'LiveKit connection failed'));

    return Container(
      key: const ValueKey('voice-lk-test-result'),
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
