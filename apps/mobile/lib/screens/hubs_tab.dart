import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../services/notification_service.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/hub_auth_sheet.dart';
import '../widgets/telephony_settings_sheet.dart';
import '../widgets/voice_settings_sheet.dart';
import 'onboarding_screen.dart';

/// Opens [uri] in an external application. Injectable so widget tests can
/// capture the URL without going through platform channels.
typedef UrlLauncher = Future<bool> Function(Uri uri);

Future<bool> _defaultLaunchExternal(Uri uri) =>
    launchUrl(uri, mode: LaunchMode.externalApplication);

class HubsTab extends StatelessWidget {
  const HubsTab({
    super.key,
    required this.controller,
    this.launcher,
    this.isPlayStoreBuild,
  });

  final HubController controller;
  final UrlLauncher? launcher;
  final bool? isPlayStoreBuild;

  UrlLauncher get _launch => launcher ?? _defaultLaunchExternal;
  bool get _isPlayStoreBuild => isPlayStoreBuild ?? controller.isPlayStoreBuild;

  Future<void> _openWebDashboard() async {
    final hub = controller.activeHub;
    if (hub == null) return;
    await _launch(Uri.parse('${hub.url}/dashboard'));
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
        const SizedBox(height: 18),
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
            ],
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
          preferInAppUpdater: launcher == null,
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
