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

  Future<void> _openGlobalSearchSheet() async {
    final action = await showModalBottomSheet<_GlobalSearchAction>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _GlobalSearchSheet(controller: widget.controller),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _OpenRoomSearchAction(:final roomId, :final jumpMessageId):
        if (jumpMessageId != null && jumpMessageId > 0) {
          widget.controller.setPendingJumpMessage(roomId, jumpMessageId);
        }
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ChatRoomScreen(
              controller: widget.controller,
              roomId: roomId,
            ),
          ),
        );
      case _OpenBoardSearchAction():
        _hasExplicitTabOverride = true;
        setState(() => _tabIndex = 1);
    }
  }

  Future<void> _openActivityCenterSheet() async {
    final action = await showModalBottomSheet<_ActivityCenterAction>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ActivityCenterSheet(controller: widget.controller),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _OpenRoomActivityAction(:final roomId, :final jumpMessageId):
        if (jumpMessageId != null && jumpMessageId > 0) {
          widget.controller.setPendingJumpMessage(roomId, jumpMessageId);
        }
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ChatRoomScreen(
              controller: widget.controller,
              roomId: roomId,
            ),
          ),
        );
      case _OpenBoardActivityAction():
        _hasExplicitTabOverride = true;
        setState(() => _tabIndex = 1);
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
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: isDark
                      ? AppColors.darkMuted
                      : AppColors.slateLightText,
                ),
              ),
          ],
        ),
        actions: [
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
              ),
              tooltip: s.t('전체 검색', 'Global search'),
              icon: const Icon(Icons.search_rounded),
              onPressed: _openGlobalSearchSheet,
            ),
          ),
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
          onDestinationSelected: (i) {
            _hasExplicitTabOverride = true;
            setState(() => _tabIndex = i);
          },
          destinations: [
            NavigationDestination(
              icon: Badge(
                isLabelVisible: c.totalUnreadCount > 0,
                backgroundColor: isDark
                    ? AppColors.unreadBadgeDarkBg
                    : AppColors.roseLightText,
                textColor: AppColors.unreadBadgeDarkFg,
                label: Text('${c.totalUnreadCount}'),
                child: const Icon(Icons.chat_bubble_outline_rounded),
              ),
              selectedIcon: Badge(
                isLabelVisible: c.totalUnreadCount > 0,
                backgroundColor: isDark
                    ? AppColors.unreadBadgeDarkBg
                    : AppColors.roseLightText,
                textColor: AppColors.unreadBadgeDarkFg,
                label: Text('${c.totalUnreadCount}'),
                child: const Icon(Icons.chat_bubble_rounded),
              ),
              label: s.t('대화방', 'Chats'),
            ),
            NavigationDestination(
              icon: Badge(
                isLabelVisible: c.reviewTaskCount > 0,
                backgroundColor: isDark
                    ? AppColors.unreadBadgeDarkBg
                    : AppColors.roseLightText,
                textColor: AppColors.unreadBadgeDarkFg,
                label: Text('${c.reviewTaskCount}'),
                child: const Icon(Icons.view_kanban_outlined),
              ),
              selectedIcon: Badge(
                isLabelVisible: c.reviewTaskCount > 0,
                backgroundColor: isDark
                    ? AppColors.unreadBadgeDarkBg
                    : AppColors.roseLightText,
                textColor: AppColors.unreadBadgeDarkFg,
                label: Text('${c.reviewTaskCount}'),
                child: const Icon(Icons.view_kanban),
              ),
              label: s.t('현황판', 'Board'),
            ),
            NavigationDestination(
              icon: Badge(
                isLabelVisible: c.onlineBots.isNotEmpty,
                backgroundColor: isDark
                    ? AppColors.emerald
                    : AppColors.emeraldLightText,
                textColor: isDark ? AppColors.darkBg : Colors.white,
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

sealed class _GlobalSearchAction {
  const _GlobalSearchAction();
}

class _OpenRoomSearchAction extends _GlobalSearchAction {
  const _OpenRoomSearchAction(this.roomId, {this.jumpMessageId});

  final String roomId;
  final int? jumpMessageId;
}

class _OpenBoardSearchAction extends _GlobalSearchAction {
  const _OpenBoardSearchAction(this.taskId);

  final int taskId;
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
    return c.peers.where((p) {
      if (p.isHuman || p.isHost) return false;
      if (query.isEmpty) return true;
      final hay =
          '${p.label} ${p.id} ${p.alias ?? ''} ${p.displayName ?? ''} ${p.agentName ?? ''} ${p.summary} ${p.role ?? ''} ${p.status}'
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
                                  _OpenRoomSearchAction(rid),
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
                                  _OpenRoomSearchAction(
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
                                  _OpenBoardSearchAction(task.id),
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
                                  _OpenRoomSearchAction('direct:${peer.id}'),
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

sealed class _ActivityCenterAction {
  const _ActivityCenterAction();
}

class _OpenRoomActivityAction extends _ActivityCenterAction {
  const _OpenRoomActivityAction(this.roomId, {this.jumpMessageId});

  final String roomId;
  final int? jumpMessageId;
}

class _OpenBoardActivityAction extends _ActivityCenterAction {
  const _OpenBoardActivityAction(this.taskId);

  final int taskId;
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
                                        _OpenRoomActivityAction(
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
                                      _OpenBoardActivityAction(task.id),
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
                                          _OpenRoomActivityAction(rid),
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
