import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import 'chat_room_screen.dart';

class PeersTab extends StatelessWidget {
  const PeersTab({super.key, required this.controller});

  final HubController controller;

  Future<void> _showAddBotSheet(BuildContext context) async {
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
              const Text(
                '새 AI 봇 등록 (MCP · 피클 · Claude)',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: aliasCtrl,
                decoration: const InputDecoration(
                  labelText: '봇 이름 (한글 가능)',
                  hintText: '예: 피클, Claude-Mac',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: summaryCtrl,
                decoration: const InputDecoration(
                  labelText: '역할 요약 (선택)',
                  hintText: '예: 리서치·일정 정리 봇',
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
                  child: const Text('등록하고 연결 정보 보기'),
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
    final mcpUrl = controller.buildMcpUrl(peer.id);
    final httpPrompt = controller.buildHttpPrompt(peer);
    final tok = controller.activeHub?.token ?? '<HUB_TOKEN>';
    final mcpJson = '''{
  "mcpServers": {
    "peers-bridge": {
      "url": "$mcpUrl",
      "headers": {
        "Authorization": "Bearer $tok"
      }
    }
  }
}''';

    void copy(String label, String text) {
      Clipboard.setData(ClipboardData(text: text));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$label 복사 완료')),
      );
    }

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '🔌 ${peer.label} 연결 정보',
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  '1) HTTP API 프롬프트 (피클 등 대화창에 바로 붙여넣기)',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: () => copy('HTTP API 프롬프트', httpPrompt),
                    icon: const Icon(Icons.copy, size: 16),
                    label: const Text('HTTP API 프롬프트 복사'),
                  ),
                ),
                const SizedBox(height: 14),
                const Text(
                  '2) 원격 MCP URL (Claude · Codex · Cursor)',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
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
                        onPressed: () => copy('MCP URL', mcpUrl),
                        icon: const Icon(Icons.link, size: 16),
                        label: const Text('URL 복사'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => copy('MCP JSON', mcpJson),
                        icon: const Icon(Icons.code, size: 16),
                        label: const Text('JSON 복사'),
                      ),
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

  Future<void> _showDeletedPeersSheet(BuildContext context) async {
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
                '🗑️ 삭제된 피어 복구 (${deleted.length})',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 10),
              if (deleted.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 20),
                  child: Center(child: Text('삭제된 피어가 없습니다.')),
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
                      child: const Text('복구'),
                    ),
                  ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bots = controller.botPeers;
    final onlineCount = controller.onlineBots.length;
    final workingCount = controller.workingBots.length;
    final offlineCount = bots.length - onlineCount;
    final queued = controller.queuedMessageCount;

    return Scaffold(
      body: RefreshIndicator(
        onRefresh: controller.refresh,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 90),
          children: [
            Row(
              children: [
                _metricChip('ONLINE', '$onlineCount', AppColors.emerald),
                const SizedBox(width: 8),
                _metricChip('WORK', '$workingCount', AppColors.cyan),
                const SizedBox(width: 8),
                _metricChip('OFF', '$offlineCount', AppColors.darkMuted),
                const SizedBox(width: 8),
                _metricChip('QUEUE', '$queued', AppColors.amber),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Text(
                  '등록된 봇 (${bots.length})',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: () => _showDeletedPeersSheet(context),
                  icon: const Icon(Icons.restore_from_trash, size: 17),
                  label: const Text('복구'),
                ),
              ],
            ),
            if (bots.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 48),
                child: Center(child: Text('아직 등록된 봇이 없습니다.')),
              )
            else
              for (final bot in bots) _buildPeerCard(context, bot),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _showAddBotSheet(context),
        icon: const Icon(Icons.add),
        label: const Text('새 봇 등록'),
      ),
    );
  }

  Widget _metricChip(String label, String value, Color color) {
    return Expanded(
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
          child: Column(
            children: [
              Text(
                value,
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: color,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                label,
                style: const TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: AppColors.darkMuted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPeerCard(BuildContext context, PeerInfo peer) {
    final cs = Theme.of(context).colorScheme;
    final stateColor = peer.muted
        ? AppColors.rose
        : peer.isWorking
            ? AppColors.cyan
            : peer.isWaiting
                ? AppColors.amber
                : peer.isOnline
                    ? AppColors.emerald
                    : AppColors.darkMuted;
    final stateText = peer.muted
        ? '일시정지'
        : peer.isWorking
            ? '작업중'
            : peer.isWaiting
                ? '확인대기'
                : peer.isOnline
                    ? 'ONLINE'
                    : 'OFFLINE';

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                    color: stateColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    peer.label,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: stateColor.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    stateText,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: stateColor,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'ID: ${peer.id}${peer.hostAlias != null ? ' · ${peer.hostAlias}' : ''}',
              style: TextStyle(
                fontSize: 11,
                fontFamily: 'monospace',
                color: cs.onSurface.withValues(alpha: 0.55),
              ),
            ),
            if (peer.activityDetail.isNotEmpty || peer.summary.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                peer.activityDetail.isNotEmpty
                    ? peer.activityDetail
                    : peer.summary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  color: cs.onSurface.withValues(alpha: 0.78),
                ),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                FilledButton.tonalIcon(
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
                  icon: const Icon(Icons.chat_bubble_outline, size: 15),
                  label: const Text('대화', style: TextStyle(fontSize: 12)),
                ),
                OutlinedButton.icon(
                  onPressed: () => _showMcpConfigSheet(context, peer),
                  icon: const Icon(Icons.electrical_services, size: 15),
                  label: const Text('MCP 연결', style: TextStyle(fontSize: 12)),
                ),
                OutlinedButton.icon(
                  onPressed: () => controller.togglePeerMute(peer),
                  icon: Icon(
                    peer.muted ? Icons.play_arrow : Icons.pause,
                    size: 15,
                  ),
                  label: Text(
                    peer.muted ? '재개' : '정지',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
