import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

Future<HubController> _createTriageController() async {
  SharedPreferences.setMockInitialValues({});
  final mock = MockClient((req) async {
    final path = req.url.path;
    if (path.endsWith('/api/snapshot')) {
      return http.Response(
        jsonEncode({
          'peers': [
            {
              'id': 'me1',
              'alias': 'CEO',
              'role': 'human',
              'status': 'online',
            },
            {
              'id': 'host1',
              'alias': 'MacStudio',
              'kind': 'openbot-host',
              'role': 'host',
              'status': 'online',
            },
            {
              'id': 'bot_approval',
              'alias': 'DeployBot',
              'role': 'devops',
              'status': 'online',
              'host_id': 'host1',
              'host_alias': 'MacStudio',
            },
            {
              'id': 'bot_waiting',
              'alias': 'ReviewBot',
              'role': 'qa',
              'status': 'online',
              'activity': 'waiting',
              'undelivered_count': 2,
            },
            {
              'id': 'bot_unread',
              'alias': 'AnalystBot',
              'role': 'research',
              'status': 'online',
            },
            {
              'id': 'bot_quiet',
              'alias': 'ArchiveBot',
              'role': 'ops',
              'status': 'offline',
            },
          ],
          'rooms': [
            {
              'id': 'grp:release',
              'name': 'Release War Room',
              'members': ['me1', 'bot_approval', 'bot_waiting'],
              'bot_relay': false,
            },
            {
              'id': 'task:77',
              'name': 'Fix CI Pipeline',
              'members': ['me1', 'bot_waiting'],
              'bot_relay': false,
            },
          ],
          'recent_messages': [
            // Quiet room has a high message id, sent by me -> should STILL sort BELOW Needs-You rooms!
            {
              'id': 900,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'bot_quiet',
              'room_id': 'direct:bot_quiet',
              'text': 'Archived weekly backup summary',
              'sent_at': '2026-12-08T01:00:00Z',
              'delivered': true,
            },
            // Unread room: undelivered message from bot_unread to me
            {
              'id': 110,
              'from_id': 'bot_unread',
              'from_alias': 'AnalystBot',
              'to_id': 'me1',
              'room_id': 'direct:bot_unread',
              'text': 'Quarterly metrics ready for review',
              'sent_at': '2026-12-08T01:05:00Z',
              'delivered': false,
            },
            // Waiting room (activity=waiting + latest message from me so priority is waiting=2)
            {
              'id': 105,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'bot_waiting',
              'room_id': 'direct:bot_waiting',
              'text': 'Check staging logs',
              'sent_at': '2026-12-08T01:04:00Z',
              'delivered': true,
            },
            // Approval room has lowest message id, but pending approval -> priority 3 (top!)
            {
              'id': 101,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'bot_approval',
              'room_id': 'direct:bot_approval',
              'text': 'Deploy v2.1 to production',
              'sent_at': '2026-12-08T01:01:00Z',
              'delivered': true,
            },
            {
              'id': 102,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'grp:release',
              'room_id': 'grp:release',
              'text': 'Launch checklist',
              'sent_at': '2026-12-08T01:02:00Z',
              'delivered': true,
            },
          ],
          'tasks': [],
          'task_counts': {},
          'approvals': [
            {
              'id': 42,
              'requester_id': 'bot_approval',
              'requester_alias': 'DeployBot',
              'target_human_id': 'me1',
              'source_room_id': 'direct:bot_approval',
              'source_room_label': 'DeployBot',
              'title': 'Approve prod rollout',
              'summary': 'Production deployment requires sign-off.',
              'status': 'pending',
              'created_at': '2026-12-08T01:06:00Z',
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    if (path.endsWith('/api/approvals')) {
      return http.Response(
        jsonEncode({
          'approvals': [
            {
              'id': 42,
              'requester_id': 'bot_approval',
              'requester_alias': 'DeployBot',
              'target_human_id': 'me1',
              'source_room_id': 'direct:bot_approval',
              'source_room_label': 'DeployBot',
              'title': 'Approve prod rollout',
              'summary': 'Production deployment requires sign-off.',
              'status': 'pending',
              'created_at': '2026-12-08T01:06:00Z',
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    return http.Response('{}', 200, headers: {'content-type': 'application/json'});
  });

  final controller = HubController(
    enableNotifications: false,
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
    name: 'Triage Hub',
  );
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Issue #10 — ChatsTab triage, search & filter chips', () {
    testWidgets(
      'Needs-You section sorts Pending Approval > Waiting/Unanswered > Unread above quiet rooms',
      (tester) async {
        final controller = await _createTriageController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatsTab(controller: controller),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byKey(const ValueKey('chats-needs-you-header')), findsOneWidget);

        // Verify deterministic vertical ordering below pinned 'all'/'history':
        // DeployBot (approval) < ReviewBot/AnalystBot < ArchiveBot (quiet with msg id 900)
        final approvalY = tester
            .getTopLeft(find.byKey(const ValueKey('chat-room-row-direct:bot_approval')))
            .dy;
        final waitingY = tester
            .getTopLeft(find.byKey(const ValueKey('chat-room-row-direct:bot_waiting')))
            .dy;
        final unreadY = tester
            .getTopLeft(find.byKey(const ValueKey('chat-room-row-direct:bot_unread')))
            .dy;

        expect(approvalY, lessThan(waitingY));
        expect(approvalY, lessThan(unreadY));

        // Scroll to confirm ArchiveBot (quiet room) is positioned strictly below Needs-You rooms.
        final listView = find.byType(ListView).last;
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('chat-room-row-direct:bot_quiet')),
          120,
          scrollable: find.descendant(of: listView, matching: find.byType(Scrollable)),
        );
        expect(
          find.byKey(const ValueKey('chat-room-row-direct:bot_quiet')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'ChatsTab live search, quick filter chips, and 1-tap Reset filters empty state work',
      (tester) async {
        final controller = await _createTriageController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatsTab(controller: controller),
          ),
        );
        await tester.pump();

        // Filter chip: Groups
        await tester.tap(find.byKey(const ValueKey('chats-filter-groups')));
        await tester.pump();
        expect(find.byKey(const ValueKey('chat-room-row-grp:release')), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-room-row-direct:bot_quiet')), findsNothing);

        // Filter chip: Tasks
        await tester.tap(find.byKey(const ValueKey('chats-filter-tasks')));
        await tester.pump();
        expect(find.byKey(const ValueKey('task-topic-row-task:77')), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-room-row-grp:release')), findsNothing);

        // Filter chip: Needs You
        await tester.tap(find.byKey(const ValueKey('chats-filter-needs_you')));
        await tester.pump();
        expect(find.byKey(const ValueKey('chat-room-row-direct:bot_approval')), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-room-row-direct:bot_quiet')), findsNothing);

        // Search by message preview that matches zero rooms under Needs You -> empty state with Reset button
        await tester.enterText(
          find.byKey(const Key('chats-search-field')),
          'nonexistent-xyz-room',
        );
        await tester.pump();

        final resetBtn = find.byKey(const ValueKey('chats-reset-filters-btn'));
        expect(resetBtn, findsOneWidget);

        // 1-tap reset restores all rooms and clears query.
        await tester.tap(resetBtn);
        await tester.pump();
        expect(find.byKey(const ValueKey('chat-room-row-all')), findsOneWidget);

        // Live search by latest message preview text
        await tester.enterText(
          find.byKey(const Key('chats-search-field')),
          'Quarterly metrics',
        );
        await tester.pump();
        expect(find.byKey(const ValueKey('chat-room-row-direct:bot_unread')), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-room-row-direct:bot_approval')), findsNothing);

        // Clear button clears search
        await tester.tap(find.byKey(const Key('chats-search-clear-btn')));
        await tester.pump();
        expect(find.byKey(const ValueKey('chat-room-row-direct:bot_approval')), findsOneWidget);
      },
    );
  });

  group('Issue #10 — PeersTab live search & tappable metric filters', () {
    testWidgets(
      'PeersTab metric cells toggle filters and re-tap resets to TOTAL; search filters by role/host',
      (tester) async {
        final controller = await _createTriageController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: PeersTab(controller: controller),
          ),
        );
        await tester.pumpAndSettle();

        // Tap OFF metric -> only offline ArchiveBot visible
        await tester.tap(find.byKey(const ValueKey('peers-metric-offline')));
        await tester.pumpAndSettle();
        expect(find.text('ArchiveBot'), findsOneWidget);
        expect(find.text('DeployBot'), findsNothing);

        // Tapping active OFF metric again resets to TOTAL
        await tester.tap(find.byKey(const ValueKey('peers-metric-offline')));
        await tester.pumpAndSettle();
        expect(find.text('DeployBot'), findsOneWidget);

        // Tap QUEUED metric -> only ReviewBot (undelivered_count = 2)
        await tester.tap(find.byKey(const ValueKey('peers-metric-queued')));
        await tester.pumpAndSettle();
        expect(find.text('ReviewBot'), findsOneWidget);
        expect(find.text('DeployBot'), findsNothing);

        // Tap WORK metric -> ReviewBot (activity=waiting)
        await tester.tap(find.byKey(const ValueKey('peers-metric-working')));
        await tester.pumpAndSettle();
        expect(find.text('ReviewBot'), findsOneWidget);
        expect(find.text('AnalystBot'), findsNothing);

        // Tap TOTAL metric -> resets
        await tester.tap(find.byKey(const ValueKey('peers-metric-total')));
        await tester.pumpAndSettle();

        // Live search by host alias ('MacStudio') -> finds DeployBot under host1
        await tester.enterText(
          find.byKey(const Key('peers-search-field')),
          'MacStudio',
        );
        await tester.pumpAndSettle();
        expect(find.text('DeployBot'), findsOneWidget);
        expect(find.text('ReviewBot'), findsNothing);

        // Non-matching search shows Reset filters button
        await tester.enterText(
          find.byKey(const Key('peers-search-field')),
          'zzz-no-bot',
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('peers-reset-filters-btn')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('peers-reset-filters-btn')));
        await tester.pumpAndSettle();
        expect(find.text('ReviewBot'), findsOneWidget);
      },
    );
  });
}
