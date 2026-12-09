import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

const _secretToken = 'super-secret-hub-token-987654';

List<String> _installClipboardSpy(WidgetTester tester) {
  final copies = <String>[];
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          final args = call.arguments as Map<dynamic, dynamic>?;
          final text = args?['text'] as String?;
          if (text != null) copies.add(text);
        }
        return null;
      });
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });
  return copies;
}

Future<HubController> _createGuideController({
  String token = _secretToken,
  AppLanguage language = AppLanguage.ko,
  List<Map<String, dynamic>>? peers,
}) async {
  SharedPreferences.setMockInitialValues({
    'peers_bridge.lang': language == AppLanguage.en ? 'en' : 'ko',
  });
  final peerList =
      peers ??
      [
        {
          'id': 'pc-bot-1',
          'alias': 'HermesBot',
          'role': 'cli',
          'kind': 'service',
          'status': 'online',
        },
      ];
  final mock = MockClient((req) async {
    final path = req.url.path;
    if (path.endsWith('/api/snapshot')) {
      return http.Response(
        jsonEncode({
          'peers': peerList,
          'rooms': const [],
          'recent_messages': const [],
          'tasks': const [],
          'task_counts': const {},
          'approvals': const [],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    if (path.endsWith('/api/peers') && req.method == 'POST') {
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      return http.Response(
        jsonEncode({
          'id': 'created-1',
          'alias': body['alias'] ?? 'CreatedBot',
          'role': body['role'] ?? 'cli',
          'kind': 'service',
          'status': 'offline',
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    return http.Response(
      '{}',
      200,
      headers: {'content-type': 'application/json'},
    );
  });

  final controller = HubController(
    enableNotifications: false,
    clientFactory: (profile) => HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: mock,
    ),
    standaloneUpdateFetcher: (_) async => null,
    defaultLanguage: language,
  );
  await controller.init();
  await controller.addAndActivateHub(
    url: 'https://hub.example.test',
    token: token,
    name: 'Guide Hub',
  );
  return controller;
}

Future<void> _openConnectSheetForPeer(
  WidgetTester tester,
  String peerId,
) async {
  final btn = find.byKey(ValueKey('peer-mcp-$peerId'));
  await tester.ensureVisible(btn);
  await tester.pumpAndSettle();
  await tester.tap(btn);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('HubController Host & Hermes pure builders', () {
    test(
      'buildPcLauncherCommand supports all targets and respects includeToken masking',
      () async {
        final controller = await _createGuideController(token: _secretToken);
        addTearDown(controller.dispose);

        final openbotCmd = controller.buildPcLauncherCommand(
          cli: 'openbot',
          peerLabel: 'My Mac',
          includeToken: true,
        );
        expect(openbotCmd, contains('--openbot'));
        expect(openbotCmd, contains("CLAUDE_PEERS_BROKER_AUTH=$_secretToken"));
        expect(openbotCmd, isNot(contains('--setup-mcp')));

        final hermesCmd = controller.buildPcLauncherCommand(
          cli: 'hermes',
          peerLabel: 'Hermes',
          includeToken: true,
        );
        expect(
          hermesCmd,
          contains(
            "connect --env-file ~/.peers-bridge/hub.env --hermes --name 'Hermes'",
          ),
        );
        expect(hermesCmd, contains(_secretToken));

        final hermesMasked = controller.buildPcLauncherCommand(
          cli: 'hermes',
          peerLabel: 'Hermes',
          includeToken: false,
        );
        expect(hermesMasked, contains('CLAUDE_PEERS_BROKER_AUTH=<YOUR_HUB_TOKEN>'));
        expect(hermesMasked, isNot(contains(_secretToken)));

        final herdrCmd = controller.buildPcLauncherCommand(
          cli: 'herdr',
          peerLabel: 'Herdr-PC',
          includeToken: false,
        );
        expect(herdrCmd, contains('--herdr'));
        expect(herdrCmd, contains('herdr.json'));
        expect(herdrCmd, contains('<YOUR_HUB_TOKEN>'));
        expect(herdrCmd, isNot(contains(_secretToken)));

        for (final cli in [
          'auto',
          'claude',
          'codex',
          'gemini',
          'agy',
          'pi',
          'opencode',
        ]) {
          final cmd = controller.buildPcLauncherCommand(
            cli: cli,
            peerLabel: 'CLI',
            includeToken: true,
          );
          expect(cmd, contains('--cli $cli'));
          expect(cmd, contains('--setup-mcp'));
        }
      },
    );

    test(
      'buildHermesPrerequisitesGuide (KO/EN) and buildPeersDoctorCommand match spec',
      () async {
        final controller = await _createGuideController();
        addTearDown(controller.dispose);

        for (final isEn in [false, true]) {
          final guide = controller.buildHermesPrerequisitesGuide(
            isEnglish: isEn,
          );
          expect(guide, contains('hermes config set API_SERVER_ENABLED true'));
          expect(
            guide,
            contains(
              'hermes config set API_SERVER_KEY "\$(openssl rand -hex 32)"',
            ),
          );
          expect(guide, contains('hermes gateway restart'));
          expect(guide, contains('8642'));
          expect(guide, contains('--profiles default,<name>'));
        }

        expect(
          controller.buildPeersDoctorCommand(),
          'peers doctor --env-file ~/.peers-bridge/hub.env',
        );
      },
    );
  });

  group('Mobile PeersTab Host & Hermes guide UX', () {
    testWidgets(
      'pc mode shows Host explainer, Hermes prerequisites + --hermes, Herdr --herdr, peers doctor, and masks real token when toggled OFF',
      (tester) async {
        tester.view.physicalSize = const Size(480, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final copies = _installClipboardSpy(tester);
        final controller = await _createGuideController(
          token: _secretToken,
          peers: [
            {
              'id': 'pc-bot-1',
              'alias': 'PC Builder',
              'role': 'cli',
              'kind': 'service',
              'status': 'online',
            },
          ],
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: Scaffold(body: PeersTab(controller: controller)),
          ),
        );
        await tester.pumpAndSettle();

        await _openConnectSheetForPeer(tester, 'pc-bot-1');

        // 1. Host explainer is visible in pc tab
        expect(
          find.byKey(const ValueKey('connect-pc-host-explainer')),
          findsOneWidget,
        );
        expect(
          find.textContaining('호스트(내 PC·서버)는 대상 기기에서 peers connect를 실행하면'),
          findsOneWidget,
        );

        // 2. Hermes chip renders prerequisite checklist + peers connect --hermes
        final hermesChip = find.byKey(const ValueKey('connect-cli-chip-hermes'));
        expect(hermesChip, findsOneWidget);
        await tester.tap(hermesChip);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('connect-hermes-prereq-card')),
          findsOneWidget,
        );
        final prereqText =
            tester
                .widget<SelectableText>(
                  find.byKey(const ValueKey('connect-hermes-prereq-text')),
                )
                .data ??
            '';
        expect(prereqText, contains('API_SERVER_ENABLED true'));
        expect(prereqText, contains('API_SERVER_KEY'));
        expect(prereqText, contains('8642'));
        expect(prereqText, contains('hermes gateway restart'));
        expect(prereqText, contains('--profiles default,<name>'));

        final hermesLauncherOn =
            tester
                .widget<SelectableText>(
                  find.byKey(const ValueKey('connect-cli-bot-command')),
                )
                .data ??
            '';
        expect(hermesLauncherOn, contains('--hermes'));
        expect(hermesLauncherOn, contains(_secretToken));

        // 3. Toggle "허브 토큰 자동 포함" OFF -> real token appears in NEITHER widget tree NOR clipboard
        final tokenSwitch = find.byKey(
          const ValueKey('connect-pc-include-token-switch'),
        );
        await tester.ensureVisible(tokenSwitch);
        await tester.tap(tokenSwitch);
        await tester.pumpAndSettle();

        final hermesLauncherOff =
            tester
                .widget<SelectableText>(
                  find.byKey(const ValueKey('connect-cli-bot-command')),
                )
                .data ??
            '';
        expect(hermesLauncherOff, contains('<YOUR_HUB_TOKEN>'));
        expect(hermesLauncherOff, isNot(contains(_secretToken)));
        expect(find.textContaining(_secretToken), findsNothing);

        final copyLauncherBtn = find.byKey(
          const ValueKey('connect-cli-bot-copy-btn'),
        );
        await tester.ensureVisible(copyLauncherBtn);
        await tester.tap(copyLauncherBtn);
        await tester.pumpAndSettle();

        expect(copies, isNotEmpty);
        expect(copies.last, contains('--hermes'));
        expect(copies.last, contains('<YOUR_HUB_TOKEN>'));
        expect(copies.last, isNot(contains(_secretToken)));

        // 4. Herdr chip renders --herdr and preserves masked token
        final herdrChip = find.byKey(const ValueKey('connect-cli-chip-herdr'));
        await tester.ensureVisible(herdrChip);
        await tester.tap(herdrChip);
        await tester.pumpAndSettle();

        final herdrLauncher =
            tester
                .widget<SelectableText>(
                  find.byKey(const ValueKey('connect-cli-bot-command')),
                )
                .data ??
            '';
        expect(herdrLauncher, contains('--herdr'));
        expect(herdrLauncher, contains('<YOUR_HUB_TOKEN>'));
        expect(herdrLauncher, isNot(contains(_secretToken)));

        // 5. peers doctor card present and copies exact command
        final doctorCard = find.byKey(const ValueKey('connect-pc-doctor-card'));
        await tester.ensureVisible(doctorCard);
        expect(doctorCard, findsOneWidget);
        final doctorCopyBtn = find.byKey(
          const ValueKey('connect-pc-doctor-copy-btn'),
        );
        await tester.ensureVisible(doctorCopyBtn);
        await tester.tap(doctorCopyBtn);
        await tester.pumpAndSettle();
        expect(copies.last, 'peers doctor --env-file ~/.peers-bridge/hub.env');
      },
    );

    testWidgets(
      'zero overflow at 360x640 @ 1.3x text scale in AddBotSheet and ConnectSheet (Hermes + token toggle)',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };

        try {
          final controller = await _createGuideController(
            token: _secretToken,
            language: AppLanguage.en,
            peers: [
              {
                'id': 'pc-bot-1',
                'alias': 'HermesNode',
                'role': 'cli',
                'kind': 'service',
                'status': 'online',
              },
            ],
          );
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            MaterialApp(
              theme: buildDarkTheme(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(1.3)),
                child: child!,
              ),
              home: Scaffold(body: PeersTab(controller: controller)),
            ),
          );
          await tester.pumpAndSettle();

          // Open AddBotSheet -> verify pc chip subtitle mentions OpenBot · Hermes · CLI & Host explainer
          await tester.tap(find.text('Register Bot'));
          await tester.pumpAndSettle();
          expect(find.text('OpenBot · Hermes · CLI'), findsOneWidget);

          final pcChip = find.byKey(const ValueKey('add-bot-type-chip-cli'));
          await tester.ensureVisible(pcChip);
          await tester.tap(pcChip);
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('add-bot-host-explainer')),
            findsOneWidget,
          );

          // Close AddBotSheet
          Navigator.of(
            tester.element(find.byKey(const ValueKey('add-bot-alias-field'))),
          ).pop();
          await tester.pumpAndSettle();

          // Open ConnectSheet in pc mode with Hermes selected at 360x640 @ 1.3x
          await _openConnectSheetForPeer(tester, 'pc-bot-1');
          final hermesChip = find.byKey(
            const ValueKey('connect-cli-chip-hermes'),
          );
          await tester.ensureVisible(hermesChip);
          await tester.tap(hermesChip);
          await tester.pumpAndSettle();

          expect(
            find.byKey(const ValueKey('connect-hermes-prereq-card')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('connect-pc-doctor-card')),
            findsOneWidget,
          );
        } finally {
          FlutterError.onError = prevOnError;
        }

        final overflowErrors = flutterErrors
            .where((e) => e.toString().toLowerCase().contains('overflow'))
            .toList();
        expect(
          overflowErrors,
          isEmpty,
          reason:
              'Expected zero RenderFlex overflows at 360x640 @ 1.3x: $overflowErrors',
        );
      },
    );
  });
}
