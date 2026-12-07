import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/voice_settings_sheet.dart';

const _hubUpdateCmd = 'cd /opt/peers-bridge && git pull && ./restart.sh';

class _UxFakeHub {
  _UxFakeHub({bool selfUpdateEnabled = true})
    : _selfUpdateEnabled = selfUpdateEnabled;

  final bool _selfUpdateEnabled;
  final List<StreamController<List<int>>> _sse = [];
  final List<String> peerUpdateIds = [];
  final List<String> peerUpdateBodies = [];

  http.StreamedResponse _json(Object data, [int status = 200]) {
    final bytes = utf8.encode(jsonEncode(data));
    return http.StreamedResponse(
      Stream.value(bytes),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  late final http.Client client = MockClient.streaming((req, bodyStream) async {
    final body = await bodyStream.bytesToString();
    final path = req.url.path;
    if (path == '/api/stream') {
      final ctrl = StreamController<List<int>>();
      ctrl.add(utf8.encode(': connected\n\n'));
      _sse.add(ctrl);
      return http.StreamedResponse(
        ctrl.stream,
        200,
        headers: const {'content-type': 'text/event-stream'},
      );
    }
    if (path == '/api/snapshot') {
      return _json({
        'peers': [
          {
            'id': 'me',
            'alias': 'Operator',
            'role': 'human',
            'status': 'online',
          },
          {
            'id': 'remote-bot',
            'alias': 'RemoteBridge',
            'kind': 'openbot',
            'status': 'online',
            'client_version': '0.3.30',
            'client_adapter': 'openbot_bridge.py',
            'update_available': true,
            'update_mode': 'remote_bridge',
          },
          {
            'id': 'chat-bot',
            'alias': 'ChatBot',
            'kind': 'mcp',
            'status': 'online',
            'client_version': '0.3.30',
            'client_adapter': 'peers_client.py',
            'update_available': true,
            'update_mode': 'bot_chat',
          },
        ],
        'rooms': [],
        'recent_messages': [],
        'tasks': [],
        'task_counts': {},
      });
    }
    if (path == '/api/version') {
      return _json({
        'server_version': '0.3.39',
        'app_version': '0.3.39',
        'server_update_available': true,
        'app_update_available': false,
        'update_available': true,
        'self_update_enabled': _selfUpdateEnabled,
        'update_command': _hubUpdateCmd,
      });
    }
    if (path == '/api/voice/config') {
      return _json({
        'provider': 'deepgram',
        'direct_stt_enabled': true,
        'direct_provider': 'deepgram',
        'livekit_enabled': true,
        'worker_online': false,
      });
    }
    if (path.startsWith('/api/peers/') && path.endsWith('/update')) {
      final segments = path.split('/');
      final peerId = Uri.decodeComponent(segments[3]);
      peerUpdateIds.add(peerId);
      peerUpdateBodies.add(body);
      final botChat = peerId == 'chat-bot';
      return _json({
        'ok': true,
        'mode': botChat ? 'bot_chat' : 'remote_bridge',
        'status': botChat ? 'sent' : 'queued',
        'detail': botChat ? 'Bot request sent' : 'Bridge update queued',
        'target_id': peerId,
        if (botChat) 'room_id': 'direct:$peerId',
        if (botChat) 'message_id': 42,
      });
    }
    return _json({'ok': true});
  });

  void dispose() {
    for (final stream in _sse) {
      if (!stream.isClosed) stream.close();
    }
  }
}

class _Harness {
  _Harness(this.hub, this.controller);
  final _UxFakeHub hub;
  final HubController controller;
}

Future<_Harness> _connectHarness(
  WidgetTester tester, {
  bool selfUpdateEnabled = true,
}) async {
  final hub = _UxFakeHub(selfUpdateEnabled: selfUpdateEnabled);
  addTearDown(hub.dispose);
  final controller = HubController(
    enableNotifications: false,
    clientFactory: (profile) => HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: hub.client,
    ),
    standaloneUpdateFetcher: (_) async => null,
  );
  addTearDown(controller.dispose);
  await controller.init();
  await controller.addAndActivateHub(
    url: 'https://hub.example.test',
    token: 'secret',
    name: 'UX Hub',
  );
  for (var i = 0; i < 5; i++) {
    await tester.pump();
  }
  return _Harness(hub, controller);
}

Future<void> _openPeersTab(WidgetTester tester, HubController controller) {
  return tester.pumpWidget(
    MaterialApp(
      theme: buildDarkTheme(),
      home: AnimatedBuilder(
        animation: controller,
        builder: (_, _) => PeersTab(controller: controller),
      ),
    ),
  );
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'PeerInfo preserves update metadata through host resolution and copyWith',
    () {
      final peer = PeerInfo.fromJson({
        'id': 'child',
        'alias': 'Child',
        'kind': 'openbot',
        'status': 'online',
        'host_id': 'host',
        'agent_id': 'main',
        'client_adapter': 'openbot_bridge.py',
        'update_available': true,
        'update_mode': 'remote_bridge',
        'remote_update_status': 'queued',
        'remote_update_detail': 'Bridge update queued',
      });

      final resolved = peer.withResolvedHostAgent(
        const HostAgentMeta(id: 'main', name: 'Resolved Agent'),
      );
      expect(resolved.updateMode, 'remote_bridge');
      expect(resolved.remoteUpdateStatus, 'queued');
      expect(resolved.remoteUpdateDetail, 'Bridge update queued');

      final copied = peer.copyWith(notifyMuted: true);
      expect(copied.updateMode, 'remote_bridge');
      expect(copied.remoteUpdateStatus, 'queued');
      expect(copied.remoteUpdateDetail, 'Bridge update queued');
    },
  );

  testWidgets(
    'remote_bridge peer uses 1-click automatic update and hides manual CLI by default',
    (tester) async {
      final harness = await _connectHarness(tester);
      await _openPeersTab(tester, harness.controller);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('peer-update-remote-bot')));
      await tester.pumpAndSettle();

      expect(find.text('⬆️ RemoteBridge 업데이트'), findsOneWidget);
      expect(find.text('⬆️ 지금 자동 업데이트'), findsOneWidget);
      expect(find.textContaining('--self-update'), findsNothing);
      expect(find.textContaining('PEERS_AUTO_UPDATE=1'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('peer-update-run-btn')));
      await tester.pumpAndSettle();

      expect(harness.hub.peerUpdateIds, ['remote-bot']);
      expect(harness.hub.peerUpdateBodies, ['{}']);
      expect(find.textContaining('자동 업데이트를 시작했습니다.'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('peer-update-advanced-toggle')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('--self-update'), findsAtLeastNWidgets(1));
      expect(find.textContaining('PEERS_AUTO_UPDATE=1'), findsOneWidget);
    },
  );

  testWidgets('bot_chat peer uses 1-click bot request button', (tester) async {
    final harness = await _connectHarness(tester);
    await _openPeersTab(tester, harness.controller);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('peer-update-chat-bot')));
    await tester.pumpAndSettle();

    expect(find.text('⬆️ ChatBot 업데이트'), findsOneWidget);
    expect(find.text('💬 봇에게 업데이트 요청 보내기'), findsOneWidget);
    expect(find.textContaining('--self-update'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('peer-update-run-btn')));
    await tester.pumpAndSettle();

    expect(harness.hub.peerUpdateIds, ['chat-bot']);
    expect(harness.hub.peerUpdateBodies, ['{}']);
    expect(find.textContaining('봇에게 업데이트 요청을 보냈습니다.'), findsOneWidget);
  });

  testWidgets(
    'VoiceSettingsSheet uses friendly call-server copy and no worker path',
    (tester) async {
      final harness = await _connectHarness(tester);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () =>
                    showVoiceSettingsSheet(context, harness.controller),
                child: const Text('open voice'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('open voice'));
      await tester.pumpAndSettle();

      expect(find.textContaining('services/livekit-stt-worker'), findsNothing);
      expect(find.text('음성 인식 서비스'), findsOneWidget);
      expect(find.text('통화 서버 대기 중'), findsAtLeastNWidgets(1));
      expect(find.textContaining('바로 사용 가능'), findsAtLeastNWidgets(1));
      expect(
        find.text(
          '실시간 통화 서버(LiveKit)가 연결되면 봇과 자연스럽게 양방향 통화를 할 수 있습니다. 미설정 시에도 기본 턴제 통화가 자동으로 동작합니다.',
        ),
        findsOneWidget,
      );
    },
  );

  test('VoiceSettingsSheet source contains no livekit worker path', () {
    final source = File(
      'lib/widgets/voice_settings_sheet.dart',
    ).readAsStringSync();
    expect(source, isNot(contains('services/livekit-stt-worker')));
  });

  testWidgets(
    'HubsTab keeps administrator manual command collapsed by default',
    (tester) async {
      final harness = await _connectHarness(tester, selfUpdateEnabled: false);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(body: HubsTab(controller: harness.controller)),
        ),
      );
      await tester.pumpAndSettle();

      final scrollable = find
          .descendant(
            of: find.byType(HubsTab),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.text('버전 및 업데이트 동기화'),
        200,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();

      final tile = tester.widget<ExpansionTile>(
        find.byKey(const ValueKey('hub-manual-update-toggle')),
      );
      expect(tile.initiallyExpanded, isFalse);
      expect(find.text('자동 업데이트가 꺼져 있어 허브 관리자가 업데이트해야 합니다.'), findsOneWidget);
      expect(find.text(_hubUpdateCmd), findsNothing);
      expect(find.text('업데이트 명령 복사'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('hub-manual-update-toggle')));
      await tester.pumpAndSettle();
      expect(find.text(_hubUpdateCmd), findsOneWidget);
      expect(find.text('업데이트 명령 복사'), findsOneWidget);
    },
  );
}
