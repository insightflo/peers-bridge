import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../services/hub_api_client.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import 'hub_auth_sheet.dart';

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
  VoidCallback? onOpenTokenSettings,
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
      onOpenTokenSettings: onOpenTokenSettings,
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
    this.onOpenTokenSettings,
  });

  final HubController controller;
  final String hubUrl;
  final Future<ConnectionTestResult> Function() runConnectionTest;
  final Future<void> Function() onConfirmConnect;
  final bool isReconnect;
  final void Function(ConnectionTestResult result)? onTestComplete;
  final VoidCallback? onOpenTokenSettings;

  @override
  State<PostAuthConnectDialog> createState() => _PostAuthConnectDialogState();
}

enum _StepStatus { pending, running, success, failure }

enum _PostAuthFailureCategory {
  cloudflare403,
  token401,
  timeoutNetwork,
  generic,
}

_PostAuthFailureCategory _classifyPostAuthFailure(ConnectionTestResult res) {
  final lower = res.message.toLowerCase();
  if (res.authGate == AuthGateType.cloudflareAccess ||
      res.authGate == AuthGateType.customProxy ||
      lower.contains('403') ||
      lower.contains('cloudflare') ||
      lower.contains('cdn-cgi/access') ||
      lower.contains('forbidden') ||
      lower.contains('접근 거부') ||
      lower.contains('접근이 차단')) {
    return _PostAuthFailureCategory.cloudflare403;
  }
  if (res.unauthorized ||
      res.authGate == AuthGateType.basicAuth ||
      lower.contains('401') ||
      lower.contains('unauthorized') ||
      lower.contains('token') ||
      lower.contains('토큰') ||
      lower.contains('인증 실패')) {
    return _PostAuthFailureCategory.token401;
  }
  if (lower.contains('timeout') ||
      lower.contains('timed out') ||
      lower.contains('시간 초과') ||
      lower.contains('socket') ||
      lower.contains('connection refused') ||
      lower.contains('failed host lookup') ||
      lower.contains('network') ||
      lower.contains('네트워크') ||
      lower.contains('502') ||
      lower.contains('503') ||
      lower.contains('504') ||
      lower.contains('unreachable') ||
      lower.contains('tailscale') ||
      lower.contains('firewall')) {
    return _PostAuthFailureCategory.timeoutNetwork;
  }
  return _PostAuthFailureCategory.generic;
}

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

  void _openTokenSettings() {
    if (_connecting) return;
    final navigator = Navigator.of(context);
    final navContext = navigator.context;
    final activeHub = widget.controller.activeHub;
    final detectedGate = _testResult?.authGate;
    if (navigator.canPop()) {
      navigator.pop(false);
    }
    if (widget.onOpenTokenSettings != null) {
      widget.onOpenTokenSettings!();
      return;
    }
    if (activeHub != null && navContext.mounted) {
      unawaited(
        showHubAuthSheet(
          navContext,
          widget.controller,
          activeHub,
          detectedGate: detectedGate,
        ),
      );
    }
  }

  Widget _buildStepBadge(
    _StepStatus status,
    int stepNumber,
    ColorScheme cs,
    bool isDark,
  ) {
    final okColor = isDark ? AppColors.livePillText : AppColors.emeraldLightText;
    final failColor = isDark ? const Color(0xFFFDA4AF) : AppColors.roseLightText;
    return switch (status) {
      _StepStatus.success => Container(
        width: 26,
        height: 26,
        decoration: BoxDecoration(
          color: okColor.withValues(alpha: 0.16),
          shape: BoxShape.circle,
          border: Border.all(color: okColor, width: 1.5),
        ),
        child: Icon(
          Icons.check_rounded,
          size: 16,
          color: okColor,
        ),
      ),
      _StepStatus.failure => Container(
        width: 26,
        height: 26,
        decoration: BoxDecoration(
          color: failColor.withValues(alpha: 0.16),
          shape: BoxShape.circle,
          border: Border.all(color: failColor, width: 1.5),
        ),
        child: Icon(
          Icons.close_rounded,
          size: 16,
          color: failColor,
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
            color: cs.onSurface.withValues(alpha: 0.68),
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
    required bool isDark,
    bool showConnector = true,
    bool highlight = false,
    String? extraHint,
  }) {
    final okColor = isDark ? AppColors.livePillText : AppColors.emeraldLightText;
    final failColor = isDark ? const Color(0xFFFDA4AF) : AppColors.roseLightText;
    final titleColor = switch (status) {
      _StepStatus.success => okColor,
      _StepStatus.failure => failColor,
      _StepStatus.running => cs.onSurface,
      _StepStatus.pending =>
        highlight ? cs.onSurface : cs.onSurface.withValues(alpha: 0.7),
    };
    final subtitleColor = status == _StepStatus.failure
        ? failColor
        : cs.onSurface.withValues(
            alpha: status == _StepStatus.pending && !highlight ? 0.68 : 0.84,
          );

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
                _buildStepBadge(status, stepNumber, cs, isDark),
                if (showConnector)
                  Expanded(
                    child: Container(
                      width: 2,
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      color: status == _StepStatus.success
                          ? okColor.withValues(alpha: 0.45)
                          : cs.onSurface.withValues(alpha: 0.18),
                    ),
                  ),
              ],
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Padding(
                padding: EdgeInsets.only(bottom: showConnector ? 6 : 2),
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
                    const SizedBox(height: 1),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.3,
                        color: subtitleColor,
                      ),
                    ),
                    if (extraHint != null && extraHint.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        extraHint,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.3,
                          color: cs.onSurface.withValues(alpha: 0.76),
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

  Widget _buildFailureChecklist(
    BuildContext context,
    AppStrings s,
    ConnectionTestResult res,
    bool isDark,
    ColorScheme cs,
  ) {
    final category = _classifyPostAuthFailure(res);
    final errFg = isDark ? const Color(0xFFFDA4AF) : AppColors.roseLightText;
    final errBg = isDark ? const Color(0xFF2C131B) : const Color(0xFFFFF1F2);
    final errBorder = isDark
        ? const Color(0xFFFB7185)
        : const Color(0xFFBE123C);
    final pillBg = isDark ? const Color(0xFF4C0519) : const Color(0xFFFFE4E6);

    final (IconData icon, String badge, List<String> items) = switch (category) {
      _PostAuthFailureCategory.cloudflare403 => (
        Icons.shield_outlined,
        s.t('403 · Cloudflare Access 확인', '403 · Cloudflare Access Check'),
        [
          s.t(
            'Cloudflare Access / SSO 브라우저 로그인을 다시 완료하세요.',
            'Re-complete Cloudflare Access / SSO browser sign-in.',
          ),
          s.t(
            '접근 권한(이메일 정책) 또는 Service Token 헤더를 확인하세요.',
            'Verify Access policy permissions or Service Token headers.',
          ),
        ],
      ),
      _PostAuthFailureCategory.token401 => (
        Icons.key_off_rounded,
        s.t('401 · 허브 토큰 확인', '401 · Hub Token Check'),
        [
          s.t(
            '허브 토큰(HUB_TOKEN)의 오타·앞뒤 공백을 확인하세요.',
            'Check Hub Token (HUB_TOKEN) for typos or extra spaces.',
          ),
          s.t(
            '아래 토큰 설정에서 최신 HUB_TOKEN으로 업데이트하세요.',
            'Update to the current HUB_TOKEN in Token Settings below.',
          ),
        ],
      ),
      _PostAuthFailureCategory.timeoutNetwork => (
        Icons.wifi_off_rounded,
        s.t('네트워크 · 시간 초과 확인', 'Network · Timeout Check'),
        [
          s.t(
            '허브 URL(https:// 포함)과 포트 번호가 맞는지 확인하세요.',
            'Verify the hub URL (including https://) and port.',
          ),
          s.t(
            'Tailscale/VPN 연결과 서버 방화벽·허브 실행 상태를 점검하세요.',
            'Check Tailscale/VPN, firewall rules, and hub process status.',
          ),
        ],
      ),
      _PostAuthFailureCategory.generic => (
        Icons.checklist_rounded,
        s.t('연결 문제 체크리스트', 'Connection Troubleshooting Checklist'),
        [
          s.t(
            '403 차단 시 Cloudflare Access 재로그인을 진행하세요.',
            'For 403 errors, re-login via Cloudflare Access.',
          ),
          s.t(
            '401 오류 시 토큰 설정에서 HUB_TOKEN을 확인하세요.',
            'For 401 errors, verify HUB_TOKEN in Token Settings.',
          ),
          s.t(
            '시간 초과 시 URL·Tailscale·방화벽 상태를 점검하세요.',
            'For timeouts, check URL, Tailscale, and firewall.',
          ),
        ],
      ),
    };

    return Semantics(
      liveRegion: true,
      child: Container(
        key: const ValueKey('post-auth-failure-checklist'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: errBg,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: errBorder.withValues(alpha: 0.6)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 15, color: errFg),
                const SizedBox(width: 6),
                Flexible(
                  child: Container(
                    key: const ValueKey('post-auth-failure-category-badge'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: pillBg,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      badge,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: errFg,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            for (final item in items)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '• ',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: errFg,
                      ),
                    ),
                    Expanded(
                      child: Text(
                        item,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.28,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                  ],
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
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final failColor = isDark ? const Color(0xFFFDA4AF) : AppColors.roseLightText;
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
                  '연결 테스트에 실패했습니다. 체크리스트를 확인하거나 토큰 설정으로 이동하세요.',
                  'Connection test failed. Review the checklist or open Token Settings.',
                ));

    final backLabel = widget.isReconnect
        ? s.t('← 설정으로 돌아가기', '← Back to Settings')
        : s.t('← 설정 화면으로 돌아가기', '← Back to Setup');
    final connectLabel = widget.isReconnect
        ? s.t('🚀 지금 재연결', '🚀 Reconnect Now')
        : s.t('🚀 지금 연결하기', '🚀 Connect Now');

    return PopScope(
      canPop: !_connecting,
      child: SafeArea(
        child: Dialog(
          key: const ValueKey('post-auth-connect-dialog'),
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 16,
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 32,
                        height: 32,
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          Icons.verified_user_outlined,
                          size: 19,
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
                                fontSize: 15.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              widget.hubUrl,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: cs.onSurface.withValues(alpha: 0.72),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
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
                    isDark: isDark,
                  ),
                  _buildStepRow(
                    key: const ValueKey('post-auth-step-2'),
                    stepNumber: 2,
                    status: step2Status,
                    title: step2Title,
                    subtitle: step2Subtitle,
                    cs: cs,
                    isDark: isDark,
                  ),
                  if (testFailed) ...[
                    _buildFailureChecklist(context, s, res, isDark, cs),
                    const SizedBox(height: 8),
                  ],
                  _buildStepRow(
                    key: const ValueKey('post-auth-step-3'),
                    stepNumber: 3,
                    status: step3Status,
                    title: step3Title,
                    subtitle: step3Subtitle,
                    cs: cs,
                    isDark: isDark,
                    showConnector: false,
                    highlight: testOk,
                  ),
                  if (_connectError != null && _connectError!.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: failColor.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: failColor.withValues(alpha: 0.45),
                        ),
                      ),
                      child: Text(
                        _connectError!,
                        style: TextStyle(
                          fontSize: 12,
                          color: failColor,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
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
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                      ),
                    ),
                    const SizedBox(height: 6),
                    TextButton(
                      key: const ValueKey('post-auth-back-btn'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: _connecting
                          ? null
                          : () => Navigator.of(context).pop(false),
                      child: Text(backLabel),
                    ),
                  ] else if (testFailed) ...[
                    FilledButton.tonalIcon(
                      key: const ValueKey('post-auth-token-settings-btn'),
                      onPressed: _openTokenSettings,
                      icon: const Icon(Icons.vpn_key_outlined, size: 18),
                      label: Text(
                        s.t('토큰 설정으로 이동', 'Open Token Settings'),
                      ),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      alignment: WrapAlignment.spaceBetween,
                      children: [
                        OutlinedButton.icon(
                          key: const ValueKey('post-auth-retry-btn'),
                          onPressed: _runTest,
                          icon: const Icon(Icons.refresh_rounded, size: 17),
                          label: Text(s.t('🔄 다시 테스트', '🔄 Retry Test')),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 8,
                            ),
                          ),
                        ),
                        TextButton(
                          key: const ValueKey('post-auth-back-btn'),
                          style: TextButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 8,
                            ),
                          ),
                          onPressed: () => Navigator.of(context).pop(false),
                          child: Text(backLabel),
                        ),
                      ],
                    ),
                  ] else ...[
                    TextButton(
                      key: const ValueKey('post-auth-back-btn'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: () => Navigator.of(context).pop(false),
                      child: Text(backLabel),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
