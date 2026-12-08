import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';

LinkSafetyReason _reason(String code, String severity, String ko, String en) =>
    LinkSafetyReason(code: code, severity: severity, ko: ko, en: en);

String _cleanHost(String host) => host
    .trim()
    .toLowerCase()
    .replaceAll(RegExp(r'^\[|\]$'), '')
    .replaceAll(RegExp(r'\.$'), '');

bool _isRawIpHost(String host) {
  final h = _cleanHost(host);
  final parts = h.split('.');
  if (parts.length == 4 &&
      parts.every((part) {
        final n = int.tryParse(part);
        return n != null && n >= 0 && n <= 255;
      })) {
    return true;
  }
  return h.contains(':') && RegExp(r'^[0-9a-f:.]+$').hasMatch(h);
}

bool _isPrivateOrLoopbackHost(String host) {
  final h = _cleanHost(host);
  if (h.isEmpty ||
      h == 'localhost' ||
      h.endsWith('.localhost') ||
      h.endsWith('.local') ||
      h.endsWith('.internal') ||
      h == '::1' ||
      h == '::') {
    return true;
  }
  final v4Candidate = h.startsWith('::ffff:') ? h.substring(7) : h;
  final parts = v4Candidate.split('.');
  if (parts.length == 4) {
    final nums = parts.map(int.tryParse).toList();
    if (nums.every((n) => n != null && n >= 0 && n <= 255)) {
      final a = nums[0]!;
      final b = nums[1]!;
      return a == 0 ||
          a == 10 ||
          a == 127 ||
          (a == 100 && b >= 64 && b <= 127) ||
          (a == 169 && b == 254) ||
          (a == 172 && b >= 16 && b <= 31) ||
          (a == 192 && b == 168) ||
          a >= 224;
    }
  }
  if (h.contains(':')) {
    return h.startsWith('fc') ||
        h.startsWith('fd') ||
        RegExp(r'^fe[89ab]').hasMatch(h) ||
        h.startsWith('ff');
  }
  return false;
}

const _benignFileExtensions = {
  'md',
  'pdf',
  'txt',
  'py',
  'ts',
  'tsx',
  'js',
  'jsx',
  'json',
  'dart',
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'svg',
  'zip',
  'tar',
  'gz',
  'csv',
  'xlsx',
  'docx',
  'pptx',
  'html',
  'htm',
  'xml',
  'yaml',
  'yml',
  'toml',
  'log',
  'mp4',
  'mp3',
  'wav',
  'apk',
  'exe',
  'dmg',
  'pkg',
  'sh',
  'bat',
  'cmd',
  'ps1',
  'msi',
  'scr',
  'vbs',
  'jar',
};

String? _hostLooksLikeLabel(String label) {
  final trimmed = label.trim();
  if (trimmed.isEmpty) return null;
  if (RegExp(r'^https?://', caseSensitive: false).hasMatch(trimmed)) {
    final uri = Uri.tryParse(trimmed);
    final h = _cleanHost(uri?.host ?? '');
    return h.isEmpty ? null : h;
  }
  final fullMatch = RegExp(
    r'^(?:www\.)?([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.([A-Za-z]{2,}))(?::\d+)?(?:/\S*)?$',
  ).firstMatch(trimmed);
  if (fullMatch == null) return null;
  final tld = (fullMatch.group(2) ?? '').toLowerCase();
  if (_benignFileExtensions.contains(tld)) return null;
  return _cleanHost(fullMatch.group(1) ?? '');
}

bool _sameHostFamily(String a, String b) =>
    a == b || a.endsWith('.$b') || b.endsWith('.$a');

LinkSafetyResult assessLinkSafetyLocally(String rawUrl, {String? linkLabel}) {
  final url = rawUrl.trim();
  final uri = Uri.tryParse(url);
  final scheme = uri?.scheme.toLowerCase() ?? '';
  final host = _cleanHost(uri?.host ?? '');
  final reasons = <LinkSafetyReason>[];
  final isHttp = uri != null && (scheme == 'http' || scheme == 'https');

  if (!isHttp) {
    reasons.add(
      _reason(
        'unsafe_scheme',
        'danger',
        'http 또는 https가 아닌 주소는 바로 열 수 없습니다.',
        'Only HTTP or HTTPS links can be opened safely.',
      ),
    );
  } else {
    if (uri.userInfo.isNotEmpty) {
      reasons.add(
        _reason(
          'embedded_credentials',
          'danger',
          '주소에 사용자 정보가 숨겨져 있습니다.',
          'The URL contains embedded user information.',
        ),
      );
    }
    if (_isPrivateOrLoopbackHost(host)) {
      reasons.add(
        _reason(
          'private_host',
          'danger',
          '내부망 또는 이 기기의 로컬 주소입니다.',
          'This is a private network or local device address.',
        ),
      );
    }
    if (host.contains('xn--')) {
      reasons.add(
        _reason(
          'punycode_domain',
          'caution',
          '비슷한 문자를 이용한 punycode 도메인일 수 있습니다.',
          'This punycode domain may imitate another name.',
        ),
      );
    }
    final label = linkLabel?.trim() ?? '';
    final labelHost = label.isEmpty ? null : _hostLooksLikeLabel(label);
    if (labelHost != null &&
        host.isNotEmpty &&
        !_sameHostFamily(labelHost, host)) {
      reasons.add(
        _reason(
          'label_mismatch',
          'danger',
          '보이는 주소와 실제 연결 주소가 다릅니다.',
          'The visible label and the actual destination differ.',
        ),
      );
    }
    if (scheme == 'http') {
      reasons.add(
        _reason(
          'insecure_http',
          'caution',
          '암호화되지 않은 HTTP 연결입니다.',
          'This link uses unencrypted HTTP.',
        ),
      );
    }
    if (_isRawIpHost(host)) {
      reasons.add(
        _reason(
          'raw_ip_host',
          'caution',
          '도메인 이름 대신 IP 주소를 사용합니다.',
          'This link uses a raw IP address instead of a domain.',
        ),
      );
    }
    const shorteners = {
      'bit.ly',
      'tinyurl.com',
      't.co',
      'goo.gl',
      'is.gd',
      'cutt.ly',
      'rb.gy',
      'ow.ly',
      'buff.ly',
      'tiny.cc',
      'shorturl.at',
      'rebrand.ly',
      'han.gl',
      'me2.do',
      'vo.la',
      's.id',
      'naver.me',
      'me2.kr',
      'lnkd.in',
    };
    if (shorteners.contains(host)) {
      reasons.add(
        _reason(
          'url_shortener',
          'caution',
          '단축 URL이라 실제 목적지를 먼저 확인해야 합니다.',
          'This shortened URL hides its real destination.',
        ),
      );
    }
    const dangerousExts = [
      '.apk',
      '.exe',
      '.dmg',
      '.pkg',
      '.sh',
      '.bat',
      '.cmd',
      '.ps1',
      '.msi',
      '.scr',
      '.vbs',
      '.jar',
    ];
    final path = uri.path.toLowerCase();
    if (dangerousExts.any(path.endsWith)) {
      reasons.add(
        _reason(
          'executable_download',
          'danger',
          '실행 파일 또는 설치 파일로 연결됩니다.',
          'This link points to an executable or installer file.',
        ),
      );
    }
  }

  final risk = reasons.any((r) => r.severity == 'danger')
      ? 'danger'
      : reasons.isNotEmpty
      ? 'caution'
      : 'safe';
  return LinkSafetyResult(
    url: url,
    finalUrl: url,
    host: host,
    finalHost: host,
    scheme: scheme,
    risk: risk,
    reasons: reasons,
    probeStatus: 'local',
  );
}

int _riskRank(String risk) => switch (risk) {
  'danger' => 2,
  'caution' => 1,
  _ => 0,
};

LinkSafetyResult mergeLinkSafetyResults(
  LinkSafetyResult local,
  LinkSafetyResult live,
) {
  final mergedReasons = <LinkSafetyReason>[];
  final seenCodes = <String>{};
  for (final reason in [...live.reasons, ...local.reasons]) {
    final codeKey = reason.code.trim().toLowerCase();
    final key = codeKey.isNotEmpty
        ? codeKey
        : '${reason.severity}:${reason.ko}:${reason.en}';
    if (seenCodes.add(key)) mergedReasons.add(reason);
  }
  final risk = _riskRank(live.risk) > _riskRank(local.risk)
      ? live.risk
      : local.risk;
  return LinkSafetyResult(
    url: local.url,
    finalUrl: live.finalUrl.isNotEmpty ? live.finalUrl : local.finalUrl,
    host: local.host,
    finalHost: live.finalHost.isNotEmpty ? live.finalHost : local.finalHost,
    scheme: local.scheme,
    risk: risk,
    reasons: mergedReasons,
    redirectCount: live.redirectCount,
    httpStatus: live.httpStatus,
    contentType: live.contentType,
    probeStatus: live.probeStatus,
  );
}

LinkSafetyResult _mergeLinkSafety(
  LinkSafetyResult local,
  LinkSafetyResult live,
) => mergeLinkSafetyResults(local, live);

Future<void> showLinkSafetySheet(
  BuildContext context,
  HubController controller, {
  required String url,
  String? linkLabel,
  Future<bool> Function(Uri)? urlLauncher,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (sheetContext) => _LinkSafetySheetBody(
      controller: controller,
      url: url,
      linkLabel: linkLabel,
      urlLauncher: urlLauncher,
    ),
  );
}

class _LinkSafetySheetBody extends StatefulWidget {
  const _LinkSafetySheetBody({
    required this.controller,
    required this.url,
    this.linkLabel,
    this.urlLauncher,
  });

  final HubController controller;
  final String url;
  final String? linkLabel;
  final Future<bool> Function(Uri)? urlLauncher;

  @override
  State<_LinkSafetySheetBody> createState() => _LinkSafetySheetBodyState();
}

class _LinkSafetySheetBodyState extends State<_LinkSafetySheetBody> {
  late LinkSafetyResult _result = assessLinkSafetyLocally(
    widget.url,
    linkLabel: widget.linkLabel,
  );
  bool _opening = false;

  @override
  void initState() {
    super.initState();
    unawaited(_probeLive());
  }

  Future<void> _probeLive() async {
    final live = await widget.controller.checkLinkSafety(
      widget.url,
      label: widget.linkLabel,
    );
    if (!mounted || live == null) return;
    setState(() => _result = _mergeLinkSafety(_result, live));
  }

  Color _riskColor() => switch (_result.risk) {
    'danger' => AppColors.rose,
    'caution' => AppColors.amber,
    _ => AppColors.emerald,
  };

  String _riskLabel(AppStrings s) => switch (_result.risk) {
    'danger' => s.t('위험', 'Danger'),
    'caution' => s.t('주의', 'Caution'),
    _ => s.t('안전', 'Safe'),
  };

  Uri? _openableUri() {
    final raw = _result.finalUrl.trim().isNotEmpty
        ? _result.finalUrl.trim()
        : widget.url.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    return uri;
  }

  Future<void> _open() async {
    final uri = _openableUri();
    if (uri == null || _opening) return;
    setState(() => _opening = true);
    try {
      final launcher =
          widget.urlLauncher ??
          (target) => launchUrl(target, mode: LaunchMode.externalApplication);
      final opened = await launcher(uri);
      if (!mounted) return;
      if (opened) {
        Navigator.of(context).pop();
      }
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<void> _copy() async {
    final value = _result.finalUrl.trim().isNotEmpty
        ? _result.finalUrl.trim()
        : widget.url.trim();
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    final s = AppStrings.of(context, widget.controller);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(s.t('링크를 복사했습니다.', 'Link copied.'))));
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final color = _riskColor();
    final openUri = _openableUri();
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
            key: const ValueKey('link-safety-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      s.t('링크 안전 확인', 'Link Safety Check'),
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Container(
                    key: const ValueKey('link-safety-badge'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.13),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: color.withValues(alpha: 0.45)),
                    ),
                    child: Text(
                      _riskLabel(s),
                      style: TextStyle(
                        color: color,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              SelectableText(
                widget.url,
                style: const TextStyle(fontSize: 12.5, height: 1.35),
              ),
              if (_result.finalUrl != widget.url &&
                  _result.finalUrl.trim().isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  s.t('최종 연결 주소', 'Final destination'),
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: AppColors.darkMuted,
                  ),
                ),
                const SizedBox(height: 2),
                SelectableText(
                  _result.finalUrl,
                  style: const TextStyle(fontSize: 12, height: 1.35),
                ),
              ],
              if (widget.linkLabel?.trim().isNotEmpty == true) ...[
                const SizedBox(height: 8),
                Text(
                  s.t(
                    '표시된 텍스트: ${widget.linkLabel}',
                    'Shown as: ${widget.linkLabel}',
                  ),
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppColors.darkMuted,
                  ),
                ),
              ],
              const SizedBox(height: 12),
              if (_result.reasons.isEmpty)
                Text(
                  s.t(
                    '로컬 검사에서 특별한 위험 신호를 찾지 못했습니다.',
                    'No local warning signs were found.',
                  ),
                  style: const TextStyle(fontSize: 12, height: 1.35),
                )
              else
                for (final reason in _result.reasons)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          reason.severity == 'danger'
                              ? Icons.error_outline_rounded
                              : Icons.warning_amber_rounded,
                          size: 16,
                          color: reason.severity == 'danger'
                              ? AppColors.rose
                              : AppColors.amber,
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            s.t(reason.ko, reason.en),
                            style: const TextStyle(fontSize: 12, height: 1.35),
                          ),
                        ),
                      ],
                    ),
                  ),
              if (_result.httpStatus > 0 || _result.contentType.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  [
                    if (_result.httpStatus > 0) 'HTTP ${_result.httpStatus}',
                    if (_result.contentType.isNotEmpty) _result.contentType,
                  ].join(' · '),
                  style: const TextStyle(
                    fontSize: 11,
                    color: AppColors.darkMuted,
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      key: const ValueKey('link-safety-open-btn'),
                      onPressed: openUri == null || _opening ? null : _open,
                      icon: _opening
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.open_in_new_rounded, size: 16),
                      label: Text(s.t('열기', 'Open')),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    key: const ValueKey('link-safety-copy-btn'),
                    onPressed: _copy,
                    child: Text(s.t('복사', 'Copy')),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(s.t('취소', 'Cancel')),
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
