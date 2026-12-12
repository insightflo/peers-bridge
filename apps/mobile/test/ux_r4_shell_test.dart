import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/screens/board_tab.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/notification_service.dart';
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

class _R4ShellHarness {
  _R4ShellHarness({bool allOnline = false}) {
    peers = <Map<String, dynamic>>[
      {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
      {
        'id': 'host-mac',
        'alias': 'MacStudio-Host',
        'kind': 'openbot-host',
        'status': 'online',
        // Discovered sub-bots: 'agent1' is already registered (bot1 below),
        // 'agent2'/'agent3' must render inline as 1-tap registrable rows.
        'agents': [
          {'id': 'agent1', 'name': 'Alpha Agent'},
          {'id': 'agent2', 'name': 'Beta Agent'},
          {'id': 'agent3', 'name': 'Gamma Agent'},
        ],
        'host_capabilities': {
          'installed_clis': [
            {'cli': 'claude', 'name': 'Claude Code', 'version': '2.1.0'},
            {'cli': 'codex', 'name': 'Codex', 'version': '0.9.4'},
          ],
        },
      },
      {
        'id': 'host-gpu',
        'alias': 'GPU-Rig-Host',
        'kind': 'openbot-host',
        'status': allOnline ? 'online' : 'offline',
        'agents': [
          {'id': 'gpu-agent-1', 'name': 'GPU Trainer'},
        ],
        'host_capabilities': {
          'installed_clis': [
            {'cli': 'claude', 'name': 'Claude Code', 'version': '2.1.0'},
          ],
        },
      },
      {
        'id': 'bot1',
        'alias': 'AlphaBot',
        'role': 'openbot',
        'kind': 'openbot',
        'host_id': 'host-mac',
        'agent_id': 'agent1',
        'host_alias': 'MacStudio-Host',
        'status': 'online',
        'activity': 'working',
        'summary': 'Backend agent on MacStudio',
      },
      {
        'id': 'bot2',
        'alias': 'BetaBot',
        'role': 'openbot',
        'kind': 'openbot',
        'host_id': 'host-mac',
        'host_alias': 'MacStudio-Host',
        'status': allOnline ? 'online' : 'offline',
        'activity': 'idle',
        'summary': 'QA agent on MacStudio',
      },
      {
        'id': 'bot3',
        'alias': 'GammaBot',
        'role': 'openbot',
        'kind': 'openbot',
        'host_id': 'host-gpu',
        'host_alias': 'GPU-Rig-Host',
        'status': allOnline ? 'online' : 'offline',
        'activity': 'idle',
        'summary': 'Training worker on GPU rig',
      },
      {
        'id': 'bot_solo',
        'alias': 'CloudMuse',
        'role': 'cloud',
        'status': 'online',
        'activity': 'idle',
        'summary': 'Standalone cloud bot',
      },
    ];
    tasks = <Map<String, dynamic>>[
      {
        'id': 401,
        'title': 'Ship R4 board swimlanes',
        'description':
            'Implement grouping & subtasks\n- [x] Parse markdown checkboxes\n- [ ] Add swimlane collapse\n```md\n- [ ] Ignored fenced item\n```',
        'status': 'in_progress',
        'priority': 'high',
        'assignees': ['bot1'],
        'responded': ['bot1'],
        'room_id': 'direct:bot1',
        'latest_update': 'Working on checklist UI',
        'created_at': '2026-12-09T01:00:00Z',
        'updated_at': '2026-12-09T02:00:00Z',
        'updates': <Map<String, dynamic>>[],
      },
      {
        'id': 402,
        'title': 'Audit host-tree health badges',
        'description': 'Check contrast in light & dark mode',
        'status': 'todo', // verifies todo -> queued normalization
        'priority': 'medium', // verifies medium -> normal normalization
        'assignees': ['bot2'],
        'responded': <String>[],
        'room_id': 'direct:bot2',
        'latest_update': '',
        'created_at': '2026-12-09T01:30:00Z',
        'updated_at': '2026-12-09T01:30:00Z',
        'updates': <Map<String, dynamic>>[],
      },
      {
        'id': 403,
        'title': 'Clean up stale documentation',
        'description': '- [x] Archive old release notes',
        'status': 'done',
        'priority': 'low',
        'assignees': <String>[],
        'responded': <String>[],
        'room_id': '',
        'latest_update': 'Done',
        'created_at': '2026-12-09T00:30:00Z',
        'updated_at': '2026-12-09T00:30:00Z',
        'updates': <Map<String, dynamic>>[],
      },
    ];
  }

  late List<Map<String, dynamic>> peers;
  late List<Map<String, dynamic>> tasks;
  int snapshotFetchCount = 0;
  final List<Map<String, dynamic>> taskPatchBodies = [];
  final List<Map<String, dynamic>> createdPeers = [];
  final List<Map<String, dynamic>> cliBotsUpdates = [];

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
      if (req.method == 'POST' && path.endsWith('/api/peers')) {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final created = {
          'id': 'new-peer-${createdPeers.length + 1}',
          'alias': body['alias'],
          'role': body['role'],
          'kind': body['kind'],
          'status': 'online',
          if (body['host_id'] != null) 'host_id': body['host_id'],
          if (body['agent_id'] != null) 'agent_id': body['agent_id'],
        };
        createdPeers.add({...body, 'id': created['id']});
        peers.add(created);
        return http.Response(
          jsonEncode(created),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'POST' &&
          path.contains('/api/hosts/') &&
          path.endsWith('/cli-bots')) {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        cliBotsUpdates.add({'path': path, 'body': body});
        final bots = body['bots'] as List? ?? const [];
        for (final p in peers) {
          if (path.contains('/api/hosts/${p['id']}/cli-bots')) {
            p['desired_cli_bots'] = bots;
          }
        }
        return http.Response(
          jsonEncode({'ok': true, 'desired_cli_bots': bots}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'GET' && path.endsWith('/api/snapshot')) {
        snapshotFetchCount++;
        return http.Response(
          jsonEncode({
            'peers': peers,
            'rooms': [
              {
                'id': 'room-ops',
                'name': 'Ops Room',
                'members': ['bot1', 'bot2'],
              },
            ],
            'recent_messages': [
              {
                'id': 901,
                'from_id': 'bot1',
                'from_alias': 'AlphaBot',
                'to_id': 'me1',
                'room_id': 'direct:bot1',
                'text': 'Ready for Round 4 checks',
                'sent_at': '2026-12-09T05:00:00Z',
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
      if (req.method == 'PATCH' && path.contains('/api/tasks/')) {
        final taskId = int.tryParse(path.split('/').last) ?? 0;
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        taskPatchBodies.add({'id': taskId, ...body});
        for (final t in tasks) {
          if (t['id'] == taskId) {
            if (body.containsKey('status')) t['status'] = body['status'];
            if (body.containsKey('description')) {
              t['description'] = body['description'];
            }
            if (body.containsKey('title')) t['title'] = body['title'];
            if (body.containsKey('priority')) t['priority'] = body['priority'];
          }
        }
        return http.Response(
          jsonEncode({'ok': true}),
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
      name: 'R4 Hub',
      url: 'https://r4.example.test',
      token: 'tok',
    );
    await controller.refresh();
    return controller;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Issue #40 — Pure Markdown Checklist & Normalization Helpers', () {
    test('normalizes canonical task statuses and priorities', () {
      expect(normalizeTaskStatus('todo'), 'queued');
      expect(normalizeTaskStatus('queued'), 'queued');
      expect(normalizeTaskStatus('in_progress'), 'in_progress');
      expect(normalizeTaskStatus('review'), 'review');
      expect(normalizeTaskStatus('done'), 'done');

      expect(normalizeTaskPriority('high'), 'high');
      expect(normalizeTaskPriority('medium'), 'normal');
      expect(normalizeTaskPriority('normal'), 'normal');
      expect(normalizeTaskPriority('low'), 'low');
      expect(normalizeTaskPriority(''), 'normal');
    });

    test(
      'parseTaskChecklist ignores fenced code blocks and toggles/appends accurately',
      () {
        const md = '''
Summary line
- [x] First done item
* [ ] Second open item
```markdown
- [ ] Inside backtick fence
- [x] Also inside backtick fence
```
~~~
- [ ] Inside tilde fence
~~~
1. [X] Numbered checked item
''';
        final parsed = parseTaskChecklist(md);
        expect(parsed.length, 3);
        expect(parsed[0].text, 'First done item');
        expect(parsed[0].checked, isTrue);
        expect(parsed[1].text, 'Second open item');
        expect(parsed[1].checked, isFalse);
        expect(parsed[2].text, 'Numbered checked item');
        expect(parsed[2].checked, isTrue);

        // Toggle item 1 (Second open item) -> checked; fenced lines untouched.
        final toggled = toggleTaskChecklistItem(md, 1);
        final afterToggle = parseTaskChecklist(toggled);
        expect(afterToggle[1].checked, isTrue);
        expect(toggled, contains('- [ ] Inside backtick fence'));
        expect(toggled, contains('- [ ] Inside tilde fence'));

        // Toggle item 2 (Numbered checked item) -> unchecked.
        final toggled2 = toggleTaskChecklistItem(toggled, 2);
        expect(parseTaskChecklist(toggled2)[2].checked, isFalse);

        // Out-of-range index is a safe no-op.
        expect(toggleTaskChecklistItem(md, 99), md);
        expect(toggleTaskChecklistItem(md, -1), md);

        // Append subtask to non-empty and empty descriptions.
        final appended = appendTaskChecklistItem(md, 'Fourth\nline item');
        final afterAppend = parseTaskChecklist(appended);
        expect(afterAppend.length, 4);
        expect(afterAppend.last.text, 'Fourth line item');
        expect(afterAppend.last.checked, isFalse);

        expect(appendTaskChecklistItem('', 'Brand new'), '- [ ] Brand new');
        expect(appendTaskChecklistItem('hello', '   '), 'hello');
      },
    );
  });

  group('Issue #40 — BoardTab Swimlanes & Interactive Checklist Subtasks', () {
    testWidgets(
      'groups by priority & assignee with collapsible swimlanes, persists boardGroupBy, and preserves status cycle',
      (tester) async {
        final harness = _R4ShellHarness();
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

        // Checklist badge shown on task #401 (1/2) and #403 (1/1), hidden on #402.
        expect(find.byKey(const ValueKey('task-checklist-badge-401')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('task-checklist-badge-401')),
            matching: find.text('1/2'),
          ),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('task-checklist-badge-402')), findsNothing);
        expect(find.byKey(const ValueKey('task-checklist-badge-403')), findsOneWidget);

        // Group-By button >= 48x48dp.
        final groupBtn = find.byKey(const Key('board-groupby-btn'));
        expect(groupBtn, findsOneWidget);
        final groupBtnSize = tester.getSize(groupBtn);
        expect(groupBtnSize.width, greaterThanOrEqualTo(48));
        expect(groupBtnSize.height, greaterThanOrEqualTo(48));

        // Switch to Priority swimlanes.
        await tester.tap(groupBtn);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('board-groupby-option-priority')));
        await tester.pumpAndSettle();

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('peers_bridge.boardGroupBy'), 'priority');

        // High, Normal (normalized from 'medium'), Low swimlanes visible and >= 48dp height.
        final highHeader = find.byKey(const ValueKey('board-swimlane-header-high'));
        final normalHeader = find.byKey(const ValueKey('board-swimlane-header-normal'));
        final boardScroll = find.byType(Scrollable).last;
        expect(highHeader, findsOneWidget);
        expect(tester.getSize(highHeader).height, greaterThanOrEqualTo(48));
        expect(find.byKey(const ValueKey('task-card-401')), findsOneWidget);

        await tester.scrollUntilVisible(
          normalHeader,
          120,
          scrollable: boardScroll,
        );
        await tester.pumpAndSettle();
        expect(normalHeader, findsOneWidget);

        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('task-card-402')),
          120,
          scrollable: boardScroll,
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('task-card-402')), findsOneWidget);

        // Scroll back to High swimlane -> collapse hides #401, expand restores #401.
        await tester.scrollUntilVisible(
          highHeader,
          -160,
          scrollable: boardScroll,
        );
        await tester.pumpAndSettle();
        await tester.tap(highHeader);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('task-card-401')), findsNothing);
        await tester.tap(highHeader);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('task-card-401')), findsOneWidget);

        // 1-tap status cycle still works inside swimlane.
        await tester.tap(find.byKey(const ValueKey('task-cycle-status-btn-401')));
        await tester.pumpAndSettle();
        expect(
          harness.taskPatchBodies.any((b) => b['id'] == 401 && b['status'] == 'review'),
          isTrue,
        );

        // Switch to Assignee swimlanes -> shows AlphaBot, BetaBot, and Unassigned.
        await tester.tap(groupBtn);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('board-groupby-option-assignee')));
        await tester.pumpAndSettle();
        expect(prefs.getString('peers_bridge.boardGroupBy'), 'assignee');
        expect(find.byKey(const ValueKey('board-swimlane-header-bot1')), findsOneWidget);
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('board-swimlane-header-bot2')),
          160,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('board-swimlane-header-bot2')), findsOneWidget);
      },
    );

    testWidgets(
      'restores persisted boardGroupBy and supports optimistic checklist toggle & inline add subtask inside _TaskDetailSheet',
      (tester) async {
        final harness = _R4ShellHarness();
        final controller = await harness.createController(
          initialPrefs: {'peers_bridge.boardGroupBy': 'priority'},
        );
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

        // Persisted priority swimlane restored automatically.
        expect(find.byKey(const ValueKey('board-swimlane-header-high')), findsOneWidget);

        // Open task #401 detail sheet and scroll to checklist section.
        await tester.tap(find.byKey(const ValueKey('task-card-tap-401')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('task-detail-sheet-401')), findsOneWidget);
        final sheetScroll = find.descendant(
          of: find.byKey(const ValueKey('task-detail-sheet-401')),
          matching: find.byType(Scrollable),
        ).first;
        await tester.scrollUntilVisible(
          find.byKey(const Key('task-detail-add-subtask-btn')),
          160,
          scrollable: sheetScroll,
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('task-detail-checklist-section')), findsOneWidget);
        expect(find.byKey(const Key('task-detail-checklist-progress')), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(const Key('task-detail-checklist-count'))).data,
          '1/2',
        );

        // Checkbox tiles >= 48dp height.
        final item1Finder = find.byKey(const ValueKey('task-detail-checklist-item-1'));
        expect(item1Finder, findsOneWidget);
        expect(tester.getSize(item1Finder).height, greaterThanOrEqualTo(48));

        // Tap unchecked item #1 -> optimistically updates to 2/2 and calls updateTask with description.
        await tester.tap(item1Finder);
        await tester.pumpAndSettle();
        expect(
          tester.widget<Text>(find.byKey(const Key('task-detail-checklist-count'))).data,
          '2/2',
        );
        expect(
          harness.taskPatchBodies.any(
            (b) =>
                b['id'] == 401 &&
                (b['description'] as String).contains('- [x] Add swimlane collapse') &&
                (b['description'] as String).contains('- [ ] Ignored fenced item'),
          ),
          isTrue,
        );

        // Add subtask inline via + Add button (>= 48dp).
        final addSubtaskField = find.byKey(const Key('task-detail-add-subtask-field'));
        final addSubtaskBtn = find.byKey(const Key('task-detail-add-subtask-btn'));
        expect(tester.getSize(addSubtaskBtn).height, greaterThanOrEqualTo(48));
        await tester.enterText(addSubtaskField, 'Verify dark contrast');
        await tester.tap(addSubtaskBtn);
        await tester.pumpAndSettle();

        expect(
          tester.widget<Text>(find.byKey(const Key('task-detail-checklist-count'))).data,
          '2/3',
        );
        expect(
          harness.taskPatchBodies.last['description'],
          contains('- [ ] Verify dark contrast'),
        );

        // Close sheet cleanly (verifies no TextEditingController/FocusNode disposal crash).
        Navigator.of(
          tester.element(find.byKey(const ValueKey('task-detail-sheet-401'))),
        ).pop();
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('task-detail-sheet-401')), findsNothing);
      },
    );
  });

  group('Issue #43 — PeersTab Collapsible Host-Tree, Health Pills & Bulk Refresh', () {
    testWidgets(
      'groups by host by default with >=2 hosts, shows WCAG AA health pills, collapses/expands, refreshes, and persists toggle',
      (tester) async {
        final harness = _R4ShellHarness(allOnline: false);
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        for (final mode in [ThemeMode.dark, ThemeMode.light]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: mode,
              home: AnimatedBuilder(
                animation: controller,
                builder: (_, _) => PeersTab(controller: controller),
              ),
            ),
          );
          await tester.pumpAndSettle();

          // Host headers rendered for both hosts + Standalone fallback.
          final peersScroll = find.byType(Scrollable).first;
          expect(find.byKey(const ValueKey('peers-host-header-host-mac')), findsOneWidget);
          await tester.scrollUntilVisible(
            find.byKey(const ValueKey('peers-host-header-host-gpu')),
            200,
            scrollable: peersScroll,
          );
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('peers-host-header-host-gpu')), findsOneWidget);
          await tester.scrollUntilVisible(
            find.byKey(const ValueKey('peers-host-header-standalone')),
            200,
            scrollable: peersScroll,
          );
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('peers-host-header-standalone')), findsOneWidget);

          // Check WCAG AA >= 4.5:1 contrast on all 3 health pill states:
          // - standalone: all online (1/1 online) [currently near bottom]
          // - host-gpu: all offline (0/1 online)
          // - host-mac: partial (1/2 online) [near top]
          for (final entry in const [
            ('standalone', '1/1 online', 200.0),
            ('host-gpu', '0/1 online', -200.0),
            ('host-mac', '1/2 online', -200.0),
          ]) {
            final pillFinder = find.byKey(ValueKey('peers-host-health-${entry.$1}'));
            await tester.scrollUntilVisible(
              pillFinder,
              entry.$3,
              scrollable: peersScroll,
            );
            await tester.pumpAndSettle();
            expect(pillFinder, findsOneWidget);
            final container = tester.widget<Container>(pillFinder);
            final bg = (container.decoration! as BoxDecoration).color!;
            final textWidget = tester.widget<Text>(
              find.descendant(of: pillFinder, matching: find.byType(Text)),
            );
            expect(textWidget.data, entry.$2);
            expect(
              _contrastRatio(textWidget.style!.color!, bg),
              greaterThanOrEqualTo(4.5),
              reason: 'Health pill ${entry.$1} failed WCAG AA in $mode',
            );
          }
        }

        // Scroll back to top to test collapse, refresh, offline check, and toggle persistence.
        await tester.scrollUntilVisible(
          find.byKey(const Key('peers-group-host-btn')),
          -300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        // Top-level "Refresh All · Offline Check" button visible & >= 48dp when offline bots exist.
        final offlineRefreshBtn = find.byKey(const Key('peers-refresh-offline-btn'));
        expect(offlineRefreshBtn, findsOneWidget);
        expect(tester.getSize(offlineRefreshBtn).height, greaterThanOrEqualTo(48));

        final beforeFetches = harness.snapshotFetchCount;
        await tester.tap(offlineRefreshBtn);
        await tester.pumpAndSettle();
        expect(harness.snapshotFetchCount, greaterThan(beforeFetches));

        // Per-host 1-tap refresh >= 48x48dp calls controller.refresh().
        final hostRefreshBtn = find.byKey(const ValueKey('peers-host-refresh-host-mac'));
        expect(hostRefreshBtn, findsOneWidget);
        expect(tester.getSize(hostRefreshBtn).width, greaterThanOrEqualTo(48));
        expect(tester.getSize(hostRefreshBtn).height, greaterThanOrEqualTo(48));
        final beforeHostFetch = harness.snapshotFetchCount;
        await tester.tap(hostRefreshBtn);
        await tester.pumpAndSettle();
        expect(harness.snapshotFetchCount, greaterThan(beforeHostFetch));

        // Collapse host-mac -> hides bot1 & bot2; expand -> restores.
        final macToggle = find.byKey(const ValueKey('peers-host-toggle-host-mac'));
        expect(tester.getSize(macToggle).height, greaterThanOrEqualTo(48));
        expect(find.byKey(const ValueKey('peer-card-bot1')), findsOneWidget);
        await tester.tap(macToggle);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('peer-card-bot1')), findsNothing);
        await tester.tap(macToggle);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('peer-card-bot1')), findsOneWidget);

        // Toggle Host-Tree OFF -> flat list & persists peers_bridge.peersGroupByHost = false.
        final groupToggle = find.byKey(const Key('peers-group-host-btn'));
        expect(tester.getSize(groupToggle).height, greaterThanOrEqualTo(48));
        await tester.tap(groupToggle);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('peers-host-header-host-mac')), findsNothing);
        expect(find.byKey(const ValueKey('peer-card-bot1')), findsOneWidget);

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool('peers_bridge.peersGroupByHost'), isFalse);
      },
    );

    testWidgets('hides offline check button when all bots are online', (tester) async {
      final harness = _R4ShellHarness(allOnline: true);
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: PeersTab(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('peers-refresh-offline-btn')), findsNothing);
    });
  });

  group('Issue #45 — PeersTab Host Group Inline Sub-Bots & CLI 1-Tap Add (Web Topology Parity)', () {
    testWidgets(
      'renders unregistered host_agents + installed_clis inside the host group with 등록 M/N and CLI K pills',
      (tester) async {
        final harness = _R4ShellHarness(allOnline: false);
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        for (final mode in [ThemeMode.light, ThemeMode.dark]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: mode,
              home: ListenableBuilder(
                listenable: controller,
                builder: (_, _) => PeersTab(controller: controller),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final scrollable = find.byType(Scrollable).first;

          // Header summary pills: 1 of 3 discovered agents registered + 2 CLIs.
          final agentsPill = find.byKey(
            const ValueKey('peers-host-agents-pill-host-mac'),
          );
          await tester.scrollUntilVisible(
            agentsPill,
            120,
            scrollable: scrollable,
          );
          await tester.pumpAndSettle();
          expect(agentsPill, findsOneWidget);
          final registeredCount = controller.childPeersOf('host-mac').length;
          expect(
            tester
                .widget<Text>(
                  find.descendant(of: agentsPill, matching: find.byType(Text)),
                )
                .data,
            'Reg $registeredCount/3',
          );
          final cliPill = find.byKey(
            const ValueKey('peers-host-cli-pill-host-mac'),
          );
          expect(cliPill, findsOneWidget);
          expect(
            tester
                .widget<Text>(
                  find.descendant(of: cliPill, matching: find.byType(Text)),
                )
                .data,
            'CLI 2',
          );

          // Unregistered agents render inline with 1-tap register buttons;
          // already-registered 'agent1' is never offered again.
          final registerBeta = find.byKey(
            const ValueKey('peers-host-agent-register-host-mac-agent2'),
          );
          await tester.scrollUntilVisible(
            registerBeta,
            140,
            scrollable: scrollable,
          );
          await tester.pumpAndSettle();
          expect(registerBeta, findsOneWidget);
          expect(
            find.byKey(
              const ValueKey('peers-host-agent-register-host-mac-agent3'),
            ),
            findsOneWidget,
          );
          expect(
            find.byKey(
              const ValueKey('peers-host-agent-register-host-mac-agent1'),
            ),
            findsNothing,
          );

          // Installed CLIs 1-tap add chips are rendered inline too.
          expect(
            find.byKey(const ValueKey('peers-host-cli-add-host-mac-claude')),
            findsOneWidget,
          );

          expect(tester.takeException(), isNull, reason: 'inline host group in $mode');
        }

        // 1-tap 등록 + 1-tap CLI add (single pass on the final tree).
        final scrollable = find.byType(Scrollable).first;
        final registerBeta = find.byKey(
          const ValueKey('peers-host-agent-register-host-mac-agent2'),
        );
        await tester.scrollUntilVisible(
          registerBeta,
          -140,
          scrollable: scrollable,
        );
        await tester.pumpAndSettle();
        expect(registerBeta, findsOneWidget);

        final beforeFetches = harness.snapshotFetchCount;
        await tester.tap(registerBeta);
        await tester.pumpAndSettle();
        expect(harness.createdPeers, hasLength(1));
        expect(harness.createdPeers.single['host_id'], 'host-mac');
        expect(harness.createdPeers.single['agent_id'], 'agent2');
        expect(harness.createdPeers.single['kind'], 'openbot');
        expect(harness.createdPeers.single['alias'], 'MacStudio-Host-Beta-Agent');
        expect(harness.snapshotFetchCount, greaterThan(beforeFetches));
        expect(
          find.byKey(
            const ValueKey('peers-host-agent-register-host-mac-agent2'),
          ),
          findsNothing,
        );

        // Installed CLIs 1-tap add keeps existing daemons intact.
        final claudeChip = find.byKey(
          const ValueKey('peers-host-cli-add-host-mac-claude'),
        );
        await tester.scrollUntilVisible(
          claudeChip,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(claudeChip);
        await tester.pumpAndSettle();
        expect(harness.cliBotsUpdates, hasLength(1));
        final bots =
            (harness.cliBotsUpdates.single['body'] as Map)['bots'] as List;
        expect(bots, hasLength(1));
        expect((bots.single as Map)['cli'], 'claude');
        expect((bots.single as Map)['alias'], 'Claude Code-Daemon');
        expect((bots.single as Map)['cwd'], '~');
      },
    );

    testWidgets(
      'offline host shows unregistered agents without a 등록 button and hides CLI chips',
      (tester) async {
        final harness = _R4ShellHarness(allOnline: false);
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => PeersTab(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final scrollable = find.byType(Scrollable).first;
        final gpuRow = find.byKey(
          const ValueKey('peers-host-agent-row-host-gpu-gpu-agent-1'),
        );
        await tester.scrollUntilVisible(gpuRow, 160, scrollable: scrollable);
        await tester.pumpAndSettle();
        expect(gpuRow, findsOneWidget);
        expect(
          find.byKey(
            const ValueKey('peers-host-agent-register-host-gpu-gpu-agent-1'),
          ),
          findsNothing,
        );
        expect(
          find.descendant(of: gpuRow, matching: find.text('Offline')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('peers-host-cli-add-host-gpu-claude')),
          findsNothing,
        );
      },
    );
  });

  group('Issue #44 — HubController Workspace Preferences, HomeShell Default Tab & HubsTab Card', () {
    test('HubController persists defaultTab, chatDensity, soundEnabled, and hapticsEnabled across init', () async {
      SharedPreferences.setMockInitialValues({});
      final c1 = HubController(enableNotifications: false);
      await c1.init();
      expect(c1.defaultTabIndex, 0);
      expect(c1.chatDensity, 'comfortable');
      expect(c1.soundEnabled, isTrue);
      expect(c1.hapticsEnabled, isTrue);

      await c1.setDefaultTabIndex(99); // clamps to 3
      expect(c1.defaultTabIndex, 3);
      await c1.setDefaultTabIndex(2);
      expect(c1.defaultTabIndex, 2);
      await c1.setChatDensity('compact');
      await c1.setSoundEnabled(false);
      await c1.setHapticsEnabled(false);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('peers_bridge.defaultTab'), 2);
      expect(prefs.getString('peers_bridge.chatDensity'), 'compact');
      expect(prefs.getBool('peers_bridge.soundEnabled'), isFalse);
      expect(prefs.getBool('peers_bridge.hapticsEnabled'), isFalse);
      c1.dispose();

      final c2 = HubController(enableNotifications: false);
      await c2.init();
      expect(c2.defaultTabIndex, 2);
      expect(c2.chatDensity, 'compact');
      expect(c2.soundEnabled, isFalse);
      expect(c2.hapticsEnabled, isFalse);
      c2.dispose();
    });

    testWidgets(
      'HomeShell applies persisted defaultTab on startup unless overridden by initialTabIndex or notification payload',
      (tester) async {
        final harness = _R4ShellHarness();
        final controller = await harness.createController(
          initialPrefs: {'peers_bridge.defaultTab': 2},
        );
        addTearDown(controller.dispose);

        // 1) No explicit override -> opens tab 2 (Peers).
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: HomeShell(controller: controller),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
          2,
        );

        // 2) Explicit initialTabIndex overrides persisted defaultTab.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: HomeShell(controller: controller, initialTabIndex: 1),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
          1,
        );

        // 3) Pending notification payload (/board) overrides persisted defaultTab (2 -> 1).
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        NotificationService.instance.dispatchTapForTest('/board');
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: HomeShell(controller: controller),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
          1,
        );
      },
    );

    testWidgets(
      'HubsTab unified Workspace Preferences card updates all preferences with >= 48dp controls',
      (tester) async {
        final harness = _R4ShellHarness();
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          ListenableBuilder(
            listenable: controller,
            builder: (_, _) => MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: ThemeMode.dark,
              home: Scaffold(body: HubsTab(controller: controller)),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final card = find.byKey(const ValueKey('hubs-workspace-prefs-card'));
        await tester.scrollUntilVisible(
          card,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(card, findsOneWidget);

        // Default tab chips >= 48x48dp.
        for (var i = 0; i < 4; i++) {
          final chip = find.byKey(ValueKey('hubs-default-tab-$i'));
          expect(chip, findsOneWidget);
          final size = tester.getSize(chip);
          expect(size.width, greaterThanOrEqualTo(48));
          expect(size.height, greaterThanOrEqualTo(48));
        }
        await tester.tap(find.byKey(const ValueKey('hubs-default-tab-1')));
        await tester.pumpAndSettle();
        expect(controller.defaultTabIndex, 1);

        // Chat density selector >= 48dp height.
        final densitySelector = find.byKey(const ValueKey('hubs-chat-density-selector'));
        await tester.scrollUntilVisible(
          densitySelector,
          150,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(tester.getSize(densitySelector).height, greaterThanOrEqualTo(48));
        await tester.tap(find.descendant(of: densitySelector, matching: find.text('Compact')));
        await tester.pumpAndSettle();
        expect(controller.chatDensity, 'compact');

        // Consolidated font scale selector keeps R3 key & >= 48dp height.
        final fontSelector = find.byKey(const ValueKey('hubs-font-scale-selector'));
        await tester.scrollUntilVisible(
          fontSelector,
          150,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(tester.getSize(fontSelector).height, greaterThanOrEqualTo(48));
        await tester.tap(find.descendant(of: fontSelector, matching: find.text('Large')));
        await tester.pumpAndSettle();
        expect(controller.fontScale, 1.15);

        // Sound & Haptics switches >= 48dp height.
        final soundSwitch = find.byKey(const ValueKey('hubs-sound-switch'));
        final hapticsSwitch = find.byKey(const ValueKey('hubs-haptics-switch'));
        await tester.scrollUntilVisible(
          soundSwitch,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(soundSwitch);
        await tester.pumpAndSettle();
        expect(tester.getSize(soundSwitch).height, greaterThanOrEqualTo(48));
        await tester.tap(soundSwitch);
        await tester.pumpAndSettle();
        expect(controller.soundEnabled, isFalse);

        await tester.scrollUntilVisible(
          hapticsSwitch,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(hapticsSwitch);
        await tester.pumpAndSettle();
        expect(tester.getSize(hapticsSwitch).height, greaterThanOrEqualTo(48));
        await tester.tap(hapticsSwitch);
        await tester.pumpAndSettle();
        expect(controller.hapticsEnabled, isFalse);
      },
    );
  });

  group('Physical 360x640 @ TextScaler.linear(1.3) Zero-Overflow Matrix (Light & Dark)', () {
    for (final mode in [ThemeMode.dark, ThemeMode.light]) {
      testWidgets(
        'BoardTab swimlanes + checklist sheet, PeersTab host-tree, and HubsTab workspace prefs have ZERO overflow in $mode',
        (tester) async {
          tester.view.physicalSize = const Size(360, 640);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final harness = _R4ShellHarness(allOnline: false);
          final controller = await harness.createController(
            initialPrefs: {
              'peers_bridge.boardGroupBy': 'priority',
              'peers_bridge.boardAnalyticsOpen': true,
            },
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
          expect(tester.takeException(), isNull, reason: 'HomeShell in $mode');

          // 1) BoardTab with Priority swimlanes + Analytics open.
          await tester.tap(find.byIcon(Icons.view_kanban_outlined));
          await tester.pumpAndSettle();
          final boardScrollable = find.descendant(
            of: find.byType(BoardTab),
            matching: find.byType(Scrollable),
          ).last;
          await tester.scrollUntilVisible(
            find.byKey(const ValueKey('board-swimlane-header-high')),
            140,
            scrollable: boardScrollable,
          );
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('board-swimlane-header-high')), findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'BoardTab priority swimlanes in $mode');

          // Open _TaskDetailSheet and verify checklist section at 360x640 @ 1.3x.
          await tester.scrollUntilVisible(
            find.byKey(const ValueKey('task-card-tap-401')),
            140,
            scrollable: boardScrollable,
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('task-card-tap-401')));
          await tester.pumpAndSettle();
          await tester.scrollUntilVisible(
            find.byKey(const Key('task-detail-checklist-section')),
            160,
            scrollable: find.descendant(
              of: find.byKey(const ValueKey('task-detail-sheet-401')),
              matching: find.byType(Scrollable),
            ).first,
          );
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('task-detail-checklist-section')), findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'TaskDetailSheet checklist in $mode');
          Navigator.of(
            tester.element(find.byKey(const ValueKey('task-detail-sheet-401'))),
          ).pop();
          await tester.pumpAndSettle();

          // Switch BoardTab to Assignee swimlanes at 360x640 @ 1.3x.
          await tester.tap(find.byKey(const Key('board-groupby-btn')));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('board-groupby-option-assignee')));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: 'BoardTab assignee swimlanes in $mode');

          // 2) PeersTab with collapsible Host-Tree + Offline Check button.
          await tester.tap(find.byIcon(Icons.smart_toy_outlined));
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('peers-group-host-btn')), findsOneWidget);
          expect(find.byKey(const Key('peers-refresh-offline-btn')), findsOneWidget);
          await tester.scrollUntilVisible(
            find.byKey(const ValueKey('peers-host-header-host-mac')),
            160,
            scrollable: find.descendant(
              of: find.byType(PeersTab),
              matching: find.byType(Scrollable),
            ).first,
          );
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('peers-host-header-host-mac')), findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'PeersTab host-tree in $mode');

          // Inline host sub-bot rows + CLI 1-tap chips must also stay
          // overflow-free at 360x640 @ 1.3x (KO + EN).
          final peersScrollable = find.descendant(
            of: find.byType(PeersTab),
            matching: find.byType(Scrollable),
          ).first;
          final inlineRegister = find.byKey(
            const ValueKey('peers-host-agent-register-host-mac-agent2'),
          );
          await tester.scrollUntilVisible(
            inlineRegister,
            140,
            scrollable: peersScrollable,
          );
          await tester.pumpAndSettle();
          expect(inlineRegister, findsOneWidget);
          expect(
            tester.takeException(),
            isNull,
            reason: 'PeersTab inline host sub-bot rows in $mode',
          );

          final inlineCliChip = find.byKey(
            const ValueKey('peers-host-cli-add-host-mac-claude'),
          );
          await tester.scrollUntilVisible(
            inlineCliChip,
            140,
            scrollable: peersScrollable,
          );
          await tester.pumpAndSettle();
          expect(inlineCliChip, findsOneWidget);
          expect(
            tester.takeException(),
            isNull,
            reason: 'PeersTab inline CLI 1-tap chips in $mode',
          );

          // 3) HubsTab scrolled through Workspace Preferences card.
          await tester.tap(find.byIcon(Icons.hub_outlined));
          await tester.pumpAndSettle();
          final hapticsSwitch = find.byKey(const ValueKey('hubs-haptics-switch'));
          await tester.scrollUntilVisible(
            hapticsSwitch,
            180,
            scrollable: find.descendant(
              of: find.byType(HubsTab),
              matching: find.byType(Scrollable),
            ).first,
          );
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('hubs-workspace-prefs-card')), findsOneWidget);
          expect(hapticsSwitch, findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'HubsTab workspace prefs in $mode');
        },
      );
    }
  });
}
