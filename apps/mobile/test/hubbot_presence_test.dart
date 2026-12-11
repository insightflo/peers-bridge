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
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

Map<String, dynamic> _hubbotPayload({
  String activity = 'working',
  String activityDetail = '업무 정리 중',
  Object? activityUpdatedAt = 1765000000000,
}) => <String, dynamic>{
  'id': 'hubbot',
  'name': 'hubbot',
  'display_name': '허브봇',
  'kind': 'hubbot',
  'is_builtin': true,
  'status': 'online',
  'online': true,
  'room_id': 'direct:hubbot',
  'activity': activity,
  'activity_detail': activityDetail,
  'activity_updated_at': ?activityUpdatedAt,
  'summary': '내 봇·업무·설정을 안내하는 기본 내장 AI',
  'mode': 'autonomous',
  'provider': 'chatgpt-sub',
  'auth_type': 'subscription',
  'model': 'gpt-5.2',
  'configured': true,
  'avatar_id': 'spark',
  'avatar_color': 'teal',
};

class _FakeHub {
  _FakeHub({Map<String, dynamic>? hubbot}) : hubbot = hubbot ?? _hubbotPayload();

  final Map<String, dynamic>? hubbot;
  final List<StreamController<List<int>>> _sse = [];

  http.StreamedResponse _json(Object data, [int status = 200]) {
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
      if (p == '/api/stream') {
        final ctrl = StreamController<List<int>>();
        _sse.add(ctrl);
        return http.StreamedResponse(
          ctrl.stream,
          200,
          headers: const {'content-type': 'text/event-stream'},
        );
      }
      if (p == '/api/snapshot') {
        return _json({
          'peers': [
            {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
          ],
          'recent_messages': const [],
          'rooms': const [],
          'tasks': const [],
          'task_counts': const {},
          if (hubbot != null) 'hubbot': hubbot,
        });
      }
      if (p == '/api/messages' && req.method == 'GET') {
        return _json({'messages': const [], 'has_more': false});
      }
      if (p == '/api/version') {
        return _json({
          'server_version': '0.0.0-test',
          'app_version': '0.0.0-test',
          'update_available': false,
        });
      }
      if (p == '/api/voice/config') return _json({'livekit_enabled': false});
      if (p == '/api/telephony/config') return _json({'enabled': false});
      if (p == '/api/peers') return _json({'peers': const []});
      if (p == '/health') return _json({'status': 'ok'});
      return _json(const {});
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

Future<HubController> _createController(_FakeHub fake) async {
  SharedPreferences.setMockInitialValues({});
  final controller = HubController(
    enableNotifications: false,
    reconnectDelays: const [Duration(milliseconds: 20)],
    maxReconnectAttempts: 1,
    clientFactory: fake.buildClient,
  );
  await controller.init();
  await controller.addAndActivateHub(
    name: 'HubBot Presence Hub',
    url: 'https://hub.example.test',
    token: 'tok',
  );
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('HubBotInfo presence model', () {
    test('parses epoch-ms, ISO strings, and missing activity_updated_at', () {
      final epoch = HubBotInfo.fromJson(_hubbotPayload());
      expect(epoch.activityUpdatedAt, 1765000000000);
      expect(epoch.isWorking, isTrue);

      final iso = HubBotInfo.fromJson(
        _hubbotPayload(activityUpdatedAt: '2026-12-08T01:00:00Z'),
      );
      expect(
        iso.activityUpdatedAt,
        DateTime.parse('2026-12-08T01:00:00Z').millisecondsSinceEpoch,
      );

      final older = HubBotInfo.fromJson(_hubbotPayload(activityUpdatedAt: null));
      expect(older.activityUpdatedAt, isNull);
      expect(older.toVirtualPeerInfo().activityUpdatedAt, isNull);
    });

    test('toVirtualPeerInfo maps status, activity, detail and ISO timestamp', () {
      final info = HubBotInfo.fromJson(_hubbotPayload());
      final virtual = info.toVirtualPeerInfo();
      expect(virtual.id, 'hubbot');
      expect(virtual.kind, 'hubbot');
      expect(virtual.displayName, '허브봇');
      expect(virtual.status, 'online');
      expect(virtual.isOnline, isTrue);
      expect(virtual.activity, 'working');
      expect(virtual.isWorking, isTrue);
      expect(virtual.activityDetail, '업무 정리 중');
      expect(
        virtual.activityUpdatedAt,
        DateTime.fromMillisecondsSinceEpoch(
          1765000000000,
          isUtc: true,
        ).toIso8601String(),
      );
    });
  });

  group('HubController HubBot presence', () {
    test('typingPeersForRoom emits exactly one HubBot status while working', () async {
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      final typing = controller.typingPeersForRoom('direct:hubbot');
      expect(typing, hasLength(1));
      expect(typing.single.peer.id, 'hubbot');
      expect(typing.single.name, '허브봇');
      expect(typing.single.phase, 'working');
      expect(typing.single.label, '업무 정리 중');
      expect(controller.roomMembers('direct:hubbot'), hasLength(1));
      // HubBot stays virtual: the raw peer list is untouched.
      expect(controller.peers.length, 1);
      expect(controller.botPeers, isEmpty);
    });

    test('typingPeersForRoom is empty when HubBot is idle', () async {
      final fake = _FakeHub(
        hubbot: _hubbotPayload(activity: 'idle', activityDetail: ''),
      );
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      expect(controller.typingPeersForRoom('direct:hubbot'), isEmpty);
      expect(controller.typingPeersForRoom('direct:me1'), isEmpty);
    });
  });

  group('HubBot presence surfaces 360x640 @ 1.3x', () {
    Future<void> configureView(WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }

    Widget wrap(Widget child, ThemeData theme) => MaterialApp(
      theme: theme,
      home: MediaQuery(
        data: const MediaQueryData(
          size: Size(360, 640),
          textScaler: TextScaler.linear(1.3),
        ),
        child: child,
      ),
    );

    testWidgets('ChatRoomScreen shows working status and typing without overflow', (
      tester,
    ) async {
      await configureView(tester);
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        wrap(
          ChatRoomScreen(controller: controller, roomId: 'direct:hubbot'),
          buildLightTheme(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(
        find.byKey(const ValueKey('chat-hubbot-working-pill')),
        findsOneWidget,
      );
      expect(find.textContaining('작업 중'), findsWidgets);
      expect(find.textContaining('입력 중…'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ChatsTab HubBot row shows working badge and typing preview', (
      tester,
    ) async {
      await configureView(tester);
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        wrap(ChatsTab(controller: controller), buildLightTheme()),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(find.byKey(const ValueKey('chats-hubbot-row')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('hubbot-working-badge')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('chats-hubbot-typing-preview')),
        findsOneWidget,
      );
      expect(find.textContaining('입력 중…'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('PeersTab shows the built-in HubBot card with live status', (
      tester,
    ) async {
      await configureView(tester);
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        wrap(PeersTab(controller: controller), buildLightTheme()),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(find.byKey(const ValueKey('peers-hubbot-card')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('peers-hubbot-mode-badge')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('peers-hubbot-status-badge')),
        findsOneWidget,
      );
      expect(find.text('작업 중'), findsOneWidget);
      expect(find.textContaining('입력 중…'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const ValueKey('peers-hubbot-card')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(ChatRoomScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
