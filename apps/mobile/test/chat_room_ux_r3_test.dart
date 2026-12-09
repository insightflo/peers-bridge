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
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _R3FakeHub {
  _R3FakeHub({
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
               'text': '첫 번째 메시지입니다.',
               'sent_at': '2026-12-09T01:00:00Z',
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
  final List<Map<String, dynamic>> rooms;
  final List<Map<String, dynamic>> createdTasks = [];
  int nextMsgId = 900;
  int nextTaskId = 100;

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
          'recent_messages': messages,
          'rooms': rooms,
          'tasks': const [],
          'task_counts': const {},
        });
      }

      if (p.endsWith('/api/messages') && req.method == 'GET') {
        final roomParam = req.url.queryParameters['room_id'];
        final filtered =
            roomParam == null || roomParam.isEmpty || roomParam == 'history'
            ? messages
            : messages.where((m) => m['room_id'] == roomParam).toList();
        return _jsonResp({'messages': filtered, 'has_more': false});
      }

      if (p.endsWith('/api/messages') && req.method == 'POST') {
        final id = nextMsgId++;
        messages.add({
          'id': id,
          'from_id': decoded['from_id'] ?? 'me1',
          'from_alias': 'CEO',
          'to_id': decoded['to_id'] ?? 'b1',
          'room_id': decoded['room_id'] ?? 'direct:b1',
          'text': decoded['text'] ?? '',
          'reply_to_id': decoded['reply_to_id'],
          'sent_at': '2026-12-09T03:00:00Z',
          'delivered': 1,
        });
        return _jsonResp({'ok': true, 'id': id});
      }

      if (p.endsWith('/api/messages/ack') && req.method == 'POST') {
        return _jsonResp({'ok': true});
      }

      if (p.endsWith('/api/tasks') && req.method == 'GET') {
        return _jsonResp({'tasks': createdTasks, 'counts': const {}});
      }

      if (p.endsWith('/api/tasks') && req.method == 'POST') {
        final taskId = nextTaskId++;
        final task = {
          'id': taskId,
          'title': decoded['title'] ?? '',
          'description': decoded['description'] ?? '',
          'status': 'todo',
          'priority': decoded['priority'] ?? 'normal',
          'assignees': decoded['assignees'] ?? const [],
          'room_id': decoded['room_id'],
          'source_message_id': decoded['source_message_id'],
          'created_at': '2026-12-09T03:05:00Z',
          'updated_at': '2026-12-09T03:05:00Z',
        };
        createdTasks.add(task);
        return _jsonResp({'ok': true, 'task': task});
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
  _R3FakeHub fake, {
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Issue #33 (M4) — Reply-Thread Pill & _ReplyThreadSheet', () {
    testWidgets(
      'deduplicates group fan-out replies, opens _ReplyThreadSheet with root + chronological replies, jumps to reply, and 1-tap Reply to Thread sets _replyTo & focuses composer',
      (tester) async {
        final fake = _R3FakeHub(
          messages: [
            // Fan-out root broadcast from CEO to b1 & b2 (collapses to primary id 10, ids [10, 11])
            {
              'id': 10,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b1',
              'room_id': 'grp:ops',
              'text': '배포 체크리스트 점검해 주세요.',
              'sent_at': '2026-12-09T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 11,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b2',
              'room_id': 'grp:ops',
              'text': '배포 체크리스트 점검해 주세요.',
              'sent_at': '2026-12-09T01:00:00Z',
              'delivered': 1,
            },
            // Reply 1 targeting sibling fan-out id 11
            {
              'id': 20,
              'from_id': 'b2',
              'from_alias': '리서치봇',
              'to_id': 'me1',
              'room_id': 'grp:ops',
              'text': '리서치봇 점검 완료했습니다.',
              'reply_to_id': 11,
              'sent_at': '2026-12-09T01:02:00Z',
              'delivered': 1,
            },
            // Reply 2 targeting primary id 10
            {
              'id': 21,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'grp:ops',
              'text': '운영봇 서버 상태 정상입니다.',
              'reply_to_id': 10,
              'sent_at': '2026-12-09T01:03:00Z',
              'delivered': 1,
            },
            // Reply 3: fan-out broadcast reply from CEO to b1 & b2 -> MUST count as 1 reply, not 2!
            {
              'id': 30,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b1',
              'room_id': 'grp:ops',
              'text': '둘 다 수고했습니다!',
              'reply_to_id': 10,
              'sent_at': '2026-12-09T01:04:00Z',
              'delivered': 1,
            },
            {
              'id': 31,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b2',
              'room_id': 'grp:ops',
              'text': '둘 다 수고했습니다!',
              'reply_to_id': 10,
              'sent_at': '2026-12-09T01:04:00Z',
              'delivered': 1,
            },
            // Standalone message with 0 replies -> no pill
            {
              'id': 40,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'grp:ops',
              'text': '별도 공지입니다.',
              'sent_at': '2026-12-09T01:10:00Z',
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

        // Fan-out deduplicated count is exactly 3 replies on primary id 10, and none on id 40.
        // Scroll up to id 10 if auto-jump to a newer unanswered message pushed it above the viewport.
        final pillFinder = find.byKey(const ValueKey('msg-thread-pill-10'));
        final messageListScrollable = find.byWidgetPredicate(
          (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
        );
        await tester.scrollUntilVisible(
          pillFinder,
          -150,
          scrollable: messageListScrollable.first,
        );
        await tester.pumpAndSettle();
        expect(pillFinder, findsOneWidget);
        expect(
          find.descendant(of: pillFinder, matching: find.text('💬 3개 답장')),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('msg-thread-pill-40')), findsNothing);

        // Tap pill -> opens _ReplyThreadSheet with root + all 3 replies in chronological order.
        await tester.tap(pillFinder);
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('reply-thread-sheet')), findsOneWidget);
        expect(find.byKey(const ValueKey('thread-root-10')), findsOneWidget);
        final r20 = find.byKey(const ValueKey('thread-reply-20'));
        final r21 = find.byKey(const ValueKey('thread-reply-21'));
        final r30 = find.byKey(const ValueKey('thread-reply-30'));
        expect(r20, findsOneWidget);
        expect(r21, findsOneWidget);
        expect(r30, findsOneWidget);
        expect(tester.getTopLeft(r20).dy, lessThan(tester.getTopLeft(r21).dy));
        expect(tester.getTopLeft(r21).dy, lessThan(tester.getTopLeft(r30).dy));

        // Tapping a reply jumps to and highlights that bubble!
        await tester.tap(r20);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('reply-thread-sheet')), findsNothing);
        final jumpedBubble = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('msg-bubble-20')),
        );
        expect(
          (jumpedBubble.decoration! as BoxDecoration).border,
          Border.all(color: AppColors.lightTeal, width: 1.8),
        );

        // Wait for highlight timer to finish, then re-open thread and tap "Reply to Thread".
        await tester.pump(const Duration(milliseconds: 1300));
        await tester.pumpAndSettle();

        await tester.tap(pillFinder);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('reply-thread-reply-btn')));
        await tester.pumpAndSettle();

        // Sheet closed, _replyTo banner shows root message, and composer TextField has focus!
        expect(find.byKey(const ValueKey('reply-thread-sheet')), findsNothing);
        expect(find.textContaining('배포 체크리스트 점검해 주세요.'), findsWidgets);
        final composer = tester.widget<TextField>(find.byType(TextField).last);
        expect(composer.focusNode, isNotNull);
        expect(composer.focusNode!.hasFocus, isTrue);
      },
    );
  });

  group('Issue #33 (M4) — Tappable Date Separator Pill & _JumpToDateSheet', () {
    testWidgets(
      'lists distinct loaded dates newest-first with counts and jumps offscreen via _jumpToMessageId',
      (tester) async {
        final msgs = <Map<String, dynamic>>[];
        final day1 = DateTime.utc(2026, 12, 7, 1, 0);
        final day2 = DateTime.utc(2026, 12, 8, 1, 0);
        final day3 = DateTime.utc(2026, 12, 9, 1, 0);
        var id = 1;
        for (var i = 0; i < 25; i++) {
          msgs.add({
            'id': id++,
            'from_id': i.isEven ? 'b1' : 'me1',
            'from_alias': i.isEven ? '운영봇' : 'CEO',
            'to_id': i.isEven ? 'me1' : 'b1',
            'room_id': 'direct:b1',
            'text': '12월 7일 메시지 #${i + 1}',
            'sent_at': day1.add(Duration(minutes: i * 2)).toIso8601String(),
            'delivered': 1,
          });
        }
        for (var i = 0; i < 20; i++) {
          msgs.add({
            'id': id++,
            'from_id': i.isEven ? 'b1' : 'me1',
            'from_alias': i.isEven ? '운영봇' : 'CEO',
            'to_id': i.isEven ? 'me1' : 'b1',
            'room_id': 'direct:b1',
            'text': '12월 8일 메시지 #${i + 1}',
            'sent_at': day2.add(Duration(minutes: i * 2)).toIso8601String(),
            'delivered': 1,
          });
        }
        for (var i = 0; i < 15; i++) {
          msgs.add({
            'id': id++,
            'from_id': i.isEven ? 'b1' : 'me1',
            'from_alias': i.isEven ? '운영봇' : 'CEO',
            'to_id': i.isEven ? 'me1' : 'b1',
            'room_id': 'direct:b1',
            'text': '12월 9일 메시지 #${i + 1}',
            'sent_at': day3.add(Duration(minutes: i * 2)).toIso8601String(),
            'delivered': 1,
          });
        }

        final fake = _R3FakeHub(messages: msgs);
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

        // Scroll is near bottom (Dec 9); msg 1 (Dec 7) is offscreen.
        expect(find.byKey(const ValueKey('msg-bubble-1')), findsNothing);

        // Scroll slightly up if needed so date-pill-46 is visible.
        final listScrollable = find.byType(Scrollable).first;
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('date-pill-46')),
          -180,
          scrollable: listScrollable,
        );
        await tester.pumpAndSettle();

        final datePill = find.byKey(const ValueKey('date-pill-46'));
        expect(datePill, findsOneWidget);
        await tester.tap(datePill);
        await tester.pumpAndSettle();

        // _JumpToDateSheet lists all 3 distinct dates newest-first with exact counts.
        expect(find.byKey(const ValueKey('jump-to-date-sheet')), findsOneWidget);
        final itemDay3 = find.byKey(const ValueKey('jump-date-item-46'));
        final itemDay2 = find.byKey(const ValueKey('jump-date-item-26'));
        final itemDay1 = find.byKey(const ValueKey('jump-date-item-1'));
        expect(itemDay3, findsOneWidget);
        expect(itemDay2, findsOneWidget);
        expect(itemDay1, findsOneWidget);

        expect(
          tester.getTopLeft(itemDay3).dy,
          lessThan(tester.getTopLeft(itemDay2).dy),
        );
        expect(
          tester.getTopLeft(itemDay2).dy,
          lessThan(tester.getTopLeft(itemDay1).dy),
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('jump-date-count-46')),
            matching: find.text('15개'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('jump-date-count-26')),
            matching: find.text('20개'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('jump-date-count-1')),
            matching: find.text('25개'),
          ),
          findsOneWidget,
        );

        // Tap oldest date (Dec 7 -> first msg id 1) -> jumps offscreen and highlights msg 1!
        await tester.tap(itemDay1);
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('jump-to-date-sheet')), findsNothing);
        final targetBubble = find.byKey(const ValueKey('msg-bubble-1'));
        expect(targetBubble, findsOneWidget);
        expect(
          (tester.widget<AnimatedContainer>(targetBubble).decoration!
                  as BoxDecoration)
              .border,
          Border.all(color: AppColors.lightTeal, width: 1.8),
        );

        await tester.pump(const Duration(milliseconds: 1300));
        await tester.pumpAndSettle();
      },
    );
  });

  group('Issue #34 (M5) — Multi-Select Message Mode', () {
    testWidgets(
      'enters multi-select via long-press, toggles selection, Select All/Clear, intercepts system back via PopScope, and resets on didUpdateWidget room switch',
      (tester) async {
        final fake = _R3FakeHub(
          messages: [
            {
              'id': 1,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '첫 번째 보고입니다.',
              'sent_at': '2026-12-09T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 2,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '확인했습니다.',
              'sent_at': '2026-12-09T01:01:00Z',
              'delivered': 1,
            },
            {
              'id': 3,
              'from_id': 'b2',
              'from_alias': '리서치봇',
              'to_id': 'me1',
              'room_id': 'direct:b2',
              'text': '다른 방 메시지',
              'sent_at': '2026-12-09T01:02:00Z',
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
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        // Zero-interference: normal mode shows no selection AppBar/bar.
        expect(find.byKey(const Key('chat-multiselect-appbar')), findsNothing);
        expect(find.byKey(const Key('chat-multiselect-bar')), findsNothing);

        // Long-press msg 2 -> tap Select Messages -> msg 2 pre-selected.
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-2')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-action-select')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('chat-multiselect-appbar')), findsOneWidget);
        expect(find.byKey(const Key('chat-multiselect-bar')), findsOneWidget);
        expect(find.text('1개 선택됨'), findsOneWidget);
        expect(find.byKey(const ValueKey('msg-select-check-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('msg-select-check-2')), findsOneWidget);

        // Tap bubble 1 -> toggles to 2 selected.
        await tester.tap(find.byKey(const ValueKey('msg-bubble-1')));
        await tester.pumpAndSettle();
        expect(find.text('2개 선택됨'), findsOneWidget);

        // All selected -> Select All button becomes Clear ('해제'); tapping clears to 0.
        expect(find.text('해제'), findsOneWidget);
        await tester.tap(find.byKey(const Key('chat-multiselect-select-all')));
        await tester.pumpAndSettle();
        expect(find.text('0개 선택됨'), findsOneWidget);

        // Tap Select All again -> selects all 2.
        await tester.tap(find.byKey(const Key('chat-multiselect-select-all')));
        await tester.pumpAndSettle();
        expect(find.text('2개 선택됨'), findsOneWidget);

        // System back (maybePop) is intercepted by PopScope and exits selection mode cleanly
        // without popping the route!
        final navState = tester.state<NavigatorState>(find.byType(Navigator));
        await navState.maybePop();
        await tester.pumpAndSettle();
        expect(find.byType(ChatRoomScreen), findsOneWidget);
        expect(find.byKey(const Key('chat-multiselect-appbar')), findsNothing);
        expect(find.byKey(const Key('chat-multiselect-bar')), findsNothing);

        // Re-enter selection mode, then switch roomId -> didUpdateWidget resets selection mode!
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-action-select')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('chat-multiselect-bar')), findsOneWidget);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b2'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('chat-multiselect-appbar')), findsNothing);
        expect(find.byKey(const Key('chat-multiselect-bar')), findsNothing);
      },
    );

    testWidgets(
      'Batch Copy joins chronological transcript, Batch Star toggles SharedPreferences persistence, and Batch Create Task prefills title+transcript and sends roomId:null in history',
      (tester) async {
        String? copiedClipboard;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                final args = call.arguments as Map<dynamic, dynamic>;
                copiedClipboard = args['text']?.toString();
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
        });

        final fake = _R3FakeHub(
          messages: [
            {
              'id': 1,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': 'API 응답 지연 원인 분석\n세부 로그 첨부합니다.',
              'sent_at': '2026-12-09T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 2,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '인덱스 추가 후 재측정해 주세요.',
              'sent_at': '2026-12-09T01:02:00Z',
              'delivered': 1,
            },
            {
              'id': 3,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '재측정 결과 p95 42ms로 개선되었습니다.',
              'sent_at': '2026-12-09T01:05:00Z',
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
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Batch Copy: select msg 3 first, then msg 1 -> clipboard MUST be chronological!
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-3')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-action-select')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-bubble-1')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('chat-multiselect-copy')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('chat-multiselect-bar')), findsNothing);
        expect(
          copiedClipboard,
          '[운영봇] API 응답 지연 원인 분석\n세부 로그 첨부합니다.\n[운영봇] 재측정 결과 p95 42ms로 개선되었습니다.',
        );

        // 2. Batch Star: select msg 1 + msg 2 -> stars BOTH & persists to SharedPreferences!
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-action-select')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-bubble-2')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('chat-multiselect-star')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('chat-multiselect-bar')), findsNothing);
        expect(find.byKey(const ValueKey('msg-star-indicator-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('msg-star-indicator-2')), findsOneWidget);

        final prefs = await SharedPreferences.getInstance();
        final hubId = controller.activeHub!.id;
        final starKey = 'peers_bridge.starred.$hubId.direct:b1';
        expect(prefs.getStringList(starKey), ['1', '2']);

        // Selecting already-starred msg 1 + msg 2 toggles to Unstar!
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-action-select')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-bubble-2')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('chat-multiselect-star')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('msg-star-indicator-1')), findsNothing);
        expect(find.byKey(const ValueKey('msg-star-indicator-2')), findsNothing);
        expect(prefs.getStringList(starKey), isNull);

        // 3. Batch Create Task in direct:b1 -> prefills clean title + combined transcript.
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-action-select')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-bubble-2')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('chat-multiselect-task')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('chat-multiselect-bar')), findsNothing);
        expect(find.byKey(const ValueKey('msg-task-sheet')), findsOneWidget);

        final titleField = tester.widget<TextField>(
          find.byKey(const ValueKey('msg-task-title-field')),
        );
        final descField = tester.widget<TextField>(
          find.byKey(const ValueKey('msg-task-desc-field')),
        );
        expect(titleField.controller!.text, 'API 응답 지연 원인 분석');
        expect(
          descField.controller!.text,
          '[운영봇] API 응답 지연 원인 분석\n세부 로그 첨부합니다.\n[나] 인덱스 추가 후 재측정해 주세요.',
        );

        await tester.tap(find.byKey(const ValueKey('msg-task-submit-btn')));
        await tester.pumpAndSettle();
        expect(fake.createdTasks.length, 1);
        expect(fake.createdTasks.first['room_id'], 'direct:b1');
        expect(fake.createdTasks.first['source_message_id'], 1);

        // 4. Batch Create Task from 'history' room -> passes roomId: null (NOT 'history')!
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'history'),
          ),
        );
        await tester.pumpAndSettle();

        await tester.longPress(find.byKey(const ValueKey('msg-bubble-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-action-select')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-bubble-2')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('chat-multiselect-task')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-task-submit-btn')));
        await tester.pumpAndSettle();

        expect(fake.createdTasks.length, 2);
        expect(fake.createdTasks.last['room_id'], isNull);
        expect(fake.createdTasks.last['source_message_id'], 1);
      },
    );
  });

  group('Accessibility, WCAG AA Contrast, Touch Targets & 360x640 @ 1.3x', () {
    testWidgets(
      'meets WCAG AA (>= 4.5:1), >= 48x48 dp targets, Tooltip+Semantics, and zero overflow on physical 360x640 @ 1.3x in BOTH light & dark themes',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final overflowErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          if (details.exceptionAsString().contains('overflowed')) {
            overflowErrors.add(details);
          } else {
            prevOnError?.call(details);
          }
        };
        addTearDown(() => FlutterError.onError = prevOnError);

        for (final entry in [
          (name: 'light', theme: buildLightTheme(), lang: AppLanguage.ko),
          (name: 'dark', theme: buildDarkTheme(), lang: AppLanguage.en),
        ]) {
          final isDark = entry.theme.brightness == Brightness.dark;
          final fake = _R3FakeHub(
            messages: [
              {
                'id': 1,
                'from_id': 'b1',
                'from_alias': '운영봇',
                'to_id': 'me1',
                'room_id': 'direct:b1',
                'text': '스레드 루트 메시지입니다. 대비 및 터치 영역을 검증합니다.',
                'sent_at': '2026-12-08T01:00:00Z',
                'delivered': 1,
              },
              {
                'id': 2,
                'from_id': 'me1',
                'from_alias': 'CEO',
                'to_id': 'b1',
                'room_id': 'direct:b1',
                'text': '첫 번째 답장입니다.',
                'reply_to_id': 1,
                'sent_at': '2026-12-09T01:05:00Z',
                'delivered': 1,
              },
              {
                'id': 3,
                'from_id': 'b1',
                'from_alias': '운영봇',
                'to_id': 'me1',
                'room_id': 'direct:b1',
                'text': '두 번째 답장입니다.',
                'reply_to_id': 1,
                'sent_at': '2026-12-09T01:08:00Z',
                'delivered': 1,
              },
            ],
          );
          final controller = await _createController(
            fake,
            language: entry.lang,
          );

          await tester.pumpWidget(
            MaterialApp(
              theme: entry.theme,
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

          // 1. Reply-thread pill >= 48x48 dp + Semantics + Tooltip + WCAG AA >= 4.5:1.
          final threadPill = find.byKey(const ValueKey('msg-thread-pill-1'));
          expect(threadPill, findsOneWidget);
          final threadPillSize = tester.getSize(threadPill);
          expect(threadPillSize.width, greaterThanOrEqualTo(48.0));
          expect(threadPillSize.height, greaterThanOrEqualTo(48.0));
          expect(
            find.ancestor(of: threadPill, matching: find.byType(Tooltip)),
            findsWidgets,
          );
          expect(
            find.ancestor(of: threadPill, matching: find.byType(Semantics)),
            findsWidgets,
          );
          final threadChip = find.byKey(
            const ValueKey('msg-thread-pill-chip-1'),
          );
          final threadChipBg =
              (tester.widget<Container>(threadChip).decoration!
                      as BoxDecoration)
                  .color!;
          final threadChipText = tester.widget<Text>(
            find.descendant(of: threadChip, matching: find.byType(Text)),
          );
          expect(
            _contrastRatio(threadChipText.style!.color!, threadChipBg),
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} reply-thread pill contrast',
          );

          // 2. Date separator pill >= 48x48 dp + Semantics + Tooltip + WCAG AA >= 4.5:1.
          final datePill = find.byKey(const ValueKey('date-pill-1'));
          expect(datePill, findsOneWidget);
          final datePillSize = tester.getSize(datePill);
          expect(datePillSize.width, greaterThanOrEqualTo(48.0));
          expect(datePillSize.height, greaterThanOrEqualTo(48.0));
          expect(
            find.ancestor(of: datePill, matching: find.byType(Tooltip)),
            findsWidgets,
          );
          final dateChip = find.byKey(const ValueKey('date-pill-chip-1'));
          final dateChipBg =
              (tester.widget<Container>(dateChip).decoration! as BoxDecoration)
                  .color!;
          final dateChipText = tester.widget<Text>(
            find.descendant(of: dateChip, matching: find.byType(Text)),
          );
          expect(
            _contrastRatio(dateChipText.style!.color!, dateChipBg),
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} date pill contrast',
          );

          // 3. Open _ReplyThreadSheet at 360x640 @ 1.3x -> verify targets, contrast, zero overflow.
          await tester.tap(threadPill);
          await tester.pumpAndSettle();
          final threadClose = find.byKey(
            const ValueKey('reply-thread-close-btn'),
          );
          expect(tester.getSize(threadClose).width, greaterThanOrEqualTo(48.0));
          expect(
            tester.getSize(threadClose).height,
            greaterThanOrEqualTo(48.0),
          );
          expect(tester.widget<IconButton>(threadClose).tooltip, isNotNull);

          final replyBtnFinder = find.byKey(const Key('reply-thread-reply-btn'));
          expect(
            tester.getSize(replyBtnFinder).height,
            greaterThanOrEqualTo(48.0),
          );
          final replyBtn = tester.widget<FilledButton>(replyBtnFinder);
          final replyBg = replyBtn.style!.backgroundColor!.resolve(const {})!;
          final replyFg = replyBtn.style!.foregroundColor!.resolve(const {})!;
          expect(
            _contrastRatio(replyFg, replyBg),
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} Reply to Thread button contrast',
          );
          await tester.tap(threadClose);
          await tester.pumpAndSettle();

          // 4. Open _JumpToDateSheet at 360x640 @ 1.3x -> verify targets, contrast, zero overflow.
          await tester.ensureVisible(datePill);
          await tester.pumpAndSettle();
          await tester.tap(datePill);
          await tester.pumpAndSettle();
          final dateClose = find.byKey(const ValueKey('jump-date-close-btn'));
          expect(tester.getSize(dateClose).width, greaterThanOrEqualTo(48.0));
          expect(tester.getSize(dateClose).height, greaterThanOrEqualTo(48.0));
          final dateRow = find.byKey(const ValueKey('jump-date-item-2'));
          expect(tester.getSize(dateRow).height, greaterThanOrEqualTo(48.0));
          final countBadge = find.byKey(const ValueKey('jump-date-count-2'));
          final countBg =
              (tester.widget<Container>(countBadge).decoration!
                      as BoxDecoration)
                  .color!;
          final countText = tester.widget<Text>(
            find.descendant(of: countBadge, matching: find.byType(Text)),
          );
          expect(
            _contrastRatio(countText.style!.color!, countBg),
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} jump-to-date count badge contrast',
          );
          await tester.tap(dateClose);
          await tester.pumpAndSettle();

          // 5. Enter Multi-Select Mode at 360x640 @ 1.3x -> verify AppBar + bottom bar targets & contrast!
          await tester.longPress(find.byKey(const ValueKey('msg-bubble-1')));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('msg-action-select')));
          await tester.pumpAndSettle();

          final cancelBtn = find.byKey(const Key('chat-multiselect-cancel'));
          expect(tester.getSize(cancelBtn).width, greaterThanOrEqualTo(48.0));
          expect(tester.getSize(cancelBtn).height, greaterThanOrEqualTo(48.0));
          expect(tester.widget<IconButton>(cancelBtn).tooltip, isNotNull);

          final selectAllBtn = find.byKey(
            const Key('chat-multiselect-select-all'),
          );
          expect(
            tester.getSize(selectAllBtn).width,
            greaterThanOrEqualTo(48.0),
          );
          expect(
            tester.getSize(selectAllBtn).height,
            greaterThanOrEqualTo(48.0),
          );
          final appBarBg = isDark
              ? AppColors.chatHeaderDark
              : AppColors.chatHeaderLight;
          final selectAllFg = tester
              .widget<TextButton>(selectAllBtn)
              .style!
              .foregroundColor!
              .resolve(const {})!;
          expect(
            _contrastRatio(selectAllFg, appBarBg),
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} Select All AppBar button contrast',
          );

          final barBg = isDark ? AppColors.darkChrome : AppColors.lightCard;
          for (final btnKey in const [
            Key('chat-multiselect-copy'),
            Key('chat-multiselect-star'),
            Key('chat-multiselect-task'),
          ]) {
            final btnFinder = find.byKey(btnKey);
            expect(btnFinder, findsOneWidget);
            final size = tester.getSize(btnFinder);
            expect(size.width, greaterThanOrEqualTo(48.0));
            expect(size.height, greaterThanOrEqualTo(48.0));
            expect(
              find.ancestor(of: btnFinder, matching: find.byType(Tooltip)),
              findsWidgets,
            );
            final labelText = tester.widget<Text>(
              find.descendant(of: btnFinder, matching: find.byType(Text)),
            );
            expect(
              _contrastRatio(labelText.style!.color!, barBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} multi-select $btnKey contrast',
            );
          }

          // Checkmark indicator contrast on selected msg 1.
          final checkCircle = find.byKey(const ValueKey('msg-select-check-1'));
          final checkBg =
              (tester.widget<Container>(checkCircle).decoration!
                      as BoxDecoration)
                  .color!;
          final checkIcon = tester.widget<Icon>(
            find.descendant(of: checkCircle, matching: find.byType(Icon)),
          );
          expect(
            _contrastRatio(checkIcon.color!, checkBg),
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} selected checkmark contrast',
          );

          await tester.tap(cancelBtn);
          await tester.pumpAndSettle();

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          controller.dispose();
          addTearDown(fake.dispose);
        }

        expect(
          overflowErrors,
          isEmpty,
          reason:
              'Expected zero RenderFlex overflows at physical 360x640 with 1.3x textScaler in light & dark',
        );
      },
    );

    testWidgets(
      'PopScope blocks route pop only during selection mode and EN labels + zero-interference quote-jump & choice buttons work normally when selection mode is off',
      (tester) async {
        final fake = _R3FakeHub(
          messages: [
            {
              'id': 1,
              'from_id': 'b1',
              'from_alias': 'OpsBot',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': 'Pick next action\n\n[Choices]\nShip now\nHold',
              'sent_at': '2026-12-09T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 2,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': 'Following up on this thread.',
              'reply_to_id': 1,
              'sent_at': '2026-12-09T01:02:00Z',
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
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: TextButton(
                    key: const Key('open-chat-route'),
                    onPressed: () {
                      Navigator.of(ctx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => ChatRoomScreen(
                            controller: controller,
                            roomId: 'direct:b1',
                          ),
                        ),
                      );
                    },
                    child: const Text('Open Chat'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('open-chat-route')));
        await tester.pumpAndSettle();

        // EN singular reply pill ("💬 1 reply")
        expect(find.text('💬 1 reply'), findsOneWidget);

        // Zero-interference: quote-jump works normally when selection mode is off.
        await tester.tap(find.byKey(const ValueKey('msg-quote-jump-2')));
        await tester.pumpAndSettle();
        final highlighted = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('msg-bubble-1')),
        );
        expect(
          (highlighted.decoration! as BoxDecoration).border,
          Border.all(color: AppColors.teal, width: 1.8),
        );
        await tester.pump(const Duration(milliseconds: 1300));
        await tester.pumpAndSettle();

        // Zero-interference: quick choice button works normally when selection mode is off.
        await tester.tap(find.text('Ship now'));
        await tester.pumpAndSettle();
        expect(fake.messages.any((m) => m['text'] == 'Ship now'), isTrue);

        // Enter multi-select mode -> EN labels appear.
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('msg-action-select')));
        await tester.pumpAndSettle();
        expect(find.text('1 selected'), findsOneWidget);
        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('Star'), findsOneWidget);
        expect(find.text('Create Task'), findsOneWidget);

        // First maybePop exits selection mode WITHOUT popping ChatRoomScreen!
        final navState = tester.state<NavigatorState>(find.byType(Navigator));
        await navState.maybePop();
        await tester.pumpAndSettle();
        expect(find.byType(ChatRoomScreen), findsOneWidget);
        expect(find.byKey(const Key('chat-multiselect-bar')), findsNothing);

        // Second maybePop pops ChatRoomScreen back to home route cleanly!
        await navState.maybePop();
        await tester.pumpAndSettle();
        expect(find.byType(ChatRoomScreen), findsNothing);
        expect(find.byKey(const Key('open-chat-route')), findsOneWidget);
      },
    );
  });
}
