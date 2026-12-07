import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/media_viewer_service.dart';
import 'package:peers_bridge_mobile/services/voice_service.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/voice_settings_sheet.dart';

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

  testWidgets(
      'LiveKit key setup sheet saves via PUT /api/voice/config and finished bots do not linger as typing',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    Map<String, dynamic>? savedPayload;
    final now = DateTime.now().toUtc();
    final tMe = now.subtract(const Duration(seconds: 90)).toIso8601String();
    final tBotReply = now.subtract(const Duration(seconds: 80)).toIso8601String();
    final tStaleAct = now.subtract(const Duration(seconds: 100)).toIso8601String();

    final mockClient = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/voice/config') && req.method == 'GET') {
        return http.Response(
          jsonEncode({
            'livekit_enabled': savedPayload != null,
            'url': savedPayload?['url'] ?? '',
            'model': 'deepgram/nova-3',
            'language': 'ko',
            'api_key_set': savedPayload != null,
            'api_secret_set': savedPayload != null,
            'source': savedPayload != null ? 'ui' : 'none',
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/voice/config') && req.method == 'PUT') {
        savedPayload = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'ok': true,
            'livekit_enabled': true,
            'url': savedPayload!['url'],
            'model': 'deepgram/nova-3',
            'language': 'ko',
            'api_key_set': true,
            'api_secret_set': true,
            'source': 'ui',
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/snapshot')) {
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
              {
                'id': 'b1',
                'alias': '운영봇',
                'role': 'openbot',
                'status': 'online',
                // Stale queue detail from before bot already finished replying
                'activity': 'working',
                'activity_detail': '대기열 처리중',
                'activity_updated_at': tStaleAct,
              },
              {
                'id': 'b2',
                'alias': '윈도우봇',
                'role': 'openbot',
                'status': 'online',
              },
            ],
            'rooms': [],
            'recent_messages': [
              {
                'id': 1,
                'from_id': 'me1',
                'to_id': 'b1',
                'text': '완료했어?',
                'sent_at': tMe,
                'delivered': true,
                'room_id': 'direct:b1',
              },
              {
                'id': 2,
                'from_id': 'b1',
                'to_id': 'me1',
                'text': '네, 모두 종결했습니다.',
                'sent_at': tBotReply,
                'delivered': true,
                'room_id': 'direct:b1',
              },
              // Old message (> 45s) to idle bot b2 with no explicit working state
              {
                'id': 3,
                'from_id': 'me1',
                'to_id': 'b2',
                'text': '고마워',
                'sent_at': tMe,
                'delivered': true,
                'room_id': 'direct:b2',
              },
            ],
            'tasks': [],
            'task_counts': {},
          }),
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

    // Finished bots must NOT show phantom typing indicators.
    expect(controller.typingPeersForRoom('direct:b1'), isEmpty);
    expect(controller.typingPeersForRoom('direct:b2'), isEmpty);

    // HubsTab exposes "키 설정" button that opens the LiveKit config sheet and saves to hub.
    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: Scaffold(body: HubsTab(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();

    await tester.dragUntilVisible(
      find.byKey(const ValueKey('hubs-voice-settings-btn')),
      find.byType(ListView),
      const Offset(0, -160),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hubs-voice-settings-btn')));
    await tester.pumpAndSettle();

    // Switch provider dropdown to legacy LiveKit to verify backward compatibility.
    await tester.tap(find.byKey(const ValueKey('voice-provider-select')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('LiveKit Inference').last);
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('voice-lk-url')),
      'wss://my-lk.livekit.cloud',
    );
    await tester.enterText(
      find.byKey(const ValueKey('voice-lk-key')),
      'APImykey',
    );
    await tester.enterText(
      find.byKey(const ValueKey('voice-lk-secret')),
      'mysecret',
    );
    await tester.ensureVisible(find.byKey(const ValueKey('voice-lk-save')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('voice-lk-save')));
    await tester.pumpAndSettle();

    expect(savedPayload?['url'], 'wss://my-lk.livekit.cloud');
    expect(savedPayload?['api_key'], 'APImykey');
    expect(savedPayload?['api_secret'], 'mysecret');
    expect(controller.voiceConfig.livekitEnabled, isTrue);

    controller.dispose();
  });

  testWidgets(
      'Final transcript delivered asynchronously after tapping Done still populates composer',
      (tester) async {
    SharedPreferences.setMockInitialValues({});

    const testChannel = MethodChannel('si.insightflo.peers_bridge/voice_late');
    final nativeCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      testChannel,
      (call) async {
        nativeCalls.add(call);
        return true;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        testChannel,
        null,
      );
    });

    final voiceService = VoiceService(
      channel: testChannel,
      isAndroidOverride: true,
    );

    final mockClient = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/snapshot')) {
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
              {'id': 'b1', 'alias': '운영봇', 'role': 'openbot', 'status': 'online'},
            ],
            'recent_messages': [],
            'rooms': [],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/voice/config')) {
        return http.Response(
          jsonEncode({'livekit_enabled': false}),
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
      if (path.endsWith('/api/tasks')) {
        return http.Response(
          jsonEncode({'tasks': [], 'counts': {}}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/version')) {
        return http.Response(
          jsonEncode({'server_version': kAppVersion, 'update_available': false}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 200);
    });

    final controller = HubController(
      clientFactory: (p) => HubApiClient(
        baseUrl: p.url,
        token: p.token,
        httpClient: mockClient,
      ),
      enableNotifications: false,
      standaloneUpdateFetcher: (_) async => null,
    );
    await controller.init();
    await controller.addAndActivateHub(
      name: 'Voice Late Hub',
      url: 'https://hub.example.test',
      token: 't',
    );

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

    // Start device STT and tap Done BEFORE onResults fires
    await tester.tap(find.byKey(const ValueKey('voice-mic-btn')));
    await tester.pumpAndSettle();
    expect(nativeCalls.last.method, 'startDeviceStt');

    await tester.tap(find.text('완료'));
    await tester.pumpAndSettle();
    expect(nativeCalls.last.method, 'stopStt');

    // Native SpeechRecognizer flushes final onResults() asynchronously after stopListening()
    voiceService.emitForTest(
      const VoiceEvent(
        kind: VoiceEventKind.transcript,
        text: '방금 말한 내용이 입력창에 들어갑니다',
        isFinal: true,
        engine: 'device',
      ),
    );
    await tester.pumpAndSettle();

    final textField = tester.widget<TextField>(find.byType(TextField));
    expect(textField.controller?.text, '방금 말한 내용이 입력창에 들어갑니다');

    controller.dispose();
  });

  testWidgets(
      'Voice settings sheet runs LiveKit connection test and renders diagnostic result',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    Map<String, dynamic>? testPayload;

    final mockClient = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/voice/config') && req.method == 'GET') {
        return http.Response(
          jsonEncode({
            'livekit_enabled': true,
            'worker_online': false,
            'url': 'wss://saved.livekit.cloud',
            'api_key_set': true,
            'api_secret_set': true,
            'api_key_hint': 'API1…99',
            'model': 'deepgram/nova-3',
            'language': 'ko',
            'source': 'ui',
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/voice/test') && req.method == 'POST') {
        testPayload = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'ok': true,
            'server_auth_ok': true,
            'worker_online': true,
            'latency_ms': 42,
            'agent_name': 'peers-stt',
            'model': 'deepgram/nova-3',
            'detail': 'LiveKit 서버 인증(42ms) 및 STT 워커(peers-stt) 정상 연결 확인!',
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/snapshot')) {
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
            ],
            'recent_messages': [],
            'rooms': [],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/version')) {
        return http.Response(
          jsonEncode({'server_version': kAppVersion, 'update_available': false}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 200);
    });

    final controller = HubController(
      clientFactory: (p) => HubApiClient(
        baseUrl: p.url,
        token: p.token,
        httpClient: mockClient,
      ),
      enableNotifications: false,
      standaloneUpdateFetcher: (_) async => null,
    );
    await controller.init();
    await controller.addAndActivateHub(
      name: 'Test Voice Hub',
      url: 'https://hub.example.test',
      token: 't',
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: Scaffold(body: HubsTab(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();

    await tester.dragUntilVisible(
      find.byKey(const ValueKey('hubs-voice-settings-btn')),
      find.byType(ListView),
      const Offset(0, -160),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hubs-voice-settings-btn')));
    await tester.pumpAndSettle();

    final testBtn = find.byKey(const ValueKey('voice-lk-test'));
    await tester.ensureVisible(testBtn);
    await tester.pumpAndSettle();
    await tester.tap(testBtn);
    await tester.pumpAndSettle();

    expect(testPayload?['url'], 'wss://saved.livekit.cloud');
    expect(find.byKey(const ValueKey('voice-lk-test-result')), findsOneWidget);
    expect(find.textContaining('42ms'), findsWidgets);
    expect(controller.voiceConfig.workerOnline, isTrue);

    controller.dispose();
  });

  testWidgets(
      'Worker-free Direct Deepgram STT saves 1 key, records audio, transcribes via /api/voice/transcribe, and populates composer',
      (tester) async {
    SharedPreferences.setMockInitialValues({});

    final tempAudio = File(
      '${Directory.systemTemp.path}/peers_test_voice_${DateTime.now().millisecondsSinceEpoch}.m4a',
    );
    tempAudio.writeAsBytesSync(List<int>.filled(256, 7));
    addTearDown(() {
      if (tempAudio.existsSync()) tempAudio.deleteSync();
    });

    const channel = MethodChannel('si.insightflo.peers_bridge/voice_direct');
    final nativeCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async {
        nativeCalls.add(call);
        if (call.method == 'stopAudioRecording') {
          return tempAudio.path;
        }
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

    var transcribeCalls = 0;
    final mockClient = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/voice/config') && req.method == 'GET') {
        return http.Response(
          jsonEncode({
            'provider': 'deepgram',
            'direct_stt_enabled': true,
            'direct_provider': 'deepgram',
            'direct_api_key_set': true,
            'direct_api_key_hint': 'dg_1…99',
            'direct_model': 'nova-3',
            'language': 'ko',
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/voice/transcribe') && req.method == 'POST') {
        transcribeCalls++;
        expect(req.bodyBytes.length, 256);
        return http.Response(
          jsonEncode({
            'ok': true,
            'text': '워커 없이 바로 변환된 음성입니다',
            'provider': 'deepgram',
            'model': 'nova-3',
            'latency_ms': 180,
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/snapshot')) {
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
              {'id': 'b1', 'alias': '운영봇', 'role': 'openbot', 'status': 'online'},
            ],
            'rooms': [],
            'recent_messages': [],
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
      clientFactory: (p) => HubApiClient(
        baseUrl: p.url,
        token: p.token,
        httpClient: mockClient,
      ),
    );
    await controller.init();
    await controller.addAndActivateHub(
      url: 'https://hub.example.test',
      token: 'tok',
      name: 'Direct STT Hub',
    );
    await controller.refreshVoiceConfig();
    expect(controller.effectiveVoiceEngine, 'cloud');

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

    // 1) Tap mic -> starts native MediaRecorder (zero worker!)
    await tester.tap(find.byKey(const ValueKey('voice-mic-btn')));
    await tester.pumpAndSettle();
    expect(nativeCalls.last.method, 'startAudioRecording');
    expect(find.text('Nova-3'), findsOneWidget);

    // 2) Tap Done -> stops recorder, uploads audio to /api/voice/transcribe, fills composer!
    await tester.tap(find.text('완료'));
    await tester.pumpAndSettle();
    expect(nativeCalls.last.method, 'stopAudioRecording');
    expect(transcribeCalls, 1);

    final textField = tester.widget<TextField>(find.byType(TextField));
    expect(textField.controller?.text, '워커 없이 바로 변환된 음성입니다');

    controller.dispose();
  });

  testWidgets(
      'Custom Cloud TTS tests credentials in settings sheet and plays MP3 audio via playAudioFile',
      (tester) async {
    SharedPreferences.setMockInitialValues({});

    const channel = MethodChannel('si.insightflo.peers_bridge/voice_cloud_tts');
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

    var ttsSynthCalls = 0;
    final mockClient = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/voice/config') && req.method == 'GET') {
        return http.Response(
          jsonEncode({
            'provider': 'openai',
            'direct_stt_enabled': true,
            'tts_provider': 'openai',
            'tts_enabled': true,
            'tts_api_key_set': true,
            'tts_reusing_stt_key': true,
            'tts_voice': 'coral',
            'tts_model': 'gpt-4o-mini-tts',
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/voice/tts') && req.method == 'POST') {
        ttsSynthCalls++;
        return http.Response.bytes(
          Uint8List.fromList([73, 68, 51, 1, 2, 3, 4]),
          200,
          headers: {'content-type': 'audio/mpeg'},
        );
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
                'id': 99,
                'from_id': 'b1',
                'to_id': 'me1',
                'text': '클라우드 음성 읽기 테스트입니다.',
                'sent_at': '2026-12-06T14:00:00Z',
                'delivered': true,
                'room_id': 'direct:b1',
              },
            ],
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
      clientFactory: (p) => HubApiClient(
        baseUrl: p.url,
        token: p.token,
        httpClient: mockClient,
      ),
    );
    await controller.init();
    await controller.addAndActivateHub(
      url: 'https://hub.example.test',
      token: 'tok',
      name: 'Cloud TTS Hub',
    );
    await controller.refreshVoiceConfig();
    expect(controller.voiceConfig.ttsEnabled, isTrue);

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

    await tester.longPress(find.text('클라우드 음성 읽기 테스트입니다.'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('음성으로 듣기 (내장 TTS)'));
    await tester.pumpAndSettle();

    expect(ttsSynthCalls, 1);
    expect(nativeCalls.last.method, 'playAudioFile');
    final playedPath = (nativeCalls.last.arguments as Map)['path'] as String;
    expect(playedPath.endsWith('.mp3'), isTrue);
    final f = File(playedPath);
    if (f.existsSync()) f.deleteSync();

    controller.dispose();
  });

  testWidgets(
    'Bot bubble 1-tap speaker plays/stops TTS and Auto-Read toggle reads new incoming bot replies',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final nativeCalls = <MethodCall>[];
      const voiceChannel = MethodChannel('si.insightflo.peers_bridge/voice');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(voiceChannel, (call) async {
        nativeCalls.add(call);
        if (call.method == 'speak' || call.method == 'stopSpeak') return true;
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(voiceChannel, null);
      });

      final voiceService = VoiceService(
        channel: voiceChannel,
        isAndroidOverride: true,
      );
      final now = DateTime.now().millisecondsSinceEpoch;
      final messages = <Map<String, dynamic>>[
        {
          'id': 301,
          'from_id': 'b1',
          'from_alias': 'Bot',
          'from_display_name': '봇',
          'to_id': 'me1',
          'text': '원탭 음성 읽기 테스트입니다.',
          'sent_at': now - 20000,
          'delivered': true,
          'room_id': 'direct:b1',
        },
      ];

      final mockClient = MockClient((req) async {
        if (req.url.path == '/api/voice/config') {
          return http.Response(
            jsonEncode({'provider': 'device', 'tts_provider': 'device'}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/messages' && req.method == 'GET') {
          return http.Response(
            jsonEncode({
              'messages': messages,
              'has_more': false,
              'next_before_id': null,
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/snapshot') {
          return http.Response(
            jsonEncode({
              'peers': [
                {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
                {'id': 'b1', 'alias': 'Bot', 'role': 'openbot', 'status': 'online'},
              ],
              'rooms': const [],
              'recent_messages': messages,
              'tasks': const [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 200);
      });

      final controller = HubController(
        enableNotifications: false,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          httpClient: mockClient,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'https://hub.example.test',
        token: 'tok',
        name: 'Quick TTS Hub',
      );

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

      // 1-tap speaker button beside bot bubble starts and stops TTS.
      final speakBtn = find.byKey(const ValueKey('msg-speak-301'));
      expect(speakBtn, findsOneWidget);
      await tester.tap(speakBtn);
      await tester.pump();
      expect(nativeCalls.last.method, 'speak');
      expect((nativeCalls.last.arguments as Map)['text'], '원탭 음성 읽기 테스트입니다.');

      // Second tap stops speaking.
      await tester.tap(speakBtn);
      await tester.pump();
      expect(nativeCalls.last.method, 'stopSpeak');

      // Enable Auto-Read toggle and verify newly arriving bot reply speaks automatically.
      final autoBtn = find.byKey(const ValueKey('chat-auto-read-tts-btn'));
      expect(autoBtn, findsOneWidget);
      expect(controller.autoReadTts, isFalse);
      await tester.tap(autoBtn);
      await tester.pump();
      expect(controller.autoReadTts, isTrue);

      messages.add({
        'id': 302,
        'from_id': 'b1',
        'from_alias': 'Bot',
        'from_display_name': '봇',
        'to_id': 'me1',
        'text': '새 답장이 도착해서 자동으로 읽습니다.',
        'sent_at': now - 1000,
        'delivered': false,
        'room_id': 'direct:b1',
      });
      await controller.refresh();
      await tester.pump();

      expect(nativeCalls.last.method, 'speak');
      expect(
        (nativeCalls.last.arguments as Map)['text'],
        '새 답장이 도착해서 자동으로 읽습니다.',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'VoiceSettingsSheet supports ElevenLabs Scribe STT and LiveKit ElevenLabs preset chip',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      Map<String, dynamic>? savedBody;

      final mockClient = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/api/voice/config') && req.method == 'GET') {
          return http.Response(
            jsonEncode({
              'provider': savedBody?['provider'] ?? 'deepgram',
              'direct_stt_enabled': true,
              'direct_provider': savedBody?['provider'] ?? 'deepgram',
              'direct_api_key_set': true,
              'direct_api_key_hint': 'dg_1…234',
              'direct_model': savedBody?['direct_model'] ?? 'nova-3',
              'tts_provider': 'elevenlabs',
              'tts_enabled': true,
              'tts_api_key_set': true,
              'tts_api_key_hint': 'sk_e…999',
              'tts_model': 'eleven_multilingual_v2',
              'tts_voice': '21m00Tcm4TlvDq8ikWAM',
              'livekit_enabled': true,
              'url': 'wss://livekit.example.com',
              'model': savedBody?['model'] ?? 'deepgram/nova-3',
              'language': 'ko',
              'api_key_set': true,
              'api_secret_set': true,
              'worker_online': true,
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/voice/config') && req.method == 'PUT') {
          savedBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({'ok': true, 'provider': savedBody?['provider'] ?? 'elevenlabs'}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/snapshot')) {
          return http.Response(
            jsonEncode({'peers': [], 'rooms': [], 'recent_messages': [], 'tasks': []}),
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
        token: 'tok',
        name: 'ElevenLabs STT Hub',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showVoiceSettingsSheet(ctx, controller),
                child: const Text('Open Voice Settings'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open Voice Settings'));
      await tester.pumpAndSettle();

      // Switch STT provider to ElevenLabs Scribe v2
      await tester.tap(find.byKey(const ValueKey('voice-provider-select')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('ElevenLabs Scribe v2').last);
      await tester.pumpAndSettle();

      final directModelField = tester.widget<TextField>(
        find.byKey(const ValueKey('voice-direct-model')),
      );
      expect(directModelField.controller?.text, 'scribe_v2');

      // Tap ElevenLabs LiveKit preset chip
      final elChip = find.byKey(const ValueKey('voice-lk-preset-elevenlabs'));
      await tester.ensureVisible(elChip);
      await tester.tap(elChip);
      await tester.pumpAndSettle();

      final lkModelField = tester.widget<TextField>(
        find.byKey(const ValueKey('voice-lk-model')),
      );
      expect(lkModelField.controller?.text, 'elevenlabs/scribe_v2_realtime');

      // Verify VoiceSttConfig shortLabel shows Scribe for elevenlabs and livekit/elevenlabs
      expect(
        const VoiceSttConfig(provider: 'elevenlabs', directSttEnabled: true).shortLabel,
        'Scribe',
      );
      expect(
        const VoiceSttConfig(
          provider: 'livekit',
          livekitEnabled: true,
          model: 'elevenlabs/scribe_v2_realtime',
        ).shortLabel,
        'Scribe',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    },
  );
}
