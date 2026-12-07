import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/services/background_alert_service.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

http.StreamedResponse _jsonStreamResp(Object data, [int status = 200]) {
  final bytes = utf8.encode(jsonEncode(data));
  return http.StreamedResponse(
    Stream.value(bytes),
    status,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

http.Client _fakeHubClient() {
  return MockClient.streaming((request, bodyStream) async {
    await bodyStream.toBytes();
    final path = request.url.path;
    if (path == '/health') {
      return _jsonStreamResp({'status': 'ok', 'peers': 2});
    }
    if (path == '/api/snapshot') {
      return _jsonStreamResp({
        'peers': [
          {
            'id': 'op01',
            'alias': 'Operator',
            'role': 'human',
            'status': 'online',
          },
          {
            'id': 'bot01',
            'alias': 'Researcher',
            'display_name': '리서처',
            'role': 'openbot',
            'status': 'online',
          },
        ],
        'recent_messages': const [],
        'rooms': const [],
        'tasks': const [],
        'task_counts': const {
          'queued': 0,
          'in_progress': 0,
          'review': 0,
          'done': 0,
        },
        'auto_task_enabled': false,
      });
    }
    if (path == '/api/messages' && request.method == 'GET') {
      return _jsonStreamResp({
        'messages': const [],
        'has_more': false,
        'next_before_id': null,
      });
    }
    if (path == '/api/stream') {
      final streamController = StreamController<List<int>>();
      return http.StreamedResponse(streamController.stream, 200);
    }
    return _jsonStreamResp({'ok': true});
  });
}

HubController _controllerWithBackgroundService(
  BackgroundAlertService backgroundAlertService,
) {
  return HubController(
    enableNotifications: false,
    backgroundAlertService: backgroundAlertService,
    clientFactory: (profile) => HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: _fakeHubClient(),
    ),
  );
}

Map<String, dynamic> _hubJson(String id, String name, String token) {
  return {
    'id': id,
    'name': name,
    'url': 'https://$id.example.com',
    'token': token,
  };
}

void _seedHubs(List<Map<String, dynamic>> hubs, String activeHubId) {
  SharedPreferences.setMockInitialValues({
    'peers_bridge.hubs.v1': jsonEncode(hubs),
    'peers_bridge.active_hub.v1': activeHubId,
  });
}

Future<void> _flushPlatformCalls() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(BackgroundAlertService.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'BackgroundAlertService forwards start stop and isRunning calls',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'start' || call.method == 'isRunning') return true;
        return null;
      });
      final service = BackgroundAlertService(
        channel: channel,
        isAndroidOverride: true,
      );

      final started = await service.start(
        url: 'https://hub.example.com',
        token: 'secret-token',
        hubName: '테스트 허브',
        myPeerId: 'op01',
      );
      final running = await service.isRunning();
      await service.stop();

      expect(started, isTrue);
      expect(running, isTrue);
      expect(calls.map((c) => c.method), ['start', 'isRunning', 'stop']);
      final args = calls.first.arguments as Map<Object?, Object?>;
      expect(args['url'], 'https://hub.example.com');
      expect(args['token'], 'secret-token');
      expect(args['hubName'], '테스트 허브');
      expect(args['myPeerId'], 'op01');
    },
  );

  test('non-Android and MissingPluginException paths safely no-op', () async {
    var invoked = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      invoked = true;
      return true;
    });

    final nonAndroid = BackgroundAlertService(
      channel: channel,
      isAndroidOverride: false,
    );
    expect(
      await nonAndroid.start(
        url: 'https://hub.example.com',
        token: 'secret',
        hubName: 'hub',
      ),
      isFalse,
    );
    await nonAndroid.stop();
    expect(await nonAndroid.isRunning(), isFalse);
    expect(invoked, isFalse);

    messenger.setMockMethodCallHandler(channel, null);
    final missingPlugin = BackgroundAlertService(
      channel: channel,
      isAndroidOverride: true,
    );
    expect(
      await missingPlugin.start(
        url: 'https://hub.example.com',
        token: 'secret',
        hubName: 'hub',
      ),
      isFalse,
    );
    await missingPlugin.stop();
    expect(await missingPlugin.isRunning(), isFalse);
  });

  test(
    'HubController persists opt-in and starts then stops native service',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'start' || call.method == 'isRunning'
            ? true
            : null;
      });
      final service = BackgroundAlertService(
        channel: channel,
        isAndroidOverride: true,
      );
      _seedHubs([_hubJson('hub1', '허브 1', 'token-1')], 'hub1');
      final controller = _controllerWithBackgroundService(service);
      addTearDown(() async {
        controller.disconnect();
        controller.dispose();
        await _flushPlatformCalls();
      });

      await controller.init();
      expect(controller.backgroundAlertsEnabled, isFalse);
      expect(calls, isEmpty);

      await controller.setBackgroundAlertsEnabled(true);
      expect(controller.backgroundAlertsEnabled, isTrue);
      expect(calls.map((c) => c.method), ['start']);
      final startArgs = calls.single.arguments as Map<Object?, Object?>;
      expect(startArgs['url'], 'https://hub1.example.com');
      expect(startArgs['token'], 'token-1');
      expect(startArgs['hubName'], '허브 1');
      expect(startArgs['myPeerId'], 'op01');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('peers_bridge.bg_alerts_enabled.v1'), isTrue);

      await controller.setBackgroundAlertsEnabled(false);
      expect(controller.backgroundAlertsEnabled, isFalse);
      expect(calls.map((c) => c.method), ['start', 'stop']);
      expect(prefs.getBool('peers_bridge.bg_alerts_enabled.v1'), isFalse);
    },
  );

  test(
    'hub switch resyncs background service and disconnect stops it',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'start' || call.method == 'isRunning'
            ? true
            : null;
      });
      final service = BackgroundAlertService(
        channel: channel,
        isAndroidOverride: true,
      );
      _seedHubs([
        _hubJson('hub1', '허브 1', 'token-1'),
        _hubJson('hub2', '허브 2', 'token-2'),
      ], 'hub2');
      final controller = _controllerWithBackgroundService(service);
      addTearDown(() async {
        controller.disconnect();
        controller.dispose();
        await _flushPlatformCalls();
      });

      await controller.init();
      expect(controller.activeHub?.id, 'hub2');
      await controller.setBackgroundAlertsEnabled(true);
      expect(calls.map((c) => c.method), ['start']);
      expect(
        (calls.single.arguments as Map<Object?, Object?>)['url'],
        'https://hub2.example.com',
      );

      await controller.selectHub('hub1');
      expect(calls.map((c) => c.method), ['start', 'stop', 'start']);
      final switchedArgs = calls.last.arguments as Map<Object?, Object?>;
      expect(switchedArgs['url'], 'https://hub1.example.com');
      expect(switchedArgs['token'], 'token-1');
      expect(switchedArgs['hubName'], '허브 1');

      controller.disconnect();
      await _flushPlatformCalls();
      expect(calls.map((c) => c.method), ['start', 'stop', 'start', 'stop']);
    },
  );

  test('removing the active hub stops background service teardown', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'start' || call.method == 'isRunning' ? true : null;
    });
    final service = BackgroundAlertService(
      channel: channel,
      isAndroidOverride: true,
    );
    _seedHubs([_hubJson('hub1', '허브 1', 'token-1')], 'hub1');
    final controller = _controllerWithBackgroundService(service);
    addTearDown(() async {
      controller.disconnect();
      controller.dispose();
      await _flushPlatformCalls();
    });

    await controller.init();
    await controller.setBackgroundAlertsEnabled(true);
    expect(calls.map((c) => c.method), ['start']);

    await controller.removeHub('hub1');
    await _flushPlatformCalls();

    expect(controller.activeHub, isNull);
    expect(calls.map((c) => c.method), ['start', 'stop']);
  });

  testWidgets('HubsTab renders the explicit Android background opt-in', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final service = BackgroundAlertService(
      channel: channel,
      isAndroidOverride: true,
    );
    final controller = _controllerWithBackgroundService(service);
    addTearDown(controller.dispose);
    await controller.init();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: HubsTab(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();

    final notificationTile = find.text('봇 답장 · 업무 알림');
    final backgroundTile = find.text('백그라운드 푸시 유지 (Android)');
    expect(notificationTile, findsOneWidget);
    expect(backgroundTile, findsOneWidget);
    expect(
      tester.getTopLeft(backgroundTile).dy >
          tester.getTopLeft(notificationTile).dy,
      isTrue,
    );
    expect(find.textContaining('SSE 연결'), findsOneWidget);
  });

  test(
    'HubController enables background push alerts by default when notifications are enabled',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'getPermissionStatus') {
          return {
            'notificationsGranted': true,
            'micGranted': true,
            'batteryOptimizationIgnored': true,
            'backgroundServiceRunning': true,
          };
        }
        return true;
      });
      final service = BackgroundAlertService(
        channel: channel,
        isAndroidOverride: true,
      );
      _seedHubs([_hubJson('hub1', '허브 1', 'token-1')], 'hub1');
      final controller = HubController(
        enableNotifications: true,
        backgroundAlertService: service,
        clientFactory: (profile) => HubApiClient(
          baseUrl: profile.url,
          token: profile.token,
          httpClient: _fakeHubClient(),
        ),
      );
      addTearDown(() async {
        controller.disconnect();
        controller.dispose();
        await _flushPlatformCalls();
      });

      await controller.init();
      expect(controller.backgroundAlertsEnabled, isTrue);
      expect(calls.any((c) => c.method == 'start'), isTrue);
    },
  );

  testWidgets(
      'HubsTab permission buttons open Notification, Battery, and App Permissions settings',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    final service = BackgroundAlertService(
      channel: channel,
      isAndroidOverride: true,
    );
    final controller = _controllerWithBackgroundService(service);
    addTearDown(controller.dispose);
    await controller.init();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: HubsTab(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('hubs-open-notif-settings-btn')));
    await tester.tap(find.byKey(const ValueKey('hubs-open-battery-settings-btn')));
    await tester.tap(find.byKey(const ValueKey('hubs-open-app-settings-btn')));
    await tester.pumpAndSettle();

    expect(calls.map((c) => c.method), [
      'openNotificationSettings',
      'openBatterySettings',
      'openAppDetailsSettings',
    ]);
  });

  test(
    'bot-to-bot messages never trigger push notifications or unread badges while bot-to-human alerts still fire',
    () async {
      SharedPreferences.setMockInitialValues({
        'peers_bridge.notif_enabled.v1': true,
      });
      final sseCtrl = StreamController<List<int>>();
      addTearDown(sseCtrl.close);
      final alerts = <Map<String, Object?>>[];

      final mockClient = MockClient.streaming((request, bodyStream) async {
        await bodyStream.toBytes();
        final path = request.url.path;
        if (path == '/api/snapshot') {
          return _jsonStreamResp({
            'peers': [
              {
                'id': 'op01',
                'alias': 'CEO',
                'role': 'human',
                'status': 'online',
              },
              {
                'id': 'bot01',
                'alias': 'OpsRep',
                'display_name': '운영봇',
                'role': 'openbot',
                'status': 'online',
              },
              {
                'id': 'bot02',
                'alias': 'CloudRep',
                'display_name': '클라우드봇',
                'role': 'openbot',
                'status': 'online',
              },
            ],
            'recent_messages': [
              {
                'id': 10,
                'from_id': 'op01',
                'to_id': 'bot01',
                'text': '기준선',
                'sent_at': '2026-12-07T00:00:00Z',
                'delivered': true,
                'room_id': 'direct:bot01',
              },
            ],
            'rooms': [
              {
                'id': 'grp:team1',
                'name': '전략방',
                'members': ['bot01', 'bot02'],
                'bot_relay': true,
              },
            ],
            'tasks': const [],
            'task_counts': const {},
          });
        }
        if (path == '/api/stream') {
          return http.StreamedResponse(
            sseCtrl.stream,
            200,
            headers: const {'content-type': 'text/event-stream'},
          );
        }
        return _jsonStreamResp({'ok': true});
      });

      final controller = HubController(
        enableNotifications: true,
        isPlayStoreBuild: true,
        alertDispatcher: ({id, required title, required body, payload}) {
          alerts.add({
            'id': id,
            'title': title,
            'body': body,
            'payload': payload,
          });
        },
        clientFactory: (profile) => HubApiClient(
          baseUrl: profile.url,
          token: profile.token,
          httpClient: mockClient,
        ),
      );
      addTearDown(() async {
        controller.disconnect();
        controller.dispose();
        await _flushPlatformCalls();
      });

      await controller.init();
      await controller.addAndActivateHub(
        url: 'https://hub.example.com',
        token: 'secret',
        name: 'Hub',
      );
      await _flushPlatformCalls();

      void emitMsg(Map<String, Object?> msg) {
        sseCtrl.add(utf8.encode('event: message\ndata: ${jsonEncode(msg)}\n\n'));
      }

      // 1) Direct bot-to-bot message (room_id null) -> NO alert, 0 unread
      emitMsg({
        'id': 11,
        'from_id': 'bot01',
        'to_id': 'bot02',
        'text': '[운영봇 → 클라우드봇] 실측 결과 전달',
        'sent_at': '2026-12-07T00:01:00Z',
        'delivered': false,
        'room_id': null,
      });
      // 2) Explicit peer: room message (even if to_id is dashboard) -> NO alert, 0 unread
      emitMsg({
        'id': 12,
        'from_id': 'bot02',
        'to_id': 'dashboard',
        'text': '[클라우드봇 → 운영봇] 확인 완료',
        'sent_at': '2026-12-07T00:01:05Z',
        'delivered': false,
        'room_id': 'peer:bot01:bot02',
      });
      // 3) Bot-to-bot relayed message inside a group room -> NO alert, 0 unread
      emitMsg({
        'id': 13,
        'from_id': 'bot01',
        'to_id': 'bot02',
        'text': '그룹 내 봇 간 릴레이 대화',
        'sent_at': '2026-12-07T00:01:10Z',
        'delivered': false,
        'room_id': 'grp:team1',
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(alerts, isEmpty);
      expect(controller.unreadCountForRoom('peer:bot01:bot02'), 0);
      expect(controller.unreadCountForRoom('grp:team1'), 0);
      expect(controller.totalUnreadCount, 0);

      // 4) Bot-to-human direct message -> DOES alert and increments unread
      emitMsg({
        'id': 14,
        'from_id': 'bot01',
        'to_id': 'op01',
        'text': '운영자님, 최종 보고서 올렸습니다.',
        'sent_at': '2026-12-07T00:02:00Z',
        'delivered': false,
        'room_id': 'direct:bot01',
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(alerts, hasLength(1));
      expect(alerts.first['title'], '운영봇');
      expect(alerts.first['body'], '운영자님, 최종 보고서 올렸습니다.');
      expect(alerts.first['payload'], 'direct:bot01');
      expect(controller.unreadCountForRoom('direct:bot01'), 1);
      expect(controller.totalUnreadCount, 1);
    },
  );
}
