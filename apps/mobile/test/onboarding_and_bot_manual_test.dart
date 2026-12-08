import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/data/deploy_providers.dart';
import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/main.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _FakeManualHub {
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
      final p = req.url.path;
      if (p.endsWith('/api/stream')) {
        final ctrl = StreamController<List<int>>();
        _sse.add(ctrl);
        return http.StreamedResponse(
          ctrl.stream,
          200,
          headers: const {'content-type': 'text/event-stream'},
        );
      }
      if (p.endsWith('/api/snapshot')) {
        return _jsonResp({
          'peers': [
            {
              'id': 'op01',
              'alias': 'Operator',
              'role': 'human',
              'status': 'online',
            },
            {
              'id': 'bot-1',
              'alias': 'PickleBot',
              'role': 'pickle',
              'kind': 'mcp',
              'status': 'online',
              'client_version': '0.3.30',
              'client_adapter': 'service_bridge.py',
              'update_available': true,
            },
            {
              'id': 'scout',
              'alias': 'Scout',
              'role': 'claude',
              'kind': 'mcp',
              'status': 'online',
            },
            {
              'id': 'muse',
              'alias': 'Muse',
              'role': 'muse',
              'kind': 'service',
              'status': 'online',
              'service_config': {
                'adapter': 'web',
                'provider': 'muse',
                'endpoint': 'https://muse.example.test/',
                'cloud_connected': true,
              },
            },
          ],
          'rooms': [],
          'recent_messages': [],
          'tasks': [],
          'task_counts': {},
        });
      }
      if (p.endsWith('/api/version')) {
        return _jsonResp({
          'server_version': kAppVersion,
          'app_version': kAppVersion,
          'update_available': false,
        });
      }
      if (p.endsWith('/api/voice/config')) {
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
    for (final s in _sse) {
      if (!s.isClosed) s.close();
    }
    _sse.clear();
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('DeployProvider bilingual catalog', () {
    test(
      'all 5 providers have clean KO and EN copy and Zeabur step 3 matches tab wording',
      () {
        expect(kDeployProviders.length, 5);
        for (final p in kDeployProviders) {
          expect(p.badgeFor(false), isNotEmpty);
          expect(p.badgeFor(true), isNotEmpty);
          expect(p.costTagFor(false), isNotEmpty);
          expect(p.costTagFor(true), isNotEmpty);
          expect(p.summaryFor(false), isNotEmpty);
          expect(p.summaryFor(true), isNotEmpty);
          expect(p.stepsFor(false).length, 3);
          expect(p.stepsFor(true).length, 3);
          // Ensure English fields contain no leftover Hangul syllables.
          final hangul = RegExp(r'[\uAC00-\uD7A3]');
          expect(
            hangul.hasMatch(p.badgeFor(true)),
            isFalse,
            reason: '${p.id} badgeEn',
          );
          expect(
            hangul.hasMatch(p.costTagFor(true)),
            isFalse,
            reason: '${p.id} costTagEn',
          );
          expect(
            hangul.hasMatch(p.summaryFor(true)),
            isFalse,
            reason: '${p.id} summaryEn',
          );
          for (final step in p.stepsFor(true)) {
            expect(
              hangul.hasMatch(step),
              isFalse,
              reason: '${p.id} stepsEn: $step',
            );
          }
        }

        final zeabur = kDeployProviders.firstWhere((p) => p.id == 'zeabur');
        expect(zeabur.stepsFor(false)[2], contains('허브 연결'));
        expect(zeabur.stepsFor(false)[2], isNot(contains('기존 허브 연결')));
        expect(zeabur.stepsFor(true)[2], contains('Connect Hub'));
      },
    );
  });

  group('OnboardingScreen deploy & local tabs', () {
    testWidgets(
      '1-Click Deploy tab translates all provider cards when toggled to EN',
      (tester) async {
        // Narrow screen check for zero overflow.
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final controller = HubController(
          enableNotifications: false,
          standaloneUpdateFetcher: (_) async => null,
        );
        addTearDown(controller.dispose);
        await controller.init();

        await tester.pumpWidget(PeersBridgeApp(controller: controller));
        await tester.pumpAndSettle();

        await tester.tap(find.text('1클릭 배포'));
        await tester.pumpAndSettle();

        expect(find.text('가성비 추천'), findsOneWidget);
        expect(find.text('아시아 리전 · 완전 자동'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('onboarding-language-toggle')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Best Value'), findsOneWidget);
        expect(find.text('Asia Regions · Fully Auto'), findsOneWidget);
        expect(find.text('가성비 추천'), findsNothing);
        expect(find.textContaining('Connect Hub'), findsAtLeastNWidgets(1));
      },
    );

    testWidgets(
      'Local Server tab provides 1-tap copy, strong token guidance, and Windows PowerShell toggle',
      (tester) async {
        String? copiedText;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>;
              copiedText = args['text']?.toString();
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

        final controller = HubController(
          enableNotifications: false,
          standaloneUpdateFetcher: (_) async => null,
        );
        addTearDown(controller.dispose);
        await controller.init();

        await tester.pumpWidget(PeersBridgeApp(controller: controller));
        await tester.pumpAndSettle();

        expect(find.text('허브 접속 토큰'), findsOneWidget);
        expect(
          find.textContaining('허브 토큰 (CLAUDE_PEERS_HUB_TOKEN)'),
          findsNothing,
        );

        await tester.tap(find.text('로컬 서버'));
        await tester.pumpAndSettle();

        expect(
          find.text(
            '클라우드 1클릭 배포를 쓰면 터미널 작업이 필요 없습니다. 내 PC에서 직접 허브를 띄울 때만 사용하세요.',
          ),
          findsOneWidget,
        );

        // Must never show weak 'my-secret' token placeholder.
        expect(find.textContaining('my-secret'), findsNothing);
        expect(find.textContaining('openssl rand -hex 24'), findsOneWidget);

        // 1-tap copy on macOS / Linux command.
        await tester.tap(
          find.byKey(const ValueKey('local-quickstart-copy-btn')),
        );
        await tester.pumpAndSettle();
        expect(copiedText, contains('openssl rand -hex 24'));
        expect(copiedText, isNot(contains('my-secret')));
        expect(find.text('명령 복사 완료'), findsOneWidget);

        // Switch to Windows PowerShell and copy again.
        await tester.tap(find.byKey(const ValueKey('local-shell-windows')));
        await tester.pumpAndSettle();
        expect(
          find.textContaining(r'$env:CLAUDE_PEERS_HUB_TOKEN'),
          findsAtLeastNWidgets(1),
        );

        await tester.tap(
          find.byKey(const ValueKey('local-quickstart-copy-btn')),
        );
        await tester.pumpAndSettle();
        expect(
          copiedText,
          contains(r'$env:CLAUDE_PEERS_HUB_TOKEN = "<YOUR_STRONG_TOKEN>"'),
        );
        expect(copiedText, contains(r'$env:CLAUDE_PEERS_HOST = "0.0.0.0"'));
      },
    );
  });

  group('Bot MCP JSON & HTTP API prompt snippets', () {
    const samplePeer = PeerInfo(
      id: 'p-pickle',
      alias: 'Pickle',
      role: 'pickle',
      status: 'online',
    );

    test(
      'uses <HUB_TOKEN> placeholder in MCP JSON but keeps HTTP prompt token-free with Vault ID/PW instructions',
      () async {
        final controller = HubController(
          enableNotifications: false,
          standaloneUpdateFetcher: (_) async => null,
        );
        addTearDown(controller.dispose);
        await controller.init();

        final mcpMap =
            jsonDecode(controller.buildMcpConfigJson(samplePeer.id))
                as Map<String, dynamic>;
        final srv =
            (mcpMap['mcpServers'] as Map<String, dynamic>)['peers-bridge']
                as Map<String, dynamic>;
        expect(
          (srv['headers'] as Map<String, dynamic>)['Authorization'],
          'Bearer <HUB_TOKEN>',
        );

        final promptKo = controller.buildHttpPrompt(samplePeer);
        expect(promptKo, isNot(contains('Bearer <HUB_TOKEN>')));
        expect(promptKo, contains('Vault'));
        expect(promptKo, contains('ID'));
        expect(promptKo, contains('PW'));
        expect(promptKo, contains('PEERS_BRIDGE_TOKEN'));
        expect(promptKo, contains(samplePeer.id));
        expect(promptKo, contains('/list-peers'));
        expect(promptKo, contains('/create-task'));
        expect(promptKo, contains('/update-task'));

        await controller.setAppLanguage(AppLanguage.en);
        final promptEn = controller.buildHttpPrompt(samplePeer);
        expect(promptEn, isNot(contains('Bearer <HUB_TOKEN>')));
        expect(promptEn, contains('Vault'));
        expect(promptEn, contains('ID'));
        expect(promptEn, contains('PW'));
        expect(promptEn, contains('PEERS_BRIDGE_TOKEN'));
        expect(promptEn, contains(samplePeer.id));
        expect(promptEn, contains('/list-peers'));
        expect(promptEn, contains('/create-task'));
        expect(promptEn, contains('/update-task'));
      },
    );

    test(
      'omits Authorization header cleanly when active hub has empty token',
      () async {
        final fake = _FakeManualHub();
        addTearDown(fake.dispose);
        final controller = HubController(
          enableNotifications: false,
          clientFactory: fake.buildClient,
          standaloneUpdateFetcher: (_) async => null,
        );
        await controller.init();
        await controller.addAndActivateHub(
          url: 'http://127.0.0.1:7899',
          token: '',
          name: 'Local No-Auth Hub',
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        final mcpRaw = controller.buildMcpConfigJson(samplePeer.id);
        expect(mcpRaw, isNot(contains('Bearer ')));
        final mcpMap = jsonDecode(mcpRaw) as Map<String, dynamic>;
        final srv =
            (mcpMap['mcpServers'] as Map<String, dynamic>)['peers-bridge']
                as Map<String, dynamic>;
        expect(srv.containsKey('headers'), isFalse);

        final promptKo = controller.buildHttpPrompt(samplePeer);
        expect(promptKo, isNot(contains('Bearer ')));
        expect(promptKo, contains('/create-task'));
        expect(promptKo, contains('/update-task'));

        await controller.setAppLanguage(AppLanguage.en);
        final promptEn = controller.buildHttpPrompt(samplePeer);
        expect(promptEn, isNot(contains('Bearer ')));
        expect(promptEn, contains('/create-task'));
        expect(promptEn, contains('/update-task'));

        controller.dispose();
      },
    );

    test(
      'keeps Bearer token in MCP JSON but never embeds it in the HTTP prompt',
      () async {
        final fake = _FakeManualHub();
        addTearDown(fake.dispose);
        final controller = HubController(
          enableNotifications: false,
          clientFactory: fake.buildClient,
          standaloneUpdateFetcher: (_) async => null,
        );
        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'strong-secret-99',
          name: 'Auth Hub',
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        final mcpMap =
            jsonDecode(controller.buildMcpConfigJson(samplePeer.id))
                as Map<String, dynamic>;
        final srv =
            (mcpMap['mcpServers'] as Map<String, dynamic>)['peers-bridge']
                as Map<String, dynamic>;
        expect(
          (srv['headers'] as Map<String, dynamic>)['Authorization'],
          'Bearer strong-secret-99',
        );

        final prompt = controller.buildHttpPrompt(samplePeer);
        expect(prompt, isNot(contains('strong-secret-99')));
        expect(prompt, isNot(contains('Bearer strong-secret-99')));
        expect(prompt, contains('Vault'));
        expect(prompt, contains('ID'));
        expect(prompt, contains('PW'));
        expect(prompt, contains('PEERS_BRIDGE_TOKEN'));
        expect(prompt, contains('Authorization: Bearer'));
        expect(prompt, contains('/list-peers'));

        controller.dispose();
      },
    );

    testWidgets(
      'PeersTab adapter update sheet keeps PEERS_AUTO_UPDATE=1 inside collapsed Advanced in KO and EN',
      (tester) async {
        final fake = _FakeManualHub();
        addTearDown(fake.dispose);
        final controller = HubController(
          enableNotifications: false,
          clientFactory: fake.buildClient,
          standaloneUpdateFetcher: (_) async => null,
        );
        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: '',
          name: 'Hub',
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

        await tester.tap(find.byKey(const ValueKey('peer-update-bot-1')));
        await tester.pumpAndSettle();

        expect(find.text('⬆️ PickleBot 업데이트'), findsOneWidget);
        expect(find.textContaining('PEERS_AUTO_UPDATE=1'), findsNothing);
        expect(
          find.byKey(const ValueKey('peer-update-run-btn')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('peer-update-advanced-toggle')),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('PEERS_AUTO_UPDATE=1'), findsOneWidget);
        expect(find.textContaining('openbot_bridge.py'), findsOneWidget);
        expect(find.textContaining('git pull'), findsOneWidget);

        Navigator.of(tester.element(find.text('⬆️ PickleBot 업데이트'))).pop();
        await tester.pumpAndSettle();

        await controller.setAppLanguage(AppLanguage.en);
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('peer-update-bot-1')));
        await tester.pumpAndSettle();

        expect(find.text('⬆️ Update PickleBot'), findsOneWidget);
        expect(find.textContaining('PEERS_AUTO_UPDATE=1'), findsNothing);

        await tester.tap(
          find.byKey(const ValueKey('peer-update-advanced-toggle')),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('PEERS_AUTO_UPDATE=1'), findsOneWidget);
        expect(find.textContaining('openbot_bridge.py only'), findsOneWidget);
        expect(find.textContaining('git pull'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
      },
    );

    test(
      'PeerInfo preserves service adapter metadata through copyWith and host resolution',
      () {
        final muse = PeerInfo.fromJson({
          'id': 'muse',
          'alias': 'Muse',
          'kind': 'service',
          'status': 'online',
          'service_config': {
            'adapter': 'web',
            'provider': 'muse',
            'cloud_connected': true,
          },
        });
        expect(muse.needsMcpSetup, isFalse);
        expect(muse.copyWith(notifyMuted: true).needsMcpSetup, isFalse);
        expect(
          muse
              .withResolvedHostAgent(const HostAgentMeta(id: 'agent'))
              .needsMcpSetup,
          isFalse,
        );

        final scout = PeerInfo.fromJson({
          'id': 'scout',
          'alias': 'Scout',
          'kind': 'mcp',
          'status': 'online',
        });
        expect(scout.needsMcpSetup, isTrue);
        expect(scout.copyWith(notifyMuted: true).needsMcpSetup, isTrue);
      },
    );

    testWidgets(
      'ChatRoomScreen omits MCP setup while PeersTab shows friendly Connect App flow only for eligible bots in KO and EN',
      (tester) async {
        final fake = _FakeManualHub();
        addTearDown(fake.dispose);
        final controller = HubController(
          enableNotifications: false,
          clientFactory: fake.buildClient,
        );
        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: '',
          name: 'Hub',
        );

        // 1) ChatRoomScreen 1:1 menu must NOT contain MCP URL copy item.
        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(
              controller: controller,
              roomId: 'direct:scout',
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
        await tester.pumpAndSettle();
        expect(find.textContaining('MCP'), findsNothing);
        expect(
          find.byKey(const ValueKey('chat-room-bot-voice-item')),
          findsOneWidget,
        );

        // Dismiss popup menu.
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // 2) PeersTab keeps the connect action for standalone/MCP bots and hides it for direct web-service bots.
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

        final mcpBtn = find.byKey(const ValueKey('peer-mcp-scout'));
        expect(mcpBtn, findsOneWidget);
        expect(find.byKey(const ValueKey('peer-mcp-muse')), findsNothing);
        expect(find.byTooltip('앱 연결 방법'), findsWidgets);

        await tester.tap(mcpBtn);
        await tester.pumpAndSettle();

        expect(find.textContaining('Scout 연결하기'), findsOneWidget);
        expect(
          find.text('사용 중인 AI 앱에 아래 내용을 복사해 붙여넣기만 하면 바로 연결됩니다.'),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('connect-mode-chip-desktop')),
          findsOneWidget,
        );
        expect(find.text('1 · 앱 설정에 주소 또는 JSON 입력'), findsOneWidget);
        expect(find.text('2 · 연결 확인하기'), findsOneWidget);
        expect(
          find.text('설정을 저장한 뒤 앱에서 "연결된 봇 목록 보여줘"라고 말해보세요. 성공하면 바로 온라인이 됩니다.'),
          findsOneWidget,
        );
        expect(find.text('주소 복사'), findsOneWidget);
        expect(find.text('JSON 복사'), findsOneWidget);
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
        expect(find.text('1 · 대화창에 붙여넣기 (피클 등)'), findsNothing);
        expect(
          find.text('2 · 앱 설정에 주소 입력하기 (Claude · Cursor · GUI 앱)'),
          findsNothing,
        );
        expect(find.text('3 · 연결 확인하기'), findsNothing);

        Navigator.of(tester.element(find.textContaining('Scout 연결하기'))).pop();
        await tester.pumpAndSettle();

        await controller.setAppLanguage(AppLanguage.en);
        await tester.pumpAndSettle();

        expect(find.byTooltip('Connect App'), findsWidgets);
        await tester.tap(mcpBtn);
        await tester.pumpAndSettle();

        expect(find.textContaining('Connect Scout'), findsOneWidget);
        expect(
          find.text('Paste the snippet below into your AI app to connect.'),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('connect-mode-chip-desktop')),
          findsOneWidget,
        );
        expect(
          find.text('1 · Enter the URL or JSON in app settings'),
          findsOneWidget,
        );
        expect(find.text('2 · Check the connection'), findsOneWidget);
        expect(
          find.text(
            'After saving the settings, ask the app to "Show the connected bots." If it succeeds, the bot comes online right away.',
          ),
          findsOneWidget,
        );
        expect(find.text('Copy URL'), findsOneWidget);
        expect(find.text('Copy JSON'), findsOneWidget);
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
          find.text('1 · Paste in chat (Pickle and similar apps)'),
          findsNothing,
        );
        expect(
          find.text(
            '2 · Enter the address in app settings (Claude · Cursor · GUI apps)',
          ),
          findsNothing,
        );
        expect(find.text('3 · Check the connection'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
      },
    );
  });
}
