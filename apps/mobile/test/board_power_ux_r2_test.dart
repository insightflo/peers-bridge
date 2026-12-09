import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/board_tab.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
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

class _BoardR2Harness {
  _BoardR2Harness() {
    tasks = <Map<String, dynamic>>[
      {
        'id': 10,
        'title': 'Alpha Low Old',
        'description': 'Old backlog work',
        'status': 'queued',
        'priority': 'low',
        'assignees': ['bot1'],
        'responded': <String>[],
        'room_id': 'direct:bot1',
        'source_message_id': 501,
        'latest_message_id': 505,
        'latest_update': 'Created yesterday',
        'created_at': '2026-12-07T01:00:00Z',
        'updated_at': '2026-12-07T01:00:00Z',
        'updates': [
          {
            'at': '2026-12-07T01:00:00Z',
            'by': 'CEO',
            'kind': 'created',
            'text': 'Initial task spec',
          },
        ],
      },
      {
        'id': 11,
        'title': 'Beta High Review',
        'description': 'Needs urgent signoff',
        'status': 'review',
        'priority': 'high',
        'assignees': ['bot2'],
        'responded': ['bot2'],
        'room_id': 'direct:bot2',
        'source_message_id': 602,
        'latest_message_id': 602,
        'latest_update': 'Ready for review',
        'created_at': '2026-12-08T02:00:00Z',
        'updated_at': '2026-12-08T02:00:00Z',
        'updates': <Map<String, dynamic>>[],
      },
      {
        'id': 12,
        'title': 'Gamma Unassigned',
        'description': 'No assignee yet',
        'status': 'in_progress',
        'priority': 'normal',
        'assignees': <String>[],
        'responded': <String>[],
        'room_id': '',
        'latest_update': '',
        'created_at': '2026-12-08T03:00:00Z',
        'updated_at': '2026-12-08T03:00:00Z',
        'updates': <Map<String, dynamic>>[],
      },
      {
        'id': 13,
        'title': 'Delta Muted Bot Task',
        'description': 'Only muted bot assigned',
        'status': 'queued',
        'priority': 'normal',
        'assignees': ['bot_muted'],
        'responded': <String>[],
        'room_id': 'direct:bot_muted',
        'latest_update': '',
        'created_at': '2026-12-08T00:30:00Z',
        'updated_at': '2026-12-08T00:30:00Z',
        'updates': <Map<String, dynamic>>[],
      },
    ];
  }

  late List<Map<String, dynamic>> tasks;
  final List<Map<String, dynamic>> createdPayloads = [];
  final List<Map<String, dynamic>> patchedPayloads = [];
  final List<Map<String, dynamic>> followupPayloads = [];
  int _nextId = 100;

  Map<String, int> _counts() {
    final counts = <String, int>{
      'queued': 0,
      'in_progress': 0,
      'review': 0,
      'done': 0,
    };
    for (final t in tasks) {
      final st = t['status'] == 'todo' ? 'queued' : (t['status'] as String);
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
      if (path.endsWith('/api/snapshot')) {
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
              {'id': 'bot1', 'alias': 'AlphaBot', 'role': 'openbot', 'status': 'online'},
              {'id': 'bot2', 'alias': 'BetaBot', 'role': 'openbot', 'status': 'online'},
              {
                'id': 'bot_muted',
                'alias': 'PausedBot',
                'role': 'openbot',
                'status': 'online',
                'muted': true,
              },
            ],
            'rooms': <Map<String, dynamic>>[],
            'recent_messages': [
              {
                'id': 501,
                'from_id': 'bot1',
                'from_alias': 'AlphaBot',
                'to_id': 'me1',
                'room_id': 'direct:bot1',
                'text': 'Source message for task #10',
                'sent_at': '2026-12-07T01:00:00Z',
                'delivered': true,
              },
            ],
            'tasks': tasks,
            'task_counts': _counts(),
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'POST' && path.endsWith('/api/tasks')) {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        createdPayloads.add(body);
        final created = <String, dynamic>{
          'id': _nextId++,
          'title': body['title'] ?? '',
          'description': body['description'] ?? '',
          'status': body['status'] ?? 'queued',
          'priority': body['priority'] ?? 'normal',
          'assignees': body['assignees'] ?? <String>[],
          'responded': <String>[],
          'room_id': body['room_id'],
          'source_message_id': body['source_message_id'],
          'latest_message_id': body['source_message_id'],
          'latest_update': 'Created',
          'created_at': '2026-12-08T05:00:00Z',
          'updated_at': '2026-12-08T05:00:00Z',
          'updates': <Map<String, dynamic>>[],
        };
        tasks.insert(0, created);
        return http.Response(
          jsonEncode({'task': created}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      final followupMatch = RegExp(r'/api/tasks/(\d+)/followup$').firstMatch(path);
      if (req.method == 'POST' && followupMatch != null) {
        final id = int.parse(followupMatch.group(1)!);
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        followupPayloads.add({'task_id': id, ...body});
        final t = tasks.firstWhere((e) => e['id'] == id);
        final updates = List<Map<String, dynamic>>.from(t['updates'] as List);
        updates.add({
          'at': '2026-12-08T06:00:00Z',
          'by': 'CEO',
          'kind': 'followup',
          'text': body['text'],
        });
        t['updates'] = updates;
        t['latest_update'] = body['text'];
        return http.Response(
          jsonEncode({'ok': true}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      final patchMatch = RegExp(r'/api/tasks/(\d+)$').firstMatch(path);
      if (req.method == 'PATCH' && patchMatch != null) {
        final id = int.parse(patchMatch.group(1)!);
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        patchedPayloads.add({'task_id': id, ...body});
        final t = tasks.firstWhere((e) => e['id'] == id);
        for (final key in ['title', 'description', 'status', 'priority', 'assignees']) {
          if (body.containsKey(key)) {
            t[key] = body[key];
          }
        }
        return http.Response(
          jsonEncode(t),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'GET' && path.endsWith('/api/messages')) {
        return http.Response(
          jsonEncode({'messages': <Map<String, dynamic>>[], 'has_more': false}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 200, headers: {'content-type': 'application/json'});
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
      url: 'https://hub.example.test',
      token: 'tok',
      name: 'Board R2 Hub',
    );
    return controller;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Issue #20 — TaskItem, API/Demo parity & jump handoff', () {
    test('TaskItem parses source_message_id/latest_message_id and copyWith works', () {
      final item = TaskItem.fromJson({
        'id': 7,
        'title': 'Audit API',
        'status': 'queued',
        'priority': 'high',
        'assignees': ['bot1'],
        'room_id': 'direct:bot1',
        'source_message_id': 123,
        'latest_message_id': 456,
      });
      expect(item.sourceMessageId, 123);
      expect(item.latestMessageId, 456);

      final updated = item.copyWith(
        title: 'Audit API v2',
        assignees: const ['bot1', 'bot2'],
        latestMessageId: 789,
      );
      expect(updated.title, 'Audit API v2');
      expect(updated.assignees, ['bot1', 'bot2']);
      expect(updated.sourceMessageId, 123);
      expect(updated.latestMessageId, 789);
    });

    test('HubApiClient & DemoHubApiClient support assignees update and metadata parity', () async {
      final harness = _BoardR2Harness();
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await controller.updateTask(
        10,
        title: 'Alpha Updated',
        assignees: const ['bot1', 'bot2'],
      );
      expect(harness.patchedPayloads.single['assignees'], ['bot1', 'bot2']);
      expect(harness.patchedPayloads.single['title'], 'Alpha Updated');

      // Omitting assignees does not send assignees key
      await controller.updateTask(10, status: 'in_progress');
      expect(harness.patchedPayloads.last.containsKey('assignees'), isFalse);

      // DemoHubApiClient parity for sourceMessageId, assignees & followup 400 guard
      final demo = DemoHubApiClient(replyDelay: Duration.zero);
      addTearDown(demo.close);
      final created = await demo.createTask(
        title: 'Demo source linked',
        roomId: 'direct:scout',
        sourceMessageId: 44,
        assignees: const [],
      );
      expect(created.sourceMessageId, 44);
      expect(created.latestMessageId, 44);

      // Unassigned task rejects followup with 400 (broker parity)
      await expectLater(
        () => demo.followupTask(created.id, text: 'Ping'),
        throwsA(isA<HubApiException>().having((e) => e.statusCode, 'statusCode', 400)),
      );

      final assigned = await demo.updateTask(
        created.id,
        assignees: const ['scout', 'builder'],
      );
      expect(assigned.assignees, ['scout', 'builder']);
      expect(assigned.sourceMessageId, 44);

      await demo.followupTask(created.id, text: 'Proceed now');
      final snap = await demo.fetchSnapshot();
      final fromSnap = snap.tasks.firstWhere((t) => t.id == created.id);
      expect(fromSnap.assignees, ['scout', 'builder']);
      expect(fromSnap.sourceMessageId, 44);
    });

    test('HubController setPendingJumpMessage and takePendingJumpMessageId consume once', () async {
      SharedPreferences.setMockInitialValues({});
      final controller = HubController(enableNotifications: false);
      addTearDown(controller.dispose);

      expect(controller.takePendingJumpMessageId('direct:bot1'), isNull);
      controller.setPendingJumpMessage('direct:bot1', 501);
      expect(controller.takePendingJumpMessageId('direct:bot1'), 501);
      expect(controller.takePendingJumpMessageId('direct:bot1'), isNull);

      // Peer room ID normalization parity
      controller.setPendingJumpMessage('peer:b:a', 77);
      expect(controller.takePendingJumpMessageId('peer:a:b'), 77);
    });
  });

  group('Issue #20 — BoardTab Power-UX widgets', () {
    testWidgets('Quick Inline Add creates queued non-dispatched task', (tester) async {
      final harness = _BoardR2Harness();
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => BoardTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('board-quick-add-field')),
        'Ship mobile telemetry',
      );
      await tester.tap(find.byKey(const Key('board-quick-add-btn')));
      await tester.pumpAndSettle();

      expect(harness.createdPayloads.length, 1);
      expect(harness.createdPayloads.first['title'], 'Ship mobile telemetry');
      expect(harness.createdPayloads.first['status'], 'queued');
      expect(harness.createdPayloads.first['dispatch'], false);
      expect(find.text('Ship mobile telemetry'), findsOneWidget);
    });

    testWidgets('Board <-> Compact List toggle persists in SharedPreferences and Sort reorders list', (tester) async {
      final harness = _BoardR2Harness();
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => BoardTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Default is grouped board view
      expect(find.byKey(const ValueKey('board-grouped-view')), findsOneWidget);

      // Toggle to compact list view
      await tester.tap(find.byKey(const Key('board-view-toggle')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('board-compact-list')), findsOneWidget);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('peers_bridge.boardView'), 'list');

      // Sort by Priority -> Beta High Review (#11) must appear above Alpha Low Old (#10)
      await tester.tap(find.byKey(const Key('board-sort-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('board-sort-option-priority')));
      await tester.pumpAndSettle();

      final highY = tester.getTopLeft(find.byKey(const ValueKey('task-compact-row-11'))).dy;
      final lowY = tester.getTopLeft(find.byKey(const ValueKey('task-compact-row-10'))).dy;
      expect(highY, lessThan(lowY));

      // Sort by Status -> Queued (#10) appears above Review (#11)
      await tester.tap(find.byKey(const Key('board-sort-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('board-sort-option-status')));
      await tester.pumpAndSettle();

      final queuedY = tester.getTopLeft(find.byKey(const ValueKey('task-compact-row-10'))).dy;
      final reviewY = tester.getTopLeft(find.byKey(const ValueKey('task-compact-row-11'))).dy;
      expect(queuedY, lessThan(reviewY));

      // Remount verifies persisted compact list view
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => BoardTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('board-compact-list')), findsOneWidget);
    });

    testWidgets('Saved Filter Presets (built-in Urgent/Review + custom Save/Apply/Delete) persist cleanly', (tester) async {
      final harness = _BoardR2Harness();
      final controller = await harness.createController(
        initialPrefs: {'peers_bridge.boardView': 'list'},
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => BoardTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Built-in Urgent preset shows only high-priority #11
      await tester.tap(find.byKey(const ValueKey('board-preset-builtin-urgent')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('task-compact-row-11')), findsOneWidget);
      expect(find.byKey(const ValueKey('task-compact-row-10')), findsNothing);

      // Save custom preset via StatefulWidget dialog
      await tester.tap(find.byKey(const ValueKey('board-save-preset-btn')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('board-save-preset-name-field')),
        'Urgent Watch',
      );
      await tester.tap(find.byKey(const Key('board-save-preset-confirm-btn')));
      await tester.pumpAndSettle();

      expect(find.text('Urgent Watch'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      final savedRaw = prefs.getString('peers_bridge.boardSavedViews');
      expect(savedRaw, isNotNull);
      expect(savedRaw, contains('Urgent Watch'));

      // Switch to Review built-in preset, then tap custom preset to re-apply
      await tester.tap(find.byKey(const ValueKey('board-preset-builtin-review')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('task-compact-row-11')), findsOneWidget);

      await tester.tap(find.text('Urgent Watch'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('task-compact-row-11')), findsOneWidget);

      // Delete custom preset
      final chip = tester.widget<InputChip>(
        find.ancestor(of: find.text('Urgent Watch'), matching: find.byType(InputChip)),
      );
      chip.onDeleted!();
      await tester.pumpAndSettle();
      expect(find.text('Urgent Watch'), findsNothing);
    });

    testWidgets('Task Detail Sheet edits fields/assignees, enforces follow-up guard, and jumps to source room', (tester) async {
      final harness = _BoardR2Harness();
      final controller = await harness.createController(
        initialPrefs: {'peers_bridge.boardView': 'list'},
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => BoardTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) Open unassigned task #12 -> follow-up must be disabled with inline hint
      await tester.tap(find.byKey(const ValueKey('task-compact-tap-12')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('task-detail-sheet-12')), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const Key('task-detail-followup-disabled-hint')),
        200,
        scrollable: find
            .descendant(
              of: find.byKey(const ValueKey('task-detail-sheet-12')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(find.byKey(const Key('task-detail-followup-disabled-hint')), findsOneWidget);
      final disabledBtn = tester.widget<FilledButton>(
        find.byKey(const Key('task-detail-followup-btn')),
      );
      expect(disabledBtn.onPressed, isNull);
      Navigator.of(tester.element(find.byKey(const ValueKey('task-detail-sheet-12')))).pop();
      await tester.pumpAndSettle();

      // 2) Open muted-only task #13 -> follow-up also disabled
      await tester.tap(find.byKey(const ValueKey('task-compact-tap-13')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const Key('task-detail-followup-disabled-hint')),
        200,
        scrollable: find
            .descendant(
              of: find.byKey(const ValueKey('task-detail-sheet-13')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(
        tester.widget<FilledButton>(find.byKey(const Key('task-detail-followup-btn'))).onPressed,
        isNull,
      );
      Navigator.of(tester.element(find.byKey(const ValueKey('task-detail-sheet-13')))).pop();
      await tester.pumpAndSettle();

      // 3) Open task #10 -> edit title/description/status/priority/assignees, send follow-up, jump to source room
      await tester.tap(find.byKey(const ValueKey('task-compact-tap-10')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('task-detail-sheet-10')), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('task-detail-title-field')),
        'Alpha Refined',
      );
      await tester.enterText(
        find.byKey(const Key('task-detail-desc-field')),
        'Refined details',
      );
      await tester.tap(find.byKey(const ValueKey('task-detail-status-in_progress')));
      await tester.tap(find.byKey(const ValueKey('task-detail-priority-high')));
      await tester.tap(find.byKey(const ValueKey('task-detail-assignee-bot2')));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const Key('task-detail-save-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('task-detail-save-btn')));
      await tester.pumpAndSettle();

      expect(harness.patchedPayloads.last['title'], 'Alpha Refined');
      expect(harness.patchedPayloads.last['description'], 'Refined details');
      expect(harness.patchedPayloads.last['status'], 'in_progress');
      expect(harness.patchedPayloads.last['priority'], 'high');
      expect(
        Set<String>.from(harness.patchedPayloads.last['assignees'] as List),
        {'bot1', 'bot2'},
      );

      // Timeline + inline follow-up
      await tester.scrollUntilVisible(
        find.byKey(const Key('task-detail-followup-btn')),
        200,
        scrollable: find
            .descendant(
              of: find.byKey(const ValueKey('task-detail-sheet-10')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(find.text('Initial task spec'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('task-detail-followup-field')),
        'Please double-check latency',
      );
      await tester.tap(find.byKey(const Key('task-detail-followup-btn')));
      await tester.pumpAndSettle();
      expect(harness.followupPayloads.single['text'], 'Please double-check latency');

      // Jump to source room records pending jump message ID and pushes ChatRoomScreen
      await tester.scrollUntilVisible(
        find.byKey(const Key('task-detail-jump-source-btn')),
        -200,
        scrollable: find
            .descendant(
              of: find.byKey(const ValueKey('task-detail-sheet-10')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.tap(find.byKey(const Key('task-detail-jump-source-btn')));
      await tester.pumpAndSettle();

      expect(find.byType(ChatRoomScreen), findsOneWidget);
      // ChatRoomScreen consumes the pending jump target and highlights source message #501.
      expect(controller.takePendingJumpMessageId('direct:bot1'), isNull);
      final sourceBubble = find.byKey(const ValueKey('msg-bubble-501'));
      expect(sourceBubble, findsOneWidget);
      final sourceDeco =
          tester.widget<AnimatedContainer>(sourceBubble).decoration!
              as BoxDecoration;
      expect(
        sourceDeco.border,
        Border.all(color: AppColors.lightTeal, width: 1.8),
      );
      await tester.pump(const Duration(milliseconds: 1300));
    });

    testWidgets('BoardTab R2 controls have >= 48x48 targets, WCAG AA contrast, and ZERO overflow at 360x640 @ 1.3x in light & dark', (tester) async {
      // WCAG AA contrast checks for R2 accent tokens
      expect(_contrastRatio(AppColors.chatUnreadLight, AppColors.lightCard), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.amberLightText, AppColors.lightCard), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.teal, AppColors.darkBg), greaterThanOrEqualTo(4.5));

      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      for (final theme in [buildLightTheme(), buildDarkTheme()]) {
        final harness = _BoardR2Harness();
        final controller = await harness.createController();

        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            builder: (ctx, w) => MediaQuery(
              data: MediaQuery.of(ctx).copyWith(
                textScaler: const TextScaler.linear(1.3),
              ),
              child: w!,
            ),
            home: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => BoardTab(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        for (final key in const [
          Key('board-view-toggle'),
          Key('board-sort-btn'),
          Key('board-quick-add-btn'),
        ]) {
          final size = tester.getSize(find.byKey(key));
          expect(size.width, greaterThanOrEqualTo(48.0));
          expect(size.height, greaterThanOrEqualTo(48.0));
        }

        // Switch to compact list at 360x640 @ 1.3x
        await tester.tap(find.byKey(const Key('board-view-toggle')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Open task detail sheet at 360x640 @ 1.3x
        await tester.tap(find.byKey(const ValueKey('task-compact-tap-10')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
      }
    });

    testWidgets('BoardTab hides fixed search field and ignores legacy saved preset query', (tester) async {
      final harness = _BoardR2Harness();
      final controller = await harness.createController(
        initialPrefs: {
          'peers_bridge.boardView': 'list',
          'peers_bridge.boardSavedViews': jsonEncode([
            {
              'id': 'legacy_q',
              'name': 'Legacy Query Preset',
              'status': 'all',
              'highOnly': false,
              'assignee': null,
              'query': 'nomatch',
              'sort': 'newest',
            },
          ]),
        },
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => BoardTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Fixed search input is removed; compact task summary label is visible.
      expect(find.byKey(const Key('board-search-field')), findsNothing);
      expect(find.byKey(const Key('board-task-summary-label')), findsOneWidget);
      expect(find.text('4 tasks'), findsOneWidget);

      // Applying legacy preset with non-empty 'query' must NOT hide tasks.
      final presetChip = find.byKey(const ValueKey('board-preset-custom-legacy_q'));
      expect(presetChip, findsOneWidget);
      await tester.tap(presetChip);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('task-compact-row-10')), findsOneWidget);
      expect(find.byKey(const ValueKey('task-compact-row-11')), findsOneWidget);
      expect(find.byKey(const ValueKey('task-compact-row-12')), findsOneWidget);
      expect(find.byKey(const ValueKey('task-compact-row-13')), findsOneWidget);

      // Filtering updates summary label to filtered/total format.
      await tester.tap(find.byKey(const ValueKey('board-preset-builtin-urgent')));
      await tester.pumpAndSettle();
      expect(find.text('1/4 tasks'), findsOneWidget);
    });
  });
}
