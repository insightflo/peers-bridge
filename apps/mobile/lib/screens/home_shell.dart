import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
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

const String kCommandRecentPrefKey = 'peers_bridge.cmdRecent';
const double kTabletRailBreakpoint = 840.0;

class HomeShell extends StatefulWidget {
  const HomeShell({
    super.key,
    required this.controller,
    this.launcher,
    this.isPlayStoreBuild,
    this.initialTabIndex,
  });

  final HubController controller;
  final UrlLauncher? launcher;
  final bool? isPlayStoreBuild;
  final int? initialTabIndex;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _tabIndex = 0;
  bool _hasExplicitTabOverride = false;
  bool _appliedPersistedDefaultTab = false;
  StreamSubscription<String>? _localNotifSub;
  StreamSubscription<String>? _bgNotifSub;

  @override
  void initState() {
    super.initState();
    if (widget.initialTabIndex != null) {
      _tabIndex = widget.initialTabIndex!.clamp(0, 3);
      _hasExplicitTabOverride = true;
      _appliedPersistedDefaultTab = true;
    } else if (widget.controller.initialized) {
      _tabIndex = widget.controller.defaultTabIndex.clamp(0, 3);
      _appliedPersistedDefaultTab = true;
    } else {
      _tabIndex = widget.controller.defaultTabIndex.clamp(0, 3);
      widget.controller.addListener(_onControllerUpdatedForDefaultTab);
    }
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

  void _onControllerUpdatedForDefaultTab() {
    if (_appliedPersistedDefaultTab || _hasExplicitTabOverride) {
      widget.controller.removeListener(_onControllerUpdatedForDefaultTab);
      return;
    }
    if (!widget.controller.initialized) return;
    _appliedPersistedDefaultTab = true;
    widget.controller.removeListener(_onControllerUpdatedForDefaultTab);
    final nextTab = widget.controller.defaultTabIndex.clamp(0, 3);
    if (mounted && nextTab != _tabIndex) {
      setState(() => _tabIndex = nextTab);
    }
  }

  @override
  void didUpdateWidget(covariant HomeShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerUpdatedForDefaultTab);
      if (!_appliedPersistedDefaultTab && !_hasExplicitTabOverride) {
        if (widget.controller.initialized) {
          _appliedPersistedDefaultTab = true;
          final nextTab = widget.controller.defaultTabIndex.clamp(0, 3);
          if (nextTab != _tabIndex) {
            _tabIndex = nextTab;
          }
        } else {
          widget.controller.addListener(_onControllerUpdatedForDefaultTab);
        }
      }
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerUpdatedForDefaultTab);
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
      _hasExplicitTabOverride = true;
      Navigator.of(context).popUntil((route) => route.isFirst);
      setState(() => _tabIndex = 1);
      return;
    }

    if (widget.controller.currentlyOpenRoomId == payload) {
      return;
    }

    _hasExplicitTabOverride = true;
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

  /// Centralized cross-feature deep-link handler (#102): every modal sheet pops
  /// first and returns a [_HomeSheetAction] so HomeShell always executes
  /// navigation, tab switching, hub switching, and [setPendingJumpMessage]
  /// cleanly after the modal route is dismissed.
  Future<void> _executeSheetAction(_HomeSheetAction action) async {
    if (!mounted) return;
    switch (action) {
      case _OpenRoomSheetAction(:final roomId, :final jumpMessageId):
        if (jumpMessageId != null && jumpMessageId > 0) {
          widget.controller.setPendingJumpMessage(roomId, jumpMessageId);
        }
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ChatRoomScreen(
              controller: widget.controller,
              roomId: roomId,
            ),
          ),
        );
      case _OpenTabSheetAction(:final tabIndex):
        _hasExplicitTabOverride = true;
        setState(() => _tabIndex = tabIndex.clamp(0, 3));
      case _SwitchHubSheetAction(:final hubId):
        await widget.controller.selectHub(hubId);
      case _ToggleThemeSheetAction():
        final nextMode = widget.controller.themeMode == ThemeMode.dark
            ? ThemeMode.light
            : ThemeMode.dark;
        await widget.controller.setThemeMode(nextMode);
      case _OpenQuickTaskSheetAction():
        await _openQuickCreateTaskDialog();
      case _OpenNestedSheetAction(:final target):
        switch (target) {
          case 'search':
            await _openGlobalSearchSheet();
          case 'activity':
            await _openActivityCenterSheet();
          case 'brief':
            await _openTodayBriefSheet();
          case 'hub_switcher':
            await _openHubSwitcherSheet();
        }
    }
  }

  Future<void> _openGlobalSearchSheet() async {
    final action = await showModalBottomSheet<_HomeSheetAction>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _GlobalSearchSheet(controller: widget.controller),
    );
    if (!mounted || action == null) return;
    await _executeSheetAction(action);
  }

  Future<void> _openActivityCenterSheet() async {
    final action = await showModalBottomSheet<_HomeSheetAction>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ActivityCenterSheet(controller: widget.controller),
    );
    if (!mounted || action == null) return;
    await _executeSheetAction(action);
  }

  Future<void> _openHubSwitcherSheet() async {
    final action = await showModalBottomSheet<_HomeSheetAction>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _HubSwitcherSheet(controller: widget.controller),
    );
    if (!mounted || action == null) return;
    await _executeSheetAction(action);
  }

  Future<void> _openTodayBriefSheet() async {
    final action = await showModalBottomSheet<_HomeSheetAction>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _TodayBriefSheet(controller: widget.controller),
    );
    if (!mounted || action == null) return;
    await _executeSheetAction(action);
  }

  Future<void> _openCommandPaletteSheet() async {
    final action = await showModalBottomSheet<_HomeSheetAction>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _CommandPaletteSheet(controller: widget.controller),
    );
    if (!mounted || action == null) return;
    await _executeSheetAction(action);
  }

  Future<void> _openQuickCreateTaskDialog() async {
    final created = await showDialog<bool>(
      context: context,
      builder: (_) => _QuickCreateTaskDialog(controller: widget.controller),
    );
    if (created == true && mounted) {
      _hasExplicitTabOverride = true;
      setState(() => _tabIndex = 1);
      final s = AppStrings.of(context, widget.controller);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(s.t('새 업무를 등록했습니다.', 'Created new task.'))),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = AppStrings.of(context, c);
    final hub = c.activeHub;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final amberFg = AppColors.amberTextFor(Theme.of(context).brightness);
    final stateColor = switch (c.connectionState) {
      HubConnectionState.live =>
        isDark ? AppColors.emerald : AppColors.emeraldLightText,
      HubConnectionState.connecting ||
      HubConnectionState.reconnecting =>
        amberFg,
      HubConnectionState.error =>
        isDark ? AppColors.rose : AppColors.roseLightText,
      HubConnectionState.disconnected =>
        isDark ? AppColors.darkMuted : AppColors.slateLightText,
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
    final showConnectionStrip =
        c.connectionState == HubConnectionState.connecting ||
        c.connectionState == HubConnectionState.reconnecting ||
        c.connectionState == HubConnectionState.disconnected;
    final reconnectProgress =
        c.connectionState == HubConnectionState.reconnecting &&
            c.maxReconnectAttempts > 0
        ? (c.reconnectAttempt / c.maxReconnectAttempts).clamp(0.0, 1.0)
        : null;

    final isPlayStore = widget.isPlayStoreBuild ?? c.isPlayStoreBuild;
    final showDirectUpdateBanner =
        !isPlayStore && c.hasUpdateAlert && c.versionInfo != null;
    final showPlayUpdateBanner =
        isPlayStore && c.hasPlayStoreUpdate && !c.updateBannerDismissed;
    final showAnyUpdateBanner = showDirectUpdateBanner || showPlayUpdateBanner;

    final bodyContent = Column(
      children: [
        if (c.isDemoMode)
          Container(
            key: const Key('home-demo-banner'),
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            color: AppColors.teal.withValues(alpha: isDark ? 0.16 : 0.12),
            child: Row(
              children: [
                Icon(
                  Icons.science_outlined,
                  size: 16,
                  color: isDark ? AppColors.teal : AppColors.lightTeal,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    s.t(
                      '데모 모드 · 샘플 데이터로 체험 중',
                      'Demo Mode · Exploring sample data',
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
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
        if (showConnectionStrip)
          _ConnectionProgressStrip(
            s: s,
            connectionState: c.connectionState,
            attempt: c.reconnectAttempt,
            maxAttempts: c.maxReconnectAttempts,
            progress: reconnectProgress,
            onRetryNow: c.reconnect,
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
                Icon(
                  Icons.notifications_off_outlined,
                  size: 16,
                  color: amberFg,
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
        if (c.connectionState == HubConnectionState.live &&
            c.botPeers.isEmpty &&
            !c.isDemoMode)
          Container(
            key: const ValueKey('home-empty-bot-prompt'),
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            color: (isDark ? AppColors.teal : AppColors.chatUnreadLight)
                .withValues(alpha: isDark ? 0.14 : 0.08),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.rocket_launch_outlined,
                      size: 16,
                      color: isDark ? AppColors.teal : AppColors.chatUnreadLight,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        s.t(
                          '아직 연결된 AI 봇이 없습니다. 시작 가이드로 첫 봇을 추가해 보세요.',
                          'No AI bots connected yet. Open Get Started to add your first bot.',
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                Semantics(
                  button: true,
                  label: s.t('시작 가이드 열기', 'Open Get Started'),
                  child: Tooltip(
                    message: s.t('시작 가이드', 'Get Started'),
                    child: FilledButton.tonalIcon(
                      key: const ValueKey('home-empty-bot-get-started-btn'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: () => showGetStartedOnboardingSheet(
                        context,
                        c,
                        onOpenTab: (i) {
                          _hasExplicitTabOverride = true;
                          setState(() => _tabIndex = i.clamp(0, 3));
                        },
                      ),
                      icon: const Icon(Icons.rocket_launch_rounded, size: 16),
                      label: Text(s.t('시작 가이드', 'Get Started')),
                    ),
                  ),
                ),
              ],
            ),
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
                onOpenTab: (i) {
                  _hasExplicitTabOverride = true;
                  setState(() => _tabIndex = i.clamp(0, 3));
                },
              ),
            ],
          ),
        ),
      ],
    );

    final chatsBadgeIcon = Badge(
      isLabelVisible: c.totalUnreadCount > 0,
      backgroundColor: isDark
          ? AppColors.unreadBadgeDarkBg
          : AppColors.roseLightText,
      textColor: AppColors.unreadBadgeDarkFg,
      label: Text('${c.totalUnreadCount}'),
      child: const Icon(Icons.chat_bubble_outline_rounded),
    );
    final chatsSelectedBadgeIcon = Badge(
      isLabelVisible: c.totalUnreadCount > 0,
      backgroundColor: isDark
          ? AppColors.unreadBadgeDarkBg
          : AppColors.roseLightText,
      textColor: AppColors.unreadBadgeDarkFg,
      label: Text('${c.totalUnreadCount}'),
      child: const Icon(Icons.chat_bubble_rounded),
    );
    final boardBadgeIcon = Badge(
      isLabelVisible: c.reviewTaskCount > 0,
      backgroundColor: isDark
          ? AppColors.unreadBadgeDarkBg
          : AppColors.roseLightText,
      textColor: AppColors.unreadBadgeDarkFg,
      label: Text('${c.reviewTaskCount}'),
      child: const Icon(Icons.view_kanban_outlined),
    );
    final boardSelectedBadgeIcon = Badge(
      isLabelVisible: c.reviewTaskCount > 0,
      backgroundColor: isDark
          ? AppColors.unreadBadgeDarkBg
          : AppColors.roseLightText,
      textColor: AppColors.unreadBadgeDarkFg,
      label: Text('${c.reviewTaskCount}'),
      child: const Icon(Icons.view_kanban),
    );
    final botsBadgeIcon = Badge(
      isLabelVisible: c.onlineBots.isNotEmpty,
      backgroundColor: isDark ? AppColors.emerald : AppColors.emeraldLightText,
      textColor: isDark ? AppColors.darkBg : Colors.white,
      label: Text('${c.onlineBots.length}'),
      child: const Icon(Icons.smart_toy_outlined),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= kTabletRailBreakpoint;
        return Scaffold(
          appBar: AppBar(
            backgroundColor: isDark ? AppColors.darkChrome : AppColors.lightCard,
            titleSpacing: 8,
            bottom: PreferredSize(
              preferredSize: const Size.fromHeight(0.6),
              child: Container(
                height: 0.6,
                color: isDark
                    ? Colors.white.withValues(alpha: 0.08)
                    : const Color(0xFFE5ECF2),
              ),
            ),
            title: Semantics(
              button: true,
              label: s.t(
                '허브 전환: ${hub?.name ?? 'peers-bridge'}',
                'Switch hub: ${hub?.name ?? 'peers-bridge'}',
              ),
              child: Tooltip(
                message: s.t('허브 빠른 전환', 'Quick switch hub'),
                child: InkWell(
                  key: const ValueKey('home-hub-switcher-btn'),
                  borderRadius: BorderRadius.circular(10),
                  onTap: _openHubSwitcherSheet,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 7,
                                height: 7,
                                decoration: BoxDecoration(
                                  color: AppColors.teal,
                                  shape: BoxShape.circle,
                                  boxShadow: [
                                    BoxShadow(
                                      color: AppColors.teal.withValues(
                                        alpha: 0.45,
                                      ),
                                      blurRadius: 5,
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 5),
                              Flexible(
                                child: Text(
                                  hub?.name ?? 'peers-bridge',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: -0.3,
                                    height: 1.15,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 2),
                              Icon(
                                Icons.keyboard_arrow_down_rounded,
                                size: 16,
                                color: isDark
                                    ? AppColors.darkSoft
                                    : AppColors.slateLightText,
                              ),
                            ],
                          ),
                          const SizedBox(height: 1),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                flex: 0,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color:
                                        c.connectionState ==
                                                HubConnectionState.live &&
                                            isDark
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
                                        width: 5,
                                        height: 5,
                                        decoration: BoxDecoration(
                                          color: stateColor,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 3),
                                      Text(
                                        stateLabel,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 9.5,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: 0.15,
                                          height: 1.1,
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                          color:
                                              c.connectionState ==
                                                      HubConnectionState.live &&
                                                  isDark
                                              ? AppColors.livePillText
                                              : stateColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              if (hub != null) ...[
                                const SizedBox(width: 5),
                                Flexible(
                                  child: Text(
                                    hub.url,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 10,
                                      height: 1.15,
                                      color: isDark
                                          ? AppColors.darkMuted
                                          : AppColors.slateLightText,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            actions: [
              Semantics(
                button: true,
                label: s.t('오늘의 브리핑', 'Today brief'),
                child: IconButton(
                  key: const ValueKey('home-today-brief-btn'),
                  style: IconButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    visualDensity: VisualDensity.standard,
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  tooltip: s.t('오늘의 브리핑', 'Today Brief'),
                  icon: const Icon(Icons.today_rounded, size: 21),
                  onPressed: _openTodayBriefSheet,
                ),
              ),
              Semantics(
                button: true,
                label: s.t('빠른 명령 팔레트', 'Quick command palette'),
                child: IconButton(
                  key: const ValueKey('home-command-sheet-btn'),
                  style: IconButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    visualDensity: VisualDensity.standard,
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  tooltip: s.t('빠른 명령', 'Quick Commands'),
                  icon: const Icon(Icons.bolt_rounded, size: 22),
                  onPressed: _openCommandPaletteSheet,
                ),
              ),
              Semantics(
                button: true,
                label: s.t('활동 및 알림 센터', 'Activity and notifications center'),
                child: IconButton(
                  key: const Key('home-activity-btn'),
                  style: IconButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    visualDensity: VisualDensity.standard,
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  tooltip: s.t('활동 센터', 'Activity center'),
                  icon: Badge(
                    isLabelVisible:
                        (c.pendingApprovals.length +
                            c.totalUnreadCount +
                            c.reviewTaskCount) >
                        0,
                    backgroundColor: isDark
                        ? AppColors.unreadBadgeDarkBg
                        : AppColors.roseLightText,
                    textColor: AppColors.unreadBadgeDarkFg,
                    label: Text(
                      '${c.pendingApprovals.length + c.totalUnreadCount + c.reviewTaskCount}',
                    ),
                    child: const Icon(Icons.notifications_none_rounded),
                  ),
                  onPressed: _openActivityCenterSheet,
                ),
              ),
              Semantics(
                button: true,
                label: s.t('전체 검색', 'Global search'),
                child: IconButton(
                  key: const Key('home-global-search-btn'),
                  style: IconButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    visualDensity: VisualDensity.standard,
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  tooltip: s.t('전체 검색', 'Global search'),
                  icon: const Icon(Icons.search_rounded),
                  onPressed: _openGlobalSearchSheet,
                ),
              ),
              if (c.connectionState == HubConnectionState.error)
                IconButton(
                  style: IconButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    visualDensity: VisualDensity.standard,
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  tooltip: s.t('다시 연결', 'Reconnect'),
                  icon: const Icon(Icons.refresh),
                  onPressed: c.connectActiveHub,
                ),
            ],
          ),
          body: isWide
              ? Row(
                  children: [
                    NavigationRail(
                      key: const ValueKey('home-navigation-rail'),
                      selectedIndex: _tabIndex,
                      labelType: NavigationRailLabelType.all,
                      backgroundColor: isDark
                          ? AppColors.darkChrome
                          : AppColors.lightCard,
                      indicatorColor:
                          (isDark ? AppColors.teal : AppColors.lightTeal)
                              .withValues(alpha: 0.16),
                      onDestinationSelected: (i) {
                        _hasExplicitTabOverride = true;
                        setState(() => _tabIndex = i);
                      },
                      destinations: [
                        NavigationRailDestination(
                          icon: chatsBadgeIcon,
                          selectedIcon: chatsSelectedBadgeIcon,
                          label: Text(s.t('대화방', 'Chats')),
                        ),
                        NavigationRailDestination(
                          icon: boardBadgeIcon,
                          selectedIcon: boardSelectedBadgeIcon,
                          label: Text(s.t('현황판', 'Board')),
                        ),
                        NavigationRailDestination(
                          icon: botsBadgeIcon,
                          selectedIcon: const Icon(Icons.smart_toy),
                          label: Text(s.t('봇', 'Bots')),
                        ),
                        NavigationRailDestination(
                          icon: const Icon(Icons.hub_outlined),
                          selectedIcon: const Icon(Icons.hub),
                          label: Text(s.t('허브', 'Hubs')),
                        ),
                      ],
                    ),
                    VerticalDivider(
                      width: 1,
                      thickness: 0.8,
                      color: isDark
                          ? Colors.white.withValues(alpha: 0.08)
                          : const Color(0xFFE5ECF2),
                    ),
                    Expanded(child: bodyContent),
                  ],
                )
              : bodyContent,
          bottomNavigationBar: isWide
              ? null
              : Container(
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
                    onDestinationSelected: (i) {
                      _hasExplicitTabOverride = true;
                      setState(() => _tabIndex = i);
                    },
                    destinations: [
                      NavigationDestination(
                        icon: chatsBadgeIcon,
                        selectedIcon: chatsSelectedBadgeIcon,
                        label: s.t('대화방', 'Chats'),
                      ),
                      NavigationDestination(
                        icon: boardBadgeIcon,
                        selectedIcon: boardSelectedBadgeIcon,
                        label: s.t('현황판', 'Board'),
                      ),
                      NavigationDestination(
                        icon: botsBadgeIcon,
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
      },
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final emeraldFg = isDark ? AppColors.emerald : AppColors.emeraldLightText;
    return Container(
      key: const ValueKey('home-play-update-banner'),
      width: double.infinity,
      color: AppColors.emerald.withValues(alpha: 0.14),
      padding: const EdgeInsets.fromLTRB(14, 6, 4, 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.shop_rounded, size: 18, color: emeraldFg),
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
              IconButton(
                tooltip: s.t('닫기', 'Dismiss'),
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 18),
                onPressed: onDismiss,
              ),
            ],
          ),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 6,
            runSpacing: 4,
            children: [
              TextButton(
                key: const ValueKey('home-play-update-action'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: onUpdateNow,
                child: Text(
                  downloaded
                      ? s.t('재시작', 'Restart')
                      : s.t('Google Play 업데이트', 'Update'),
                ),
              ),
            ],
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
    final amberFg = AppColors.amberTextFor(Theme.of(context).brightness);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: double.infinity,
          color: AppColors.amber.withValues(alpha: 0.14),
          padding: const EdgeInsets.fromLTRB(14, 6, 4, 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.system_update_alt, size: 18, color: amberFg),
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
                  IconButton(
                    tooltip: s.t('닫기', 'Dismiss'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: onDismiss,
                  ),
                ],
              ),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 6,
                runSpacing: 4,
                children: [
                  if (onInstallNow != null)
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: updating ? null : onInstallNow,
                      child: Text(
                        updating
                            ? s.t('다운로드 중', 'Downloading')
                            : s.t('지금 업데이트', 'Update now'),
                      ),
                    ),
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: onOpenHubTab,
                    child: Text(s.t('허브 탭', 'Hubs')),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (updating)
          LinearProgressIndicator(
            minHeight: 3,
            value: updateProgress,
            color: amberFg,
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
    final amberFg = AppColors.amberTextFor(Theme.of(context).brightness);
    return Container(
      key: const ValueKey('github-star-banner'),
      width: double.infinity,
      color: AppColors.amber.withValues(alpha: 0.11),
      padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.star_rounded, size: 18, color: amberFg),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  s.t(
                    'peers-bridge가 도움이 되셨나요? GitHub Star로 응원해 주세요!',
                    'Finding peers-bridge helpful? Support us with a GitHub Star!',
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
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
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 6,
              runSpacing: 4,
              children: [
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
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: onAlreadyStarred,
                  child: Text(
                    s.t('이미 했어요', 'Already did'),
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ConnectionProgressStrip extends StatelessWidget {
  const _ConnectionProgressStrip({
    required this.s,
    required this.connectionState,
    required this.attempt,
    required this.maxAttempts,
    required this.progress,
    required this.onRetryNow,
  });

  final AppStrings s;
  final HubConnectionState connectionState;
  final int attempt;
  final int maxAttempts;
  final double? progress;
  final VoidCallback onRetryNow;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isDisconnected = connectionState == HubConnectionState.disconnected;
    final amberFg = AppColors.amberTextFor(Theme.of(context).brightness);
    final fgColor = isDisconnected
        ? (isDark ? AppColors.darkSoft : AppColors.slateLightText)
        : amberFg;
    final bgColor = isDisconnected
        ? (isDark
              ? AppColors.darkMuted.withValues(alpha: 0.16)
              : AppColors.slateLightText.withValues(alpha: 0.10))
        : AppColors.amber.withValues(alpha: isDark ? 0.12 : 0.11);
    final icon = isDisconnected
        ? Icons.cloud_off_rounded
        : Icons.sync_rounded;
    final label = switch (connectionState) {
      HubConnectionState.reconnecting => s.t(
        '허브에 다시 연결 중… ($attempt/$maxAttempts)',
        'Reconnecting to hub… ($attempt/$maxAttempts)',
      ),
      HubConnectionState.disconnected => s.t(
        '허브 연결이 끊겼습니다',
        'Disconnected from hub',
      ),
      _ => s.t('허브에 연결하는 중…', 'Connecting to hub…'),
    };
    final retryLabel = isDisconnected
        ? s.t('다시 연결', 'Retry')
        : s.t('지금 재시도', 'Retry now');
    return Semantics(
      liveRegion: true,
      container: true,
      label: label,
      child: Column(
        key: const ValueKey('home-connection-banner'),
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!isDisconnected)
            LinearProgressIndicator(
              minHeight: 3,
              value: progress,
              color: amberFg,
              backgroundColor: AppColors.amber.withValues(alpha: 0.18),
            ),
          Container(
            width: double.infinity,
            color: bgColor,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
            child: Row(
              children: [
                Icon(icon, size: 16, color: fgColor),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: fgColor,
                    ),
                  ),
                ),
                TextButton(
                  key: const ValueKey('home-connection-retry-btn'),
                  style: TextButton.styleFrom(
                    foregroundColor: fgColor,
                    minimumSize: const Size(48, 48),
                    tapTargetSize: MaterialTapTargetSize.padded,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  onPressed: onRetryNow,
                  child: Text(
                    retryLabel,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final roseFg = isDark ? AppColors.rose : AppColors.roseLightText;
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
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.error_outline,
                  size: 18,
                  color: roseFg,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t('허브 연결 실패', 'Hub connection failed'),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: roseFg,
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

sealed class _HomeSheetAction {
  const _HomeSheetAction();
}

class _OpenRoomSheetAction extends _HomeSheetAction {
  const _OpenRoomSheetAction(this.roomId, {this.jumpMessageId});

  final String roomId;
  final int? jumpMessageId;
}

class _OpenTabSheetAction extends _HomeSheetAction {
  const _OpenTabSheetAction(this.tabIndex);

  final int tabIndex;
}

class _SwitchHubSheetAction extends _HomeSheetAction {
  const _SwitchHubSheetAction(this.hubId);

  final String hubId;
}

class _ToggleThemeSheetAction extends _HomeSheetAction {
  const _ToggleThemeSheetAction();
}

class _OpenQuickTaskSheetAction extends _HomeSheetAction {
  const _OpenQuickTaskSheetAction();
}

class _OpenNestedSheetAction extends _HomeSheetAction {
  const _OpenNestedSheetAction(this.target);

  final String target;
}

class _GlobalMessageHit {
  const _GlobalMessageHit({required this.roomId, required this.message});

  final String roomId;
  final ChatMessage message;
}

class _GlobalSearchSheet extends StatefulWidget {
  const _GlobalSearchSheet({required this.controller});

  final HubController controller;

  @override
  State<_GlobalSearchSheet> createState() => _GlobalSearchSheetState();
}

class _GlobalSearchSheetState extends State<_GlobalSearchSheet> {
  final TextEditingController _queryCtrl = TextEditingController();
  String _typeFilter = 'all';

  @override
  void dispose() {
    _queryCtrl.dispose();
    super.dispose();
  }

  List<String> _matchingRooms(String query) {
    final c = widget.controller;
    final roomIds = <String>[...c.allRoomIds];
    for (final pair in c.botToBotRooms) {
      if (!roomIds.contains(pair.id)) roomIds.add(pair.id);
    }
    return roomIds.where((rid) {
      if (rid == 'history') return false;
      if (query.isEmpty) return true;
      final title = c.roomTitle(rid).toLowerCase();
      if (title.contains(query) || rid.toLowerCase().contains(query)) {
        return true;
      }
      final latest = c.latestMessageForRoom(rid);
      if (latest != null && latest.text.toLowerCase().contains(query)) {
        return true;
      }
      return false;
    }).toList();
  }

  List<_GlobalMessageHit> _matchingMessages(String query) {
    final c = widget.controller;
    final cached = c.messages;
    final seenIds = <int>{};
    final hits = <_GlobalMessageHit>[];

    void scanRoom(String roomId, List<ChatMessage> list) {
      for (final msg in list) {
        if (msg.id > 0 && !seenIds.add(msg.id)) continue;
        if (query.isEmpty) {
          hits.add(_GlobalMessageHit(roomId: roomId, message: msg));
          continue;
        }
        final sender = c.senderLabelFor(msg).toLowerCase();
        final text = msg.text.toLowerCase();
        final attachments = msg.attachments
            .map((a) => a.name.toLowerCase())
            .join(' ');
        if (text.contains(query) ||
            sender.contains(query) ||
            attachments.contains(query)) {
          hits.add(_GlobalMessageHit(roomId: roomId, message: msg));
        }
      }
    }

    for (final entry in cached.entries) {
      if (entry.key == 'history') continue;
      scanRoom(entry.key, entry.value);
    }
    final historyMsgs = cached['history'];
    if (historyMsgs != null) {
      scanRoom('history', historyMsgs);
    }

    hits.sort((a, b) {
      final ta =
          DateTime.tryParse(a.message.sentAt)?.millisecondsSinceEpoch ?? 0;
      final tb =
          DateTime.tryParse(b.message.sentAt)?.millisecondsSinceEpoch ?? 0;
      if (ta != tb) return tb.compareTo(ta);
      return b.message.id.compareTo(a.message.id);
    });
    return hits;
  }

  List<TaskItem> _matchingTasks(String query) {
    final c = widget.controller;
    return c.tasks.where((t) {
      if (query.isEmpty) return true;
      final assignees = t.assignees
          .map((id) => '${c.peerLabelById(id)} $id')
          .join(' ');
      final hay =
          '#${t.id} ${t.title} ${t.description} ${t.latestUpdate} ${t.status} ${t.priority} $assignees'
              .toLowerCase();
      return hay.contains(query);
    }).toList();
  }

  List<PeerInfo> _matchingPeers(String query) {
    final c = widget.controller;
    final hostLabels = <String, String>{
      for (final h in c.hostPeers) h.id: h.label,
    };
    return c.peers.where((p) {
      if (p.isHuman || p.isHost) return false;
      if (query.isEmpty) return true;
      final hostLabel = p.hostId != null ? (hostLabels[p.hostId!] ?? '') : '';
      final hay =
          '${p.label} ${p.id} ${p.alias ?? ''} ${p.displayName ?? ''} ${p.agentName ?? ''} ${p.summary} ${p.role ?? ''} ${p.kind ?? ''} ${p.hostAlias ?? ''} ${p.hostId ?? ''} $hostLabel ${p.status}'
              .toLowerCase();
      return hay.contains(query);
    }).toList();
  }

  Widget _buildSectionLabel(
    BuildContext context,
    String title,
    int count,
    Color accent,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Row(
        children: [
          Flexible(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: accent,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              '$count',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: accent,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = AppStrings.of(context, c);
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final mutedColor = cs.onSurface.withValues(alpha: isDark ? 0.76 : 0.72);
    final query = _queryCtrl.text.trim().toLowerCase();

    final roomHits = _matchingRooms(query);
    final msgHits = _matchingMessages(query);
    final taskHits = _matchingTasks(query);
    final peerHits = _matchingPeers(query);
    final totalHits =
        roomHits.length + msgHits.length + taskHits.length + peerHits.length;

    final filterChips = <(String, String)>[
      ('all', s.t('전체 ($totalHits)', 'All ($totalHits)')),
      ('rooms', s.t('대화방 (${roomHits.length})', 'Rooms (${roomHits.length})')),
      (
        'messages',
        s.t('메시지 (${msgHits.length})', 'Messages (${msgHits.length})'),
      ),
      ('tasks', s.t('업무 (${taskHits.length})', 'Tasks (${taskHits.length})')),
      ('bots', s.t('봇 (${peerHits.length})', 'Bots (${peerHits.length})')),
    ];

    final showRooms = _typeFilter == 'all' || _typeFilter == 'rooms';
    final showMessages = _typeFilter == 'all' || _typeFilter == 'messages';
    final showTasks = _typeFilter == 'all' || _typeFilter == 'tasks';
    final showBots = _typeFilter == 'all' || _typeFilter == 'bots';

    final visibleRooms = showRooms ? roomHits : const <String>[];
    final visibleMessages = showMessages
        ? msgHits.take(_typeFilter == 'all' ? 20 : 50).toList()
        : const <_GlobalMessageHit>[];
    final visibleTasks = showTasks ? taskHits : const <TaskItem>[];
    final visiblePeers = showBots ? peerHits : const <PeerInfo>[];
    final hasVisibleHits =
        visibleRooms.isNotEmpty ||
        visibleMessages.isNotEmpty ||
        visibleTasks.isNotEmpty ||
        visiblePeers.isNotEmpty;

    final maxHeight = MediaQuery.sizeOf(context).height * 0.84;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SizedBox(
        key: const Key('global-search-sheet'),
        height: maxHeight,
        child: SafeArea(
          top: false,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 6, 4),
                child: Row(
                  children: [
                    Icon(Icons.search_rounded, size: 20, color: accentFg),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        s.t('전체 검색', 'Global Search'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: s.t('닫기', 'Close'),
                      child: IconButton(
                        key: const Key('global-search-close-btn'),
                        style: IconButton.styleFrom(
                          minimumSize: const Size(48, 48),
                          visualDensity: VisualDensity.standard,
                        ),
                        tooltip: s.t('닫기', 'Close'),
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                child: TextField(
                  key: const Key('global-search-input'),
                  controller: _queryCtrl,
                  onChanged: (_) => setState(() {}),
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: s.t(
                      '대화방, 메시지, 업무, 봇 검색…',
                      'Search rooms, messages, tasks, bots…',
                    ),
                    prefixIcon: const Icon(Icons.search_rounded, size: 19),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    suffixIcon: _queryCtrl.text.isNotEmpty
                        ? IconButton(
                            key: const Key('global-search-clear-btn'),
                            style: IconButton.styleFrom(
                              minimumSize: const Size(48, 48),
                              visualDensity: VisualDensity.standard,
                            ),
                            tooltip: s.t('검색어 지우기', 'Clear search'),
                            icon: const Icon(Icons.clear_rounded, size: 18),
                            onPressed: () {
                              _queryCtrl.clear();
                              setState(() {});
                            },
                          )
                        : null,
                  ),
                ),
              ),
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 52),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 2,
                  ),
                  child: Row(
                    children: [
                      for (final chip in filterChips)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            key: ValueKey('global-search-filter-${chip.$1}'),
                            visualDensity: VisualDensity.standard,
                            materialTapTargetSize: MaterialTapTargetSize.padded,
                            showCheckmark: false,
                            shape: const StadiumBorder(),
                            label: Text(
                              chip.$2,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                            selected: _typeFilter == chip.$1,
                            onSelected: (_) =>
                                setState(() => _typeFilter = chip.$1),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: !hasVisibleHits
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.search_off_rounded,
                                size: 32,
                                color: mutedColor,
                              ),
                              const SizedBox(height: 10),
                              Text(
                                query.isEmpty
                                    ? s.t(
                                        '표시할 검색 결과가 없습니다.',
                                        'No items available to search.',
                                      )
                                    : s.t(
                                        '"${_queryCtrl.text.trim()}"에 대한 검색 결과가 없습니다.',
                                        'No results for "${_queryCtrl.text.trim()}".',
                                      ),
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  color: mutedColor,
                                ),
                              ),
                              if (query.isNotEmpty) ...[
                                const SizedBox(height: 12),
                                OutlinedButton.icon(
                                  style: OutlinedButton.styleFrom(
                                    minimumSize: const Size(48, 48),
                                    visualDensity: VisualDensity.standard,
                                  ),
                                  onPressed: () {
                                    _queryCtrl.clear();
                                    setState(() => _typeFilter = 'all');
                                  },
                                  icon: const Icon(Icons.clear_rounded, size: 17),
                                  label: Text(
                                    s.t('검색 초기화', 'Clear search'),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      )
                    : ListView(
                        padding: const EdgeInsets.only(bottom: 16),
                        children: [
                          if (visibleRooms.isNotEmpty) ...[
                            _buildSectionLabel(
                              context,
                              s.t('대화방', 'Rooms'),
                              roomHits.length,
                              accentFg,
                            ),
                            for (final rid in visibleRooms)
                              ListTile(
                                key: ValueKey('global-search-room-$rid'),
                                minTileHeight: 52,
                                leading: Icon(
                                  rid.startsWith('direct:')
                                      ? Icons.chat_bubble_outline_rounded
                                      : (rid.startsWith('task:')
                                            ? Icons.assignment_outlined
                                            : Icons.forum_outlined),
                                  color: accentFg,
                                  size: 20,
                                ),
                                title: Text(
                                  c.roomTitle(rid),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: Text(
                                  c.latestMessageForRoom(rid)?.text.trim() ??
                                      rid,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: mutedColor,
                                  ),
                                ),
                                trailing: Icon(
                                  Icons.chevron_right_rounded,
                                  size: 18,
                                  color: mutedColor,
                                ),
                                onTap: () => Navigator.of(context).pop(
                                  _OpenRoomSheetAction(rid),
                                ),
                              ),
                          ],
                          if (visibleMessages.isNotEmpty) ...[
                            _buildSectionLabel(
                              context,
                              s.t('메시지', 'Messages'),
                              msgHits.length,
                              isDark ? AppColors.cyan : AppColors.cyanLightText,
                            ),
                            for (final hit in visibleMessages)
                              ListTile(
                                key: ValueKey(
                                  'global-search-msg-${hit.roomId}-${hit.message.id}',
                                ),
                                minTileHeight: 52,
                                leading: Icon(
                                  Icons.mark_chat_unread_outlined,
                                  color: isDark
                                      ? AppColors.cyan
                                      : AppColors.cyanLightText,
                                  size: 20,
                                ),
                                title: Text(
                                  hit.message.text.trim().isNotEmpty
                                      ? hit.message.text.trim()
                                      : s.t(
                                          '📎 첨부파일 ${hit.message.attachments.length}개',
                                          '📎 ${hit.message.attachments.length} attachment(s)',
                                        ),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                subtitle: Text(
                                  '${c.senderLabelFor(hit.message)} · ${c.roomTitle(hit.roomId)}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: mutedColor,
                                  ),
                                ),
                                trailing: Icon(
                                  Icons.subdirectory_arrow_right_rounded,
                                  size: 18,
                                  color: mutedColor,
                                ),
                                onTap: () => Navigator.of(context).pop(
                                  _OpenRoomSheetAction(
                                    hit.roomId,
                                    jumpMessageId: hit.message.id,
                                  ),
                                ),
                              ),
                          ],
                          if (visibleTasks.isNotEmpty) ...[
                            _buildSectionLabel(
                              context,
                              s.t('업무', 'Tasks'),
                              taskHits.length,
                              AppColors.amberTextFor(
                                Theme.of(context).brightness,
                              ),
                            ),
                            for (final task in visibleTasks)
                              ListTile(
                                key: ValueKey('global-search-task-${task.id}'),
                                minTileHeight: 52,
                                leading: Icon(
                                  task.status == 'done'
                                      ? Icons.check_circle_outline_rounded
                                      : Icons.view_kanban_outlined,
                                  color: task.status == 'done'
                                      ? (isDark
                                            ? AppColors.emerald
                                            : AppColors.emeraldLightText)
                                      : AppColors.amberTextFor(
                                          Theme.of(context).brightness,
                                        ),
                                  size: 20,
                                ),
                                title: Text(
                                  '#${task.id} ${task.title}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: Text(
                                  [
                                    task.status,
                                    if (task.priority.toLowerCase() == 'high')
                                      s.t('🔥 긴급', '🔥 High'),
                                    if (task.assignees.isNotEmpty)
                                      task.assignees
                                          .map((id) => '@${c.peerLabelById(id)}')
                                          .join(', '),
                                  ].join(' · '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: mutedColor,
                                  ),
                                ),
                                trailing: Icon(
                                  Icons.chevron_right_rounded,
                                  size: 18,
                                  color: mutedColor,
                                ),
                                onTap: () => Navigator.of(context).pop(
                                  const _OpenTabSheetAction(1),
                                ),
                              ),
                          ],
                          if (visiblePeers.isNotEmpty) ...[
                            _buildSectionLabel(
                              context,
                              s.t('봇', 'Bots'),
                              peerHits.length,
                              isDark
                                  ? AppColors.emerald
                                  : AppColors.emeraldLightText,
                            ),
                            for (final peer in visiblePeers)
                              ListTile(
                                key: ValueKey('global-search-bot-${peer.id}'),
                                minTileHeight: 52,
                                leading: Icon(
                                  Icons.smart_toy_outlined,
                                  color: peer.isOnline
                                      ? (isDark
                                            ? AppColors.emerald
                                            : AppColors.emeraldLightText)
                                      : mutedColor,
                                  size: 20,
                                ),
                                title: Text(
                                  peer.label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: Text(
                                  peer.summary.trim().isNotEmpty
                                      ? peer.summary.trim()
                                      : (peer.isOnline
                                            ? s.t('온라인', 'Online')
                                            : s.t('오프라인', 'Offline')),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: mutedColor,
                                  ),
                                ),
                                trailing: Icon(
                                  Icons.chevron_right_rounded,
                                  size: 18,
                                  color: mutedColor,
                                ),
                                onTap: () => Navigator.of(context).pop(
                                  _OpenRoomSheetAction('direct:${peer.id}'),
                                ),
                              ),
                          ],
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ActivityCenterSheet extends StatefulWidget {
  const _ActivityCenterSheet({required this.controller});

  final HubController controller;

  @override
  State<_ActivityCenterSheet> createState() => _ActivityCenterSheetState();
}

class _ActivityCenterSheetState extends State<_ActivityCenterSheet> {
  String _filter = 'all';

  List<TaskItem> _recentTasks(HubController c) {
    final items = List<TaskItem>.from(c.tasks);
    DateTime? parseTs(TaskItem t) {
      final raw = t.updatedAt.trim().isNotEmpty
          ? t.updatedAt.trim()
          : t.createdAt.trim();
      return raw.isEmpty ? null : DateTime.tryParse(raw);
    }

    items.sort((a, b) {
      final aDone = normalizeTaskStatus(a.status) == 'done';
      final bDone = normalizeTaskStatus(b.status) == 'done';
      if (aDone != bDone) return aDone ? 1 : -1;
      final ta = parseTs(a);
      final tb = parseTs(b);
      if (ta != null && tb != null) {
        final cmp = tb.compareTo(ta);
        if (cmp != 0) return cmp;
      } else if (ta != null) {
        return -1;
      } else if (tb != null) {
        return 1;
      }
      return b.id.compareTo(a.id);
    });
    return items.take(15).toList();
  }

  List<String> _activeRooms(HubController c) {
    final ids = c.allRoomIds.where((rid) {
      if (rid == 'history') return false;
      final unread = c.unreadCountForRoom(rid);
      final typing = c.typingPeersForRoom(rid);
      final latest = c.latestMessageForRoom(rid);
      return unread > 0 || typing.isNotEmpty || latest != null;
    }).toList();
    ids.sort((a, b) {
      final ua = c.unreadCountForRoom(a);
      final ub = c.unreadCountForRoom(b);
      if (ua != ub) return ub.compareTo(ua);
      final ta = c.typingPeersForRoom(a).isNotEmpty ? 1 : 0;
      final tb = c.typingPeersForRoom(b).isNotEmpty ? 1 : 0;
      if (ta != tb) return tb.compareTo(ta);
      final ma = c.latestMessageForRoom(a)?.id ?? 0;
      final mb = c.latestMessageForRoom(b)?.id ?? 0;
      if (ma != mb) return mb.compareTo(ma);
      return a.compareTo(b);
    });
    return ids.take(15).toList();
  }

  Widget _buildSectionHeader(
    BuildContext context,
    String title,
    int count,
    Color accent,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Row(
        children: [
          Flexible(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: accent,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              '$count',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: accent,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = AppStrings.of(context, c);
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final amberFg = AppColors.amberTextFor(Theme.of(context).brightness);
    final cyanFg = isDark ? AppColors.cyan : AppColors.cyanLightText;
    final emeraldFg = isDark ? AppColors.emerald : AppColors.emeraldLightText;
    final mutedColor = cs.onSurface.withValues(alpha: isDark ? 0.76 : 0.72);
    final maxHeight = MediaQuery.sizeOf(context).height * 0.84;

    return AnimatedBuilder(
      animation: c,
      builder: (context, _) {
        final approvals = c.pendingApprovals;
        final recentTasks = _recentTasks(c);
        final activeRooms = _activeRooms(c);
        final totalCount =
            approvals.length + recentTasks.length + activeRooms.length;

        final showApprovals = _filter == 'all' || _filter == 'approvals';
        final showTasks = _filter == 'all' || _filter == 'tasks';
        final showRooms = _filter == 'all' || _filter == 'rooms';

        final visibleApprovals = showApprovals
            ? approvals
            : const <HumanApproval>[];
        final visibleTasks = showTasks ? recentTasks : const <TaskItem>[];
        final visibleRooms = showRooms ? activeRooms : const <String>[];
        final hasAnyVisible =
            visibleApprovals.isNotEmpty ||
            visibleTasks.isNotEmpty ||
            visibleRooms.isNotEmpty;

        final filters = <(String, String)>[
          ('all', s.t('전체 ($totalCount)', 'All ($totalCount)')),
          (
            'approvals',
            s.t('승인 (${approvals.length})', 'Approvals (${approvals.length})'),
          ),
          (
            'tasks',
            s.t('업무 (${recentTasks.length})', 'Tasks (${recentTasks.length})'),
          ),
          (
            'rooms',
            s.t('대화방 (${activeRooms.length})', 'Rooms (${activeRooms.length})'),
          ),
        ];

        return SizedBox(
          key: const Key('activity-center-sheet'),
          height: maxHeight,
          child: SafeArea(
            top: false,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 6, 4),
                  child: Row(
                    children: [
                      Icon(
                        Icons.notifications_active_outlined,
                        size: 20,
                        color: accentFg,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.t('활동 및 알림 센터', 'Activity Center'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Semantics(
                        button: true,
                        label: s.t('닫기', 'Close'),
                        child: IconButton(
                          key: const Key('activity-center-close-btn'),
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
                ),
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 52),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 2,
                    ),
                    child: Row(
                      children: [
                        for (final f in filters)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: ChoiceChip(
                              key: ValueKey('activity-filter-${f.$1}'),
                              visualDensity: VisualDensity.standard,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.padded,
                              showCheckmark: false,
                              shape: const StadiumBorder(),
                              label: Text(
                                f.$2,
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                              selected: _filter == f.$1,
                              onSelected: (_) =>
                                  setState(() => _filter = f.$1),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: !hasAnyVisible
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.notifications_paused_outlined,
                                  size: 32,
                                  color: mutedColor,
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  s.t(
                                    '표시할 최근 활동이 없습니다.',
                                    'No recent activity to show.',
                                  ),
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: mutedColor,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : ListView(
                          padding: const EdgeInsets.only(bottom: 16),
                          children: [
                            if (visibleApprovals.isNotEmpty) ...[
                              _buildSectionHeader(
                                context,
                                s.t('승인 대기', 'Pending Approvals'),
                                approvals.length,
                                amberFg,
                              ),
                              for (final approval in visibleApprovals)
                                Semantics(
                                  button: true,
                                  label:
                                      '${approval.title}, ${approval.requesterAlias}',
                                  child: ListTile(
                                    key: ValueKey(
                                      'activity-approval-${approval.id}',
                                    ),
                                    minTileHeight: 52,
                                    leading: Icon(
                                      Icons.verified_user_outlined,
                                      color: amberFg,
                                      size: 20,
                                    ),
                                    title: Text(
                                      approval.title.trim().isNotEmpty
                                          ? approval.title.trim()
                                          : s.t(
                                              '승인 요청 #${approval.id}',
                                              'Approval #${approval.id}',
                                            ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    subtitle: Text(
                                      [
                                        if (approval.requesterAlias
                                            .trim()
                                            .isNotEmpty)
                                          approval.requesterAlias.trim()
                                        else
                                          approval.requesterId,
                                        if (approval.summary.trim().isNotEmpty)
                                          approval.summary.trim(),
                                      ].join(' · '),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: mutedColor,
                                      ),
                                    ),
                                    trailing: Icon(
                                      Icons.chevron_right_rounded,
                                      size: 18,
                                      color: mutedColor,
                                    ),
                                    onTap: () {
                                      final targetRoom =
                                          approval.sourceRoomId
                                              .trim()
                                              .isNotEmpty
                                          ? approval.sourceRoomId.trim()
                                          : 'direct:${approval.requesterId}';
                                      Navigator.of(context).pop(
                                        _OpenRoomSheetAction(
                                          targetRoom,
                                          jumpMessageId:
                                              approval.sourceMessageId,
                                        ),
                                      );
                                    },
                                  ),
                                ),
                            ],
                            if (visibleTasks.isNotEmpty) ...[
                              _buildSectionHeader(
                                context,
                                s.t('최근 업무', 'Recent Tasks'),
                                recentTasks.length,
                                cyanFg,
                              ),
                              for (final task in visibleTasks)
                                Semantics(
                                  button: true,
                                  label: '#${task.id} ${task.title}',
                                  child: ListTile(
                                    key: ValueKey('activity-task-${task.id}'),
                                    minTileHeight: 52,
                                    leading: Icon(
                                      normalizeTaskStatus(task.status) == 'done'
                                          ? Icons.check_circle_outline_rounded
                                          : Icons.view_kanban_outlined,
                                      color:
                                          normalizeTaskStatus(task.status) ==
                                              'done'
                                          ? emeraldFg
                                          : cyanFg,
                                      size: 20,
                                    ),
                                    title: Text(
                                      '#${task.id} ${task.title}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    subtitle: Text(
                                      [
                                        normalizeTaskStatus(task.status),
                                        if (normalizeTaskPriority(
                                              task.priority,
                                            ) ==
                                            'high')
                                          s.t('🔥 긴급', '🔥 High'),
                                        if (task.assignees.isNotEmpty)
                                          task.assignees
                                              .map(
                                                (id) =>
                                                    '@${c.peerLabelById(id)}',
                                              )
                                              .join(', '),
                                      ].join(' · '),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: mutedColor,
                                      ),
                                    ),
                                    trailing: Icon(
                                      Icons.chevron_right_rounded,
                                      size: 18,
                                      color: mutedColor,
                                    ),
                                    onTap: () => Navigator.of(context).pop(
                                      const _OpenTabSheetAction(1),
                                    ),
                                  ),
                                ),
                            ],
                            if (visibleRooms.isNotEmpty) ...[
                              _buildSectionHeader(
                                context,
                                s.t('활성 대화방', 'Active Rooms'),
                                activeRooms.length,
                                accentFg,
                              ),
                              for (final rid in visibleRooms)
                                Builder(
                                  builder: (context) {
                                    final unread = c.unreadCountForRoom(rid);
                                    final latest = c.latestMessageForRoom(rid);
                                    final typing = c.typingPeersForRoom(rid);
                                    final subtitleText = typing.isNotEmpty
                                        ? s.t(
                                            '${typing.first.name} 입력 중…',
                                            '${typing.first.name} typing…',
                                          )
                                        : (latest != null &&
                                                latest.text.trim().isNotEmpty
                                            ? '${c.senderLabelFor(latest)}: ${latest.text.trim()}'
                                            : rid);
                                    return Semantics(
                                      button: true,
                                      label:
                                          '${c.roomTitle(rid)}, $subtitleText',
                                      child: ListTile(
                                        key: ValueKey('activity-room-$rid'),
                                        minTileHeight: 52,
                                        leading: Icon(
                                          rid.startsWith('direct:')
                                              ? Icons
                                                    .chat_bubble_outline_rounded
                                              : (rid.startsWith('task:')
                                                    ? Icons.assignment_outlined
                                                    : Icons.forum_outlined),
                                          color: accentFg,
                                          size: 20,
                                        ),
                                        title: Text(
                                          c.roomTitle(rid),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 14,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        subtitle: Text(
                                          subtitleText,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: mutedColor,
                                          ),
                                        ),
                                        trailing: unread > 0
                                            ? Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 7,
                                                      vertical: 2,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: isDark
                                                      ? AppColors
                                                            .unreadBadgeDarkBg
                                                      : AppColors.roseLightText,
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                        999,
                                                      ),
                                                ),
                                                child: Text(
                                                  unread > 99
                                                      ? '99+'
                                                      : '$unread',
                                                  style: const TextStyle(
                                                    color: AppColors
                                                        .unreadBadgeDarkFg,
                                                    fontSize: 10.5,
                                                    fontWeight: FontWeight.w700,
                                                    fontFeatures: [
                                                      FontFeature.tabularFigures(),
                                                    ],
                                                  ),
                                                ),
                                              )
                                            : Icon(
                                                Icons.chevron_right_rounded,
                                                size: 18,
                                                color: mutedColor,
                                              ),
                                        onTap: () => Navigator.of(context).pop(
                                          _OpenRoomSheetAction(rid),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                            ],
                          ],
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _HubSwitcherSheet extends StatelessWidget {
  const _HubSwitcherSheet({required this.controller});

  final HubController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final s = AppStrings.of(context, c);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final activeId = c.activeHub?.id;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.68;

    return AnimatedBuilder(
      animation: c,
      builder: (context, _) {
        final hubs = c.hubs;
        return ConstrainedBox(
          key: const ValueKey('hub-switcher-sheet'),
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 6, 4),
                  child: Row(
                    children: [
                      Icon(Icons.swap_horiz_rounded, size: 20, color: accentFg),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.t('허브 빠른 전환', 'Switch Hub'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Semantics(
                        button: true,
                        label: s.t('닫기', 'Close'),
                        child: IconButton(
                          key: const ValueKey('hub-switcher-close-btn'),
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
                ),
                const Divider(height: 1),
                Flexible(
                  child: hubs.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            s.t('저장된 허브가 없습니다.', 'No saved hubs.'),
                            textAlign: TextAlign.center,
                          ),
                        )
                      : ListView.separated(
                          shrinkWrap: true,
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          itemCount: hubs.length,
                          separatorBuilder: (_, _) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final hub = hubs[index];
                            final isActive = hub.id == activeId;
                            return Semantics(
                              button: true,
                              selected: isActive,
                              label: isActive
                                  ? s.t('${hub.name}, 현재 활성 허브', '${hub.name}, active hub')
                                  : s.t('${hub.name} 허브로 전환', 'Switch to ${hub.name}'),
                              child: ListTile(
                                key: ValueKey('hub-switcher-item-${hub.id}'),
                                minTileHeight: 56,
                                leading: Icon(
                                  isActive
                                      ? Icons.check_circle_rounded
                                      : Icons.dns_outlined,
                                  color: isActive ? accentFg : null,
                                ),
                                title: Text(
                                  hub.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                subtitle: Text(
                                  hub.url,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12),
                                ),
                                trailing: isActive
                                    ? Container(
                                        key: ValueKey(
                                          'hub-switcher-active-badge-${hub.id}',
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 3,
                                        ),
                                        decoration: BoxDecoration(
                                          color: isDark
                                              ? AppColors.primaryBg
                                              : const Color(0xFFE0F5F1),
                                          borderRadius: BorderRadius.circular(
                                            999,
                                          ),
                                        ),
                                        child: Text(
                                          s.t('활성', 'Active'),
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w700,
                                            color: isDark
                                                ? AppColors.primaryText
                                                : AppColors.chatUnreadLight,
                                          ),
                                        ),
                                      )
                                    : const Icon(
                                        Icons.chevron_right_rounded,
                                        size: 18,
                                      ),
                                onTap: () => Navigator.of(context).pop(
                                  _SwitchHubSheetAction(hub.id),
                                ),
                              ),
                            );
                          },
                        ),
                ),
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      key: const ValueKey('hub-switcher-manage-btn'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: () => Navigator.of(context).pop(
                        const _OpenTabSheetAction(3),
                      ),
                      icon: const Icon(Icons.tune_rounded, size: 18),
                      label: Text(s.t('허브 관리 열기', 'Manage Hubs')),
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
}

class _TodayBriefSheet extends StatelessWidget {
  const _TodayBriefSheet({required this.controller});

  final HubController controller;

  List<String> _needsYouRooms(HubController c) {
    final out = <String>[];
    for (final rid in c.allRoomIds) {
      if (rid == 'all' || rid == 'history') continue;
      final hasApproval = c.pendingApprovalCountForRoom(rid) > 0;
      final unread = c.unreadCountForRoom(rid);
      final peer = rid.startsWith('direct:')
          ? c.peerById(rid.substring(7))
          : null;
      final waiting =
          peer?.isWaiting == true ||
          c.typingPeersForRoom(rid).any((t) => t.phase == 'waiting') ||
          c.unansweredCountForRoom(rid) > 0;
      if (hasApproval || unread > 0 || waiting) {
        out.add(rid);
      }
    }
    out.sort((a, b) {
      final aa = c.pendingApprovalCountForRoom(a);
      final ab = c.pendingApprovalCountForRoom(b);
      if (aa != ab) return ab.compareTo(aa);
      final ua = c.unreadCountForRoom(a);
      final ub = c.unreadCountForRoom(b);
      if (ua != ub) return ub.compareTo(ua);
      return a.compareTo(b);
    });
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final s = AppStrings.of(context, c);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final amberFg = AppColors.amberTextFor(Theme.of(context).brightness);
    final roseFg = isDark ? AppColors.rose : AppColors.roseLightText;
    final emeraldFg = isDark ? AppColors.emerald : AppColors.emeraldLightText;
    final mutedFg = cs.onSurface.withValues(alpha: isDark ? 0.74 : 0.70);
    final maxHeight = MediaQuery.sizeOf(context).height * 0.84;

    return AnimatedBuilder(
      animation: c,
      builder: (context, _) {
        final needsYouRooms = _needsYouRooms(c);
        final approvals = c.pendingApprovals;
        final highTasks = c.tasks
            .where(
              (t) =>
                  normalizeTaskStatus(t.status) != 'done' &&
                  normalizeTaskPriority(t.priority) == 'high',
            )
            .toList();
        final onlineBots = c.onlineBots;

        final kpis = <(Key, String, int, Color, IconData)>[
          (
            const ValueKey('brief-kpi-needs-you'),
            s.t('확인 필요 방', 'Needs You'),
            needsYouRooms.length,
            accentFg,
            Icons.mark_chat_unread_outlined,
          ),
          (
            const ValueKey('brief-kpi-approvals'),
            s.t('승인 대기', 'Approvals'),
            approvals.length,
            amberFg,
            Icons.verified_user_outlined,
          ),
          (
            const ValueKey('brief-kpi-high-tasks'),
            s.t('긴급 업무', 'High Tasks'),
            highTasks.length,
            roseFg,
            Icons.priority_high_rounded,
          ),
          (
            const ValueKey('brief-kpi-online-bots'),
            s.t('온라인 봇', 'Online Bots'),
            onlineBots.length,
            emeraldFg,
            Icons.smart_toy_outlined,
          ),
        ];

        return SizedBox(
          key: const ValueKey('today-brief-sheet'),
          height: maxHeight,
          child: SafeArea(
            top: false,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 6, 4),
                  child: Row(
                    children: [
                      Icon(Icons.today_rounded, size: 20, color: accentFg),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.t('오늘의 브리핑', 'Today / Executive Brief'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Semantics(
                        button: true,
                        label: s.t('닫기', 'Close'),
                        child: IconButton(
                          key: const ValueKey('today-brief-close-btn'),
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
                ),
                const Divider(height: 1),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                    children: [
                      LayoutBuilder(
                        builder: (context, constraints) {
                          final cols = constraints.maxWidth >= 560 ? 4 : 2;
                          const gap = 8.0;
                          final tileWidth =
                              (constraints.maxWidth - gap * (cols - 1)) / cols;
                          return Wrap(
                            spacing: gap,
                            runSpacing: gap,
                            children: [
                              for (final kpi in kpis)
                                SizedBox(
                                  width: tileWidth,
                                  child: Container(
                                    key: kpi.$1,
                                    padding: const EdgeInsets.all(11),
                                    decoration: BoxDecoration(
                                      color: isDark
                                          ? AppColors.darkCard
                                          : AppColors.lightBg,
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(
                                        color: isDark
                                            ? AppColors.darkBorder
                                            : AppColors.lightBorder,
                                      ),
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Row(
                                          children: [
                                            Icon(
                                              kpi.$5,
                                              size: 16,
                                              color: kpi.$4,
                                            ),
                                            const SizedBox(width: 5),
                                            Expanded(
                                              child: Text(
                                                kpi.$2,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.w600,
                                                  color: mutedFg,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 6),
                                        Text(
                                          '${kpi.$3}',
                                          style: TextStyle(
                                            fontSize: 21,
                                            fontWeight: FontWeight.w800,
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
                                            color: kpi.$4,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                            ],
                          );
                        },
                      ),
                      if (approvals.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        Text(
                          s.t('즉시 승인 필요', 'Pending Approvals'),
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: amberFg,
                          ),
                        ),
                        const SizedBox(height: 4),
                        for (final approval in approvals.take(5))
                          ListTile(
                            key: ValueKey('brief-jump-approval-${approval.id}'),
                            contentPadding: EdgeInsets.zero,
                            minTileHeight: 52,
                            leading: Icon(
                              Icons.verified_user_outlined,
                              color: amberFg,
                              size: 20,
                            ),
                            title: Text(
                              approval.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            subtitle: Text(
                              approval.requesterAlias.isNotEmpty
                                  ? approval.requesterAlias
                                  : approval.requesterId,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: mutedFg),
                            ),
                            trailing: Icon(
                              Icons.chevron_right_rounded,
                              size: 18,
                              color: mutedFg,
                            ),
                            onTap: () {
                              final targetRoom =
                                  approval.sourceRoomId.trim().isNotEmpty
                                  ? approval.sourceRoomId.trim()
                                  : 'direct:${approval.requesterId}';
                              Navigator.of(context).pop(
                                _OpenRoomSheetAction(
                                  targetRoom,
                                  jumpMessageId: approval.sourceMessageId,
                                ),
                              );
                            },
                          ),
                      ],
                      if (highTasks.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        Text(
                          s.t('긴급 진행 업무', 'High-Priority Tasks'),
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: roseFg,
                          ),
                        ),
                        const SizedBox(height: 4),
                        for (final task in highTasks.take(5))
                          ListTile(
                            key: ValueKey('brief-jump-task-${task.id}'),
                            contentPadding: EdgeInsets.zero,
                            minTileHeight: 52,
                            leading: Icon(
                              Icons.view_kanban_outlined,
                              color: roseFg,
                              size: 20,
                            ),
                            title: Text(
                              '#${task.id} ${task.title}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            subtitle: Text(
                              normalizeTaskStatus(task.status),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: mutedFg),
                            ),
                            trailing: Icon(
                              Icons.chevron_right_rounded,
                              size: 18,
                              color: mutedFg,
                            ),
                            onTap: () => Navigator.of(context).pop(
                              const _OpenTabSheetAction(1),
                            ),
                          ),
                      ],
                      if (needsYouRooms.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        Text(
                          s.t('확인이 필요한 대화방', 'Needs-You Rooms'),
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: accentFg,
                          ),
                        ),
                        const SizedBox(height: 4),
                        for (final rid in needsYouRooms.take(5))
                          ListTile(
                            key: ValueKey('brief-jump-room-$rid'),
                            contentPadding: EdgeInsets.zero,
                            minTileHeight: 52,
                            leading: Icon(
                              Icons.chat_bubble_outline_rounded,
                              color: accentFg,
                              size: 20,
                            ),
                            title: Text(
                              c.roomTitle(rid),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            subtitle: Text(
                              c.latestMessageForRoom(rid)?.text.trim() ?? rid,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: mutedFg),
                            ),
                            trailing: Icon(
                              Icons.chevron_right_rounded,
                              size: 18,
                              color: mutedFg,
                            ),
                            onTap: () => Navigator.of(context).pop(
                              _OpenRoomSheetAction(rid),
                            ),
                          ),
                      ],
                      if (approvals.isEmpty &&
                          highTasks.isEmpty &&
                          needsYouRooms.isEmpty) ...[
                        const SizedBox(height: 24),
                        Center(
                          child: Column(
                            children: [
                              Icon(
                                Icons.check_circle_outline_rounded,
                                size: 32,
                                color: emeraldFg,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                s.t(
                                  '지금 바로 처리할 긴급 항목이 없습니다.',
                                  'All clear — no urgent items right now.',
                                ),
                                textAlign: TextAlign.center,
                                style: TextStyle(color: mutedFg),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _CommandEntry {
  const _CommandEntry({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.action,
    required this.keywords,
  });

  final String id;
  final String title;
  final String subtitle;
  final IconData icon;
  final _HomeSheetAction action;
  final String keywords;
}

class _CommandPaletteSheet extends StatefulWidget {
  const _CommandPaletteSheet({required this.controller});

  final HubController controller;

  @override
  State<_CommandPaletteSheet> createState() => _CommandPaletteSheetState();
}

class _CommandPaletteSheetState extends State<_CommandPaletteSheet> {
  final TextEditingController _queryCtrl = TextEditingController();
  List<String> _recentIds = const <String>[];

  @override
  void initState() {
    super.initState();
    _loadRecent();
  }

  @override
  void dispose() {
    _queryCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadRecent() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(kCommandRecentPrefKey) ?? const [];
      if (!mounted) return;
      setState(() => _recentIds = saved.take(5).toList(growable: false));
    } catch (_) {}
  }

  Future<void> _recordAndExecute(_CommandEntry entry) async {
    final next = <String>[
      entry.id,
      for (final id in _recentIds)
        if (id != entry.id) id,
    ].take(5).toList(growable: false);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(kCommandRecentPrefKey, next);
    } catch (_) {}
    if (!mounted) return;
    Navigator.of(context).pop(entry.action);
  }

  List<_CommandEntry> _buildAllCommands(AppStrings s) {
    final c = widget.controller;
    final items = <_CommandEntry>[
      _CommandEntry(
        id: 'cmd:new_task',
        title: s.t('새 업무 만들기', 'New Task'),
        subtitle: s.t('빠른 업무 등록 대화상자 열기', 'Open quick task composer'),
        icon: Icons.add_task_rounded,
        action: const _OpenQuickTaskSheetAction(),
        keywords: 'new task create board 새 업무 등록',
      ),
      _CommandEntry(
        id: 'cmd:global_search',
        title: s.t('전체 검색', 'Global Search'),
        subtitle: s.t('대화방·메시지·업무·봇 검색', 'Search rooms, messages, tasks, bots'),
        icon: Icons.search_rounded,
        action: const _OpenNestedSheetAction('search'),
        keywords: 'global search find 전체 검색',
      ),
      _CommandEntry(
        id: 'cmd:activity',
        title: s.t('활동 및 알림 센터', 'Activity Center'),
        subtitle: s.t('승인 대기·최근 업무·활성 방', 'Approvals, recent tasks, active rooms'),
        icon: Icons.notifications_active_outlined,
        action: const _OpenNestedSheetAction('activity'),
        keywords: 'activity notifications alerts 활동 알림',
      ),
      _CommandEntry(
        id: 'cmd:today_brief',
        title: s.t('오늘의 브리핑', 'Today Brief'),
        subtitle: s.t('핵심 KPI 및 즉시 점프 요약', 'Live KPIs and quick jumps'),
        icon: Icons.today_rounded,
        action: const _OpenNestedSheetAction('brief'),
        keywords: 'today brief executive summary 오늘 브리핑',
      ),
      _CommandEntry(
        id: 'cmd:switch_hub',
        title: s.t('허브 빠른 전환', 'Switch Hub'),
        subtitle: s.t('저장된 허브 간 1탭 전환', '1-tap switch between saved hubs'),
        icon: Icons.swap_horiz_rounded,
        action: const _OpenNestedSheetAction('hub_switcher'),
        keywords: 'switch hub server 허브 전환',
      ),
      _CommandEntry(
        id: 'cmd:toggle_theme',
        title: s.t('화면 테마 전환 (다크/라이트)', 'Toggle Theme (Dark/Light)'),
        subtitle: c.themeMode == ThemeMode.dark
            ? s.t('현재 다크 모드 → 라이트 모드로 전환', 'Currently Dark → Switch to Light')
            : s.t('현재 라이트 모드 → 다크 모드로 전환', 'Currently Light → Switch to Dark'),
        icon: c.themeMode == ThemeMode.dark
            ? Icons.light_mode_outlined
            : Icons.dark_mode_outlined,
        action: const _ToggleThemeSheetAction(),
        keywords: 'toggle theme dark light mode 테마 다크 라이트',
      ),
    ];

    for (final rid in c.allRoomIds) {
      if (rid == 'history') continue;
      final title = c.roomTitle(rid);
      items.add(
        _CommandEntry(
          id: 'room:$rid',
          title: title,
          subtitle: s.t('대화방 열기 · $rid', 'Open room · $rid'),
          icon: rid.startsWith('direct:')
              ? Icons.chat_bubble_outline_rounded
              : Icons.forum_outlined,
          action: _OpenRoomSheetAction(rid),
          keywords: 'room chat $rid $title 대화방',
        ),
      );
    }

    for (final bot in c.botPeers) {
      items.add(
        _CommandEntry(
          id: 'bot:${bot.id}',
          title: bot.label,
          subtitle: bot.isOnline
              ? s.t('봇 1:1 대화 · 온라인', 'Direct bot chat · Online')
              : s.t('봇 1:1 대화 · 오프라인', 'Direct bot chat · Offline'),
          icon: Icons.smart_toy_outlined,
          action: _OpenRoomSheetAction('direct:${bot.id}'),
          keywords: 'bot peer ${bot.id} ${bot.label} ${bot.summary} 봇',
        ),
      );
    }
    return items;
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = AppStrings.of(context, c);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final mutedFg = cs.onSurface.withValues(alpha: isDark ? 0.74 : 0.70);
    final query = _queryCtrl.text.trim().toLowerCase();
    final allCommands = _buildAllCommands(s);
    final byId = <String, _CommandEntry>{for (final e in allCommands) e.id: e};

    final recentEntries = query.isEmpty
        ? _recentIds.map((id) => byId[id]).whereType<_CommandEntry>().toList()
        : const <_CommandEntry>[];
    final filtered = query.isEmpty
        ? allCommands
        : allCommands.where((e) {
            final hay = '${e.title} ${e.subtitle} ${e.keywords}'.toLowerCase();
            return hay.contains(query);
          }).toList();

    final maxHeight = MediaQuery.sizeOf(context).height * 0.84;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SizedBox(
        key: const ValueKey('command-palette-sheet'),
        height: maxHeight,
        child: SafeArea(
          top: false,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 6, 4),
                child: Row(
                  children: [
                    Icon(Icons.bolt_rounded, size: 20, color: accentFg),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        s.t('빠른 명령 (Cmd+K)', 'Quick Actions (Cmd+K)'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: s.t('닫기', 'Close'),
                      child: IconButton(
                        key: const ValueKey('command-palette-close-btn'),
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
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                child: TextField(
                  key: const ValueKey('command-palette-input'),
                  controller: _queryCtrl,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    hintText: s.t(
                      '명령, 대화방, 봇 검색…',
                      'Search actions, rooms, bots…',
                    ),
                    prefixIcon: const Icon(Icons.bolt_rounded, size: 19),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    suffixIcon: _queryCtrl.text.isNotEmpty
                        ? IconButton(
                            style: IconButton.styleFrom(
                              minimumSize: const Size(48, 48),
                              visualDensity: VisualDensity.standard,
                            ),
                            tooltip: s.t('지우기', 'Clear'),
                            icon: const Icon(Icons.clear_rounded, size: 18),
                            onPressed: () {
                              _queryCtrl.clear();
                              setState(() {});
                            },
                          )
                        : null,
                  ),
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: filtered.isEmpty
                    ? Center(
                        child: Text(
                          s.t('일치하는 명령이 없습니다.', 'No matching commands.'),
                          style: TextStyle(color: mutedFg),
                        ),
                      )
                    : ListView(
                        padding: const EdgeInsets.only(bottom: 16),
                        children: [
                          if (recentEntries.isNotEmpty) ...[
                            Padding(
                              key: const ValueKey('command-recent-section'),
                              padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                              child: Text(
                                s.t('최근 실행', 'Recent'),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: accentFg,
                                ),
                              ),
                            ),
                            for (final entry in recentEntries)
                              ListTile(
                                key: ValueKey('command-recent-${entry.id}'),
                                minTileHeight: 52,
                                leading: Icon(
                                  Icons.history_rounded,
                                  size: 20,
                                  color: accentFg,
                                ),
                                title: Text(
                                  entry.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: Text(
                                  entry.subtitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: mutedFg,
                                  ),
                                ),
                                onTap: () => _recordAndExecute(entry),
                              ),
                            const Divider(height: 1),
                          ],
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                            child: Text(
                              s.t('명령 · 이동', 'Actions & Navigation'),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: mutedFg,
                              ),
                            ),
                          ),
                          for (final entry in filtered)
                            ListTile(
                              key: ValueKey('command-item-${entry.id}'),
                              minTileHeight: 52,
                              leading: Icon(
                                entry.icon,
                                size: 20,
                                color: accentFg,
                              ),
                              title: Text(
                                entry.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              subtitle: Text(
                                entry.subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12, color: mutedFg),
                              ),
                              trailing: Icon(
                                Icons.chevron_right_rounded,
                                size: 18,
                                color: mutedFg,
                              ),
                              onTap: () => _recordAndExecute(entry),
                            ),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _QuickCreateTaskDialog extends StatefulWidget {
  const _QuickCreateTaskDialog({required this.controller});

  final HubController controller;

  @override
  State<_QuickCreateTaskDialog> createState() => _QuickCreateTaskDialogState();
}

class _QuickCreateTaskDialogState extends State<_QuickCreateTaskDialog> {
  final TextEditingController _titleCtrl = TextEditingController();
  final TextEditingController _descCtrl = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _titleCtrl.dispose();
    _descCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final title = _titleCtrl.text.trim();
    if (title.isEmpty || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.controller.createTask(
        title: title,
        description: _descCtrl.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final roseFg = isDark ? AppColors.rose : AppColors.roseLightText;
    return AlertDialog(
      key: const ValueKey('home-quick-task-dialog'),
      title: Text(
        s.t('빠른 업무 만들기', 'Quick New Task'),
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('home-quick-task-title'),
              controller: _titleCtrl,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: s.t('업무 제목', 'Task title'),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('home-quick-task-desc'),
              controller: _descCtrl,
              maxLines: 3,
              minLines: 2,
              decoration: InputDecoration(
                labelText: s.t('설명 (선택)', 'Description (optional)'),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(fontSize: 12, color: roseFg)),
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
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: Text(s.t('취소', 'Cancel')),
        ),
        FilledButton(
          key: const ValueKey('home-quick-task-submit'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: _saving || _titleCtrl.text.trim().isEmpty ? null : _submit,
          child: Text(s.t('등록', 'Create')),
        ),
      ],
    );
  }
}
