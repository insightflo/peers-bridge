import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/board_tab.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

class _RecordedReq {
  _RecordedReq(this.method, this.path, this.body);
  final String method;
  final String path;
  final Map<String, dynamic> body;
}

class _TaskTopicFakeHub {
  _TaskTopicFakeHub({this.supportTaskRoomEndpoint = true});

  final bool supportTaskRoomEndpoint;
  final List<StreamController<List<int>>> _sse = [];
  final List<_RecordedReq> requests = [];

  final List<Map<String, dynamic>> rooms = [];
  final List<Map<String, dynamic>> tasks = [
    {
      'id': 42,
      'title': 'Deploy checklist audit',
      'description': 'Review release checklist before shipping.',
      'status': 'in_progress',
      'priority': 'high',
      'assignees': ['scout', 'builder'],
      'responded': ['scout'],
      'room_id': 'direct:scout',
      'latest_update': 'Audit started',
      'created_at': '2026-12-06T00:00:00Z',
      'updated_at': '2026-12-06T00:05:00Z',
      'updates': [],
    },
  ];
  final List<Map<String, dynamic>> messages = [
    {
      'id': 10,
      'from_id': 'scout',
      'from_alias': 'Scout',
      'to_id': 'me',
      'room_id': 'direct:scout',
      'text': '1:1 direct message',
      'sent_at': '2026-12-06T00:01:00Z',
      'delivered': 1,
    },
    {
      'id': 11,
      'from_id': 'scout',
      'from_alias': 'Scout',
      'to_id': 'me',
      'room_id': 'task:42',
      'text': 'Task topic progress update',
      'sent_at': '2026-12-06T00:02:00Z',
      'delivered': 1,
    },
  ];

  http.StreamedResponse _jsonResp(Object data, {int statusCode = 200}) {
    final bytes = utf8.encode(jsonEncode(data));
    return http.StreamedResponse(
      Stream.value(bytes),
      statusCode,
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
              'id': 'me',
              'alias': 'Operator',
              'role': 'human',
              'status': 'online',
            },
            {
              'id': 'scout',
              'alias': 'Scout',
              'role': 'claude',
              'status': 'online',
            },
            {
              'id': 'builder',
              'alias': 'Builder',
              'role': 'codex',
              'status': 'online',
            },
          ],
          'recent_messages': messages,
          'rooms': rooms,
          'tasks': tasks,
          'task_counts': {'in_progress': tasks.length},
        });
      }
      final taskRoomMatch = RegExp(r'^/api/tasks/(\d+)/room$').firstMatch(p);
      if (taskRoomMatch != null && req.method == 'POST') {
        if (!supportTaskRoomEndpoint) {
          return _jsonResp({'error': 'not_found'}, statusCode: 404);
        }
        final tid = int.parse(taskRoomMatch.group(1)!);
        final roomId = 'task:$tid';
        Map<String, dynamic>? task;
        for (final t in tasks) {
          if (t['id'] == tid) {
            task = t;
            break;
          }
        }
        final createdRoom = {
          'id': roomId,
          'name': task?['title'] ?? 'Task #$tid',
          'members': task?['assignees'] ?? ['scout', 'builder'],
          'updated_at': '2026-12-06T00:06:00Z',
          'bot_relay': true,
        };
        rooms.removeWhere((r) => r['id'] == roomId);
        rooms.add(createdRoom);
        if (task != null) {
          task['room_id'] = roomId;
        }
        return _jsonResp({'ok': true, 'room': createdRoom});
      }
      if (p.endsWith('/api/tasks') && req.method == 'POST') {
        final nextId = 43 + tasks.length;
        final created = {
          'id': nextId,
          'title': decoded['title'] ?? '',
          'description': decoded['description'] ?? '',
          'status': decoded['status'] ?? 'queued',
          'priority': decoded['priority'] ?? 'normal',
          'assignees': decoded['assignees'] ?? [],
          'responded': [],
          'room_id': (decoded['assignees'] is List && (decoded['assignees'] as List).isNotEmpty)
              ? 'task:$nextId'
              : null,
          'latest_update': '',
          'created_at': '2026-12-07T00:00:00Z',
          'updated_at': '2026-12-07T00:00:00Z',
          'updates': [],
        };
        tasks.add(created);
        return _jsonResp({'task': created}, statusCode: 201);
      }
      final deleteTaskMatch = RegExp(r'^/api/tasks/(\d+)$').firstMatch(p);
      if (deleteTaskMatch != null && req.method == 'PATCH') {
        final tid = int.parse(deleteTaskMatch.group(1)!);
        for (final t in tasks) {
          if (t['id'] == tid) {
            final next = decoded['status'];
            if (next is String && next.isNotEmpty) t['status'] = next;
          }
        }
        final updated = tasks.firstWhere((t) => t['id'] == tid);
        return _jsonResp({'task': updated});
      }
      if (deleteTaskMatch != null && req.method == 'DELETE') {
        final tid = int.parse(deleteTaskMatch.group(1)!);
        tasks.removeWhere((t) => t['id'] == tid);
        return _jsonResp({'ok': true});
      }
      if (p.endsWith('/api/messages') && req.method == 'GET') {
        final qRoom = req.url.queryParameters['room_id'];
        final filtered = qRoom == null
            ? messages
            : messages.where((m) => m['room_id'] == qRoom).toList();
        return _jsonResp({'messages': filtered, 'has_more': false});
      }
      if (p.endsWith('/api/messages') && req.method == 'POST') {
        return _jsonResp({'ok': true, 'id': 99});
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
    for (final c in _sse) {
      if (!c.isClosed) c.close();
    }
  }
}

Future<HubController> _connectController(
  _TaskTopicFakeHub hub, {
  AppLanguage language = AppLanguage.ko,
}) async {
  SharedPreferences.setMockInitialValues({});
  final controller = HubController(
    clientFactory: hub.buildClient,
    enableNotifications: false,
    defaultLanguage: language,
  );
  await controller.init();
  await controller.addAndActivateHub(
    url: 'https://hub.example.test',
    token: 'test-token',
    name: 'Test Hub',
  );
  return controller;
}

void main() {
  test(
    'classifyRoomForMessage routes room_id task:42 strictly into task:42 and isolates from direct:<bot>',
    () async {
      final hub = _TaskTopicFakeHub();
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      const incomingFromBot = ChatMessage(
        id: 101,
        fromId: 'scout',
        toId: 'me',
        roomId: 'task:42',
        text: 'Checking deployment steps',
        sentAt: '2026-12-06T00:10:00Z',
      );
      const outgoingToBot = ChatMessage(
        id: 102,
        fromId: 'me',
        toId: 'scout',
        roomId: 'task:42',
        text: 'Please verify staging first',
        sentAt: '2026-12-06T00:11:00Z',
      );
      const botToBotInTask = ChatMessage(
        id: 103,
        fromId: 'scout',
        toId: 'builder',
        roomId: 'task:42',
        text: 'Can you run tests?',
        sentAt: '2026-12-06T00:12:00Z',
      );

      expect(controller.classifyRoomForMessage(incomingFromBot), 'task:42');
      expect(controller.classifyRoomForMessage(outgoingToBot), 'task:42');
      expect(controller.classifyRoomForMessage(botToBotInTask), 'task:42');

      // Snapshot messages must also remain strictly isolated.
      final taskMsgs = controller.messagesForRoom('task:42');
      final directMsgs = controller.messagesForRoom('direct:scout');
      expect(taskMsgs.map((m) => m.id), [11]);
      expect(directMsgs.map((m) => m.id), [10]);
      expect(directMsgs.any((m) => m.roomId == 'task:42'), isFalse);
    },
  );

  test(
    'openTaskTopicRoom calls ensureTaskTopicRoom (POST /api/tasks/42/room) and returns task:42',
    () async {
      final hub = _TaskTopicFakeHub();
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      final task = controller.tasks.first;
      expect(task.id, 42);
      expect(task.roomId, 'direct:scout');

      final roomId = await controller.openTaskTopicRoom(task);
      expect(roomId, 'task:42');

      final roomPostReqs = hub.requests
          .where((r) => r.method == 'POST' && r.path == '/api/tasks/42/room')
          .toList();
      expect(roomPostReqs.length, 1);
      expect(roomPostReqs.first.body, isEmpty);
      expect(controller.roomById('task:42')?.name, 'Deploy checklist audit');
      expect(controller.tasks.first.roomId, 'task:42');

      // Calling again when task already has task:42 returns immediately without another POST.
      final secondRoomId = await controller.openTaskTopicRoom(
        controller.tasks.first,
      );
      expect(secondRoomId, 'task:42');
      expect(
        hub.requests
            .where((r) => r.method == 'POST' && r.path == '/api/tasks/42/room')
            .length,
        1,
      );
    },
  );

  test(
    'openTaskTopicRoom falls back gracefully to existing task.roomId on older hub 404',
    () async {
      final hub = _TaskTopicFakeHub(supportTaskRoomEndpoint: false);
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      final task = controller.tasks.first;
      final roomId = await controller.openTaskTopicRoom(task);
      expect(roomId, 'direct:scout');
    },
  );

  test(
    'DemoHubApiClient.ensureTaskTopicRoom creates and links task:<id> cleanly',
    () async {
      final demo = DemoHubApiClient(korean: true, replyDelay: Duration.zero);
      addTearDown(demo.close);

      final snapBefore = await demo.fetchSnapshot();
      final task = snapBefore.tasks.first;
      final room = await demo.ensureTaskTopicRoom(task.id);

      expect(room, isNotNull);
      expect(room!.id, 'task:${task.id}');
      expect(room.name, task.title);

      final snapAfter = await demo.fetchSnapshot();
      expect(snapAfter.rooms.any((r) => r.id == 'task:${task.id}'), isTrue);
      expect(
        snapAfter.tasks.firstWhere((t) => t.id == task.id).roomId,
        'task:${task.id}',
      );
    },
  );

  testWidgets(
    'ChatsTab displays task:42 room with Icons.assignment_outlined topic badge',
    (tester) async {
      final hub = _TaskTopicFakeHub();
      hub.rooms.add({
        'id': 'task:42',
        'name': 'Deploy checklist audit',
        'members': ['scout', 'builder'],
        'updated_at': '2026-12-06T00:06:00Z',
        'bot_relay': true,
      });
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(home: ChatsTab(controller: controller)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('task-topic-row-task:42')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('task-topic-badge-task:42')),
        findsOneWidget,
      );
      expect(find.text('Deploy checklist audit'), findsOneWidget);
      // Compact one-word status chip replaces the wide `업무 주제방` badge and
      // does not repeat the clipboard icon already shown by the row avatar.
      expect(find.text('진행 중'), findsOneWidget);
      expect(find.text('업무 주제방'), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('task-topic-badge-task:42')),
          matching: find.byIcon(Icons.assignment_outlined),
        ),
        findsNothing,
      );
      expect(find.byIcon(Icons.assignment_outlined), findsOneWidget);
    },
  );

  testWidgets(
    'ChatRoomScreen task header appends status and 1-tap 완료 확인 PATCHes status=done',
    (tester) async {
      final hub = _TaskTopicFakeHub();
      hub.rooms.add({
        'id': 'task:42',
        'name': 'Deploy checklist audit',
        'members': ['scout', 'builder'],
        'updated_at': '2026-12-06T00:06:00Z',
        'bot_relay': true,
      });
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: ChatRoomScreen(controller: controller, roomId: 'task:42'),
        ),
      );
      await tester.pumpAndSettle();

      // Existing `업무 주제방 #42` prefix is preserved, status appended.
      expect(find.textContaining('업무 주제방 #42'), findsOneWidget);
      expect(find.textContaining('진행 중'), findsWidgets);

      final confirmBtn = find.byKey(
        const ValueKey('chat-room-confirm-done-btn'),
      );
      expect(confirmBtn, findsOneWidget);

      await tester.tap(confirmBtn);
      await tester.pumpAndSettle();

      final patches = hub.requests
          .where((r) => r.method == 'PATCH' && r.path == '/api/tasks/42')
          .toList();
      expect(patches.length, 1);
      expect(patches.first.body['status'], 'done');
      expect(controller.taskForRoom('task:42')?.status, 'done');
      // The 1-tap confirm button disappears once the task is done.
      expect(confirmBtn, findsNothing);
      expect(find.textContaining('완료'), findsWidgets);
    },
  );

  testWidgets(
    'ChatRoomScreen supports task:42 title, assigned bot chips, and sending with room_id task:42',
    (tester) async {
      final hub = _TaskTopicFakeHub();
      hub.rooms.add({
        'id': 'task:42',
        'name': 'Deploy checklist audit',
        'members': ['scout', 'builder'],
        'updated_at': '2026-12-06T00:06:00Z',
        'bot_relay': true,
      });
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: ChatRoomScreen(controller: controller, roomId: 'task:42'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Deploy checklist audit'), findsOneWidget);
      expect(find.textContaining('업무 주제방 #42'), findsOneWidget);
      expect(find.text('Scout'), findsWidgets);
      expect(find.text('Builder'), findsWidgets);

      await tester.enterText(find.byType(TextField), 'Proceed with rollout');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pumpAndSettle();

      final sentReqs = hub.requests
          .where((r) => r.method == 'POST' && r.path == '/api/messages')
          .toList();
      expect(sentReqs.length, 1);
      expect(sentReqs.first.body['room_id'], 'task:42');
      expect(sentReqs.first.body['to_ids'], ['scout', 'builder']);
      expect(sentReqs.first.body['text'], 'Proceed with rollout');
    },
  );

  testWidgets(
    'BoardTab asks confirmation before deleting task and opens task:42 from topic chat button',
    (tester) async {
      final hub = _TaskTopicFakeHub();
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(home: BoardTab(controller: controller)),
      );
      await tester.pumpAndSettle();

      // 1) Topic chat jump button label and action
      final topicBtn = find.byKey(const ValueKey('task-topic-chat-btn-42'));
      expect(topicBtn, findsOneWidget);
      expect(find.text('💬 주제 대화방'), findsOneWidget);

      await tester.tap(topicBtn);
      await tester.pumpAndSettle();
      expect(find.byType(ChatRoomScreen), findsOneWidget);
      expect(find.textContaining('업무 주제방 #42'), findsOneWidget);

      // Navigate back to BoardTab
      await tester.pageBack();
      await tester.pumpAndSettle();

      // 2) Delete requires AlertDialog confirmation
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('삭제'));
      await tester.pumpAndSettle();

      // Confirmation dialog is shown; nothing deleted yet.
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(
        hub.requests.where((r) => r.method == 'DELETE' && r.path == '/api/tasks/42'),
        isEmpty,
      );

      // Cancel keeps task intact.
      await tester.tap(find.text('취소'));
      await tester.pumpAndSettle();
      expect(controller.tasks.length, 1);

      // Confirm actually deletes the task.
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('삭제'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('confirm-delete-task-btn')));
      await tester.pumpAndSettle();

      expect(
        hub.requests
            .where((r) => r.method == 'DELETE' && r.path == '/api/tasks/42')
            .length,
        1,
      );
      expect(controller.tasks, isEmpty);
    },
  );

  testWidgets(
    'BoardTab new task sheet enforces single lead bot selection (no multi-select checkboxes)',
    (tester) async {
      final hub = _TaskTopicFakeHub();
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(home: BoardTab(controller: controller)),
      );
      await tester.pumpAndSettle();

      // Open New Task bottom sheet
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();

      // Uses single-select ChoiceChip (never FilterChip)
      expect(find.byType(FilterChip), findsNothing);
      expect(find.byKey(const ValueKey('task-lead-unassigned')), findsOneWidget);
      expect(find.byKey(const ValueKey('task-lead-scout')), findsOneWidget);
      expect(find.byKey(const ValueKey('task-lead-builder')), findsOneWidget);

      await tester.enterText(find.byType(TextField).first, 'Single lead audit');
      // Tap Scout, then switch to Builder — only Builder should remain selected.
      await tester.tap(find.byKey(const ValueKey('task-lead-scout')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('task-lead-builder')));
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.byKey(const ValueKey('task-create-submit-btn')),
      );
      await tester.tap(find.byKey(const ValueKey('task-create-submit-btn')));
      await tester.pumpAndSettle();

      final createReqs = hub.requests
          .where((r) => r.method == 'POST' && r.path == '/api/tasks')
          .toList();
      expect(createReqs.length, 1);
      expect(createReqs.first.body['title'], 'Single lead audit');
      expect(createReqs.first.body['assignees'], ['builder']);
    },
  );
}
