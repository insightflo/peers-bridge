import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../services/hub_api_client.dart';
import '../services/notification_service.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/hub_auth_sheet.dart';
import '../widgets/telephony_settings_sheet.dart';
import '../widgets/voice_settings_sheet.dart';
import 'onboarding_screen.dart';

const String kOnboardingDismissedPrefKey = 'peers_bridge.onboardingDismissed';

/// Strictly allowlisted local UI preference keys eligible for JSON backup and
/// restore. Hub credentials/tokens (`peers_bridge.hubs.v1`, etc.) are
/// intentionally excluded.
const Set<String> kBackupAllowlistedPrefKeys = <String>{
  'peers_bridge.theme_mode.v1',
  'peers_bridge.fontScale',
  'peers_bridge.defaultTab',
  'peers_bridge.soundEnabled',
  'peers_bridge.hapticsEnabled',
  'peers_bridge.chatDensity',
  'peers_bridge.language.v1',
  'peers_bridge.notif_enabled.v1',
  'peers_bridge.bg_alerts_enabled.v1',
  'peers_bridge.voice_engine.v1',
  'peers_bridge.auto_read_tts.v1',
  'peers_bridge.quietHours',
  'peers_bridge.onboardingDismissed',
  'peers_bridge.pinnedRooms',
  'peers_bridge.roomFolders',
  'peers_bridge.boardView',
  'peers_bridge.boardGroupBy',
  'peers_bridge.boardAnalyticsOpen',
  'peers_bridge.taskTemplates',
  'peers_bridge.peersGroupByHost',
  'peers_bridge.cmdRecent',
};

class HubPairingPayload {
  const HubPairingPayload({
    required this.url,
    this.name = '',
    this.token = '',
  });

  final String url;
  final String name;
  final String token;
}

class HubPairingParseResult {
  const HubPairingParseResult.ok(this.payload) : error = null;
  const HubPairingParseResult.err(this.error) : payload = null;

  final HubPairingPayload? payload;
  final String? error;
  bool get ok => payload != null;
}

/// Parses a `#fragment`-only pairing deep link (e.g.
/// `peersbridge://pair#url=https%3A%2F%2Fhub.example&name=Main&token=abc`).
///
/// Strictly rejects any `?token=` query parameter to prevent token leakage in
/// HTTP server logs, browser history, or proxy referrers.
HubPairingParseResult parseHubPairingFragmentUri(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return const HubPairingParseResult.err('Pairing link is empty.');
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null) {
    return const HubPairingParseResult.err('Invalid pairing URI format.');
  }
  final hasQueryToken =
      uri.queryParameters.keys.any((k) => k.toLowerCase() == 'token') ||
      RegExp(r'(?:^|&)token=', caseSensitive: false).hasMatch(uri.query);
  if (hasQueryToken) {
    return const HubPairingParseResult.err(
      'Security error: ?token= query parameters are rejected. Use #fragment pairing links only.',
    );
  }
  final fragment = uri.fragment.trim();
  if (fragment.isEmpty) {
    return const HubPairingParseResult.err(
      'Missing #fragment payload (expected #url=...&name=...&token=...).',
    );
  }
  final Map<String, String> params;
  try {
    params = Uri.splitQueryString(fragment);
  } catch (_) {
    return const HubPairingParseResult.err('Malformed #fragment payload.');
  }
  final rawUrl = (params['url'] ?? '').trim();
  if (rawUrl.isEmpty) {
    return const HubPairingParseResult.err('Missing hub url in #fragment.');
  }
  final parsedHub = Uri.tryParse(rawUrl);
  if (parsedHub == null ||
      (parsedHub.scheme != 'http' && parsedHub.scheme != 'https') ||
      parsedHub.host.trim().isEmpty) {
    return const HubPairingParseResult.err(
      'Hub url must be a valid http:// or https:// address.',
    );
  }
  final normalizedUrl = normalizeHubUrl(rawUrl);
  final name = (params['name'] ?? '').trim();
  final token = (params['token'] ?? '').trim();
  return HubPairingParseResult.ok(
    HubPairingPayload(url: normalizedUrl, name: name, token: token),
  );
}

/// Builds a `#fragment`-only pairing URI so sensitive tokens never appear in
/// query strings.
String buildHubPairingFragmentUri({
  required String url,
  String name = '',
  String token = '',
  String scheme = 'peersbridge',
  String host = 'pair',
}) {
  final normalized = normalizeHubUrl(url);
  final params = <String, String>{
    'url': normalized,
    if (name.trim().isNotEmpty) 'name': name.trim(),
    if (token.trim().isNotEmpty) 'token': token.trim(),
  };
  final fragment = Uri(queryParameters: params).query;
  return '$scheme://$host#$fragment';
}

class PrefsImportResult {
  const PrefsImportResult({
    this.appliedCount = 0,
    this.skippedKeys = const <String>[],
    this.error,
  });

  final int appliedCount;
  final List<String> skippedKeys;
  final String? error;
  bool get ok => error == null;
}

/// Serializes strictly allowlisted `peers_bridge.*` local UI preferences to
/// formatted JSON.
String exportAllowlistedUiPrefsJson(SharedPreferences prefs) {
  final data = <String, dynamic>{};
  final sortedKeys = kBackupAllowlistedPrefKeys.toList()..sort();
  for (final key in sortedKeys) {
    if (!prefs.containsKey(key)) continue;
    final val = prefs.get(key);
    if (val is bool || val is int || val is double || val is String) {
      data[key] = val;
    } else if (val is List) {
      data[key] = val.map((e) => e.toString()).toList();
    }
  }
  return const JsonEncoder.withIndent('  ').convert({
    'schema': 'peers_bridge.ui_prefs.v1',
    'prefs': data,
  });
}

/// Validates and restores strictly allowlisted `peers_bridge.*` UI preference
/// keys from JSON into [prefs]. Non-allowlisted keys are ignored and reported.
Future<PrefsImportResult> importAllowlistedUiPrefsJson(
  SharedPreferences prefs,
  String rawJson,
) async {
  final trimmed = rawJson.trim();
  if (trimmed.isEmpty) {
    return const PrefsImportResult(error: 'Backup JSON is empty.');
  }
  dynamic decoded;
  try {
    decoded = jsonDecode(trimmed);
  } catch (_) {
    return const PrefsImportResult(error: 'Invalid JSON syntax.');
  }
  if (decoded is! Map) {
    return const PrefsImportResult(error: 'Backup JSON must be an object.');
  }
  final dynamic rawMap = decoded.containsKey('prefs') && decoded['prefs'] is Map
      ? decoded['prefs']
      : decoded;
  if (rawMap is! Map) {
    return const PrefsImportResult(error: 'Invalid prefs payload.');
  }

  var applied = 0;
  final skipped = <String>[];
  for (final entry in rawMap.entries) {
    final key = entry.key.toString().trim();
    if (!key.startsWith('peers_bridge.') ||
        !kBackupAllowlistedPrefKeys.contains(key)) {
      skipped.add(key);
      continue;
    }
    final val = entry.value;
    if (val is bool) {
      await prefs.setBool(key, val);
      applied++;
    } else if (val is int) {
      await prefs.setInt(key, val);
      applied++;
    } else if (val is double) {
      await prefs.setDouble(key, val);
      applied++;
    } else if (val is String) {
      await prefs.setString(key, val);
      applied++;
    } else if (val is List) {
      await prefs.setStringList(
        key,
        val.map((e) => e.toString()).toList(growable: false),
      );
      applied++;
    } else {
      skipped.add(key);
    }
  }
  if (applied == 0) {
    return PrefsImportResult(
      skippedKeys: skipped,
      error: 'No valid allowlisted peers_bridge.* preferences found.',
    );
  }
  return PrefsImportResult(appliedCount: applied, skippedKeys: skipped);
}

String _formatHourLabel(int hour) => '${hour.clamp(0, 23).toString().padLeft(2, '0')}:00';

/// Opens [uri] in an external application. Injectable so widget tests can
/// capture the URL without going through platform channels.
typedef UrlLauncher = Future<bool> Function(Uri uri);

Future<bool> _defaultLaunchExternal(Uri uri) =>
    launchUrl(uri, mode: LaunchMode.externalApplication);

class HubsTab extends StatefulWidget {
  const HubsTab({
    super.key,
    required this.controller,
    this.launcher,
    this.isPlayStoreBuild,
  });

  final HubController controller;
  final UrlLauncher? launcher;
  final bool? isPlayStoreBuild;

  @override
  State<HubsTab> createState() => _HubsTabState();
}

class _HubsTabState extends State<HubsTab> {
  bool _onboardingDismissed = false;
  bool _onboardingLoaded = false;

  HubController get controller => widget.controller;
  UrlLauncher get _launch => widget.launcher ?? _defaultLaunchExternal;
  bool get _isPlayStoreBuild =>
      widget.isPlayStoreBuild ?? controller.isPlayStoreBuild;

  @override
  void initState() {
    super.initState();
    _loadOnboardingState();
  }

  Future<void> _loadOnboardingState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final dismissed = prefs.getBool(kOnboardingDismissedPrefKey) ?? false;
      if (!mounted) return;
      setState(() {
        _onboardingDismissed = dismissed;
        _onboardingLoaded = true;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _onboardingLoaded = true);
    }
  }

  Future<void> _dismissOnboarding() async {
    setState(() => _onboardingDismissed = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(kOnboardingDismissedPrefKey, true);
    } catch (_) {}
  }

  Future<void> _openWebDashboard() async {
    final hub = controller.activeHub;
    if (hub == null) return;
    await _launch(Uri.parse('${hub.url}/dashboard'));
  }

  Future<void> _openPairingImportDialog(AppStrings s) async {
    final payload = await showDialog<HubPairingPayload>(
      context: context,
      builder: (_) => _PairingImportDialog(s: s),
    );
    if (payload == null || !mounted) return;
    await controller.addAndActivateHub(
      url: payload.url,
      name: payload.name.isEmpty ? null : payload.name,
      token: payload.token,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              '페어링 링크로 허브를 연결했습니다.',
              'Connected hub from pairing link.',
            ),
          ),
        ),
      );
  }

  Future<void> _openPairingShareDialog(AppStrings s, HubProfile hub) async {
    await showDialog<void>(
      context: context,
      builder: (_) => _PairingShareDialog(s: s, hub: hub),
    );
  }

  Future<void> _exportUiPrefs(AppStrings s) async {
    final prefs = await SharedPreferences.getInstance();
    final json = exportAllowlistedUiPrefsJson(prefs);
    await Clipboard.setData(ClipboardData(text: json));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              'UI 환경설정 JSON을 클립보드에 복사했습니다.',
              'Copied UI preferences JSON to clipboard.',
            ),
          ),
        ),
      );
  }

  Future<void> _openImportUiPrefsDialog(AppStrings s) async {
    final result = await showDialog<PrefsImportResult>(
      context: context,
      builder: (_) => _PrefsBackupImportDialog(s: s),
    );
    if (result == null || !result.ok || !mounted) return;
    await controller.reloadPreferences();
    await _loadOnboardingState();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              'UI 설정 ${result.appliedCount}개 항목을 복원했습니다.',
              'Restored ${result.appliedCount} UI preference(s).',
            ),
          ),
        ),
      );
  }

  Future<void> _pickQuietHour(AppStrings s, {required bool isStart}) async {
    final current = isStart ? controller.quietStartHour : controller.quietEndHour;
    final selected = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('hubs-quiet-hour-dialog'),
        title: Text(
          isStart
              ? s.t('방해금지 시작 시각', 'Quiet Hours Start')
              : s.t('방해금지 종료 시각', 'Quiet Hours End'),
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        content: SizedBox(
          width: 300,
          child: SingleChildScrollView(
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (var h = 0; h < 24; h++)
                  ChoiceChip(
                    key: ValueKey('hubs-quiet-hour-$h'),
                    visualDensity: VisualDensity.standard,
                    materialTapTargetSize: MaterialTapTargetSize.padded,
                    showCheckmark: false,
                    shape: const StadiumBorder(),
                    label: Text(
                      _formatHourLabel(h),
                      style: const TextStyle(
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                    selected: h == current,
                    onSelected: (_) => Navigator.of(ctx).pop(h),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            style: TextButton.styleFrom(
              minimumSize: const Size(48, 48),
              visualDensity: VisualDensity.standard,
              tapTargetSize: MaterialTapTargetSize.padded,
            ),
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.t('닫기', 'Close')),
          ),
        ],
      ),
    );
    if (selected == null || !mounted) return;
    await controller.setQuietHours(
      startHour: isStart ? selected : null,
      endHour: isStart ? null : selected,
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = AppStrings.of(context, controller);
    final active = controller.activeHub;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 36),
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                s.t('저장된 허브', 'Saved Hubs'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.2,
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 6,
                ),
              ),
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) =>
                        OnboardingScreen(controller: controller, isModal: true),
                  ),
                );
              },
              icon: const Icon(Icons.add_rounded, size: 17),
              label: Text(
                s.t('허브 추가', 'Add Hub'),
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        for (final hub in controller.hubs)
          Card(
            margin: const EdgeInsets.only(bottom: 10),
            child: ListTile(
              leading: Icon(
                hub.id == active?.id ? Icons.check_circle : Icons.hub_outlined,
                color: hub.id == active?.id ? cs.primary : AppColors.darkMuted,
              ),
              title: Text(
                hub.name,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              subtitle: Text(
                hub.url,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (hub.id != '__demo_hub__')
                    IconButton(
                      key: ValueKey('hub-auth-btn-${hub.id}'),
                      tooltip: s.t('인증 · 재로그인', 'Auth & Re-Login'),
                      icon: Icon(
                        Icons.vpn_key_outlined,
                        color: (hub.id == active?.id && controller.needsReauth)
                            ? AppColors.amber
                            : cs.primary,
                      ),
                      onPressed: () =>
                          showHubAuthSheet(context, controller, hub),
                    ),
                  IconButton(
                    tooltip: s.t('삭제', 'Delete'),
                    icon: const Icon(
                      Icons.delete_outline,
                      color: AppColors.rose,
                    ),
                    onPressed: () => controller.removeHub(hub.id),
                  ),
                ],
              ),
              onTap: () => controller.selectHub(hub.id),
            ),
          ),
        if (active != null && !controller.isDemoMode) ...[
          const SizedBox(height: 6),
          Card(
            shape: controller.needsReauth
                ? RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: const BorderSide(color: AppColors.amber, width: 1.4),
                  )
                : null,
            child: ListTile(
              key: const ValueKey('hubs-reauth-tile'),
              leading: Icon(
                Icons.lock_open_rounded,
                color: controller.needsReauth ? AppColors.amber : cs.primary,
              ),
              title: Row(
                children: [
                  Expanded(
                    child: Text(
                      s.t('허브 인증 · 재로그인', 'Hub Auth & Re-Login'),
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  if (controller.needsReauth)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.amber.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        s.t('인증 필요', 'Auth needed'),
                        style: const TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: AppColors.amber,
                        ),
                      ),
                    ),
                ],
              ),
              subtitle: Text(
                s.t(
                  'Cloudflare 웹 로그인 · 허브 토큰 · 서비스 인증 갱신',
                  'Refresh Cloudflare web sign-in, hub token, or proxy auth',
                ),
                style: const TextStyle(fontSize: 12),
              ),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () => showHubAuthSheet(context, controller, active),
            ),
          ),
        ],
        if (active != null) ...[
          const SizedBox(height: 6),
          Card(
            child: ListTile(
              leading: Icon(Icons.open_in_browser, color: cs.secondary),
              title: Text(
                s.t(
                  '웹 대시보드 열기 (/dashboard)',
                  'Open Web Dashboard (/dashboard)',
                ),
              ),
              subtitle: Text('${active.url}/dashboard'),
              trailing: const Icon(Icons.open_in_new, size: 18),
              onTap: _openWebDashboard,
            ),
          ),
        ],
        const SizedBox(height: 6),
        Card(
          key: const ValueKey('hubs-pairing-card'),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.qr_code_2_rounded,
                      size: 18,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? AppColors.teal
                          : AppColors.chatUnreadLight,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        s.t('보안 페어링 링크 (#fragment)', 'Secure Pairing Link (#fragment)'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  s.t(
                    '토큰은 #fragment에만 포함되며 ?token= 쿼리 링크는 보안상 차단됩니다.',
                    'Tokens stay strictly inside #fragment; ?token= query links are rejected.',
                  ),
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).brightness == Brightness.dark
                        ? AppColors.darkSoft
                        : AppColors.slateLightText,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    Semantics(
                      button: true,
                      label: s.t('페어링 링크 붙여넣기', 'Import pairing link'),
                      child: Tooltip(
                        message: s.t('페어링 링크 가져오기', 'Import pairing link'),
                        child: FilledButton.tonalIcon(
                          key: const ValueKey('hubs-pairing-import-btn'),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          onPressed: () => _openPairingImportDialog(s),
                          icon: const Icon(Icons.link_rounded, size: 18),
                          label: Text(s.t('링크 가져오기', 'Import Link')),
                        ),
                      ),
                    ),
                    if (active != null && !controller.isDemoMode)
                      Semantics(
                        button: true,
                        label: s.t('현재 허브 페어링 링크 복사', 'Share active hub pairing link'),
                        child: Tooltip(
                          message: s.t('페어링 링크 공유/복사', 'Copy pairing link'),
                          child: OutlinedButton.icon(
                            key: const ValueKey('hubs-pairing-share-btn'),
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size(48, 48),
                              visualDensity: VisualDensity.standard,
                              tapTargetSize: MaterialTapTargetSize.padded,
                            ),
                            onPressed: () => _openPairingShareDialog(s, active),
                            icon: const Icon(Icons.share_outlined, size: 18),
                            label: Text(s.t('페어링 링크 공유', 'Share Link')),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (_onboardingLoaded && !_onboardingDismissed) ...[
          const SizedBox(height: 6),
          _buildOnboardingChecklistCard(context, s),
        ],
        const SizedBox(height: 12),
        Text(
          s.t('알림 · 푸시', 'Notifications & Push'),
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.2,
          ),
        ),
        const SizedBox(height: 8),
        Card(
          child: Column(
            children: [
              SwitchListTile(
                secondary: const Icon(
                  Icons.notifications_active_outlined,
                  size: 21,
                ),
                title: Text(
                  s.t('봇 답장 · 업무 알림', 'Bot Reply & Task Alerts'),
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  s.t(
                    '새 메시지·검토 업무 도착 시 알림 표시',
                    'Alert on new bot replies and review tasks',
                  ),
                  style: const TextStyle(fontSize: 12),
                ),
                value: controller.notificationsEnabled,
                onChanged: (v) async {
                  final ok = await controller.setNotificationsEnabled(v);
                  if (!ok && context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          s.t(
                            '기기 알림 권한이 필요합니다. 시스템 설정에서 허용해 주세요.',
                            'Notification permission is required. Please enable it in system settings.',
                          ),
                        ),
                        action: SnackBarAction(
                          label: s.t('권한 설정', 'Settings'),
                          onPressed: () =>
                              controller.openNotificationSettings(),
                        ),
                      ),
                    );
                  }
                },
              ),
              const Divider(height: 1, indent: 54),
              SwitchListTile(
                secondary: const Icon(Icons.sync_lock_outlined, size: 21),
                title: Text(
                  s.t(
                    '백그라운드 푸시 유지 (Android)',
                    'Background Push Service (Android)',
                  ),
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  s.t(
                    '앱을 닫아도 SSE 연결을 유지해 푸시 수신',
                    'Keep SSE connected so push arrives while closed',
                  ),
                  style: const TextStyle(fontSize: 12),
                ),
                value: controller.backgroundAlertsEnabled,
                onChanged: (v) async {
                  await controller.setBackgroundAlertsEnabled(v);
                  if (v && context.mounted) {
                    final perm = await controller.refreshPermissionStatus();
                    if (!context.mounted) return;
                    if (perm != null &&
                        (!perm.notificationsGranted ||
                            !perm.batteryOptimizationIgnored)) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          duration: const Duration(seconds: 5),
                          content: Text(
                            s.t(
                              '앱이 닫혀도 알림을 받으려면 알림 권한과 배터리 제한 해제를 허용해 주세요.',
                              'Allow Notifications and Unrestricted battery so alerts work while closed.',
                            ),
                          ),
                          action: SnackBarAction(
                            label: s.t('배터리 설정', 'Battery'),
                            onPressed: () => controller.openBatterySettings(),
                          ),
                        ),
                      );
                    }
                  }
                },
              ),
              const Divider(height: 1, indent: 54),
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      OutlinedButton.icon(
                        key: const ValueKey('hubs-open-notif-settings-btn'),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                        ),
                        onPressed: () => controller.openNotificationSettings(),
                        icon: Icon(
                          Icons.notifications_outlined,
                          size: 15,
                          color:
                              controller
                                      .permissionStatus
                                      ?.notificationsGranted ==
                                  false
                              ? AppColors.amber
                              : null,
                        ),
                        label: Text(
                          s.t('알림 권한', 'Notifications'),
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('hubs-open-battery-settings-btn'),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                        ),
                        onPressed: () => controller.openBatterySettings(),
                        icon: const Icon(
                          Icons.battery_charging_full_outlined,
                          size: 15,
                        ),
                        label: Text(
                          s.t('배터리 제한 해제', 'Unrestricted Battery'),
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('hubs-open-app-settings-btn'),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                        ),
                        onPressed: () => controller.openAppDetailsSettings(),
                        icon: const Icon(
                          Icons.admin_panel_settings_outlined,
                          size: 15,
                        ),
                        label: Text(
                          s.t('앱 권한 설정', 'App Permissions'),
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                dense: true,
                leading: const Icon(Icons.notification_add_outlined, size: 20),
                title: Text(
                  s.t('알림 테스트 보내기', 'Send Test Notification'),
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                trailing: const Icon(Icons.chevron_right_rounded, size: 18),
                onTap: () async {
                  await NotificationService.instance.showAlert(
                    title: 'peers-bridge',
                    body: s.t(
                      '모바일 알림이 정상적으로 작동하고 있습니다!',
                      'Mobile notifications are working properly!',
                    ),
                  );
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        Text(
          s.t('워크스페이스 환경설정', 'Workspace Preferences'),
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.2,
          ),
        ),
        const SizedBox(height: 8),
        Card(
          key: const ValueKey('hubs-workspace-prefs-card'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.home_outlined, size: 18),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            s.t('기본 시작 탭', 'Default Startup Tab'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Semantics(
                      label: s.t('기본 시작 탭 선택', 'Select default startup tab'),
                      child: Wrap(
                        key: const ValueKey('hubs-default-tab-selector'),
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (final tab in [
                            (0, s.t('채팅', 'Chats')),
                            (1, s.t('현황판', 'Board')),
                            (2, s.t('봇', 'Peers')),
                            (3, s.t('허브', 'Hubs')),
                          ])
                            ChoiceChip(
                              key: ValueKey('hubs-default-tab-${tab.$1}'),
                              visualDensity: VisualDensity.standard,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.padded,
                              showCheckmark: false,
                              shape: const StadiumBorder(),
                              label: Text(tab.$2),
                              selected: controller.defaultTabIndex == tab.$1,
                              onSelected: (_) =>
                                  controller.setDefaultTabIndex(tab.$1),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.view_agenda_outlined, size: 18),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            s.t('채팅 밀도', 'Chat Density'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: Semantics(
                        label: s.t('채팅 밀도 선택', 'Select chat density'),
                        child: SegmentedButton<String>(
                          key: const ValueKey('hubs-chat-density-selector'),
                          showSelectedIcon: false,
                          style: const ButtonStyle(
                            minimumSize: WidgetStatePropertyAll(Size(48, 48)),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                            padding: WidgetStatePropertyAll(
                              EdgeInsets.symmetric(horizontal: 6),
                            ),
                          ),
                          segments: [
                            ButtonSegment<String>(
                              value: 'comfortable',
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  s.t('여유롭게', 'Comfortable'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  softWrap: false,
                                ),
                              ),
                            ),
                            ButtonSegment<String>(
                              value: 'compact',
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  s.t('컴팩트', 'Compact'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  softWrap: false,
                                ),
                              ),
                            ),
                          ],
                          selected: {
                            controller.chatDensity == 'compact'
                                ? 'compact'
                                : 'comfortable',
                          },
                          onSelectionChanged: (sel) =>
                              controller.setChatDensity(sel.first),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.text_fields_rounded, size: 18),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            s.t('글자 크기', 'Font Size'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                        Text(
                          '${(controller.fontScale * 100).round()}%',
                          key: const ValueKey('hubs-font-scale-pct'),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: Theme.of(context).brightness ==
                                    Brightness.dark
                                ? AppColors.teal
                                : AppColors.chatUnreadLight,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: Semantics(
                        label: s.t('글자 크기 선택', 'Select font size scale'),
                        child: SegmentedButton<double>(
                          key: const ValueKey('hubs-font-scale-selector'),
                          showSelectedIcon: false,
                          style: const ButtonStyle(
                            minimumSize: WidgetStatePropertyAll(Size(48, 48)),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                            padding: WidgetStatePropertyAll(
                              EdgeInsets.symmetric(horizontal: 4),
                            ),
                          ),
                          segments: [
                            ButtonSegment<double>(
                              value: 0.9,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  s.t('작게', 'Small'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  softWrap: false,
                                ),
                              ),
                            ),
                            ButtonSegment<double>(
                              value: 1.0,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  s.t('기본', 'Default'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  softWrap: false,
                                ),
                              ),
                            ),
                            ButtonSegment<double>(
                              value: 1.15,
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  s.t('크게', 'Large'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  softWrap: false,
                                ),
                              ),
                            ),
                          ],
                          selected: {
                            controller.fontScale <= 0.95
                                ? 0.9
                                : (controller.fontScale >= 1.08 ? 1.15 : 1.0),
                          },
                          onSelectionChanged: (sel) =>
                              controller.setFontScale(sel.first),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              SwitchListTile(
                key: const ValueKey('hubs-sound-switch'),
                secondary: const Icon(Icons.volume_up_outlined, size: 21),
                title: Text(
                  s.t('알림 효과음', 'Sound Effects'),
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  s.t(
                    '새 메시지 및 작업 상태 변경 시 소리 재생',
                    'Play sounds on incoming alerts and task updates',
                  ),
                  style: const TextStyle(fontSize: 12),
                ),
                value: controller.soundEnabled,
                onChanged: (v) => controller.setSoundEnabled(v),
              ),
              const Divider(height: 1, indent: 54),
              SwitchListTile(
                key: const ValueKey('hubs-haptics-switch'),
                secondary: const Icon(Icons.vibration_outlined, size: 21),
                title: Text(
                  s.t('햅틱 진동 피드백', 'Haptic Feedback'),
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  s.t(
                    '주요 버튼 탭 및 상태 전환 시 가벼운 진동',
                    'Subtle tactile feedback on key taps and actions',
                  ),
                  style: const TextStyle(fontSize: 12),
                ),
                value: controller.hapticsEnabled,
                onChanged: (v) => controller.setHapticsEnabled(v),
              ),
              const Divider(height: 1, indent: 54),
              SwitchListTile(
                key: const ValueKey('hubs-quiet-hours-switch'),
                secondary: const Icon(Icons.bedtime_outlined, size: 21),
                title: Text(
                  s.t('방해금지 시간 (DND)', 'Quiet Hours (DND)'),
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  controller.quietHoursEnabled
                      ? s.t(
                          '${_formatHourLabel(controller.quietStartHour)} – ${_formatHourLabel(controller.quietEndHour)} 알림 일시 중지',
                          'Mute alerts ${_formatHourLabel(controller.quietStartHour)} – ${_formatHourLabel(controller.quietEndHour)}',
                        )
                      : s.t(
                          '야간 시간대 푸시 알림 일시 중지 (${_formatHourLabel(controller.quietStartHour)} – ${_formatHourLabel(controller.quietEndHour)})',
                          'Silence push alerts overnight (${_formatHourLabel(controller.quietStartHour)} – ${_formatHourLabel(controller.quietEndHour)})',
                        ),
                  style: const TextStyle(
                    fontSize: 12,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                value: controller.quietHoursEnabled,
                onChanged: (v) => controller.setQuietHours(enabled: v),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Semantics(
                      button: true,
                      label: s.t('방해금지 시작 시각 변경', 'Change quiet hours start'),
                      child: Tooltip(
                        message: s.t('시작 시각 선택', 'Select start hour'),
                        child: OutlinedButton.icon(
                          key: const ValueKey('hubs-quiet-start-btn'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          onPressed: () => _pickQuietHour(s, isStart: true),
                          icon: const Icon(Icons.nights_stay_outlined, size: 17),
                          label: Text(
                            s.t(
                              '시작 ${_formatHourLabel(controller.quietStartHour)}',
                              'Start ${_formatHourLabel(controller.quietStartHour)}',
                            ),
                            style: const TextStyle(
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: s.t('방해금지 종료 시각 변경', 'Change quiet hours end'),
                      child: Tooltip(
                        message: s.t('종료 시각 선택', 'Select end hour'),
                        child: OutlinedButton.icon(
                          key: const ValueKey('hubs-quiet-end-btn'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          onPressed: () => _pickQuietHour(s, isStart: false),
                          icon: const Icon(Icons.wb_twilight_outlined, size: 17),
                          label: Text(
                            s.t(
                              '종료 ${_formatHourLabel(controller.quietEndHour)}',
                              'End ${_formatHourLabel(controller.quietEndHour)}',
                            ),
                            style: const TextStyle(
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Card(
          key: const ValueKey('hubs-prefs-backup-card'),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.settings_backup_restore_rounded,
                      size: 18,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? AppColors.teal
                          : AppColors.chatUnreadLight,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        s.t('로컬 UI 설정 백업 · 복원', 'Local UI Prefs Backup & Restore'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  s.t(
                    '허용된 peers_bridge.* UI 설정만 JSON으로 내보내거나 복원합니다 (인증 토큰 제외).',
                    'Export or restore strictly allowlisted peers_bridge.* UI prefs as JSON (excludes auth tokens).',
                  ),
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).brightness == Brightness.dark
                        ? AppColors.darkSoft
                        : AppColors.slateLightText,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    Semantics(
                      button: true,
                      label: s.t('UI 설정 JSON 내보내기', 'Export UI preferences JSON'),
                      child: Tooltip(
                        message: s.t('JSON 복사', 'Copy JSON'),
                        child: FilledButton.tonalIcon(
                          key: const ValueKey('hubs-prefs-export-btn'),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          onPressed: () => _exportUiPrefs(s),
                          icon: const Icon(Icons.copy_all_outlined, size: 17),
                          label: Text(s.t('JSON 내보내기', 'Export JSON')),
                        ),
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: s.t('UI 설정 JSON 복원', 'Import UI preferences JSON'),
                      child: Tooltip(
                        message: s.t('JSON 붙여넣기 복원', 'Paste JSON to restore'),
                        child: OutlinedButton.icon(
                          key: const ValueKey('hubs-prefs-import-btn'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          onPressed: () => _openImportUiPrefsDialog(s),
                          icon: const Icon(Icons.download_outlined, size: 17),
                          label: Text(s.t('JSON 복원', 'Import JSON')),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 18),
        Text(
          s.t('앱 설정', 'App Settings'),
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.2,
          ),
        ),
        const SizedBox(height: 8),
        Card(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t('화면 테마', 'Theme'),
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<ThemeMode>(
                        showSelectedIcon: false,
                        style: const ButtonStyle(
                          padding: WidgetStatePropertyAll(
                            EdgeInsets.symmetric(horizontal: 4),
                          ),
                        ),
                        segments: [
                          ButtonSegment(
                            value: ThemeMode.dark,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.dark_mode, size: 15),
                                  const SizedBox(width: 4),
                                  Text(
                                    s.t('다크', 'Dark'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    softWrap: false,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          ButtonSegment(
                            value: ThemeMode.light,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.light_mode, size: 15),
                                  const SizedBox(width: 4),
                                  Text(
                                    s.t('라이트', 'Light'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    softWrap: false,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          ButtonSegment(
                            value: ThemeMode.system,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.brightness_auto, size: 15),
                                  const SizedBox(width: 4),
                                  Text(
                                    s.t('시스템', 'System'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    softWrap: false,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                        selected: {controller.themeMode},
                        onSelectionChanged: (s) =>
                            controller.setThemeMode(s.first),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.language_rounded, size: 18),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            s.t('언어 / Language', 'Language / 언어'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<AppLanguage>(
                        key: const ValueKey('hubs-language-selector'),
                        showSelectedIcon: false,
                        style: const ButtonStyle(
                          padding: WidgetStatePropertyAll(
                            EdgeInsets.symmetric(horizontal: 4),
                          ),
                        ),
                        segments: [
                          ButtonSegment(
                            value: AppLanguage.system,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                s.t('시스템', 'System'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                softWrap: false,
                              ),
                            ),
                          ),
                          const ButtonSegment(
                            value: AppLanguage.ko,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                '한국어',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                softWrap: false,
                              ),
                            ),
                          ),
                          const ButtonSegment(
                            value: AppLanguage.en,
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                'English',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                softWrap: false,
                              ),
                            ),
                          ),
                        ],
                        selected: {controller.appLanguage},
                        onSelectionChanged: (sel) =>
                            controller.setAppLanguage(sel.first),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: Icon(
                  Icons.record_voice_over_rounded,
                  color:
                      (controller.voiceConfig.hasCloudStt ||
                          controller.voiceConfig.ttsEnabled ||
                          controller.voiceConfig.livekitEnabled)
                      ? AppColors.teal
                      : null,
                ),
                title: Text(
                  s.t(
                    '🎙️ 음성 · TTS · 통화 설정',
                    '🎙️ Voice · TTS · Call Settings',
                  ),
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  'STT: ${controller.voiceConfig.hasCloudStt ? controller.voiceConfig.shortLabel : s.t('기본', 'Device')}'
                  ' · TTS: ${controller.voiceConfig.ttsEnabled ? controller.voiceConfig.ttsShortLabel : s.t('기본', 'Device')}'
                  ' · ${s.t('통화', 'Call')}: ${controller.voiceConfig.livekitEnabled ? (controller.voiceConfig.workerOnline ? s.t('LiveKit 온라인', 'LiveKit Ready') : s.t('LiveKit 워커 대기', 'Worker Offline')) : s.t('턴제', 'Turn')}',
                  style: const TextStyle(fontSize: 11.5),
                ),
                trailing: OutlinedButton(
                  key: const ValueKey('hubs-voice-settings-btn'),
                  onPressed: () => showVoiceSettingsSheet(context, controller),
                  child: Text(
                    s.t('설정', 'Configure'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                key: const ValueKey('hubs-telephony-settings-tile'),
                leading: Icon(
                  Icons.phone_in_talk_outlined,
                  color: controller.telephonyConfig.enabled
                      ? AppColors.teal
                      : null,
                ),
                title: Text(
                  s.t('📞 전화·문자(010) 연동', '📞 Phone · SMS (010) Bridge'),
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  controller.telephonyConfig.enabled
                      ? s.t(
                          '켜짐 · 시간당 ${controller.telephonyConfig.maxPerHour}건 제한',
                          'ON · Max ${controller.telephonyConfig.maxPerHour}/hr',
                        )
                      : s.t(
                          '꺼짐 · 010 통화·문자 요약 알림',
                          'OFF · 010 call & SMS summary alerts',
                        ),
                  style: const TextStyle(fontSize: 11.5),
                ),
                trailing: OutlinedButton(
                  key: const ValueKey('hubs-telephony-settings-btn'),
                  onPressed: () =>
                      showTelephonySettingsSheet(context, controller),
                  child: Text(
                    s.t('설정', 'Configure'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                key: const ValueKey('hubs-privacy-policy-tile'),
                leading: const Icon(Icons.privacy_tip_outlined, size: 20),
                title: Text(
                  s.t('개인정보처리방침', 'Privacy Policy'),
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                trailing: const Icon(Icons.open_in_new, size: 18),
                onTap: () => _launch(Uri.parse(kPrivacyPolicyUrl)),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        _VersionSyncCard(
          s: s,
          controller: controller,
          launch: _launch,
          preferInAppUpdater: widget.launcher == null,
          isPlayStoreBuild: _isPlayStoreBuild,
        ),
        if (!controller.githubStarred) ...[
          const SizedBox(height: 14),
          _GithubStarCard(
            s: s,
            onStar: () async {
              await _launch(Uri.parse(HubController.kGithubRepoUrl));
              await controller.markGithubStarred();
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    s.t(
                      'GitHub Star 응원 감사합니다! ⭐',
                      'Thanks for starring on GitHub! ⭐',
                    ),
                  ),
                ),
              );
            },
            onAlreadyStarred: () => controller.markGithubStarred(),
          ),
        ],
      ],
    );
  }

  Widget _buildOnboardingChecklistCard(BuildContext context, AppStrings s) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final emeraldFg = isDark ? AppColors.emerald : AppColors.emeraldLightText;
    final mutedFg = isDark ? AppColors.darkSoft : AppColors.slateLightText;

    final steps = <(bool, String)>[
      (
        controller.activeHub != null &&
            !controller.isDemoMode &&
            controller.connectionState == HubConnectionState.live,
        s.t('허브 연결 완료', 'Connect a live hub'),
      ),
      (
        controller.mePeer != null,
        s.t('사람 운영자(나) 등록', 'Register human operator'),
      ),
      (
        controller.botPeers.isNotEmpty,
        s.t('AI 봇 1대 이상 연결', 'Connect at least one AI bot'),
      ),
      (
        controller.notificationsEnabled || controller.quietHoursEnabled,
        s.t('알림 또는 방해금지 시간 설정', 'Configure alerts or Quiet Hours'),
      ),
    ];
    final doneCount = steps.where((st) => st.$1).length;

    return Card(
      key: const ValueKey('hubs-onboarding-card'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 6, 6, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.checklist_rounded, size: 19, color: accentFg),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    s.t('시작 체크리스트', 'Getting Started Checklist'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: isDark
                        ? AppColors.primaryBg
                        : const Color(0xFFE0F5F1),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '$doneCount/${steps.length}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: isDark
                          ? AppColors.primaryText
                          : AppColors.chatUnreadLight,
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  label: s.t('체크리스트 숨기기', 'Dismiss onboarding checklist'),
                  child: IconButton(
                    key: const ValueKey('hubs-onboarding-dismiss-btn'),
                    style: IconButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    tooltip: s.t('숨기기', 'Dismiss'),
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: _dismissOnboarding,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final useTwoColumns = constraints.maxWidth >= 520;
                  const colSpacing = 12.0;
                  final itemWidth = useTwoColumns
                      ? (constraints.maxWidth - colSpacing) / 2
                      : constraints.maxWidth;
                  return Wrap(
                    spacing: colSpacing,
                    runSpacing: 4,
                    children: [
                      for (final step in steps)
                        SizedBox(
                          width: itemWidth,
                          child: Row(
                            children: [
                              Icon(
                                step.$1
                                    ? Icons.check_circle_rounded
                                    : Icons.radio_button_unchecked_rounded,
                                size: 16,
                                color: step.$1 ? emeraldFg : mutedFg,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  step.$2,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: step.$1
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                    color: step.$1 ? null : mutedFg,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PairingImportDialog extends StatefulWidget {
  const _PairingImportDialog({required this.s});

  final AppStrings s;

  @override
  State<_PairingImportDialog> createState() => _PairingImportDialogState();
}

class _PairingImportDialogState extends State<_PairingImportDialog> {
  final TextEditingController _ctrl = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final res = parseHubPairingFragmentUri(_ctrl.text);
    if (!res.ok) {
      setState(() => _error = res.error);
      return;
    }
    Navigator.of(context).pop(res.payload);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final roseFg = isDark ? AppColors.rose : AppColors.roseLightText;
    return AlertDialog(
      key: const ValueKey('hubs-pairing-import-dialog'),
      title: Text(
        s.t('페어링 링크 가져오기', 'Import Pairing Link'),
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              s.t(
                'peersbridge://pair#url=...&name=...&token=... 형식의 #fragment 링크를 붙여넣으세요.',
                'Paste a #fragment link such as peersbridge://pair#url=...&name=...&token=...',
              ),
              style: const TextStyle(fontSize: 12.5),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('hubs-pairing-input'),
              controller: _ctrl,
              autocorrect: false,
              maxLines: 3,
              minLines: 2,
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              decoration: InputDecoration(
                hintText: 'peersbridge://pair#url=https://...',
                labelText: s.t('페어링 링크', 'Pairing URI'),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                key: const ValueKey('hubs-pairing-error'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: roseFg,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.t('취소', 'Cancel')),
        ),
        FilledButton(
          key: const ValueKey('hubs-pairing-submit-btn'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: _submit,
          child: Text(s.t('연결', 'Connect')),
        ),
      ],
    );
  }
}

class _PairingShareDialog extends StatefulWidget {
  const _PairingShareDialog({required this.s, required this.hub});

  final AppStrings s;
  final HubProfile hub;

  @override
  State<_PairingShareDialog> createState() => _PairingShareDialogState();
}

class _PairingShareDialogState extends State<_PairingShareDialog> {
  bool _includeToken = false;

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final uri = buildHubPairingFragmentUri(
      url: widget.hub.url,
      name: widget.hub.name,
      token: _includeToken ? widget.hub.token : '',
    );
    return AlertDialog(
      key: const ValueKey('hubs-pairing-share-dialog'),
      title: Text(
        s.t('페어링 링크 공유', 'Share Pairing Link'),
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              s.t(
                '모든 값은 URL #fragment에만 인코딩되어 서버 로그에 남지 않습니다.',
                'All fields are encoded strictly in the URL #fragment so tokens never hit server logs.',
              ),
              style: const TextStyle(fontSize: 12.5),
            ),
            if (widget.hub.token.trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              SwitchListTile(
                key: const ValueKey('hubs-pairing-include-token-switch'),
                contentPadding: EdgeInsets.zero,
                title: Text(
                  s.t('허브 토큰 포함 (#fragment)', 'Include Hub Token (#fragment)'),
                  style: const TextStyle(fontSize: 13),
                ),
                value: _includeToken,
                onChanged: (v) => setState(() => _includeToken = v),
              ),
            ],
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Theme.of(
                  context,
                ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(10),
              ),
              child: SelectableText(
                uri,
                key: const ValueKey('hubs-pairing-preview-text'),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.t('닫기', 'Close')),
        ),
        FilledButton.icon(
          key: const ValueKey('hubs-pairing-copy-btn'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: uri));
            if (!context.mounted) return;
            Navigator.of(context).pop();
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                SnackBar(
                  content: Text(
                    s.t('페어링 링크를 복사했습니다.', 'Copied pairing link.'),
                  ),
                ),
              );
          },
          icon: const Icon(Icons.copy_rounded, size: 17),
          label: Text(s.t('링크 복사', 'Copy Link')),
        ),
      ],
    );
  }
}

class _PrefsBackupImportDialog extends StatefulWidget {
  const _PrefsBackupImportDialog({required this.s});

  final AppStrings s;

  @override
  State<_PrefsBackupImportDialog> createState() =>
      _PrefsBackupImportDialogState();
}

class _PrefsBackupImportDialogState extends State<_PrefsBackupImportDialog> {
  final TextEditingController _ctrl = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      final res = await importAllowlistedUiPrefsJson(prefs, _ctrl.text);
      if (!mounted) return;
      if (!res.ok) {
        setState(() {
          _busy = false;
          _error = res.error;
        });
        return;
      }
      Navigator.of(context).pop(res);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final roseFg = isDark ? AppColors.rose : AppColors.roseLightText;
    return AlertDialog(
      key: const ValueKey('hubs-prefs-import-dialog'),
      title: Text(
        s.t('UI 설정 JSON 복원', 'Restore UI Prefs JSON'),
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              s.t(
                '내보낸 JSON을 붙여넣으세요. 허용된 peers_bridge.* UI 키만 반영됩니다.',
                'Paste exported JSON. Only allowlisted peers_bridge.* UI keys are applied.',
              ),
              style: const TextStyle(fontSize: 12.5),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('hubs-prefs-import-input'),
              controller: _ctrl,
              autocorrect: false,
              maxLines: 5,
              minLines: 3,
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              decoration: InputDecoration(
                hintText: '{"prefs": {"peers_bridge.fontScale": 1.15}}',
                labelText: s.t('백업 JSON', 'Backup JSON'),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                key: const ValueKey('hubs-prefs-import-error'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: roseFg,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: Text(s.t('취소', 'Cancel')),
        ),
        FilledButton(
          key: const ValueKey('hubs-prefs-import-submit-btn'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: _busy ? null : _submit,
          child: Text(s.t('복원', 'Restore')),
        ),
      ],
    );
  }
}

class _GithubStarCard extends StatelessWidget {
  const _GithubStarCard({
    required this.s,
    required this.onStar,
    required this.onAlreadyStarred,
  });

  final AppStrings s;
  final VoidCallback onStar;
  final VoidCallback onAlreadyStarred;

  @override
  Widget build(BuildContext context) {
    return Card(
      key: const ValueKey('hubs-github-star-card'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.star_rounded,
                  color: AppColors.amber,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    s.t(
                      'GitHub Star로 응원해 주세요',
                      'Support us with a GitHub Star',
                    ),
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              s.t(
                'peers-bridge가 유용하셨다면 GitHub 저장소에 Star를 눌러주세요. 이미 누르셨다면 제외할 수 있습니다.',
                'If peers-bridge helps your workflow, please star our GitHub repository. You can hide this card if you already did.',
              ),
              style: const TextStyle(fontSize: 12, color: AppColors.darkMuted),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                FilledButton.tonalIcon(
                  key: const ValueKey('hubs-github-star-go-btn'),
                  onPressed: onStar,
                  icon: const Icon(Icons.star_outline_rounded, size: 17),
                  label: Text(s.t('⭐ GitHub Star 하러 가기', '⭐ Star on GitHub')),
                ),
                TextButton(
                  key: const ValueKey('hubs-github-star-already-btn'),
                  onPressed: onAlreadyStarred,
                  child: Text(s.t('이미 했어요', 'Already did')),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// "버전 및 업데이트 동기화" card: shows app / server / latest-release
/// versions, a status pill, and the right action for the current state —
/// APK download for the app, server self-update (or copyable command when the
/// hub has self-update disabled). Reads everything from
/// [HubController.versionInfo]; never displays hub tokens.
class _VersionSyncCard extends StatelessWidget {
  const _VersionSyncCard({
    required this.s,
    required this.controller,
    required this.launch,
    this.preferInAppUpdater = true,
    this.isPlayStoreBuild = kIsPlayStoreBuild,
  });

  final AppStrings s;
  final HubController controller;
  final UrlLauncher launch;
  final bool preferInAppUpdater;
  final bool isPlayStoreBuild;

  static const _mono = TextStyle(
    fontFamily: 'monospace',
    fontSize: 12,
    height: 1.35,
  );

  // ---- Derived labels -------------------------------------------------

  String get _appVersionLabel => 'v${controller.appVersion}';

  String get _serverVersionLabel {
    final info = controller.versionInfo;
    if (info == null) return s.t('확인 중', 'Checking');
    final v = info.serverVersion.trim();
    return v.isEmpty ? s.t('알 수 없음', 'Unknown') : 'v$v';
  }

  String get _releaseLabel {
    final info = controller.versionInfo;
    if (info == null) return s.t('확인 중', 'Checking');
    final label = info.latestRelease?.label ?? '';
    if (label.isNotEmpty) return 'v$label';
    if (info.checkError != null) {
      return s.t('확인 불가 (오프라인)', 'Unavailable (Offline)');
    }
    return s.t('없음', 'None');
  }

  String get _playAppUpdateLabel {
    final st = controller.playStoreUpdate;
    if (!st.checked) return s.t('확인 중', 'Checking');
    if (st.downloaded) {
      return s.t('다운로드 완료 · 재시작 필요', 'Downloaded · Restart required');
    }
    if (st.available) {
      return s.t('Google Play 업데이트 있음', 'Update available on Google Play');
    }
    return s.t('최신 상태 (Google Play)', 'Up to date (Google Play)');
  }

  /// (label, color) for the status pill.
  (String, Color) get _status {
    final info = controller.versionInfo;
    if (isPlayStoreBuild) {
      if (controller.hasPlayStoreUpdate ||
          (info?.serverUpdateAvailable ?? false)) {
        return (s.t('업데이트 필요', 'Update Available'), AppColors.rose);
      }
      if (info == null && !controller.playStoreUpdate.checked) {
        return (s.t('확인 중', 'Checking'), AppColors.darkMuted);
      }
      return (s.t('최신 상태', 'Up to Date'), AppColors.emerald);
    }
    if (info == null) return (s.t('확인 중', 'Checking'), AppColors.darkMuted);
    if (info.appUpdateAvailable || info.serverUpdateAvailable) {
      return (s.t('업데이트 필요', 'Update Available'), AppColors.rose);
    }
    return (s.t('최신 상태', 'Up to Date'), AppColors.emerald);
  }

  bool get _showApkButton {
    if (isPlayStoreBuild) return false;
    final info = controller.versionInfo;
    if (info == null) return false;
    return info.appUpdateAvailable || info.latestRelease?.downloadUrl != null;
  }

  bool get _showPlayStoreUpdateButton {
    if (!isPlayStoreBuild) return false;
    return controller.hasPlayStoreUpdate;
  }

  bool get _serverNeedsUpdate {
    final info = controller.versionInfo;
    if (info == null) return false;
    return info.serverUpdateAvailable;
  }

  // ---- Actions --------------------------------------------------------

  Future<void> _openPlayStore(BuildContext context) async {
    final res = await controller.startPlayStoreUpdate();
    if (!context.mounted) return;
    if (res.started && !res.fallbackToStore) {
      if (!res.completed) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              s.t('Google Play 업데이트를 시작했습니다.', 'Started Google Play update.'),
            ),
          ),
        );
      }
      return;
    }
    final ok = await launch(Uri.parse(kPlayStoreUrl));
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              'Google Play를 열 수 없습니다. 잠시 후 다시 시도해 주세요.',
              'Could not open Google Play. Please try again later.',
            ),
          ),
        ),
      );
    }
  }

  Future<void> _downloadApk(BuildContext context) async {
    if (isPlayStoreBuild) return;
    final url = controller.versionInfo?.latestRelease?.downloadUrl;
    if (url == null) return;
    if (preferInAppUpdater &&
        controller.supportsInAppApkUpdate &&
        (controller.versionInfo?.latestRelease?.apkUrl?.isNotEmpty ?? false)) {
      final res = await controller.downloadAndInstallAppUpdate();
      if (!context.mounted) return;
      if (!res.fallbackToBrowser) {
        if (res.message.isNotEmpty) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(res.message)));
        }
        return;
      }
    }
    final ok = await launch(Uri.parse(url));
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              '링크를 열 수 없습니다. 브라우저에서 다시 시도해 주세요.',
              'Could not open link. Please try again in your browser.',
            ),
          ),
        ),
      );
    }
  }

  Future<void> _triggerServerUpdate(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final result = await controller.triggerServerUpdate();
    if (!context.mounted) return;
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          result.ok
              ? s.t(
                  '서버 업데이트 완료${result.status.isNotEmpty ? ' · ${result.status}' : ''}',
                  'Server update complete${result.status.isNotEmpty ? ' · ${result.status}' : ''}',
                )
              : s.t(
                  '서버 업데이트 실패${result.message.isNotEmpty ? ' · ${result.message}' : ''}',
                  'Server update failed${result.message.isNotEmpty ? ' · ${result.message}' : ''}',
                ),
        ),
      ),
    );
  }

  Future<void> _copyUpdateCommand(BuildContext context, String cmd) async {
    await Clipboard.setData(ClipboardData(text: cmd));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(s.t('업데이트 명령을 복사했습니다.', 'Copied update command.')),
      ),
    );
  }

  // ---- Build ----------------------------------------------------------

  Widget _row(String label, String value, {Color? valueColor}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 132,
            child: Text(
              label,
              style: const TextStyle(
                fontSize: 12.5,
                color: AppColors.darkMuted,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: valueColor,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final info = controller.versionInfo;
    final (statusLabel, statusColor) = _status;
    final apkUrl = info?.latestRelease?.downloadUrl;
    final cmd = info?.updateCommand.trim() ?? '';

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.sync_alt, size: 18, color: AppColors.teal),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    s.t('버전 및 업데이트 동기화', 'Version & Update Sync'),
                    style: const TextStyle(
                      fontSize: 14.5,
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
                    color: statusColor.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    statusLabel,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: statusColor,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            _row(s.t('앱 버전', 'App Version'), _appVersionLabel),
            if (isPlayStoreBuild)
              _row(
                s.t('앱 업데이트', 'App Update'),
                _playAppUpdateLabel,
                valueColor: controller.hasPlayStoreUpdate
                    ? AppColors.emerald
                    : null,
              ),
            _row(s.t('서버 버전', 'Server Version'), _serverVersionLabel),
            _row(
              isPlayStoreBuild
                  ? s.t('최신 서버 릴리즈', 'Latest Server Release')
                  : s.t('최신 GitHub Release', 'Latest GitHub Release'),
              _releaseLabel,
            ),
            if (info?.checkError != null)
              Padding(
                padding: const EdgeInsets.only(top: 4, left: 132),
                child: Text(
                  s.t(
                    '릴리스 확인 실패: ${info!.checkError}',
                    'Release check failed: ${info.checkError}',
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppColors.amber,
                  ),
                ),
              ),
            const SizedBox(height: 10),
            Row(
              children: [
                TextButton.icon(
                  onPressed: controller.checkingUpdates
                      ? null
                      : () => controller.checkForUpdates(refresh: true),
                  icon: controller.checkingUpdates
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh, size: 16),
                  label: Text(s.t('다시 확인', 'Check Again')),
                ),
              ],
            ),
            if (_showPlayStoreUpdateButton) ...[
              const Divider(height: 1),
              ListTile(
                key: const ValueKey('hubs-play-store-update-tile'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(
                  Icons.shop_rounded,
                  color: AppColors.emerald,
                ),
                title: Text(
                  controller.playStoreUpdateDownloaded
                      ? s.t('업데이트 설치 · 앱 재시작', 'Restart to Finish Update')
                      : s.t('Google Play에서 업데이트', 'Update on Google Play'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                trailing: Icon(
                  controller.playStoreUpdateDownloaded
                      ? Icons.restart_alt_rounded
                      : Icons.system_update_rounded,
                  size: 18,
                ),
                onTap: () => _openPlayStore(context),
              ),
            ],
            if (_showApkButton) ...[
              const Divider(height: 1),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: controller.appUpdating
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.android, color: AppColors.emerald),
                title: Text(
                  s.t(
                    '최신 Android APK 다운로드 · 설치',
                    'Download & Install Latest Android APK',
                  ),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: controller.appUpdateStatus != null
                    ? Text(
                        controller.appUpdateStatus!,
                        style: const TextStyle(fontSize: 12),
                      )
                    : (apkUrl == null
                          ? Text(
                              s.t(
                                '릴리스에 다운로드 링크가 없습니다. 다시 확인해 주세요.',
                                'No download link found in this release. Please check again.',
                              ),
                            )
                          : null),
                trailing: Icon(
                  controller.supportsInAppApkUpdate
                      ? Icons.system_update
                      : Icons.open_in_new,
                  size: 18,
                ),
                enabled: apkUrl != null && !controller.appUpdating,
                onTap: apkUrl == null || controller.appUpdating
                    ? null
                    : () => _downloadApk(context),
              ),
              if (controller.appUpdating)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: LinearProgressIndicator(
                    minHeight: 4,
                    value: controller.appUpdateProgress,
                  ),
                ),
            ],
            if (_serverNeedsUpdate && info != null)
              if (info.selfUpdateEnabled) ...[
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: controller.triggeringServerUpdate
                          ? null
                          : () => _triggerServerUpdate(context),
                      icon: controller.triggeringServerUpdate
                          ? SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: cs.onPrimary,
                              ),
                            )
                          : const Icon(Icons.cloud_upload_outlined, size: 18),
                      label: Text(
                        controller.triggeringServerUpdate
                            ? s.t('서버 업데이트 중…', 'Updating server…')
                            : s.t('서버 지금 업데이트', 'Update Server Now'),
                      ),
                    ),
                  ),
                ),
              ] else ...[
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.t(
                          '자동 업데이트가 꺼져 있어 허브 관리자가 업데이트해야 합니다.',
                          'Automatic updates are turned off. Please ask your hub administrator to update it.',
                        ),
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppColors.darkMuted,
                        ),
                      ),
                      if (cmd.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        ExpansionTile(
                          key: const ValueKey('hub-manual-update-toggle'),
                          initiallyExpanded: false,
                          maintainState: false,
                          tilePadding: EdgeInsets.zero,
                          childrenPadding: const EdgeInsets.only(bottom: 4),
                          title: Text(
                            s.t(
                              '관리자용 · 수동 업데이트 안내',
                              'Admin · Manual update command',
                            ),
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          children: [
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: cs.surfaceContainerHighest.withValues(
                                  alpha: 0.5,
                                ),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: SelectableText(
                                cmd,
                                style: _mono,
                                textAlign: TextAlign.left,
                              ),
                            ),
                            const SizedBox(height: 4),
                            TextButton.icon(
                              onPressed: () => _copyUpdateCommand(context, cmd),
                              icon: const Icon(
                                Icons.copy_all_outlined,
                                size: 16,
                              ),
                              label: Text(
                                s.t('업데이트 명령 복사', 'Copy Update Command'),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
          ],
        ),
      ),
    );
  }
}
