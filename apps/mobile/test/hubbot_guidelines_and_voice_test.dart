import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/hubbot_ops_sheet.dart';
import 'package:peers_bridge_mobile/screens/hubbot_settings_sheet.dart';
import 'package:peers_bridge_mobile/screens/voice_call_screen.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

const _privateTerms = <String>[
  'a1',
  'instabox',
  'kwak',
  '오대표',
  '윈대표',
];

Map<String, dynamic> _guidelinePayload(HubBotDefaultGuideline guideline) =>
    <String, dynamic>{
      'id': guideline.id,
      'category': guideline.category,
      'title': guideline.title,
      'rule': guideline.rule,
      'tags': guideline.tags,
    };

List<Map<String, dynamic>> get _defaultGuidelinesJson => [
  for (final guideline in kDemoHubBotDefaultGuidelines)
    _guidelinePayload(guideline),
];

Map<String, dynamic> _hubbotPayload(String mode) => <String, dynamic>{
  'id': 'hubbot',
  'name': 'hubbot',
  'display_name': '허브봇',
  'kind': 'hubbot',
  'is_builtin': true,
  'status': 'online',
  'online': true,
  'room_id': 'direct:hubbot',
  'activity': 'idle',
  'activity_detail': '',
  'summary': '내 봇·업무·설정을 안내하는 기본 내장 AI',
  'mode': mode,
  'provider': 'chatgpt-sub',
  'auth_type': 'subscription',
  'model': 'gpt-5.2',
  'configured': true,
};

Map<String, dynamic> _configPayload({
  bool includeDefaults = true,
  bool nested = false,
}) {
  final core = <String, dynamic>{
    'configured': true,
    'mode': 'autonomous',
    'provider': 'chatgpt-sub',
    'auth_type': 'subscription',
    'model': 'gpt-5.2',
    'base_url': '',
    'api_key_set': false,
    'confirm_before_action': true,
    'auto_welcome': true,
    'proactive_watchdog': true,
    'stall_threshold_minutes': 25,
    'system_prompt': '간결하게 안내합니다.',
    'providers': const <Map<String, dynamic>>[],
    'cli_status': const <Map<String, dynamic>>[],
    if (includeDefaults) ...<String, dynamic>{
      'default_guidelines': _defaultGuidelinesJson,
      'default_system_prompt': '공용 기본 운영 지침을 항상 따릅니다.',
    },
  };
  if (!nested) return core;
  return <String, dynamic>{
    'config': core,
    if (includeDefaults) ...<String, dynamic>{
      'default_guidelines': _defaultGuidelinesJson,
      'default_system_prompt': '공용 기본 운영 지침을 항상 따릅니다.',
    },
  };
}

class _FakeHub {
  _FakeHub({this.mode = 'autonomous'});

  final String mode;
  final Completer<void>? messageGate = null;
  bool failMessages = false;

  http.Response _json(Object data, [int status = 200]) => http.Response(
    jsonEncode(data),
    status,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/snapshot')) {
        return _json(<String, dynamic>{
          'peers': const <Map<String, dynamic>>[
            {
              'id': 'me1',
              'alias': 'CEO',
              'role': 'human',
              'status': 'online',
            },
          ],
          'recent_messages': const <Map<String, dynamic>>[],
          'rooms': const <Map<String, dynamic>>[],
          'tasks': const <Map<String, dynamic>>[],
          'task_counts': const <String, dynamic>{},
          'hubbot': _hubbotPayload(mode),
        });
      }
      if (path.endsWith('/hubbot/config')) {
        return _json(_configPayload());
      }
      if (path.endsWith('/api/voice/call/token')) {
        return _json(<String, dynamic>{
          'mode': 'turn',
          'livekit_enabled': false,
          'worker_online': false,
          'tts_enabled': false,
          'peer_id': 'hubbot',
          'peer_label': '허브봇',
          'chat_room_id': 'direct:hubbot',
        });
      }
      if (path.endsWith('/api/voice/config')) {
        return _json(<String, dynamic>{'livekit_enabled': false});
      }
      if (path.endsWith('/api/telephony/config')) {
        return _json(<String, dynamic>{'enabled': false});
      }
      if (path.endsWith('/api/messages') && req.method == 'POST') {
        if (failMessages) {
          return _json(<String, dynamic>{'error': 'boom'}, 500);
        }
        final gate = messageGate;
        if (gate != null) await gate.future;
        return _json(<String, dynamic>{'ok': true});
      }
      if (path.endsWith('/api/messages')) {
        return _json(<String, dynamic>{
          'messages': const <Map<String, dynamic>>[],
          'has_more': false,
        });
      }
      return _json(const <String, dynamic>{});
    });
    return HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: mock,
    );
  }
}

Future<HubController> _createController(HubApiClient Function(HubProfile) factory) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final controller = HubController(
    enableNotifications: false,
    reconnectDelays: const <Duration>[Duration(milliseconds: 20)],
    maxReconnectAttempts: 1,
    clientFactory: factory,
  );
  await controller.init();
  await controller.addAndActivateHub(
    name: 'HubBot Guidelines Hub',
    url: 'https://hub.example.test',
    token: 'tok',
  );
  return controller;
}

Widget _scaledApp(Widget child) => MaterialApp(
  theme: buildLightTheme(),
  home: MediaQuery(
    data: const MediaQueryData(
      size: Size(360, 640),
      textScaler: TextScaler.linear(1.3),
    ),
    child: Scaffold(body: child),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('HubBotConfig default guidelines parsing', () {
    test('parses default_guidelines & default_system_prompt from top-level', () {
      final config = HubBotConfig.fromJson(_configPayload());
      expect(config.defaultGuidelines, hasLength(6));
      expect(config.defaultGuidelines.first.title, isNotEmpty);
      expect(config.defaultSystemPrompt, contains('공용 기본 운영 지침'));
      final joined = config.defaultGuidelines
          .map((g) => '${g.id} ${g.category} ${g.title} ${g.rule} ${g.tags.join(' ')}')
          .join(' ');
      for (final term in _privateTerms) {
        expect(joined.toLowerCase(), isNot(contains(term.toLowerCase())));
      }
    });

    test('parses the same fields from the nested config envelope', () {
      final config = HubBotConfig.fromJson(_configPayload(nested: true));
      expect(config.defaultGuidelines, hasLength(6));
      expect(config.defaultSystemPrompt, contains('공용 기본 운영 지침'));
    });

    test('defaults cleanly to empty on older hubs without the fields', () {
      final config = HubBotConfig.fromJson(
        _configPayload(includeDefaults: false, nested: true),
      );
      expect(config.defaultGuidelines, isEmpty);
      expect(config.defaultSystemPrompt, isEmpty);
    });
  });

  group('DemoHubApiClient default guidelines & AI-mode voice parity', () {
    test('seeds six public guidelines idempotently and emits a snapshot', () async {
      final client = DemoHubApiClient(replyDelay: Duration.zero);
      addTearDown(client.close);

      final config = await client.fetchHubBotConfig();
      expect(config.defaultGuidelines, hasLength(6));
      expect(config.defaultSystemPrompt, isNotEmpty);

      final first = await client.seedHubBotDefaultGuidelines();
      expect(first, isNotNull);
      expect(first!.createdCount, 6);
      expect(first.memories.where((m) => m.title.isNotEmpty), hasLength(greaterThanOrEqualTo(6)));

      final second = await client.seedHubBotDefaultGuidelines();
      expect(second, isNotNull);
      expect(second!.createdCount, 0);
      expect(second.skipped, 6);

      final joined = first.memories
          .map((m) => '${m.title} ${m.content}')
          .join(' ')
          .toLowerCase();
      for (final term in _privateTerms) {
        expect(joined, isNot(contains(term.toLowerCase())));
      }
    });

    test('requestVoiceCallToken returns turn token for autonomous hubbot '
        'and rejects builtin_stage1', () async {
      final client = DemoHubApiClient(replyDelay: Duration.zero);
      addTearDown(client.close);

      final token = await client.requestVoiceCallToken('hubbot');
      expect(token.mode, 'turn');
      expect(token.peerId, 'hubbot');
      expect(token.chatRoomId, 'direct:hubbot');

      await client.saveHubBotConfig(<String, dynamic>{'mode': 'builtin_stage1'});
      await expectLater(
        client.requestVoiceCallToken('hubbot'),
        throwsA(
          isA<HubApiException>().having((e) => e.statusCode, 'status', 409),
        ),
      );
    });
  });

  group('HubBotSettingsSheet default guidelines card', () {
    testWidgets('renders the six public guidelines with zero overflow at '
        '360x640 @ 1.3x', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fake = _FakeHub();
      final controller = await _createController(fake.buildClient);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _scaledApp(HubBotSettingsSheet(controller: controller)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      await tester.tap(find.text('운영 옵션').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      final card = find.byKey(
        const ValueKey('hubbot-default-guidelines-card'),
      );
      expect(card, findsOneWidget);
      expect(
        find.textContaining('기본 탑재 운영 지침'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(card);
      await tester.tap(card);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      for (final guideline in kDemoHubBotDefaultGuidelines) {
        expect(find.text(guideline.title), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('HubBotOpsSheet default guidelines import', () {
    testWidgets('imports six rules and is idempotent on the second tap', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final demo = DemoHubApiClient(replyDelay: Duration.zero);
      addTearDown(demo.close);
      final controller = await _createController((_) => demo);
      addTearDown(controller.dispose);

      await tester.pumpWidget(_scaledApp(HubBotOpsSheet(controller: controller)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      await tester.tap(find.text('공유 규칙').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      final seedBtn = find.byKey(
        const ValueKey('hubbot-seed-guidelines-btn'),
      );
      expect(seedBtn, findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(seedBtn);
      await tester.tap(seedBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(
        find.textContaining('공용 기본 지침 6건을 공유 규칙으로 추가했습니다.'),
        findsOneWidget,
      );
      expect(controller.hubBotMemories.length, greaterThanOrEqualTo(7));
      expect(tester.takeException(), isNull);

      await tester.tap(seedBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(
        find.textContaining('이미 모든 공용 기본 지침이 등록되어 있습니다.'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('ChatRoomScreen HubBot AI-mode voice call', () {
    testWidgets('hides the button in builtin_stage1 and shows it in autonomous, '
        'then launches VoiceCallScreen', (tester) async {
      final stage1 = _FakeHub(mode: 'builtin_stage1');
      final stage1Controller = await _createController(stage1.buildClient);
      addTearDown(stage1Controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatRoomScreen(
            controller: stage1Controller,
            roomId: 'direct:hubbot',
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(
        find.byKey(const ValueKey('hubbot-voice-call-btn')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);

      final autonomous = _FakeHub(mode: 'autonomous');
      final autoController = await _createController(autonomous.buildClient);
      addTearDown(autoController.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatRoomScreen(
            controller: autoController,
            roomId: 'direct:hubbot',
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      final voiceBtn = find.byKey(
        const ValueKey('hubbot-voice-call-btn'),
      );
      expect(voiceBtn, findsOneWidget);

      await tester.tap(voiceBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(VoiceCallScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('HubController optimistic HubBot working state', () {
    testWidgets('flips hubbot.isWorking immediately after sendRoomMessage', (
      tester,
    ) async {
      final gate = Completer<void>();
      final fake = _GateHub(gate);
      final controller = await _createController(fake.buildClient);
      addTearDown(controller.dispose);

      expect(controller.hubbot?.isWorking, isFalse);

      final pending = controller.sendRoomMessage(
        roomId: 'direct:hubbot',
        text: '상태 확인해줘',
      );

      // Zero-latency optimistic state, before the HTTP request completes.
      expect(controller.hubbot?.isWorking, isTrue);
      expect(controller.hubbot?.activityDetail, contains('요청을 분석'));

      gate.complete();
      await pending;
      // Let the optimistic fallback timer expire so the widget test binding has
      // no pending timers after the tree is disposed.
      await tester.pump(const Duration(seconds: 9));
      expect(controller.hubbot?.isWorking, isFalse);
    });

    testWidgets('restores the prior activity when the send fails', (
      tester,
    ) async {
      final fake = _FailingSendHub();
      final controller = await _createController(fake.buildClient);
      addTearDown(controller.dispose);

      final priorActivity = controller.hubbot?.activity;
      final priorDetail = controller.hubbot?.activityDetail;
      final priorUpdatedAt = controller.hubbot?.activityUpdatedAt;

      await expectLater(
        controller.sendRoomMessage(roomId: 'direct:hubbot', text: '실패 확인'),
        throwsA(isA<HubApiException>()),
      );

      expect(controller.hubbot?.isWorking, isFalse);
      expect(controller.hubbot?.activity, priorActivity);
      expect(controller.hubbot?.activityDetail, priorDetail);
      expect(controller.hubbot?.activityUpdatedAt, priorUpdatedAt);
      await tester.pump();
    });
  });
}

class _GateHub extends _FakeHub {
  _GateHub(this.gate) : super();

  final Completer<void> gate;

  @override
  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/snapshot')) {
        return _json(<String, dynamic>{
          'peers': const <Map<String, dynamic>>[
            {
              'id': 'me1',
              'alias': 'CEO',
              'role': 'human',
              'status': 'online',
            },
          ],
          'recent_messages': const <Map<String, dynamic>>[],
          'rooms': const <Map<String, dynamic>>[],
          'tasks': const <Map<String, dynamic>>[],
          'task_counts': const <String, dynamic>{},
          'hubbot': _hubbotPayload('autonomous'),
        });
      }
      if (path.endsWith('/hubbot/config')) {
        return _json(_configPayload());
      }
      if (path.endsWith('/api/messages') && req.method == 'POST') {
        await gate.future;
        return _json(<String, dynamic>{'ok': true});
      }
      if (path.endsWith('/api/messages')) {
        return _json(<String, dynamic>{
          'messages': const <Map<String, dynamic>>[],
          'has_more': false,
        });
      }
      return _json(const <String, dynamic>{});
    });
    return HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: mock,
    );
  }
}

class _FailingSendHub extends _FakeHub {
  _FailingSendHub() : super();

  @override
  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/snapshot')) {
        return _json(<String, dynamic>{
          'peers': const <Map<String, dynamic>>[
            {
              'id': 'me1',
              'alias': 'CEO',
              'role': 'human',
              'status': 'online',
            },
          ],
          'recent_messages': const <Map<String, dynamic>>[],
          'rooms': const <Map<String, dynamic>>[],
          'tasks': const <Map<String, dynamic>>[],
          'task_counts': const <String, dynamic>{},
          'hubbot': _hubbotPayload('autonomous'),
        });
      }
      if (path.endsWith('/api/messages') && req.method == 'POST') {
        return _json(<String, dynamic>{'error': 'send_failed'}, 500);
      }
      return _json(const <String, dynamic>{});
    });
    return HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: mock,
    );
  }
}
