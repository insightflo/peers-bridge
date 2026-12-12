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
import 'package:peers_bridge_mobile/screens/hubbot_ops_sheet.dart';
import 'package:peers_bridge_mobile/screens/hubbot_settings_sheet.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

Map<String, dynamic> _hubBotPayload({bool includeOpsFields = true}) =>
    <String, dynamic>{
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
      'mode': 'autonomous',
      'provider': 'chatgpt-sub',
      'auth_type': 'subscription',
      'model': 'gpt-5.2',
      'configured': true,
      'confirm_before_action': true,
      'auto_welcome': true,
      'avatar_id': 'spark',
      'avatar_color': 'teal',
      if (includeOpsFields) ...<String, dynamic>{
        'proactive_watchdog': true,
        'stall_threshold_minutes': 25,
        'needs_you_count': 3,
        'active_memories_count': 2,
        'running_missions_count': 1,
      },
      'last_message': {
        'id': 7,
        'from_id': 'hubbot',
        'text': '안녕하세요! 허브봇입니다.',
        'created_at': '2026-12-08T01:00:00Z',
      },
    };

Map<String, dynamic> _configPayload() => <String, dynamic>{
  'configured': true,
  'mode': 'autonomous',
  'provider': 'chatgpt-sub',
  'auth_type': 'subscription',
  'model': 'gpt-5.2',
  'base_url': '',
  'api_key_set': false,
  'api_key_hint': '',
  'confirm_before_action': true,
  'auto_welcome': true,
  'proactive_watchdog': true,
  'stall_threshold_minutes': 25,
  'system_prompt': '간결하게 안내합니다.',
  'providers': [
    {'id': 'chatgpt-sub', 'label': 'ChatGPT 구독', 'auth_type': 'subscription'},
    {'id': 'openai', 'label': 'OpenAI', 'auth_type': 'api_key'},
  ],
  'cli_status': [
    {'id': 'claude', 'label': 'Claude Code CLI', 'installed': true},
  ],
};

/// Canonical broker briefing payload (`GET /hubbot/briefing`).
Map<String, dynamic> _briefingPayload() => <String, dynamic>{
  'ok': true,
  'briefing': <String, dynamic>{
    'generated_at': '2026-12-08T03:00:00Z',
    'summary': '결제 승인 2건과 멈춘 작업 1건이 있습니다.',
    'needs_you_count': 3,
    'pending_approvals': [
      {'id': 'a1', 'summary': '결제 승인: 호스팅 비용'},
      '배포 승인: 프로덕션',
    ],
    'stalled_tasks': ['알림 정리 작업이 25분째 멈춤'],
    'degraded_bots': ['codex 응답 저하'],
    'idle_bots': ['grok 대기 중'],
    'proactive_watchdog': true,
    'stall_threshold_minutes': 25,
  },
};

class _FakeHub {
  _FakeHub();
  final List<StreamController<List<int>>> _sse = [];
  final List<http.Request> requests = [];
  final List<Map<String, dynamic>> configPuts = [];
  final List<Map<String, dynamic>> memoryPosts = [];
  final List<Map<String, dynamic>> missionPosts = [];
  final List<String> calls = [];

  final List<Map<String, dynamic>> memories = <Map<String, dynamic>>[
    {
      'id': 1,
      'title': '승인 기준',
      'content': '10만원 이상 결제는 사람이 승인한다.',
      'active': true,
    },
  ];
  final List<Map<String, dynamic>> missions = <Map<String, dynamic>>[
    {
      'id': 1,
      'goal': '이번 주 봇 알림 정리',
      'status': 'planned',
      'summary': '쌓인 알림을 분류합니다.',
      'steps': [
        {'index': 0, 'title': '알림 수집', 'status': 'done'},
        {'index': 1, 'title': '중요도 분류', 'status': 'pending'},
        {'index': 2, 'title': '정리 결과 보고', 'status': 'pending'},
      ],
    },
  ];
  int _nextMemoryId = 2;
  int _nextMissionId = 2;
  int _nextMessageId = 100;

  http.StreamedResponse _json(Object data, [int status = 200]) {
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(data))),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient.streaming((req, bodyStream) async {
      final rawBody = await bodyStream.bytesToString();
      Map<String, dynamic> body = const {};
      if (rawBody.trim().isNotEmpty) {
        try {
          final decoded = jsonDecode(rawBody);
          if (decoded is Map<String, dynamic>) body = decoded;
        } catch (_) {}
      }
      requests.add(http.Request(req.method, req.url)..body = rawBody);
      calls.add('${req.method} ${req.url.path}');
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
          'hubbot': _hubBotPayload(),
        });
      }

      if (p == '/api/messages' && req.method == 'GET') {
        return _json({'messages': const [], 'has_more': false});
      }
      if (p == '/api/messages' && req.method == 'POST') {
        return _json({'ok': true, 'id': _nextMessageId++});
      }

      if (p == '/hubbot/welcome' && req.method == 'POST') {
        return _json({'ok': true, 'seeded': true});
      }

      if (p == '/hubbot/config') {
        if (req.method == 'GET') return _json(_configPayload());
        if (req.method == 'PUT') {
          configPuts.add(body);
          return _json({..._configPayload(), ...body});
        }
        if (req.method == 'DELETE') {
          return _json({'configured': false, 'mode': 'builtin_stage1'});
        }
      }

      if (p == '/hubbot/briefing' && req.method == 'GET') {
        return _json(_briefingPayload());
      }
      if (p == '/hubbot/watchdog/scan' && req.method == 'POST') {
        return _json({
          ..._briefingPayload(),
          'posted_to_chat': body['post_to_chat'] == true,
          'force': body['force'] == true,
        });
      }

      if (p == '/hubbot/memories' && req.method == 'GET') {
        return _json({'memories': memories});
      }
      if (p == '/hubbot/memories' && req.method == 'POST') {
        memoryPosts.add(body);
        final memory = {
          'id': _nextMemoryId++,
          'title': body['title'] ?? '',
          'content': body['content'] ?? '',
          'active': true,
        };
        memories.add(memory);
        return _json({'ok': true, 'memory': memory});
      }
      if (p.startsWith('/hubbot/memories/') && req.method == 'PATCH') {
        final id = int.tryParse(p.split('/').last) ?? 0;
        final index = memories.indexWhere((m) => m['id'] == id);
        if (index < 0) return _json({'error': 'not found'}, 404);
        memories[index] = {...memories[index], ...body};
        return _json({'ok': true, 'memory': memories[index]});
      }
      if (p.startsWith('/hubbot/memories/') && req.method == 'DELETE') {
        final id = int.tryParse(p.split('/').last) ?? 0;
        memories.removeWhere((m) => m['id'] == id);
        return _json({'ok': true});
      }

      if (p == '/hubbot/missions' && req.method == 'GET') {
        return _json({'missions': missions});
      }
      if (p == '/hubbot/missions' && req.method == 'POST') {
        missionPosts.add(body);
        final mission = {
          'id': _nextMissionId++,
          'goal': body['goal'] ?? '',
          'status': 'planned',
          'summary': '허브봇이 단계별 계획을 세웠습니다.',
          'steps': [
            {'index': 0, 'title': '현재 상태 확인', 'status': 'pending'},
            {'index': 1, 'title': '작업 실행', 'status': 'pending'},
          ],
        };
        missions.insert(0, mission);
        return _json({'ok': true, 'mission': mission});
      }
      if (p.startsWith('/hubbot/missions/') && req.method == 'POST') {
        final parts = p.split('/');
        final id = int.tryParse(parts[parts.length - 2]) ?? 0;
        final action = parts.last;
        final index = missions.indexWhere((m) => m['id'] == id);
        if (index < 0) return _json({'error': 'not found'}, 404);
        missions[index] = {
          ...missions[index],
          'status': action == 'launch' ? 'running' : 'cancelled',
        };
        return _json({'ok': true, 'mission': missions[index]});
      }

      if (p == '/api/version') {
        return _json({
          'server_version': kAppVersion,
          'app_version': kAppVersion,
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
    name: 'HubBot Ops Hub',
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

  group('HubBot ops models', () {
    test('HubBotBriefing parses the canonical briefing payload', () {
      final briefing = HubBotBriefing.fromJson(_briefingPayload());
      expect(briefing.summary, contains('결제 승인'));
      expect(briefing.needsYouCount, 3);
      expect(briefing.pendingApprovals, hasLength(2));
      expect(briefing.pendingApprovals.first, '결제 승인: 호스팅 비용');
      expect(briefing.stalledTasks.single, contains('멈춤'));
      expect(briefing.degradedBots.single, contains('codex'));
      expect(briefing.idleBots.single, contains('grok'));
      expect(briefing.proactiveWatchdog, isTrue);
      expect(briefing.stallThresholdMinutes, 25);
      expect(briefing.isEmpty, isFalse);
    });

    test('HubBotBriefing tolerates an older hub omitting every field', () {
      final briefing = HubBotBriefing.fromJson(const {});
      expect(briefing.needsYouCount, 0);
      expect(briefing.proactiveWatchdog, isTrue);
      expect(briefing.stallThresholdMinutes, 15);
      expect(briefing.isEmpty, isTrue);
    });

    test('HubBotMemory parses canonical list and tolerates garbage', () {
      final memories = HubBotMemory.parseAll([
        {
          'id': 4,
          'title': '승인 기준',
          'content': '10만원 이상은 사람이 승인',
          'active': true,
        },
        {'id': '5', 'rule': '항상 한국어로', 'active': 'weird'},
        'not-a-map',
      ]);
      expect(memories, hasLength(2));
      expect(memories.first.id, 4);
      expect(memories.first.active, isTrue);
      expect(memories.last.id, 5);
      expect(memories.last.content, '항상 한국어로');
      expect(memories.last.active, isTrue);
      expect(HubBotMemory.parseAll(null), isEmpty);
    });

    test('HubBotMission and HubBotMissionStep parse canonical missions', () {
      final missions = HubBotMission.parseAll([
        {
          'id': 9,
          'goal': '알림 정리',
          'status': 'running',
          'steps': [
            {'index': 0, 'title': '수집', 'status': 'done'},
            {'index': 1, 'title': '분류', 'status': 'running'},
            '보고',
          ],
        },
      ]);
      expect(missions, hasLength(1));
      final mission = missions.single;
      expect(mission.id, 9);
      expect(mission.label, '알림 정리');
      expect(mission.isRunning, isTrue);
      expect(mission.steps, hasLength(3));
      expect(mission.steps.first.isDone, isTrue);
      expect(mission.steps[1].isActive, isTrue);
      expect(mission.completedSteps, 1);
      expect(mission.progress, closeTo(1 / 3, 0.001));
      expect(mission.canLaunch, isFalse);
      expect(mission.canCancel, isTrue);
      expect(HubBotMission.parseAll('nope'), isEmpty);
    });

    test('snapshot.hubbot additive ops fields parse cleanly', () {
      final snapshot = HubSnapshot.fromJson({
        'peers': const [],
        'recent_messages': const [],
        'rooms': const [],
        'tasks': const [],
        'task_counts': const {},
        'hubbot': _hubBotPayload(),
      });
      final hubbot = snapshot.hubbot!;
      expect(hubbot.needsYouCount, 3);
      expect(hubbot.activeMemoriesCount, 2);
      expect(hubbot.runningMissionsCount, 1);
      expect(hubbot.proactiveWatchdog, isTrue);
      expect(hubbot.stallThresholdMinutes, 25);
      expect(hubbot.needsYou, isTrue);
    });

    test('older hub omitting the additive ops fields uses safe defaults', () {
      final snapshot = HubSnapshot.fromJson({
        'peers': const [],
        'recent_messages': const [],
        'rooms': const [],
        'tasks': const [],
        'task_counts': const {},
        'hubbot': _hubBotPayload(includeOpsFields: false),
      });
      final hubbot = snapshot.hubbot!;
      expect(hubbot.needsYouCount, 0);
      expect(hubbot.activeMemoriesCount, 0);
      expect(hubbot.runningMissionsCount, 0);
      expect(hubbot.proactiveWatchdog, isTrue);
      expect(hubbot.stallThresholdMinutes, 15);
      expect(hubbot.needsYou, isFalse);
    });

    test('HubBotConfig exposes the additive watchdog fields defensively', () {
      final cfg = HubBotConfig.fromJson(_configPayload());
      expect(cfg.proactiveWatchdog, isTrue);
      expect(cfg.stallThresholdMinutes, 25);

      final older = HubBotConfig.fromJson({'mode': 'builtin_stage1'});
      expect(older.proactiveWatchdog, isTrue);
      expect(older.stallThresholdMinutes, 15);
    });
  });

  group('HubApiClient HubBot ops endpoints', () {
    test('non-/api -> /api 404 fallback works for briefing, memories, '
        'missions', () async {
      final calls = <String>[];
      final mock = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        if (!req.url.path.startsWith('/api/')) {
          return http.Response(
            '{}',
            404,
            headers: {'content-type': 'application/json'},
          );
        }
        final p = req.url.path;
        if (p == '/api/hubbot/briefing') {
          return http.Response(
            jsonEncode(_briefingPayload()),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (p == '/api/hubbot/memories') {
          return http.Response(
            jsonEncode({
              'memories': [
                {'id': 1, 'title': '승인', 'content': '10만원', 'active': true},
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (p == '/api/hubbot/missions') {
          return http.Response(
            jsonEncode({
              'missions': [
                {'id': 1, 'goal': '정리', 'status': 'planned'},
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 200);
      });
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok',
        httpClient: mock,
      );

      final briefing = await client.fetchHubBotBriefing();
      expect(briefing.needsYouCount, 3);
      final memories = await client.fetchHubBotMemories();
      expect(memories.single.title, '승인');
      final missions = await client.fetchHubBotMissions();
      expect(missions.single.goal, '정리');
      expect(calls, [
        'GET /hubbot/briefing',
        'GET /api/hubbot/briefing',
        'GET /hubbot/memories',
        'GET /api/hubbot/memories',
        'GET /hubbot/missions',
        'GET /api/hubbot/missions',
      ]);
    });

    test('401/403 NEVER fall back to /api for the ops endpoints', () async {
      for (final status in [401, 403]) {
        for (final path in ['briefing', 'memories', 'missions']) {
          final calls = <String>[];
          final mock = MockClient((req) async {
            calls.add('${req.method} ${req.url.path}');
            return http.Response(
              jsonEncode({'message': 'auth required'}),
              status,
              headers: {'content-type': 'application/json'},
            );
          });
          final client = HubApiClient(
            baseUrl: 'https://hub.example.test',
            token: 'tok',
            httpClient: mock,
          );

          Future<Object?> call() async {
            return switch (path) {
              'briefing' => client.fetchHubBotBriefing(),
              'memories' => client.fetchHubBotMemories(),
              _ => client.fetchHubBotMissions(),
            };
          }

          await expectLater(
            call(),
            throwsA(
              isA<HubApiException>()
                  .having((e) => e.statusCode, 'statusCode', status)
                  .having((e) => e.isAuthGate, 'isAuthGate', isTrue),
            ),
          );
          expect(
            calls,
            ['GET /hubbot/$path'],
            reason: 'HTTP $status on $path must never retry /api',
          );
        }
      }
    });
  });

  group('ChatsTab 확인 N pill', () {
    testWidgets('shows the warning pill when needsYouCount > 0', (tester) async {
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: ChatsTab(controller: controller),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        find.byKey(const ValueKey('chats-hubbot-needs-you-pill')),
        findsOneWidget,
      );
      expect(find.text('확인 3'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

  });

  group('ChatRoomScreen direct:hubbot ops', () {
    testWidgets('shows the Needs You banner and ops AppBar button', (
      tester,
    ) async {
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: ChatRoomScreen(controller: controller, roomId: 'direct:hubbot'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(
        find.byKey(const ValueKey('chat-hubbot-needs-you-banner')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('chat-hubbot-scan-btn')), findsOneWidget);
      // Header diet: the ops board now lives inside the single ⋮ overflow menu
      // instead of a dedicated 2nd AppBar button.
      await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('chat-hubbot-ops-btn')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('HubBotOpsSheet', () {
    testWidgets('switches all three tabs, adds a rule and launches a mission '
        'with 0 overflow at 360x640 @ 1.3x', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(_scaledApp(HubBotOpsSheet(controller: controller)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      // 확인 필요 tab.
      expect(find.byKey(const ValueKey('hubbot-ops-sheet')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('hubbot-ops-pane-needs-you')),
        findsOneWidget,
      );
      expect(find.textContaining('확인 필요'), findsWidgets);
      expect(
        find.byKey(const ValueKey('hubbot-ops-scan-btn')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const ValueKey('hubbot-ops-scan-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(
        fake.calls.where((c) => c == 'POST /hubbot/watchdog/scan'),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);

      // 공유 규칙 tab.
      await tester.tap(find.text('공유 규칙').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(
        find.byKey(const ValueKey('hubbot-ops-pane-memories')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hubbot-ops-memory-title')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      await tester.enterText(
        find.byKey(const ValueKey('hubbot-ops-memory-title')),
        '배포 규칙',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hubbot-ops-memory-content')),
        '금요일 배포는 사람이 승인한다.',
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey('hubbot-ops-memory-add-btn')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(fake.memoryPosts, hasLength(1));
      expect(fake.memoryPosts.single['title'], '배포 규칙');
      expect(fake.memoryPosts.single['content'], '금요일 배포는 사람이 승인한다.');
      expect(find.text('배포 규칙'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 미션 tab.
      await tester.tap(find.text('미션').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(
        find.byKey(const ValueKey('hubbot-ops-pane-missions')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hubbot-ops-mission-goal')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      await tester.enterText(
        find.byKey(const ValueKey('hubbot-ops-mission-goal')),
        '오래된 알림 정리',
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey('hubbot-ops-mission-create-btn')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(fake.missionPosts, hasLength(1));
      expect(fake.missionPosts.single['goal'], '오래된 알림 정리');
      expect(find.text('오래된 알림 정리'), findsOneWidget);
      expect(tester.takeException(), isNull);

      final launchBtn = find.byKey(
        const ValueKey('hubbot-ops-mission-launch-2'),
      );
      await tester.ensureVisible(launchBtn);
      await tester.pump();
      await tester.tap(launchBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        fake.calls.where((c) => c == 'POST /hubbot/missions/2/launch'),
        hasLength(1),
      );
      expect(controller.hubBotMissions.first.isRunning, isTrue);
      expect(tester.takeException(), isNull);
    });
  });

  group('HubBotSettingsSheet ops options', () {
    testWidgets('includes and saves proactive_watchdog + '
        'stall_threshold_minutes', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        _scaledApp(HubBotSettingsSheet(controller: controller)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      await tester.tap(find.text('운영 옵션').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      final watchdogSwitch = find.byKey(
        const ValueKey('hubbot-proactive-watchdog-switch'),
      );
      final thresholdField = find.byKey(
        const ValueKey('hubbot-stall-threshold-field'),
      );
      expect(watchdogSwitch, findsOneWidget);
      expect(thresholdField, findsOneWidget);
      expect(find.text('능동 멈춤·장애 감지'), findsWidgets);
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(watchdogSwitch);
      await tester.pump();
      await tester.tap(watchdogSwitch);
      await tester.pump();

      await tester.ensureVisible(thresholdField);
      await tester.pump();
      await tester.enterText(thresholdField, '30');
      await tester.pump();

      final saveBtn = find.byKey(const ValueKey('hubbot-save-btn'));
      await tester.ensureVisible(saveBtn);
      await tester.pump();
      await tester.tap(saveBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(fake.configPuts, hasLength(1));
      final put = fake.configPuts.single;
      expect(put['proactive_watchdog'], isFalse);
      expect(put['stall_threshold_minutes'], 30);
      expect(tester.takeException(), isNull);
    });
  });
}
