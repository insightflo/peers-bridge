import 'dart:io';

import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../services/voice_service.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import 'app_sheet.dart';

/// Opens a focused bottom sheet to choose, preview, and save a distinct voice
/// for a specific bot (used across 1:1 ChatRoomScreen, VoiceSettingsSheet,
/// VoiceCallScreen, and PeersTab).
Future<bool> showBotVoicePickerSheet(
  BuildContext context,
  HubController controller,
  PeerInfo peer, {
  VoiceService? voiceService,
}) async {
  final res = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _BotVoicePickerSheet(
      controller: controller,
      peer: peer,
      voiceService: voiceService ?? VoiceService.instance,
    ),
  );
  return res == true;
}

class _BotVoicePickerSheet extends StatefulWidget {
  const _BotVoicePickerSheet({
    required this.controller,
    required this.peer,
    required this.voiceService,
  });

  final HubController controller;
  final PeerInfo peer;
  final VoiceService voiceService;

  @override
  State<_BotVoicePickerSheet> createState() => _BotVoicePickerSheetState();
}

class _BotVoicePickerSheetState extends State<_BotVoicePickerSheet> {
  List<VoiceOption> _voices = const [];
  String _provider = '';
  bool _ttsEnabled = false;
  String _selectedId = '';
  String _selectedLabel = '';
  bool _loading = true;
  bool _saving = false;
  String? _previewingId;
  String? _error;

  @override
  void initState() {
    super.initState();
    _selectedId = (widget.peer.voiceId ?? '').trim();
    _selectedLabel = (widget.peer.voiceLabel ?? '').trim();
    _loadCatalog();
  }

  @override
  void dispose() {
    if (_previewingId != null) {
      widget.voiceService.stopSpeak();
    }
    super.dispose();
  }

  Future<void> _loadCatalog() async {
    try {
      final cat = await widget.controller.fetchVoiceCatalog();
      if (!mounted) return;
      setState(() {
        _voices = cat.allVoices;
        _provider = cat.provider;
        _ttsEnabled = cat.ttsEnabled;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _previewVoice(VoiceOption item) async {
    final s = AppStrings.of(context, widget.controller);
    if (_previewingId == item.id) {
      await widget.voiceService.stopSpeak();
      if (mounted) setState(() => _previewingId = null);
      return;
    }
    setState(() {
      _previewingId = item.id;
      _error = null;
    });
    final botName = widget.peer.label;
    final sample = s.isEnglish
        ? 'Hello, I am $botName. This is my voice preview.'
        : '안녕하세요, $botName입니다. 목소리 미리듣기입니다.';
    try {
      final ttsAvailable =
          (_ttsEnabled || widget.controller.voiceConfig.ttsEnabled) &&
          widget.controller.voiceConfig.ttsProvider != 'device';
      if (ttsAvailable) {
        final bytes = await widget.controller.synthesizeSpeechBytes(
          sample,
          language: s.isEnglish ? 'en-US' : 'ko-KR',
          voice: item.id.isNotEmpty ? item.id : null,
          peerId: widget.peer.id,
        );
        if (!mounted) return;
        final tmpFile = File(
          '${Directory.systemTemp.path}/peers_voice_preview_${DateTime.now().millisecondsSinceEpoch}.mp3',
        );
        tmpFile.writeAsBytesSync(bytes);
        final played = await widget.voiceService.playAudioFile(tmpFile.path);
        if (played) return;
      }
      await widget.voiceService.speak(sample, language: s.languageCode);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = s.t(
          '미리듣기 실패 (TTS 설정 확인 필요): $e',
          'Preview failed (check TTS settings): $e',
        );
      });
    } finally {
      if (mounted && _previewingId == item.id) {
        setState(() => _previewingId = null);
      }
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    final s = AppStrings.of(context, widget.controller);
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      String label = _selectedLabel;
      if (_selectedId.isEmpty) {
        label = '';
      } else if (label.isEmpty) {
        for (final v in _voices) {
          if (v.id == _selectedId) {
            label = v.name;
            break;
          }
        }
      }
      await widget.controller.updatePeer(
        widget.peer.id,
        voiceId: _selectedId,
        voiceLabel: label,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _selectedId.isEmpty
                ? s.t(
                    "'${widget.peer.label}' 목소리를 자동 배정으로 변경했습니다.",
                    "Reset '${widget.peer.label}' voice to automatic.",
                  )
                : s.t(
                    "'${widget.peer.label}' 목소리를 '${label.isNotEmpty ? label : _selectedId}'(으)로 저장했습니다.",
                    "Saved '${label.isNotEmpty ? label : _selectedId}' for '${widget.peer.label}'.",
                  ),
          ),
        ),
      );
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = s.t('저장 실패: $e', 'Save failed: $e');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final cs = Theme.of(context).colorScheme;
    final maxH = MediaQuery.of(context).size.height * 0.78;
    final currentEffective = (widget.peer.effectiveVoiceLabel ?? '').trim();

    return SizedBox(
      height: maxH,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 8, 8),
            child: Row(
              children: [
                const Icon(
                  Icons.record_voice_over_outlined,
                  color: AppColors.teal,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.t(
                          '${widget.peer.label} 목소리 설정',
                          'Voice for ${widget.peer.label}',
                        ),
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        _provider.isNotEmpty
                            ? s.t(
                                'TTS 제공자: $_provider · 통화 및 음성 읽기에 적용',
                                'TTS provider: $_provider · Used in calls & TTS',
                              )
                            : s.t(
                                '통화 및 메시지 음성 읽기에 적용됩니다',
                                'Applied to voice calls & message playback',
                              ),
                        style: TextStyle(
                          fontSize: 11.5,
                          color: cs.onSurface.withValues(alpha: 0.65),
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(false),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          if (_error != null)
            Container(
              margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppColors.rose.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: AppColors.rose.withValues(alpha: 0.4),
                ),
              ),
              child: Text(
                _error!,
                style: const TextStyle(fontSize: 12, color: AppColors.rose),
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : ListView(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                    children: [
                      ListTile(
                        key: const ValueKey('bot-voice-opt-auto'),
                        selected: _selectedId.isEmpty,
                        leading: Icon(
                          _selectedId.isEmpty
                              ? Icons.radio_button_checked
                              : Icons.radio_button_unchecked,
                          color: _selectedId.isEmpty
                              ? AppColors.teal
                              : cs.onSurface.withValues(alpha: 0.5),
                        ),
                        title: Text(
                          s.t(
                            currentEffective.isNotEmpty
                                ? '자동 배정 (현재: $currentEffective)'
                                : '자동 배정 (봇마다 고유 목소리)',
                            currentEffective.isNotEmpty
                                ? 'Automatic (current: $currentEffective)'
                                : 'Automatic (distinct per bot)',
                          ),
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        subtitle: Text(
                          s.t(
                            '직접 지정하지 않으면 봇마다 서로 다른 목소리가 자동 배정됩니다.',
                            'Automatically assigns a unique voice for each bot.',
                          ),
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        onTap: () {
                          setState(() {
                            _selectedId = '';
                            _selectedLabel = '';
                          });
                        },
                      ),
                      const Divider(height: 12),
                      for (final v in _voices)
                        ListTile(
                          key: ValueKey('bot-voice-opt-${v.id}'),
                          dense: true,
                          selected: _selectedId == v.id,
                          leading: Icon(
                            _selectedId == v.id
                                ? Icons.radio_button_checked
                                : Icons.radio_button_unchecked,
                            color: _selectedId == v.id
                                ? AppColors.teal
                                : cs.onSurface.withValues(alpha: 0.5),
                          ),
                          title: Text(
                            v.name,
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          subtitle:
                              (s.isEnglish ? v.labelEn : v.labelKo).isNotEmpty ||
                                  v.category.isNotEmpty
                              ? Text(
                                  [
                                    if (v.category.isNotEmpty) v.category,
                                    if ((s.isEnglish ? v.labelEn : v.labelKo)
                                        .isNotEmpty)
                                      (s.isEnglish ? v.labelEn : v.labelKo),
                                  ].join(' · '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 11.5),
                                )
                              : null,
                          trailing: IconButton(
                            key: ValueKey('bot-voice-preview-${v.id}'),
                            tooltip: s.t('미리듣기', 'Preview'),
                            icon: _previewingId == v.id
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(
                                    Icons.volume_up_outlined,
                                    size: 20,
                                  ),
                            onPressed: () => _previewVoice(v),
                          ),
                          onTap: () {
                            setState(() {
                              _selectedId = v.id;
                              _selectedLabel = v.name;
                            });
                          },
                        ),
                    ],
                  ),
          ),
          const Divider(height: 1),
          AppSheetSafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _saving
                          ? null
                          : () => Navigator.of(context).pop(false),
                      child: Text(s.t('취소', 'Cancel')),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: FilledButton.icon(
                      key: const ValueKey('bot-voice-save-btn'),
                      onPressed: _saving ? null : _save,
                      icon: _saving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.check, size: 18),
                      label: Text(s.t('목소리 저장', 'Save Voice')),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
