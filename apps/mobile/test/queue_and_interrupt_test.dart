import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _RecordedReq {
  _RecordedReq(this.method, this.path, this.body);
  final String method;
  final String path;
  final Map<String, dynamic> body;
}

class _QueueInterruptFakeHub {
  _QueueInterruptFakeHub({
    this.botActivity = 'idle',
    this.botActivityDetail = '',
    List<Map<String, dynamic>>? initialMessages,
  }) : messages = initialMessages ?? [];

  final List<StreamController<List<int>>> _sse = [];
  final List<_RecordedReq> requests = [];
  String botActivity;
  String botActivityDetail;
  final List<Map<String, dynamic>> messages;

  http.StreamedResponse _jsonResp(Object data, {int status = 200}) {
    final bytes = utf8.encode(jsonEncode(data));
    return http.StreamedResponse(
      Stream.value(bytes),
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
              'id': 'b1',
              'alias': 'Builder',
              'role': 'codex',
              'status': 'online',
              'activity': botActivity,
              'activity_detail': botActivityDetail,
              'activity_updated_at': DateTime.now().toUtc().toIso8601String(),
              'muted': false,
            },
          ],
          'recent_messages': List<Map<String, dynamic>>.from(messages),
          'rooms': const [],
        });
      }
      if (p.endsWith('/api/messages') && req.method == 'GET') {
        return _jsonResp({
          'messages': List<Map<String, dynamic>>.from(messages),
          'has_more': false,
        });
      }
      if (p.startsWith('/api/messages/') && req.method == 'DELETE') {
        final idStr = p.substring('/api/messages/'.length);
        final id = int.tryParse(idStr);
        final idx = messages.indexWhere((m) => m['id'] == id);
        if (idx >= 0) {
          final msg = messages[idx];
          if (msg['delivered'] == 1 || msg['delivered'] == true) {
            return _jsonResp(
              {'ok': false, 'error': 'already_delivered'},
              status: 409,
            );
          }
          messages.removeAt(idx);
          return _jsonResp({'ok': true, 'id': id});
        }
        return _jsonResp({'ok': false, 'error': 'not_found'}, status: 404);
      }
      if (p.startsWith('/api/peers/') &&
          p.endsWith('/interrupt') &&
          req.method == 'POST') {
        final peerId = Uri.decodeComponent(
          p.substring('/api/peers/'.length, p.length - '/interrupt'.length),
        );
        return _jsonResp({'ok': true, 'peer_id': peerId, 'seq': 1});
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

Future<HubController> _createController(
  _QueueInterruptFakeHub fake, {
  AppLanguage language = AppLanguage.ko,
}) async {
  final c = HubController(
    clientFactory: fake.buildClient,
    enableNotifications: false,
    standaloneUpdateFetcher: (_) async => null,
    defaultLanguage: language,
  );
  await c.init();
  await c.addAndActivateHub(
    name: 'Test Hub',
    url: 'https://hub.example.test',
    token: 'tok',
  );
  return c;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('HubApiClient interruptPeer & cancelPendingMessage', () {
    test('interruptPeer POSTs /api/peers/b1/interrupt and returns true on 200',
        () async {
      _RecordedReq? recorded;
      final mock = MockClient.streaming((req, bodyStream) async {
        final raw = await bodyStream.bytesToString();
        recorded = _RecordedReq(
          req.method,
          req.url.path,
          raw.isNotEmpty ? jsonDecode(raw) as Map<String, dynamic> : {},
        );
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(jsonEncode({'ok': true, 'peer_id': 'b1', 'seq': 1})),
          ),
          200,
          headers: const {'content-type': 'application/json'},
        );
      });

      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'secret',
        httpClient: mock,
      );
      addTearDown(client.close);

      final ok = await client.interruptPeer('b1', roomId: 'direct:b1');
      expect(ok, isTrue);
      expect(recorded?.method, 'POST');
      expect(recorded?.path, '/api/peers/b1/interrupt');
      expect(recorded?.body['room_id'], 'direct:b1');
      expect(recorded?.body['reason'], 'user_stop');
    });

    test('cancelPendingMessage DELETEs /api/messages/42 -> true on 200, false on 409',
        () async {
      var callCount = 0;
      final paths = <String>[];
      final methods = <String>[];

      final mock = MockClient.streaming((req, bodyStream) async {
        await bodyStream.drain<void>();
        callCount++;
        paths.add(req.url.path);
        methods.add(req.method);
        if (callCount == 1) {
          return http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode({'ok': true, 'id': 42}))),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({'ok': false, 'error': 'already_delivered'}),
            ),
          ),
          409,
          headers: const {'content-type': 'application/json'},
        );
      });

      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'secret',
        httpClient: mock,
      );
      addTearDown(client.close);

      expect(await client.cancelPendingMessage(42), isTrue);
      expect(await client.cancelPendingMessage(42), isFalse);
      expect(methods, ['DELETE', 'DELETE']);
      expect(paths, ['/api/messages/42', '/api/messages/42']);
    });

    test('DemoHubApiClient supports interruptPeer and cancelPendingMessage',
        () async {
      final demo = DemoHubApiClient(replyDelay: Duration.zero);
      addTearDown(demo.close);

      await demo.sendMessage(
        fromId: 'me',
        toId: 'reviewer', // offline demo peer -> undelivered queued message
        roomId: 'direct:reviewer',
        text: 'Queued demo message',
      );
      final before = await demo.fetchRoomMessages('direct:reviewer');
      final pending = before.messages.where((m) => !m.delivered).toList();
      expect(pending, isNotEmpty);

      expect(await demo.cancelPendingMessage(pending.first.id), isTrue);
      final after = await demo.fetchRoomMessages('direct:reviewer');
      expect(after.messages.any((m) => m.id == pending.first.id), isFalse);

      expect(
        await demo.interruptPeer('scout', roomId: 'direct:scout'),
        isTrue,
      );
    });
  });

  group('ChatRoomScreen Pending Queue Bar & Stop/Interrupt Button', () {
    testWidgets(
        'renders pending queue chip and tapping cancel calls DELETE and removes chip',
        (tester) async {
      final fake = _QueueInterruptFakeHub(
        initialMessages: [
          {
            'id': 42,
            'from_id': 'me1',
            'from_alias': 'CEO',
            'to_id': 'b1',
            'room_id': 'direct:b1',
            'text': '빌드 로그 확인해 주세요',
            'sent_at': DateTime.now().toUtc().toIso8601String(),
            'delivered': 0,
          },
          {
            'id': 43,
            'from_id': 'me1',
            'from_alias': 'CEO',
            'to_id': 'b1',
            'room_id': 'direct:b1',
            'text': '이미 전달된 메시지',
            'sent_at': DateTime.now().toUtc().toIso8601String(),
            'delivered': 1,
          },
        ],
      );
      addTearDown(fake.dispose);
      final controller = await _createController(fake);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        find.byKey(const ValueKey('chat-pending-queue-bar')),
        findsOneWidget,
      );
      expect(find.text('⏳ 대기 중 (1)'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('chat-cancel-pending-42')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('chat-cancel-pending-43')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey('chat-cancel-pending-42')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        fake.requests.any(
          (r) => r.method == 'DELETE' && r.path == '/api/messages/42',
        ),
        isTrue,
      );
      expect(
        find.byKey(const ValueKey('chat-pending-queue-bar')),
        findsNothing,
      );
    });

    testWidgets(
        'renders interrupt button when bot is working and tapping calls POST /api/peers/b1/interrupt',
        (tester) async {
      final fake = _QueueInterruptFakeHub(
        botActivity: 'working',
        botActivityDetail: '코드 테스트 실행 중',
      );
      addTearDown(fake.dispose);
      final controller = await _createController(fake);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Unified bottom work bar hosts the Stop button right above the composer without duplicating top/bottom bars.
      final workBar = find.byKey(const ValueKey('chat-work-status-bar'));
      expect(workBar, findsOneWidget);
      expect(find.byKey(const ValueKey('chat-interrupt-bar')), findsNothing);
      expect(find.byKey(const ValueKey('typing-b1')), findsNothing);
      final composerBox = tester.getRect(find.byType(TextField).first);
      final barBox = tester.getRect(workBar);
      expect(barBox.bottom, lessThanOrEqualTo(composerBox.top + 8));
      expect(barBox.top, greaterThan(300));
      final stopBtn = find.byKey(const ValueKey('chat-interrupt-bot-btn'));
      expect(stopBtn, findsOneWidget);
      // Redesign: soft coral-bordered pill reads '■ 중지'.
      expect(find.text('■ 중지'), findsOneWidget);

      await tester.tap(stopBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        fake.requests.any(
          (r) =>
              r.method == 'POST' &&
              r.path == '/api/peers/b1/interrupt' &&
              r.body['room_id'] == 'direct:b1' &&
              r.body['reason'] == 'user_stop',
        ),
        isTrue,
      );
      expect(find.text('⏹ 작업 중단을 요청했습니다.'), findsOneWidget);
    });

    testWidgets('zero layout overflow on 360x640 viewport (dark/light & KO/EN)',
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
        for (final theme in [buildDarkTheme(), buildLightTheme()]) {
          final fake = _QueueInterruptFakeHub(
            botActivity: 'working',
            botActivityDetail:
                'Running very long end-to-end verification pipeline across multiple modules and targets',
            initialMessages: [
              {
                'id': 101,
                'from_id': 'me1',
                'from_alias': 'CEO',
                'to_id': 'b1',
                'room_id': 'direct:b1',
                'text':
                    '아주 긴 대기 중인 메시지 텍스트가 360px 좁은 화면에서도 오버플로우 없이 말줄임 처리되어야 합니다.',
                'sent_at': DateTime.now().toUtc().toIso8601String(),
                'delivered': 0,
              },
              {
                'id': 102,
                'from_id': 'me1',
                'from_alias': 'CEO',
                'to_id': 'b1',
                'room_id': 'direct:b1',
                'text':
                    'Second very long queued outgoing message to test horizontal scrolling and truncation cleanly',
                'sent_at': DateTime.now().toUtc().toIso8601String(),
                'delivered': 0,
              },
            ],
          );
          final controller = await _createController(fake, language: lang);

          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));

          expect(
            find.byKey(const ValueKey('chat-pending-queue-bar')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('chat-interrupt-bot-btn')),
            findsOneWidget,
          );
          expect(
            find.text(lang == AppLanguage.ko ? '■ 중지' : '■ Stop'),
            findsOneWidget,
          );

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          controller.dispose();
          fake.dispose();
        }
      }

      expect(overflowErrors, isEmpty);
    });
  });
}
