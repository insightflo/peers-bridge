import 'dart:async' show unawaited;
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/app_sheet.dart';
import '../widgets/kubai_icon.dart';
import '../widgets/kubai_menu.dart';
import 'chat_room_screen.dart';

const String _kBoardViewPrefKey = 'peers_bridge.boardView';
const String _kBoardGroupByPrefKey = 'peers_bridge.boardGroupBy';
const String _kBoardSavedViewsPrefKey = 'peers_bridge.boardSavedViews';
const String _kBoardAnalyticsOpenPrefKey = 'peers_bridge.boardAnalyticsOpen';
const String _kTaskTemplatesPrefKey = 'peers_bridge.taskTemplates';

enum _BoardSort { newest, priority, status }

enum _BoardGroupBy { status, priority, assignee }

/// A parsed Markdown checklist item extracted from a task description.
class TaskChecklistItem {
  const TaskChecklistItem({
    required this.index,
    required this.lineIndex,
    required this.text,
    required this.checked,
  });

  final int index;
  final int lineIndex;
  final String text;
  final bool checked;
}

final RegExp _kFenceOpenRe = RegExp(r'^\s*(`{3,}|~{3,})');
final RegExp _kChecklistLineRe = RegExp(
  r'^(\s*(?:[-*+]|\d+[.)])\s+\[)([ xX])(\]\s+)(.*)$',
);

/// Normalizes a task status to canonical values:
/// `queued`, `in_progress`, `review`, `done` (`todo` -> `queued`).
String normalizeTaskStatus(String raw) {
  final s = raw.trim().toLowerCase();
  if (s == 'todo' || s.isEmpty) return 'queued';
  if (s == 'queued' || s == 'in_progress' || s == 'review' || s == 'done') {
    return s;
  }
  return 'queued';
}

/// Normalizes a task priority to canonical values:
/// `high`, `normal`, `low` (`medium` -> `normal`).
String normalizeTaskPriority(String raw) {
  final p = raw.trim().toLowerCase();
  if (p == 'high') return 'high';
  if (p == 'low') return 'low';
  if (p == 'medium' || p == 'normal' || p.isEmpty) return 'normal';
  return 'normal';
}

/// Parses Markdown checklist items (`- [ ] ...` / `- [x] ...`) from
/// [description], ignoring any lines inside fenced code blocks (`` ``` `` / `~~~`).
List<TaskChecklistItem> parseTaskChecklist(String description) {
  if (description.isEmpty) return const <TaskChecklistItem>[];
  final normalized = description.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final lines = normalized.split('\n');
  final items = <TaskChecklistItem>[];
  String? activeFenceChar;
  var activeFenceLen = 0;

  for (var lineIdx = 0; lineIdx < lines.length; lineIdx++) {
    final line = lines[lineIdx];
    final fenceMatch = _kFenceOpenRe.firstMatch(line);
    if (fenceMatch != null) {
      final marker = fenceMatch.group(1)!;
      final ch = marker[0];
      if (activeFenceChar == null) {
        activeFenceChar = ch;
        activeFenceLen = marker.length;
      } else if (activeFenceChar == ch && marker.length >= activeFenceLen) {
        activeFenceChar = null;
        activeFenceLen = 0;
      }
      continue;
    }
    if (activeFenceChar != null) continue;

    final match = _kChecklistLineRe.firstMatch(line);
    if (match == null) continue;
    final text = match.group(4)!.trim();
    if (text.isEmpty) continue;
    final checked = match.group(2)!.toLowerCase() == 'x';
    items.add(
      TaskChecklistItem(
        index: items.length,
        lineIndex: lineIdx,
        text: text,
        checked: checked,
      ),
    );
  }
  return items;
}

/// Toggles the [itemIndex]-th Markdown checklist item in [description],
/// ignoring lines inside fenced code blocks.
String toggleTaskChecklistItem(String description, int itemIndex) {
  if (description.isEmpty || itemIndex < 0) return description;
  final usesCrlf = description.contains('\r\n');
  final normalized = description.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final lines = normalized.split('\n');
  String? activeFenceChar;
  var activeFenceLen = 0;
  var currentItemIdx = 0;
  var changed = false;

  for (var lineIdx = 0; lineIdx < lines.length; lineIdx++) {
    final line = lines[lineIdx];
    final fenceMatch = _kFenceOpenRe.firstMatch(line);
    if (fenceMatch != null) {
      final marker = fenceMatch.group(1)!;
      final ch = marker[0];
      if (activeFenceChar == null) {
        activeFenceChar = ch;
        activeFenceLen = marker.length;
      } else if (activeFenceChar == ch && marker.length >= activeFenceLen) {
        activeFenceChar = null;
        activeFenceLen = 0;
      }
      continue;
    }
    if (activeFenceChar != null) continue;

    final match = _kChecklistLineRe.firstMatch(line);
    if (match == null) continue;
    final text = match.group(4)!.trim();
    if (text.isEmpty) continue;
    if (currentItemIdx == itemIndex) {
      final wasChecked = match.group(2)!.toLowerCase() == 'x';
      lines[lineIdx] =
          '${match.group(1)}${wasChecked ? ' ' : 'x'}${match.group(3)}${match.group(4)}';
      changed = true;
      break;
    }
    currentItemIdx++;
  }

  if (!changed) return description;
  final joined = lines.join('\n');
  return usesCrlf ? joined.replaceAll('\n', '\r\n') : joined;
}

/// Appends a new unchecked Markdown checklist item (`- [ ] ...`) to [description].
String appendTaskChecklistItem(String description, String itemText) {
  final clean = itemText
      .replaceAll('\r\n', ' ')
      .replaceAll('\r', ' ')
      .replaceAll('\n', ' ')
      .trim();
  if (clean.isEmpty) return description;
  final newLine = '- [ ] $clean';
  if (description.trim().isEmpty) return newLine;
  final usesCrlf = description.contains('\r\n');
  final sep = usesCrlf ? '\r\n' : '\n';
  return '${description.trimRight()}$sep$newLine';
}

/// Classifies a task timestamp into timeline buckets:
/// `'today'`, `'yesterday'`, `'this_week'`, or `'older'`.
String classifyTaskTimelineBucket(DateTime? timestamp, {DateTime? now}) {
  if (timestamp == null) return 'older';
  final ref = (now ?? DateTime.now()).toLocal();
  final today = DateTime(ref.year, ref.month, ref.day);
  final localTs = timestamp.toLocal();
  final target = DateTime(localTs.year, localTs.month, localTs.day);
  final diffDays = today.difference(target).inDays;
  if (diffDays <= 0) return 'today';
  if (diffDays == 1) return 'yesterday';
  if (diffDays <= 7) return 'this_week';
  return 'older';
}

/// Formats a compact relative age label for timeline task rows.
String formatTaskRelativeAge(
  DateTime? timestamp, {
  DateTime? now,
  bool isEnglish = false,
}) {
  if (timestamp == null) return isEnglish ? 'No date' : '날짜 없음';
  final ref = now ?? DateTime.now();
  final diff = ref.difference(timestamp);
  if (diff.isNegative || diff.inSeconds < 60) {
    return isEnglish ? 'Just now' : '방금';
  }
  if (diff.inMinutes < 60) {
    return isEnglish ? '${diff.inMinutes}m ago' : '${diff.inMinutes}분 전';
  }
  if (diff.inHours < 24) {
    return isEnglish ? '${diff.inHours}h ago' : '${diff.inHours}시간 전';
  }
  if (diff.inDays < 7) {
    return isEnglish ? '${diff.inDays}d ago' : '${diff.inDays}일 전';
  }
  if (diff.inDays < 30) {
    final weeks = (diff.inDays / 7).floor().clamp(1, 4);
    return isEnglish ? '${weeks}w ago' : '$weeks주 전';
  }
  final months = (diff.inDays / 30).floor().clamp(1, 99);
  return isEnglish ? '${months}mo ago' : '$months개월 전';
}

/// A reusable task template (built-in or user-saved in SharedPreferences).
class TaskTemplate {
  const TaskTemplate({
    required this.id,
    required this.name,
    required this.title,
    this.priority = 'normal',
    this.description = '',
    this.builtIn = false,
  });

  final String id;
  final String name;
  final String title;
  final String priority;
  final String description;
  final bool builtIn;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'name': name,
    'title': title,
    'priority': normalizeTaskPriority(priority),
    'description': description,
  };

  static TaskTemplate? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final id = (raw['id'] ?? '').toString().trim();
    final name = (raw['name'] ?? '').toString().trim();
    final title = (raw['title'] ?? '').toString().trim();
    if (id.isEmpty || name.isEmpty || title.isEmpty) return null;
    return TaskTemplate(
      id: id,
      name: name,
      title: title,
      priority: normalizeTaskPriority((raw['priority'] ?? 'normal').toString()),
      description: (raw['description'] ?? '').toString(),
      builtIn: false,
    );
  }
}

class _SavedBoardPreset {
  const _SavedBoardPreset({
    required this.id,
    required this.name,
    this.status = 'all',
    this.highOnly = false,
    this.assignee,
    this.query = '',
    this.sort = _BoardSort.newest,
  });

  final String id;
  final String name;
  final String status;
  final bool highOnly;
  final String? assignee;
  final String query;
  final _BoardSort sort;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'name': name,
    'status': status,
    'highOnly': highOnly,
    'assignee': assignee,
    'query': query,
    'sort': sort.name,
  };

  static _SavedBoardPreset? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final id = (raw['id'] ?? '').toString().trim();
    final name = (raw['name'] ?? '').toString().trim();
    if (id.isEmpty || name.isEmpty) return null;
    final sortRaw = (raw['sort'] ?? 'newest').toString();
    final sort = _BoardSort.values.firstWhere(
      (e) => e.name == sortRaw,
      orElse: () => _BoardSort.newest,
    );
    final assigneeRaw = raw['assignee']?.toString().trim();
    return _SavedBoardPreset(
      id: id,
      name: name,
      status: (raw['status'] ?? 'all').toString(),
      highOnly: raw['highOnly'] == true,
      assignee: (assigneeRaw != null && assigneeRaw.isNotEmpty)
          ? assigneeRaw
          : null,
      query: (raw['query'] ?? '').toString(),
      sort: sort,
    );
  }
}

class BoardTab extends StatefulWidget {
  const BoardTab({super.key, required this.controller});

  final HubController controller;

  @override
  State<BoardTab> createState() => _BoardTabState();
}

class _BoardTabState extends State<BoardTab> {
  String _statusFilter = 'all';
  String _priorityFilter = 'all';
  bool _highPriorityOnly = false;
  String? _assigneeFilter;
  String _hasSubtasksFilter = 'all';
  String _ageFilter = 'any';
  String _viewMode = 'board';
  _BoardGroupBy _groupBy = _BoardGroupBy.status;
  final Set<String> _collapsedLanes = <String>{};
  _BoardSort _sortBy = _BoardSort.newest;
  List<_SavedBoardPreset> _savedPresets = const [];
  String? _activePresetId;
  bool _analyticsOpen = false;
  bool _sheetOpen = false;
  bool _quickAdding = false;
  final _quickAddCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _loadBoardPrefs();
  }

  @override
  void dispose() {
    _quickAddCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadBoardPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedView = prefs.getString(_kBoardViewPrefKey);
      final savedGroupBy = prefs.getString(_kBoardGroupByPrefKey);
      final savedAnalyticsOpen = prefs.getBool(_kBoardAnalyticsOpenPrefKey);
      final rawPresets = prefs.getString(_kBoardSavedViewsPrefKey);
      final loadedPresets = <_SavedBoardPreset>[];
      if (rawPresets != null && rawPresets.trim().isNotEmpty) {
        final decoded = jsonDecode(rawPresets);
        if (decoded is List) {
          for (final item in decoded) {
            final preset = _SavedBoardPreset.fromJson(item);
            if (preset != null) loadedPresets.add(preset);
          }
        }
      }
      if (!mounted) return;
      setState(() {
        if (savedView == 'board' ||
            savedView == 'list' ||
            savedView == 'timeline') {
          _viewMode = savedView!;
        }
        if (savedGroupBy != null) {
          _groupBy = _BoardGroupBy.values.firstWhere(
            (e) => e.name == savedGroupBy,
            orElse: () => _BoardGroupBy.status,
          );
        }
        if (savedAnalyticsOpen != null) {
          _analyticsOpen = savedAnalyticsOpen;
        }
        _savedPresets = loadedPresets;
      });
    } catch (_) {
      // Ignore storage read errors in constrained environments.
    }
  }

  Future<void> _toggleViewMode() async {
    final next = switch (_viewMode) {
      'board' => 'list',
      'list' => 'timeline',
      _ => 'board',
    };
    setState(() => _viewMode = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kBoardViewPrefKey, next);
    } catch (_) {}
  }

  Future<void> _setGroupBy(_BoardGroupBy next) async {
    if (_groupBy == next) return;
    setState(() => _groupBy = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kBoardGroupByPrefKey, next.name);
    } catch (_) {}
  }

  Future<void> _toggleAnalyticsOpen() async {
    final next = !_analyticsOpen;
    setState(() => _analyticsOpen = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kBoardAnalyticsOpenPrefKey, next);
    } catch (_) {}
  }

  String _formatTasksAsMarkdown(AppStrings s, List<TaskItem> tasks) {
    final buf = StringBuffer();
    buf.writeln(
      s.t('# 업무 현황판 (${tasks.length}건)', '# Task Board (${tasks.length})'),
    );
    buf.writeln();
    for (final task in tasks) {
      final check = task.status == 'done' ? 'x' : ' ';
      final priority = task.priority.trim().isEmpty
          ? 'normal'
          : task.priority.trim().toLowerCase();
      final priorityTag = priority.toUpperCase();
      final assignees = task.assignees
          .map((id) => '@${widget.controller.peerLabelById(id)}')
          .join(', ');
      final assigneeSuffix = assignees.isNotEmpty ? ' · $assignees' : '';
      buf.writeln(
        '- [$check] [$priorityTag] #${task.id} ${task.title}$assigneeSuffix',
      );
    }
    return buf.toString().trimRight();
  }

  Future<void> _exportFilteredMarkdown(
    AppStrings s,
    List<TaskItem> tasks,
  ) async {
    if (tasks.isEmpty) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text(s.t('내보낼 업무가 없습니다.', 'No tasks to export.')),
          ),
        );
      return;
    }
    final markdown = _formatTasksAsMarkdown(s, tasks);
    await Clipboard.setData(ClipboardData(text: markdown));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(
            s.t(
              '${tasks.length}건의 업무를 마크다운으로 복사했습니다.',
              'Copied ${tasks.length} task(s) as Markdown.',
            ),
          ),
        ),
      );
  }

  Future<void> _persistSavedPresets(List<_SavedBoardPreset> next) async {
    setState(() => _savedPresets = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _kBoardSavedViewsPrefKey,
        jsonEncode(next.map((p) => p.toJson()).toList()),
      );
    } catch (_) {}
  }

  Future<void> _submitQuickAdd() async {
    final title = _quickAddCtrl.text.trim();
    if (title.isEmpty || _quickAdding) return;
    final s = AppStrings.of(context, widget.controller);
    setState(() => _quickAdding = true);
    try {
      await widget.controller.createTask(
        title: title,
        status: 'queued',
        dispatch: false,
      );
      if (!mounted) return;
      _quickAddCtrl.clear();
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text(s.t('업무를 빠르게 등록했습니다.', 'Task added to queue.')),
          ),
        );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('업무 등록 실패: $e', 'Failed to add task: $e'))),
      );
    } finally {
      if (mounted) setState(() => _quickAdding = false);
    }
  }

  Future<void> _promptSavePreset() async {
    final s = AppStrings.of(context, widget.controller);
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _SaveBoardPresetDialog(s: s),
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    final preset = _SavedBoardPreset(
      id: 'preset_${DateTime.now().microsecondsSinceEpoch}',
      name: name.trim(),
      status: _statusFilter,
      highOnly: _highPriorityOnly,
      assignee: _assigneeFilter,
      query: '',
      sort: _sortBy,
    );
    await _persistSavedPresets([..._savedPresets, preset]);
    if (!mounted) return;
    setState(() => _activePresetId = preset.id);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(
            s.t(
              '필터 프리셋 "${preset.name}" 저장됨',
              'Saved filter preset "${preset.name}".',
            ),
          ),
        ),
      );
  }

  void _applyPreset(_SavedBoardPreset preset) {
    setState(() {
      _statusFilter = preset.status;
      _highPriorityOnly = preset.highOnly;
      _priorityFilter = preset.highOnly ? 'high' : 'all';
      _assigneeFilter = preset.assignee;
      _hasSubtasksFilter = 'all';
      _ageFilter = 'any';
      _sortBy = preset.sort;
      _activePresetId = preset.id;
    });
  }

  Future<void> _deletePreset(_SavedBoardPreset preset) async {
    final next = _savedPresets.where((p) => p.id != preset.id).toList();
    if (_activePresetId == preset.id) {
      _activePresetId = null;
    }
    await _persistSavedPresets(next);
  }

  int _statusRank(String status) => switch (normalizeTaskStatus(status)) {
    'queued' => 0,
    'in_progress' => 1,
    'review' => 2,
    'done' => 3,
    _ => 4,
  };

  int _priorityRank(String priority) => switch (normalizeTaskPriority(priority)) {
    'high' => 0,
    'normal' => 1,
    'low' => 2,
    _ => 3,
  };

  DateTime? _parseTaskTime(TaskItem t) {
    final raw = t.updatedAt.trim().isNotEmpty
        ? t.updatedAt.trim()
        : t.createdAt.trim();
    if (raw.isEmpty) return null;
    return DateTime.tryParse(raw);
  }

  String? _nextAdvanceStatus(String rawStatus) => switch (normalizeTaskStatus(rawStatus)) {
    'queued' => 'in_progress',
    'in_progress' => 'review',
    'review' => 'done',
    _ => null,
  };

  int get _activeMultiFilterCount =>
      (_statusFilter != 'all' ? 1 : 0) +
      (_priorityFilter != 'all' ? 1 : 0) +
      (_assigneeFilter != null ? 1 : 0) +
      (_hasSubtasksFilter != 'all' ? 1 : 0) +
      (_ageFilter != 'any' ? 1 : 0);

  bool _matchesBoardFilters(
    TaskItem t, {
    required String status,
    required String priority,
    required String? assignee,
    required String hasSubtasks,
    required String age,
    required String query,
    DateTime? now,
  }) {
    if (status != 'all') {
      final normalizedStatus = normalizeTaskStatus(t.status);
      if (normalizedStatus != status) return false;
    }
    if (priority != 'all') {
      final normalizedPriority = normalizeTaskPriority(t.priority);
      if (normalizedPriority != priority) return false;
    }
    if (assignee != null) {
      if (assignee == _kUnassignedFilterValue) {
        if (t.assignees.isNotEmpty) return false;
      } else if (!t.assignees.contains(assignee)) {
        return false;
      }
    }
    if (hasSubtasks == 'yes') {
      if (parseTaskChecklist(t.description).isEmpty) return false;
    } else if (hasSubtasks == 'no') {
      if (parseTaskChecklist(t.description).isNotEmpty) return false;
    }
    if (age == '24h' || age == '7d') {
      final ts = _parseTaskTime(t);
      if (ts == null) return false;
      final ref = now ?? DateTime.now();
      final limit = age == '24h'
          ? const Duration(hours: 24)
          : const Duration(days: 7);
      if (ref.difference(ts) > limit) return false;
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
  }

  Future<void> _showMultiFilterSheet(List<String> assigneeIds) async {
    if (mounted) setState(() => _sheetOpen = true);
    _BoardMultiFilterSelection? result;
    try {
      result = await showModalBottomSheet<_BoardMultiFilterSelection>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => _BoardMultiFilterSheet(
          controller: widget.controller,
          tasks: widget.controller.tasks,
          assigneeIds: assigneeIds,
          searchQuery: '',
          initial: _BoardMultiFilterSelection(
            status: _statusFilter,
            priority: _priorityFilter,
            assignee: _assigneeFilter,
            hasSubtasks: _hasSubtasksFilter,
            age: _ageFilter,
          ),
          matcher: _matchesBoardFilters,
        ),
      );
    } finally {
      if (mounted) setState(() => _sheetOpen = false);
    }
    if (result == null || !mounted) return;
    final applied = result;
    setState(() {
      _statusFilter = applied.status;
      _priorityFilter = applied.priority;
      _highPriorityOnly = applied.priority == 'high';
      _assigneeFilter = applied.assignee;
      _hasSubtasksFilter = applied.hasSubtasks;
      _ageFilter = applied.age;
      _activePresetId = null;
    });
  }

  Future<void> _advanceTaskWithUndo(
    AppStrings s,
    TaskItem task,
    String prevStatus,
    String nextStatus,
  ) async {
    try {
      await widget.controller.updateTask(task.id, status: nextStatus);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 4),
            persist: false,
            content: Text(
              s.t(
                '#${task.id} 상태를 "${_statusLabel(s, nextStatus)}"(으)로 변경했습니다.',
                'Moved #${task.id} to ${_statusLabel(s, nextStatus)}.',
              ),
            ),
            action: SnackBarAction(
              label: s.t('되돌리기', 'Undo'),
              onPressed: () {
                unawaited(
                  widget.controller.updateTask(task.id, status: prevStatus),
                );
              },
            ),
          ),
        );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              s.t('상태 변경 실패: $e', 'Failed to update status: $e'),
            ),
          ),
        );
    }
  }

  Widget _wrapSwipeToAdvance(
    BuildContext context,
    AppStrings s,
    TaskItem task,
    Widget child, {
    EdgeInsetsGeometry margin = const EdgeInsets.only(bottom: 10),
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final prevStatus = normalizeTaskStatus(task.status);
    final nextStatus = _nextAdvanceStatus(prevStatus);
    final bgColor = isDark ? AppColors.livePillBg : const Color(0xFFECFDF5);
    final fgColor = isDark ? AppColors.livePillText : AppColors.emeraldLightText;
    final swipeLabel = nextStatus != null
        ? s.t(
            '${_statusLabel(s, nextStatus)}(으)로 이동',
            'Advance to ${_statusLabel(s, nextStatus)}',
          )
        : s.t('이미 완료됨', 'Already done');

    return Dismissible(
      key: ValueKey('task-swipe-${task.id}'),
      direction: DismissDirection.startToEnd,
      confirmDismiss: (_) async {
        if (nextStatus == null) {
          if (mounted) {
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                SnackBar(
                  duration: const Duration(seconds: 2),
                  content: Text(
                    s.t('이미 완료된 업무입니다.', 'Task is already done.'),
                  ),
                ),
              );
          }
          return false;
        }
        await _advanceTaskWithUndo(s, task, prevStatus, nextStatus);
        return false;
      },
      background: Container(
        margin: margin,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        alignment: Alignment.centerLeft,
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(AppRadius.lg),
          border: Border.all(
            color: fgColor.withValues(alpha: 0.4),
            width: 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              nextStatus != null
                  ? Icons.arrow_forward_rounded
                  : Icons.check_circle_outline_rounded,
              size: 18,
              color: fgColor,
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                swipeLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: fgColor,
                ),
              ),
            ),
          ],
        ),
      ),
      child: child,
    );
  }

  Widget _buildSkeletonList(BuildContext context, AppStrings s) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final barColor = isDark
        ? AppColors.darkBorder.withValues(alpha: 0.72)
        : const Color(0xFFE2E8F0);
    final softBarColor = isDark
        ? AppColors.darkBorderSubtle.withValues(alpha: 0.9)
        : const Color(0xFFF1F5F9);

    return Semantics(
      liveRegion: true,
      label: s.t('업무 목록을 불러오는 중입니다.', 'Loading tasks.'),
      child: ListView.separated(
        key: const ValueKey('board-skeleton-list'),
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 90),
        itemCount: 4,
        separatorBuilder: (_, _) => const SizedBox(height: 10),
        itemBuilder: (_, idx) => ExcludeSemantics(
          child: Card(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 74,
                        height: 18,
                        decoration: BoxDecoration(
                          color: barColor,
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        width: 42,
                        height: 14,
                        decoration: BoxDecoration(
                          color: softBarColor,
                          borderRadius: BorderRadius.circular(AppRadius.xs),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Container(
                    width: double.infinity,
                    height: 16,
                    decoration: BoxDecoration(
                      color: barColor,
                      borderRadius: BorderRadius.circular(AppRadius.xs),
                    ),
                  ),
                  const SizedBox(height: 8),
                  FractionallySizedBox(
                    widthFactor: idx.isEven ? 0.68 : 0.54,
                    child: Container(
                      height: 13,
                      decoration: BoxDecoration(
                        color: softBarColor,
                        borderRadius: BorderRadius.circular(AppRadius.xs),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildErrorCardList(
    BuildContext context,
    AppStrings s,
    String errorMessage,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final errFg = isDark ? const Color(0xFFFDA4AF) : AppColors.roseLightText;
    final errBg = isDark ? const Color(0xFF2C131B) : const Color(0xFFFFF1F2);
    final errBorder = isDark
        ? const Color(0xFF9F1239)
        : const Color(0xFFFDA4AF);

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 16, 14, 90),
      children: [
        Semantics(
          liveRegion: true,
          child: Card(
            key: const ValueKey('board-error-card'),
            color: errBg,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.lg),
              side: BorderSide(color: errBorder),
            ),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.error_outline_rounded, size: 22, color: errFg),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              s.t(
                                '업무 목록을 불러오지 못했습니다',
                                'Could not load tasks',
                              ),
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w700,
                                color: errFg,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              errorMessage,
                              style: TextStyle(
                                fontSize: 12.5,
                                height: 1.4,
                                color: cs.onSurface.withValues(alpha: 0.88),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      key: const ValueKey('board-error-retry-btn'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      onPressed: () => unawaited(widget.controller.refresh()),
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(s.t('다시 시도', 'Retry')),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  List<TaskItem> _sortTasks(List<TaskItem> items) {
    final indexMap = <int, int>{
      for (var i = 0; i < items.length; i++) items[i].id: i,
    };
    int compareNewest(TaskItem a, TaskItem b) {
      final ta = _parseTaskTime(a);
      final tb = _parseTaskTime(b);
      if (ta != null && tb != null) {
        final cmp = tb.compareTo(ta);
        if (cmp != 0) return cmp;
      } else if (ta != null) {
        return -1;
      } else if (tb != null) {
        return 1;
      }
      return (indexMap[a.id] ?? 0).compareTo(indexMap[b.id] ?? 0);
    }

    final sorted = List<TaskItem>.from(items);
    sorted.sort((a, b) {
      return switch (_sortBy) {
        _BoardSort.newest => compareNewest(a, b),
        _BoardSort.priority => () {
          final p = _priorityRank(a.priority).compareTo(_priorityRank(b.priority));
          if (p != 0) return p;
          return compareNewest(a, b);
        }(),
        _BoardSort.status => () {
          final st = _statusRank(a.status).compareTo(_statusRank(b.status));
          if (st != 0) return st;
          final p = _priorityRank(a.priority).compareTo(_priorityRank(b.priority));
          if (p != 0) return p;
          return compareNewest(a, b);
        }(),
      };
    });
    return sorted;
  }

  String _sortLabel(AppStrings s, _BoardSort sort) => switch (sort) {
    _BoardSort.newest => s.t('최신순', 'Newest'),
    _BoardSort.priority => s.t('우선순위순', 'Priority'),
    _BoardSort.status => s.t('상태순', 'Status'),
  };

  String _groupByLabel(AppStrings s, _BoardGroupBy groupBy) => switch (groupBy) {
    _BoardGroupBy.status => s.t('상태별', 'Status'),
    _BoardGroupBy.priority => s.t('우선순위별', 'Priority'),
    _BoardGroupBy.assignee => s.t('담당자별', 'Assignee'),
  };

  String _priorityLaneLabel(AppStrings s, String priority) =>
      switch (normalizeTaskPriority(priority)) {
        'high' => s.t('높음', 'High'),
        'low' => s.t('낮음', 'Low'),
        _ => s.t('보통', 'Normal'),
      };

  Color _priorityLaneColor(String priority, bool isDark) =>
      switch (normalizeTaskPriority(priority)) {
        'high' => isDark ? AppColors.rose : AppColors.roseLightText,
        'low' => isDark ? AppColors.darkSoft : AppColors.slateLightText,
        _ => isDark ? AppColors.cyan : AppColors.cyanLightText,
      };

  String _statusLabel(AppStrings s, String status) => switch (status) {
        'queued' || 'todo' => s.t('대기', 'Queued'),
        'in_progress' => s.t('진행중', 'In Progress'),
        'review' => s.t('확인필요', 'Review'),
        'done' => s.t('완료', 'Done'),
        _ => status,
      };

  Color _statusColor(String status, bool isDark) => switch (status) {
        'queued' || 'todo' =>
          isDark ? AppColors.darkSoft : AppColors.slateLightText,
        'in_progress' => isDark ? AppColors.cyan : AppColors.cyanLightText,
        'review' => isDark ? AppColors.amber : AppColors.amberLightText,
        'done' => isDark ? AppColors.emerald : AppColors.emeraldLightText,
        _ => isDark ? AppColors.teal : AppColors.chatUnreadLight,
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
    if (mounted) setState(() => _sheetOpen = true);
    try {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => _CreateTaskSheet(controller: widget.controller),
      );
    } finally {
      if (mounted) setState(() => _sheetOpen = false);
    }
  }

  Future<void> _showTaskDetailSheet(TaskItem task) async {
    if (mounted) setState(() => _sheetOpen = true);
    String? jumpRoomId;
    try {
      jumpRoomId = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => _TaskDetailSheet(
          controller: widget.controller,
          initialTask: task,
        ),
      );
    } finally {
      if (mounted) setState(() => _sheetOpen = false);
    }
    if (jumpRoomId != null && jumpRoomId.trim().isNotEmpty && mounted) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ChatRoomScreen(
            controller: widget.controller,
            roomId: jumpRoomId!.trim(),
          ),
        ),
      );
    }
  }

  Future<void> _showFollowupDialog(TaskItem task) async {
    final s = AppStrings.of(context, widget.controller);
    final sent = await showDialog<bool>(
      context: context,
      builder: (_) => _TaskFollowupDialog(
        controller: widget.controller,
        task: task,
        s: s,
      ),
    );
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
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).brightness == Brightness.dark
                  ? AppColors.unreadBadgeDarkBg
                  : AppColors.roseLightText,
              foregroundColor: Colors.white,
            ),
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
    if (_assigneeFilter != null &&
        _assigneeFilter != _kUnassignedFilterValue &&
        !assigneeIds.contains(_assigneeFilter)) {
      _assigneeFilter = null;
    }

    final activeMultiCount = _activeMultiFilterCount;
    final hasActiveFilter = activeMultiCount > 0;
    final now = DateTime.now();

    final filtered = widget.controller.tasks
        .where(
          (t) => _matchesBoardFilters(
            t,
            status: _statusFilter,
            priority: _priorityFilter,
            assignee: _assigneeFilter,
            hasSubtasks: _hasSubtasksFilter,
            age: _ageFilter,
            query: '',
            now: now,
          ),
        )
        .toList();

    final sortedTasks = _sortTasks(filtered);
    final errMsg = widget.controller.lastError?.trim();
    final hasError = errMsg != null && errMsg.isNotEmpty;
    final isLoading =
        widget.controller.connectionState == HubConnectionState.connecting ||
        (widget.controller.connectionState == HubConnectionState.reconnecting &&
            !hasError);
    final showSkeleton = widget.controller.tasks.isEmpty && isLoading;
    final showErrorCard =
        widget.controller.tasks.isEmpty && !isLoading && hasError;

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
        s.t('대기 (${counts['queued'] ?? 0})', 'Queued (${counts['queued'] ?? 0})'),
      ),
      (
        'in_progress',
        s.t(
          '진행중 (${counts['in_progress'] ?? 0})',
          'In Progress (${counts['in_progress'] ?? 0})',
        ),
      ),
      (
        'review',
        s.t(
          '확인필요 (${counts['review'] ?? 0})',
          'Review (${counts['review'] ?? 0})',
        ),
      ),
      (
        'done',
        s.t('완료 (${counts['done'] ?? 0})', 'Done (${counts['done'] ?? 0})'),
      ),
    ];

    final urgentPresetSelected =
        _activePresetId == 'builtin_urgent' ||
        (_statusFilter == 'all' &&
            _highPriorityOnly &&
            _assigneeFilter == null);
    final reviewPresetSelected =
        _activePresetId == 'builtin_review' ||
        (_statusFilter == 'review' &&
            !_highPriorityOnly &&
            _assigneeFilter == null);
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final allTasks = widget.controller.tasks;

    return Scaffold(
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
            child: Row(
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(left: 4, right: 4),
                    child: Text(
                      hasActiveFilter
                          ? s.t(
                              '업무 ${sortedTasks.length}/${allTasks.length}건',
                              '${sortedTasks.length}/${allTasks.length} tasks',
                            )
                          : s.t(
                              '업무 ${sortedTasks.length}건',
                              '${sortedTasks.length} tasks',
                            ),
                      key: const Key('board-task-summary-label'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                Semantics(
                  button: true,
                  label: switch (_viewMode) {
                    'board' => s.t(
                      '컴팩트 리스트 보기로 전환',
                      'Switch to compact list view',
                    ),
                    'list' => s.t(
                      '타임라인 보기로 전환',
                      'Switch to timeline view',
                    ),
                    _ => s.t('보드 보기로 전환', 'Switch to board view'),
                  },
                  child: IconButton(
                    key: const Key('board-view-toggle'),
                    style: IconButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    tooltip: switch (_viewMode) {
                      'board' => s.t('리스트 보기', 'Compact list'),
                      'list' => s.t('타임라인 보기', 'Timeline view'),
                      _ => s.t('보드 보기', 'Board view'),
                    },
                    icon: KubaiDuoIcon(
                      switch (_viewMode) {
                        'board' => KubaiIconName.list,
                        'list' => KubaiIconName.calendar,
                        _ => KubaiIconName.board,
                      },
                      size: 20,
                      color: accentFg,
                    ),
                    onPressed: _toggleViewMode,
                  ),
                ),
                Semantics(
                  button: true,
                  label: s.t(
                    '그룹화: ${_groupByLabel(s, _groupBy)}',
                    'Group by: ${_groupByLabel(s, _groupBy)}',
                  ),
                  child: PopupMenuButton<_BoardGroupBy>(
                    key: const Key('board-groupby-btn'),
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
                      '그룹화 (${_groupByLabel(s, _groupBy)})',
                      'Group by (${_groupByLabel(s, _groupBy)})',
                    ),
                    onSelected: _setGroupBy,
                    itemBuilder: (_) => [
                      for (final option in _BoardGroupBy.values)
                        PopupMenuItem<_BoardGroupBy>(
                          key: ValueKey('board-groupby-option-${option.name}'),
                          value: option,
                          child: KubaiPopupMenuRow(
                            icon: _groupBy == option
                                ? KubaiIconName.check
                                : KubaiIconName.board,
                            active: _groupBy == option,
                            color: _groupBy == option ? accentFg : null,
                            label: _groupByLabel(s, option),
                          ),
                        ),
                    ],
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 48,
                      ),
                      child: Center(
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: [
                            KubaiDuoIcon(
                              KubaiIconName.board,
                              size: 20,
                              color: accentFg,
                              active: _groupBy != _BoardGroupBy.status,
                            ),
                            if (_groupBy != _BoardGroupBy.status)
                              Positioned(
                                right: -3,
                                top: -3,
                                child: Container(
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    color: isDark
                                        ? AppColors.amber
                                        : AppColors.amberLightText,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  label: s.t(
                    '정렬: ${_sortLabel(s, _sortBy)}',
                    'Sort: ${_sortLabel(s, _sortBy)}',
                  ),
                  child: PopupMenuButton<_BoardSort>(
                    key: const Key('board-sort-btn'),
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
                      '정렬 (${_sortLabel(s, _sortBy)})',
                      'Sort (${_sortLabel(s, _sortBy)})',
                    ),
                    onSelected: (value) => setState(() {
                      _sortBy = value;
                      _activePresetId = null;
                    }),
                    itemBuilder: (_) => [
                      for (final option in _BoardSort.values)
                        PopupMenuItem<_BoardSort>(
                          key: ValueKey('board-sort-option-${option.name}'),
                          value: option,
                          child: KubaiPopupMenuRow(
                            icon: _sortBy == option
                                ? KubaiIconName.check
                                : KubaiIconName.tune,
                            active: _sortBy == option,
                            color: _sortBy == option ? accentFg : null,
                            label: _sortLabel(s, option),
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
                          active: _sortBy != _BoardSort.newest,
                        ),
                      ),
                    ),
                  ),
                ),
                Semantics(
                  button: true,
                  label: s.t('마크다운으로 내보내기', 'Export filtered tasks as Markdown'),
                  child: IconButton(
                    key: const Key('board-export-md-btn'),
                    style: IconButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.standard,
                    ),
                    tooltip: s.t('마크다운으로 내보내기', 'Export Markdown'),
                    icon: KubaiDuoIcon(
                      KubaiIconName.export,
                      size: 20,
                      color: accentFg,
                    ),
                    onPressed: () => _exportFilteredMarkdown(s, sortedTasks),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 2),
            child: _sheetOpen
                ? const SizedBox(height: 48)
                : Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const Key('board-quick-add-field'),
                          controller: _quickAddCtrl,
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _submitQuickAdd(),
                          decoration: InputDecoration(
                            hintText: s.t(
                              '빠른 업무 추가 후 Enter…',
                              'Quick add task title…',
                            ),
                            prefixIcon: const Padding(
                              padding: EdgeInsets.all(12),
                              child: KubaiDuoIcon(KubaiIconName.bolt, size: 17),
                            ),
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(AppRadius.md),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(AppRadius.md),
                              borderSide: BorderSide(
                                color: isDark
                                    ? AppColors.darkBorderSubtle
                                    : AppColors.lightBorder,
                              ),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(AppRadius.md),
                              borderSide: const BorderSide(
                                color: AppColors.teal,
                                width: 1.4,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonalIcon(
                        key: const Key('board-quick-add-btn'),
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(48, 48),
                          visualDensity: VisualDensity.standard,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                        ),
                        onPressed: _quickAdding ? null : _submitQuickAdd,
                        icon: const Icon(Icons.add_rounded, size: 18),
                        label: Text(s.t('추가', 'Add')),
                      ),
                    ],
                  ),
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
              child: Row(
                children: [
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Semantics(
                    button: true,
                    label: activeMultiCount > 0
                        ? s.t(
                            '다중 필터 열기, $activeMultiCount개 활성',
                            'Open multi-facet filters, $activeMultiCount active',
                          )
                        : s.t('다중 필터 열기', 'Open multi-facet filters'),
                    child: Tooltip(
                      message: s.t('필터', 'Filters'),
                      child: OutlinedButton(
                        key: const ValueKey('board-multifacet-btn'),
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(48, 48),
                          visualDensity: VisualDensity.standard,
                          tapTargetSize: MaterialTapTargetSize.padded,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          shape: const StadiumBorder(),
                          backgroundColor: activeMultiCount > 0
                              ? accentFg.withValues(alpha: isDark ? 0.16 : 0.12)
                              : null,
                          side: BorderSide(
                            color: activeMultiCount > 0
                                ? accentFg.withValues(alpha: 0.6)
                                : (isDark
                                      ? AppColors.darkBorder
                                      : AppColors.lightBorder),
                          ),
                        ),
                        onPressed: () => _showMultiFilterSheet(assigneeIds),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            KubaiDuoIcon(
                              KubaiIconName.filter,
                              size: 16,
                              color: accentFg,
                              active: activeMultiCount > 0,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              s.t('필터', 'Filters'),
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: accentFg,
                              ),
                            ),
                            if (activeMultiCount > 0) ...[
                              const SizedBox(width: 6),
                              Container(
                                key: const ValueKey('board-multifacet-badge'),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: accentFg,
                                  borderRadius: BorderRadius.circular(AppRadius.pill),
                                ),
                                child: Text(
                                  '$activeMultiCount',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w800,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                    color: isDark
                                        ? AppColors.darkBg
                                        : Colors.white,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                KubaiTabStrip<String>(
                  padding: EdgeInsets.zero,
                  minHeight: 48,
                  scrollable: false,
                  selectedValue: _statusFilter,
                  onChanged: (value) => setState(() {
                    _statusFilter = value;
                    _activePresetId = null;
                  }),
                  items: [
                    for (final f in filters)
                      KubaiTabItem<String>(
                        itemKey: ValueKey('board-filter-status-${f.$1}'),
                        value: f.$1,
                        label: f.$2,
                        icon: switch (f.$1) {
                          'queued' => KubaiIconName.history,
                          'in_progress' => KubaiIconName.bolt,
                          'review' => KubaiIconName.eye,
                          'done' => KubaiIconName.check,
                          _ => KubaiIconName.board,
                        },
                      ),
                  ],
                ),
              ],
            ),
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
                    key: const ValueKey('board-preset-builtin-urgent'),
                    visualDensity: VisualDensity.compact,
                    showCheckmark: false,
                    shape: const StadiumBorder(),
                    avatar: KubaiDuoIcon(
                      KubaiIconName.flame,
                      size: 15,
                      color: isDark ? AppColors.rose : AppColors.roseLightText,
                      active: urgentPresetSelected,
                    ),
                    label: Text(
                      s.t('긴급 프리셋', 'Urgent'),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: urgentPresetSelected
                            ? (isDark ? AppColors.rose : AppColors.roseLightText)
                            : null,
                      ),
                    ),
                    selected: urgentPresetSelected,
                    onSelected: (selected) {
                      setState(() {
                        if (selected) {
                          _statusFilter = 'all';
                          _highPriorityOnly = true;
                          _priorityFilter = 'high';
                          _assigneeFilter = null;
                          _hasSubtasksFilter = 'all';
                          _ageFilter = 'any';
                          _activePresetId = 'builtin_urgent';
                        } else {
                          _highPriorityOnly = false;
                          if (_priorityFilter == 'high') {
                            _priorityFilter = 'all';
                          }
                          _activePresetId = null;
                        }
                      });
                    },
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    key: const ValueKey('board-preset-builtin-review'),
                    visualDensity: VisualDensity.compact,
                    showCheckmark: false,
                    shape: const StadiumBorder(),
                    avatar: KubaiDuoIcon(
                      KubaiIconName.eye,
                      size: 15,
                      color: AppColors.amberTextFor(
                        Theme.of(context).brightness,
                      ),
                      active: reviewPresetSelected,
                    ),
                    label: Text(
                      s.t('검토 프리셋', 'Review'),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: reviewPresetSelected
                            ? AppColors.amberTextFor(
                                Theme.of(context).brightness,
                              )
                            : null,
                      ),
                    ),
                    selected: reviewPresetSelected,
                    onSelected: (selected) {
                      setState(() {
                        if (selected) {
                          _statusFilter = 'review';
                          _highPriorityOnly = false;
                          _priorityFilter = 'all';
                          _assigneeFilter = null;
                          _hasSubtasksFilter = 'all';
                          _ageFilter = 'any';
                          _activePresetId = 'builtin_review';
                        } else {
                          _statusFilter = 'all';
                          _activePresetId = null;
                        }
                      });
                    },
                  ),
                ),
                for (final preset in _savedPresets)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: InputChip(
                      key: ValueKey('board-preset-custom-${preset.id}'),
                      visualDensity: VisualDensity.compact,
                      showCheckmark: false,
                      shape: const StadiumBorder(),
                      label: Text(
                        preset.name,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      selected: _activePresetId == preset.id,
                      onSelected: (_) => _applyPreset(preset),
                      deleteButtonTooltipMessage: s.t('프리셋 삭제', 'Delete preset'),
                      onDeleted: () => _deletePreset(preset),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ActionChip(
                    key: const ValueKey('board-save-preset-btn'),
                    visualDensity: VisualDensity.compact,
                    shape: const StadiumBorder(),
                    label: Text(
                      s.t('+ 저장', '+ Save'),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: accentFg,
                      ),
                    ),
                    onPressed: _promptSavePreset,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    key: const ValueKey('board-filter-high'),
                    visualDensity: VisualDensity.compact,
                    showCheckmark: false,
                    shape: const StadiumBorder(),
                      avatar: KubaiDuoIcon(
                        KubaiIconName.flame,
                        size: 15,
                        color: isDark ? AppColors.rose : AppColors.roseLightText,
                        active: _highPriorityOnly,
                      ),
                      label: Text(
                        s.t('긴급 ($highCount)', 'High ($highCount)'),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: _highPriorityOnly
                              ? (isDark ? AppColors.rose : AppColors.roseLightText)
                              : null,
                        ),
                      ),
                      selected: _highPriorityOnly,
                      onSelected: (v) => setState(() {
                        _highPriorityOnly = v;
                        _priorityFilter = v
                            ? 'high'
                            : (_priorityFilter == 'high'
                                  ? 'all'
                                  : _priorityFilter);
                        _activePresetId = null;
                      }),
                  ),
                ),
                for (final aid in assigneeIds)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      key: ValueKey('board-filter-assignee-$aid'),
                      visualDensity: VisualDensity.compact,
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
                        _activePresetId = null;
                      }),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: widget.controller.refresh,
              child: showSkeleton
                  ? _buildSkeletonList(context, s)
                  : showErrorCard
                  ? _buildErrorCardList(context, s, errMsg)
                  : sortedTasks.isEmpty
                  ? ListView(
                      padding: const EdgeInsets.fromLTRB(14, 6, 14, 90),
                      children: [
                        _buildAnalyticsCard(context, s),
                        const SizedBox(height: 60),
                        Semantics(
                          liveRegion: true,
                          child: Center(
                            child: Text(
                              hasActiveFilter
                                  ? s.t(
                                      '선택한 조건에 맞는 업무가 없습니다.',
                                      'No tasks match the active filters.',
                                    )
                                  : s.t(
                                      '표시할 업무가 없습니다.\n채팅에서 업무 등록 버튼이나 "+ 새 업무"로 등록해 보세요.',
                                      'No tasks to display.\nPin a task from chat or tap "+ New Task" to add one.',
                                    ),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: cs.onSurface.withValues(
                                  alpha: isDark ? 0.76 : 0.72,
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (hasActiveFilter) ...[
                          const SizedBox(height: 14),
                          Center(
                            child: OutlinedButton.icon(
                              key: const ValueKey('board-reset-filters-btn'),
                              style: OutlinedButton.styleFrom(
                                minimumSize: const Size(48, 48),
                                visualDensity: VisualDensity.standard,
                              ),
                              onPressed: () {
                                setState(() {
                                  _statusFilter = 'all';
                                  _priorityFilter = 'all';
                                  _highPriorityOnly = false;
                                  _assigneeFilter = null;
                                  _hasSubtasksFilter = 'all';
                                  _ageFilter = 'any';
                                  _activePresetId = null;
                                });
                              },
                              icon: const Icon(Icons.filter_alt_off, size: 17),
                              label: Text(s.t('필터 초기화', 'Reset filters')),
                            ),
                          ),
                        ],
                      ],
                    )
                  : _viewMode == 'timeline'
                  ? _buildTimelineBoardView(context, s, sortedTasks)
                  : (_viewMode == 'list' && _groupBy == _BoardGroupBy.status)
                  ? ListView.separated(
                      key: const ValueKey('board-compact-list'),
                      padding: const EdgeInsets.fromLTRB(14, 6, 14, 90),
                      itemCount: sortedTasks.length + 1,
                      separatorBuilder: (_, _) => const SizedBox(height: 6),
                      itemBuilder: (context, idx) => idx == 0
                          ? _buildAnalyticsCard(context, s)
                          : _buildCompactTaskRow(
                              context,
                              s,
                              sortedTasks[idx - 1],
                            ),
                    )
                  : _buildGroupedBoardView(context, s, sortedTasks),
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

  Widget _buildAnalyticsCard(BuildContext context, AppStrings s) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final mutedColor = cs.onSurface.withValues(alpha: isDark ? 0.76 : 0.72);
    final highFg = isDark ? AppColors.rose : AppColors.roseLightText;

    final allTasks = widget.controller.tasks;
    final total = allTasks.length;
    var queuedCount = 0;
    var inProgressCount = 0;
    var reviewCount = 0;
    var doneCount = 0;
    var highAlertCount = 0;
    final botTotalCounts = <String, int>{};
    final botOpenCounts = <String, int>{};

    for (final t in allTasks) {
      final st = t.status == 'todo' ? 'queued' : t.status;
      switch (st) {
        case 'in_progress':
          inProgressCount++;
        case 'review':
          reviewCount++;
        case 'done':
          doneCount++;
        default:
          queuedCount++;
      }
      if (t.priority.toLowerCase() == 'high' && st != 'done') {
        highAlertCount++;
      }
      for (final aid in t.assignees) {
        botTotalCounts[aid] = (botTotalCounts[aid] ?? 0) + 1;
        if (st != 'done') {
          botOpenCounts[aid] = (botOpenCounts[aid] ?? 0) + 1;
        }
      }
    }

    final completionPct = total == 0 ? 0 : ((doneCount * 100) / total).round();
    final workloadEntries = botTotalCounts.entries.toList()
      ..sort((a, b) {
        final oa = botOpenCounts[a.key] ?? 0;
        final ob = botOpenCounts[b.key] ?? 0;
        if (oa != ob) return ob.compareTo(oa);
        if (a.value != b.value) return b.value.compareTo(a.value);
        return widget.controller
            .peerLabelById(a.key)
            .compareTo(widget.controller.peerLabelById(b.key));
      });

    final queuedColor = _statusColor('queued', isDark);
    final progressColor = _statusColor('in_progress', isDark);
    final reviewColor = _statusColor('review', isDark);
    final doneColor = _statusColor('done', isDark);

    return Card(
      key: const Key('board-analytics-card'),
      margin: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: true,
            expanded: _analyticsOpen,
            label: s.t(
              '업무 분석 요약, 완료율 $completionPct%, 긴급 알림 $highAlertCount건',
              'Board analytics summary, $completionPct% complete, $highAlertCount high alerts',
            ),
            child: InkWell(
              key: const Key('board-analytics-toggle'),
              borderRadius: BorderRadius.circular(AppRadius.lg),
              onTap: _toggleAnalyticsOpen,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.analytics_outlined,
                        size: 18,
                        color: accentFg,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              s.t('업무 분석', 'Analytics'),
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: doneColor.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(AppRadius.pill),
                              ),
                              child: Text(
                                '$completionPct%',
                                key: const Key('board-analytics-completion-pct'),
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                  color: doneColor,
                                ),
                              ),
                            ),
                            if (highAlertCount > 0)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: highFg.withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(AppRadius.pill),
                                ),
                                child: Text(
                                  s.t('🔥 긴급 $highAlertCount', '🔥 High $highAlertCount'),
                                  key: const Key('board-analytics-high-count'),
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                    color: highFg,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      Icon(
                        _analyticsOpen
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded,
                        size: 20,
                        color: mutedColor,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (_analyticsOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Divider(height: 1),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 12,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        s.t(
                          '완료 $doneCount/$total ($completionPct%)',
                          'Completed $doneCount/$total ($completionPct%)',
                        ),
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                      Text(
                        s.t(
                          '긴급 알림 $highAlertCount건',
                          'High alerts: $highAlertCount',
                        ),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: highAlertCount > 0 ? highFg : mutedColor,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ClipRRect(
                    key: const Key('board-analytics-status-bar'),
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    child: SizedBox(
                      height: 9,
                      child: total == 0
                          ? Container(
                              color: cs.outlineVariant.withValues(alpha: 0.5),
                            )
                          : Row(
                              children: [
                                if (queuedCount > 0)
                                  Expanded(
                                    flex: queuedCount,
                                    child: Container(color: queuedColor),
                                  ),
                                if (inProgressCount > 0)
                                  Expanded(
                                    flex: inProgressCount,
                                    child: Container(color: progressColor),
                                  ),
                                if (reviewCount > 0)
                                  Expanded(
                                    flex: reviewCount,
                                    child: Container(color: reviewColor),
                                  ),
                                if (doneCount > 0)
                                  Expanded(
                                    flex: doneCount,
                                    child: Container(color: doneColor),
                                  ),
                              ],
                            ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 10,
                    runSpacing: 4,
                    children: [
                      _buildStatusLegendDot(
                        s.t('대기', 'Queued'),
                        queuedCount,
                        queuedColor,
                      ),
                      _buildStatusLegendDot(
                        s.t('진행중', 'In Progress'),
                        inProgressCount,
                        progressColor,
                      ),
                      _buildStatusLegendDot(
                        s.t('검토', 'Review'),
                        reviewCount,
                        reviewColor,
                      ),
                      _buildStatusLegendDot(
                        s.t('완료', 'Done'),
                        doneCount,
                        doneColor,
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    s.t('봇별 업무량 (탭하여 필터)', 'Bot Workload (tap to filter)'),
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: mutedColor,
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (workloadEntries.isEmpty)
                    Text(
                      s.t('배정된 봇이 없습니다.', 'No assigned bots yet.'),
                      style: TextStyle(fontSize: 12, color: mutedColor),
                    )
                  else
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        for (final entry in workloadEntries)
                          ChoiceChip(
                            key: ValueKey('board-workload-chip-${entry.key}'),
                            visualDensity: VisualDensity.standard,
                            materialTapTargetSize: MaterialTapTargetSize.padded,
                            showCheckmark: false,
                            shape: const StadiumBorder(),
                            label: Text(
                              '@${widget.controller.peerLabelById(entry.key)} · ${entry.value}',
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                            selected: _assigneeFilter == entry.key,
                            onSelected: (_) => setState(() {
                              _assigneeFilter = _assigneeFilter == entry.key
                                  ? null
                                  : entry.key;
                              _activePresetId = null;
                            }),
                          ),
                      ],
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildStatusLegendDot(String label, int count, Color color) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 4),
        Text(
          '$label $count',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: color,
          ),
        ),
      ],
    );
  }

  Widget _buildSectionHeader(
    BuildContext context,
    AppStrings s,
    String statusKey,
    int count,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final stColor = _statusColor(statusKey, isDark);
    return Padding(
      key: ValueKey('board-section-header-$statusKey'),
      padding: const EdgeInsets.fromLTRB(2, 6, 2, 6),
      child: Row(
        children: [
          Flexible(
            child: Text(
              _statusLabel(s, statusKey),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: stColor,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
            decoration: BoxDecoration(
              color: stColor.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(AppRadius.pill),
            ),
            child: Text(
              '$count',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: stColor,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSwimlaneHeader(
    BuildContext context,
    AppStrings s, {
    required String laneKey,
    required String title,
    required int count,
    required Color accentColor,
    required bool isCollapsed,
    required VoidCallback onToggle,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final pillBg = isDark
        ? accentColor.withValues(alpha: 0.16)
        : accentColor.withValues(alpha: 0.12);
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 4),
      child: Semantics(
        button: true,
        expanded: !isCollapsed,
        label: s.t(
          '$title 스윔레인, $count건, ${isCollapsed ? "펼치기" : "접기"}',
          '$title swimlane, $count task(s), ${isCollapsed ? "expand" : "collapse"}',
        ),
        child: Material(
          color: isDark ? AppColors.darkPanel : AppColors.lightCard,
          borderRadius: BorderRadius.circular(AppRadius.card),
          child: InkWell(
            key: ValueKey('board-swimlane-header-$laneKey'),
            borderRadius: BorderRadius.circular(AppRadius.card),
            onTap: onToggle,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(AppRadius.card),
                  border: Border.all(
                    color: isDark
                        ? AppColors.darkBorderSubtle
                        : AppColors.lightBorder,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      isCollapsed
                          ? Icons.chevron_right_rounded
                          : Icons.expand_more_rounded,
                      size: 20,
                      color: accentColor,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: accentColor,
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
                        color: pillBg,
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                      ),
                      child: Text(
                        '$count',
                        key: ValueKey('board-swimlane-count-$laneKey'),
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: accentColor,
                        ),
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

  Widget _buildSwimlaneBoardView(
    BuildContext context,
    AppStrings s,
    List<TaskItem> sortedTasks,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final lanes = <({String key, String title, Color color, List<TaskItem> items})>[];

    if (_groupBy == _BoardGroupBy.priority) {
      const order = ['high', 'normal', 'low'];
      final buckets = <String, List<TaskItem>>{
        for (final pr in order) pr: <TaskItem>[],
      };
      for (final t in sortedTasks) {
        final norm = normalizeTaskPriority(t.priority);
        buckets[norm]!.add(t);
      }
      for (final pr in order) {
        final items = buckets[pr]!;
        if (items.isEmpty) continue;
        lanes.add((
          key: pr,
          title: _priorityLaneLabel(s, pr),
          color: _priorityLaneColor(pr, isDark),
          items: items,
        ));
      }
    } else {
      // Group by primary assignee so each task card appears once with a unique key.
      final buckets = <String, List<TaskItem>>{};
      for (final t in sortedTasks) {
        final primaryAssignee = t.assignees.isNotEmpty
            ? t.assignees.first.trim()
            : '';
        final key = primaryAssignee.isNotEmpty ? primaryAssignee : 'unassigned';
        buckets.putIfAbsent(key, () => <TaskItem>[]).add(t);
      }
      final sortedKeys = buckets.keys.toList()
        ..sort((a, b) {
          if (a == 'unassigned') return 1;
          if (b == 'unassigned') return -1;
          return widget.controller
              .peerLabelById(a)
              .toLowerCase()
              .compareTo(widget.controller.peerLabelById(b).toLowerCase());
        });
      for (final key in sortedKeys) {
        final items = buckets[key]!;
        final title = key == 'unassigned'
            ? s.t('미지정', 'Unassigned')
            : '@${widget.controller.peerLabelById(key)}';
        final color = key == 'unassigned'
            ? (isDark ? AppColors.darkSoft : AppColors.slateLightText)
            : accentFg;
        lanes.add((key: key, title: title, color: color, items: items));
      }
    }

    final children = <Widget>[
      _buildAnalyticsCard(context, s),
    ];
    for (final lane in lanes) {
      final collapseId = '${_groupBy.name}:${lane.key}';
      final isCollapsed = _collapsedLanes.contains(collapseId);
      children.add(
        _buildSwimlaneHeader(
          context,
          s,
          laneKey: lane.key,
          title: lane.title,
          count: lane.items.length,
          accentColor: lane.color,
          isCollapsed: isCollapsed,
          onToggle: () => setState(() {
            if (!_collapsedLanes.remove(collapseId)) {
              _collapsedLanes.add(collapseId);
            }
          }),
        ),
      );
      if (!isCollapsed) {
        for (final t in lane.items) {
          if (_viewMode == 'list') {
            children.add(
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: _buildCompactTaskRow(context, s, t),
              ),
            );
          } else {
            children.add(_buildTaskCard(context, s, t));
          }
        }
      }
    }

    return ListView(
      key: _viewMode == 'list'
          ? const ValueKey('board-compact-list')
          : const ValueKey('board-grouped-view'),
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 90),
      children: children,
    );
  }

  Widget _buildTimelineBoardView(
    BuildContext context,
    AppStrings s,
    List<TaskItem> sortedTasks,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final now = DateTime.now();
    const bucketOrder = ['today', 'yesterday', 'this_week', 'older'];
    final buckets = <String, List<TaskItem>>{
      for (final b in bucketOrder) b: <TaskItem>[],
    };

    for (final task in sortedTasks) {
      final ts = _parseTaskTime(task);
      final bucket = classifyTaskTimelineBucket(ts, now: now);
      buckets[bucket]!.add(task);
    }

    String bucketLabel(String key) => switch (key) {
      'today' => s.t('오늘', 'Today'),
      'yesterday' => s.t('어제', 'Yesterday'),
      'this_week' => s.t('이번 주', 'This Week'),
      _ => s.t('이전', 'Older'),
    };

    Color bucketColor(String key) => switch (key) {
      'today' => isDark ? AppColors.teal : AppColors.chatUnreadLight,
      'yesterday' => isDark ? AppColors.cyan : AppColors.cyanLightText,
      'this_week' => isDark ? AppColors.amber : AppColors.amberLightText,
      _ => isDark ? AppColors.darkSoft : AppColors.slateLightText,
    };

    final children = <Widget>[_buildAnalyticsCard(context, s)];
    for (final bucket in bucketOrder) {
      final items = buckets[bucket]!;
      if (items.isEmpty) continue;
      final accent = bucketColor(bucket);
      final collapseId = 'timeline:$bucket';
      final isCollapsed = _collapsedLanes.contains(collapseId);
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 4),
          child: Semantics(
            button: true,
            expanded: !isCollapsed,
            label: s.t(
              '${bucketLabel(bucket)} 타임라인, ${items.length}건, ${isCollapsed ? "펼치기" : "접기"}',
              '${bucketLabel(bucket)} timeline group, ${items.length} task(s), ${isCollapsed ? "expand" : "collapse"}',
            ),
            child: Material(
              color: isDark ? AppColors.darkPanel : AppColors.lightCard,
              borderRadius: BorderRadius.circular(AppRadius.card),
              child: InkWell(
                key: ValueKey('board-timeline-header-$bucket'),
                borderRadius: BorderRadius.circular(AppRadius.card),
                onTap: () => setState(() {
                  if (!_collapsedLanes.remove(collapseId)) {
                    _collapsedLanes.add(collapseId);
                  }
                }),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(AppRadius.card),
                      border: Border.all(
                        color: isDark
                            ? AppColors.darkBorderSubtle
                            : AppColors.lightBorder,
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          isCollapsed
                              ? Icons.chevron_right_rounded
                              : Icons.expand_more_rounded,
                          size: 20,
                          color: accent,
                        ),
                        const SizedBox(width: 6),
                        Icon(
                          Icons.schedule_rounded,
                          size: 16,
                          color: accent,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            bucketLabel(bucket),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: accent,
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
                            color: accent.withValues(alpha: isDark ? 0.16 : 0.12),
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Text(
                            '${items.length}',
                            key: ValueKey('board-timeline-count-$bucket'),
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                              color: accent,
                            ),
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
      );
      if (!isCollapsed) {
        for (final task in items) {
          children.add(_buildTimelineTaskCard(context, s, task, now));
        }
      }
    }

    return ListView(
      key: const ValueKey('board-view-timeline'),
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 90),
      children: children,
    );
  }

  Widget _buildTimelineTaskCard(
    BuildContext context,
    AppStrings s,
    TaskItem task,
    DateTime now,
  ) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final stColor = _statusColor(task.status, isDark);
    final mutedColor = cs.onSurface.withValues(alpha: isDark ? 0.76 : 0.72);
    final highColor = isDark ? AppColors.rose : AppColors.roseLightText;
    final ageBg = isDark ? AppColors.darkPanel : const Color(0xFFF1F5F9);
    final ageFg = isDark ? AppColors.darkSoft : AppColors.slateLightText;
    final nextAction = _nextStatusAction(s, task.status);
    final ts = _parseTaskTime(task);
    final ageLabel = formatTaskRelativeAge(
      ts,
      now: now,
      isEnglish: s.isEnglish,
    );

    return _wrapSwipeToAdvance(
      context,
      s,
      task,
      Card(
        key: ValueKey('board-timeline-item-${task.id}'),
        margin: const EdgeInsets.only(bottom: 8),
        child: InkWell(
          key: ValueKey('task-card-tap-${task.id}'),
          borderRadius: BorderRadius.circular(AppRadius.lg),
          onTap: () => _showTaskDetailSheet(task),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: stColor.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(AppRadius.pill),
                            ),
                            child: Text(
                              _statusLabel(s, task.status),
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: stColor,
                              ),
                            ),
                          ),
                          Container(
                            key: ValueKey('task-age-chip-${task.id}'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: ageBg,
                              borderRadius: BorderRadius.circular(AppRadius.pill),
                              border: Border.all(
                                color: isDark
                                    ? AppColors.darkBorderSubtle
                                    : AppColors.lightBorder,
                              ),
                            ),
                            child: Text(
                              ageLabel,
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                                color: ageFg,
                              ),
                            ),
                          ),
                          Text(
                            '#${task.id}',
                            style: TextStyle(
                              fontSize: 11,
                              fontFamily: 'monospace',
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                              color: mutedColor,
                            ),
                          ),
                          if (normalizeTaskPriority(task.priority) == 'high')
                            Text(
                              s.t('🔥 높음', '🔥 High'),
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: highColor,
                              ),
                            ),
                          _buildChecklistBadge(context, s, task),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Text(
                        task.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (task.assignees.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          task.assignees
                              .map((id) => '@${widget.controller.peerLabelById(id)}')
                              .join(', '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: mutedColor),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Semantics(
                  button: true,
                  label: s.t(
                    '${task.title} 상태 변경: ${nextAction.$2}',
                    'Move ${task.title} to ${nextAction.$2}',
                  ),
                  child: IconButton(
                    key: ValueKey('task-cycle-status-btn-${task.id}'),
                    style: IconButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    tooltip: nextAction.$2,
                    icon: Icon(nextAction.$3, color: stColor),
                    onPressed: () => widget.controller.updateTask(
                      task.id,
                      status: nextAction.$1,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      margin: const EdgeInsets.only(bottom: 8),
    );
  }

  Widget _buildGroupedBoardView(
    BuildContext context,
    AppStrings s,
    List<TaskItem> sortedTasks,
  ) {
    if (_groupBy != _BoardGroupBy.status) {
      return _buildSwimlaneBoardView(context, s, sortedTasks);
    }
    const order = ['queued', 'in_progress', 'review', 'done'];
    final buckets = <String, List<TaskItem>>{
      for (final st in order) st: <TaskItem>[],
    };
    for (final t in sortedTasks) {
      final normalized = normalizeTaskStatus(t.status);
      final bucket = buckets.containsKey(normalized) ? normalized : 'queued';
      buckets[bucket]!.add(t);
    }
    final activeStatuses = order
        .where((st) => buckets[st]!.isNotEmpty)
        .toList();

    return LayoutBuilder(
      builder: (context, constraints) {
        final useKanbanColumns =
            constraints.maxWidth >= 720 && activeStatuses.length > 1;
        if (useKanbanColumns) {
          return SingleChildScrollView(
            key: const ValueKey('board-grouped-view'),
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 90),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildAnalyticsCard(context, s),
                const SizedBox(height: 6),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (var i = 0; i < activeStatuses.length; i++) ...[
                      if (i > 0) const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildSectionHeader(
                              context,
                              s,
                              activeStatuses[i],
                              buckets[activeStatuses[i]]!.length,
                            ),
                            for (final t in buckets[activeStatuses[i]]!)
                              _buildTaskCard(context, s, t),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          );
        }

        final children = <Widget>[
          _buildAnalyticsCard(context, s),
        ];
        for (final st in activeStatuses) {
          children.add(_buildSectionHeader(context, s, st, buckets[st]!.length));
          for (final t in buckets[st]!) {
            children.add(_buildTaskCard(context, s, t));
          }
        }
        return ListView(
          key: const ValueKey('board-grouped-view'),
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 90),
          children: children,
        );
      },
    );
  }

  Widget _buildChecklistBadge(
    BuildContext context,
    AppStrings s,
    TaskItem task,
  ) {
    final items = parseTaskChecklist(task.description);
    if (items.isEmpty) return const SizedBox.shrink();
    final doneCount = items.where((i) => i.checked).length;
    final totalCount = items.length;
    final allDone = doneCount == totalCount;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final fg = allDone
        ? (isDark ? AppColors.emerald : AppColors.emeraldLightText)
        : (isDark ? AppColors.teal : AppColors.chatUnreadLight);
    final bg = allDone
        ? (isDark ? AppColors.livePillBg : const Color(0xFFECFDF5))
        : (isDark ? AppColors.primaryBg : const Color(0xFFE0F5F1));
    return Semantics(
      label: s.t(
        '하위 체크리스트 $doneCount/$totalCount 완료',
        'Subtasks $doneCount of $totalCount completed',
      ),
      child: Container(
        key: ValueKey('task-checklist-badge-${task.id}'),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(AppRadius.pill),
          border: Border.all(color: fg.withValues(alpha: 0.35), width: 0.7),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              allDone ? Icons.check_box_rounded : Icons.checklist_rounded,
              size: 12,
              color: fg,
            ),
            const SizedBox(width: 3),
            Text(
              '$doneCount/$totalCount',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompactTaskRow(
    BuildContext context,
    AppStrings s,
    TaskItem task,
  ) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final stColor = _statusColor(task.status, isDark);
    final mutedColor = cs.onSurface.withValues(alpha: isDark ? 0.76 : 0.72);
    final highColor = isDark ? AppColors.rose : AppColors.roseLightText;
    final nextAction = _nextStatusAction(s, task.status);

    return _wrapSwipeToAdvance(
      context,
      s,
      task,
      Card(
        key: ValueKey('task-compact-row-${task.id}'),
        margin: EdgeInsets.zero,
        child: InkWell(
          key: ValueKey('task-compact-tap-${task.id}'),
          borderRadius: BorderRadius.circular(AppRadius.lg),
          onTap: () => _showTaskDetailSheet(task),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: stColor.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(AppRadius.pill),
                            ),
                            child: Text(
                              _statusLabel(s, task.status),
                              style: TextStyle(
                                fontSize: 10.5,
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
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                              color: mutedColor,
                            ),
                          ),
                          if (task.priority.toLowerCase() == 'high')
                            Text(
                              s.t('🔥 높음', '🔥 High'),
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: highColor,
                              ),
                            ),
                          _buildChecklistBadge(context, s, task),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        task.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (task.assignees.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          task.assignees
                              .map((id) => '@${widget.controller.peerLabelById(id)}')
                              .join(', '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: mutedColor),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Semantics(
                  button: true,
                  label: s.t(
                    '${task.title} 상태 변경: ${nextAction.$2}',
                    'Move ${task.title} to ${nextAction.$2}',
                  ),
                  child: IconButton(
                    key: ValueKey('task-cycle-status-btn-${task.id}'),
                    style: IconButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      visualDensity: VisualDensity.standard,
                    ),
                    tooltip: nextAction.$2,
                    icon: Icon(nextAction.$3, color: stColor),
                    onPressed: () => widget.controller.updateTask(
                      task.id,
                      status: nextAction.$1,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      margin: EdgeInsets.zero,
    );
  }

  Widget _buildTaskCard(BuildContext context, AppStrings s, TaskItem task) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final stColor = _statusColor(task.status, isDark);
    final mutedColor = cs.onSurface.withValues(alpha: isDark ? 0.76 : 0.72);
    final highColor = isDark ? AppColors.rose : AppColors.roseLightText;
    final nextAction = _nextStatusAction(s, task.status);
    return _wrapSwipeToAdvance(
      context,
      s,
      task,
      Card(
        key: ValueKey('task-card-${task.id}'),
        margin: const EdgeInsets.only(bottom: 10),
        child: InkWell(
          key: ValueKey('task-card-tap-${task.id}'),
          borderRadius: BorderRadius.circular(AppRadius.lg),
          onTap: () => _showTaskDetailSheet(task),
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
                              borderRadius: BorderRadius.circular(AppRadius.pill),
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
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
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
                          _buildChecklistBadge(context, s, task),
                        ],
                      ),
                    ),
                    PopupMenuButton<String>(
                      tooltip: s.t('업무 상태 변경', 'Task actions'),
                      icon: const KubaiDuoIcon(KubaiIconName.more, size: 18),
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
                          child: KubaiPopupMenuRow(
                            icon: KubaiIconName.history,
                            label: s.t('대기로 이동', 'Move to Queued'),
                          ),
                        ),
                        PopupMenuItem(
                          value: 'in_progress',
                          child: KubaiPopupMenuRow(
                            icon: KubaiIconName.bolt,
                            color: isDark
                                ? AppColors.cyan
                                : AppColors.cyanLightText,
                            label: s.t('진행중으로 이동', 'Move to In Progress'),
                          ),
                        ),
                        PopupMenuItem(
                          value: 'review',
                          child: KubaiPopupMenuRow(
                            icon: KubaiIconName.eye,
                            color: AppColors.amberTextFor(
                              Theme.of(context).brightness,
                            ),
                            label: s.t('확인필요로 이동', 'Move to Review'),
                          ),
                        ),
                        PopupMenuItem(
                          value: 'done',
                          child: KubaiPopupMenuRow(
                            icon: KubaiIconName.check,
                            color: isDark
                                ? AppColors.emerald
                                : AppColors.emeraldLightText,
                            label: s.t('완료 처리', 'Mark as Done'),
                          ),
                        ),
                        const PopupMenuDivider(),
                        PopupMenuItem(
                          value: 'delete',
                          child: KubaiPopupMenuRow(
                            icon: KubaiIconName.trash,
                            destructive: true,
                            label: s.t('삭제', 'Delete'),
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
                      borderRadius: BorderRadius.circular(AppRadius.xs),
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
                    title: Row(
                      children: [
                        KubaiDuoIcon(
                          KubaiIconName.edit,
                          size: 14,
                          color: mutedColor,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            s.t(
                              '진행 기록 ${task.updates.length}건',
                              '${task.updates.length} update(s)',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                              color: mutedColor,
                            ),
                          ),
                        ),
                      ],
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
        ),
      ),
    );
  }
}

class _SaveBoardPresetDialog extends StatefulWidget {
  const _SaveBoardPresetDialog({required this.s});

  final AppStrings s;

  @override
  State<_SaveBoardPresetDialog> createState() => _SaveBoardPresetDialogState();
}

class _SaveBoardPresetDialogState extends State<_SaveBoardPresetDialog> {
  final _nameCtrl = TextEditingController();

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return AlertDialog(
      title: Text(s.t('필터 프리셋 저장', 'Save Filter Preset')),
      content: TextField(
        key: const Key('board-save-preset-name-field'),
        controller: _nameCtrl,
        autofocus: true,
        textInputAction: TextInputAction.done,
        onSubmitted: (v) {
          if (v.trim().isNotEmpty) Navigator.of(context).pop(v.trim());
        },
        decoration: InputDecoration(
          labelText: s.t('프리셋 이름', 'Preset Name'),
          hintText: s.t('예: 내 긴급 검토', 'e.g. My Urgent Review'),
        ),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
          ),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.t('취소', 'Cancel')),
        ),
        FilledButton(
          key: const Key('board-save-preset-confirm-btn'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
          ),
          onPressed: () {
            final trimmed = _nameCtrl.text.trim();
            if (trimmed.isEmpty) return;
            Navigator.of(context).pop(trimmed);
          },
          child: Text(s.t('저장', 'Save')),
        ),
      ],
    );
  }
}

class _TaskFollowupDialog extends StatefulWidget {
  const _TaskFollowupDialog({
    required this.controller,
    required this.task,
    required this.s,
  });

  final HubController controller;
  final TaskItem task;
  final AppStrings s;

  @override
  State<_TaskFollowupDialog> createState() => _TaskFollowupDialogState();
}

class _TaskFollowupDialogState extends State<_TaskFollowupDialog> {
  final _ctrl = TextEditingController();
  bool _sending = false;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return AlertDialog(
      title: Text(
        s.t('↪ 이어서 지시 · #${widget.task.id}', '↪ Follow Up · #${widget.task.id}'),
      ),
      content: TextField(
        controller: _ctrl,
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
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
          ),
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(s.t('취소', 'Cancel')),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
          ),
          onPressed: _sending
              ? null
              : () async {
                  final text = _ctrl.text.trim();
                  if (text.isEmpty) return;
                  setState(() => _sending = true);
                  try {
                    await widget.controller.followupTask(widget.task.id, text);
                    if (!context.mounted) return;
                    Navigator.of(context).pop(true);
                  } finally {
                    if (mounted) setState(() => _sending = false);
                  }
                },
          child: Text(s.t('전송', 'Send')),
        ),
      ],
    );
  }
}

class _TaskDetailSheet extends StatefulWidget {
  const _TaskDetailSheet({
    required this.controller,
    required this.initialTask,
  });

  final HubController controller;
  final TaskItem initialTask;

  @override
  State<_TaskDetailSheet> createState() => _TaskDetailSheetState();
}

class _TaskDetailSheetState extends State<_TaskDetailSheet> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _descCtrl;
  final _followupCtrl = TextEditingController();
  final _newSubtaskCtrl = TextEditingController();
  final _newSubtaskFocus = FocusNode();
  late String _status;
  late String _priority;
  late Set<String> _assignees;
  bool _saving = false;
  bool _sendingFollowup = false;
  bool _updatingChecklist = false;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    final t = widget.initialTask;
    _titleCtrl = TextEditingController(text: t.title);
    _descCtrl = TextEditingController(text: t.description);
    _descCtrl.addListener(_onDescriptionChanged);
    _status = normalizeTaskStatus(t.status);
    _priority = normalizeTaskPriority(t.priority);
    _assignees = Set<String>.from(t.assignees);
  }

  void _onDescriptionChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _descCtrl.removeListener(_onDescriptionChanged);
    _titleCtrl.dispose();
    _descCtrl.dispose();
    _followupCtrl.dispose();
    _newSubtaskCtrl.dispose();
    _newSubtaskFocus.dispose();
    super.dispose();
  }

  Future<void> _toggleChecklistItem(TaskItem liveTask, int itemIndex) async {
    if (_updatingChecklist) return;
    final previous = _descCtrl.text;
    final updated = toggleTaskChecklistItem(previous, itemIndex);
    if (updated == previous) return;
    setState(() {
      _updatingChecklist = true;
      _errorText = null;
      _descCtrl.text = updated;
    });
    try {
      await widget.controller.updateTask(liveTask.id, description: updated);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _descCtrl.text = previous;
        _errorText = '$e';
      });
    } finally {
      if (mounted) setState(() => _updatingChecklist = false);
    }
  }

  Future<void> _addSubtask(TaskItem liveTask) async {
    final itemText = _newSubtaskCtrl.text.trim();
    if (itemText.isEmpty || _updatingChecklist) return;
    final previous = _descCtrl.text;
    final updated = appendTaskChecklistItem(previous, itemText);
    if (updated == previous) return;
    setState(() {
      _updatingChecklist = true;
      _errorText = null;
      _descCtrl.text = updated;
      _newSubtaskCtrl.clear();
    });
    try {
      await widget.controller.updateTask(liveTask.id, description: updated);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _descCtrl.text = previous;
        _newSubtaskCtrl.text = itemText;
        _errorText = '$e';
      });
    } finally {
      if (mounted) setState(() => _updatingChecklist = false);
    }
  }

  TaskItem _resolveLiveTask() {
    for (final t in widget.controller.tasks) {
      if (t.id == widget.initialTask.id) return t;
    }
    return widget.initialTask;
  }

  Future<void> _saveChanges(TaskItem liveTask, AppStrings s) async {
    final title = _titleCtrl.text.trim();
    if (title.isEmpty || _saving) return;
    setState(() {
      _saving = true;
      _errorText = null;
    });
    try {
      await widget.controller.updateTask(
        liveTask.id,
        title: title,
        description: _descCtrl.text.trim(),
        status: _status,
        priority: _priority,
        assignees: _assignees.toList(),
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text(s.t('업무 변경사항을 저장했습니다.', 'Task changes saved.')),
          ),
        );
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorText = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _sendFollowup(TaskItem liveTask, AppStrings s) async {
    final text = _followupCtrl.text.trim();
    if (text.isEmpty || _sendingFollowup) return;
    setState(() {
      _sendingFollowup = true;
      _errorText = null;
    });
    try {
      await widget.controller.followupTask(liveTask.id, text);
      if (!mounted) return;
      _followupCtrl.clear();
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text(s.t('추가 지시를 전송했습니다.', 'Follow-up sent.')),
          ),
        );
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorText = '$e');
    } finally {
      if (mounted) setState(() => _sendingFollowup = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final mutedColor = cs.onSurface.withValues(alpha: isDark ? 0.76 : 0.72);
    final amberFg = AppColors.amberTextFor(Theme.of(context).brightness);
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;

    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final liveTask = _resolveLiveTask();
        final bots = widget.controller.botPeers;
        final savedAssignees = liveTask.assignees;
        final activeSavedAssignees = savedAssignees.where((id) {
          final p = widget.controller.peerById(id);
          return p == null || !p.muted;
        }).toList();
        final canFollowup =
            savedAssignees.isNotEmpty && activeSavedAssignees.isNotEmpty;
        final sourceRoomId = liveTask.roomId?.trim() ?? '';

        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.85,
          minChildSize: 0.5,
          maxChildSize: 0.95,
          builder: (context, scrollController) => AppSheetSafeArea(
            child: ListView(
              key: ValueKey('task-detail-sheet-${liveTask.id}'),
              controller: scrollController,
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        s.t(
                          '업무 상세 · #${liveTask.id}',
                          'Task Detail · #${liveTask.id}',
                        ),
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                        ),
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
                if (_errorText != null) ...[
                  const SizedBox(height: 6),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      _errorText!,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: isDark ? AppColors.rose : AppColors.roseLightText,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                TextField(
                  key: const Key('task-detail-title-field'),
                  controller: _titleCtrl,
                  decoration: InputDecoration(
                    labelText: s.t('업무 제목', 'Title'),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const Key('task-detail-desc-field'),
                  controller: _descCtrl,
                  maxLines: 3,
                  decoration: InputDecoration(
                    labelText: s.t('상세 설명', 'Description'),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  s.t('상태', 'Status'),
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final item in [
                      ('queued', s.t('⏳ 대기', '⏳ Queued')),
                      ('in_progress', s.t('⚡ 진행중', '⚡ In Progress')),
                      ('review', s.t('👀 확인필요', '👀 Review')),
                      ('done', s.t('✅ 완료', '✅ Done')),
                    ])
                      ChoiceChip(
                        key: ValueKey('task-detail-status-${item.$1}'),
                        showCheckmark: false,
                        shape: const StadiumBorder(),
                        label: Text(item.$2),
                        selected: _status == item.$1,
                        onSelected: (_) => setState(() => _status = item.$1),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  s.t('우선순위', 'Priority'),
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final pr in [
                      ('low', s.t('낮음', 'Low')),
                      ('normal', s.t('보통', 'Normal')),
                      ('high', s.t('🔥 높음', '🔥 High')),
                    ])
                      ChoiceChip(
                        key: ValueKey('task-detail-priority-${pr.$1}'),
                        showCheckmark: false,
                        shape: const StadiumBorder(),
                        label: Text(pr.$2),
                        selected: _priority == pr.$1,
                        onSelected: (_) => setState(() => _priority = pr.$1),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  s.t('담당 봇', 'Assignees'),
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                if (bots.isEmpty)
                  Text(
                    s.t('등록된 봇이 없습니다.', 'No bots registered.'),
                    style: TextStyle(fontSize: 12.5, color: mutedColor),
                  )
                else
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final b in bots)
                        FilterChip(
                          key: ValueKey('task-detail-assignee-${b.id}'),
                          selected: _assignees.contains(b.id),
                          label: Text(
                            b.muted
                                ? '${b.label} (${s.t('일시정지', 'Paused')})'
                                : b.label,
                          ),
                          onSelected: (sel) => setState(() {
                            if (sel) {
                              _assignees.add(b.id);
                            } else {
                              _assignees.remove(b.id);
                            }
                          }),
                        ),
                    ],
                  ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      key: const Key('task-detail-save-btn'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                      ),
                      onPressed: _saving
                          ? null
                          : () => _saveChanges(liveTask, s),
                      icon: const Icon(Icons.save_outlined, size: 18),
                      label: Text(s.t('변경사항 저장', 'Save Changes')),
                    ),
                    if (sourceRoomId.isNotEmpty)
                      OutlinedButton.icon(
                        key: const Key('task-detail-jump-source-btn'),
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(48, 48),
                          visualDensity: VisualDensity.standard,
                        ),
                        onPressed: () {
                          if (liveTask.sourceMessageId != null) {
                            widget.controller.setPendingJumpMessage(
                              sourceRoomId,
                              liveTask.sourceMessageId!,
                            );
                          }
                          Navigator.of(context).pop(sourceRoomId);
                        },
                        icon: Icon(
                          Icons.open_in_new_rounded,
                          size: 17,
                          color: accentFg,
                        ),
                        label: Text(
                          s.t('원본 방으로 이동', 'Jump to Source Room'),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 16),
                _buildChecklistSection(
                  context,
                  s,
                  liveTask,
                  isDark: isDark,
                  cs: cs,
                  accentFg: accentFg,
                  mutedColor: mutedColor,
                ),
                const SizedBox(height: 18),
                const Divider(),
                const SizedBox(height: 12),
                Text(
                  s.t(
                    '진행 타임라인 (${liveTask.updates.length})',
                    'Progress Timeline (${liveTask.updates.length})',
                  ),
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                if (liveTask.updates.isEmpty)
                  Text(
                    s.t('아직 기록된 진행 내역이 없습니다.', 'No progress updates yet.'),
                    style: TextStyle(fontSize: 12.5, color: mutedColor),
                  )
                else
                  for (final u in liveTask.updates)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: cs.surface.withValues(alpha: 0.7),
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          border: Border.all(
                            color: cs.outline.withValues(alpha: 0.35),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              spacing: 6,
                              runSpacing: 2,
                              children: [
                                Text(
                                  u.by.isNotEmpty ? u.by : 'System',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                Text(
                                  u.kind,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: accentFg,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              u.text,
                              style: const TextStyle(fontSize: 12.8),
                            ),
                          ],
                        ),
                      ),
                    ),
                const SizedBox(height: 12),
                Text(
                  s.t('이어서 지시 보내기', 'Send Follow-up'),
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                if (!canFollowup) ...[
                  Text(
                    s.t(
                      '담당 봇이 없거나 모두 일시정지 상태라 이어서 지시를 보낼 수 없습니다. 활성 담당 봇을 지정하고 저장해 주세요.',
                      'Assign at least one active (non-paused) bot and save before sending a follow-up.',
                    ),
                    key: const Key('task-detail-followup-disabled-hint'),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: amberFg,
                    ),
                  ),
                  const SizedBox(height: 6),
                ],
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: TextField(
                        key: const Key('task-detail-followup-field'),
                        controller: _followupCtrl,
                        enabled: canFollowup && !_sendingFollowup,
                        maxLines: 2,
                        minLines: 1,
                        decoration: InputDecoration(
                          hintText: s.t(
                            '담당 봇에게 추가 지시 입력…',
                            'Enter follow-up instruction…',
                          ),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonalIcon(
                      key: const Key('task-detail-followup-btn'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                      ),
                      onPressed: (!canFollowup || _sendingFollowup)
                          ? null
                          : () => _sendFollowup(liveTask, s),
                      icon: const Icon(Icons.send_rounded, size: 17),
                      label: Text(s.t('전송', 'Send')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildChecklistSection(
    BuildContext context,
    AppStrings s,
    TaskItem liveTask, {
    required bool isDark,
    required ColorScheme cs,
    required Color accentFg,
    required Color mutedColor,
  }) {
    final items = parseTaskChecklist(_descCtrl.text);
    final doneCount = items.where((i) => i.checked).length;
    final totalCount = items.length;
    final progress = totalCount == 0 ? 0.0 : doneCount / totalCount;
    final doneColor = isDark ? AppColors.emerald : AppColors.emeraldLightText;

    return Container(
      key: const Key('task-detail-checklist-section'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: isDark
            ? AppColors.darkCard
            : AppColors.lightBg.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(
          color: isDark ? AppColors.darkBorderSubtle : AppColors.lightBorder,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.checklist_rounded, size: 17, color: accentFg),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  s.t('하위 체크리스트', 'Checklist'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: (totalCount > 0 && doneCount == totalCount
                          ? doneColor
                          : accentFg)
                      .withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
                child: Text(
                  '$doneCount/$totalCount',
                  key: const Key('task-detail-checklist-count'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: totalCount > 0 && doneCount == totalCount
                        ? doneColor
                        : accentFg,
                  ),
                ),
              ),
            ],
          ),
          if (items.isNotEmpty) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.pill),
              child: LinearProgressIndicator(
                key: const Key('task-detail-checklist-progress'),
                value: progress,
                minHeight: 6,
                backgroundColor: cs.outlineVariant.withValues(alpha: 0.45),
                valueColor: AlwaysStoppedAnimation<Color>(
                  doneCount == totalCount ? doneColor : accentFg,
                ),
              ),
            ),
            const SizedBox(height: 6),
            for (final item in items)
              Semantics(
                checked: item.checked,
                label: item.text,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: CheckboxListTile(
                    key: ValueKey('task-detail-checklist-item-${item.index}'),
                    value: item.checked,
                    dense: false,
                    visualDensity: VisualDensity.standard,
                    materialTapTargetSize: MaterialTapTargetSize.padded,
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      item.text,
                      style: TextStyle(
                        fontSize: 13,
                        decoration: item.checked
                            ? TextDecoration.lineThrough
                            : null,
                        color: item.checked ? mutedColor : cs.onSurface,
                      ),
                    ),
                    onChanged: _updatingChecklist
                        ? null
                        : (_) => _toggleChecklistItem(liveTask, item.index),
                  ),
                ),
              ),
          ] else ...[
            const SizedBox(height: 6),
            Text(
              s.t(
                '아직 체크리스트가 없습니다. 아래에서 하위 작업을 추가해 보세요.',
                'No checklist items yet. Add a subtask below.',
              ),
              style: TextStyle(fontSize: 12, color: mutedColor),
            ),
          ],
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: TextField(
                  key: const Key('task-detail-add-subtask-field'),
                  controller: _newSubtaskCtrl,
                  focusNode: _newSubtaskFocus,
                  enabled: !_updatingChecklist,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _addSubtask(liveTask),
                  decoration: InputDecoration(
                    hintText: s.t('+ 하위 작업 추가…', '+ Add subtask…'),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 10,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonalIcon(
                key: const Key('task-detail-add-subtask-btn'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  visualDensity: VisualDensity.standard,
                  tapTargetSize: MaterialTapTargetSize.padded,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                ),
                onPressed: _updatingChecklist
                    ? null
                    : () => _addSubtask(liveTask),
                icon: const Icon(Icons.add_rounded, size: 18),
                label: Text(s.t('추가', 'Add')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SaveTaskTemplateDialog extends StatefulWidget {
  const _SaveTaskTemplateDialog({
    required this.s,
    this.initialName = '',
  });

  final AppStrings s;
  final String initialName;

  @override
  State<_SaveTaskTemplateDialog> createState() =>
      _SaveTaskTemplateDialogState();
}

class _SaveTaskTemplateDialogState extends State<_SaveTaskTemplateDialog> {
  late final TextEditingController _nameCtrl;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.initialName);
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return AlertDialog(
      title: Text(s.t('업무 템플릿 저장', 'Save Task Template')),
      content: TextField(
        key: const Key('task-template-name-field'),
        controller: _nameCtrl,
        autofocus: true,
        textInputAction: TextInputAction.done,
        onSubmitted: (v) {
          if (v.trim().isNotEmpty) Navigator.of(context).pop(v.trim());
        },
        decoration: InputDecoration(
          labelText: s.t('템플릿 이름', 'Template Name'),
          hintText: s.t('예: 주간 QA 점검', 'e.g. Weekly QA Checklist'),
        ),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.t('취소', 'Cancel')),
        ),
        FilledButton(
          key: const Key('task-template-confirm-save-btn'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: () {
            final name = _nameCtrl.text.trim();
            if (name.isEmpty) return;
            Navigator.of(context).pop(name);
          },
          child: Text(s.t('저장', 'Save')),
        ),
      ],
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
  List<TaskTemplate> _customTemplates = const [];
  String? _selectedTemplateId;
  String? _templateHint;

  @override
  void initState() {
    super.initState();
    _loadCustomTemplates();
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _descCtrl.dispose();
    super.dispose();
  }

  List<TaskTemplate> _builtInTemplates(AppStrings s) => [
    TaskTemplate(
      id: 'builtin_bug_fix',
      name: s.t('🐛 버그 수정', '🐛 Bug Fix'),
      title: s.t('버그 원인 분석 및 수정', 'Investigate & fix bug'),
      priority: 'high',
      description: s.t(
        '- [ ] 재현 조건 확인\n- [ ] 원인 파악 및 패치 적용\n- [ ] 회귀 테스트 검증',
        '- [ ] Reproduce the issue\n- [ ] Identify root cause & patch\n- [ ] Verify regression tests',
      ),
      builtIn: true,
    ),
    TaskTemplate(
      id: 'builtin_release_check',
      name: s.t('🚀 배포 점검', '🚀 Release Check'),
      title: s.t('릴리즈 전 최종 점검', 'Pre-release verification'),
      priority: 'normal',
      description: s.t(
        '- [ ] 정적 분석 및 테스트 통과 확인\n- [ ] 변경 내역 검토\n- [ ] 배포 후 헬스체크',
        '- [ ] Verify analyze & tests pass\n- [ ] Review changelog\n- [ ] Run post-deploy health check',
      ),
      builtIn: true,
    ),
    TaskTemplate(
      id: 'builtin_research_brief',
      name: s.t('🔍 리서치 요약', '🔍 Research Brief'),
      title: s.t('주제 조사 및 의사결정 요약', 'Research & decision brief'),
      priority: 'low',
      description: s.t(
        '- [ ] 핵심 자료 수집\n- [ ] 대안 및 장단점 비교\n- [ ] 권장안 정리',
        '- [ ] Gather primary sources\n- [ ] Compare options & trade-offs\n- [ ] Summarize recommendation',
      ),
      builtIn: true,
    ),
  ];

  Future<void> _loadCustomTemplates() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_kTaskTemplatesPrefKey);
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final loaded = <TaskTemplate>[];
      for (final item in decoded) {
        final tpl = TaskTemplate.fromJson(item);
        if (tpl != null) loaded.add(tpl);
      }
      if (!mounted) return;
      setState(() => _customTemplates = loaded);
    } catch (_) {}
  }

  Future<void> _persistCustomTemplates(List<TaskTemplate> next) async {
    setState(() => _customTemplates = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _kTaskTemplatesPrefKey,
        jsonEncode(next.map((t) => t.toJson()).toList()),
      );
    } catch (_) {}
  }

  void _applyTemplate(TaskTemplate tpl) {
    _titleCtrl.text = tpl.title;
    _descCtrl.text = tpl.description;
    setState(() {
      _priority = normalizeTaskPriority(tpl.priority);
      _selectedTemplateId = tpl.id;
      _templateHint = null;
    });
  }

  Future<void> _saveCurrentAsTemplate(AppStrings s) async {
    final title = _titleCtrl.text.trim();
    if (title.isEmpty) {
      setState(() {
        _templateHint = s.t(
          '템플릿으로 저장하려면 먼저 업무 제목을 입력하세요.',
          'Enter a task title before saving as a template.',
        );
      });
      return;
    }
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _SaveTaskTemplateDialog(s: s, initialName: title),
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    final created = TaskTemplate(
      id: 'tpl_${DateTime.now().microsecondsSinceEpoch}',
      name: name.trim(),
      title: title,
      priority: _priority,
      description: _descCtrl.text.trim(),
      builtIn: false,
    );
    await _persistCustomTemplates([..._customTemplates, created]);
    if (!mounted) return;
    setState(() {
      _selectedTemplateId = created.id;
      _templateHint = s.t(
        '템플릿 "${created.name}" 저장됨',
        'Saved template "${created.name}".',
      );
    });
  }

  Future<void> _deleteCustomTemplate(TaskTemplate tpl) async {
    final next = _customTemplates.where((t) => t.id != tpl.id).toList();
    if (_selectedTemplateId == tpl.id) {
      _selectedTemplateId = null;
    }
    await _persistCustomTemplates(next);
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accentFg = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final bots = widget.controller.botPeers;
    final builtIns = _builtInTemplates(s);
    return AppSheetSafeArea(
      padding: const EdgeInsets.all(20),
      child: SingleChildScrollView(
        key: const Key('task-create-sheet'),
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
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              alignment: WrapAlignment.spaceBetween,
              children: [
                Text(
                  s.t('업무 템플릿', 'Task Templates'),
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Semantics(
                  button: true,
                  label: s.t('현재 입력을 템플릿으로 저장', 'Save current fields as template'),
                  child: Tooltip(
                    message: s.t(
                      '현재 제목·우선순위·설명을 템플릿으로 저장',
                      'Save current title, priority, and checklist as a template',
                    ),
                    child: TextButton.icon(
                      key: const Key('task-template-save-btn'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.padded,
                        foregroundColor: accentFg,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      onPressed: () => _saveCurrentAsTemplate(s),
                      icon: const Icon(Icons.bookmark_add_outlined, size: 17),
                      label: Text(
                        s.t('템플릿 저장', 'Save Template'),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            SingleChildScrollView(
              key: const Key('task-templates-row'),
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final tpl in builtIns)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ChoiceChip(
                        key: ValueKey('task-template-chip-${tpl.id}'),
                        visualDensity: VisualDensity.standard,
                        materialTapTargetSize: MaterialTapTargetSize.padded,
                        showCheckmark: false,
                        shape: const StadiumBorder(),
                        label: Text(
                          tpl.name,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        selected: _selectedTemplateId == tpl.id,
                        onSelected: (_) => _applyTemplate(tpl),
                      ),
                    ),
                  for (final tpl in _customTemplates)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: InputChip(
                        key: ValueKey('task-template-chip-${tpl.id}'),
                        visualDensity: VisualDensity.standard,
                        materialTapTargetSize: MaterialTapTargetSize.padded,
                        showCheckmark: false,
                        shape: const StadiumBorder(),
                        label: Text(
                          tpl.name,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        selected: _selectedTemplateId == tpl.id,
                        onSelected: (_) => _applyTemplate(tpl),
                        deleteButtonTooltipMessage: s.t(
                          '템플릿 삭제',
                          'Delete template',
                        ),
                        onDeleted: () => _deleteCustomTemplate(tpl),
                      ),
                    ),
                ],
              ),
            ),
            if (_templateHint != null) ...[
              const SizedBox(height: 4),
              Text(
                _templateHint!,
                key: const Key('task-template-hint'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: accentFg,
                ),
              ),
            ],
            const SizedBox(height: 10),
            TextField(
              key: const Key('task-create-title-field'),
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
              key: const Key('task-create-desc-field'),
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
                  key: const Key('task-create-priority-selector'),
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
                style: FilledButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  visualDensity: VisualDensity.standard,
                  tapTargetSize: MaterialTapTargetSize.padded,
                ),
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

const String _kUnassignedFilterValue = '__unassigned__';

class _BoardMultiFilterSelection {
  const _BoardMultiFilterSelection({
    required this.status,
    required this.priority,
    required this.assignee,
    required this.hasSubtasks,
    required this.age,
  });

  final String status;
  final String priority;
  final String? assignee;
  final String hasSubtasks;
  final String age;
}

typedef _BoardTaskFilterMatcher = bool Function(
  TaskItem task, {
  required String status,
  required String priority,
  required String? assignee,
  required String hasSubtasks,
  required String age,
  required String query,
  DateTime? now,
});

class _BoardMultiFilterSheet extends StatefulWidget {
  const _BoardMultiFilterSheet({
    required this.controller,
    required this.tasks,
    required this.assigneeIds,
    required this.searchQuery,
    required this.initial,
    required this.matcher,
  });

  final HubController controller;
  final List<TaskItem> tasks;
  final List<String> assigneeIds;
  final String searchQuery;
  final _BoardMultiFilterSelection initial;
  final _BoardTaskFilterMatcher matcher;

  @override
  State<_BoardMultiFilterSheet> createState() => _BoardMultiFilterSheetState();
}

class _BoardMultiFilterSheetState extends State<_BoardMultiFilterSheet> {
  late String _status;
  late String _priority;
  late String? _assignee;
  late String _hasSubtasks;
  late String _age;

  @override
  void initState() {
    super.initState();
    _status = widget.initial.status;
    _priority = widget.initial.priority;
    _assignee = widget.initial.assignee;
    _hasSubtasks = widget.initial.hasSubtasks;
    _age = widget.initial.age;
  }

  int _computeMatchCount() {
    final now = DateTime.now();
    var count = 0;
    for (final t in widget.tasks) {
      if (widget.matcher(
        t,
        status: _status,
        priority: _priority,
        assignee: _assignee,
        hasSubtasks: _hasSubtasks,
        age: _age,
        query: widget.searchQuery,
        now: now,
      )) {
        count++;
      }
    }
    return count;
  }

  Widget _facetHeader(String title) {
    return Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 6),
      child: Text(
        title,
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
      ),
    );
  }

  Widget _facetChip({
    required Key chipKey,
    required String label,
    required bool selected,
    required VoidCallback onTap,
    required Color accent,
  }) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
      child: ChoiceChip(
        key: chipKey,
        visualDensity: VisualDensity.standard,
        materialTapTargetSize: MaterialTapTargetSize.padded,
        showCheckmark: false,
        shape: const StadiumBorder(),
        label: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            color: selected ? accent : null,
          ),
        ),
        selected: selected,
        onSelected: (_) => onTap(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context, widget.controller);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final matchCount = _computeMatchCount();
    final maxSheetHeight = MediaQuery.sizeOf(context).height * 0.85;

    final statusOptions = <(String, String)>[
      ('all', s.t('전체', 'All')),
      ('queued', s.t('대기', 'Queued')),
      ('in_progress', s.t('진행중', 'In Progress')),
      ('review', s.t('확인필요', 'Review')),
      ('done', s.t('완료', 'Done')),
    ];
    final priorityOptions = <(String, String)>[
      ('all', s.t('전체', 'All')),
      ('high', s.t('높음', 'High')),
      ('normal', s.t('보통', 'Normal')),
      ('low', s.t('낮음', 'Low')),
    ];
    final subtasksOptions = <(String, String)>[
      ('all', s.t('전체', 'All')),
      ('yes', s.t('있음', 'Yes')),
      ('no', s.t('없음', 'No')),
    ];
    final ageOptions = <(String, String)>[
      ('any', s.t('전체 기간', 'Any')),
      ('24h', s.t('최근 24시간', '24h')),
      ('7d', s.t('최근 7일', '7d')),
    ];

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxSheetHeight),
      child: AppSheetSafeArea(
        key: const ValueKey('board-multifacet-sheet'),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            KubaiSheetHeader(
              title: s.t('업무 다중 필터', 'Multi-Facet Filters'),
              icon: KubaiIconName.filter,
              accentColor: accent,
              closeTooltip: s.t('닫기', 'Close'),
              onClose: () => Navigator.of(context).pop(),
            ),
            const Divider(height: 1),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _facetHeader(s.t('상태', 'Status')),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final opt in statusOptions)
                          _facetChip(
                            chipKey: ValueKey('multifacet-status-${opt.$1}'),
                            label: opt.$2,
                            selected: _status == opt.$1,
                            accent: accent,
                            onTap: () => setState(() => _status = opt.$1),
                          ),
                      ],
                    ),
                    _facetHeader(s.t('우선순위', 'Priority')),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final opt in priorityOptions)
                          _facetChip(
                            chipKey: ValueKey('multifacet-priority-${opt.$1}'),
                            label: opt.$2,
                            selected: _priority == opt.$1,
                            accent: accent,
                            onTap: () => setState(() => _priority = opt.$1),
                          ),
                      ],
                    ),
                    _facetHeader(s.t('담당자', 'Assignee')),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        _facetChip(
                          chipKey: const ValueKey('multifacet-assignee-all'),
                          label: s.t('전체', 'All'),
                          selected: _assignee == null,
                          accent: accent,
                          onTap: () => setState(() => _assignee = null),
                        ),
                        for (final aid in widget.assigneeIds)
                          _facetChip(
                            chipKey: ValueKey('multifacet-assignee-$aid'),
                            label: '@${widget.controller.peerLabelById(aid)}',
                            selected: _assignee == aid,
                            accent: accent,
                            onTap: () => setState(
                              () => _assignee = _assignee == aid ? null : aid,
                            ),
                          ),
                        _facetChip(
                          chipKey: const ValueKey(
                            'multifacet-assignee-unassigned',
                          ),
                          label: s.t('미지정', 'Unassigned'),
                          selected: _assignee == _kUnassignedFilterValue,
                          accent: accent,
                          onTap: () => setState(
                            () => _assignee =
                                _assignee == _kUnassignedFilterValue
                                    ? null
                                    : _kUnassignedFilterValue,
                          ),
                        ),
                      ],
                    ),
                    _facetHeader(s.t('하위 체크리스트', 'Has Subtasks')),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final opt in subtasksOptions)
                          _facetChip(
                            chipKey: ValueKey('multifacet-subtasks-${opt.$1}'),
                            label: opt.$2,
                            selected: _hasSubtasks == opt.$1,
                            accent: accent,
                            onTap: () => setState(() => _hasSubtasks = opt.$1),
                          ),
                      ],
                    ),
                    _facetHeader(s.t('업데이트 기간', 'Age')),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final opt in ageOptions)
                          _facetChip(
                            chipKey: ValueKey('multifacet-age-${opt.$1}'),
                            label: opt.$2,
                            selected: _age == opt.$1,
                            accent: accent,
                            onTap: () => setState(() => _age = opt.$1),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const ValueKey('board-multifacet-reset-btn'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: () {
                      setState(() {
                        _status = 'all';
                        _priority = 'all';
                        _assignee = null;
                        _hasSubtasks = 'all';
                        _age = 'any';
                      });
                    },
                    child: Text(s.t('초기화', 'Reset')),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: FilledButton(
                    key: const ValueKey('board-multifacet-apply-btn'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: () {
                      Navigator.of(context).pop(
                        _BoardMultiFilterSelection(
                          status: _status,
                          priority: _priority,
                          assignee: _assignee,
                          hasSubtasks: _hasSubtasks,
                          age: _age,
                        ),
                      );
                    },
                    child: Text(
                      s.t('적용 ($matchCount)', 'Apply ($matchCount)'),
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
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
