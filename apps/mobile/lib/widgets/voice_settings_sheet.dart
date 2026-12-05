import 'package:flutter/material.dart';

import '../state/hub_controller.dart';
import '../theme/app_theme.dart';

/// Opens a modal bottom sheet allowing the user to configure LiveKit Inference
/// Deepgram Nova-3 STT credentials directly from the mobile app (persisted on
/// the hub via `PUT /api/voice/config` and shared with the web dashboard).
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
  String? _errorMsg;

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

  @override
  Widget build(BuildContext context) {
    final cur = widget.controller.voiceConfig;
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
                  const Expanded(
                    child: Text(
                      '🎙️ 음성 입력 (LiveKit Nova-3) 설정',
                      style: TextStyle(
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
                      color:
                          (cur.livekitEnabled
                                  ? AppColors.emerald
                                  : AppColors.darkMuted)
                              .withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      cur.livekitEnabled ? 'Nova-3 활성' : '기본 STT',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: cur.livekitEnabled
                            ? AppColors.emerald
                            : AppColors.darkMuted,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                'LiveKit 프로젝트 키를 저장하면 앱과 웹 대시보드 모두에서 Deepgram Nova-3 한국어 음성 입력이 활성화됩니다.',
                style: TextStyle(fontSize: 12, color: AppColors.darkMuted),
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
                      ? '저장됨 (${cur.apiKeyHint}) — 변경 시 입력'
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
                      ? '저장됨 — 변경 시에만 입력'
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
                      decoration: const InputDecoration(
                        labelText: 'STT 모델',
                        hintText: 'deepgram/nova-3',
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: DropdownButtonFormField<String>(
                      initialValue: _language,
                      decoration: const InputDecoration(labelText: '언어'),
                      items: const [
                        DropdownMenuItem(value: 'ko', child: Text('한국어')),
                        DropdownMenuItem(value: 'multi', child: Text('다국어')),
                        DropdownMenuItem(value: 'en', child: Text('영어')),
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
                segments: const [
                  ButtonSegment(
                    value: 'auto',
                    label: Text(
                      '자동 (Nova-3 우선)',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                  ButtonSegment(
                    value: 'device',
                    label: Text('디바이스 기본만', style: TextStyle(fontSize: 12)),
                  ),
                ],
                selected: {_enginePref},
                onSelectionChanged: (s) =>
                    setState(() => _enginePref = s.first),
              ),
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
                    onPressed: _saving
                        ? null
                        : () async {
                            setState(() {
                              _saving = true;
                              _errorMsg = null;
                            });
                            try {
                              await widget.controller.clearVoiceConfig();
                              _urlCtrl.clear();
                              _keyCtrl.clear();
                              _secretCtrl.clear();
                              widget.hostMessenger?.showSnackBar(
                                const SnackBar(
                                  content: Text('LiveKit 키 설정을 초기화했습니다.'),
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
                    child: const Text('초기화'),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: _saving
                        ? null
                        : () => Navigator.of(context).pop(),
                    child: const Text('닫기'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const ValueKey('voice-lk-save'),
                    onPressed: _saving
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
                                        ? 'LiveKit Nova-3 설정이 저장되었습니다.'
                                        : '음성 설정이 저장되었습니다.',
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
                    child: Text(_saving ? '저장 중…' : '저장'),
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
