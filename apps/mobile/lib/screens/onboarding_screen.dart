import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../data/deploy_providers.dart';
import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../services/hub_api_client.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/hub_auth_sheet.dart';
import '../widgets/post_auth_connect_dialog.dart';
import 'chat_room_screen.dart';

/// Result of live inline URL validation on [OnboardingScreen].
class OnboardingUrlValidation {
  const OnboardingUrlValidation({
    required this.isEmpty,
    required this.isValid,
    required this.normalizedUrl,
    this.autoNormalized = false,
    this.error,
  });

  final bool isEmpty;
  final bool isValid;
  final String normalizedUrl;
  final bool autoNormalized;
  final String? error;
}

/// Validates and auto-normalizes a hub URL entered in [OnboardingScreen].
///
/// Bare hostnames (e.g. `hub.example.com`) are cleanly normalized to
/// `https://hub.example.com` (or `http://` for local addresses like
/// `localhost` / `127.0.0.1` / `192.168.*`), while unsupported schemes or
/// malformed hosts return an inline validation error.
OnboardingUrlValidation validateOnboardingHubUrl(String raw, AppStrings s) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return const OnboardingUrlValidation(
      isEmpty: true,
      isValid: false,
      normalizedUrl: '',
    );
  }
  if (RegExp(r'\s').hasMatch(trimmed)) {
    return OnboardingUrlValidation(
      isEmpty: false,
      isValid: false,
      normalizedUrl: '',
      error: s.t(
        '주소에 공백을 포함할 수 없습니다.',
        'Hub URL cannot contain spaces.',
      ),
    );
  }
  final schemeMatch = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*):').firstMatch(trimmed);
  final hasExplicitScheme = schemeMatch != null &&
      (trimmed.contains('://') ||
          !RegExp(r'^[a-zA-Z0-9.-]+:\d+(/|$)').hasMatch(trimmed));
  if (hasExplicitScheme) {
    final scheme = schemeMatch.group(1)!.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return OnboardingUrlValidation(
        isEmpty: false,
        isValid: false,
        normalizedUrl: '',
        error: s.t(
          'http:// 또는 https:// 주소만 지원합니다.',
          'Only http:// and https:// hub URLs are supported.',
        ),
      );
    }
  }

  final normalized = normalizeHubUrl(trimmed);
  final parsed = Uri.tryParse(normalized);
  if (parsed == null ||
      (parsed.scheme != 'http' && parsed.scheme != 'https') ||
      parsed.host.trim().isEmpty) {
    return OnboardingUrlValidation(
      isEmpty: false,
      isValid: false,
      normalizedUrl: '',
      error: s.t(
        '올바른 허브 주소(예: hub.example.com)를 입력해 주세요.',
        'Enter a valid hub address (e.g. hub.example.com).',
      ),
    );
  }

  final host = parsed.host.toLowerCase();
  final isIpOrLocal =
      host == 'localhost' ||
      RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host) ||
      host.contains(':');
  final hasValidDomainLabel =
      host.contains('.') &&
      !host.startsWith('.') &&
      !host.endsWith('.') &&
      !host.contains('..') &&
      RegExp(r'^[a-z0-9.-]+$').hasMatch(host);
  if (!isIpOrLocal && !hasValidDomainLabel) {
    return OnboardingUrlValidation(
      isEmpty: false,
      isValid: false,
      normalizedUrl: '',
      error: s.t(
        '도메인 형식을 확인해 주세요 (예: https://hub.example.com).',
        'Check the domain format (e.g. https://hub.example.com).',
      ),
    );
  }

  final lower = trimmed.toLowerCase();
  final autoNormalized =
      !lower.startsWith('http://') && !lower.startsWith('https://');
  return OnboardingUrlValidation(
    isEmpty: false,
    isValid: true,
    normalizedUrl: normalized,
    autoNormalized: autoNormalized,
  );
}

/// Sanitizes a failed connection test error before copying to the clipboard so
/// bearer tokens, cookies, proxy passwords, and service secrets are never
/// exposed.
String sanitizeConnectionErrorForCopy(
  String rawMessage, {
  String? hubUrl,
  String? token,
  String? cfSecret,
  String? basicPass,
  String? customHeaderValue,
}) {
  var sanitized = rawMessage.trim();
  final secrets = <String>[
    if (token != null) token.trim(),
    if (cfSecret != null) cfSecret.trim(),
    if (basicPass != null) basicPass.trim(),
    if (customHeaderValue != null) customHeaderValue.trim(),
  ];
  for (final secret in secrets) {
    if (secret.length >= 3) {
      sanitized = sanitized.replaceAll(secret, '[REDACTED]');
    }
  }
  sanitized = sanitized.replaceAll(
    RegExp(r'\b(Bearer|Basic)\s+[A-Za-z0-9\-._~+/=]+', caseSensitive: false),
    r'$1 [REDACTED]',
  );
  sanitized = sanitized.replaceAll(
    RegExp(r'(CF_Authorization\s*=\s*)[^\s;,\x27"]+', caseSensitive: false),
    r'$1[REDACTED]',
  );
  sanitized = sanitized.replaceAll(
    RegExp(
      r'(CF-Access-Client-Secret\s*[:=]\s*)[^\s;,\x27"]+',
      caseSensitive: false,
    ),
    r'$1[REDACTED]',
  );
  sanitized = sanitized.replaceAll(
    RegExp(
      r'\b(token|secret|password|apikey|api_key|cookie)\s*[:=]\s*[^\s&;,#\x27"]+',
      caseSensitive: false,
    ),
    r'$1=[REDACTED]',
  );

  final safeOrigin = () {
    final trimmedUrl = (hubUrl ?? '').trim();
    if (trimmedUrl.isEmpty) return '';
    final normalized = normalizeHubUrl(trimmedUrl);
    final uri = Uri.tryParse(normalized);
    if (uri == null || uri.host.isEmpty) return '';
    final port = uri.hasPort ? ':${uri.port}' : '';
    return '${uri.scheme}://${uri.host}$port';
  }();

  if (safeOrigin.isNotEmpty) {
    return 'Hub: $safeOrigin\nError: $sanitized';
  }
  return sanitized;
}

class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({
    super.key,
    required this.controller,
    this.isModal = false,
    this.isPlayStoreBuild,
  });

  final HubController controller;
  final bool isModal;
  final bool? isPlayStoreBuild;

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final _urlCtrl = TextEditingController();
  final _tokenCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  final _cfIdCtrl = TextEditingController();
  final _cfSecretCtrl = TextEditingController();
  final _basicUserCtrl = TextEditingController();
  final _basicPassCtrl = TextEditingController();
  final _customHeaderNameCtrl = TextEditingController();
  final _customHeaderValueCtrl = TextEditingController();

  bool _obscureToken = true;
  bool _obscureCfSecret = true;
  bool _testing = false;
  bool _connecting = false;
  bool _webLoggingIn = false;
  bool _localShellWindows = false;
  bool _copiedLocalCmd = false;
  String _capturedCookie = '';
  String _capturedUserAgent = '';
  AuthGateType _detectedAuthGate = AuthGateType.none;
  ConnectionTestResult? _testResult;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    _urlCtrl.dispose();
    _tokenCtrl.dispose();
    _nameCtrl.dispose();
    _cfIdCtrl.dispose();
    _cfSecretCtrl.dispose();
    _basicUserCtrl.dispose();
    _basicPassCtrl.dispose();
    _customHeaderNameCtrl.dispose();
    _customHeaderValueCtrl.dispose();
    super.dispose();
  }

  Map<String, String> _collectExtraHeaders() {
    final headers = <String, String>{};
    if (_capturedCookie.trim().isNotEmpty) {
      headers['Cookie'] = _capturedCookie.trim();
    }
    if (_capturedUserAgent.trim().isNotEmpty) {
      headers['User-Agent'] = _capturedUserAgent.trim();
    }
    if (_detectedAuthGate == AuthGateType.basicAuth &&
        _basicUserCtrl.text.trim().isNotEmpty) {
      final creds = base64Encode(
        utf8.encode('${_basicUserCtrl.text.trim()}:${_basicPassCtrl.text}'),
      );
      final headerKey = _tokenCtrl.text.trim().isEmpty
          ? 'Authorization'
          : 'Proxy-Authorization';
      headers[headerKey] = 'Basic $creds';
    } else if (_detectedAuthGate == AuthGateType.customProxy) {
      final k = _customHeaderNameCtrl.text.trim();
      final v = _customHeaderValueCtrl.text.trim();
      if (k.isNotEmpty && v.isNotEmpty) {
        headers[k] = v;
      }
    }
    return headers;
  }

  Future<void> _launchWebLogin() async {
    final normalized = normalizeHubUrl(_urlCtrl.text);
    if (normalized.isEmpty) return;
    setState(() => _webLoggingIn = true);
    final session = await widget.controller.runInteractiveWebLoginSession(
      normalized,
    );
    if (!mounted) return;
    setState(() {
      _webLoggingIn = false;
      if (session != null && session.cookie.isNotEmpty) {
        _capturedCookie = session.cookie;
        _capturedUserAgent = session.userAgent;
        // Clear any Service Token fields so Cloudflare never ignores the fresh cookie.
        _cfIdCtrl.clear();
        _cfSecretCtrl.clear();
        if (session.finalOrigin.isNotEmpty) {
          final cur = Uri.tryParse(normalized);
          final fin = Uri.tryParse(session.finalOrigin);
          if (cur != null &&
              fin != null &&
              cur.scheme == 'http' &&
              fin.scheme == 'https' &&
              cur.host.toLowerCase() == fin.host.toLowerCase()) {
            _urlCtrl.text = cur
                .replace(scheme: 'https', port: fin.hasPort ? fin.port : null)
                .toString();
          }
        }
      }
    });
    if (session != null && session.cookie.isNotEmpty) {
      await _showPostAuthConnectFlow();
    }
  }

  Future<void> _showPostAuthConnectFlow() async {
    final normalized = normalizeHubUrl(_urlCtrl.text);
    if (normalized.isEmpty || !mounted) return;
    final connected = await showPostAuthConnectDialog(
      context: context,
      controller: widget.controller,
      hubUrl: normalized,
      isReconnect: false,
      runConnectionTest: () => widget.controller.testHubConnection(
        normalized,
        _tokenCtrl.text,
        cfAccessClientId: _cfIdCtrl.text,
        cfAccessClientSecret: _cfSecretCtrl.text,
        extraHeaders: _collectExtraHeaders(),
      ),
      onTestComplete: (res) {
        if (!mounted) return;
        setState(() {
          _testResult = res;
          if (res.authGate != AuthGateType.none) {
            _detectedAuthGate = res.authGate;
          }
        });
      },
      onConfirmConnect: () async {
        await widget.controller.addAndActivateHub(
          url: normalized,
          token: _tokenCtrl.text,
          name: _nameCtrl.text,
          cfAccessClientId: _cfIdCtrl.text,
          cfAccessClientSecret: _cfSecretCtrl.text,
          extraHeaders: _collectExtraHeaders(),
        );
      },
    );
    if (!mounted) return;
    if (connected == true && widget.isModal) {
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _runTest() async {
    final s = AppStrings.of(context, widget.controller);
    final validation = validateOnboardingHubUrl(_urlCtrl.text, s);
    if (!validation.isValid) {
      setState(() {
        _testResult = ConnectionTestResult(
          ok: false,
          message: validation.error ??
              s.t('허브 주소를 입력해 주세요.', 'Please enter a hub URL.'),
        );
      });
      return;
    }
    if (validation.autoNormalized) {
      _urlCtrl.text = validation.normalizedUrl;
    }
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final res = await widget.controller.testHubConnection(
      validation.normalizedUrl,
      _tokenCtrl.text,
      cfAccessClientId: _cfIdCtrl.text,
      cfAccessClientSecret: _cfSecretCtrl.text,
      extraHeaders: _collectExtraHeaders(),
    );
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = res;
      if (res.authGate != AuthGateType.none) {
        _detectedAuthGate = res.authGate;
      }
    });
  }

  Future<void> _connect() async {
    final s = AppStrings.of(context, widget.controller);
    final validation = validateOnboardingHubUrl(_urlCtrl.text, s);
    if (!validation.isValid) {
      setState(() {
        _testResult = ConnectionTestResult(
          ok: false,
          message: validation.error ??
              s.t('허브 주소를 입력해 주세요.', 'Please enter a hub URL.'),
        );
      });
      return;
    }
    final normalized = validation.normalizedUrl;
    if (validation.autoNormalized) {
      _urlCtrl.text = normalized;
    }
    setState(() {
      _connecting = true;
      _testResult = null;
    });
    final extraHeaders = _collectExtraHeaders();
    final check = await widget.controller.testHubConnection(
      normalized,
      _tokenCtrl.text,
      cfAccessClientId: _cfIdCtrl.text,
      cfAccessClientSecret: _cfSecretCtrl.text,
      extraHeaders: extraHeaders,
    );
    if (!mounted) return;
    if (!check.ok) {
      setState(() {
        _connecting = false;
        _testResult = check;
        if (check.authGate != AuthGateType.none) {
          _detectedAuthGate = check.authGate;
        }
      });
      return;
    }
    await widget.controller.addAndActivateHub(
      url: normalized,
      token: _tokenCtrl.text,
      name: _nameCtrl.text,
      cfAccessClientId: _cfIdCtrl.text,
      cfAccessClientSecret: _cfSecretCtrl.text,
      extraHeaders: extraHeaders,
    );
    if (!mounted) return;
    setState(() => _connecting = false);
    if (widget.isModal) {
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _copySanitizedTestError(AppStrings s) async {
    final res = _testResult;
    if (res == null || res.ok) return;
    final sanitized = sanitizeConnectionErrorForCopy(
      res.message,
      hubUrl: _urlCtrl.text,
      token: _tokenCtrl.text,
      cfSecret: _cfSecretCtrl.text,
      basicPass: _basicPassCtrl.text,
      customHeaderValue: _customHeaderValueCtrl.text,
    );
    await Clipboard.setData(ClipboardData(text: sanitized));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              '민감 정보를 제외한 오류 내용을 복사했습니다.',
              'Copied sanitized error details.',
            ),
          ),
        ),
      );
  }

  Future<void> _openAuthSheetForRecovery(AppStrings s) async {
    final normalized = normalizeHubUrl(_urlCtrl.text);
    final effectiveUrl =
        normalized.isNotEmpty ? normalized : 'https://hub.example.com';
    HubProfile? matched;
    for (final h in widget.controller.hubs) {
      if (normalizeHubUrl(h.url) == effectiveUrl) {
        matched = h;
        break;
      }
    }
    final targetHub = matched ??
        HubProfile(
          id: 'onboarding-recovery',
          name: _nameCtrl.text.trim().isNotEmpty
              ? _nameCtrl.text.trim()
              : deriveHubName(effectiveUrl),
          url: effectiveUrl,
          token: _tokenCtrl.text.trim(),
          cfAccessClientId: _cfIdCtrl.text.trim(),
          cfAccessClientSecret: _cfSecretCtrl.text.trim(),
          extraHeaders: _collectExtraHeaders(),
        );
    final saved = await showHubAuthSheet(
      context,
      widget.controller,
      targetHub,
      detectedGate: _detectedAuthGate,
    );
    if (!mounted || !saved) return;
    for (final h in widget.controller.hubs) {
      if (h.id == targetHub.id || normalizeHubUrl(h.url) == effectiveUrl) {
        setState(() {
          _tokenCtrl.text = h.token;
          _cfIdCtrl.text = h.cfAccessClientId;
          _cfSecretCtrl.text = h.cfAccessClientSecret;
        });
        break;
      }
    }
  }

  Future<void> _launchUrl(String url) async {
    final uri = Uri.parse(url);
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  String _localQuickstartCommand() {
    if (_localShellWindows) {
      return 'git clone https://github.com/insightflo/peers-bridge.git\n'
          'cd peers-bridge\n'
          '\$env:CLAUDE_PEERS_HOST = "0.0.0.0"\n'
          '\$env:CLAUDE_PEERS_HUB_TOKEN = "<YOUR_STRONG_TOKEN>"\n'
          'bun broker.remote-hub.ts';
    }
    return 'git clone https://github.com/insightflo/peers-bridge.git\n'
        'cd peers-bridge\n'
        'export CLAUDE_PEERS_HUB_TOKEN="\$(openssl rand -hex 24)"\n'
        'echo "Hub Token: \$CLAUDE_PEERS_HUB_TOKEN"\n'
        'CLAUDE_PEERS_HOST=0.0.0.0 bun broker.remote-hub.ts';
  }

  Future<void> _copyLocalCommand(AppStrings s) async {
    await Clipboard.setData(ClipboardData(text: _localQuickstartCommand()));
    if (!mounted) return;
    setState(() => _copiedLocalCmd = true);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          s.t('로컬 서버 실행 명령을 복사했습니다.', 'Copied local server command.'),
        ),
      ),
    );
  }

  void _applyLocalPreset(String url, String name, AppStrings s) {
    _urlCtrl.text = url;
    _nameCtrl.text = name;
    _tabController.animateTo(0);
    setState(() => _testResult = null);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          s.t(
            '프리셋 주소를 입력했습니다. 토큰을 입력하고 연결해 주세요.',
            'Preset URL filled in. Paste your token and tap Connect Hub.',
          ),
        ),
      ),
    );
  }

  Widget _buildStepStrip(ColorScheme cs, List<String> steps) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.primary.withValues(alpha: 0.25)),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (var i = 0; i < steps.length; i++) ...[
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 18,
                  height: 18,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.18),
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    '${i + 1}',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      color: cs.primary,
                    ),
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  steps[i],
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface.withValues(alpha: 0.86),
                  ),
                ),
              ],
            ),
            if (i < steps.length - 1)
              Icon(
                Icons.arrow_forward_ios,
                size: 10,
                color: cs.onSurface.withValues(alpha: 0.42),
              ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final s = AppStrings.of(context, widget.controller);
        return Scaffold(
          appBar: AppBar(
            title: Row(
              children: [
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: cs.primary.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Icon(Icons.hub_outlined, size: 18, color: cs.primary),
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'peers-bridge',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        s.t('허브 연결 · 원클릭 배포', 'Connect Hub · 1-Click Deploy'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.darkMuted,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            actions: [
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ActionChip(
                  key: const ValueKey('onboarding-language-toggle'),
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  label: Text(
                    s.isEnglish ? '🌐 한국어' : '🌐 EN',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  onPressed: () => widget.controller.setAppLanguage(
                    s.isEnglish ? AppLanguage.ko : AppLanguage.en,
                  ),
                ),
              ),
            ],
            bottom: TabBar(
              controller: _tabController,
              tabs: [
                Tab(text: s.t('허브 연결', 'Connect')),
                Tab(text: s.t('1클릭 배포', '1-Click Deploy')),
                Tab(text: s.t('로컬 서버', 'Local Server')),
              ],
            ),
          ),
          body: Column(
            children: [
              if (!(widget.isPlayStoreBuild ??
                      widget.controller.isPlayStoreBuild) &&
                  widget.controller.hasUpdateAlert &&
                  widget.controller.versionInfo?.latestRelease?.downloadUrl !=
                      null)
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: double.infinity,
                      color: AppColors.amber.withValues(alpha: 0.14),
                      padding: const EdgeInsets.fromLTRB(14, 6, 8, 6),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.system_update_alt,
                            size: 18,
                            color: AppColors.amber,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              widget.controller.appUpdating &&
                                      widget.controller.appUpdateStatus != null
                                  ? widget.controller.appUpdateStatus!
                                  : s.t(
                                      '새 앱 버전(v${widget.controller.versionInfo!.latestRelease!.label})이 출시되었습니다.',
                                      'New app version (v${widget.controller.versionInfo!.latestRelease!.label}) is available.',
                                    ),
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          TextButton(
                            onPressed: widget.controller.appUpdating
                                ? null
                                : () async {
                                    if (widget
                                        .controller
                                        .supportsInAppApkUpdate) {
                                      final res = await widget.controller
                                          .downloadAndInstallAppUpdate();
                                      if (!context.mounted) return;
                                      if (!res.fallbackToBrowser) {
                                        if (res.message.isNotEmpty) {
                                          ScaffoldMessenger.of(
                                            context,
                                          ).showSnackBar(
                                            SnackBar(
                                              content: Text(res.message),
                                            ),
                                          );
                                        }
                                        return;
                                      }
                                    }
                                    await _launchUrl(
                                      widget
                                          .controller
                                          .versionInfo!
                                          .latestRelease!
                                          .downloadUrl!,
                                    );
                                  },
                            child: Text(
                              widget.controller.appUpdating
                                  ? s.t('다운로드 중', 'Downloading')
                                  : s.t('지금 업데이트', 'Update now'),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (widget.controller.appUpdating)
                      LinearProgressIndicator(
                        minHeight: 3,
                        value: widget.controller.appUpdateProgress,
                        color: AppColors.amber,
                      ),
                  ],
                ),
              Expanded(
                child: TabBarView(
                  controller: _tabController,
                  children: [
                    _buildConnectTab(cs, s),
                    _buildDeployTab(cs, s),
                    _buildLocalTab(cs, s),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildConnectTab(ColorScheme cs, AppStrings s) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final urlValidation = validateOnboardingHubUrl(_urlCtrl.text, s);
    final roseFg = isDark ? AppColors.rose : AppColors.roseLightText;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
      children: [
        if (widget.controller.isDemoMode ||
            widget.controller.activeHub != null) ...[
          Container(
            key: const ValueKey('onboarding-hubbot-cta-card'),
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
            decoration: BoxDecoration(
              color: accentFg.withValues(alpha: isDark ? 0.12 : 0.08),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: accentFg.withValues(alpha: 0.34)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.t('허브봇과 시작하기', 'Start with HubBot'),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.2,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  s.t(
                    '허브에 연결된 기본 내장 AI가 봇 연결·업무·설정을 바로 안내합니다.',
                    'The built-in AI helps with bots, tasks and settings right away.',
                  ),
                  style: TextStyle(
                    fontSize: 11.8,
                    height: 1.35,
                    color: cs.onSurface.withValues(alpha: 0.72),
                  ),
                ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  key: const ValueKey('onboarding-hubbot-start-btn'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => ChatRoomScreen(
                          controller: widget.controller,
                          roomId: 'direct:hubbot',
                        ),
                      ),
                    );
                  },
                  icon: const Icon(Icons.smart_toy_outlined, size: 18),
                  label: Text(s.t('허브봇과 시작하기', 'Start with HubBot')),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
        ],
        Text(
          s.t('내 AI 봇 허브에 연결하세요', 'Connect to your AI Bot Hub'),
          style: Theme.of(
            context,
          ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 6),
        Text(
          s.t(
            '클라우드(Railway·Zeabur·Render 등)나 로컬 서버 주소를 입력하면 채팅방·업무 현황판·실시간 알림이 바로 연결됩니다.',
            'Enter your cloud (Railway, Zeabur, Render, etc.) or local hub URL to sync chats, task board, and live alerts.',
          ),
          style: TextStyle(color: cs.onSurface.withValues(alpha: 0.72)),
        ),
        const SizedBox(height: 14),
        TextField(
          key: const ValueKey('onboarding-url-field'),
          controller: _urlCtrl,
          keyboardType: TextInputType.url,
          autocorrect: false,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            labelText: s.t('허브 주소 (URL)', 'Hub URL'),
            hintText: 'https://your-hub.up.railway.app',
            prefixIcon: const Icon(Icons.link),
          ),
        ),
        if (!urlValidation.isEmpty && !urlValidation.isValid && urlValidation.error != null) ...[
          const SizedBox(height: 6),
          Row(
            key: const ValueKey('onboarding-url-validation-error'),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(Icons.error_outline, size: 15, color: roseFg),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  urlValidation.error!,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: roseFg,
                  ),
                ),
              ),
            ],
          ),
        ] else if (urlValidation.isValid && urlValidation.autoNormalized) ...[
          const SizedBox(height: 6),
          Row(
            key: const ValueKey('onboarding-url-normalized-hint'),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.auto_fix_high_rounded,
                  size: 15,
                  color: accentFg,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  s.t(
                    '연결 시 자동 보정: ${urlValidation.normalizedUrl}',
                    'Will connect as: ${urlValidation.normalizedUrl}',
                  ),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: accentFg,
                  ),
                ),
              ),
            ],
          ),
        ],
        const SizedBox(height: 10),
        TextField(
          controller: _tokenCtrl,
          obscureText: _obscureToken,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: s.t('허브 접속 토큰', 'Hub Access Token'),
            hintText: s.t(
              '로컬 무인증 테스트 시 비워 두기 가능',
              'Optional for unauthenticated local hubs',
            ),
            prefixIcon: const Icon(Icons.key_outlined),
            suffixIcon: IconButton(
              onPressed: () => setState(() => _obscureToken = !_obscureToken),
              icon: Icon(
                _obscureToken ? Icons.visibility_off : Icons.visibility,
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _nameCtrl,
          decoration: InputDecoration(
            labelText: s.t('허브 별칭 (선택)', 'Hub Alias (Optional)'),
            hintText: s.t('예: 메인 허브, 회사 서버', 'e.g. Main Hub, Work Server'),
            prefixIcon: const Icon(Icons.label_outline),
          ),
        ),
        if (_detectedAuthGate != AuthGateType.none) ...[
          const SizedBox(height: 12),
          _buildDetectedServiceAuthCard(cs, s),
        ],
        if (_testResult != null) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: (_testResult!.ok ? AppColors.emerald : AppColors.rose)
                  .withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: (_testResult!.ok ? AppColors.emerald : AppColors.rose)
                    .withValues(alpha: 0.5),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      _testResult!.ok
                          ? Icons.check_circle
                          : Icons.error_outline,
                      color: _testResult!.ok
                          ? AppColors.emerald
                          : AppColors.rose,
                      size: 20,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _testResult!.message,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ],
                ),
                if (_testResult!.ok) ...[
                  const SizedBox(height: 10),
                  FilledButton.icon(
                    key: const ValueKey('test-result-connect-now-btn'),
                    onPressed: _connecting ? null : _connect,
                    icon: _connecting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.rocket_launch_rounded, size: 17),
                    label: Text(s.t('🚀 바로 연결하기', '🚀 Connect Now')),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      backgroundColor: AppColors.emerald,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                  ),
                ] else ...[
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      Semantics(
                        button: true,
                        label: s.t('오류 내용 복사', 'Copy sanitized error details'),
                        child: OutlinedButton.icon(
                          key: const ValueKey('onboarding-copy-error-btn'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          onPressed: () => _copySanitizedTestError(s),
                          icon: const Icon(Icons.copy_rounded, size: 16),
                          label: Text(s.t('오류 복사', 'Copy Error')),
                        ),
                      ),
                      Semantics(
                        button: true,
                        label: s.t('허브 인증 시트 열기', 'Open Hub Auth Sheet'),
                        child: FilledButton.tonalIcon(
                          key: const ValueKey('onboarding-open-auth-sheet-btn'),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          onPressed: () => _openAuthSheetForRecovery(s),
                          icon: const Icon(Icons.vpn_key_outlined, size: 16),
                          label: Text(s.t('인증 시트 열기', 'Open Auth Sheet')),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _testing || _connecting ? null : _runTest,
                icon: _testing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.wifi_tethering),
                label: Text(s.t('연결 테스트', 'Test Connection')),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              flex: 2,
              child: FilledButton.icon(
                onPressed: _connecting ? null : _connect,
                icon: _connecting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.bolt),
                label: Text(s.t('허브 연결하기', 'Connect Hub')),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 24),
        Card(
          child: ListTile(
            leading: Icon(Icons.rocket_launch_outlined, color: cs.primary),
            title: Text(s.t('아직 허브 서버가 없으신가요?', 'Need a hub server?')),
            subtitle: Text(
              s.t(
                '1클릭 배포 탭에서 1분 만에 나만의 클라우드 허브를 띄울 수 있습니다.',
                'Deploy your own cloud hub in 1 minute from the 1-Click Deploy tab.',
              ),
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _tabController.animateTo(1),
          ),
        ),
        const SizedBox(height: 10),
        Card(
          key: const Key('onboarding-demo-card'),
          child: ListTile(
            key: const Key('onboarding-demo-btn'),
            leading: const Icon(
              Icons.play_circle_outline,
              color: AppColors.teal,
            ),
            title: Text(s.t('데모 허브 체험하기', 'Try Interactive Demo')),
            subtitle: Text(
              s.t(
                '서버 없이 샘플 AI 봇·대화방·업무 현황판을 바로 둘러볼 수 있습니다.',
                'Explore sample AI bots, chat rooms, and task board right away — no server required.',
              ),
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _connecting
                ? null
                : () async {
                    setState(() => _connecting = true);
                    try {
                      await widget.controller.enterDemoMode();
                    } finally {
                      if (mounted) setState(() => _connecting = false);
                    }
                  },
          ),
        ),
      ],
    );
  }

  Widget _buildDetectedServiceAuthCard(ColorScheme cs, AppStrings s) {
    final (title, guide) = switch (_detectedAuthGate) {
      AuthGateType.cloudflareAccess => (
        s.t('🔐 Cloudflare Access 인증 감지됨', '🔐 Cloudflare Access Detected'),
        s.t(
          '아래 버튼으로 Cloudflare 로그인 화면에서 바로 인증하거나, Service Token을 직접 입력할 수 있습니다.',
          'Sign in via Cloudflare below or enter a Service Token manually.',
        ),
      ),
      AuthGateType.basicAuth => (
        s.t('🔐 HTTP Basic 프록시 인증 감지됨', '🔐 HTTP Basic Proxy Auth Detected'),
        s.t(
          '리버스 프록시(Nginx/Caddy)에 설정된 아이디와 비밀번호를 입력하세요.',
          'Enter the username and password configured on your reverse proxy.',
        ),
      ),
      AuthGateType.customProxy => (
        s.t('🔐 외부 프록시 / SSO 인증 감지됨', '🔐 Proxy / SSO Auth Detected'),
        s.t(
          '로그인 화면에서 바로 인증하거나, 통과용 HTTP 헤더를 직접 입력할 수 있습니다.',
          'Sign in via the browser or enter an auth HTTP header manually.',
        ),
      ),
      AuthGateType.none => ('', ''),
    };
    final canWebLogin =
        (_detectedAuthGate == AuthGateType.cloudflareAccess ||
            _detectedAuthGate == AuthGateType.customProxy) &&
        widget.controller.supportsInteractiveWebLogin;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.amber.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.amber.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              color: AppColors.amber,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            guide,
            style: TextStyle(
              fontSize: 12,
              color: cs.onSurface.withValues(alpha: 0.78),
            ),
          ),
          if (canWebLogin) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _webLoggingIn ? null : _launchWebLogin,
                icon: _webLoggingIn
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.login),
                label: Text(
                  _detectedAuthGate == AuthGateType.cloudflareAccess
                      ? (_capturedCookie.isNotEmpty
                            ? s.t(
                                'Cloudflare 다시 로그인',
                                'Sign in to Cloudflare again',
                              )
                            : s.t(
                                'Cloudflare 로그인 화면 열기',
                                'Open Cloudflare Login',
                              ))
                      : s.t('서비스 로그인 화면 열기', 'Open Service Login'),
                ),
              ),
            ),
            if (_capturedCookie.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                s.t(
                  '✅ 로그인 세션이 저장되었습니다. 연결하기를 눌러주세요.',
                  '✅ Login session saved. Tap Connect Hub to continue.',
                ),
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.emerald,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
            const SizedBox(height: 10),
            Text(
              s.t('또는 수동 입력 (선택)', 'Or enter manually (optional)'),
              style: TextStyle(
                fontSize: 11.5,
                color: cs.onSurface.withValues(alpha: 0.65),
              ),
            ),
          ],
          const SizedBox(height: 10),
          if (_detectedAuthGate == AuthGateType.cloudflareAccess) ...[
            TextField(
              controller: _cfIdCtrl,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'CF-Access-Client-Id',
                hintText: 'xxxxxxxx.access',
                prefixIcon: Icon(Icons.shield_outlined),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _cfSecretCtrl,
              obscureText: _obscureCfSecret,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: 'CF-Access-Client-Secret',
                prefixIcon: const Icon(Icons.vpn_key_outlined),
                suffixIcon: IconButton(
                  onPressed: () =>
                      setState(() => _obscureCfSecret = !_obscureCfSecret),
                  icon: Icon(
                    _obscureCfSecret ? Icons.visibility_off : Icons.visibility,
                  ),
                ),
              ),
            ),
          ] else if (_detectedAuthGate == AuthGateType.basicAuth) ...[
            TextField(
              controller: _basicUserCtrl,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: s.t('프록시 아이디', 'Proxy Username'),
                prefixIcon: const Icon(Icons.person_outline),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _basicPassCtrl,
              obscureText: true,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: s.t('프록시 비밀번호', 'Proxy Password'),
                prefixIcon: const Icon(Icons.lock_outline),
              ),
            ),
          ] else if (_detectedAuthGate == AuthGateType.customProxy) ...[
            TextField(
              controller: _customHeaderNameCtrl,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: s.t('인증 헤더 이름', 'Auth Header Name'),
                hintText: s.t(
                  '예: X-Auth-Token 또는 Cookie',
                  'e.g. X-Auth-Token or Cookie',
                ),
                prefixIcon: const Icon(Icons.http),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _customHeaderValueCtrl,
              obscureText: true,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: s.t('인증 헤더 값', 'Auth Header Value'),
                prefixIcon: const Icon(Icons.lock_outline),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDeployTab(ColorScheme cs, AppStrings s) {
    final isEn = s.isEnglish;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _buildStepStrip(cs, [
          s.t('클라우드 배포', 'Deploy Cloud'),
          s.t('URL·토큰 복사', 'Copy URL & Token'),
          s.t('앱에 입력', 'Paste in App'),
        ]),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
          child: Text(
            s.t(
              '원하는 클라우드를 고르면 브라우저에서 바로 1클릭 배포가 열립니다. 배포 후 생성된 주소와 토큰을 "허브 연결" 탭에 붙여넣으세요.',
              'Pick a cloud provider to launch 1-click deploy in your browser, then paste the URL and token into the Connect tab.',
            ),
            style: TextStyle(
              fontSize: 13,
              color: cs.onSurface.withValues(alpha: 0.78),
            ),
          ),
        ),
        for (final p in kDeployProviders)
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        p.name,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          p.badgeFor(isEn),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: cs.primary,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    p.costTagFor(isEn),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: cs.secondary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    p.summaryFor(isEn),
                    style: TextStyle(
                      fontSize: 13,
                      color: cs.onSurface.withValues(alpha: 0.8),
                    ),
                  ),
                  const SizedBox(height: 10),
                  for (var i = 0; i < p.stepsFor(isEn).length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 5),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            width: 18,
                            height: 18,
                            margin: const EdgeInsets.only(top: 1, right: 7),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: cs.onSurface.withValues(alpha: 0.09),
                              shape: BoxShape.circle,
                            ),
                            child: Text(
                              '${i + 1}',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: cs.onSurface.withValues(alpha: 0.78),
                              ),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              p.stepsFor(isEn)[i],
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.35,
                                color: cs.onSurface.withValues(alpha: 0.75),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: () => _launchUrl(p.deployUrl),
                          icon: const Icon(Icons.open_in_new, size: 17),
                          label: Text(
                            s.t('${p.name} 1클릭 배포 열기', 'Deploy on ${p.name}'),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton(
                        onPressed: () => _tabController.animateTo(0),
                        child: Text(s.t('주소 입력', 'Enter URL')),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildLocalTab(ColorScheme cs, AppStrings s) {
    final quickstartCmd = _localQuickstartCommand();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Container(
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppColors.teal.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppColors.teal.withValues(alpha: 0.28)),
          ),
          child: Text(
            s.t(
              '클라우드 1클릭 배포를 쓰면 터미널 작업이 필요 없습니다. 내 PC에서 직접 허브를 띄울 때만 사용하세요.',
              'Cloud 1-click deploy requires no terminal setup. Use this tab only when self-hosting on your PC.',
            ),
            style: TextStyle(
              fontSize: 12.5,
              height: 1.4,
              color: cs.onSurface.withValues(alpha: 0.78),
            ),
          ),
        ),
        _buildStepStrip(cs, [
          s.t('PC에서 실행', 'Run on PC'),
          s.t('주소 프리셋 선택', 'Pick URL Preset'),
          s.t('토큰 입력·연결', 'Paste Token'),
        ]),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.t(
                    '1. 내 PC에서 30초 로컬 서버 실행',
                    '1. Run Local Server on Your PC (30s)',
                  ),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ChoiceChip(
                      key: const ValueKey('local-shell-unix'),
                      label: const Text('macOS / Linux'),
                      selected: !_localShellWindows,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => setState(() {
                        _localShellWindows = false;
                        _copiedLocalCmd = false;
                      }),
                    ),
                    ChoiceChip(
                      key: const ValueKey('local-shell-windows'),
                      label: const Text('Windows PowerShell'),
                      selected: _localShellWindows,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => setState(() {
                        _localShellWindows = true;
                        _copiedLocalCmd = false;
                      }),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.darkBg,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppColors.darkBorder),
                  ),
                  child: SelectableText(
                    quickstartCmd,
                    key: const ValueKey('local-quickstart-cmd'),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      height: 1.45,
                      color: AppColors.teal,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.tonalIcon(
                    key: const ValueKey('local-quickstart-copy-btn'),
                    onPressed: () => _copyLocalCommand(s),
                    icon: Icon(
                      _copiedLocalCmd ? Icons.check : Icons.copy,
                      size: 16,
                    ),
                    label: Text(
                      _copiedLocalCmd
                          ? s.t('명령 복사 완료', 'Command Copied')
                          : s.t('실행 명령 복사', 'Copy Command'),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  s.t(
                    'macOS/Linux는 openssl로 강한 랜덤 토큰을 자동 생성합니다. Windows PowerShell에서는 위 탭을 전환해 \$env:CLAUDE_PEERS_HUB_TOKEN="<YOUR_STRONG_TOKEN>" 형식으로 실행하세요.',
                    'macOS/Linux auto-generates a strong random token with openssl. On Windows PowerShell, switch the shell tab above to use \$env:CLAUDE_PEERS_HUB_TOKEN="<YOUR_STRONG_TOKEN>".',
                  ),
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: cs.onSurface.withValues(alpha: 0.72),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  s.t(
                    '외출 중에도 안전하게 붙으려면 PC에서 tailscale serve --bg 7899 또는 cloudflared tunnel --url http://127.0.0.1:7899 을 실행하세요.',
                    'For secure remote access, run tailscale serve --bg 7899 or cloudflared tunnel --url http://127.0.0.1:7899 on your PC.',
                  ),
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: cs.onSurface.withValues(alpha: 0.72),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          child: Text(
            s.t(
              '2. 빠른 주소 프리셋 (탭하면 연결 화면으로 이동)',
              '2. Quick URL Presets (tap to prefill)',
            ),
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
          ),
        ),
        Card(
          child: ListTile(
            leading: const Icon(Icons.phone_android),
            title: Text(
              s.t('Android 에뮬레이터 → 호스트 PC', 'Android Emulator → Host PC'),
            ),
            subtitle: const Text('http://10.0.2.2:7899'),
            trailing: const Icon(Icons.arrow_forward),
            onTap: () => _applyLocalPreset(
              'http://10.0.2.2:7899',
              'Local Emulator Hub',
              s,
            ),
          ),
        ),
        const SizedBox(height: 8),
        Card(
          child: ListTile(
            leading: const Icon(Icons.wifi),
            title: Text(s.t('같은 Wi-Fi (LAN IP)', 'Same Wi-Fi (LAN IP)')),
            subtitle: Text(
              s.t(
                'http://192.168.0.10:7899 (PC IP로 수정)',
                'http://192.168.0.10:7899 (replace with your PC IP)',
              ),
            ),
            trailing: const Icon(Icons.arrow_forward),
            onTap: () => _applyLocalPreset(
              'http://192.168.0.10:7899',
              'Home LAN Hub',
              s,
            ),
          ),
        ),
        const SizedBox(height: 8),
        Card(
          child: ListTile(
            leading: const Icon(Icons.shield_outlined),
            title: Text(
              s.t(
                'Tailscale Serve (개인 HTTPS)',
                'Tailscale Serve (Private HTTPS)',
              ),
            ),
            subtitle: Text(
              s.t(
                'https://<호스트>.<테일넷>.ts.net',
                'https://<host>.<tailnet>.ts.net',
              ),
            ),
            trailing: const Icon(Icons.arrow_forward),
            onTap: () => _applyLocalPreset('https://', 'Tailscale Hub', s),
          ),
        ),
      ],
    );
  }
}
