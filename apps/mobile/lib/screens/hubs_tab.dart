import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/notification_service.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import 'onboarding_screen.dart';

class HubsTab extends StatelessWidget {
  const HubsTab({super.key, required this.controller});

  final HubController controller;

  Future<void> _openWebDashboard() async {
    final hub = controller.activeHub;
    if (hub == null) return;
    await launchUrl(
      Uri.parse('${hub.url}/dashboard'),
      mode: LaunchMode.externalApplication,
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final active = controller.activeHub;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 36),
      children: [
        Row(
          children: [
            const Text(
              '저장된 허브',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            const Spacer(),
            FilledButton.tonalIcon(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => OnboardingScreen(
                      controller: controller,
                      isModal: true,
                    ),
                  ),
                );
              },
              icon: const Icon(Icons.add, size: 18),
              label: const Text('허브 추가 / 1클릭 배포'),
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
              trailing: IconButton(
                tooltip: '삭제',
                icon: const Icon(Icons.delete_outline, color: AppColors.rose),
                onPressed: () => controller.removeHub(hub.id),
              ),
              onTap: () => controller.selectHub(hub.id),
            ),
          ),
        if (active != null) ...[
          const SizedBox(height: 6),
          Card(
            child: ListTile(
              leading: Icon(Icons.open_in_browser, color: cs.secondary),
              title: const Text('웹 대시보드 열기 (/dashboard)'),
              subtitle: Text('${active.url}/dashboard'),
              trailing: const Icon(Icons.open_in_new, size: 18),
              onTap: _openWebDashboard,
            ),
          ),
        ],
        const SizedBox(height: 20),
        const Text(
          '앱 설정',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 10),
        Card(
          child: Column(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.notifications_active_outlined),
                title: const Text('실시간 봇 답장 · 업무 알림'),
                subtitle: const Text('새 메시지나 확인 필요 업무가 생기면 기기 알림 표시'),
                value: controller.notificationsEnabled,
                onChanged: (v) async {
                  final ok = await controller.setNotificationsEnabled(v);
                  if (!ok && context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('기기 알림 권한이 필요합니다. 시스템 설정에서 허용해 주세요.'),
                      ),
                    );
                  }
                },
              ),
              SwitchListTile(
                secondary: const Icon(Icons.sync_lock_outlined),
                title: const Text('백그라운드 상시 알림 유지 (Android)'),
                subtitle: const Text(
                  'Firebase 없이 저전력 포그라운드 SSE 연결을 유지합니다. 배터리 사용량이 표시될 수 있으므로 필요할 때만 켜세요.',
                ),
                value: controller.backgroundAlertsEnabled,
                onChanged: (v) => controller.setBackgroundAlertsEnabled(v),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.notification_add_outlined),
                title: const Text('알림 테스트 보내기'),
                onTap: () async {
                  await NotificationService.instance.showAlert(
                    title: 'peers-bridge',
                    body: '모바일 알림이 정상적으로 작동하고 있습니다!',
                  );
                },
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '화면 테마',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<ThemeMode>(
                        segments: const [
                          ButtonSegment(
                            value: ThemeMode.dark,
                            icon: Icon(Icons.dark_mode, size: 16),
                            label: Text('다크'),
                          ),
                          ButtonSegment(
                            value: ThemeMode.light,
                            icon: Icon(Icons.light_mode, size: 16),
                            label: Text('라이트'),
                          ),
                          ButtonSegment(
                            value: ThemeMode.system,
                            icon: Icon(Icons.brightness_auto, size: 16),
                            label: Text('시스템'),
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
            ],
          ),
        ),
      ],
    );
  }
}
