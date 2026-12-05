import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/notification_service.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/voice_settings_sheet.dart';
import 'onboarding_screen.dart';

/// Opens [uri] in an external application. Injectable so widget tests can
/// capture the URL without going through platform channels.
typedef UrlLauncher = Future<bool> Function(Uri uri);

Future<bool> _defaultLaunchExternal(Uri uri) =>
    launchUrl(uri, mode: LaunchMode.externalApplication);

class HubsTab extends StatelessWidget {
  const HubsTab({super.key, required this.controller, this.launcher});

  final HubController controller;
  final UrlLauncher? launcher;

  UrlLauncher get _launch => launcher ?? _defaultLaunchExternal;

  Future<void> _openWebDashboard() async {
    final hub = controller.activeHub;
    if (hub == null) return;
    await _launch(Uri.parse('${hub.url}/dashboard'));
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
              const Divider(height: 1),
              ListTile(
                leading: Icon(
                  Icons.mic_none_rounded,
                  color: controller.voiceConfig.livekitEnabled
                      ? AppColors.teal
                      : null,
                ),
                title: const Text(
                  '음성 입력 (LiveKit Nova-3) 설정',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  controller.voiceConfig.livekitEnabled
                      ? 'LiveKit Deepgram Nova-3 활성 (${controller.voiceConfig.language})'
                      : '현재 디바이스 기본 STT · 탭해서 LiveKit 키 입력',
                  style: const TextStyle(fontSize: 11.5),
                ),
                trailing: OutlinedButton(
                  key: const ValueKey('hubs-voice-settings-btn'),
                  onPressed: () => showVoiceSettingsSheet(context, controller),
                  child: const Text('키 설정', style: TextStyle(fontSize: 12)),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        _VersionSyncCard(
          controller: controller,
          launch: _launch,
          preferInAppUpdater: launcher == null,
        ),
        if (!controller.githubStarred) ...[
          const SizedBox(height: 14),
          _GithubStarCard(
            onStar: () async {
              await _launch(Uri.parse(HubController.kGithubRepoUrl));
              await controller.markGithubStarred();
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('GitHub Star 응원 감사합니다! ⭐'),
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
    required this.onStar,
    required this.onAlreadyStarred,
  });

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
            const Row(
              children: [
                Icon(Icons.star_rounded, color: AppColors.amber, size: 20),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'GitHub Star로 응원해 주세요',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            const Text(
              'peers-bridge가 유용하셨다면 GitHub 저장소에 Star를 눌러주세요. 이미 누르셨다면 제외할 수 있습니다.',
              style: TextStyle(fontSize: 12, color: AppColors.darkMuted),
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
                  label: const Text('⭐ GitHub Star 하러 가기'),
                ),
                TextButton(
                  key: const ValueKey('hubs-github-star-already-btn'),
                  onPressed: onAlreadyStarred,
                  child: const Text('이미 했어요'),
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
    required this.controller,
    required this.launch,
    this.preferInAppUpdater = true,
  });

  final HubController controller;
  final UrlLauncher launch;
  final bool preferInAppUpdater;

  static const _mono = TextStyle(
    fontFamily: 'monospace',
    fontSize: 12,
    height: 1.35,
  );

  // ---- Derived labels -------------------------------------------------

  String get _appVersionLabel => 'v${controller.appVersion}';

  String get _serverVersionLabel {
    final info = controller.versionInfo;
    if (info == null) return '확인 중';
    final v = info.serverVersion.trim();
    return v.isEmpty ? '알 수 없음' : 'v$v';
  }

  String get _releaseLabel {
    final info = controller.versionInfo;
    if (info == null) return '확인 중';
    final label = info.latestRelease?.label ?? '';
    if (label.isNotEmpty) return 'v$label';
    if (info.checkError != null) return '확인 불가 (오프라인)';
    return '없음';
  }

  /// (label, color) for the status pill.
  (String, Color) get _status {
    final info = controller.versionInfo;
    if (info == null) return ('확인 중', AppColors.darkMuted);
    if (info.versionMismatch) return ('앱·서버 버전 차이', AppColors.amber);
    if (info.updateAvailable) return ('업데이트 필요', AppColors.rose);
    return ('최신 상태', AppColors.emerald);
  }

  bool get _showApkButton {
    final info = controller.versionInfo;
    if (info == null) return false;
    return info.appUpdateAvailable || info.latestRelease?.downloadUrl != null;
  }

  bool get _serverNeedsUpdate {
    final info = controller.versionInfo;
    if (info == null) return false;
    return info.serverUpdateAvailable || info.versionMismatch;
  }

  // ---- Actions --------------------------------------------------------

  Future<void> _downloadApk(BuildContext context) async {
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
        const SnackBar(content: Text('링크를 열 수 없습니다. 브라우저에서 다시 시도해 주세요.')),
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
              ? '서버 업데이트 완료${result.status.isNotEmpty ? ' · ${result.status}' : ''}'
              : '서버 업데이트 실패${result.message.isNotEmpty ? ' · ${result.message}' : ''}',
        ),
      ),
    );
  }

  Future<void> _copyUpdateCommand(BuildContext context, String cmd) async {
    await Clipboard.setData(ClipboardData(text: cmd));
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('업데이트 명령을 복사했습니다.')));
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
                const Expanded(
                  child: Text(
                    '버전 및 업데이트 동기화',
                    style: TextStyle(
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
            _row('앱 버전', _appVersionLabel),
            _row('서버 버전', _serverVersionLabel),
            _row('최신 GitHub Release', _releaseLabel),
            if (info?.checkError != null)
              Padding(
                padding: const EdgeInsets.only(top: 4, left: 132),
                child: Text(
                  '릴리스 확인 실패: ${info!.checkError}',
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
                  label: const Text('다시 확인'),
                ),
              ],
            ),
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
                title: const Text(
                  '최신 Android APK 다운로드 · 설치',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: controller.appUpdateStatus != null
                    ? Text(
                        controller.appUpdateStatus!,
                        style: const TextStyle(fontSize: 12),
                      )
                    : (apkUrl == null
                          ? const Text('릴리스에 다운로드 링크가 없습니다. 다시 확인해 주세요.')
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
                            ? '서버 업데이트 중…'
                            : '서버 지금 업데이트',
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
                      const Text(
                        '이 허브는 자체 업데이트가 비활성화되어 있습니다. 서버에서 아래 명령을 직접 실행하세요.',
                        style: TextStyle(
                          fontSize: 12,
                          color: AppColors.darkMuted,
                        ),
                      ),
                      if (cmd.isNotEmpty) ...[
                        const SizedBox(height: 8),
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
                          icon: const Icon(Icons.copy_all_outlined, size: 16),
                          label: const Text('업데이트 명령 복사'),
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
