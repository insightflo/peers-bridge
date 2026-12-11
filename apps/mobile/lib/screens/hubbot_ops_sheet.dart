import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
import '../models/hub_models.dart';
import '../state/hub_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/app_sheet.dart';

/// Opens the HubBot ops hub (briefing / shared rules / missions) as a modal
/// bottom sheet.
Future<void> showHubBotOpsSheet(
  BuildContext context,
  HubController controller,
) async {
  await showAppModalBottomSheet<void>(
    context: context,
    builder: (_) => HubBotOpsSheet(controller: controller),
  );
}

/// Three-tab HubBot operations surface:
/// 확인 필요 (Needs You) / 공유 규칙 (shared memory) / 미션 (missions).
///
/// Renders cleanly at `360x640` with `1.3x` text scaling, uses `>= 48dp` touch
/// targets, and always disposes its text controllers in [dispose].
class HubBotOpsSheet extends StatefulWidget {
  const HubBotOpsSheet({super.key, required this.controller});

  final HubController controller;

  @override
  State<HubBotOpsSheet> createState() => _HubBotOpsSheetState();
}

class _HubBotOpsSheetState extends State<HubBotOpsSheet> {
  String _tab = 'needs_you';

  late final TextEditingController _memoryTitleCtrl;
  late final TextEditingController _memoryContentCtrl;
  late final TextEditingController _missionGoalCtrl;

  bool _loading = true;
  bool _scanning = false;
  bool _memoryBusy = false;
  bool _missionBusy = false;
  final Set<int> _missionRowBusy = <int>{};

  String? _feedback;
  bool _feedbackIsError = false;

  HubController get _controller => widget.controller;

  bool get _busy => _scanning || _memoryBusy || _missionBusy;

  @override
  void initState() {
    super.initState();
    _memoryTitleCtrl = TextEditingController();
    _memoryContentCtrl = TextEditingController();
    _missionGoalCtrl = TextEditingController();
    _loadAll();
  }

  @override
  void dispose() {
    _memoryTitleCtrl.dispose();
    _memoryContentCtrl.dispose();
    _missionGoalCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadAll() async {
    try {
      await Future.wait<void>([
        _controller.fetchHubBotBriefing(),
        _controller.fetchHubBotMemories(),
        _controller.fetchHubBotMissions(),
      ]);
    } catch (_) {
      // Older hubs / transient failures degrade to whatever is cached.
    }
    if (!mounted) return;
    setState(() => _loading = false);
  }

  void _setFeedback(String message, {bool isError = false}) {
    if (!mounted) return;
    setState(() {
      _feedback = message;
      _feedbackIsError = isError;
    });
  }

  Future<void> _runScan() async {
    if (_scanning) return;
    setState(() {
      _scanning = true;
      _feedback = null;
    });
    try {
      await _controller.triggerHubBotWatchdogScan();
      if (!mounted) return;
      setState(() {});
      _setFeedback(
        AppStrings.of(context, _controller).t('지금 점검을 실행했습니다.',
            'Scan started.'),
      );
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _addMemory() async {
    final s = AppStrings.of(context, _controller);
    final title = _memoryTitleCtrl.text.trim();
    final content = _memoryContentCtrl.text.trim();
    if (title.isEmpty && content.isEmpty) {
      _setFeedback(
        s.t('제목이나 규칙 내용을 입력해 주세요.', 'Enter a title or rule.'),
        isError: true,
      );
      return;
    }
    setState(() {
      _memoryBusy = true;
      _feedback = null;
    });
    try {
      await _controller.createHubBotMemory(
        title: title.isEmpty ? content : title,
        content: content.isEmpty ? title : content,
      );
      if (!mounted) return;
      _memoryTitleCtrl.clear();
      _memoryContentCtrl.clear();
      setState(() {});
      _setFeedback(s.t('공유 규칙을 추가했습니다.', 'Shared rule added.'));
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _memoryBusy = false);
    }
  }

  Future<void> _toggleMemory(HubBotMemory memory, bool active) async {
    setState(() {
      _memoryBusy = true;
      _feedback = null;
    });
    try {
      await _controller.updateHubBotMemory(memory.id, active: active);
      if (!mounted) return;
      setState(() {});
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _memoryBusy = false);
    }
  }

  Future<void> _deleteMemory(HubBotMemory memory) async {
    setState(() {
      _memoryBusy = true;
      _feedback = null;
    });
    try {
      await _controller.deleteHubBotMemory(memory.id);
      if (!mounted) return;
      setState(() {});
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _memoryBusy = false);
    }
  }

  Future<void> _createMission() async {
    final s = AppStrings.of(context, _controller);
    final goal = _missionGoalCtrl.text.trim();
    if (goal.isEmpty) {
      _setFeedback(
        s.t('미션 목표를 입력해 주세요.', 'Enter a mission goal.'),
        isError: true,
      );
      return;
    }
    setState(() {
      _missionBusy = true;
      _feedback = null;
    });
    try {
      await _controller.createHubBotMission(goal);
      if (!mounted) return;
      _missionGoalCtrl.clear();
      setState(() {});
      _setFeedback(s.t('미션 계획을 만들었습니다.', 'Mission planned.'));
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _missionBusy = false);
    }
  }

  Future<void> _missionAction(
    HubBotMission mission, {
    required bool launch,
  }) async {
    final s = AppStrings.of(context, _controller);
    setState(() {
      _missionRowBusy.add(mission.id);
      _feedback = null;
    });
    try {
      if (launch) {
        await _controller.launchHubBotMission(mission.id);
      } else {
        await _controller.cancelHubBotMission(mission.id);
      }
      if (!mounted) return;
      setState(() {});
      _setFeedback(
        launch
            ? s.t('미션을 실행했습니다.', 'Mission launched.')
            : s.t('미션을 취소했습니다.', 'Mission cancelled.'),
      );
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _missionRowBusy.remove(mission.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final s = AppStrings.of(context, _controller);
    final cs = Theme.of(context).colorScheme;

    return AppSheetSafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.92,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final isCompact = constraints.maxHeight < 360;
            final body = switch (_tab) {
              'memories' => _buildMemoriesTab(s, cs, isDark),
              'missions' => _buildMissionsTab(s, cs, isDark),
              _ => _buildNeedsYouTab(s, cs, isDark),
            };
            final feedback = <Widget>[
              if (_feedback != null && _feedback!.trim().isNotEmpty) ...[
                const SizedBox(height: 6),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _feedback!,
                    key: const ValueKey('hubbot-ops-feedback'),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: _feedbackIsError
                          ? (isDark ? AppColors.rose : AppColors.roseLightText)
                          : (isDark
                                ? AppColors.primaryText
                                : AppColors.emeraldLightText),
                    ),
                  ),
                ),
              ],
            ];

            // Compact / landscape / split-screen: the whole sheet scrolls so
            // TextFields never collapse to 0px above the soft keyboard.
            if (isCompact) {
              return SingleChildScrollView(
                key: const ValueKey('hubbot-ops-scroll'),
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
                child: Column(
                  key: const ValueKey('hubbot-ops-sheet'),
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildHeader(s, cs),
                    const SizedBox(height: 6),
                    _buildTabs(s),
                    const SizedBox(height: 8),
                    body,
                    ...feedback,
                  ],
                ),
              );
            }

            return Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
              child: Column(
                key: const ValueKey('hubbot-ops-sheet'),
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHeader(s, cs),
                  const SizedBox(height: 6),
                  _buildTabs(s),
                  const SizedBox(height: 8),
                  Flexible(
                    child: SingleChildScrollView(
                      key: const ValueKey('hubbot-ops-scroll'),
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: const EdgeInsets.only(bottom: 8),
                      child: body,
                    ),
                  ),
                  ...feedback,
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildHeader(AppStrings s, ColorScheme cs) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.t('허브봇 운영 허브', 'HubBot Ops'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.2,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                s.t(
                  '확인 필요 · 공유 규칙 · 미션을 한 곳에서',
                  'Needs-you, shared rules and missions in one place',
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.onSurface.withValues(alpha: 0.66),
                ),
              ),
            ],
          ),
        ),
        IconButton(
          key: const ValueKey('hubbot-ops-close-btn'),
          tooltip: s.t('닫기', 'Close'),
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          onPressed: () => Navigator.of(context).maybePop(),
          icon: const Icon(Icons.close_rounded, size: 20),
        ),
      ],
    );
  }

  Widget _buildTabs(AppStrings s) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SegmentedButton<String>(
        showSelectedIcon: false,
        style: ButtonStyle(
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.padded,
          minimumSize: WidgetStateProperty.all(const Size(48, 48)),
        ),
        segments: [
          ButtonSegment<String>(
            value: 'needs_you',
            label: Text(s.t('확인 필요', 'Needs You')),
          ),
          ButtonSegment<String>(
            value: 'memories',
            label: Text(s.t('공유 규칙', 'Shared Rules')),
          ),
          ButtonSegment<String>(
            value: 'missions',
            label: Text(s.t('미션', 'Missions')),
          ),
        ],
        selected: {_tab},
        onSelectionChanged: (selection) =>
            setState(() => _tab = selection.first),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 확인 필요 (Needs You)
  // ---------------------------------------------------------------------------

  Widget _buildNeedsYouTab(AppStrings s, ColorScheme cs, bool isDark) {
    final briefing = _controller.hubBotBriefing;
    final hubbot = _controller.hubbot;
    final needsYou = followingNeedsYouCount(briefing, hubbot);
    final accent = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    return Column(
      key: const ValueKey('hubbot-ops-pane-needs-you'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: accent.withValues(alpha: isDark ? 0.14 : 0.09),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                needsYou > 0
                    ? Icons.notifications_active_rounded
                    : Icons.check_circle_outline_rounded,
                size: 20,
                color: accent,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t('지금 확인 필요 $needsYou건', '$needsYou need you now'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      briefing.summary.trim().isNotEmpty
                          ? briefing.summary.trim()
                          : s.t(
                              '누르면 승인·멈춤 작업을 즉시 점검합니다.',
                              'Tap to scan approvals and stalled tasks.',
                            ),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.35,
                        color: cs.onSurface.withValues(alpha: 0.72),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              key: const ValueKey('hubbot-ops-scan-btn'),
              style: FilledButton.styleFrom(
                minimumSize: const Size(48, 48),
                tapTargetSize: MaterialTapTargetSize.padded,
              ),
              onPressed: _busy ? null : _runScan,
              icon: _scanning
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.radar_rounded, size: 17),
              label: Text(s.t('지금 점검', 'Scan now')),
            ),
            OutlinedButton.icon(
              key: const ValueKey('hubbot-ops-needs-you-missions-btn'),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(48, 48),
                tapTargetSize: MaterialTapTargetSize.padded,
              ),
              onPressed: () => setState(() => _tab = 'missions'),
              icon: const Icon(Icons.flag_outlined, size: 17),
              label: Text(s.t('규칙·미션', 'Rules & missions')),
            ),
          ],
        ),
        const SizedBox(height: 4),
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          )
        else ...[
          _buildBriefingGroup(
            s,
            cs,
            label: s.t('대기 중인 승인', 'Pending approvals'),
            items: briefing.pendingApprovals,
            icon: Icons.verified_user_outlined,
          ),
          _buildBriefingGroup(
            s,
            cs,
            label: s.t('멈춘 작업', 'Stalled tasks'),
            items: briefing.stalledTasks,
            icon: Icons.timer_off_outlined,
          ),
          _buildBriefingGroup(
            s,
            cs,
            label: s.t('상태 저하 봇', 'Degraded bots'),
            items: briefing.degradedBots,
            icon: Icons.warning_amber_rounded,
          ),
          _buildBriefingGroup(
            s,
            cs,
            label: s.t('대기 중 봇', 'Idle bots'),
            items: briefing.idleBots,
            icon: Icons.bedtime_outlined,
          ),
          if (briefing.isEmpty && needsYou == 0)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                s.t(
                  '지금 당장 확인할 항목이 없습니다.',
                  'Nothing needs you right now.',
                ),
                style: TextStyle(
                  fontSize: 12,
                  color: cs.onSurface.withValues(alpha: 0.66),
                ),
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildBriefingGroup(
    AppStrings s,
    ColorScheme cs, {
    required String label,
    required List<String> items,
    required IconData icon,
  }) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: cs.onSurface.withValues(alpha: 0.7)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '$label · ${items.length}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          for (final item in items.take(4))
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 4),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: cs.onSurface.withValues(alpha: 0.04),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(
                item,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, height: 1.3),
              ),
            ),
        ],
      ),
    );
  }

  /// Needs-you count preferring the live briefing, then `snapshot.hubbot`.
  static int followingNeedsYouCount(
    HubBotBriefing briefing,
    HubBotInfo? hubbot,
  ) {
    if (!briefing.isEmpty || briefing.needsYouCount > 0) {
      return briefing.needsYouCount;
    }
    return hubbot?.needsYouCount ?? 0;
  }

  // ---------------------------------------------------------------------------
  // 공유 규칙 (shared memory)
  // ---------------------------------------------------------------------------

  Widget _buildMemoriesTab(AppStrings s, ColorScheme cs, bool isDark) {
    final memories = _controller.hubBotMemories;
    return Column(
      key: const ValueKey('hubbot-ops-pane-memories'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          key: const ValueKey('hubbot-ops-memory-title'),
          controller: _memoryTitleCtrl,
          enabled: !_busy,
          textInputAction: TextInputAction.next,
          scrollPadding: const EdgeInsets.only(bottom: 72),
          decoration: InputDecoration(
            labelText: s.t('규칙 제목', 'Rule title'),
            hintText: s.t('예: 승인 기준', 'e.g. Approval policy'),
            isDense: true,
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('hubbot-ops-memory-content'),
          controller: _memoryContentCtrl,
          enabled: !_busy,
          minLines: 2,
          maxLines: 4,
          scrollPadding: const EdgeInsets.only(bottom: 72),
          decoration: InputDecoration(
            labelText: s.t('규칙 내용', 'Rule content'),
            hintText: s.t(
              '10만원 이상 결제는 사람이 승인한다.',
              'Payments over 100k KRW need human approval.',
            ),
            alignLabelWithHint: true,
            isDense: true,
          ),
        ),
        const SizedBox(height: 8),
        FilledButton.icon(
          key: const ValueKey('hubbot-ops-memory-add-btn'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: _busy ? null : _addMemory,
          icon: _memoryBusy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.add_rounded, size: 17),
          label: Text(s.t('규칙 추가', 'Add rule')),
        ),
        const SizedBox(height: 10),
        if (memories.isEmpty)
          Text(
            s.t(
              '아직 공유 규칙이 없습니다. 허브봇이 기억할 결정을 추가해 보세요.',
              'No shared rules yet. Add a decision HubBot should remember.',
            ),
            style: TextStyle(
              fontSize: 12,
              height: 1.35,
              color: cs.onSurface.withValues(alpha: 0.66),
            ),
          ),
        for (final memory in memories)
          Container(
            key: ValueKey('hubbot-ops-memory-${memory.id}'),
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.fromLTRB(12, 10, 4, 6),
            decoration: BoxDecoration(
              color: isDark
                  ? AppColors.darkCard
                  : cs.surfaceContainerLowest,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: cs.onSurface.withValues(alpha: 0.08),
                width: 0.8,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Text(
                    memory.label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                if (memory.content.trim().isNotEmpty &&
                    memory.content.trim() != memory.label) ...[
                  const SizedBox(height: 2),
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Text(
                      memory.content.trim(),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.35,
                        color: cs.onSurface.withValues(alpha: 0.72),
                      ),
                    ),
                  ),
                ],
                Row(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          Switch(
                            key: ValueKey('hubbot-ops-memory-toggle-${memory.id}'),
                            value: memory.active,
                            materialTapTargetSize:
                                MaterialTapTargetSize.padded,
                            onChanged: _busy
                                ? null
                                : (value) => _toggleMemory(memory, value),
                          ),
                          Flexible(
                            child: Text(
                              memory.active
                                  ? s.t('사용 중', 'Active')
                                  : s.t('중지됨', 'Paused'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      key: ValueKey('hubbot-ops-memory-delete-${memory.id}'),
                      tooltip: s.t('규칙 삭제', 'Delete rule'),
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 48,
                      ),
                      onPressed: _busy ? null : () => _deleteMemory(memory),
                      icon: const Icon(Icons.delete_outline_rounded, size: 19),
                    ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 미션 (missions)
  // ---------------------------------------------------------------------------

  Widget _buildMissionsTab(AppStrings s, ColorScheme cs, bool isDark) {
    final missions = _controller.hubBotMissions;
    return Column(
      key: const ValueKey('hubbot-ops-pane-missions'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          key: const ValueKey('hubbot-ops-mission-goal'),
          controller: _missionGoalCtrl,
          enabled: !_busy,
          textInputAction: TextInputAction.done,
          scrollPadding: const EdgeInsets.only(bottom: 72),
          decoration: InputDecoration(
            labelText: s.t('미션 목표', 'Mission goal'),
            hintText: s.t(
              '예: 이번 주 알림 정리',
              'e.g. Tidy alerts this week',
            ),
            isDense: true,
          ),
        ),
        const SizedBox(height: 8),
        FilledButton.icon(
          key: const ValueKey('hubbot-ops-mission-create-btn'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(48, 48),
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: _busy ? null : _createMission,
          icon: _missionBusy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.auto_awesome_rounded, size: 17),
          label: Text(s.t('미션 계획', 'Plan mission')),
        ),
        const SizedBox(height: 10),
        if (missions.isEmpty)
          Text(
            s.t(
              '아직 미션이 없습니다. 목표를 적으면 허브봇이 단계를 계획합니다.',
              'No missions yet. Describe a goal and HubBot will plan steps.',
            ),
            style: TextStyle(
              fontSize: 12,
              height: 1.35,
              color: cs.onSurface.withValues(alpha: 0.66),
            ),
          ),
        for (final mission in missions)
          _buildMissionCard(s, cs, isDark, mission),
      ],
    );
  }

  Widget _buildMissionCard(
    AppStrings s,
    ColorScheme cs,
    bool isDark,
    HubBotMission mission,
  ) {
    final accent = isDark ? AppColors.teal : AppColors.chatUnreadLight;
    final rowBusy = _missionRowBusy.contains(mission.id);
    return Container(
      key: ValueKey('hubbot-ops-mission-${mission.id}'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: isDark ? AppColors.darkCard : cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: cs.onSurface.withValues(alpha: 0.08),
          width: 0.8,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  mission.label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 7,
                  vertical: 2,
                ),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  mission.statusLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: accent,
                  ),
                ),
              ),
            ],
          ),
          if (mission.summary.trim().isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(
              mission.summary.trim(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.35,
                color: cs.onSurface.withValues(alpha: 0.72),
              ),
            ),
          ],
          if (mission.steps.isNotEmpty) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      key: ValueKey('hubbot-ops-mission-progress-${mission.id}'),
                      value: mission.progress.clamp(0.0, 1.0),
                      minHeight: 5,
                      backgroundColor: cs.onSurface.withValues(alpha: 0.10),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '${mission.completedSteps}/${mission.steps.length}',
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            for (final step in mission.steps.take(4))
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      step.isDone
                          ? Icons.check_circle_rounded
                          : (step.isActive
                                ? Icons.play_circle_outline_rounded
                                : Icons.radio_button_unchecked_rounded),
                      size: 14,
                      color: step.isDone
                          ? AppColors.emerald
                          : cs.onSurface.withValues(alpha: 0.55),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        step.label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.3,
                          fontWeight: step.isActive
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: cs.onSurface.withValues(alpha: 0.78),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              if (mission.canLaunch)
                FilledButton.icon(
                  key: ValueKey('hubbot-ops-mission-launch-${mission.id}'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  onPressed: _busy || rowBusy
                      ? null
                      : () => _missionAction(mission, launch: true),
                  icon: const Icon(Icons.play_arrow_rounded, size: 18),
                  label: Text(s.t('실행', 'Launch')),
                ),
              if (mission.canCancel)
                OutlinedButton.icon(
                  key: ValueKey('hubbot-ops-mission-cancel-${mission.id}'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  onPressed: _busy || rowBusy
                      ? null
                      : () => _missionAction(mission, launch: false),
                  icon: const Icon(Icons.stop_circle_outlined, size: 17),
                  label: Text(s.t('취소', 'Cancel')),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
