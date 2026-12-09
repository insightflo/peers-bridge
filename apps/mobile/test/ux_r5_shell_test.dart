import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/board_tab.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

double _linearChannel(double channel) {
  return channel <= 0.03928
      ? channel / 12.92
      : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();
}

double _relativeLuminance(Color c) {
  final r = _linearChannel(c.r);
  final g = _linearChannel(c.g);
  final b = _linearChannel(c.b);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

double _contrastRatio(Color fg, Color bg) {
  final blendedFg = fg.a < 1.0 ? Color.alphaBlend(fg, bg) : fg;
  final l1 = _relativeLuminance(blendedFg);
  final l2 = _relativeLuminance(bg);
  final lighter = math.max(l1, l2);
  final darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

class _R5ShellHarness {
  _R5ShellHarness({
    bool includeApprovals = true,
    bool includeUnread = true,
  }) {
    final now = DateTime.now().toUtc();
    final todayIso = now.subtract(const Duration(minutes: 25)).toIso8601String();
    final yesterdayIso = now.subtract(const Duration(days: 1, hours: 1)).toIso8601String();
    final thisWeekIso = now.subtract(const Duration(days: 4)).toIso8601String();
    final olderIso = now.subtract(const Duration(days: 20)).toIso8601String();

    peers = <Map<String, dynamic>>[
      {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
      {
        'id': 'host-mac',
        'alias': 'MacStudio-Host',
        'kind': 'openbot-host',
        'status': 'online',
      },
      {
        'id': 'bot1',
        'alias': 'AlphaBot',
        'role': 'openbot',
        'kind': 'openbot',
        'host_id': 'host-mac',
        'host_alias': 'MacStudio-Host',
        'status': 'online',
        'activity': 'working',
        'undelivered_count': 2,
        'last_seen': todayIso,
        'client_adapter': 'peers',
        'client_version': '0.7.4',
        'summary': 'Backend reliability & release automation bot',
      },
      {
        'id': 'bot2',
        'alias': 'BetaBot',
        'role': 'openbot',
        'kind': 'openbot',
        'host_id': 'host-mac',
        'host_alias': 'MacStudio-Host',
        'status': 'offline',
        'activity': 'idle',
        'undelivered_count': 0,
        'last_seen': yesterdayIso,
        'summary': 'QA verification bot',
      },
    ];

    tasks = <Map<String, dynamic>>[
      {
        'id': 501,
        'title': 'Ship R5 timeline view',
        'description': '- [x] Bucket helper\n- [ ] Relative age chip',
        'status': 'in_progress',
        'priority': 'high',
        'assignees': ['bot1'],
        'responded': ['bot1'],
        'room_id': 'direct:bot1',
        'latest_update': 'Implementing timeline headers',
        'created_at': todayIso,
        'updated_at': todayIso,
        'updates': <Map<String, dynamic>>[],
      },
      {
        'id': 502,
        'title': 'Verify yesterday metrics',
        'description': 'Check nightly build reports',
        'status': 'review',
        'priority': 'normal',
        'assignees': ['bot1', 'bot2'],
        'responded': ['bot2'],
        'room_id': 'room-ops',
        'latest_update': 'Ready for review',
        'created_at': yesterdayIso,
        'updated_at': yesterdayIso,
        'updates': <Map<String, dynamic>>[],
      },
      {
        'id': 503,
        'title': 'Prepare weekly sprint agenda',
        'description': 'Draft agenda items for weekly sync',
        'status': 'queued',
        'priority': 'normal',
        'assignees': ['bot2'],
        'responded': <String>[],
        'room_id': 'room-ops',
        'latest_update': '',
        'created_at': thisWeekIso,
        'updated_at': thisWeekIso,
        'updates': <Map<String, dynamic>>[],
      },
      {
        'id': 504,
        'title': 'Archive Q3 onboarding notes',
        'description': 'Historical cleanup task',
        'status': 'done',
        'priority': 'low',
        'assignees': ['bot1'],
        'responded': ['bot1'],
        'room_id': '',
        'latest_update': 'Archived',
        'created_at': olderIso,
        'updated_at': olderIso,
        'updates': <Map<String, dynamic>>[],
      },
    ];

    approvals = includeApprovals
        ? <Map<String, dynamic>>[
            {
              'id': 701,
              'requester_id': 'bot2',
              'requester_alias': 'BetaBot',
              'target_human_id': 'me1',
              'source_room_id': 'direct:bot2',
              'source_message_id': 910,
              'title': 'Approve production DB migration',
              'summary': 'Adds composite index for faster queries',
              'status': 'pending',
              'created_at': todayIso,
            },
          ]
        : <Map<String, dynamic>>[];

    recentMessages = <Map<String, dynamic>>[
      {
        'id': 901,
        'from_id': 'bot1',
        'from_alias': 'AlphaBot',
        'to_id': 'me1',
        'room_id': 'direct:bot1',
        'text': 'Unread status report from AlphaBot',
        'sent_at': todayIso,
        'delivered': !includeUnread,
      },
      {
        'id': 902,
        'from_id': 'bot1',
        'from_alias': 'AlphaBot',
        'to_id': 'me1',
        'room_id': 'room-ops',
        'text': 'Ops channel alert ready',
        'sent_at': todayIso,
        'delivered': !includeUnread,
      },
      {
        'id': 910,
        'from_id': 'bot2',
        'from_alias': 'BetaBot',
        'to_id': 'me1',
        'room_id': 'direct:bot2',
        'text': 'Waiting for approval on migration',
        'sent_at': todayIso,
        'delivered': !includeUnread,
      },
    ];
  }

  late List<Map<String, dynamic>> peers;
  late List<Map<String, dynamic>> tasks;
  late List<Map<String, dynamic>> approvals;
  late List<Map<String, dynamic>> recentMessages;
  final List<Map<String, dynamic>> createdTaskBodies = [];

  Map<String, int> _counts() {
    final counts = <String, int>{
      'queued': 0,
      'in_progress': 0,
      'review': 0,
      'done': 0,
    };
    for (final t in tasks) {
      final st = normalizeTaskStatus((t['status'] ?? 'queued').toString());
      counts[st] = (counts[st] ?? 0) + 1;
    }
    return counts;
  }

  Future<HubController> createController({
    AppLanguage language = AppLanguage.en,
    Map<String, Object> initialPrefs = const {},
  }) async {
    SharedPreferences.setMockInitialValues(initialPrefs);
    final mock = MockClient((req) async {
      final path = req.url.path;
      if (req.method == 'GET' && path.endsWith('/api/snapshot')) {
        return http.Response(
          jsonEncode({
            'peers': peers,
            'rooms': [
              {
                'id': 'room-ops',
                'name': 'Ops War Room',
                'members': ['bot1', 'bot2'],
              },
            ],
            'recent_messages': recentMessages,
            'tasks': tasks,
            'task_counts': _counts(),
            'approvals': approvals,
            'pending_approvals_count': approvals.length,
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'GET' && path.endsWith('/api/messages')) {
        final roomId = req.url.queryParameters['room_id'] ?? '';
        final msgs = recentMessages
            .where((m) => m['room_id'] == roomId)
            .toList();
        return http.Response(
          jsonEncode({'messages': msgs, 'has_more': false}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'POST' && path.endsWith('/api/tasks')) {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        createdTaskBodies.add(body);
        final nextId = 600 + createdTaskBodies.length;
        final created = {
          'id': nextId,
          'title': body['title'] ?? '',
          'description': body['description'] ?? '',
          'status': body['status'] ?? 'queued',
          'priority': body['priority'] ?? 'normal',
          'assignees': body['assignees'] ?? <String>[],
          'responded': <String>[],
          'created_at': DateTime.now().toUtc().toIso8601String(),
          'updated_at': DateTime.now().toUtc().toIso8601String(),
          'updates': <Map<String, dynamic>>[],
        };
        tasks.add(created);
        return http.Response(
          jsonEncode({'ok': true, 'task': created}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response(
        '{}',
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final controller = HubController(
      enableNotifications: false,
      defaultLanguage: language,
      clientFactory: (profile) => HubApiClient(
        baseUrl: profile.url,
        token: profile.token,
        httpClient: mock,
      ),
    );
    await controller.init();
    await controller.addAndActivateHub(
      name: 'R5 Hub',
      url: 'https://r5.example.test',
      token: 'tok',
    );
    await controller.refresh();
    return controller;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Issue #50 — BoardTab Timeline View & Task Templates Picker', () {
    test('classifyTaskTimelineBucket and formatTaskRelativeAge cover all buckets', () {
      final now = DateTime(2026, 12, 9, 14, 0);
      expect(classifyTaskTimelineBucket(DateTime(2026, 12, 9, 10, 0), now: now), 'today');
      expect(classifyTaskTimelineBucket(DateTime(2026, 12, 8, 22, 0), now: now), 'yesterday');
      expect(classifyTaskTimelineBucket(DateTime(2026, 12, 5, 12, 0), now: now), 'this_week');
      expect(classifyTaskTimelineBucket(DateTime(2026, 11, 20, 12, 0), now: now), 'older');
      expect(classifyTaskTimelineBucket(null, now: now), 'older');

      expect(formatTaskRelativeAge(null, now: now, isEnglish: true), 'No date');
      expect(formatTaskRelativeAge(now.subtract(const Duration(seconds: 20)), now: now, isEnglish: true), 'Just now');
      expect(formatTaskRelativeAge(now.subtract(const Duration(minutes: 15)), now: now, isEnglish: true), '15m ago');
      expect(formatTaskRelativeAge(now.subtract(const Duration(hours: 3)), now: now, isEnglish: true), '3h ago');
      expect(formatTaskRelativeAge(now.subtract(const Duration(days: 2)), now: now, isEnglish: true), '2d ago');
      expect(formatTaskRelativeAge(now.subtract(const Duration(days: 14)), now: now, isEnglish: true), '2w ago');
      expect(formatTaskRelativeAge(now.subtract(const Duration(days: 65)), now: now, isEnglish: true), '2mo ago');
    });

    testWidgets(
      'cycles board -> list -> timeline, groups into Today/Yesterday/This Week/Older with WCAG AA age chips, and persists',
      (tester) async {
        final harness = _R5ShellHarness();
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => BoardTab(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final viewToggle = find.byKey(const Key('board-view-toggle'));
        expect(find.byKey(const ValueKey('board-grouped-view')), findsOneWidget);

        // 1st tap -> compact list
        await tester.tap(viewToggle);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('board-compact-list')), findsOneWidget);

        // 2nd tap -> timeline view
        await tester.tap(viewToggle);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('board-view-timeline')), findsOneWidget);

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('peers_bridge.boardView'), 'timeline');

        // Verify bucket headers (>= 48dp) and relative age chip contrast >= 4.5:1.
        final timelineScroll = find.byKey(const ValueKey('board-view-timeline'));
        final todayHeader = find.byKey(const ValueKey('board-timeline-header-today'));
        expect(todayHeader, findsOneWidget);
        expect(tester.getSize(todayHeader).height, greaterThanOrEqualTo(48));

        final ageChip = find.byKey(const ValueKey('task-age-chip-501'));
        expect(ageChip, findsOneWidget);
        final ageBox = tester.widget<Container>(ageChip);
        final ageBg = (ageBox.decoration! as BoxDecoration).color!;
        final ageText = tester.widget<Text>(
          find.descendant(of: ageChip, matching: find.byType(Text)),
        );
        expect(_contrastRatio(ageText.style!.color!, ageBg), greaterThanOrEqualTo(4.5));

        for (final bucket in const ['yesterday', 'this_week', 'older']) {
          final hdr = find.byKey(ValueKey('board-timeline-header-$bucket'));
          await tester.scrollUntilVisible(
            hdr,
            160,
            scrollable: find.descendant(
              of: timelineScroll,
              matching: find.byType(Scrollable),
            ).first,
          );
          await tester.pumpAndSettle();
          expect(hdr, findsOneWidget);
          expect(tester.getSize(hdr).height, greaterThanOrEqualTo(48));
        }

        // Collapse & expand Today bucket.
        await tester.scrollUntilVisible(
          todayHeader,
          -200,
          scrollable: find.descendant(
            of: timelineScroll,
            matching: find.byType(Scrollable),
          ).first,
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('board-timeline-item-501')), findsOneWidget);
        await tester.tap(todayHeader);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('board-timeline-item-501')), findsNothing);
        await tester.tap(todayHeader);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('board-timeline-item-501')), findsOneWidget);

        // 3rd tap cycles back to board view.
        await tester.tap(viewToggle);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('board-grouped-view')), findsOneWidget);
      },
    );

    testWidgets(
      'Create Task sheet provides 3 built-in templates and saves custom templates to SharedPreferences',
      (tester) async {
        final harness = _R5ShellHarness();
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.light,
            home: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => BoardTab(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Open Create Task sheet via FAB.
        await tester.tap(find.byType(FloatingActionButton));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('task-create-sheet')), findsOneWidget);

        // Verify all 3 built-in templates exist with >= 48dp height.
        for (final id in const [
          'builtin_bug_fix',
          'builtin_release_check',
          'builtin_research_brief',
        ]) {
          final chip = find.byKey(ValueKey('task-template-chip-$id'));
          await tester.ensureVisible(chip);
          await tester.pumpAndSettle();
          expect(chip, findsOneWidget);
          expect(tester.getSize(chip).height, greaterThanOrEqualTo(48));
        }

        // Apply Bug Fix template -> pre-fills title, high priority, and checklist description.
        await tester.tap(find.byKey(const ValueKey('task-template-chip-builtin_bug_fix')));
        await tester.pumpAndSettle();
        final titleField = tester.widget<TextField>(
          find.byKey(const Key('task-create-title-field')),
        );
        final descField = tester.widget<TextField>(
          find.byKey(const Key('task-create-desc-field')),
        );
        expect(titleField.controller!.text, contains('bug'));
        expect(descField.controller!.text, contains('- [ ]'));

        // Customize title & save current as template -> persists to peers_bridge.taskTemplates.
        await tester.enterText(
          find.byKey(const Key('task-create-title-field')),
          'Custom Security Audit',
        );
        await tester.enterText(
          find.byKey(const Key('task-create-desc-field')),
          '- [ ] Review secrets\n- [ ] Verify RBAC',
        );
        await tester.pumpAndSettle();

        final saveTplBtn = find.byKey(const Key('task-template-save-btn'));
        expect(tester.getSize(saveTplBtn).height, greaterThanOrEqualTo(48));
        await tester.tap(saveTplBtn);
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('task-template-name-field')),
          'Sec Audit',
        );
        await tester.tap(find.byKey(const Key('task-template-confirm-save-btn')));
        await tester.pumpAndSettle();

        final prefs = await SharedPreferences.getInstance();
        final rawSaved = prefs.getString('peers_bridge.taskTemplates');
        expect(rawSaved, isNotNull);
        final decoded = jsonDecode(rawSaved!) as List<dynamic>;
        expect(decoded.length, 1);
        expect((decoded.first as Map)['name'], 'Sec Audit');
        expect((decoded.first as Map)['title'], 'Custom Security Audit');
      },
    );
  });

  group('Issue #51 — HomeShell Unified Activity & Notifications Center Sheet', () {
    testWidgets(
      'home-activity-btn >=48dp opens Activity Center, filters All/Approvals/Tasks/Rooms, and navigates 1-tap',
      (tester) async {
        final harness = _R5ShellHarness();
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: HomeShell(controller: controller),
          ),
        );
        await tester.pumpAndSettle();

        final actBtn = find.byKey(const Key('home-activity-btn'));
        expect(actBtn, findsOneWidget);
        expect(tester.getSize(actBtn).width, greaterThanOrEqualTo(48));
        expect(tester.getSize(actBtn).height, greaterThanOrEqualTo(48));

        // Badge inside home-activity-btn has WCAG AA >= 4.5:1.
        final actBadge = tester.widget<Badge>(
          find.descendant(of: actBtn, matching: find.byType(Badge)),
        );
        expect(
          _contrastRatio(actBadge.textColor!, actBadge.backgroundColor!),
          greaterThanOrEqualTo(4.5),
        );

        // Open Activity Center sheet.
        await tester.tap(actBtn);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('activity-center-sheet')), findsOneWidget);

        // All 4 filter ChoiceChips are >= 48x48dp.
        for (final keyId in const ['all', 'approvals', 'tasks', 'rooms']) {
          final chip = find.byKey(ValueKey('activity-filter-$keyId'));
          expect(chip, findsOneWidget);
          expect(tester.getSize(chip).width, greaterThanOrEqualTo(48));
          expect(tester.getSize(chip).height, greaterThanOrEqualTo(48));
        }

        // Filter to Approvals -> tapping approval #701 opens direct:bot2.
        await tester.tap(find.byKey(const ValueKey('activity-filter-approvals')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('activity-approval-701')), findsOneWidget);
        expect(find.byKey(const ValueKey('activity-task-501')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('activity-approval-701')));
        await tester.pumpAndSettle();

        expect(find.byType(ChatRoomScreen), findsOneWidget);
        expect(
          tester.widget<ChatRoomScreen>(find.byType(ChatRoomScreen)).roomId,
          'direct:bot2',
        );
        Navigator.of(tester.element(find.byType(ChatRoomScreen))).pop();
        await tester.pumpAndSettle();

        // Filter to Tasks -> tapping task #501 switches HomeShell to Board tab (index 1).
        await tester.tap(actBtn);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('activity-filter-tasks')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('activity-task-501')));
        await tester.pumpAndSettle();
        expect(
          tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
          1,
        );

        // Filter to Rooms -> tapping room-ops opens ChatRoomScreen('room-ops').
        await tester.tap(actBtn);
        await tester.pumpAndSettle();
        final roomsChip = find.byKey(const ValueKey('activity-filter-rooms'));
        await tester.ensureVisible(roomsChip);
        await tester.tap(roomsChip);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('activity-room-room-ops')));
        // room-ops contains working peer bot1 (repeating TypingDots animation).
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(ChatRoomScreen), findsOneWidget);
        expect(
          tester.widget<ChatRoomScreen>(find.byType(ChatRoomScreen)).roomId,
          'room-ops',
        );
      },
    );
  });

  group('Issue #52 — ChatsTab Next Unread Jump Pill & Mark All Read Confirmation', () {
    testWidgets(
      'displays >=48dp action strip, jumps to highest-priority unread/approval room, and guards Mark All Read with AlertDialog',
      (tester) async {
        final harness = _R5ShellHarness(
          includeApprovals: true,
          includeUnread: true,
        );
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => ChatsTab(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final nextBtn = find.byKey(const Key('chats-next-unread-btn'));
        final markAllBtn = find.byKey(const Key('chats-mark-all-read-btn'));
        expect(nextBtn, findsOneWidget);
        expect(markAllBtn, findsOneWidget);
        expect(tester.getSize(nextBtn).height, greaterThanOrEqualTo(48));
        expect(tester.getSize(markAllBtn).height, greaterThanOrEqualTo(48));

        // Tapping Next Unread opens direct:bot2 (highest priority due to pending approval #701).
        await tester.tap(nextBtn);
        await tester.pumpAndSettle();
        expect(find.byType(ChatRoomScreen), findsOneWidget);
        expect(
          tester.widget<ChatRoomScreen>(find.byType(ChatRoomScreen)).roomId,
          'direct:bot2',
        );
        Navigator.of(tester.element(find.byType(ChatRoomScreen))).pop();
        await tester.pumpAndSettle();

        // Tapping Mark All Read opens AlertDialog; Cancel preserves remaining unread.
        expect(controller.totalUnreadCount, greaterThan(0));
        await tester.tap(markAllBtn);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('chats-mark-all-read-dialog')), findsOneWidget);
        await tester.tap(find.byKey(const Key('chats-mark-all-read-cancel-btn')));
        await tester.pumpAndSettle();
        expect(controller.totalUnreadCount, greaterThan(0));

        // Confirm marks all rooms read -> totalUnreadCount becomes 0.
        await tester.tap(markAllBtn);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('chats-mark-all-read-confirm-btn')));
        await tester.pumpAndSettle();
        expect(controller.totalUnreadCount, 0);
      },
    );

    testWidgets('hides action strip when no unread messages and no pending approvals', (tester) async {
      final harness = _R5ShellHarness(
        includeApprovals: false,
        includeUnread: false,
      );
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: ChatsTab(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('chats-unread-action-strip')), findsNothing);
      expect(find.byKey(const Key('chats-next-unread-btn')), findsNothing);
    });
  });

  group('Issue #54 — PeersTab Bot Capability & Health Diagnostics Sheet', () {
    test('buildPeerDiagnosticsSummary formats peer metadata cleanly without machine field', () {
      const peer = PeerInfo(
        id: 'bot1',
        alias: 'AlphaBot',
        hostId: 'host-mac',
        hostAlias: 'MacStudio-Host',
        status: 'online',
        activity: 'working',
        lastSeen: '2026-12-09T05:00:00Z',
        summary: 'Backend worker',
        undeliveredCount: 2,
      );
      final text = buildPeerDiagnosticsSummary(
        peer: peer,
        roomCount: 3,
        totalTasks: 4,
        activeTasks: 3,
        doneTasks: 1,
      );
      expect(text, contains('Peer ID: bot1'));
      expect(text, contains('Host: MacStudio-Host / host-mac'));
      expect(text, contains('Rooms: 3'));
      expect(text, contains('Tasks: 4 (active: 3, done: 1)'));
      expect(text, contains('Summary: Backend worker'));
    });

    testWidgets(
      'quick-action Diagnostics opens _PeerDiagnosticsSheet with counts, WCAG AA status pill, and 1-tap Clipboard copy',
      (tester) async {
        final harness = _R5ShellHarness();
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        String? copiedText;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            final args = call.arguments as Map<dynamic, dynamic>;
            copiedText = args['text']?.toString();
            return null;
          }
          return null;
        });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => PeersTab(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Open quick-action sheet for bot1.
        await tester.tap(find.byKey(const ValueKey('peer-card-bot1')));
        await tester.pumpAndSettle();
        final diagAction = find.byKey(const Key('peer-diagnostics-action'));
        expect(diagAction, findsOneWidget);
        expect(tester.getSize(diagAction).height, greaterThanOrEqualTo(48));

        // Tap Diagnostics -> opens _PeerDiagnosticsSheet.
        await tester.tap(diagAction);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('peer-diagnostics-sheet')), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(const Key('peer-diagnostics-id'))).data,
          'bot1',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('peer-diagnostics-host'))).data,
          contains('MacStudio-Host'),
        );

        // Verify WCAG AA contrast >= 4.5:1 on status pill.
        final pillFinder = find.byKey(const Key('peer-diagnostics-status-pill'));
        final pillBox = tester.widget<Container>(pillFinder);
        final pillBg = (pillBox.decoration! as BoxDecoration).color!;
        final pillText = tester.widget<Text>(
          find.descendant(of: pillFinder, matching: find.byType(Text)),
        );
        expect(_contrastRatio(pillText.style!.color!, pillBg), greaterThanOrEqualTo(4.5));

        // Room count (direct:bot1 + room-ops = 2) and task count (#501, #502, #504 = 3).
        expect(
          find.descendant(
            of: find.byKey(const Key('peer-diagnostics-room-count')),
            matching: find.text('2'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('peer-diagnostics-task-count')),
            matching: find.text('3'),
          ),
          findsOneWidget,
        );

        // Copy Diagnostics Summary button >= 48dp copies summary via Clipboard.setData.
        final copyBtn = find.byKey(const Key('peer-diagnostics-copy-btn'));
        await tester.ensureVisible(copyBtn);
        await tester.pumpAndSettle();
        expect(tester.getSize(copyBtn).height, greaterThanOrEqualTo(48));
        await tester.tap(copyBtn);
        await tester.pumpAndSettle();

        expect(copiedText, isNotNull);
        expect(copiedText, contains('Peer ID: bot1'));
        expect(copiedText, contains('MacStudio-Host'));
        expect(copiedText, contains('Rooms: 2'));
        expect(copiedText, contains('Tasks: 3'));
      },
    );
  });

  group('Physical 360x640 @ TextScaler.linear(1.3) Zero-Overflow Matrix (Light & Dark)', () {
    for (final mode in [ThemeMode.dark, ThemeMode.light]) {
      testWidgets(
        'all R5 views & sheets render with ZERO overflow at 360x640 @ 1.3x in $mode',
        (tester) async {
          tester.view.physicalSize = const Size(360, 640);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final harness = _R5ShellHarness();
          final controller = await harness.createController(
            initialPrefs: {'peers_bridge.boardView': 'timeline'},
          );
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            ListenableBuilder(
              listenable: controller,
              builder: (_, _) => MaterialApp(
                theme: buildLightTheme(),
                darkTheme: buildDarkTheme(),
                themeMode: mode,
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: const TextScaler.linear(1.3),
                  ),
                  child: child!,
                ),
                home: HomeShell(controller: controller),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: 'HomeShell + ChatsTab unread strip in $mode');

          // 1) ChatsTab Next Unread & Mark All Read dialog at 360x640 @ 1.3x.
          expect(find.byKey(const Key('chats-next-unread-btn')), findsOneWidget);
          await tester.tap(find.byKey(const Key('chats-mark-all-read-btn')));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: 'Mark All Read dialog in $mode');
          await tester.tap(find.byKey(const Key('chats-mark-all-read-cancel-btn')));
          await tester.pumpAndSettle();

          // 2) HomeShell Activity Center sheet at 360x640 @ 1.3x.
          await tester.tap(find.byKey(const Key('home-activity-btn')));
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('activity-center-sheet')), findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'Activity Center sheet in $mode');
          await tester.tap(find.byKey(const Key('activity-center-close-btn')));
          await tester.pumpAndSettle();

          // 3) BoardTab Timeline view + Create Task Templates sheet at 360x640 @ 1.3x.
          await tester.tap(find.byIcon(Icons.view_kanban_outlined));
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('board-view-timeline')), findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'BoardTab timeline in $mode');

          await tester.tap(find.byType(FloatingActionButton));
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('task-templates-row')), findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'Create Task Templates sheet in $mode');
          Navigator.of(
            tester.element(find.byKey(const Key('task-create-sheet'))),
          ).pop();
          await tester.pumpAndSettle();

          // 4) PeersTab Diagnostics sheet at 360x640 @ 1.3x.
          await tester.tap(find.byIcon(Icons.smart_toy_outlined));
          await tester.pumpAndSettle();
          final diagBtn = find.byKey(const ValueKey('peer-diagnostics-btn-bot1'));
          await tester.scrollUntilVisible(
            diagBtn,
            160,
            scrollable: find.descendant(
              of: find.byType(PeersTab),
              matching: find.byType(Scrollable),
            ).first,
          );
          await tester.pumpAndSettle();
          await tester.tap(diagBtn);
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('peer-diagnostics-sheet')), findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'Peer Diagnostics sheet in $mode');
          await tester.tap(find.byKey(const Key('peer-diagnostics-close-btn')));
          await tester.pumpAndSettle();
        },
      );
    }
  });
}
