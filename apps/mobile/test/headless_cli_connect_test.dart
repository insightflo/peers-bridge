import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

const _secretToken = 'headless-secret-hub-token-4242';

Future<HubController> _createHeadlessController({
  String token = _secretToken,
  AppLanguage language = AppLanguage.ko,
}) async {
  SharedPreferences.setMockInitialValues({
    'peers_bridge.lang': language == AppLanguage.en ? 'en' : 'ko',
  });
  final mock = MockClient((req) async {
    final path = req.url.path;
    if (path.endsWith('/api/snapshot')) {
      return http.Response(
        jsonEncode({
          'peers': [
            {
              'id': 'pc-bot-1',
              'alias': 'Headless Bot',
              'role': 'cli',
              'kind': 'service',
              'status': 'online',
            },
          ],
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
    name: 'Headless Hub',
  );
  return controller;
}

Future<void> _openConnectSheet(WidgetTester tester) async {
  final btn = find.byKey(const ValueKey('peer-mcp-pc-bot-1'));
  await tester.ensureVisible(btn);
  await tester.pumpAndSettle();
  await tester.tap(btn);
  await tester.pumpAndSettle();
}

String _launcherText(WidgetTester tester) {
  final widget = tester.widget<SelectableText>(
    find.byKey(const ValueKey('connect-cli-bot-command')),
  );
  return widget.data!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('HubController Headless CLI command builder', () {
    test(
      'default stays --cli, headless:true emits --headless, and grok is supported',
      () async {
        final controller = await _createHeadlessController();
        addTearDown(controller.dispose);

        final defaultCmd = controller.buildPcLauncherCommand(
          cli: 'codex',
          peerLabel: 'CLI',
          includeToken: true,
        );
        expect(defaultCmd, contains('--cli codex'));
        expect(defaultCmd, isNot(contains('--headless')));

        final headlessCmd = controller.buildPcLauncherCommand(
          cli: 'codex',
          peerLabel: 'CLI',
          includeToken: true,
          headless: true,
        );
        expect(headlessCmd, contains('--headless codex'));
        expect(headlessCmd, isNot(contains('--cli codex')));
        expect(headlessCmd, contains('--setup-mcp'));

        final grokDefault = controller.buildPcLauncherCommand(
          cli: 'grok',
          peerLabel: 'Grok-Bot',
          includeToken: true,
        );
        expect(grokDefault, contains('--cli grok'));

        final grokHeadless = controller.buildPcLauncherCommand(
          cli: 'grok',
          peerLabel: 'Grok-Bot',
          includeToken: false,
          headless: true,
        );
        expect(grokHeadless, contains('--headless grok'));
        expect(grokHeadless, contains('<YOUR_HUB_TOKEN>'));
        expect(grokHeadless, isNot(contains(_secretToken)));

        // Existing dedicated modes must not be rewritten by the headless flag.
        final herdrCmd = controller.buildPcLauncherCommand(
          cli: 'herdr',
          peerLabel: 'Herdr-PC',
          headless: true,
        );
        expect(herdrCmd, contains('--herdr'));

        final hermesCmd = controller.buildPcLauncherCommand(
          cli: 'hermes',
          peerLabel: 'Hermes',
          headless: true,
        );
        expect(hermesCmd, contains('--hermes'));

        final openbotCmd = controller.buildPcLauncherCommand(
          cli: 'openbot',
          peerLabel: 'Host',
          headless: true,
        );
        expect(openbotCmd, contains('--openbot'));
      },
    );
  });

  group('PeersTab Headless CLI connect UI', () {
    testWidgets(
      'shows Headless CLI toggle + Grok and keeps default --cli green',
      (tester) async {
        final controller = await _createHeadlessController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: Scaffold(body: PeersTab(controller: controller)),
          ),
        );
        await tester.pumpAndSettle();
        await _openConnectSheet(tester);

        expect(find.textContaining('허더(Herdr) 터미널 없이'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('connect-cli-chip-grok')),
          findsOneWidget,
        );
        expect(find.text('Grok (Headless)'), findsOneWidget);
        expect(find.text('Herdr (실시간 터미널)'), findsOneWidget);

        // Default: existing --cli behaviour is untouched.
        expect(_launcherText(tester), contains('--cli auto'));

        final headlessChip = find.byKey(
          const ValueKey('connect-pc-headless-chip'),
        );
        await tester.ensureVisible(headlessChip);
        await tester.tap(headlessChip);
        await tester.pumpAndSettle();
        expect(_launcherText(tester), contains('--headless auto'));
        expect(_launcherText(tester), isNot(contains('--cli auto')));

        final grokChip = find.byKey(const ValueKey('connect-cli-chip-grok'));
        await tester.ensureVisible(grokChip);
        await tester.tap(grokChip);
        await tester.pumpAndSettle();
        expect(_launcherText(tester), contains('--headless grok'));
      },
    );

    testWidgets(
      'zero RenderFlex overflow at 360x640 @ 1.3x with headless card',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        for (final lang in [AppLanguage.ko, AppLanguage.en]) {
          for (final theme in [buildLightTheme(), buildDarkTheme()]) {
            final controller = await _createHeadlessController(language: lang);
            addTearDown(controller.dispose);

            await tester.pumpWidget(
              MaterialApp(
                theme: theme,
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(
                    ctx,
                  ).copyWith(textScaler: const TextScaler.linear(1.3)),
                  child: child!,
                ),
                home: Scaffold(body: PeersTab(controller: controller)),
              ),
            );
            await tester.pumpAndSettle();
            await _openConnectSheet(tester);

            expect(
              find.byKey(const ValueKey('connect-pc-headless-chip')),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);

            // Close the sheet before re-pumping the next language/theme combo.
            if (find.byType(BottomSheet).evaluate().isNotEmpty) {
              Navigator.of(
                tester.element(find.byType(BottomSheet).first),
              ).pop();
              await tester.pumpAndSettle();
            }
          }
        }
      },
    );
  });
}
