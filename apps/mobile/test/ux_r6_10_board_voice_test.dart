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
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/board_tab.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/screens/voice_call_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/voice_service.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/voice_settings_sheet.dart';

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

class _R6To10Harness {
  _R6To10Harness({
    bool emptyData = false,
  }) {
    final now = DateTime.now().toUtc();
    final recent2hIso = now.subtract(const Duration(hours: 2)).toIso8601String();
    final threeDaysIso = now.subtract(const Duration(days: 3)).toIso8601String();
    final fifteenDaysIso = now.subtract(const Duration(days: 15)).toIso8601String();

    peers = emptyData
        ? <Map<String, dynamic>>[]
        : <Map<String, dynamic>>[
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
              'last_seen': recent2hIso,
              'summary': 'Backend reliability worker',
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
              'last_seen': threeDaysIso,
              'summary': 'QA verification worker',
            },
          ];

    tasks = emptyData
        ? <Map<String, dynamic>>[]
        : <Map<String, dynamic>>[
            {
              'id': 601,
              'title': 'Implement swipe status advance',
              'description': '- [x] Add Dismissible\n- [ ] Add Undo SnackBar',
              'status': 'queued',
              'priority': 'high',
              'assignees': ['bot1'],
              'responded': <String>[],
              'room_id': 'direct:bot1',
              'latest_update': 'Ready to start',
              'created_at': recent2hIso,
              'updated_at': recent2hIso,
              'updates': <Map<String, dynamic>>[],
            },
            {
              'id': 602,
              'title': 'Audit multi-facet filter sheet',
              'description': 'Plain description without checklist',
              'status': 'in_progress',
              'priority': 'normal',
              'assignees': ['bot2'],
              'responded': ['bot2'],
              'room_id': 'direct:bot2',
              'latest_update': 'Working on filter chips',
              'created_at': threeDaysIso,
              'updated_at': threeDaysIso,
              'updates': <Map<String, dynamic>>[],
            },
            {
              'id': 603,
              'title': 'Review voice level meter semantics',
              'description': '- [x] Pure stateless bars',
              'status': 'review',
              'priority': 'low',
              'assignees': ['bot1'],
              'responded': ['bot1'],
              'room_id': 'direct:bot1',
              'latest_update': 'Awaiting review',
              'created_at': fifteenDaysIso,
              'updated_at': fifteenDaysIso,
              'updates': <Map<String, dynamic>>[],
            },
            {
              'id': 604,
              'title': 'Completed unassigned baseline task',
              'description': 'Archived baseline',
              'status': 'done',
              'priority': 'normal',
              'assignees': <String>[],
              'responded': <String>[],
              'room_id': '',
              'latest_update': 'Done',
              'created_at': recent2hIso,
              'updated_at': recent2hIso,
              'updates': <Map<String, dynamic>>[],
            },
          ];
  }

  late List<Map<String, dynamic>> peers;
  late List<Map<String, dynamic>> tasks;
  final List<(int taskId, Map<String, dynamic> body)> updatedTaskCalls = [];
  int snapshotCalls = 0;
  bool failSnapshot = false;
  Completer<void>? snapshotGate;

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
    bool connect = true,
  }) async {
    SharedPreferences.setMockInitialValues(initialPrefs);
    final mock = MockClient((req) async {
      final path = req.url.path;
      if (req.method == 'GET' && path.endsWith('/api/snapshot')) {
        snapshotCalls++;
        final gate = snapshotGate;
        if (gate != null && !gate.isCompleted) {
          await gate.future;
        }
        if (failSnapshot) {
          return http.Response(
            jsonEncode({'error': 'Hub upstream 503 unavailable'}),
            503,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response(
          jsonEncode({
            'peers': peers,
            'rooms': const <Map<String, dynamic>>[],
            'recent_messages': const <Map<String, dynamic>>[],
            'tasks': tasks,
            'task_counts': _counts(),
            'approvals': const <Map<String, dynamic>>[],
            'pending_approvals_count': 0,
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'GET' && path.endsWith('/api/voice/config')) {
        return http.Response(
          jsonEncode({
            'provider': 'deepgram',
            'direct_provider': 'deepgram',
            'direct_model': 'nova-3',
            'language': 'ko',
            'tts_provider': 'device',
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      final patchMatch = RegExp(r'/api/tasks/(\d+)$').firstMatch(path);
      if ((req.method == 'PATCH' || req.method == 'PUT') &&
          patchMatch != null) {
        final taskId = int.parse(patchMatch.group(1)!);
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        updatedTaskCalls.add((taskId, body));
        for (final t in tasks) {
          if (t['id'] == taskId) {
            if (body['status'] != null) t['status'] = body['status'];
            if (body['title'] != null) t['title'] = body['title'];
            if (body['priority'] != null) t['priority'] = body['priority'];
            if (body['description'] != null) {
              t['description'] = body['description'];
            }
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
      maxReconnectAttempts: 0,
      defaultLanguage: language,
      clientFactory: (profile) => HubApiClient(
        baseUrl: profile.url,
        token: profile.token,
        httpClient: mock,
      ),
    );
    await controller.init();
    if (connect) {
      await controller.addAndActivateHub(
        name: 'R6-10 Hub',
        url: 'https://r610.example.test',
        token: 'tok',
      );
      if (!failSnapshot) {
        await controller.refresh();
      }
    }
    return controller;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('R6 #63 — Voice Settings, VoiceLevelMeter & Recent Transcripts', () {
    testWidgets(
      'VoiceLevelMeter renders pure stateless bars with Semantics and zero leaked timers',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: const Scaffold(
              body: Column(
                children: [
                  VoiceLevelMeter(
                    key: ValueKey('meter-active'),
                    level: 0.72,
                    active: true,
                    muted: false,
                    semanticLabel: 'Mic level',
                  ),
                  VoiceLevelMeter(
                    key: ValueKey('meter-muted'),
                    level: 0.9,
                    active: true,
                    muted: true,
                    semanticLabel: 'Muted mic',
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('meter-active')), findsOneWidget);
        expect(find.byKey(const ValueKey('meter-muted')), findsOneWidget);
        final activeSem = tester.widget<Semantics>(
          find.descendant(
            of: find.byKey(const ValueKey('meter-active')),
            matching: find.byType(Semantics),
          ).first,
        );
        expect(activeSem.properties.label, 'Mic level');
        expect(activeSem.properties.value, '72%');

        final mutedSem = tester.widget<Semantics>(
          find.descendant(
            of: find.byKey(const ValueKey('meter-muted')),
            matching: find.byType(Semantics),
          ).first,
        );
        expect(mutedSem.properties.value, 'Muted (0%)');
      },
    );

    test('appendRecentVoiceTranscript caps history at last 10 and clear empties it', () async {
      SharedPreferences.setMockInitialValues({});
      for (var i = 1; i <= 12; i++) {
        await appendRecentVoiceTranscript('Utterance #$i');
      }
      final loaded = await loadRecentVoiceTranscripts();
      expect(loaded.length, 10);
      expect(loaded.first, 'Utterance #12');
      expect(loaded.last, 'Utterance #3');

      await clearRecentVoiceTranscripts();
      expect(await loadRecentVoiceTranscripts(), isEmpty);
    });

    testWidgets(
      'VoiceSettingsSheet quick-switch language chips (>=48dp) persist peers_bridge.voiceLang and recent transcripts support 1-tap Copy & Clear',
      (tester) async {
        final harness = _R6To10Harness();
        final controller = await harness.createController(
          initialPrefs: {
            kVoiceLangPrefKey: 'ko',
            kRecentVoiceTranscriptsPrefKey: <String>[
              'Deploy release build',
              'Check server metrics',
            ],
          },
        );
        addTearDown(controller.dispose);

        String? copiedText;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            final args = call.arguments as Map<dynamic, dynamic>;
            copiedText = args['text']?.toString();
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
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Center(
                  child: ElevatedButton(
                    key: const ValueKey('open-voice-settings'),
                    onPressed: () => showVoiceSettingsSheet(ctx, controller),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('open-voice-settings')));
        await tester.pumpAndSettle();

        // All 3 language ChoiceChips exist and are >= 48x48dp.
        for (final id in const ['auto', 'ko', 'en']) {
          final chip = find.byKey(ValueKey('voice-lang-chip-$id'));
          expect(chip, findsOneWidget);
          final size = tester.getSize(chip);
          expect(size.width, greaterThanOrEqualTo(48));
          expect(size.height, greaterThanOrEqualTo(48));
        }

        // Tap English chip -> persists 'en' to peers_bridge.voiceLang.
        await tester.tap(find.byKey(const ValueKey('voice-lang-chip-en')));
        await tester.pumpAndSettle();
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(kVoiceLangPrefKey), 'en');

        // Tap Auto chip -> persists 'auto' to peers_bridge.voiceLang.
        await tester.tap(find.byKey(const ValueKey('voice-lang-chip-auto')));
        await tester.pumpAndSettle();
        expect(prefs.getString(kVoiceLangPrefKey), 'auto');

        // Scroll to Recent Voice Transcripts card and verify Copy & Clear (>=48dp).
        final recentCard = find.byKey(
          const ValueKey('voice-recent-transcripts-card'),
        );
        await tester.ensureVisible(recentCard);
        await tester.pumpAndSettle();
        expect(find.text('Deploy release build'), findsOneWidget);
        expect(find.text('Check server metrics'), findsOneWidget);

        final copyBtn = find.byKey(const ValueKey('voice-transcript-copy-0'));
        await tester.ensureVisible(copyBtn);
        await tester.pumpAndSettle();
        expect(tester.getSize(copyBtn).width, greaterThanOrEqualTo(48));
        expect(tester.getSize(copyBtn).height, greaterThanOrEqualTo(48));
        await tester.tap(copyBtn);
        await tester.pumpAndSettle();
        expect(copiedText, 'Deploy release build');

        final clearBtn = find.byKey(
          const ValueKey('voice-transcripts-clear-btn'),
        );
        await tester.ensureVisible(clearBtn);
        await tester.pumpAndSettle();
        expect(tester.getSize(clearBtn).height, greaterThanOrEqualTo(48));
        await tester.tap(clearBtn);
        await tester.pumpAndSettle();

        expect(find.text('Deploy release build'), findsNothing);
        expect(await loadRecentVoiceTranscripts(), isEmpty);
      },
    );

    testWidgets(
      'VoiceCallScreen renders VoiceLevelMeter and persists final user transcripts',
      (tester) async {
        final harness = _R6To10Harness();
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        final peer = controller.botPeers.first;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: VoiceCallScreen(
              controller: controller,
              peer: peer,
              voiceService: VoiceService(
                channel: const MethodChannel('test.r6_voice_call'),
                isAndroidOverride: false,
              ),
              simulateLiveKitForTest: true,
              callTokenLoader: (_, {roomId, language}) async =>
                  const VoiceCallToken(
                    mode: 'livekit',
                    livekitEnabled: true,
                    workerOnline: true,
                    ttsEnabled: false,
                    url: 'wss://demo.livekit.test',
                    token: 'tok',
                    room: 'r1',
                    peerId: 'bot1',
                    peerLabel: 'AlphaBot',
                  ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(
          find.byKey(const ValueKey('voice-call-level-meter')),
          findsOneWidget,
        );

        final dynamic state = tester.state(find.byType(VoiceCallScreen));
        state.debugHandleLiveKitCallEvent({
          'type': 'user_sent',
          'text': 'Summarize sprint blockers',
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final stored = await loadRecentVoiceTranscripts();
        expect(stored, contains('Summarize sprint blockers'));
      },
    );
  });

  group('R6 #64 — BoardTab Non-Destructive Swipe-to-Advance + Undo SnackBar', () {
    testWidgets(
      'swiping task card startToEnd advances queued -> in_progress non-destructively and Undo reverts status',
      (tester) async {
        final harness = _R6To10Harness();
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

        final swipeFinder = find.byKey(const ValueKey('task-swipe-601'));
        expect(swipeFinder, findsOneWidget);
        expect(find.byKey(const ValueKey('task-card-601')), findsOneWidget);
        expect(
          tester.widget<Dismissible>(swipeFinder).direction,
          DismissDirection.startToEnd,
        );

        // Swipe right (startToEnd) on queued task #601 -> advances to in_progress.
        await tester.drag(swipeFinder, const Offset(300, 0));
        await tester.pumpAndSettle();

        // Card stays mounted (non-destructive confirmDismiss returns false).
        expect(find.byKey(const ValueKey('task-card-601')), findsOneWidget);
        expect(harness.updatedTaskCalls, isNotEmpty);
        expect(harness.updatedTaskCalls.last.$1, 601);
        expect(harness.updatedTaskCalls.last.$2['status'], 'in_progress');

        // Undo SnackBar is displayed; tapping Undo reverts status back to queued.
        final undoFinder = find.text('Undo');
        expect(undoFinder, findsOneWidget);
        await tester.tap(undoFinder);
        await tester.pumpAndSettle();

        expect(harness.updatedTaskCalls.last.$1, 601);
        expect(harness.updatedTaskCalls.last.$2['status'], 'queued');
      },
    );
  });

  group('R7 #73 & #74 — BoardTab & PeersTab Skeleton Loading & Error Cards', () {
    testWidgets(
      'shows structural skeleton lists while connecting with empty data and zero leaked timers',
      (tester) async {
        final harness = _R6To10Harness(emptyData: true);
        final gate = Completer<void>();
        harness.snapshotGate = gate;
        final controller = await harness.createController(connect: false);
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
          controller.dispose();
        });

        // Start connecting (snapshot request stays suspended at gate -> connecting state).
        final connectFuture = controller.addAndActivateHub(
          name: 'Loading Hub',
          url: 'https://loading.example.test',
          token: 'tok',
        );
        await tester.pump();

        expect(controller.connectionState, HubConnectionState.connecting);

        // BoardTab skeleton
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
        expect(find.byKey(const ValueKey('board-skeleton-list')), findsOneWidget);

        // PeersTab skeleton
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => PeersTab(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('peers-skeleton-list')), findsOneWidget);

        // Release gate -> connection settles cleanly without leaked timers.
        gate.complete();
        await connectFuture;
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('peers-skeleton-list')), findsNothing);
      },
    );

    testWidgets(
      'renders actionable error cards with liveRegion and >=48dp Retry CTA when lastError != null and data empty',
      (tester) async {
        final harness = _R6To10Harness(emptyData: true);
        harness.failSnapshot = true;
        final controller = await harness.createController();
        addTearDown(controller.dispose);

        expect(controller.lastError, isNotNull);

        // BoardTab error card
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

        final boardErrCard = find.byKey(const ValueKey('board-error-card'));
        final boardRetryBtn = find.byKey(const ValueKey('board-error-retry-btn'));
        expect(boardErrCard, findsOneWidget);
        expect(boardRetryBtn, findsOneWidget);
        expect(tester.getSize(boardRetryBtn).height, greaterThanOrEqualTo(48));

        // Verify liveRegion Semantics wraps the error card.
        final boardLiveSem = tester.widget<Semantics>(
          find
              .ancestor(of: boardErrCard, matching: find.byType(Semantics))
              .first,
        );
        expect(boardLiveSem.properties.liveRegion, isTrue);

        // PeersTab error card + Retry recovery.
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

        final peersErrCard = find.byKey(const ValueKey('peers-error-card'));
        final peersRetryBtn = find.byKey(const ValueKey('peers-error-retry-btn'));
        expect(peersErrCard, findsOneWidget);
        expect(peersRetryBtn, findsOneWidget);
        expect(tester.getSize(peersRetryBtn).height, greaterThanOrEqualTo(48));

        final peersLiveSem = tester.widget<Semantics>(
          find
              .ancestor(of: peersErrCard, matching: find.byType(Semantics))
              .first,
        );
        expect(peersLiveSem.properties.liveRegion, isTrue);

        final prevCalls = harness.snapshotCalls;
        harness.failSnapshot = false;
        await tester.tap(peersRetryBtn);
        await tester.pumpAndSettle();

        expect(harness.snapshotCalls, greaterThan(prevCalls));
        expect(find.byKey(const ValueKey('peers-error-card')), findsNothing);
      },
    );
  });

  group('R8 #82 & R9 #93 — Multi-Facet Filter Sheet, Tabular Figures & WCAG AA', () {
    testWidgets(
      'opens _BoardMultiFilterSheet from >=48dp button, updates live match count, resets, applies filters, and displays WCAG AA badge',
      (tester) async {
        final harness = _R6To10Harness();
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

        final filterBtn = find.byKey(const ValueKey('board-multifacet-btn'));
        expect(filterBtn, findsOneWidget);
        expect(tester.getSize(filterBtn).width, greaterThanOrEqualTo(48));
        expect(tester.getSize(filterBtn).height, greaterThanOrEqualTo(48));

        // Open multi-facet sheet
        await tester.tap(filterBtn);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('board-multifacet-sheet')),
          findsOneWidget,
        );
        expect(find.text('Apply (4)'), findsOneWidget);

        // Select Has-Subtasks = Yes -> #601 and #603 match (2)
        final subtasksYes = find.byKey(
          const ValueKey('multifacet-subtasks-yes'),
        );
        await tester.ensureVisible(subtasksYes);
        await tester.pumpAndSettle();
        expect(tester.getSize(subtasksYes).height, greaterThanOrEqualTo(48));
        await tester.tap(subtasksYes);
        await tester.pumpAndSettle();
        expect(find.text('Apply (2)'), findsOneWidget);

        // Select Age = 24h -> only #601 matches (1)
        final age24h = find.byKey(const ValueKey('multifacet-age-24h'));
        await tester.ensureVisible(age24h);
        await tester.pumpAndSettle();
        await tester.tap(age24h);
        await tester.pumpAndSettle();
        expect(find.text('Apply (1)'), findsOneWidget);

        // Verify tabularFigures on Apply button text.
        final applyText = tester.widget<Text>(find.text('Apply (1)'));
        expect(
          applyText.style?.fontFeatures,
          contains(const FontFeature.tabularFigures()),
        );

        // Tap Reset -> live match count returns to 4.
        final resetBtn = find.byKey(
          const ValueKey('board-multifacet-reset-btn'),
        );
        expect(tester.getSize(resetBtn).height, greaterThanOrEqualTo(48));
        await tester.tap(resetBtn);
        await tester.pumpAndSettle();
        expect(find.text('Apply (4)'), findsOneWidget);

        // Apply Priority = high + Age = 24h -> matches #601 only.
        final priHigh = find.byKey(const ValueKey('multifacet-priority-high'));
        await tester.ensureVisible(priHigh);
        await tester.tap(priHigh);
        await tester.pumpAndSettle();
        await tester.ensureVisible(age24h);
        await tester.tap(age24h);
        await tester.pumpAndSettle();
        expect(find.text('Apply (1)'), findsOneWidget);

        final applyBtn = find.byKey(
          const ValueKey('board-multifacet-apply-btn'),
        );
        expect(tester.getSize(applyBtn).height, greaterThanOrEqualTo(48));
        await tester.tap(applyBtn);
        await tester.pumpAndSettle();

        // Only #601 is visible on board; badge shows 2 active facets with WCAG AA >= 4.5:1.
        expect(find.byKey(const ValueKey('task-card-601')), findsOneWidget);
        expect(find.byKey(const ValueKey('task-card-602')), findsNothing);

        final badgeFinder = find.byKey(const ValueKey('board-multifacet-badge'));
        expect(badgeFinder, findsOneWidget);
        final badgeBox = tester.widget<Container>(badgeFinder);
        final badgeBg = (badgeBox.decoration! as BoxDecoration).color!;
        final badgeText = tester.widget<Text>(
          find.descendant(of: badgeFinder, matching: find.byType(Text)),
        );
        expect(badgeText.data, '2');
        expect(
          badgeText.style?.fontFeatures,
          contains(const FontFeature.tabularFigures()),
        );
        expect(
          _contrastRatio(badgeText.style!.color!, badgeBg),
          greaterThanOrEqualTo(4.5),
        );
      },
    );
  });

  group('Zero-Overflow Responsive Matrix — 360x640@1.3x & 1024x768 (Light & Dark)', () {
    for (final cfg in const [
      (size: Size(360, 640), scale: 1.3, mode: ThemeMode.light, label: '360x640@1.3x light'),
      (size: Size(360, 640), scale: 1.3, mode: ThemeMode.dark, label: '360x640@1.3x dark'),
      (size: Size(1024, 768), scale: 1.0, mode: ThemeMode.light, label: '1024x768 light'),
      (size: Size(1024, 768), scale: 1.0, mode: ThemeMode.dark, label: '1024x768 dark'),
    ]) {
      testWidgets('BoardTab, PeersTab, MultiFilterSheet & VoiceSettingsSheet zero-overflow on ${cfg.label}', (tester) async {
        tester.view.physicalSize = cfg.size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final harness = _R6To10Harness();
        final controller = await harness.createController(
          initialPrefs: {
            kVoiceLangPrefKey: 'ko',
            kRecentVoiceTranscriptsPrefKey: <String>['Check nightly deploy'],
          },
        );
        addTearDown(controller.dispose);

        final errors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          errors.add(details);
        };
        try {
          Widget wrap(Widget child) => MediaQuery(
            data: MediaQueryData(
              size: cfg.size,
              textScaler: TextScaler.linear(cfg.scale),
            ),
            child: MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: cfg.mode,
              home: child,
            ),
          );

          // 1. BoardTab + Multi-Facet Filter Sheet
          await tester.pumpWidget(wrap(BoardTab(controller: controller)));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('board-multifacet-btn')));
          await tester.pumpAndSettle();
          Navigator.of(
            tester.element(find.byKey(const ValueKey('board-multifacet-sheet'))),
          ).pop();
          await tester.pumpAndSettle();

          // 2. PeersTab
          await tester.pumpWidget(wrap(PeersTab(controller: controller)));
          await tester.pumpAndSettle();

          // 3. VoiceSettingsSheet
          await tester.pumpWidget(
            wrap(
              Scaffold(
                body: Builder(
                  builder: (ctx) => ElevatedButton(
                    key: const ValueKey('open-vs'),
                    onPressed: () => showVoiceSettingsSheet(ctx, controller),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('open-vs')));
          await tester.pumpAndSettle();
        } finally {
          FlutterError.onError = prevOnError;
        }

        expect(
          errors.where((e) => e.toString().contains('overflowed')),
          isEmpty,
          reason: 'Unexpected layout overflow on ${cfg.label}: $errors',
        );
      });
    }
  });
}
