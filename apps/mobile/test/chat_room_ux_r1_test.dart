import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _R1FakeHub {
  _R1FakeHub({
    List<Map<String, dynamic>>? messages,
    List<Map<String, dynamic>>? rooms,
  }) : messages =
           messages ??
           [
             {
               'id': 1,
               'from_id': 'b1',
               'from_alias': '운영봇',
               'to_id': 'me1',
               'room_id': 'direct:b1',
               'text': '안녕하세요! 무엇을 도와드릴까요?',
               'sent_at': '2026-12-08T01:00:00Z',
               'delivered': 1,
             },
           ],
       rooms =
           rooms ??
           [
             {
               'id': 'grp:ops',
               'name': '운영 점검 그룹방 이름이 매우 길어져도 오버플로우 없이 표시',
               'members': ['b1', 'b2'],
             },
           ];

  final List<StreamController<List<int>>> _sse = [];
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> rooms;
  final List<Map<String, dynamic>> createdTasks = [];

  int nextMsgId = 100;
  bool failSnapshot = false;
  bool omitSnapshotMessages = false;
  bool failSend = false;
  Completer<void>? sendGate;
  int snapshotRequests = 0;

  http.StreamedResponse _jsonResp(Object data, [int status = 200]) {
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(data))),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient.streaming((req, bodyStream) async {
      final rawBody = await bodyStream.bytesToString();
      Map<String, dynamic> decoded = {};
      if (rawBody.trim().isNotEmpty) {
        try {
          final obj = jsonDecode(rawBody);
          if (obj is Map<String, dynamic>) decoded = obj;
        } catch (_) {}
      }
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
        snapshotRequests++;
        if (failSnapshot) {
          return http.StreamedResponse(
            Stream.value(utf8.encode('Service Unavailable')),
            503,
          );
        }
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
              'status': 'offline',
            },
          ],
          'recent_messages': omitSnapshotMessages ? const [] : messages,
          'rooms': rooms,
          'tasks': const [],
          'task_counts': const {},
        });
      }

      if (p.endsWith('/api/messages') && req.method == 'GET') {
        final roomParam = req.url.queryParameters['room_id'];
        final filtered = roomParam == null || roomParam.isEmpty
            ? messages
            : messages.where((m) => m['room_id'] == roomParam).toList();
        return _jsonResp({'messages': filtered, 'has_more': false});
      }

      if (p.endsWith('/api/messages') && req.method == 'POST') {
        if (sendGate != null && !sendGate!.isCompleted) {
          await sendGate!.future;
        }
        if (failSend) {
          return http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode({'error': 'network boom'}))),
            500,
            headers: const {'content-type': 'application/json'},
          );
        }
        final id = nextMsgId++;
        messages.add({
          'id': id,
          'from_id': decoded['from_id'] ?? 'me1',
          'from_alias': 'CEO',
          'to_id': decoded['to_id'] ?? 'b1',
          'room_id': decoded['room_id'] ?? 'direct:b1',
          'text': decoded['text'] ?? '',
          'reply_to_id': decoded['reply_to_id'],
          'sent_at': '2026-12-08T02:00:00Z',
          'delivered': 1,
        });
        return _jsonResp({'ok': true, 'id': id});
      }

      if (p.endsWith('/attachments') && req.method == 'POST') {
        if (sendGate != null && !sendGate!.isCompleted) {
          await sendGate!.future;
        }
        return _jsonResp({
          'id': 'att-1',
          'filename': 'spec.txt',
          'mime_type': 'text/plain',
          'size_bytes': 3,
        }, 201);
      }

      if (p.endsWith('/api/messages/ack') && req.method == 'POST') {
        return _jsonResp({'ok': true});
      }

      if (p.endsWith('/api/tasks') && req.method == 'POST') {
        createdTasks.add(decoded);
        return _jsonResp({'ok': true, 'id': createdTasks.length});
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
    for (final c in _sse) {
      if (!c.isClosed) await c.close();
    }
  }
}

Future<HubController> _createController(
  _R1FakeHub fake, {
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
  return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
}

double _contrastRatio(Color fg, Color bg) {
  final blendedFg = Color.alphaBlend(fg, bg);
  final l1 = _relativeLuminance(blendedFg);
  final l2 = _relativeLuminance(bg);
  final lighter = math.max(l1, l2);
  final darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Issue #11 — Unified Offline / Reconnecting Banner', () {
    testWidgets(
      'renders non-blocking connection banner with Semantics(liveRegion) and Retry button recovers to live',
      (tester) async {
        final fake = _R1FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        // Transition to disconnected state.
        controller.disconnect();
        expect(controller.connectionState, HubConnectionState.disconnected);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        final bannerFinder = find.byKey(const ValueKey('chat-connection-banner'));
        expect(bannerFinder, findsOneWidget);
        expect(find.text('오프라인 · 연결 끊김'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('chat-connection-retry-btn')),
          findsOneWidget,
        );

        // Verify liveRegion semantics wraps the connection banner.
        final semWidget = tester.widget<Semantics>(
          find.ancestor(of: bannerFinder, matching: find.byType(Semantics)).first,
        );
        expect(semWidget.properties.liveRegion, isTrue);

        // Tap Retry -> reconnects and hides banner.
        await tester.tap(find.byKey(const ValueKey('chat-connection-retry-btn')));
        await tester.pumpAndSettle();

        expect(controller.connectionState, HubConnectionState.live);
        expect(bannerFinder, findsNothing);
      },
    );

    testWidgets(
      'shows reconnecting / offline status in EN and light/dark themes',
      (tester) async {
        final fake = _R1FakeHub()..failSnapshot = true;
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
        await tester.pump();
        expect(
          find.byKey(const ValueKey('chat-connection-banner')),
          findsOneWidget,
        );
        expect(find.text('Reconnecting…'), findsOneWidget);

        // Let bounded retries finish -> error/disconnected banner.
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump();
        expect(find.text('Offline · Disconnected'), findsOneWidget);
        expect(find.text('Retry'), findsOneWidget);
      },
    );
  });

  group('Issue #12 — Draft Persistence, Unread Divider, Search & Reply Quote Jump', () {
    testWidgets(
      'saves per-room draft to SharedPreferences, restores on reopen, isolates rooms, and clears on send',
      (tester) async {
        final fake = _R1FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        final hubId = controller.activeHub?.id ?? 'default';
        final draftKeyB1 = 'peers_bridge.draft.$hubId.direct:b1';

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byType(TextField).last,
          '임시 저장 초안 메시지',
        );
        // Wait past the 250ms debounce timer.
        await tester.pump(const Duration(milliseconds: 350));

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(draftKeyB1), '임시 저장 초안 메시지');

        // Open a different room -> draft does not bleed over.
        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(
              key: const ValueKey('room-b2'),
              controller: controller,
              roomId: 'direct:b2',
            ),
          ),
        );
        await tester.pumpAndSettle();
        final b2Field = tester.widget<TextField>(find.byType(TextField).last);
        expect(b2Field.controller?.text, isEmpty);

        // Reopen direct:b1 -> draft restores with cursor at end.
        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(
              key: const ValueKey('room-b1-reopened'),
              controller: controller,
              roomId: 'direct:b1',
            ),
          ),
        );
        await tester.pumpAndSettle();
        final restoredField = tester.widget<TextField>(
          find.byType(TextField).last,
        );
        expect(restoredField.controller?.text, '임시 저장 초안 메시지');
        expect(
          restoredField.controller?.selection.baseOffset,
          '임시 저장 초안 메시지'.length,
        );

        // Send -> clears persisted draft immediately.
        await tester.tap(find.byKey(const ValueKey('chat-send-btn')));
        await tester.pumpAndSettle();
        expect(prefs.getString(draftKeyB1), isNull);
      },
    );

    testWidgets(
      'renders exact unread divider right before the first unread incoming message and clears on send',
      (tester) async {
        final fake = _R1FakeHub(
          messages: [
            {
              'id': 10,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '읽은 메시지 10',
              'sent_at': '2026-12-08T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 11,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '내가 보낸 미전달 메시지 11',
              'sent_at': '2026-12-08T01:01:00Z',
              'delivered': 0,
            },
            {
              'id': 12,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '첫 번째 안읽은 메시지 12',
              'sent_at': '2026-12-08T01:02:00Z',
              'delivered': 0,
            },
            {
              'id': 13,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '두 번째 안읽은 메시지 13',
              'sent_at': '2026-12-08T01:03:00Z',
              'delivered': 0,
            },
          ],
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        expect(controller.unreadCountForRoom('direct:b1'), 2);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        final dividerFinder = find.byKey(const Key('chat-unread-divider'));
        expect(dividerFinder, findsOneWidget);
        expect(find.text('여기까지 읽었습니다'), findsOneWidget);

        // Verify divider sits between msg 11 and msg 12 (above msg 12, below msg 11).
        final dividerY = tester.getTopLeft(dividerFinder).dy;
        final msg11Y = tester
            .getTopLeft(find.byKey(const ValueKey('msg-bubble-11')))
            .dy;
        final msg12Y = tester
            .getTopLeft(find.byKey(const ValueKey('msg-bubble-12')))
            .dy;
        expect(dividerY, greaterThan(msg11Y));
        expect(dividerY, lessThan(msg12Y));

        // Sending a message clears the unread divider.
        await tester.enterText(find.byType(TextField).last, '확인했습니다');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('chat-send-btn')));
        await tester.pumpAndSettle();
        expect(dividerFinder, findsNothing);
      },
    );

    testWidgets(
      'in-room search opens, counts i / N matches, navigates Prev/Next, and closes',
      (tester) async {
        final fake = _R1FakeHub(
          messages: [
            {
              'id': 1,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '배포 체크리스트 1번 확인',
              'sent_at': '2026-12-08T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 2,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '일반 대화 내용',
              'sent_at': '2026-12-08T01:01:00Z',
              'delivered': 1,
            },
            {
              'id': 3,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '배포 완료 리포트 전달',
              'sent_at': '2026-12-08T01:02:00Z',
              'delivered': 1,
            },
            {
              'id': 4,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '다음 배포 일정 공유',
              'sent_at': '2026-12-08T01:03:00Z',
              'delivered': 1,
            },
          ],
        );
        final controller = await _createController(fake);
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

        expect(find.byKey(const Key('chat-search-bar')), findsNothing);
        await tester.tap(find.byKey(const Key('chat-search-toggle')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('chat-search-bar')), findsOneWidget);
        expect(find.text('0 / 0'), findsOneWidget);

        await tester.enterText(find.byKey(const Key('chat-search-input')), '배포');
        await tester.pumpAndSettle();
        expect(find.text('1 / 3'), findsOneWidget);

        await tester.tap(find.byKey(const Key('chat-search-next')));
        await tester.pumpAndSettle();
        expect(find.text('2 / 3'), findsOneWidget);

        await tester.tap(find.byKey(const Key('chat-search-next')));
        await tester.pumpAndSettle();
        expect(find.text('3 / 3'), findsOneWidget);

        await tester.tap(find.byKey(const Key('chat-search-prev')));
        await tester.pumpAndSettle();
        expect(find.text('2 / 3'), findsOneWidget);

        await tester.tap(find.byKey(const Key('chat-search-close')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('chat-search-bar')), findsNothing);

        // Drain highlight timer cleanly.
        await tester.pump(const Duration(milliseconds: 1300));
      },
    );

    testWidgets(
      'tapping reply quote jumps to original message and applies temporary highlight',
      (tester) async {
        final fake = _R1FakeHub(
          messages: [
            {
              'id': 10,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '원본 보고서 메시지입니다',
              'sent_at': '2026-12-08T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 20,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '이 보고서 아주 좋습니다',
              'reply_to_id': 10,
              'sent_at': '2026-12-08T01:01:00Z',
              'delivered': 1,
            },
          ],
        );
        final controller = await _createController(fake);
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

        final beforeBubble = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('msg-bubble-10')),
        );
        final beforeDeco = beforeBubble.decoration! as BoxDecoration;
        expect(beforeDeco.border, isNull);

        await tester.tap(find.byKey(const ValueKey('msg-quote-jump-20')));
        await tester.pump(const Duration(milliseconds: 250));

        final highlightedBubble = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('msg-bubble-10')),
        );
        final highlightedDeco = highlightedBubble.decoration! as BoxDecoration;
        expect(highlightedDeco.border, isNotNull);

        // Highlight clears after ~1.2s.
        await tester.pump(const Duration(milliseconds: 1300));
        final clearedBubble = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('msg-bubble-10')),
        );
        final clearedDeco = clearedBubble.decoration! as BoxDecoration;
        expect(clearedDeco.border, isNull);
      },
    );

    testWidgets(
      'iterative offscreen quote jump reaches target id 45 across 90 variable-height messages',
      (tester) async {
        final tallBody = List.generate(
          8,
          (line) =>
              '긴 멀티라인 보고서 문단 ${line + 1}: 변수 높이 리스트뷰에서 스크롤 추정 오차를 유발하는 상세 내용입니다.',
        ).join('\n');
        final fake = _R1FakeHub(
          messages: [
            for (var i = 1; i <= 90; i++)
              {
                'id': i,
                'from_id': i.isOdd ? 'b1' : 'me1',
                'from_alias': i.isOdd ? '운영봇' : 'CEO',
                'to_id': i.isOdd ? 'me1' : 'b1',
                'room_id': 'direct:b1',
                'text': i < 45
                    ? '[$i] $tallBody'
                    : (i == 45
                          ? '타겟 원본 메시지 #45 — 여기로 정확히 점프해야 합니다'
                          : '짧은 메시지 #$i'),
                if (i == 90) 'reply_to_id': 45,
                'sent_at':
                    '2026-12-08T01:${(i ~/ 60).toString().padLeft(2, '0')}:${(i % 60).toString().padLeft(2, '0')}Z',
                'delivered': 1,
              },
          ],
        );
        final controller = await _createController(fake);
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

        // Starting at bottom: message 90 quote card is built, target 45 is offscreen.
        final quoteFinder = find.byKey(const ValueKey('msg-quote-jump-90'));
        expect(quoteFinder, findsOneWidget);
        expect(find.byKey(const ValueKey('msg-bubble-45')), findsNothing);

        // Reply quote card exposes Tooltip alongside Semantics.
        final tooltipWidget = tester.widget<Tooltip>(
          find
              .ancestor(of: quoteFinder, matching: find.byType(Tooltip))
              .first,
        );
        expect(tooltipWidget.message, '원본 메시지로 이동');

        await tester.tap(quoteFinder);
        await tester.pumpAndSettle();

        final targetFinder = find.byKey(const ValueKey('msg-bubble-45'));
        expect(targetFinder, findsOneWidget);

        // Verify target bubble actually scrolled inside the ListView viewport.
        final listRect = tester.getRect(find.byType(ListView).first);
        final targetRect = tester.getRect(targetFinder);
        expect(targetRect.bottom, greaterThan(listRect.top));
        expect(targetRect.top, lessThan(listRect.bottom));

        // Drain highlight timer cleanly.
        await tester.pump(const Duration(milliseconds: 1300));
      },
    );

    testWidgets(
      'captures unread divider watermark on initial loadRoomInitial when room was not pre-cached in snapshot',
      (tester) async {
        final fake = _R1FakeHub(
          messages: [
            {
              'id': 201,
              'from_id': 'b2',
              'from_alias': '리서치봇',
              'to_id': 'me1',
              'room_id': 'direct:b2',
              'text': '읽은 메시지 201',
              'sent_at': '2026-12-08T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 202,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b2',
              'room_id': 'direct:b2',
              'text': '내가 보낸 미전달 메시지 202',
              'sent_at': '2026-12-08T01:01:00Z',
              'delivered': 0,
            },
            {
              'id': 203,
              'from_id': 'b2',
              'from_alias': '리서치봇',
              'to_id': 'me1',
              'room_id': 'direct:b2',
              'text': '첫 번째 안읽은 메시지 203',
              'sent_at': '2026-12-08T01:02:00Z',
              'delivered': 0,
            },
            {
              'id': 204,
              'from_id': 'b2',
              'from_alias': '리서치봇',
              'to_id': 'me1',
              'room_id': 'direct:b2',
              'text': '두 번째 안읽은 메시지 204',
              'sent_at': '2026-12-08T01:03:00Z',
              'delivered': 0,
            },
          ],
        )..omitSnapshotMessages = true;

        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        // Room was NOT pre-cached in snapshot.
        expect(controller.messagesForRoom('direct:b2'), isEmpty);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b2'),
          ),
        );
        await tester.pumpAndSettle();

        final dividerFinder = find.byKey(const Key('chat-unread-divider'));
        expect(dividerFinder, findsOneWidget);
        final dividerY = tester.getTopLeft(dividerFinder).dy;
        final msg202Y = tester
            .getTopLeft(find.byKey(const ValueKey('msg-bubble-202')))
            .dy;
        final msg203Y = tester
            .getTopLeft(find.byKey(const ValueKey('msg-bubble-203')))
            .dy;
        expect(dividerY, greaterThan(msg202Y));
        expect(dividerY, lessThan(msg203Y));
      },
    );

    testWidgets(
      'same-State didUpdateWidget room switch direct:b1 -> direct:b2 updates currentlyOpenRoomId, drafts, and unread state cleanly',
      (tester) async {
        final fake = _R1FakeHub(
          messages: [
            {
              'id': 1,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': 'b1 대화 메시지',
              'sent_at': '2026-12-08T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 2,
              'from_id': 'b2',
              'from_alias': '리서치봇',
              'to_id': 'me1',
              'room_id': 'direct:b2',
              'text': 'b2 안읽은 메시지',
              'sent_at': '2026-12-08T01:01:00Z',
              'delivered': 0,
            },
          ],
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        final hubId = controller.activeHub?.id ?? 'default';
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('peers_bridge.draft.$hubId.direct:b2', 'b2 저장 초안');

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();
        expect(controller.currentlyOpenRoomId, 'direct:b1');

        // Type draft in direct:b1 and open search bar.
        await tester.enterText(find.byType(TextField).last, 'b1 작성 중 초안');
        await tester.pump();
        await tester.tap(find.byKey(const Key('chat-search-toggle')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('chat-search-bar')), findsOneWidget);

        // Switch room on the SAME State (no key change -> invokes didUpdateWidget).
        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b2'),
          ),
        );
        await tester.pumpAndSettle();

        expect(controller.currentlyOpenRoomId, 'direct:b2');
        expect(find.byKey(const Key('chat-search-bar')), findsNothing);
        expect(find.byKey(const Key('chat-unread-divider')), findsOneWidget);
        expect(
          prefs.getString('peers_bridge.draft.$hubId.direct:b1'),
          'b1 작성 중 초안',
        );
        final composerField = tester.widget<TextField>(
          find.byType(TextField).last,
        );
        expect(composerField.controller?.text, 'b2 저장 초안');
      },
    );
  });

  group('Issue #13 — Optimistic Outbound Send & Upgraded Message->Task Sheet', () {
    testWidgets(
      'optimistic bubble appears immediately while sending, transitions to Retry/Discard on failure, and recovers on Retry',
      (tester) async {
        final fake = _R1FakeHub();
        final gate = Completer<void>();
        fake.sendGate = gate;
        final controller = await _createController(fake);
        addTearDown(() async {
          if (!gate.isCompleted) gate.complete();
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

        // 1. Slow send -> immediate optimistic sending bubble & cleared composer.
        await tester.enterText(find.byType(TextField).last, '느린 네트워크 테스트');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('chat-send-btn')));
        await tester.pump();

        expect(
          tester.widget<TextField>(find.byType(TextField).last).controller?.text,
          isEmpty,
        );
        expect(
          find.byKey(const ValueKey('optimistic-msg-opt-1')),
          findsOneWidget,
        );
        expect(find.text('전송 중…'), findsOneWidget);

        // Complete slow send -> optimistic entry removed, canonical message shown.
        gate.complete();
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('optimistic-msg-opt-1')),
          findsNothing,
        );
        expect(find.text('느린 네트워크 테스트'), findsOneWidget);

        // 2. Failing send -> failed optimistic bubble with Retry & Discard.
        fake.sendGate = null;
        fake.failSend = true;
        await tester.enterText(find.byType(TextField).last, '재시도할 메시지');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('chat-send-btn')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('optimistic-msg-opt-2')),
          findsOneWidget,
        );
        expect(find.text('전송 실패'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('optimistic-retry-opt-2')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('optimistic-discard-opt-2')),
          findsOneWidget,
        );

        // Retry after server recovers -> succeeds and clears optimistic overlay.
        fake.failSend = false;
        await tester.tap(find.byKey(const ValueKey('optimistic-retry-opt-2')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('optimistic-msg-opt-2')),
          findsNothing,
        );
        expect(find.text('재시도할 메시지'), findsOneWidget);

        // 3. Failing send + Discard -> removes optimistic bubble cleanly.
        fake.failSend = true;
        await tester.enterText(find.byType(TextField).last, '삭제할 메시지');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('chat-send-btn')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('optimistic-msg-opt-3')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey('optimistic-discard-opt-3')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('optimistic-msg-opt-3')),
          findsNothing,
        );
        expect(find.text('삭제할 메시지'), findsNothing);
      },
    );

    testWidgets(
      'Message->Task sheet prefills first-line title, description, 1:1 bot assignee, forwards room_id & source_message_id, submits priority, and exposes Board CTA',
      (tester) async {
        final fake = _R1FakeHub(
          messages: [
            {
              'id': 50,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '\n주간 장애 리포트 정리\n상세 로그와 원인 분석 포함 부탁드립니다.',
              'sent_at': '2026-12-08T01:00:00Z',
              'delivered': 1,
            },
          ],
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        var openedBoard = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(
              controller: controller,
              roomId: 'direct:b1',
              onOpenBoard: () => openedBoard = true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.longPress(find.byKey(const ValueKey('msg-bubble-50')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('msg-action-add-task')));
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('msg-task-sheet')), findsOneWidget);

        final titleField = tester.widget<TextField>(
          find.byKey(const ValueKey('msg-task-title-field')),
        );
        expect(titleField.controller?.text, '주간 장애 리포트 정리');

        final descField = tester.widget<TextField>(
          find.byKey(const ValueKey('msg-task-desc-field')),
        );
        expect(
          descField.controller?.text,
          '주간 장애 리포트 정리\n상세 로그와 원인 분석 포함 부탁드립니다.',
        );

        // 1:1 room bot assignee should be pre-selected.
        final b1Chip = tester.widget<FilterChip>(
          find.byKey(const ValueKey('msg-task-assignee-b1')),
        );
        expect(b1Chip.selected, isTrue);

        // Change priority to high and submit.
        await tester.tap(find.byKey(const ValueKey('msg-task-priority-high')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-task-submit-btn')));
        await tester.pumpAndSettle();

        expect(fake.createdTasks, hasLength(1));
        expect(fake.createdTasks.single['title'], '주간 장애 리포트 정리');
        expect(fake.createdTasks.single['priority'], 'high');
        expect(fake.createdTasks.single['assignees'], ['b1']);
        expect(fake.createdTasks.single['dispatch'], isFalse);
        expect(fake.createdTasks.single['room_id'], 'direct:b1');
        expect(fake.createdTasks.single['source_message_id'], 50);

        // SnackBar shows with View Board action CTA.
        expect(find.text('업무 등록됨'), findsOneWidget);
        expect(find.text('현황판 보기'), findsOneWidget);
        await tester.tap(find.text('현황판 보기'));
        await tester.pumpAndSettle();
        expect(openedBoard, isTrue);
      },
    );

    testWidgets(
      'Message->Task sheet forwards room_id and omits source_message_id when message id <= 0',
      (tester) async {
        final fake = _R1FakeHub(
          messages: [
            {
              'id': 0,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'grp:ops',
              'text': '로컬 합성 메시지 업무 등록 테스트',
              'sent_at': '2026-12-08T01:00:00Z',
              'delivered': 1,
            },
          ],
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'grp:ops'),
          ),
        );
        await tester.pumpAndSettle();

        await tester.longPress(find.byKey(const ValueKey('msg-bubble-0')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('msg-action-add-task')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('msg-task-submit-btn')));
        await tester.pumpAndSettle();

        expect(fake.createdTasks, hasLength(1));
        expect(fake.createdTasks.single['room_id'], 'grp:ops');
        expect(
          fake.createdTasks.single.containsKey('source_message_id'),
          isFalse,
        );
      },
    );
  });

  group('Issue #14 — Semantics, WCAG AA Contrast & 360x640 Zero-Overflow', () {
    testWidgets(
      'FAB, Send button, Search toggle, and Quote jump expose Semantics labels and WCAG AA contrast passes',
      (tester) async {
        final fake = _R1FakeHub(
          messages: [
            for (var i = 1; i <= 24; i++)
              {
                'id': i,
                'from_id': i.isOdd ? 'b1' : 'me1',
                'from_alias': i.isOdd ? '운영봇' : 'CEO',
                'to_id': i.isOdd ? 'me1' : 'b1',
                'room_id': 'direct:b1',
                'text': '긴 대화 히스토리 메시지 #$i — 스크롤 테스트용 본문입니다.',
                if (i == 2) 'reply_to_id': 1,
                'sent_at': '2026-12-08T01:${i.toString().padLeft(2, '0')}:00Z',
                'delivered': 1,
              },
          ],
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        final semHandle = tester.ensureSemantics();
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(),
              home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
            ),
          );
          await tester.pumpAndSettle();

          // Scroll up to reveal the scroll-to-bottom FAB and message #2 quote card.
          final listView = find.byType(ListView).first;
          await tester.fling(listView, const Offset(0, 1800), 1400);
          await tester.pumpAndSettle();

          // Check real merged Semantics labels on FAB, Send, Search toggle, and Quote jump.
          expect(
            find.bySemanticsLabel(RegExp('맨 아래로 이동')),
            findsOneWidget,
          );
          expect(
            find.bySemanticsLabel('메시지 전송'),
            findsOneWidget,
          );
          expect(
            find.bySemanticsLabel('대화 검색'),
            findsOneWidget,
          );
          expect(
            find.bySemanticsLabel(RegExp('원본 메시지로 이동')),
            findsOneWidget,
          );
        } finally {
          semHandle.dispose();
        }

        // Verify WCAG AA (>= 4.5:1) contrast tokens in light & dark themes.
        expect(
          _contrastRatio(const Color(0xFFB45309), const Color(0xFFFFFBEB)),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          _contrastRatio(const Color(0xFFBE123C), const Color(0xFFFFF1F2)),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          _contrastRatio(const Color(0xFF0D5C55), AppColors.chatBgLight),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          _contrastRatio(const Color(0xFF334948), AppColors.chatBgLight),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          _contrastRatio(const Color(0xFF9EB0C8), AppColors.chatBgDark),
          greaterThanOrEqualTo(4.5),
        );
      },
    );

    testWidgets(
      'zero RenderFlex overflow at 360x640 with textScaler 1.3 in BOTH light & dark themes (KO & EN) and collapses secondary AppBar actions',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final overflowErrors = <FlutterErrorDetails>[];
        final oldOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          if (details.exceptionAsString().contains('overflowed')) {
            overflowErrors.add(details);
          }
          oldOnError?.call(details);
        };
        addTearDown(() => FlutterError.onError = oldOnError);

        for (final lang in [AppLanguage.ko, AppLanguage.en]) {
          for (final theme in [buildLightTheme(), buildDarkTheme()]) {
            final fake = _R1FakeHub(
              messages: [
                {
                  'id': 1,
                  'from_id': 'b1',
                  'from_alias': '운영봇',
                  'to_id': 'me1',
                  'room_id': 'direct:b1',
                  'text': '첫 번째 안읽은 메시지 — 360px 좁은 화면 검증',
                  'sent_at': '2026-12-08T01:00:00Z',
                  'delivered': 0,
                },
                {
                  'id': 2,
                  'from_id': 'me1',
                  'from_alias': 'CEO',
                  'to_id': 'b1',
                  'room_id': 'direct:b1',
                  'text': '답장 테스트 메시지입니다',
                  'reply_to_id': 1,
                  'sent_at': '2026-12-08T01:01:00Z',
                  'delivered': 1,
                },
              ],
            )..failSend = true;

            final controller = await _createController(fake, language: lang);

            await tester.pumpWidget(
              MaterialApp(
                theme: theme,
                home: MediaQuery(
                  data: const MediaQueryData(
                    size: Size(360, 640),
                    textScaler: TextScaler.linear(1.3),
                  ),
                  child: ChatRoomScreen(
                    controller: controller,
                    roomId: 'direct:b1',
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();

            // Narrow viewport (< 400): Search, Voice Call, Overflow menu visible;
            // secondary notify-mute / auto-read-tts collapsed into overflow menu.
            expect(find.byKey(const Key('chat-search-toggle')), findsOneWidget);
            expect(
              find.byKey(const ValueKey('chat-voice-call-btn')),
              findsOneWidget,
            );
            expect(
              find.byKey(const ValueKey('chat-room-menu-btn')),
              findsOneWidget,
            );
            expect(
              find.byKey(const ValueKey('chat-notify-mute-btn')),
              findsNothing,
            );
            expect(
              find.byKey(const ValueKey('chat-auto-read-tts-btn')),
              findsNothing,
            );

            // Open search bar + trigger failed optimistic bubble + offline banner on 360x640 @ 1.3x.
            await tester.tap(find.byKey(const Key('chat-search-toggle')));
            await tester.pumpAndSettle();
            expect(find.byKey(const Key('chat-search-bar')), findsOneWidget);

            await tester.enterText(
              find.byType(TextField).last,
              '좁은 화면 실패 메시지',
            );
            await tester.pump();
            await tester.tap(find.byKey(const ValueKey('chat-send-btn')));
            await tester.pumpAndSettle();

            controller.disconnect();
            await tester.pumpAndSettle();
            expect(
              find.byKey(const ValueKey('chat-connection-banner')),
              findsOneWidget,
            );

            // Also verify group room with member strip at 360x640 @ 1.3x.
            await tester.pumpWidget(
              MaterialApp(
                theme: theme,
                home: MediaQuery(
                  data: const MediaQueryData(
                    size: Size(360, 640),
                    textScaler: TextScaler.linear(1.3),
                  ),
                  child: ChatRoomScreen(
                    controller: controller,
                    roomId: 'grp:ops',
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            controller.dispose();
            addTearDown(fake.dispose);
          }
        }

        expect(
          overflowErrors,
          isEmpty,
          reason:
              'Expected zero RenderFlex overflows at 360x640 with 1.3x textScaler',
        );
      },
    );

    testWidgets(
      'rendered Send button, Send spinner, Scroll-to-bottom FAB meet WCAG AA (>= 4.5:1) in BOTH light & dark themes and quote card exposes EN Tooltip',
      (tester) async {
        for (final entry in [
          (name: 'light', theme: buildLightTheme(), lang: AppLanguage.ko),
          (name: 'dark', theme: buildDarkTheme(), lang: AppLanguage.en),
        ]) {
          final gate = Completer<void>();
          final fake = _R1FakeHub(
            messages: [
              for (var i = 1; i <= 24; i++)
                {
                  'id': i,
                  'from_id': i.isOdd ? 'b1' : 'me1',
                  'from_alias': i.isOdd ? '운영봇' : 'CEO',
                  'to_id': i.isOdd ? 'me1' : 'b1',
                  'room_id': 'direct:b1',
                  'text': '대비 검증용 대화 히스토리 메시지 #$i — 스크롤 및 답장 테스트 본문입니다.',
                  if (i == 24) 'reply_to_id': 23,
                  'sent_at':
                      '2026-12-08T01:${i.toString().padLeft(2, '0')}:00Z',
                  'delivered': 1,
                },
            ],
          )..sendGate = gate;

          final controller = await _createController(
            fake,
            language: entry.lang,
          );

          await tester.pumpWidget(
            MaterialApp(
              theme: entry.theme,
              home: ChatRoomScreen(
                controller: controller,
                roomId: 'direct:b1',
                attachmentPicker: () async => [
                  PendingAttachment(
                    name: 'spec.txt',
                    bytes: Uint8List.fromList([1, 2, 3]),
                  ),
                ],
              ),
            ),
          );
          await tester.pumpAndSettle();

          // 1. Reply quote card Tooltip localized in KO and EN.
          final quoteFinder = find.byKey(const ValueKey('msg-quote-jump-24'));
          final quoteTooltip = tester.widget<Tooltip>(
            find
                .ancestor(of: quoteFinder, matching: find.byType(Tooltip))
                .first,
          );
          expect(
            quoteTooltip.message,
            entry.lang == AppLanguage.ko
                ? '원본 메시지로 이동'
                : 'Jump to original message',
          );

          // 2. Scroll up to reveal Scroll-to-bottom FAB & verify rendered contrast >= 4.5:1.
          await tester.fling(
            find.byType(ListView).first,
            const Offset(0, 1800),
            1400,
          );
          await tester.pumpAndSettle();

          final fabInkFinder = find.byKey(
            const ValueKey('chat-scroll-to-bottom-btn'),
          );
          final fabMaterial = tester.widget<Material>(
            find
                .ancestor(of: fabInkFinder, matching: find.byType(Material))
                .first,
          );
          final fabIcon = tester.widget<Icon>(
            find
                .descendant(of: fabInkFinder, matching: find.byType(Icon))
                .first,
          );
          final fabContrast = _contrastRatio(
            fabIcon.color!,
            fabMaterial.color!,
          );
          expect(
            fabContrast,
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} Scroll-to-bottom FAB contrast $fabContrast',
          );

          // 3. Enabled Send button icon vs background contrast >= 4.5:1.
          await tester.enterText(find.byType(TextField).last, 'WCAG 대비 테스트');
          await tester.pump();
          final sendBtnFinder = find.byKey(const ValueKey('chat-send-btn'));
          final sendBtn = tester.widget<FilledButton>(sendBtnFinder);
          final sendBg = sendBtn.style!.backgroundColor!.resolve(const {})!;
          final sendIcon = tester.widget<Icon>(
            find
                .descendant(of: sendBtnFinder, matching: find.byType(Icon))
                .first,
          );
          final sendFg =
              sendIcon.color ??
              sendBtn.style!.foregroundColor!.resolve(const {})!;
          final sendContrast = _contrastRatio(sendFg, sendBg);
          expect(
            sendContrast,
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} Send button contrast $sendContrast',
          );

          // 4. Attachment-sending spinner vs button background contrast >= 4.5:1.
          await tester.tap(
            find.byTooltip(
              entry.lang == AppLanguage.ko ? '사진·파일 첨부' : 'Attach files',
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(sendBtnFinder);
          await tester.pump();

          final sendingBtn = tester.widget<FilledButton>(sendBtnFinder);
          final sendingBg = sendingBtn.style!.backgroundColor!.resolve(
            const {WidgetState.disabled},
          )!;
          final spinner = tester.widget<CircularProgressIndicator>(
            find.descendant(
              of: sendBtnFinder,
              matching: find.byType(CircularProgressIndicator),
            ),
          );
          final spinnerColor =
              spinner.valueColor?.value ?? spinner.color!;
          final spinnerContrast = _contrastRatio(spinnerColor, sendingBg);
          expect(
            spinnerContrast,
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} Send spinner contrast $spinnerContrast',
          );

          gate.complete();
          await tester.pumpAndSettle();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          controller.dispose();
          addTearDown(fake.dispose);
        }
      },
    );
  });
}
