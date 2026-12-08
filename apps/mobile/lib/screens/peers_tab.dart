import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../services/voice_service.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/bot_voice_picker_sheet.dart';
import 'chat_room_screen.dart';

class PeersTab extends StatelessWidget {
  const PeersTab({super.key, required this.controller});

  final HubController controller;

  Future<void> _showAddBotSheet(BuildContext context) async {
    final s = AppStrings.of(context, controller);
    final aliasCtrl = TextEditingController();
    final summaryCtrl = TextEditingController();
    var role = 'mcp';

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            20,
            20,
            MediaQuery.of(ctx).viewInsets.bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.t(
                  '새 AI 봇 등록 (MCP · 피클 · Claude)',
                  'Register New AI Bot (MCP · Pickle · Claude)',
                ),
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: aliasCtrl,
                decoration: InputDecoration(
                  labelText: s.t('봇 이름 (한글 가능)', 'Bot Name'),
                  hintText: s.t('예: 피클, Claude-Mac', 'e.g. Pickle, Claude-Mac'),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: summaryCtrl,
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
                children: [
                  for (final r in ['mcp', 'pickle', 'claude', 'custom'])
                    ChoiceChip(
                      label: Text(r.toUpperCase()),
                      selected: role == r,
                      onSelected: (_) => setModalState(() => role = r),
                    ),
                ],
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: () async {
                    final alias = aliasCtrl.text.trim();
                    if (alias.isEmpty) return;
                    final created = await controller.createMcpBot(
                      alias: alias,
                      role: role,
                      summary: summaryCtrl.text.trim(),
                    );
                    if (!ctx.mounted) return;
                    Navigator.of(ctx).pop();
                    if (!context.mounted) return;
                    _showMcpConfigSheet(context, created);
                  },
                  child: Text(
                    s.t('등록하고 협업 도구 연결 보기', 'Register & View Bot Tools'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    aliasCtrl.dispose();
    summaryCtrl.dispose();
  }

  void _showMcpConfigSheet(BuildContext context, PeerInfo peer) {
    final s = AppStrings.of(context, controller);
    final mcpUrl = controller.buildMcpUrl(peer.id);
    final httpPrompt = controller.buildHttpPrompt(peer);
    final mcpJson = controller.buildMcpConfigJson(peer.id);
    final hub = controller.activeHub;
    final hubOrigin = (hub?.url ?? 'https://your-hub.example.com').replaceAll(
      RegExp(r'/+$'),
      '',
    );
    final trimmedHubToken = (hub?.token.trim() ?? '').replaceFirst(
      RegExp(r'^Bearer\s+', caseSensitive: false),
      '',
    ).trim();
    final snippetToken = hub == null
        ? '<HUB_TOKEN>'
        : (trimmedHubToken.isEmpty ? null : trimmedHubToken);
    const cliOptions = <String, String>{
      'auto': 'Auto',
      'claude': 'Claude',
      'codex': 'Codex',
      'gemini': 'Gemini',
      'agy': 'agy',
      'pi': 'Pi',
      'opencode': 'OpenCode',
    };

    String inferCliSelection() {
      final hint = [
        peer.role,
        peer.alias,
        peer.displayName,
        peer.agentName,
      ].whereType<String>().join(' ').toLowerCase();
      final tokens = hint
          .split(RegExp(r'[^a-z0-9]+'))
          .where((part) => part.isNotEmpty)
          .toSet();
      final compact = hint.replaceAll(RegExp(r'[^a-z0-9]'), '');
      for (final cli in cliOptions.keys.skip(1)) {
        if (tokens.contains(cli) ||
            (cli == 'opencode' && compact.contains('opencode'))) {
          return cli;
        }
      }
      return 'auto';
    }

    var selectedCli = inferCliSelection();

    String shellSingleQuote(String value) =>
        "'${value.replaceAll("'", "'\\''")}'";

    String buildHubEnv() {
      final lines = <String>['CLAUDE_PEERS_BROKER_URL=$hubOrigin'];
      if (snippetToken != null) {
        lines.add('CLAUDE_PEERS_BROKER_AUTH=$snippetToken');
      }
      return lines.join('\n');
    }

    String buildCliLauncher(String cli) {
      final hubEnv = buildHubEnv();
      final peerName = shellSingleQuote(peer.label);
      return '''mkdir -p ~/.peers-bridge &&
touch ~/.peers-bridge/hub.env &&
chmod 600 ~/.peers-bridge/hub.env &&
cat > ~/.peers-bridge/hub.env <<'EOF' &&
$hubEnv
EOF
python3 - <<'PY' &&
from pathlib import Path
import urllib.request

env = {}
for line in Path.home().joinpath('.peers-bridge/hub.env').read_text().splitlines():
    if '=' in line and not line.lstrip().startswith('#'):
        key, value = line.split('=', 1)
        env[key.strip()] = value.strip()
url = env['CLAUDE_PEERS_BROKER_URL'].rstrip('/') + '/api/bundle/cli_bridge.py'
req = urllib.request.Request(url)
token = env.get('CLAUDE_PEERS_BROKER_AUTH', '').strip()
if token:
    req.add_header('Authorization', 'Bearer ' + token)
out = Path.home() / '.peers-bridge' / 'cli_bridge.py'
out.write_bytes(urllib.request.urlopen(req, timeout=30).read())
out.chmod(0o755)
PY
python3 ~/.peers-bridge/cli_bridge.py --env-file ~/.peers-bridge/hub.env --cli $cli --name $peerName --setup-mcp''';
    }

    String buildClaudeMcpCommand() {
      final command = StringBuffer(
        'claude mcp add --scope user --transport http peers-bridge "$mcpUrl"',
      );
      if (snippetToken != null) {
        final authHeader = shellSingleQuote('Authorization: Bearer $snippetToken');
        command.write(' --header $authHeader');
      }
      return command.toString();
    }

    void copy(String label, String text) {
      Clipboard.setData(ClipboardData(text: text));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('$label 복사 완료', 'Copied $label'))),
      );
    }

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final cliLauncher = buildCliLauncher(selectedCli);
          final claudeMcpCommand = buildClaudeMcpCommand();
          final isDark = Theme.of(ctx).brightness == Brightness.dark;
          final mutedText = Theme.of(
            ctx,
          ).colorScheme.onSurface.withValues(alpha: 0.72);
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t('🔌 ${peer.label} 연결하기', '🔌 Connect ${peer.label}'),
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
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
                    const SizedBox(height: 16),
                    Text(
                      s.t(
                        '🤖 코딩 CLI 봇 에이전트 연결 (상시 자동응답)',
                        '🤖 Connect a Coding CLI Bot Agent (Always-on Auto-reply)',
                      ),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      s.t(
                        '선택한 코딩 CLI를 cli_bridge.py 상시 실행 봇으로 띄워 허브 메시지를 자동으로 받아 답합니다. 아래 MCP 설정은 앱이 열려 있을 때 도구로만 연결되는 방식입니다.',
                        'This launches the selected coding CLI as an always-on cli_bridge.py bot that receives hub messages and replies automatically. The MCP setup below only connects it as a tool while that app is open.',
                      ),
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: mutedText,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final entry in cliOptions.entries)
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
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      constraints: const BoxConstraints(maxHeight: 150),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: isDark ? AppColors.darkPanel : AppColors.lightBg,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: isDark
                              ? AppColors.darkBorder
                              : AppColors.lightBorder,
                        ),
                      ),
                      child: SingleChildScrollView(
                        child: SelectableText(
                          cliLauncher,
                          key: const ValueKey('connect-cli-bot-command'),
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 10.5,
                            height: 1.35,
                            color: AppColors.teal,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        key: const ValueKey('connect-cli-bot-copy-btn'),
                        onPressed: () => copy(
                          s.t('CLI 봇 실행 명령', 'CLI bot launcher'),
                          cliLauncher,
                        ),
                        icon: const Icon(Icons.copy, size: 16),
                        label: Text(
                          s.t('CLI 봇 실행 명령 복사', 'Copy CLI Bot Launcher'),
                        ),
                      ),
                    ),
                    const SizedBox(height: 18),
                    Text(
                      s.t(
                        '1 · 대화창에 붙여넣기 (피클 등)',
                        '1 · Paste in chat (Pickle and similar apps)',
                      ),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: () =>
                            copy(s.t('연결 프롬프트', 'setup prompt'), httpPrompt),
                        icon: const Icon(Icons.copy, size: 16),
                        label: Text(s.t('연결 프롬프트 복사', 'Copy Setup Prompt')),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      s.t(
                        '2 · 앱 설정에 주소 입력하기 (Claude · Cursor · GUI 앱)',
                        '2 · Enter the address in app settings (Claude · Cursor · GUI apps)',
                      ),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    SelectableText(
                      mcpUrl,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                        color: AppColors.teal,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () =>
                                copy(s.t('연결 주소', 'connection URL'), mcpUrl),
                            icon: const Icon(Icons.link, size: 16),
                            label: Text(s.t('주소 복사', 'Copy URL')),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () =>
                                copy(s.t('설정 JSON', 'settings JSON'), mcpJson),
                            icon: const Icon(Icons.code, size: 16),
                            label: Text(s.t('JSON 복사', 'Copy JSON')),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        key: const ValueKey('connect-claude-mcp-copy-btn'),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          minimumSize: const Size(0, 34),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: () => copy(
                          s.t('Claude MCP 명령', 'Claude MCP command'),
                          claudeMcpCommand,
                        ),
                        icon: const Icon(Icons.terminal, size: 16),
                        label: Text(
                          s.t('Claude MCP 명령 복사', 'Copy Claude MCP Command'),
                          style: const TextStyle(fontSize: 12.5),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      s.t('3 · 연결 확인하기', '3 · Check the connection'),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      s.t(
                        '앱에 붙여넣은 뒤 "연결된 봇 목록 보여줘"라고 말해보세요. 성공하면 봇이 바로 온라인으로 바뀝니다.',
                        'After pasting, ask your app: "Show the connected bots." When it works, the bot comes online right away.',
                      ),
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.4,
                        color: mutedText,
                      ),
                    ),
                  ],
                ),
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
                          style: const TextStyle(
                            fontSize: 13,
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.w700,
                            color: AppColors.amber,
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
                            borderRadius: BorderRadius.circular(10),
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
        : (isFailed ? AppColors.rose : const Color(0xFFB45309));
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
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
          decoration: BoxDecoration(
            color: accent.withValues(alpha: isDark ? 0.16 : 0.14),
            borderRadius: BorderRadius.circular(999),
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
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.t(
                  '🗑️ 삭제된 피어 복구 (${deleted.length})',
                  '🗑️ Restore Deleted Peers (${deleted.length})',
                ),
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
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
                for (final d in deleted)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(d.label),
                    subtitle: Text('ID: ${d.id} · ${d.role ?? d.kind ?? ''}'),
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
    final bots = controller.botPeers;
    final hosts = controller.hostPeers;
    final onlineCount = controller.onlineBots.length;
    final workingCount = controller.workingBots.length;
    final offlineCount = bots.length - onlineCount;
    final queued = controller.queuedMessageCount;

    final hostIds = hosts.map((h) => h.id).toSet();
    final groupedBots = <String, List<PeerInfo>>{};
    final standaloneBots = <PeerInfo>[];
    for (final bot in bots) {
      final hid = bot.hostId;
      if (hid != null && hostIds.contains(hid)) {
        groupedBots.putIfAbsent(hid, () => []).add(bot);
      } else {
        standaloneBots.add(bot);
      }
    }

    return Scaffold(
      body: RefreshIndicator(
        onRefresh: controller.refresh,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 90),
          children: [
            Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  vertical: 11,
                  horizontal: 4,
                ),
                child: IntrinsicHeight(
                  child: Row(
                    children: [
                      _metricCell(
                        s.t('온라인', 'ONLINE'),
                        '$onlineCount',
                        AppColors.emerald,
                      ),
                      _metricDivider(context),
                      _metricCell(
                        s.t('작업', 'WORK'),
                        '$workingCount',
                        AppColors.cyan,
                      ),
                      _metricDivider(context),
                      _metricCell(
                        s.t('오프', 'OFF'),
                        '$offlineCount',
                        AppColors.darkMuted,
                      ),
                      _metricDivider(context),
                      _metricCell(
                        s.t('전체', 'TOTAL'),
                        '${bots.length}',
                        AppColors.teal,
                      ),
                      _metricDivider(context),
                      _metricCell(
                        s.t('대기', 'QUEUED'),
                        '$queued',
                        AppColors.amber,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Text(
                  s.t(
                    '등록된 봇 (${bots.length})',
                    'Registered Bots (${bots.length})',
                  ),
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: () => _showDeletedPeersSheet(context),
                  icon: const Icon(Icons.restore_from_trash, size: 17),
                  label: Text(s.t('복구', 'Restore')),
                ),
              ],
            ),
            if (bots.isEmpty && hosts.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 48),
                child: Center(
                  child: Text(
                    s.t('아직 등록된 봇이 없습니다.', 'No bots registered yet.'),
                  ),
                ),
              )
            else ...[
              for (final host in hosts) ...[
                _buildHostHeader(
                  context,
                  s,
                  host,
                  groupedBots[host.id]?.length ?? 0,
                ),
                for (final child in groupedBots[host.id] ?? const <PeerInfo>[])
                  Padding(
                    padding: const EdgeInsets.only(left: 10),
                    child: _buildPeerCard(context, s, child),
                  ),
              ],
              if (hosts.isNotEmpty && standaloneBots.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(2, 8, 2, 6),
                  child: Text(
                    s.t(
                      '개별 봇 (${standaloneBots.length})',
                      'Standalone Bots (${standaloneBots.length})',
                    ),
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: AppColors.darkMuted,
                    ),
                  ),
                ),
              for (final bot in standaloneBots) _buildPeerCard(context, s, bot),
            ],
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

  Widget _buildHostHeader(
    BuildContext context,
    AppStrings s,
    PeerInfo host,
    int childCount,
  ) {
    final cs = Theme.of(context).colorScheme;
    final isOffline = !host.isOnline;
    final dotColor = host.isOnline ? AppColors.emerald : AppColors.darkMuted;
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 10, 2, 6),
      child: Row(
        children: [
          Expanded(
            child: Opacity(
              opacity: isOffline ? 0.50 : 1.0,
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: host.isOnline ? dotColor : Colors.transparent,
                      shape: BoxShape.circle,
                      border: host.isOnline
                          ? null
                          : Border.all(color: AppColors.darkMuted, width: 1.6),
                      boxShadow: host.isOnline
                          ? [
                              BoxShadow(
                                color: AppColors.emerald.withValues(alpha: 0.5),
                                blurRadius: 4,
                              ),
                            ]
                          : const [],
                    ),
                  ),
                  const SizedBox(width: 7),
                  Icon(
                    Icons.dns_outlined,
                    size: 15,
                    color: host.isOnline ? cs.primary : AppColors.darkMuted,
                  ),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      '${host.label} ($childCount)',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (isOffline) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.darkMuted.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        s.t('오프라인', 'OFFLINE'),
                        style: const TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w700,
                          color: AppColors.darkMuted,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (_shouldShowAdapterUpdateBadge(host)) ...[
            const SizedBox(width: 6),
            _buildAdapterUpdateBadge(context, s, host),
          ],
          Opacity(
            opacity: isOffline ? 0.50 : 1.0,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  key: ValueKey('peer-edit-${host.id}'),
                  tooltip: s.t('호스트 수정', 'Edit Host'),
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  onPressed: () => _showEditPeerSheet(context, host),
                ),
                IconButton(
                  key: ValueKey('peer-delete-${host.id}'),
                  tooltip: s.t('호스트 삭제', 'Delete Host'),
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(
                    Icons.delete_outline,
                    size: 16,
                    color: AppColors.rose,
                  ),
                  onPressed: () => _confirmDeletePeer(context, host),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _metricCell(String label, String value, Color color) {
    return Expanded(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.3,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: color,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            style: const TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.3,
              color: AppColors.darkMuted,
            ),
          ),
        ],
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

  Widget _buildPeerCard(BuildContext context, AppStrings s, PeerInfo peer) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isOffline = !peer.isOnline;
    final avatarAccent = AppColors.avatarColorFor(peer.id);
    final List<Color> avatarGrad = isOffline
        ? (isDark
              ? const [Color(0xFF475569), Color(0xFF334155)]
              : const [Color(0xFFCBD5E1), Color(0xFF94A3B8)])
        : [avatarAccent, Color.lerp(avatarAccent, Colors.black, 0.16)!];
    final stateColor = peer.muted
        ? AppColors.rose
        : !peer.isOnline
        ? (isDark ? AppColors.darkMuted : AppColors.lightMuted)
        : peer.isWorking
        ? AppColors.cyan
        : peer.isWaiting
        ? AppColors.amber
        : AppColors.emerald;
    final stateText = peer.muted
        ? s.t('일시정지', 'PAUSED')
        : !peer.isOnline
        ? s.t('오프라인', 'OFFLINE')
        : peer.isWorking
        ? s.t('작업중', 'WORKING')
        : peer.isWaiting
        ? s.t('확인대기', 'WAITING')
        : s.t('온라인', 'ONLINE');

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: isOffline
          ? (isDark ? AppColors.darkCard : AppColors.lightCard).withValues(
              alpha: 0.52,
            )
          : null,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Opacity(
                    opacity: isOffline ? 0.48 : 1.0,
                    child: Row(
                      children: [
                        Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Container(
                              width: 42,
                              height: 42,
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: avatarGrad,
                                ),
                                borderRadius: BorderRadius.circular(15),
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
                                        ? AppColors.darkMuted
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
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: -0.2,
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
                                            : const Color(0xFFB45309),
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
                                  color: cs.onSurface.withValues(alpha: 0.55),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Opacity(
                      opacity: isOffline ? 0.48 : 1.0,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: stateColor.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: stateColor.withValues(alpha: 0.35),
                            width: 0.8,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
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
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: stateColor,
                              ),
                            ),
                          ],
                        ),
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
              Opacity(
                opacity: isOffline ? 0.50 : 1.0,
                child: Text(
                  peer.activityDetail.isNotEmpty
                      ? peer.activityDetail
                      : peer.summary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.35,
                    color: cs.onSurface.withValues(alpha: 0.78),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 10),
            Opacity(
              opacity: isOffline ? 0.68 : 1.0,
              child: Row(
                children: [
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      minimumSize: const Size(0, 32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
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
                  const SizedBox(width: 6),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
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
                                  ? (isDark
                                        ? AppColors.amber
                                        : const Color(0xFFB45309))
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
                            const SizedBox(width: 4),
                            _peerIconAction(
                              key: ValueKey('peer-voice-${peer.id}'),
                              context: context,
                              tooltip: s.t('목소리 설정', 'Bot Voice'),
                              icon: Icons.record_voice_over_outlined,
                              color: AppColors.teal,
                              onTap: () => showBotVoicePickerSheet(
                                context,
                                controller,
                                peer,
                              ),
                            ),
                            const SizedBox(width: 4),
                            if (peer.needsMcpSetup) ...[
                              _peerIconAction(
                                key: ValueKey('peer-mcp-${peer.id}'),
                                context: context,
                                tooltip: s.t('앱 연결 방법', 'Connect App'),
                                icon: Icons.extension_outlined,
                                onTap: () => _showMcpConfigSheet(context, peer),
                              ),
                              const SizedBox(width: 4),
                            ],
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
                            const SizedBox(width: 4),
                            _peerIconAction(
                              key: ValueKey('peer-edit-${peer.id}'),
                              context: context,
                              tooltip: s.t('수정', 'Edit'),
                              icon: Icons.edit_outlined,
                              onTap: () => _showEditPeerSheet(context, peer),
                            ),
                            const SizedBox(width: 4),
                            _peerIconAction(
                              key: ValueKey('peer-delete-${peer.id}'),
                              context: context,
                              tooltip: s.t('삭제', 'Delete'),
                              icon: Icons.delete_outline_rounded,
                              color: AppColors.rose,
                              onTap: () => _confirmDeletePeer(context, peer),
                            ),
                          ],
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
    final iconColor = color ?? cs.onSurface.withValues(alpha: 0.68);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        key: key,
        onTap: onTap,
        borderRadius: BorderRadius.circular(9),
        child: Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            color: (color ?? cs.onSurface).withValues(
              alpha: isDark ? 0.08 : 0.05,
            ),
            borderRadius: BorderRadius.circular(9),
          ),
          alignment: Alignment.center,
          child: Icon(icon, size: 16, color: iconColor),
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
                Text(
                  _error!,
                  style: const TextStyle(fontSize: 12.5, color: AppColors.rose),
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
