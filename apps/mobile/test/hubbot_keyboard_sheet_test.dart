import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/hubbot_ops_sheet.dart';
import 'package:peers_bridge_mobile/screens/hubbot_settings_sheet.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/app_sheet.dart';

Map<String, dynamic> _configPayload() => <String, dynamic>{
  'configured': true,
  'mode': 'autonomous',
  'provider': 'openai',
  'auth_type': 'api_key',
  'model': 'gpt-5.2',
  'base_url': 'https://api.server.example/v1',
  'api_key_set': true,
  'api_key_hint': 'sk-…server',
  'confirm_before_action': true,
  'auto_welcome': true,
  'proactive_watchdog': true,
  'stall_threshold_minutes': 25,
  'system_prompt': 'server prompt',
  'providers': [
    {'id': 'openai', 'label': 'OpenAI', 'auth_type': 'api_key'},
  ],
  'cli_status': [
    {'id': 'claude', 'label': 'Claude Code CLI', 'installed': true},
  ],
};

/// Minimal fake broker that can hold `GET /hubbot/config` behind a gate so a
/// background refresh lands *after* the user has already typed into a field.
class _FakeHub {
  _FakeHub({this.configGate});

  final Completer<void>? configGate;
  final List<StreamController<List<int>>> _sse = [];

  http.StreamedResponse _json(Object data, [int status = 200]) {
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(data))),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient.streaming((req, bodyStream) async {
      await bodyStream.bytesToString();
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
          'peers': const [],
          'recent_messages': const [],
          'rooms': const [],
          'tasks': const [],
          'task_counts': const {},
        });
      }
      if (p == '/hubbot/config' && req.method == 'GET') {
        final gate = configGate;
        if (gate != null) await gate.future;
        return _json(_configPayload());
      }
      if (p == '/api/version') {
        return _json({
          'server_version': '0.0.0-test',
          'app_version': '0.0.0-test',
          'update_available': false,
        });
      }
      if (p == '/api/voice/config') return _json({'livekit_enabled': false});
      if (p == '/api/telephony/config') return _json({'enabled': false});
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

const _openSheetKey = ValueKey('hubbot-keyboard-test-open');

/// Opens a sheet through the real [showAppModalBottomSheet] route.
Future<void> _openSheet(
  WidgetTester tester, {
  required Size screenSize,
  double textScale = 1.0,
  required WidgetBuilder sheetBuilder,
  bool settle = true,
}) async {
  tester.view.physicalSize = screenSize;
  tester.view.devicePixelRatio = 1.0;
  tester.view.padding = const FakeViewPadding(bottom: 48);
  tester.view.viewPadding = const FakeViewPadding(bottom: 48);
  tester.view.viewInsets = FakeViewPadding.zero;

  await tester.pumpWidget(
    MaterialApp(
      theme: buildLightTheme(),
      builder: (ctx, child) => MediaQuery(
        data: MediaQuery.of(
          ctx,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (ctx) => Align(
            alignment: Alignment.center,
            child: ElevatedButton(
              key: _openSheetKey,
              onPressed: () => showAppModalBottomSheet<void>(
                context: ctx,
                builder: sheetBuilder,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );

  await tester.tap(find.byKey(_openSheetKey));
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }
}

Future<void> _openKeyboard(WidgetTester tester, double inset) async {
  tester.view.viewInsets = FakeViewPadding(bottom: inset);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 120));
}

void _expectFieldVisibleAboveKeyboard(
  WidgetTester tester, {
  required Key fieldKey,
  required double screenHeight,
  required double keyboardHeight,
}) {
  final finder = find.byKey(fieldKey);
  expect(finder, findsOneWidget);
  final rect = tester.getRect(finder);
  expect(
    rect.height,
    greaterThanOrEqualTo(40.0),
    reason: 'focused TextField must not collapse to 0px',
  );
  expect(
    rect.top,
    greaterThanOrEqualTo(0.0),
    reason: 'field must stay inside the visible viewport',
  );
  expect(
    rect.bottom,
    lessThanOrEqualTo(screenHeight - keyboardHeight + 0.5),
    reason: 'field must sit strictly above the soft keyboard',
  );
}

void _expectScrollAlive(WidgetTester tester, Key scrollKey) {
  final finder = find.byKey(scrollKey);
  expect(finder, findsOneWidget);
  final rect = tester.getRect(finder);
  expect(
    rect.height,
    greaterThanOrEqualTo(120.0),
    reason: 'scroll area must not collapse to 0px above the keyboard',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('HubBot sheets above the soft keyboard', () {
    testWidgets(
      'HubBotSettingsSheet keeps API 키 TextField visible on 412x915 with 320dp IME',
      (tester) async {
        const screenSize = Size(412, 915);
        const keyboard = 320.0;

        final fake = _FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await _openSheet(
          tester,
          screenSize: screenSize,
          sheetBuilder: (_) => HubBotSettingsSheet(controller: controller),
        );
        expect(
          find.byKey(const ValueKey('hubbot-settings-sheet')),
          findsOneWidget,
        );

        await tester.tap(find.text('API 키').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        expect(
          find.byKey(const ValueKey('hubbot-pane-api-key')),
          findsOneWidget,
        );

        await _openKeyboard(tester, keyboard);
        expect(tester.takeException(), isNull);

        final fieldKey = const ValueKey('hubbot-api-key-field');
        await tester.ensureVisible(find.byKey(fieldKey));
        await tester.pump();
        await tester.tap(find.byKey(fieldKey));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        expect(tester.takeException(), isNull);
        _expectScrollAlive(
          tester,
          const ValueKey('hubbot-settings-scroll'),
        );
        _expectFieldVisibleAboveKeyboard(
          tester,
          fieldKey: fieldKey,
          screenHeight: screenSize.height,
          keyboardHeight: keyboard,
        );
      },
    );

    testWidgets(
      'HubBotSettingsSheet keeps API 키 TextField visible on compact 360x640 @ 1.3x with 280dp IME',
      (tester) async {
        const screenSize = Size(360, 640);
        const keyboard = 280.0;

        final fake = _FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await _openSheet(
          tester,
          screenSize: screenSize,
          textScale: 1.3,
          sheetBuilder: (_) => HubBotSettingsSheet(controller: controller),
        );

        await tester.tap(find.text('API 키').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));

        await _openKeyboard(tester, keyboard);
        expect(tester.takeException(), isNull);

        final fieldKey = const ValueKey('hubbot-api-key-field');
        await tester.ensureVisible(find.byKey(fieldKey));
        await tester.pump();
        await tester.tap(find.byKey(fieldKey));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        expect(tester.takeException(), isNull);
        _expectScrollAlive(
          tester,
          const ValueKey('hubbot-settings-scroll'),
        );
        _expectFieldVisibleAboveKeyboard(
          tester,
          fieldKey: fieldKey,
          screenHeight: screenSize.height,
          keyboardHeight: keyboard,
        );
      },
    );

    testWidgets(
      'HubBotOpsSheet keeps 공유 규칙 TextField visible on 412x915 with 320dp IME',
      (tester) async {
        const screenSize = Size(412, 915);
        const keyboard = 320.0;

        final fake = _FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await _openSheet(
          tester,
          screenSize: screenSize,
          sheetBuilder: (_) => HubBotOpsSheet(controller: controller),
        );
        expect(find.byKey(const ValueKey('hubbot-ops-sheet')), findsOneWidget);

        await tester.tap(find.text('공유 규칙').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        expect(
          find.byKey(const ValueKey('hubbot-ops-pane-memories')),
          findsOneWidget,
        );

        await _openKeyboard(tester, keyboard);
        expect(tester.takeException(), isNull);

        final fieldKey = const ValueKey('hubbot-ops-memory-title');
        await tester.ensureVisible(find.byKey(fieldKey));
        await tester.pump();
        await tester.tap(find.byKey(fieldKey));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        expect(tester.takeException(), isNull);
        _expectScrollAlive(tester, const ValueKey('hubbot-ops-scroll'));
        _expectFieldVisibleAboveKeyboard(
          tester,
          fieldKey: fieldKey,
          screenHeight: screenSize.height,
          keyboardHeight: keyboard,
        );
      },
    );

    testWidgets(
      'HubBotOpsSheet keeps 미션 TextField visible on compact 360x640 @ 1.3x with 280dp IME',
      (tester) async {
        const screenSize = Size(360, 640);
        const keyboard = 280.0;

        final fake = _FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await _openSheet(
          tester,
          screenSize: screenSize,
          textScale: 1.3,
          sheetBuilder: (_) => HubBotOpsSheet(controller: controller),
        );

        await tester.tap(find.text('미션').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        expect(
          find.byKey(const ValueKey('hubbot-ops-pane-missions')),
          findsOneWidget,
        );

        await _openKeyboard(tester, keyboard);
        expect(tester.takeException(), isNull);

        final fieldKey = const ValueKey('hubbot-ops-mission-goal');
        await tester.ensureVisible(find.byKey(fieldKey));
        await tester.pump();
        await tester.tap(find.byKey(fieldKey));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        expect(tester.takeException(), isNull);
        _expectScrollAlive(tester, const ValueKey('hubbot-ops-scroll'));
        _expectFieldVisibleAboveKeyboard(
          tester,
          fieldKey: fieldKey,
          screenHeight: screenSize.height,
          keyboardHeight: keyboard,
        );
      },
    );

    testWidgets(
      'background _refreshConfig never wipes text already typed into _apiKeyCtrl',
      (tester) async {
        const screenSize = Size(412, 915);
        final gate = Completer<void>();

        final fake = _FakeHub(configGate: gate);
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await _openSheet(
          tester,
          screenSize: screenSize,
          sheetBuilder: (_) => HubBotSettingsSheet(controller: controller),
          settle: false,
        );

        await tester.tap(find.text('API 키').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));

        final fieldKey = const ValueKey('hubbot-api-key-field');
        final field = find.byKey(fieldKey);
        expect(field, findsOneWidget);
        await tester.ensureVisible(field);
        await tester.pump();
        await tester.enterText(field, 'sk-user-typed');
        await tester.pump();
        expect(
          tester.widget<TextField>(field).controller!.text,
          'sk-user-typed',
        );

        // Let the delayed background config refresh complete.
        gate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(tester.takeException(), isNull);
        final textField = tester.widget<TextField>(find.byKey(fieldKey));
        expect(
          textField.controller!.text,
          'sk-user-typed',
          reason: 'background refresh must not overwrite user input',
        );
      },
    );
  });
}
