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
  bool _highPriorityOnly = false;
  String? _assigneeFilter;
  final _searchCtrl = TextEditingController();

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String _statusLabel(AppStrings s, String status) => switch (status) {
        'queued' || 'todo' => s.t('⏳ 대기', '⏳ Queued'),
        'in_progress' => s.t('⚡ 진행중', '⚡ In Progress'),
        'review' => s.t('👀 확인필요', '👀 Review'),
        'done' => s.t('✅ 완료', '✅ Done'),
        _ => status,
      };

  Color _statusColor(String status, bool isDark) => switch (status) {
        'queued' || 'todo' =>
          isDark ? AppColors.darkSoft : AppColors.slateLightText,
        'in_progress' => isDark ? AppColors.cyan : AppColors.cyanLightText,
        'review' => isDark ? AppColors.amber : AppColors.amberLightText,
        'done' => isDark ? AppColors.emerald : AppColors.emeraldLightText,
        _ => isDark ? AppColors.teal : AppColors.lightTeal,
      };

  (String nextStatus, String label, IconData icon) _nextStatusAction(
    AppStrings s,
    String status,
  ) => switch (status) {
        'queued' || 'todo' => (
          'in_progress',
          s.t('시작', 'Start'),
          Icons.play_arrow_rounded,
        ),
        'in_progress' => (
          'review',
          s.t('검토', 'Review'),
          Icons.rate_review_outlined,
        ),
        'review' => (
          'done',
          s.t('완료', 'Done'),
          Icons.check_rounded,
        ),
        'done' => (
          'queued',
          s.t('다시 열기', 'Reopen'),
          Icons.replay_rounded,
        ),
        _ => (
          'in_progress',
          s.t('시작', 'Start'),
          Icons.play_arrow_rounded,
        ),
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final s = AppStrings.of(context, widget.controller);
    final query = _searchCtrl.text.trim().toLowerCase();

    // Collect assignee filter candidates (online bots first, then any assigned bots).
    final assigneeIds = <String>[];
    for (final b in widget.controller.onlineBots) {
      if (!assigneeIds.contains(b.id)) assigneeIds.add(b.id);
    }
    for (final t in widget.controller.tasks) {
      for (final aid in t.assignees) {
        if (!assigneeIds.contains(aid)) assigneeIds.add(aid);
      }
    }
    if (_assigneeFilter != null && !assigneeIds.contains(_assigneeFilter)) {
      _assigneeFilter = null;
    }

    final hasActiveFilter =
        _statusFilter != 'all' ||
        _highPriorityOnly ||
        _assigneeFilter != null ||
        query.isNotEmpty;

    final filtered = widget.controller.tasks.where((t) {
      if (_statusFilter != 'all') {
        final normalizedStatus = t.status == 'todo' ? 'queued' : t.status;
        if (normalizedStatus != _statusFilter) return false;
      }
      if (_highPriorityOnly && t.priority.toLowerCase() != 'high') {
        return false;
      }
      if (_assigneeFilter != null && !t.assignees.contains(_assigneeFilter)) {
        return false;
      }
      if (query.isNotEmpty) {
        final assigneeText = t.assignees
            .map((id) => '${widget.controller.peerLabelById(id)} $id')
            .join(' ');
        final hay =
            '${t.title} ${t.description} ${t.latestUpdate} $assigneeText'
                .toLowerCase();
        if (!hay.contains(query)) return false;
      }
      return true;
    }).toList();

    final highCount = widget.controller.tasks
        .where((t) => t.priority.toLowerCase() == 'high')
        .length;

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
              key: const Key('board-search-field'),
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
                    color: isDark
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
                        tooltip: s.t('검색어 지우기', 'Clear search'),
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
                      key: ValueKey('board-filter-status-${f.$1}'),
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
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    key: const ValueKey('board-filter-high'),
                    showCheckmark: false,
                    shape: const StadiumBorder(),
                    label: Text(
                      s.t('🔥 긴급 ($highCount)', '🔥 High ($highCount)'),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: _highPriorityOnly
                            ? (isDark ? AppColors.rose : AppColors.roseLightText)
                            : null,
                      ),
                    ),
                    selected: _highPriorityOnly,
                    onSelected: (v) => setState(() => _highPriorityOnly = v),
                  ),
                ),
                for (final aid in assigneeIds)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      key: ValueKey('board-filter-assignee-$aid'),
                      showCheckmark: false,
                      shape: const StadiumBorder(),
                      label: Text(
                        '@${widget.controller.peerLabelById(aid)}',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      selected: _assigneeFilter == aid,
                      onSelected: (_) => setState(() {
                        _assigneeFilter = _assigneeFilter == aid ? null : aid;
                      }),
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
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      children: [
                        const SizedBox(height: 80),
                        Center(
                          child: Text(
                            hasActiveFilter
                                ? s.t(
                                    '선택한 조건에 맞는 업무가 없습니다.',
                                    'No tasks match the active filters.',
                                  )
                                : s.t(
                                    '표시할 업무가 없습니다.\n채팅에서 📌 버튼이나 "+ 새 업무"로 등록해 보세요.',
                                    'No tasks to display.\nUse 📌 in chat or tap "+ New Task" to add one.',
                                  ),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: cs.onSurface.withValues(
                                alpha: isDark ? 0.76 : 0.72,
                              ),
                            ),
                          ),
                        ),
                        if (hasActiveFilter) ...[
                          const SizedBox(height: 14),
                          Center(
                            child: OutlinedButton.icon(
                              key: const ValueKey('board-reset-filters-btn'),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() {
                                  _statusFilter = 'all';
                                  _highPriorityOnly = false;
                                  _assigneeFilter = null;
                                });
                              },
                              icon: const Icon(Icons.filter_alt_off, size: 17),
                              label: Text(s.t('필터 초기화', 'Reset filters')),
                            ),
                          ),
                        ],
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final stColor = _statusColor(task.status, isDark);
    final mutedColor = cs.onSurface.withValues(alpha: isDark ? 0.76 : 0.72);
    final highColor = isDark ? AppColors.rose : AppColors.roseLightText;
    final nextAction = _nextStatusAction(s, task.status);
    return Card(
      key: ValueKey('task-card-${task.id}'),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: stColor.withValues(alpha: 0.14),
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
                      Text(
                        '#${task.id}',
                        style: TextStyle(
                          fontSize: 11,
                          fontFamily: 'monospace',
                          color: mutedColor,
                        ),
                      ),
                      if (task.priority == 'high')
                        Text(
                          s.t('🔥 높음', '🔥 High'),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: highColor,
                          ),
                        ),
                    ],
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: s.t('업무 상태 변경', 'Task actions'),
                  iconSize: 18,
                  onSelected: (value) async {
                    if (value == 'delete') {
                      await _confirmDeleteTask(task);
                    } else {
                      await widget.controller.updateTask(
                        task.id,
                        status: value,
                      );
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
                        style: TextStyle(color: highColor),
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
                    color: cs.onSurface.withValues(alpha: 0.84),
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
                    color: mutedColor,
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
                            color: cs.onSurface.withValues(alpha: 0.82),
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
                Semantics(
                  button: true,
                  label: s.t(
                    '${task.title} 상태 변경: ${nextAction.$2}',
                    'Move ${task.title} to ${nextAction.$2}',
                  ),
                  child: FilledButton.tonalIcon(
                    key: ValueKey('task-cycle-status-btn-${task.id}'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      tapTargetSize: MaterialTapTargetSize.padded,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                    ),
                    onPressed: () => widget.controller.updateTask(
                      task.id,
                      status: nextAction.$1,
                    ),
                    icon: Icon(nextAction.$3, size: 15),
                    label: Text(
                      nextAction.$2,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ),
                if (task.assignees.isNotEmpty)
                  OutlinedButton.icon(
                    key: ValueKey('task-followup-btn-${task.id}'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      tapTargetSize: MaterialTapTargetSize.padded,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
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
                    minimumSize: const Size(48, 48),
                    tapTargetSize: MaterialTapTargetSize.padded,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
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
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(s.t('우선순위:', 'Priority:')),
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
