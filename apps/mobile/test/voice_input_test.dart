import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/media_viewer_service.dart';
import 'package:peers_bridge_mobile/services/voice_service.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
      'Voice input populates composer for confirm-before-send (Device STT + LiveKit Nova-3) and supports native TTS',
      (tester) async {
    SharedPreferences.setMockInitialValues({});

    const channel = MethodChannel('si.insightflo.peers_bridge/voice_test');
    final nativeCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async {
        nativeCalls.add(call);
        return true;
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

    final sentMessages = <Map<String, dynamic>>[];
    var tokenRequests = 0;

    final mockClient = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/voice/config')) {
        return http.Response(
          jsonEncode({
            'livekit_enabled': true,
            'url': 'wss://demo.livekit.cloud',
            'model': 'deepgram/nova-3',
            'language': 'ko',
            'agent_name': 'peers-stt',
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/voice/token')) {
        tokenRequests++;
        return http.Response(
          jsonEncode({
            'ok': true,
            'url': 'wss://demo.livekit.cloud',
            'token': 'jwt.livekit.token',
            'room': 'stt-1234',
            'model': 'deepgram/nova-3',
            'language': 'ko',
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/messages') && req.method == 'POST') {
        sentMessages.add(jsonDecode(req.body) as Map<String, dynamic>);
        return http.Response(jsonEncode({'ok': true, 'id': 77}), 201);
      }
      if (path.endsWith('/api/snapshot')) {
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
              {'id': 'b1', 'alias': '운영봇', 'role': 'openbot', 'status': 'online'},
            ],
            'rooms': [],
            'recent_messages': [
              {
                'id': 1,
                'from_id': 'b1',
                'to_id': 'me1',
                'text': '음성 읽기 테스트 메시지입니다.',
                'sent_at': '2026-12-05T10:00:00Z',
                'delivered': true,
                'room_id': 'direct:b1',
              },
            ],
            'tasks': [],
            'task_counts': {},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/messages')) {
        return http.Response(
          jsonEncode({'messages': [], 'has_more': false}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 200);
    });

    final controller = HubController(
      enableNotifications: false,
      clientFactory: (profile) => HubApiClient(
        baseUrl: profile.url,
        token: profile.token,
        httpClient: mockClient,
      ),
    );
    await controller.init();
    await controller.addAndActivateHub(
      url: 'https://hub.example.com',
      token: 'secret',
      name: 'Voice Hub',
    );
    await controller.refreshVoiceConfig();
    expect(controller.voiceConfig.livekitEnabled, isTrue);
    expect(controller.effectiveVoiceEngine, 'livekit');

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

    // 1) Tapping mic starts LiveKit Nova-3 STT by default when hub enables LiveKit.
    await tester.tap(find.byKey(const ValueKey('voice-mic-btn')));
    await tester.pumpAndSettle();
    expect(tokenRequests, 1);
    expect(nativeCalls.last.method, 'startLiveKitStt');
    expect(find.text('Nova-3'), findsOneWidget);

    // 2) Simulated transcript populates TextField WITHOUT auto-sending.
    voiceService.emitForTest(
      const VoiceEvent(
        kind: VoiceEventKind.transcript,
        text: '오늘 배포 상태 알려줘',
        isFinal: true,
        engine: 'livekit',
      ),
    );
    await tester.pumpAndSettle();

    final textField = tester.widget<TextField>(find.byType(TextField));
    expect(textField.controller?.text, '오늘 배포 상태 알려줘');
    expect(sentMessages, isEmpty); // Confirm-before-send!

    // 3) Switching engine pill switches to built-in device STT.
    await tester.tap(find.text('Nova-3'));
    await tester.pumpAndSettle();
    expect(controller.effectiveVoiceEngine, 'device');
    expect(nativeCalls.any((c) => c.method == 'startDeviceStt'), isTrue);

    // 4) User taps "완료" to stop listening, then taps Send to transmit.
    await tester.tap(find.text('완료'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
    expect(sentMessages.length, 1);
    expect(sentMessages.first['text'], '오늘 배포 상태 알려줘');

    // 5) Long-pressing a bot message exposes built-in TTS ("음성으로 듣기 (내장 TTS)").
    await tester.longPress(find.text('음성 읽기 테스트 메시지입니다.'));
    await tester.pumpAndSettle();
    expect(find.text('음성으로 듣기 (내장 TTS)'), findsOneWidget);
    await tester.tap(find.text('음성으로 듣기 (내장 TTS)'));
    await tester.pumpAndSettle();
    expect(nativeCalls.last.method, 'speak');
    expect(
      (nativeCalls.last.arguments as Map)['text'],
      '음성 읽기 테스트 메시지입니다.',
    );

    controller.dispose();
  });

  testWidgets(
      'Video attachments render as Signal Hub video card and open in-app MediaViewer with Cloudflare Cookie',
      (tester) async {
    SharedPreferences.setMockInitialValues({});

    const mediaChannel = MethodChannel('si.insightflo.peers_bridge/media_test');
    final mediaCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      mediaChannel,
      (call) async {
        mediaCalls.add(call);
        return true;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        mediaChannel,
        null,
      );
    });

    final mediaViewer = MediaViewerService(
      channel: mediaChannel,
      isAndroidOverride: true,
    );

    expect(
      const MessageAttachment(
        id: 'v1',
        name: 'promo.mp4',
        size: 9443204,
        mime: 'application/octet-stream',
      ).isVideo,
      isTrue,
    );

    final mockClient = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/snapshot')) {
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
              {'id': 'b1', 'alias': 'GrokBot', 'role': 'openbot', 'status': 'online'},
            ],
            'rooms': [],
            'recent_messages': [
              {
                'id': 42,
                'from_id': 'b1',
                'to_id': 'me1',
                'text': '완성된 홍보 영상입니다.',
                'sent_at': '2026-12-05T14:11:00Z',
                'delivered': true,
                'room_id': 'direct:b1',
                'attachments': [
                  {
                    'id': 'vid-04e9',
                    'name': 'peers-bridge-promo_16x9.mp4',
                    'size': 9443204,
                    'mime': 'video/mp4',
                  },
                ],
              },
            ],
            'tasks': [],
            'task_counts': {},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/messages')) {
        return http.Response(
          jsonEncode({'messages': [], 'has_more': false}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 200);
    });

    final controller = HubController(
      enableNotifications: false,
      clientFactory: (profile) => HubApiClient(
        baseUrl: profile.url,
        token: profile.token,
        extraHeaders: profile.serviceAuthHeaders,
        httpClient: mockClient,
      ),
    );
    await controller.init();
    await controller.addAndActivateHub(
      url: 'https://hub.example.com',
      token: 'secret',
      name: 'Media Hub',
      extraHeaders: const {'Cookie': 'CF_Authorization=cf-jwt-token'},
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: ChatRoomScreen(
          controller: controller,
          roomId: 'direct:b1',
          mediaViewerService: mediaViewer,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('video-att-vid-04e9')), findsOneWidget);
    expect(find.text('peers-bridge-promo_16x9.mp4'), findsOneWidget);
    expect(find.text('VIDEO · 9.0 MB'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('video-att-vid-04e9')));
    await tester.pumpAndSettle();

    expect(mediaCalls.length, 1);
    expect(mediaCalls.first.method, 'openMedia');
    final args = mediaCalls.first.arguments as Map;
    expect(args['kind'], 'video');
    expect(args['cookie'], 'CF_Authorization=cf-jwt-token');
    expect((args['url'] as String).contains('/attachments/vid-04e9'), isTrue);

    controller.dispose();
  });
}
