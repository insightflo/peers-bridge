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

http.StreamedResponse _jsonResp(Object data, [int status = 200]) {
  return http.StreamedResponse(
    Stream.value(utf8.encode(jsonEncode(data))),
    status,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PeerInfo.notify_muted parsing & copyWith', () {
    test('parses notify_muted for true, 1, false, and omitted', () {
      final pTrue = PeerInfo.fromJson({
        'id': 'bot1',
        'status': 'online',
        'notify_muted': true,
      });
      final pOne = PeerInfo.fromJson({
        'id': 'bot2',
        'status': 'online',
        'notify_muted': 1,
      });
      final pFalse = PeerInfo.fromJson({
        'id': 'bot3',
        'status': 'online',
        'notify_muted': false,
      });
      final pOmitted = PeerInfo.fromJson({
        'id': 'bot4',
        'status': 'online',
      });

      expect(pTrue.notifyMuted, isTrue);
      expect(pOne.notifyMuted, isTrue);
      expect(pFalse.notifyMuted, isFalse);
      expect(pOmitted.notifyMuted, isFalse);

      final copied = pFalse.copyWith(notifyMuted: true);
      expect(copied.notifyMuted, isTrue);
      expect(copied.id, 'bot3');
      expect(copied.muted, isFalse);
    });
  });

  group('HubController notifyMuted state & notification suppression', () {
    test(
      'shouldNotifyForMessage respects notifyMuted and setPeerNotifyMuted suppresses SSE alerts & review tasks',
      () async {
        SharedPreferences.setMockInitialValues({
          'peers_bridge.notif_enabled.v1': true,
        });
        final sseCtrl = StreamController<List<int>>();
        addTearDown(sseCtrl.close);
        final alerts = <Map<String, Object?>>[];
        final patchBodies = <Map<String, dynamic>>[];
        var failNextPatch = false;
        var bot1Muted = false;

        final mockClient = MockClient.streaming((request, bodyStream) async {
          final bodyBytes = await bodyStream.toBytes();
          final path = request.url.path;
          if (path == '/api/snapshot') {
            return _jsonResp({
              'peers': [
                {
                  'id': 'op01',
                  'alias': 'Operator',
                  'role': 'human',
                  'status': 'online',
                },
                {
                  'id': 'bot01',
                  'alias': 'Alpha',
                  'display_name': '알파',
                  'role': 'openbot',
                  'status': 'online',
                  'notify_muted': bot1Muted,
                },
                {
                  'id': 'bot02',
                  'alias': 'Beta',
                  'display_name': '베타',
                  'role': 'openbot',
                  'status': 'online',
                  'notify_muted': true,
                },
              ],
              'recent_messages': [
                {
                  'id': 1,
                  'from_id': 'op01',
                  'to_id': 'bot01',
                  'text': 'baseline',
                  'sent_at': '2026-12-07T00:00:00Z',
                  'delivered': true,
                  'room_id': 'direct:bot01',
                },
              ],
              'rooms': const [],
              'tasks': const [],
              'task_counts': const {},
            });
          }
          if (request.method == 'PATCH' && path == '/api/peers/bot01') {
            if (failNextPatch) {
              failNextPatch = false;
              return _jsonResp({'error': 'server_error'}, 500);
            }
            final decoded =
                jsonDecode(utf8.decode(bodyBytes)) as Map<String, dynamic>;
            patchBodies.add(decoded);
            bot1Muted = decoded['notify_muted'] == true;
            return _jsonResp({
              'id': 'bot01',
              'alias': 'Alpha',
              'display_name': '알파',
              'role': 'openbot',
              'status': 'online',
              'notify_muted': bot1Muted,
            });
          }
          if (path == '/api/stream') {
            return http.StreamedResponse(
              sseCtrl.stream,
              200,
              headers: const {'content-type': 'text/event-stream'},
            );
          }
          return _jsonResp({'ok': true});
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
        addTearDown(() {
          controller.disconnect();
          controller.dispose();
        });

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.com',
          token: 'secret',
          name: 'Hub',
        );

        final msgFromBot1 = const ChatMessage(
          id: 2,
          fromId: 'bot01',
          toId: 'op01',
          text: 'hello from bot1',
          sentAt: '2026-12-07T00:01:00Z',
          roomId: 'direct:bot01',
        );
        final msgFromBot2 = const ChatMessage(
          id: 3,
          fromId: 'bot02',
          toId: 'op01',
          text: 'hello from bot2',
          sentAt: '2026-12-07T00:01:05Z',
          roomId: 'direct:bot02',
        );

        expect(controller.isPeerNotifyMuted('bot01'), isFalse);
        expect(controller.isPeerNotifyMuted('bot02'), isTrue);
        expect(
          controller.shouldNotifyForMessage(msgFromBot1, roomId: 'direct:bot01'),
          isTrue,
        );
        expect(
          controller.shouldNotifyForMessage(msgFromBot2, roomId: 'direct:bot02'),
          isFalse,
        );

        // Mute bot01 via controller
        final ok = await controller.setPeerNotifyMuted('bot01', true);
        expect(ok, isTrue);
        expect(patchBodies.last, {'notify_muted': true});
        expect(controller.isPeerNotifyMuted('bot01'), isTrue);
        expect(
          controller.shouldNotifyForMessage(msgFromBot1, roomId: 'direct:bot01'),
          isFalse,
        );

        // Emit incoming SSE message from now-muted bot01 -> NO alert
        sseCtrl.add(
          utf8.encode(
            'event: message\ndata: ${jsonEncode({
              'id': 4,
              'from_id': 'bot01',
              'to_id': 'op01',
              'text': 'silenced alert',
              'sent_at': '2026-12-07T00:02:00Z',
              'delivered': false,
              'room_id': 'direct:bot01',
            })}\n\n',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(alerts, isEmpty);

        // Emit snapshot with review task assigned ONLY to muted bots -> NO alert
        sseCtrl.add(
          utf8.encode(
            'event: snapshot\ndata: ${jsonEncode({
              'peers': [
                {'id': 'op01', 'alias': 'Operator', 'role': 'human', 'status': 'online'},
                {'id': 'bot01', 'alias': 'Alpha', 'display_name': '알파', 'role': 'openbot', 'status': 'online', 'notify_muted': true},
                {'id': 'bot02', 'alias': 'Beta', 'display_name': '베타', 'role': 'openbot', 'status': 'online', 'notify_muted': true},
              ],
              'recent_messages': const [],
              'rooms': const [],
              'tasks': [
                {
                  'id': 101,
                  'title': 'Muted bot review task',
                  'status': 'review',
                  'assignees': ['bot01', 'bot02'],
                },
              ],
              'task_counts': const {'review': 1},
            })}\n\n',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(alerts, isEmpty);

        // Rollback when PATCH fails
        failNextPatch = true;
        final failedOk = await controller.setPeerNotifyMuted('bot01', false);
        expect(failedOk, isFalse);
        expect(controller.isPeerNotifyMuted('bot01'), isTrue);

        // Unmute succeeds and future message alerts fire again
        final unmuteOk = await controller.setPeerNotifyMuted('bot01', false);
        expect(unmuteOk, isTrue);
        expect(controller.isPeerNotifyMuted('bot01'), isFalse);

        sseCtrl.add(
          utf8.encode(
            'event: message\ndata: ${jsonEncode({
              'id': 5,
              'from_id': 'bot01',
              'to_id': 'op01',
              'text': 'audible alert',
              'sent_at': '2026-12-07T00:03:00Z',
              'delivered': false,
              'room_id': 'direct:bot01',
            })}\n\n',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(alerts, hasLength(1));
        expect(alerts.first['body'], 'audible alert');
      },
    );
  });

  group('Mobile UI bell toggle & muted badges', () {
    testWidgets(
      'ChatRoomScreen AppBar bell toggles notifyMuted, and ChatsTab/PeersTab reflect muted badge',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final controller = HubController(enableNotifications: false);
        addTearDown(() {
          controller.disconnect();
          controller.dispose();
        });

        await controller.init();
        await controller.enterDemoMode();

        expect(controller.isPeerNotifyMuted('scout'), isFalse);

        // 1) Open 1:1 bot chat room -> bell button present & toggles state
        await tester.pumpWidget(
          MaterialApp(
            home: ChatRoomScreen(
              controller: controller,
              roomId: 'direct:scout',
            ),
          ),
        );
        await tester.pumpAndSettle();

        final bellBtn = find.byKey(const ValueKey('chat-notify-mute-btn'));
        expect(bellBtn, findsOneWidget);
        expect(find.byIcon(Icons.notifications_outlined), findsOneWidget);

        await tester.tap(bellBtn);
        await tester.pumpAndSettle();

        expect(controller.isPeerNotifyMuted('scout'), isTrue);
        expect(find.byIcon(Icons.notifications_off_outlined), findsOneWidget);
        expect(find.text('Scout 알림을 껐습니다'), findsOneWidget);

        // 2) ChatsTab shows muted bell icon next to Scout's 1:1 row title
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ChatsTab(controller: controller)),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-notify-muted-scout')),
          findsOneWidget,
        );

        // 3) PeersTab shows muted badge and 1-tap toggle unmutes Scout
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListenableBuilder(
                listenable: controller,
                builder: (_, _) => PeersTab(controller: controller),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('peer-notify-muted-badge-scout')),
          findsOneWidget,
        );

        final peerBell = find.byKey(const ValueKey('peer-notify-mute-scout'));
        expect(peerBell, findsOneWidget);
        await tester.tap(peerBell);
        await tester.pumpAndSettle();

        expect(controller.isPeerNotifyMuted('scout'), isFalse);
        expect(
          find.byKey(const ValueKey('peer-notify-muted-badge-scout')),
          findsNothing,
        );
        expect(find.text('Scout 알림을 켰습니다'), findsOneWidget);

        // 4) Non-direct room ('all') hides the 1:1 notify mute bell
        await tester.pumpWidget(
          MaterialApp(
            home: ChatRoomScreen(controller: controller, roomId: 'all'),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-notify-mute-btn')),
          findsNothing,
        );
      },
    );
  });
}
