import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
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

  String _statusLabel(AppStrings s, String status) => switch (status) {
        'queued' => s.t('⏳ 대기', '⏳ Queued'),
        'in_progress' => s.t('⚡ 진행중', '⚡ In Progress'),
        'review' => s.t('👀 확인필요', '👀 Review'),
        'done' => s.t('✅ 완료', '✅ Done'),
        _ => status,
      };

  Color _statusColor(String s) => switch (s) {
        'queued' => AppColors.darkMuted,
        'in_progress' => AppColors.cyan,
        'review' => AppColors.amber,
        'done' => AppColors.emerald,
        _ => AppColors.teal,
      };

  Future<void> _showCreateTaskSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _CreateTaskSheet(controller: widget.controller),
    );
  }

  Future<void> _showFollowupDialog(TaskItem task) async {
    final s = AppStrings.of(context, widget.controller);
    final ctrl = TextEditingController();
    final sent = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.t('↪ 이어서 지시 · #${task.id}', '↪ Follow Up · #${task.id}')),
        content: TextField(
          controller: ctrl,
          maxLines: 3,
          autofocus: true,
          decoration: InputDecoration(
            hintText: s.t(
              '담당 봇에게 보낼 추가 지시를 입력하세요…',
              'Enter follow-up instructions for the assigned bot…',
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.t('취소', 'Cancel')),
          ),
          FilledButton(
            onPressed: () async {
              if (ctrl.text.trim().isEmpty) return;
              await widget.controller.followupTask(task.id, ctrl.text.trim());
              if (!ctx.mounted) return;
              Navigator.of(ctx).pop(true);
            },
            child: Text(s.t('전송', 'Send')),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (sent == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(s.t('추가 지시를 전송했습니다.', 'Follow-up sent.')),
        ),
      );
    }
  }

  Future<void> _confirmDeleteTask(TaskItem task) async {
    final s = AppStrings.of(context, widget.controller);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.t('업무 삭제', 'Delete Task')),
        content: Text(
          s.t(
            '#${task.id} "${task.title}" 업무를 삭제하시겠습니까?',
            'Delete task #${task.id} "${task.title}"?',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.t('취소', 'Cancel')),
          ),
          FilledButton(
            key: const ValueKey('confirm-delete-task-btn'),
            style: FilledButton.styleFrom(backgroundColor: AppColors.rose),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.t('삭제', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await widget.controller.deleteTask(task.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('업무를 삭제했습니다.', 'Task deleted.'))),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('삭제 실패: $e', 'Delete failed: $e'))),
      );
    }
  }

  Future<void> _openTaskTopicChat(TaskItem task) async {
    final s = AppStrings.of(context, widget.controller);
    try {
      final targetRoomId = await widget.controller.openTaskTopicRoom(task);
      if (!mounted) return;
      if (targetRoomId == null || targetRoomId.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              s.t(
                '주제 대화방을 열 수 없습니다.',
                'Could not open the topic chat room.',
              ),
            ),
          ),
        );
        return;
      }
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ChatRoomScreen(
            controller: widget.controller,
            roomId: targetRoomId,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t('주제 대화방 열기 실패: $e', 'Failed to open topic chat: $e'),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = AppStrings.of(context, widget.controller);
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
      (
        'all',
        s.t(
          '전체 (${widget.controller.tasks.length})',
          'All (${widget.controller.tasks.length})',
        ),
      ),
      (
        'queued',
        s.t('⏳ 대기 (${counts['queued'] ?? 0})', '⏳ Queued (${counts['queued'] ?? 0})'),
      ),
      (
        'in_progress',
        s.t(
          '⚡ 진행중 (${counts['in_progress'] ?? 0})',
          '⚡ In Progress (${counts['in_progress'] ?? 0})',
        ),
      ),
      (
        'review',
        s.t(
          '👀 확인필요 (${counts['review'] ?? 0})',
          '👀 Review (${counts['review'] ?? 0})',
        ),
      ),
      (
        'done',
        s.t('✅ 완료 (${counts['done'] ?? 0})', '✅ Done (${counts['done'] ?? 0})'),
      ),
    ];

    return Scaffold(
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
            child: TextField(
              controller: _searchCtrl,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: s.t('업무 검색…', 'Search tasks…'),
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(22),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(22),
                  borderSide: BorderSide(
                    color: Theme.of(context).brightness == Brightness.dark
                        ? AppColors.darkBorderSubtle
                        : AppColors.lightBorder,
                  ),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(22),
                  borderSide: const BorderSide(
                    color: AppColors.teal,
                    width: 1.4,
                  ),
                ),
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
                      showCheckmark: false,
                      shape: const StadiumBorder(),
                      label: Text(
                        f.$2,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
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
                            s.t(
                              '표시할 업무가 없습니다.\n채팅에서 📌 버튼이나 "+ 새 업무"로 등록해 보세요.',
                              'No tasks to display.\nUse 📌 in chat or tap "+ New Task" to add one.',
                            ),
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
                          _buildTaskCard(context, s, filtered[idx]),
                    ),
            ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'board-new-task-fab',
        onPressed: _showCreateTaskSheet,
        icon: const Icon(Icons.add_task),
        label: Text(s.t('새 업무', 'New Task')),
      ),
    );
  }

  Widget _buildTaskCard(BuildContext context, AppStrings s, TaskItem task) {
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
                    _statusLabel(s, task.status),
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
                  Text(
                    s.t('🔥 높음', '🔥 High'),
                    style: const TextStyle(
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
                      await _confirmDeleteTask(task);
                    } else {
                      await widget.controller.updateTaskStatus(task.id, value);
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'queued',
                      child: Text(s.t('⏳ 대기로 이동', '⏳ Move to Queued')),
                    ),
                    PopupMenuItem(
                      value: 'in_progress',
                      child: Text(s.t('⚡ 진행중으로 이동', '⚡ Move to In Progress')),
                    ),
                    PopupMenuItem(
                      value: 'review',
                      child: Text(s.t('👀 확인필요로 이동', '👀 Move to Review')),
                    ),
                    PopupMenuItem(
                      value: 'done',
                      child: Text(s.t('✅ 완료 처리', '✅ Mark as Done')),
                    ),
                    const PopupMenuDivider(),
                    PopupMenuItem(
                      value: 'delete',
                      child: Text(
                        s.t('삭제', 'Delete'),
                        style: const TextStyle(color: AppColors.rose),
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
                  s.t(
                    '📝 진행 기록 ${task.updates.length}건',
                    '📝 ${task.updates.length} update(s)',
                  ),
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
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (task.status != 'done')
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                    ),
                    onPressed: () =>
                        widget.controller.updateTaskStatus(task.id, 'done'),
                    icon: const Icon(Icons.check_rounded, size: 15),
                    label: Text(
                      s.t('완료', 'Done'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                if (task.assignees.isNotEmpty)
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                    ),
                    onPressed: () => _showFollowupDialog(task),
                    icon: const Icon(Icons.reply_rounded, size: 15),
                    label: Text(
                      s.t('이어서', 'Follow Up'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                OutlinedButton(
                  key: ValueKey('task-topic-chat-btn-${task.id}'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                  ),
                  onPressed: () => _openTaskTopicChat(task),
                  child: Text(
                    s.t('💬 주제 대화방', '💬 Topic Chat'),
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

class _CreateTaskSheet extends StatefulWidget {
  const _CreateTaskSheet({required this.controller});

  final HubController controller;

  @override
  State<_CreateTaskSheet> createState() => _CreateTaskSheetState();
}

class _CreateTaskSheetState extends State<_CreateTaskSheet> {
  final _titleCtrl = TextEditingController();
  final _descCtrl = TextEditingController();
  String? _selectedLeadId;
  String _priority = 'normal';
  bool _dispatch = true;

  @override
  void dispose() {
    _titleCtrl.dispose();
    _descCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final bots = widget.controller.botPeers;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        20,
        20,
        MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              s.t('새 업무 등록', 'New Task'),
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _titleCtrl,
              decoration: InputDecoration(
                labelText: s.t('업무 제목', 'Task Title'),
                hintText: s.t(
                  '예: 주간 지표 요약 보고서 작성',
                  'e.g. Write weekly metrics summary',
                ),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _descCtrl,
              maxLines: 3,
              decoration: InputDecoration(
                labelText: s.t('상세 지시 (선택)', 'Details (Optional)'),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Text(s.t('우선순위: ', 'Priority: ')),
                const SizedBox(width: 8),
                SegmentedButton<String>(
                  segments: [
                    ButtonSegment(
                      value: 'low',
                      label: Text(s.t('낮음', 'Low')),
                    ),
                    ButtonSegment(
                      value: 'normal',
                      label: Text(s.t('보통', 'Normal')),
                    ),
                    ButtonSegment(
                      value: 'high',
                      label: Text(s.t('높음', 'High')),
                    ),
                  ],
                  selected: {_priority},
                  onSelectionChanged: (sel) =>
                      setState(() => _priority = sel.first),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              s.t('담당 리드 선택 (1명)', 'Select Lead Bot (1)'),
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  key: const ValueKey('task-lead-unassigned'),
                  showCheckmark: false,
                  shape: const StadiumBorder(),
                  label: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _selectedLeadId == null
                            ? Icons.radio_button_checked
                            : Icons.radio_button_off,
                        size: 15,
                        color: _selectedLeadId == null ? AppColors.teal : null,
                      ),
                      const SizedBox(width: 6),
                      Text(s.t('미지정', 'Unassigned')),
                    ],
                  ),
                  selected: _selectedLeadId == null,
                  onSelected: (_) => setState(() => _selectedLeadId = null),
                ),
                for (final b in bots)
                  ChoiceChip(
                    key: ValueKey('task-lead-${b.id}'),
                    showCheckmark: false,
                    shape: const StadiumBorder(),
                    label: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _selectedLeadId == b.id
                              ? Icons.radio_button_checked
                              : Icons.radio_button_off,
                          size: 15,
                          color: _selectedLeadId == b.id
                              ? AppColors.teal
                              : null,
                        ),
                        const SizedBox(width: 6),
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: b.isOnline
                                ? AppColors.emerald
                                : AppColors.darkMuted,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(b.label),
                      ],
                    ),
                    selected: _selectedLeadId == b.id,
                    onSelected: (v) => setState(() {
                      _selectedLeadId = v ? b.id : null;
                    }),
                  ),
              ],
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                s.t(
                  '등록과 동시에 담당 리드에게 전용 대화방으로 지시 전송',
                  'Dispatch instructions to lead bot in a dedicated topic room',
                ),
                style: const TextStyle(fontSize: 13),
              ),
              value: _dispatch,
              onChanged: (v) => setState(() => _dispatch = v ?? true),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                key: const ValueKey('task-create-submit-btn'),
                onPressed: () async {
                  final title = _titleCtrl.text.trim();
                  if (title.isEmpty) return;
                  await widget.controller.createTask(
                    title: title,
                    description: _descCtrl.text.trim(),
                    priority: _priority,
                    assignees: _selectedLeadId != null
                        ? [_selectedLeadId!]
                        : const [],
                    dispatch: _dispatch,
                  );
                  if (!context.mounted) return;
                  Navigator.of(context).pop();
                },
                child: Text(s.t('업무 등록', 'Create Task')),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
