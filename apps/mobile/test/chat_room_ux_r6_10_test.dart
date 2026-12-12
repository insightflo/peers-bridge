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
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/voice_service.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _R610FakeHub {
  _R610FakeHub({
    List<Map<String, dynamic>>? messages,
    this.snapshotMessages,
    List<Map<String, dynamic>>? rooms,
    this.failMessagesOnce = false,
    this.failMessagesAlways = false,
  }) : messages =
           messages ??
           [
             {
               'id': 1,
               'from_id': 'b1',
               'from_alias': '운영봇',
               'to_id': 'me1',
               'room_id': 'direct:b1',
               'text': '첫 번째 메시지입니다.',
               'sent_at': '2026-12-09T01:05:00Z',
               'delivered': 1,
             },
             {
               'id': 2,
               'from_id': 'me1',
               'from_alias': 'CEO',
               'to_id': 'b1',
               'room_id': 'direct:b1',
               'text': '확인했습니다.',
               'sent_at': '2026-12-09T01:10:00Z',
               'delivered': 1,
             },
           ],
       rooms =
           rooms ??
           [
             {
               'id': 'grp:ops',
               'name': '운영 점검 그룹방',
               'members': ['b1', 'b2'],
             },
           ];

  final List<StreamController<List<int>>> _sse = [];
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>>? snapshotMessages;
  final List<Map<String, dynamic>> rooms;
  bool failMessagesOnce;
  bool failMessagesAlways;
  Completer<void>? messagesGate;
  int messagesRequestCount = 0;

  http.StreamedResponse _jsonResp(Object data, [int status = 200]) {
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(data))),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient.streaming((req, bodyStream) async {
      await bodyStream.bytesToString();
      final p = req.url.path;

      if (p.endsWith('/api/stream')) {
        final ctrl = StreamController<List<int>>();
        _sse.add(ctrl);
        return http.StreamedResponse(
          ctrl.stream,
          200,
          headers: const {'content-type': 'text/event-stream'},
        );
      }

      if (p.endsWith('/api/snapshot')) {
        return _jsonResp({
          'peers': [
            {
              'id': 'me1',
              'alias': 'CEO',
              'role': 'human',
              'status': 'online',
            },
            {
              'id': 'b1',
              'alias': '운영봇',
              'display_name': '운영봇',
              'role': 'openbot',
              'status': 'online',
            },
            {
              'id': 'b2',
              'alias': '리서치봇',
              'display_name': '리서치봇',
              'role': 'openbot',
              'status': 'online',
            },
          ],
          'recent_messages': snapshotMessages ?? messages,
          'rooms': rooms,
          'tasks': const [],
          'task_counts': const {},
        });
      }

      if (p.endsWith('/api/messages') && req.method == 'GET') {
        messagesRequestCount++;
        if (messagesGate != null && !messagesGate!.isCompleted) {
          await messagesGate!.future;
        }
        if (failMessagesAlways) {
          return _jsonResp({'error': 'history_unavailable'}, 500);
        }
        if (failMessagesOnce) {
          failMessagesOnce = false;
          return _jsonResp({'error': 'transient_history_error'}, 500);
        }
        final roomParam = req.url.queryParameters['room_id'];
        final filtered =
            roomParam == null || roomParam.isEmpty || roomParam == 'history'
            ? messages
            : messages.where((m) => m['room_id'] == roomParam).toList();
        return _jsonResp({'messages': filtered, 'has_more': false});
      }

      if (p.endsWith('/api/messages/ack') && req.method == 'POST') {
        return _jsonResp({'ok': true});
      }

      if (p.endsWith('/api/tasks') && req.method == 'GET') {
        return _jsonResp({'tasks': const [], 'counts': const {}});
      }

      if (p.endsWith('/api/voice/config')) {
        return _jsonResp({'livekit_enabled': false});
      }

      if (p.endsWith('/api/version')) {
        return _jsonResp({
          'server_version': kAppVersion,
          'app_version': kAppVersion,
          'update_available': false,
        });
      }

      return _jsonResp({});
    });

    return HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: mock,
    );
  }

  Future<void> dispose() async {
    if (messagesGate != null && !messagesGate!.isCompleted) {
      messagesGate!.complete();
    }
    for (final c in _sse) {
      if (!c.isClosed) {
        unawaited(c.close());
      }
    }
    _sse.clear();
  }
}

Future<HubController> _createController(
  _R610FakeHub fake, {
  AppLanguage language = AppLanguage.ko,
  Map<String, Object> initialPrefs = const {},
}) async {
  SharedPreferences.setMockInitialValues({
    'peers_bridge.language.v1': language == AppLanguage.en ? 'en' : 'ko',
    ...initialPrefs,
  });
  final controller = HubController(
    enableNotifications: false,
    reconnectDelays: const [Duration(milliseconds: 20)],
    maxReconnectAttempts: 1,
    clientFactory: fake.buildClient,
  );
  await controller.init();
  await controller.addAndActivateHub(
    name: 'Test Hub',
    url: 'https://hub.example.test',
    token: 'tok',
  );
  return controller;
}

double _relativeLuminance(Color c) {
  double lin(double channel) => channel <= 0.03928
      ? channel / 12.92
      : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.722 * lin(c.b);
}

double _contrastRatio(Color fg, Color bg) {
  final blendedFg = Color.alphaBlend(fg, bg);
  final l1 = _relativeLuminance(blendedFg);
  final l2 = _relativeLuminance(bg);
  final lighter = math.max(l1, l2);
  final darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

String _makeLongMessage(int repeatCount, {String tailMarker = 'TAIL_END_MARKER'}) {
  final lines = List<String>.generate(
    repeatCount,
    (i) =>
        '섹션 ${i + 1}: 모바일 채팅 슈퍼트랙 6-10 라운드 검증용 본문 문장입니다. 가독성과 성능, 접근성 기준을 모두 점검합니다.',
  );
  lines.add(tailMarker);
  return lines.join('\n');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Pure helpers — Markdown Table CSV, Pretty JSON & Chat Windowing', () {
    test('extractMarkdownTables parses tables, unescapes pipes, and skips code fences', () {
      const md = '''
Intro line

```markdown
| Ignored | Column |
|---|---|
| inside | fence |
```

| Service | Plan | Notes |
|---|---:|---|
| Peers | Pro | A \\| B |
| Hub | Team | "Quoted", comma |

Middle text

| Key | Value |
|---|---|
| v | 0.8 |
''';

      final tables = extractMarkdownTables(md);
      expect(tables.length, 2);
      expect(tables[0].headers, ['Service', 'Plan', 'Notes']);
      expect(tables[0].rows, [
        ['Peers', 'Pro', 'A | B'],
        ['Hub', 'Team', '"Quoted", comma'],
      ]);
      expect(tables[1].headers, ['Key', 'Value']);
      expect(tables[1].rows, [
        ['v', '0.8'],
      ]);

      final csv = tableToCsv(tables[0].headers, tables[0].rows);
      expect(
        csv,
        'Service,Plan,Notes\n'
        'Peers,Pro,A | B\n'
        'Hub,Team,"""Quoted"", comma"',
      );
      expect(tableToCsv(const [], const []), '');
    });

    test('tryFormatPrettyJson formats valid JSON and returns null on malformed JSON', () {
      final pretty = tryFormatPrettyJson('{"a":1,"b":[true,"ok"]}');
      expect(pretty, isNotNull);
      expect(pretty, contains('  "a": 1,'));
      expect(pretty, contains('  "b": ['));

      expect(tryFormatPrettyJson('{bad json'), isNull);
      expect(tryFormatPrettyJson('   '), isNull);
    });

    test('sliceChatWindow returns latest limit items with default 120', () {
      final items = List<int>.generate(150, (i) => i + 1);
      final defaultSlice = sliceChatWindow(items);
      expect(defaultSlice.length, 120);
      expect(defaultSlice.first, 31);
      expect(defaultSlice.last, 150);

      expect(sliceChatWindow(items, 5), [146, 147, 148, 149, 150]);
      expect(sliceChatWindow([1, 2, 3], 120), [1, 2, 3]);
      expect(sliceChatWindow(items, 0), isEmpty);
    });
  });

  group('R6 #60 — Long-Message Auto-Collapse (>1200 chars) & Local Reactions', () {
    testWidgets(
      'auto-collapses >1200 char messages behind >=48dp toggle + reading-time badge and persists local reactions across room switches',
      (tester) async {
        final longText = _makeLongMessage(28, tailMarker: 'UNIQUE_LONG_TAIL_99');
        expect(longText.length, greaterThan(1200));

        final fake = _R610FakeHub(
          messages: [
            {
              'id': 10,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': longText,
              'sent_at': '2026-12-09T01:05:00Z',
              'delivered': 1,
            },
            {
              'id': 20,
              'from_id': 'b2',
              'from_alias': '리서치봇',
              'to_id': 'me1',
              'room_id': 'grp:ops',
              'text': '그룹방 반응 테스트',
              'sent_at': '2026-12-09T01:06:00Z',
              'delivered': 1,
            },
          ],
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        final hubId = controller.activeHub!.id;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'peers_bridge.msgReactions.$hubId.grp:ops',
          jsonEncode({
            '20': ['🔥'],
          }),
        );

        final roomNotifier = ValueNotifier<String>('direct:b1');
        addTearDown(roomNotifier.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ValueListenableBuilder<String>(
              valueListenable: roomNotifier,
              builder: (_, rid, _) =>
                  ChatRoomScreen(controller: controller, roomId: rid),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Reading-time badge & >=48dp Show more toggle visible; tail hidden.
        expect(find.byKey(const ValueKey('msg-reading-time-10')), findsOneWidget);
        final toggleFinder = find.byKey(const ValueKey('msg-expand-toggle-10'));
        expect(toggleFinder, findsOneWidget);
        expect(tester.getSize(toggleFinder).height, greaterThanOrEqualTo(48.0));
        expect(find.text('더 보기'), findsOneWidget);
        expect(find.textContaining('UNIQUE_LONG_TAIL_99'), findsNothing);

        // Expand inline -> tail becomes visible & label flips to 접기.
        await tester.ensureVisible(toggleFinder);
        await tester.tap(toggleFinder);
        await tester.pumpAndSettle();
        expect(find.text('접기'), findsOneWidget);
        expect(find.textContaining('UNIQUE_LONG_TAIL_99'), findsOneWidget);

        // Collapse again (scroll down to toggle after 28-line expansion).
        await tester.ensureVisible(toggleFinder);
        await tester.pumpAndSettle();
        await tester.tap(toggleFinder);
        await tester.pumpAndSettle();
        expect(find.text('더 보기'), findsOneWidget);

        // Long-press bubble -> quick local reactions row (>=48x48dp) -> toggle ✅.
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-10')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('msg-action-reactions-row')),
          findsOneWidget,
        );
        final checkReactBtn = find.byKey(
          const ValueKey('msg-action-react-10-✅'),
        );
        expect(checkReactBtn, findsOneWidget);
        expect(tester.getSize(checkReactBtn).width, greaterThanOrEqualTo(48.0));
        expect(
          tester.getSize(checkReactBtn).height,
          greaterThanOrEqualTo(48.0),
        );
        await tester.tap(checkReactBtn);
        await tester.pumpAndSettle();

        // Reaction pill appears (>=48x48dp) and persists to SharedPreferences.
        final pillFinder = find.byKey(const ValueKey('msg-reaction-pill-10-✅'));
        expect(pillFinder, findsOneWidget);
        expect(tester.getSize(pillFinder).width, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(pillFinder).height, greaterThanOrEqualTo(48.0));
        final savedDirect = prefs.getString(
          'peers_bridge.msgReactions.$hubId.direct:b1',
        );
        expect(savedDirect, isNotNull);
        expect(jsonDecode(savedDirect!)['10'], ['✅']);

        // Switch room -> loads grp:ops reactions cleanly.
        roomNotifier.value = 'grp:ops';
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('msg-reaction-pill-20-🔥')),
          findsOneWidget,
        );

        // Switch back -> direct:b1 reaction restored; tapping pill removes it.
        roomNotifier.value = 'direct:b1';
        await tester.pumpAndSettle();
        await tester.ensureVisible(pillFinder);
        await tester.tap(pillFinder);
        await tester.pumpAndSettle();
        expect(pillFinder, findsNothing);
        expect(
          prefs.getString('peers_bridge.msgReactions.$hubId.direct:b1'),
          isNull,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('R6 #61 — Floating TTS Mini-Player Bar', () {
    testWidgets(
      'shows mini-player when speaking, cycles speed 1.0x->1.25x->1.5x->2.0x->1.0x persisted in peers_bridge.ttsRate, and stops cleanly',
      (tester) async {
        const channel = MethodChannel('test.peers_bridge/voice_r61');
        var stopCalled = false;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (MethodCall call) async {
            if (call.method == 'speak') return true;
            if (call.method == 'stopSpeak') {
              stopCalled = true;
              return null;
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          );
        });

        final voiceService = VoiceService(
          channel: channel,
          isAndroidOverride: true,
        );
        final fake = _R610FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(
              controller: controller,
              roomId: 'direct:b1',
              voiceService: voiceService,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('chat-tts-mini-player')),
          findsNothing,
        );

        // Start TTS playback on incoming bot message #1.
        await tester.tap(find.byKey(const ValueKey('msg-speak-1')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('chat-tts-mini-player')),
          findsOneWidget,
        );
        final speedBtn = find.byKey(const ValueKey('chat-tts-speed-btn'));
        final stopBtn = find.byKey(const ValueKey('chat-tts-stop-btn'));
        expect(tester.getSize(speedBtn).width, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(speedBtn).height, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(stopBtn).width, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(stopBtn).height, greaterThanOrEqualTo(48.0));

        final prefs = await SharedPreferences.getInstance();
        expect(find.text('1.0x'), findsOneWidget);

        await tester.tap(speedBtn);
        await tester.pumpAndSettle();
        expect(find.text('1.25x'), findsOneWidget);
        expect(prefs.getDouble('peers_bridge.ttsRate'), 1.25);

        await tester.tap(speedBtn);
        await tester.pumpAndSettle();
        expect(find.text('1.5x'), findsOneWidget);
        expect(prefs.getDouble('peers_bridge.ttsRate'), 1.5);

        await tester.tap(speedBtn);
        await tester.pumpAndSettle();
        expect(find.text('2.0x'), findsOneWidget);
        expect(prefs.getDouble('peers_bridge.ttsRate'), 2.0);

        await tester.tap(speedBtn);
        await tester.pumpAndSettle();
        expect(find.text('1.0x'), findsOneWidget);
        expect(prefs.getDouble('peers_bridge.ttsRate'), 1.0);

        // Stop playback -> hides mini-player.
        await tester.tap(stopBtn);
        await tester.pumpAndSettle();
        expect(stopCalled, isTrue);
        expect(
          find.byKey(const ValueKey('chat-tts-mini-player')),
          findsNothing,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('R6 #62 — Non-Destructive Swipe-to-Reply', () {
    testWidgets(
      'swiping message startToEnd sets reply quote, focuses composer, keeps message, and disables swipe in selection mode',
      (tester) async {
        final fake = _R610FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        final swipeFinder = find.byKey(const ValueKey('msg-swipe-reply-1'));
        expect(swipeFinder, findsOneWidget);

        // Drag startToEnd across threshold -> confirmDismiss returns false.
        await tester.drag(swipeFinder, const Offset(220, 0));
        await tester.pumpAndSettle();

        // Message stays in tree, reply bar shows message #1, composer gains focus.
        expect(find.byKey(const ValueKey('msg-bubble-1')), findsOneWidget);
        expect(find.textContaining('운영봇: 첫 번째 메시지입니다.'), findsOneWidget);
        final composerField = tester.widget<TextField>(
          find.byType(TextField).last,
        );
        expect(composerField.focusNode?.hasFocus, isTrue);

        // Enter selection mode -> swipe Dismissible disabled.
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-action-select')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('msg-swipe-reply-1')), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('R7 #73 & #74 — Structural Chat Skeleton & Actionable Room Error Card', () {
    testWidgets(
      'renders chat-skeleton-list while loading with empty messages (respecting disableAnimations) with zero leaked timers',
      (tester) async {
        for (final disableAnim in [false, true]) {
          final fake = _R610FakeHub(snapshotMessages: const []);
          final controller = await _createController(fake);
          final gate = Completer<void>();
          fake.messagesGate = gate;
          var controllerDisposed = false;
          addTearDown(() async {
            if (!gate.isCompleted) gate.complete();
            if (!controllerDisposed) {
              controllerDisposed = true;
              controller.dispose();
            }
            await fake.dispose();
          });

          await tester.pumpWidget(
            MaterialApp(
              theme: buildDarkTheme(),
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(
                  ctx,
                ).copyWith(disableAnimations: disableAnim),
                child: child!,
              ),
              home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));

          final skeletonFinder = find.byKey(
            const ValueKey('chat-skeleton-list'),
          );
          expect(
            skeletonFinder,
            findsOneWidget,
            reason: 'disableAnimations=$disableAnim should show skeleton',
          );

          // Verify disableAnimations freezes skeleton pulse opacity while
          // enabled animations advance cleanly with bounded pumps.
          final opacityBefore = tester
              .widget<Opacity>(
                find.descendant(
                  of: skeletonFinder,
                  matching: find.byType(Opacity),
                ),
              )
              .opacity;
          await tester.pump(const Duration(milliseconds: 350));
          final opacityAfter = tester
              .widget<Opacity>(
                find.descendant(
                  of: skeletonFinder,
                  matching: find.byType(Opacity),
                ),
              )
              .opacity;
          if (disableAnim) {
            expect(opacityAfter, equals(opacityBefore));
          } else {
            expect(opacityAfter, isNot(equals(opacityBefore)));
          }

          // Complete load and verify skeleton disappears and messages appear.
          gate.complete();
          await tester.pump();
          await tester.pumpAndSettle();
          expect(skeletonFinder, findsNothing);
          expect(find.byKey(const ValueKey('msg-bubble-1')), findsOneWidget);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          controllerDisposed = true;
          controller.dispose();
          await fake.dispose();
        }
      },
    );

    testWidgets(
      'renders chat-error-card with >=48dp Retry CTA on history load failure when empty, and recovers on Retry',
      (tester) async {
        final fake = _R610FakeHub(
          snapshotMessages: const [],
          failMessagesOnce: true,
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('chat-error-card')), findsOneWidget);
        final retryBtn = find.byKey(const ValueKey('chat-error-retry-btn'));
        expect(retryBtn, findsOneWidget);
        expect(tester.getSize(retryBtn).width, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(retryBtn).height, greaterThanOrEqualTo(48.0));

        // Tap Retry -> second fetch succeeds -> error card replaced by messages.
        await tester.tap(retryBtn);
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('chat-error-card')), findsNothing);
        expect(find.byKey(const ValueKey('msg-bubble-1')), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('R8 #80 — Zen / Focus Mode Toggle', () {
    testWidgets(
      'persists peers_bridge.chatZenMode, hides goal & search banners, and exits via >=48dp Exit Zen button',
      (tester) async {
        final fake = _R610FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        final hubId = controller.activeHub!.id;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'peers_bridge.roomGoal.$hubId.direct:b1',
          'Zen 테스트 목표 배너',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        // Open search so both goal banner & search bar are visible.
        await tester.tap(find.byKey(const Key('chat-search-toggle')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-room-goal-banner')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('chat-search-bar')), findsOneWidget);

        // Toggle Zen mode via >=48dp AppBar button.
        final zenBtn = find.byKey(const ValueKey('chat-zen-mode-btn'));
        expect(zenBtn, findsOneWidget);
        expect(tester.getSize(zenBtn).width, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(zenBtn).height, greaterThanOrEqualTo(48.0));
        await tester.tap(zenBtn);
        await tester.pumpAndSettle();

        expect(prefs.getBool('peers_bridge.chatZenMode'), isTrue);
        expect(
          find.byKey(const ValueKey('chat-room-goal-banner')),
          findsNothing,
        );
        expect(find.byKey(const Key('chat-search-bar')), findsNothing);

        final exitBtn = find.byKey(const ValueKey('chat-zen-exit-btn'));
        expect(exitBtn, findsOneWidget);
        expect(tester.getSize(exitBtn).width, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(exitBtn).height, greaterThanOrEqualTo(48.0));
        expect(find.text('Exit Zen'), findsOneWidget);

        // Exit Zen -> restores banners and persists false.
        await tester.tap(exitBtn);
        await tester.pumpAndSettle();
        expect(prefs.getBool('peers_bridge.chatZenMode'), isFalse);
        expect(
          find.byKey(const ValueKey('chat-room-goal-banner')),
          findsOneWidget,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('R8 #81 — Markdown Table Copy-as-CSV & Pretty-JSON Toggle', () {
    testWidgets(
      'copies table as CSV via >=48dp button and toggles Pretty JSON on valid json code blocks while handling malformed JSON safely',
      (tester) async {
        String? copiedClipboardText;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (MethodCall call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>;
              copiedClipboardText = args['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });

        final fake = _R610FakeHub(
          messages: [
            {
              'id': 101,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text':
                  '| Bot | Status |\n'
                  '|---|---|\n'
                  '| Ops | Ready, OK |\n'
                  '| QA | Done |',
              'sent_at': '2026-12-09T01:05:00Z',
              'delivered': 1,
            },
            {
              'id': 102,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '```json\n{"ok":true,"count":3}\n```',
              'sent_at': '2026-12-09T01:06:00Z',
              'delivered': 1,
            },
            {
              'id': 103,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '```json\n{invalid_json: }\n```',
              'sent_at': '2026-12-09T01:07:00Z',
              'delivered': 1,
            },
          ],
        );
        final controller = await _createController(
          fake,
          language: AppLanguage.en,
        );
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        // 1) Copy CSV button >= 48dp copies exact RFC 4180 CSV.
        final csvBtn = find.byKey(const ValueKey('md-table-copy-csv-btn-0'));
        // Full-width document replies make the timeline taller than the old
        // narrow bubbles, so park the list at the top before hit-testing the
        // table toolbar (it must not sit under the app bar band).
        await tester.drag(find.byType(ListView).first, const Offset(0, 2000));
        await tester.pumpAndSettle();
        await tester.ensureVisible(csvBtn);
        await tester.pumpAndSettle();
        expect(csvBtn, findsOneWidget);
        expect(tester.getSize(csvBtn).width, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(csvBtn).height, greaterThanOrEqualTo(48.0));
        await tester.tap(csvBtn);
        await tester.pumpAndSettle();
        expect(
          copiedClipboardText,
          'Bot,Status\nOps,"Ready, OK"\nQA,Done',
        );

        // 2) Valid JSON block has single Pretty JSON toggle; malformed block does not crash or show broken toggle.
        final prettyBtns = find.byKey(const ValueKey('code-pretty-json-btn'));
        expect(prettyBtns, findsOneWidget);
        await tester.ensureVisible(prettyBtns);
        expect(tester.getSize(prettyBtns).height, greaterThanOrEqualTo(48.0));
        expect(find.text('{"ok":true,"count":3}'), findsOneWidget);

        await tester.tap(prettyBtns);
        await tester.pumpAndSettle();
        expect(find.textContaining('  "ok": true,'), findsOneWidget);
        expect(find.text('Raw JSON'), findsOneWidget);

        // Toggle back to compact JSON.
        await tester.tap(prettyBtns);
        await tester.pumpAndSettle();
        expect(find.text('{"ok":true,"count":3}'), findsOneWidget);

        // Malformed JSON still rendered safely.
        expect(find.text('{invalid_json: }'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('R9 #92 & R10 #102 — Windowing, Haptics & Deep-Link Auto-Expand', () {
    testWidgets(
      'windows 150 messages to latest 120 behind >=48dp chat-load-older-btn and respects peers_bridge.hapticsEnabled',
      (tester) async {
        var hapticCalls = 0;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (MethodCall call) async {
            if (call.method == 'HapticFeedback.vibrate') {
              hapticCalls++;
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });

        final msgs = List<Map<String, dynamic>>.generate(150, (i) {
          final id = i + 1;
          final ts = DateTime.utc(2026, 12, 9, 0, 0).add(Duration(minutes: i));
          return {
            'id': id,
            'from_id': i.isEven ? 'b1' : 'me1',
            'from_alias': i.isEven ? '운영봇' : 'CEO',
            'to_id': i.isEven ? 'me1' : 'b1',
            'room_id': 'direct:b1',
            'text': '메시지 #$id',
            'sent_at': ts.toIso8601String(),
            'delivered': 1,
          };
        });

        // 1) With hapticsEnabled = false -> no haptic calls.
        final fakeDisabled = _R610FakeHub(messages: msgs);
        final ctrlDisabled = await _createController(
          fakeDisabled,
          initialPrefs: {'peers_bridge.hapticsEnabled': false},
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(
              controller: ctrlDisabled,
              roomId: 'direct:b1',
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('chat-zen-mode-btn')));
        await tester.pumpAndSettle();
        expect(hapticCalls, 0);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        ctrlDisabled.dispose();
        await fakeDisabled.dispose();

        // 2) With hapticsEnabled = true (default) -> windowing + load older button + haptics.
        final fake = _R610FakeHub(messages: msgs);
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        // Scroll to top of windowed list to reveal chat-load-older-btn.
        final listView = find.byType(ListView).last;
        await tester.drag(listView, const Offset(0, 50000));
        await tester.pumpAndSettle();
        // Repeat a couple of drags if ListView is tall.
        for (var i = 0; i < 6; i++) {
          if (find
              .byKey(const ValueKey('chat-load-older-btn'))
              .evaluate()
              .isNotEmpty) {
            break;
          }
          await tester.drag(listView, const Offset(0, 5000));
          await tester.pumpAndSettle();
        }

        final loadOlderBtn = find.byKey(const ValueKey('chat-load-older-btn'));
        expect(loadOlderBtn, findsOneWidget);
        expect(tester.getSize(loadOlderBtn).height, greaterThanOrEqualTo(48.0));
        expect(
          find.descendant(
            of: loadOlderBtn,
            matching: find.textContaining('30'),
          ),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('msg-bubble-1')), findsNothing);

        await tester.tap(loadOlderBtn);
        await tester.pumpAndSettle();
        expect(hapticCalls, greaterThan(0));
        // After expanding window (120 -> 240), all 150 messages are inside window so button hides.
        expect(loadOlderBtn, findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'deep-link jump auto-expands both the chat window and a collapsed >1200-char target message',
      (tester) async {
        final longTargetText = _makeLongMessage(
          28,
          tailMarker: 'DEEP_LINK_EXPANDED_TAIL_1',
        );
        final msgs = List<Map<String, dynamic>>.generate(140, (i) {
          final id = i + 1;
          final ts = DateTime.utc(2026, 12, 9, 0, 0).add(Duration(minutes: i));
          return {
            'id': id,
            'from_id': 'b1',
            'from_alias': '운영봇',
            'to_id': 'me1',
            'room_id': 'direct:b1',
            'text': id == 1 ? longTargetText : '일반 메시지 #$id',
            'sent_at': ts.toIso8601String(),
            'delivered': 1,
          };
        });

        final fake = _R610FakeHub(messages: msgs);
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        // Queue pending deep-link jump to message #1 (outside latest 120 AND >1200 chars!).
        controller.setPendingJumpMessage('direct:b1', 1);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        // Message #1 is now mounted AND auto-expanded (tail visible, toggle reads 접기).
        expect(find.byKey(const ValueKey('msg-bubble-1')), findsOneWidget);
        expect(
          find.textContaining('DEEP_LINK_EXPANDED_TAIL_1'),
          findsOneWidget,
        );
        expect(find.text('접기'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group(
    'R10 #103 & #104 — Capstone Matrix: Phone 360x640 @ 1.3x + Tablet 1024x768, Light & Dark WCAG AA',
    () {
      testWidgets(
        'zero overflow, >=48x48dp targets, WCAG AA >=4.5:1 contrast, and zero leaked timers across phone 360x640 @ 1.3x AND tablet 1024x768 in BOTH light & dark themes',
        (tester) async {
          final overflowErrors = <String>[];
          final prevOnError = FlutterError.onError;
          FlutterError.onError = (details) {
            final msg = details.exceptionAsString();
            if (msg.contains('overflowed') ||
                msg.contains('RenderFlex') ||
                msg.contains('hasSize') ||
                msg.contains('unbounded')) {
              overflowErrors.add(msg);
            }
            prevOnError?.call(details);
          };
          addTearDown(() => FlutterError.onError = prevOnError);
          addTearDown(tester.view.reset);

          const voiceChannel = MethodChannel('test.peers_bridge/voice_matrix');
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            voiceChannel,
            (MethodCall call) async => call.method == 'speak' ? true : null,
          );
          addTearDown(() {
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              voiceChannel,
              null,
            );
          });

          final longBody = _makeLongMessage(26, tailMarker: 'MATRIX_TAIL');
          final matrixMessages = [
            {
              'id': 1,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': longBody,
              'sent_at': '2026-12-09T01:01:00Z',
              'delivered': 1,
            },
            {
              'id': 2,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text':
                  '| 항목 | 값 |\n|---|---|\n| 상태 | 정상 |\n\n'
                  '```json\n{"status":"ok","round":10}\n```',
              'sent_at': '2026-12-09T01:02:00Z',
              'delivered': 1,
            },
          ];

          final viewports = [
            (name: 'phone-360x640@1.3x', size: const Size(360, 640), scale: 1.3),
            (name: 'tablet-1024x768', size: const Size(1024, 768), scale: 1.0),
          ];
          final themes = [
            (
              name: 'light',
              theme: buildLightTheme(),
              headerBg: AppColors.chatHeaderLight,
              ttsBg: const Color(0xFFF0FDFA),
              zenBg: const Color(0xFFF0FDFA),
              codeBg: const Color(0xFFF1F5F9),
              bubbleBg: AppColors.peerBubbleLight,
              errorCardBg: AppColors.lightCard,
              retryBtnBg: AppColors.chatUnreadLight,
            ),
            (
              name: 'dark',
              theme: buildDarkTheme(),
              headerBg: AppColors.chatHeaderDark,
              ttsBg: AppColors.darkCard,
              zenBg: AppColors.primaryBg,
              codeBg: const Color(0xFF0E1520),
              bubbleBg: AppColors.peerBubbleDark,
              errorCardBg: AppColors.darkCard,
              retryBtnBg: AppColors.teal,
            ),
          ];

          for (final vp in viewports) {
            tester.view.physicalSize = vp.size;
            tester.view.devicePixelRatio = 1.0;

            for (final th in themes) {
              final label = '${vp.name}/${th.name}';
              final voiceService = VoiceService(
                channel: voiceChannel,
                isAndroidOverride: true,
              );
              final fake = _R610FakeHub(messages: matrixMessages);
              final controller = await _createController(fake);
              final hubId = controller.activeHub!.id;
              final prefs = await SharedPreferences.getInstance();
              await prefs.setString(
                'peers_bridge.msgReactions.$hubId.direct:b1',
                jsonEncode({
                  '2': ['✅'],
                }),
              );

              await tester.pumpWidget(
                MaterialApp(
                  theme: th.theme,
                  builder: (ctx, child) => MediaQuery(
                    data: MediaQuery.of(
                      ctx,
                    ).copyWith(textScaler: TextScaler.linear(vp.scale)),
                    child: child!,
                  ),
                  home: ChatRoomScreen(
                    controller: controller,
                    roomId: 'direct:b1',
                    voiceService: voiceService,
                  ),
                ),
              );
              await tester.pumpAndSettle();

              // 1) Zen button >= 48dp & WCAG AA contrast on AppBar header.
              final zenBtn = find.byKey(const ValueKey('chat-zen-mode-btn'));
              expect(zenBtn, findsOneWidget, reason: label);
              expect(tester.getSize(zenBtn).width, greaterThanOrEqualTo(48.0));
              expect(tester.getSize(zenBtn).height, greaterThanOrEqualTo(48.0));
              final zenIcon = tester.widget<Icon>(
                find.descendant(of: zenBtn, matching: find.byType(Icon)),
              );
              expect(
                _contrastRatio(zenIcon.color!, th.headerBg),
                greaterThanOrEqualTo(4.5),
                reason: '$label zen icon contrast',
              );

              // Activate Zen mode -> verify Exit Zen >= 48dp & WCAG AA.
              await tester.tap(zenBtn);
              await tester.pumpAndSettle();
              final exitZenBtn = find.byKey(const ValueKey('chat-zen-exit-btn'));
              expect(exitZenBtn, findsOneWidget, reason: label);
              expect(
                tester.getSize(exitZenBtn).height,
                greaterThanOrEqualTo(48.0),
              );
              final exitZenText = tester.widget<Text>(
                find.descendant(of: exitZenBtn, matching: find.text('Exit Zen')),
              );
              expect(
                _contrastRatio(exitZenText.style!.color!, th.zenBg),
                greaterThanOrEqualTo(4.5),
                reason: '$label Exit Zen contrast',
              );

              // 2) Start TTS -> verify mini-player controls >= 48dp & WCAG AA.
              // Full-width document replies make the timeline taller, so make
              // sure the listen affordance for msg #2 is actually built first.
              final speakFinder = find.byKey(const ValueKey('msg-speak-2'));
              if (speakFinder.evaluate().isEmpty) {
                await tester.scrollUntilVisible(
                  speakFinder,
                  200,
                  scrollable: find.byType(Scrollable).first,
                );
                await tester.pumpAndSettle();
              }
              await tester.tap(speakFinder);
              await tester.pumpAndSettle();
              final speedBtn = find.byKey(const ValueKey('chat-tts-speed-btn'));
              final stopBtn = find.byKey(const ValueKey('chat-tts-stop-btn'));
              expect(
                tester.getSize(speedBtn).height,
                greaterThanOrEqualTo(48.0),
              );
              expect(
                tester.getSize(stopBtn).height,
                greaterThanOrEqualTo(48.0),
              );
              final speedText = tester.widget<Text>(
                find.descendant(of: speedBtn, matching: find.byType(Text)),
              );
              expect(
                _contrastRatio(speedText.style!.color!, th.ttsBg),
                greaterThanOrEqualTo(4.5),
                reason: '$label TTS speed contrast',
              );
              final stopIcon = tester.widget<Icon>(
                find.descendant(of: stopBtn, matching: find.byType(Icon)),
              );
              expect(
                _contrastRatio(stopIcon.color!, th.ttsBg),
                greaterThanOrEqualTo(4.5),
                reason: '$label TTS stop contrast',
              );

              // 3) Copy CSV & Pretty JSON buttons >= 48dp & WCAG AA.
              final csvBtn = find.byKey(
                const ValueKey('md-table-copy-csv-btn-0'),
              );
              final prettyBtn = find.byKey(
                const ValueKey('code-pretty-json-btn'),
              );
              await tester.ensureVisible(csvBtn);
              expect(tester.getSize(csvBtn).height, greaterThanOrEqualTo(48.0));
              final csvText = tester.widget<Text>(
                find.descendant(of: csvBtn, matching: find.byType(Text)),
              );
              expect(
                _contrastRatio(csvText.style!.color!, th.bubbleBg),
                greaterThanOrEqualTo(4.5),
                reason: '$label Copy CSV contrast',
              );
              await tester.ensureVisible(prettyBtn);
              expect(
                tester.getSize(prettyBtn).height,
                greaterThanOrEqualTo(48.0),
              );
              final prettyText = tester.widget<Text>(
                find.descendant(of: prettyBtn, matching: find.byType(Text)),
              );
              expect(
                _contrastRatio(prettyText.style!.color!, th.codeBg),
                greaterThanOrEqualTo(4.5),
                reason: '$label Pretty JSON contrast',
              );

              // Stop TTS and exit Zen before unmount.
              await tester.tap(stopBtn);
              await tester.tap(exitZenBtn);
              await tester.pumpAndSettle();

              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pump();
              controller.dispose();
              await fake.dispose();

              // 4) Error card WCAG AA & >= 48dp check in same viewport/theme.
              final errFake = _R610FakeHub(
                snapshotMessages: const [],
                failMessagesAlways: true,
              );
              final errCtrl = await _createController(errFake);
              await tester.pumpWidget(
                MaterialApp(
                  theme: th.theme,
                  builder: (ctx, child) => MediaQuery(
                    data: MediaQuery.of(
                      ctx,
                    ).copyWith(textScaler: TextScaler.linear(vp.scale)),
                    child: child!,
                  ),
                  home: ChatRoomScreen(
                    controller: errCtrl,
                    roomId: 'direct:b1',
                  ),
                ),
              );
              await tester.pumpAndSettle();

              final retryBtn = find.byKey(
                const ValueKey('chat-error-retry-btn'),
              );
              expect(retryBtn, findsOneWidget, reason: '$label error card');
              expect(
                tester.getSize(retryBtn).height,
                greaterThanOrEqualTo(48.0),
              );
              final retryText = tester.widget<Text>(
                find.descendant(of: retryBtn, matching: find.byType(Text)),
              );
              expect(
                _contrastRatio(retryText.style!.color!, th.retryBtnBg),
                greaterThanOrEqualTo(4.5),
                reason: '$label error retry contrast',
              );
              final errCardTitle = tester.widget<Text>(
                find.text('대화를 불러오지 못했습니다'),
              );
              expect(
                _contrastRatio(errCardTitle.style!.color!, th.errorCardBg),
                greaterThanOrEqualTo(4.5),
                reason: '$label error title contrast',
              );

              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pump();
              errCtrl.dispose();
              await errFake.dispose();
            }
          }

          expect(
            overflowErrors,
            isEmpty,
            reason:
                'Expected zero overflows/constraint errors across phone 360x640@1.3x + tablet 1024x768 light/dark: $overflowErrors',
          );
        },
      );
    },
  );
}
