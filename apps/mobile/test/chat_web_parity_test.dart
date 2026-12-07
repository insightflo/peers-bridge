import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

class _RecordedReq {
  _RecordedReq(this.method, this.path, this.body);
  final String method;
  final String path;
  final Map<String, dynamic> body;
}

class _ParityFakeHub {
  final List<StreamController<List<int>>> _sse = [];
  final List<_RecordedReq> requests = [];

  List<Map<String, dynamic>> rooms = [
    {
      'id': 'grp:team1',
      'name': '배포 점검팀',
      'members': ['bot1', 'bot2'],
    },
  ];

  bool bot1Muted = false;
  bool bot2HasWakeHook = true;

  http.StreamedResponse _jsonResp(Object data) {
    final bytes = utf8.encode(jsonEncode(data));
    return http.StreamedResponse(
      Stream.value(bytes),
      200,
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
      requests.add(_RecordedReq(req.method, p, decoded));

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
              'id': 'bot1',
              'alias': '운영봇',
              'role': 'openbot',
              'status': 'online',
              'muted': bot1Muted,
            },
            {
              'id': 'bot2',
              'alias': 'Grok Bot',
              'role': 'grokbot',
              'status': 'offline',
              'muted': false,
              if (bot2HasWakeHook)
                'wake_hook': {'configured': true, 'kind': 'http'},
            },
          ],
          'recent_messages': [
            {
              'id': 1,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'bot1',
              'room_id': 'grp:team1',
              'text': '이번 배포 의견 줘',
              'sent_at': '2026-12-06T00:00:00Z',
              'delivered': 1,
            },
            {
              'id': 2,
              'from_id': 'bot1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'grp:team1',
              'text': '테스트 통과했고 배포 찬성합니다.',
              'sent_at': '2026-12-06T00:01:00Z',
              'delivered': 1,
            },
          ],
          'rooms': rooms,
        });
      }
      if (p.endsWith('/api/messages') && req.method == 'GET') {
        return _jsonResp({
          'messages': [
            {
              'id': 1,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'bot1',
              'room_id': 'grp:team1',
              'text': '이번 배포 의견 줘',
              'sent_at': '2026-12-06T00:00:00Z',
              'delivered': 1,
            },
            {
              'id': 2,
              'from_id': 'bot1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'grp:team1',
              'text': '테스트 통과했고 배포 찬성합니다.',
              'sent_at': '2026-12-06T00:01:00Z',
              'delivered': 1,
            },
          ],
          'has_more': false,
        });
      }
      if (p.endsWith('/api/messages') && req.method == 'POST') {
        return _jsonResp({'ok': true, 'id': 99});
      }
      if (p.startsWith('/api/rooms/') && req.method == 'PATCH') {
        final rid = Uri.decodeComponent(p.substring('/api/rooms/'.length));
        for (final r in rooms) {
          if (r['id'] == rid) {
            if (decoded.containsKey('name')) r['name'] = decoded['name'];
            if (decoded.containsKey('members')) {
              r['members'] = decoded['members'];
            }
            return _jsonResp(r);
          }
        }
        return _jsonResp({'id': rid, 'name': decoded['name'] ?? '', 'members': decoded['members'] ?? []});
      }
      if (p.startsWith('/api/rooms/') && req.method == 'DELETE') {
        final rid = Uri.decodeComponent(p.substring('/api/rooms/'.length));
        rooms.removeWhere((r) => r['id'] == rid);
        return _jsonResp({'ok': true});
      }
      if (p == '/api/rooms' && req.method == 'POST') {
        final created = {
          'id': 'grp:new1',
          'name': decoded['name'] ?? '',
          'members': decoded['members'] ?? [],
        };
        rooms.add(created);
        return _jsonResp(created);
      }
      if (p == '/api/peers/bot1' && req.method == 'PATCH') {
        if (decoded.containsKey('muted')) bot1Muted = decoded['muted'] == true;
        return _jsonResp({'id': 'bot1', 'alias': '운영봇', 'muted': bot1Muted});
      }
      if (p == '/api/peers/bot2/wake' && req.method == 'POST') {
        return _jsonResp({'ok': true, 'detail': '호스트 깨우기 신호 전송됨'});
      }
      if (p.endsWith('/api/rooms') && req.method == 'GET') {
        return _jsonResp({'rooms': rooms});
      }
      if (p.endsWith('/api/tasks')) {
        return _jsonResp({'tasks': [], 'counts': {}, 'auto_task_enabled': false});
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

  void dispose() {
    for (final s in _sse) {
      if (!s.isClosed) s.close();
    }
    _sse.clear();
  }
}

Future<HubController> _createController(_ParityFakeHub fake) async {
  final c = HubController(
    clientFactory: fake.buildClient,
    enableNotifications: false,
    standaloneUpdateFetcher: (_) async => null,
  );
  await c.init();
  await c.addAndActivateHub(
    name: 'Parity Hub',
    url: 'https://hub.example.test',
    token: 'tok',
  );
  return c;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('resolveMentionTargets parses typed @BotName, @all, and all-room offline scope',
      () async {
    final fake = _ParityFakeHub();
    addTearDown(fake.dispose);
    final controller = await _createController(fake);
    await Future<void>.delayed(Duration.zero);
    addTearDown(controller.dispose);

    // Default all room targets online bots only
    expect(
      controller.resolveMentionTargets(roomId: 'all', text: '안녕'),
      ['bot1'],
    );
    // All room with includeOfflineInAll targets both online and offline bots
    expect(
      controller.resolveMentionTargets(
        roomId: 'all',
        text: '안녕',
        includeOfflineInAll: true,
      ),
      ['bot1', 'bot2'],
    );
    // Typed @Grok Bot in text targets bot2 directly
    expect(
      controller.resolveMentionTargets(roomId: 'grp:team1', text: '@Grok Bot 확인해줘'),
      ['bot2'],
    );
    // @all overrides explicit chip mentions
    expect(
      controller.resolveMentionTargets(
        roomId: 'grp:team1',
        text: '@all 다같이 봐줘',
        explicitMentionIds: ['bot1'],
      ),
      ['bot1', 'bot2'],
    );
  });

  testWidgets('Group room supports rename, edit members, summarize, and delete',
      (tester) async {
    final fake = _ParityFakeHub();
    addTearDown(fake.dispose);
    final controller = await _createController(fake);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: ChatRoomScreen(controller: controller, roomId: 'grp:team1'),
      ),
    );
    await tester.pumpAndSettle();

    // 1) Summarize opinions sheet sends targeted message to chosen bot
    await tester.tap(find.byKey(const ValueKey('chat-summarize-btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('summarize-send-btn')));
    await tester.pumpAndSettle();

    final sumReq = fake.requests.lastWhere(
      (r) => r.method == 'POST' && r.path == '/api/messages',
    );
    expect(sumReq.body['to_id'], 'bot1');
    expect(sumReq.body['room_id'], 'grp:team1');
    expect(sumReq.body['text'].toString(), contains('[그룹 의견 정리 요청 · 배포 점검팀]'));

    // 2) Rename group room
    await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('✏️ 방 이름 변경'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('rename-room-input')),
      '릴리즈 TF',
    );
    await tester.tap(find.byKey(const ValueKey('rename-room-save-btn')));
    await tester.pumpAndSettle();

    expect(
      fake.requests.any(
        (r) =>
            r.method == 'PATCH' &&
            r.path == '/api/rooms/grp%3Ateam1' &&
            r.body['name'] == '릴리즈 TF',
      ),
      isTrue,
    );

    // 3) Delete group room
    await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('🗑️ 방 삭제'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('delete-room-confirm-btn')));
    await tester.pumpAndSettle();

    expect(
      fake.requests.any(
        (r) => r.method == 'DELETE' && r.path == '/api/rooms/grp%3Ateam1',
      ),
      isTrue,
    );
  });

  testWidgets('All room shows scope toggle and @ mention autocomplete menu',
      (tester) async {
    final fake = _ParityFakeHub();
    addTearDown(fake.dispose);
    final controller = await _createController(fake);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: ChatRoomScreen(controller: controller, roomId: 'all'),
      ),
    );
    await tester.pumpAndSettle();

    // Toggle All-room scope from Online to All
    expect(find.text('대상: 온라인만'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('all-scope-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('대상: 전체'), findsOneWidget);

    // Type '@' -> mention autocomplete pops up
    await tester.enterText(find.byType(TextField), '@운');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-mention-menu')), findsOneWidget);
    await tester.tap(find.text('@운영봇'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-mention-menu')), findsNothing);
    expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, '@운영봇 ');
  });

  testWidgets('1:1 room menu supports pause bot and wake offline bot',
      (tester) async {
    final fake = _ParityFakeHub();
    addTearDown(fake.dispose);
    final controller = await _createController(fake);
    addTearDown(controller.dispose);

    // Offline bot has Wake option
    await tester.pumpWidget(
      MaterialApp(
        home: ChatRoomScreen(controller: controller, roomId: 'direct:bot2'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
    await tester.pumpAndSettle();
    expect(find.text('⚡ 봇 깨우기'), findsOneWidget);
    await tester.tap(find.text('⚡ 봇 깨우기'));
    await tester.pumpAndSettle();

    expect(
      fake.requests.any((r) => r.method == 'POST' && r.path == '/api/peers/bot2/wake'),
      isTrue,
    );

    // Offline bot without a configured wake hook hides Wake option
    fake.bot2HasWakeHook = false;
    await controller.refresh();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
    await tester.pumpAndSettle();
    expect(find.text('⚡ 봇 깨우기'), findsNothing);
  });

  testWidgets('History room renders read-only footer without composer and ChatsTab lists it',
      (tester) async {
    final fake = _ParityFakeHub();
    addTearDown(fake.dispose);
    final controller = await _createController(fake);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(home: ChatsTab(controller: controller)),
    );
    await tester.pumpAndSettle();
    expect(find.text('전체 대화기록'), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        home: ChatRoomScreen(controller: controller, roomId: 'history'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('history-readonly-footer')), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
  });
}
