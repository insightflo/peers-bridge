import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/screens/board_tab.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/app_sheet.dart';
import 'package:peers_bridge_mobile/widgets/kubai_icon.dart';
import 'package:peers_bridge_mobile/widgets/kubai_menu.dart';

class _KubaiTestHarness {
  _KubaiTestHarness() {
    final now = DateTime.now().toUtc();
    final recentIso = now.subtract(const Duration(minutes: 5)).toIso8601String();
    peers = <Map<String, dynamic>>[
      {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
      {
        'id': 'bot1',
        'alias': 'AlphaBot',
        'role': 'openbot',
        'status': 'online',
        'activity': 'idle',
        'summary': 'Backend agent',
      },
      {
        'id': 'bot2',
        'alias': 'BetaBot',
        'role': 'openbot',
        'status': 'offline',
        'activity': 'idle',
        'summary': 'QA agent',
        'has_wake_hook': true,
      },
    ];
    rooms = <Map<String, dynamic>>[
      {
        'id': 'grp:ops',
        'name': 'Ops War Room',
        'members': ['bot1', 'bot2'],
      },
    ];
    tasks = <Map<String, dynamic>>[
      {
        'id': 801,
        'title': 'Verify Kubai duotone icons',
        'description': 'Audit mobile icon surfaces',
        'status': 'in_progress',
        'priority': 'high',
        'assignees': ['bot1'],
        'responded': ['bot1'],
        'room_id': 'direct:bot1',
        'latest_update': 'Working',
        'created_at': recentIso,
        'updated_at': recentIso,
        'updates': [
          {'by': 'AlphaBot', 'text': 'Icon painter verified', 'at': recentIso},
        ],
      },
      {
        'id': 802,
        'title': 'Check unified card menus',
        'description': 'Touch targets >= 48dp',
        'status': 'review',
        'priority': 'normal',
        'assignees': ['bot2'],
        'responded': ['bot2'],
        'room_id': 'grp:ops',
        'latest_update': 'Ready for review',
        'created_at': recentIso,
        'updated_at': recentIso,
        'updates': <Map<String, dynamic>>[],
      },
    ];
    approvals = <Map<String, dynamic>>[
      {
        'id': 901,
        'requester_id': 'bot1',
        'requester_alias': 'AlphaBot',
        'target_human_id': 'me1',
        'source_room_id': 'direct:bot1',
        'source_message_id': 1001,
        'title': 'Deploy Kubai UI',
        'summary': 'Global icons + menus',
        'status': 'pending',
        'created_at': recentIso,
      },
    ];
    recentMessages = <Map<String, dynamic>>[
      {
        'id': 1001,
        'from_id': 'bot1',
        'from_alias': 'AlphaBot',
        'to_id': 'me1',
        'room_id': 'direct:bot1',
        'text': 'Kubai duotone icon pass ready',
        'sent_at': recentIso,
        'delivered': false,
      },
      {
        'id': 1002,
        'from_id': 'bot1',
        'from_alias': 'AlphaBot',
        'to_id': 'me1',
        'room_id': 'grp:ops',
        'text': 'Ops room ping',
        'sent_at': recentIso,
        'delivered': true,
      },
    ];
  }

  late List<Map<String, dynamic>> peers;
  late List<Map<String, dynamic>> rooms;
  late List<Map<String, dynamic>> tasks;
  late List<Map<String, dynamic>> approvals;
  late List<Map<String, dynamic>> recentMessages;

  MockClient buildMockClient() {
    return MockClient((req) async {
      final path = req.url.path;
      if (req.method == 'GET' && path.endsWith('/api/snapshot')) {
        return http.Response(
          jsonEncode({
            'peers': peers,
            'rooms': rooms,
            'recent_messages': recentMessages,
            'tasks': tasks,
            'task_counts': {
              'queued': 0,
              'in_progress': 1,
              'review': 1,
              'done': 0,
            },
            'approvals': approvals,
            'pending_approvals_count': approvals.length,
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'GET' && path.endsWith('/api/messages')) {
        return http.Response(
          jsonEncode({'messages': recentMessages}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'GET' && path.endsWith('/api/voice/status')) {
        return http.Response(
          jsonEncode({'available': false}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response(
        jsonEncode({'ok': true}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
  }

  Future<HubController> createController({
    AppLanguage lang = AppLanguage.en,
  }) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'peers_bridge.hubs.v1': jsonEncode([
        {
          'id': 'hub1',
          'name': 'Main Hub',
          'url': 'https://hub.example.test',
          'token': 'tok-123',
        },
        {
          'id': 'hub2',
          'name': 'Staging Hub',
          'url': 'https://staging.example.test',
          'token': 'tok-456',
        },
      ]),
      'peers_bridge.active_hub_id.v1': 'hub1',
    });
    final mockHttp = buildMockClient();
    final controller = HubController(
      enableNotifications: false,
      defaultLanguage: lang,
      maxReconnectAttempts: 0,
      reconnectDelays: const [Duration(milliseconds: 10)],
      clientFactory: (hub) => HubApiClient(
        baseUrl: hub.url,
        token: hub.token,
        httpClient: mockHttp,
      ),
    );
    await controller.init();
    return controller;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('KubaiDuoIcon pure-Dart CustomPainter engine', () {
    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      testWidgets(
        'renders all ${KubaiIconName.values.length} icons cleanly in $mode (inactive & active)',
        (tester) async {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: mode,
              home: Scaffold(
                body: SingleChildScrollView(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final name in KubaiIconName.values) ...[
                        KubaiDuoIcon(name, size: 22),
                        KubaiDuoIcon(name, size: 22, active: true),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(
            find.byType(KubaiDuoIcon),
            findsNWidgets(KubaiIconName.values.length * 2),
          );
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets('respects MediaQuery.disableAnimationsOf without AnimatedScale', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: const MediaQuery(
            data: MediaQueryData(disableAnimations: true),
            child: Scaffold(
              body: Center(
                child: KubaiDuoIcon(
                  KubaiIconName.bolt,
                  size: 24,
                  active: true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(KubaiDuoIcon), findsOneWidget);
      expect(find.byType(AnimatedScale), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('KubaiMenuCard, KubaiMenuRow & KubaiTabStrip', () {
    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      testWidgets(
        'enforces >=48dp touch height and zero overflow at 360x640 @ 1.3x in $mode',
        (tester) async {
          tester.view.physicalSize = const Size(360, 640);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          var selectedTab = 'all';
          var tappedRow = false;

          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: mode,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: child!,
              ),
              home: StatefulBuilder(
                builder: (context, setState) => Scaffold(
                  body: SingleChildScrollView(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        KubaiTabStrip<String>(
                          selectedValue: selectedTab,
                          onChanged: (v) => setState(() => selectedTab = v),
                          items: const [
                            KubaiTabItem(
                              itemKey: ValueKey('tab-all'),
                              value: 'all',
                              label: 'All Rooms',
                              icon: KubaiIconName.chat,
                              badgeCount: 12,
                            ),
                            KubaiTabItem(
                              itemKey: ValueKey('tab-board'),
                              value: 'board',
                              label: 'Board Tasks',
                              icon: KubaiIconName.board,
                              badgeCount: 4,
                            ),
                            KubaiTabItem(
                              itemKey: ValueKey('tab-bots'),
                              value: 'bots',
                              label: 'Online Bots',
                              icon: KubaiIconName.bot,
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        KubaiMenuCard(
                          key: const ValueKey('test-menu-card'),
                          title: 'Quick Controls',
                          titleIcon: KubaiIconName.tune,
                          subtitle: 'Unified Kubai floating card menu',
                          useSheetSafeArea: true,
                          children: [
                            KubaiMenuRow(
                              key: const ValueKey('test-menu-row-1'),
                              icon: KubaiIconName.bell,
                              label: 'Notifications and priority alert rules',
                              subtitle: 'Configure quiet hours and sound',
                              selected: true,
                              onTap: () => setState(() => tappedRow = true),
                            ),
                            KubaiMenuRow(
                              key: const ValueKey('test-menu-row-2'),
                              icon: KubaiIconName.trash,
                              label: 'Remove item permanently',
                              destructive: true,
                              onTap: () {},
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byType(AppSheetSafeArea), findsOneWidget);
          final row1Size = tester.getSize(
            find.byKey(const ValueKey('test-menu-row-1')),
          );
          final row2Size = tester.getSize(
            find.byKey(const ValueKey('test-menu-row-2')),
          );
          expect(row1Size.height, greaterThanOrEqualTo(48));
          expect(row2Size.height, greaterThanOrEqualTo(48));

          await tester.tap(find.byKey(const ValueKey('test-menu-row-1')));
          await tester.pumpAndSettle();
          expect(tappedRow, isTrue);

          await tester.ensureVisible(find.byKey(const ValueKey('tab-board')));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('tab-board')));
          await tester.pumpAndSettle();
          expect(selectedTab, 'board');
          expect(tester.takeException(), isNull);
        },
      );
    }
  });

  group('Global screen migrations (HomeShell, ChatRoom, Board, Peers, Chats, Hubs)', () {
    testWidgets(
      'HomeShell renders KubaiDuoIcon in AppBar & NavigationBar + KubaiMenuCard in sheets at 360x640 @ 1.3x',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final harness = _KubaiTestHarness();
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.3),
              ),
              child: child!,
            ),
            home: HomeShell(controller: controller),
          ),
        );
        await tester.pumpAndSettle();

        // AppBar + NavigationBar use KubaiDuoIcon
        expect(
          find.descendant(
            of: find.byType(AppBar),
            matching: find.byType(KubaiDuoIcon),
          ),
          findsWidgets,
        );
        expect(
          find.descendant(
            of: find.byType(NavigationBar),
            matching: find.byType(KubaiDuoIcon),
          ),
          findsWidgets,
        );

        // Today Brief sheet uses KubaiSheetHeader + KubaiMenuCard
        await tester.tap(find.byKey(const ValueKey('home-today-brief-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('today-brief-sheet')), findsOneWidget);
        expect(find.byType(KubaiSheetHeader), findsOneWidget);
        expect(find.byType(KubaiMenuCard), findsWidgets);
        await tester.tap(find.byKey(const ValueKey('today-brief-close-btn')));
        await tester.pumpAndSettle();

        // Command Palette sheet uses KubaiSheetHeader + KubaiMenuCard
        await tester.tap(find.byKey(const ValueKey('home-command-sheet-btn')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('command-palette-sheet')),
          findsOneWidget,
        );
        expect(find.byType(KubaiMenuCard), findsWidgets);
        await tester.tap(
          find.byKey(const ValueKey('command-palette-close-btn')),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'ChatRoomScreen overflow menu renders KubaiDuoIcon with zero emojis in EN mode',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final harness = _KubaiTestHarness();
        final controller = await harness.createController(lang: AppLanguage.en);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(
              controller: controller,
              roomId: 'direct:bot2',
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
        await tester.pumpAndSettle();

        expect(find.byType(KubaiPopupMenuRow), findsWidgets);
        expect(
          find.descendant(
            of: find.byType(KubaiPopupMenuRow),
            matching: find.byType(KubaiDuoIcon),
          ),
          findsWidgets,
        );

        // Verify none of the legacy 12 OS emojis appear in the EN overflow menu
        const forbiddenEmojis = [
          '🔔',
          '🔕',
          '🔇',
          '🔊',
          '📝',
          '🔄',
          '✏️',
          '👥',
          '🗑️',
          '🎙️',
          '🎨',
          '⚡',
          '⭐',
        ];
        final menuTexts = tester
            .widgetList<Text>(
              find.descendant(
                of: find.byType(KubaiPopupMenuRow),
                matching: find.byType(Text),
              ),
            )
            .map((t) => t.data ?? '')
            .toList();
        expect(menuTexts, isNotEmpty);
        for (final label in menuTexts) {
          for (final emoji in forbiddenEmojis) {
            expect(
              label.contains(emoji),
              isFalse,
              reason: 'Menu label "$label" should not contain emoji "$emoji"',
            );
          }
        }
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'BoardTab, PeersTab, ChatsTab, and HubsTab render Kubai controls cleanly at 360x640 @ 1.3x',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final harness = _KubaiTestHarness();
        final controller = await harness.createController(lang: AppLanguage.en);
        addTearDown(controller.dispose);

        Widget wrap(Widget child) => MaterialApp(
          theme: buildLightTheme(),
          darkTheme: buildDarkTheme(),
          themeMode: ThemeMode.light,
          builder: (context, c) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(1.3),
            ),
            child: c!,
          ),
          home: Scaffold(body: child),
        );

        // BoardTab
        await tester.pumpWidget(wrap(BoardTab(controller: controller)));
        await tester.pumpAndSettle();
        expect(find.byType(KubaiDuoIcon), findsWidgets);
        expect(find.byType(KubaiTabStrip<String>), findsOneWidget);
        expect(tester.takeException(), isNull);

        // ChatsTab
        await tester.pumpWidget(wrap(ChatsTab(controller: controller)));
        await tester.pumpAndSettle();
        expect(find.byType(KubaiTabStrip<String>), findsOneWidget);
        expect(find.byType(KubaiDuoIcon), findsWidgets);
        expect(tester.takeException(), isNull);

        // PeersTab
        await tester.pumpWidget(wrap(PeersTab(controller: controller)));
        await tester.pumpAndSettle();
        expect(find.byType(KubaiDuoIcon), findsWidgets);
        expect(tester.takeException(), isNull);

        // HubsTab
        await tester.pumpWidget(wrap(HubsTab(controller: controller)));
        await tester.pumpAndSettle();
        expect(find.byType(KubaiDuoIcon), findsWidgets);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
