import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

http.Response _json(Object data, [int status = 200]) => http.Response(
  jsonEncode(data),
  status,
  headers: const {'content-type': 'application/json; charset=utf-8'},
);

Future<HubController> _demoController({bool korean = true}) async {
  SharedPreferences.setMockInitialValues({});
  final controller = HubController(
    enableNotifications: false,
    defaultLanguage: korean ? AppLanguage.ko : AppLanguage.en,
    clientFactory: (_) =>
        DemoHubApiClient(korean: korean, replyDelay: Duration.zero),
  );
  await controller.init();
  await controller.enterDemoMode();
  return controller;
}

Future<void> _pumpHubsTab(WidgetTester tester, HubController controller) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildDarkTheme(),
      home: Scaffold(body: HubsTab(controller: controller)),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openTelephonySheet(
  WidgetTester tester,
  HubController controller,
) async {
  await _pumpHubsTab(tester, controller);
  await tester.dragUntilVisible(
    find.byKey(const ValueKey('hubs-telephony-settings-btn')),
    find.byType(ListView).first,
    const Offset(0, -180),
  );
  await tester.pumpAndSettle();
  expect(
    find.byKey(const ValueKey('hubs-telephony-settings-tile')),
    findsOneWidget,
  );
  await tester.tap(find.byKey(const ValueKey('hubs-telephony-settings-btn')));
  await tester.pumpAndSettle();
}

Future<void> _ensureVisible(WidgetTester tester, Key key) async {
  await tester.ensureVisible(find.byKey(key));
  await tester.pumpAndSettle();
}

String _visibleText(WidgetTester tester) {
  final text = tester
      .widgetList<Text>(find.byType(Text))
      .map((w) => w.data ?? '')
      .join('\n');
  final selectable = tester
      .widgetList<SelectableText>(find.byType(SelectableText))
      .map((w) => w.data ?? '')
      .join('\n');
  return '$text\n$selectable';
}

class _LegacyTelephonyDemoClient extends DemoHubApiClient {
  _LegacyTelephonyDemoClient() : super(replyDelay: Duration.zero);

  @override
  Future<TelephonyConfig> fetchTelephonyConfig() async {
    throw HubApiException('not found', statusCode: 404);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TelephonyConfig', () {
    test(
      'fromJson parses hub payloads and tolerates allowed number formats',
      () {
        final cfg = TelephonyConfig.fromJson({
          'enabled': true,
          'configured': true,
          'has_secret': true,
          'secret_masked': '••••••••key4',
          'secret_source': 'config',
          'webhook_url': 'https://hub.example.com/api/webhooks/telephony',
          'mcp_url': 'https://hub.example.com/mcp',
          'default_peer_id': 'builder',
          'max_per_hour': 42,
          'allowed_numbers': ['010-1111-2222', '010-3333-4444'],
          'mcp_allowed_hosts_configured': true,
          'deliveries_last_hour': 7,
          'updated_at': '2026-01-02T03:04:05Z',
          'webhook_secret': 'full-secret',
        });

        expect(cfg.enabled, isTrue);
        expect(cfg.configured, isTrue);
        expect(cfg.hasSecret, isTrue);
        expect(cfg.secretMasked, '••••••••key4');
        expect(cfg.webhookUrl, contains('/api/webhooks/telephony'));
        expect(cfg.defaultPeerId, 'builder');
        expect(cfg.maxPerHour, 42);
        expect(cfg.allowedNumbers, ['010-1111-2222', '010-3333-4444']);
        expect(cfg.deliveriesLastHour, 7);
        expect(cfg.revealedSecret, 'full-secret');

        final stringAllowed = TelephonyConfig.fromJson({
          'enabled': false,
          'allowed_numbers': '010-1111-2222, 010-3333-4444\n010-5555-6666',
        });
        expect(stringAllowed.allowedNumbers, [
          '010-1111-2222',
          '010-3333-4444',
          '010-5555-6666',
        ]);
      },
    );
  });

  group('HubApiClient telephony contract', () {
    test(
      'reveal and test POSTs always send JSON content type and an object body',
      () async {
        final requests = <http.Request>[];
        final mock = MockClient((req) async {
          requests.add(req);
          if (req.url.path == '/api/telephony/config/reveal') {
            return _json({'ok': true, 'webhook_secret': 'revealed-secret'});
          }
          if (req.url.path == '/api/telephony/test') {
            return _json({'ok': true, 'summary': 'sent'});
          }
          return _json({'ok': false}, 404);
        });
        final client = HubApiClient(
          baseUrl: 'https://hub.example.com',
          token: 'token',
          httpClient: mock,
        );

        expect(await client.revealTelephonySecret(), 'revealed-secret');
        expect((await client.sendTelephonyTestAlert())['ok'], isTrue);
        expect(requests, hasLength(2));

        for (final req in requests) {
          expect(req.method, 'POST');
          expect(req.body, '{}');
          final contentType = req.headers.entries
              .firstWhere((entry) => entry.key.toLowerCase() == 'content-type')
              .value;
          expect(contentType, 'application/json');
        }
        expect(requests[0].url.path, '/api/telephony/config/reveal');
        expect(requests[1].url.path, '/api/telephony/test');
      },
    );
  });

  group('Demo telephony behavior', () {
    test(
      'is stateful: enable generates key, rotate changes it, test counts deliveries',
      () async {
        final demo = DemoHubApiClient(replyDelay: Duration.zero);
        addTearDown(demo.close);

        await expectLater(
          demo.revealTelephonySecret(),
          throwsA(
            isA<HubApiException>().having((e) => e.statusCode, 'status', 404),
          ),
        );

        final enabled = await demo.saveTelephonyConfig(enabled: true);
        expect(enabled.enabled, isTrue);
        expect(enabled.hasSecret, isTrue);
        expect(enabled.revealedSecret, startsWith('demo-010-connect-key-'));
        expect(await demo.revealTelephonySecret(), enabled.revealedSecret);

        final rotated = await demo.saveTelephonyConfig(rotateSecret: true);
        expect(rotated.revealedSecret, isNotNull);
        expect(rotated.revealedSecret, isNot(enabled.revealedSecret));

        final saved = await demo.saveTelephonyConfig(
          defaultPeerId: 'builder',
          maxPerHour: 12,
          allowedNumbers: ['010-1111-2222', '010-3333-4444'],
        );
        expect(saved.defaultPeerId, 'builder');
        expect(saved.maxPerHour, 12);
        expect(saved.allowedNumbers, hasLength(2));

        final result = await demo.sendTelephonyTestAlert();
        expect(result['ok'], isTrue);
        expect(result['target_id'], 'builder');
        expect(result['summary'], contains('Builder'));
        final after = await demo.fetchTelephonyConfig();
        expect(after.deliveriesLastHour, 1);
      },
    );

    test(
      'HubController refresh is fail-open for older hubs returning 404',
      () async {
        SharedPreferences.setMockInitialValues({});
        final controller = HubController(
          enableNotifications: false,
          clientFactory: (_) => _LegacyTelephonyDemoClient(),
        );
        addTearDown(controller.dispose);

        await controller.init();
        await controller.enterDemoMode();
        await expectLater(controller.refreshTelephonyConfig(), completes);

        expect(controller.connectionState, HubConnectionState.live);
        expect(controller.telephonyConfig.enabled, isFalse);
        expect(controller.telephonyConfig.hasSecret, isFalse);
      },
    );
  });

  group('Telephony settings sheet', () {
    testWidgets(
      'HubsTab opens sheet and completes the Korean 010 flow end-to-end',
      (tester) async {
        final controller = await _demoController();
        addTearDown(controller.dispose);
        await _openTelephonySheet(tester, controller);

        expect(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text('📞 전화·문자(010) 연동'),
          ),
          findsOneWidget,
        );
        expect(find.text('꺼짐'), findsWidgets);
        expect(
          find.byKey(const ValueKey('telephony-enabled-switch')),
          findsOneWidget,
        );

        final bodyBefore = _visibleText(tester).toLowerCase();
        expect(bodyBefore.contains('ssh'), isFalse);
        expect(bodyBefore.contains('peers_telephony_'), isFalse);
        expect(bodyBefore.contains('export '), isFalse);

        await tester.tap(
          find.byKey(const ValueKey('telephony-enabled-switch')),
        );
        await tester.pumpAndSettle();

        expect(controller.telephonyConfig.enabled, isTrue);
        expect(
          controller.telephonyConfig.revealedSecret,
          startsWith('demo-010-connect-key-'),
        );
        expect(find.text('켜짐'), findsWidgets);
        expect(
          find.byKey(const ValueKey('telephony-new-key-banner')),
          findsOneWidget,
        );

        final firstSecret = controller.telephonyConfig.revealedSecret!;
        await _ensureVisible(
          tester,
          const ValueKey('telephony-secret-reveal-btn'),
        );
        await tester.tap(
          find.byKey(const ValueKey('telephony-secret-reveal-btn')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('telephony-secret-reveal-btn')),
        );
        await tester.pumpAndSettle();
        expect(controller.telephonyConfig.revealedSecret, firstSecret);

        await tester.tap(
          find.byKey(const ValueKey('telephony-secret-rotate-btn')),
        );
        await tester.pumpAndSettle();
        final rotatedSecret = controller.telephonyConfig.revealedSecret;
        expect(rotatedSecret, isNotNull);
        expect(rotatedSecret, isNot(firstSecret));

        await _ensureVisible(
          tester,
          const ValueKey('telephony-hourly-limit-field'),
        );
        await tester.enterText(
          find.byKey(const ValueKey('telephony-hourly-limit-field')),
          '12',
        );
        await tester.enterText(
          find.byKey(const ValueKey('telephony-allowed-numbers-field')),
          '010-1111-2222\n010-3333-4444',
        );

        await _ensureVisible(tester, const ValueKey('telephony-save-btn'));
        await tester.tap(find.byKey(const ValueKey('telephony-save-btn')));
        await tester.pumpAndSettle();

        expect(controller.telephonyConfig.maxPerHour, 12);
        expect(controller.telephonyConfig.allowedNumbers, [
          '010-1111-2222',
          '010-3333-4444',
        ]);
        expect(
          find.byKey(const ValueKey('telephony-enabled-switch')),
          findsNothing,
        );

        await tester.tap(
          find.byKey(const ValueKey('hubs-telephony-settings-btn')),
        );
        await tester.pumpAndSettle();
        await _ensureVisible(tester, const ValueKey('telephony-test-btn'));
        await tester.tap(find.byKey(const ValueKey('telephony-test-btn')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('telephony-test-success-banner')),
          findsOneWidget,
        );
        expect(controller.telephonyConfig.deliveriesLastHour, 1);
      },
    );

    testWidgets(
      'renders English labels and no terminal or environment instructions',
      (tester) async {
        final controller = await _demoController(korean: false);
        addTearDown(controller.dispose);
        await _openTelephonySheet(tester, controller);

        expect(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text('📞 Phone · SMS (010) Bridge'),
          ),
          findsOneWidget,
        );
        expect(find.text('Use 010 bridge'), findsOneWidget);
        expect(find.text('System All'), findsOneWidget);
        expect(find.text('Hourly alert limit'), findsOneWidget);
        expect(find.text('Test alert'), findsOneWidget);
        expect(find.text('Save'), findsOneWidget);

        final body = _visibleText(tester).toLowerCase();
        expect(body.contains('ssh'), isFalse);
        expect(body.contains('cli'), isFalse);
        expect(body.contains('peers_telephony_'), isFalse);
        expect(body.contains('export '), isFalse);
      },
    );
  });
}
