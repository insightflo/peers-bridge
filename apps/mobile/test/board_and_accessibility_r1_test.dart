import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/screens/board_tab.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Issue #13 — createTask metadata payload & BoardTab quick filters/cycle', () {
    test(
      'HubController.createTask sends room_id and source_message_id when provided and omits when null',
      () async {
        SharedPreferences.setMockInitialValues({});
        final postedPayloads = <Map<String, dynamic>>[];

        final mock = MockClient((req) async {
          if (req.url.path.endsWith('/api/snapshot')) {
            return http.Response(
              jsonEncode({
                'peers': [
                  {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
                  {'id': 'bot1', 'alias': 'Builder', 'role': 'openbot', 'status': 'online'},
                ],
                'rooms': [],
                'recent_messages': [],
                'tasks': [],
                'task_counts': {},
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (req.method == 'POST' && req.url.path.endsWith('/api/tasks')) {
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            postedPayloads.add(body);
            return http.Response(
              jsonEncode({
                'id': 99,
                'title': body['title'],
                'status': 'queued',
                'priority': body['priority'] ?? 'normal',
                'assignees': body['assignees'] ?? [],
                'room_id': body['room_id'],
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
        addTearDown(controller.dispose);

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Board Hub',
        );

        // 1) With roomId & sourceMessageId
        await controller.createTask(
          title: 'Follow up on message',
          assignees: const ['bot1'],
          roomId: 'direct:bot1',
          sourceMessageId: 42,
        );
        expect(postedPayloads.length, 1);
        expect(postedPayloads.first['room_id'], 'direct:bot1');
        expect(postedPayloads.first['source_message_id'], 42);

        // 2) Without roomId & sourceMessageId (backward-compatible)
        await controller.createTask(title: 'Plain task');
        expect(postedPayloads.length, 2);
        expect(postedPayloads.last.containsKey('room_id'), isFalse);
        expect(postedPayloads.last.containsKey('source_message_id'), isFalse);
      },
    );

    testWidgets(
      'BoardTab High priority & Assignee filters and 1-tap next-status cycle button work',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final patchedStatuses = <(int, String)>[];
        final tasksData = <Map<String, dynamic>>[
          {
            'id': 1,
            'title': 'Queued High Task',
            'status': 'queued',
            'priority': 'high',
            'assignees': ['bot1'],
          },
          {
            'id': 2,
            'title': 'In Progress Task',
            'status': 'in_progress',
            'priority': 'normal',
            'assignees': ['bot2'],
          },
          {
            'id': 3,
            'title': 'Review Task',
            'status': 'review',
            'priority': 'normal',
            'assignees': ['bot1'],
          },
          {
            'id': 4,
            'title': 'Done Task',
            'status': 'done',
            'priority': 'low',
            'assignees': ['bot2'],
          },
        ];

        final mock = MockClient((req) async {
          if (req.url.path.endsWith('/api/snapshot')) {
            return http.Response(
              jsonEncode({
                'peers': [
                  {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
                  {'id': 'bot1', 'alias': 'AlphaBot', 'role': 'openbot', 'status': 'online'},
                  {'id': 'bot2', 'alias': 'BetaBot', 'role': 'openbot', 'status': 'online'},
                ],
                'rooms': [],
                'recent_messages': [],
                'tasks': tasksData,
                'task_counts': {
                  'queued': 1,
                  'in_progress': 1,
                  'review': 1,
                  'done': 1,
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (req.method == 'PATCH' && req.url.path.contains('/api/tasks/')) {
            final id = int.parse(req.url.path.split('/').last);
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            final nextStatus = body['status'] as String;
            patchedStatuses.add((id, nextStatus));
            for (final t in tasksData) {
              if (t['id'] == id) t['status'] = nextStatus;
            }
            return http.Response(
              jsonEncode(tasksData.firstWhere((t) => t['id'] == id)),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response('{}', 200, headers: {'content-type': 'application/json'});
        });

        final controller = HubController(
          enableNotifications: false,
          defaultLanguage: AppLanguage.en,
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: mock,
          ),
        );
        addTearDown(controller.dispose);

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Board Hub',
        );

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

        // High priority toggle filters to task #1 only
        await tester.tap(find.byKey(const ValueKey('board-filter-high')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('task-card-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('task-card-2')), findsNothing);

        // Turn off high priority, filter by assignee bot2
        await tester.tap(find.byKey(const ValueKey('board-filter-high')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('board-filter-assignee-bot2')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('task-card-2')), findsOneWidget);
        expect(find.byKey(const ValueKey('task-card-4')), findsOneWidget);
        expect(find.byKey(const ValueKey('task-card-1')), findsNothing);

        // Unselect bot2 -> all 4 tasks visible
        await tester.tap(find.byKey(const ValueKey('board-filter-assignee-bot2')));
        await tester.pumpAndSettle();

        // 1-tap cycle task #1: queued -> in_progress (Start)
        await tester.tap(find.byKey(const ValueKey('task-cycle-status-btn-1')));
        await tester.pumpAndSettle();
        expect(patchedStatuses.last, (1, 'in_progress'));

        // 1-tap cycle task #1 again: in_progress -> review (Review)
        await tester.tap(find.byKey(const ValueKey('task-cycle-status-btn-1')));
        await tester.pumpAndSettle();
        expect(patchedStatuses.last, (1, 'review'));

        // 1-tap cycle task #1 again: review -> done (Done)
        await tester.tap(find.byKey(const ValueKey('task-cycle-status-btn-1')));
        await tester.pumpAndSettle();
        expect(patchedStatuses.last, (1, 'done'));

        // 1-tap cycle task #1 again: done -> queued (Reopen)
        await tester.tap(find.byKey(const ValueKey('task-cycle-status-btn-1')));
        await tester.pumpAndSettle();
        expect(patchedStatuses.last, (1, 'queued'));
      },
    );
  });

  group('Issue #14 — WCAG AA contrast, 48dp hit targets & 360x640 textScale 1.3 overflow', () {
    test('amberLightText and light/dark muted & status tokens meet WCAG AA (>= 4.5:1)', () {
      // Light theme tokens on white card & light scaffold background
      expect(_contrastRatio(AppColors.amberLightText, AppColors.lightCard), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.amberLightText, AppColors.lightBg), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.roseLightText, AppColors.lightCard), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.cyanLightText, AppColors.lightCard), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.emeraldLightText, AppColors.lightCard), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.violetLightText, AppColors.lightCard), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.slateLightText, AppColors.lightCard), greaterThanOrEqualTo(4.5));

      // Muted text alphas: 0.68 on light, 0.72 on dark
      expect(
        _contrastRatio(
          AppColors.lightText.withValues(alpha: 0.68),
          AppColors.lightCard,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(
          AppColors.darkText.withValues(alpha: 0.72),
          AppColors.darkCard,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(AppColors.amber, AppColors.darkCard),
        greaterThanOrEqualTo(4.5),
      );
    });

    testWidgets('_peerIconAction has >= 48x48 dp interactive touch target', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final controller = HubController(enableNotifications: false);
      addTearDown(controller.dispose);
      await controller.init();
      await controller.enterDemoMode();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: PeersTab(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      final firstBot = controller.botPeers.first;
      final editTarget = find.byKey(ValueKey('peer-edit-${firstBot.id}'));
      expect(editTarget, findsOneWidget);
      final size = tester.getSize(editTarget);
      expect(size.width, greaterThanOrEqualTo(48.0));
      expect(size.height, greaterThanOrEqualTo(48.0));
    });

    testWidgets(
      'HomeShell, ChatsTab, PeersTab, BoardTab & CreateTaskSheet have ZERO RenderFlex overflow at 360x640 textScale 1.3 in light & dark (KO & EN)',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        for (final lang in [AppLanguage.ko, AppLanguage.en]) {
          for (final theme in [buildLightTheme(), buildDarkTheme()]) {
            SharedPreferences.setMockInitialValues({});
            final controller = HubController(
              enableNotifications: false,
              defaultLanguage: lang,
            );
            await controller.init();
            await controller.enterDemoMode();

            Widget wrapScaled(Widget child) => MaterialApp(
              theme: theme,
              builder: (ctx, w) => MediaQuery(
                data: MediaQuery.of(ctx).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: w!,
              ),
              home: child,
            );

            // 1) HomeShell (including disconnected banner when disconnected)
            await tester.pumpWidget(wrapScaled(HomeShell(controller: controller)));
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);

            // 2) ChatsTab
            await tester.pumpWidget(wrapScaled(ChatsTab(controller: controller)));
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);

            // 3) PeersTab
            await tester.pumpWidget(wrapScaled(PeersTab(controller: controller)));
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);

            // 4) BoardTab + CreateTaskSheet (priority selector Wrap)
            await tester.pumpWidget(wrapScaled(BoardTab(controller: controller)));
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);

            await tester.tap(find.byType(FloatingActionButton));
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);

            // Close sheet & clean up controller cleanly
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            controller.dispose();
          }
        }
      },
    );
  });
}
