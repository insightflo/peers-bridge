import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/main.dart';
import 'package:peers_bridge_mobile/screens/board_tab.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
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

class _R3ShellHarness {
  _R3ShellHarness() {
    tasks = <Map<String, dynamic>>[
      {
        'id': 201,
        'title': 'Migrate auth tokens',
        'description': 'Rotate service credentials',
        'status': 'queued',
        'priority': 'normal',
        'assignees': ['bot1'],
        'responded': <String>[],
        'room_id': 'direct:bot1',
        'latest_update': 'Queued for rollout',
        'created_at': '2026-12-08T01:00:00Z',
        'updated_at': '2026-12-08T01:00:00Z',
        'updates': <Map<String, dynamic>>[],
      },
      {
        'id': 202,
        'title': 'Patch dark mode contrast',
        'description': 'Verify WCAG AA badges',
        'status': 'review',
        'priority': 'high',
        'assignees': ['bot2'],
        'responded': ['bot2'],
        'room_id': 'direct:bot2',
        'latest_update': 'Ready for QA review',
        'created_at': '2026-12-08T02:00:00Z',
        'updated_at': '2026-12-08T02:00:00Z',
        'updates': <Map<String, dynamic>>[],
      },
      {
        'id': 203,
        'title': 'Build global search sheet',
        'description': 'Search rooms, messages, tasks, bots',
        'status': 'in_progress',
        'priority': 'normal',
        'assignees': ['bot1', 'bot2'],
        'responded': ['bot1'],
        'room_id': 'room-ops',
        'latest_update': 'Indexing cached messages',
        'created_at': '2026-12-08T03:00:00Z',
        'updated_at': '2026-12-08T03:00:00Z',
        'updates': <Map<String, dynamic>>[],
      },
      {
        'id': 204,
        'title': 'Publish release notes',
        'description': 'Shipped v0.7.2 notes',
        'status': 'done',
        'priority': 'low',
        'assignees': ['bot1'],
        'responded': ['bot1'],
        'room_id': 'direct:bot1',
        'latest_update': 'Published',
        'created_at': '2026-12-08T04:00:00Z',
        'updated_at': '2026-12-08T04:00:00Z',
        'updates': <Map<String, dynamic>>[],
      },
    ];
  }

  late List<Map<String, dynamic>> tasks;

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
              {
                'id': 'bot1',
                'alias': 'AlphaBot',
                'role': 'openbot',
                'status': 'online',
                'summary': 'Backend reliability agent',
              },
              {
                'id': 'bot2',
                'alias': 'BetaBot',
                'role': 'openbot',
                'status': 'online',
                'summary': 'Design & accessibility specialist',
              },
            ],
            'rooms': [
              {
                'id': 'room-ops',
                'name': 'Ops War Room',
                'members': ['bot1', 'bot2'],
                'bot_relay': false,
              },
            ],
            'recent_messages': [
              {
                'id': 801,
                'from_id': 'bot1',
                'from_alias': 'AlphaBot',
                'to_id': 'me1',
                'room_id': 'direct:bot1',
                'text': 'Quantum deployment pipeline is green',
                'sent_at': '2026-12-08T05:00:00Z',
                'delivered': false,
              },
              {
                'id': 802,
                'from_id': 'bot2',
                'from_alias': 'BetaBot',
                'to_id': 'me1',
                'room_id': 'room-ops',
                'text': 'Lighthouse contrast audit completed',
                'sent_at': '2026-12-08T05:05:00Z',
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
      if (req.method == 'GET' && path.endsWith('/api/messages')) {
        final room = req.url.queryParameters['room_id'] ?? '';
        final msgs = <Map<String, dynamic>>[
          if (room == 'direct:bot1')
            {
              'id': 801,
              'from_id': 'bot1',
              'from_alias': 'AlphaBot',
              'to_id': 'me1',
              'room_id': 'direct:bot1',
              'text': 'Quantum deployment pipeline is green',
              'sent_at': '2026-12-08T05:00:00Z',
              'delivered': true,
            },
          if (room == 'room-ops')
            {
              'id': 802,
              'from_id': 'bot2',
              'from_alias': 'BetaBot',
              'to_id': 'me1',
              'room_id': 'room-ops',
              'text': 'Lighthouse contrast audit completed',
              'sent_at': '2026-12-08T05:05:00Z',
              'delivered': true,
            },
        ];
        return http.Response(
          jsonEncode({'messages': msgs, 'has_more': false}),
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
      name: 'R3 Hub',
      url: 'https://r3.example.test',
      token: 'tok',
    );
    await controller.refresh();
    return controller;
  }
}

class _TrackingHubController extends HubController {
  _TrackingHubController({required super.clientFactory})
    : super(enableNotifications: false, defaultLanguage: AppLanguage.en);

  final List<(String, int)> recordedJumps = [];

  @override
  void setPendingJumpMessage(String roomId, int messageId) {
    recordedJumps.add((roomId, messageId));
    super.setPendingJumpMessage(roomId, messageId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Issue #30 — Global Search Bottom Sheet (HomeShell)', () {
    testWidgets(
      'AppBar global search button >=48dp opens sheet, filters rooms/messages/tasks/bots, and jumps/navigates cleanly',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final mock = MockClient((req) async {
          final path = req.url.path;
          if (path.endsWith('/api/snapshot')) {
            return http.Response(
              jsonEncode({
                'peers': [
                  {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
                  {
                    'id': 'bot1',
                    'alias': 'AlphaBot',
                    'role': 'openbot',
                    'status': 'online',
                    'summary': 'Backend reliability agent',
                  },
                  {
                    'id': 'bot2',
                    'alias': 'BetaBot',
                    'role': 'openbot',
                    'status': 'online',
                    'summary': 'Design & accessibility specialist',
                  },
                ],
                'rooms': [
                  {
                    'id': 'room-ops',
                    'name': 'Ops War Room',
                    'members': ['bot1', 'bot2'],
                  },
                ],
                'recent_messages': [
                  {
                    'id': 801,
                    'from_id': 'bot1',
                    'from_alias': 'AlphaBot',
                    'to_id': 'me1',
                    'room_id': 'direct:bot1',
                    'text': 'Quantum deployment pipeline is green',
                    'sent_at': '2026-12-08T05:00:00Z',
                    'delivered': true,
                  },
                  {
                    'id': 802,
                    'from_id': 'bot2',
                    'from_alias': 'BetaBot',
                    'to_id': 'me1',
                    'room_id': 'room-ops',
                    'text': 'Lighthouse contrast audit completed',
                    'sent_at': '2026-12-08T05:05:00Z',
                    'delivered': true,
                  },
                ],
                'tasks': [
                  {
                    'id': 201,
                    'title': 'Migrate auth tokens',
                    'status': 'queued',
                    'priority': 'normal',
                    'assignees': ['bot1'],
                  },
                ],
                'task_counts': {'queued': 1, 'in_progress': 0, 'review': 0, 'done': 0},
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (req.method == 'GET' && path.endsWith('/api/messages')) {
            return http.Response(
              jsonEncode({'messages': [], 'has_more': false}),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response('{}', 200, headers: {'content-type': 'application/json'});
        });

        final controller = _TrackingHubController(
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: mock,
          ),
        );
        await controller.init();
        await controller.addAndActivateHub(
          name: 'R3 Hub',
          url: 'https://r3.example.test',
          token: 'tok',
        );
        await controller.refresh();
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

        final searchBtn = find.byKey(const Key('home-global-search-btn'));
        expect(searchBtn, findsOneWidget);
        final btnSize = tester.getSize(searchBtn);
        expect(btnSize.width, greaterThanOrEqualTo(48));
        expect(btnSize.height, greaterThanOrEqualTo(48));

        // 1) Open global search & search for a cached message -> message hit calls setPendingJumpMessage and opens ChatRoomScreen.
        await tester.tap(searchBtn);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('global-search-sheet')), findsOneWidget);
        for (final keyId in const ['all', 'rooms', 'messages', 'tasks', 'bots']) {
          final chipFinder = find.byKey(ValueKey('global-search-filter-$keyId'));
          expect(chipFinder, findsOneWidget);
          final chipSize = tester.getSize(chipFinder);
          expect(
            chipSize.width,
            greaterThanOrEqualTo(48.0),
            reason: 'global-search-filter-$keyId width < 48dp',
          );
          expect(
            chipSize.height,
            greaterThanOrEqualTo(48.0),
            reason: 'global-search-filter-$keyId height < 48dp',
          );
        }

        await tester.enterText(find.byKey(const Key('global-search-input')), 'Quantum');
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('global-search-filter-messages')));
        await tester.pumpAndSettle();

        final msgHit = find.byKey(const ValueKey('global-search-msg-direct:bot1-801'));
        expect(msgHit, findsOneWidget);
        await tester.tap(msgHit);
        await tester.pumpAndSettle();

        expect(controller.recordedJumps, contains(('direct:bot1', 801)));
        expect(find.byType(ChatRoomScreen), findsOneWidget);
        final openedChat = tester.widget<ChatRoomScreen>(find.byType(ChatRoomScreen));
        expect(openedChat.roomId, 'direct:bot1');

        // Navigate back to HomeShell.
        Navigator.of(tester.element(find.byType(ChatRoomScreen))).pop();
        await tester.pumpAndSettle();

        // 2) Tapping a room hit opens ChatRoomScreen for that room.
        await tester.tap(searchBtn);
        await tester.pumpAndSettle();
        await tester.enterText(find.byKey(const Key('global-search-input')), 'War Room');
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('global-search-filter-rooms')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('global-search-room-room-ops')));
        await tester.pumpAndSettle();

        expect(find.byType(ChatRoomScreen), findsOneWidget);
        expect(
          tester.widget<ChatRoomScreen>(find.byType(ChatRoomScreen)).roomId,
          'room-ops',
        );
        Navigator.of(tester.element(find.byType(ChatRoomScreen))).pop();
        await tester.pumpAndSettle();

        // 3) Tapping a peer/bot hit opens direct:<peer.id>.
        await tester.tap(searchBtn);
        await tester.pumpAndSettle();
        await tester.enterText(find.byKey(const Key('global-search-input')), 'BetaBot');
        await tester.pumpAndSettle();
        final botsChip = find.byKey(const ValueKey('global-search-filter-bots'));
        await tester.ensureVisible(botsChip);
        await tester.pumpAndSettle();
        await tester.tap(botsChip);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('global-search-bot-bot2')));
        await tester.pumpAndSettle();

        expect(find.byType(ChatRoomScreen), findsOneWidget);
        expect(
          tester.widget<ChatRoomScreen>(find.byType(ChatRoomScreen)).roomId,
          'direct:bot2',
        );
        Navigator.of(tester.element(find.byType(ChatRoomScreen))).pop();
        await tester.pumpAndSettle();

        // 4) Tapping a task hit switches HomeShell to Board tab.
        await tester.tap(searchBtn);
        await tester.pumpAndSettle();
        await tester.enterText(find.byKey(const Key('global-search-input')), 'Migrate auth');
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('global-search-filter-tasks')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('global-search-task-201')));
        await tester.pumpAndSettle();

        final navBar = tester.widget<NavigationBar>(find.byType(NavigationBar));
        expect(navBar.selectedIndex, 1);
      },
    );
  });

  group('Issue #31 — BoardTab Analytics, Workload Filter & Markdown Export', () {
    testWidgets(
      'computes KPIs, persists collapse state, filters by workload chip, and exports Markdown checklist to clipboard',
      (tester) async {
        final harness = _R3ShellHarness();
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        String? copiedClipboardText;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            final args = call.arguments as Map<dynamic, dynamic>;
            copiedClipboardText = args['text']?.toString();
            return null;
          }
          if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{'text': copiedClipboardText};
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
            home: BoardTab(controller: controller),
          ),
        );
        await tester.pumpAndSettle();

        // Analytics card present with completion % (1/4 = 25%) and 1 High alert.
        expect(find.byKey(const Key('board-analytics-card')), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(const Key('board-analytics-completion-pct'))).data,
          '25%',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('board-analytics-high-count'))).data,
          contains('1'),
        );

        // Expand analytics card and verify persistence in SharedPreferences.
        expect(find.byKey(const Key('board-analytics-status-bar')), findsNothing);
        await tester.tap(find.byKey(const Key('board-analytics-toggle')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('board-analytics-status-bar')), findsOneWidget);

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool('peers_bridge.boardAnalyticsOpen'), isTrue);

        // Verify tappable workload chips have >= 48dp touch targets and filter BoardTab by assignee.
        for (final botId in const ['bot1', 'bot2']) {
          final chipFinder = find.byKey(ValueKey('board-workload-chip-$botId'));
          expect(chipFinder, findsOneWidget);
          final chipSize = tester.getSize(chipFinder);
          expect(chipSize.width, greaterThanOrEqualTo(48.0));
          expect(chipSize.height, greaterThanOrEqualTo(48.0));
        }
        final bot2Chip = find.byKey(const ValueKey('board-workload-chip-bot2'));
        await tester.tap(bot2Chip);
        await tester.pumpAndSettle();

        // bot2 is assigned to #202 and #203; #201 and #204 should be filtered out.
        expect(find.byKey(const ValueKey('task-card-202')), findsOneWidget);
        expect(find.byKey(const ValueKey('task-card-203')), findsOneWidget);
        expect(find.byKey(const ValueKey('task-card-201')), findsNothing);
        expect(find.byKey(const ValueKey('task-card-204')), findsNothing);

        // Export Markdown button >= 48x48 copies only currently filtered tasks.
        final exportBtn = find.byKey(const Key('board-export-md-btn'));
        expect(exportBtn, findsOneWidget);
        final exportSize = tester.getSize(exportBtn);
        expect(exportSize.width, greaterThanOrEqualTo(48));
        expect(exportSize.height, greaterThanOrEqualTo(48));

        await tester.tap(exportBtn);
        await tester.pumpAndSettle();

        expect(copiedClipboardText, isNotNull);
        expect(copiedClipboardText, contains('- [ ] [HIGH] #202 Patch dark mode contrast'));
        expect(copiedClipboardText, contains('@BetaBot'));
        expect(copiedClipboardText, contains('- [ ] [NORMAL] #203 Build global search sheet'));
        expect(copiedClipboardText, isNot(contains('#201')));
        expect(find.byType(SnackBar), findsOneWidget);

        // Untoggle workload chip -> all 4 tasks visible, exporting includes `- [x]` done task #204.
        await tester.tap(bot2Chip);
        await tester.pumpAndSettle();
        await tester.tap(exportBtn);
        await tester.pumpAndSettle();

        expect(copiedClipboardText, contains('- [x] [LOW] #204 Publish release notes'));
      },
    );

    testWidgets('restores persisted boardAnalyticsOpen=true on mount', (tester) async {
      final harness = _R3ShellHarness();
      final controller = await harness.createController(
        initialPrefs: {'peers_bridge.boardAnalyticsOpen': true},
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          darkTheme: buildDarkTheme(),
          themeMode: ThemeMode.light,
          home: BoardTab(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('board-analytics-status-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('board-workload-chip-bot1')), findsOneWidget);
    });
  });

  group('Issue #32 — WCAG AA Contrast Repair & Font-Size Scale Preference', () {
    test('mathematical WCAG AA >= 4.5:1 for dark/light FABs, unread badges & nav badges', () {
      final darkTheme = buildDarkTheme();
      final lightTheme = buildLightTheme();

      // Dark FAB: AppColors.darkBg on AppColors.teal
      final darkFabBg = darkTheme.floatingActionButtonTheme.backgroundColor!;
      final darkFabFg = darkTheme.floatingActionButtonTheme.foregroundColor!;
      expect(darkFabBg, AppColors.teal);
      expect(darkFabFg, AppColors.darkBg);
      expect(_contrastRatio(darkFabFg, darkFabBg), greaterThanOrEqualTo(10.0));

      // Light FAB: Colors.white on AppColors.chatUnreadLight
      final lightFabBg = lightTheme.floatingActionButtonTheme.backgroundColor!;
      final lightFabFg = lightTheme.floatingActionButtonTheme.foregroundColor!;
      expect(lightFabBg, AppColors.chatUnreadLight);
      expect(lightFabFg, Colors.white);
      expect(_contrastRatio(lightFabFg, lightFabBg), greaterThanOrEqualTo(4.5));

      // Dark & Light Unread Badges
      expect(
        _contrastRatio(AppColors.unreadBadgeDarkFg, AppColors.unreadBadgeDarkBg),
        greaterThanOrEqualTo(7.5),
      );
      expect(
        _contrastRatio(Colors.white, AppColors.roseLightText),
        greaterThanOrEqualTo(6.0),
      );

      // NavigationBar Bots Badge (dark emerald + darkBg, light emeraldLightText + white)
      expect(
        _contrastRatio(AppColors.darkBg, AppColors.emerald),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(Colors.white, AppColors.emeraldLightText),
        greaterThanOrEqualTo(4.5),
      );
    });

    testWidgets(
      'ChatsTab unread badge and HomeShell NavigationBar badges render WCAG AA >= 4.5:1 in dark & light themes',
      (tester) async {
        final harness = _R3ShellHarness();
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        for (final mode in [ThemeMode.dark, ThemeMode.light]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: mode,
              home: HomeShell(controller: controller),
            ),
          );
          await tester.pumpAndSettle();

          // Verify unread pill in ChatsTab has WCAG AA contrast >= 4.5:1.
          final badgeFinder = find.byKey(const ValueKey('chat-unread-badge-direct:bot1'));
          expect(badgeFinder, findsOneWidget);
          final badgeContainer = tester.widget<Container>(badgeFinder);
          final badgeBg = (badgeContainer.decoration! as BoxDecoration).color!;
          final badgeText = tester.widget<Text>(
            find.descendant(of: badgeFinder, matching: find.byType(Text)),
          );
          final badgeFg = badgeText.style!.color!;
          expect(
            _contrastRatio(badgeFg, badgeBg),
            greaterThanOrEqualTo(4.5),
            reason: 'ChatsTab unread badge failed WCAG AA in $mode',
          );

          // Verify every NavigationBar Badge sets explicit textColor & backgroundColor >= 4.5:1.
          final navBadges = tester.widgetList<Badge>(
            find.descendant(
              of: find.byType(NavigationBar),
              matching: find.byType(Badge),
            ),
          );
          expect(navBadges, isNotEmpty);
          for (final b in navBadges) {
            expect(b.backgroundColor, isNotNull);
            expect(b.textColor, isNotNull);
            expect(
              _contrastRatio(b.textColor!, b.backgroundColor!),
              greaterThanOrEqualTo(4.5),
              reason: 'NavigationBar Badge failed WCAG AA in $mode',
            );
          }
        }
      },
    );

    test('HubController.setFontScale clamps 0.9..1.15 and persists across init', () async {
      SharedPreferences.setMockInitialValues({});
      final c1 = HubController(enableNotifications: false);
      await c1.init();
      expect(c1.fontScale, 1.0);

      await c1.setFontScale(0.5);
      expect(c1.fontScale, 0.9);
      await c1.setFontScale(2.0);
      expect(c1.fontScale, 1.15);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble('peers_bridge.fontScale'), 1.15);
      c1.dispose();

      final c2 = HubController(enableNotifications: false);
      await c2.init();
      expect(c2.fontScale, 1.15);
      c2.dispose();
    });

    testWidgets(
      'PeersBridgeApp leaves MediaQuery textScaler untouched at fontScale=1.0 and multiplies cleanly when != 1.0',
      (tester) async {
        final harness = _R3ShellHarness();
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
            child: PeersBridgeApp(controller: controller),
          ),
        );
        await tester.pumpAndSettle();

        final shellCtx1 = tester.element(find.byType(HomeShell));
        expect(
          MediaQuery.textScalerOf(shellCtx1).scale(1.0),
          closeTo(1.3, 0.001),
        );

        await controller.setFontScale(1.15);
        await tester.pumpAndSettle();

        final shellCtx2 = tester.element(find.byType(HomeShell));
        expect(
          MediaQuery.textScalerOf(shellCtx2).scale(1.0),
          closeTo(1.3 * 1.15, 0.001),
        );

        // Large OS accessibility scale (2.0) multiplies purely without artificial 2.0 clamp.
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
            child: PeersBridgeApp(controller: controller),
          ),
        );
        await tester.pumpAndSettle();

        final shellCtx3 = tester.element(find.byType(HomeShell));
        expect(
          MediaQuery.textScalerOf(shellCtx3).scale(1.0),
          closeTo(2.0 * 1.15, 0.001),
        );

        // Small OS scale (0.9) * 0.9 also multiplies purely without artificial 0.85 clamp.
        await controller.setFontScale(0.9);
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(0.9)),
            child: PeersBridgeApp(controller: controller),
          ),
        );
        await tester.pumpAndSettle();

        final shellCtx4 = tester.element(find.byType(HomeShell));
        expect(
          MediaQuery.textScalerOf(shellCtx4).scale(1.0),
          closeTo(0.9 * 0.9, 0.001),
        );

        // Resetting fontScale to 1.0 returns to exact ambient no-op.
        await controller.setFontScale(1.0);
        await tester.pumpAndSettle();

        final shellCtx5 = tester.element(find.byType(HomeShell));
        expect(
          MediaQuery.textScalerOf(shellCtx5).scale(1.0),
          closeTo(0.9, 0.001),
        );
      },
    );

    testWidgets('HubsTab font-scale selector updates controller & persists', (tester) async {
      final harness = _R3ShellHarness();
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

      final selector = find.byKey(const ValueKey('hubs-font-scale-selector'));
      await tester.scrollUntilVisible(selector, 200, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();

      expect(selector, findsOneWidget);
      expect(tester.getSize(selector).height, greaterThanOrEqualTo(48));

      await tester.tap(find.descendant(of: selector, matching: find.text('Large')));
      await tester.pumpAndSettle();
      expect(controller.fontScale, 1.15);
      expect(find.text('115%'), findsOneWidget);

      await tester.tap(find.descendant(of: selector, matching: find.text('Small')));
      await tester.pumpAndSettle();
      expect(controller.fontScale, 0.9);
      expect(find.text('90%'), findsOneWidget);
    });
  });

  group('Physical 360x640 @ textScaler 1.3 Zero-Overflow Matrix (Light & Dark)', () {
    for (final mode in [ThemeMode.dark, ThemeMode.light]) {
      testWidgets(
        'HomeShell + GlobalSearchSheet + BoardTab(analytics open) + HubsTab(font scale) have zero overflow in $mode',
        (tester) async {
          tester.view.physicalSize = const Size(360, 640);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final harness = _R3ShellHarness();
          final controller = await harness.createController(
            initialPrefs: {'peers_bridge.boardAnalyticsOpen': true},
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

          // 1) HomeShell + ChatsTab
          expect(find.byType(ChatsTab), findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'step 1 ChatsTab');

          // 2) Open Global Search bottom sheet
          await tester.tap(find.byKey(const Key('home-global-search-btn')));
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('global-search-sheet')), findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'step 2 GlobalSearchSheet');
          await tester.tap(find.byKey(const Key('global-search-close-btn')));
          await tester.pumpAndSettle();

          // 3) Switch to BoardTab with Analytics card expanded
          await tester.tap(find.byIcon(Icons.view_kanban_outlined));
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('board-analytics-card')), findsOneWidget);
          expect(find.byKey(const Key('board-analytics-status-bar')), findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'step 3 BoardTab');

          // 4) Switch to HubsTab & scroll to Font Size SegmentedButton
          await tester.tap(find.byIcon(Icons.hub_outlined));
          await tester.pumpAndSettle();
          final fontSelector = find.byKey(const ValueKey('hubs-font-scale-selector'));
          await tester.scrollUntilVisible(
            fontSelector,
            180,
            scrollable: find.descendant(
              of: find.byType(HubsTab),
              matching: find.byType(Scrollable),
            ).first,
          );
          await tester.pumpAndSettle();
          expect(fontSelector, findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'step 4 HubsTab');
        },
      );
    }
  });
}
