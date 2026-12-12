import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/screens/hubbot_settings_sheet.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

/// `better-ui` concentric geometry: `outer = inner + padding + borderWidth`.
double _radiusOf(ShapeBorder? shape, {bool top = true, bool bottom = true}) {
  expect(shape, isA<RoundedRectangleBorder>());
  final resolved = (shape! as RoundedRectangleBorder).borderRadius.resolve(
    TextDirection.ltr,
  );
  if (top) return resolved.topLeft.x;
  if (bottom) return resolved.bottomLeft.x;
  return resolved.topRight.x;
}

Map<String, dynamic> _hubbotConfigPayload() => <String, dynamic>{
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

/// Minimal broker stub so [HubBotSettingsSheet] can load its config and render
/// every panel that carries the concentric radius work.
class _FakeHub {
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
      final path = req.url.path;
      if (path == '/api/stream') {
        final ctrl = StreamController<List<int>>();
        _sse.add(ctrl);
        return http.StreamedResponse(
          ctrl.stream,
          200,
          headers: const {'content-type': 'text/event-stream'},
        );
      }
      if (path == '/api/snapshot') {
        return _json({
          'peers': const [],
          'recent_messages': const [],
          'rooms': const [],
          'tasks': const [],
          'task_counts': const {},
        });
      }
      if (path == '/hubbot/config') return _json(_hubbotConfigPayload());
      if (path == '/api/version') {
        return _json({
          'server_version': '0.0.0-test',
          'app_version': '0.0.0-test',
          'update_available': false,
        });
      }
      if (path == '/api/voice/config') return _json({'livekit_enabled': false});
      if (path == '/api/telephony/config') return _json({'enabled': false});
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

Future<HubController> _createDemoController() async {
  SharedPreferences.setMockInitialValues({});
  final controller = HubController(
    enableNotifications: false,
    defaultLanguage: AppLanguage.en,
  );
  await controller.init();
  await controller.enterDemoMode();
  return controller;
}

Future<HubController> _createBrokerController(_FakeHub fake) async {
  SharedPreferences.setMockInitialValues({});
  final controller = HubController(
    enableNotifications: false,
    defaultLanguage: AppLanguage.en,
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

Widget _wrapScaled(Widget child, ThemeData theme, {double textScale = 1.3}) {
  return MaterialApp(
    theme: theme,
    builder: (ctx, w) => MediaQuery(
      data: MediaQuery.of(ctx).copyWith(
        textScaler: TextScaler.linear(textScale),
      ),
      child: w!,
    ),
    home: child,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppRadius smooth tactile scale', () {
    test('scale is strictly monotonic from xs to pill', () {
      final scale = <double>[
        AppRadius.xs,
        AppRadius.sm,
        AppRadius.md,
        AppRadius.card,
        AppRadius.dialog,
        AppRadius.sheet,
        AppRadius.pill,
      ];
      for (var i = 1; i < scale.length; i++) {
        expect(
          scale[i],
          greaterThan(scale[i - 1]),
          reason: 'radius scale must never invert at index $i',
        );
      }
      expect(AppRadius.xs, 8);
      expect(AppRadius.sm, 12);
      expect(AppRadius.md, 14);
      expect(AppRadius.card, 18);
      expect(AppRadius.dialog, 24);
      expect(AppRadius.sheet, 26);
      expect(AppRadius.pill, 999);
      expect(AppRadius.bubbleTail, lessThan(AppRadius.bubble));
    });

    test('concentric() adds padding and border width to the inner radius', () {
      expect(AppRadius.concentric(14, padding: 12), 27.0);
      expect(AppRadius.concentric(AppRadius.md, padding: 12), 27.0);
      expect(AppRadius.concentric(AppRadius.sm, padding: 10), 23.0);
      expect(AppRadius.concentric(AppRadius.md, padding: 10), 25.0);
      // Outer must always stay strictly sharper than the inner surface.
      expect(
        AppRadius.concentric(AppRadius.md, padding: 12),
        greaterThan(AppRadius.md),
      );
      // Explicit border width is honoured.
      expect(AppRadius.concentric(10, padding: 4, border: 2), 16.0);
      expect(AppRadius.concentric(10, padding: 4, border: 0), 14.0);
    });

    test('avatar() scales proportionally and clamps to 8–22', () {
      expect(AppRadius.avatar(50), 18.0);
      expect(AppRadius.avatar(42), closeTo(15.12, 0.001));
      expect(AppRadius.avatar(36), closeTo(12.96, 0.001));
      expect(AppRadius.avatar(28), closeTo(10.08, 0.001));
      // Clamping.
      expect(AppRadius.avatar(10), 8.0);
      expect(AppRadius.avatar(4), 8.0);
      expect(AppRadius.avatar(200), 22.0);
      // Monotonic in size.
      expect(AppRadius.avatar(24), lessThan(AppRadius.avatar(40)));
    });
  });

  group('Light & dark theme surfaces share one smooth geometry', () {
    for (final entry in <String, ThemeData>{
      'light': buildLightTheme(),
      'dark': buildDarkTheme(),
    }.entries) {
      final name = entry.key;
      final theme = entry.value;

      test('$name card/dialog/sheet radii match the AppRadius scale', () {
        expect(
          _radiusOf(theme.cardTheme.shape),
          AppRadius.card,
          reason: '$name cards must use AppRadius.card',
        );
        expect(
          (theme.cardTheme.shape! as RoundedRectangleBorder).side,
          isNot(BorderSide.none),
          reason: '$name cards keep a hairline structure border',
        );
        expect(
          theme.cardTheme.elevation,
          0,
          reason: '$name cards flatten elevation on both themes',
        );
        expect(
          _radiusOf(theme.dialogTheme.shape),
          AppRadius.dialog,
          reason: '$name dialogs must use AppRadius.dialog',
        );
        expect(
          _radiusOf(theme.bottomSheetTheme.shape!).toDouble(),
          AppRadius.sheet,
          reason: '$name sheets must use AppRadius.sheet',
        );
        expect(
          theme.bottomSheetTheme.clipBehavior,
          Clip.antiAlias,
          reason: '$name sheets clip to their soft top corners',
        );
      });

      test('$name snack bar keeps a symmetric subtle border', () {
        final shape = theme.snackBarTheme.shape! as RoundedRectangleBorder;
        expect(
          shape.borderRadius.resolve(TextDirection.ltr).topLeft.x,
          AppRadius.card,
        );
        expect(
          shape.side,
          isNot(BorderSide.none),
          reason: '$name snack bars keep the same hairline as cards',
        );
        expect(shape.side.width, greaterThan(0));
      });

      test('$name inputs & buttons use AppRadius.md', () {
        final decoration = theme.inputDecorationTheme;
        for (final border in [
          decoration.border,
          decoration.enabledBorder,
          decoration.focusedBorder,
          decoration.errorBorder,
          decoration.focusedErrorBorder,
        ]) {
          expect(border, isA<OutlineInputBorder>());
          final resolved = (border! as OutlineInputBorder).borderRadius.resolve(
            TextDirection.ltr,
          );
          expect(resolved.topLeft.x, AppRadius.md);
          expect(resolved.bottomRight.x, AppRadius.md);
        }
        for (final shape in [
          theme.filledButtonTheme.style?.shape?.resolve({}),
          theme.elevatedButtonTheme.style?.shape?.resolve({}),
          theme.outlinedButtonTheme.style?.shape?.resolve({}),
          theme.textButtonTheme.style?.shape?.resolve({}),
        ]) {
          expect(
            _radiusOf(shape),
            AppRadius.md,
            reason: '$name buttons share the input radius',
          );
        }
        expect(
          _radiusOf(theme.segmentedButtonTheme.style?.shape?.resolve({})),
          AppRadius.card,
        );
        final minSize = theme.segmentedButtonTheme.style?.minimumSize?.resolve(
          {},
        );
        expect(minSize?.width, greaterThanOrEqualTo(48));
        expect(minSize?.height, greaterThanOrEqualTo(44));
      });

      test('$name FAB is smooth and symmetric', () {
        expect(
          _radiusOf(theme.floatingActionButtonTheme.shape),
          AppRadius.lg,
        );
        expect(theme.floatingActionButtonTheme.elevation, 2);
        expect(theme.floatingActionButtonTheme.highlightElevation, 3);
      });
    }
  });

  group('360x640 @ 1.3x text scale renders with zero overflow', () {
    setUp(() {
      // View size is reset per test via addTearDown below.
    });

    for (final themeEntry in <String, ThemeData>{
      'light': buildLightTheme(),
      'dark': buildDarkTheme(),
    }.entries) {
      final themeName = themeEntry.key;
      final theme = themeEntry.value;

      testWidgets('ChatsTab has no RenderFlex overflow ($themeName)', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final controller = await _createDemoController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          _wrapScaled(
            Scaffold(body: ChatsTab(controller: controller)),
            theme,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Row ripples follow the smooth card silhouette.
        final ripples = tester.widgetList<InkWell>(
          find.descendant(
            of: find.byType(ChatsTab),
            matching: find.byType(InkWell),
          ),
        );
        expect(ripples, isNotEmpty);
      });

      testWidgets('HubBotSettingsSheet has no RenderFlex overflow ($themeName)', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        tester.view.padding = const FakeViewPadding(bottom: 48);
        tester.view.viewPadding = const FakeViewPadding(bottom: 48);
        tester.view.viewInsets = FakeViewPadding.zero;

        final fake = _FakeHub();
        final controller = await _createBrokerController(fake);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          _wrapScaled(
            Scaffold(
              body: HubBotSettingsSheet(controller: controller),
            ),
            theme,
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('hubbot-settings-sheet')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        // The tab strip is horizontally scrollable on narrow viewports, so at
        // 360dp @ 1.3x the last segment starts off-screen. Bring it into view
        // and tap the exact segment before asserting on the decision panel.
        final optionsTab = find.byKey(const ValueKey('hubbot-tab-options'));
        expect(optionsTab, findsOneWidget);
        await tester.ensureVisible(optionsTab);
        await tester.pumpAndSettle();
        final tabRect = tester.getRect(optionsTab);
        expect(tabRect.left, greaterThanOrEqualTo(0.0));
        expect(tabRect.right, lessThanOrEqualTo(360.0));

        // Concentric geometry is computed from the *actual* inner radius:
        // the decision panel pads its AppRadius.md inputs by 12dp + 1dp border.
        await tester.tap(optionsTab);
        await tester.pumpAndSettle();
        final decisionCard = find.byKey(
          const ValueKey('hubbot-decision-card'),
        );
        expect(decisionCard, findsOneWidget);
        final decoration =
            tester.widget<Container>(decisionCard).decoration! as BoxDecoration;
        final outerRadius = (decoration.borderRadius! as BorderRadius)
            .topLeft
            .x;
        expect(
          outerRadius,
          AppRadius.concentric(AppRadius.md, padding: 12),
          reason: 'outer panel radius must exceed the inner field radius',
        );
        expect(outerRadius, greaterThan(AppRadius.md));

        // Every concentric decision panel stays inside the viewport width.
        final rect = tester.getRect(decisionCard);
        expect(rect.width, lessThanOrEqualTo(360.0));
        expect(tester.takeException(), isNull);
      });
    }
  });
}
