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

/// Four-tab HubBot operations surface:
/// 확인 필요 (Needs You) / 공유 규칙 (shared memory) / 루틴 (routines) /
/// 미션 (missions).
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
  late final TextEditingController _routineTitleCtrl;
  late final TextEditingController _routinePromptCtrl;
  final FocusNode _routineTitleFocus = FocusNode();

  /// Routine create-form state (mirrors the broker's routine contract).
  String _routineKind = 'interval';
  int _routineIntervalMinutes = 120;
  String _routineTimeOfDay = '09:00';
  final Set<int> _routineDays = <int>{1, 2, 3, 4, 5};
  String _routineNotifyPolicy = 'changes_only';
  bool _routineAllowOutreach = true;

  bool _loading = true;
  bool _scanning = false;
  bool _memoryBusy = false;
  bool _missionBusy = false;
  bool _routineBusy = false;
  bool _dreaming = false;
  int? _evolutionBusy;
  final Set<int> _missionRowBusy = <int>{};
  final Set<int> _routineRowBusy = <int>{};

  String? _feedback;
  bool _feedbackIsError = false;

  HubController get _controller => widget.controller;

  bool get _busy =>
      _scanning || _memoryBusy || _missionBusy || _routineBusy || _dreaming;

  @override
  void initState() {
    super.initState();
    _memoryTitleCtrl = TextEditingController();
    _memoryContentCtrl = TextEditingController();
    _missionGoalCtrl = TextEditingController();
    _routineTitleCtrl = TextEditingController();
    _routinePromptCtrl = TextEditingController();
    _loadAll();
  }

  @override
  void dispose() {
    _memoryTitleCtrl.dispose();
    _memoryContentCtrl.dispose();
    _missionGoalCtrl.dispose();
    _routineTitleCtrl.dispose();
    _routinePromptCtrl.dispose();
    _routineTitleFocus.dispose();
    super.dispose();
  }

  Future<void> _loadAll() async {
    try {
      await Future.wait<void>([
        _controller.fetchHubBotBriefing(),
        _controller.fetchHubBotMemories(),
        _controller.fetchHubBotMissions(),
        _controller.fetchHubBotRoutines(),
        _controller.loadHubBotEvolutions(),
      ]);
    } catch (_) {
      // Older hubs / transient failures degrade to whatever is cached.
    }
    if (!mounted) return;
    setState(() => _loading = false);
  }

  Future<void> _runDream() async {
    if (_dreaming) return;
    final s = AppStrings.of(context, _controller);
    setState(() {
      _dreaming = true;
      _feedback = null;
    });
    try {
      final result = await _controller.runHubBotDream();
      if (!mounted) return;
      setState(() {});
      _setFeedback(
        result == null
            ? s.t(
                '이 허브는 기억 통합을 지원하지 않습니다.',
                'This hub does not support memory consolidation.',
              )
            : s.t('기억 통합을 실행했습니다.', 'Memory consolidation finished.'),
      );
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _dreaming = false);
    }
  }

  Future<void> _decideEvolution(
    HubBotEvolution evolution,
    String decision,
  ) async {
    if (_evolutionBusy != null) return;
    final s = AppStrings.of(context, _controller);
    setState(() {
      _evolutionBusy = evolution.id;
      _feedback = null;
    });
    try {
      await _controller.decideHubBotEvolution(evolution.id, decision);
      if (!mounted) return;
      setState(() {});
      _setFeedback(
        switch (decision) {
          'accept' => s.t('제안을 승인했습니다.', 'Proposal accepted.'),
          'reject' => s.t('제안을 거절했습니다.', 'Proposal rejected.'),
          _ => s.t('제안을 정리했습니다.', 'Proposal pruned.'),
        },
      );
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _evolutionBusy = null);
    }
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

  Future<void> _seedDefaultGuidelines() async {
    final s = AppStrings.of(context, _controller);
    setState(() {
      _memoryBusy = true;
      _feedback = null;
    });
    try {
      final result = await _controller.seedHubBotDefaultGuidelines();
      if (!mounted) return;
      setState(() {});
      if (result == null) {
        _setFeedback(
          s.t(
            '이 허브는 기본 지침 불러오기를 지원하지 않습니다.',
            'This hub does not support importing default guidelines.',
          ),
          isError: true,
        );
      } else if (result.createdCount > 0) {
        _setFeedback(
          s.t(
            '공용 기본 지침 ${result.createdCount}건을 공유 규칙으로 추가했습니다.',
            'Imported ${result.createdCount} shared default guideline(s).',
          ),
        );
      } else {
        _setFeedback(
          s.t(
            '이미 모든 공용 기본 지침이 등록되어 있습니다.',
            'All shared default guidelines are already registered.',
          ),
        );
      }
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
              'routines' => _buildRoutinesTab(s, cs, isDark),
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
                  '확인 필요 · 공유 규칙 · 루틴 · 미션을 한 곳에서',
                  'Needs-you, shared rules, routines and missions in one place',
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

  /// Compact pill tab strip.
  ///
  /// A 4-segment [SegmentedButton] cannot fit `360x640 @ 1.3x` without clipping
  /// (and clipped segments are untappable), so the strip wraps instead: every
  /// label stays fully visible and reachable in KO and EN, and the row height
  /// simply grows into the sheet's scroll view when it must.
  Widget _buildTabs(AppStrings s) {
    final tabs = <(String, String, String)>[
      ('needs_you', s.t('확인 필요', 'Needs You'), 'hubbot-ops-tab-needs-you'),
      ('memories', s.t('공유 규칙', 'Shared Rules'), 'hubbot-ops-tab-memories'),
      ('routines', s.t('루틴', 'Routines'), 'hubbot-ops-tab-routines'),
      ('missions', s.t('미션', 'Missions'), 'hubbot-ops-tab-missions'),
    ];
    return Wrap(
      key: const ValueKey('hubbot-ops-tabs'),
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final (value, label, key) in tabs)
          ChoiceChip(
            key: ValueKey(key),
            label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
            selected: _tab == value,
            showCheckmark: false,
            materialTapTargetSize: MaterialTapTargetSize.padded,
            visualDensity: VisualDensity.compact,
            labelPadding: const EdgeInsets.symmetric(horizontal: 6),
            onSelected: (_) => setState(() => _tab = value),
          ),
      ],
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
            borderRadius: BorderRadius.circular(AppRadius.card),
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
                borderRadius: BorderRadius.circular(AppRadius.sm),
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
        _buildDreamCard(s, cs, isDark),
        const SizedBox(height: 10),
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
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const ValueKey('hubbot-seed-guidelines-btn'),
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(48, 48),
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: _busy ? null : _seedDefaultGuidelines,
          icon: _memoryBusy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.auto_awesome_outlined, size: 17),
          label: Text(
            s.t('기본 지침 불러오기', 'Import default guidelines'),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(height: 10),
        if (memories.isEmpty)
          Text(
            s.t(
              '아직 공유 규칙이 없습니다. 공용 기본 운영 지침은 자동으로 적용 중이며, '
              '위 버튼으로 편집 가능한 규칙으로 불러올 수 있습니다.',
              'No shared rules yet. Public default operating guidelines are '
              'already active automatically, and you can import them as editable '
              'rules with the button above.',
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
              // Concentric: outer = inner (AppRadius.md actions) + padding + border.
              borderRadius: BorderRadius.circular(
                AppRadius.concentric(AppRadius.md, padding: 12),
              ),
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
        if (_controller.hubBotEvolutions.isNotEmpty) ...[
          const SizedBox(height: 12),
          _buildEvolutionsSection(s, cs, isDark),
        ],
      ],
    );
  }

  Widget _buildDreamCard(AppStrings s, ColorScheme cs, bool isDark) {
    final dream = _controller.lastHubBotDream;
    final accent = isDark ? AppColors.violet : AppColors.violetLightText;
    final scanned = dream == null
        ? 0
        : dream.scannedMessages +
              dream.scannedTasks +
              dream.scannedApprovals +
              dream.scannedMemories;
    return Container(
      key: const ValueKey('hubbot-dream-card'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: isDark ? 0.12 : 0.07),
        // Concentric: outer = inner (AppRadius.md controls) + padding + border.
        borderRadius: BorderRadius.circular(
          AppRadius.concentric(AppRadius.md, padding: 12),
        ),
        border: Border.all(color: accent.withValues(alpha: 0.30)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 16, color: accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  s.t('기억 통합 (Dreaming)', 'Memory consolidation (Dreaming)'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            dream != null && dream.summary.trim().isNotEmpty
                ? dream.summary.trim()
                : s.t(
                    '최근 메시지·업무·승인·기억을 스캔해 중복과 모순을 정리합니다.',
                    'Scans messages, tasks, approvals and memories to tidy duplicates and contradictions.',
                  ),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.35,
              color: cs.onSurface.withValues(alpha: 0.75),
            ),
          ),
          if (dream != null) ...[
            const SizedBox(height: 4),
            Text(
              s.t(
                '스캔 $scanned · 중복 ${dream.duplicatesFound} · 모순 ${dream.contradictionsFound}',
                'scanned $scanned · duplicates ${dream.duplicatesFound} · contradictions ${dream.contradictionsFound}',
              ),
              key: const ValueKey('hubbot-dream-summary'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: cs.onSurface.withValues(alpha: 0.66),
              ),
            ),
          ],
          const SizedBox(height: 8),
          FilledButton.icon(
            key: const ValueKey('hubbot-dream-run-btn'),
            style: FilledButton.styleFrom(
              minimumSize: const Size(48, 48),
              tapTargetSize: MaterialTapTargetSize.padded,
            ),
            onPressed: _busy ? null : _runDream,
            icon: _dreaming
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.play_arrow_rounded, size: 18),
            label: Text(s.t('지금 기억 통합', 'Consolidate now')),
          ),
        ],
      ),
    );
  }

  Widget _buildEvolutionsSection(
    AppStrings s,
    ColorScheme cs,
    bool isDark,
  ) {
    final evolutions = _controller.hubBotEvolutions;
    return Column(
      key: const ValueKey('hubbot-evolutions-section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              Icons.psychology_alt_rounded,
              size: 15,
              color: isDark
                  ? AppColors.primaryText
                  : AppColors.chatUnreadLight,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                s.t('RRSI 자기개선 제안', 'RRSI self-improvement'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          s.t(
            '하네스 자기개선 로그입니다. 승인된 제안만 반영됩니다.',
            'Harness self-improvement log. Only accepted proposals apply.',
          ),
          style: TextStyle(
            fontSize: 11,
            color: cs.onSurface.withValues(alpha: 0.62),
          ),
        ),
        const SizedBox(height: 8),
        for (final evolution in evolutions)
          _buildEvolutionCard(s, cs, isDark, evolution),
      ],
    );
  }

  Widget _buildEvolutionCard(
    AppStrings s,
    ColorScheme cs,
    bool isDark,
    HubBotEvolution evolution,
  ) {
    final busy = _evolutionBusy == evolution.id;
    final statusColor = switch (evolution.normalizedStatus) {
      'accepted' => AppColors.emerald,
      'rejected' => AppColors.rose,
      'pruned' => AppColors.amber,
      _ => AppColors.violet,
    };
    final statusLabel = switch (evolution.normalizedStatus) {
      'accepted' => s.t('승인됨', 'Accepted'),
      'rejected' => s.t('거절됨', 'Rejected'),
      'pruned' => s.t('정리됨', 'Pruned'),
      _ => s.t('제안됨', 'Proposed'),
    };
    return Container(
      key: ValueKey('hubbot-evo-card-${evolution.id}'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: isDark ? AppColors.darkCard : cs.surfaceContainerLowest,
        // Concentric: outer = inner (AppRadius.md controls) + padding + border.
        borderRadius: BorderRadius.circular(
          AppRadius.concentric(AppRadius.md, padding: 12),
        ),
        border: Border.all(
          color: cs.onSurface.withValues(alpha: 0.08),
          width: 0.8,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _opsStatusPill(statusLabel, statusColor),
              if (evolution.component.trim().isNotEmpty)
                _opsStatusPill(
                  evolution.component.trim(),
                  AppColors.chatUnreadLight,
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            evolution.label,
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 12.5,
              height: 1.35,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (evolution.diffSummary.trim().isNotEmpty &&
              evolution.diffSummary.trim() != evolution.label) ...[
            const SizedBox(height: 3),
            Text(
              evolution.diffSummary.trim(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.35,
                color: cs.onSurface.withValues(alpha: 0.72),
              ),
            ),
          ],
          if (evolution.criticNote.trim().isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(
              '${s.t('비평', 'Critic')}: ${evolution.criticNote.trim()}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: cs.onSurface.withValues(alpha: 0.62),
              ),
            ),
          ],
          if (evolution.isProposed) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                FilledButton(
                  key: ValueKey('hubbot-evo-accept-${evolution.id}'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(48, 44),
                    tapTargetSize: MaterialTapTargetSize.padded,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                  ),
                  onPressed: busy
                      ? null
                      : () => _decideEvolution(evolution, 'accept'),
                  child: Text(s.t('승인', 'Accept')),
                ),
                OutlinedButton(
                  key: ValueKey('hubbot-evo-reject-${evolution.id}'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 44),
                    tapTargetSize: MaterialTapTargetSize.padded,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                  ),
                  onPressed: busy
                      ? null
                      : () => _decideEvolution(evolution, 'reject'),
                  child: Text(s.t('거절', 'Reject')),
                ),
                OutlinedButton(
                  key: ValueKey('hubbot-evo-prune-${evolution.id}'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 44),
                    tapTargetSize: MaterialTapTargetSize.padded,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                  ),
                  onPressed: busy
                      ? null
                      : () => _decideEvolution(evolution, 'prune'),
                  child: Text(s.t('정리', 'Prune')),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _opsStatusPill(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: color.withValues(alpha: 0.36)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 루틴 (scheduled routines)
  // ---------------------------------------------------------------------------

  String _routineIntervalLabel(AppStrings s) {
    final minutes = _routineIntervalMinutes;
    if (minutes % 60 == 0) {
      return s.t('${minutes ~/ 60}시간마다', 'Every ${minutes ~/ 60}h');
    }
    return s.t('$minutes분마다', 'Every ${minutes}m');
  }

  String _formatRoutineTime(int epochMs) {
    if (epochMs <= 0) return '';
    final local = DateTime.fromMillisecondsSinceEpoch(epochMs).toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '${local.month}/${local.day} $hh:$mm';
  }

  Map<String, dynamic> _routinePayload(String title, String prompt) {
    final days = _routineDays.toList()..sort();
    return <String, dynamic>{
      'title': title,
      'prompt': prompt,
      'schedule_kind': _routineKind,
      if (_routineKind == 'interval')
        'interval_minutes': _routineIntervalMinutes
      else
        'time_of_day': _routineTimeOfDay,
      if (_routineKind == 'weekly') 'days_of_week': days,
      'notify_policy': _routineNotifyPolicy,
      'allow_bot_outreach': _routineAllowOutreach,
    };
  }

  Future<void> _createRoutine() async {
    final s = AppStrings.of(context, _controller);
    final title = _routineTitleCtrl.text.trim();
    final prompt = _routinePromptCtrl.text.trim();
    if (title.isEmpty || prompt.isEmpty) {
      _setFeedback(
        s.t(
          '루틴 이름과 지시 내용을 모두 입력해 주세요.',
          'Enter both a routine name and its prompt.',
        ),
        isError: true,
      );
      return;
    }
    setState(() {
      _routineBusy = true;
      _feedback = null;
    });
    try {
      await _controller.createHubBotRoutine(_routinePayload(title, prompt));
      if (!mounted) return;
      _routineTitleCtrl.clear();
      _routinePromptCtrl.clear();
      setState(() {});
      _setFeedback(s.t('루틴을 만들었습니다.', 'Routine created.'));
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _routineBusy = false);
    }
  }

  Future<void> _toggleRoutine(HubBotRoutine routine, bool enabled) async {
    final s = AppStrings.of(context, _controller);
    setState(() {
      _routineRowBusy.add(routine.id);
      _feedback = null;
    });
    try {
      await _controller.updateHubBotRoutine(routine.id, {'enabled': enabled});
      if (!mounted) return;
      setState(() {});
      _setFeedback(
        enabled
            ? s.t('루틴을 다시 켰습니다.', 'Routine resumed.')
            : s.t('루틴을 일시정지했습니다.', 'Routine paused.'),
      );
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _routineRowBusy.remove(routine.id));
    }
  }

  Future<void> _runRoutineNow(HubBotRoutine routine) async {
    final s = AppStrings.of(context, _controller);
    setState(() {
      _routineRowBusy.add(routine.id);
      _feedback = null;
    });
    try {
      await _controller.runHubBotRoutineNow(routine.id);
      if (!mounted) return;
      setState(() {});
      _setFeedback(s.t('루틴을 지금 실행했습니다.', 'Routine ran now.'));
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _routineRowBusy.remove(routine.id));
    }
  }

  Future<void> _confirmDeleteRoutine(HubBotRoutine routine) async {
    final s = AppStrings.of(context, _controller);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: ValueKey('hubbot-routine-delete-dialog-${routine.id}'),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.dialog),
        ),
        title: Text(s.t('루틴을 삭제할까요?', 'Delete this routine?')),
        content: Text(
          s.t(
            '“${routine.label}” 루틴과 실행 기록이 함께 삭제됩니다.',
            '“${routine.label}” and its run history will be deleted.',
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('hubbot-routine-delete-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.t('취소', 'Cancel')),
          ),
          FilledButton(
            key: const ValueKey('hubbot-routine-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.t('삭제', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _routineRowBusy.add(routine.id);
      _feedback = null;
    });
    try {
      await _controller.deleteHubBotRoutine(routine.id);
      if (!mounted) return;
      setState(() {});
      _setFeedback(s.t('루틴을 삭제했습니다.', 'Routine deleted.'));
    } catch (e) {
      if (!mounted) return;
      _setFeedback(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _routineRowBusy.remove(routine.id));
    }
  }

  Future<void> _pickRoutineTime() async {
    final parts = _routineTimeOfDay.split(':');
    final initial = TimeOfDay(
      hour: int.tryParse(parts.first) ?? 9,
      minute: parts.length > 1 ? (int.tryParse(parts[1]) ?? 0) : 0,
    );
    final picked = await showTimePicker(
      context: context,
      initialTime: initial,
    );
    if (picked == null || !mounted) return;
    setState(() {
      _routineTimeOfDay =
          '${picked.hour.toString().padLeft(2, '0')}:'
          '${picked.minute.toString().padLeft(2, '0')}';
    });
  }

  void _stepRoutineInterval(int direction) {
    final current = _routineIntervalMinutes;
    // Sub-hour granularity stays available (30m), then whole-hour steps keep
    // the label readable (`3시간마다` rather than `150분마다`).
    final next = direction > 0
        ? (current < 60 ? 60 : current + 60)
        : (current <= 60 ? 30 : current - 60);
    final clamped = next.clamp(30, 1440);
    if (clamped == current) return;
    setState(() => _routineIntervalMinutes = clamped);
  }

  Widget _buildRoutinesTab(AppStrings s, ColorScheme cs, bool isDark) {
    final routines = _controller.hubBotRoutines;
    return Column(
      key: const ValueKey('hubbot-ops-pane-routines'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildRoutineCreateCard(s, cs, isDark),
        const SizedBox(height: 10),
        if (routines.isEmpty)
          _buildRoutineEmptyState(s, cs)
        else
          for (final routine in routines)
            _buildRoutineCard(s, cs, isDark, routine),
      ],
    );
  }

  Widget _buildRoutineCreateCard(
    AppStrings s,
    ColorScheme cs,
    bool isDark,
  ) {
    final isKo = !s.isEnglish;
    return Container(
      key: const ValueKey('hubbot-routine-create-card'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: isDark ? AppColors.darkCard : cs.surfaceContainerLowest,
        // Concentric: outer = inner (AppRadius.md controls) + padding + border.
        borderRadius: BorderRadius.circular(
          AppRadius.concentric(AppRadius.md, padding: 12),
        ),
        border: Border.all(
          color: cs.onSurface.withValues(alpha: 0.08),
          width: 0.8,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            s.t('새 루틴', 'New routine'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('hubbot-routine-title-field'),
            controller: _routineTitleCtrl,
            focusNode: _routineTitleFocus,
            enabled: !_busy,
            textInputAction: TextInputAction.next,
            scrollPadding: const EdgeInsets.only(bottom: 72),
            decoration: InputDecoration(
              labelText: s.t('루틴 이름', 'Routine name'),
              hintText: s.t('예: 해커톤 진행 점검', 'e.g. Hackathon progress check'),
              isDense: true,
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('hubbot-routine-prompt-field'),
            controller: _routinePromptCtrl,
            enabled: !_busy,
            minLines: 2,
            maxLines: 4,
            scrollPadding: const EdgeInsets.only(bottom: 72),
            decoration: InputDecoration(
              labelText: s.t('지시 내용', 'Prompt'),
              hintText: s.t(
                '진행 상황을 보고하고 다음 목표를 정리해 줘.',
                'Report progress and line up the next targets.',
              ),
              alignLabelWithHint: true,
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (value, label, key) in <(String, String, String)>[
                (
                  'interval',
                  s.t('매 N분/시간', 'Every N min/h'),
                  'hubbot-routine-kind-interval',
                ),
                ('daily', s.t('매일', 'Daily'), 'hubbot-routine-kind-daily'),
                ('weekly', s.t('매주', 'Weekly'), 'hubbot-routine-kind-weekly'),
              ])
                ChoiceChip(
                  key: ValueKey(key),
                  label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
                  selected: _routineKind == value,
                  showCheckmark: false,
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                  visualDensity: VisualDensity.compact,
                  labelPadding: const EdgeInsets.symmetric(horizontal: 6),
                  onSelected: (_) => setState(() => _routineKind = value),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (_routineKind == 'interval')
            _buildRoutineIntervalStepper(s, cs)
          else ...[
            Row(
              children: [
                OutlinedButton.icon(
                  key: const ValueKey('hubbot-routine-time-btn'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  onPressed: _busy ? null : _pickRoutineTime,
                  icon: const Icon(Icons.schedule_rounded, size: 17),
                  label: Text(
                    _routineTimeOfDay,
                    style: const TextStyle(
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            ),
            if (_routineKind == 'weekly') ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  for (var day = 0; day < 7; day++)
                    FilterChip(
                      key: ValueKey('hubbot-routine-day-$day'),
                      label: Text(
                        day == 0
                            ? (isKo ? '일' : 'Sun')
                            : day == 1
                            ? (isKo ? '월' : 'Mon')
                            : day == 2
                            ? (isKo ? '화' : 'Tue')
                            : day == 3
                            ? (isKo ? '수' : 'Wed')
                            : day == 4
                            ? (isKo ? '목' : 'Thu')
                            : day == 5
                            ? (isKo ? '금' : 'Fri')
                            : (isKo ? '토' : 'Sat'),
                      ),
                      selected: _routineDays.contains(day),
                      showCheckmark: false,
                      materialTapTargetSize: MaterialTapTargetSize.padded,
                      visualDensity: VisualDensity.compact,
                      labelPadding: const EdgeInsets.symmetric(horizontal: 4),
                      onSelected: _busy
                          ? null
                          : (selected) => setState(() {
                              if (selected) {
                                _routineDays.add(day);
                              } else {
                                _routineDays.remove(day);
                              }
                            }),
                    ),
                ],
              ),
            ],
          ],
          const SizedBox(height: 10),
          Text(
            s.t('알림 시점', 'Notify'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: cs.onSurface.withValues(alpha: 0.72),
            ),
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (value, label) in <(String, String)>[
                ('changes_only', s.t('변경 시만', 'Changes only')),
                ('always', s.t('항상', 'Always')),
                ('on_blocker', s.t('막힘 시만', 'On blocker')),
              ])
                ChoiceChip(
                  key: ValueKey('hubbot-routine-notify-$value'),
                  label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
                  selected: _routineNotifyPolicy == value,
                  showCheckmark: false,
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                  visualDensity: VisualDensity.compact,
                  labelPadding: const EdgeInsets.symmetric(horizontal: 6),
                  onSelected: (_) =>
                      setState(() => _routineNotifyPolicy = value),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Switch(
                key: const ValueKey('hubbot-routine-outreach-switch'),
                value: _routineAllowOutreach,
                materialTapTargetSize: MaterialTapTargetSize.padded,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _routineAllowOutreach = value),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  s.t('봇 자동 확인 허용', 'Allow bot outreach'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          FilledButton.icon(
            key: const ValueKey('hubbot-routine-create-btn'),
            style: FilledButton.styleFrom(
              minimumSize: const Size(48, 48),
              tapTargetSize: MaterialTapTargetSize.padded,
            ),
            onPressed: _busy ? null : _createRoutine,
            icon: _routineBusy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.add_rounded, size: 17),
            label: Text(s.t('+ 루틴 추가', '+ Add routine')),
          ),
        ],
      ),
    );
  }

  Widget _buildRoutineIntervalStepper(AppStrings s, ColorScheme cs) {
    return Row(
      children: [
        IconButton(
          key: const ValueKey('hubbot-routine-interval-minus'),
          tooltip: s.t('간격 줄이기', 'Shorter interval'),
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          onPressed: _busy
              ? null
              : () => _stepRoutineInterval(-1),
          icon: const Icon(Icons.remove_rounded, size: 18),
        ),
        Expanded(
          child: Text(
            _routineIntervalLabel(s),
            key: const ValueKey('hubbot-routine-interval-label'),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: cs.onSurface.withValues(alpha: 0.86),
            ),
          ),
        ),
        IconButton(
          key: const ValueKey('hubbot-routine-interval-plus'),
          tooltip: s.t('간격 늘리기', 'Longer interval'),
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          onPressed: _busy
              ? null
              : () => _stepRoutineInterval(1),
          icon: const Icon(Icons.add_rounded, size: 18),
        ),
      ],
    );
  }

  Widget _buildRoutineEmptyState(AppStrings s, ColorScheme cs) {
    return Column(
      key: const ValueKey('hubbot-routine-empty'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          s.t(
            '아직 루틴이 없습니다. 이름과 지시 내용을 적으면 허브봇이 정해진 시간마다 스스로 점검합니다.',
            'No routines yet. Name it, add a prompt, and HubBot checks in on schedule by itself.',
          ),
          style: TextStyle(
            fontSize: 12,
            height: 1.35,
            color: cs.onSurface.withValues(alpha: 0.66),
          ),
        ),
        const SizedBox(height: 6),
        TextButton.icon(
          key: const ValueKey('hubbot-routine-empty-cta'),
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            tapTargetSize: MaterialTapTargetSize.padded,
          ),
          onPressed: () => _routineTitleFocus.requestFocus(),
          icon: const Icon(Icons.edit_outlined, size: 16),
          label: Text(s.t('루틴 만들기', 'Create a routine')),
        ),
      ],
    );
  }

  Widget _buildRoutineCard(
    AppStrings s,
    ColorScheme cs,
    bool isDark,
    HubBotRoutine routine,
  ) {
    final isKo = !s.isEnglish;
    final rowBusy = _routineRowBusy.contains(routine.id);
    final statusColor = routine.isRunning
        ? AppColors.amber
        : !routine.enabled
        ? cs.onSurface.withValues(alpha: 0.55)
        : routine.hasError
        ? (isDark ? AppColors.rose : AppColors.roseLightText)
        : AppColors.emerald;
    final next = _formatRoutineTime(routine.nextRunAt);
    final nextLabel = routine.enabled
        ? (next.isEmpty
              ? s.t('다음 실행 대기', 'Waiting for schedule')
              : s.t('다음 실행 $next', 'Next run $next'))
        : s.t('일시정지됨', 'Paused');
    return Container(
      key: ValueKey('hubbot-routine-card-${routine.id}'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: isDark ? AppColors.darkCard : cs.surfaceContainerLowest,
        // Concentric: outer = inner (AppRadius.md actions) + padding + border.
        borderRadius: BorderRadius.circular(
          AppRadius.concentric(AppRadius.md, padding: 12),
        ),
        border: Border.all(
          color: cs.onSurface.withValues(alpha: 0.08),
          width: 0.8,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  routine.label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _opsStatusPill(routine.statusLabel(isKo), statusColor),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${routine.scheduleLabel(isKo)} · $nextLabel',
            key: ValueKey('hubbot-routine-schedule-${routine.id}'),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.3,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: cs.onSurface.withValues(alpha: 0.72),
            ),
          ),
          if (routine.lastSummary.trim().isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(
              routine.lastSummary.trim(),
              key: ValueKey('hubbot-routine-summary-${routine.id}'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.35,
                color: cs.onSurface.withValues(alpha: 0.72),
              ),
            ),
          ],
          const SizedBox(height: 2),
          Row(
            children: [
              Switch(
                key: ValueKey('hubbot-routine-toggle-${routine.id}'),
                value: routine.enabled,
                materialTapTargetSize: MaterialTapTargetSize.padded,
                onChanged: _busy || rowBusy
                    ? null
                    : (value) => _toggleRoutine(routine, value),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  routine.enabled
                      ? s.t('켜짐', 'On')
                      : s.t('꺼짐', 'Off'),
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
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              FilledButton.icon(
                key: ValueKey('hubbot-routine-run-${routine.id}'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  tapTargetSize: MaterialTapTargetSize.padded,
                ),
                onPressed: _busy || rowBusy
                    ? null
                    : () => _runRoutineNow(routine),
                icon: rowBusy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.play_arrow_rounded, size: 18),
                label: Text(s.t('지금 실행', 'Run now')),
              ),
              IconButton(
                key: ValueKey('hubbot-routine-delete-${routine.id}'),
                tooltip: s.t('루틴 삭제', 'Delete routine'),
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                onPressed: _busy || rowBusy
                    ? null
                    : () => _confirmDeleteRoutine(routine),
                icon: const Icon(Icons.delete_outline_rounded, size: 19),
              ),
            ],
          ),
        ],
      ),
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
        // Concentric: outer = inner (AppRadius.md actions) + padding + border.
        borderRadius: BorderRadius.circular(
          AppRadius.concentric(AppRadius.md, padding: 12),
        ),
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
                  borderRadius: BorderRadius.circular(AppRadius.pill),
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
                    borderRadius: BorderRadius.circular(AppRadius.pill),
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
