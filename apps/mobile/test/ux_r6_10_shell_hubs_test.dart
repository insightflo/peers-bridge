import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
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

class _TrackingR6Controller extends HubController {
  _TrackingR6Controller({super.clientFactory})
    : super(
        enableNotifications: false,
        defaultLanguage: AppLanguage.en,
        maxReconnectAttempts: 0,
        reconnectDelays: const [Duration(milliseconds: 10)],
      );

  final List<(String, int)> recordedJumps = [];

  @override
  void setPendingJumpMessage(String roomId, int messageId) {
    recordedJumps.add((roomId, messageId));
    super.setPendingJumpMessage(roomId, messageId);
  }
}

class _R6ShellHarness {
  _R6ShellHarness({this.failSnapshot = false, this.holdSnapshot}) {
    final now = DateTime.now().toUtc();
    final recentIso = now.subtract(const Duration(minutes: 10)).toIso8601String();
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
      },
    ];
    rooms = <Map<String, dynamic>>[
      {
        'id': 'room-ops',
        'name': 'Ops War Room',
        'members': ['bot1', 'bot2'],
      },
    ];
    tasks = <Map<String, dynamic>>[
      {
        'id': 601,
        'title': 'Ship R10 command sheet',
        'description': 'Final mobile polish',
        'status': 'in_progress',
        'priority': 'high',
        'assignees': ['bot1'],
        'responded': ['bot1'],
        'room_id': 'direct:bot1',
        'latest_update': 'Active',
        'created_at': recentIso,
        'updated_at': recentIso,
        'updates': <Map<String, dynamic>>[],
      },
      {
        'id': 602,
        'title': 'Review dark theme badges',
        'description': 'WCAG check',
        'status': 'review',
        'priority': 'normal',
        'assignees': ['bot2'],
        'responded': ['bot2'],
        'room_id': 'room-ops',
        'latest_update': 'Ready',
        'created_at': recentIso,
        'updated_at': recentIso,
        'updates': <Map<String, dynamic>>[],
      },
    ];
    approvals = <Map<String, dynamic>>[
      {
        'id': 771,
        'requester_id': 'bot2',
        'requester_alias': 'BetaBot',
        'target_human_id': 'me1',
        'source_room_id': 'direct:bot2',
        'source_message_id': 915,
        'title': 'Approve staging release',
        'summary': 'Deploy v0.8.0 to staging',
        'status': 'pending',
        'created_at': recentIso,
      },
    ];
    recentMessages = <Map<String, dynamic>>[
      {
        'id': 911,
        'from_id': 'bot1',
        'from_alias': 'AlphaBot',
        'to_id': 'me1',
        'room_id': 'direct:bot1',
        'text': 'Unread update from AlphaBot',
        'sent_at': recentIso,
        'delivered': false,
      },
      {
        'id': 915,
        'from_id': 'bot2',
        'from_alias': 'BetaBot',
        'to_id': 'me1',
        'room_id': 'direct:bot2',
        'text': 'Waiting for release approval',
        'sent_at': recentIso,
        'delivered': false,
      },
      {
        'id': 916,
        'from_id': 'bot1',
        'from_alias': 'AlphaBot',
        'to_id': 'me1',
        'room_id': 'room-ops',
        'text': 'Ops telemetry healthy',
        'sent_at': recentIso,
        'delivered': true,
      },
    ];
  }

  bool failSnapshot;
  Completer<void>? holdSnapshot;
  late List<Map<String, dynamic>> peers;
  late List<Map<String, dynamic>> rooms;
  late List<Map<String, dynamic>> tasks;
  late List<Map<String, dynamic>> approvals;
  late List<Map<String, dynamic>> recentMessages;
  final List<Map<String, dynamic>> sentMessages = [];
  final List<Map<String, dynamic>> createdTasks = [];
  int snapshotCalls = 0;

  MockClient buildMockClient() {
    return MockClient((req) async {
      final path = req.url.path;
      if (req.method == 'GET' && path.endsWith('/api/snapshot')) {
        snapshotCalls++;
        if (holdSnapshot != null && !holdSnapshot!.isCompleted) {
          await holdSnapshot!.future;
        }
        if (failSnapshot) {
          return http.Response(
            jsonEncode({'error': 'Hub temporarily unreachable'}),
            503,
            headers: {'content-type': 'application/json'},
          );
        }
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
        final rid = req.url.queryParameters['room_id'] ?? '';
        final msgs = recentMessages
            .where((m) => m['room_id'] == rid)
            .toList();
        return http.Response(
          jsonEncode({'messages': msgs, 'has_more': false}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'POST' && path.endsWith('/api/messages')) {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        sentMessages.add(body);
        return http.Response(
          jsonEncode({'ok': true, 'id': 1200 + sentMessages.length}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'POST' && path.endsWith('/api/tasks')) {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        createdTasks.add(body);
        return http.Response(
          jsonEncode({'ok': true, 'id': 700 + createdTasks.length}),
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
  }

  Future<_TrackingR6Controller> createController({
    Map<String, Object> initialPrefs = const {},
    bool addSecondHub = false,
    bool autoConnect = true,
  }) async {
    SharedPreferences.setMockInitialValues(initialPrefs);
    final mock = buildMockClient();
    final controller = _TrackingR6Controller(
      clientFactory: (profile) => HubApiClient(
        baseUrl: profile.url,
        token: profile.token,
        httpClient: mock,
      ),
    );
    await controller.init();
    if (autoConnect) {
      await controller.addAndActivateHub(
        name: 'Primary Hub',
        url: 'https://primary.example.test',
        token: 'tok-primary',
      );
      if (addSecondHub) {
        await controller.addAndActivateHub(
          name: 'Backup Hub',
          url: 'https://backup.example.test',
          token: 'tok-backup',
        );
        // Re-select primary so Primary Hub is active first.
        final primary = controller.hubs.firstWhere(
          (h) => h.name == 'Primary Hub',
        );
        await controller.selectHub(primary.id);
      }
      if (!failSnapshot && holdSnapshot == null) {
        await controller.refresh();
      }
    }
    return controller;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('R7 #70 — HomeShell Quick Hub Switcher', () {
    testWidgets(
      'home-hub-switcher-btn >=48dp opens sheet with active badge and switches hub without leaving current tab',
      (tester) async {
        final harness = _R6ShellHarness();
        final controller = await harness.createController(addSecondHub: true);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          ListenableBuilder(
            listenable: controller,
            builder: (_, _) => MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: ThemeMode.dark,
              home: HomeShell(controller: controller, initialTabIndex: 1),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
          1,
        );

        final switcherBtn = find.byKey(const ValueKey('home-hub-switcher-btn'));
        expect(switcherBtn, findsOneWidget);
        expect(tester.getSize(switcherBtn).width, greaterThanOrEqualTo(48));
        expect(tester.getSize(switcherBtn).height, greaterThanOrEqualTo(48));

        await tester.tap(switcherBtn);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('hub-switcher-sheet')), findsOneWidget);

        final activeId = controller.activeHub!.id;
        final activeBadge = find.byKey(
          ValueKey('hub-switcher-active-badge-$activeId'),
        );
        expect(activeBadge, findsOneWidget);
        final badgeBox = tester.widget<Container>(activeBadge);
        final badgeBg = (badgeBox.decoration! as BoxDecoration).color!;
        final badgeText = tester.widget<Text>(
          find.descendant(of: activeBadge, matching: find.byType(Text)),
        );
        expect(_contrastRatio(badgeText.style!.color!, badgeBg), greaterThanOrEqualTo(4.5));

        final backupHub = controller.hubs.firstWhere(
          (h) => h.name == 'Backup Hub',
        );
        await tester.tap(find.byKey(ValueKey('hub-switcher-item-${backupHub.id}')));
        await tester.pumpAndSettle();

        expect(controller.activeHub?.id, backupHub.id);
        // Tab stays on Board (index 1).
        expect(
          tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
          1,
        );
      },
    );
  });

  group('R7 #71 — HubsTab #fragment-only Pairing Parser & Share Sheet', () {
    test('parseHubPairingFragmentUri & buildHubPairingFragmentUri enforce #fragment-only security', () {
      final built = buildHubPairingFragmentUri(
        url: 'https://hub.example.com/',
        name: 'Office Hub',
        token: 'secret-token-123',
      );
      expect(built, contains('#'));
      expect(built, isNot(contains('?token=')));
      final parsed = parseHubPairingFragmentUri(built);
      expect(parsed.ok, isTrue);
      expect(parsed.payload!.url, 'https://hub.example.com');
      expect(parsed.payload!.name, 'Office Hub');
      expect(parsed.payload!.token, 'secret-token-123');

      // Security rejection: any ?token= query param MUST be rejected.
      final badQuery = parseHubPairingFragmentUri(
        'peersbridge://pair?token=leak#url=https%3A%2F%2Fhub.example.com',
      );
      expect(badQuery.ok, isFalse);
      expect(badQuery.error, contains('?token='));

      final badUpper = parseHubPairingFragmentUri(
        'https://example.com/pair?TOKEN=leak#url=https%3A%2F%2Fhub.example.com',
      );
      expect(badUpper.ok, isFalse);

      // Missing fragment or invalid scheme rejected.
      expect(parseHubPairingFragmentUri('peersbridge://pair').ok, isFalse);
      expect(
        parseHubPairingFragmentUri('peersbridge://pair#url=javascript:alert(1)').ok,
        isFalse,
      );
    });

    testWidgets('HubsTab Import rejects ?token= and accepts #fragment; Share copies #fragment link', (tester) async {
      final harness = _R6ShellHarness();
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map)['text']?.toString();
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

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

      final importBtn = find.byKey(const ValueKey('hubs-pairing-import-btn'));
      expect(importBtn, findsOneWidget);
      expect(tester.getSize(importBtn).height, greaterThanOrEqualTo(48));

      await tester.tap(importBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('hubs-pairing-import-dialog')), findsOneWidget);

      // Paste insecure ?token= link -> error shown.
      await tester.enterText(
        find.byKey(const ValueKey('hubs-pairing-input')),
        'peersbridge://pair?token=bad#url=https://evil.example',
      );
      await tester.tap(find.byKey(const ValueKey('hubs-pairing-submit-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('hubs-pairing-error')), findsOneWidget);

      // Paste valid #fragment link -> adds & activates hub.
      final validUri = buildHubPairingFragmentUri(
        url: 'https://paired.example.test',
        name: 'Paired Hub',
        token: 'tok-paired',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hubs-pairing-input')),
        validUri,
      );
      await tester.tap(find.byKey(const ValueKey('hubs-pairing-submit-btn')));
      await tester.pumpAndSettle();
      expect(controller.activeHub?.name, 'Paired Hub');
      expect(controller.activeHub?.url, 'https://paired.example.test');

      // Open Share dialog -> include token -> copy #fragment URI.
      final shareBtn = find.byKey(const ValueKey('hubs-pairing-share-btn'));
      expect(tester.getSize(shareBtn).height, greaterThanOrEqualTo(48));
      await tester.tap(shareBtn);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('hubs-pairing-include-token-switch')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('hubs-pairing-copy-btn')));
      await tester.pumpAndSettle();

      expect(copiedText, isNotNull);
      expect(copiedText, contains('#'));
      expect(copiedText, contains('tok-paired'));
      expect(copiedText, isNot(contains('?token=')));
    });
  });

  group('R7 #72 — Guided Onboarding Checklist & Local UI Prefs JSON Backup/Restore', () {
    test('export/import strictly allowlists peers_bridge.* UI keys and blocks secrets/foreign keys', () async {
      SharedPreferences.setMockInitialValues({
        'peers_bridge.fontScale': 1.15,
        'peers_bridge.soundEnabled': false,
        'peers_bridge.hubs.v1': '[{"token":"SECRET_DO_NOT_EXPORT"}]',
        'foreign.key': 'ignore-me',
      });
      final prefs = await SharedPreferences.getInstance();
      final exported = exportAllowlistedUiPrefsJson(prefs);
      expect(exported, contains('peers_bridge.fontScale'));
      expect(exported, contains('peers_bridge.soundEnabled'));
      expect(exported, isNot(contains('SECRET_DO_NOT_EXPORT')));
      expect(exported, isNot(contains('foreign.key')));

      // Import into fresh prefs with mixed allowed + disallowed keys.
      SharedPreferences.setMockInitialValues({});
      final targetPrefs = await SharedPreferences.getInstance();
      final res = await importAllowlistedUiPrefsJson(
        targetPrefs,
        jsonEncode({
          'prefs': {
            'peers_bridge.fontScale': 0.9,
            'peers_bridge.chatDensity': 'compact',
            'peers_bridge.hubs.v1': 'HACKED',
            'evil.key': true,
          },
        }),
      );
      expect(res.ok, isTrue);
      expect(res.appliedCount, 2);
      expect(res.skippedKeys, containsAll(['peers_bridge.hubs.v1', 'evil.key']));
      expect(targetPrefs.getDouble('peers_bridge.fontScale'), 0.9);
      expect(targetPrefs.getString('peers_bridge.chatDensity'), 'compact');
      expect(targetPrefs.containsKey('peers_bridge.hubs.v1'), isFalse);
      expect(targetPrefs.containsKey('evil.key'), isFalse);

      // JSON with zero allowlisted keys returns an error.
      final badRes = await importAllowlistedUiPrefsJson(
        targetPrefs,
        jsonEncode({'evil.key': 1}),
      );
      expect(badRes.ok, isFalse);
    });

    testWidgets('HubsTab dismisses onboarding card and restores UI prefs via Import JSON dialog', (tester) async {
      final harness = _R6ShellHarness();
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.light,
            home: Scaffold(body: HubsTab(controller: controller)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Onboarding checklist visible and dismissible (>= 48x48dp).
      expect(find.byKey(const ValueKey('hubs-onboarding-card')), findsOneWidget);
      final dismissBtn = find.byKey(const ValueKey('hubs-onboarding-dismiss-btn'));
      expect(tester.getSize(dismissBtn).width, greaterThanOrEqualTo(48));
      expect(tester.getSize(dismissBtn).height, greaterThanOrEqualTo(48));
      await tester.tap(dismissBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('hubs-onboarding-card')), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('peers_bridge.onboardingDismissed'), isTrue);

      // Scroll to Backup/Restore card and import fontScale = 1.15.
      final importPrefsBtn = find.byKey(const ValueKey('hubs-prefs-import-btn'));
      await tester.scrollUntilVisible(
        importPrefsBtn,
        220,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(importPrefsBtn).height, greaterThanOrEqualTo(48));
      await tester.tap(importPrefsBtn);
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('hubs-prefs-import-input')),
        jsonEncode({'prefs': {'peers_bridge.fontScale': 1.15}}),
      );
      await tester.tap(find.byKey(const ValueKey('hubs-prefs-import-submit-btn')));
      await tester.pumpAndSettle();
      expect(controller.fontScale, closeTo(1.15, 0.001));
    });
  });

  group('R7 #73 & #74 — ChatsTab Structural Skeleton & Actionable Error Card', () {
    testWidgets('shows chats-skeleton-list while connecting empty and chats-error-card with >=48dp Retry on error', (tester) async {
      final hold = Completer<void>();
      final harness = _R6ShellHarness(failSnapshot: true, holdSnapshot: hold);
      final controller = await harness.createController(autoConnect: false);
      addTearDown(controller.dispose);

      // Kick off connecting while snapshot is held in-flight.
      final connectFuture = controller.addAndActivateHub(
        name: 'Slow Hub',
        url: 'https://slow.example.test',
        token: 'tok',
      );
      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: ChatsTab(controller: controller),
          ),
        ),
      );
      await tester.pump();
      expect(controller.connectionState, HubConnectionState.connecting);
      expect(find.byKey(const ValueKey('chats-skeleton-list')), findsOneWidget);

      // Complete held request with 503 failure -> transitions to error card with >= 48dp Retry.
      hold.complete();
      await connectFuture;
      await tester.pumpAndSettle();

      expect(controller.error, isNotNull);
      expect(find.byKey(const ValueKey('chats-error-card')), findsOneWidget);
      final retryBtn = find.byKey(const ValueKey('chats-error-retry-btn'));
      expect(retryBtn, findsOneWidget);
      expect(tester.getSize(retryBtn).height, greaterThanOrEqualTo(48));

      // Recover on Retry -> error card clears and rooms load!
      harness.failSnapshot = false;
      harness.holdSnapshot = null;
      await tester.tap(retryBtn);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('chats-error-card')), findsNothing);
      expect(find.byKey(const ValueKey('chat-room-row-room-ops')), findsOneWidget);
    });
  });

  group('R8 #83 — Quiet Hours / DND Schedule (HubController + HubsTab)', () {
    test('HubController persists quietHours and handles overnight & daytime windows', () async {
      SharedPreferences.setMockInitialValues({});
      final c1 = HubController(enableNotifications: false);
      await c1.init();
      expect(c1.quietHoursEnabled, isFalse);
      expect(c1.quietStartHour, 22);
      expect(c1.quietEndHour, 7);
      expect(c1.isWithinQuietHours(DateTime(2026, 12, 9, 23, 0)), isFalse);

      // Enable overnight window 22 -> 7
      await c1.setQuietHours(enabled: true, startHour: 22, endHour: 7);
      expect(c1.isWithinQuietHours(DateTime(2026, 12, 9, 22, 0)), isTrue);
      expect(c1.isWithinQuietHours(DateTime(2026, 12, 9, 2, 30)), isTrue);
      expect(c1.isWithinQuietHours(DateTime(2026, 12, 9, 7, 0)), isFalse);
      expect(c1.isWithinQuietHours(DateTime(2026, 12, 9, 15, 0)), isFalse);

      // Same-day window 9 -> 17
      await c1.setQuietHours(startHour: 9, endHour: 17);
      expect(c1.isWithinQuietHours(DateTime(2026, 12, 9, 12, 0)), isTrue);
      expect(c1.isWithinQuietHours(DateTime(2026, 12, 9, 18, 0)), isFalse);
      c1.dispose();

      // Persists across re-init
      final c2 = HubController(enableNotifications: false);
      await c2.init();
      expect(c2.quietHoursEnabled, isTrue);
      expect(c2.quietStartHour, 9);
      expect(c2.quietEndHour, 17);
      c2.dispose();
    });

    testWidgets('HubsTab renders Quiet Hours controls inside hubs-workspace-prefs-card', (tester) async {
      final harness = _R6ShellHarness();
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

      final quietSwitch = find.byKey(const ValueKey('hubs-quiet-hours-switch'));
      await tester.scrollUntilVisible(
        quietSwitch,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(quietSwitch);
      await tester.pumpAndSettle();
      expect(quietSwitch, findsOneWidget);
      await tester.tap(quietSwitch);
      await tester.pumpAndSettle();
      expect(controller.quietHoursEnabled, isTrue);

      final startBtn = find.byKey(const ValueKey('hubs-quiet-start-btn'));
      await tester.scrollUntilVisible(
        startBtn,
        140,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(startBtn);
      await tester.pumpAndSettle();
      expect(tester.getSize(startBtn).height, greaterThanOrEqualTo(48));
      await tester.tap(startBtn);
      await tester.pumpAndSettle();
      final hour23 = find.byKey(const ValueKey('hubs-quiet-hour-23'));
      await tester.ensureVisible(hour23);
      await tester.pumpAndSettle();
      await tester.tap(hour23);
      await tester.pumpAndSettle();
      expect(controller.quietStartHour, 23);
    });
  });

  group('R8 #84 — ChatsTab Custom Room Folders / Tags', () {
    testWidgets('assigns folder via long-press menu, persists peers_bridge.roomFolders, and filters with >=48dp ChoiceChips', (tester) async {
      final harness = _R6ShellHarness();
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: ChatsTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('chats-folder-chips-row')), findsNothing);

      // Long-press room-ops -> Assign Folder -> save "VIP".
      await tester.longPress(find.byKey(const ValueKey('chat-room-row-room-ops')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('room-action-folder-room-ops')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('chats-folder-name-input')),
        'VIP',
      );
      await tester.tap(find.byKey(const ValueKey('chats-folder-save-btn')));
      await tester.pumpAndSettle();

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('peers_bridge.roomFolders'), contains('VIP'));

      final vipChip = find.byKey(const ValueKey('chats-folder-chip-VIP'));
      expect(vipChip, findsOneWidget);
      expect(tester.getSize(vipChip).height, greaterThanOrEqualTo(48));

      await tester.tap(vipChip);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat-room-row-room-ops')), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-room-row-direct:bot1')), findsNothing);
    });
  });

  group('R9 #90 — Persistent Offline Outbox Queue & Auto-Flush on Live', () {
    test('persists outboxItems, supports removeOutboxItem, and auto-flushes on transition to live', () async {
      final harness = _R6ShellHarness(failSnapshot: true);
      final c1 = await harness.createController(autoConnect: false);
      final item1 = await c1.enqueueOutboxMessage(
        roomId: 'direct:bot1',
        text: 'Queued while offline 1',
      );
      final item2 = await c1.enqueueOutboxMessage(
        roomId: 'direct:bot1',
        text: 'Queued while offline 2',
      );
      expect(c1.outboxItems.length, 2);
      await c1.removeOutboxItem(item2.id);
      expect(c1.outboxItems.length, 1);
      expect(c1.outboxItems.first.id, item1.id);
      c1.dispose();

      // Re-hydrate new controller -> item1 restored from SharedPreferences.
      harness.failSnapshot = false;
      final mock = harness.buildMockClient();
      final c2 = _TrackingR6Controller(
        clientFactory: (profile) => HubApiClient(
          baseUrl: profile.url,
          token: profile.token,
          httpClient: mock,
        ),
      );
      addTearDown(c2.dispose);
      await c2.init();
      expect(c2.outboxItems.length, 1);

      // Connecting transitions to HubConnectionState.live -> auto-flushes outbox!
      await c2.addAndActivateHub(
        name: 'Online Hub',
        url: 'https://online.example.test',
        token: 'tok',
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(c2.outboxItems, isEmpty);
      expect(
        harness.sentMessages.any((m) => m['text'] == 'Queued while offline 1'),
        isTrue,
      );
    });

    testWidgets('ChatsTab displays compact outbox banner with >=48dp Retry All button', (tester) async {
      final harness = _R6ShellHarness();
      final controller = await harness.createController();
      addTearDown(controller.dispose);
      await controller.enqueueOutboxMessage(
        roomId: 'direct:bot1',
        text: 'Retry me from banner',
      );

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: ChatsTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('chats-outbox-banner')), findsOneWidget);
      final retryBtn = find.byKey(const ValueKey('chats-outbox-retry-all-btn'));
      expect(tester.getSize(retryBtn).height, greaterThanOrEqualTo(48));

      await tester.tap(retryBtn);
      await tester.pumpAndSettle();
      expect(controller.outboxItems, isEmpty);
      expect(find.byKey(const ValueKey('chats-outbox-banner')), findsNothing);
    });
  });

  group('R9 #91 & R10 #100–#102 — Tablet NavigationRail, Today Brief, Command Sheet & Deep-Link Polish', () {
    testWidgets('Tablet 1024x768 renders NavigationRail (all 4 destinations & WCAG AA badges) instead of NavigationBar', (tester) async {
      tester.view.physicalSize = const Size(1024, 768);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final harness = _R6ShellHarness();
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: HomeShell(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('home-navigation-rail')), findsOneWidget);
      expect(find.byType(NavigationRail), findsOneWidget);
      expect(find.byType(NavigationBar), findsNothing);

      final rail = tester.widget<NavigationRail>(find.byType(NavigationRail));
      expect(rail.destinations.length, 4);

      // Verify rail badges meet WCAG AA >= 4.5:1.
      final railBadges = tester.widgetList<Badge>(
        find.descendant(
          of: find.byType(NavigationRail),
          matching: find.byType(Badge),
        ),
      );
      expect(railBadges, isNotEmpty);
      for (final b in railBadges) {
        expect(
          _contrastRatio(b.textColor!, b.backgroundColor!),
          greaterThanOrEqualTo(4.5),
        );
      }

      // Tap Board destination on rail -> switches tab cleanly.
      await tester.tap(find.descendant(
        of: find.byType(NavigationRail),
        matching: find.byIcon(Icons.view_kanban_outlined),
      ));
      await tester.pumpAndSettle();
      expect(
        tester.widget<NavigationRail>(find.byType(NavigationRail)).selectedIndex,
        1,
      );
    });

    testWidgets('Today Brief sheet displays tabular KPIs & 1-tap jumps cleanly with setPendingJumpMessage', (tester) async {
      final harness = _R6ShellHarness();
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: HomeShell(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final briefBtn = find.byKey(const ValueKey('home-today-brief-btn'));
      expect(briefBtn, findsOneWidget);
      expect(tester.getSize(briefBtn).width, greaterThanOrEqualTo(48));
      expect(tester.getSize(briefBtn).height, greaterThanOrEqualTo(48));

      await tester.tap(briefBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('today-brief-sheet')), findsOneWidget);
      expect(find.byKey(const ValueKey('brief-kpi-needs-you')), findsOneWidget);
      expect(find.byKey(const ValueKey('brief-kpi-approvals')), findsOneWidget);
      expect(find.byKey(const ValueKey('brief-kpi-high-tasks')), findsOneWidget);
      expect(find.byKey(const ValueKey('brief-kpi-online-bots')), findsOneWidget);

      // Tap approval jump row -> pops sheet, sets pending jump 915, opens direct:bot2.
      await tester.tap(find.byKey(const ValueKey('brief-jump-approval-771')));
      await tester.pumpAndSettle();
      expect(controller.recordedJumps, contains(('direct:bot2', 915)));
      expect(find.byType(ChatRoomScreen), findsOneWidget);
      expect(
        tester.widget<ChatRoomScreen>(find.byType(ChatRoomScreen)).roomId,
        'direct:bot2',
      );
    });

    testWidgets('Command Palette sheet searches, toggles theme, and persists recent 5 commands in peers_bridge.cmdRecent', (tester) async {
      final harness = _R6ShellHarness();
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: controller.themeMode,
            home: HomeShell(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final cmdBtn = find.byKey(const ValueKey('home-command-sheet-btn'));
      expect(cmdBtn, findsOneWidget);
      expect(tester.getSize(cmdBtn).width, greaterThanOrEqualTo(48));
      expect(tester.getSize(cmdBtn).height, greaterThanOrEqualTo(48));

      await tester.tap(cmdBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('command-palette-sheet')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('command-palette-input')),
        'Toggle Theme',
      );
      await tester.pumpAndSettle();
      expect(controller.themeMode, ThemeMode.dark);
      await tester.tap(find.byKey(const ValueKey('command-item-cmd:toggle_theme')));
      await tester.pumpAndSettle();
      expect(controller.themeMode, ThemeMode.light);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('peers_bridge.cmdRecent'), ['cmd:toggle_theme']);

      // Re-open command sheet -> Recent section appears at top.
      await tester.tap(cmdBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('command-recent-section')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('command-recent-cmd:toggle_theme')),
        findsOneWidget,
      );
    });
  });

  group('R10 #103 & #104 — Disposal Hygiene & Zero-Overflow Matrix (Phone 360x640@1.3x + Tablet 1024x768, Light & Dark)', () {
    for (final mode in [ThemeMode.dark, ThemeMode.light]) {
      testWidgets('Phone 360x640 @ TextScaler.linear(1.3) zero-overflow & mount/unmount hygiene in $mode', (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final harness = _R6ShellHarness();
        final controller = await harness.createController(
          addSecondHub: true,
          initialPrefs: {
            'peers_bridge.roomFolders': jsonEncode({'room-ops': 'Ops'}),
          },
        );
        await controller.enqueueOutboxMessage(
          roomId: 'direct:bot1',
          text: 'Offline queued check at 1.3x scale',
        );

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
        expect(find.byType(NavigationBar), findsOneWidget);
        expect(find.byType(NavigationRail), findsNothing);
        expect(tester.takeException(), isNull, reason: 'HomeShell + ChatsTab in $mode');

        // Hub Switcher sheet
        await tester.tap(find.byKey(const ValueKey('home-hub-switcher-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('hub-switcher-sheet')), findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'Hub Switcher in $mode');
        await tester.tap(find.byKey(const ValueKey('hub-switcher-close-btn')));
        await tester.pumpAndSettle();

        // Today Brief sheet
        await tester.tap(find.byKey(const ValueKey('home-today-brief-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('today-brief-sheet')), findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'Today Brief in $mode');
        await tester.tap(find.byKey(const ValueKey('today-brief-close-btn')));
        await tester.pumpAndSettle();

        // Command Palette sheet
        await tester.tap(find.byKey(const ValueKey('home-command-sheet-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('command-palette-sheet')), findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'Command Palette in $mode');
        await tester.tap(find.byKey(const ValueKey('command-palette-close-btn')));
        await tester.pumpAndSettle();

        // HubsTab: pairing, onboarding, workspace prefs + quiet hours + backup card
        await tester.tap(find.byIcon(Icons.hub_outlined));
        await tester.pumpAndSettle();
        final hubsScroll = find.descendant(
          of: find.byType(HubsTab),
          matching: find.byType(Scrollable),
        ).first;
        final quietStartBtn = find.byKey(const ValueKey('hubs-quiet-start-btn'));
        await tester.scrollUntilVisible(
          quietStartBtn,
          200,
          scrollable: hubsScroll,
        );
        await tester.pumpAndSettle();
        expect(quietStartBtn, findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'HubsTab quiet hours in $mode');

        final backupBtn = find.byKey(const ValueKey('hubs-prefs-export-btn'));
        await tester.scrollUntilVisible(
          backupBtn,
          200,
          scrollable: hubsScroll,
        );
        await tester.pumpAndSettle();
        expect(backupBtn, findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'HubsTab full scroll in $mode');

        // Unmount & dispose hygiene check.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        controller.dispose();
        expect(tester.takeException(), isNull, reason: 'Clean unmount & dispose in $mode');
      });

      testWidgets('Tablet 1024x768 zero-overflow with NavigationRail visible in $mode', (tester) async {
        tester.view.physicalSize = const Size(1024, 768);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final harness = _R6ShellHarness();
        final controller = await harness.createController(addSecondHub: true);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          ListenableBuilder(
            listenable: controller,
            builder: (_, _) => MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: mode,
              home: HomeShell(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('home-navigation-rail')), findsOneWidget);
        expect(find.byType(NavigationBar), findsNothing);
        expect(tester.takeException(), isNull, reason: 'Tablet HomeShell in $mode');

        // Open Today Brief on tablet (4-col KPI layout).
        await tester.tap(find.byKey(const ValueKey('home-today-brief-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('today-brief-sheet')), findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'Tablet Today Brief in $mode');
        await tester.tap(find.byKey(const ValueKey('today-brief-close-btn')));
        await tester.pumpAndSettle();

        // Switch to HubsTab via NavigationRail.
        await tester.tap(find.descendant(
          of: find.byType(NavigationRail),
          matching: find.byIcon(Icons.hub_outlined),
        ));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'Tablet HubsTab in $mode');
      });
    }
  });
}
