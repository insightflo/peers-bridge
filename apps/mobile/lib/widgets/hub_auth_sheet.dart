import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';

String? upgradeSameHostHttpsUrl(String currentUrl, String finalOrigin) {
  final cur = Uri.tryParse(currentUrl.trim());
  final fin = Uri.tryParse(finalOrigin.trim());
  if (cur == null || fin == null) return null;
  if (cur.scheme == 'http' &&
      fin.scheme == 'https' &&
      cur.host.toLowerCase() == fin.host.toLowerCase()) {
    return cur
        .replace(scheme: 'https', port: fin.hasPort ? fin.port : null)
        .toString();
  }
  return null;
}

/// Runs the native interactive WebView login (Cloudflare Access / SSO proxy),
/// saves the refreshed session cookie + User-Agent, and reconnects the hub.
/// Returns `true` if fresh credentials were captured and saved.
Future<bool> runHubWebReauth(
  BuildContext context,
  HubController controller,
  HubProfile hub,
) async {
  if (!controller.supportsInteractiveWebLogin) return false;
  final session = await controller.runInteractiveWebLoginSession(hub.url);
  if (session == null || session.cookie.isEmpty) return false;

  final cleanedHeaders = Map<String, String>.from(hub.extraHeaders)
    ..removeWhere((k, _) {
      final lower = k.toLowerCase();
      return lower == 'cookie' ||
          lower == 'cf-access-client-id' ||
          lower == 'cf-access-client-secret' ||
          lower == 'user-agent';
    });
  cleanedHeaders['Cookie'] = session.cookie;
  if (session.userAgent.isNotEmpty) {
    cleanedHeaders['User-Agent'] = session.userAgent;
  }
  final upgradedUrl = upgradeSameHostHttpsUrl(hub.url, session.finalOrigin);
  await controller.updateHubAuth(
    hub.id,
    url: upgradedUrl,
    cfAccessClientId: '',
    cfAccessClientSecret: '',
    extraHeaders: cleanedHeaders,
  );
  if (context.mounted) {
    final s = AppStrings.of(context, controller);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          s.t(
            '인증이 갱신되었습니다. 이제 바로 메시지를 보낼 수 있습니다.',
            'Authentication refreshed. You can send messages now.',
          ),
        ),
      ),
    );
  }
  return true;
}

/// Always-available Hub Authentication & Re-Login bottom sheet.
/// Supports 1-tap Cloudflare/SSO WebView login plus Bearer token, Cloudflare
/// Service Token, and custom HTTP auth header editing.
Future<bool> showHubAuthSheet(
  BuildContext context,
  HubController controller,
  HubProfile hub, {
  AuthGateType? detectedGate,
}) async {
  final res = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _HubAuthSheet(
      controller: controller,
      hub: hub,
      detectedGate: detectedGate ?? controller.lastAuthGate,
    ),
  );
  return res == true;
}

class _HubAuthSheet extends StatefulWidget {
  const _HubAuthSheet({
    required this.controller,
    required this.hub,
    required this.detectedGate,
  });

  final HubController controller;
  final HubProfile hub;
  final AuthGateType detectedGate;

  @override
  State<_HubAuthSheet> createState() => _HubAuthSheetState();
}

class _HubAuthSheetState extends State<_HubAuthSheet> {
  late final TextEditingController _tokenCtrl;
  late final TextEditingController _cfIdCtrl;
  late final TextEditingController _cfSecretCtrl;
  late final TextEditingController _hdrNameCtrl;
  late final TextEditingController _hdrValCtrl;
  bool _saving = false;
  bool _webLoggingIn = false;
  bool _obscureToken = true;

  @override
  void initState() {
    super.initState();
    _tokenCtrl = TextEditingController(text: widget.hub.token);
    _cfIdCtrl = TextEditingController(text: widget.hub.cfAccessClientId);
    _cfSecretCtrl = TextEditingController(
      text: widget.hub.cfAccessClientSecret,
    );
    MapEntry<String, String>? customHdr;
    for (final e in widget.hub.extraHeaders.entries) {
      final low = e.key.toLowerCase();
      if (low != 'cookie' && low != 'user-agent') {
        customHdr = e;
        break;
      }
    }
    _hdrNameCtrl = TextEditingController(text: customHdr?.key ?? '');
    _hdrValCtrl = TextEditingController(text: customHdr?.value ?? '');
  }

  @override
  void dispose() {
    _tokenCtrl.dispose();
    _cfIdCtrl.dispose();
    _cfSecretCtrl.dispose();
    _hdrNameCtrl.dispose();
    _hdrValCtrl.dispose();
    super.dispose();
  }

  Future<void> _startWebLogin() async {
    if (_webLoggingIn || _saving) return;
    setState(() => _webLoggingIn = true);
    try {
      final ok = await runHubWebReauth(context, widget.controller, widget.hub);
      if (ok && mounted) {
        Navigator.of(context).pop(true);
      }
    } finally {
      if (mounted) setState(() => _webLoggingIn = false);
    }
  }

  Future<void> _saveManualAuth() async {
    if (_saving || _webLoggingIn) return;
    final s = AppStrings.of(context, widget.controller);
    setState(() => _saving = true);
    try {
      final nextHeaders = Map<String, String>.from(widget.hub.extraHeaders);
      final hdrName = _hdrNameCtrl.text.trim();
      final hdrVal = _hdrValCtrl.text.trim();
      if (hdrName.isNotEmpty && hdrVal.isNotEmpty) {
        nextHeaders[hdrName] = hdrVal;
      }
      final cfId = _cfIdCtrl.text.trim();
      final cfSecret = _cfSecretCtrl.text.trim();
      if (cfId.isNotEmpty && cfSecret.isNotEmpty) {
        nextHeaders.removeWhere((k, _) => k.toLowerCase() == 'cookie');
      }
      await widget.controller.updateHubAuth(
        widget.hub.id,
        token: _tokenCtrl.text.trim(),
        cfAccessClientId: cfId,
        cfAccessClientSecret: cfSecret,
        extraHeaders: nextHeaders,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t('인증 정보를 저장하고 다시 연결했습니다.', 'Saved auth settings and reconnected.'),
          ),
        ),
      );
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('인증 저장 실패: $e', 'Failed to save auth: $e'))),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final cs = Theme.of(context).colorScheme;
    final hasCookie = widget.hub.extraHeaders.keys.any(
      (k) => k.toLowerCase() == 'cookie',
    );
    final busy = _saving || _webLoggingIn;

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.lock_open_rounded, color: AppColors.teal),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.t('허브 인증 · 재로그인', 'Hub Auth & Re-Login'),
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        '${widget.hub.name} · ${widget.hub.url}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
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
                  onPressed: busy ? null : () => Navigator.of(context).pop(false),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (widget.controller.supportsInteractiveWebLogin) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.teal.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: AppColors.teal.withValues(alpha: 0.35),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t(
                        '🌐 웹 로그인 (Cloudflare Access · SSO)',
                        '🌐 Web Sign-In (Cloudflare Access · SSO)',
                      ),
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      hasCookie
                          ? s.t(
                              '저장된 웹 로그인 세션 쿠키가 있습니다. 만료되었거나 전송이 안 될 때 아래 버튼으로 다시 로그인하세요.',
                              'A web login cookie is saved. Tap below to refresh it if your session expired.',
                            )
                          : s.t(
                              'Cloudflare Access나 SSO 앞단 인증을 사용하는 허브라면 브라우저 화면으로 바로 로그인할 수 있습니다.',
                              'Sign in via browser if your hub sits behind Cloudflare Access or SSO.',
                            ),
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurface.withValues(alpha: 0.72),
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        key: const ValueKey('hub-auth-web-login-btn'),
                        onPressed: busy ? null : _startWebLogin,
                        icon: _webLoggingIn
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.login_rounded, size: 18),
                        label: Text(
                          s.t(
                            '웹 로그인으로 인증 갱신',
                            'Refresh Auth via Web Sign-In',
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ],
            Text(
              s.t('🔑 허브 토큰 · 서비스 인증 직접 입력', '🔑 Direct Token & Service Auth'),
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('hub-auth-token-field'),
              controller: _tokenCtrl,
              obscureText: _obscureToken,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: s.t('허브 토큰 (HUB_TOKEN)', 'Hub Token (HUB_TOKEN)'),
                hintText: s.t('비워두면 토큰 없이 연결', 'Leave blank if not required'),
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscureToken
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                    size: 19,
                  ),
                  onPressed: () =>
                      setState(() => _obscureToken = !_obscureToken),
                ),
              ),
            ),
            const SizedBox(height: 10),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              initiallyExpanded:
                  widget.hub.cfAccessClientId.isNotEmpty ||
                  widget.detectedGate == AuthGateType.cloudflareAccess ||
                  widget.detectedGate == AuthGateType.customProxy,
              title: Text(
                s.t(
                  'Cloudflare Service Token / 커스텀 헤더 (선택)',
                  'Cloudflare Service Token / Custom Header (Optional)',
                ),
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              children: [
                TextField(
                  controller: _cfIdCtrl,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: 'CF-Access-Client-Id',
                    hintText: 'xxxxxxxx.access',
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _cfSecretCtrl,
                  obscureText: true,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: 'CF-Access-Client-Secret',
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _hdrNameCtrl,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: s.t('커스텀 인증 헤더 이름', 'Custom Auth Header Name'),
                    hintText: 'X-Proxy-Auth',
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _hdrValCtrl,
                  obscureText: true,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: s.t('커스텀 인증 헤더 값', 'Custom Auth Header Value'),
                  ),
                ),
                const SizedBox(height: 8),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: busy
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: Text(s.t('닫기', 'Close')),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: FilledButton.icon(
                    key: const ValueKey('hub-auth-save-btn'),
                    onPressed: busy ? null : _saveManualAuth,
                    icon: _saving
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.check, size: 18),
                    label: Text(s.t('저장 후 재연결', 'Save & Reconnect')),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
