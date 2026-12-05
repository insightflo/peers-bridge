import 'package:flutter/material.dart';

import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import 'chat_room_screen.dart';

class BoardTab extends StatefulWidget {
  const BoardTab({super.key, required this.controller});

  final HubController controller;

  @override
  State<BoardTab> createState() => _BoardTabState();
}

class _BoardTabState extends State<BoardTab> {
  String _statusFilter = 'all';
  final _searchCtrl = TextEditingController();

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String _statusLabel(String s) => switch (s) {
        'queued' => '⏳ 대기',
        'in_progress' => '⚡ 진행중',
        'review' => '👀 확인필요',
        'done' => '✅ 완료',
        _ => s,
      };

  Color _statusColor(String s) => switch (s) {
        'queued' => AppColors.darkMuted,
        'in_progress' => AppColors.cyan,
        'review' => AppColors.amber,
        'done' => AppColors.emerald,
        _ => AppColors.teal,
      };

  Future<void> _showCreateTaskSheet() async {
    final titleCtrl = TextEditingController();
    final descCtrl = TextEditingController();
    final selectedBots = <String>{};
    var priority = 'normal';
    var dispatch = true;
    final bots = widget.controller.botPeers;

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
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '새 업무 등록',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: titleCtrl,
                  decoration: const InputDecoration(
                    labelText: '업무 제목',
                    hintText: '예: 주간 지표 요약 보고서 작성',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: descCtrl,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: '상세 지시 (선택)',
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    const Text('우선순위: '),
                    const SizedBox(width: 8),
                    SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(value: 'low', label: Text('낮음')),
                        ButtonSegment(value: 'normal', label: Text('보통')),
                        ButtonSegment(value: 'high', label: Text('높음')),
                      ],
                      selected: {priority},
                      onSelectionChanged: (s) =>
                          setModalState(() => priority = s.first),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                const Text(
                  '담당 봇 선택',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final b in bots)
                      FilterChip(
                        label: Text(b.label),
                        selected: selectedBots.contains(b.id),
                        onSelected: (v) => setModalState(() {
                          if (v) {
                            selectedBots.add(b.id);
                          } else {
                            selectedBots.remove(b.id);
                          }
                        }),
                      ),
                  ],
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    '등록과 동시에 담당 봇에게 지시 전송',
                    style: TextStyle(fontSize: 13),
                  ),
                  value: dispatch,
                  onChanged: (v) => setModalState(() => dispatch = v ?? true),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () async {
                      final title = titleCtrl.text.trim();
                      if (title.isEmpty) return;
                      await widget.controller.createTask(
                        title: title,
                        description: descCtrl.text.trim(),
                        priority: priority,
                        assignees: selectedBots.toList(),
                        dispatch: dispatch,
                      );
                      if (!ctx.mounted) return;
                      Navigator.of(ctx).pop();
                    },
                    child: const Text('업무 등록'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    titleCtrl.dispose();
    descCtrl.dispose();
  }

  Future<void> _showFollowupDialog(TaskItem task) async {
    final ctrl = TextEditingController();
    final sent = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('↪ 이어서 지시 · #${task.id}'),
        content: TextField(
          controller: ctrl,
          maxLines: 3,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '담당 봇에게 보낼 추가 지시를 입력하세요…',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () async {
              if (ctrl.text.trim().isEmpty) return;
              await widget.controller.followupTask(task.id, ctrl.text.trim());
              if (!ctx.mounted) return;
              Navigator.of(ctx).pop(true);
            },
            child: const Text('전송'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (sent == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('추가 지시를 전송했습니다.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final query = _searchCtrl.text.trim().toLowerCase();
    final filtered = widget.controller.tasks.where((t) {
      if (_statusFilter != 'all' && t.status != _statusFilter) return false;
      if (query.isNotEmpty) {
        final hay = '${t.title} ${t.description} ${t.latestUpdate}'.toLowerCase();
        if (!hay.contains(query)) return false;
      }
      return true;
    }).toList();

    final counts = widget.controller.taskCounts;
    final filters = [
      ('all', '전체 (${widget.controller.tasks.length})'),
      ('queued', '⏳ 대기 (${counts['queued'] ?? 0})'),
      ('in_progress', '⚡ 진행중 (${counts['in_progress'] ?? 0})'),
      ('review', '👀 확인필요 (${counts['review'] ?? 0})'),
      ('done', '✅ 완료 (${counts['done'] ?? 0})'),
    ];

    return Scaffold(
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
            child: TextField(
              controller: _searchCtrl,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: '업무 검색…',
                prefixIcon: const Icon(Icons.search, size: 20),
                isDense: true,
                suffixIcon: _searchCtrl.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() {});
                        },
                      )
                    : null,
              ),
            ),
          ),
          SizedBox(
            height: 44,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              children: [
                for (final f in filters)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      label: Text(f.$2, style: const TextStyle(fontSize: 12)),
                      selected: _statusFilter == f.$1,
                      onSelected: (_) => setState(() => _statusFilter = f.$1),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: widget.controller.refresh,
              child: filtered.isEmpty
                  ? ListView(
                      children: [
                        const SizedBox(height: 110),
                        Center(
                          child: Text(
                            '표시할 업무가 없습니다.\n채팅에서 📌 버튼이나 "+ 새 업무"로 등록해 보세요.',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: cs.onSurface.withValues(alpha: 0.6),
                            ),
                          ),
                        ),
                      ],
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(14, 6, 14, 90),
                      itemCount: filtered.length,
                      itemBuilder: (context, idx) =>
                          _buildTaskCard(context, filtered[idx]),
                    ),
            ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _showCreateTaskSheet,
        icon: const Icon(Icons.add_task),
        label: const Text('새 업무'),
      ),
    );
  }

  Widget _buildTaskCard(BuildContext context, TaskItem task) {
    final cs = Theme.of(context).colorScheme;
    final stColor = _statusColor(task.status);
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
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: stColor.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    _statusLabel(task.status),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: stColor,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '#${task.id}',
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'monospace',
                    color: cs.onSurface.withValues(alpha: 0.55),
                  ),
                ),
                if (task.priority == 'high') ...[
                  const SizedBox(width: 6),
                  const Text(
                    '🔥 높음',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: AppColors.rose,
                    ),
                  ),
                ],
                const Spacer(),
                PopupMenuButton<String>(
                  iconSize: 18,
                  onSelected: (value) async {
                    if (value == 'delete') {
                      await widget.controller.deleteTask(task.id);
                    } else {
                      await widget.controller.updateTaskStatus(task.id, value);
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'queued', child: Text('⏳ 대기로 이동')),
                    PopupMenuItem(
                      value: 'in_progress',
                      child: Text('⚡ 진행중으로 이동'),
                    ),
                    PopupMenuItem(value: 'review', child: Text('👀 확인필요로 이동')),
                    PopupMenuItem(value: 'done', child: Text('✅ 완료 처리')),
                    PopupMenuDivider(),
                    PopupMenuItem(
                      value: 'delete',
                      child: Text(
                        '삭제',
                        style: TextStyle(color: AppColors.rose),
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              task.title,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            if (task.latestUpdate.isNotEmpty) ...[
              const SizedBox(height: 6),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(9),
                decoration: BoxDecoration(
                  color: cs.surface.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: cs.outline.withValues(alpha: 0.4)),
                ),
                child: Text(
                  task.latestUpdate,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: cs.onSurface.withValues(alpha: 0.8),
                  ),
                ),
              ),
            ],
            if (task.assignees.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final aid in task.assignees)
                    Chip(
                      visualDensity: VisualDensity.compact,
                      label: Text(
                        '${task.responded.contains(aid) ? '✓ ' : ''}${widget.controller.peerLabelById(aid)}',
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                ],
              ),
            ],
            if (task.updates.isNotEmpty)
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(bottom: 6),
                title: Text(
                  '📝 진행 기록 ${task.updates.length}건',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurface.withValues(alpha: 0.7),
                  ),
                ),
                children: [
                  for (final u in task.updates)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Text(
                          '• [${u.by}] ${u.text}',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurface.withValues(alpha: 0.78),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (task.status != 'done')
                  FilledButton.tonalIcon(
                    onPressed: () =>
                        widget.controller.updateTaskStatus(task.id, 'done'),
                    icon: const Icon(Icons.check, size: 16),
                    label: const Text('완료', style: TextStyle(fontSize: 12)),
                  ),
                if (task.assignees.isNotEmpty)
                  OutlinedButton.icon(
                    onPressed: () => _showFollowupDialog(task),
                    icon: const Icon(Icons.reply, size: 15),
                    label: const Text('이어서', style: TextStyle(fontSize: 12)),
                  ),
                if (task.roomId != null && task.roomId!.isNotEmpty)
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => ChatRoomScreen(
                            controller: widget.controller,
                            roomId: task.roomId!,
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.chat_bubble_outline, size: 15),
                    label: const Text('대화방', style: TextStyle(fontSize: 12)),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
