import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../services/hub_api_client.dart';
import '../services/notification_service.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/hub_auth_sheet.dart';
import '../widgets/post_auth_connect_dialog.dart';
import 'board_tab.dart';
import 'chat_room_screen.dart';
import 'chats_tab.dart';
import 'hubs_tab.dart';
import 'peers_tab.dart';

class HomeShell extends StatefulWidget {
  const HomeShell({
    super.key,
    required this.controller,
    this.launcher,
    this.isPlayStoreBuild,
  });

  final HubController controller;
  final UrlLauncher? launcher;
  final bool? isPlayStoreBuild;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _tabIndex = 0;
  StreamSubscription<String>? _localNotifSub;
  StreamSubscription<String>? _bgNotifSub;

  @override
  void initState() {
    super.initState();
    _localNotifSub = NotificationService.instance.onNotificationTap.listen(
      _handleNotificationPayload,
    );
    _bgNotifSub = widget.controller.onBackgroundNotificationTap.listen(
      _handleNotificationPayload,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_consumePendingNotificationLaunches());
    });
  }

  @override
  void dispose() {
    _localNotifSub?.cancel();
    _bgNotifSub?.cancel();
    super.dispose();
  }

  Future<void> _consumePendingNotificationLaunches() async {
    final localPayload = NotificationService.instance.consumePendingPayload();
    if (localPayload != null && localPayload.isNotEmpty) {
      _handleNotificationPayload(localPayload);
      return;
    }
    final bgPayload =
        await widget.controller.consumePendingBackgroundNotificationPayload();
    if (mounted && bgPayload != null && bgPayload.isNotEmpty) {
      _handleNotificationPayload(bgPayload);
    }
  }

  void _handleNotificationPayload(String rawPayload) {
    if (!mounted) return;
    final payload = rawPayload.trim();
    if (payload.isEmpty) return;

    if (payload == '/board') {
      Navigator.of(context).popUntil((route) => route.isFirst);
      setState(() => _tabIndex = 1);
      return;
    }

    if (widget.controller.currentlyOpenRoomId == payload) {
      return;
    }

    setState(() => _tabIndex = 0);
    final nav = Navigator.of(context);
    nav.popUntil((route) => route.isFirst);
    nav.push(
      MaterialPageRoute<void>(
        builder: (_) => ChatRoomScreen(
          controller: widget.controller,
          roomId: payload,
        ),
      ),
    );
  }

  Future<bool> _launchExternal(Uri uri) {
    final custom = widget.launcher;
    if (custom != null) return custom(uri);
    return launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  String? _upgradeSameHostHttpsUrl(String currentUrl, String finalOrigin) {
    if (finalOrigin.isEmpty) return null;
    final cur = Uri.tryParse(currentUrl);
    final fin = Uri.tryParse(finalOrigin);
    if (cur == null || fin == null) return null;
    if (cur.scheme == 'http' &&
        fin.scheme == 'https' &&
        cur.host.toLowerCase() == fin.host.toLowerCase()) {
      return cur.replace(scheme: 'https', port: fin.hasPort ? fin.port : null).toString();
    }
    return null;
  }

  Future<void> _handleServiceAuthAction(
    HubProfile hub,
    AuthGateType gate,
  ) async {
    final canWebLogin =
        (gate == AuthGateType.cloudflareAccess ||
            gate == AuthGateType.customProxy) &&
        widget.controller.supportsInteractiveWebLogin;
    if (canWebLogin) {
      final session = await widget.controller.runInteractiveWebLoginSession(
        hub.url,
      );
      if (!mounted) return;
      if (session != null && session.cookie.isNotEmpty) {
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
        final upgradedUrl = _upgradeSameHostHttpsUrl(
          hub.url,
          session.finalOrigin,
        );
        final effectiveUrl = upgradedUrl ?? hub.url;
        ConnectionTestResult? lastTestResult;
        final reconnected = await showPostAuthConnectDialog(
          context: context,
          controller: widget.controller,
          hubUrl: effectiveUrl,
          isReconnect: true,
          runConnectionTest: () => widget.controller.testHubConnection(
            effectiveUrl,
            hub.token,
            cfAccessClientId: '',
            cfAccessClientSecret: '',
            extraHeaders: cleanedHeaders,
          ),
          onTestComplete: (res) => lastTestResult = res,
          onConfirmConnect: () async {
            // Clear any stale Service Token headers so Cloudflare Strict Service
            // Token Auth never overrides/ignores the fresh CF_Authorization cookie.
            await widget.controller.updateHubAuth(
              hub.id,
              url: upgradedUrl,
              cfAccessClientId: '',
              cfAccessClientSecret: '',
              extraHeaders: cleanedHeaders,
            );
          },
        );
        if (!mounted) return;
        if (reconnected != true &&
            lastTestResult != null &&
            !lastTestResult!.ok) {
          setState(() => _tabIndex = 3);
        }
        return;
      }
    }
    if (!mounted) return;
    await _openServiceAuthDialog(hub, gate);
  }

  Future<void> _openServiceAuthDialog(HubProfile hub, AuthGateType gate) async {
    final cfIdCtrl = TextEditingController(text: hub.cfAccessClientId);
    final cfSecretCtrl = TextEditingController(text: hub.cfAccessClientSecret);
    final userCtrl = TextEditingController();
    final passCtrl = TextEditingController();
    final firstExtra = hub.extraHeaders.entries.isNotEmpty
        ? hub.extraHeaders.entries.first
        : null;
    final hdrNameCtrl = TextEditingController(text: firstExtra?.key ?? '');
    final hdrValCtrl = TextEditingController(text: firstExtra?.value ?? '');

    final s = AppStrings.of(context, widget.controller);
    final title = switch (gate) {
      AuthGateType.cloudflareAccess =>
        s.t('🔐 Cloudflare Access 인증', '🔐 Cloudflare Access Auth'),
      AuthGateType.basicAuth =>
        s.t('🔐 HTTP Basic 프록시 인증', '🔐 HTTP Basic Proxy Auth'),
      AuthGateType.customProxy =>
        s.t('🔐 외부 프록시 인증 헤더', '🔐 Custom Proxy Auth Header'),
      AuthGateType.none => s.t('🔐 서비스 인증', '🔐 Service Auth'),
    };
    final desc = switch (gate) {
      AuthGateType.cloudflareAccess => s.t(
        'Cloudflare Zero Trust → Access → Service Auth → Service Tokens에서 발급한 값을 입력하면 즉시 재연결합니다.',
        'Enter the Service Token issued in Cloudflare Zero Trust → Access → Service Auth to reconnect immediately.',
      ),
      AuthGateType.basicAuth => s.t(
        '프록시 서버의 아이디와 비밀번호를 입력하면 즉시 재연결합니다.',
        'Enter your proxy username and password to reconnect immediately.',
      ),
      AuthGateType.customProxy => s.t(
        '서버 앞단 인증을 통과할 HTTP 헤더 이름과 값을 입력해 주세요.',
        'Enter the HTTP header name and value required by your proxy.',
      ),
      AuthGateType.none => '',
    };

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title, style: const TextStyle(fontSize: 16)),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(desc, style: const TextStyle(fontSize: 12.5)),
              const SizedBox(height: 12),
              if (gate == AuthGateType.cloudflareAccess) ...[
                TextField(
                  controller: cfIdCtrl,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: 'CF-Access-Client-Id',
                    hintText: 'xxxxxxxx.access',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: cfSecretCtrl,
                  obscureText: true,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: 'CF-Access-Client-Secret',
                  ),
                ),
              ] else if (gate == AuthGateType.basicAuth) ...[
                TextField(
                  controller: userCtrl,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: s.t('프록시 아이디', 'Proxy Username'),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: passCtrl,
                  obscureText: true,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: s.t('프록시 비밀번호', 'Proxy Password'),
                  ),
                ),
              ] else ...[
                TextField(
                  controller: hdrNameCtrl,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: s.t('인증 헤더 이름', 'Auth Header Name'),
                    hintText: s.t('예: X-Auth-Token', 'e.g. X-Auth-Token'),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: hdrValCtrl,
                  obscureText: true,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: s.t('인증 헤더 값', 'Auth Header Value'),
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.t('취소', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.t('저장 후 재연결', 'Save & Reconnect')),
          ),
        ],
      ),
    );

    if (saved == true && mounted) {
      if (gate == AuthGateType.cloudflareAccess) {
        await widget.controller.updateHubAuth(
          hub.id,
          cfAccessClientId: cfIdCtrl.text,
          cfAccessClientSecret: cfSecretCtrl.text,
        );
      } else if (gate == AuthGateType.basicAuth &&
          userCtrl.text.trim().isNotEmpty) {
        final creds = base64Encode(
          utf8.encode('${userCtrl.text.trim()}:${passCtrl.text}'),
        );
        final key = hub.token.trim().isEmpty
            ? 'Authorization'
            : 'Proxy-Authorization';
        await widget.controller.updateHubAuth(
          hub.id,
          extraHeaders: {...hub.extraHeaders, key: 'Basic $creds'},
        );
      } else if (hdrNameCtrl.text.trim().isNotEmpty &&
          hdrValCtrl.text.trim().isNotEmpty) {
        await widget.controller.updateHubAuth(
          hub.id,
          extraHeaders: {
            ...hub.extraHeaders,
            hdrNameCtrl.text.trim(): hdrValCtrl.text.trim(),
          },
        );
      }
    }
    cfIdCtrl.dispose();
    cfSecretCtrl.dispose();
    userCtrl.dispose();
    passCtrl.dispose();
    hdrNameCtrl.dispose();
    hdrValCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = AppStrings.of(context, c);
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
      HubConnectionState.connecting => s.t('연결 중', 'Connecting'),
      HubConnectionState.reconnecting => s.t(
        '재연결 (${c.reconnectAttempt}/${c.maxReconnectAttempts})',
        'Retry (${c.reconnectAttempt}/${c.maxReconnectAttempts})',
      ),
      HubConnectionState.error => s.t('연결 실패', 'Failed'),
      HubConnectionState.disconnected => s.t('연결 끊김', 'Offline'),
    };
    final isConnectingOrReconnecting =
        c.connectionState == HubConnectionState.connecting ||
        c.connectionState == HubConnectionState.reconnecting;
    final reconnectProgress =
        c.connectionState == HubConnectionState.reconnecting &&
            c.maxReconnectAttempts > 0
        ? (c.reconnectAttempt / c.maxReconnectAttempts).clamp(0.0, 1.0)
        : null;

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isPlayStore = widget.isPlayStoreBuild ?? c.isPlayStoreBuild;
    final showDirectUpdateBanner =
        !isPlayStore && c.hasUpdateAlert && c.versionInfo != null;
    final showPlayUpdateBanner =
        isPlayStore && c.hasPlayStoreUpdate && !c.updateBannerDismissed;
    final showAnyUpdateBanner = showDirectUpdateBanner || showPlayUpdateBanner;
    return Scaffold(
      appBar: AppBar(
        backgroundColor: isDark ? AppColors.darkChrome : AppColors.lightCard,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(0.6),
          child: Container(
            height: 0.6,
            color: isDark
                ? Colors.white.withValues(alpha: 0.08)
                : const Color(0xFFE5ECF2),
          ),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: AppColors.teal,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: AppColors.teal.withValues(alpha: 0.45),
                        blurRadius: 6,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    hub?.name ?? 'peers-bridge',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.3,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: c.connectionState == HubConnectionState.live && isDark
                        ? AppColors.livePillBg
                        : stateColor.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: stateColor.withValues(alpha: 0.48),
                    ),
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
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.2,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color:
                              c.connectionState == HubConnectionState.live &&
                                  isDark
                              ? AppColors.livePillText
                              : stateColor,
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
              tooltip: s.t('다시 연결', 'Reconnect'),
              icon: const Icon(Icons.refresh),
              onPressed: c.connectActiveHub,
            ),
        ],
      ),
      body: Column(
        children: [
          if (c.isDemoMode)
            Container(
              key: const Key('home-demo-banner'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              color: AppColors.teal.withValues(alpha: isDark ? 0.16 : 0.12),
              child: Row(
                children: [
                  const Icon(
                    Icons.science_outlined,
                    size: 16,
                    color: AppColors.teal,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.t(
                        '데모 모드 · 샘플 데이터로 체험 중',
                        'Demo Mode · Exploring sample data',
                      ),
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton(
                    key: const Key('home-demo-exit-btn'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: () => c.exitDemoMode(),
                    child: Text(s.t('허브 연결', 'Connect Hub')),
                  ),
                ],
              ),
            ),
          if (isConnectingOrReconnecting)
            _ConnectionProgressStrip(
              s: s,
              reconnecting: c.connectionState == HubConnectionState.reconnecting,
              attempt: c.reconnectAttempt,
              maxAttempts: c.maxReconnectAttempts,
              progress: reconnectProgress,
              onRetryNow: c.connectActiveHub,
            ),
          if (showPlayUpdateBanner)
            _PlayStoreUpdateBanner(
              s: s,
              downloaded: c.playStoreUpdateDownloaded,
              onUpdateNow: () async {
                final res = await c.startPlayStoreUpdate();
                if (!context.mounted) return;
                if (res.fallbackToStore) {
                  await _launchExternal(Uri.parse(kPlayStoreUrl));
                }
              },
              onDismiss: c.dismissUpdateBanner,
            ),
          if (showDirectUpdateBanner)
            _UpdateBanner(
              s: s,
              info: c.versionInfo!,
              appVersion: c.appVersion,
              updating: c.appUpdating,
              updateProgress: c.appUpdateProgress,
              updateStatus: c.appUpdateStatus,
              onInstallNow: (c.versionInfo?.appUpdateAvailable ?? false) &&
                      (c.versionInfo?.latestRelease?.downloadUrl?.isNotEmpty ??
                          false)
                  ? () async {
                      if (c.supportsInAppApkUpdate &&
                          (c.versionInfo?.latestRelease?.apkUrl?.isNotEmpty ??
                              false)) {
                        final res = await c.downloadAndInstallAppUpdate();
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
                      final url =
                          c.versionInfo?.latestRelease?.downloadUrl ?? '';
                      if (url.isNotEmpty) {
                        await _launchExternal(Uri.parse(url));
                      }
                    }
                  : null,
              onOpenHubTab: () => setState(() => _tabIndex = 3),
              onDismiss: c.dismissUpdateBanner,
            ),
          if (!showAnyUpdateBanner &&
              !c.isDemoMode &&
              c.connectionState == HubConnectionState.live &&
              c.shouldShowGithubStarPrompt)
            _GithubStarBanner(
              s: s,
              onStar: () async {
                await _launchExternal(Uri.parse(HubController.kGithubRepoUrl));
                await c.markGithubStarred();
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
              onAlreadyStarred: () => c.markGithubStarred(),
              onDismiss: () => c.dismissGithubStarPrompt(),
            ),
          if ((c.lastError != null &&
                  c.connectionState == HubConnectionState.error) ||
              (c.needsReauth && !c.isDemoMode))
            _ConnectionErrorBanner(
              s: s,
              message: c.lastError ??
                  s.t(
                    '허브 인증이 만료되었습니다. 다시 로그인해 주세요.',
                    'Hub authentication expired. Please sign in again.',
                  ),
              authGate: c.lastAuthGate,
              onConfigureAuth: c.activeHub != null && !c.isDemoMode
                  ? () {
                      if (c.lastAuthGate != AuthGateType.none) {
                        _handleServiceAuthAction(c.activeHub!, c.lastAuthGate);
                      } else {
                        showHubAuthSheet(context, c, c.activeHub!);
                      }
                    }
                  : null,
              onRetry: c.connectActiveHub,
              onOpenHubSettings: () => setState(() => _tabIndex = 3),
            ),
          if (c.notificationsEnabled &&
              c.permissionStatus != null &&
              !c.permissionStatus!.notificationsGranted)
            Container(
              key: const ValueKey('notif-permission-banner'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              color: AppColors.amber.withValues(alpha: isDark ? 0.14 : 0.12),
              child: Row(
                children: [
                  const Icon(
                    Icons.notifications_off_outlined,
                    size: 16,
                    color: AppColors.amber,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.t(
                        '기기 알림 권한이 꺼져 있어 푸시가 오지 않습니다.',
                        'Notifications are blocked — allow permission for push alerts.',
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: isDark
                            ? const Color(0xFFFDE68A)
                            : const Color(0xFF92400E),
                      ),
                    ),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 28),
                    ),
                    onPressed: () async {
                      final ok = await c.setNotificationsEnabled(true);
                      if (!ok) {
                        await c.openNotificationSettings();
                      } else {
                        await c.refreshPermissionStatus();
                      }
                    },
                    child: Text(
                      s.t('허용', 'Allow'),
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (c.connectionState == HubConnectionState.live && c.mePeer == null)
            MaterialBanner(
              content: Text(
                s.t(
                  '사람 운영자 피어가 아직 없습니다. 등록하면 1:1 및 그룹방 답장이 더 깔끔하게 연결됩니다.',
                  'No human operator peer yet. Register yourself for cleaner 1:1 and group replies.',
                ),
                style: const TextStyle(fontSize: 12.5),
              ),
              leading: const Icon(Icons.person_add_alt, color: AppColors.teal),
              actions: [
                TextButton(
                  onPressed: () => c.ensureHumanOperatorExists(),
                  child: Text(s.t('★ 나 등록', '★ Register Me')),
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
                HubsTab(
                  controller: c,
                  launcher: widget.launcher,
                  isPlayStoreBuild: isPlayStore,
                ),
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar: Container(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(
              width: 0.6,
              color: isDark
                  ? Colors.white.withValues(alpha: 0.08)
                  : const Color(0xFFE5ECF2),
            ),
          ),
        ),
        child: NavigationBar(
          selectedIndex: _tabIndex,
          onDestinationSelected: (i) => setState(() => _tabIndex = i),
          destinations: [
            NavigationDestination(
              icon: Badge(
                isLabelVisible: c.totalUnreadCount > 0,
                backgroundColor: AppColors.rose,
                label: Text('${c.totalUnreadCount}'),
                child: const Icon(Icons.chat_bubble_outline_rounded),
              ),
              selectedIcon: Badge(
                isLabelVisible: c.totalUnreadCount > 0,
                backgroundColor: AppColors.rose,
                label: Text('${c.totalUnreadCount}'),
                child: const Icon(Icons.chat_bubble_rounded),
              ),
              label: s.t('대화방', 'Chats'),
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
              label: s.t('현황판', 'Board'),
            ),
            NavigationDestination(
              icon: Badge(
                isLabelVisible: c.onlineBots.isNotEmpty,
                backgroundColor: AppColors.emerald,
                label: Text('${c.onlineBots.length}'),
                child: const Icon(Icons.smart_toy_outlined),
              ),
              selectedIcon: const Icon(Icons.smart_toy),
              label: s.t('봇', 'Bots'),
            ),
            NavigationDestination(
              icon: const Icon(Icons.hub_outlined),
              selectedIcon: const Icon(Icons.hub),
              label: s.t('허브', 'Hubs'),
            ),
          ],
        ),
      ),
    );
  }
}

class _PlayStoreUpdateBanner extends StatelessWidget {
  const _PlayStoreUpdateBanner({
    required this.s,
    required this.downloaded,
    required this.onUpdateNow,
    required this.onDismiss,
  });

  final AppStrings s;
  final bool downloaded;
  final VoidCallback onUpdateNow;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('home-play-update-banner'),
      width: double.infinity,
      color: AppColors.emerald.withValues(alpha: 0.14),
      padding: const EdgeInsets.fromLTRB(14, 6, 4, 6),
      child: Row(
        children: [
          const Icon(Icons.shop_rounded, size: 18, color: AppColors.emerald),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              downloaded
                  ? s.t(
                      'Google Play 업데이트 다운로드 완료 · 재시작하여 설치하세요',
                      'Google Play update ready · Restart to install',
                    )
                  : s.t(
                      'Google Play에 새 앱 버전이 있습니다',
                      'A new app update is available on Google Play',
                    ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          TextButton(
            key: const ValueKey('home-play-update-action'),
            onPressed: onUpdateNow,
            child: Text(
              downloaded
                  ? s.t('재시작', 'Restart')
                  : s.t('Google Play 업데이트', 'Update'),
            ),
          ),
          IconButton(
            tooltip: s.t('닫기', 'Dismiss'),
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close, size: 18),
            onPressed: onDismiss,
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
    required this.s,
    required this.info,
    required this.appVersion,
    required this.onOpenHubTab,
    required this.onDismiss,
    this.updating = false,
    this.updateProgress,
    this.updateStatus,
    this.onInstallNow,
  });

  final AppStrings s;
  final VersionInfo info;
  final String appVersion;
  final VoidCallback onOpenHubTab;
  final VoidCallback onDismiss;
  final bool updating;
  final double? updateProgress;
  final String? updateStatus;
  final VoidCallback? onInstallNow;

  /// Builds the `앱 vX → vY / 서버 vZ → vW` detail. Target app version is the
  /// latest GitHub release (falls back to the hub's expected `app_version`);
  /// target server version is the hub's `app_version`, i.e. the version the
  /// repo/package is actually at.
  String get _detail {
    if (updating && updateStatus != null) return updateStatus!;
    final parts = <String>[];
    if (info.appUpdateAvailable) {
      final target = info.latestRelease?.label ?? '';
      final to = target.isNotEmpty ? target : info.appVersion;
      parts.add(
        s.t(
          '앱 v$appVersion${to.isNotEmpty ? ' → v$to' : ''}',
          'App v$appVersion${to.isNotEmpty ? ' → v$to' : ''}',
        ),
      );
    }
    if (info.serverUpdateAvailable) {
      final from = info.serverVersion.isNotEmpty ? info.serverVersion : '?';
      final target = info.latestRelease?.label ?? '';
      parts.add(
        s.t(
          '서버 v$from${target.isNotEmpty ? ' → v$target' : ''}',
          'Server v$from${target.isNotEmpty ? ' → v$target' : ''}',
        ),
      );
    }
    if (parts.isEmpty) return s.t('새 업데이트 있음', 'Update available');
    return s.t(
      '새 업데이트 있음 · ${parts.join(' / ')}',
      'Update available · ${parts.join(' / ')}',
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: double.infinity,
          color: AppColors.amber.withValues(alpha: 0.14),
          padding: const EdgeInsets.fromLTRB(14, 6, 4, 6),
          child: Row(
            children: [
              const Icon(
                Icons.system_update_alt,
                size: 18,
                color: AppColors.amber,
              ),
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
              if (onInstallNow != null)
                TextButton(
                  onPressed: updating ? null : onInstallNow,
                  child: Text(
                    updating
                        ? s.t('다운로드 중', 'Downloading')
                        : s.t('지금 업데이트', 'Update now'),
                  ),
                ),
              TextButton(
                onPressed: onOpenHubTab,
                child: Text(s.t('허브 탭', 'Hubs')),
              ),
              IconButton(
                tooltip: s.t('닫기', 'Dismiss'),
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 18),
                onPressed: onDismiss,
              ),
            ],
          ),
        ),
        if (updating)
          LinearProgressIndicator(
            minHeight: 3,
            value: updateProgress,
            color: AppColors.amber,
          ),
      ],
    );
  }
}

class _GithubStarBanner extends StatelessWidget {
  const _GithubStarBanner({
    required this.s,
    required this.onStar,
    required this.onAlreadyStarred,
    required this.onDismiss,
  });

  final AppStrings s;
  final VoidCallback onStar;
  final VoidCallback onAlreadyStarred;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('github-star-banner'),
      width: double.infinity,
      color: AppColors.amber.withValues(alpha: 0.11),
      padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
      child: Row(
        children: [
          const Icon(Icons.star_rounded, size: 18, color: AppColors.amber),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              s.t(
                'peers-bridge가 도움이 되셨나요? GitHub Star로 응원해 주세요!',
                'Finding peers-bridge helpful? Support us with a GitHub Star!',
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(width: 6),
          FilledButton.tonal(
            key: const ValueKey('github-star-go-btn'),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            onPressed: onStar,
            child: const Text('⭐ Star', style: TextStyle(fontSize: 11.5)),
          ),
          TextButton(
            key: const ValueKey('github-star-already-btn'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
            ),
            onPressed: onAlreadyStarred,
            child: Text(
              s.t('이미 했어요', 'Already did'),
              style: const TextStyle(fontSize: 11),
            ),
          ),
          IconButton(
            key: const ValueKey('github-star-dismiss-btn'),
            tooltip: s.t('나중에 보기', 'Remind later'),
            iconSize: 17,
            visualDensity: VisualDensity.compact,
            onPressed: onDismiss,
            icon: const Icon(Icons.close),
          ),
        ],
      ),
    );
  }
}

class _ConnectionProgressStrip extends StatelessWidget {
  const _ConnectionProgressStrip({
    required this.s,
    required this.reconnecting,
    required this.attempt,
    required this.maxAttempts,
    required this.progress,
    required this.onRetryNow,
  });

  final AppStrings s;
  final bool reconnecting;
  final int attempt;
  final int maxAttempts;
  final double? progress;
  final VoidCallback onRetryNow;

  @override
  Widget build(BuildContext context) {
    final label = reconnecting
        ? s.t(
            '허브에 다시 연결 중… ($attempt/$maxAttempts)',
            'Reconnecting to hub… ($attempt/$maxAttempts)',
          )
        : s.t('허브에 연결하는 중…', 'Connecting to hub…');
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        LinearProgressIndicator(
          minHeight: 3,
          value: progress,
          color: AppColors.amber,
          backgroundColor: AppColors.amber.withValues(alpha: 0.18),
        ),
        Container(
          width: double.infinity,
          color: AppColors.amber.withValues(alpha: 0.10),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          child: Row(
            children: [
              const Icon(Icons.sync, size: 15, color: AppColors.amber),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: AppColors.amber,
                  ),
                ),
              ),
              if (reconnecting)
                TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: onRetryNow,
                  child: Text(
                    s.t('지금 재시도', 'Retry now'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ConnectionErrorBanner extends StatelessWidget {
  const _ConnectionErrorBanner({
    required this.s,
    required this.message,
    required this.onRetry,
    required this.onOpenHubSettings,
    this.authGate = AuthGateType.none,
    this.onConfigureAuth,
  });

  final AppStrings s;
  final String message;
  final VoidCallback onRetry;
  final VoidCallback onOpenHubSettings;
  final AuthGateType authGate;
  final VoidCallback? onConfigureAuth;

  String get _authButtonLabel => switch (authGate) {
    AuthGateType.cloudflareAccess =>
      s.t('🔐 Cloudflare 로그인', '🔐 Cloudflare Login'),
    AuthGateType.basicAuth => s.t('🔐 프록시 로그인', '🔐 Proxy Login'),
    AuthGateType.customProxy => s.t('🔐 서비스 로그인', '🔐 Service Login'),
    AuthGateType.none => '',
  };

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: AppColors.rose.withValues(alpha: 0.13),
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.error_outline,
                  size: 18,
                  color: AppColors.rose,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t('허브 연결 실패', 'Hub connection failed'),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: AppColors.rose,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      message,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 6,
            runSpacing: 4,
            children: [
              if (onConfigureAuth != null && authGate != AuthGateType.none)
                FilledButton(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: onConfigureAuth,
                  child: Text(_authButtonLabel),
                ),
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: onOpenHubSettings,
                child: Text(s.t('허브 설정', 'Hub Settings')),
              ),
              FilledButton.tonal(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: onRetry,
                child: Text(s.t('다시 연결', 'Reconnect')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
