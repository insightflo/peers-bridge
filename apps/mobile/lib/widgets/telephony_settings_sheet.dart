import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/app_strings.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';

/// Opens the 010 phone/SMS bridge settings as a modal bottom sheet.
Future<void> showTelephonySettingsSheet(
  BuildContext context,
  HubController controller,
) async {
  await controller.refreshTelephonyConfig();
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => _TelephonySettingsSheetBody(
      controller: controller,
      hostMessenger: ScaffoldMessenger.maybeOf(context),
    ),
  );
}

class _TelephonySettingsSheetBody extends StatefulWidget {
  const _TelephonySettingsSheetBody({
    required this.controller,
    required this.hostMessenger,
  });

  final HubController controller;
  final ScaffoldMessengerState? hostMessenger;

  @override
  State<_TelephonySettingsSheetBody> createState() =>
      _TelephonySettingsSheetBodyState();
}

class _TelephonySettingsSheetBodyState
    extends State<_TelephonySettingsSheetBody> {
  late bool _enabled;
  late String _defaultPeerId;
  late final TextEditingController _hourlyLimitCtrl;
  late final TextEditingController _allowedNumbersCtrl;

  bool _toggling = false;
  bool _saving = false;
  bool _testing = false;
  bool _resetting = false;
  bool _revealing = false;
  bool _rotating = false;
  bool _secretVisible = false;
  String? _errorMsg;
  Map<String, dynamic>? _testResult;

  @override
  void initState() {
    super.initState();
    final cfg = widget.controller.telephonyConfig;
    _enabled = cfg.enabled;
    _defaultPeerId = cfg.defaultPeerId;
    _hourlyLimitCtrl = TextEditingController(text: cfg.maxPerHour.toString());
    _allowedNumbersCtrl = TextEditingController(
      text: cfg.allowedNumbers.join('\n'),
    );
  }

  @override
  void dispose() {
    widget.controller.clearRevealedTelephonySecret(notify: false);
    _hourlyLimitCtrl.dispose();
    _allowedNumbersCtrl.dispose();
    super.dispose();
  }

  bool get _busy =>
      _toggling || _saving || _testing || _resetting || _revealing || _rotating;

  void _showMessage(String message) {
    widget.hostMessenger?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _copyText(String value, String label) async {
    if (value.trim().isEmpty) return;
    final s = AppStrings.of(context, widget.controller);
    await Clipboard.setData(ClipboardData(text: value));
    _showMessage(s.t('$label을(를) 복사했습니다.', 'Copied $label.'));
  }

  Future<void> _toggleEnabled(bool value) async {
    final s = AppStrings.of(context, widget.controller);
    setState(() {
      _toggling = true;
      _errorMsg = null;
      _testResult = null;
    });
    try {
      final cfg = await widget.controller.saveTelephonyConfig(enabled: value);
      if (!mounted) return;
      setState(() {
        _enabled = cfg.enabled;
        _secretVisible = cfg.revealedSecret != null;
      });
      _showMessage(
        cfg.enabled
            ? s.t(
                '010 연동을 켰습니다. 연결 키를 복사해 두세요.',
                '010 bridge is on. Copy the connection key now.',
              )
            : s.t('010 연동을 껐습니다.', '010 bridge is off.'),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMsg = e.toString());
    } finally {
      if (mounted) setState(() => _toggling = false);
    }
  }

  Future<void> _revealSecret() async {
    setState(() {
      _revealing = true;
      _errorMsg = null;
    });
    try {
      final secret = await widget.controller.revealTelephonySecret();
      if (!mounted) return;
      setState(() => _secretVisible = secret.trim().isNotEmpty);
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMsg = e.toString());
    } finally {
      if (mounted) setState(() => _revealing = false);
    }
  }

  Future<void> _copySecret() async {
    final s = AppStrings.of(context, widget.controller);
    try {
      var secret = widget.controller.telephonyConfig.revealedSecret ?? '';
      if (secret.trim().isEmpty) {
        secret = await widget.controller.revealTelephonySecret();
      }
      if (!mounted) return;
      await _copyText(secret, s.t('연결 키', 'connection key'));
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMsg = e.toString());
    }
  }

  Future<void> _rotateSecret() async {
    final s = AppStrings.of(context, widget.controller);
    setState(() {
      _rotating = true;
      _errorMsg = null;
    });
    try {
      final cfg = await widget.controller.rotateTelephonySecret();
      if (!mounted) return;
      setState(() => _secretVisible = cfg.revealedSecret != null);
      _showMessage(s.t('새 연결 키를 만들었습니다.', 'Created a new connection key.'));
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMsg = e.toString());
    } finally {
      if (mounted) setState(() => _rotating = false);
    }
  }

  List<String> _parseAllowedNumbers() {
    final seen = <String>{};
    final out = <String>[];
    for (final part in _allowedNumbersCtrl.text.split(RegExp(r'[\n,]+'))) {
      final value = part.trim();
      if (value.isNotEmpty && seen.add(value)) out.add(value);
    }
    return out;
  }

  int? _parseHourlyLimit() {
    final value = int.tryParse(_hourlyLimitCtrl.text.trim());
    if (value == null || value < 1 || value > 1000) return null;
    return value;
  }

  Future<void> _save() async {
    final s = AppStrings.of(context, widget.controller);
    final limit = _parseHourlyLimit();
    if (limit == null) {
      setState(() {
        _errorMsg = s.t(
          '시간당 알림 제한은 1부터 1000까지 입력해 주세요.',
          'Enter an hourly alert limit from 1 to 1000.',
        );
      });
      return;
    }
    setState(() {
      _saving = true;
      _errorMsg = null;
      _testResult = null;
    });
    try {
      await widget.controller.saveTelephonyConfig(
        enabled: _enabled,
        defaultPeerId: _defaultPeerId,
        maxPerHour: limit,
        allowedNumbers: _parseAllowedNumbers(),
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      _showMessage(s.t('010 연동 설정을 저장했습니다.', 'Saved 010 bridge settings.'));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMsg = e.toString();
        _saving = false;
      });
    }
  }

  Future<void> _reset() async {
    final s = AppStrings.of(context, widget.controller);
    setState(() {
      _resetting = true;
      _errorMsg = null;
      _testResult = null;
    });
    try {
      final cfg = await widget.controller.clearTelephonyConfig();
      if (!mounted) return;
      setState(() {
        _enabled = cfg.enabled;
        _defaultPeerId = cfg.defaultPeerId;
        _hourlyLimitCtrl.text = cfg.maxPerHour.toString();
        _allowedNumbersCtrl.text = cfg.allowedNumbers.join('\n');
        _secretVisible = false;
      });
      _showMessage(s.t('010 연동 설정을 초기화했습니다.', 'Reset 010 bridge settings.'));
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMsg = e.toString());
    } finally {
      if (mounted) setState(() => _resetting = false);
    }
  }

  Future<void> _sendTest() async {
    setState(() {
      _testing = true;
      _errorMsg = null;
      _testResult = null;
    });
    try {
      final result = await widget.controller.sendTelephonyTestAlert();
      if (!mounted) return;
      setState(() => _testResult = result);
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMsg = e.toString());
    } finally {
      if (mounted) setState(() => _testing = false);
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

  Widget _sectionHeader(String title) {
    return Text(
      title,
      style: const TextStyle(
        fontSize: 13.5,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.1,
      ),
    );
  }

  Widget _connectionCard(AppStrings s) {
    final cfg = widget.controller.telephonyConfig;
    final revealed = cfg.revealedSecret ?? '';
    final secretText = !cfg.hasSecret
        ? s.t(
            '스위치를 켜면 연결 키가 자동으로 만들어집니다.',
            'Turn the switch on to create a connection key automatically.',
          )
        : (_secretVisible && revealed.isNotEmpty)
        ? revealed
        : (cfg.secretMasked.isNotEmpty
              ? cfg.secretMasked
              : s.t('저장된 연결 키 있음', 'Saved connection key'));

    return Container(
      key: const ValueKey('telephony-connection-card'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.darkCard.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.darkBorderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Webhook URL',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              OutlinedButton(
                key: const ValueKey('telephony-webhook-copy-btn'),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 4,
                  ),
                ),
                onPressed: cfg.webhookUrl.isEmpty || _busy
                    ? null
                    : () => _copyText(
                        cfg.webhookUrl,
                        s.t('Webhook URL', 'Webhook URL'),
                      ),
                child: Text(
                  s.t('복사', 'Copy'),
                  style: const TextStyle(fontSize: 11.5),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SelectableText(
            cfg.webhookUrl.isNotEmpty
                ? cfg.webhookUrl
                : s.t(
                    '허브 연결 후 표시됩니다.',
                    'Shown after the hub connection is ready.',
                  ),
            style: const TextStyle(fontSize: 12, color: AppColors.darkSoft),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  s.t('연결 키', 'Connection key'),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Wrap(
                spacing: 6,
                children: [
                  OutlinedButton(
                    key: const ValueKey('telephony-secret-reveal-btn'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 4,
                      ),
                    ),
                    onPressed: !cfg.hasSecret || _busy
                        ? null
                        : () async {
                            if (_secretVisible) {
                              widget.controller.clearRevealedTelephonySecret();
                              setState(() => _secretVisible = false);
                            } else {
                              await _revealSecret();
                            }
                          },
                    child: Text(
                      _revealing
                          ? s.t('확인 중…', 'Checking…')
                          : (_secretVisible
                                ? s.t('숨기기', 'Hide')
                                : s.t('보기', 'View')),
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                  OutlinedButton(
                    key: const ValueKey('telephony-secret-copy-btn'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 4,
                      ),
                    ),
                    onPressed: !cfg.hasSecret || _busy ? null : _copySecret,
                    child: Text(
                      s.t('복사', 'Copy'),
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                  OutlinedButton(
                    key: const ValueKey('telephony-secret-rotate-btn'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 4,
                      ),
                    ),
                    onPressed: _busy ? null : _rotateSecret,
                    child: Text(
                      _rotating
                          ? s.t('만드는 중…', 'Creating…')
                          : s.t('새 키', 'New key'),
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 4),
          SelectableText(
            secretText,
            style: TextStyle(
              fontSize: 12,
              color: _secretVisible ? AppColors.teal : AppColors.darkSoft,
              fontWeight: _secretVisible ? FontWeight.w700 : FontWeight.w400,
            ),
          ),
          if (revealed.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              key: const ValueKey('telephony-new-key-banner'),
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: AppColors.teal.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: AppColors.teal.withValues(alpha: 0.35),
                ),
              ),
              child: Text(
                s.t(
                  '새 연결 키가 만들어졌습니다. 지금 복사해 두세요.',
                  'A new connection key is ready. Copy it now.',
                ),
                style: const TextStyle(
                  fontSize: 11.5,
                  color: AppColors.teal,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
          const SizedBox(height: 10),
          Text(
            s.t(
              '010 연동 앱의 웹훅 입력칸에 위 주소를 붙여넣고, 연결 키를 함께 입력하세요.\n저장한 뒤 테스트 알림을 눌러 팀 채팅으로 요약이 오는지 확인하세요.',
              'Paste this address into your 010 bridge app and enter the connection key.\nThen tap Test Alert to confirm that call and SMS summaries reach your team chat.',
            ),
            style: const TextStyle(
              fontSize: 11.5,
              height: 1.35,
              color: AppColors.darkMuted,
            ),
          ),
        ],
      ),
    );
  }

  Widget _testResultCard(AppStrings s) {
    final result = _testResult;
    if (result == null) return const SizedBox.shrink();
    final ok = result['ok'] == true;
    final color = ok ? AppColors.emerald : AppColors.rose;
    final summary = (result['summary'] ?? '').toString();
    return Container(
      key: const ValueKey('telephony-test-success-banner'),
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            ok
                ? Icons.check_circle_outline_rounded
                : Icons.error_outline_rounded,
            size: 18,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  ok
                      ? s.t('테스트 알림을 보냈습니다.', 'Test alert sent.')
                      : s.t(
                          '테스트 알림을 보내지 못했습니다.',
                          'Could not send the test alert.',
                        ),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: color,
                  ),
                ),
                if (summary.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    summary,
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

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final cfg = widget.controller.telephonyConfig;
    final stateColor = cfg.enabled ? AppColors.emerald : AppColors.darkMuted;

    final botItems = <DropdownMenuItem<String>>[
      DropdownMenuItem(
        value: '',
        child: Text(
          s.t('시스템 전체', 'System All'),
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ];
    final seenIds = <String>{''};
    for (final peer in widget.controller.peers) {
      if (peer.isHuman || !seenIds.add(peer.id)) continue;
      botItems.add(
        DropdownMenuItem(
          value: peer.id,
          child: Text(peer.label, overflow: TextOverflow.ellipsis),
        ),
      );
    }
    if (_defaultPeerId.isNotEmpty && !seenIds.contains(_defaultPeerId)) {
      botItems.add(
        DropdownMenuItem(
          value: _defaultPeerId,
          child: Text(_defaultPeerId, overflow: TextOverflow.ellipsis),
        ),
      );
    }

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
              Text(
                s.t('📞 전화·문자(010) 연동', '📞 Phone · SMS (010) Bridge'),
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _statusChip(
                    cfg.enabled ? s.t('켜짐', 'ON') : s.t('꺼짐', 'OFF'),
                    stateColor,
                  ),
                  _statusChip(
                    s.t(
                      '최근 1시간 ${cfg.deliveriesLastHour}건',
                      '${cfg.deliveriesLastHour} in the last hour',
                    ),
                    cfg.deliveriesLastHour > 0
                        ? AppColors.teal
                        : AppColors.darkMuted,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                s.t(
                  '010 번호로 걸려온 전화와 문자를 봇이 요약해 팀 채팅으로 알려줍니다.',
                  'Bots summarize calls and texts arriving at your 010 number into team chat alerts.',
                ),
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.darkMuted,
                ),
              ),
              const SizedBox(height: 12),
              Container(
                key: const ValueKey('telephony-companion-guide'),
                width: double.infinity,
                padding: const EdgeInsets.all(11),
                decoration: BoxDecoration(
                  color: AppColors.teal.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: AppColors.teal.withValues(alpha: 0.32),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(
                      Icons.phonelink_setup_outlined,
                      size: 18,
                      color: AppColors.teal,
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        s.t(
                          'peers-bridge는 Google Play 전화·문자 권한 정책 때문에 요약을 받는 허브 역할만 합니다. 010 폰에는 android-call-agent, Tasker, MacroDroid 같은 별도 보조 앱을 설치한 뒤 Webhook URL과 연결 키를 붙여 넣어 주세요.',
                          'peers-bridge only receives summaries because of Google Play call/SMS permission rules. Install a separate companion app such as android-call-agent, Tasker, or MacroDroid on the 010 phone, then paste the Webhook URL and connection key there.',
                        ),
                        style: const TextStyle(fontSize: 11.8, height: 1.36),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              SwitchListTile(
                key: const ValueKey('telephony-enabled-switch'),
                contentPadding: EdgeInsets.zero,
                secondary: Icon(
                  Icons.phone_in_talk_outlined,
                  color: _enabled ? AppColors.teal : null,
                ),
                title: Text(
                  s.t('010 연동 사용', 'Use 010 bridge'),
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                subtitle: Text(
                  s.t(
                    '켜면 연결 키를 바로 만들고 알림을 받기 시작합니다.',
                    'Turning this on creates a connection key and starts alerts.',
                  ),
                  style: const TextStyle(fontSize: 11.5),
                ),
                value: _enabled,
                onChanged: _busy ? null : _toggleEnabled,
              ),
              const SizedBox(height: 8),
              _sectionHeader(s.t('1. 연결 정보', '1. Connection')),
              const SizedBox(height: 8),
              _connectionCard(s),
              const SizedBox(height: 14),
              _sectionHeader(s.t('2. 알림 대상 · 안전 설정', '2. Alerts & Safety')),
              const SizedBox(height: 10),
              DropdownButtonFormField<String>(
                key: const ValueKey('telephony-default-bot-dropdown'),
                initialValue: _defaultPeerId,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: s.t('알림 받을 봇', 'Alert bot'),
                ),
                items: botItems,
                onChanged: _busy
                    ? null
                    : (value) {
                        if (value != null) {
                          setState(() => _defaultPeerId = value);
                        }
                      },
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('telephony-hourly-limit-field'),
                controller: _hourlyLimitCtrl,
                enabled: !_busy,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: InputDecoration(
                  labelText: s.t('시간당 알림 제한', 'Hourly alert limit'),
                  helperText: s.t(
                    '1~1000건까지 설정할 수 있습니다.',
                    'Choose a limit from 1 to 1000.',
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('telephony-allowed-numbers-field'),
                controller: _allowedNumbersCtrl,
                enabled: !_busy,
                minLines: 3,
                maxLines: 5,
                decoration: InputDecoration(
                  labelText: s.t('허용 번호 (선택)', 'Allowed numbers (optional)'),
                  hintText: s.t(
                    '허용 번호를 입력하면 등록된 번호의 알림만 수신하며, 비워두면 모든 수신 요약을 받습니다.',
                    'Enter allowed numbers to receive alerts only from those numbers, or leave empty to receive all incoming summaries.',
                  ),
                  alignLabelWithHint: true,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                s.t(
                  '한 줄에 번호 하나씩 입력하세요. 제한을 넘는 알림은 자동으로 줄어듭니다.',
                  'Enter one number per line. Alerts above the hourly limit are reduced automatically.',
                ),
                style: const TextStyle(
                  fontSize: 11.5,
                  color: AppColors.darkMuted,
                ),
              ),
              if (_errorMsg != null) ...[
                const SizedBox(height: 10),
                Text(
                  _errorMsg!,
                  style: const TextStyle(fontSize: 12, color: AppColors.rose),
                ),
              ],
              if (_testResult != null) ...[
                const SizedBox(height: 10),
                _testResultCard(s),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('telephony-test-btn'),
                    onPressed: _busy || !_enabled ? null : _sendTest,
                    icon: _testing
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(
                            Icons.notifications_active_outlined,
                            size: 16,
                          ),
                    label: Text(
                      _testing
                          ? s.t('보내는 중…', 'Sending…')
                          : s.t('테스트 알림', 'Test alert'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  const SizedBox(width: 4),
                  TextButton(
                    key: const ValueKey('telephony-reset-btn'),
                    onPressed: _busy ? null : _reset,
                    child: Text(
                      _resetting
                          ? s.t('초기화 중…', 'Resetting…')
                          : s.t('초기화', 'Reset'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: _busy ? null : () => Navigator.of(context).pop(),
                    child: Text(
                      s.t('닫기', 'Close'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  const SizedBox(width: 4),
                  FilledButton(
                    key: const ValueKey('telephony-save-btn'),
                    onPressed: _busy ? null : _save,
                    child: Text(
                      _saving ? s.t('저장 중…', 'Saving…') : s.t('저장', 'Save'),
                      style: const TextStyle(fontSize: 12),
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
