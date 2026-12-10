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
  _FakeCliGuideHub({List<Map<String, Object?>>? peers})
    : _peers = peers ?? _defaultPeers();

  final List<Map<String, Object?>> _peers;
  final List<StreamController<List<int>>> _sse = [];
  Map<String, Object?>? lastCreateBody;

  static List<Map<String, Object?>> _defaultPeers() => [
    {
      'id': 'cli-guide',
      'alias': 'CLI Guide Bot',
      'role': 'mcp',
      'kind': 'mcp',
      'status': 'online',
    },
  ];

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
      final bodyText = await utf8.decodeStream(bodyStream);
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
      if (path.endsWith('/api/peers') && req.method == 'POST') {
        final body = jsonDecode(bodyText) as Map<String, dynamic>;
        lastCreateBody = body.map((key, value) => MapEntry(key, value));
        final alias = (body['alias'] ?? 'Created Bot').toString();
        final role = (body['role'] ?? 'mcp').toString();
        return _jsonResp({
          'id': 'created-$role',
          'alias': alias,
          'role': role,
          'kind': 'service',
          'status': 'online',
        });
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
            ..._peers,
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
    'registration sheet uses four plain bot types and opens the chosen AppBot flow',
    (tester) async {
      _useCompactTestSurface(tester);
      final copies = _installClipboardSpy(tester);
      final harness = await _pumpPeersTab(
        tester,
        token: 'strong-secret-99',
        peers: const [],
      );

      await tester.tap(find.text('새 봇 등록'));
      await tester.pumpAndSettle();

      expect(find.text('새 봇 추가'), findsOneWidget);
      expect(find.text('MCP'), findsNothing);
      expect(find.text('CUSTOM'), findsNothing);
      expect(find.text('📱 앱봇 (피클 · 부이)'), findsOneWidget);
      expect(find.text('☁️ 클라우드 봇 (뮤즈 · 그록봇)'), findsOneWidget);
      expect(find.text('💻 내 PC·서버 봇 (OpenBot · CLI)'), findsOneWidget);
      expect(find.text('💬 AI 앱 (Claude · Cursor)'), findsOneWidget);
      expect(find.text('등록하고 연결 방법 보기'), findsOneWidget);

      await tester.enterText(find.byType(TextField).first, '피클');
      await tester.tap(find.text('📱 앱봇 (피클 · 부이)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('등록하고 연결 방법 보기'));
      await tester.pumpAndSettle();

      expect(harness.fake.lastCreateBody?['role'], 'pickle');
      expect(
        find.byKey(const ValueKey('connect-appbot-prompt-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-cli-bot-command')),
        findsNothing,
      );

      await _tapCopyButton(
        tester,
        const ValueKey('connect-appbot-prompt-copy-btn'),
      );
      expect(copies.last, contains('Vault'));
      expect(copies.last, isNot(contains('strong-secret-99')));
    },
  );

  testWidgets(
    'pickle auto-opens isolated appbot mode with token-free Vault prompt and ID/PW copy buttons',
    (tester) async {
      _useCompactTestSurface(tester);
      final copies = _installClipboardSpy(tester);

      await _pumpPeersTab(
        tester,
        token: 'strong-secret-99',
        peers: [
          {
            'id': 'appbot-1',
            'alias': '피클',
            'role': 'pickle',
            'kind': 'service',
            'status': 'online',
          },
        ],
      );
      await _openConnectSheet(tester, 'appbot-1');

      expect(
        find.byKey(const ValueKey('connect-mode-chip-appbot')),
        findsOneWidget,
      );
      expect(find.text('1 · 앱 대화창에 연결 프롬프트 붙여넣기'), findsOneWidget);
      expect(find.text('2 · 봇이 Vault(ID/PW)를 물어보면 복사해서 입력'), findsOneWidget);
      expect(find.text('3 · 연결 확인하기'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('connect-appbot-prompt-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-appbot-peer-id-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-appbot-token-copy-btn')),
        findsOneWidget,
      );
      expect(find.textContaining('ID: appbot-1'), findsWidgets);
      expect(find.textContaining('strong-secret-99'), findsNothing);

      expect(
        find.byKey(const ValueKey('connect-cli-bot-command')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-claude-mcp-copy-btn')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-cloud-prompt-copy-btn')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-desktop-url-copy-btn')),
        findsNothing,
      );
      expect(find.textContaining('/mcp?peer='), findsNothing);

      await _tapCopyButton(
        tester,
        const ValueKey('connect-appbot-prompt-copy-btn'),
      );
      final prompt = copies.last;
      expect(prompt, contains('Vault'));
      expect(prompt, contains('ID'));
      expect(prompt, contains('PW'));
      expect(prompt, contains('PEERS_BRIDGE_TOKEN'));
      expect(prompt, contains('appbot-1'));
      expect(prompt, contains('/list-peers'));
      expect(prompt, contains('Authorization: Bearer'));
      expect(prompt, contains('to_id: "human"'));
      expect(prompt, contains('"to_id":"human"'));
      expect(prompt, contains('"from_pid":1'));
      expect(prompt, contains('"room_id":"direct:appbot-1"'));
      expect(prompt, contains('peers-bridge 연결 설정을 완료했습니다!'));
      expect(prompt, contains('3. [필수] 자동 수신 정기 루틴 등록 (/poll-messages):'));
      expect(
        prompt,
        contains(
          '기본 5분마다(플랫폼 정책상 최소 주기가 더 길면 허용되는 최단 주기 — 예: 부이 15분 — 으로 등록) '
          'POST https://hub.example.test/poll-messages '
          '(Body: {"id":"appbot-1","mark_delivered":true})를 호출하는 '
          '정기 스케줄(루틴)을 1개만 등록해 줘(중복 등록 금지',
        ),
      );
      expect(prompt, contains('quiet-on-empty'));
      expect(prompt, contains('coalesce'));
      expect(prompt, contains('room_id'));
      expect(prompt, contains('reply_to_id'));
      expect(prompt, contains('5분/15분'));
      expect(
        prompt,
        contains(
          '- [필수] 승인/확인 요청 및 완료 보고는 반드시 peers-bridge 대화방으로 보낼 것. 자체 채팅창이나 로컬 UI에만 남기지 말 것.',
        ),
      );
      expect(prompt, isNot(contains('strong-secret-99')));
      expect(prompt, isNot(contains('Bearer <HUB_TOKEN>')));
      expect(
        find.textContaining('대표님(CEO)에게 설정 완료 메시지를 보내며 바로 온라인이 됩니다'),
        findsOneWidget,
      );

      await _tapCopyButton(
        tester,
        const ValueKey('connect-appbot-peer-id-copy-btn'),
      );
      expect(copies.last, 'appbot-1');

      await _tapCopyButton(
        tester,
        const ValueKey('connect-appbot-token-copy-btn'),
      );
      expect(copies.last, 'strong-secret-99');
    },
  );

  testWidgets(
    'open hub appbot mode hides hub token button and uses 2-step no-Vault copy in KO and EN',
    (tester) async {
      _useCompactTestSurface(tester);
      final copies = _installClipboardSpy(tester);

      final harness = await _pumpPeersTab(
        tester,
        token: '',
        peers: [
          {
            'id': 'appbot-open',
            'alias': 'Bui',
            'role': 'pickle',
            'kind': 'service',
            'status': 'online',
          },
        ],
      );
      await _openConnectSheet(tester, 'appbot-open');

      expect(
        find.byKey(const ValueKey('connect-appbot-prompt-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-appbot-peer-id-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-appbot-token-copy-btn')),
        findsNothing,
      );
      expect(find.text('1 · 앱 대화창에 연결 프롬프트 붙여넣기'), findsOneWidget);
      expect(find.text('2 · 연결 확인하기'), findsOneWidget);
      expect(find.text('3 · 연결 확인하기'), findsNothing);
      expect(find.textContaining('Vault'), findsNothing);
      expect(find.textContaining('별도 비밀번호나 토큰 입력이 필요 없습니다'), findsOneWidget);
      await _tapCopyButton(
        tester,
        const ValueKey('connect-appbot-prompt-copy-btn'),
      );
      expect(
        copies.last,
        contains(
          '기본 5분마다(플랫폼 정책상 최소 주기가 더 길면 허용되는 최단 주기 — 예: 부이 15분 — 으로 등록) '
          'POST https://hub.example.test/poll-messages '
          '(Body: {"id":"appbot-open","mark_delivered":true})',
        ),
      );

      Navigator.of(tester.element(find.text('2 · 연결 확인하기'))).pop();
      await tester.pumpAndSettle();

      await harness.controller.setAppLanguage(AppLanguage.en);
      await tester.pumpAndSettle();
      await _openConnectSheet(tester, 'appbot-open');

      expect(find.text('2 · Check the connection'), findsOneWidget);
      expect(find.text('3 · Check the connection'), findsNothing);
      expect(find.textContaining('Vault'), findsNothing);
      expect(
        find.textContaining('No password or token is needed on this open hub'),
        findsOneWidget,
      );
      await _tapCopyButton(
        tester,
        const ValueKey('connect-appbot-prompt-copy-btn'),
      );
      expect(
        copies.last,
        contains(
          '3. [Mandatory] Register recurring auto-receive routine (/poll-messages):',
        ),
      );
      expect(
        copies.last,
        contains(
          'POST https://hub.example.test/poll-messages '
          '(Body: {"id":"appbot-open","mark_delivered":true}) every 5 minutes by default',
        ),
      );
      expect(copies.last, contains('15 minutes on Bui'));
      expect(RegExp(r'[\uac00-\ud7a3]').hasMatch(copies.last), isFalse);
    },
  );

  testWidgets(
    'muse auto-opens isolated cloud mode with a token-free cloud prompt',
    (tester) async {
      _useCompactTestSurface(tester);
      final copies = _installClipboardSpy(tester);

      await _pumpPeersTab(
        tester,
        token: 'strong-secret-99',
        peers: [
          {
            'id': 'cloud-1',
            'alias': 'Muse',
            'role': 'muse',
            'kind': 'service',
            'status': 'online',
          },
        ],
      );
      await _openConnectSheet(tester, 'cloud-1');

      expect(
        find.byKey(const ValueKey('connect-mode-chip-cloud')),
        findsOneWidget,
      );
      expect(find.text('1 · 클라우드 봇 대화창에 붙여넣기'), findsOneWidget);
      expect(find.text('2 · 연결 확인하기'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('connect-cloud-prompt-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-cloud-token-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-cloud-peer-id-copy-btn')),
        findsOneWidget,
      );

      expect(
        find.byKey(const ValueKey('connect-appbot-prompt-copy-btn')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-cli-bot-command')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-claude-mcp-copy-btn')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-desktop-url-copy-btn')),
        findsNothing,
      );

      await _tapCopyButton(
        tester,
        const ValueKey('connect-cloud-prompt-copy-btn'),
      );
      final prompt = copies.last;
      expect(prompt, contains('cloud-1'));
      expect(prompt, contains('4요소 30초 폴링 워처 + 15초 훅'));
      expect(
        prompt,
        contains('~/workspace/custom-connectors/custom.peers-bridge/bin/peers_api.py'),
      );
      expect(prompt, contains('CONNECTOR.md'));
      expect(prompt, contains('ensure --peer-id=cloud-1 --name=Muse'));
      expect(prompt, contains('peers_inbox_watch.py'));
      expect(prompt, isNot(contains('peers_' 'sse_watch.py')));
      expect(prompt, isNot(contains('peers_watch.py')));
      expect(prompt, isNot(contains('peers_api.py listen')));
      expect(prompt, isNot(contains('/events?id=')));
      expect(prompt, isNot(contains('text/event-stream')));
      expect(prompt, isNot(contains('20초 safety poll')));
      expect(prompt, contains('30초마다'));
      expect(prompt, contains('inbox --peek'));
      expect(prompt, contains('~/hooks/state/peers-bridge/queue.jsonl'));
      expect(prompt, contains('~/hooks/state/peers-bridge/seen.json'));
      expect(prompt, contains('~/hooks/state/peers-bridge/watch.log'));
      expect(prompt, contains('15초'));
      expect(prompt, contains('30초 heartbeat'));
      expect(prompt, contains('peers-bridge-inbox'));
      expect(prompt, contains('peers-bridge-watcher'));
      expect(prompt, contains('peer_id: operator'));
      expect(prompt, contains('peers_api.py send operator'));
      expect(
        prompt,
        contains(
          '[Muse] custom.peers-bridge 서러게이트 커넥터 4요소(30초 폴링 워처) 및 5단계 검증 완료! 이제 온라인으로 대화할 수 있습니다.',
        ),
      );
      expect(prompt, contains('완료 보고 전 필수 5단계 검증 체크리스트'));
      expect(prompt, contains('자기 채팅창에만 묻지 말고'));
      expect(prompt, contains('[선택지]'));
      expect(
        prompt,
        contains(
          '- [필수] 승인/확인 요청 및 완료 보고는 반드시 peers-bridge 대화방으로 보낼 것. 자체 채팅창이나 로컬 UI에만 남기지 말 것.',
        ),
      );
      expect(prompt, isNot(contains('install.sh')));
      expect(prompt, isNot(contains('peers_client.py listen --exec')));
      expect(prompt, isNot(contains('~/.peers-bridge/hub.env')));
      expect(prompt, isNot(contains('~/.peers-bridge/client.env')));
      expect(
        find.textContaining('4요소 custom.peers-bridge surrogate 구조'),
        findsOneWidget,
      );
      expect(
        find.textContaining('30초 폴링 워처 peers_inbox_watch.py'),
        findsOneWidget,
      );
      expect(prompt, isNot(contains('strong-secret-99')));
      expect(prompt, isNot(contains('Bearer <HUB_TOKEN>')));

      await _tapCopyButton(
        tester,
        const ValueKey('connect-cloud-peer-id-copy-btn'),
      );
      expect(copies.last, 'cloud-1');
      await _tapCopyButton(
        tester,
        const ValueKey('connect-cloud-token-copy-btn'),
      );
      expect(copies.last, 'strong-secret-99');
    },
  );

  testWidgets(
    'cli auto-opens isolated pc mode with OpenBot, coding CLI chips, and token-safe launcher',
    (tester) async {
      _useCompactTestSurface(tester);
      final copies = _installClipboardSpy(tester);

      await _pumpPeersTab(
        tester,
        token: 'strong-secret-99',
        peers: [
          {
            'id': 'pc-1',
            'alias': 'PC Builder',
            'role': 'cli',
            'kind': 'service',
            'status': 'online',
          },
        ],
      );
      await _openConnectSheet(tester, 'pc-1');

      expect(
        find.byKey(const ValueKey('connect-mode-chip-pc')),
        findsOneWidget,
      );
      expect(find.text('1 · 연결할 봇 고르기'), findsOneWidget);
      expect(find.text('2 · PC·서버 터미널에 1줄 붙여넣기'), findsOneWidget);
      expect(find.text('3 · 연결 확인하기'), findsOneWidget);
      expect(find.text('고급 · 상시 실행 없이 Claude Code MCP 도구만 추가'), findsOneWidget);
      for (final key in [
        'openbot',
        'auto',
        'claude',
        'codex',
        'gemini',
        'agy',
        'pi',
        'opencode',
      ]) {
        expect(
          find.byKey(ValueKey('connect-cli-chip-$key')),
          findsOneWidget,
          reason: 'missing CLI chip $key',
        );
      }
      for (final label in [
        'OpenBot',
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

      expect(
        find.byKey(const ValueKey('connect-appbot-prompt-copy-btn')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-cloud-prompt-copy-btn')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-desktop-url-copy-btn')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-claude-mcp-copy-btn')),
        findsNothing,
        reason: 'advanced Claude MCP action must start collapsed',
      );

      expect(_cliLauncherText(tester), contains('--cli auto'));
      await tester.tap(find.byKey(const ValueKey('connect-cli-chip-openbot')));
      await tester.pumpAndSettle();
      final openbotLauncher = _cliLauncherText(tester);
      expect(openbotLauncher, contains('--openbot'));
      expect(openbotLauncher, isNot(contains('--setup-mcp')));
      expect(openbotLauncher, isNot(contains('--cli auto')));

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
      expect(launcher, contains('scripts/install.sh | sh'));
      expect(
        launcher,
        contains('connect --env-file ~/.peers-bridge/hub.env --cli codex'),
      );
      expect(launcher, contains("--name 'PC Builder'"));
      expect(launcher, contains('--setup-mcp'));
      expect(
        launcher,
        contains(
          'PEERS_BIN="\$(command -v peers || echo "\$HOME/.local/bin/peers")"',
        ),
      );
      expect(launcher, isNot(contains('/api/bundle/cli_bridge.py')));
      expect(launcher, isNot(contains('python3 -')));
      expect(launcher, isNot(contains('curl -H')));
      expect(launcher, isNot(contains('--header')));
      final withoutHubEnvToken = launcher.replaceAll(
        'CLAUDE_PEERS_BROKER_AUTH=strong-secret-99',
        '',
      );
      expect(withoutHubEnvToken, isNot(contains('strong-secret-99')));

      await _tapCopyButton(tester, const ValueKey('connect-cli-bot-copy-btn'));
      expect(copies.last, launcher);

      await tester.tap(find.text('고급 · 상시 실행 없이 Claude Code MCP 도구만 추가'));
      await tester.pumpAndSettle();
      await _tapCopyButton(
        tester,
        const ValueKey('connect-claude-mcp-copy-btn'),
      );
      expect(
        copies.last,
        'claude mcp add --scope user --transport http peers-bridge '
        '"https://hub.example.test/mcp?peer=pc-1" '
        "--header 'Authorization: Bearer strong-secret-99'",
      );
    },
  );

  testWidgets(
    'no-auth pc launcher omits broker auth and Authorization header flags',
    (tester) async {
      _useCompactTestSurface(tester);
      final copies = _installClipboardSpy(tester);

      await _pumpPeersTab(
        tester,
        token: '',
        peers: [
          {
            'id': 'pc-open',
            'alias': 'Open PC',
            'role': 'cli',
            'kind': 'service',
            'status': 'online',
          },
        ],
      );
      await _openConnectSheet(tester, 'pc-open');

      final launcher = _cliLauncherText(tester);
      expect(launcher, contains('CLAUDE_PEERS_BROKER_URL='));
      expect(launcher, contains('chmod 600 ~/.peers-bridge/hub.env'));
      expect(launcher, contains('scripts/install.sh | sh'));
      expect(
        launcher,
        contains('connect --env-file ~/.peers-bridge/hub.env --cli'),
      );
      expect(launcher, isNot(contains('curl -H')));
      expect(launcher, isNot(contains('--header')));
      final envMarker = "<<'EOF' &&\n";
      final envStart = launcher.indexOf(envMarker) + envMarker.length;
      final envEnd = launcher.indexOf('\nEOF', envStart);
      final hubEnv = launcher.substring(envStart, envEnd);
      expect(hubEnv, isNot(contains('CLAUDE_PEERS_BROKER_AUTH')));
      expect(launcher, isNot(contains('<HUB_TOKEN>')));

      await _tapCopyButton(tester, const ValueKey('connect-cli-bot-copy-btn'));
      expect(copies.last, launcher);

      await tester.tap(find.text('고급 · 상시 실행 없이 Claude Code MCP 도구만 추가'));
      await tester.pumpAndSettle();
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
        '"https://hub.example.test/mcp?peer=pc-open"',
      );
    },
  );

  testWidgets(
    'mcp auto-opens isolated desktop mode with URL, JSON, and optional token copy',
    (tester) async {
      _useCompactTestSurface(tester);
      final copies = _installClipboardSpy(tester);

      await _pumpPeersTab(
        tester,
        token: 'strong-secret-99',
        peers: [
          {
            'id': 'desktop-1',
            'alias': 'Scout',
            'role': 'mcp',
            'kind': 'mcp',
            'status': 'online',
          },
        ],
      );
      await _openConnectSheet(tester, 'desktop-1');

      expect(
        find.byKey(const ValueKey('connect-mode-chip-desktop')),
        findsOneWidget,
      );
      expect(find.text('1 · 앱 설정에 주소 또는 JSON 입력'), findsOneWidget);
      expect(find.text('2 · 연결 확인하기'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('connect-desktop-url-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-desktop-json-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-desktop-token-copy-btn')),
        findsOneWidget,
      );
      expect(find.textContaining('/mcp?peer=desktop-1'), findsOneWidget);

      expect(
        find.byKey(const ValueKey('connect-appbot-prompt-copy-btn')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-cloud-prompt-copy-btn')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-cli-bot-command')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('connect-claude-mcp-copy-btn')),
        findsNothing,
      );

      await _tapCopyButton(
        tester,
        const ValueKey('connect-desktop-url-copy-btn'),
      );
      expect(copies.last, 'https://hub.example.test/mcp?peer=desktop-1');

      await _tapCopyButton(
        tester,
        const ValueKey('connect-desktop-json-copy-btn'),
      );
      expect(
        copies.last,
        contains('"url": "https://hub.example.test/mcp?peer=desktop-1"'),
      );
      expect(copies.last, contains('Bearer strong-secret-99'));

      await _tapCopyButton(
        tester,
        const ValueKey('connect-desktop-token-copy-btn'),
      );
      expect(copies.last, 'strong-secret-99');
    },
  );

  testWidgets(
    'connect mode switcher replaces the visible steps instead of stacking them',
    (tester) async {
      _useCompactTestSurface(tester);

      await _pumpPeersTab(
        tester,
        token: '',
        peers: [
          {
            'id': 'desktop-switch',
            'alias': 'Scout',
            'role': 'mcp',
            'kind': 'mcp',
            'status': 'online',
          },
        ],
      );
      await _openConnectSheet(tester, 'desktop-switch');

      expect(
        find.byKey(const ValueKey('connect-desktop-url-copy-btn')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('connect-mode-chip-pc')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('connect-cli-bot-command')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-desktop-url-copy-btn')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey('connect-mode-chip-cloud')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('connect-cloud-prompt-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-cli-bot-command')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey('connect-mode-chip-appbot')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('connect-appbot-prompt-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-cloud-prompt-copy-btn')),
        findsNothing,
      );
    },
  );

  testWidgets('pc connect guide renders English labels', (tester) async {
    _useCompactTestSurface(tester);

    await _pumpPeersTab(
      tester,
      token: '',
      language: AppLanguage.en,
      peers: [
        {
          'id': 'pc-en',
          'alias': 'PC Bot',
          'role': 'cli',
          'kind': 'service',
          'status': 'online',
        },
      ],
    );
    await _openConnectSheet(tester, 'pc-en');

    expect(find.text('1 · Choose the bot to connect'), findsOneWidget);
    expect(
      find.text('2 · Paste one line into the PC/server terminal'),
      findsOneWidget,
    );
    expect(find.text('Copy launcher command'), findsOneWidget);
    expect(
      find.text(
        'Advanced · Add only the Claude Code MCP tool without always-on mode',
      ),
      findsOneWidget,
    );
    expect(find.text('🤖 코딩 CLI 봇 에이전트 연결 (상시 자동응답)'), findsNothing);
  });

  testWidgets(
    'strips leading Bearer prefix from saved hub token without Bearer Bearer doubling',
    (tester) async {
      _useCompactTestSurface(tester);
      final copies = _installClipboardSpy(tester);

      await _pumpPeersTab(
        tester,
        token: 'Bearer strong-secret-99',
        peers: [
          {
            'id': 'pc-bearer',
            'alias': 'Bearer Bot',
            'role': 'cli',
            'kind': 'service',
            'status': 'online',
          },
        ],
      );
      await _openConnectSheet(tester, 'pc-bearer');

      final launcher = _cliLauncherText(tester);
      expect(launcher, contains('CLAUDE_PEERS_BROKER_AUTH=strong-secret-99'));
      expect(launcher, isNot(contains('CLAUDE_PEERS_BROKER_AUTH=Bearer ')));
      expect(launcher, isNot(contains('Bearer Bearer')));

      await tester.tap(find.text('고급 · 상시 실행 없이 Claude Code MCP 도구만 추가'));
      await tester.pumpAndSettle();
      await _tapCopyButton(
        tester,
        const ValueKey('connect-claude-mcp-copy-btn'),
      );
      expect(
        copies.last,
        'claude mcp add --scope user --transport http peers-bridge '
        '"https://hub.example.test/mcp?peer=pc-bearer" '
        "--header 'Authorization: Bearer strong-secret-99'",
      );
      expect(copies.last, isNot(contains('Bearer Bearer')));
    },
  );

  testWidgets(
    'inferConnectMode prioritizes explicit adapter/role over name heuristics and uses word boundaries for bui',
    (tester) async {
      _useCompactTestSurface(tester);

      await _pumpPeersTab(
        tester,
        token: 'strong-secret-99',
        peers: [
          {
            'id': 'go-peers-role',
            'alias': 'Go Peer',
            'role': 'peers',
            'kind': 'service',
            'status': 'online',
          },
          {
            'id': 'mcp-named-pickle',
            'alias': '피클',
            'role': 'mcp',
            'kind': 'mcp',
            'status': 'online',
          },
          {
            'id': 'adapter-named-muse',
            'alias': '뮤즈',
            'client_adapter': 'peers',
            'kind': 'service',
            'status': 'online',
          },
          {
            'id': 'buildbot-peer',
            'alias': 'BuildBot',
            'kind': 'service',
            'status': 'online',
          },
          {
            'id': 'standalone-bui',
            'alias': 'My Bui',
            'kind': 'service',
            'status': 'online',
          },
        ],
      );

      // 1) role: 'peers' -> pc
      await _openConnectSheet(tester, 'go-peers-role');
      expect(
        find.byKey(const ValueKey('connect-cli-bot-command')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-desktop-url-copy-btn')),
        findsNothing,
      );
      Navigator.of(
        tester.element(find.byKey(const ValueKey('connect-cli-bot-command'))),
      ).pop();
      await tester.pumpAndSettle();

      // 2) role: 'mcp' nicknamed "피클" -> desktop (not appbot)
      await _openConnectSheet(tester, 'mcp-named-pickle');
      expect(
        find.byKey(const ValueKey('connect-desktop-url-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-appbot-prompt-copy-btn')),
        findsNothing,
      );
      Navigator.of(
        tester.element(
          find.byKey(const ValueKey('connect-desktop-url-copy-btn')),
        ),
      ).pop();
      await tester.pumpAndSettle();

      // 3) clientAdapter: 'peers' nicknamed "뮤즈" -> pc (not cloud)
      await _openConnectSheet(tester, 'adapter-named-muse');
      expect(
        find.byKey(const ValueKey('connect-cli-bot-command')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-cloud-prompt-copy-btn')),
        findsNothing,
      );
      Navigator.of(
        tester.element(find.byKey(const ValueKey('connect-cli-bot-command'))),
      ).pop();
      await tester.pumpAndSettle();

      // 4) "BuildBot" -> desktop (not hijacked to appbot by 'bui' substring)
      await _openConnectSheet(tester, 'buildbot-peer');
      expect(
        find.byKey(const ValueKey('connect-desktop-url-copy-btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('connect-appbot-prompt-copy-btn')),
        findsNothing,
      );
      Navigator.of(
        tester.element(
          find.byKey(const ValueKey('connect-desktop-url-copy-btn')),
        ),
      ).pop();
      await tester.pumpAndSettle();

      // 5) "My Bui" -> appbot (word-boundary match still works)
      await _openConnectSheet(tester, 'standalone-bui');
      expect(
        find.byKey(const ValueKey('connect-appbot-prompt-copy-btn')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'connect sheet monospace command and URL text use WCAG AA dark-teal in light mode and teal in dark mode',
    (tester) async {
      _useCompactTestSurface(tester);

      await _pumpPeersTab(
        tester,
        token: 'strong-secret-99',
        theme: buildLightTheme(),
        peers: [
          {
            'id': 'pc-light',
            'alias': 'Light PC',
            'role': 'cli',
            'kind': 'service',
            'status': 'online',
          },
          {
            'id': 'desktop-light',
            'alias': 'Light Desktop',
            'role': 'mcp',
            'kind': 'mcp',
            'status': 'online',
          },
        ],
      );

      await _openConnectSheet(tester, 'pc-light');
      final cliText = tester.widget<SelectableText>(
        find.byKey(const ValueKey('connect-cli-bot-command')),
      );
      expect(cliText.style?.color, AppColors.chatUnreadLight);

      await tester.tap(find.text('고급 · 상시 실행 없이 Claude Code MCP 도구만 추가'));
      await tester.pumpAndSettle();
      final mcpCmdText = tester.widget<SelectableText>(
        find.byKey(const ValueKey('connect-claude-mcp-command')),
      );
      expect(mcpCmdText.style?.color, AppColors.chatUnreadLight);

      Navigator.of(
        tester.element(find.byKey(const ValueKey('connect-cli-bot-command'))),
      ).pop();
      await tester.pumpAndSettle();

      await _openConnectSheet(tester, 'desktop-light');
      final urlText = tester.widget<SelectableText>(
        find.byKey(const ValueKey('connect-desktop-mcp-url')),
      );
      expect(urlText.style?.color, AppColors.chatUnreadLight);
    },
  );

  testWidgets(
    'add bot sheet validates empty alias and disposes cleanly on dismiss and submit',
    (tester) async {
      _useCompactTestSurface(tester);
      final harness = await _pumpPeersTab(
        tester,
        token: 'strong-secret-99',
        peers: const [],
      );

      await tester.tap(find.text('새 봇 등록'));
      await tester.pumpAndSettle();

      // Empty submit shows inline validation error without closing.
      await tester.tap(find.byKey(const ValueKey('add-bot-submit-btn')));
      await tester.pumpAndSettle();
      expect(find.text('봇 이름을 입력해 주세요.'), findsOneWidget);
      expect(harness.fake.lastCreateBody, isNull);

      // Dismiss sheet cleanly and settle pop animation.
      Navigator.of(
        tester.element(find.byKey(const ValueKey('add-bot-alias-field'))),
      ).pop();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('add-bot-alias-field')), findsNothing);

      // Reopen, fill in, and submit cleanly into the connect sheet.
      await tester.tap(find.text('새 봇 등록'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('add-bot-alias-field')),
        '맥비서',
      );
      await tester.tap(find.text('💻 내 PC·서버 봇 (OpenBot · CLI)'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('add-bot-submit-btn')));
      await tester.pumpAndSettle();

      expect(harness.fake.lastCreateBody?['role'], 'cli');
      expect(
        find.byKey(const ValueKey('connect-cli-bot-command')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'EN AppBot and Cloud Bot prompts include CEO setup-complete greeting and omit raw hub token',
    (tester) async {
      _useCompactTestSurface(tester);
      final copies = _installClipboardSpy(tester);

      await _pumpPeersTab(
        tester,
        token: 'strong-secret-99',
        language: AppLanguage.en,
        peers: [
          {
            'id': 'bui-en',
            'alias': 'Bui',
            'role': 'pickle',
            'kind': 'service',
            'status': 'offline',
          },
          {
            'id': 'muse-en',
            'alias': 'Muse',
            'role': 'muse',
            'kind': 'service',
            'status': 'offline',
          },
        ],
      );

      // AppBot EN
      await _openConnectSheet(tester, 'bui-en');
      expect(
        find.textContaining(
          'Once Vault save finishes, the bot sends a setup-complete message to the CEO',
        ),
        findsOneWidget,
      );
      await _tapCopyButton(
        tester,
        const ValueKey('connect-appbot-prompt-copy-btn'),
      );
      final appbotPrompt = copies.last;
      expect(appbotPrompt, contains('to_id: "human"'));
      expect(
        appbotPrompt,
        contains(
          'POST https://hub.example.test/send-message (Body: '
          '{"from_id":"bui-en","from_pid":1,"to_id":"human","room_id":"direct:bui-en",'
          '"text":"[Bui] peers-bridge setup is complete! I am now online and ready."})',
        ),
      );
      expect(
        appbotPrompt,
        contains(
          '3. [Mandatory] Register recurring auto-receive routine (/poll-messages):',
        ),
      );
      expect(
        appbotPrompt,
        contains(
          'POST https://hub.example.test/poll-messages '
          '(Body: {"id":"bui-en","mark_delivered":true}) every 5 minutes by default',
        ),
      );
      expect(appbotPrompt, contains('15 minutes on Bui'));
      expect(appbotPrompt, contains('Quiet-on-empty'));
      expect(appbotPrompt, contains('coalesce'));
      expect(appbotPrompt, contains('room_id'));
      expect(appbotPrompt, contains('reply_to_id'));
      expect(appbotPrompt, contains('5m/15m'));
      expect(
        appbotPrompt,
        contains(
          '- [MANDATORY] Send every approval/confirmation request and completion report to the peers-bridge chat room — never leave it only in your own chat UI.',
        ),
      );
      expect(appbotPrompt, isNot(contains('strong-secret-99')));
      expect(RegExp(r'[\uac00-\ud7a3]').hasMatch(appbotPrompt), isFalse);

      Navigator.of(
        tester.element(
          find.byKey(const ValueKey('connect-appbot-prompt-copy-btn')),
        ),
      ).pop();
      await tester.pumpAndSettle();

      // Cloud Bot EN
      await _openConnectSheet(tester, 'muse-en');
      expect(
        find.textContaining(
          'Uses the verified 4-element custom.peers-bridge surrogate architecture',
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining('30s polling watcher peers_inbox_watch.py'),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          'once the bot sends a setup-complete message to the CEO',
        ),
        findsOneWidget,
      );
      await _tapCopyButton(
        tester,
        const ValueKey('connect-cloud-prompt-copy-btn'),
      );
      final cloudPrompt = copies.last;
      expect(cloudPrompt, contains('4-Element 30s Polling Watcher + 15s Hook'));
      expect(cloudPrompt, contains('peer_id: operator'));
      expect(
        cloudPrompt,
        contains('~/workspace/custom-connectors/custom.peers-bridge/bin/peers_api.py'),
      );
      expect(cloudPrompt, contains('CONNECTOR.md'));
      expect(cloudPrompt, contains('ensure --peer-id=muse-en --name=Muse'));
      expect(cloudPrompt, contains('peers_inbox_watch.py'));
      expect(cloudPrompt, isNot(contains('peers_' 'sse_watch.py')));
      expect(cloudPrompt, isNot(contains('peers_watch.py')));
      expect(cloudPrompt, isNot(contains('peers_api.py listen')));
      expect(cloudPrompt, isNot(contains('/events?id=')));
      expect(cloudPrompt, isNot(contains('text/event-stream')));
      expect(cloudPrompt, isNot(contains('20s safety poll')));
      expect(cloudPrompt, contains('every 30s'));
      expect(cloudPrompt, contains('inbox --peek'));
      expect(cloudPrompt, contains('~/hooks/state/peers-bridge/queue.jsonl'));
      expect(cloudPrompt, contains('~/hooks/state/peers-bridge/seen.json'));
      expect(cloudPrompt, contains('~/hooks/state/peers-bridge/watch.log'));
      expect(cloudPrompt, contains('15s'));
      expect(cloudPrompt, contains('30s heartbeat'));
      expect(cloudPrompt, contains('peers-bridge-inbox'));
      expect(cloudPrompt, contains('peers-bridge-watcher'));
      expect(cloudPrompt, contains('Mandatory 5-Step Verification Checklist'));
      expect(cloudPrompt, isNot(contains('install.sh')));
      expect(cloudPrompt, isNot(contains('peers_client.py listen --exec')));
      expect(cloudPrompt, isNot(contains('~/.peers-bridge/hub.env')));
      expect(cloudPrompt, isNot(contains('~/.peers-bridge/client.env')));
      expect(
        cloudPrompt,
        contains('never ask only inside your own chat UI'),
      );
      expect(
        cloudPrompt,
        contains('escalate to CEO (peer_id: operator)'),
      );
      expect(
        cloudPrompt,
        contains(
          '- [MANDATORY] Send every approval/confirmation request and completion report to the peers-bridge chat room — never leave it only in your own chat UI.',
        ),
      );
      expect(
        cloudPrompt,
        contains(
          'python3 ~/workspace/custom-connectors/custom.peers-bridge/bin/peers_api.py send operator '
          '"[Muse] custom.peers-bridge 4-element surrogate connector (30s polling watcher) & 5-step verification complete! Online and ready to chat."',
        ),
      );
      expect(cloudPrompt, isNot(contains('strong-secret-99')));
      expect(RegExp(r'[\uac00-\ud7a3]').hasMatch(cloudPrompt), isFalse);
    },
  );
}

void _useCompactTestSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(520, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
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

Future<({HubController controller, _FakeCliGuideHub fake})> _pumpPeersTab(
  WidgetTester tester, {
  required String token,
  AppLanguage language = AppLanguage.ko,
  ThemeData? theme,
  List<Map<String, Object?>>? peers,
}) async {
  final fake = _FakeCliGuideHub(peers: peers);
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
      theme: theme ?? buildDarkTheme(),
      home: AnimatedBuilder(
        animation: controller,
        builder: (_, _) => PeersTab(controller: controller),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (controller: controller, fake: fake);
}

Future<void> _openConnectSheet(WidgetTester tester, String peerId) async {
  await tester.tap(find.byKey(ValueKey('peer-mcp-$peerId')));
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
