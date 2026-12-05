import 'package:flutter/material.dart';

import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import 'board_tab.dart';
import 'chats_tab.dart';
import 'hubs_tab.dart';
import 'peers_tab.dart';

class HomeShell extends StatefulWidget {
  const HomeShell({super.key, required this.controller});

  final HubController controller;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _tabIndex = 0;

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final hub = c.activeHub;
    final stateColor = switch (c.connectionState) {
      HubConnectionState.live => AppColors.emerald,
      HubConnectionState.connecting ||
      HubConnectionState.reconnecting =>
        AppColors.amber,
      HubConnectionState.error => AppColors.rose,
      HubConnectionState.disconnected => AppColors.darkMuted,
    };
    final stateLabel = switch (c.connectionState) {
      HubConnectionState.live => 'LIVE',
      HubConnectionState.connecting => '연결중…',
      HubConnectionState.reconnecting => '재연결중…',
      HubConnectionState.error => '연결 오류',
      HubConnectionState.disconnected => '연결 끊김',
    };

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  hub?.name ?? 'peers-bridge',
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: stateColor.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: stateColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        stateLabel,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: stateColor,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (hub != null)
              Text(
                hub.url,
                style: const TextStyle(
                  fontSize: 11,
                  color: AppColors.darkMuted,
                ),
              ),
          ],
        ),
        actions: [
          if (c.connectionState == HubConnectionState.error)
            IconButton(
              tooltip: '다시 연결',
              icon: const Icon(Icons.refresh),
              onPressed: c.connectActiveHub,
            ),
        ],
      ),
      body: Column(
        children: [
          if (c.hasUpdateAlert)
            _UpdateBanner(
              info: c.versionInfo!,
              appVersion: c.appVersion,
              onOpenHubTab: () => setState(() => _tabIndex = 3),
              onDismiss: c.dismissUpdateBanner,
            ),
          if (c.lastError != null &&
              c.connectionState == HubConnectionState.error)
            MaterialBanner(
              content: Text(
                c.lastError!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12.5),
              ),
              leading: const Icon(Icons.error_outline, color: AppColors.rose),
              actions: [
                TextButton(
                  onPressed: c.connectActiveHub,
                  child: const Text('재시도'),
                ),
              ],
            ),
          if (c.connectionState == HubConnectionState.live && c.mePeer == null)
            MaterialBanner(
              content: const Text(
                '사람 운영자 피어가 아직 없습니다. 등록하면 1:1 및 그룹방 답장이 더 깔끔하게 연결됩니다.',
                style: TextStyle(fontSize: 12.5),
              ),
              leading: const Icon(Icons.person_add_alt, color: AppColors.teal),
              actions: [
                TextButton(
                  onPressed: () => c.ensureHumanOperatorExists(),
                  child: const Text('★ 나 등록'),
                ),
              ],
            ),
          Expanded(
            child: IndexedStack(
              index: _tabIndex,
              children: [
                ChatsTab(controller: c),
                BoardTab(controller: c),
                PeersTab(controller: c),
                HubsTab(controller: c),
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: (i) => setState(() => _tabIndex = i),
        destinations: [
          NavigationDestination(
            icon: Badge(
              isLabelVisible: c.totalUnreadCount > 0,
              label: Text('${c.totalUnreadCount}'),
              child: const Icon(Icons.chat_bubble_outline),
            ),
            selectedIcon: Badge(
              isLabelVisible: c.totalUnreadCount > 0,
              label: Text('${c.totalUnreadCount}'),
              child: const Icon(Icons.chat_bubble),
            ),
            label: '대화방',
          ),
          NavigationDestination(
            icon: Badge(
              isLabelVisible: c.reviewTaskCount > 0,
              label: Text('${c.reviewTaskCount}'),
              child: const Icon(Icons.view_kanban_outlined),
            ),
            selectedIcon: Badge(
              isLabelVisible: c.reviewTaskCount > 0,
              label: Text('${c.reviewTaskCount}'),
              child: const Icon(Icons.view_kanban),
            ),
            label: '현황판',
          ),
          NavigationDestination(
            icon: Badge(
              isLabelVisible: c.onlineBots.isNotEmpty,
              backgroundColor: AppColors.emerald,
              label: Text('${c.onlineBots.length}'),
              child: const Icon(Icons.smart_toy_outlined),
            ),
            selectedIcon: const Icon(Icons.smart_toy),
            label: '봇',
          ),
          const NavigationDestination(
            icon: Icon(Icons.hub_outlined),
            selectedIcon: Icon(Icons.hub),
            label: '허브',
          ),
        ],
      ),
    );
  }
}

/// Compact, dismissible strip shown right under the AppBar when the hub says
/// an app and/or server update is available. Its only job is to tell the user
/// *what* is out of date and get them to the 허브 tab, where the full
/// version-sync card (download / server update / copy command) lives.
class _UpdateBanner extends StatelessWidget {
  const _UpdateBanner({
    required this.info,
    required this.appVersion,
    required this.onOpenHubTab,
    required this.onDismiss,
  });

  final VersionInfo info;
  final String appVersion;
  final VoidCallback onOpenHubTab;
  final VoidCallback onDismiss;

  /// Builds the `앱 vX → vY / 서버 vZ → vW` detail. Target app version is the
  /// latest GitHub release (falls back to the hub's expected `app_version`);
  /// target server version is the hub's `app_version`, i.e. the version the
  /// repo/package is actually at.
  String get _detail {
    final parts = <String>[];
    if (info.appUpdateAvailable) {
      final target = info.latestRelease?.label ?? '';
      final to = target.isNotEmpty ? target : info.appVersion;
      parts.add('앱 v$appVersion${to.isNotEmpty ? ' → v$to' : ''}');
    }
    if (info.serverUpdateAvailable || info.versionMismatch) {
      final from = info.serverVersion.isNotEmpty ? info.serverVersion : '?';
      parts.add(
        '서버 v$from${info.appVersion.isNotEmpty ? ' → v${info.appVersion}' : ''}',
      );
    }
    if (parts.isEmpty) return '새 업데이트 있음';
    return '새 업데이트 있음 · ${parts.join(' / ')}';
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: AppColors.amber.withValues(alpha: 0.14),
      padding: const EdgeInsets.fromLTRB(14, 6, 4, 6),
      child: Row(
        children: [
          const Icon(Icons.system_update_alt, size: 18, color: AppColors.amber),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _detail,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          TextButton(onPressed: onOpenHubTab, child: const Text('허브 탭')),
          IconButton(
            tooltip: '닫기',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close, size: 18),
            onPressed: onDismiss,
          ),
        ],
      ),
    );
  }
}
