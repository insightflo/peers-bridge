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

/// Config payload advertising the optional 2-tier decision model + telemetry.
Map<String, dynamic> _decisionConfigPayload() => <String, dynamic>{
  ..._configPayload(),
  'decision_mode': 'shadow',
  'decision_enabled': true,
  'decision_provider': 'jev-openrouter',
  'decision_model': 'typesafe/jev-1.14',
  'decision_base_url': 'https://openrouter.ai/api/alpha',
  'has_decision_api_key': true,
  'decision_api_key_hint': '••••9f2a',
  'decision_confidence_threshold': 0.72,
  'decision_providers': [
    {
      'id': 'jev-openrouter',
      'label': 'TypeSafe Jev',
      'category': 'native_decision',
      'api_style': 'decisions_openrouter',
      'default_base_url': 'https://openrouter.ai/api/alpha',
      'default_model': 'typesafe/jev-1.14',
      'requires_api_key': true,
      'zero_output_tokens': true,
    },
    {
      'id': 'google-decision',
      'label': 'Google Gemini Decision 1',
      'category': 'native_decision',
      'api_style': 'decisions_google',
      'default_base_url': 'https://generativelanguage.googleapis.com/v1beta',
      'default_model': 'gemini-decision-1',
      'requires_api_key': true,
      'zero_output_tokens': true,
    },
    {
      'id': 'local-ollaya',
      'label': '로컬 Ollaya (System-1)',
      'category': 'local_decision',
      'api_style': 'decisions_openrouter',
      'default_base_url': 'http://127.0.0.1:11435/v1/systemone',
      'default_model': 'laya:multilingual',
      'allow_private_http': true,
      'zero_output_tokens': true,
    },
    {
      'id': 'local-ollama',
      'label': '로컬 Ollama (/v1/systemone)',
      'category': 'local_decision',
      'api_style': 'decisions_openrouter',
      'default_base_url': 'http://127.0.0.1:11434/v1/systemone',
      'default_model': 'tev1:0.8b',
      'allow_private_http': true,
      'zero_output_tokens': true,
    },
  ],
  'decision_stats': <String, dynamic>{
    'total_calls': 42,
    'fast_path_hits': 27,
    'compressed_llm_hits': 9,
    'shadow_calls': 4,
    'local_skips': 6,
    'abstains': 2,
    'fallbacks': 1,
    'avg_latency_ms': 118,
    'estimated_tokens_saved': 18400,
  },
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

      if (p == '/hubbot/decision/test' && req.method == 'POST') {
        return _json({
          'ok': true,
          'provider': body['decision_provider'] ?? 'jev-openrouter',
          'model': body['decision_model'] ?? 'typesafe/jev-1.14',
          'api_style': 'decisions_openrouter',
          'intent': 'find_status',
          'local_prob': 0.91,
          'confidence': 0.86,
          'verdict': 'fast_path',
          'latency_ms': 41,
          'message': '디시전 테스트 성공',
        });
      }

      if (p == '/hubbot/decision/local-status' && req.method == 'GET') {
        final provider =
            req.url.queryParameters['provider'] ?? 'local-ollama';
        final ollaya = provider == 'local-ollaya';
        return _json({
          'ok': true,
          'provider': provider,
          'runtime': ollaya ? 'ollaya' : 'ollama',
          'runtime_installed': true,
          'runtime_running': true,
          'ollama_installed': true,
          'ollama_running': true,
          // `largha` / `nimble` only appear as `:latest` tags, so the client
          // must fold the suffix before rendering install state.
          'installed_models': [
            ollaya ? 'largha:latest' : 'nimble:latest',
          ],
          'recommended_models': [
            for (final m in fallbackHubBotLocalDecisionModels(provider))
              {
                'id': m.id,
                'label': m.label,
                'size_hint': m.sizeHint,
                'installed': false,
              },
          ],
          'active_install': null,
        });
      }

      if (p == '/hubbot/decision/local-install' && req.method == 'POST') {
        final provider = body['provider']?.toString() ?? 'local-ollama';
        final model = body['model']?.toString() ?? '';
        final allowlist = fallbackHubBotLocalDecisionModels(provider);
        return _json({
          'ok': true,
          'provider': provider,
          'runtime': provider == 'local-ollaya' ? 'ollaya' : 'ollama',
          'runtime_installed': true,
          'runtime_running': true,
          'status': 'running',
          'model': model,
          'installed_models': [
            provider == 'local-ollaya' ? 'largha:latest' : 'nimble:latest',
            model,
          ],
          'recommended_models': [
            for (final m in allowlist)
              {
                'id': m.id,
                'label': m.label,
                'size_hint': m.sizeHint,
                'installed': m.id == model,
              },
          ],
          'active_install': {
            'provider': provider,
            'model': model,
            'status': 'running',
            'message': '설치를 시작했습니다.',
          },
        }, 202);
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

    test('HubBotConfig parses decision_mode, providers and stats', () {
      final cfg = HubBotConfig.fromJson({
        'config': _configPayload(),
        'decision_providers': _decisionConfigPayload()['decision_providers'],
        'decision_stats': _decisionConfigPayload()['decision_stats'],
      });

      // Decision config fields may arrive inside `config` or at the top level.
      expect(cfg.decisionMode, 'off');
      expect(cfg.decisionEnabled, isFalse);
      expect(cfg.decisionProvider, 'none');
      expect(cfg.decisionModel, '');
      expect(cfg.decisionBaseUrl, '');
      expect(cfg.hasDecisionApiKey, isFalse);
      expect(cfg.decisionApiKeyHint, '');
      expect(cfg.decisionConfidenceThreshold, 0.70);

      // Envelope-level catalog + telemetry.
      expect(
        cfg.decisionProviders.map((p) => p.id),
        ['jev-openrouter', 'google-decision', 'local-ollaya', 'local-ollama'],
      );
      final jev = cfg.decisionProviders.first;
      expect(jev.zeroOutputTokens, isTrue);
      expect(jev.requiresApiKey, isTrue);
      expect(jev.capabilityNote, contains('출력 토큰 0'));
      final ollaya = cfg.decisionProviders.firstWhere(
        (p) => p.id == 'local-ollaya',
      );
      expect(ollaya.isLocal, isTrue);
      expect(ollaya.requiresApiKey, isFalse);
      expect(ollaya.defaultBaseUrl, 'http://127.0.0.1:11435/v1/systemone');
      expect(ollaya.defaultModel, 'laya:multilingual');
      final ollama = cfg.decisionProviders.firstWhere(
        (p) => p.id == 'local-ollama',
      );
      expect(ollama.isLocal, isTrue);
      expect(ollama.defaultBaseUrl, 'http://127.0.0.1:11434/v1/systemone');
      expect(ollama.defaultModel, 'tev1:0.8b');
      expect(cfg.decisionStats.totalCalls, 42);
      expect(cfg.decisionStats.fastPathHits, 27);
      expect(cfg.decisionStats.avgLatencyMs, 118);
      expect(cfg.decisionStats.estimatedTokensSaved, 18400);
      expect(cfg.decisionStats.isEmpty, isFalse);
    });

    test('HubBotConfig parses the full decision config surface', () {
      final cfg = HubBotConfig.fromJson(_decisionConfigPayload());
      expect(cfg.decisionMode, 'shadow');
      expect(cfg.decisionEnabled, isTrue);
      expect(cfg.isDecisionActive, isTrue);
      expect(cfg.decisionProvider, 'jev-openrouter');
      expect(cfg.decisionModel, 'typesafe/jev-1.14');
      expect(cfg.decisionBaseUrl, 'https://openrouter.ai/api/alpha');
      expect(cfg.hasDecisionApiKey, isTrue);
      expect(cfg.decisionApiKeyHint, '••••9f2a');
      expect(cfg.decisionConfidenceThreshold, 0.72);
    });

    test('older hubs omitting decision fields fall back safely', () {
      final cfg = HubBotConfig.fromJson({'config': _configPayload()});
      expect(cfg.decisionMode, 'off');
      expect(cfg.decisionEnabled, isFalse);
      expect(cfg.decisionProvider, 'none');
      expect(cfg.decisionConfidenceThreshold, 0.70);
      expect(cfg.decisionStats.totalCalls, 0);
      expect(cfg.decisionStats.isEmpty, isTrue);
      // Built-in 11-provider catalog keeps the dropdown complete and matches
      // the backend verbatim (including both local System-1 runtimes).
      expect(cfg.decisionProviders, hasLength(11));
      expect(cfg.decisionProviders.map((p) => p.id), [
        'jev-typesafe',
        'jev-openrouter',
        'google-decision',
        'local-ollaya',
        'google-flash-lite',
        'openai-nano',
        'anthropic-haiku',
        'zai-flash',
        'ocx-proxy',
        'local-ollama',
        'custom-openai',
      ]);
      final typesafe = cfg.decisionProviders.first;
      expect(typesafe.defaultBaseUrl, 'https://api.typesafe.ai/v1/systemone');
      expect(typesafe.defaultModel, 'jev-1.13.0');
      expect(typesafe.zeroOutputTokens, isTrue);
      expect(typesafe.requiresApiKey, isTrue);
      final ollaya = cfg.decisionProviders.firstWhere(
        (p) => p.id == 'local-ollaya',
      );
      expect(ollaya.label, '로컬 Ollaya (System-1)');
      expect(ollaya.category, 'local_decision');
      expect(ollaya.apiStyle, 'decisions_openrouter');
      expect(ollaya.zeroOutputTokens, isTrue);
      expect(ollaya.isLocal, isTrue);
      final ollama = cfg.decisionProviders.firstWhere(
        (p) => p.id == 'local-ollama',
      );
      expect(ollama.label, '로컬 Ollama (/v1/systemone)');
      expect(ollama.category, 'local_decision');
      expect(ollama.apiStyle, 'decisions_openrouter');
      expect(ollama.zeroOutputTokens, isTrue);
      expect(ollama.isLocal, isTrue);
      // Keyless local runtimes never demand an API key.
      expect(ollama.requiresApiKey, isFalse);
      expect(
        cfg.decisionProviders.firstWhere((p) => p.id == 'custom-openai')
            .requiresApiKey,
        isFalse,
      );
    });

    test('legacy decision_enabled true maps to decision_mode on', () {
      final payload = <String, dynamic>{
        'config': {..._configPayload(), 'decision_enabled': true},
      };
      final cfg = HubBotConfig.fromJson(payload);
      expect(cfg.decisionMode, 'on');
      expect(cfg.decisionEnabled, isTrue);
    });

    test('local decision status parses and falls back to the allowlist', () {
      const empty = HubBotLocalDecisionStatus.unavailable();
      expect(empty.available, isFalse);
      expect(empty.provider, 'local-ollama');
      expect(empty.runtime, 'ollama');
      // The default local runtime is Ollama's `/v1/systemone` catalog.
      expect(empty.models.map((m) => m.id), [
        'tev1:0.8b',
        'tev1:4b',
        'pplx-decider:flash',
        'd1-omni',
        'nimble',
        'clef-flash',
      ]);

      // Ollaya keeps its own six-model allowlist (no generative LLMs).
      const ollayaEmpty = HubBotLocalDecisionStatus.unavailable(
        provider: 'local-ollaya',
      );
      expect(ollayaEmpty.runtime, 'ollaya');
      expect(ollayaEmpty.models.map((m) => m.id), [
        'laya:multilingual',
        'decima:agent',
        'largha',
        'decima:small',
        'winnow:e4b',
        'clef',
      ]);
      expect(fallbackHubBotLocalDecisionModels('local-ollaya'), hasLength(6));
      expect(fallbackHubBotLocalDecisionModels('local-ollama'), hasLength(6));

      final parsed = HubBotLocalDecisionStatus.fromJson({
        'ok': true,
        'provider': 'local-ollaya',
        'runtime': 'ollaya',
        'runtime_installed': true,
        'runtime_running': true,
        'ollama_installed': true,
        'ollama_running': true,
        // `largha` is only present as the `largha:latest` tag.
        'installed_models': ['largha:latest'],
        'recommended_models': [
          {
            'id': 'laya:multilingual',
            'label': 'Laya Multilingual 322M · 한국어/다국어 기본',
            'size_hint': '~680MB',
            'installed': false,
          },
          {
            'id': 'largha',
            'label': 'Largha 144M · 초경량 CPU',
            'size_hint': '~330MB',
            'installed': false,
          },
        ],
        'active_install': {
          'provider': 'local-ollaya',
          'model': 'decima:agent',
          'status': 'running',
          'message': '설치 중',
        },
      });
      expect(parsed.available, isTrue);
      expect(parsed.provider, 'local-ollaya');
      expect(parsed.runtime, 'ollaya');
      expect(parsed.runtimeRunning, isTrue);
      expect(parsed.ollamaRunning, isTrue);
      expect(parsed.isInstalling, isTrue);
      expect(parsed.activeInstallModel, 'decima:agent');
      expect(parsed.activeInstallMessage, '설치 중');
      expect(parsed.models, hasLength(2));
      expect(parsed.models.first.sizeHint, '~680MB');
      expect(parsed.models.first.installed, isFalse);
      // `largha:latest` marks the bare `largha` id as installed.
      expect(parsed.models.last.id, 'largha');
      expect(parsed.models.last.installed, isTrue);

      // Legacy hubs that only send `ollama_*` keys still parse cleanly.
      final legacy = HubBotLocalDecisionStatus.fromJson({
        'ok': true,
        'ollama_installed': true,
        'ollama_running': false,
      });
      expect(legacy.provider, 'local-ollama');
      expect(legacy.runtime, 'ollama');
      expect(legacy.runtimeInstalled, isTrue);
      expect(legacy.runtimeRunning, isFalse);
      expect(legacy.models, hasLength(6));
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

  group('HubApiClient decision endpoints', () {
    test('testHubBotDecision always sends a JSON object body', () async {
      final requests = <http.Request>[];
      final mock = MockClient((req) async {
        requests.add(req);
        return http.Response(
          jsonEncode({
            'ok': true,
            'provider': 'jev-openrouter',
            'model': 'typesafe/jev-1.14',
            'api_style': 'decisions_openrouter',
            'intent': 'find_status',
            'local_prob': 0.91,
            'confidence': 0.86,
            'verdict': 'fast_path',
            'latency_ms': 41,
            'message': '디시전 테스트 성공',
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

      final result = await client.testHubBotDecision();

      expect(result.ok, isTrue);
      expect(result.verdict, 'fast_path');
      expect(result.latencyMs, 41);
      expect(requests, hasLength(1));
      final req = requests.single;
      expect(req.method, 'POST');
      expect(req.url.path, '/hubbot/decision/test');
      // Never a bodyless POST: older hubs crash on empty chunked bodies.
      expect(req.body, '{}');
      expect(req.headers['content-type'], contains('application/json'));
      expect(jsonDecode(req.body), isEmpty);
    });

    test('testHubBotDecision forwards the unsaved decision override', () async {
      final requests = <http.Request>[];
      final mock = MockClient((req) async {
        requests.add(req);
        return http.Response(
          jsonEncode({'ok': true, 'verdict': 'compressed_llm'}),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok',
        httpClient: mock,
      );

      await client.testHubBotDecision(
        override: {
          'decision_provider': 'google-decision',
          'decision_model': 'gemini-decision-1',
          'decision_base_url': 'https://generativelanguage.googleapis.com/v1beta',
          'decision_api_key': 'sk-decision-override',
          'decision_confidence_threshold': 0.8,
        },
      );

      final body = jsonDecode(requests.single.body) as Map<String, dynamic>;
      expect(body['decision_provider'], 'google-decision');
      expect(body['decision_model'], 'gemini-decision-1');
      expect(body['decision_api_key'], 'sk-decision-override');
      expect(body['decision_confidence_threshold'], 0.8);
    });

    test('local-status GET tolerates a 404 from older hubs', () async {
      final calls = <String>[];
      final mock = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        return http.Response(
          jsonEncode({'error': 'not found'}),
          404,
          headers: {'content-type': 'application/json'},
        );
      });
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok',
        httpClient: mock,
      );

      final status = await client.fetchHubBotLocalDecisionStatus();

      expect(status.available, isFalse);
      expect(status.runtimeInstalled, isFalse);
      expect(status.ollamaInstalled, isFalse);
      expect(status.provider, 'local-ollama');
      // Provider-specific allowlist still drives the install choices.
      expect(status.models, hasLength(6));
      expect(status.models.first.id, 'tev1:0.8b');
      // The `/api` retry is preserved for the provider-scoped route.
      expect(calls, [
        'GET /hubbot/decision/local-status',
        'GET /api/hubbot/decision/local-status',
      ]);
    });

    test('local-status GET sends the requested provider', () async {
      final requests = <http.Request>[];
      final mock = MockClient((req) async {
        requests.add(req);
        return http.Response(
          jsonEncode({
            'ok': true,
            'provider': 'local-ollaya',
            'runtime': 'ollaya',
            'runtime_installed': true,
            'runtime_running': true,
            'installed_models': ['largha:latest'],
            'recommended_models': const <Map<String, dynamic>>[],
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

      final status = await client.fetchHubBotLocalDecisionStatus(
        provider: 'local-ollaya',
      );

      final req = requests.single;
      expect(req.method, 'GET');
      expect(req.url.path, '/hubbot/decision/local-status');
      expect(req.url.queryParameters['provider'], 'local-ollaya');
      expect(status.provider, 'local-ollaya');
      expect(status.runtime, 'ollaya');
      expect(status.runtimeRunning, isTrue);
      // Ollaya's own six-model allowlist is the fallback, with `largha:latest`
      // folded onto the bare `largha` id.
      expect(status.models, hasLength(6));
      expect(
        status.models.firstWhere((m) => m.id == 'largha').installed,
        isTrue,
      );
    });

    test('local-install POST sends provider + confirmed: true', () async {
      final requests = <http.Request>[];
      final mock = MockClient((req) async {
        requests.add(req);
        return http.Response(
          jsonEncode({
            'ok': true,
            'provider': 'local-ollaya',
            'runtime': 'ollaya',
            'status': 'running',
            'model': 'laya:multilingual',
            'active_install': {
              'provider': 'local-ollaya',
              'model': 'laya:multilingual',
              'status': 'running',
              'message': '설치를 시작했습니다.',
            },
          }),
          202,
          headers: {'content-type': 'application/json'},
        );
      });
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok',
        httpClient: mock,
      );

      final status = await client.installHubBotLocalDecisionModel(
        ' laya:multilingual ',
        confirmed: true,
        provider: 'local-ollaya',
      );

      expect(status.isInstalling, isTrue);
      expect(status.provider, 'local-ollaya');
      expect(status.activeInstallModel, 'laya:multilingual');
      final req = requests.single;
      expect(req.method, 'POST');
      expect(req.url.path, '/hubbot/decision/local-install');
      expect(req.body, isNotEmpty);
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      expect(body['provider'], 'local-ollaya');
      expect(body['model'], 'laya:multilingual');
      expect(body['confirmed'], isTrue);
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
      // Header diet: HubBot settings now lives inside the single ⋮ overflow menu.
      await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('chat-hubbot-settings-btn')),
        findsOneWidget,
      );
      // Close the menu again before exercising the quick-choice reply flow.
      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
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

  group('HubBotSettingsSheet decision model card', () {
    Future<void> pumpSheet(
      WidgetTester tester,
      HubController controller, {
      Size size = const Size(360, 640),
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: MediaQuery(
            data: MediaQueryData(
              size: size,
              textScaler: const TextScaler.linear(1.3),
            ),
            child: Scaffold(body: HubBotSettingsSheet(controller: controller)),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(find.text('운영 옵션').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
    }

    testWidgets('3-stage selector + stats banner stay overflow-free at '
        '360x640 @ 1.3x', (tester) async {
      final fake = _FakeHub(configPayload: _decisionConfigPayload());
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await pumpSheet(tester, controller);

      expect(find.byKey(const ValueKey('hubbot-pane-options')), findsOneWidget);
      expect(find.byKey(const ValueKey('hubbot-decision-card')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('hubbot-decision-mode-selector')),
        findsOneWidget,
      );
      for (final mode in ['off', 'shadow', 'on']) {
        expect(
          find.byKey(ValueKey('hubbot-decision-mode-$mode')),
          findsOneWidget,
        );
      }

      // Observed telemetry banner (decision_stats.total_calls == 42).
      final banner = find.byKey(
        const ValueKey('hubbot-decision-stats-banner'),
      );
      expect(banner, findsOneWidget);
      await tester.ensureVisible(banner);
      await tester.pump();
      expect(find.textContaining('호출 42'), findsOneWidget);
      expect(find.textContaining('즉시 응답 27'), findsOneWidget);
      expect(find.textContaining('평균 118ms'), findsOneWidget);
      expect(find.textContaining('절감 토큰'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Provider form is revealed because decision_mode == shadow.
      expect(
        find.byKey(const ValueKey('hubbot-decision-provider-dropdown')),
        findsOneWidget,
      );
      final decisionDropdown = find.byKey(
        const ValueKey('hubbot-decision-provider-dropdown'),
      );
      expect(decisionDropdown, findsOneWidget);
      // `isExpanded: true` is what prevents horizontal overflow of long provider
      // labels at 360x640 @ 1.3x.
      expect(
        tester
            .widget<DropdownButton<String>>(
              find.descendant(
                of: decisionDropdown,
                matching: find.byType(DropdownButton<String>),
              ),
            )
            .isExpanded,
        isTrue,
      );
      expect(
        find.byKey(const ValueKey('hubbot-decision-model-field')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hubbot-decision-api-key-field')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hubbot-decision-test-btn')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('off mode hides the provider form and omits the stats banner '
        'on older hubs', (tester) async {
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await pumpSheet(tester, controller);

      expect(find.byKey(const ValueKey('hubbot-decision-card')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('hubbot-decision-stats-banner')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('hubbot-decision-provider-dropdown')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('shadow/on mode + provider selection saves decision_mode, '
        'decision_enabled and decision_provider', (tester) async {
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await pumpSheet(tester, controller);

      // 1) 관찰(shadow) + TypeSafe Jev.
      final shadowChip = find.byKey(
        const ValueKey('hubbot-decision-mode-shadow'),
      );
      await tester.ensureVisible(shadowChip);
      await tester.pump();
      await tester.tap(shadowChip);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final dropdown = find.byKey(
        const ValueKey('hubbot-decision-provider-dropdown'),
      );
      expect(dropdown, findsOneWidget);
      await tester.ensureVisible(dropdown);
      await tester.pump();
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      expect(find.text('TypeSafe Jev'), findsWidgets);
      expect(find.text('Google Gemini Decision 1'), findsWidgets);

      await tester.tap(find.text('TypeSafe Jev').last);
      await tester.pumpAndSettle();

      var saveBtn = find.byKey(const ValueKey('hubbot-save-btn'));
      await tester.ensureVisible(saveBtn);
      await tester.pump();
      await tester.tap(saveBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(fake.configPuts, hasLength(1));
      var put = fake.configPuts.last;
      expect(put['decision_mode'], 'shadow');
      expect(put['decision_enabled'], isTrue);
      expect(put['decision_provider'], 'jev-openrouter');
      expect(put['decision_model'], 'typesafe/jev-1.14');
      expect(put['decision_confidence_threshold'], isA<num>());

      // 2) 적용(on) + Google Gemini Decision 1.
      final onChip = find.byKey(const ValueKey('hubbot-decision-mode-on'));
      await tester.ensureVisible(onChip);
      await tester.pump();
      await tester.tap(onChip);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      await tester.ensureVisible(dropdown);
      await tester.pump();
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Google Gemini Decision 1').last);
      await tester.pumpAndSettle();

      saveBtn = find.byKey(const ValueKey('hubbot-save-btn'));
      await tester.ensureVisible(saveBtn);
      await tester.pump();
      await tester.tap(saveBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(fake.configPuts, hasLength(2));
      put = fake.configPuts.last;
      expect(put['decision_mode'], 'on');
      expect(put['decision_enabled'], isTrue);
      expect(put['decision_provider'], 'google-decision');
      expect(put['decision_model'], 'gemini-decision-1');
      expect(tester.takeException(), isNull);
    });

    testWidgets('디시전 테스트 sends the unsaved decision override', (
      tester,
    ) async {
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await pumpSheet(tester, controller);

      final shadowChip = find.byKey(
        const ValueKey('hubbot-decision-mode-shadow'),
      );
      await tester.ensureVisible(shadowChip);
      await tester.pump();
      await tester.tap(shadowChip);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      await tester.enterText(
        find.byKey(const ValueKey('hubbot-decision-model-field')),
        'typesafe/jev-1.14',
      );
      await tester.pump();

      final testBtn = find.byKey(
        const ValueKey('hubbot-decision-test-btn'),
      );
      await tester.ensureVisible(testBtn);
      await tester.pump();
      await tester.tap(testBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      final decisionReqs = fake.requests
          .where(
            (r) =>
                r.method == 'POST' && r.url.path == '/hubbot/decision/test',
          )
          .toList();
      expect(decisionReqs, hasLength(1));
      final body = jsonDecode(decisionReqs.single.body) as Map<String, dynamic>;
      // The fallback catalog renders `jev-typesafe` first, so an untouched
      // provider dropdown sends that canonical default.
      expect(body['decision_provider'], 'jev-typesafe');
      expect(body['decision_model'], 'typesafe/jev-1.14');
      expect(find.byKey(const ValueKey('hubbot-feedback')), findsOneWidget);
      expect(find.textContaining('디시전 테스트 성공'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    /// Shared approval-gate walkthrough for both local System-1 runtimes.
    Future<void> runLocalInstallGate(
      WidgetTester tester,
      _FakeHub fake,
      HubController controller, {
      required String providerLabel,
      required String providerId,
      required String runtimeName,
      required String model,
    }) async {
      await pumpSheet(tester, controller);

      final onChip = find.byKey(const ValueKey('hubbot-decision-mode-on'));
      await tester.ensureVisible(onChip);
      await tester.pump();
      await tester.tap(onChip);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final dropdown = find.byKey(
        const ValueKey('hubbot-decision-provider-dropdown'),
      );
      await tester.ensureVisible(dropdown);
      await tester.pump();
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text(providerLabel).last);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('hubbot-decision-local-card')),
        findsOneWidget,
      );
      expect(find.text('로컬 $runtimeName 모델'), findsOneWidget);
      expect(find.text('$runtimeName 실행 중'), findsOneWidget);
      expect(find.byKey(const ValueKey('hubbot-decision-local-status')),
          findsOneWidget);
      // The status probe must be provider-scoped.
      final statusReqs = fake.requests.where(
        (r) =>
            r.method == 'GET' &&
            r.url.path == '/hubbot/decision/local-status',
      );
      expect(statusReqs, isNotEmpty);
      expect(
        statusReqs.last.url.queryParameters['provider'],
        providerId,
      );

      Iterable<http.Request> installRequests() => fake.requests.where(
            (r) =>
                r.method == 'POST' &&
                r.url.path == '/hubbot/decision/local-install',
          );

      final installBtn = find.byKey(
        ValueKey('hubbot-decision-install-$model'),
      );
      expect(installBtn, findsOneWidget);
      await tester.ensureVisible(installBtn);
      await tester.pump();
      await tester.tap(installBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      // Mandatory approval dialog; nothing installed yet.
      final dialog = find.byKey(
        const ValueKey('hubbot-decision-install-confirm-dialog'),
      );
      expect(dialog, findsOneWidget);
      expect(find.textContaining(model), findsWidgets);
      expect(find.textContaining('다운로드 용량'), findsWidgets);
      expect(installRequests(), isEmpty);

      // Cancelling sends zero install requests.
      await tester.tap(
        find.byKey(const ValueKey('hubbot-decision-install-cancel')),
      );
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(installRequests(), isEmpty);

      // Confirming sends exactly one POST with provider + confirmed: true.
      await tester.tap(installBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(dialog, findsOneWidget);
      expect(installRequests(), isEmpty);

      await tester.tap(
        find.byKey(const ValueKey('hubbot-decision-install-confirm')),
      );
      await tester.pumpAndSettle();

      final installs = installRequests().toList();
      expect(installs, hasLength(1));
      final body = jsonDecode(installs.single.body) as Map<String, dynamic>;
      expect(body['provider'], providerId);
      expect(body['model'], model);
      expect(body['confirmed'], isTrue);
      expect(tester.takeException(), isNull);
    }

    testWidgets('local Ollaya (System-1) install requires explicit dialog '
        'approval', (tester) async {
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await runLocalInstallGate(
        tester,
        fake,
        controller,
        providerLabel: '로컬 Ollaya (System-1)',
        providerId: 'local-ollaya',
        runtimeName: 'Ollaya',
        model: 'laya:multilingual',
      );

      // `largha` only exists as `largha:latest`, so it must render installed
      // and expose no install action.
      expect(
        find.byKey(const ValueKey('hubbot-decision-install-largha')),
        findsNothing,
      );
      expect(find.text('설치됨'), findsWidgets);
    });

    testWidgets('local Ollama (/v1/systemone) install requires explicit dialog '
        'approval', (tester) async {
      final fake = _FakeHub();
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await runLocalInstallGate(
        tester,
        fake,
        controller,
        providerLabel: '로컬 Ollama (/v1/systemone)',
        providerId: 'local-ollama',
        runtimeName: 'Ollama',
        model: 'tev1:0.8b',
      );

      // `nimble` only exists as `nimble:latest`, so it must render installed.
      expect(
        find.byKey(const ValueKey('hubbot-decision-install-nimble')),
        findsNothing,
      );
      expect(find.text('설치됨'), findsWidgets);
    });
  });
}
