import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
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
import 'package:peers_bridge_mobile/widgets/app_sheet.dart';
import 'package:peers_bridge_mobile/widgets/post_auth_connect_dialog.dart';

const _r9SecretToken = 'r9-secret-hub-token-abcdef987654';

Future<HubController> _createR9Controller({
  required Future<http.Response> Function(http.Request req) handler,
  String token = _r9SecretToken,
  AppLanguage language = AppLanguage.ko,
  bool activateHub = true,
}) async {
  SharedPreferences.setMockInitialValues({
    'peers_bridge.lang': language == AppLanguage.en ? 'en' : 'ko',
  });
  final mock = MockClient(handler);
  final controller = HubController(
    enableNotifications: false,
    reconnectDelays: const [Duration(milliseconds: 5)],
    maxReconnectAttempts: 1,
    clientFactory: (profile) => HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      extraHeaders: profile.serviceAuthHeaders,
      httpClient: mock,
    ),
    standaloneUpdateFetcher: (_) async => null,
    defaultLanguage: language,
  );
  await controller.init();
  if (activateHub) {
    await controller.addAndActivateHub(
      url: 'https://hub.r9.example.test',
      token: token,
      name: 'R9 Hub',
    );
  }
  return controller;
}

http.Response _jsonSnapshotResponse(List<Map<String, dynamic>> peers) {
  return http.Response(
    jsonEncode({
      'peers': peers,
      'rooms': const [],
      'recent_messages': const [],
      'tasks': const [],
      'task_counts': const {},
      'approvals': const [],
    }),
    200,
    headers: const {'content-type': 'application/json'},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Onboarding R9 (#188) — Categorized peers-error-card & Open Auth Sheet CTA', () {
    testWidgets(
      'categorizes 401/token, 403/Cloudflare Access, and network/timeout errors and opens Auth Sheet on tap',
      (tester) async {
        // 1. 401 / Token error (KO)
        final ctrl401 = await _createR9Controller(
          handler: (req) async => http.Response('Unauthorized', 401),
        );
        addTearDown(ctrl401.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: AnimatedBuilder(
              animation: ctrl401,
              builder: (_, _) => PeersTab(controller: ctrl401),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('peers-error-card')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('peers-error-category-badge')),
          findsOneWidget,
        );
        expect(find.textContaining('401'), findsAtLeastNWidgets(1));
        expect(
          find.byKey(const ValueKey('peers-error-category-guidance')),
          findsOneWidget,
        );

        final retryBtn = find.byKey(const ValueKey('peers-error-retry-btn'));
        final authBtn = find.byKey(
          const ValueKey('peers-error-auth-sheet-btn'),
        );
        expect(retryBtn, findsOneWidget);
        expect(authBtn, findsOneWidget);
        expect(tester.getSize(retryBtn).height, greaterThanOrEqualTo(48));
        expect(tester.getSize(authBtn).height, greaterThanOrEqualTo(48));
        expect(tester.getSize(authBtn).width, greaterThanOrEqualTo(48));

        // 2. 403 / Cloudflare Access error + tapping Open Auth Sheet opens HubAuthSheet
        final ctrl403 = await _createR9Controller(
          language: AppLanguage.en,
          handler: (req) async => http.Response(
            '<!doctype html><html><title>Sign in · Cloudflare Access</title></html>',
            200,
            headers: const {'content-type': 'text/html'},
          ),
        );
        addTearDown(ctrl403.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: AnimatedBuilder(
              animation: ctrl403,
              builder: (_, _) => PeersTab(controller: ctrl403),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('403'), findsAtLeastNWidgets(1));
        expect(find.textContaining('Cloudflare Access'), findsAtLeastNWidgets(1));
        expect(find.text('Open Auth Sheet'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('peers-error-auth-sheet-btn')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('hub-auth-token-field')),
          findsOneWidget,
        );
        Navigator.of(
          tester.element(find.byKey(const ValueKey('hub-auth-token-field'))),
        ).pop();
        await tester.pumpAndSettle();

        // 3. Network / Timeout error (TimeoutException)
        final ctrlTimeout = await _createR9Controller(
          handler: (req) async =>
              throw TimeoutException('Connection timed out'),
        );
        addTearDown(ctrlTimeout.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: AnimatedBuilder(
              animation: ctrlTimeout,
              builder: (_, _) => PeersTab(
                key: const ValueKey('peers-tab-timeout'),
                controller: ctrlTimeout,
              ),
            ),
          ),
        );
        // Advance FakeAsync past the single 5ms reconnect delay so error state settles.
        await tester.pump(const Duration(milliseconds: 20));
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('peers-error-card')), findsOneWidget);
        expect(find.textContaining('시간 초과'), findsAtLeastNWidgets(1));
      },
    );
  });

  group('Onboarding R9 (#189) — Smooth AnimatedSwitcher skeleton transition', () {
    testWidgets(
      'wraps skeleton -> content swap in AnimatedSwitcher with distinct branch keys and respects reduced motion',
      (tester) async {
        final gate = Completer<void>();
        final controller = await _createR9Controller(
          activateHub: false,
          handler: (req) async {
            if (req.url.path.endsWith('/api/snapshot')) {
              if (!gate.isCompleted) await gate.future;
              return _jsonSnapshotResponse([
                {
                  'id': 'bot-1',
                  'alias': 'AlphaBot',
                  'role': 'cli',
                  'status': 'online',
                },
              ]);
            }
            return http.Response('{}', 200);
          },
        );
        addTearDown(controller.dispose);

        final connectFuture = controller.addAndActivateHub(
          url: 'https://hub.r9.example.test',
          token: _r9SecretToken,
          name: 'R9 Hub',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => PeersTab(controller: controller),
            ),
          ),
        );
        await tester.pump();

        final switcherFinder = find.byKey(const ValueKey('peers-body-switcher'));
        expect(switcherFinder, findsOneWidget);
        final switcher = tester.widget<AnimatedSwitcher>(switcherFinder);
        expect(switcher.duration, const Duration(milliseconds: 150));
        expect(
          find.byKey(const ValueKey('peers-skeleton-branch')),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('peers-skeleton-list')), findsOneWidget);

        // Reduced motion sets AnimatedSwitcher duration to Duration.zero.
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            ),
            home: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => PeersTab(controller: controller),
            ),
          ),
        );
        await tester.pump();
        expect(
          tester.widget<AnimatedSwitcher>(switcherFinder).duration,
          Duration.zero,
        );

        gate.complete();
        await connectFuture;
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('peers-skeleton-branch')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('peers-content-branch')),
          findsOneWidget,
        );
        expect(find.text('AlphaBot'), findsOneWidget);
      },
    );
  });

  group('Onboarding R9 (#190 & #191) — 12s auto-remask timer & Auto-Host badge', () {
    testWidgets(
      'starts 12s auto-remask ONLY on OFF->ON toggle, reveals Show again button, and cancels timer cleanly on close',
      (tester) async {
        tester.view.physicalSize = const Size(480, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = await _createR9Controller(
          handler: (req) async {
            if (req.url.path.endsWith('/api/snapshot')) {
              return _jsonSnapshotResponse([
                {
                  'id': 'pc-r9-1',
                  'alias': 'MacBuilder',
                  'role': 'cli',
                  'kind': 'service',
                  'status': 'online',
                },
              ]);
            }
            return http.Response('{}', 200);
          },
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: PeersTab(controller: controller)),
          ),
        );
        await tester.pumpAndSettle();

        final connectBtn = find.byKey(const ValueKey('peer-mcp-pc-r9-1'));
        await tester.ensureVisible(connectBtn);
        await tester.tap(connectBtn);
        await tester.pumpAndSettle();

        // Modal sheet uses AppSheetSafeArea.
        expect(find.byType(AppSheetSafeArea), findsOneWidget);

        String currentCmd() =>
            tester
                .widget<SelectableText>(
                  find.byKey(const ValueKey('connect-cli-bot-command')),
                )
                .data ??
            '';

        // Initial default ON state does NOT start a remask timer.
        expect(currentCmd(), contains(_r9SecretToken));
        await tester.pump(const Duration(seconds: 15));
        expect(currentCmd(), contains(_r9SecretToken));
        expect(
          find.byKey(const ValueKey('connect-pc-remask-reveal-btn')),
          findsNothing,
        );

        final tokenSwitch = find.byKey(
          const ValueKey('connect-pc-include-token-switch'),
        );
        await tester.ensureVisible(tokenSwitch);

        // Toggle ON -> OFF: masks token immediately, no timer.
        await tester.tap(tokenSwitch);
        await tester.pumpAndSettle();
        expect(currentCmd(), contains('<YOUR_HUB_TOKEN>'));
        expect(currentCmd(), isNot(contains(_r9SecretToken)));

        // Toggle OFF -> ON: reveals token and starts 12s auto-remask timer.
        await tester.tap(tokenSwitch);
        await tester.pump();
        expect(currentCmd(), contains(_r9SecretToken));

        // Still visible at 11s.
        await tester.pump(const Duration(seconds: 11));
        expect(currentCmd(), contains(_r9SecretToken));

        // At 12s: automatically re-masks and reveals >=48dp "Show again" CTA.
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        expect(currentCmd(), contains('<YOUR_HUB_TOKEN>'));
        expect(currentCmd(), isNot(contains(_r9SecretToken)));
        expect(find.textContaining(_r9SecretToken), findsNothing);

        final revealBtn = find.byKey(
          const ValueKey('connect-pc-remask-reveal-btn'),
        );
        expect(revealBtn, findsOneWidget);
        expect(tester.getSize(revealBtn).height, greaterThanOrEqualTo(48));
        expect(tester.getSize(revealBtn).width, greaterThanOrEqualTo(48));

        // Tap "Show again" -> reveals token and starts a fresh 12s timer.
        await tester.ensureVisible(revealBtn);
        await tester.tap(revealBtn);
        await tester.pump();
        expect(currentCmd(), contains(_r9SecretToken));

        // Close sheet after 3s (while timer is active) -> dispose() cancels timer cleanly
        // so the test completes with ZERO pending timers!
        await tester.pump(const Duration(seconds: 3));
        Navigator.of(tester.element(tokenSwitch)).pop();
        await tester.pumpAndSettle();
        expect(tokenSwitch, findsNothing);
      },
    );

    testWidgets(
      'renders elevated Auto-Host icon + badge callout when add-bot-type-chip-cli is selected',
      (tester) async {
        final controller = await _createR9Controller(
          handler: (req) async => _jsonSnapshotResponse(const []),
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: Scaffold(body: PeersTab(controller: controller)),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('새 봇 등록'));
        await tester.pumpAndSettle();

        expect(find.byType(AppSheetSafeArea), findsOneWidget);
        expect(find.byKey(const ValueKey('add-bot-auto-host-badge')), findsNothing);

        final cliChip = find.byKey(const ValueKey('add-bot-type-chip-cli'));
        await tester.ensureVisible(cliChip);
        await tester.tap(cliChip);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('add-bot-host-explainer')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('add-bot-auto-host-badge')),
          findsOneWidget,
        );
        expect(find.text('호스트 자동 등록'), findsOneWidget);
        expect(find.byIcon(Icons.dns_rounded), findsOneWidget);

        final submitBtn = find.byKey(const ValueKey('add-bot-submit-btn'));
        expect(tester.getSize(submitBtn).height, greaterThanOrEqualTo(48));
      },
    );
  });

  group('Onboarding R9 (#192) — PostAuthConnectDialog categorized checklist & Token Settings', () {
    testWidgets(
      'shows 403 Cloudflare Access and Timeout checklists and invokes Token Settings with zero new API calls',
      (tester) async {
        var apiCalls = 0;
        final controller = await _createR9Controller(
          activateHub: false,
          language: AppLanguage.ko,
          handler: (req) async {
            apiCalls++;
            return http.Response('{}', 200);
          },
        );
        addTearDown(controller.dispose);

        // 1. 403 / Cloudflare Access failure
        var tokenSettingsTapped = 0;
        var testRuns = 0;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(
              body: PostAuthConnectDialog(
                key: const ValueKey('r9-dialog-403'),
                controller: controller,
                hubUrl: 'https://cf-403.example.test',
                runConnectionTest: () async {
                  testRuns++;
                  return const ConnectionTestResult(
                    ok: false,
                    message: 'HTTP 403: Cloudflare Access blocked',
                    authGate: AuthGateType.cloudflareAccess,
                  );
                },
                onConfirmConnect: () async {},
                onOpenTokenSettings: () => tokenSettingsTapped++,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(testRuns, 1);
        expect(
          find.byKey(const ValueKey('post-auth-failure-checklist')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('post-auth-failure-category-badge')),
          findsOneWidget,
        );
        expect(find.textContaining('403'), findsAtLeastNWidgets(1));
        expect(find.textContaining('Cloudflare Access'), findsAtLeastNWidgets(1));

        final tokenBtn = find.byKey(
          const ValueKey('post-auth-token-settings-btn'),
        );
        expect(tokenBtn, findsOneWidget);
        expect(tester.getSize(tokenBtn).height, greaterThanOrEqualTo(48));

        final prevApiCalls = apiCalls;
        await tester.tap(tokenBtn);
        await tester.pumpAndSettle();
        expect(tokenSettingsTapped, 1);
        expect(apiCalls, prevApiCalls, reason: 'Zero new API calls allowed');
        expect(testRuns, 1, reason: 'Must not re-run connection test on Token Settings tap');

        // 2. Timeout / Network failure (EN)
        final controllerEn = await _createR9Controller(
          activateHub: false,
          language: AppLanguage.en,
          handler: (req) async => http.Response('{}', 200),
        );
        addTearDown(controllerEn.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: Scaffold(
              body: PostAuthConnectDialog(
                key: const ValueKey('r9-dialog-timeout'),
                controller: controllerEn,
                hubUrl: 'https://slow-hub.example.test',
                runConnectionTest: () async => const ConnectionTestResult(
                  ok: false,
                  message: 'TimeoutException after 0:00:10: timed out',
                ),
                onConfirmConnect: () async {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('post-auth-failure-checklist')),
          findsOneWidget,
        );
        expect(find.textContaining('Timeout'), findsAtLeastNWidgets(1));
        expect(find.textContaining('Tailscale'), findsAtLeastNWidgets(1));
        expect(find.text('Open Token Settings'), findsOneWidget);
      },
    );
  });

  group('Onboarding R9 (#193) — 360x640 @ 1.3x zero-overflow & accessibility audit', () {
    testWidgets(
      'zero RenderFlex overflows at 360x640 @ 1.3x across PeersTab error card, AddBotSheet cli badge, Connect PC remask, and PostAuthConnectDialog failure',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = flutterErrors.add;

        try {
          // A. PeersTab error card at 360x640 @ 1.3x (light)
          final errCtrl = await _createR9Controller(
            language: AppLanguage.en,
            handler: (req) async => http.Response('Unauthorized', 401),
          );
          addTearDown(errCtrl.dispose);

          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: child!,
              ),
              home: Scaffold(body: PeersTab(controller: errCtrl)),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('peers-error-card')), findsOneWidget);
          expect(
            tester
                .getSize(find.byKey(const ValueKey('peers-error-auth-sheet-btn')))
                .height,
            greaterThanOrEqualTo(48),
          );

          // B. AddBotSheet cli badge & Connect PC remask at 360x640 @ 1.3x (dark)
          final okCtrl = await _createR9Controller(
            language: AppLanguage.ko,
            handler: (req) async => _jsonSnapshotResponse([
              {
                'id': 'pc-360',
                'alias': 'CompactNode',
                'role': 'cli',
                'kind': 'service',
                'status': 'online',
              },
            ]),
          );
          addTearDown(okCtrl.dispose);

          await tester.pumpWidget(
            MaterialApp(
              theme: buildDarkTheme(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: child!,
              ),
              home: Scaffold(body: PeersTab(controller: okCtrl)),
            ),
          );
          await tester.pumpAndSettle();

          await tester.tap(find.text('새 봇 등록'));
          await tester.pumpAndSettle();
          final cliChip = find.byKey(const ValueKey('add-bot-type-chip-cli'));
          await tester.ensureVisible(cliChip);
          await tester.tap(cliChip);
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('add-bot-auto-host-badge')),
            findsOneWidget,
          );
          Navigator.of(tester.element(cliChip)).pop();
          await tester.pumpAndSettle();

          final connectBtn = find.byKey(const ValueKey('peer-mcp-pc-360'));
          await tester.ensureVisible(connectBtn);
          await tester.tap(connectBtn);
          await tester.pumpAndSettle();

          final tokenSwitch = find.byKey(
            const ValueKey('connect-pc-include-token-switch'),
          );
          await tester.ensureVisible(tokenSwitch);
          await tester.tap(tokenSwitch);
          await tester.pumpAndSettle();
          await tester.tap(tokenSwitch);
          await tester.pump();
          await tester.pump(const Duration(seconds: 12));
          await tester.pump();
          expect(
            find.byKey(const ValueKey('connect-pc-remask-reveal-btn')),
            findsOneWidget,
          );
          Navigator.of(tester.element(tokenSwitch)).pop();
          await tester.pumpAndSettle();

          // C. PostAuthConnectDialog 403 failure at 360x640 @ 1.3x (light)
          await tester.pumpWidget(
            MaterialApp(
              theme: buildLightTheme(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: PostAuthConnectDialog(
                  controller: okCtrl,
                  hubUrl: 'https://hub.r9.example.test',
                  runConnectionTest: () async => const ConnectionTestResult(
                    ok: false,
                    message: 'HTTP 403: Cloudflare Access policy denied',
                    authGate: AuthGateType.cloudflareAccess,
                  ),
                  onConfirmConnect: () async {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('post-auth-failure-checklist')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('post-auth-token-settings-btn')),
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
