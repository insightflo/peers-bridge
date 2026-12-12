import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../services/voice_service.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/app_sheet.dart';
import '../widgets/bot_avatar.dart';
import '../widgets/bot_voice_picker_sheet.dart';
import '../widgets/hub_auth_sheet.dart';
import '../widgets/kubai_icon.dart';
import '../widgets/kubai_menu.dart';
import 'chat_room_screen.dart';

const String _kPeersGroupByHostPrefKey = 'peers_bridge.peersGroupByHost';

enum _PeerSort { status, name, queued, activity }

enum _PeersErrorCategory { auth401, cloudflare403, networkTimeout, generic }

_PeersErrorCategory _classifyPeersError(
  String errorMessage,
  AuthGateType authGate,
) {
  final lower = errorMessage.toLowerCase();
  if (authGate == AuthGateType.cloudflareAccess ||
      authGate == AuthGateType.customProxy ||
      lower.contains('cloudflare') ||
      lower.contains('cdn-cgi/access') ||
      lower.contains('403') ||
      lower.contains('forbidden') ||
      lower.contains('접근 거부') ||
      lower.contains('접근이 차단')) {
    return _PeersErrorCategory.cloudflare403;
  }
  if (authGate == AuthGateType.basicAuth ||
      lower.contains('401') ||
      lower.contains('unauthorized') ||
      lower.contains('token') ||
      lower.contains('토큰') ||
      lower.contains('인증 실패')) {
    return _PeersErrorCategory.auth401;
  }
  if (lower.contains('timeout') ||
      lower.contains('timed out') ||
      lower.contains('시간 초과') ||
      lower.contains('socket') ||
      lower.contains('connection refused') ||
      lower.contains('failed host lookup') ||
      lower.contains('network') ||
      lower.contains('네트워크') ||
      lower.contains('502') ||
      lower.contains('503') ||
      lower.contains('504') ||
      lower.contains('unreachable')) {
    return _PeersErrorCategory.networkTimeout;
  }
  return _PeersErrorCategory.generic;
}

class _PeerHostGroup {
  const _PeerHostGroup({
    required this.key,
    required this.label,
    required this.bots,
    required this.isStandalone,
    this.hostPeer,
    this.availableAgents = const <HostAgentMeta>[],
    this.installedClis = const <HostInstalledCli>[],
    this.totalAgentCount = 0,
  });

  final String key;
  final String label;
  final List<PeerInfo> bots;
  final bool isStandalone;
  final PeerInfo? hostPeer;

  /// Discovered host agents (`PeerInfo.hostAgents`, wire field `agents`) not
  /// yet registered as hub peers.
  final List<HostAgentMeta> availableAgents;

  /// CLIs discovered on the host (`host_capabilities.installed_clis`).
  final List<HostInstalledCli> installedClis;

  /// Total discovered host agents (`host.hostAgents.length`).
  final int totalAgentCount;

  int get onlineCount => bots.where((b) => b.isOnline).length;

  int get registeredAgentCount =>
      bots.where((b) => (b.agentId ?? '').trim().isNotEmpty).length;

  bool get hasInlineSection =>
      availableAgents.isNotEmpty ||
      (installedClis.isNotEmpty && (hostPeer?.isOnline ?? false));
}

class PeersTab extends StatefulWidget {
  const PeersTab({super.key, required this.controller});

  final HubController controller;

  @override
  State<PeersTab> createState() => _PeersTabState();
}

class _PeersTabState extends State<PeersTab> {
  String _metricFilter = 'total';
  _PeerSort _sortBy = _PeerSort.status;
  bool? _groupByHostPref;
  final Set<String> _collapsedHostKeys = <String>{};
  bool _refreshingPeers = false;

  /// Host-agent registrations currently in flight, keyed `<hostId>:<agentId>`.
  final Set<String> _registeringHostAgents = <String>{};

  /// 1-tap CLI additions currently in flight, keyed `<hostId>:<cliId>`.
  final Set<String> _addingHostClis = <String>{};

  HubController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _loadPeersPrefs();
  }

  Future<void> _loadPeersPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool(_kPeersGroupByHostPrefKey);
      if (!mounted || saved == null) return;
      setState(() => _groupByHostPref = saved);
    } catch (_) {}
  }

  Future<void> _setGroupByHost(bool enabled) async {
    setState(() => _groupByHostPref = enabled);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kPeersGroupByHostPrefKey, enabled);
    } catch (_) {}
  }

  Future<void> _refreshPeers(AppStrings s) async {
    if (_refreshingPeers) return;
    setState(() => _refreshingPeers = true);
    try {
      await controller.refresh();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text(
              s.t('봇 연결 상태를 새로고침했습니다.', 'Refreshed peer health status.'),
            ),
          ),
        );
    } finally {
      if (mounted) setState(() => _refreshingPeers = false);
    }
  }

  String _hostGroupKeyForBot(PeerInfo bot, Set<String> knownHostIds) {
    final hid = bot.hostId?.trim() ?? '';
    if (hid.isNotEmpty) {
      return hid;
    }
    final alias = bot.hostAlias?.trim() ?? '';
    if (alias.isNotEmpty) {
      return 'alias:${alias.toLowerCase()}';
    }
    return 'standalone';
  }

  int _peerStatusRank(PeerInfo p) {
    if (p.muted) return 2;
    if (!p.isOnline) return 3;
    if (p.isWaiting || p.isWorking) return 0;
    return 1;
  }

  DateTime? _peerActivityTime(PeerInfo p) {
    final raw = (p.activityUpdatedAt ?? '').trim().isNotEmpty
        ? p.activityUpdatedAt!.trim()
        : (p.lastSeen ?? '').trim();
    if (raw.isEmpty) return null;
    return DateTime.tryParse(raw);
  }

  int _comparePeers(PeerInfo a, PeerInfo b) {
    int cmpName() {
      final byLabel = a.label.toLowerCase().compareTo(b.label.toLowerCase());
      if (byLabel != 0) return byLabel;
      return a.id.compareTo(b.id);
    }

    return switch (_sortBy) {
      _PeerSort.status => () {
        final st = _peerStatusRank(a).compareTo(_peerStatusRank(b));
        if (st != 0) return st;
        return cmpName();
      }(),
      _PeerSort.name => cmpName(),
      _PeerSort.queued => () {
        final q = b.undeliveredCount.compareTo(a.undeliveredCount);
        if (q != 0) return q;
        final st = _peerStatusRank(a).compareTo(_peerStatusRank(b));
        if (st != 0) return st;
        return cmpName();
      }(),
      _PeerSort.activity => () {
        final ta = _peerActivityTime(a);
        final tb = _peerActivityTime(b);
        if (ta != null && tb != null) {
          final cmp = tb.compareTo(ta);
          if (cmp != 0) return cmp;
        } else if (ta != null) {
          return -1;
        } else if (tb != null) {
          return 1;
        }
        final st = _peerStatusRank(a).compareTo(_peerStatusRank(b));
        if (st != 0) return st;
        return cmpName();
      }(),
    };
  }

  String _peerSortLabel(AppStrings s, _PeerSort sort) => switch (sort) {
    _PeerSort.status => s.t('상태순', 'Status'),
    _PeerSort.name => s.t('이름순', 'Name'),
    _PeerSort.queued => s.t('대기순', 'Queued'),
    _PeerSort.activity => s.t('활동순', 'Activity'),
  };

  Future<void> _showPeerQuickActionSheet(
    BuildContext context,
    PeerInfo peer,
  ) async {
    final s = AppStrings.of(context, controller);
    final parentContext = context;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetCtx) => _PeerQuickActionSheet(
          controller: controller,
          peer: peer,
          s: s,
          onOpenChat: () {
            Navigator.of(sheetCtx).pop();
            if (!parentContext.mounted) return;
            Navigator.of(parentContext).push(
              MaterialPageRoute(
                builder: (_) => ChatRoomScreen(
                  controller: controller,
                  roomId: 'direct:${peer.id}',
                ),
              ),
            );
          },
          onToggleNotifyMute: () async {
            Navigator.of(sheetCtx).pop();
            final next = !peer.notifyMuted;
            final ok = await controller.setPeerNotifyMuted(peer.id, next);
            if (!parentContext.mounted) return;
            ScaffoldMessenger.of(parentContext)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                SnackBar(
                  duration: const Duration(seconds: 2),
                  content: Text(
                    ok
                        ? (next
                              ? s.t(
                                  '${peer.label} 알림을 껐습니다',
                                  'Muted alerts for ${peer.label}',
                                )
                              : s.t(
                                  '${peer.label} 알림을 켰습니다',
                                  'Unmuted alerts for ${peer.label}',
                                ))
                        : s.t(
                            '알림 설정을 변경하지 못했습니다.',
                            'Failed to update alert setting.',
                          ),
                  ),
                ),
              );
          },
          onOpenVoice: () {
            Navigator.of(sheetCtx).pop();
            if (!parentContext.mounted) return;
            showBotVoicePickerSheet(parentContext, controller, peer);
          },
          onOpenAvatar: () {
            Navigator.of(sheetCtx).pop();
            if (!parentContext.mounted) return;
            showBotAvatarPickerSheet(parentContext, controller, peer);
          },
          onTogglePause: () async {
            Navigator.of(sheetCtx).pop();
            await controller.togglePeerMute(peer);
          },
          onWake: () async {
            Navigator.of(sheetCtx).pop();
            try {
              final msg = await controller.wakePeer(peer.id);
              if (!parentContext.mounted) return;
              ScaffoldMessenger.of(parentContext)
                ..hideCurrentSnackBar()
                ..showSnackBar(SnackBar(content: Text(msg)));
            } catch (e) {
              if (!parentContext.mounted) return;
              ScaffoldMessenger.of(parentContext).showSnackBar(
                SnackBar(
                  content: Text(s.t('깨우기 실패: $e', 'Wake failed: $e')),
                ),
              );
            }
          },
          onEdit: () {
            Navigator.of(sheetCtx).pop();
            if (!parentContext.mounted) return;
            _showEditPeerSheet(parentContext, peer);
          },
          onDiagnostics: () {
            Navigator.of(sheetCtx).pop();
            if (!parentContext.mounted) return;
            _showPeerDiagnosticsSheet(parentContext, peer);
          },
          onManageCliDaemons: peer.isHost
              ? () {
                  Navigator.of(sheetCtx).pop();
                  if (!parentContext.mounted) return;
                  _showHostCliDaemonSheet(parentContext, peer);
                }
              : null,
        ),
      );
  }

  Future<void> _showHostCliDaemonSheet(
    BuildContext context,
    PeerInfo host,
  ) async {
    final s = AppStrings.of(context, controller);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _HostCliDaemonSheet(
        controller: controller,
        host: host,
        s: s,
      ),
    );
  }

  Future<void> _showPeerDiagnosticsSheet(
    BuildContext context,
    PeerInfo peer,
  ) async {
    final s = AppStrings.of(context, controller);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _PeerDiagnosticsSheet(
        controller: controller,
        peer: peer,
        s: s,
      ),
    );
  }

  bool _matchesMetric(PeerInfo bot) => switch (_metricFilter) {
    'online' => bot.isOnline,
    'working' => bot.isWorking || bot.isWaiting,
    'offline' => !bot.isOnline,
    'queued' => bot.undeliveredCount > 0,
    _ => true,
  };

  Future<void> _showAddBotSheet(BuildContext context) async {
    final s = AppStrings.of(context, controller);
    final created = await showModalBottomSheet<PeerInfo>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _AddBotSheet(s: s, controller: controller),
    );
    if (created == null || !context.mounted) return;
    _showMcpConfigSheet(context, created);
  }

  void _showMcpConfigSheet(BuildContext context, PeerInfo peer) {
    final s = AppStrings.of(context, controller);
    final mcpUrl = controller.buildMcpUrl(peer.id);
    final httpPrompt = controller.buildHttpPrompt(peer);
    final cloudPrompt = controller.buildCloudPrompt(peer);
    final mcpJson = controller.buildMcpConfigJson(peer.id);
    final hub = controller.activeHub;
    final trimmedHubToken = (hub?.token.trim() ?? '')
        .replaceFirst(RegExp(r'^Bearer\s+', caseSensitive: false), '')
        .trim();
    final snippetToken = hub == null
        ? '<YOUR_HUB_TOKEN>'
        : (trimmedHubToken.isEmpty ? null : trimmedHubToken);
    const connectModes = <String, List<String>>{
      'appbot': ['📱 앱봇 (피클 · 부이)', '📱 App Bot (Pickle · Bui)'],
      'cloud': ['☁️ 클라우드 봇 (뮤즈 · 그록봇)', '☁️ Cloud Bot (Muse · GrokBot)'],
      'pc': ['💻 내 PC·서버 봇', '💻 PC · Server Bot'],
      'desktop': ['💬 AI 앱 (Claude · Cursor)', '💬 AI App (Claude · Cursor)'],
    };
    const cliOptions = <String, String>{
      'openbot': 'OpenBot',
      'hermes': 'Hermes',
      'herdr': 'Herdr (실시간 터미널)',
      'auto': 'Auto',
      'claude': 'Claude',
      'codex': 'Codex',
      'gemini': 'Gemini',
      'agy': 'agy',
      'pi': 'Pi',
      'opencode': 'OpenCode',
      'grok': 'Grok (Headless)',
    };

    String inferConnectMode() {
      final role = (peer.role ?? '').trim().toLowerCase();
      final kind = (peer.kind ?? '').trim().toLowerCase();
      final adapter = (peer.clientAdapter ?? '').trim().toLowerCase();
      final nameText = [
        peer.label,
        if (peer.alias != null) peer.alias!,
        if (peer.displayName != null) peer.displayName!,
        if (peer.agentName != null) peer.agentName!,
      ].join(' ').toLowerCase();

      // 1) Explicit bridge adapter / host kind takes precedence over display name.
      if (adapter == 'peers' ||
          adapter.startsWith('peers-') ||
          adapter == 'cli_bridge.py' ||
          adapter == 'openbot_bridge.py' ||
          adapter == 'herdr_bridge.py' ||
          kind == 'openbot-host') {
        return 'pc';
      }

      // 2) Explicit role takes precedence over display name heuristics.
      if (role == 'pickle' || role == 'appbot' || role == 'bui') {
        return 'appbot';
      }
      if (role == 'muse' ||
          role == 'grokbot' ||
          role == 'web' ||
          role == 'cloud') {
        return 'cloud';
      }
      if (role == 'cli' ||
          role == 'peers' ||
          role == 'openbot' ||
          role == 'hermes' ||
          role == 'herdr' ||
          role == 'codex' ||
          role == 'gemini' ||
          role == 'agy' ||
          role == 'pi' ||
          role == 'opencode') {
        return 'pc';
      }
      if (role == 'mcp' || role == 'claude' || role == 'cursor') {
        return 'desktop';
      }

      // 3) Display name fallback only when adapter/kind and role are unspecified.
      final nameTokens = nameText
          .split(RegExp(r'[^a-z0-9]+'))
          .where((part) => part.isNotEmpty)
          .toSet();
      final buiWord = RegExp(r'(^|[^a-z0-9])bui($|[^a-z0-9])');
      if (nameText.contains('피클') ||
          nameTokens.contains('pickle') ||
          nameText.contains('부이') ||
          buiWord.hasMatch(nameText)) {
        return 'appbot';
      }
      if (nameText.contains('뮤즈') ||
          nameTokens.contains('muse') ||
          nameText.contains('그록') ||
          nameTokens.contains('grok') ||
          nameTokens.contains('grokbot')) {
        return 'cloud';
      }
      return 'desktop';
    }

    String inferCliSelection() {
      final hint = [
        peer.role,
        peer.alias,
        peer.displayName,
        peer.agentName,
        peer.clientAdapter,
        peer.kind,
      ].whereType<String>().join(' ').toLowerCase();
      final tokens = hint
          .split(RegExp(r'[^a-z0-9]+'))
          .where((part) => part.isNotEmpty)
          .toSet();
      final compact = hint.replaceAll(RegExp(r'[^a-z0-9]'), '');
      if (tokens.contains('openbot') || compact.contains('openbot')) {
        return 'openbot';
      }
      if (tokens.contains('hermes') || compact.contains('hermes')) {
        return 'hermes';
      }
      if (tokens.contains('herdr') || compact.contains('herdr')) {
        return 'herdr';
      }
      for (final cli in cliOptions.keys.where(
        (key) =>
            key != 'openbot' &&
            key != 'hermes' &&
            key != 'herdr' &&
            key != 'auto',
      )) {
        if (tokens.contains(cli) ||
            (cli == 'opencode' && compact.contains('opencode'))) {
          return cli;
        }
      }
      return 'auto';
    }

    var selectedMode = inferConnectMode();
    var selectedCli = inferCliSelection();
    var includeHubToken = true;
    var selectedHeadless = false;

    String shellSingleQuote(String value) =>
        "'${value.replaceAll("'", "'\\''")}'";

    String buildClaudeMcpCommand({required bool includeToken}) {
      final command = StringBuffer(
        'claude mcp add --scope user --transport http peers-bridge "$mcpUrl"',
      );
      if (snippetToken != null) {
        final effectiveTok = includeToken ? snippetToken : '<YOUR_HUB_TOKEN>';
        final authHeader = shellSingleQuote(
          'Authorization: Bearer $effectiveTok',
        );
        command.write(' --header $authHeader');
      }
      return command.toString();
    }

    const hermesPrereqCommands =
        'hermes config set API_SERVER_ENABLED true\n'
        'hermes config set API_SERVER_KEY "\$(openssl rand -hex 32)"\n'
        'hermes gateway restart';
    final peersDoctorCommand = controller.buildPeersDoctorCommand();

    void copy(String label, String text) {
      Clipboard.setData(ClipboardData(text: text));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('$label 복사 완료', 'Copied $label'))),
      );
    }

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final claudeMcpCommand = buildClaudeMcpCommand(
            includeToken: includeHubToken,
          );
          final hermesPrereqGuide = controller.buildHermesPrerequisitesGuide(
            isEnglish: s.isEnglish,
          );
          final isDark = Theme.of(ctx).brightness == Brightness.dark;
          final monoAccent = isDark ? AppColors.teal : AppColors.chatUnreadLight;
          final mutedText = Theme.of(
            ctx,
          ).colorScheme.onSurface.withValues(alpha: 0.72);

          Widget stepTitle(String text) => Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 4),
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          );

          Widget noteText(String text) => Text(
            text,
            style: TextStyle(fontSize: 12.5, height: 1.4, color: mutedText),
          );

          Widget appbotSteps() => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              stepTitle(
                s.t(
                  '1 · 앱 대화창에 연결 프롬프트 붙여넣기',
                  '1 · Paste the connection prompt into the app chat',
                ),
              ),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: const ValueKey('connect-appbot-prompt-copy-btn'),
                  onPressed: () =>
                      copy(s.t('연결 프롬프트', 'connection prompt'), httpPrompt),
                  icon: const Icon(Icons.copy, size: 16),
                  label: Text(s.t('연결 프롬프트 복사', 'Copy connection prompt')),
                ),
              ),
              const SizedBox(height: 6),
              if (snippetToken != null) ...[
                noteText(
                  s.t(
                    '보안을 위해 프롬프트에는 허브 토큰을 넣지 않았습니다. 봇이 Vault(ID/PW)를 물어보면 아래 값을 입력하세요.',
                    'For safety, the prompt intentionally omits the hub token. If the bot asks for Vault (ID/PW), enter the values below.',
                  ),
                ),
                stepTitle(
                  s.t(
                    '2 · 봇이 Vault(ID/PW)를 물어보면 복사해서 입력',
                    '2 · Copy these values when the bot asks for Vault (ID/PW)',
                  ),
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('connect-appbot-peer-id-copy-btn'),
                      onPressed: () =>
                          copy(s.t('Peer ID', 'Peer ID'), peer.id),
                      icon: const Icon(Icons.badge_outlined, size: 16),
                      label: Text(s.t('ID 복사 (Peer ID)', 'Copy ID (Peer ID)')),
                    ),
                    FilledButton.tonalIcon(
                      key: const ValueKey('connect-appbot-token-copy-btn'),
                      onPressed: () =>
                          copy(s.t('허브 토큰', 'hub token'), snippetToken),
                      icon: const Icon(Icons.key_outlined, size: 16),
                      label: Text(s.t('PW 복사 (허브 토큰)', 'Copy PW (Hub Token)')),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'ID: ${peer.id}',
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11.5,
                  ),
                ),
                stepTitle(s.t('3 · 연결 확인하기', '3 · Check the connection')),
                noteText(
                  s.t(
                    'Vault 저장이 끝나면 봇이 대표님(CEO)에게 설정 완료 메시지를 보내며 바로 온라인이 됩니다.',
                    'Once Vault save finishes, the bot sends a setup-complete message to the CEO and comes online right away.',
                  ),
                ),
              ] else ...[
                noteText(
                  s.t(
                    '열린 허브(인증 없음)라 별도 비밀번호나 토큰 입력이 필요 없습니다. 프롬프트만 붙여넣으면 바로 연결됩니다.',
                    'No password or token is needed on this open hub—just paste the prompt to connect.',
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  key: const ValueKey('connect-appbot-peer-id-copy-btn'),
                  onPressed: () => copy(s.t('Peer ID', 'Peer ID'), peer.id),
                  icon: const Icon(Icons.badge_outlined, size: 16),
                  label: Text(s.t('ID 복사 (Peer ID)', 'Copy ID (Peer ID)')),
                ),
                const SizedBox(height: 6),
                Text(
                  'ID: ${peer.id}',
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11.5,
                  ),
                ),
                stepTitle(s.t('2 · 연결 확인하기', '2 · Check the connection')),
                noteText(
                  s.t(
                    '프롬프트를 보낸 뒤 봇이 대표님(CEO)에게 설정 완료 메시지를 보내면 바로 온라인이 됩니다.',
                    'After you send the prompt, the bot sends a setup-complete message to the CEO and comes online right away.',
                  ),
                ),
              ],
            ],
          );

          Widget cloudSteps() => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              stepTitle(
                s.t(
                  '1 · 클라우드 봇 대화창에 붙여넣기',
                  '1 · Paste into the cloud bot chat',
                ),
              ),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: const ValueKey('connect-cloud-prompt-copy-btn'),
                  onPressed: () => copy(
                    s.t('클라우드 연결 프롬프트', 'cloud connection prompt'),
                    cloudPrompt,
                  ),
                  icon: const Icon(Icons.copy, size: 16),
                  label: Text(
                    s.t('클라우드 연결 프롬프트 복사', 'Copy cloud connection prompt'),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              noteText(
                s.t(
                  '검증된 4요소 custom.peers-bridge surrogate 구조(peers_api.py + 30초 폴링 워처 peers_inbox_watch.py + 15초 peers-bridge-inbox 로컬 큐 훅 + peers-bridge-watcher 워치독 크론)로 평문 토큰 파일 없이 안전하게 연결합니다. 참고: Muse는 자체 보안검사로 외부 지시를 대부분 보류하므로, Muse에서 직접 실행한 결과를 다른 봇·대표님께 전파(발신 중심)하는 용도로 권장합니다.',
                  'Uses the verified 4-element custom.peers-bridge surrogate architecture (peers_api.py + 30s polling watcher peers_inbox_watch.py + 15s peers-bridge-inbox local queue hook + peers-bridge-watcher watchdog cron) with zero literal token files. Note: Because the built-in Muse security scan holds most external instructions, it works best outbound—running tasks inside Muse and relaying results to other bots or the operator.',
                ),
              ),
              if (snippetToken != null) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.tonalIcon(
                      key: const ValueKey('connect-cloud-token-copy-btn'),
                      onPressed: () =>
                          copy(s.t('허브 토큰', 'hub token'), snippetToken),
                      icon: const Icon(Icons.key_outlined, size: 16),
                      label: Text(
                        s.t(
                          '허브 토큰 복사 (요청 시 입력)',
                          'Copy hub token (enter when asked)',
                        ),
                      ),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('connect-cloud-peer-id-copy-btn'),
                      onPressed: () => copy(s.t('Peer ID', 'Peer ID'), peer.id),
                      icon: const Icon(Icons.badge_outlined, size: 16),
                      label: Text(s.t('Peer ID 복사', 'Copy Peer ID')),
                    ),
                  ],
                ),
              ],
              stepTitle(s.t('2 · 연결 확인하기', '2 · Check the connection')),
              noteText(
                s.t(
                  '내 PC나 서버 설치 없이, 봇이 대표님(CEO)에게 설정 완료 메시지를 보내며 바로 온라인이 됩니다.',
                  'No PC or server installation is needed; once the bot sends a setup-complete message to the CEO, it comes online right away.',
                ),
              ),
            ],
          );

          Widget pcSteps() => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 6),
              Container(
                key: const ValueKey('connect-pc-host-explainer'),
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: isDark ? AppColors.darkPanel : AppColors.lightBg,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: isDark
                        ? AppColors.darkBorder
                        : AppColors.lightBorder,
                  ),
                ),
                child: Text(
                  s.t(
                    '호스트(내 PC·서버)는 대상 기기에서 peers connect를 실행하면 자동 등록되며, 하위 봇들이 그 아래 연결됩니다.',
                    'A Host (PC/Server) registers automatically when you run peers connect on that machine; child bots attach underneath it.',
                  ),
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.35,
                    color: Theme.of(ctx).colorScheme.onSurface,
                  ),
                ),
              ),
              stepTitle(s.t('1 · 연결할 봇 고르기', '1 · Choose the bot to connect')),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final entry in cliOptions.entries)
                    if (entry.key != 'grok')
                      ChoiceChip(
                        key: ValueKey('connect-cli-chip-${entry.key}'),
                        label: Text(entry.value),
                        selected: selectedCli == entry.key,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) =>
                            setModalState(() => selectedCli = entry.key),
                      ),
                ],
              ),
              if (selectedCli == 'hermes') ...[
                const SizedBox(height: 8),
                Container(
                  key: const ValueKey('connect-hermes-prereq-card'),
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: isDark ? AppColors.darkPanel : AppColors.lightBg,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(
                      color: isDark
                          ? AppColors.darkBorder
                          : AppColors.lightBorder,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            s.t(
                              '🪽 Hermes 사전 체크리스트 (포트 8642)',
                              '🪽 Hermes Prerequisites Checklist (Port 8642)',
                            ),
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          OutlinedButton.icon(
                            key: const ValueKey(
                              'connect-hermes-prereq-copy-btn',
                            ),
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size(48, 48),
                              visualDensity: VisualDensity.standard,
                              tapTargetSize: MaterialTapTargetSize.padded,
                            ),
                            onPressed: () => copy(
                              s.t('Hermes 사전 설정 명령', 'Hermes setup commands'),
                              hermesPrereqCommands,
                            ),
                            icon: const Icon(Icons.copy, size: 14),
                            label: Text(
                              s.t('사전 설정 복사', 'Copy Setup'),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      SelectableText(
                        hermesPrereqGuide,
                        key: const ValueKey('connect-hermes-prereq-text'),
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 10.5,
                          height: 1.38,
                          color: monoAccent,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              stepTitle(
                s.t(
                  '2 · PC·서버 터미널에 1줄 붙여넣기',
                  '2 · Paste one line into the PC/server terminal',
                ),
              ),
              _ConnectPcCommandSection(
                s: s,
                controller: controller,
                selectedCli: selectedCli,
                peerLabel: peer.label,
                hasToken: snippetToken != null,
                headless: selectedHeadless,
                initialIncludeToken: includeHubToken,
                onIncludeTokenChanged: (val) {
                  if (ctx.mounted) {
                    setModalState(() => includeHubToken = val);
                  } else {
                    includeHubToken = val;
                  }
                },
                onCopyCommand: (cmd) =>
                    copy(s.t('실행 명령', 'launcher command'), cmd),
              ),
              const SizedBox(height: 6),
              Container(
                key: const ValueKey('connect-pc-doctor-card'),
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: isDark ? AppColors.darkPanel : AppColors.lightBg,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: isDark
                        ? AppColors.darkBorder
                        : AppColors.lightBorder,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          s.t(
                            '🩺 peers doctor 연결 점검',
                            '🩺 Connection check (peers doctor)',
                          ),
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        OutlinedButton.icon(
                          key: const ValueKey('connect-pc-doctor-copy-btn'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.padded,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                          ),
                          onPressed: () => copy(
                            s.t('peers doctor 명령', 'peers doctor command'),
                            peersDoctorCommand,
                          ),
                          icon: const Icon(
                            Icons.health_and_safety_outlined,
                            size: 14,
                          ),
                          label: Text(s.t('복사', 'Copy')),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    SelectableText(
                      peersDoctorCommand,
                      key: const ValueKey('connect-pc-doctor-command'),
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10.5,
                        height: 1.3,
                        color: monoAccent,
                      ),
                    ),
                  ],
                ),
              ),
              stepTitle(s.t('3 · 연결 확인하기', '3 · Check the connection')),
              noteText(
                s.t(
                  '터미널에서 실행되면 바로 온라인이 되고, 채팅방 메시지에 자동 응답합니다. (수동 업데이트: peers self-update)',
                  'Once it runs in the terminal, the bot comes online right away and auto-replies to chat room messages. (Manual update: peers self-update)',
                ),
              ),
              const SizedBox(height: 6),
              ExpansionTile(
                key: const ValueKey('connect-pc-advanced-mcp-tile'),
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(bottom: 8),
                initiallyExpanded: false,
                title: Text(
                  s.t(
                    '고급 · 상시 실행 없이 Claude Code MCP 도구만 추가',
                    'Advanced · Add only the Claude Code MCP tool without always-on mode',
                  ),
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: isDark ? AppColors.darkPanel : AppColors.lightBg,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(
                        color: isDark
                            ? AppColors.darkBorder
                            : AppColors.lightBorder,
                      ),
                    ),
                    child: SelectableText(
                      claudeMcpCommand,
                      key: const ValueKey('connect-claude-mcp-command'),
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10.5,
                        height: 1.35,
                        color: monoAccent,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      key: const ValueKey('connect-claude-mcp-copy-btn'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: () => copy(
                        s.t('Claude MCP 명령', 'Claude MCP command'),
                        claudeMcpCommand,
                      ),
                      icon: const Icon(Icons.terminal, size: 16),
                      label: Text(
                        s.t('Claude MCP 명령 복사', 'Copy Claude MCP Command'),
                      ),
                    ),
                  ),
                ],
              ),
              stepTitle(
                s.t(
                  '추가 연결 옵션 · Grok · Headless CLI',
                  'More options · Grok · Headless CLI',
                ),
              ),
              Text(
                s.t(
                  'Headless CLI(--headless)는 허더(Herdr) 터미널 없이 구조화된 CLI 입출력으로 대화합니다. 허더는 이미 켜 둔 실시간 터미널 세션에 붙을 때만 고르세요, ACP는 상주 프로세스를 쓸 때만 고르세요.',
                  'Headless CLI (--headless) chats through structured CLI I/O without any Herdr terminal. Pick Herdr only to attach existing live terminal sessions, or ACP only for a resident process.',
                ),
                key: const ValueKey('connect-pc-headless-helper'),
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.35,
                  color: mutedText,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  ChoiceChip(
                    key: const ValueKey('connect-cli-chip-grok'),
                    label: const Text('Grok (Headless)'),
                    selected: selectedCli == 'grok',
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) =>
                        setModalState(() => selectedCli = 'grok'),
                  ),
                  FilterChip(
                    key: const ValueKey('connect-pc-headless-chip'),
                    label: Text(
                      s.t(
                        'Headless CLI (--headless)',
                        'Headless CLI (--headless)',
                      ),
                    ),
                    selected: selectedHeadless,
                    visualDensity: VisualDensity.compact,
                    onSelected: (val) {
                      if (ctx.mounted) {
                        setModalState(() => selectedHeadless = val);
                      } else {
                        selectedHeadless = val;
                      }
                    },
                  ),
                ],
              ),
            ],
          );

          Widget desktopSteps() => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              stepTitle(
                s.t(
                  '1 · 앱 설정에 주소 또는 JSON 입력',
                  '1 · Enter the URL or JSON in app settings',
                ),
              ),
              SelectableText(
                mcpUrl,
                key: const ValueKey('connect-desktop-mcp-url'),
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: monoAccent,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('connect-desktop-url-copy-btn'),
                      onPressed: () =>
                          copy(s.t('연결 주소', 'connection URL'), mcpUrl),
                      icon: const Icon(Icons.link, size: 16),
                      label: Text(s.t('주소 복사', 'Copy URL')),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('connect-desktop-json-copy-btn'),
                      onPressed: () =>
                          copy(s.t('설정 JSON', 'settings JSON'), mcpJson),
                      icon: const Icon(Icons.code, size: 16),
                      label: Text(s.t('JSON 복사', 'Copy JSON')),
                    ),
                  ),
                ],
              ),
              if (snippetToken != null) ...[
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.tonalIcon(
                    key: const ValueKey('connect-desktop-token-copy-btn'),
                    onPressed: () =>
                        copy(s.t('허브 토큰', 'hub token'), snippetToken),
                    icon: const Icon(Icons.key_outlined, size: 16),
                    label: Text(s.t('허브 토큰 복사', 'Copy hub token')),
                  ),
                ),
              ],
              stepTitle(s.t('2 · 연결 확인하기', '2 · Check the connection')),
              noteText(
                s.t(
                  '설정을 저장한 뒤 앱에서 "연결된 봇 목록 보여줘"라고 말해보세요. 성공하면 바로 온라인이 됩니다.',
                  'After saving the settings, ask the app to "Show the connected bots." If it succeeds, the bot comes online right away.',
                ),
              ),
            ],
          );

          Widget activeSteps() {
            switch (selectedMode) {
              case 'appbot':
                return appbotSteps();
              case 'cloud':
                return cloudSteps();
              case 'pc':
                return pcSteps();
              case 'desktop':
              default:
                return desktopSteps();
            }
          }

          return AppSheetSafeArea(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Semantics(
                    header: true,
                    child: Text(
                      s.t('🔌 ${peer.label} 연결하기', '🔌 Connect ${peer.label}'),
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    s.t(
                      '사용 중인 AI 앱에 아래 내용을 복사해 붙여넣기만 하면 바로 연결됩니다.',
                      'Paste the snippet below into your AI app to connect.',
                    ),
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.4,
                      color: mutedText,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final entry in connectModes.entries)
                        ChoiceChip(
                          key: ValueKey('connect-mode-chip-${entry.key}'),
                          label: Text(s.t(entry.value[0], entry.value[1])),
                          selected: selectedMode == entry.key,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) =>
                              setModalState(() => selectedMode = entry.key),
                        ),
                    ],
                  ),
                  activeSteps(),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _showAdapterUpdateSheet(BuildContext context, PeerInfo peer) {
    final s = AppStrings.of(context, controller);
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final currentVersion =
        (peer.clientVersion != null && peer.clientVersion!.trim().isNotEmpty)
        ? peer.clientVersion!.trim()
        : s.t('이전 버전', 'Previous version');
    final hubVersion = controller.versionInfo?.serverVersion.trim() ?? '';
    final versionLine = hubVersion.isNotEmpty
        ? '$currentVersion → $hubVersion'
        : s.t('$currentVersion → 허브 최신', '$currentVersion → Hub latest');
    final cmd = peer.adapterUpdateCommand;
    var advancedExpanded = false;
    var updateRunning = false;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    s.t('⬆️ ${peer.label} 업데이트', '⬆️ Update ${peer.label}'),
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Text(
                        s.t('버전: ', 'Version: '),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface.withValues(alpha: 0.72),
                        ),
                      ),
                      Flexible(
                        child: Text(
                          versionLine,
                          key: const ValueKey('peer-update-version-text'),
                          style: TextStyle(
                            fontSize: 13,
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.w700,
                            color: isDark
                                ? AppColors.amber
                                : AppColors.amberLightText,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    s.t(
                      '서버나 터미널 작업 없이, 여기서 한 번 눌러 업데이트할 수 있습니다.',
                      'Update in one tap right here — no server or terminal work required.',
                    ),
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.4,
                      color: cs.onSurface.withValues(alpha: 0.72),
                    ),
                  ),
                  const SizedBox(height: 14),
                  if (peer.updateMode == 'remote_bridge' ||
                      peer.updateMode == 'bot_chat') ...[
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        key: const ValueKey('peer-update-run-btn'),
                        onPressed: updateRunning
                            ? null
                            : () async {
                                setModalState(() => updateRunning = true);
                                final result = await controller
                                    .triggerPeerUpdate(peer.id);
                                if (!ctx.mounted) return;
                                setModalState(() => updateRunning = false);
                                if (!context.mounted) return;
                                final detail = result.detail?.trim() ?? '';
                                final base = result.ok
                                    ? (peer.updateMode == 'bot_chat'
                                          ? s.t(
                                              '봇에게 업데이트 요청을 보냈습니다.',
                                              'Update request sent to the bot.',
                                            )
                                          : s.t(
                                              '자동 업데이트를 시작했습니다.',
                                              'Automatic update started.',
                                            ))
                                    : s.t(
                                        '업데이트 요청에 실패했습니다.',
                                        'Update request failed.',
                                      );
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      detail.isEmpty ? base : '$base · $detail',
                                    ),
                                  ),
                                );
                              },
                        icon: updateRunning
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : Icon(
                                peer.updateMode == 'bot_chat'
                                    ? Icons.smart_toy_outlined
                                    : Icons.system_update_alt_rounded,
                                size: 18,
                              ),
                        label: Text(
                          peer.updateMode == 'bot_chat'
                              ? s.t(
                                  '💬 봇에게 업데이트 요청 보내기',
                                  '💬 Ask Bot to Update',
                                )
                              : s.t('⬆️ 지금 자동 업데이트', '⬆️ Update Automatically'),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                  ] else ...[
                    Text(
                      s.t(
                        '이 항목은 허브 관리자가 직접 업데이트해야 합니다.',
                        'This item must be updated by your hub administrator.',
                      ),
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.4,
                        color: cs.onSurface.withValues(alpha: 0.72),
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  ExpansionTile(
                    key: const ValueKey('peer-update-advanced-toggle'),
                    initiallyExpanded: false,
                    tilePadding: EdgeInsets.zero,
                    childrenPadding: const EdgeInsets.only(bottom: 8),
                    title: Text(
                      s.t('고급 · 수동 실행 명령 보기', 'Advanced · Manual command'),
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    onExpansionChanged: (expanded) =>
                        setModalState(() => advancedExpanded = expanded),
                    children: [
                      if (advancedExpanded) ...[
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: isDark
                                ? AppColors.darkPanel
                                : AppColors.lightBg,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(
                              color: isDark
                                  ? AppColors.darkBorder
                                  : AppColors.lightBorder,
                            ),
                          ),
                          child: SelectableText(
                            cmd,
                            maxLines: 2,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12.5,
                              color: AppColors.teal,
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            key: const ValueKey('adapter-update-copy-btn'),
                            onPressed: () {
                              Clipboard.setData(ClipboardData(text: cmd));
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    s.t(
                                      '업데이트 명령 복사 완료',
                                      'Copied update command',
                                    ),
                                  ),
                                ),
                              );
                            },
                            icon: const Icon(Icons.copy, size: 16),
                            label: Text(s.t('명령 복사', 'Copy Command')),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          s.t(
                            '팁: 환경변수 PEERS_AUTO_UPDATE=1 은 openbot_bridge.py 자동 업데이트 전용입니다. 그 외 어댑터는 위 --self-update 명령 또는 git pull로 업데이트하세요.',
                            'Tip: PEERS_AUTO_UPDATE=1 enables automatic updates for openbot_bridge.py only. Update other bridges with the --self-update command above or git pull.',
                          ),
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.4,
                            color: cs.onSurface.withValues(alpha: 0.68),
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
    );
  }

  bool _shouldShowAdapterUpdateBadge(PeerInfo peer) {
    final status = peer.remoteUpdateStatus?.toLowerCase() ?? '';
    return peer.updateAvailable ||
        status == 'queued' ||
        status == 'updating' ||
        status == 'failed';
  }

  Widget _buildAdapterUpdateBadge(
    BuildContext context,
    AppStrings s,
    PeerInfo peer,
  ) {
    if (!_shouldShowAdapterUpdateBadge(peer)) {
      return const SizedBox.shrink();
    }
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final status = peer.remoteUpdateStatus?.toLowerCase() ?? '';
    final isUpdating =
        status == 'queued' ||
        status == 'updating' ||
        controller.updatingPeerIds.contains(peer.id);
    final isFailed = status == 'failed';
    final accent = isFailed
        ? AppColors.rose
        : (isUpdating ? AppColors.cyan : AppColors.amber);
    final fg = isDark
        ? accent
        : (isFailed
              ? AppColors.roseLightText
              : (isUpdating
                    ? AppColors.cyanLightText
                    : AppColors.amberLightText));
    final label = isUpdating
        ? s.t('⏳ 업데이트 중', '⏳ Updating')
        : isFailed
        ? s.t('⚠️ 업데이트 실패', '⚠️ Update failed')
        : s.t('⬆️ 업데이트', '⬆️ Update');
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey('peer-update-${peer.id}'),
        onTap: () => _showAdapterUpdateSheet(context, peer),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
          decoration: BoxDecoration(
            color: accent.withValues(alpha: isDark ? 0.16 : 0.14),
            borderRadius: BorderRadius.circular(AppRadius.pill),
            border: Border.all(
              color: accent.withValues(alpha: isDark ? 0.50 : 0.55),
              width: 0.9,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: fg,
              height: 1.15,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showDeletedPeersSheet(BuildContext context) async {
    final s = AppStrings.of(context, controller);
    final deleted = await controller.fetchDeletedPeers();
    if (!context.mounted) return;
    await showAppModalBottomSheet<void>(
      context: context,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            KubaiSheetHeader(
              title: s.t(
                '삭제된 피어 복구 (${deleted.length})',
                'Restore Deleted Peers (${deleted.length})',
              ),
              icon: KubaiIconName.trash,
              closeTooltip: s.t('닫기', 'Close'),
              onClose: () => Navigator.of(ctx).pop(),
            ),
            const SizedBox(height: 10),
            if (deleted.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 20),
                child: Center(
                  child: Text(s.t('삭제된 피어가 없습니다.', 'No deleted peers.')),
                ),
              )
            else
              KubaiMenuCard(
                children: [
                  for (final d in deleted)
                    KubaiMenuRow(
                      icon: KubaiIconName.bot,
                      label: d.label,
                      subtitle: 'ID: ${d.id} · ${d.role ?? d.kind ?? ''}',
                      trailing: FilledButton.tonal(
                        onPressed: () async {
                          await controller.restoreDeletedPeer(d.id);
                          if (!ctx.mounted) return;
                          Navigator.of(ctx).pop();
                        },
                        child: Text(s.t('복구', 'Restore')),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _showEditPeerSheet(BuildContext context, PeerInfo peer) async {
    final s = AppStrings.of(context, controller);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _EditPeerSheet(
        s: s,
        controller: controller,
        peer: peer,
        onSave:
            ({
              required String alias,
              required String summary,
              required String role,
              String? voiceId,
              String? voiceLabel,
              String? voiceProvider,
              bool updateVoice = false,
            }) async {
              await controller.updatePeer(
                peer.id,
                alias: alias,
                summary: summary,
                role: role,
                voiceId: voiceId,
                voiceLabel: voiceLabel,
                voiceProvider: voiceProvider,
                updateVoice: updateVoice,
              );
            },
      ),
    );
  }

  Future<void> _confirmDeletePeer(BuildContext context, PeerInfo peer) async {
    final s = AppStrings.of(context, controller);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          peer.isHost
              ? s.t('서버 호스트 삭제', 'Delete Server Host')
              : s.t('봇 삭제', 'Delete Bot'),
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        content: Text(
          peer.isHost
              ? s.t(
                  "'${peer.label}' 서버 호스트와 하위 봇을 삭제할까요?\n삭제 후에도 우측 상단 [복구]에서 복원할 수 있습니다.",
                  "Delete server host '${peer.label}' and its child bots?\nYou can restore them later from [Restore].",
                )
              : s.t(
                  "'${peer.label}' 봇을 삭제할까요?\n삭제 후에도 우측 상단 [복구]에서 복원할 수 있습니다.",
                  "Delete bot '${peer.label}'?\nYou can restore it later from [Restore].",
                ),
          style: const TextStyle(fontSize: 13.5, height: 1.45),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.t('취소', 'Cancel')),
          ),
          FilledButton(
            key: const ValueKey('peer-delete-confirm-btn'),
            style: FilledButton.styleFrom(backgroundColor: AppColors.rose),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.t('삭제', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await controller.deletePeer(peer.id);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t("'${peer.label}' 삭제 완료", "Deleted '${peer.label}'"),
          ),
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('삭제 실패: $e', 'Delete failed: $e'))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, controller);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final bots = controller.botPeers;
    final hosts = controller.hostPeers;
    final onlineCount = controller.onlineBots.length;
    final workingCount = controller.workingBots.length;
    final offlineCount = bots.length - onlineCount;
    final queued = controller.queuedMessageCount;
    final hasActiveFilter = _metricFilter != 'total';

    final filteredBots = bots.where(_matchesMetric).toList()
      ..sort(_comparePeers);

    final hostIds = hosts.map((h) => h.id).toSet();
    final hostById = <String, PeerInfo>{for (final h in hosts) h.id: h};

    // Determine all distinct host groups across bots & hosts for default grouping.
    final allNamedHostKeys = <String>{...hostIds};
    var hasAnyStandalone = false;
    for (final bot in bots) {
      final gk = _hostGroupKeyForBot(bot, hostIds);
      if (gk == 'standalone') {
        hasAnyStandalone = true;
      } else {
        allNamedHostKeys.add(gk);
      }
    }
    final autoGroupByHost =
        hosts.isNotEmpty ||
        allNamedHostKeys.length >= 2 ||
        (allNamedHostKeys.isNotEmpty && hasAnyStandalone);
    final effectiveGroupByHost = _groupByHostPref ?? autoGroupByHost;

    final groupedBots = <String, List<PeerInfo>>{};
    final groupDisplayLabels = <String, String>{
      for (final h in hosts) h.id: h.label,
    };
    final standaloneBots = <PeerInfo>[];
    for (final bot in filteredBots) {
      final gk = _hostGroupKeyForBot(bot, hostIds);
      if (gk == 'standalone') {
        standaloneBots.add(bot);
      } else {
        groupedBots.putIfAbsent(gk, () => []).add(bot);
        if (!groupDisplayLabels.containsKey(gk)) {
          final alias = bot.hostAlias?.trim() ?? '';
          final hid = bot.hostId?.trim() ?? '';
          groupDisplayLabels[gk] = alias.isNotEmpty
              ? alias
              : (hid.isNotEmpty ? hid : s.t('호스트', 'Host'));
        }
      }
    }
    for (final list in groupedBots.values) {
      list.sort(_comparePeers);
    }
    standaloneBots.sort(_comparePeers);

    final hostGroups = <_PeerHostGroup>[];
    final addedKeys = <String>{};
    for (final h in hosts) {
      final children = groupedBots[h.id] ?? const <PeerInfo>[];
      final include = children.isNotEmpty || _metricFilter == 'total';
      if (!include) continue;
      addedKeys.add(h.id);
      hostGroups.add(
        _PeerHostGroup(
          key: h.id,
          label: h.label,
          bots: children,
          isStandalone: false,
          hostPeer: h,
          availableAgents: _availableHostAgents(h, children),
          installedClis: h.hostCapabilities?.installedClis ?? const [],
          totalAgentCount: h.hostAgents.length,
        ),
      );
    }
    final virtualKeys =
        groupedBots.keys.where((k) => !addedKeys.contains(k)).toList()
          ..sort(
            (a, b) => (groupDisplayLabels[a] ?? a).toLowerCase().compareTo(
              (groupDisplayLabels[b] ?? b).toLowerCase(),
            ),
          );
    for (final vk in virtualKeys) {
      final children = groupedBots[vk]!;
      final virtualHost = hostById[vk];
      hostGroups.add(
        _PeerHostGroup(
          key: vk,
          label: groupDisplayLabels[vk] ?? vk,
          bots: children,
          isStandalone: false,
          hostPeer: virtualHost,
          availableAgents: virtualHost == null
              ? const <HostAgentMeta>[]
              : _availableHostAgents(virtualHost, children),
          installedClis:
              virtualHost?.hostCapabilities?.installedClis ?? const [],
          totalAgentCount: virtualHost?.hostAgents.length ?? 0,
        ),
      );
    }
    if (standaloneBots.isNotEmpty) {
      hostGroups.add(
        _PeerHostGroup(
          key: 'standalone',
          label: s.t('독립 봇', 'Standalone'),
          bots: standaloneBots,
          isStandalone: true,
        ),
      );
    }

    final hasAnyVisible = effectiveGroupByHost
        ? hostGroups.isNotEmpty
        : filteredBots.isNotEmpty;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final errMsg = controller.lastError?.trim();
    final hasError = errMsg != null && errMsg.isNotEmpty;
    final isLoading =
        controller.connectionState == HubConnectionState.connecting ||
        (controller.connectionState == HubConnectionState.reconnecting &&
            !hasError);
    final isEmptyData = bots.isEmpty && hosts.isEmpty;
    final showSkeleton = isEmptyData && isLoading;
    final showErrorCard = isEmptyData && !isLoading && hasError;

    return Scaffold(
      body: RefreshIndicator(
        onRefresh: controller.refresh,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 90),
          children: [
            Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  vertical: 6,
                  horizontal: 4,
                ),
                child: IntrinsicHeight(
                  child: Row(
                    children: [
                      _metricCell(
                        context: context,
                        filterKey: 'online',
                        label: s.t('온라인', 'ONLINE'),
                        value: '$onlineCount',
                        color: isDark
                            ? AppColors.emerald
                            : AppColors.emeraldLightText,
                      ),
                      _metricDivider(context),
                      _metricCell(
                        context: context,
                        filterKey: 'working',
                        label: s.t('작업', 'WORK'),
                        value: '$workingCount',
                        color: isDark
                            ? AppColors.cyan
                            : AppColors.cyanLightText,
                      ),
                      _metricDivider(context),
                      _metricCell(
                        context: context,
                        filterKey: 'offline',
                        label: s.t('오프', 'OFF'),
                        value: '$offlineCount',
                        color: isDark
                            ? AppColors.darkSoft
                            : AppColors.slateLightText,
                      ),
                      _metricDivider(context),
                      _metricCell(
                        context: context,
                        filterKey: 'total',
                        label: s.t('전체', 'TOTAL'),
                        value: '${bots.length}',
                        color: isDark ? AppColors.teal : AppColors.lightTeal,
                      ),
                      _metricDivider(context),
                      _metricCell(
                        context: context,
                        filterKey: 'queued',
                        label: s.t('대기', 'QUEUED'),
                        value: '$queued',
                        color: AppColors.amberTextFor(
                          Theme.of(context).brightness,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 6),
            if (controller.hubbot != null) ...[
              _buildHubBotCard(context, s),
              const SizedBox(height: 8),
            ],
            Row(
              children: [
                Expanded(
                  child: Text(
                    hasActiveFilter
                        ? s.t(
                            '표시된 봇 (${filteredBots.length}/${bots.length})',
                            'Matching Bots (${filteredBots.length}/${bots.length})',
                          )
                        : s.t(
                            '등록된 봇 (${bots.length})',
                            'Registered Bots (${bots.length})',
                          ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  toggled: effectiveGroupByHost,
                  label: effectiveGroupByHost
                      ? s.t('호스트 트리 보기 켜짐', 'Host tree view enabled')
                      : s.t('호스트 트리 보기 꺼짐', 'Host tree view disabled'),
                  child: IconButton(
                    key: const Key('peers-group-host-btn'),
                    tooltip: effectiveGroupByHost
                        ? s.t('호스트 트리 보기 (켜짐)', 'Host Tree View (On)')
                        : s.t('호스트 트리 보기 (꺼짐)', 'Host Tree View (Off)'),
                    style: IconButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.padded,
                      backgroundColor: effectiveGroupByHost
                          ? accentFg.withValues(alpha: isDark ? 0.16 : 0.12)
                          : null,
                    ),
                    icon: Icon(
                      effectiveGroupByHost
                          ? Icons.account_tree_rounded
                          : Icons.view_list_rounded,
                      size: 20,
                      color: effectiveGroupByHost ? accentFg : null,
                    ),
                    onPressed: () => _setGroupByHost(!effectiveGroupByHost),
                  ),
                ),
                if (offlineCount > 0)
                  Semantics(
                    button: true,
                    label: s.t(
                      '전체 새로고침 · 오프라인 확인 ($offlineCount)',
                      'Refresh All · Offline Check ($offlineCount)',
                    ),
                    child: IconButton(
                      key: const Key('peers-refresh-offline-btn'),
                      tooltip: s.t(
                        '전체 새로고침 · 오프라인 확인 ($offlineCount)',
                        'Refresh All · Offline Check ($offlineCount)',
                      ),
                      style: IconButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: _refreshingPeers
                          ? null
                          : () => _refreshPeers(s),
                      icon: _refreshingPeers
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Badge(
                              backgroundColor: isDark
                                  ? AppColors.unreadBadgeDarkBg
                                  : AppColors.roseLightText,
                              textColor: Colors.white,
                              label: Text(
                                '$offlineCount',
                                style: const TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                              child: Icon(
                                Icons.refresh_rounded,
                                size: 20,
                                color: accentFg,
                              ),
                            ),
                    ),
                  ),
                Semantics(
                  button: true,
                  label: s.t(
                    '봇 정렬: ${_peerSortLabel(s, _sortBy)}',
                    'Sort bots: ${_peerSortLabel(s, _sortBy)}',
                  ),
                  child: PopupMenuButton<_PeerSort>(
                    key: const Key('peers-sort-btn'),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.md),
                      side: BorderSide(
                        color: isDark
                            ? AppColors.darkBorder
                            : AppColors.lightBorder,
                        width: 0.9,
                      ),
                    ),
                    elevation: 6,
                    tooltip: s.t(
                      '정렬 (${_peerSortLabel(s, _sortBy)})',
                      'Sort (${_peerSortLabel(s, _sortBy)})',
                    ),
                    onSelected: (value) => setState(() => _sortBy = value),
                    itemBuilder: (_) => [
                      for (final opt in _PeerSort.values)
                        PopupMenuItem<_PeerSort>(
                          key: ValueKey('peers-sort-option-${opt.name}'),
                          value: opt,
                          child: KubaiPopupMenuRow(
                            icon: _sortBy == opt
                                ? KubaiIconName.check
                                : KubaiIconName.tune,
                            active: _sortBy == opt,
                            color: _sortBy == opt ? accentFg : null,
                            label: _peerSortLabel(s, opt),
                          ),
                        ),
                    ],
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 48,
                      ),
                      child: Center(
                        child: KubaiDuoIcon(
                          KubaiIconName.tune,
                          size: 20,
                          color: accentFg,
                          active: _sortBy != _PeerSort.status,
                        ),
                      ),
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  label: s.t('삭제된 봇 복구', 'Restore deleted bots'),
                  child: IconButton(
                    tooltip: s.t('복구', 'Restore'),
                    style: IconButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: () => _showDeletedPeersSheet(context),
                    icon: const KubaiDuoIcon(KubaiIconName.trash, size: 19),
                  ),
                ),
              ],
            ),
            AnimatedSwitcher(
              key: const ValueKey('peers-body-switcher'),
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 150),
              switchInCurve: Curves.easeOut,
              switchOutCurve: Curves.easeIn,
              layoutBuilder: (currentChild, previousChildren) => Stack(
                alignment: Alignment.topCenter,
                children: [
                  ...previousChildren,
                  ?currentChild,
                ],
              ),
              child: showSkeleton
                  ? KeyedSubtree(
                      key: const ValueKey('peers-skeleton-branch'),
                      child: _buildPeersSkeletonList(context, s),
                    )
                  : showErrorCard
                  ? KeyedSubtree(
                      key: const ValueKey('peers-error-branch'),
                      child: _buildPeersErrorCard(context, s, errMsg),
                    )
                  : KeyedSubtree(
                      key: const ValueKey('peers-content-branch'),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (bots.isEmpty && hosts.isEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 48),
                              child: Semantics(
                                liveRegion: true,
                                child: Center(
                                  child: Text(
                                    s.t(
                                      '아직 등록된 봇이 없습니다.',
                                      'No bots registered yet.',
                                    ),
                                  ),
                                ),
                              ),
                            )
                          else if (!hasAnyVisible)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 44),
                              child: Column(
                                children: [
                                  Semantics(
                                    liveRegion: true,
                                    child: Text(
                                      s.t(
                                        '조건에 맞는 봇이 없습니다.',
                                        'No bots match the current filter.',
                                      ),
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: cs.onSurface.withValues(
                                          alpha: isDark ? 0.76 : 0.72,
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  OutlinedButton.icon(
                                    key: const ValueKey(
                                      'peers-reset-filters-btn',
                                    ),
                                    style: OutlinedButton.styleFrom(
                                      minimumSize: const Size(48, 48),
                                      visualDensity: VisualDensity.standard,
                                    ),
                                    onPressed: () {
                                      setState(() => _metricFilter = 'total');
                                    },
                                    icon: const Icon(
                                      Icons.filter_alt_off,
                                      size: 17,
                                    ),
                                    label: Text(
                                      s.t('필터 초기화', 'Reset filters'),
                                    ),
                                  ),
                                ],
                              ),
                            )
                          else if (!effectiveGroupByHost) ...[
                            for (final bot in filteredBots)
                              _buildPeerCard(context, s, bot),
                          ] else ...[
                            for (final group in hostGroups) ...[
                              _buildHostGroupHeader(
                                context,
                                s,
                                group,
                                isCollapsed: _collapsedHostKeys.contains(
                                  group.key,
                                ),
                                onToggle: () => setState(() {
                                  if (!_collapsedHostKeys.remove(group.key)) {
                                    _collapsedHostKeys.add(group.key);
                                  }
                                }),
                              ),
                              if (!_collapsedHostKeys.contains(group.key)) ...[
                                for (final child in group.bots)
                                  Padding(
                                    padding: EdgeInsets.only(
                                      left: group.isStandalone ? 0 : 10,
                                    ),
                                    child: _buildPeerCard(context, s, child),
                                  ),
                                if (group.hasInlineSection)
                                  Padding(
                                    padding: EdgeInsets.only(
                                      left: group.isStandalone ? 0 : 10,
                                    ),
                                    child: _buildHostGroupInlineSection(
                                      context,
                                      s,
                                      group,
                                    ),
                                  ),
                              ],
                            ],
                          ],
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'peers-new-bot-fab',
        onPressed: () => _showAddBotSheet(context),
        icon: const Icon(Icons.add),
        label: Text(s.t('새 봇 등록', 'Register Bot')),
      ),
    );
  }

  Widget _buildPeersSkeletonList(BuildContext context, AppStrings s) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final barColor = isDark
        ? AppColors.darkBorder.withValues(alpha: 0.72)
        : const Color(0xFFE2E8F0);
    final softBarColor = isDark
        ? AppColors.darkBorderSubtle.withValues(alpha: 0.9)
        : const Color(0xFFF1F5F9);

    return Semantics(
      liveRegion: true,
      label: s.t('봇 목록을 불러오는 중입니다.', 'Loading peers.'),
      child: Column(
        key: const ValueKey('peers-skeleton-list'),
        children: [
          for (var i = 0; i < 4; i++)
            ExcludeSemantics(
              child: Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    children: [
                      Container(
                        width: 42,
                        height: 42,
                        decoration: BoxDecoration(
                          color: barColor,
                          borderRadius: BorderRadius.circular(
                            AppRadius.avatar(42),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            FractionallySizedBox(
                              widthFactor: i.isEven ? 0.55 : 0.45,
                              child: Container(
                                height: 15,
                                decoration: BoxDecoration(
                                  color: barColor,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                              ),
                            ),
                            const SizedBox(height: 8),
                            FractionallySizedBox(
                              widthFactor: i.isEven ? 0.80 : 0.68,
                              child: Container(
                                height: 12,
                                decoration: BoxDecoration(
                                  color: softBarColor,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 10),
                      Container(
                        width: 56,
                        height: 20,
                        decoration: BoxDecoration(
                          color: softBarColor,
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPeersErrorCard(
    BuildContext context,
    AppStrings s,
    String errorMessage,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final errFg = isDark ? const Color(0xFFFDA4AF) : AppColors.roseLightText;
    final errBg = isDark ? const Color(0xFF2C131B) : const Color(0xFFFFF1F2);
    final errBorder = isDark
        ? const Color(0xFFFB7185)
        : const Color(0xFFBE123C);
    final pillBg = isDark
        ? const Color(0xFF4C0519)
        : const Color(0xFFFFE4E6);
    final category = _classifyPeersError(errorMessage, controller.lastAuthGate);
    final (IconData catIcon, String catBadge, String catCause) =
        switch (category) {
          _PeersErrorCategory.auth401 => (
            Icons.key_off_rounded,
            s.t('401 · 허브 토큰 확인 필요', '401 · Hub Token Check Needed'),
            s.t(
              '허브 토큰(HUB_TOKEN)이 일치하지 않거나 만료되었습니다. 인증 시트에서 토큰을 확인해 주세요.',
              'Your hub token (HUB_TOKEN) is missing, invalid, or expired. Verify it in the Auth Sheet.',
            ),
          ),
          _PeersErrorCategory.cloudflare403 => (
            Icons.shield_outlined,
            s.t('403 · Cloudflare Access 인증 필요', '403 · Cloudflare Access Sign-In'),
            s.t(
              'Cloudflare Access 또는 프록시 세션이 차단되었거나 만료되었습니다. 인증 시트에서 다시 로그인해 주세요.',
              'Cloudflare Access or proxy session was blocked or expired. Sign in again via the Auth Sheet.',
            ),
          ),
          _PeersErrorCategory.networkTimeout => (
            Icons.wifi_off_rounded,
            s.t('네트워크 · 연결 시간 초과', 'Network · Connection Timeout'),
            s.t(
              '허브 주소·Tailscale·방화벽 또는 허브 서버 실행 상태를 확인한 뒤 다시 시도해 주세요.',
              'Check the hub URL, Tailscale/VPN, firewall, or hub process status, then retry.',
            ),
          ),
          _PeersErrorCategory.generic => (
            Icons.error_outline_rounded,
            s.t('허브 연결 오류', 'Hub Connection Error'),
            s.t(
              '허브 응답을 받지 못했습니다. 다시 시도하거나 인증 시트에서 연결 설정을 점검해 주세요.',
              'Could not reach the hub. Retry or review credentials in the Auth Sheet.',
            ),
          ),
        };
    final activeHub = controller.activeHub;

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Semantics(
        liveRegion: true,
        child: Card(
          key: const ValueKey('peers-error-card'),
          color: errBg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.lg),
            side: BorderSide(color: errBorder.withValues(alpha: 0.65)),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(catIcon, size: 22, color: errFg),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.t(
                              '봇 목록을 불러오지 못했습니다',
                              'Could not load peers',
                            ),
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w700,
                              color: errFg,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Container(
                            key: const ValueKey('peers-error-category-badge'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: pillBg,
                              borderRadius: BorderRadius.circular(AppRadius.pill),
                              border: Border.all(
                                color: errBorder.withValues(alpha: 0.55),
                              ),
                            ),
                            child: Text(
                              catBadge,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: errFg,
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            catCause,
                            key: const ValueKey('peers-error-category-guidance'),
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.4,
                              fontWeight: FontWeight.w500,
                              color: cs.onSurface,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            errorMessage,
                            style: TextStyle(
                              fontSize: 11.5,
                              height: 1.35,
                              color: cs.onSurface.withValues(alpha: 0.78),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      key: const ValueKey('peers-error-retry-btn'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: () => unawaited(controller.refresh()),
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(s.t('다시 시도', 'Retry')),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('peers-error-auth-sheet-btn'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                        foregroundColor: errFg,
                        side: BorderSide(color: errBorder),
                      ),
                      onPressed: activeHub == null
                          ? null
                          : () => unawaited(
                              showHubAuthSheet(
                                context,
                                controller,
                                activeHub,
                                detectedGate: controller.lastAuthGate,
                              ),
                            ),
                      icon: const Icon(Icons.lock_open_rounded, size: 18),
                      label: Text(s.t('인증 시트 열기', 'Open Auth Sheet')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Discovered host agents (`PeerInfo.hostAgents`, wire field `agents`) that
  /// are not yet registered as child peers.
  List<HostAgentMeta> _availableHostAgents(
    PeerInfo host,
    List<PeerInfo> visibleChildren,
  ) {
    final agents = host.hostAgents.values
        .where((a) => a.id.trim().isNotEmpty)
        .toList();
    if (agents.isEmpty) return const <HostAgentMeta>[];

    final registered = <String>{
      for (final c in visibleChildren)
        if ((c.agentId ?? '').trim().isNotEmpty) c.agentId!.trim(),
      for (final c in controller.childPeersOf(host.id))
        if ((c.agentId ?? '').trim().isNotEmpty) c.agentId!.trim(),
    };
    final available = agents
        .where((a) => !registered.contains(a.id.trim()))
        .toList()
      ..sort((a, b) {
        final an = (a.name.trim().isNotEmpty ? a.name.trim() : a.id)
            .toLowerCase();
        final bn = (b.name.trim().isNotEmpty ? b.name.trim() : b.id)
            .toLowerCase();
        return an.compareTo(bn);
      });
    return available;
  }

  /// 1-tap registration of one discovered host sub-bot (Web parity).
  Future<void> _registerHostAgentInline(
    BuildContext context,
    AppStrings s,
    PeerInfo host,
    HostAgentMeta agent,
  ) async {
    final inflightKey = '${host.id}:${agent.id}';
    if (_registeringHostAgents.contains(inflightKey)) return;
    setState(() => _registeringHostAgents.add(inflightKey));
    final messenger = ScaffoldMessenger.maybeOf(context);
    final agentLabel = agent.name.trim().isNotEmpty
        ? agent.name.trim()
        : agent.id.trim();
    try {
      final peer = await controller.registerHostAgent(host, agent);
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              '$agentLabel 하위 봇을 ${peer.label}(으)로 등록했습니다.',
              'Registered $agentLabel as ${peer.label}.',
            ),
          ),
        ),
      );
    } catch (e) {
      messenger?.showSnackBar(
        SnackBar(
          content: Text(s.t('등록 실패: $e', 'Registration failed: $e')),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _registeringHostAgents.remove(inflightKey));
      } else {
        _registeringHostAgents.remove(inflightKey);
      }
    }
  }

  /// Builds the full desired CLI daemon payload for a 1-tap CLI add,
  /// preserving every existing entry (`desired_cli_bots`, falling back to
  /// `managed_bots`) and appending one new daemon with the same alias scheme
  /// used by `_HostCliDaemonSheetState._registerCli`.
  List<Map<String, dynamic>> _mergedHostCliBots(
    PeerInfo host,
    HostInstalledCli cli,
  ) {
    final managed =
        host.hostCapabilities?.managedBots ?? const <HostManagedCliBot>[];
    final existing = host.desiredCliBots.isNotEmpty
        ? host.desiredCliBots
        : managed;
    final payload = <Map<String, dynamic>>[
      for (final b in existing) <String, dynamic>{...b.toJson()},
    ];
    final cleanCli = cli.cli.trim();
    final baseName = cli.displayLabel.trim().isNotEmpty
        ? cli.displayLabel.trim()
        : cleanCli;
    final existingCount = existing
        .where((b) => b.cli.trim().toLowerCase() == cleanCli.toLowerCase())
        .length;
    final alias = existingCount == 0
        ? '$baseName-Daemon'
        : '$baseName-Daemon-${existingCount + 1}';
    payload.add(<String, dynamic>{
      'alias': alias,
      'name': alias,
      'cli': cleanCli,
      'cwd': '~',
      'enabled': true,
      'auto_approve': false,
    });
    return payload;
  }

  /// 1-tap CLI daemon add straight from the host group card.
  Future<void> _quickAddHostCliInline(
    BuildContext context,
    AppStrings s,
    PeerInfo host,
    HostInstalledCli cli,
  ) async {
    if (cli.cli.trim().isEmpty) return;
    final inflightKey = '${host.id}:${cli.cli.trim()}';
    if (_addingHostClis.contains(inflightKey)) return;
    setState(() => _addingHostClis.add(inflightKey));
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final payload = _mergedHostCliBots(host, cli);
      await controller.updateHostCliBots(host.id, payload);
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              '${cli.displayLabel} CLI 데몬을 추가했습니다. (총 ${payload.length}개)',
              'Added ${cli.displayLabel} CLI daemon (${payload.length} total).',
            ),
          ),
        ),
      );
    } catch (e) {
      messenger?.showSnackBar(
        SnackBar(
          content: Text(s.t('CLI 추가 실패: $e', 'CLI add failed: $e')),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _addingHostClis.remove(inflightKey));
      } else {
        _addingHostClis.remove(inflightKey);
      }
    }
  }

  Color _hostGroupPanelBg(bool isDark) =>
      isDark ? AppColors.darkPanel : AppColors.lightBg;

  Color _hostGroupTileBg(bool isDark) =>
      isDark ? AppColors.darkCard : AppColors.lightCard;

  Color _hostGroupBorder(bool isDark) =>
      isDark ? AppColors.darkBorderSubtle : AppColors.lightBorder;

  Widget _buildHostSectionLabel(
    BuildContext context,
    String text, {
    required IconData icon,
    Color? color,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? AppColors.darkSoft : AppColors.slateLightText;
    return Row(
      children: [
        Icon(icon, size: 13, color: color ?? muted),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.2,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: color ?? muted,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildHostGroupInlineSection(
    BuildContext context,
    AppStrings s,
    _PeerHostGroup group,
  ) {
    final host = group.hostPeer;
    if (host == null) return const SizedBox.shrink();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final muted = isDark ? AppColors.darkSoft : AppColors.slateLightText;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final borderCol = _hostGroupBorder(isDark);
    final isOnline = host.isOnline;

    final agents = group.availableAgents;
    final clis = isOnline ? group.installedClis : const <HostInstalledCli>[];

    return Container(
      key: ValueKey('peers-host-inline-${group.key}'),
      margin: const EdgeInsets.only(bottom: 8, top: 2),
      padding: const EdgeInsets.fromLTRB(9, 9, 9, 9),
      decoration: BoxDecoration(
        color: _hostGroupPanelBg(isDark),
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: borderCol),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (agents.isNotEmpty) ...[
            _buildHostSectionLabel(
              context,
              s.t(
                '추가 가능한 하위 봇 ${agents.length}',
                '${agents.length} available sub-bot${agents.length == 1 ? '' : 's'}',
              ),
              icon: Icons.smart_toy_outlined,
              color: accentFg,
            ),
            const SizedBox(height: 6),
            for (final agent in agents)
              _buildHostAgentRow(
                context,
                s,
                host,
                agent,
                isDark: isDark,
                borderCol: borderCol,
                muted: muted,
                accentFg: accentFg,
                cs: cs,
              ),
          ],
          if (agents.isNotEmpty && clis.isNotEmpty)
            const SizedBox(height: 4),
          if (clis.isNotEmpty) ...[
            _buildHostSectionLabel(
              context,
              s.t('설치된 CLI 바로 추가', 'Add installed CLI'),
              icon: Icons.terminal_outlined,
              color: accentFg,
            ),
            const SizedBox(height: 6),
            Wrap(
              key: ValueKey('peers-host-cli-wrap-${group.key}'),
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final cli in clis)
                  _buildHostCliAddChip(
                    context,
                    s,
                    host,
                    cli,
                    isDark: isDark,
                    accentFg: accentFg,
                    borderCol: borderCol,
                    muted: muted,
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHostAgentRow(
    BuildContext context,
    AppStrings s,
    PeerInfo host,
    HostAgentMeta agent, {
    required bool isDark,
    required Color borderCol,
    required Color muted,
    required Color accentFg,
    required ColorScheme cs,
  }) {
    final agentName = agent.name.trim().isNotEmpty
        ? agent.name.trim()
        : agent.id.trim();
    final inflightKey = '${host.id}:${agent.id}';
    final isRegistering = _registeringHostAgents.contains(inflightKey);
    final isOnline = host.isOnline;

    return Container(
      key: ValueKey('peers-host-agent-row-${host.id}-${agent.id}'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(8, 6, 6, 6),
      decoration: BoxDecoration(
        color: _hostGroupTileBg(isDark),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: borderCol),
      ),
      child: Row(
        children: [
          Icon(
            Icons.smart_toy_outlined,
            size: 16,
            color: isOnline ? accentFg : muted,
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  agentName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 1),
                Row(
                  children: [
                    Flexible(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 0.5,
                        ),
                        decoration: BoxDecoration(
                          color: isDark
                              ? const Color(0xFF1E293B)
                              : const Color(0xFFF1F5F9),
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                        child: Text(
                          s.t('미등록', 'Unregistered'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            color: muted,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      flex: 2,
                      child: Text(
                        agent.id,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10,
                          fontFamily: 'monospace',
                          color: muted,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          if (isOnline)
            Semantics(
              button: true,
              label: s.t('$agentName 등록', 'Register $agentName'),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 36),
                child: FilledButton.tonal(
                  key: ValueKey(
                    'peers-host-agent-register-${host.id}-${agent.id}',
                  ),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact,
                    textStyle: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  onPressed: isRegistering
                      ? null
                      : () => unawaited(
                          _registerHostAgentInline(context, s, host, agent),
                        ),
                  child: isRegistering
                      ? SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            color: cs.onSurface.withValues(alpha: 0.7),
                          ),
                        )
                      : Text(
                          s.t('+ 등록', '+ Register'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                ),
              ),
            )
          else
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: isDark
                    ? const Color(0xFF1E293B)
                    : const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(AppRadius.pill),
              ),
              child: Text(
                s.t('오프라인', 'Offline'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w700,
                  color: muted,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHostCliAddChip(
    BuildContext context,
    AppStrings s,
    PeerInfo host,
    HostInstalledCli cli, {
    required bool isDark,
    required Color accentFg,
    required Color borderCol,
    required Color muted,
  }) {
    final inflightKey = '${host.id}:${cli.cli.trim()}';
    final isAdding = _addingHostClis.contains(inflightKey);
    final label = cli.displayLabel;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 168, minHeight: 34),
      child: OutlinedButton.icon(
        key: ValueKey('peers-host-cli-add-${host.id}-${cli.cli}'),
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 34),
          padding: const EdgeInsets.symmetric(horizontal: 9),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.compact,
          side: BorderSide(color: borderCol),
          foregroundColor: accentFg,
          textStyle: const TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
          ),
        ),
        onPressed: isAdding
            ? null
            : () => unawaited(_quickAddHostCliInline(context, s, host, cli)),
        icon: isAdding
            ? SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                  strokeWidth: 1.8,
                  color: accentFg,
                ),
              )
            : const Icon(Icons.add_rounded, size: 15),
        label: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: isAdding ? muted : accentFg),
        ),
      ),
    );
  }

  Widget _buildHostCountPill({
    required String key,
    required String text,
    required Color fg,
    required Color bg,
    required Color border,
  }) {
    return Container(
      key: ValueKey(key),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: border, width: 0.8),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w700,
          fontFeatures: const [FontFeature.tabularFigures()],
          color: fg,
        ),
      ),
    );
  }

  Widget _buildHostGroupHeader(
    BuildContext context,
    AppStrings s,
    _PeerHostGroup group, {
    required bool isCollapsed,
    required VoidCallback onToggle,
  }) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final host = group.hostPeer;
    final total = group.bots.length;
    final online = group.onlineCount;
    final isHostOffline = host != null && !host.isOnline;
    final offlineMuted = isDark
        ? const Color(0xFF94A3B8)
        : AppColors.slateLightText;
    final borderSubtle = isDark
        ? AppColors.darkBorderSubtle
        : AppColors.lightBorder;

    // Health badge palette with mathematical WCAG AA >= 4.5:1 in light & dark.
    final (Color healthFg, Color healthBg) = (total > 0 && online == total)
        ? (
            isDark ? AppColors.livePillText : const Color(0xFF065F46),
            isDark ? AppColors.livePillBg : const Color(0xFFECFDF5),
          )
        : (online > 0)
        ? (
            isDark ? const Color(0xFFFCD34D) : const Color(0xFF92400E),
            isDark ? const Color(0xFF2B2108) : const Color(0xFFFFFBEB),
          )
        : (
            isDark ? const Color(0xFFFDA4AF) : AppColors.roseLightText,
            isDark ? const Color(0xFF31121B) : const Color(0xFFFFF1F2),
          );

    final isDotOnline = host != null ? host.isOnline : online > 0;
    final dotColor = isDotOnline ? AppColors.emerald : offlineMuted;
    final healthText = s.t('$online/$total 온라인', '$online/$total online');
    final headerTitle = '${group.label} ($total)';

    return Container(
      key: ValueKey('peers-host-header-${group.key}'),
      margin: const EdgeInsets.only(top: 3, bottom: 3),
      decoration: BoxDecoration(
        color: isDark ? AppColors.darkPanel : AppColors.lightCard,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(
          color: isDark ? AppColors.darkBorderSubtle : AppColors.lightBorder,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Semantics(
              button: true,
              expanded: !isCollapsed,
              label: s.t(
                '${group.label}, $healthText, ${isCollapsed ? "펼치기" : "접기"}',
                '${group.label}, $healthText, ${isCollapsed ? "expand" : "collapse"}',
              ),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  key: ValueKey('peers-host-toggle-${group.key}'),
                  borderRadius: BorderRadius.circular(AppRadius.card),
                  onTap: onToggle,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 48),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(6, 4, 4, 4),
                      child: Row(
                        children: [
                          Icon(
                            isCollapsed
                                ? Icons.chevron_right_rounded
                                : Icons.expand_more_rounded,
                            size: 19,
                            color: isDark
                                ? AppColors.darkSoft
                                : AppColors.slateLightText,
                          ),
                          const SizedBox(width: 3),
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: isDotOnline
                                  ? dotColor
                                  : Colors.transparent,
                              shape: BoxShape.circle,
                              border: isDotOnline
                                  ? null
                                  : Border.all(
                                      color: offlineMuted,
                                      width: 1.6,
                                    ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Icon(
                            group.isStandalone
                                ? Icons.smart_toy_outlined
                                : Icons.dns_outlined,
                            size: 15,
                            color: isDotOnline ? cs.primary : offlineMuted,
                          ),
                          const SizedBox(width: 5),
                          Expanded(
                            child: Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  headerTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                    color: isHostOffline ? offlineMuted : null,
                                  ),
                                ),
                                Container(
                                  key: ValueKey(
                                    'peers-host-health-${group.key}',
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 1.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: healthBg,
                                    borderRadius: BorderRadius.circular(AppRadius.pill),
                                    border: Border.all(
                                      color: healthFg.withValues(alpha: 0.4),
                                      width: 0.8,
                                    ),
                                  ),
                                  child: Text(
                                    healthText,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w700,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                      color: healthFg,
                                    ),
                                  ),
                                ),
                                if (isHostOffline)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 1.5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: isDark
                                          ? const Color(0xFF1E293B)
                                          : const Color(0xFFF1F5F9),
                                      borderRadius: BorderRadius.circular(AppRadius.pill),
                                    ),
                                    child: Text(
                                      s.t('오프라인', 'OFFLINE'),
                                      style: TextStyle(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w700,
                                        color: offlineMuted,
                                      ),
                                    ),
                                  ),
                                if (host != null &&
                                    _shouldShowAdapterUpdateBadge(host))
                                  _buildAdapterUpdateBadge(context, s, host),
                                // Web-parity compact counts: registered / total
                                // discovered host agents + installed CLI count.
                                if (group.totalAgentCount > 0)
                                  _buildHostCountPill(
                                    key:
                                        'peers-host-agents-pill-${group.key}',
                                    text: s.t(
                                      '등록 ${group.registeredAgentCount.clamp(0, group.totalAgentCount)}/${group.totalAgentCount}',
                                      'Reg ${group.registeredAgentCount.clamp(0, group.totalAgentCount)}/${group.totalAgentCount}',
                                    ),
                                    fg: isHostOffline
                                        ? offlineMuted
                                        : (isDark
                                              ? AppColors.teal
                                              : AppColors.chatUnreadLight),
                                    bg: isDark
                                        ? AppColors.primaryBg
                                        : const Color(0xFFF0FDFA),
                                    border: (isHostOffline
                                            ? offlineMuted
                                            : (isDark
                                                  ? AppColors.teal
                                                  : AppColors
                                                        .chatUnreadLight))
                                        .withValues(alpha: 0.35),
                                  ),
                                if (group.installedClis.isNotEmpty)
                                  _buildHostCountPill(
                                    key: 'peers-host-cli-pill-${group.key}',
                                    text: 'CLI ${group.installedClis.length}',
                                    fg: isHostOffline
                                        ? offlineMuted
                                        : (isDark
                                              ? AppColors.darkSoft
                                              : AppColors.slateLightText),
                                    bg: isDark
                                        ? const Color(0xFF1E293B)
                                        : const Color(0xFFF1F5F9),
                                    border: borderSubtle,
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Semantics(
            button: true,
            label: s.t(
              '${group.label} 상태 새로고침',
              'Refresh ${group.label} status',
            ),
            child: IconButton(
              key: ValueKey('peers-host-refresh-${group.key}'),
              tooltip: s.t('새로고침', 'Refresh'),
              style: IconButton.styleFrom(
                minimumSize: const Size(48, 48),
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.standard,
                tapTargetSize: MaterialTapTargetSize.padded,
              ),
              icon: Icon(
                Icons.refresh_rounded,
                size: 18,
                color: isDark ? AppColors.teal : AppColors.chatUnreadLight,
              ),
              onPressed: _refreshingPeers ? null : () => _refreshPeers(s),
            ),
          ),
          if (host != null) ...[
            Semantics(
              button: true,
              label: s.t('CLI 데몬 관리', 'Manage CLI Daemons'),
              child: IconButton(
                key: const ValueKey('peer-manage-cli-btn'),
                tooltip: s.t('CLI 데몬 관리', 'Manage CLI Daemons'),
                style: IconButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.standard,
                  tapTargetSize: MaterialTapTargetSize.padded,
                ),
                icon: Icon(
                  Icons.terminal_rounded,
                  size: 17,
                  color: isDark ? AppColors.teal : AppColors.chatUnreadLight,
                ),
                onPressed: () => _showHostCliDaemonSheet(context, host),
              ),
            ),
            IconButton(
              key: ValueKey('peer-edit-${host.id}'),
              tooltip: s.t('호스트 수정', 'Edit Host'),
              style: IconButton.styleFrom(
                minimumSize: const Size(48, 48),
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.standard,
                tapTargetSize: MaterialTapTargetSize.padded,
              ),
              icon: Icon(
                Icons.edit_outlined,
                size: 16,
                color: isHostOffline ? offlineMuted : null,
              ),
              onPressed: () => _showEditPeerSheet(context, host),
            ),
            IconButton(
              key: ValueKey('peer-delete-${host.id}'),
              tooltip: s.t('호스트 삭제', 'Delete Host'),
              style: IconButton.styleFrom(
                minimumSize: const Size(48, 48),
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.standard,
                tapTargetSize: MaterialTapTargetSize.padded,
              ),
              icon: Icon(
                Icons.delete_outline,
                size: 16,
                color: isDark ? AppColors.rose : AppColors.roseLightText,
              ),
              onPressed: () => _confirmDeletePeer(context, host),
            ),
          ],
        ],
      ),
    );
  }

  Widget _metricCell({
    required BuildContext context,
    required String filterKey,
    required String label,
    required String value,
    required Color color,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isSelected = _metricFilter == filterKey;
    final labelColor = isSelected
        ? color
        : (isDark ? AppColors.darkSoft : AppColors.slateLightText);
    return Expanded(
      child: Semantics(
        button: true,
        selected: isSelected,
        label: '$label $value',
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: ValueKey('peers-metric-$filterKey'),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: () {
              setState(() {
                _metricFilter = (_metricFilter == filterKey)
                    ? 'total'
                    : filterKey;
              });
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Container(
                margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 5),
                decoration: BoxDecoration(
                  color: isSelected
                      ? color.withValues(alpha: isDark ? 0.16 : 0.12)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: isSelected
                        ? color.withValues(alpha: 0.65)
                        : Colors.transparent,
                    width: 1.2,
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        value,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.3,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: color,
                        ),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: isSelected
                            ? FontWeight.w700
                            : FontWeight.w600,
                        letterSpacing: 0.2,
                        color: labelColor,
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
  }

  Widget _metricDivider(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      width: 0.7,
      margin: const EdgeInsets.symmetric(vertical: 4),
      color: isDark ? AppColors.darkBorderSubtle : AppColors.lightBorder,
    );
  }

  String _peerMonogram(String label) {
    final clean = label.trim();
    if (clean.isEmpty) return '?';
    final runes = clean.runes.toList();
    if (runes.length == 1) return String.fromCharCode(runes.first);
    if (runes.first >= 0xAC00 && runes.first <= 0xD7A3) {
      return String.fromCharCodes(runes.take(2));
    }
    return String.fromCharCode(runes.first).toUpperCase();
  }

  Future<void> _handlePeerReconnect(
    BuildContext context,
    AppStrings s,
    PeerInfo peer, {
    required String mode,
  }) async {
    final reqMode = mode == 'restart' ? 'restart' : 'probe';
    if (reqMode == 'restart') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          title: Text(s.t('브리지 재시작', 'Restart Bridge')),
          content: Text(
            s.t(
              '${peer.label} 브리지 프로세스를 재시작할까요? 약 3초 뒤 자동 복구됩니다.',
              'Restart the bridge process for ${peer.label}? It will recover automatically in ~3 seconds.',
            ),
          ),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 48),
                tapTargetSize: MaterialTapTargetSize.padded,
              ),
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: Text(s.t('취소', 'Cancel')),
            ),
            FilledButton(
              key: const ValueKey('peer-restart-confirm-btn'),
              style: FilledButton.styleFrom(
                minimumSize: const Size(48, 48),
                tapTargetSize: MaterialTapTargetSize.padded,
              ),
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: Text(s.t('재시작', 'Restart')),
            ),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return;
    }

    final result = await controller.reconnectPeer(peer.id, mode: reqMode);
    if (!context.mounted) return;
    final via = (result.deliveredVia ?? '').trim();
    final msg = result.ok
        ? (reqMode == 'restart'
                  ? s.t('브리지 재시작을 요청했습니다', 'Bridge restart requested')
                  : s.t('연결 재점검을 요청했습니다', 'Connection probe requested')) +
              (via.isNotEmpty ? ' ($via)' : '')
        : ((result.error ?? '').trim().isNotEmpty
              ? result.error!.trim()
              : s.t('재연결 요청에 실패했습니다.', 'Reconnect request failed.'));
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 3),
          content: Text(msg),
        ),
      );
  }

  Widget _buildHubBotCard(BuildContext context, AppStrings s) {
    final hubbot = controller.hubbot;
    if (hubbot == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isWorking = hubbot.isWorking;
    final statusColor = isWorking
        ? (isDark ? AppColors.cyan : AppColors.cyanLightText)
        : (isDark ? AppColors.emerald : AppColors.emeraldLightText);
    final modeLabel = hubbot.isAutonomous
        ? s.t('AI 자율', 'AI Autonomous')
        : s.t('기본 모드', 'Built-in');
    final detail = hubbot.activityDetail.trim();
    final summary = detail.isNotEmpty
        ? detail
        : (hubbot.summary.trim().isNotEmpty
              ? hubbot.summary.trim()
              : s.t(
                  '내 봇·업무·설정을 안내하는 기본 내장 AI',
                  'Built-in AI guide for bots, tasks & settings',
                ));
    return Card(
      margin: EdgeInsets.zero,
      color: isDark
          ? AppColors.teal.withValues(alpha: 0.10)
          : AppColors.teal.withValues(alpha: 0.06),
      child: InkWell(
        key: const ValueKey('peers-hubbot-card'),
        borderRadius: BorderRadius.circular(AppRadius.lg),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => ChatRoomScreen(
                controller: controller,
                roomId: hubbot.roomId.trim().isNotEmpty
                    ? hubbot.roomId.trim()
                    : 'direct:hubbot',
              ),
            ),
          );
        },
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              BotAvatarWidget(
                key: const ValueKey('peers-hubbot-avatar'),
                characterOverride: hubbot.avatarId.trim().isNotEmpty
                    ? hubbot.avatarId.trim()
                    : 'spark',
                colorOverride: hubbot.avatarColor.trim().isNotEmpty
                    ? hubbot.avatarColor.trim()
                    : 'teal',
                size: 42,
                isOffline: !hubbot.online,
                slimeState: resolveBotSlimeState(
                  status: hubbot.online ? hubbot.status : 'offline',
                  activity: hubbot.activity,
                  isBusy: isWorking,
                ),
                animate: false,
                semanticLabel: s.t('허브봇 아바타', 'HubBot avatar'),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          s.t('허브봇', 'HubBot'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.2,
                          ),
                        ),
                        Container(
                          key: const ValueKey('peers-hubbot-mode-badge'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.teal.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Text(
                            modeLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: isDark
                                  ? AppColors.teal
                                  : AppColors.chatUnreadLight,
                            ),
                          ),
                        ),
                        Container(
                          key: const ValueKey('peers-hubbot-status-badge'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: statusColor.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Text(
                            isWorking
                                ? s.t('작업 중', 'Working')
                                : s.t('대기 중', 'Idle'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: statusColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      isWorking
                          ? '${s.t('입력 중…', 'Typing…')}${detail.isNotEmpty ? ' · $detail' : ''}'
                          : summary,
                      key: const ValueKey('peers-hubbot-summary'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.35,
                        fontWeight: isWorking ? FontWeight.w600 : null,
                        color: isWorking
                            ? statusColor
                            : cs.onSurface.withValues(alpha: 0.78),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: cs.onSurface.withValues(alpha: 0.55),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPeerCard(BuildContext context, AppStrings s, PeerInfo peer) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isOffline = !peer.isOnline;
    final isDegraded = peer.isBackendDegraded;
    final degradedColor = isDark
        ? AppColors.amber
        : const Color(0xFF92400E);
    final offlineTextColor = isDark
        ? const Color(0xFF94A3B8)
        : AppColors.slateLightText;
    final avatarAccent = AppColors.avatarColorFor(peer.id);
    final List<Color> avatarGrad = isOffline
        ? (isDark
              ? const [Color(0xFF475569), Color(0xFF334155)]
              : const [Color(0xFF64748B), Color(0xFF475569)])
        : [avatarAccent, Color.lerp(avatarAccent, Colors.black, 0.16)!];
    final stateColor = peer.muted
        ? (isDark ? AppColors.rose : AppColors.roseLightText)
        : !peer.isOnline
        ? offlineTextColor
        : isDegraded
        ? degradedColor
        : peer.isWorking
        ? (isDark ? AppColors.cyan : AppColors.cyanLightText)
        : peer.isWaiting
        ? (isDark ? AppColors.amber : AppColors.amberLightText)
        : (isDark ? AppColors.emerald : AppColors.emeraldLightText);
    final stateText = peer.muted
        ? s.t('일시정지', 'PAUSED')
        : !peer.isOnline
        ? s.t('오프라인', 'OFFLINE')
        : isDegraded
        ? s.t('API 끊김', 'API Degraded')
        : peer.isWorking
        ? s.t('작업중', 'WORKING')
        : peer.isWaiting
        ? s.t('확인대기', 'WAITING')
        : s.t('온라인', 'ONLINE');

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: isOffline
          ? (isDark ? AppColors.darkCard : AppColors.lightCard).withValues(
              alpha: 0.52,
            )
          : null,
      child: InkWell(
        key: ValueKey('peer-card-${peer.id}'),
        borderRadius: BorderRadius.circular(AppRadius.lg),
        onTap: () => _showPeerQuickActionSheet(context, peer),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          if (!peer.isHuman)
                            BotAvatarWidget(
                              key: ValueKey('peer-card-avatar-${peer.id}'),
                              peer: peer,
                              size: 42,
                              isOffline: isOffline,
                              slimeState: resolveBotSlimeState(
                                status: isOffline ? 'offline' : peer.status,
                                activity: peer.activity,
                                isBusy: peer.isWorking,
                              ),
                              fallbackMonogram: _peerMonogram(peer.label),
                            )
                          else
                            Container(
                              width: 42,
                              height: 42,
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: avatarGrad,
                                ),
                                borderRadius: BorderRadius.circular(
                                  AppRadius.avatar(42),
                                ),
                                boxShadow: isOffline
                                    ? const []
                                    : [
                                        BoxShadow(
                                          color: Colors.black.withValues(
                                            alpha: isDark ? 0.28 : 0.10,
                                          ),
                                          blurRadius: 3,
                                          offset: const Offset(0, 1),
                                        ),
                                      ],
                              ),
                              alignment: Alignment.center,
                              child: Text(
                                _peerMonogram(peer.label),
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.2,
                                ),
                              ),
                            ),
                          Positioned(
                            right: -2,
                            bottom: -2,
                            child: Container(
                              width: 12,
                              height: 12,
                              decoration: BoxDecoration(
                                color: isOffline && !peer.muted
                                    ? (isDark
                                          ? AppColors.darkCard
                                          : AppColors.lightCard)
                                    : stateColor,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: isOffline && !peer.muted
                                      ? offlineTextColor
                                      : (isDark
                                            ? AppColors.darkCard
                                            : AppColors.lightCard),
                                  width: 2,
                                ),
                                boxShadow: !isOffline && !peer.muted
                                    ? [
                                        BoxShadow(
                                          color: stateColor.withValues(
                                            alpha: 0.55,
                                          ),
                                          blurRadius: 5,
                                        ),
                                      ]
                                    : const [],
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    peer.label,
                                    key: ValueKey('peer-label-${peer.id}'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.2,
                                      color: isOffline
                                          ? offlineTextColor
                                          : null,
                                    ),
                                  ),
                                ),
                                if (peer.notifyMuted) ...[
                                  const SizedBox(width: 5),
                                  Tooltip(
                                    message: s.t('알림 꺼짐', 'Alerts muted'),
                                    child: Icon(
                                      Icons.notifications_off_outlined,
                                      key: ValueKey(
                                        'peer-notify-muted-badge-${peer.id}',
                                      ),
                                      size: 14,
                                      color: isDark
                                          ? AppColors.amber
                                          : AppColors.amberLightText,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'ID: ${peer.id}${peer.hostAlias != null ? ' · ${peer.hostAlias}' : ''}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                fontFamily: 'monospace',
                                color: isOffline
                                    ? offlineTextColor
                                    : cs.onSurface.withValues(
                                        alpha: isDark ? 0.72 : 0.68,
                                      ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      key: isDegraded && !peer.muted
                          ? ValueKey('peer-degraded-badge-${peer.id}')
                          : null,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: stateColor.withValues(
                          alpha: isDark ? 0.15 : 0.08,
                        ),
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                        border: Border.all(
                          color: stateColor.withValues(alpha: 0.35),
                          width: 0.8,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (isDegraded && !peer.muted)
                            KubaiDuoIcon(
                              KubaiIconName.warning,
                              size: 12,
                              color: stateColor,
                            )
                          else
                            Container(
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: isOffline && !peer.muted
                                    ? Colors.transparent
                                    : stateColor,
                                shape: BoxShape.circle,
                                border: isOffline && !peer.muted
                                    ? Border.all(color: stateColor, width: 1.3)
                                    : null,
                              ),
                            ),
                          const SizedBox(width: 4),
                          Text(
                            stateText,
                            key: ValueKey('peer-state-text-${peer.id}'),
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: stateColor,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (_shouldShowAdapterUpdateBadge(peer)) ...[
                      const SizedBox(height: 5),
                      _buildAdapterUpdateBadge(context, s, peer),
                    ],
                  ],
                ),
              ],
            ),
            if (peer.activityDetail.isNotEmpty || peer.summary.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                peer.activityDetail.isNotEmpty
                    ? peer.activityDetail
                    : peer.summary,
                key: ValueKey('peer-activity-${peer.id}'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.35,
                  color: isOffline
                      ? offlineTextColor
                      : cs.onSurface.withValues(alpha: 0.78),
                ),
              ),
            ],
            if (isDegraded) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0xFF2B2111)
                      : const Color(0xFFFFFBEB),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: degradedColor.withValues(alpha: 0.38),
                    width: 0.9,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (peer.muted) ...[
                      Row(
                        key: ValueKey('peer-degraded-badge-${peer.id}'),
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          KubaiDuoIcon(
                            KubaiIconName.warning,
                            size: 13,
                            color: degradedColor,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            s.t('API 끊김', 'API Degraded'),
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: degradedColor,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                    ],
                    if ((peer.backendError ?? '').trim().isNotEmpty) ...[
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: KubaiDuoIcon(
                              KubaiIconName.warning,
                              size: 14,
                              color: degradedColor,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              peer.backendError!.trim(),
                              key: ValueKey('peer-degraded-error-${peer.id}'),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.35,
                                fontWeight: FontWeight.w500,
                                color: isDark
                                    ? AppColors.darkText
                                    : const Color(0xFF78350F),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                    ],
                    ListenableBuilder(
                      listenable: controller,
                      builder: (ctx, _) {
                        final reconnecting = controller.isReconnectingPeer(
                          peer.id,
                        );
                        return Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            OutlinedButton.icon(
                              key: ValueKey('peer-probe-btn-${peer.id}'),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: degradedColor,
                                side: BorderSide(
                                  color: degradedColor.withValues(alpha: 0.55),
                                ),
                                minimumSize: const Size(48, 48),
                                tapTargetSize: MaterialTapTargetSize.padded,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(AppRadius.sm),
                                ),
                              ),
                              onPressed: reconnecting
                                  ? null
                                  : () => unawaited(
                                      _handlePeerReconnect(
                                        context,
                                        s,
                                        peer,
                                        mode: 'probe',
                                      ),
                                    ),
                              icon: reconnecting
                                  ? SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: degradedColor,
                                      ),
                                    )
                                  : KubaiDuoIcon(
                                      KubaiIconName.refresh,
                                      size: 15,
                                      color: degradedColor,
                                    ),
                              label: Text(
                                s.t('연결 재점검', 'Probe'),
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            OutlinedButton.icon(
                              key: ValueKey('peer-restart-btn-${peer.id}'),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: degradedColor,
                                side: BorderSide(
                                  color: degradedColor.withValues(alpha: 0.55),
                                ),
                                minimumSize: const Size(48, 48),
                                tapTargetSize: MaterialTapTargetSize.padded,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(AppRadius.sm),
                                ),
                              ),
                              onPressed: reconnecting
                                  ? null
                                  : () => unawaited(
                                      _handlePeerReconnect(
                                        context,
                                        s,
                                        peer,
                                        mode: 'restart',
                                      ),
                                    ),
                              icon: KubaiDuoIcon(
                                KubaiIconName.bolt,
                                size: 15,
                                color: degradedColor,
                              ),
                              label: Text(
                                s.t('브리지 재시작', 'Restart'),
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton.tonalIcon(
                  key: ValueKey('peer-chat-${peer.id}'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    tapTargetSize: MaterialTapTargetSize.padded,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                    ),
                  ),
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => ChatRoomScreen(
                            controller: controller,
                            roomId: 'direct:${peer.id}',
                          ),
                        ),
                      );
                    },
                    icon: const Icon(
                      Icons.chat_bubble_outline_rounded,
                      size: 15,
                    ),
                    label: Text(
                      s.t('대화', 'Chat'),
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                  _peerIconAction(
                    key: ValueKey('peer-notify-mute-${peer.id}'),
                    context: context,
                    tooltip: peer.notifyMuted
                        ? s.t('알림 켜기', 'Unmute alerts')
                        : s.t('알림 끄기', 'Mute alerts'),
                    icon: peer.notifyMuted
                        ? Icons.notifications_off_outlined
                        : Icons.notifications_outlined,
                    color: peer.notifyMuted
                        ? AppColors.amberTextFor(Theme.of(context).brightness)
                        : null,
                    onTap: () async {
                      final next = !peer.notifyMuted;
                      final ok = await controller.setPeerNotifyMuted(
                        peer.id,
                        next,
                      );
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context)
                        ..hideCurrentSnackBar()
                        ..showSnackBar(
                          SnackBar(
                            duration: const Duration(seconds: 2),
                            content: Text(
                              ok
                                  ? (next
                                        ? s.t(
                                            '${peer.label} 알림을 껐습니다',
                                            'Muted alerts for ${peer.label}',
                                          )
                                        : s.t(
                                            '${peer.label} 알림을 켰습니다',
                                            'Unmuted alerts for ${peer.label}',
                                          ))
                                  : s.t(
                                      '알림 설정을 변경하지 못했습니다.',
                                      'Failed to update alert setting.',
                                    ),
                            ),
                          ),
                        );
                    },
                  ),
                  _peerIconAction(
                    key: ValueKey('peer-voice-${peer.id}'),
                    context: context,
                    tooltip: s.t('목소리 설정', 'Bot Voice'),
                    icon: Icons.record_voice_over_outlined,
                    color: isDark ? AppColors.teal : AppColors.lightTeal,
                    onTap: () => showBotVoicePickerSheet(
                      context,
                      controller,
                      peer,
                    ),
                  ),
                  if (peer.needsMcpSetup)
                    _peerIconAction(
                      key: ValueKey('peer-mcp-${peer.id}'),
                      context: context,
                      tooltip: s.t('앱 연결 방법', 'Connect App'),
                      icon: Icons.extension_outlined,
                      onTap: () => _showMcpConfigSheet(context, peer),
                    ),
                  _peerIconAction(
                    context: context,
                    tooltip: peer.muted
                        ? s.t('재개', 'Resume')
                        : s.t('정지', 'Pause'),
                    icon: peer.muted
                        ? Icons.play_arrow_rounded
                        : Icons.pause_rounded,
                    onTap: () => controller.togglePeerMute(peer),
                  ),
                  _peerIconAction(
                    key: ValueKey('peer-diagnostics-btn-${peer.id}'),
                    context: context,
                    tooltip: s.t('진단 정보', 'Diagnostics'),
                    icon: Icons.monitor_heart_outlined,
                    color: isDark ? AppColors.cyan : AppColors.cyanLightText,
                    onTap: () => _showPeerDiagnosticsSheet(context, peer),
                  ),
                  _peerIconAction(
                    key: ValueKey('peer-edit-${peer.id}'),
                    context: context,
                    tooltip: s.t('수정', 'Edit'),
                    icon: Icons.edit_outlined,
                    onTap: () => _showEditPeerSheet(context, peer),
                  ),
                  _peerIconAction(
                    key: ValueKey('peer-delete-${peer.id}'),
                    context: context,
                    tooltip: s.t('삭제', 'Delete'),
                    icon: Icons.delete_outline_rounded,
                    color: isDark ? AppColors.rose : AppColors.roseLightText,
                    onTap: () => _confirmDeletePeer(context, peer),
                  ),
                ],
              ),
          ],
        ),
        ),
      ),
    );
  }

  Widget _peerIconAction({
    Key? key,
    required BuildContext context,
    required String tooltip,
    required IconData icon,
    required VoidCallback onTap,
    Color? color,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final iconColor = color ?? cs.onSurface.withValues(alpha: isDark ? 0.78 : 0.72);
    return Semantics(
      button: true,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          child: InkWell(
            key: key,
            onTap: onTap,
            borderRadius: BorderRadius.circular(AppRadius.sm),
            child: Center(
              widthFactor: 1.0,
              heightFactor: 1.0,
              child: Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: (color ?? cs.onSurface).withValues(
                    alpha: isDark ? 0.08 : 0.06,
                  ),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
                alignment: Alignment.center,
                child: Icon(icon, size: 17, color: iconColor),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PeerQuickActionSheet extends StatelessWidget {
  const _PeerQuickActionSheet({
    required this.controller,
    required this.peer,
    required this.s,
    required this.onOpenChat,
    required this.onToggleNotifyMute,
    required this.onOpenVoice,
    required this.onOpenAvatar,
    required this.onTogglePause,
    required this.onWake,
    required this.onEdit,
    required this.onDiagnostics,
    this.onManageCliDaemons,
  });

  final HubController controller;
  final PeerInfo peer;
  final AppStrings s;
  final VoidCallback onOpenChat;
  final VoidCallback onToggleNotifyMute;
  final VoidCallback onOpenVoice;
  final VoidCallback onOpenAvatar;
  final VoidCallback onTogglePause;
  final VoidCallback onWake;
  final VoidCallback onEdit;
  final VoidCallback onDiagnostics;
  final VoidCallback? onManageCliDaemons;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final amberFg = AppColors.amberTextFor(Theme.of(context).brightness);
    final mutedColor = cs.onSurface.withValues(alpha: isDark ? 0.76 : 0.72);

    return AppSheetSafeArea(
      child: SingleChildScrollView(
        key: ValueKey('peer-quick-action-sheet-${peer.id}'),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 0, 10),
              child: Row(
                children: [
                  if (!peer.isHuman) ...[
                    BotAvatarWidget(
                      peer: peer,
                      size: 40,
                      isOffline: !peer.isOnline,
                      slimeState: resolveBotSlimeState(
                        status: peer.status,
                        activity: peer.activity,
                        isBusy: peer.isWorking,
                      ),
                    ),
                    const SizedBox(width: 12),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          peer.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 16.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'ID: ${peer.id}${peer.hostAlias != null ? ' · ${peer.hostAlias}' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontFamily: 'monospace',
                            color: mutedColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    style: IconButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      visualDensity: VisualDensity.standard,
                    ),
                    tooltip: s.t('닫기', 'Close'),
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            KubaiMenuCard(
              children: [
                KubaiMenuRow(
                  key: ValueKey('peer-quick-chat-${peer.id}'),
                  icon: KubaiIconName.chat,
                  accentColor: accentFg,
                  semanticLabel: s.t('${peer.label}와 대화하기', 'Chat with ${peer.label}'),
                  label: s.t('대화', 'Chat'),
                  onTap: onOpenChat,
                ),
                KubaiMenuRow(
                  key: ValueKey('peer-quick-notify-${peer.id}'),
                  icon: peer.notifyMuted
                      ? KubaiIconName.bell
                      : KubaiIconName.bellOff,
                  accentColor: amberFg,
                  semanticLabel: peer.notifyMuted
                      ? s.t('알림 켜기', 'Unmute Alerts')
                      : s.t('알림 끄기', 'Mute Alerts'),
                  label: peer.notifyMuted
                      ? s.t('알림 켜기', 'Unmute Alerts')
                      : s.t('알림 끄기', 'Mute Alerts'),
                  onTap: onToggleNotifyMute,
                ),
                KubaiMenuRow(
                  key: ValueKey('peer-quick-voice-${peer.id}'),
                  icon: KubaiIconName.mic,
                  accentColor: accentFg,
                  semanticLabel: s.t('목소리 설정', 'Voice Settings'),
                  label: s.t('목소리 설정', 'Voice Settings'),
                  onTap: onOpenVoice,
                ),
                if (!peer.isHuman)
                  KubaiMenuRow(
                    key: ValueKey('peer-quick-avatar-${peer.id}'),
                    icon: KubaiIconName.palette,
                    accentColor: accentFg,
                    semanticLabel: s.t('아바타 꾸미기', 'Customize Avatar'),
                    label: s.t('아바타 꾸미기', 'Customize Avatar'),
                    onTap: onOpenAvatar,
                  ),
                KubaiMenuRow(
                  key: ValueKey('peer-quick-pause-${peer.id}'),
                  icon: peer.muted ? KubaiIconName.play : KubaiIconName.pause,
                  accentColor: isDark ? AppColors.cyan : AppColors.cyanLightText,
                  semanticLabel: peer.muted
                      ? s.t('재개', 'Resume')
                      : s.t('일시정지', 'Pause'),
                  label: peer.muted
                      ? s.t('재개', 'Resume')
                      : s.t('일시정지', 'Pause'),
                  onTap: onTogglePause,
                ),
                if (!peer.isOnline)
                  KubaiMenuRow(
                    key: ValueKey('peer-quick-wake-${peer.id}'),
                    icon: KubaiIconName.zap,
                    accentColor: isDark
                        ? AppColors.emerald
                        : AppColors.emeraldLightText,
                    semanticLabel: s.t('봇 깨우기', 'Wake Bot'),
                    label: s.t('깨우기', 'Wake'),
                    onTap: onWake,
                  ),
                if (peer.isHost && onManageCliDaemons != null)
                  KubaiMenuRow(
                    key: ValueKey('peer-quick-manage-cli-${peer.id}'),
                    icon: KubaiIconName.laptop,
                    accentColor: accentFg,
                    semanticLabel: s.t('CLI 데몬 관리', 'Manage CLI Daemons'),
                    label: s.t('CLI 데몬 관리', 'Manage CLI Daemons'),
                    subtitle: s.t(
                      '감지된 CLI 1탭 등록 · ON/OFF · cwd · 자동승인 설정',
                      '1-tap register installed CLIs · ON/OFF · cwd · auto-approve',
                    ),
                    onTap: onManageCliDaemons,
                  ),
                KubaiMenuRow(
                  key: const Key('peer-diagnostics-action'),
                  icon: KubaiIconName.shield,
                  accentColor: isDark ? AppColors.cyan : AppColors.cyanLightText,
                  semanticLabel: s.t('진단 정보 보기', 'View Diagnostics'),
                  label: s.t('진단 정보', 'Diagnostics'),
                  subtitle: s.t(
                    '상태·호스트·방/업무 수 확인 및 요약 복사',
                    'Inspect health, host, room/task counts & copy summary',
                  ),
                  onTap: onDiagnostics,
                ),
                KubaiMenuRow(
                  key: ValueKey('peer-quick-edit-${peer.id}'),
                  icon: KubaiIconName.edit,
                  accentColor: mutedColor,
                  semanticLabel: s.t('봇 정보 수정', 'Edit Bot'),
                  label: s.t('수정', 'Edit'),
                  onTap: onEdit,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Builds a compact plain-text diagnostics summary for [peer].
String buildPeerDiagnosticsSummary({
  required PeerInfo peer,
  required int roomCount,
  required int totalTasks,
  required int activeTasks,
  required int doneTasks,
}) {
  final hostParts = <String>[
    if ((peer.hostAlias ?? '').trim().isNotEmpty) peer.hostAlias!.trim(),
    if ((peer.hostId ?? '').trim().isNotEmpty &&
        peer.hostId!.trim() != (peer.hostAlias ?? '').trim())
      peer.hostId!.trim(),
  ];
  final hostLine = hostParts.isEmpty ? 'Standalone' : hostParts.join(' / ');
  final stateLine = peer.muted
      ? 'paused (${peer.isOnline ? "online" : "offline"})'
      : (peer.isOnline ? 'online (${peer.activity})' : 'offline');
  final lines = <String>[
    'Peer Diagnostics: ${peer.label}',
    'Peer ID: ${peer.id}',
    if ((peer.alias ?? '').trim().isNotEmpty) 'Alias: ${peer.alias!.trim()}',
    'Host: $hostLine${peer.isHost ? ' (Host)' : ''}',
    'State: $stateLine',
    'Last Seen: ${(peer.lastSeen ?? '').trim().isNotEmpty ? peer.lastSeen!.trim() : 'N/A'}',
    if ((peer.role ?? '').trim().isNotEmpty ||
        (peer.kind ?? '').trim().isNotEmpty)
      'Capability: ${[if ((peer.role ?? '').trim().isNotEmpty) peer.role!.trim(), if ((peer.kind ?? '').trim().isNotEmpty) peer.kind!.trim()].join(' / ')}',
    if ((peer.clientAdapter ?? '').trim().isNotEmpty ||
        (peer.clientVersion ?? '').trim().isNotEmpty)
      'Client: ${[if ((peer.clientAdapter ?? '').trim().isNotEmpty) peer.clientAdapter!.trim(), if ((peer.clientVersion ?? '').trim().isNotEmpty) 'v${peer.clientVersion!.trim()}'].join(' ')}',
    'Rooms: $roomCount',
    'Tasks: $totalTasks (active: $activeTasks, done: $doneTasks)',
    'Queued Messages: ${peer.undeliveredCount}',
    'Alerts Muted: ${peer.notifyMuted ? 'yes' : 'no'}',
    if (peer.summary.trim().isNotEmpty) 'Summary: ${peer.summary.trim()}',
  ];
  return lines.join('\n');
}

class _PeerDiagnosticsSheet extends StatelessWidget {
  const _PeerDiagnosticsSheet({
    required this.controller,
    required this.peer,
    required this.s,
  });

  final HubController controller;
  final PeerInfo peer;
  final AppStrings s;

  int _countRoomsForPeer() {
    final matching = <String>{};
    if (controller.allRoomIds.contains('direct:${peer.id}')) {
      matching.add('direct:${peer.id}');
    }
    for (final room in controller.rooms) {
      if (room.members.contains(peer.id)) {
        matching.add(room.id);
      }
    }
    for (final pair in controller.botToBotRooms) {
      if (pair.peerAId == peer.id || pair.peerBId == peer.id) {
        matching.add(pair.id);
      }
    }
    return matching.length;
  }

  String _formatLastSeen(String? raw) {
    final clean = (raw ?? '').trim();
    if (clean.isEmpty) return s.t('기록 없음', 'Never');
    final parsed = DateTime.tryParse(clean);
    if (parsed == null) return clean;
    final diff = DateTime.now().difference(parsed);
    String rel;
    if (diff.isNegative || diff.inSeconds < 60) {
      rel = s.t('방금', 'just now');
    } else if (diff.inMinutes < 60) {
      rel = s.t('${diff.inMinutes}분 전', '${diff.inMinutes}m ago');
    } else if (diff.inHours < 24) {
      rel = s.t('${diff.inHours}시간 전', '${diff.inHours}h ago');
    } else {
      rel = s.t('${diff.inDays}일 전', '${diff.inDays}d ago');
    }
    return '$rel ($clean)';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final mutedColor = cs.onSurface.withValues(alpha: isDark ? 0.76 : 0.72);

    final roomCount = _countRoomsForPeer();
    final peerTasks = controller.tasks
        .where((t) => t.assignees.contains(peer.id))
        .toList();
    final doneTasks = peerTasks
        .where((t) => t.status.trim().toLowerCase() == 'done')
        .length;
    final activeTasks = peerTasks.length - doneTasks;

    final (Color statusFg, Color statusBg, String statusLabel) = peer.muted
        ? (
            isDark ? const Color(0xFFFDA4AF) : AppColors.roseLightText,
            isDark ? const Color(0xFF31121B) : const Color(0xFFFFF1F2),
            s.t('일시정지', 'PAUSED'),
          )
        : peer.isOnline
        ? (
            isDark ? AppColors.livePillText : const Color(0xFF065F46),
            isDark ? AppColors.livePillBg : const Color(0xFFECFDF5),
            peer.isWorking
                ? s.t('온라인 · 작업중', 'ONLINE · WORKING')
                : peer.isWaiting
                ? s.t('온라인 · 승인대기', 'ONLINE · WAITING')
                : s.t('온라인', 'ONLINE'),
          )
        : (
            isDark ? const Color(0xFFCBD5E1) : AppColors.slateLightText,
            isDark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9),
            s.t('오프라인', 'OFFLINE'),
          );

    final hostDisplay = [
      if ((peer.hostAlias ?? '').trim().isNotEmpty) peer.hostAlias!.trim(),
      if ((peer.hostId ?? '').trim().isNotEmpty &&
          peer.hostId!.trim() != (peer.hostAlias ?? '').trim())
        peer.hostId!.trim(),
    ].join(' · ');

    final summaryText = buildPeerDiagnosticsSummary(
      peer: peer,
      roomCount: roomCount,
      totalTasks: peerTasks.length,
      activeTasks: activeTasks,
      doneTasks: doneTasks,
    );

    Widget statTile(String label, String value, Color accent, Key key) {
      return Expanded(
        child: Container(
          key: key,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          decoration: BoxDecoration(
            color: isDark ? AppColors.darkCard : AppColors.lightBg,
            borderRadius: BorderRadius.circular(AppRadius.card),
            border: Border.all(
              color: isDark ? AppColors.darkBorderSubtle : AppColors.lightBorder,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: accent,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: mutedColor,
                ),
              ),
            ],
          ),
        ),
      );
    }

    Widget infoRow(String label, String value, {bool mono = false, Key? key}) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 108,
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: mutedColor,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                value,
                key: key,
                style: TextStyle(
                  fontSize: 12.5,
                  fontFamily: mono ? 'monospace' : null,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.85,
        ),
        child: SingleChildScrollView(
          key: const Key('peer-diagnostics-sheet'),
          padding: const EdgeInsets.fromLTRB(18, 12, 18, 22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.monitor_heart_outlined,
                    size: 20,
                    color: accentFg,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.t('${peer.label} 진단 정보', '${peer.label} Diagnostics'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Semantics(
                    button: true,
                    label: s.t('닫기', 'Close'),
                    child: IconButton(
                      key: const Key('peer-diagnostics-close-btn'),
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
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Container(
                    key: const Key('peer-diagnostics-status-pill'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: statusBg,
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      border: Border.all(
                        color: statusFg.withValues(alpha: 0.4),
                      ),
                    ),
                    child: Text(
                      statusLabel,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: statusFg,
                      ),
                    ),
                  ),
                  if (peer.isHost)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: accentFg.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                      ),
                      child: Text(
                        s.t('호스트 노드', 'Host Node'),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: accentFg,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  statTile(
                    s.t('참여 방', 'Rooms'),
                    '$roomCount',
                    accentFg,
                    const Key('peer-diagnostics-room-count'),
                  ),
                  const SizedBox(width: 8),
                  statTile(
                    s.t('담당 업무', 'Tasks'),
                    '${peerTasks.length}',
                    isDark ? AppColors.cyan : AppColors.cyanLightText,
                    const Key('peer-diagnostics-task-count'),
                  ),
                  const SizedBox(width: 8),
                  statTile(
                    s.t('대기 메시지', 'Queued'),
                    '${peer.undeliveredCount}',
                    AppColors.amberTextFor(Theme.of(context).brightness),
                    const Key('peer-diagnostics-queue-count'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: isDark ? AppColors.darkCard : AppColors.lightCard,
                  borderRadius: BorderRadius.circular(AppRadius.card),
                  border: Border.all(
                    color: isDark
                        ? AppColors.darkBorderSubtle
                        : AppColors.lightBorder,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    infoRow(
                      s.t('피어 ID', 'Peer ID'),
                      peer.id,
                      mono: true,
                      key: const Key('peer-diagnostics-id'),
                    ),
                    infoRow(
                      s.t('별칭', 'Alias'),
                      (peer.alias ?? '').trim().isNotEmpty
                          ? peer.alias!.trim()
                          : peer.label,
                    ),
                    infoRow(
                      s.t('호스트', 'Host'),
                      hostDisplay.isNotEmpty
                          ? hostDisplay
                          : s.t('단독 (호스트 없음)', 'Standalone'),
                      key: const Key('peer-diagnostics-host'),
                    ),
                    infoRow(
                      s.t('최근 접속', 'Last Seen'),
                      _formatLastSeen(peer.lastSeen),
                      key: const Key('peer-diagnostics-last-seen'),
                    ),
                    infoRow(
                      s.t('업무 현황', 'Task Split'),
                      s.t(
                        '진행/대기 $activeTasks건 · 완료 $doneTasks건',
                        '$activeTasks active · $doneTasks done',
                      ),
                    ),
                    if ((peer.role ?? '').trim().isNotEmpty ||
                        (peer.kind ?? '').trim().isNotEmpty)
                      infoRow(
                        s.t('역할 / 종류', 'Role / Kind'),
                        [
                          if ((peer.role ?? '').trim().isNotEmpty)
                            peer.role!.trim(),
                          if ((peer.kind ?? '').trim().isNotEmpty)
                            peer.kind!.trim(),
                        ].join(' · '),
                      ),
                    if ((peer.clientAdapter ?? '').trim().isNotEmpty ||
                        (peer.clientVersion ?? '').trim().isNotEmpty)
                      infoRow(
                        s.t('클라이언트', 'Client'),
                        [
                          if ((peer.clientAdapter ?? '').trim().isNotEmpty)
                            peer.clientAdapter!.trim(),
                          if ((peer.clientVersion ?? '').trim().isNotEmpty)
                            'v${peer.clientVersion!.trim()}',
                        ].join(' '),
                        mono: true,
                      ),
                    if (peer.summary.trim().isNotEmpty)
                      infoRow(
                        s.t('요약', 'Summary'),
                        peer.summary.trim(),
                        key: const Key('peer-diagnostics-summary'),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: Semantics(
                  button: true,
                  label: s.t('진단 요약 복사', 'Copy diagnostics summary'),
                  child: Tooltip(
                    message: s.t(
                      '피어 진단 요약을 클립보드에 복사합니다',
                      'Copy peer diagnostics summary to clipboard',
                    ),
                    child: FilledButton.icon(
                      key: const Key('peer-diagnostics-copy-btn'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: () async {
                        await Clipboard.setData(
                          ClipboardData(text: summaryText),
                        );
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context)
                          ..hideCurrentSnackBar()
                          ..showSnackBar(
                            SnackBar(
                              duration: const Duration(seconds: 2),
                              content: Text(
                                s.t(
                                  '${peer.label} 진단 요약을 복사했습니다.',
                                  'Copied diagnostics summary for ${peer.label}.',
                                ),
                              ),
                            ),
                          );
                      },
                      icon: const Icon(Icons.copy_rounded, size: 17),
                      label: Text(
                        s.t('진단 요약 복사', 'Copy Diagnostics Summary'),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AddBotSheet extends StatefulWidget {
  const _AddBotSheet({required this.s, required this.controller});

  final AppStrings s;
  final HubController controller;

  @override
  State<_AddBotSheet> createState() => _AddBotSheetState();
}

class _AddBotSheetState extends State<_AddBotSheet> {
  static const _botTypes = <String, List<String>>{
    'pickle': ['📱 앱봇 (피클 · 부이)', '📱 App Bot (Pickle · Bui)'],
    'muse': ['☁️ 클라우드 봇 (뮤즈 · 그록봇)', '☁️ Cloud Bot (Muse · GrokBot)'],
    'cli': ['💻 내 PC·서버 봇 (OpenBot · CLI)', '💻 PC · Server Bot (OpenBot · CLI)'],
    'mcp': ['💬 AI 앱 (Claude · Cursor)', '💬 AI App (Claude · Cursor)'],
  };

  late final TextEditingController _aliasCtrl;
  late final TextEditingController _summaryCtrl;
  String _role = 'pickle';
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _aliasCtrl = TextEditingController();
    _summaryCtrl = TextEditingController();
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
        _error = s.t('봇 등록 실패: $e', 'Failed to add bot: $e');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final errorColor = isDark ? const Color(0xFFFDA4AF) : AppColors.roseLightText;
    final mutedColor = theme.colorScheme.onSurface.withValues(alpha: 0.72);
    final calloutBg = isDark
        ? AppColors.darkCard
        : const Color(0xFFF0FDFA);
    final calloutBorder = isDark
        ? AppColors.primaryBorder
        : const Color(0xFF0F766E).withValues(alpha: 0.45);
    final badgeBg = isDark
        ? AppColors.livePillBg
        : const Color(0xFFCCFBF1);
    final badgeFg = isDark
        ? AppColors.livePillText
        : const Color(0xFF0A4F48);
    final secondaryFg = isDark
        ? AppColors.darkSoft
        : AppColors.slateLightText;

    return AppSheetSafeArea(
      padding: const EdgeInsets.all(20),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              header: true,
              child: Text(
                s.t('새 봇 추가', 'Add New Bot'),
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('add-bot-alias-field'),
              controller: _aliasCtrl,
              enabled: !_submitting,
              textInputAction: TextInputAction.next,
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              decoration: InputDecoration(
                labelText: s.t('봇 이름 (한글 가능)', 'Bot Name'),
                hintText: s.t(
                  '예: 피클, 부이, 뮤즈, 맥비서',
                  'e.g. Pickle, Bui, Muse, Mac Assistant',
                ),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('add-bot-summary-field'),
              controller: _summaryCtrl,
              enabled: !_submitting,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submitting ? null : _submit(),
              decoration: InputDecoration(
                labelText: s.t('역할 요약 (선택)', 'Summary (Optional)'),
                hintText: s.t(
                  '예: 리서치·일정 정리 봇',
                  'e.g. Research & scheduling bot',
                ),
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final entry in _botTypes.entries)
                  ChoiceChip(
                    key: ValueKey('add-bot-type-chip-${entry.key}'),
                    label: entry.key == 'cli'
                        ? Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                s.t(entry.value[0], entry.value[1]),
                                softWrap: true,
                              ),
                              Text(
                                s.t(
                                  'OpenBot · Hermes · CLI',
                                  'OpenBot · Hermes · CLI',
                                ),
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: mutedColor,
                                ),
                              ),
                            ],
                          )
                        : Text(s.t(entry.value[0], entry.value[1])),
                    selected: _role == entry.key,
                    onSelected: _submitting
                        ? null
                        : (_) => setState(() => _role = entry.key),
                  ),
              ],
            ),
            if (_role == 'cli') ...[
              const SizedBox(height: 10),
              Container(
                key: const ValueKey('add-bot-host-explainer'),
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: calloutBg,
                  // Concentric: outer = inner (AppRadius.md controls) + padding + border.
                  borderRadius: BorderRadius.circular(
                    AppRadius.concentric(AppRadius.md, padding: 12),
                  ),
                  border: Border.all(color: calloutBorder),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: badgeBg,
                        borderRadius: BorderRadius.circular(AppRadius.xs),
                      ),
                      child: Icon(
                        Icons.dns_rounded,
                        size: 17,
                        color: badgeFg,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            key: const ValueKey('add-bot-auto-host-badge'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2.5,
                            ),
                            decoration: BoxDecoration(
                              color: badgeBg,
                              borderRadius: BorderRadius.circular(AppRadius.pill),
                            ),
                            child: Text(
                              s.t('호스트 자동 등록', 'Auto-Host Registration'),
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: badgeFg,
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            s.t(
                              '별도 호스트 등록 없이 peers connect로 자동 연결',
                              'No Add-Host form needed — peers connect registers your host',
                            ),
                            style: TextStyle(
                              fontSize: 12.2,
                              height: 1.35,
                              fontWeight: FontWeight.w600,
                              color: theme.colorScheme.onSurface,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            s.t(
                              '하위 OpenBot · Hermes · CLI 봇이 해당 PC·서버 아래 자동으로 묶입니다.',
                              'Child OpenBot · Hermes · CLI bots attach automatically under that machine.',
                            ),
                            style: TextStyle(
                              fontSize: 11.5,
                              height: 1.35,
                              color: secondaryFg,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 10),
              Semantics(
                liveRegion: true,
                child: Text(
                  _error!,
                  style: TextStyle(fontSize: 12.5, color: errorColor),
                ),
              ),
            ],
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                key: const ValueKey('add-bot-submit-btn'),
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
                    : Text(s.t('등록하고 연결 방법 보기', 'Register & Connect')),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EditPeerSheet extends StatefulWidget {
  const _EditPeerSheet({
    required this.s,
    required this.controller,
    required this.peer,
    required this.onSave,
  });

  final AppStrings s;
  final HubController controller;
  final PeerInfo peer;
  final Future<void> Function({
    required String alias,
    required String summary,
    required String role,
    String? voiceId,
    String? voiceLabel,
    String? voiceProvider,
    bool updateVoice,
  })
  onSave;

  @override
  State<_EditPeerSheet> createState() => _EditPeerSheetState();
}

class _EditPeerSheetState extends State<_EditPeerSheet> {
  late final TextEditingController _aliasCtrl;
  late final TextEditingController _summaryCtrl;
  late final TextEditingController _roleCtrl;
  bool _saving = false;
  String? _error;

  VoiceCatalog? _voiceCatalog;
  bool _loadingVoices = false;
  late String _selectedVoiceId;
  bool _previewingVoice = false;

  @override
  void initState() {
    super.initState();
    final initialName =
        (widget.peer.aliasCustom ? widget.peer.alias : widget.peer.label) ??
        widget.peer.alias ??
        '';
    _aliasCtrl = TextEditingController(
      text: initialName.trim().isNotEmpty
          ? initialName.trim()
          : (widget.peer.alias ?? ''),
    );
    _summaryCtrl = TextEditingController(text: widget.peer.summary);
    _roleCtrl = TextEditingController(text: widget.peer.role ?? '');
    _selectedVoiceId = (widget.peer.voiceId ?? '').trim();
    if (!widget.peer.isHost) {
      _loadVoiceCatalog();
    }
  }

  Future<void> _loadVoiceCatalog() async {
    setState(() => _loadingVoices = true);
    try {
      final catalog = await widget.controller.fetchVoiceCatalog();
      if (!mounted) return;
      setState(() {
        _voiceCatalog = catalog;
        _loadingVoices = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingVoices = false);
    }
  }

  @override
  void dispose() {
    if (_previewingVoice) {
      unawaited(VoiceService.instance.stopSpeak());
    }
    _aliasCtrl.dispose();
    _summaryCtrl.dispose();
    _roleCtrl.dispose();
    super.dispose();
  }

  VoiceOption? _findSelectedVoiceOption() {
    if (_selectedVoiceId.isEmpty) return null;
    final catalog = _voiceCatalog;
    if (catalog == null) return null;
    for (final v in catalog.allVoices) {
      if (v.id == _selectedVoiceId) return v;
    }
    return null;
  }

  Future<void> _previewVoice() async {
    final s = widget.s;
    if (_previewingVoice) {
      await VoiceService.instance.stopSpeak();
      if (mounted) setState(() => _previewingVoice = false);
      return;
    }
    final name = _aliasCtrl.text.trim().isNotEmpty
        ? _aliasCtrl.text.trim()
        : widget.peer.label;
    final sample = s.isEnglish
        ? 'Hello, this is $name. Voice preview.'
        : '안녕하세요, $name입니다. 목소리 미리듣기입니다.';

    setState(() => _previewingVoice = true);
    try {
      final ttsAvailable =
          (_voiceCatalog?.ttsEnabled ??
              widget.controller.voiceConfig.ttsEnabled) &&
          widget.controller.voiceConfig.ttsProvider != 'device';
      if (ttsAvailable) {
        final bytes = await widget.controller.synthesizeSpeechBytes(
          sample,
          language: s.isEnglish ? 'en-US' : 'ko-KR',
          peerId: widget.peer.id,
          voice: _selectedVoiceId.isNotEmpty ? _selectedVoiceId : null,
        );
        if (!mounted || !_previewingVoice) return;
        final tmpFile = File(
          '${Directory.systemTemp.path}/peers_voice_preview_${DateTime.now().millisecondsSinceEpoch}.mp3',
        );
        tmpFile.writeAsBytesSync(bytes);
        final played = await VoiceService.instance.playAudioFile(tmpFile.path);
        if (played) {
          if (mounted) setState(() => _previewingVoice = false);
          return;
        }
      }
      await VoiceService.instance.speak(sample, language: s.languageCode);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(s.t('미리듣기 실패: $e', 'Voice preview failed: $e')),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _previewingVoice = false);
    }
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
      _saving = true;
      _error = null;
    });
    try {
      final voiceOpt = _findSelectedVoiceOption();
      final nextVoiceId = _selectedVoiceId.trim();
      final nextVoiceLabel = nextVoiceId.isEmpty
          ? ''
          : (voiceOpt?.displayLabel(isEnglish: s.isEnglish) ??
                widget.peer.voiceLabel ??
                nextVoiceId);
      final nextVoiceProvider = nextVoiceId.isEmpty
          ? ''
          : ((_voiceCatalog?.provider ?? '').isNotEmpty &&
                    _voiceCatalog?.provider != 'device'
                ? _voiceCatalog!.provider
                : (widget.peer.voiceProvider ?? ''));

      await widget.onSave(
        alias: alias,
        summary: _summaryCtrl.text.trim(),
        role: _roleCtrl.text.trim(),
        voiceId: widget.peer.isHost ? null : nextVoiceId,
        voiceLabel: widget.peer.isHost ? null : nextVoiceLabel,
        voiceProvider: widget.peer.isHost ? null : nextVoiceProvider,
        updateVoice: !widget.peer.isHost,
      );
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).pop();
      messenger?.showSnackBar(
        SnackBar(
          content: Text(s.t("'$alias' 정보가 수정되었습니다.", "Updated '$alias'.")),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = s.t('수정 실패: $e', 'Update failed: $e');
      });
    }
  }

  Widget _buildVoicePicker(BuildContext context, AppStrings s) {
    final catalog = _voiceCatalog;
    final presets = catalog?.presets ?? const <VoiceOption>[];
    final customVoices = catalog?.customVoices ?? const <VoiceOption>[];
    final seenIds = <String>{''};
    final autoSuffix =
        (widget.peer.effectiveVoiceLabel != null &&
            widget.peer.effectiveVoiceLabel!.trim().isNotEmpty)
        ? ' (${widget.peer.effectiveVoiceLabel!.trim()})'
        : '';

    final items = <DropdownMenuItem<String>>[
      DropdownMenuItem<String>(
        value: '',
        child: Text(
          s.t('자동 배정$autoSuffix', 'Auto-assign$autoSuffix'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ];

    for (final v in presets) {
      if (v.id.isEmpty || !seenIds.add(v.id)) continue;
      items.add(
        DropdownMenuItem<String>(
          value: v.id,
          child: Text(
            v.displayLabel(isEnglish: s.isEnglish),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    }
    for (final v in customVoices) {
      if (v.id.isEmpty || !seenIds.add(v.id)) continue;
      items.add(
        DropdownMenuItem<String>(
          value: v.id,
          child: Text(
            '★ ${v.displayLabel(isEnglish: s.isEnglish)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    }
    if (_selectedVoiceId.isNotEmpty && !seenIds.contains(_selectedVoiceId)) {
      items.add(
        DropdownMenuItem<String>(
          value: _selectedVoiceId,
          child: Text(
            widget.peer.voiceLabel?.trim().isNotEmpty == true
                ? widget.peer.voiceLabel!.trim()
                : _selectedVoiceId,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Text(
                s.t('🎙️ 봇 목소리 (TTS / 통화)', '🎙️ Bot Voice (TTS / Call)'),
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            if (_loadingVoices)
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<String>(
                key: const ValueKey('edit-peer-voice-dropdown'),
                initialValue: _selectedVoiceId,
                isExpanded: true,
                decoration: InputDecoration(
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  hintText: s.t('목소리 선택', 'Select voice'),
                ),
                items: items,
                onChanged: _saving
                    ? null
                    : (val) {
                        setState(() => _selectedVoiceId = val ?? '');
                      },
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton.icon(
              key: const ValueKey('edit-peer-voice-preview-btn'),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 10,
                ),
              ),
              onPressed: _saving ? null : _previewVoice,
              icon: Icon(
                _previewingVoice
                    ? Icons.stop_rounded
                    : Icons.play_arrow_rounded,
                size: 16,
              ),
              label: Text(
                _previewingVoice ? s.t('정지', 'Stop') : s.t('미리듣기', 'Preview'),
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          20,
          18,
          20,
          MediaQuery.of(context).viewInsets.bottom + 20,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.peer.isHost
                    ? s.t('🖥️ 서버 호스트 수정', '🖥️ Edit Server Host')
                    : s.t('🤖 봇 정보 수정', '🤖 Edit Bot'),
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('edit-peer-alias-field'),
                controller: _aliasCtrl,
                decoration: InputDecoration(
                  labelText: s.t('이름 (Alias)', 'Name (Alias)'),
                  hintText: s.t(
                    '예: 운영봇, Mac 도우미',
                    'e.g. Ops Lead, Mac Assistant',
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('edit-peer-summary-field'),
                controller: _summaryCtrl,
                maxLines: 2,
                decoration: InputDecoration(
                  labelText: s.t('설명 (Summary)', 'Summary'),
                  hintText: s.t('역할이나 메모를 입력하세요', 'Enter role or notes'),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('edit-peer-role-field'),
                controller: _roleCtrl,
                decoration: InputDecoration(
                  labelText: s.t('태그 (Role, 선택)', 'Tag (Role, Optional)'),
                  hintText: s.t(
                    '예: openbot, mcp, claude',
                    'e.g. openbot, mcp, claude',
                  ),
                ),
              ),
              if (!widget.peer.isHost) _buildVoicePicker(context, s),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _error!,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? AppColors.rose
                          : AppColors.roseLightText,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _saving
                          ? null
                          : () => Navigator.of(context).pop(),
                      child: Text(s.t('취소', 'Cancel')),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: FilledButton(
                      key: const ValueKey('edit-peer-save-btn'),
                      onPressed: _saving ? null : _submit,
                      child: _saving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(s.t('변경사항 저장', 'Save Changes')),
                    ),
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

class _EditableCliDaemonEntry {
  _EditableCliDaemonEntry({
    required this.id,
    required this.cli,
    required String alias,
    required String cwd,
    required this.enabled,
    required this.autoApprove,
    this.runtimeStatus = '',
  }) : aliasCtrl = TextEditingController(text: alias),
       cwdCtrl = TextEditingController(text: cwd),
       cwdFocus = FocusNode();

  final String id;
  final String cli;
  final TextEditingController aliasCtrl;
  final TextEditingController cwdCtrl;
  final FocusNode cwdFocus;
  bool enabled;
  bool autoApprove;
  final String runtimeStatus;

  Map<String, dynamic> toPayload() {
    final cleanAlias = aliasCtrl.text.trim().isNotEmpty
        ? aliasCtrl.text.trim()
        : cli;
    return <String, dynamic>{
      if (id.trim().isNotEmpty) 'agent_id': id.trim(),
      if (id.trim().isNotEmpty) 'id': id.trim(),
      'alias': cleanAlias,
      'name': cleanAlias,
      'cli': cli,
      'cwd': cwdCtrl.text.trim(),
      'enabled': enabled,
      'auto_approve': autoApprove,
    };
  }

  void dispose() {
    aliasCtrl.dispose();
    cwdCtrl.dispose();
    cwdFocus.dispose();
  }
}

class _HostCliDaemonSheet extends StatefulWidget {
  const _HostCliDaemonSheet({
    required this.controller,
    required this.host,
    required this.s,
  });

  final HubController controller;
  final PeerInfo host;
  final AppStrings s;

  @override
  State<_HostCliDaemonSheet> createState() => _HostCliDaemonSheetState();
}

class _HostCliDaemonSheetState extends State<_HostCliDaemonSheet> {
  static const List<String> _fallbackClis = [
    'claude',
    'codex',
    'gemini',
    'openbot',
  ];

  final List<_EditableCliDaemonEntry> _entries = [];
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final host = widget.host;
    final managed = host.hostCapabilities?.managedBots ?? const [];
    final runtimeByKey = <String, String>{};
    for (final m in managed) {
      final key = '${m.cli.toLowerCase()}::${m.displayName.toLowerCase()}';
      if (m.status.isNotEmpty) runtimeByKey[key] = m.status;
      if (m.id.isNotEmpty && m.status.isNotEmpty) runtimeByKey[m.id] = m.status;
    }

    final initial = host.desiredCliBots.isNotEmpty ? host.desiredCliBots : managed;
    for (final b in initial) {
      final key = '${b.cli.toLowerCase()}::${b.displayName.toLowerCase()}';
      final runtime = b.status.isNotEmpty
          ? b.status
          : (runtimeByKey[b.id] ?? runtimeByKey[key] ?? '');
      _entries.add(
        _EditableCliDaemonEntry(
          id: b.id,
          cli: b.cli.isNotEmpty ? b.cli : 'claude',
          alias: b.displayName,
          cwd: b.cwd,
          enabled: b.enabled,
          autoApprove: b.autoApprove,
          runtimeStatus: runtime,
        ),
      );
    }
  }

  @override
  void dispose() {
    for (final e in _entries) {
      e.dispose();
    }
    super.dispose();
  }

  void _registerCli(String cli, {String? label}) {
    final cleanCli = cli.trim();
    if (cleanCli.isEmpty) return;
    final baseName = (label != null && label.trim().isNotEmpty)
        ? label.trim()
        : cleanCli;
    final existingCount = _entries
        .where((e) => e.cli.toLowerCase() == cleanCli.toLowerCase())
        .length;
    final alias = existingCount == 0
        ? '$baseName-Daemon'
        : '$baseName-Daemon-${existingCount + 1}';
    setState(() {
      _error = null;
      _entries.add(
        _EditableCliDaemonEntry(
          id: '',
          cli: cleanCli,
          alias: alias,
          cwd: '~',
          enabled: true,
          autoApprove: false,
        ),
      );
    });
  }

  void _removeEntry(int index) {
    if (index < 0 || index >= _entries.length) return;
    setState(() {
      final removed = _entries.removeAt(index);
      removed.dispose();
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final s = widget.s;
    try {
      final payload = _entries.map((e) => e.toPayload()).toList(growable: false);
      await widget.controller.updateHostCliBots(widget.host.id, payload);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).pop();
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              '${widget.host.label} CLI 데몬 설정(${payload.length}개)을 저장했습니다.',
              'Saved ${payload.length} CLI daemon(s) for ${widget.host.label}.',
            ),
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = s.t('저장 실패: $e', 'Save failed: $e');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final host = widget.host;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final mutedFg = isDark ? AppColors.darkSoft : AppColors.slateLightText;
    final borderCol = isDark ? AppColors.darkBorder : AppColors.lightBorder;
    final cardBg = isDark ? AppColors.darkCard : AppColors.lightBg;
    final amberFg = isDark ? const Color(0xFFFCD34D) : const Color(0xFF92400E);
    final roseFg = isDark ? AppColors.rose : AppColors.roseLightText;
    final runningFg = isDark ? AppColors.livePillText : const Color(0xFF065F46);
    final runningBg = isDark ? AppColors.livePillBg : const Color(0xFFECFDF5);

    final installedClis = host.hostCapabilities?.installedClis ?? const [];
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final maxHeight = MediaQuery.of(context).size.height * 0.90;

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Padding(
          padding: EdgeInsets.fromLTRB(16, 12, 16, bottomInset + 16),
          child: Column(
            key: const ValueKey('host-cli-daemon-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.terminal_rounded, size: 20, color: accentFg),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Semantics(
                          header: true,
                          child: Text(
                            s.t(
                              '${host.label} · CLI 데몬 관리',
                              '${host.label} · Manage CLI Daemons',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 16.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        Text(
                          'ID: ${host.id} · ${host.isOnline ? s.t('온라인', 'ONLINE') : s.t('오프라인', 'OFFLINE')}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontFamily: 'monospace',
                            color: mutedFg,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Semantics(
                    button: true,
                    label: s.t('닫기', 'Close'),
                    child: IconButton(
                      key: const ValueKey('cli-daemon-close-btn'),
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
                  padding: const EdgeInsets.only(top: 12, bottom: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.t('설치된 CLI (1탭 등록)', 'Installed CLIs (1-Tap Register)'),
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 6),
                      if (installedClis.isEmpty) ...[
                        Text(
                          s.t(
                            '호스트가 설치된 CLI 목록을 아직 보고하지 않았습니다. 아래 기본 CLI를 1탭으로 추가할 수 있습니다.',
                            'This host has not reported installed CLIs yet. You can still 1-tap add common CLIs below.',
                          ),
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.35,
                            color: mutedFg,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final cli in _fallbackClis)
                              Semantics(
                                button: true,
                                label: s.t('$cli 데몬 등록', 'Register $cli daemon'),
                                child: Tooltip(
                                  message: s.t(
                                    '$cli CLI 데몬 추가',
                                    'Add $cli CLI daemon',
                                  ),
                                  child: OutlinedButton.icon(
                                    key: ValueKey('cli-daemon-register-$cli'),
                                    style: OutlinedButton.styleFrom(
                                      minimumSize: const Size(48, 48),
                                      visualDensity: VisualDensity.standard,
                                      tapTargetSize:
                                          MaterialTapTargetSize.padded,
                                    ),
                                    onPressed: _saving
                                        ? null
                                        : () => _registerCli(cli),
                                    icon: const Icon(
                                      Icons.add_rounded,
                                      size: 17,
                                    ),
                                    label: Text(cli),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ] else ...[
                        for (final cli in installedClis)
                          Container(
                            key: ValueKey('cli-installed-row-${cli.cli}'),
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: cardBg,
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              border: Border.all(color: borderCol),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.terminal_outlined,
                                  size: 18,
                                  color: cli.available ? accentFg : mutedFg,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        cli.displayLabel,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                      if (cli.version.isNotEmpty ||
                                          cli.path.isNotEmpty)
                                        Text(
                                          [
                                            if (cli.version.isNotEmpty)
                                              cli.version,
                                            if (cli.path.isNotEmpty) cli.path,
                                          ].join(' · '),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontFamily: 'monospace',
                                            color: mutedFg,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Semantics(
                                  button: true,
                                  label: s.t(
                                    '${cli.displayLabel} 등록',
                                    'Register ${cli.displayLabel}',
                                  ),
                                  child: Tooltip(
                                    message: s.t(
                                      '${cli.displayLabel} 1탭 등록',
                                      '1-tap register ${cli.displayLabel}',
                                    ),
                                    child: FilledButton.tonalIcon(
                                      key: ValueKey(
                                        'cli-daemon-register-${cli.cli}',
                                      ),
                                      style: FilledButton.styleFrom(
                                        minimumSize: const Size(48, 48),
                                        visualDensity: VisualDensity.standard,
                                        tapTargetSize:
                                            MaterialTapTargetSize.padded,
                                      ),
                                      onPressed: (_saving || !cli.available)
                                          ? null
                                          : () => _registerCli(
                                              cli.cli,
                                              label: cli.displayLabel,
                                            ),
                                      icon: Icon(
                                        cli.available
                                            ? Icons.add_rounded
                                            : Icons.block_rounded,
                                        size: 17,
                                      ),
                                      label: Text(
                                        cli.available
                                            ? s.t('등록', 'Register')
                                            : s.t('미설치', 'Not installed'),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                      const SizedBox(height: 14),
                      Text(
                        s.t(
                          '관리 중인 CLI 봇 데몬 (${_entries.length})',
                          'Managed CLI Daemons (${_entries.length})',
                        ),
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(height: 8),
                      if (_entries.isEmpty)
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: cardBg,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(color: borderCol),
                          ),
                          child: Text(
                            s.t(
                              '등록된 CLI 데몬이 없습니다. 위에서 설치된 CLI의 [등록] 버튼을 눌러 추가하세요.',
                              'No CLI daemons configured yet. Tap Register on an installed CLI above to add one.',
                            ),
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.4,
                              color: mutedFg,
                            ),
                          ),
                        )
                      else
                        for (var i = 0; i < _entries.length; i++)
                          () {
                            final item = _entries[i];
                            final isRunning =
                                item.runtimeStatus.toLowerCase() == 'running' ||
                                item.runtimeStatus.toLowerCase() == 'online';
                            return Container(
                              key: ValueKey('cli-daemon-bot-card-$i'),
                              margin: const EdgeInsets.only(bottom: 10),
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: cardBg,
                                // Concentric: outer = inner (AppRadius.md fields) + padding + border.
                                borderRadius: BorderRadius.circular(
                                  AppRadius.concentric(AppRadius.md, padding: 12),
                                ),
                                border: Border.all(color: borderCol),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Wrap(
                                          spacing: 6,
                                          runSpacing: 4,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: [
                                            Text(
                                              item.aliasCtrl.text.trim().isNotEmpty
                                                  ? item.aliasCtrl.text.trim()
                                                  : item.cli,
                                              style: const TextStyle(
                                                fontSize: 14,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 7,
                                                    vertical: 2,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: accentFg.withValues(
                                                  alpha: isDark ? 0.16 : 0.10,
                                                ),
                                                borderRadius:
                                                    BorderRadius.circular(999),
                                              ),
                                              child: Text(
                                                item.cli,
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  fontFamily: 'monospace',
                                                  fontWeight: FontWeight.w700,
                                                  color: accentFg,
                                                ),
                                              ),
                                            ),
                                            if (item.runtimeStatus.isNotEmpty)
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 7,
                                                      vertical: 2,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: isRunning
                                                      ? runningBg
                                                      : cs.surfaceContainerHighest,
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                        AppRadius.pill,
                                                      ),
                                                ),
                                                child: Text(
                                                  item.runtimeStatus,
                                                  style: TextStyle(
                                                    fontSize: 10.5,
                                                    fontWeight: FontWeight.w700,
                                                    color: isRunning
                                                        ? runningFg
                                                        : mutedFg,
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                      Semantics(
                                        toggled: item.enabled,
                                        label: s.t(
                                          '${item.cli} 데몬 활성화',
                                          'Enable ${item.cli} daemon',
                                        ),
                                        child: Switch(
                                          key: ValueKey(
                                            'cli-daemon-enabled-switch-$i',
                                          ),
                                          materialTapTargetSize:
                                              MaterialTapTargetSize.padded,
                                          value: item.enabled,
                                          onChanged: _saving
                                              ? null
                                              : (v) => setState(
                                                  () => item.enabled = v,
                                                ),
                                        ),
                                      ),
                                      Semantics(
                                        button: true,
                                        label: s.t('데몬 삭제', 'Remove daemon'),
                                        child: IconButton(
                                          key: ValueKey(
                                            'cli-daemon-remove-btn-$i',
                                          ),
                                          style: IconButton.styleFrom(
                                            minimumSize: const Size(48, 48),
                                            visualDensity:
                                                VisualDensity.standard,
                                            tapTargetSize:
                                                MaterialTapTargetSize.padded,
                                          ),
                                          tooltip: s.t('삭제', 'Remove'),
                                          icon: Icon(
                                            Icons.delete_outline_rounded,
                                            size: 18,
                                            color: roseFg,
                                          ),
                                          onPressed: _saving
                                              ? null
                                              : () => _removeEntry(i),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  TextField(
                                    key: ValueKey('cli-daemon-cwd-field-$i'),
                                    controller: item.cwdCtrl,
                                    focusNode: item.cwdFocus,
                                    enabled: !_saving,
                                    autocorrect: false,
                                    decoration: InputDecoration(
                                      isDense: true,
                                      labelText: s.t(
                                        '작업 디렉토리 (cwd)',
                                        'Working Directory (cwd)',
                                      ),
                                      hintText: '~/project',
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  SwitchListTile(
                                    key: ValueKey(
                                      'cli-daemon-auto-approve-switch-$i',
                                    ),
                                    contentPadding: EdgeInsets.zero,
                                    title: Text(
                                      s.t(
                                        '권한 자동 승인 (auto_approve)',
                                        'Auto-approve permissions (auto_approve)',
                                      ),
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    subtitle: Text(
                                      s.t(
                                        '기본값은 꺼짐(안전)입니다. 신뢰된 저장소에서만 켜세요.',
                                        'Off by default for safety. Enable only in trusted repos.',
                                      ),
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: item.autoApprove
                                            ? amberFg
                                            : mutedFg,
                                      ),
                                    ),
                                    value: item.autoApprove,
                                    onChanged: _saving
                                        ? null
                                        : (v) => setState(
                                            () => item.autoApprove = v,
                                          ),
                                  ),
                                ],
                              ),
                            );
                          }(),
                      if (_error != null) ...[
                        const SizedBox(height: 8),
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            _error!,
                            key: const ValueKey('cli-daemon-error-text'),
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: roseFg,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Semantics(
                button: true,
                label: s.t('CLI 데몬 설정 저장', 'Save CLI Daemons'),
                child: Tooltip(
                  message: s.t('호스트에 변경사항 저장', 'Save changes to host'),
                  child: FilledButton.icon(
                    key: const ValueKey('cli-daemon-save-btn'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: _saving ? null : _save,
                    icon: _saving
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.save_outlined, size: 18),
                    label: Text(s.t('CLI 데몬 설정 저장', 'Save CLI Daemons')),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Dedicated StatefulWidget owning the 12-second hub-token auto-remask timer
/// for the PC/server launcher command inside the Connect modal sheet.
///
/// The timer starts ONLY when the user explicitly toggles
/// `connect-pc-include-token-switch` from OFF -> ON (or taps "Show again"),
/// and is ALWAYS cancelled in [dispose] so closing the sheet never leaks a
/// pending timer or invokes `setState` after unmount.
class _ConnectPcCommandSection extends StatefulWidget {
  const _ConnectPcCommandSection({
    required this.s,
    required this.controller,
    required this.selectedCli,
    required this.peerLabel,
    required this.hasToken,
    this.headless = false,
    required this.initialIncludeToken,
    required this.onIncludeTokenChanged,
    required this.onCopyCommand,
  });

  final AppStrings s;
  final HubController controller;
  final String selectedCli;
  final String peerLabel;
  final bool hasToken;
  final bool headless;
  final bool initialIncludeToken;
  final ValueChanged<bool> onIncludeTokenChanged;
  final ValueChanged<String> onCopyCommand;

  @override
  State<_ConnectPcCommandSection> createState() =>
      _ConnectPcCommandSectionState();
}

class _ConnectPcCommandSectionState extends State<_ConnectPcCommandSection> {
  static const Duration _kAutoRemaskDuration = Duration(seconds: 12);

  late bool _includeHubToken;
  bool _autoRemasked = false;
  Timer? _remaskTimer;

  @override
  void initState() {
    super.initState();
    _includeHubToken = widget.initialIncludeToken;
  }

  @override
  void dispose() {
    _remaskTimer?.cancel();
    _remaskTimer = null;
    super.dispose();
  }

  void _startRemaskTimer() {
    _remaskTimer?.cancel();
    _remaskTimer = Timer(_kAutoRemaskDuration, () {
      if (!mounted) return;
      setState(() {
        _includeHubToken = false;
        _autoRemasked = true;
      });
      widget.onIncludeTokenChanged(false);
    });
  }

  void _handleTokenSwitchChanged(bool next) {
    final wasOff = !_includeHubToken;
    if (!next) {
      _remaskTimer?.cancel();
      _remaskTimer = null;
      setState(() {
        _includeHubToken = false;
        _autoRemasked = false;
      });
      widget.onIncludeTokenChanged(false);
      return;
    }
    if (wasOff) {
      _startRemaskTimer();
    }
    setState(() {
      _includeHubToken = true;
      _autoRemasked = false;
    });
    widget.onIncludeTokenChanged(true);
  }

  void _revealTokenAgain() {
    _startRemaskTimer();
    setState(() {
      _includeHubToken = true;
      _autoRemasked = false;
    });
    widget.onIncludeTokenChanged(true);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final monoAccent = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final subtleFg = isDark ? AppColors.darkSoft : AppColors.slateLightText;
    final remaskBg = isDark
        ? const Color(0xFF1A2436)
        : const Color(0xFFF1F5F9);
    final remaskBorder = isDark
        ? AppColors.darkBorder
        : AppColors.lightBorder;
    final timerActive = _includeHubToken && (_remaskTimer?.isActive ?? false);

    final cliLauncher = widget.controller.buildPcLauncherCommand(
      cli: widget.selectedCli,
      peerLabel: widget.peerLabel,
      includeToken: _includeHubToken,
      headless: widget.headless,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.hasToken)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _includeHubToken
                            ? s.t('허브 토큰 자동 포함', 'Include hub token')
                            : s.t(
                                '허브 토큰 자동 포함 (<YOUR_HUB_TOKEN> 표시)',
                                'Include hub token (using <YOUR_HUB_TOKEN>)',
                              ),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (timerActive)
                        Text(
                          s.t(
                            '보안을 위해 12초 후 자동 마스킹됩니다.',
                            'Auto-masks after 12s for safety.',
                          ),
                          style: TextStyle(fontSize: 11, color: subtleFg),
                        ),
                    ],
                  ),
                ),
                Switch(
                  key: const ValueKey('connect-pc-include-token-switch'),
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                  value: _includeHubToken,
                  onChanged: _handleTokenSwitchChanged,
                ),
              ],
            ),
          ),
        if (widget.hasToken && _autoRemasked) ...[
          Semantics(
            liveRegion: true,
            child: Container(
              key: const ValueKey('connect-pc-remask-notice'),
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: remaskBg,
                borderRadius: BorderRadius.circular(AppRadius.sm),
                border: Border.all(color: remaskBorder),
              ),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.visibility_off_outlined,
                        size: 16,
                        color: subtleFg,
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          s.t(
                            '12초가 지나 허브 토큰을 자동 마스킹했습니다.',
                            'Hub token auto-masked after 12s.',
                          ),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('connect-pc-remask-reveal-btn'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.padded,
                      foregroundColor: monoAccent,
                      side: BorderSide(color: monoAccent),
                    ),
                    onPressed: _revealTokenAgain,
                    icon: const Icon(Icons.visibility_outlined, size: 16),
                    label: Text(s.t('다시 표시', 'Show again')),
                  ),
                ],
              ),
            ),
          ),
        ],
        Container(
          width: double.infinity,
          constraints: const BoxConstraints(maxHeight: 96),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: isDark ? AppColors.darkPanel : AppColors.lightBg,
            borderRadius: BorderRadius.circular(AppRadius.sm),
            border: Border.all(
              color: isDark ? AppColors.darkBorder : AppColors.lightBorder,
            ),
          ),
          child: SingleChildScrollView(
            child: SelectableText(
              cliLauncher,
              key: const ValueKey('connect-cli-bot-command'),
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 10.5,
                height: 1.35,
                color: monoAccent,
              ),
            ),
          ),
        ),
        const SizedBox(height: 6),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            key: const ValueKey('connect-cli-bot-copy-btn'),
            style: FilledButton.styleFrom(
              minimumSize: const Size(48, 48),
              visualDensity: VisualDensity.standard,
              tapTargetSize: MaterialTapTargetSize.padded,
            ),
            onPressed: () => widget.onCopyCommand(cliLauncher),
            icon: const Icon(Icons.copy, size: 16),
            label: Text(s.t('실행 명령 복사', 'Copy launcher command')),
          ),
        ),
      ],
    );
  }
}
