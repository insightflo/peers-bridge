import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _FakeCliGuideHub {
  final List<StreamController<List<int>>> _sse = [];

  http.StreamedResponse _jsonResp(Object data) {
    final bytes = utf8.encode(jsonEncode(data));
    return http.StreamedResponse(
      Stream.value(bytes),
      200,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient.streaming((req, bodyStream) async {
      await bodyStream.drain<void>();
      final path = req.url.path;
      if (path.endsWith('/api/stream')) {
        final ctrl = StreamController<List<int>>();
        _sse.add(ctrl);
        return http.StreamedResponse(
          ctrl.stream,
          200,
          headers: const {'content-type': 'text/event-stream'},
        );
      }
      if (path.endsWith('/api/snapshot')) {
        return _jsonResp({
          'peers': [
            {
              'id': 'operator',
              'alias': 'Operator',
              'role': 'human',
              'status': 'online',
            },
            {
              'id': 'cli-guide',
              'alias': 'CLI Guide Bot',
              'role': 'mcp',
              'kind': 'mcp',
              'status': 'online',
            },
          ],
          'rooms': [],
          'recent_messages': [],
          'tasks': [],
          'task_counts': {},
        });
      }
      if (path.endsWith('/api/version')) {
        return _jsonResp({
          'server_version': kAppVersion,
          'app_version': kAppVersion,
          'update_available': false,
        });
      }
      if (path.endsWith('/api/voice/config')) {
        return _jsonResp({'livekit_enabled': false});
      }
      return _jsonResp({'ok': true});
    });
    return HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: mock,
    );
  }

  void dispose() {
    for (final stream in _sse) {
      if (!stream.isClosed) stream.close();
    }
    _sse.clear();
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'peers and peers-* adapters derive remote bridge update mode and manual update command',
    () {
      for (final adapter in ['peers', 'peers-linux-arm64']) {
        final peer = PeerInfo(
          id: 'go-peer-$adapter',
          status: 'online',
          clientAdapter: adapter,
        );

        expect(peer.updateMode, 'remote_bridge');
        expect(peer.manualUpdateCommand, 'peers self-update');
        expect(peer.adapterUpdateCommand, peer.manualUpdateCommand);
      }
    },
  );

  test(
    'cli_bridge.py keeps remote bridge update mode and legacy manual update command',
    () {
      const peer = PeerInfo(
        id: 'cli-bot',
        status: 'online',
        clientAdapter: 'cli_bridge.py',
      );

      expect(peer.updateMode, 'remote_bridge');
      expect(peer.manualUpdateCommand, 'python3 cli_bridge.py --self-update');
      expect(peer.adapterUpdateCommand, peer.manualUpdateCommand);
    },
  );

  testWidgets(
    'CLI bot connect guide renders KO labels, chips, token-safe launcher, and Claude MCP command',
    (tester) async {
      tester.view.physicalSize = const Size(520, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final copies = _installClipboardSpy(tester);

      await _pumpPeersTab(tester, token: 'strong-secret-99');
      await _openConnectSheet(tester);

      expect(find.text('🤖 코딩 CLI 봇 에이전트 연결 (상시 자동응답)'), findsOneWidget);
      expect(find.text('CLI 봇 실행 명령 복사'), findsOneWidget);
      expect(find.text('Claude MCP 명령 복사'), findsOneWidget);
      for (final label in [
        'Auto',
        'Claude',
        'Codex',
        'Gemini',
        'agy',
        'Pi',
        'OpenCode',
      ]) {
        expect(find.text(label), findsOneWidget);
      }

      expect(_cliLauncherText(tester), contains('--cli auto'));
      await tester.tap(find.byKey(const ValueKey('connect-cli-chip-codex')));
      await tester.pumpAndSettle();

      final launcher = _cliLauncherText(tester);
      expect(launcher, contains('--cli codex'));
      expect(launcher, isNot(contains('--cli auto')));
      expect(launcher, contains('cat > ~/.peers-bridge/hub.env'));
      expect(launcher, contains('chmod 600 ~/.peers-bridge/hub.env'));
      expect(
        launcher,
        contains('CLAUDE_PEERS_BROKER_URL=https://hub.example.test'),
      );
      expect(launcher, contains('CLAUDE_PEERS_BROKER_AUTH=strong-secret-99'));
      expect(
        launcher,
        contains(
          'https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.sh | sh',
        ),
      );
      expect(launcher, contains('connect --env-file ~/.peers-bridge/hub.env --cli codex'));
      expect(launcher, contains("--name 'CLI Guide Bot'"));
      expect(launcher, contains('--setup-mcp'));
      expect(launcher, contains('PEERS_BIN="\$(command -v peers || echo "\$HOME/.local/bin/peers")"'));
      expect(launcher, isNot(contains('/api/bundle/cli_bridge.py')));
      expect(launcher, isNot(contains('python3 -')));
      expect(launcher, isNot(contains('curl -H')));
      expect(launcher, isNot(contains('--header')));
      expect(launcher, isNot(contains('curl -H "Authorization:')));
      final withoutHubEnvToken = launcher.replaceAll(
        'CLAUDE_PEERS_BROKER_AUTH=strong-secret-99',
        '',
      );
      expect(withoutHubEnvToken, isNot(contains('strong-secret-99')));

      await _tapCopyButton(tester, const ValueKey('connect-cli-bot-copy-btn'));
      expect(copies.last, launcher);

      await _tapCopyButton(
        tester,
        const ValueKey('connect-claude-mcp-copy-btn'),
      );
      expect(
        copies.last,
        'claude mcp add --scope user --transport http peers-bridge '
        '"https://hub.example.test/mcp?peer=cli-guide" '
        "--header 'Authorization: Bearer strong-secret-99'",
      );
    },
  );

  testWidgets(
    'no-auth hub omits broker auth and Authorization header flags from CLI and Claude snippets',
    (tester) async {
      tester.view.physicalSize = const Size(520, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final copies = _installClipboardSpy(tester);

      await _pumpPeersTab(tester, token: '');
      await _openConnectSheet(tester);

      final launcher = _cliLauncherText(tester);
      expect(launcher, contains('CLAUDE_PEERS_BROKER_URL='));
      expect(launcher, contains("mkdir -p ~/.peers-bridge &&\n"));
      expect(launcher, contains("chmod 600 ~/.peers-bridge/hub.env &&\n"));
      expect(launcher, contains("cat > ~/.peers-bridge/hub.env <<'EOF' &&\n"));
      expect(
        launcher,
        contains(
          'curl -fsSL https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.sh | sh &&\n',
        ),
      );
      expect(launcher, contains('PEERS_BIN="\$(command -v peers || echo "\$HOME/.local/bin/peers")"'));
      expect(launcher, contains('connect --env-file ~/.peers-bridge/hub.env --cli'));
      expect(launcher, isNot(contains('curl -H')));
      expect(launcher, isNot(contains('--header')));
      final envMarker = "<<'EOF' &&\n";
      final envStart = launcher.indexOf(envMarker) + envMarker.length;
      final envEnd = launcher.indexOf('\nEOF', envStart);
      final hubEnv = launcher.substring(envStart, envEnd);
      expect(hubEnv, isNot(contains('CLAUDE_PEERS_BROKER_AUTH')));
      expect(launcher, isNot(contains('<HUB_TOKEN>')));
      expect(launcher, isNot(contains('curl -H "Authorization:')));
      expect(launcher, isNot(contains('--header "Authorization:')));

      await _tapCopyButton(tester, const ValueKey('connect-cli-bot-copy-btn'));
      expect(copies.last, launcher);

      await _tapCopyButton(
        tester,
        const ValueKey('connect-claude-mcp-copy-btn'),
      );
      expect(copies.last, contains('--scope user'));
      expect(copies.last, isNot(contains('--header')));
      expect(copies.last, isNot(contains('Bearer ')));
      expect(
        copies.last,
        'claude mcp add --scope user --transport http peers-bridge '
        '"https://hub.example.test/mcp?peer=cli-guide"',
      );
    },
  );

  testWidgets('CLI bot connect guide renders English labels', (tester) async {
    tester.view.physicalSize = const Size(520, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _pumpPeersTab(tester, token: '', language: AppLanguage.en);
    await _openConnectSheet(tester);

    expect(
      find.text('🤖 Connect a Coding CLI Bot Agent (Always-on Auto-reply)'),
      findsOneWidget,
    );
    expect(find.text('Copy CLI Bot Launcher'), findsOneWidget);
    expect(find.text('Copy Claude MCP Command'), findsOneWidget);
    expect(find.text('🤖 코딩 CLI 봇 에이전트 연결 (상시 자동응답)'), findsNothing);
  });

  testWidgets(
    'strips leading Bearer prefix from saved hub token without Bearer Bearer doubling',
    (tester) async {
      tester.view.physicalSize = const Size(520, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final copies = _installClipboardSpy(tester);

      await _pumpPeersTab(tester, token: 'Bearer strong-secret-99');
      await _openConnectSheet(tester);

      final launcher = _cliLauncherText(tester);
      expect(launcher, contains('CLAUDE_PEERS_BROKER_AUTH=strong-secret-99'));
      expect(launcher, isNot(contains('CLAUDE_PEERS_BROKER_AUTH=Bearer ')));
      expect(launcher, isNot(contains('Bearer Bearer')));

      await _tapCopyButton(
        tester,
        const ValueKey('connect-claude-mcp-copy-btn'),
      );
      expect(
        copies.last,
        'claude mcp add --scope user --transport http peers-bridge '
        '"https://hub.example.test/mcp?peer=cli-guide" '
        "--header 'Authorization: Bearer strong-secret-99'",
      );
      expect(copies.last, isNot(contains('Bearer Bearer')));
    },
  );
}

List<String> _installClipboardSpy(WidgetTester tester) {
  final copies = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments as Map<dynamic, dynamic>;
        copies.add(args['text']?.toString() ?? '');
      }
      return null;
    },
  );
  addTearDown(() {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
  });
  return copies;
}

Future<HubController> _pumpPeersTab(
  WidgetTester tester, {
  required String token,
  AppLanguage language = AppLanguage.ko,
}) async {
  final fake = _FakeCliGuideHub();
  addTearDown(fake.dispose);
  final controller = HubController(
    enableNotifications: false,
    clientFactory: fake.buildClient,
    standaloneUpdateFetcher: (_) async => null,
    defaultLanguage: language,
  );
  addTearDown(controller.dispose);
  await controller.init();
  await controller.addAndActivateHub(
    url: 'https://hub.example.test',
    token: token,
    name: 'CLI Guide Hub',
  );

  await tester.pumpWidget(
    MaterialApp(
      theme: buildDarkTheme(),
      home: AnimatedBuilder(
        animation: controller,
        builder: (_, _) => PeersTab(controller: controller),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return controller;
}

Future<void> _openConnectSheet(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('peer-mcp-cli-guide')));
  await tester.pumpAndSettle();
}

String _cliLauncherText(WidgetTester tester) {
  final widget = tester.widget<SelectableText>(
    find.byKey(const ValueKey('connect-cli-bot-command')),
  );
  return widget.data!;
}

Future<void> _tapCopyButton(WidgetTester tester, ValueKey<String> key) async {
  final button = find.byKey(key);
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pump();
}
