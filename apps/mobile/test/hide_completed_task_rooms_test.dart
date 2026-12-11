import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

class _FakeHiddenTaskHub {
  _FakeHiddenTaskHub();

  final List<StreamController<List<int>>> _sse = [];
  final Set<String> hiddenRoomIds = <String>{};
  bool autoHideCompleted = false;

  final List<Map<String, dynamic>> tasks = [
    {
      'id': 1,
      'title': 'Ship release notes',
      'status': 'done',
      'priority': 'normal',
      'assignees': ['scout'],
      'room_id': 'task:1',
    },
    {
      'id': 2,
      'title': 'Archive staging logs',
      'status': 'completed',
      'priority': 'normal',
      'assignees': ['builder'],
      'room_id': 'task:2',
    },
    {
      'id': 3,
      'title': 'Wire billing events',
      'status': 'in_progress',
      'priority': 'high',
      'assignees': ['scout'],
      'room_id': 'task:3',
    },
    {
      'id': 4,
      'title': 'Queue support sweep',
      'status': 'queued',
      'priority': 'normal',
      'assignees': ['builder'],
      'room_id': 'task:4',
    },
  ];

  final List<Map<String, dynamic>> rooms = [
    {
      'id': 'task:1',
      'name': 'Ship release notes',
      'members': ['scout'],
      'updated_at': '2026-12-06T00:00:00Z',
    },
    {
      'id': 'task:2',
      'name': 'Archive staging logs',
      'members': ['builder'],
      'updated_at': '2026-12-06T00:00:00Z',
    },
    {
      'id': 'task:3',
      'name': 'Wire billing events',
      'members': ['scout'],
      'updated_at': '2026-12-06T00:00:00Z',
    },
    {
      'id': 'task:4',
      'name': 'Queue support sweep',
      'members': ['builder'],
      'updated_at': '2026-12-06T00:00:00Z',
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

  Map<String, dynamic> _hiddenPayload() => {
    'ok': true,
    'hidden_room_ids': hiddenRoomIds.toList()..sort(),
    'auto_hide_completed': autoHideCompleted,
  };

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
          'rooms': rooms,
          'tasks': tasks,
          'recent_messages': const <Map<String, dynamic>>[],
          'task_counts': {'done': 2, 'in_progress': 1, 'queued': 1},
        });
      }
      if (p.endsWith('/rooms/hidden')) {
        if (req.method == 'GET') return _jsonResp(_hiddenPayload());
        if (req.method == 'PUT') {
          final hidden = decoded['hidden_room_ids'];
          if (hidden is List) {
            hiddenRoomIds
              ..clear()
              ..addAll(hidden.map((id) => id.toString()));
          }
          final auto = decoded['auto_hide_completed'];
          if (auto is bool) autoHideCompleted = auto;
          return _jsonResp(_hiddenPayload());
        }
        return _jsonResp({'error': 'not_found'}, statusCode: 404);
      }
      if (p.endsWith('/rooms/hide-completed') && req.method == 'POST') {
        for (final task in tasks) {
          final status = (task['status'] ?? '').toString().toLowerCase();
          if (status == 'done' || status == 'completed') {
            hiddenRoomIds.add('task:${task['id']}');
          }
        }
        return _jsonResp(_hiddenPayload());
      }
      if (p.endsWith('/api/version')) {
        return _jsonResp({
          'server_version': kAppVersion,
          'app_version': kAppVersion,
          'update_available': false,
        });
      }
      if (p.endsWith('/api/voice/config')) {
        return _jsonResp({'livekit_enabled': false});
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

Future<HubController> _connectController(_FakeHiddenTaskHub hub) async {
  SharedPreferences.setMockInitialValues({});
  final controller = HubController(
    clientFactory: hub.buildClient,
    enableNotifications: false,
    defaultLanguage: AppLanguage.ko,
  );
  await controller.init();
  await controller.addAndActivateHub(
    url: 'https://hub.example.test',
    token: 'test-token',
    name: 'Test Hub',
  );
  return controller;
}

Future<void> _pumpChats(WidgetTester tester, HubController controller) async {
  await tester.pumpWidget(MaterialApp(home: ChatsTab(controller: controller)));
  await tester.pumpAndSettle();
}

Finder _taskRow(int id) => find.byKey(ValueKey('task-topic-row-task:$id'));

void main() {
  testWidgets(
    'individual hide removes one completed task room and individual restore brings it back',
    (tester) async {
      final hub = _FakeHiddenTaskHub();
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      await _pumpChats(tester, controller);
      expect(_taskRow(1), findsOneWidget);
      expect(_taskRow(2), findsOneWidget);
      expect(_taskRow(3), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('hide-task-room-task:1')));
      await tester.pumpAndSettle();
      expect(_taskRow(1), findsNothing);
      expect(_taskRow(2), findsOneWidget);
      expect(_taskRow(3), findsOneWidget);
      expect(find.text('숨긴 완료방 (1)'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('chats-hidden-completed-toggle')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('restore-task-room-task:1')));
      await tester.pumpAndSettle();
      expect(_taskRow(1), findsOneWidget);
      expect(find.textContaining('숨긴 완료방'), findsNothing);
    },
  );

  testWidgets(
    'bulk hide hides all completed task rooms while active tasks stay visible and bulk restore reveals all',
    (tester) async {
      final hub = _FakeHiddenTaskHub();
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      await _pumpChats(tester, controller);
      await tester.tap(
        find.byKey(const ValueKey('chats-bulk-hide-completed-btn')),
      );
      await tester.pumpAndSettle();
      expect(_taskRow(1), findsNothing);
      expect(_taskRow(2), findsNothing);
      expect(_taskRow(3), findsOneWidget);
      expect(_taskRow(4), findsOneWidget);
      expect(find.text('숨긴 완료방 (2)'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('chats-hidden-completed-toggle')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('chats-restore-all-completed-btn')),
      );
      await tester.pumpAndSettle();
      expect(_taskRow(1), findsOneWidget);
      expect(_taskRow(2), findsOneWidget);
      expect(find.textContaining('숨긴 완료방'), findsNothing);
    },
  );

  testWidgets(
    'auto-hide hides every completed room; restoring one disables auto-hide while others stay hidden',
    (tester) async {
      final hub = _FakeHiddenTaskHub();
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      await _pumpChats(tester, controller);
      await tester.tap(
        find.byKey(const ValueKey('chats-auto-hide-completed-btn')),
      );
      await tester.pumpAndSettle();
      expect(controller.autoHideCompletedTaskRooms, isTrue);
      expect(_taskRow(1), findsNothing);
      expect(_taskRow(2), findsNothing);
      expect(_taskRow(3), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('chats-hidden-completed-toggle')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('restore-task-room-task:1')));
      await tester.pumpAndSettle();
      expect(controller.autoHideCompletedTaskRooms, isFalse);
      expect(_taskRow(1), findsOneWidget);
      expect(_taskRow(2), findsNothing);
      expect(find.text('숨긴 완료방 (1)'), findsOneWidget);
    },
  );

  testWidgets(
    'completed controls fit 360x640 @ 1.3x and hidden preferences persist to SharedPreferences',
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.3;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final hub = _FakeHiddenTaskHub();
      final controller = await _connectController(hub);
      addTearDown(() {
        controller.dispose();
        hub.dispose();
      });

      await _pumpChats(tester, controller);
      await tester.tap(
        find.byKey(const ValueKey('chats-bulk-hide-completed-btn')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('chats-hidden-completed-toggle')),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('peers_bridge.hiddenTaskRooms');
      expect(raw, isNotNull);
      final decoded = jsonDecode(raw!) as Map<String, dynamic>;
      expect((decoded['hidden_room_ids'] as List).toSet(), {
        'task:1',
        'task:2',
      });
      expect(decoded['auto_hide_completed'], isFalse);

      await controller.restoreAllHiddenTaskRooms();
      final rawAfter = prefs.getString('peers_bridge.hiddenTaskRooms');
      final decodedAfter = jsonDecode(rawAfter!) as Map<String, dynamic>;
      expect(decodedAfter['hidden_room_ids'], isEmpty);
    },
  );
}
