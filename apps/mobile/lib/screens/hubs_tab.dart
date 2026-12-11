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
import '../widgets/app_sheet.dart';
import '../widgets/hub_auth_sheet.dart';
import '../widgets/kubai_icon.dart';
import '../widgets/pure_qr_painter.dart';
import '../widgets/telephony_settings_sheet.dart';
import '../widgets/voice_settings_sheet.dart';
import 'hubbot_settings_sheet.dart';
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

String _normalizePairingInput(String raw) {
  var cleaned = raw.replaceAll(RegExp(r'[\r\n\t]+'), '').trim();
  while (cleaned.length >= 2 &&
      ((cleaned.startsWith('<') && cleaned.endsWith('>')) ||
          (cleaned.startsWith('"') && cleaned.endsWith('"')) ||
          (cleaned.startsWith("'") && cleaned.endsWith("'")))) {
    cleaned = cleaned.substring(1, cleaned.length - 1).trim();
  }
  return cleaned;
}

/// Parses a `#fragment`-only pairing deep link (e.g.
/// `peersbridge://pair#url=https%3A%2F%2Fhub.example` or
/// `https://hub.example/dashboard#name=Main` with optional fragment token).
///
/// Strictly rejects any query-string token parameter to prevent token leakage
/// in HTTP server logs, browser history, or proxy referrers.
HubPairingParseResult parseHubPairingFragmentUri(String raw) {
  final trimmed = _normalizePairingInput(raw);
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
  var rawUrl = (params['url'] ?? '').trim();
  if (rawUrl.isEmpty) {
    final outerScheme = uri.scheme.toLowerCase();
    if ((outerScheme == 'http' || outerScheme == 'https') &&
        uri.host.trim().isNotEmpty) {
      rawUrl = Uri(
        scheme: outerScheme,
        userInfo: uri.userInfo,
        host: uri.host,
        port: uri.hasPort ? uri.port : null,
        path: uri.path,
      ).toString();
    } else {
      return const HubPairingParseResult.err('Missing hub url in #fragment.');
    }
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
    this.onOpenTab,
  });

  final HubController controller;
  final UrlLauncher? launcher;
  final bool? isPlayStoreBuild;
  final ValueChanged<int>? onOpenTab;

  @override
  State<HubsTab> createState() => _HubsTabState();
}

class _HubsTabState extends State<HubsTab> {
  final GlobalKey _notificationsSectionKey = GlobalKey();
  final Map<String, DateTime> _lastAuthAtByHubId = <String, DateTime>{};
  bool _onboardingDismissed = false;
  bool _onboardingLoaded = false;
  bool _enteringDemo = false;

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

  String _formatAuthTimestamp(DateTime dt) {
    final local = dt.toLocal();
    final y = local.year.toString().padLeft(4, '0');
    final mo = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    final h = local.hour.toString().padLeft(2, '0');
    final mi = local.minute.toString().padLeft(2, '0');
    return '$y-$mo-$d $h:$mi';
  }

  Future<void> _openHubAuthSheetFor(HubProfile hub) async {
    final saved = await showHubAuthSheet(context, controller, hub);
    if (saved && mounted) {
      setState(() {
        _lastAuthAtByHubId[hub.id] = DateTime.now();
      });
    }
  }

  Future<void> _confirmRemoveHub(AppStrings s, HubProfile hub) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('hub-delete-confirm-dialog'),
        title: Text(
          s.t('허브 삭제', 'Remove Hub'),
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        content: Text(
          s.t(
            "'${hub.name}' 허브를 저장 목록에서 삭제할까요?\n${hub.url}",
            "Remove '${hub.name}' from saved hubs?\n${hub.url}",
          ),
          style: const TextStyle(fontSize: 13.5, height: 1.4),
        ),
        actions: [
          TextButton(
            key: const ValueKey('hub-delete-cancel-btn'),
            style: TextButton.styleFrom(
              minimumSize: const Size(48, 48),
              visualDensity: VisualDensity.standard,
              tapTargetSize: MaterialTapTargetSize.padded,
            ),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.t('취소', 'Cancel')),
          ),
          FilledButton(
            key: const ValueKey('hub-delete-confirm-btn'),
            style: FilledButton.styleFrom(
              minimumSize: const Size(48, 48),
              visualDensity: VisualDensity.standard,
              tapTargetSize: MaterialTapTargetSize.padded,
              backgroundColor: AppColors.roseLightText,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.t('삭제', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await controller.removeHub(hub.id);
    }
  }

  void _openAddHubOnboarding() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => OnboardingScreen(
          controller: controller,
          isModal: true,
        ),
      ),
    );
  }

  Future<void> _enterDemoFromEmptyState() async {
    if (_enteringDemo) return;
    setState(() => _enteringDemo = true);
    try {
      await controller.enterDemoMode();
    } finally {
      if (mounted) setState(() => _enteringDemo = false);
    }
  }

  void _scrollToNotificationsSection() {
    final targetCtx = _notificationsSectionKey.currentContext;
    if (targetCtx != null) {
      Scrollable.ensureVisible(
        targetCtx,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    }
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
        Wrap(
          spacing: 8,
          runSpacing: 6,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              s.t('저장된 허브', 'Saved Hubs'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
              ),
            ),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Semantics(
                  button: true,
                  label: s.t('앱 언어 전환 (한국어/영어)', 'Toggle language (KO/EN)'),
                  child: Tooltip(
                    message: s.t('한국어 / English 전환', 'Switch KO / EN'),
                    child: OutlinedButton(
                      key: const ValueKey('hubs-language-toggle'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                      ),
                      onPressed: () => controller.setAppLanguage(
                        s.isEnglish ? AppLanguage.ko : AppLanguage.en,
                      ),
                      child: Text(
                        s.isEnglish ? '🌐 KO' : '🌐 EN',
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  label: s.t('시작 가이드 열기', 'Open Get Started onboarding guide'),
                  child: Tooltip(
                    message: s.t('시작 가이드', 'Get Started'),
                    child: OutlinedButton.icon(
                      key: const ValueKey('get-started-open-btn'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                      ),
                      onPressed: () => showGetStartedOnboardingSheet(
                        context,
                        controller,
                        onOpenTab: widget.onOpenTab,
                        onDismissed: _dismissOnboarding,
                      ),
                      icon: const Icon(Icons.rocket_launch_outlined, size: 17),
                      label: Text(
                        s.t('시작 가이드', 'Get Started'),
                        style: const TextStyle(fontSize: 12.5),
                      ),
                    ),
                  ),
                ),
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    visualDensity: VisualDensity.standard,
                    tapTargetSize: MaterialTapTargetSize.padded,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 11,
                      vertical: 8,
                    ),
                  ),
                  onPressed: _openAddHubOnboarding,
                  icon: const Icon(Icons.add_rounded, size: 17),
                  label: Text(
                    s.t('허브 추가', 'Add Hub'),
                    style: const TextStyle(fontSize: 12.5),
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (controller.hubs.isEmpty) ...[
          Card(
            key: const ValueKey('hubs-empty-state-card'),
            margin: const EdgeInsets.only(bottom: 10),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.hub_outlined,
                        size: 20,
                        color: Theme.of(context).brightness == Brightness.dark
                            ? AppColors.teal
                            : AppColors.chatUnreadLight,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.t(
                            '연결된 허브가 아직 없습니다',
                            'No hubs connected yet',
                          ),
                          style: const TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    s.t(
                      '내 허브를 추가하거나 서버 없이 데모 허브를 바로 체험해 보세요.',
                      'Add your hub or try the interactive demo right away — no server required.',
                    ),
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.35,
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
                        label: s.t('허브 추가', 'Add Hub'),
                        child: FilledButton.icon(
                          key: const ValueKey('hubs-empty-add-hub-btn'),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          onPressed: _openAddHubOnboarding,
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: Text(s.t('허브 추가', 'Add Hub')),
                        ),
                      ),
                      Semantics(
                        button: true,
                        label: s.t('데모 체험', 'Try Demo'),
                        child: OutlinedButton.icon(
                          key: const ValueKey('hubs-empty-try-demo-btn'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          onPressed:
                              _enteringDemo ? null : _enterDemoFromEmptyState,
                          icon: const Icon(
                            Icons.play_circle_outline_rounded,
                            size: 18,
                          ),
                          label: Text(s.t('데모 체험', 'Try Demo')),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
        for (final hub in controller.hubs)
          Card(
            margin: const EdgeInsets.only(bottom: 10),
            child: ListTile(
              leading: KubaiDuoIcon(
                hub.id == active?.id ? KubaiIconName.check : KubaiIconName.hub,
                size: 21,
                active: hub.id == active?.id,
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
                      style: IconButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      tooltip: s.t('인증 · 재로그인', 'Auth & Re-Login'),
                      icon: KubaiDuoIcon(
                        KubaiIconName.key,
                        size: 20,
                        active: hub.id == active?.id && controller.needsReauth,
                        color: (hub.id == active?.id && controller.needsReauth)
                            ? AppColors.amber
                            : cs.primary,
                      ),
                      onPressed: () => _openHubAuthSheetFor(hub),
                    ),
                  IconButton(
                    key: ValueKey('hub-delete-btn-${hub.id}'),
                    style: IconButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    tooltip: s.t('삭제', 'Delete'),
                    icon: const KubaiDuoIcon(
                      KubaiIconName.trash,
                      size: 20,
                      color: AppColors.rose,
                    ),
                    onPressed: () => _confirmRemoveHub(s, hub),
                  ),
                ],
              ),
              onTap: () => controller.selectHub(hub.id),
            ),
          ),
        if (active != null && !controller.isDemoMode) ...[
          const SizedBox(height: 6),
          () {
            final isDark = Theme.of(context).brightness == Brightness.dark;
            final roseFg = isDark ? AppColors.rose : AppColors.roseLightText;
            final mutedFg = isDark ? AppColors.darkSoft : AppColors.slateLightText;
            final savedAuthAt = _lastAuthAtByHubId[active.id];
            final addedAt = DateTime.tryParse(active.addedAt ?? '');
            final timeText = savedAuthAt != null
                ? s.t(
                    '최근 인증: ${_formatAuthTimestamp(savedAuthAt)}',
                    'Last auth: ${_formatAuthTimestamp(savedAuthAt)}',
                  )
                : (addedAt != null
                      ? s.t(
                          '최근 확인: ${_formatAuthTimestamp(addedAt)}',
                          'Last check: ${_formatAuthTimestamp(addedAt)}',
                        )
                      : s.t('최근 확인: 기록 없음', 'Last check: not recorded'));
            final errReason = controller.lastError?.trim() ?? '';
            return Card(
              shape: controller.needsReauth
                  ? RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: const BorderSide(color: AppColors.amber, width: 1.4),
                    )
                  : null,
              child: ListTile(
                key: const ValueKey('hubs-reauth-tile'),
                leading: KubaiDuoIcon(
                  KubaiIconName.shield,
                  size: 21,
                  active: controller.needsReauth,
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
                          color: isDark
                              ? const Color(0xFF2B2108)
                              : const Color(0xFFFEF3C7),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          s.t('인증 필요', 'Auth needed'),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: isDark
                                ? const Color(0xFFFCD34D)
                                : const Color(0xFF92400E),
                          ),
                        ),
                      ),
                  ],
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      s.t(
                        'Cloudflare 웹 로그인 · 허브 토큰 · 서비스 인증 갱신',
                        'Refresh Cloudflare web sign-in, hub token, or proxy auth',
                      ),
                      style: const TextStyle(fontSize: 12),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      timeText,
                      key: const ValueKey('hubs-reauth-last-time'),
                      style: TextStyle(
                        fontSize: 11.5,
                        color: mutedFg,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    if (errReason.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        s.t('최근 오류: $errReason', 'Last error: $errReason'),
                        key: const ValueKey('hubs-reauth-last-error'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: roseFg,
                        ),
                      ),
                    ],
                  ],
                ),
                trailing: const KubaiDuoIcon(KubaiIconName.chevron, size: 17),
                onTap: () => _openHubAuthSheetFor(active),
              ),
            );
          }(),
        ],
        if (active != null) ...[
          const SizedBox(height: 6),
          Card(
            child: ListTile(
              leading: KubaiDuoIcon(
                KubaiIconName.globe,
                size: 21,
                color: cs.secondary,
              ),
              title: Text(
                s.t(
                  '웹 대시보드 열기 (/dashboard)',
                  'Open Web Dashboard (/dashboard)',
                ),
              ),
              subtitle: Text('${active.url}/dashboard'),
              trailing: const KubaiDuoIcon(KubaiIconName.export, size: 17),
              onTap: _openWebDashboard,
            ),
          ),
        ],
        if (controller.hubs.isNotEmpty) ...[
          const SizedBox(height: 6),
          _buildPairingCard(context, s, active),
          if (_onboardingLoaded && !_onboardingDismissed) ...[
            const SizedBox(height: 6),
            _buildOnboardingChecklistCard(context, s),
          ],
        ],
        const SizedBox(height: 12),
        Text(
          s.t('알림 · 푸시', 'Notifications & Push'),
          key: _notificationsSectionKey,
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
                secondary: const KubaiDuoIcon(KubaiIconName.bell, size: 21),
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
                    ScaffoldMessenger.of(context)
                      ..hideCurrentSnackBar()
                      ..showSnackBar(
                        SnackBar(
                          persist: false,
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
                      ScaffoldMessenger.of(context)
                        ..hideCurrentSnackBar()
                        ..showSnackBar(
                          SnackBar(
                            duration: const Duration(seconds: 5),
                            persist: false,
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
        if (controller.hubs.isEmpty) ...[
          if (_onboardingLoaded && !_onboardingDismissed) ...[
            const SizedBox(height: 10),
            _buildOnboardingChecklistCard(context, s),
          ],
          const SizedBox(height: 10),
          _buildPairingCard(context, s, active),
        ],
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
                secondary: const KubaiDuoIcon(KubaiIconName.sound, size: 21),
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
                    KubaiDuoIcon(
                      KubaiIconName.history,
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
                          icon: const KubaiDuoIcon(KubaiIconName.export, size: 17),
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
                          icon: const KubaiDuoIcon(KubaiIconName.download, size: 17),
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
                      child: Semantics(
                        label: s.t('앱 언어 선택', 'Select app language'),
                        child: SegmentedButton<AppLanguage>(
                          key: const ValueKey('hubs-language-selector'),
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
                key: const ValueKey('hubs-hubbot-settings-tile'),
                leading: Icon(
                  Icons.smart_toy_outlined,
                  color: controller.hubBotConfig.isAutonomous
                      ? AppColors.teal
                      : null,
                ),
                title: Text(
                  s.t('🤖 허브봇 AI 두뇌 설정', '🤖 HubBot AI Brain'),
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  controller.hubBotConfig.isAutonomous
                      ? s.t(
                          'AI 자율 · ${controller.hubBotConfig.provider.trim().isNotEmpty ? controller.hubBotConfig.provider : '연결됨'}',
                          'AI Autonomous · ${controller.hubBotConfig.provider.trim().isNotEmpty ? controller.hubBotConfig.provider : 'connected'}',
                        )
                      : s.t('기본 모드 (무키)', 'Built-in mode (keyless)'),
                  style: const TextStyle(fontSize: 11.5),
                ),
                trailing: OutlinedButton(
                  key: const ValueKey('hubs-hubbot-settings-btn'),
                  onPressed: () =>
                      showHubBotSettingsSheet(context, controller),
                  child: Text(
                    s.t('설정', 'Configure'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ),
              const Divider(height: 0.6),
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

  Widget _buildPairingCard(
    BuildContext context,
    AppStrings s,
    HubProfile? active,
  ) {
    return Card(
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
                    s.t(
                      '보안 페어링 링크 (#fragment)',
                      'Secure Pairing Link (#fragment)',
                    ),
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
                '토큰은 #fragment에만 포함되며 쿼리 문자열 토큰 링크는 보안상 차단됩니다.',
                'Tokens stay strictly inside #fragment; query-string token links are rejected.',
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
                    label: s.t(
                      '현재 허브 페어링 링크 복사',
                      'Share active hub pairing link',
                    ),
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
    );
  }

  Widget _buildOnboardingChecklistCard(BuildContext context, AppStrings s) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final emeraldFg = isDark ? AppColors.emerald : AppColors.emeraldLightText;
    final mutedFg = isDark ? AppColors.darkSoft : AppColors.slateLightText;
    final borderCol = isDark ? AppColors.darkBorder : AppColors.lightBorder;
    final totalMessages = controller.messages.values.fold<int>(
      0,
      (acc, list) => acc + list.length,
    );

    final steps = <({
      bool done,
      String title,
      VoidCallback onTap,
    })>[
      (
        done: controller.activeHub != null &&
            !controller.isDemoMode &&
            controller.connectionState == HubConnectionState.live,
        title: s.t('허브 연결 완료', 'Connect a live hub'),
        onTap: _openAddHubOnboarding,
      ),
      (
        done: controller.mePeer != null,
        title: s.t('사람 운영자(나) 등록', 'Register human operator'),
        onTap: () {
          if (controller.activeHub != null) {
            controller.ensureHumanOperatorExists();
          } else {
            _openAddHubOnboarding();
          }
        },
      ),
      (
        done: controller.botPeers.isNotEmpty,
        title: s.t('AI 봇 1대 이상 연결', 'Connect at least one AI bot'),
        onTap: () => showGetStartedOnboardingSheet(
          context,
          controller,
          onOpenTab: widget.onOpenTab,
          onDismissed: _dismissOnboarding,
        ),
      ),
      (
        done: totalMessages > 0,
        title: s.t('첫 메시지 송수신', 'Send first message'),
        onTap: () {
          if (widget.onOpenTab != null) {
            widget.onOpenTab!.call(0);
          } else {
            showGetStartedOnboardingSheet(
              context,
              controller,
              onOpenTab: widget.onOpenTab,
              onDismissed: _dismissOnboarding,
            );
          }
        },
      ),
      (
        done: controller.notificationsEnabled || controller.quietHoursEnabled,
        title: s.t('알림 또는 방해금지 시간 설정', 'Configure alerts or Quiet Hours'),
        onTap: _scrollToNotificationsSection,
      ),
    ];
    final doneCount = steps.where((st) => st.done).length;
    final nextIndex = steps.indexWhere((st) => !st.done);

    return Card(
      key: const ValueKey('hubs-onboarding-card'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 6, 6, 12),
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
                  key: const ValueKey('hubs-onboarding-count-badge'),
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
            Padding(
              padding: const EdgeInsets.only(right: 8, bottom: 8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  key: const ValueKey('hubs-onboarding-progress-bar'),
                  minHeight: 6,
                  value: doneCount / 5.0,
                  backgroundColor: borderCol.withValues(alpha: 0.65),
                  valueColor: AlwaysStoppedAnimation<Color>(emeraldFg),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final useTwoColumns = constraints.maxWidth >= 520;
                  const colSpacing = 8.0;
                  final itemWidth = useTwoColumns
                      ? (constraints.maxWidth - colSpacing) / 2
                      : constraints.maxWidth;
                  return Wrap(
                    spacing: colSpacing,
                    runSpacing: 4,
                    children: [
                      for (var i = 0; i < steps.length; i++)
                        () {
                          final step = steps[i];
                          final isNext = i == nextIndex;
                          return SizedBox(
                            width: itemWidth,
                            child: Semantics(
                              button: true,
                              label:
                                  '${step.title}${isNext ? ', ${s.t('다음 할 일', 'Next')}' : ''}',
                              child: Material(
                                color: isNext
                                    ? accentFg.withValues(
                                        alpha: isDark ? 0.14 : 0.08,
                                      )
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(10),
                                child: InkWell(
                                  key: ValueKey('hubs-onboarding-step-$i'),
                                  borderRadius: BorderRadius.circular(10),
                                  onTap: step.onTap,
                                  child: ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      minHeight: 48,
                                    ),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 8,
                                      ),
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(10),
                                        border: isNext
                                            ? Border.all(
                                                color: accentFg.withValues(
                                                  alpha: 0.55,
                                                ),
                                              )
                                            : null,
                                      ),
                                      child: Row(
                                        children: [
                                          Icon(
                                            step.done
                                                ? Icons.check_circle_rounded
                                                : (isNext
                                                      ? Icons
                                                            .play_circle_filled_rounded
                                                      : Icons
                                                            .radio_button_unchecked_rounded),
                                            size: 18,
                                            color: step.done
                                                ? emeraldFg
                                                : (isNext ? accentFg : mutedFg),
                                          ),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: Text(
                                              step.title,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                fontWeight: step.done || isNext
                                                    ? FontWeight.w600
                                                    : FontWeight.w400,
                                                color: step.done || isNext
                                                    ? null
                                                    : mutedFg,
                                              ),
                                            ),
                                          ),
                                          if (isNext) ...[
                                            const SizedBox(width: 6),
                                            Container(
                                              key: const ValueKey(
                                                'hubs-onboarding-next-pill',
                                              ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 7,
                                                    vertical: 2,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: isDark
                                                    ? AppColors.primaryBg
                                                    : const Color(0xFFE0F5F1),
                                                borderRadius:
                                                    BorderRadius.circular(999),
                                                border: Border.all(
                                                  color: accentFg.withValues(
                                                    alpha: 0.45,
                                                  ),
                                                ),
                                              ),
                                              child: Text(
                                                s.t('다음 할 일', 'Next'),
                                                style: TextStyle(
                                                  fontSize: 10.5,
                                                  fontWeight: FontWeight.w700,
                                                  color: isDark
                                                      ? AppColors.primaryText
                                                      : AppColors
                                                            .chatUnreadLight,
                                                ),
                                              ),
                                            ),
                                          ],
                                          const SizedBox(width: 2),
                                          Icon(
                                            Icons.chevron_right_rounded,
                                            size: 17,
                                            color: mutedFg,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        }(),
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
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final mutedFg = isDark ? AppColors.darkSoft : AppColors.slateLightText;
    final borderCol = isDark ? AppColors.darkBorder : AppColors.lightBorder;
    final amberFg = isDark ? const Color(0xFFFCD34D) : const Color(0xFF92400E);
    final amberBg = isDark ? const Color(0xFF2B2108) : const Color(0xFFFEF3C7);
    final amberBorder = isDark
        ? const Color(0xFFB45309)
        : const Color(0xFFF59E0B);

    final livePreview = _ctrl.text.trim().isNotEmpty
        ? parseHubPairingFragmentUri(_ctrl.text)
        : null;
    final previewPayload = livePreview?.payload;

    Widget previewBadge({
      required Key key,
      required IconData icon,
      required String label,
      required Color fg,
      required Color bg,
      required Color border,
    }) {
      return Container(
        key: key,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: fg),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: fg,
                ),
              ),
            ),
          ],
        ),
      );
    }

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
                'peersbridge://pair#... 또는 https://.../dashboard#... 형식의 #fragment 링크를 붙여넣으세요.',
                'Paste a #fragment link such as peersbridge://pair#... or https://.../dashboard#...',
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
              onChanged: (_) => setState(() => _error = null),
              decoration: InputDecoration(
                hintText: 'peersbridge://pair#url=https://...',
                labelText: s.t('페어링 링크', 'Pairing URI'),
              ),
            ),
            if (previewPayload != null) ...[
              const SizedBox(height: 10),
              Wrap(
                key: const ValueKey('hubs-pairing-preview-badges'),
                spacing: 6,
                runSpacing: 6,
                children: [
                  previewBadge(
                    key: const ValueKey('hubs-pairing-preview-url'),
                    icon: Icons.link_rounded,
                    label: previewPayload.url,
                    fg: accentFg,
                    bg: accentFg.withValues(alpha: isDark ? 0.14 : 0.10),
                    border: accentFg.withValues(alpha: 0.45),
                  ),
                  previewBadge(
                    key: const ValueKey('hubs-pairing-preview-name'),
                    icon: Icons.label_outline_rounded,
                    label: previewPayload.name.isNotEmpty
                        ? previewPayload.name
                        : deriveHubName(previewPayload.url),
                    fg: Theme.of(context).colorScheme.onSurface,
                    bg: Theme.of(context)
                        .colorScheme
                        .surfaceContainerHighest
                        .withValues(alpha: isDark ? 0.55 : 0.75),
                    border: borderCol,
                  ),
                  previewBadge(
                    key: const ValueKey('hubs-pairing-preview-token-badge'),
                    icon: previewPayload.token.isNotEmpty
                        ? Icons.vpn_key_rounded
                        : Icons.vpn_key_off_outlined,
                    label: previewPayload.token.isNotEmpty
                        ? s.t('토큰 포함', 'Token Included')
                        : s.t('토큰 미포함', 'Token Excluded'),
                    fg: previewPayload.token.isNotEmpty ? amberFg : mutedFg,
                    bg: previewPayload.token.isNotEmpty
                        ? amberBg
                        : Theme.of(context)
                              .colorScheme
                              .surfaceContainerHighest
                              .withValues(alpha: 0.45),
                    border: previewPayload.token.isNotEmpty
                        ? amberBorder
                        : borderCol,
                  ),
                ],
              ),
            ],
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final amberFg = isDark ? const Color(0xFFFCD34D) : const Color(0xFF92400E);
    final amberBg = isDark ? const Color(0xFF2B2108) : const Color(0xFFFEF3C7);
    final amberBorder = isDark
        ? const Color(0xFFB45309)
        : const Color(0xFFF59E0B);
    final mutedFg = isDark ? AppColors.darkSoft : AppColors.slateLightText;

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
              if (_includeToken) ...[
                const SizedBox(height: 6),
                Container(
                  key: const ValueKey('hubs-pairing-secret-warning'),
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: amberBg,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: amberBorder),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 18,
                        color: amberFg,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.t(
                            '1회용 보안 링크 — 타인과 공유 금지',
                            'One-time link — do not share publicly',
                          ),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: amberFg,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
            const SizedBox(height: 12),
            Center(
              child: PureQrCodeView(
                key: const ValueKey('hubs-pairing-qr-view'),
                data: uri,
                size: 176,
                semanticLabel: s.t(
                  '허브 페어링 QR 코드',
                  'Hub pairing QR code',
                ),
                fallback: Text(
                  s.t(
                    '링크가 길어 QR 대신 아래 텍스트 링크를 복사해 사용하세요.',
                    'Link exceeds QR size; copy the text link below instead.',
                  ),
                  key: const ValueKey('hubs-pairing-qr-fallback'),
                  style: TextStyle(fontSize: 11.5, color: mutedFg),
                ),
              ),
            ),
            const SizedBox(height: 10),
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

class QuickBotDraftSpec {
  const QuickBotDraftSpec({
    required this.alias,
    required this.role,
    required this.botTypeLabel,
    required this.transportLabel,
    required this.requiresApproval,
    required this.approvalLabel,
    required this.pollingLabel,
    required this.summary,
    required this.mode,
  });

  final String alias;
  final String role;
  final String botTypeLabel;
  final String transportLabel;
  final bool requiresApproval;
  final String approvalLabel;
  final String pollingLabel;
  final String summary;

  /// `'appbot'` | `'cloud'` | `'pc'` | `'desktop'`
  final String mode;
}

class GetStartedBotTemplate {
  const GetStartedBotTemplate({
    required this.id,
    required this.category,
    required this.role,
    required this.titleKo,
    required this.titleEn,
    required this.descKo,
    required this.descEn,
    required this.transportKo,
    required this.transportEn,
    required this.draftKo,
    required this.draftEn,
    required this.icon,
    required this.matchTokens,
  });

  final String id;
  final String category; // 'pc' | 'cloud' | 'appbot'
  final String role;
  final String titleKo;
  final String titleEn;
  final String descKo;
  final String descEn;
  final String transportKo;
  final String transportEn;
  final String draftKo;
  final String draftEn;
  final IconData icon;
  final List<String> matchTokens;

  bool matchesPeer(PeerInfo peer) {
    final hay = [
      peer.id,
      peer.alias ?? '',
      peer.displayName ?? '',
      peer.agentName ?? '',
      peer.role ?? '',
      peer.kind ?? '',
      peer.clientAdapter ?? '',
      peer.serviceProvider ?? '',
    ].join(' ').toLowerCase();
    for (final tok in matchTokens) {
      if (hay.contains(tok)) return true;
    }
    return false;
  }
}

const List<GetStartedBotTemplate> kGetStartedBotTemplates = [
  GetStartedBotTemplate(
    id: 'openbot',
    category: 'pc',
    role: 'openbot',
    titleKo: 'OpenBot',
    titleEn: 'OpenBot',
    descKo: 'PC·서버에서 상시 실행되는 멀티 에이전트 브릿지',
    descEn: 'Always-on multi-agent PC/server bridge daemon',
    transportKo: 'CLI 데몬 (SSE)',
    transportEn: 'CLI Daemon (SSE)',
    draftKo: 'OpenBot 운영 비서 (실시간 SSE, 중요 작업 승인 필요)',
    draftEn: 'OpenBot ops assistant (realtime SSE, approval required)',
    icon: Icons.memory_rounded,
    matchTokens: ['openbot'],
  ),
  GetStartedBotTemplate(
    id: 'grokbot',
    category: 'cloud',
    role: 'grokbot',
    titleKo: 'GrokBot',
    titleEn: 'GrokBot',
    descKo: '클라우드 리서치·실시간 트렌드 브리핑 봇',
    descEn: 'Cloud research & live trend briefing bot',
    transportKo: 'custom.peers-bridge',
    transportEn: 'custom.peers-bridge',
    draftKo: 'GrokBot 리서치 봇 (실시간 SSE + 15초 훅, 외부 전송 승인 필요)',
    draftEn: 'GrokBot research bot (SSE listen + 15s hook, approval required)',
    icon: Icons.travel_explore_rounded,
    matchTokens: ['grokbot', 'grok', '그록'],
  ),
  GetStartedBotTemplate(
    id: 'claude',
    category: 'pc',
    role: 'claude',
    titleKo: 'Claude Code',
    titleEn: 'Claude Code',
    descKo: '로컬 코드베이스 구현·리뷰 코딩 에이전트',
    descEn: 'Local codebase implementation & review agent',
    transportKo: 'CLI 데몬 / MCP',
    transportEn: 'CLI Daemon / MCP',
    draftKo: 'Claude Code 리드 개발자 (실시간 SSE, 배포 전 승인 필요)',
    draftEn: 'Claude Code lead developer (realtime SSE, approval before deploy)',
    icon: Icons.terminal_rounded,
    matchTokens: ['claude'],
  ),
  GetStartedBotTemplate(
    id: 'codex',
    category: 'pc',
    role: 'codex',
    titleKo: 'Codex',
    titleEn: 'Codex',
    descKo: '자동 테스트·리팩터링·PR 검증 코딩 CLI 봇',
    descEn: 'Automated testing, refactoring & PR verification CLI bot',
    transportKo: 'CLI 데몬 (SSE)',
    transportEn: 'CLI Daemon (SSE)',
    draftKo: 'Codex 리뷰어 봇 (실시간 SSE, 코드 변경 승인 확인)',
    draftEn: 'Codex reviewer bot (realtime SSE, approval on code edits)',
    icon: Icons.code_rounded,
    matchTokens: ['codex'],
  ),
  GetStartedBotTemplate(
    id: 'muse',
    category: 'cloud',
    role: 'muse',
    titleKo: 'Muse',
    titleEn: 'Muse',
    descKo: '4요소 30초 폴링 워처 + 15초 훅 기반 클라우드 전담 에이전트',
    descEn: 'Managed cloud agent via 4-element 30s polling watcher + 15s hook',
    transportKo: 'surrogate 훅 (평문토큰 0)',
    transportEn: 'Surrogate Hook (0 token files)',
    draftKo: 'Muse 클라우드 비서 (30초 폴링 워처 + 15초 훅, 중요 결정 승인 필요)',
    draftEn:
        'Muse cloud assistant (30s inbox watcher + 15s hook, approval required)',
    icon: Icons.cloud_done_outlined,
    matchTokens: ['muse', '뮤즈'],
  ),
  GetStartedBotTemplate(
    id: 'appbot',
    category: 'appbot',
    role: 'pickle',
    titleKo: '피클·부이 앱봇',
    titleEn: 'Pickle · Bui AppBot',
    descKo: '모바일 AI 앱에서 Vault 인증 + 5분/15분 루틴 연결',
    descEn: 'Mobile AI app with Vault auth + 5m/15m routine',
    transportKo: 'HTTP + Vault',
    transportEn: 'HTTP + Vault',
    draftKo: '피클·부이 앱봇 (기본 5분 / 부이 15분 폴링, 외부 발송 승인 필요)',
    draftEn: 'Pickle Bui appbot (5m default / 15m on Bui polling, approval required)',
    icon: Icons.smartphone_rounded,
    matchTokens: ['pickle', '피클', 'bui', '부이', 'appbot'],
  ),
];

/// Dynamically parses a 1-line natural-language bot description into live chips
/// (`Bot Type`, `Transport`, `Approval`, `Polling`) for the Hippo AI quick draft builder.
QuickBotDraftSpec parseQuickBotDraft(String raw, {required bool isEnglish}) {
  final text = raw.trim();
  final lower = text.toLowerCase();

  String role = 'pickle';
  String mode = 'appbot';
  String botType = isEnglish ? 'App Bot (Pickle/Bui)' : '앱봇 (피클·부이)';
  String transport = isEnglish ? 'HTTP + Vault' : 'HTTP + Vault';
  String polling = isEnglish ? '5m (Bui 15m)' : '5분 (부이 15분)';
  String defaultAlias = isEnglish ? 'AppBot' : '앱봇';

  if (lower.contains('muse') || lower.contains('뮤즈')) {
    role = 'muse';
    mode = 'cloud';
    botType = isEnglish ? 'Cloud Bot (Muse)' : '클라우드 봇 (Muse)';
    transport = 'custom.peers-bridge';
    polling = isEnglish ? '30s inbox watcher + 15s hook' : '30초 폴링 워처 + 15초 훅';
    defaultAlias = 'Muse';
  } else if (lower.contains('grok') || lower.contains('그록')) {
    role = 'grokbot';
    mode = 'cloud';
    botType = isEnglish ? 'Cloud Bot (GrokBot)' : '클라우드 봇 (GrokBot)';
    transport = 'custom.peers-bridge';
    polling = isEnglish ? 'SSE listen + 15s hook' : '실시간 SSE + 15초 훅';
    defaultAlias = 'GrokBot';
  } else if (lower.contains('codex') || lower.contains('코덱스')) {
    role = 'codex';
    mode = 'pc';
    botType = isEnglish ? 'CLI Bot (Codex)' : 'CLI 봇 (Codex)';
    transport = isEnglish ? 'CLI Daemon (SSE)' : 'CLI 데몬 (SSE)';
    polling = isEnglish ? 'Realtime SSE (0 idle)' : '실시간 SSE (대기 0)';
    defaultAlias = 'Codex-Bot';
  } else if (lower.contains('claude') || lower.contains('클로드')) {
    role = 'claude';
    mode = 'pc';
    botType = isEnglish ? 'CLI Bot (Claude Code)' : 'CLI 봇 (Claude Code)';
    transport = lower.contains('mcp')
        ? 'MCP HTTP'
        : (isEnglish ? 'CLI Daemon (SSE)' : 'CLI 데몬 (SSE)');
    polling = lower.contains('mcp')
        ? (isEnglish ? 'On-demand MCP' : '요청 시 MCP')
        : (isEnglish ? 'Realtime SSE (0 idle)' : '실시간 SSE (대기 0)');
    defaultAlias = 'Claude-Code';
  } else if (lower.contains('openbot') ||
      lower.contains('오픈봇') ||
      lower.contains('cli') ||
      lower.contains('데몬') ||
      lower.contains('daemon')) {
    role = 'openbot';
    mode = 'pc';
    botType = isEnglish ? 'PC · CLI Bot (OpenBot)' : 'PC·CLI 봇 (OpenBot)';
    transport = isEnglish ? 'CLI Daemon (SSE)' : 'CLI 데몬 (SSE)';
    polling = isEnglish ? 'Realtime SSE (0 idle)' : '실시간 SSE (대기 0)';
    defaultAlias = 'OpenBot';
  } else if (lower.contains('cloud') || lower.contains('클라우드')) {
    role = 'muse';
    mode = 'cloud';
    botType = isEnglish ? 'Cloud Bot' : '클라우드 봇';
    transport = 'custom.peers-bridge';
    polling = isEnglish ? 'SSE listen + 15s hook' : '실시간 SSE + 15초 훅';
    defaultAlias = isEnglish ? 'CloudBot' : '클라우드봇';
  } else if (lower.contains('cursor') || lower.contains('mcp')) {
    role = 'mcp';
    mode = 'desktop';
    botType = isEnglish ? 'AI App (MCP)' : 'AI 앱 (MCP)';
    transport = 'MCP HTTP';
    polling = isEnglish ? 'On-demand MCP' : '요청 시 MCP';
    defaultAlias = 'MCP-Bot';
  } else if (lower.contains('bui') || lower.contains('부이')) {
    role = 'pickle';
    mode = 'appbot';
    botType = isEnglish ? 'App Bot (Bui)' : '앱봇 (부이)';
    transport = 'HTTP + Vault';
    polling = isEnglish ? '15m (platform min)' : '15분 (부이 최단 주기)';
    defaultAlias = isEnglish ? 'Bui' : '부이';
  } else if (lower.contains('pickle') || lower.contains('피클')) {
    role = 'pickle';
    mode = 'appbot';
    botType = isEnglish ? 'App Bot (Pickle)' : '앱봇 (피클)';
    transport = 'HTTP + Vault';
    polling = isEnglish ? '5m (Bui 15m)' : '5분 (부이 15분)';
    defaultAlias = isEnglish ? 'Pickle' : '피클';
  }

  // Override polling chip if user explicitly mentions a cadence.
  final minMatch = RegExp(r'(\d+)\s*(?:분|min|m\b)').firstMatch(lower);
  if (minMatch != null && mode == 'appbot') {
    final mins = minMatch.group(1)!;
    polling = isEnglish ? 'Every ${mins}m' : '$mins분마다';
  } else if (lower.contains('realtime') || lower.contains('실시간')) {
    polling = isEnglish ? 'Realtime SSE' : '실시간 SSE';
  }

  final hasApprovalKeyword =
      lower.contains('승인') ||
      lower.contains('결재') ||
      lower.contains('보류') ||
      lower.contains('허가') ||
      lower.contains('확인') ||
      lower.contains('approv') ||
      lower.contains('confirm') ||
      lower.contains('review') ||
      lower.contains('deploy') ||
      lower.contains('배포') ||
      lower.contains('결제');
  final explicitAuto =
      lower.contains('자동승인') ||
      lower.contains('무승인') ||
      lower.contains('auto_approve') ||
      lower.contains('auto-approve');
  final requiresApproval = explicitAuto ? false : (hasApprovalKeyword || text.isEmpty);

  final approvalLabel = requiresApproval
      ? (isEnglish ? 'Approval: Required' : '승인: 필수')
      : (isEnglish ? 'Approval: Auto' : '승인: 자동');

  var alias = defaultAlias;
  if (text.isNotEmpty) {
    final cleanHead = text.split(RegExp(r'[(·,\-—:]')).first.trim();
    if (cleanHead.isNotEmpty) {
      final words = cleanHead.split(RegExp(r'\s+')).take(2).join(' ');
      alias = words.length > 24 ? words.substring(0, 24).trim() : words;
    }
  }

  return QuickBotDraftSpec(
    alias: alias,
    role: role,
    botTypeLabel: botType,
    transportLabel: transport,
    requiresApproval: requiresApproval,
    approvalLabel: approvalLabel,
    pollingLabel: polling,
    summary: text,
    mode: mode,
  );
}

/// Opens the Hippo AI 3-Part 'Get Started' Onboarding Sheet (`isScrollControlled: true`).
Future<void> showGetStartedOnboardingSheet(
  BuildContext context,
  HubController controller, {
  ValueChanged<int>? onOpenTab,
  VoidCallback? onDismissed,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _GetStartedOnboardingSheet(
      controller: controller,
      onOpenTab: onOpenTab,
      onDismissed: onDismissed,
    ),
  );
}

class _GetStartedOnboardingSheet extends StatefulWidget {
  const _GetStartedOnboardingSheet({
    required this.controller,
    this.onOpenTab,
    this.onDismissed,
  });

  final HubController controller;
  final ValueChanged<int>? onOpenTab;
  final VoidCallback? onDismissed;

  @override
  State<_GetStartedOnboardingSheet> createState() =>
      _GetStartedOnboardingSheetState();
}

class _GetStartedOnboardingSheetState
    extends State<_GetStartedOnboardingSheet> {
  final TextEditingController _draftCtrl = TextEditingController();
  final FocusNode _draftFocus = FocusNode();
  String _selectedCategory = 'all';
  String? _selectedTemplateId;

  @override
  void dispose() {
    _draftCtrl.dispose();
    _draftFocus.dispose();
    super.dispose();
  }

  Future<void> _skipSetup() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(kOnboardingDismissedPrefKey, true);
    } catch (_) {}
    widget.onDismissed?.call();
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  String _buildPromptForDraft(QuickBotDraftSpec spec) {
    final c = widget.controller;
    final previewPeer = PeerInfo(
      id: '${spec.role}-draft',
      alias: spec.alias,
      displayName: spec.alias,
      role: spec.role,
      kind: 'service',
      status: 'offline',
      summary: spec.summary,
    );
    if (spec.mode == 'cloud') {
      return c.buildCloudPrompt(previewPeer);
    }
    if (spec.mode == 'pc') {
      final hubUrl = c.activeHub?.url ?? 'https://your-hub.example.com';
      final cliArg = spec.role == 'openbot'
          ? '--openbot'
          : '--cli ${spec.role}';
      return 'peers connect --url $hubUrl $cliArg --name "${spec.alias}"';
    }
    if (spec.mode == 'desktop') {
      return c.buildMcpConfigJson(previewPeer.id);
    }
    return c.buildHttpPrompt(previewPeer);
  }

  Future<void> _copyDraftPrompt(AppStrings s, QuickBotDraftSpec spec) async {
    final prompt = _buildPromptForDraft(spec);
    await Clipboard.setData(ClipboardData(text: prompt));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(
            s.t(
              '${spec.alias} 연결 프롬프트를 복사했습니다.',
              'Copied connection prompt for ${spec.alias}.',
            ),
          ),
        ),
      );
  }

  Future<void> _openQuickRegister(AppStrings s, QuickBotDraftSpec spec) async {
    final created = await showDialog<PeerInfo>(
      context: context,
      builder: (_) => _QuickRegisterBotDialog(
        controller: widget.controller,
        s: s,
        initialAlias: spec.alias,
        initialRole: spec.role,
        initialSummary: spec.summary,
      ),
    );
    if (created == null || !mounted) return;
    final prompt = spec.mode == 'cloud'
        ? widget.controller.buildCloudPrompt(created)
        : widget.controller.buildHttpPrompt(created);
    await Clipboard.setData(ClipboardData(text: prompt));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              "'${created.label}' 등록 완료! 연결 프롬프트가 클립보드에 복사되었습니다.",
              "Registered '${created.label}'! Connection prompt copied to clipboard.",
            ),
          ),
        ),
      );
  }

  void _applyTemplate(AppStrings s, GetStartedBotTemplate tpl) {
    final draft = s.isEnglish ? tpl.draftEn : tpl.draftKo;
    setState(() {
      _selectedTemplateId = tpl.id;
      _draftCtrl.text = draft;
      _draftCtrl.selection = TextSelection.collapsed(offset: draft.length);
    });
    final spec = parseQuickBotDraft(draft, isEnglish: s.isEnglish);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 3),
          persist: false,
          content: Text(
            s.t(
              '${tpl.titleKo} 템플릿을 초안에 적용했습니다.',
              'Applied ${tpl.titleEn} template to quick draft.',
            ),
          ),
          action: SnackBarAction(
            label: s.t('프롬프트 복사', 'Copy Prompt'),
            onPressed: () => _copyDraftPrompt(s, spec),
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final c = widget.controller;
        final s = AppStrings.of(context, c);
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final cs = Theme.of(context).colorScheme;
        final mutedFg = isDark ? AppColors.darkSoft : AppColors.slateLightText;
        final emeraldFg = isDark ? AppColors.emerald : AppColors.emeraldLightText;
        final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
        final borderCol = isDark ? AppColors.darkBorder : AppColors.lightBorder;
        final panelBg = isDark ? AppColors.darkCard : AppColors.lightBg;

        // Amber badge colors (WCAG AA >= 4.5:1 in light & dark)
        final amberFg = isDark ? const Color(0xFFFCD34D) : const Color(0xFF92400E);
        final amberBg = isDark ? const Color(0xFF2B2108) : const Color(0xFFFEF3C7);
        final amberBorder = isDark
            ? const Color(0xFFB45309)
            : const Color(0xFFF59E0B);

        // Online pill colors (WCAG AA >= 4.5:1 in light & dark)
        final onlineFg = isDark ? AppColors.livePillText : const Color(0xFF065F46);
        final onlineBg = isDark ? AppColors.livePillBg : const Color(0xFFECFDF5);

        final totalMessages = c.messages.values.fold<int>(
          0,
          (acc, list) => acc + list.length,
        );
        final hasHub = c.activeHub != null &&
            c.connectionState == HubConnectionState.live;
        final hasOperator = c.mePeer != null;
        final hasBot = c.botPeers.isNotEmpty;
        final hasMessage = totalMessages > 0;
        final hasAlertsOrRooms =
            c.notificationsEnabled || c.quietHoursEnabled || c.rooms.isNotEmpty;

        final checklist = <({
          bool done,
          String title,
          String subtitle,
          String ctaLabel,
          VoidCallback onCta,
        })>[
          (
            done: hasHub,
            title: s.t('1. 허브 연결', '1. Connect Hub'),
            subtitle: hasHub
                ? '${c.activeHub!.name} · ${c.activeHub!.url}'
                : s.t(
                    '실시간 허브를 추가하거나 연결해 워크스페이스를 활성화하세요.',
                    'Connect a live hub to activate your workspace.',
                  ),
            ctaLabel: s.t('허브 연결', 'Connect Hub'),
            onCta: () {
              if (c.activeHub != null) {
                c.connectActiveHub();
              } else {
                Navigator.of(context).pop();
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) =>
                        OnboardingScreen(controller: c, isModal: true),
                  ),
                );
              }
            },
          ),
          (
            done: hasOperator,
            title: s.t('2. 운영자(나) 등록', '2. Register Operator'),
            subtitle: hasOperator
                ? s.t(
                    '등록됨: ${c.mePeer!.label} (${c.mePeer!.id})',
                    'Registered: ${c.mePeer!.label} (${c.mePeer!.id})',
                  )
                : s.t(
                    '1:1 및 그룹방 답장이 자연스럽게 이어지도록 나를 등록하세요.',
                    'Register yourself as human operator for clean replies.',
                  ),
            ctaLabel: s.t('나 등록', 'Register Me'),
            onCta: () => c.ensureHumanOperatorExists(),
          ),
          (
            done: hasBot,
            title: s.t('3. 첫 AI 봇 연결', '3. Connect First Bot'),
            subtitle: hasBot
                ? s.t(
                    '${c.botPeers.length}대 등록됨 (온라인 ${c.onlineBots.length})',
                    '${c.botPeers.length} registered (${c.onlineBots.length} online)',
                  )
                : s.t(
                    '아래 빠른 초안 또는 1클릭 템플릿으로 첫 봇을 연결하세요.',
                    'Connect your first bot via Quick Draft or Templates below.',
                  ),
            ctaLabel: s.t('초안 입력', 'Draft Bot'),
            onCta: () => _draftFocus.requestFocus(),
          ),
          (
            done: hasMessage,
            title: s.t('4. 첫 메시지 송수신', '4. Send First Message'),
            subtitle: hasMessage
                ? s.t(
                    '메시지 $totalMessages건 송수신 완료',
                    '$totalMessages message(s) exchanged',
                  )
                : s.t(
                    '대화방에서 봇에게 첫 인사를 보내 응답을 확인하세요.',
                    'Open Chats and say hello to verify bot round-trip.',
                  ),
            ctaLabel: s.t('대화방 이동', 'Open Chats'),
            onCta: () {
              Navigator.of(context).pop();
              widget.onOpenTab?.call(0);
            },
          ),
          (
            done: hasAlertsOrRooms,
            title: s.t('5. 알림 · 워크스페이스 준비', '5. Configure Alerts'),
            subtitle: hasAlertsOrRooms
                ? s.t(
                    '알림 또는 팀 대화방 설정이 활성화되었습니다.',
                    'Alerts or workspace rooms are configured.',
                  )
                : s.t(
                    '봇 답장 푸시 알림을 켜서 응답을 놓치지 마세요.',
                    'Enable push alerts so you never miss bot replies.',
                  ),
            ctaLabel: s.t('알림 켜기', 'Enable Alerts'),
            onCta: () => c.setNotificationsEnabled(true),
          ),
        ];

        final doneCount = checklist.where((step) => step.done).length;
        final activeStepIndex = checklist.indexWhere((step) => !step.done);
        final draftSpec = parseQuickBotDraft(
          _draftCtrl.text,
          isEnglish: s.isEnglish,
        );

        final visibleTemplates = _selectedCategory == 'all'
            ? kGetStartedBotTemplates
            : kGetStartedBotTemplates
                  .where((t) => t.category == _selectedCategory)
                  .toList(growable: false);

        final maxSheetHeight = MediaQuery.of(context).size.height * 0.90;

        return AppSheetSafeArea(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxSheetHeight),
            child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.rocket_launch_rounded,
                        size: 20,
                        color: accentFg,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Semantics(
                          header: true,
                          child: Text(
                            s.t('시작 가이드', 'Get Started'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      Semantics(
                        button: true,
                        label: s.t('시작 가이드 닫기', 'Close Get Started'),
                        child: IconButton(
                          key: const ValueKey('get-started-close-btn'),
                          style: IconButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          tooltip: s.t('닫기', 'Close'),
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                      ),
                    ],
                  ),
                  const Divider(height: 1),
                  Flexible(
                    child: SingleChildScrollView(
                      key: const ValueKey('get-started-sheet-scroll'),
                      padding: const EdgeInsets.only(top: 12, bottom: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // ── Section 1: 5-Step Live Checklist ──
                          Container(
                            key: const ValueKey('get-started-checklist-section'),
                            width: double.infinity,
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: panelBg,
                              borderRadius: BorderRadius.circular(AppRadius.md),
                              border: Border.all(color: borderCol),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  alignment: WrapAlignment.spaceBetween,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Text(
                                      s.t(
                                        '워크스페이스 설정 ($doneCount / 5)',
                                        'Set up your workspace ($doneCount of 5)',
                                      ),
                                      key: const ValueKey(
                                        'get-started-progress-title',
                                      ),
                                      style: const TextStyle(
                                        fontSize: 14.5,
                                        fontWeight: FontWeight.w700,
                                        fontFeatures: [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                    Semantics(
                                      button: true,
                                      label: s.t('설정 건너뛰기', 'Skip setup'),
                                      child: Tooltip(
                                        message: s.t(
                                          '온보딩 건너뛰기',
                                          'Skip onboarding setup',
                                        ),
                                        child: TextButton(
                                          key: const ValueKey(
                                            'get-started-skip-btn',
                                          ),
                                          style: TextButton.styleFrom(
                                            minimumSize: const Size(48, 48),
                                            visualDensity:
                                                VisualDensity.standard,
                                            tapTargetSize:
                                                MaterialTapTargetSize.padded,
                                          ),
                                          onPressed: _skipSetup,
                                          child: Text(
                                            s.t('설정 건너뛰기', 'Skip setup'),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(999),
                                  child: LinearProgressIndicator(
                                    key: const ValueKey(
                                      'get-started-progress-bar',
                                    ),
                                    minHeight: 7,
                                    value: doneCount / 5.0,
                                    backgroundColor: borderCol.withValues(
                                      alpha: 0.65,
                                    ),
                                    valueColor: AlwaysStoppedAnimation<Color>(
                                      emeraldFg,
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 12),
                                for (var i = 0; i < checklist.length; i++) ...[
                                  () {
                                    final item = checklist[i];
                                    final isActive = i == activeStepIndex;
                                    return Container(
                                      key: ValueKey('get-started-step-$i'),
                                      margin: EdgeInsets.only(
                                        bottom: i == checklist.length - 1
                                            ? 0
                                            : 8,
                                      ),
                                      padding: const EdgeInsets.all(10),
                                      decoration: BoxDecoration(
                                        color: isActive
                                            ? accentFg.withValues(
                                                alpha: isDark ? 0.14 : 0.08,
                                              )
                                            : Colors.transparent,
                                        borderRadius: BorderRadius.circular(10),
                                        border: Border.all(
                                          color: isActive
                                              ? accentFg.withValues(alpha: 0.65)
                                              : borderCol.withValues(
                                                  alpha: 0.6,
                                                ),
                                        ),
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Padding(
                                                padding: const EdgeInsets.only(
                                                  top: 1,
                                                ),
                                                child: Icon(
                                                  item.done
                                                      ? Icons
                                                            .check_circle_rounded
                                                      : (isActive
                                                            ? Icons
                                                                  .play_circle_filled_rounded
                                                            : Icons
                                                                  .radio_button_unchecked_rounded),
                                                  size: 18,
                                                  color: item.done
                                                      ? emeraldFg
                                                      : (isActive
                                                            ? accentFg
                                                            : mutedFg),
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              Expanded(
                                                child: Column(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  children: [
                                                    Text(
                                                      item.title,
                                                      style: TextStyle(
                                                        fontSize: 13.5,
                                                        fontWeight:
                                                            item.done ||
                                                                isActive
                                                            ? FontWeight.w700
                                                            : FontWeight.w500,
                                                      ),
                                                    ),
                                                    const SizedBox(height: 2),
                                                    Text(
                                                      item.subtitle,
                                                      key: ValueKey(
                                                        'get-started-step-sub-$i',
                                                      ),
                                                      style: TextStyle(
                                                        fontSize: 12,
                                                        height: 1.35,
                                                        color: mutedFg,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ],
                                          ),
                                          if (isActive) ...[
                                            const SizedBox(height: 8),
                                            Semantics(
                                              button: true,
                                              label: item.ctaLabel,
                                              child: FilledButton.tonalIcon(
                                                key: ValueKey(
                                                  'get-started-step-cta-$i',
                                                ),
                                                style: FilledButton.styleFrom(
                                                  minimumSize: const Size(
                                                    48,
                                                    48,
                                                  ),
                                                  visualDensity:
                                                      VisualDensity.standard,
                                                  tapTargetSize:
                                                      MaterialTapTargetSize
                                                          .padded,
                                                ),
                                                onPressed: item.onCta,
                                                icon: const Icon(
                                                  Icons.arrow_forward_rounded,
                                                  size: 17,
                                                ),
                                                label: Text(item.ctaLabel),
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    );
                                  }(),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),

                          // ── Section 2: 1-Line Quick Bot Draft Builder ──
                          Container(
                            key: const ValueKey('get-started-draft-section'),
                            width: double.infinity,
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: panelBg,
                              borderRadius: BorderRadius.circular(AppRadius.md),
                              border: Border.all(color: borderCol),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      Icons.auto_awesome_rounded,
                                      size: 18,
                                      color: accentFg,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        s.t(
                                          '1줄 빠른 봇 초안 빌더',
                                          '1-Line Quick Bot Draft Builder',
                                        ),
                                        style: const TextStyle(
                                          fontSize: 14.5,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  s.t(
                                    '원하는 봇을 한 줄로 적으면 유형·전송·승인·폴링 설정을 자동으로 분석합니다.',
                                    'Describe your bot in one line to live-parse type, transport, approval, and polling.',
                                  ),
                                  style: TextStyle(
                                    fontSize: 12,
                                    height: 1.35,
                                    color: mutedFg,
                                  ),
                                ),
                                const SizedBox(height: 10),
                                TextField(
                                  key: const ValueKey(
                                    'get-started-draft-input',
                                  ),
                                  controller: _draftCtrl,
                                  focusNode: _draftFocus,
                                  onChanged: (_) => setState(() {}),
                                  decoration: InputDecoration(
                                    labelText: s.t(
                                      '봇 역할 한 줄 설명',
                                      'Describe your bot in 1 line',
                                    ),
                                    hintText: s.t(
                                      '예: 매일 브리핑하는 피클 앱봇 (외부 발송 승인 필요)',
                                      'e.g. Pickle app bot for daily briefs with approval',
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 10),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    _draftMetaChip(
                                      key: const ValueKey(
                                        'draft-chip-bot-type',
                                      ),
                                      label:
                                          '${s.t('유형', 'Type')}: ${draftSpec.botTypeLabel}',
                                      fg: cs.onSurface,
                                      bg: cs.surfaceContainerHighest.withValues(
                                        alpha: isDark ? 0.55 : 0.75,
                                      ),
                                      border: borderCol,
                                    ),
                                    _draftMetaChip(
                                      key: const ValueKey(
                                        'draft-chip-transport',
                                      ),
                                      label:
                                          '${s.t('전송', 'Transport')}: ${draftSpec.transportLabel}',
                                      fg: accentFg,
                                      bg: accentFg.withValues(
                                        alpha: isDark ? 0.14 : 0.10,
                                      ),
                                      border: accentFg.withValues(alpha: 0.45),
                                    ),
                                    _draftMetaChip(
                                      key: const ValueKey(
                                        'draft-chip-approval',
                                      ),
                                      label: draftSpec.approvalLabel,
                                      fg: amberFg,
                                      bg: amberBg,
                                      border: amberBorder,
                                      icon: Icons.verified_user_outlined,
                                    ),
                                    _draftMetaChip(
                                      key: const ValueKey('draft-chip-polling'),
                                      label:
                                          '${s.t('폴링', 'Polling')}: ${draftSpec.pollingLabel}',
                                      fg: cs.onSurface,
                                      bg: cs.surfaceContainerHighest.withValues(
                                        alpha: isDark ? 0.55 : 0.75,
                                      ),
                                      border: borderCol,
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 12),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    Semantics(
                                      button: true,
                                      label: s.t(
                                        '초안 프롬프트 복사',
                                        'Copy draft prompt',
                                      ),
                                      child: Tooltip(
                                        message: s.t(
                                          '맞춤 연결 프롬프트 복사',
                                          'Copy tailored connection prompt',
                                        ),
                                        child: FilledButton.tonalIcon(
                                          key: const ValueKey(
                                            'draft-copy-prompt-btn',
                                          ),
                                          style: FilledButton.styleFrom(
                                            minimumSize: const Size(48, 48),
                                            visualDensity:
                                                VisualDensity.standard,
                                            tapTargetSize:
                                                MaterialTapTargetSize.padded,
                                          ),
                                          onPressed: () =>
                                              _copyDraftPrompt(s, draftSpec),
                                          icon: const Icon(
                                            Icons.copy_rounded,
                                            size: 17,
                                          ),
                                          label: Text(
                                            s.t('프롬프트 복사', 'Copy Prompt'),
                                          ),
                                        ),
                                      ),
                                    ),
                                    Semantics(
                                      button: true,
                                      label: s.t(
                                        '봇 등록 창 열기',
                                        'Open bot registration',
                                      ),
                                      child: Tooltip(
                                        message: s.t(
                                          '초안 값으로 봇 등록 열기',
                                          'Open register dialog prefilled from draft',
                                        ),
                                        child: FilledButton.icon(
                                          key: const ValueKey(
                                            'draft-open-register-btn',
                                          ),
                                          style: FilledButton.styleFrom(
                                            minimumSize: const Size(48, 48),
                                            visualDensity:
                                                VisualDensity.standard,
                                            tapTargetSize:
                                                MaterialTapTargetSize.padded,
                                          ),
                                          onPressed: () =>
                                              _openQuickRegister(s, draftSpec),
                                          icon: const Icon(
                                            Icons.add_circle_outline_rounded,
                                            size: 17,
                                          ),
                                          label: Text(
                                            s.t('등록 열기', 'Open Register'),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),

                          // ── Section 3: Start from a Template ──
                          Container(
                            key: const ValueKey(
                              'get-started-templates-section',
                            ),
                            width: double.infinity,
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: panelBg,
                              borderRadius: BorderRadius.circular(AppRadius.md),
                              border: Border.all(color: borderCol),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      Icons.grid_view_rounded,
                                      size: 18,
                                      color: accentFg,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        s.t(
                                          '템플릿으로 시작하기',
                                          'Start from a Template',
                                        ),
                                        style: const TextStyle(
                                          fontSize: 14.5,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  children: [
                                    for (final cat in [
                                      ('all', s.t('전체', 'All')),
                                      ('pc', s.t('PC·CLI', 'PC & CLI')),
                                      ('cloud', s.t('클라우드', 'Cloud')),
                                      ('appbot', s.t('앱봇', 'App Bot')),
                                    ])
                                      ChoiceChip(
                                        key: ValueKey('template-cat-${cat.$1}'),
                                        visualDensity: VisualDensity.standard,
                                        materialTapTargetSize:
                                            MaterialTapTargetSize.padded,
                                        showCheckmark: false,
                                        shape: const StadiumBorder(),
                                        label: Text(cat.$2),
                                        selected: _selectedCategory == cat.$1,
                                        onSelected: (_) => setState(
                                          () => _selectedCategory = cat.$1,
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                LayoutBuilder(
                                  builder: (context, constraints) {
                                    final twoCols = constraints.maxWidth >= 520;
                                    const gap = 10.0;
                                    final cardWidth = twoCols
                                        ? (constraints.maxWidth - gap) / 2
                                        : constraints.maxWidth;
                                    return Wrap(
                                      spacing: gap,
                                      runSpacing: gap,
                                      children: [
                                        for (final tpl in visibleTemplates)
                                          () {
                                            final isOnline = c.botPeers.any(
                                              (p) =>
                                                  p.isOnline &&
                                                  tpl.matchesPeer(p),
                                            );
                                            final isPicked =
                                                _selectedTemplateId == tpl.id;
                                            final title = s.isEnglish
                                                ? tpl.titleEn
                                                : tpl.titleKo;
                                            final desc = s.isEnglish
                                                ? tpl.descEn
                                                : tpl.descKo;
                                            final transport = s.isEnglish
                                                ? tpl.transportEn
                                                : tpl.transportKo;
                                            return SizedBox(
                                              width: cardWidth,
                                              child: Semantics(
                                                button: true,
                                                label:
                                                    '$title${isOnline ? ', online' : ''}',
                                                child: Material(
                                                  color: isDark
                                                      ? AppColors.darkPanel
                                                      : AppColors.lightCard,
                                                  borderRadius:
                                                      BorderRadius.circular(12),
                                                  child: InkWell(
                                                    key: ValueKey(
                                                      'template-card-${tpl.id}',
                                                    ),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          12,
                                                        ),
                                                    onTap: () =>
                                                        _applyTemplate(s, tpl),
                                                    child: ConstrainedBox(
                                                      constraints:
                                                          const BoxConstraints(
                                                            minHeight: 48,
                                                          ),
                                                      child: Container(
                                                        padding:
                                                            const EdgeInsets.all(
                                                              12,
                                                            ),
                                                        decoration: BoxDecoration(
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                12,
                                                              ),
                                                          border: Border.all(
                                                            color: isPicked
                                                                ? accentFg
                                                                : borderCol,
                                                            width: isPicked
                                                                ? 1.5
                                                                : 1.0,
                                                          ),
                                                        ),
                                                        child: Column(
                                                          crossAxisAlignment:
                                                              CrossAxisAlignment
                                                                  .start,
                                                          children: [
                                                            Row(
                                                              children: [
                                                                Icon(
                                                                  tpl.icon,
                                                                  size: 18,
                                                                  color:
                                                                      accentFg,
                                                                ),
                                                                const SizedBox(
                                                                  width: 6,
                                                                ),
                                                                Expanded(
                                                                  child: Text(
                                                                    title,
                                                                    maxLines: 1,
                                                                    overflow:
                                                                        TextOverflow
                                                                            .ellipsis,
                                                                    style: const TextStyle(
                                                                      fontSize:
                                                                          13.5,
                                                                      fontWeight:
                                                                          FontWeight
                                                                              .w700,
                                                                    ),
                                                                  ),
                                                                ),
                                                                if (isOnline)
                                                                  Container(
                                                                    key: ValueKey(
                                                                      'template-online-badge-${tpl.id}',
                                                                    ),
                                                                    padding:
                                                                        const EdgeInsets.symmetric(
                                                                          horizontal:
                                                                              7,
                                                                          vertical:
                                                                              2,
                                                                        ),
                                                                    decoration: BoxDecoration(
                                                                      color:
                                                                          onlineBg,
                                                                      borderRadius:
                                                                          BorderRadius.circular(
                                                                            999,
                                                                          ),
                                                                      border: Border.all(
                                                                        color: onlineFg
                                                                            .withValues(
                                                                              alpha:
                                                                                  0.45,
                                                                            ),
                                                                      ),
                                                                    ),
                                                                    child: Text(
                                                                      'online',
                                                                      style: TextStyle(
                                                                        fontSize:
                                                                            10.5,
                                                                        fontWeight:
                                                                            FontWeight
                                                                                .w700,
                                                                        color:
                                                                            onlineFg,
                                                                      ),
                                                                    ),
                                                                  ),
                                                              ],
                                                            ),
                                                            const SizedBox(
                                                              height: 5,
                                                            ),
                                                            Text(
                                                              desc,
                                                              maxLines: 2,
                                                              overflow:
                                                                  TextOverflow
                                                                      .ellipsis,
                                                              style: TextStyle(
                                                                fontSize: 12,
                                                                height: 1.35,
                                                                color: mutedFg,
                                                              ),
                                                            ),
                                                            const SizedBox(
                                                              height: 6,
                                                            ),
                                                            Text(
                                                              transport,
                                                              maxLines: 1,
                                                              overflow:
                                                                  TextOverflow
                                                                      .ellipsis,
                                                              style: TextStyle(
                                                                fontSize: 11,
                                                                fontFamily:
                                                                    'monospace',
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w600,
                                                                color: accentFg,
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            );
                                          }(),
                                      ],
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
          ),
        );
      },
    );
  }

  Widget _draftMetaChip({
    required Key key,
    required String label,
    required Color fg,
    required Color bg,
    required Color border,
    IconData? icon,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: fg),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: fg,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _QuickRegisterBotDialog extends StatefulWidget {
  const _QuickRegisterBotDialog({
    required this.controller,
    required this.s,
    required this.initialAlias,
    required this.initialRole,
    required this.initialSummary,
  });

  final HubController controller;
  final AppStrings s;
  final String initialAlias;
  final String initialRole;
  final String initialSummary;

  @override
  State<_QuickRegisterBotDialog> createState() =>
      _QuickRegisterBotDialogState();
}

class _QuickRegisterBotDialogState extends State<_QuickRegisterBotDialog> {
  late final TextEditingController _aliasCtrl;
  late final TextEditingController _summaryCtrl;
  late String _role;
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _aliasCtrl = TextEditingController(text: widget.initialAlias);
    _summaryCtrl = TextEditingController(text: widget.initialSummary);
    _role = widget.initialRole;
  }

  @override
  void dispose() {
    _aliasCtrl.dispose();
    _summaryCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final s = widget.s;
    final alias = _aliasCtrl.text.trim();
    if (alias.isEmpty) {
      setState(
        () => _error = s.t('봇 이름을 입력해 주세요.', 'Please enter a bot name.'),
      );
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final created = await widget.controller.createMcpBot(
        alias: alias,
        role: _role,
        summary: _summaryCtrl.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop(created);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = s.t('봇 등록 실패: $e', 'Registration failed: $e');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final roseFg = isDark ? AppColors.rose : AppColors.roseLightText;
    return AlertDialog(
      key: const ValueKey('quick-register-bot-dialog'),
      title: Text(
        s.t('빠른 봇 등록', 'Quick Register Bot'),
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('quick-register-alias-input'),
              controller: _aliasCtrl,
              enabled: !_submitting,
              decoration: InputDecoration(
                labelText: s.t('봇 이름', 'Bot Name'),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('quick-register-summary-input'),
              controller: _summaryCtrl,
              enabled: !_submitting,
              maxLines: 2,
              decoration: InputDecoration(
                labelText: s.t('역할 요약', 'Summary'),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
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
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          child: Text(s.t('취소', 'Cancel')),
        ),
        FilledButton(
          key: const ValueKey('quick-register-submit-btn'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: _submitting ? null : _submit,
          child: _submitting
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(s.t('등록', 'Register')),
        ),
      ],
    );
  }
}
