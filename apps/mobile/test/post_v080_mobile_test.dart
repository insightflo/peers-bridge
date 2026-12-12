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
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _PostV080Harness {
  _PostV080Harness({
    List<Map<String, dynamic>>? initialPeers,
    bool hostOnline = true,
  }) {
    peers =
        initialPeers ??
        <Map<String, dynamic>>[
          {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
          {
            'id': 'host-mac',
            'alias': 'Mac Studio',
            'kind': 'openbot-host',
            'status': hostOnline ? 'online' : 'offline',
            // Discovered sub-bots: one already registered (agent-open), two
            // unregistered -> must render inline with 1-tap '+ 등록'.
            'agents': [
              {'id': 'agent-alpha', 'name': 'Alpha Coder', 'activity': 'idle'},
              {
                'id': 'agent-beta',
                'name': 'Beta Reviewer',
                'activity': 'working',
              },
              {'id': 'agent-open', 'name': 'OpenBot Worker'},
            ],
            'host_capabilities': {
              'installed_clis': [
                {
                  'cli': 'claude',
                  'name': 'Claude Code',
                  'path': '/usr/local/bin/claude',
                  'version': '2.1.0',
                  'available': true,
                },
                {
                  'cli': 'codex',
                  'name': 'Codex',
                  'path': '/usr/local/bin/codex',
                  'version': '0.9.4',
                  'available': true,
                },
              ],
              'managed_bots': [
                {
                  'agent_id': 'cli-bot-1',
                  'cli': 'claude',
                  'alias': 'Claude-Lead',
                  'cwd': '~/work/app',
                  'enabled': true,
                  'auto_approve': false,
                  'status': 'running',
                },
              ],
            },
            'desired_cli_bots': [
              {
                'agent_id': 'cli-bot-1',
                'cli': 'claude',
                'alias': 'Claude-Lead',
                'cwd': '~/work/app',
                'enabled': true,
                'auto_approve': false,
              },
            ],
          },
          {
            'id': 'bot-muse',
            'alias': 'Muse',
            'role': 'muse',
            'kind': 'service',
            'status': 'online',
          },
          {
            'id': 'bot-open',
            'alias': 'OpenBot',
            'role': 'openbot',
            'kind': 'openbot',
            'host_id': 'host-mac',
            'agent_id': 'agent-open',
            'status': 'online',
          },
        ];
  }

  late List<Map<String, dynamic>> peers;
  final List<Map<String, dynamic>> cliBotsUpdates = [];
  final List<Map<String, dynamic>> createdPeers = [];
  int snapshotFetchCount = 0;
  int peerCreateCount = 0;

  MockClient buildMockClient() {
    return MockClient.streaming((req, bodyStream) async {
      final reqBytes = await bodyStream.toBytes();
      final reqBody = utf8.decode(reqBytes, allowMalformed: true);
      final path = req.url.path;
      if (req.method == 'GET' && path.endsWith('/api/stream')) {
        final ctrl = StreamController<List<int>>();
        return http.StreamedResponse(
          ctrl.stream,
          200,
          headers: const {'content-type': 'text/event-stream'},
        );
      }
      if (req.method == 'GET' && path.endsWith('/api/snapshot')) {
        snapshotFetchCount++;
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({
                'peers': peers,
                'rooms': const <Map<String, dynamic>>[],
                'recent_messages': const <Map<String, dynamic>>[],
                'tasks': const <Map<String, dynamic>>[],
                'task_counts': const {
                  'queued': 0,
                  'in_progress': 0,
                  'review': 0,
                  'done': 0,
                },
                'approvals': const <Map<String, dynamic>>[],
              }),
            ),
          ),
          200,
          headers: const {'content-type': 'application/json'},
        );
      }
      if (req.method == 'POST' &&
          path.contains('/api/hosts/') &&
          path.endsWith('/cli-bots')) {
        final decoded = jsonDecode(reqBody) as Map<String, dynamic>;
        cliBotsUpdates.add({'path': path, 'body': decoded});
        final bots = decoded['bots'] as List? ?? const [];
        for (final p in peers) {
          if (path.contains('/api/hosts/${p['id']}/cli-bots')) {
            p['desired_cli_bots'] = bots;
          }
        }
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(jsonEncode({'ok': true, 'desired_cli_bots': bots})),
          ),
          200,
          headers: const {'content-type': 'application/json'},
        );
      }
      if (req.method == 'POST' && path.endsWith('/api/peers')) {
        final decoded = jsonDecode(reqBody) as Map<String, dynamic>;
        peerCreateCount++;
        final created = {
          'id': 'peer-new-${createdPeers.length + 1}',
          'alias': decoded['alias'],
          'role': decoded['role'],
          'kind': decoded['kind'],
          'summary': decoded['summary'] ?? '',
          'status': 'offline',
          if (decoded['host_id'] != null) 'host_id': decoded['host_id'],
          if (decoded['agent_id'] != null) 'agent_id': decoded['agent_id'],
        };
        createdPeers.add(created);
        peers.add(created);
        return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(created))),
          200,
          headers: const {'content-type': 'application/json'},
        );
      }
      return http.StreamedResponse(
        Stream.value(utf8.encode('{}')),
        200,
        headers: const {'content-type': 'application/json'},
      );
    });
  }

  Future<HubController> createController({
    AppLanguage lang = AppLanguage.ko,
    String token = 'super-secret-token-42',
  }) async {
    SharedPreferences.setMockInitialValues({});
    final mock = buildMockClient();
    final controller = HubController(
      enableNotifications: false,
      defaultLanguage: lang,
      maxReconnectAttempts: 0,
      reconnectDelays: const [Duration(milliseconds: 10)],
      standaloneUpdateFetcher: (_) async => null,
      clientFactory: (profile) => HubApiClient(
        baseUrl: profile.url,
        token: profile.token,
        httpClient: mock,
      ),
    );
    await controller.init();
    await controller.addAndActivateHub(
      name: 'Main Hub',
      url: 'https://hub.example.test',
      token: token,
    );
    await controller.refresh();
    return controller;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('1. Muse & AppBot Install Prompts (KO & EN)', () {
    test('buildCloudPrompt uses canonical 4-element 30s polling watcher + 15s hook surrogate structure with dynamic CEO peer_id and zero literal token files', () async {
      final harness = _PostV080Harness();
      final controller = await harness.createController(lang: AppLanguage.ko);
      addTearDown(controller.dispose);

      const musePeer = PeerInfo(
        id: 'muse-01',
        alias: 'Muse',
        role: 'muse',
        kind: 'service',
        status: 'offline',
      );

      // Harness seeds human peer id = 'me1' -> dynamically resolved!
      expect(controller.resolveCeoPeerId(), 'me1');

      final ko = controller.buildCloudPrompt(musePeer);
      expect(ko, contains('4요소 30초 폴링 워처 + 15초 훅'));
      expect(ko, contains('## 0. 토큰'));
      expect(ko, contains('보안 저장소(`custom.peers-bridge`)'));
      expect(ko, contains('~/workspace/custom-connectors/custom.peers-bridge/bin/peers_api.py'));
      expect(ko, contains('CONNECTOR.md'));
      expect(ko, contains('ensure --peer-id=muse-01 --name=Muse'));
      expect(ko, contains('1초, 2초, 4초'));
      expect(ko, contains('404'));
      expect(ko, contains('410'));
      expect(ko, contains('register'));
      expect(ko, contains('peers_inbox_watch.py'));
      expect(ko, isNot(contains('peers_' 'sse_watch.py')));
      expect(ko, isNot(contains('peers_watch.py')));
      expect(ko, isNot(contains('peers_api.py listen')));
      expect(ko, isNot(contains('/events?id=')));
      expect(ko, isNot(contains('text/event-stream')));
      expect(ko, isNot(contains('20초 safety poll')));
      expect(ko, contains('30초마다'));
      expect(ko, contains('inbox --peek'));
      expect(ko, contains('peers_api.py ack'));
      expect(ko, contains('~/hooks/state/peers-bridge/queue.jsonl'));
      expect(ko, contains('~/hooks/state/peers-bridge/seen.json'));
      expect(ko, contains('~/hooks/state/peers-bridge/watch.log'));
      expect(ko, contains('~/hooks/state/peers-bridge/watcher.pid'));
      expect(ko, contains('~/hooks/state/peers-bridge/watcher.heartbeat'));
      expect(ko, contains('30초 heartbeat'));
      expect(ko, contains('peers_api.py heartbeat'));
      expect(ko, contains('start_new_session=True'));
      expect(ko, contains('nohup'));
      expect(ko, contains('sleep 2 && kill -0'));
      expect(ko, contains('15초'));
      expect(ko, contains('권장 5~10분'));
      expect(ko, contains('peers-bridge-inbox'));
      expect(ko, contains('peers-bridge-watcher'));
      expect(ko, contains('30분 폴백 inbox 크론(`peers-bridge-inbox` 크론)은 만들지 않는다'));
      expect(ko, contains('5단계'));
      expect(ko, contains('[1/5]'));
      expect(ko, contains('[2/5]'));
      expect(ko, contains('[3/5]'));
      expect(ko, contains('[4/5]'));
      expect(ko, contains('[5/5]'));
      final koStep2 = ko.split('\n').firstWhere((l) => l.contains('[2/5]'));
      expect(koStep2, contains('peers_inbox_watch.py'));
      expect(koStep2, contains('30초마다'));
      expect(koStep2, contains('inbox --peek'));
      expect(koStep2, contains('seen.json'));
      expect(koStep2, contains('watch.log'));
      expect(koStep2, contains('watcher.pid'));
      expect(koStep2, contains('watcher.heartbeat'));
      final koStep3 = ko.split('\n').firstWhere((l) => l.contains('[3/5]'));
      expect(koStep3, contains('15초'));
      expect(koStep3, contains('peers_inbox_watch.py'));
      expect(koStep3, contains('watcher.heartbeat'));
      final koStep4 = ko.split('\n').firstWhere((l) => l.contains('[4/5]'));
      expect(koStep4, contains('peers_inbox_watch.py'));
      expect(koStep4, contains('권장 5~10분, 최대 30분'));
      expect(koStep4, contains('생성 금지'));
      // Dynamic CEO peer_id resolved from live peers ('me1')
      expect(ko, contains('peer_id: me1'));
      expect(ko, contains('peers_api.py send me1'));
      expect(
        ko,
        contains(
          '[Muse] custom.peers-bridge 서러게이트 커넥터 4요소(30초 폴링 워처) 및 5단계 검증 완료! 이제 온라인으로 대화할 수 있습니다.',
        ),
      );
      expect(
        ko,
        contains(
          '- [필수] 승인/확인 요청 및 완료 보고는 반드시 peers-bridge 대화방으로 보낼 것. 자체 채팅창이나 로컬 UI에만 남기지 말 것.',
        ),
      );
      expect(ko, isNot(contains('install.sh')));
      expect(ko, isNot(contains('peers_client.py listen --exec')));
      expect(ko, isNot(contains('listen --exec')));
      expect(ko, isNot(contains('~/.peers-bridge/hub.env')));
      expect(ko, isNot(contains('~/.peers-bridge/client.env')));
      expect(ko, isNot(contains('super-secret-token-42')));

      await controller.setAppLanguage(AppLanguage.en);
      final en = controller.buildCloudPrompt(musePeer);
      expect(en, contains('4-Element 30s Polling Watcher + 15s Hook'));
      expect(en, contains('## 0. Token'));
      expect(en, contains('secure vault (`custom.peers-bridge`)'));
      expect(en, contains('~/workspace/custom-connectors/custom.peers-bridge/bin/peers_api.py'));
      expect(en, contains('CONNECTOR.md'));
      expect(en, contains('ensure --peer-id=muse-01 --name=Muse'));
      expect(en, contains('1s, 2s, 4s'));
      expect(en, contains('404'));
      expect(en, contains('410'));
      expect(en, contains('register'));
      expect(en, contains('peers_inbox_watch.py'));
      expect(en, isNot(contains('peers_' 'sse_watch.py')));
      expect(en, isNot(contains('peers_watch.py')));
      expect(en, isNot(contains('peers_api.py listen')));
      expect(en, isNot(contains('/events?id=')));
      expect(en, isNot(contains('text/event-stream')));
      expect(en, isNot(contains('20s safety poll')));
      expect(en, contains('every 30s'));
      expect(en, contains('inbox --peek'));
      expect(en, contains('peers_api.py ack'));
      expect(en, contains('~/hooks/state/peers-bridge/queue.jsonl'));
      expect(en, contains('~/hooks/state/peers-bridge/seen.json'));
      expect(en, contains('~/hooks/state/peers-bridge/watch.log'));
      expect(en, contains('~/hooks/state/peers-bridge/watcher.pid'));
      expect(en, contains('~/hooks/state/peers-bridge/watcher.heartbeat'));
      expect(en, contains('30s heartbeat'));
      expect(en, contains('peers_api.py heartbeat'));
      expect(en, contains('start_new_session=True'));
      expect(en, contains('nohup'));
      expect(en, contains('sleep 2 && kill -0'));
      expect(en, contains('15s'));
      expect(en, contains('recommended 5-10m, max 30m'));
      expect(en, contains('peers-bridge-inbox'));
      expect(en, contains('peers-bridge-watcher'));
      expect(en, contains('Do NOT create a 30m fallback `peers-bridge-inbox` cron'));
      expect(en, contains('Mandatory 5-Step Verification Checklist'));
      expect(en, contains('[2/5]'));
      final enStep2 = en.split('\n').firstWhere((l) => l.contains('[2/5]'));
      expect(enStep2, contains('peers_inbox_watch.py'));
      expect(enStep2, contains('every 30s'));
      expect(enStep2, contains('inbox --peek'));
      expect(enStep2, contains('seen.json'));
      expect(enStep2, contains('watch.log'));
      expect(enStep2, contains('watcher.pid'));
      expect(enStep2, contains('watcher.heartbeat'));
      final enStep3 = en.split('\n').firstWhere((l) => l.contains('[3/5]'));
      expect(enStep3, contains('15s'));
      expect(enStep3, contains('peers_inbox_watch.py'));
      expect(enStep3, contains('watcher.heartbeat'));
      final enStep4 = en.split('\n').firstWhere((l) => l.contains('[4/5]'));
      expect(enStep4, contains('peers_inbox_watch.py'));
      expect(enStep4, contains('recommended 5-10m, max 30m'));
      expect(enStep4, contains('NO 30m fallback'));
      expect(en, contains('peer_id: me1'));
      expect(en, contains('peers_api.py send me1'));
      expect(
        en,
        contains(
          '[Muse] custom.peers-bridge 4-element surrogate connector (30s polling watcher) & 5-step verification complete! Online and ready to chat.',
        ),
      );
      expect(
        en,
        contains(
          '- [MANDATORY] Send every approval/confirmation request and completion report to the peers-bridge chat room — never leave it only in your own chat UI.',
        ),
      );
      expect(en, isNot(contains('install.sh')));
      expect(en, isNot(contains('peers_client.py listen --exec')));
      expect(en, isNot(contains('listen --exec')));
      expect(en, isNot(contains('~/.peers-bridge/hub.env')));
      expect(en, isNot(contains('~/.peers-bridge/client.env')));
      expect(en, isNot(contains('super-secret-token-42')));
      expect(RegExp(r'[\uac00-\ud7a3]').hasMatch(en), isFalse);

      // Fallback to 'human' when no human peer exists in live peers list
      final noHumanHarness = _PostV080Harness(
        initialPeers: [
          {
            'id': 'bot-muse',
            'alias': 'Muse',
            'role': 'muse',
            'kind': 'service',
            'status': 'online',
          },
        ],
      );
      final noHumanCtrl = await noHumanHarness.createController(
        lang: AppLanguage.ko,
      );
      addTearDown(noHumanCtrl.dispose);
      expect(noHumanCtrl.resolveCeoPeerId(), 'human');
      expect(noHumanCtrl.buildCloudPrompt(musePeer), contains('peers_api.py send human'));
    });

    test('buildHttpPrompt promotes /poll-messages to mandatory numbered step with 5m/15m cadence and greeting verification (KO & EN)', () async {
      final harness = _PostV080Harness();
      final controller = await harness.createController(lang: AppLanguage.ko);
      addTearDown(controller.dispose);

      const appPeer = PeerInfo(
        id: 'bui-01',
        alias: '부이',
        role: 'pickle',
        kind: 'service',
        status: 'offline',
      );

      final ko = controller.buildHttpPrompt(appPeer);
      expect(ko, contains('3. [필수] 자동 수신 정기 루틴 등록 (/poll-messages):'));
      expect(
        ko,
        contains('기본 5분마다(플랫폼 정책상 최소 주기가 더 길면 허용되는 최단 주기 — 예: 부이 15분 — 으로 등록)'),
      );
      expect(ko, contains('quiet-on-empty'));
      expect(ko, contains('coalesce'));
      expect(ko, contains('room_id'));
      expect(ko, contains('reply_to_id'));
      expect(ko, contains('4. [필수] 루틴 활성 검증 및 대표님(CEO) 완료 보고:'));
      expect(ko, contains('5분/15분'));
      expect(ko, contains('to_id: "human"'));
      expect(
        ko,
        contains(
          '- [필수] 승인/확인 요청 및 완료 보고는 반드시 peers-bridge 대화방으로 보낼 것. 자체 채팅창이나 로컬 UI에만 남기지 말 것.',
        ),
      );
      expect(ko, isNot(contains('super-secret-token-42')));

      await controller.setAppLanguage(AppLanguage.en);
      const appPeerEn = PeerInfo(
        id: 'bui-01',
        alias: 'Bui',
        role: 'pickle',
        kind: 'service',
        status: 'offline',
      );
      final en = controller.buildHttpPrompt(appPeerEn);
      expect(en, contains('3. [Mandatory] Register recurring auto-receive routine (/poll-messages):'));
      expect(en, contains('every 5 minutes by default'));
      expect(en, contains('15 minutes on Bui'));
      expect(en, contains('Quiet-on-empty'));
      expect(en, contains('coalesce'));
      expect(en, contains('room_id'));
      expect(en, contains('reply_to_id'));
      expect(en, contains('4. [Mandatory] Verify routine & send CEO greeting:'));
      expect(en, contains('5m/15m'));
      expect(en, contains('to_id: "human"'));
      expect(
        en,
        contains(
          '- [MANDATORY] Send every approval/confirmation request and completion report to the peers-bridge chat room — never leave it only in your own chat UI.',
        ),
      );
      expect(RegExp(r'[\uac00-\ud7a3]').hasMatch(en), isFalse);
      expect(en, isNot(contains('super-secret-token-42')));
      expect(RegExp(r'[\uac00-\ud7a3]').hasMatch(en), isFalse);
    });
  });

  group('2. Hippo AI Get Started 3-Part Onboarding Sheet', () {
    test('parseQuickBotDraft dynamically classifies bot type, transport, approval, and polling', () {
      final muse = parseQuickBotDraft('Muse cloud agent with approval', isEnglish: true);
      expect(muse.mode, 'cloud');
      expect(muse.transportLabel, 'custom.peers-bridge');
      expect(muse.pollingLabel, '30s inbox watcher + 15s hook');
      expect(muse.requiresApproval, isTrue);

      final museKo = parseQuickBotDraft('뮤즈 클라우드 비서 승인 필요', isEnglish: false);
      expect(museKo.mode, 'cloud');
      expect(museKo.pollingLabel, '30초 폴링 워처 + 15초 훅');

      final grok = parseQuickBotDraft('GrokBot research bot', isEnglish: true);
      expect(grok.mode, 'cloud');
      expect(grok.pollingLabel, 'SSE listen + 15s hook');

      final genericCloud = parseQuickBotDraft('클라우드 에이전트', isEnglish: false);
      expect(genericCloud.mode, 'cloud');
      expect(genericCloud.pollingLabel, '실시간 SSE + 15초 훅');

      final bui = parseQuickBotDraft('부이 앱봇 뉴스 브리핑', isEnglish: false);
      expect(bui.mode, 'appbot');
      expect(bui.pollingLabel, contains('15분'));

      final codex = parseQuickBotDraft('Codex auto_approve reviewer', isEnglish: true);
      expect(codex.mode, 'pc');
      expect(codex.requiresApproval, isFalse);
    });

    testWidgets('HubsTab opens Get Started 3-part sheet, live-parses draft, filters 6 templates with online badges, and skips setup', (tester) async {
      final harness = _PostV080Harness();
      final controller = await harness.createController(lang: AppLanguage.en);
      addTearDown(controller.dispose);

      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map)['text']?.toString();
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: Scaffold(body: HubsTab(controller: controller)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final openBtn = find.byKey(const ValueKey('get-started-open-btn'));
      expect(openBtn, findsOneWidget);
      expect(tester.getSize(openBtn).height, greaterThanOrEqualTo(48));

      await tester.tap(openBtn);
      await tester.pumpAndSettle();

      // Section 1: 5-step checklist & green progress bar
      expect(find.byKey(const ValueKey('get-started-checklist-section')), findsOneWidget);
      expect(find.byKey(const ValueKey('get-started-progress-bar')), findsOneWidget);
      final titleText = tester.widget<Text>(
        find.byKey(const ValueKey('get-started-progress-title')),
      );
      expect(titleText.data, contains('Set up your workspace ('));
      expect(titleText.data, contains(' of 5)'));
      expect(find.byKey(const ValueKey('get-started-step-cta-3')), findsOneWidget);

      // Section 2: 1-line quick bot draft builder with live parsed chips
      final draftInput = find.byKey(const ValueKey('get-started-draft-input'));
      await tester.ensureVisible(draftInput);
      await tester.enterText(draftInput, 'Muse daily digest with approval');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('draft-chip-bot-type')), findsOneWidget);
      expect(find.byKey(const ValueKey('draft-chip-transport')), findsOneWidget);
      expect(find.byKey(const ValueKey('draft-chip-approval')), findsOneWidget);
      expect(find.byKey(const ValueKey('draft-chip-polling')), findsOneWidget);
      expect(find.textContaining('custom.peers-bridge'), findsWidgets);

      final copyBtn = find.byKey(const ValueKey('draft-copy-prompt-btn'));
      expect(tester.getSize(copyBtn).height, greaterThanOrEqualTo(48));
      await tester.ensureVisible(copyBtn);
      await tester.tap(copyBtn);
      await tester.pumpAndSettle();
      expect(copiedText, contains('peers_api.py'));

      // Section 3: 6 templates + category filter + live online badges (Muse & OpenBot are online)
      final templatesSection = find.byKey(const ValueKey('get-started-templates-section'));
      await tester.ensureVisible(templatesSection);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('template-card-openbot')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-card-grokbot')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-card-claude')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-card-codex')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-card-muse')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-card-appbot')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-online-badge-muse')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-online-badge-openbot')), findsOneWidget);

      final cloudCat = find.byKey(const ValueKey('template-cat-cloud'));
      expect(tester.getSize(cloudCat).height, greaterThanOrEqualTo(48));
      await tester.ensureVisible(cloudCat);
      await tester.tap(cloudCat);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('template-card-muse')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-card-grokbot')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-card-openbot')), findsNothing);

      // Skip setup persists onboardingDismissed and closes sheet
      final skipBtn = find.byKey(const ValueKey('get-started-skip-btn'));
      await tester.ensureVisible(skipBtn);
      await tester.tap(skipBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('get-started-checklist-section')), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(kOnboardingDismissedPrefKey), isTrue);
    });

    testWidgets('HomeShell shows empty-bot Get Started prompt when live with 0 bots', (tester) async {
      final harness = _PostV080Harness(
        initialPeers: [
          {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
        ],
      );
      final controller = await harness.createController(lang: AppLanguage.ko);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.light,
            home: HomeShell(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final btn = find.byKey(const ValueKey('home-empty-bot-get-started-btn'));
      expect(btn, findsOneWidget);
      expect(tester.getSize(btn).height, greaterThanOrEqualTo(48));
      await tester.tap(btn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('get-started-checklist-section')), findsOneWidget);
    });
  });

  group('3. CLI Persistent Daemon Management UI & Models', () {
    test('PeerInfo parses optional host_capabilities & desired_cli_bots with backward-compatible defaults', () {
      final legacy = PeerInfo.fromJson({'id': 'h0', 'kind': 'openbot-host', 'status': 'online'});
      expect(legacy.hostCapabilities, isNull);
      expect(legacy.desiredCliBots, isEmpty);

      final rich = PeerInfo.fromJson({
        'id': 'h1',
        'kind': 'openbot-host',
        'status': 'online',
        'host_capabilities': {
          'installed_clis': ['claude', {'cli': 'codex', 'version': '1.0'}],
          'managed_bots': [
            {'cli': 'claude', 'alias': 'Lead', 'cwd': '~/app', 'status': 'running'},
          ],
        },
        'desired_cli_bots': [
          {'cli': 'claude', 'alias': 'Lead', 'cwd': '~/app', 'enabled': true, 'auto_approve': true},
        ],
      });
      expect(rich.hostCapabilities!.installedClis.length, 2);
      expect(rich.hostCapabilities!.managedBots.single.status, 'running');
      expect(rich.desiredCliBots.single.autoApprove, isTrue);

      // installed: false (without available key) MUST parse as available == false
      final uninstalledCli = HostInstalledCli.fromDynamic({
        'cli': 'codex',
        'installed': false,
        'version': '',
      });
      expect(uninstalledCli.cli, 'codex');
      expect(uninstalledCli.available, isFalse);

      final installedCli = HostInstalledCli.fromDynamic({
        'cli': 'claude',
        'installed': true,
        'version': '2.1.0',
      });
      expect(installedCli.available, isTrue);

      // HostManagedCliBot reads agent_id first and serializes BOTH agent_id & alias across renames
      final bot = HostManagedCliBot.fromJson({
        'agent_id': 'alpha-keep',
        'id': 'legacy-ignored',
        'alias': 'Alpha',
        'cli': 'claude',
        'cwd': '~/work',
        'enabled': true,
        'auto_approve': false,
      });
      expect(bot.id, 'alpha-keep');
      final renamedJson = bot.copyWith(alias: 'Alpha Renamed').toJson();
      expect(renamedJson['agent_id'], 'alpha-keep');
      expect(renamedJson['alias'], 'Alpha Renamed');
    });

    test('DemoHubApiClient implements updateHostCliBots parity', () async {
      final demo = DemoHubApiClient(korean: true);
      addTearDown(demo.close);
      final res = await demo.updateHostCliBots('host-demo', [
        {'cli': 'codex', 'alias': 'Codex-Demo', 'cwd': '~', 'enabled': true, 'auto_approve': false},
      ]);
      expect(res['ok'], isTrue);
      expect(res['host_id'], 'host-demo');
    });

    testWidgets('PeersTab host card opens _HostCliDaemonSheet with 1-tap Register, ON/OFF, cwd, auto_approve, and Save', (tester) async {
      final harness = _PostV080Harness();
      final controller = await harness.createController(lang: AppLanguage.ko);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: PeersTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final manageBtn = find.byKey(const ValueKey('peer-manage-cli-btn'));
      expect(manageBtn, findsOneWidget);
      expect(tester.getSize(manageBtn).height, greaterThanOrEqualTo(48));

      await tester.tap(manageBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('host-cli-daemon-sheet')), findsOneWidget);

      // 1-tap Register codex CLI
      final regCodex = find.byKey(const ValueKey('cli-daemon-register-codex'));
      expect(regCodex, findsOneWidget);
      expect(tester.getSize(regCodex).height, greaterThanOrEqualTo(48));
      await tester.tap(regCodex);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('cli-daemon-bot-card-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('cli-daemon-bot-card-1')), findsOneWidget);

      // Edit cwd, toggle enabled OFF on bot 0, toggle auto_approve ON on bot 1
      final cwd1 = find.byKey(const ValueKey('cli-daemon-cwd-field-1'));
      await tester.ensureVisible(cwd1);
      await tester.enterText(cwd1, '~/repos/backend');
      await tester.pumpAndSettle();

      final autoApprove1 = find.byKey(const ValueKey('cli-daemon-auto-approve-switch-1'));
      await tester.ensureVisible(autoApprove1);
      await tester.tap(autoApprove1);
      await tester.pumpAndSettle();

      final saveBtn = find.byKey(const ValueKey('cli-daemon-save-btn'));
      expect(tester.getSize(saveBtn).height, greaterThanOrEqualTo(48));
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      expect(harness.cliBotsUpdates, hasLength(1));
      expect(harness.cliBotsUpdates.single['path'], '/api/hosts/host-mac/cli-bots');
      final sentBots = (harness.cliBotsUpdates.single['body'] as Map)['bots'] as List;
      expect(sentBots, hasLength(2));
      expect((sentBots[0] as Map)['agent_id'], 'cli-bot-1');
      expect((sentBots[0] as Map)['alias'], 'Claude-Lead');
      expect((sentBots[1] as Map)['cli'], 'codex');
      expect((sentBots[1] as Map)['cwd'], '~/repos/backend');
      expect((sentBots[1] as Map)['auto_approve'], isTrue);
    });
  });

  group(
    '3b. PeersTab Host Group Inline Sub-Bot & CLI 1-Tap Add (Web Topology Parity)',
    () {
      test(
        'childPeersOf + registerHostAgent posts host_id/agent_id with Web-parity alias and refreshes',
        () async {
          final harness = _PostV080Harness();
          final controller = await harness.createController(lang: AppLanguage.ko);
          addTearDown(controller.dispose);

          final host = controller.peers.firstWhere((p) => p.id == 'host-mac');
          expect(host.hostAgents.length, 3);
          expect(
            controller.childPeersOf('host-mac').map((p) => p.agentId).toList(),
            ['agent-open'],
          );
          expect(controller.childPeersOf('unknown-host'), isEmpty);

          final beforeFetches = harness.snapshotFetchCount;
          final created = await controller.registerHostAgent(
            host,
            host.hostAgents['agent-alpha']!,
          );

          expect(harness.peerCreateCount, 1);
          final posted = harness.createdPeers.single;
          expect(posted['host_id'], 'host-mac');
          expect(posted['agent_id'], 'agent-alpha');
          expect(posted['kind'], 'openbot');
          expect(posted['role'], 'openbot');
          // Web parity: '${host.label}-${sanitized agent name}'.
          expect(posted['alias'], 'Mac Studio-Alpha-Coder');
          expect(created.hostId, 'host-mac');
          expect(created.agentId, 'agent-alpha');
          // Snapshot refreshed after registration so the child shows up.
          expect(harness.snapshotFetchCount, greaterThan(beforeFetches));

          // Aliases stay <= 64 chars and fall back to the agent id.
          final longHost = PeerInfo(
            id: 'host-long',
            alias: List<String>.filled(70, 'H').join(),
            kind: 'openbot-host',
            status: 'online',
          );
          final longPeer = await controller.registerHostAgent(
            longHost,
            HostAgentMeta(id: 'agent-x', name: List<String>.filled(100, 'a').join()),
          );
          expect(longPeer.alias!.length, lessThanOrEqualTo(64));
        },
      );

      test(
        'registerHostAgent rejects offline hosts with a clear Korean message',
        () async {
          final harness = _PostV080Harness(hostOnline: false);
          final controller = await harness.createController(lang: AppLanguage.ko);
          addTearDown(controller.dispose);

          final host = controller.peers.firstWhere((p) => p.id == 'host-mac');
          expect(host.isOnline, isFalse);
          await expectLater(
            controller.registerHostAgent(
              host,
              host.hostAgents['agent-alpha']!,
            ),
            throwsA(
              isA<HubApiException>().having(
                (e) => e.message,
                'message',
                contains('오프라인'),
              ),
            ),
          );
          expect(harness.peerCreateCount, 0);
        },
      );

      testWidgets(
        'shows unregistered host_agents inline and 1-tap 등록 posts host_id/agent_id then refreshes',
        (tester) async {
          final harness = _PostV080Harness();
          final controller = await harness.createController(lang: AppLanguage.ko);
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            ListenableBuilder(
              listenable: controller,
              builder: (_, _) => MaterialApp(
                theme: buildLightTheme(),
                darkTheme: buildDarkTheme(),
                themeMode: ThemeMode.light,
                home: PeersTab(controller: controller),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final scrollable = find.byType(Scrollable).first;
          final registerAlpha = find.byKey(
            const ValueKey('peers-host-agent-register-host-mac-agent-alpha'),
          );
          await tester.scrollUntilVisible(
            registerAlpha,
            160,
            scrollable: scrollable,
          );
          await tester.pumpAndSettle();

          // Both unregistered agents are rendered inline; the registered one
          // ('agent-open') is not offered again.
          expect(registerAlpha, findsOneWidget);
          expect(
            find.byKey(
              const ValueKey('peers-host-agent-register-host-mac-agent-beta'),
            ),
            findsOneWidget,
          );
          expect(
            find.byKey(
              const ValueKey('peers-host-agent-register-host-mac-agent-open'),
            ),
            findsNothing,
          );
          // Compact labels + optional tap target (36..48).
          final regSize = tester.getSize(registerAlpha);
          expect(regSize.height, greaterThanOrEqualTo(36));
          expect(regSize.width, greaterThan(0));

          final beforeFetches = harness.snapshotFetchCount;
          await tester.tap(registerAlpha);
          await tester.pumpAndSettle();

          expect(harness.peerCreateCount, 1);
          expect(harness.createdPeers.single['host_id'], 'host-mac');
          expect(harness.createdPeers.single['agent_id'], 'agent-alpha');
          expect(harness.snapshotFetchCount, greaterThan(beforeFetches));
          expect(find.byType(SnackBar), findsOneWidget);

          // After the refresh the freshly registered agent is no longer listed
          // as unregistered.
          await tester.pumpAndSettle(const Duration(seconds: 5));
          expect(
            find.byKey(
              const ValueKey('peers-host-agent-register-host-mac-agent-alpha'),
            ),
            findsNothing,
          );
        },
      );

      testWidgets(
        'offline host hides the 등록 button and shows a muted 오프라인 hint',
        (tester) async {
          final harness = _PostV080Harness(hostOnline: false);
          final controller = await harness.createController(lang: AppLanguage.ko);
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: ThemeMode.dark,
              home: PeersTab(controller: controller),
            ),
          );
          await tester.pumpAndSettle();

          final rowAlpha = find.byKey(
            const ValueKey('peers-host-agent-row-host-mac-agent-alpha'),
          );
          await tester.scrollUntilVisible(
            rowAlpha,
            160,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();
          expect(rowAlpha, findsOneWidget);
          expect(
            find.byKey(
              const ValueKey('peers-host-agent-register-host-mac-agent-alpha'),
            ),
            findsNothing,
          );
          expect(
            find.descendant(
              of: rowAlpha,
              matching: find.text('오프라인'),
            ),
            findsOneWidget,
          );
          // Offline hosts never expose the installed-CLI quick-add chips.
          expect(
            find.byKey(const ValueKey('peers-host-cli-add-host-mac-codex')),
            findsNothing,
          );
        },
      );

      testWidgets(
        'installed_clis quick-add sends existing + new CLI daemons without clobbering',
        (tester) async {
          final harness = _PostV080Harness();
          final controller = await harness.createController(lang: AppLanguage.ko);
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: ThemeMode.light,
              home: PeersTab(controller: controller),
            ),
          );
          await tester.pumpAndSettle();

          final codexChip = find.byKey(
            const ValueKey('peers-host-cli-add-host-mac-codex'),
          );
          await tester.scrollUntilVisible(
            codexChip,
            160,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();
          expect(codexChip, findsOneWidget);
          expect(
            find.byKey(const ValueKey('peers-host-cli-add-host-mac-claude')),
            findsOneWidget,
          );

          await tester.tap(codexChip);
          await tester.pumpAndSettle();

          expect(harness.cliBotsUpdates, hasLength(1));
          expect(
            harness.cliBotsUpdates.single['path'],
            '/api/hosts/host-mac/cli-bots',
          );
          final bots =
              (harness.cliBotsUpdates.single['body'] as Map)['bots'] as List;
          expect(bots, hasLength(2));
          // Existing daemon preserved verbatim (id + alias + cwd).
          expect((bots[0] as Map)['agent_id'], 'cli-bot-1');
          expect((bots[0] as Map)['alias'], 'Claude-Lead');
          expect((bots[0] as Map)['cwd'], '~/work/app');
          // Appended daemon follows the _registerCli alias scheme.
          expect((bots[1] as Map)['cli'], 'codex');
          expect((bots[1] as Map)['alias'], 'Codex-Daemon');
          expect((bots[1] as Map)['name'], 'Codex-Daemon');
          expect((bots[1] as Map)['cwd'], '~');
          expect((bots[1] as Map)['enabled'], isTrue);
          expect((bots[1] as Map)['auto_approve'], isFalse);
          expect(find.byType(SnackBar), findsOneWidget);
        },
      );

      testWidgets(
        'host header shows 등록 M/N and CLI K pills with ZERO overflow at 360x640 @ 1.3x (Light & Dark)',
        (tester) async {
          tester.view.physicalSize = const Size(360, 640);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final harness = _PostV080Harness();
          final controller = await harness.createController(lang: AppLanguage.ko);
          addTearDown(controller.dispose);

          for (final mode in [ThemeMode.light, ThemeMode.dark]) {
            await tester.pumpWidget(
              MaterialApp(
                theme: buildLightTheme(),
                darkTheme: buildDarkTheme(),
                themeMode: mode,
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: const TextScaler.linear(1.3),
                  ),
                  child: child!,
                ),
                home: PeersTab(controller: controller),
              ),
            );
            await tester.pumpAndSettle();

            final scrollable = find.byType(Scrollable).first;
            final agentsPill = find.byKey(
              const ValueKey('peers-host-agents-pill-host-mac'),
            );
            await tester.scrollUntilVisible(
              agentsPill,
              100,
              scrollable: scrollable,
            );
            await tester.pumpAndSettle();
            expect(agentsPill, findsOneWidget);
            expect(
              tester.widget<Text>(
                find.descendant(of: agentsPill, matching: find.byType(Text)),
              ).data,
              '등록 1/3',
            );
            final cliPill = find.byKey(
              const ValueKey('peers-host-cli-pill-host-mac'),
            );
            expect(cliPill, findsOneWidget);
            expect(
              tester.widget<Text>(
                find.descendant(of: cliPill, matching: find.byType(Text)),
              ).data,
              'CLI 2',
            );
            expect(tester.takeException(), isNull, reason: 'header in $mode');

            final registerAlpha = find.byKey(
              const ValueKey('peers-host-agent-register-host-mac-agent-alpha'),
            );
            await tester.scrollUntilVisible(
              registerAlpha,
              120,
              scrollable: scrollable,
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull, reason: 'host rows in $mode');

            final codexChip = find.byKey(
              const ValueKey('peers-host-cli-add-host-mac-codex'),
            );
            await tester.scrollUntilVisible(
              codexChip,
              120,
              scrollable: scrollable,
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull, reason: 'cli chips in $mode');
            // Chips stay inside the card bounds.
            final cardRect = tester.getRect(
              find.byKey(const ValueKey('peers-host-inline-host-mac')),
            );
            final chipRect = tester.getRect(codexChip);
            expect(chipRect.left, greaterThanOrEqualTo(cardRect.left));
            expect(chipRect.right, lessThanOrEqualTo(cardRect.right));
          }
        },
      );
    },
  );

  group('4. Responsive Zero-Overflow Sweep (360x640 @ 1.3x & 1024x768, Light & Dark)', () {
    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      for (final cfg in [
        (name: 'phone-360x640-1.3x', size: const Size(360, 640), scale: 1.3),
        (name: 'tablet-1024x768', size: const Size(1024, 768), scale: 1.0),
      ]) {
        testWidgets('Get Started sheet & CLI Daemon sheet zero-overflow on ${cfg.name} (${mode.name})', (tester) async {
          tester.view.physicalSize = cfg.size;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final harness = _PostV080Harness();
          final controller = await harness.createController(lang: AppLanguage.ko);
          addTearDown(controller.dispose);

          final overflowErrors = <FlutterErrorDetails>[];
          final origOnError = FlutterError.onError;
          FlutterError.onError = (details) {
            if (details.toString().contains('overflowed')) {
              overflowErrors.add(details);
            }
            origOnError?.call(details);
          };
          addTearDown(() => FlutterError.onError = origOnError);

          // 1) HubsTab -> Get Started sheet
          await tester.pumpWidget(
            MediaQuery(
              data: MediaQueryData(
                size: cfg.size,
                textScaler: TextScaler.linear(cfg.scale),
              ),
              child: MaterialApp(
                theme: buildLightTheme(),
                darkTheme: buildDarkTheme(),
                themeMode: mode,
                home: Scaffold(body: HubsTab(controller: controller)),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('get-started-open-btn')));
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('get-started-checklist-section')), findsOneWidget);
          await tester.tap(find.byKey(const ValueKey('get-started-close-btn')));
          await tester.pumpAndSettle();

          // 2) PeersTab -> CLI Daemon sheet
          await tester.pumpWidget(
            MediaQuery(
              data: MediaQueryData(
                size: cfg.size,
                textScaler: TextScaler.linear(cfg.scale),
              ),
              child: MaterialApp(
                theme: buildLightTheme(),
                darkTheme: buildDarkTheme(),
                themeMode: mode,
                home: PeersTab(controller: controller),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final manageBtn = find.byKey(const ValueKey('peer-manage-cli-btn'));
          await tester.scrollUntilVisible(
            manageBtn,
            180,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();
          await tester.tap(manageBtn);
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('host-cli-daemon-sheet')), findsOneWidget);

          expect(overflowErrors, isEmpty);
        });
      }
    }
  });
}
