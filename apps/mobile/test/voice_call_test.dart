import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/screens/voice_call_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/voice_service.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Voice models JSON parsing', () {
    test('PeerInfo parses voice fields and preserves them in withResolvedHostAgent', () {
      final peer = PeerInfo.fromJson({
        'id': 'bot-alpha',
        'alias': 'Alpha',
        'role': 'openbot',
        'status': 'online',
        'host_id': 'host-1',
        'agent_id': 'agent-a',
        'voice_id': '21m00Tcm4TlvDq8ikWAM',
        'voice_label': 'Rachel · 차분한 여성',
        'voice_provider': 'elevenlabs',
        'effective_voice_id': '21m00Tcm4TlvDq8ikWAM',
        'effective_voice_label': 'Rachel · 차분한 여성',
        'effective_voice_provider': 'elevenlabs',
      });

      expect(peer.voiceId, '21m00Tcm4TlvDq8ikWAM');
      expect(peer.voiceLabel, 'Rachel · 차분한 여성');
      expect(peer.voiceProvider, 'elevenlabs');
      expect(peer.effectiveVoiceId, '21m00Tcm4TlvDq8ikWAM');
      expect(peer.effectiveVoiceLabel, 'Rachel · 차분한 여성');
      expect(peer.effectiveVoiceProvider, 'elevenlabs');

      final resolved = peer.withResolvedHostAgent(
        const HostAgentMeta(
          id: 'agent-a',
          name: 'Alpha Resolved',
          activity: 'working',
          activityDetail: 'Running build',
        ),
      );
      expect(resolved.voiceId, '21m00Tcm4TlvDq8ikWAM');
      expect(resolved.voiceLabel, 'Rachel · 차분한 여성');
      expect(resolved.voiceProvider, 'elevenlabs');
      expect(resolved.effectiveVoiceId, '21m00Tcm4TlvDq8ikWAM');
      expect(resolved.effectiveVoiceLabel, 'Rachel · 차분한 여성');
      expect(resolved.effectiveVoiceProvider, 'elevenlabs');
    });

    test('VoiceCatalog and VoiceOption parse presets and custom voices', () {
      final catalog = VoiceCatalog.fromJson({
        'ok': true,
        'provider': 'elevenlabs',
        'tts_enabled': true,
        'presets': [
          {
            'id': '21m00Tcm4TlvDq8ikWAM',
            'name': 'Rachel',
            'label_ko': 'Rachel · 차분한 여성',
            'label_en': 'Rachel · Calm Female',
            'gender': 'female',
            'category': 'preset',
          },
          {
            'id': 'pNInz6obpgDQGcFmaJgB',
            'name': 'Adam',
            'label_ko': 'Adam · 깊은 남성',
            'label_en': 'Adam · Deep Male',
            'gender': 'male',
            'category': 'preset',
          },
        ],
        'custom_voices': [
          {
            'id': 'custom_voice_99',
            'name': 'MyClone',
            'label_ko': 'MyClone · custom',
            'label_en': 'MyClone · custom',
            'category': 'cloned',
            'preview_url': 'https://cdn.example.com/preview.mp3',
          },
        ],
      });

      expect(catalog.provider, 'elevenlabs');
      expect(catalog.ttsEnabled, isTrue);
      expect(catalog.presets.length, 2);
      expect(catalog.customVoices.length, 1);
      expect(catalog.allVoices.length, 3);
      expect(catalog.presets.first.displayLabel(), 'Rachel · 차분한 여성');
      expect(
        catalog.presets.first.displayLabel(isEnglish: true),
        'Rachel · Calm Female',
      );
      expect(
        catalog.customVoices.first.previewUrl,
        'https://cdn.example.com/preview.mp3',
      );
    });

    test('VoiceCallToken parses LiveKit and Turn fallback responses', () {
      final lkToken = VoiceCallToken.fromJson({
        'ok': true,
        'mode': 'livekit',
        'livekit_enabled': true,
        'worker_online': true,
        'tts_enabled': true,
        'url': 'wss://demo.livekit.cloud',
        'token': 'jwt.call.token',
        'room': 'call-b1-xyz',
        'identity': 'caller-a1b2',
        'peer_id': 'b1',
        'peer_label': '운영봇',
        'human_id': 'me1',
        'chat_room_id': 'direct:b1',
        'voice_id': '21m00Tcm4TlvDq8ikWAM',
        'voice_label': 'Rachel · 차분한 여성',
        'voice_provider': 'elevenlabs',
        'expires_at': '2026-12-06T13:00:00Z',
      });

      expect(lkToken.mode, 'livekit');
      expect(lkToken.isLiveKit, isTrue);
      expect(lkToken.workerOnline, isTrue);
      expect(lkToken.url, 'wss://demo.livekit.cloud');
      expect(lkToken.room, 'call-b1-xyz');
      expect(lkToken.voiceLabel, 'Rachel · 차분한 여성');

      final turnToken = VoiceCallToken.fromJson({
        'ok': true,
        'mode': 'turn',
        'livekit_enabled': false,
        'worker_online': false,
        'tts_enabled': true,
        'peer_id': 'b1',
        'peer_label': '운영봇',
        'human_id': 'me1',
        'chat_room_id': 'direct:b1',
        'voice_id': 'pNInz6obpgDQGcFmaJgB',
        'voice_label': 'Adam · 깊은 남성',
        'voice_provider': 'elevenlabs',
      });

      expect(turnToken.mode, 'turn');
      expect(turnToken.isLiveKit, isFalse);
      expect(turnToken.ttsEnabled, isTrue);
      expect(turnToken.voiceLabel, 'Adam · 깊은 남성');
    });
  });

  group('HubApiClient voice endpoints & per-bot voice payloads', () {
    test('sends peer_id/voice to TTS and updates/clears peer voice via PATCH', () async {
      Map<String, dynamic>? capturedTtsBody;
      Map<String, dynamic>? capturedPatchBody;
      Map<String, dynamic>? capturedCallBody;

      final mockClient = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/api/voice/voices') && req.method == 'GET') {
          return http.Response(
            jsonEncode({
              'ok': true,
              'provider': 'elevenlabs',
              'tts_enabled': true,
              'presets': [
                {
                  'id': 'v1',
                  'name': 'Rachel',
                  'label_ko': 'Rachel · 차분한 여성',
                  'label_en': 'Rachel · Calm',
                  'category': 'preset',
                },
              ],
              'custom_voices': [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/voice/tts') && req.method == 'POST') {
          capturedTtsBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response.bytes(
            [0x49, 0x44, 0x33, 0x03],
            200,
            headers: {'content-type': 'audio/mpeg'},
          );
        }
        if (path.endsWith('/api/voice/call/token') && req.method == 'POST') {
          capturedCallBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'ok': true,
              'mode': 'turn',
              'livekit_enabled': false,
              'worker_online': false,
              'tts_enabled': true,
              'peer_id': 'b1',
              'peer_label': '운영봇',
              'voice_id': 'v1',
              'voice_label': 'Rachel · 차분한 여성',
              'voice_provider': 'elevenlabs',
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/peers/b1') && req.method == 'PATCH') {
          capturedPatchBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'id': 'b1',
              'alias': '운영봇',
              'status': 'online',
              'voice_id': capturedPatchBody!['voice_id'],
              'voice_label': capturedPatchBody!['voice_label'],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 200);
      });

      final api = HubApiClient(
        baseUrl: 'https://hub.example.com',
        token: 'tok',
        httpClient: mockClient,
      );

      final cat = await api.fetchVoiceCatalog();
      expect(cat.presets.length, 1);

      final audio = await api.synthesizeSpeechBytes(
        '안녕하세요',
        peerId: 'b1',
        voice: 'v1',
      );
      expect(audio.length, 4);
      expect(capturedTtsBody?['peer_id'], 'b1');
      expect(capturedTtsBody?['voice'], 'v1');

      final callTok = await api.requestVoiceCallToken(
        'b1',
        roomId: 'direct:b1',
        language: 'ko',
      );
      expect(callTok.mode, 'turn');
      expect(capturedCallBody?['peer_id'], 'b1');
      expect(capturedCallBody?['room_id'], 'direct:b1');

      // Setting explicit voice
      await api.updatePeer(
        'b1',
        voiceId: 'v1',
        voiceLabel: 'Rachel · 차분한 여성',
        voiceProvider: 'elevenlabs',
        updateVoice: true,
      );
      expect(capturedPatchBody?['voice_id'], 'v1');
      expect(capturedPatchBody?['voice_label'], 'Rachel · 차분한 여성');
      expect(capturedPatchBody?['voice_provider'], 'elevenlabs');

      // Clearing back to auto-assign sends empty string
      await api.updatePeer(
        'b1',
        voiceId: '',
        voiceLabel: '',
        voiceProvider: '',
        updateVoice: true,
      );
      expect(capturedPatchBody?['voice_id'], '');
      expect(capturedPatchBody?['voice_label'], '');
    });
  });

  group('ChatRoomScreen & PeersTab voice UI integration', () {
    Future<HubController> createTestController({
      required MockClient mockClient,
    }) async {
      SharedPreferences.setMockInitialValues({});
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
        name: 'Test Hub',
      );
      return controller;
    }

    MockClient buildBaseMock({
      void Function(Map<String, dynamic>)? onTtsBody,
      void Function(Map<String, dynamic>)? onPatchPeer,
    }) {
      return MockClient((req) async {
        final path = req.url.path;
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
                  'effective_voice_id': '21m00Tcm4TlvDq8ikWAM',
                  'effective_voice_label': 'Rachel · 차분한 여성',
                  'effective_voice_provider': 'elevenlabs',
                },
                {
                  'id': 'b2',
                  'alias': '코덱스',
                  'role': 'codex',
                  'status': 'online',
                },
              ],
              'rooms': [
                {
                  'id': 'room-1',
                  'name': '전략회의',
                  'members': ['b1', 'b2'],
                },
              ],
              'recent_messages': [
                {
                  'id': 10,
                  'from_id': 'b1',
                  'to_id': 'me1',
                  'text': '오늘 일정 확인했습니다.',
                  'sent_at': '2026-12-06T10:00:00Z',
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
        if (path.endsWith('/api/voice/config')) {
          return http.Response(
            jsonEncode({
              'tts_provider': 'elevenlabs',
              'tts_enabled': true,
              'livekit_enabled': false,
              'language': 'ko',
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/voice/voices')) {
          return http.Response(
            jsonEncode({
              'ok': true,
              'provider': 'elevenlabs',
              'tts_enabled': true,
              'presets': [
                {
                  'id': '21m00Tcm4TlvDq8ikWAM',
                  'name': 'Rachel',
                  'label_ko': 'Rachel · 차분한 여성',
                  'label_en': 'Rachel · Calm',
                  'category': 'preset',
                },
                {
                  'id': 'pNInz6obpgDQGcFmaJgB',
                  'name': 'Adam',
                  'label_ko': 'Adam · 깊은 남성',
                  'label_en': 'Adam · Deep Male',
                  'category': 'preset',
                },
              ],
              'custom_voices': [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/voice/tts') && req.method == 'POST') {
          onTtsBody?.call(jsonDecode(req.body) as Map<String, dynamic>);
          return http.Response.bytes(
            [0x49, 0x44, 0x33, 0x03],
            200,
            headers: {'content-type': 'audio/mpeg'},
          );
        }
        if (path.endsWith('/api/peers/b1') && req.method == 'PATCH') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          onPatchPeer?.call(body);
          return http.Response(
            jsonEncode({'id': 'b1', 'alias': '운영봇', 'status': 'online'}),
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
    }

    testWidgets('ChatRoomScreen shows voice call button ONLY on 1:1 bot rooms', (
      tester,
    ) async {
      final controller = await createTestController(
        mockClient: buildBaseMock(),
      );

      // 1:1 bot room -> button visible
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat-voice-call-btn')), findsOneWidget);

      // Group room -> button hidden
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatRoomScreen(controller: controller, roomId: 'room-1'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat-voice-call-btn')), findsNothing);

      // History room -> button hidden
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatRoomScreen(controller: controller, roomId: 'history'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat-voice-call-btn')), findsNothing);

      controller.dispose();
    });

    testWidgets('PeersTab edit sheet renders per-bot voice picker and saves voice selection', (
      tester,
    ) async {
      Map<String, dynamic>? savedPatch;
      final controller = await createTestController(
        mockClient: buildBaseMock(onPatchPeer: (b) => savedPatch = b),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: PeersTab(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('peer-edit-b1')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('edit-peer-voice-dropdown')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('edit-peer-voice-preview-btn')),
        findsOneWidget,
      );

      // Select Adam from dropdown
      await tester.tap(find.byKey(const ValueKey('edit-peer-voice-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Adam · 깊은 남성').last);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('edit-peer-save-btn')));
      await tester.pumpAndSettle();

      expect(savedPatch?['voice_id'], 'pNInz6obpgDQGcFmaJgB');
      expect(savedPatch?['voice_label'], 'Adam · 깊은 남성');

      controller.dispose();
    });
  });

  group('VoiceCallScreen', () {
    testWidgets(
      'renders cleanly in turn fallback mode with bot name, voice label, captions, and controls without overflow',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        const channel = MethodChannel(
          'si.insightflo.peers_bridge/voice_call_test',
        );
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

        final sentBodies = <Map<String, dynamic>>[];
        final mockClient = MockClient((req) async {
          final path = req.url.path;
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
                    'effective_voice_id': '21m00Tcm4TlvDq8ikWAM',
                    'effective_voice_label': 'Rachel · 차분한 여성',
                    'effective_voice_provider': 'elevenlabs',
                  },
                ],
                'rooms': [],
                'recent_messages': [],
                'tasks': [],
                'task_counts': {},
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (path.endsWith('/api/messages') && req.method == 'POST') {
            sentBodies.add(jsonDecode(req.body) as Map<String, dynamic>);
            return http.Response(jsonEncode({'ok': true, 'id': 101}), 201);
          }
          if (path.endsWith('/api/messages')) {
            return http.Response(
              jsonEncode({
                'messages': sentBodies.isEmpty
                    ? []
                    : [
                        {
                          'id': 101,
                          'from_id': 'me1',
                          'to_id': 'b1',
                          'text': '오늘 브리핑 해줘',
                          'sent_at': '2026-12-06T12:00:00Z',
                          'delivered': true,
                          'room_id': 'direct:b1',
                        },
                        {
                          'id': 102,
                          'from_id': 'b1',
                          'to_id': 'me1',
                          'text': '네, 오늘 주요 일정을 정리해 드릴게요.',
                          'sent_at': '2026-12-06T12:00:01Z',
                          'delivered': false,
                          'room_id': 'direct:b1',
                        },
                      ],
                'has_more': false,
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
          name: 'Call Hub',
        );

        final peer = controller.peerById('b1')!;

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: VoiceCallScreen(
              controller: controller,
              peer: peer,
              roomId: 'direct:b1',
              voiceService: voiceService,
              callTokenLoader: (peerId, {roomId, language}) async =>
                  const VoiceCallToken(
                    mode: 'turn',
                    livekitEnabled: false,
                    workerOnline: false,
                    ttsEnabled: false,
                    peerId: 'b1',
                    peerLabel: '운영봇',
                    voiceId: '21m00Tcm4TlvDq8ikWAM',
                    voiceLabel: 'Rachel · 차분한 여성',
                    voiceProvider: 'elevenlabs',
                  ),
            ),
          ),
        );

        // Advance frames (avoid pumpAndSettle because of repeating pulse animation)
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));

        expect(tester.takeException(), isNull);
        expect(find.text('운영봇'), findsOneWidget);
        expect(find.text('🎙️ Rachel · 차분한 여성'), findsOneWidget);
        expect(find.text('턴제 통화'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('voice-call-mute-btn')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('voice-call-speaker-btn')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('voice-call-bargein-btn')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('voice-call-hangup-btn')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('voice-call-turn-speak-btn')),
          findsOneWidget,
        );

        // Simulate turn-based speech -> message sent -> bot reply caption appears
        await tester.tap(find.byKey(const ValueKey('voice-call-turn-speak-btn')));
        await tester.pump(const Duration(milliseconds: 100));
        voiceService.emitForTest(
          const VoiceEvent(
            kind: VoiceEventKind.transcript,
            text: '오늘 브리핑 해줘',
            isFinal: true,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));

        expect(sentBodies.length, 1);
        expect(sentBodies.first['text'], '오늘 브리핑 해줘');
        expect(find.text('오늘 브리핑 해줘'), findsOneWidget);
        expect(find.text('네, 오늘 주요 일정을 정리해 드릴게요.'), findsOneWidget);
        expect(find.text('말하는 중…'), findsOneWidget);

        // Barge-in stops bot speech cleanly
        await tester.tap(find.byKey(const ValueKey('voice-call-bargein-btn')));
        await tester.pump(const Duration(milliseconds: 100));
        expect(nativeCalls.any((c) => c.method == 'stopSpeak'), isTrue);

        // Mute toggle updates button label cleanly
        await tester.tap(find.byKey(const ValueKey('voice-call-mute-btn')));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('음소거 해제'), findsOneWidget);

        // Unmount before disposing controller
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
      },
    );

    testWidgets(
      'LiveKit call supports Auto / Push-to-Talk (무전기) toggle, PTT control signaling, and persists preference',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final sentControls = <Map<String, dynamic>>[];
        final mockClient = MockClient((req) async {
          if (req.url.path.endsWith('/api/snapshot')) {
            return http.Response(
              jsonEncode({
                'peers': [
                  {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
                  {
                    'id': 'b1',
                    'alias': '그록봇',
                    'role': 'grok',
                    'status': 'online',
                    'effective_voice_id': '21m00Tcm4TlvDq8ikWAM',
                    'effective_voice_label': 'Rachel · 차분한 여성',
                    'effective_voice_provider': 'elevenlabs',
                  },
                ],
                'rooms': [],
                'recent_messages': [],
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
          name: 'Call Hub',
        );
        final peer = controller.peerById('b1')!;

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: VoiceCallScreen(
              controller: controller,
              peer: peer,
              roomId: 'direct:b1',
              simulateLiveKitForTest: true,
              onLiveKitControlForTest: sentControls.add,
              callTokenLoader: (peerId, {roomId, language}) async =>
                  const VoiceCallToken(
                    mode: 'livekit',
                    livekitEnabled: true,
                    workerOnline: true,
                    ttsEnabled: true,
                    url: 'wss://demo.livekit.cloud',
                    token: 'jwt.tok',
                    room: 'call-b1-1',
                    peerId: 'b1',
                    peerLabel: '그록봇',
                    voiceId: '21m00Tcm4TlvDq8ikWAM',
                    voiceLabel: 'Rachel · 차분한 여성',
                    voiceProvider: 'elevenlabs',
                  ),
            ),
          ),
        );

        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));

        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('voice-call-mode-toggle')), findsOneWidget);
        expect(find.byKey(const ValueKey('voice-call-ptt-btn')), findsNothing);

        // Switch to Push-to-Talk (무전기)
        await tester.tap(find.byKey(const ValueKey('voice-call-mode-ptt')));
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.byKey(const ValueKey('voice-call-ptt-btn')), findsOneWidget);
        expect(find.text('눌러서 말하기'), findsOneWidget);
        expect(
          sentControls.any((c) => c['type'] == 'set_mode' && c['mode'] == 'ptt'),
          isTrue,
        );
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('peers_bridge.call_turn_mode'), 'ptt');

        // Start speaking -> shows Done/Send & Cancel
        await tester.tap(find.byKey(const ValueKey('voice-call-ptt-btn')));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('말 끝 · 전송'), findsOneWidget);
        expect(find.byKey(const ValueKey('voice-call-ptt-cancel-btn')), findsOneWidget);
        expect(sentControls.any((c) => c['type'] == 'ptt_start'), isTrue);

        // Tap Cancel -> clears & emits ptt_cancel
        await tester.tap(find.byKey(const ValueKey('voice-call-ptt-cancel-btn')));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('눌러서 말하기'), findsOneWidget);
        expect(sentControls.any((c) => c['type'] == 'ptt_cancel'), isTrue);

        // Start speaking again and commit -> emits ptt_commit
        await tester.tap(find.byKey(const ValueKey('voice-call-ptt-btn')));
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(find.byKey(const ValueKey('voice-call-ptt-btn')));
        await tester.pump(const Duration(milliseconds: 400));
        expect(sentControls.any((c) => c['type'] == 'ptt_commit'), isTrue);

        // Switch back to Auto -> hides PTT bar & emits set_mode auto
        await tester.tap(find.byKey(const ValueKey('voice-call-mode-auto')));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byKey(const ValueKey('voice-call-ptt-btn')), findsNothing);
        expect(
          sentControls.any((c) => c['type'] == 'set_mode' && c['mode'] == 'auto'),
          isTrue,
        );
        expect(prefs.getString('peers_bridge.call_turn_mode'), 'auto');

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
      },
    );

    testWidgets(
      'handles bot_resumed, mode_info, and call_summary LiveKit events cleanly',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final mockClient = MockClient((req) async {
          if (req.url.path.endsWith('/api/snapshot')) {
            return http.Response(
              jsonEncode({
                'peers': [
                  {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
                  {'id': 'b1', 'alias': '리얼봇', 'role': 'openbot', 'status': 'online'},
                ],
                'rooms': [],
                'recent_messages': [],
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
          name: 'Call Hub',
        );
        final peer = controller.peerById('b1')!;

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: VoiceCallScreen(
              controller: controller,
              peer: peer,
              roomId: 'direct:b1',
              simulateLiveKitForTest: true,
              callTokenLoader: (peerId, {roomId, language}) async =>
                  const VoiceCallToken(
                    mode: 'livekit',
                    livekitEnabled: true,
                    workerOnline: true,
                    ttsEnabled: true,
                    url: 'wss://demo.livekit.cloud',
                    token: 'jwt.tok',
                    room: 'call-b1-1',
                    peerId: 'b1',
                    peerLabel: '리얼봇',
                  ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.takeException(), isNull);

        final screenState = tester.state(find.byType(VoiceCallScreen)) as dynamic;
        screenState.debugHandleLiveKitCallEvent({
          'type': 'mode_info',
          'call_mode': 'realtime',
        });
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('⚡ Realtime 모드 연결됨'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('voice-call-system-caption')),
          findsOneWidget,
        );

        screenState.debugHandleLiveKitCallEvent({'type': 'bot_resumed'});
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('▶ 이어서 안내 중'), findsOneWidget);
        expect(find.text('주변 소음 무시 · 이어서 말하고 있어요…'), findsOneWidget);
        expect(find.text('말하는 중…'), findsOneWidget);

        screenState.debugHandleLiveKitCallEvent({
          'type': 'call_summary',
          'summary': '통화 요약입니다.',
          'task_id': '42',
        });
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.textContaining('📝 통화 요약입니다.'), findsOneWidget);
        expect(find.textContaining('📌 업무 등록됨 #42'), findsOneWidget);

        screenState.debugHandleLiveKitCallEvent({
          'type': 'mode_info',
          'fallback_reason': 'realtime websocket unavailable',
        });
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.textContaining('Realtime 연결 실패'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
      },
    );
  });
}
