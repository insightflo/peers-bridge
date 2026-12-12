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
import 'package:peers_bridge_mobile/screens/hubbot_settings_sheet.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

Map<String, dynamic> _hubBotPayload({
  String mode = 'autonomous',
  String displayName = '허브봇',
}) => <String, dynamic>{
  'id': 'hubbot',
  'name': 'hubbot',
  'display_name': displayName,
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
  'confirm_before_action': true,
  'auto_welcome': true,
  'avatar_id': 'spark',
  'avatar_color': 'teal',
  'pending_action': null,
  'last_message': {
    'id': 7,
    'from_id': 'hubbot',
    'text': '안녕하세요! 허브봇입니다.',
    'created_at': '2026-12-08T01:00:00Z',
  },
};

Map<String, dynamic> _configPayload({
  String provider = 'chatgpt-sub',
  String mode = 'autonomous',
}) => <String, dynamic>{
  'configured': true,
  'mode': mode,
  'provider': provider,
  'auth_type': 'subscription',
  'model': 'gpt-5.2',
  'base_url': '',
  'api_key_set': false,
  'api_key_hint': '',
  'confirm_before_action': true,
  'auto_welcome': true,
  'system_prompt': '간결하게 안내합니다.',
  'providers': [
    {'id': 'chatgpt-sub', 'label': 'ChatGPT 구독', 'auth_type': 'subscription'},
    {'id': 'claude-sub', 'label': 'Claude 구독', 'auth_type': 'subscription'},
    {'id': 'grok-sub', 'label': 'Grok 구독', 'auth_type': 'subscription'},
    {'id': 'oauth-bearer', 'label': 'OAuth 토큰 직접 연결', 'auth_type': 'oauth'},
    {'id': 'openai', 'label': 'OpenAI', 'auth_type': 'api_key', 'default_model': 'gpt-5.2'},
    {'id': 'anthropic', 'label': 'Anthropic', 'auth_type': 'api_key'},
    {'id': 'gemini', 'label': 'Gemini', 'auth_type': 'api_key'},
    {'id': 'openrouter', 'label': 'OpenRouter', 'auth_type': 'api_key'},
    {'id': 'ollama', 'label': 'Ollama / Custom', 'auth_type': 'api_key'},
  ],
  'cli_status': [
    {'id': 'claude', 'label': 'Claude Code CLI', 'installed': true, 'authenticated': true},
    {'id': 'codex', 'label': 'Codex CLI', 'installed': true, 'authenticated': false},
  ],
};

/// Server-advertised provider catalog (dynamic `providers` array).
Map<String, dynamic> _catalogConfigPayload({
  required String provider,
  required List<Map<String, dynamic>> providers,
  String baseUrl = '',
  String model = '',
}) => <String, dynamic>{
  ..._configPayload(provider: provider),
  'base_url': baseUrl,
  'model': model,
  'providers': providers,
};

/// Exact canonical broker `GET /api/hubbot/config` response shape.
Map<String, dynamic> _canonicalBrokerConfigPayload() => <String, dynamic>{
  'ok': true,
  'config': <String, dynamic>{
    'mode': 'autonomous',
    'provider': 'oauth-bearer',
    'auth_type': 'subscription',
    'model': 'gpt-5.2',
    'base_url': 'https://api.example.test/v1',
    'has_api_key': false,
    'api_key_hint': '',
    'has_oauth_token': true,
    'oauth_token_hint': 'ya29…cdef',
    'oauth_refresh_url': 'https://oauth.example.test/token',
    'confirm_before_action': true,
    'auto_welcome': false,
    'system_prompt_extra': '항상 한국어로 간결하게 안내합니다.',
  },
  'providers': <Map<String, dynamic>>[
    {
      'id': 'chatgpt-sub',
      'label': 'ChatGPT 구독',
      'auth_type': 'subscription',
    },
    {
      'id': 'oauth-bearer',
      'label': 'OAuth 토큰 직접 연결',
      'auth_type': 'oauth',
    },
    {'id': 'openai', 'label': 'OpenAI', 'auth_type': 'api_key'},
  ],
  'subscription_clis': <String, dynamic>{
    'codex': {
      'installed': true,
      'logged_in': true,
      'detail': 'codex 1.4.0',
    },
    'claude': {
      'installed': true,
      'logged_in': false,
      'detail': 'claude 2.1.0',
    },
    'grok': {'installed': false, 'logged_in': false, 'detail': ''},
  },
  'active_auth_flow': <String, dynamic>{
    'flow_id': 'flow-canonical-1',
    'provider': 'claude-sub',
    'status': 'awaiting_code',
    'method': 'paste_code',
    'verification_url': 'https://claude.ai/login',
    'user_code': '',
  },
};

class _FakeHub {
  _FakeHub({this.includeHubBot = true, this.configPayload});

  final bool includeHubBot;

  /// Optional override for `GET/PUT /hubbot/config`, used to simulate a
  /// dynamic server provider catalog or a legacy provider id.
  final Map<String, dynamic>? configPayload;
  final List<StreamController<List<int>>> _sse = [];
  final List<http.Request> requests = [];
  final List<Map<String, dynamic>> sentBodies = [];
  final List<Map<String, dynamic>> configPuts = [];
  final List<Map<String, dynamic>> messages = <Map<String, dynamic>>[];
  int nextMessageId = 100;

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
          'recent_messages': messages,
          'rooms': const [],
          'tasks': const [],
          'task_counts': const {},
          if (includeHubBot) 'hubbot': _hubBotPayload(),
        });
      }

      if (p == '/api/messages' && req.method == 'GET') {
        final room = req.url.queryParameters['room_id'];
        final filtered = room == null || room.isEmpty
            ? messages
            : messages.where((m) => m['room_id'] == room).toList();
        return _json({'messages': filtered, 'has_more': false});
      }

      if (p == '/api/messages' && req.method == 'POST') {
        sentBodies.add(body);
        final id = nextMessageId++;
        messages.add({
          'id': id,
          'from_id': body['from_id'] ?? 'me1',
          'from_alias': 'CEO',
          'to_id': body['to_id'] ?? 'hubbot',
          'room_id': body['room_id'] ?? 'direct:hubbot',
          'text': body['text'] ?? '',
          'sent_at': '2026-12-08T02:00:00Z',
          'delivered': true,
        });
        return _json({'ok': true, 'id': id});
      }

      if (p == '/hubbot/welcome' && req.method == 'POST') {
        messages.add({
          'id': nextMessageId++,
          'from_id': 'hubbot',
          'to_alias': 'hubbot',
          'from_alias': 'hubbot',
          'to_id': 'me1',
          'room_id': 'direct:hubbot',
          'text':
              '안녕하세요! 허브봇입니다.\n\n[선택지]\n- 봇 연결 안내\n- 프로젝트 상태 요약',
          'sent_at': '2026-12-08T01:30:00Z',
          'delivered': true,
        });
        return _json({'ok': true, 'seeded': true});
      }

      if (p == '/hubbot/config') {
        if (req.method == 'GET') return _json(configPayload ?? _configPayload());
        if (req.method == 'PUT') {
          configPuts.add(body);
          return _json({
            ...(configPayload ?? _configPayload(provider: body['provider']?.toString() ?? 'openai')),
            ...body,
          });
        }
        if (req.method == 'DELETE') {
          return _json({
            'configured': false,
            'mode': 'builtin_stage1',
            'provider': '',
            'auth_type': 'none',
          });
        }
      }

      if (p == '/hubbot/test' && req.method == 'POST') {
        return _json({'ok': true, 'message': '연결 테스트 성공', 'latency_ms': 12});
      }

      if (p == '/hubbot/auth/start' && req.method == 'POST') {
        final provider = body['provider']?.toString() ?? 'chatgpt-sub';
        final paste = provider == 'claude-sub';
        return _json({
          'flow_id': 'flow-$provider',
          'provider': provider,
          'status': paste ? 'awaiting_code' : 'pending',
          'method': paste ? 'paste_code' : 'device_code',
          'verification_url': paste
              ? 'https://claude.ai/login'
              : 'https://chatgpt.com/auth/device',
          'user_code': paste ? '' : 'HUB-4242',
        });
      }

      if (p == '/hubbot/auth/status' && req.method == 'GET') {
        return _json({
          'flow_id': req.url.queryParameters['flow_id'] ?? 'flow',
          'provider': 'chatgpt-sub',
          'status': 'pending',
          'method': 'device_code',
        });
      }

      if (p == '/hubbot/auth/submit-code' && req.method == 'POST') {
        return _json({
          'flow_id': body['flow_id'] ?? '',
          'provider': 'claude-sub',
          'status': (body['code']?.toString().trim().isNotEmpty ?? false)
              ? 'authorized'
              : 'error',
          'method': 'paste_code',
        });
      }

      if (p == '/hubbot/auth/cancel' && req.method == 'POST') {
        return _json({
          'flow_id': body['flow_id'] ?? '',
          'status': 'cancelled',
        });
      }

      if (p == '/hubbot/auth/signout' && req.method == 'POST') {
        return _json({'provider': body['provider'] ?? '', 'status': 'signed_out'});
      }

      if (p == '/api/version') {
        return _json({
          'server_version': kAppVersion,
          'app_version': kAppVersion,
          'update_available': false,
        });
      }
      if (p == '/api/voice/config') return _json({'livekit_enabled': false});
      if (p == '/api/telephony/config') {
        return _json({'enabled': false});
      }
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
    name: 'HubBot Hub',
    url: 'https://hub.example.test',
    token: 'tok',
  );
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('HubBot models', () {
    test('HubSnapshot parses snapshot.hubbot cleanly', () {
      final snapshot = HubSnapshot.fromJson({
        'peers': const [],
        'recent_messages': const [],
        'rooms': const [],
        'tasks': const [],
        'task_counts': const {},
        'hubbot': _hubBotPayload(),
      });
      expect(snapshot.hubbot, isNotNull);
      expect(snapshot.hubbot!.id, 'hubbot');
      expect(snapshot.hubbot!.label, '허브봇');
      expect(snapshot.hubbot!.roomId, 'direct:hubbot');
      expect(snapshot.hubbot!.isAutonomous, isTrue);
      expect(snapshot.hubbot!.lastMessage?.text, contains('허브봇'));
    });

    test('older hubs without hubbot yield snapshot.hubbot == null', () {
      final snapshot = HubSnapshot.fromJson({
        'peers': const [],
        'recent_messages': const [],
        'rooms': const [],
        'tasks': const [],
        'task_counts': const {},
      });
      expect(snapshot.hubbot, isNull);
    });

    test('HubBotInfo tolerates missing/garbage fields defensively', () {
      final info = HubBotInfo.fromJson({
        'display_name': '  ',
        'online': 'weird',
        'pending_action': 'not-a-map',
        'last_message': 42,
      });
      expect(info.label, '허브봇');
      expect(info.online, isTrue);
      expect(info.pendingAction, isNull);
      expect(info.lastMessage, isNull);
      expect(info.roomId, 'direct:hubbot');
    });

    test('HubBotConfig parses nested config and auth flow', () {
      final cfg = HubBotConfig.fromJson({
        'config': {
          ..._configPayload(),
          'auth_flow': {
            'flow_id': 'f1',
            'provider': 'claude-sub',
            'status': 'awaiting_code',
            'method': 'paste_code',
            'verification_url': 'https://claude.ai/login',
          },
        },
      });
      expect(cfg.configured, isTrue);
      expect(cfg.providers, isNotEmpty);
      expect(cfg.cliStatus, hasLength(2));
      expect(cfg.authFlow?.needsCodeInput, isTrue);
    });

    test('HubBotConfig parses the canonical broker GET /api/hubbot/config', () {
      final cfg = HubBotConfig.fromJson(_canonicalBrokerConfigPayload());

      // config.* flags and the system prompt live under `system_prompt_extra`.
      expect(cfg.configured, isTrue);
      expect(cfg.isAutonomous, isTrue);
      expect(cfg.mode, 'autonomous');
      expect(cfg.systemPrompt, '항상 한국어로 간결하게 안내합니다.');
      expect(cfg.autoWelcome, isFalse);

      // OAuth token metadata is surfaced next to the API-key metadata.
      expect(cfg.oauthTokenSet, isTrue);
      expect(cfg.oauthTokenHint, 'ya29…cdef');
      expect(cfg.oauthRefreshUrl, 'https://oauth.example.test/token');
      expect(cfg.apiKeySet, isFalse);

      // Top-level providers array.
      expect(cfg.providers.map((p) => p.id), [
        'chatgpt-sub',
        'oauth-bearer',
        'openai',
      ]);

      // Map-shaped `subscription_clis` keyed by provider id.
      expect(cfg.cliStatus, hasLength(3));
      final codex = cfg.cliStatus.firstWhere((c) => c.id == 'codex');
      expect(codex.installed, isTrue);
      expect(codex.authenticated, isTrue);
      expect(codex.detail, 'codex 1.4.0');
      final grok = cfg.cliStatus.firstWhere((c) => c.id == 'grok');
      expect(grok.installed, isFalse);
      expect(grok.authenticated, isFalse);

      // `active_auth_flow` is the canonical auth-flow key.
      expect(cfg.authFlow?.flowId, 'flow-canonical-1');
      expect(cfg.authFlow?.provider, 'claude-sub');
      expect(cfg.authFlow?.needsCodeInput, isTrue);
    });

    test('HubBotConfig tolerates a null active_auth_flow', () {
      final payload = _canonicalBrokerConfigPayload();
      payload['active_auth_flow'] = null;
      final cfg = HubBotConfig.fromJson(payload);
      expect(cfg.authFlow, isNull);
      expect(cfg.cliStatus, hasLength(3));
    });
  });

  group('HubApiClient HubBot endpoints', () {
    test('fetchHubBotConfig falls back non-/api -> /api only on 404', () async {
      final calls = <String>[];
      final mock = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        if (req.url.path == '/hubbot/config') {
          return http.Response('{}', 404, headers: {'content-type': 'application/json'});
        }
        if (req.url.path == '/api/hubbot/config') {
          return http.Response(
            jsonEncode(_configPayload(provider: 'openai')),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 200, headers: {'content-type': 'application/json'});
      });
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok',
        httpClient: mock,
      );
      final cfg = await client.fetchHubBotConfig();
      expect(cfg.provider, 'openai');
      expect(calls, ['GET /hubbot/config', 'GET /api/hubbot/config']);
    });

    test('401 auth gate NEVER falls back to /api', () async {
      final calls = <String>[];
      final mock = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        return http.Response(
          jsonEncode({'message': 'token expired'}),
          401,
          headers: {'content-type': 'application/json'},
        );
      });
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok',
        httpClient: mock,
      );
      await expectLater(
        client.fetchHubBotConfig(),
        throwsA(
          isA<HubApiException>()
              .having((e) => e.statusCode, 'statusCode', 401)
              .having((e) => e.isAuthGate, 'isAuthGate', isTrue),
        ),
      );
      expect(calls, ['GET /hubbot/config']);
    });

    test('config save/reset, test, auth flow and welcome endpoints', () async {
      final calls = <String>[];
      final bodies = <Map<String, dynamic>>[];
      final mock = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        if (req.method == 'PUT' || req.method == 'POST') {
          final raw = req.body.trim();
          if (raw.isNotEmpty) {
            bodies.add(jsonDecode(raw) as Map<String, dynamic>);
          }
        }
        final p = req.url.path;
        Object data = const {};
        if (p == '/hubbot/config' && req.method == 'PUT') {
          data = _configPayload(provider: 'anthropic');
        } else if (p == '/hubbot/config' && req.method == 'DELETE') {
          data = {'configured': false, 'mode': 'builtin_stage1'};
        } else if (p == '/hubbot/test') {
          data = {'ok': true, 'message': 'ok', 'latency_ms': 9};
        } else if (p == '/hubbot/auth/start') {
          data = {
            'flow_id': 'f1',
            'provider': 'chatgpt-sub',
            'status': 'pending',
            'method': 'device_code',
            'verification_url': 'https://chatgpt.com/auth/device',
            'user_code': 'ABCD-1234',
          };
        } else if (p == '/hubbot/auth/status') {
          data = {'flow_id': 'f1', 'status': 'authorized'};
        } else if (p == '/hubbot/auth/submit-code') {
          data = {'flow_id': 'f1', 'status': 'authorized'};
        } else if (p == '/hubbot/auth/cancel') {
          data = {'flow_id': 'f1', 'status': 'cancelled'};
        } else if (p == '/hubbot/auth/signout') {
          data = {'provider': 'chatgpt-sub', 'status': 'signed_out'};
        } else if (p == '/hubbot/welcome') {
          data = {'ok': true, 'seeded': true};
        }
        return http.Response(
          jsonEncode(data),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok',
        httpClient: mock,
      );

      final saved = await client.saveHubBotConfig({'provider': 'anthropic'});
      expect(saved.provider, 'anthropic');
      final reset = await client.resetHubBotConfig();
      expect(reset.configured, isFalse);
      final tested = await client.testHubBotConnection();
      expect(tested.ok, isTrue);
      expect(tested.latencyMs, 9);
      final started = await client.startHubBotAuth('chatgpt-sub');
      expect(started.flowId, 'f1');
      expect(started.userCode, 'ABCD-1234');
      final status = await client.fetchHubBotAuthStatus(flowId: 'f1');
      expect(status.authorized, isTrue);
      final submitted = await client.submitHubBotAuthCode('f1', '  code-1 ');
      expect(submitted.authorized, isTrue);
      final cancelled = await client.cancelHubBotAuth('f1');
      expect(cancelled.failed, isTrue);
      final signedOut = await client.signOutHubBotAuth('chatgpt-sub');
      expect(signedOut.status, 'signed_out');
      final welcome = await client.triggerHubBotWelcome();
      expect(welcome['seeded'], isTrue);

      expect(calls, [
        'PUT /hubbot/config',
        'DELETE /hubbot/config',
        'POST /hubbot/test',
        'POST /hubbot/auth/start',
        'GET /hubbot/auth/status',
        'POST /hubbot/auth/submit-code',
        'POST /hubbot/auth/cancel',
        'POST /hubbot/auth/signout',
        'POST /hubbot/welcome',
      ]);
      expect(bodies.any((b) => b['provider'] == 'anthropic'), isTrue);
      expect(bodies.any((b) => b['provider'] == 'chatgpt-sub'), isTrue);
      expect(
        bodies.any((b) => b['flow_id'] == 'f1' && b['code'] == 'code-1'),
        isTrue,
      );
    });

    test('testHubBotConnection always sends a JSON object body ({})', () async {
      final requests = <http.Request>[];
      final mock = MockClient((req) async {
        requests.add(req);
        return http.Response(
          jsonEncode({'ok': true, 'message': 'ok', 'latency_ms': 5}),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok',
        httpClient: mock,
      );

      final result = await client.testHubBotConnection();

      expect(result.ok, isTrue);
      expect(result.latencyMs, 5);
      expect(requests, hasLength(1));
      final req = requests.single;
      expect(req.method, 'POST');
      expect(req.url.path, '/hubbot/test');
      // Never a bodyless POST: older hubs behind cloudflared crash on empty
      // chunked bodies reaching `req.json()`.
      expect(req.body, '{}');
      expect(req.headers['content-type'], contains('application/json'));
      expect(jsonDecode(req.body), isEmpty);
    });

    test('testHubBotConnection forwards the unsaved override payload', () async {
      final requests = <http.Request>[];
      final mock = MockClient((req) async {
        requests.add(req);
        return http.Response(
          jsonEncode({
            'ok': true,
            'message': '연결 테스트 성공',
            'provider': 'openai',
            'model': 'gpt-5.2-override',
            'latency_ms': 11,
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok',
        httpClient: mock,
      );

      final result = await client.testHubBotConnection(
        override: {
          'provider': 'openai',
          'base_url': 'https://api.example.test/v1',
          'model': 'gpt-5.2-override',
          'api_key': 'sk-live-override',
        },
      );

      expect(result.ok, isTrue);
      expect(result.provider, 'openai');
      expect(result.model, 'gpt-5.2-override');
      expect(requests, hasLength(1));
      final req = requests.single;
      expect(req.method, 'POST');
      expect(req.url.path, '/hubbot/test');
      expect(req.headers['content-type'], contains('application/json'));
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      expect(body['provider'], 'openai');
      expect(body['base_url'], 'https://api.example.test/v1');
      expect(body['model'], 'gpt-5.2-override');
      expect(body['api_key'], 'sk-live-override');
    });
  });

  group('ChatsTab pinned HubBot row', () {
    testWidgets('renders pinned HubBot with AI 자율 badge above rooms', (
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
          home: ChatsTab(controller: controller),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(const ValueKey('chats-hubbot-row')), findsOneWidget);
      expect(find.byKey(const ValueKey('chats-hubbot-mode-badge')), findsOneWidget);
      expect(find.text('AI 자율'), findsOneWidget);
      expect(find.text('허브봇'), findsWidgets);

      final hubbotY = tester
          .getTopLeft(find.byKey(const ValueKey('chats-hubbot-row')))
          .dy;
      final allY = tester
          .getTopLeft(find.byKey(const ValueKey('chat-room-row-all')))
          .dy;
      expect(hubbotY, lessThan(allY));
    });

    testWidgets('older hub without hubbot hides the pinned row gracefully', (
      tester,
    ) async {
      final fake = _FakeHub(includeHubBot: false);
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

      expect(controller.hasHubBot, isFalse);
      expect(find.byKey(const ValueKey('chats-hubbot-row')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('ChatRoomScreen direct:hubbot', () {
    testWidgets('seeds welcome, shows choices and sends reply to hubbot', (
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
      await tester.pumpAndSettle();

      expect(find.text('허브봇'), findsWidgets);
      expect(find.byKey(const ValueKey('chat-hubbot-settings-btn')), findsOneWidget);
      expect(
        fake.requests.where((r) => r.url.path == '/hubbot/welcome'),
        hasLength(1),
      );
      expect(find.text('봇 연결 안내'), findsOneWidget);

      await tester.tap(find.text('봇 연결 안내'));
      await tester.pumpAndSettle();

      expect(fake.sentBodies, isNotEmpty);
      final sent = fake.sentBodies.last;
      expect(sent['to_id'], 'hubbot');
      expect(sent['room_id'], 'direct:hubbot');
      expect(sent['text'], '봇 연결 안내');
    });
  });

  group('HubBotSettingsSheet', () {
    testWidgets('switches tabs, handles device/paste code UI, and 0 overflow '
        'at 360x640 @ 1.3x', (tester) async {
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

      Future<void> pumpSheet() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(360, 640),
                textScaler: TextScaler.linear(1.3),
              ),
              child: Scaffold(
                body: HubBotSettingsSheet(controller: controller),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));
      }

      await pumpSheet();

      expect(find.byKey(const ValueKey('hubbot-settings-sheet')), findsOneWidget);
      expect(find.byKey(const ValueKey('hubbot-pane-subscription')), findsOneWidget);
      expect(find.byKey(const ValueKey('hubbot-cli-status-claude')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Device-code flow renders clickable URL + user code.
      await tester.tap(
        find.byKey(const ValueKey('hubbot-auth-provider-chatgpt-sub')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byKey(const ValueKey('hubbot-auth-url')), findsOneWidget);
      expect(find.byKey(const ValueKey('hubbot-auth-user-code')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Cancel cancels the polling timer cleanly.
      await tester.ensureVisible(
        find.byKey(const ValueKey('hubbot-cancel-auth-btn')),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hubbot-cancel-auth-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      // Paste-code flow for Claude.
      await tester.ensureVisible(
        find.byKey(const ValueKey('hubbot-auth-provider-claude-sub')),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey('hubbot-auth-provider-claude-sub')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byKey(const ValueKey('hubbot-auth-code-field')), findsOneWidget);
      expect(find.byKey(const ValueKey('hubbot-submit-code-btn')), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.enterText(
        find.byKey(const ValueKey('hubbot-auth-code-field')),
        'CODE-123',
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('hubbot-submit-code-btn')),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hubbot-submit-code-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byKey(const ValueKey('hubbot-feedback')), findsOneWidget);

      // API 키 tab.
      await tester.tap(find.text('API 키').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byKey(const ValueKey('hubbot-pane-api-key')), findsOneWidget);
      expect(find.byKey(const ValueKey('hubbot-api-provider-dropdown')), findsOneWidget);
      expect(find.byKey(const ValueKey('hubbot-api-key-field')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 운영 옵션 tab.
      await tester.tap(find.text('운영 옵션').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byKey(const ValueKey('hubbot-pane-options')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('hubbot-confirm-before-action-switch')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('hubbot-auto-welcome-switch')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('saves system_prompt_extra and oauth-bearer fields via PUT', (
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
          home: Scaffold(body: HubBotSettingsSheet(controller: controller)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final oauthChip = find.byKey(
        const ValueKey('hubbot-auth-provider-oauth-bearer'),
      );
      await tester.ensureVisible(oauthChip);
      await tester.pump();
      await tester.tap(oauthChip);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(
        find.byKey(const ValueKey('hubbot-oauth-bearer-form')),
        findsOneWidget,
      );

      await tester.enterText(
        find.byKey(const ValueKey('hubbot-oauth-token-field')),
        '  ya29.test-token  ',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hubbot-oauth-refresh-url-field')),
        'https://oauth.example.test/token',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hubbot-oauth-base-url-field')),
        'https://api.example.test/v1',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hubbot-oauth-model-field')),
        'gpt-5.2-oauth',
      );
      await tester.pump();

      final saveBtn = find.byKey(const ValueKey('hubbot-save-btn'));
      await tester.ensureVisible(saveBtn);
      await tester.pump();
      await tester.tap(saveBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      expect(fake.configPuts, hasLength(1));
      final put = fake.configPuts.single;
      expect(put['system_prompt_extra'], isNotNull);
      expect(put.containsKey('system_prompt'), isFalse);
      expect(put['mode'], 'autonomous');
      expect(put['provider'], 'oauth-bearer');
      expect(put['auth_type'], 'subscription');
      expect(put['oauth_token'], 'ya29.test-token');
      expect(put['oauth_refresh_url'], 'https://oauth.example.test/token');
      expect(put['base_url'], 'https://api.example.test/v1');
      expect(put['model'], 'gpt-5.2-oauth');
      expect(tester.takeException(), isNull);
    });

    testWidgets('dynamic server providers populate the dropdown and zai '
        'auto-fills its gateway base URL and model', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fake = _FakeHub(
        configPayload: _catalogConfigPayload(
          provider: 'deepseek',
          baseUrl: 'https://api.deepseek.com/v1',
          model: 'deepseek-chat',
          providers: [
            {
              'id': 'zai',
              'label': 'Z.AI · GLM Coding Plan',
              'auth_type': 'api_key',
              'base_url': 'https://api.z.ai/api/coding/paas/v4',
              'default_model': 'glm-5.3',
            },
            {
              'id': 'deepseek',
              'label': 'DeepSeek',
              'auth_type': 'api_key',
              'default_model': 'deepseek-chat',
            },
            {'id': 'ollama', 'label': 'Ollama / Custom', 'auth_type': 'api_key'},
            {
              'id': 'anthropic-compat',
              'label': 'Anthropic 호환 (Custom)',
              'auth_type': 'api_key',
            },
          ],
        ),
      );
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 640),
              textScaler: TextScaler.linear(1.3),
            ),
            child: Scaffold(body: HubBotSettingsSheet(controller: controller)),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      await tester.tap(find.text('API 키').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.takeException(), isNull);

      final dropdownFinder = find.byKey(
        const ValueKey('hubbot-api-provider-dropdown'),
      );
      expect(dropdownFinder, findsOneWidget);
      expect(
        tester
            .widget<DropdownButtonFormField<String>>(dropdownFinder)
            .initialValue,
        'deepseek',
      );

      // Every server-advertised API provider is offered.
      await tester.tap(dropdownFinder);
      await tester.pumpAndSettle();
      for (final label in [
        'Z.AI · GLM Coding Plan',
        'DeepSeek',
        'Ollama / Custom',
        'Anthropic 호환 (Custom)',
      ]) {
        expect(find.text(label), findsWidgets, reason: '$label must be offered');
      }

      await tester.tap(find.text('Z.AI · GLM Coding Plan').last);
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<TextField>(
              find.byKey(const ValueKey('hubbot-base-url-field')),
            )
            .controller!
            .text,
        'https://api.z.ai/api/coding/paas/v4',
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('hubbot-model-field')))
            .controller!
            .text,
        'glm-5.3',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('legacy openai-compat normalizes to ollama without a '
        'DropdownButtonFormField assertion', (tester) async {
      final fake = _FakeHub(
        configPayload: _catalogConfigPayload(
          provider: 'openai-compat',
          providers: [
            {'id': 'ollama', 'label': 'Ollama / Custom', 'auth_type': 'api_key'},
            {
              'id': 'openai-compat',
              'label': 'Ollama / vLLM / LiteLLM (OpenAI 호환)',
              'auth_type': 'api_key',
            },
            {'id': 'openai', 'label': 'OpenAI', 'auth_type': 'api_key'},
          ],
        ),
      );
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 640),
              textScaler: TextScaler.linear(1.3),
            ),
            child: Scaffold(body: HubBotSettingsSheet(controller: controller)),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      await tester.tap(find.text('API 키').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final dropdownFinder = find.byKey(
        const ValueKey('hubbot-api-provider-dropdown'),
      );
      expect(dropdownFinder, findsOneWidget);
      expect(
        tester
            .widget<DropdownButtonFormField<String>>(dropdownFinder)
            .initialValue,
        'ollama',
      );
      expect(find.text('Ollama / vLLM / LiteLLM (OpenAI 호환)'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ocx-proxy saves provider: ocx-proxy with '
        'auth_type: subscription', (tester) async {
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: Scaffold(body: HubBotSettingsSheet(controller: controller)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final chip = find.byKey(
        const ValueKey('hubbot-auth-provider-ocx-proxy'),
      );
      await tester.ensureVisible(chip);
      await tester.pump();
      await tester.tap(chip);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(
        find.byKey(const ValueKey('hubbot-ocx-proxy-form')),
        findsOneWidget,
      );

      final baseFinder = find.byKey(
        const ValueKey('hubbot-ocx-proxy-base-url-field'),
      );
      final modelFinder = find.byKey(
        const ValueKey('hubbot-ocx-proxy-model-field'),
      );
      expect(
        tester.widget<TextField>(baseFinder).controller!.text,
        'http://127.0.0.1:8080/v1',
      );
      expect(
        tester.widget<TextField>(modelFinder).controller!.text,
        'glm-zcode/glm-5.3',
      );

      await tester.enterText(baseFinder, 'http://127.0.0.1:9090/v1');
      await tester.enterText(modelFinder, 'glm-zcode/glm-5.3');
      await tester.enterText(
        find.byKey(const ValueKey('hubbot-ocx-proxy-token-field')),
        '  ocx-bearer-token  ',
      );
      await tester.pump();

      final saveBtn = find.byKey(const ValueKey('hubbot-save-btn'));
      await tester.ensureVisible(saveBtn);
      await tester.pump();
      await tester.tap(saveBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      expect(fake.configPuts, hasLength(1));
      final put = fake.configPuts.single;
      expect(put['provider'], 'ocx-proxy');
      expect(put['auth_type'], 'subscription');
      expect(put['mode'], 'autonomous');
      expect(put['base_url'], 'http://127.0.0.1:9090/v1');
      expect(put['model'], 'glm-zcode/glm-5.3');
      expect(put['oauth_token'], 'ocx-bearer-token');
      expect(tester.takeException(), isNull);
    });

    testWidgets('연결 테스트 sends unsaved API-key form values to '
        'POST /hubbot/test', (tester) async {
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: Scaffold(body: HubBotSettingsSheet(controller: controller)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      await tester.tap(find.text('API 키').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byKey(const ValueKey('hubbot-pane-api-key')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('hubbot-base-url-field')),
        'https://api.example.test/v1',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hubbot-model-field')),
        'gpt-5.2-unsaved',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hubbot-api-key-field')),
        '  sk-live-unsaved  ',
      );
      await tester.pump();

      final testBtn = find.byKey(const ValueKey('hubbot-test-btn'));
      await tester.ensureVisible(testBtn);
      await tester.pump();
      await tester.tap(testBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final testReqs = fake.requests
          .where((r) => r.method == 'POST' && r.url.path == '/hubbot/test')
          .toList();
      expect(testReqs, hasLength(1));
      final body = jsonDecode(testReqs.single.body) as Map<String, dynamic>;
      expect(body['provider'], 'openai');
      expect(body['base_url'], 'https://api.example.test/v1');
      expect(body['model'], 'gpt-5.2-unsaved');
      expect(body['api_key'], 'sk-live-unsaved');

      expect(find.byKey(const ValueKey('hubbot-feedback')), findsOneWidget);
      expect(find.textContaining('연결 테스트 성공'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('legacy configured:true + builtin_stage1 header shows the '
        'builtin fallback copy', (tester) async {
      final fake = _FakeHub(
        configPayload: <String, dynamic>{
          'configured': true,
          'mode': 'builtin_stage1',
          'provider': '',
          'auth_type': 'none',
          'model': '',
          'base_url': '',
          'providers': const <Map<String, dynamic>>[],
        },
      );
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: Scaffold(body: HubBotSettingsSheet(controller: controller)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      expect(controller.hubBotConfig.configured, isTrue);
      expect(controller.hubBotConfig.isAutonomous, isFalse);
      expect(find.textContaining('현재 연결됨'), findsNothing);
      expect(
        find.textContaining('기본 모드(무키)로 동작 중입니다'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
