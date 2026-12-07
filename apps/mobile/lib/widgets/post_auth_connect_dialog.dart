import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
import '../services/hub_api_client.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';

/// Shows a guided 3-step modal dialog immediately after an interactive browser
/// / Cloudflare Access sign-in completes:
///   1. Sign-In Complete (immediately checked)
///   2. Live Hub Connection Test (auto-runs [runConnectionTest])
///   3. Connect Confirmation (reveals primary Connect CTA on success, or clear
///      failure reason + Retry / Back to Setup on failure)
///
/// Returns `true` if the user confirmed and [onConfirmConnect] succeeded,
/// `false` if they chose to return to setup/settings.
Future<bool?> showPostAuthConnectDialog({
  required BuildContext context,
  required HubController controller,
  required String hubUrl,
  required Future<ConnectionTestResult> Function() runConnectionTest,
  required Future<void> Function() onConfirmConnect,
  bool isReconnect = false,
  void Function(ConnectionTestResult result)? onTestComplete,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PostAuthConnectDialog(
      controller: controller,
      hubUrl: hubUrl,
      runConnectionTest: runConnectionTest,
      onConfirmConnect: onConfirmConnect,
      isReconnect: isReconnect,
      onTestComplete: onTestComplete,
    ),
  );
}

class PostAuthConnectDialog extends StatefulWidget {
  const PostAuthConnectDialog({
    super.key,
    required this.controller,
    required this.hubUrl,
    required this.runConnectionTest,
    required this.onConfirmConnect,
    this.isReconnect = false,
    this.onTestComplete,
  });

  final HubController controller;
  final String hubUrl;
  final Future<ConnectionTestResult> Function() runConnectionTest;
  final Future<void> Function() onConfirmConnect;
  final bool isReconnect;
  final void Function(ConnectionTestResult result)? onTestComplete;

  @override
  State<PostAuthConnectDialog> createState() => _PostAuthConnectDialogState();
}

enum _StepStatus { pending, running, success, failure }

class _PostAuthConnectDialogState extends State<PostAuthConnectDialog> {
  bool _testing = true;
  bool _connecting = false;
  ConnectionTestResult? _testResult;
  String? _connectError;

  @override
  void initState() {
    super.initState();
    _runTest();
  }

  Future<void> _runTest() async {
    if (mounted) {
      setState(() {
        _testing = true;
        _testResult = null;
        _connectError = null;
      });
    }
    ConnectionTestResult res;
    try {
      res = await widget.runConnectionTest();
    } catch (e) {
      res = ConnectionTestResult(ok: false, message: e.toString());
    }
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = res;
    });
    widget.onTestComplete?.call(res);
  }

  Future<void> _confirmConnect() async {
    if (_connecting || _testing || _testResult?.ok != true) return;
    setState(() {
      _connecting = true;
      _connectError = null;
    });
    try {
      await widget.onConfirmConnect();
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _connecting = false;
        _connectError = e.toString();
      });
    }
  }

  Widget _buildStepBadge(_StepStatus status, int stepNumber, ColorScheme cs) {
    return switch (status) {
      _StepStatus.success => Container(
        width: 26,
        height: 26,
        decoration: BoxDecoration(
          color: AppColors.emerald.withValues(alpha: 0.18),
          shape: BoxShape.circle,
          border: Border.all(color: AppColors.emerald, width: 1.5),
        ),
        child: const Icon(
          Icons.check_rounded,
          size: 16,
          color: AppColors.emerald,
        ),
      ),
      _StepStatus.failure => Container(
        width: 26,
        height: 26,
        decoration: BoxDecoration(
          color: AppColors.rose.withValues(alpha: 0.16),
          shape: BoxShape.circle,
          border: Border.all(color: AppColors.rose, width: 1.5),
        ),
        child: const Icon(
          Icons.close_rounded,
          size: 16,
          color: AppColors.rose,
        ),
      ),
      _StepStatus.running => Container(
        width: 26,
        height: 26,
        padding: const EdgeInsets.all(5),
        decoration: BoxDecoration(
          color: cs.primary.withValues(alpha: 0.14),
          shape: BoxShape.circle,
          border: Border.all(color: cs.primary.withValues(alpha: 0.6)),
        ),
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: cs.primary,
        ),
      ),
      _StepStatus.pending => Container(
        width: 26,
        height: 26,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: cs.onSurface.withValues(alpha: 0.08),
          shape: BoxShape.circle,
          border: Border.all(color: cs.onSurface.withValues(alpha: 0.25)),
        ),
        child: Text(
          '$stepNumber',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: cs.onSurface.withValues(alpha: 0.55),
          ),
        ),
      ),
    };
  }

  Widget _buildStepRow({
    required Key key,
    required int stepNumber,
    required _StepStatus status,
    required String title,
    required String subtitle,
    required ColorScheme cs,
    bool showConnector = true,
    bool highlight = false,
    String? extraHint,
  }) {
    final titleColor = switch (status) {
      _StepStatus.success => AppColors.emerald,
      _StepStatus.failure => AppColors.rose,
      _StepStatus.running => cs.onSurface,
      _StepStatus.pending =>
        highlight ? cs.onSurface : cs.onSurface.withValues(alpha: 0.52),
    };
    final subtitleColor = status == _StepStatus.failure
        ? AppColors.rose.withValues(alpha: 0.92)
        : cs.onSurface.withValues(alpha: status == _StepStatus.pending && !highlight ? 0.45 : 0.78);

    return Container(
      key: key,
      padding: highlight
          ? const EdgeInsets.symmetric(horizontal: 10, vertical: 8)
          : EdgeInsets.zero,
      decoration: highlight
          ? BoxDecoration(
              color: cs.primary.withValues(alpha: 0.09),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
            )
          : null,
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Column(
              children: [
                _buildStepBadge(status, stepNumber, cs),
                if (showConnector)
                  Expanded(
                    child: Container(
                      width: 2,
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      color: status == _StepStatus.success
                          ? AppColors.emerald.withValues(alpha: 0.45)
                          : cs.onSurface.withValues(alpha: 0.14),
                    ),
                  ),
              ],
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Padding(
                padding: EdgeInsets.only(bottom: showConnector ? 14 : 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: titleColor,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 12.2,
                        height: 1.35,
                        color: subtitleColor,
                      ),
                    ),
                    if (extraHint != null && extraHint.isNotEmpty) ...[
                      const SizedBox(height: 5),
                      Text(
                        extraHint,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.35,
                          color: cs.onSurface.withValues(alpha: 0.68),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final cs = Theme.of(context).colorScheme;
    final res = _testResult;
    final testOk = !_testing && res != null && res.ok;
    final testFailed = !_testing && res != null && !res.ok;

    final step2Status = _testing
        ? _StepStatus.running
        : (testOk ? _StepStatus.success : _StepStatus.failure);
    final step2Title = _testing
        ? (widget.isReconnect
              ? s.t('2. 허브 재연결 확인', '2. Verify Hub Reconnection')
              : s.t('2. 허브 연결 테스트', '2. Hub Connection Test'))
        : (testOk
              ? s.t('✅ 허브 연결 성공', '✅ Hub Connection Succeeded')
              : s.t('❌ 연결 테스트 실패', '❌ Connection Test Failed'));
    final step2Subtitle = _testing
        ? s.t('허브 연결 확인 중…', 'Checking hub connection…')
        : (res?.message ?? '');
    final step2Hint = testFailed
        ? s.t(
            '허브 토큰 또는 주소 설정을 확인한 뒤 다시 시도해 주세요.',
            'Please verify your hub URL or Hub Token settings and try again.',
          )
        : null;

    final step3Status = _connecting
        ? _StepStatus.running
        : _StepStatus.pending;
    final step3Title = widget.isReconnect
        ? s.t('3. 허브에 다시 연결하시겠습니까?', '3. Reconnect to this hub?')
        : s.t('3. 허브에 연결하시겠습니까?', '3. Connect to this hub?');
    final step3Subtitle = _testing
        ? s.t(
            '연결 테스트가 완료되면 바로 연결할 수 있습니다.',
            'You can connect right after the connection test finishes.',
          )
        : (testOk
              ? (widget.isReconnect
                    ? s.t(
                        '새 인증 세션으로 허브 응답을 확인했습니다. 지금 재연결할까요?',
                        'Hub responded with your refreshed session. Reconnect now?',
                      )
                    : s.t(
                        '인증과 연결 테스트가 완료되었습니다. 지금 허브에 연결할까요?',
                        'Sign-in and connection test passed. Ready to connect?',
                      ))
              : s.t(
                  '연결 테스트에 실패했습니다. 설정 화면에서 토큰·주소를 확인해 주세요.',
                  'Connection test failed. Return to setup to review your URL or token.',
                ));

    final backLabel = widget.isReconnect
        ? s.t('← 설정으로 돌아가기', '← Back to Settings')
        : s.t('← 설정 화면으로 돌아가기', '← Back to Setup');
    final connectLabel = widget.isReconnect
        ? s.t('🚀 지금 재연결', '🚀 Reconnect Now')
        : s.t('🚀 지금 연결하기', '🚀 Connect Now');

    return PopScope(
      canPop: !_connecting,
      child: Dialog(
        key: const ValueKey('post-auth-connect-dialog'),
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: cs.primary.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(
                        Icons.verified_user_outlined,
                        size: 20,
                        color: cs.primary,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.isReconnect
                                ? s.t('허브 재연결 단계', 'Hub Reconnect Flow')
                                : s.t('허브 연결 단계', 'Hub Connection Flow'),
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            widget.hubUrl,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.onSurface.withValues(alpha: 0.62),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                _buildStepRow(
                  key: const ValueKey('post-auth-step-1'),
                  stepNumber: 1,
                  status: _StepStatus.success,
                  title: s.t('✅ 인증 완료', '✅ Sign-In Complete'),
                  subtitle: s.t(
                    'Cloudflare / 브라우저 인증 완료',
                    'Browser / Cloudflare Sign-In Complete',
                  ),
                  cs: cs,
                ),
                _buildStepRow(
                  key: const ValueKey('post-auth-step-2'),
                  stepNumber: 2,
                  status: step2Status,
                  title: step2Title,
                  subtitle: step2Subtitle,
                  extraHint: step2Hint,
                  cs: cs,
                ),
                _buildStepRow(
                  key: const ValueKey('post-auth-step-3'),
                  stepNumber: 3,
                  status: step3Status,
                  title: step3Title,
                  subtitle: step3Subtitle,
                  cs: cs,
                  showConnector: false,
                  highlight: testOk,
                ),
                if (_connectError != null && _connectError!.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: AppColors.rose.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: AppColors.rose.withValues(alpha: 0.4),
                      ),
                    ),
                    child: Text(
                      _connectError!,
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.rose,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 18),
                if (testOk) ...[
                  FilledButton.icon(
                    key: const ValueKey('post-auth-connect-btn'),
                    onPressed: _connecting ? null : _confirmConnect,
                    icon: _connecting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.rocket_launch_rounded, size: 18),
                    label: Text(
                      _connecting
                          ? s.t('연결 중…', 'Connecting…')
                          : connectLabel,
                    ),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 13),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    key: const ValueKey('post-auth-back-btn'),
                    onPressed: _connecting
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: Text(backLabel),
                  ),
                ] else if (testFailed) ...[
                  FilledButton.tonal(
                    key: const ValueKey('post-auth-back-btn'),
                    onPressed: () => Navigator.of(context).pop(false),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                    child: Text(backLabel),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    key: const ValueKey('post-auth-retry-btn'),
                    onPressed: _runTest,
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: Text(s.t('🔄 다시 테스트', '🔄 Retry Test')),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 11),
                    ),
                  ),
                ] else ...[
                  TextButton(
                    key: const ValueKey('post-auth-back-btn'),
                    onPressed: () => Navigator.of(context).pop(false),
                    child: Text(backLabel),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
