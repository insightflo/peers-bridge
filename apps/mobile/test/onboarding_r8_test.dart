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
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/screens/onboarding_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/pure_qr_painter.dart';

class _R8FakeHub {
  _R8FakeHub({
    this.includeOperator = true,
    this.includeBot = false,
    this.failConnectionWithStatus,
    this.failBody = 'Unauthorized Bearer super-secret-tok-99',
  });

  final bool includeOperator;
  final bool includeBot;
  final int? failConnectionWithStatus;
  final String failBody;
  final List<StreamController<List<int>>> _sse = [];
  final List<String> seenTestHosts = [];

  http.StreamedResponse _jsonResp(Object data, {int status = 200}) {
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(data))),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient.streaming((req, bodyStream) async {
      await bodyStream.drain<void>();
      final path = req.url.path;
      if (path.endsWith('/health') || path.endsWith('/api/peers')) {
        seenTestHosts.add('${req.url.scheme}://${req.url.host}');
      }
      if (failConnectionWithStatus != null) {
        return http.StreamedResponse(
          Stream.value(utf8.encode(failBody)),
          failConnectionWithStatus!,
          headers: const {'content-type': 'text/plain'},
        );
      }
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
            if (includeOperator)
              {
                'id': 'me-op',
                'alias': 'CEO',
                'role': 'human',
                'status': 'online',
              },
            if (includeBot)
              {
                'id': 'bot-1',
                'alias': 'Claude',
                'role': 'claude',
                'kind': 'cli',
                'status': 'online',
              },
          ],
          'rooms': const [],
          'recent_messages': const [],
          'tasks': const [],
          'task_counts': const {},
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
      return _jsonResp({'ok': true, 'status': 'ok', 'peers': const []});
    });
    return HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      extraHeaders: profile.serviceAuthHeaders,
      httpClient: mock,
    );
  }

  void dispose() {
    for (final ctrl in _sse) {
      if (!ctrl.isClosed) ctrl.close();
    }
    _sse.clear();
  }
}

void _expectFinderPatternAt(PureQrMatrix matrix, int top, int left) {
  for (var dr = 0; dr < 7; dr++) {
    for (var dc = 0; dc < 7; dc++) {
      final isBorder = dr == 0 || dr == 6 || dc == 0 || dc == 6;
      final isCenter = dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4;
      final expected = isBorder || isCenter;
      expect(
        matrix.isDark(top + dr, left + dc),
        expected,
        reason: 'Finder mismatch at ($top+$dr, $left+$dc)',
      );
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('#178 — Pure Dart QR Code Encoder & CustomPainter', () {
    test('returns null cleanly for empty string and oversize payload', () {
      expect(PureQrEncoder.encode(''), isNull);
      expect(PureQrEncoder.encode('a' * 272), isNull);
      expect(PureQrEncoder.encode('한' * 100), isNull); // 300 UTF-8 bytes
    });

    test('produces valid square matrix with 3 7x7 finder patterns and ECC M -> L fallback', () {
      final pairingUri = buildHubPairingFragmentUri(
        url: 'https://hub.example.com',
        name: 'Main Hub',
        token: 'tok-r8-123456',
      );
      final matrix = PureQrEncoder.encode(pairingUri);
      expect(matrix, isNotNull);
      expect(matrix!.version, inInclusiveRange(1, 10));
      expect(matrix.size, 17 + 4 * matrix.version);
      expect(matrix.eccLevel, PureQrErrorCorrectionLevel.m);
      expect(matrix.modules.length, matrix.size);
      for (final row in matrix.modules) {
        expect(row.length, matrix.size);
      }

      // Verify all 3 corner 7x7 finder patterns + mandatory dark module.
      _expectFinderPatternAt(matrix, 0, 0);
      _expectFinderPatternAt(matrix, 0, matrix.size - 7);
      _expectFinderPatternAt(matrix, matrix.size - 7, 0);
      expect(matrix.isDark(matrix.size - 8, 8), isTrue);

      // Verify V7+ version-info matrix & automatic ECC L fallback (> 213 bytes, <= 271 bytes).
      final v7Payload = 'https://hub.example.com/#${'x' * 130}';
      final v7Matrix = PureQrEncoder.encode(v7Payload);
      expect(v7Matrix, isNotNull);
      expect(v7Matrix!.version, greaterThanOrEqualTo(7));
      _expectFinderPatternAt(v7Matrix, 0, 0);
      _expectFinderPatternAt(v7Matrix, 0, v7Matrix.size - 7);
      _expectFinderPatternAt(v7Matrix, v7Matrix.size - 7, 0);

      final longPayload = 'https://hub.example.com/#${'z' * 215}'; // 240 bytes -> ECC L V10
      final longMatrix = PureQrEncoder.encode(longPayload);
      expect(longMatrix, isNotNull);
      expect(longMatrix!.eccLevel, PureQrErrorCorrectionLevel.l);
      expect(longMatrix.version, 10);
      expect(longMatrix.size, 57);
      _expectFinderPatternAt(longMatrix, 0, 0);
      _expectFinderPatternAt(longMatrix, 0, longMatrix.size - 7);
      _expectFinderPatternAt(longMatrix, longMatrix.size - 7, 0);
    });

    testWidgets('PureQrCodeView paints CustomPaint for valid payload and renders fallback for oversize', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const PureQrCodeView(
                  key: ValueKey('valid-qr'),
                  data: 'peersbridge://pair#url=https%3A%2F%2Fhub.example.com',
                  size: 160,
                ),
                PureQrCodeView(
                  key: const ValueKey('oversize-qr'),
                  data: 'x' * 300,
                  fallback: const Text('QR_FALLBACK_TEXT'),
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.byKey(const ValueKey('pure-qr-custom-paint')), findsOneWidget);
      expect(find.text('QR_FALLBACK_TEXT'), findsOneWidget);
    });
  });

  group('#175, #176, #177 — 5-Step Tappable Checklist & Determinate Progress Bar', () {
    testWidgets('renders 5 tappable >=48dp steps, determinate progress bar, and Next Action pill', (tester) async {
      final fake = _R8FakeHub(includeOperator: true, includeBot: false);
      addTearDown(fake.dispose);
      final controller = HubController(
        enableNotifications: false,
        defaultLanguage: AppLanguage.en,
        clientFactory: fake.buildClient,
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(controller.dispose);
      await controller.init();
      await controller.addAndActivateHub(
        name: 'Primary Hub',
        url: 'https://primary.example.test',
        token: 'tok-1',
      );
      await controller.refresh();

      int? openedTab;
      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.dark,
            home: Scaffold(
              body: HubsTab(
                controller: controller,
                onOpenTab: (idx) => openedTab = idx,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Card, badge, and determinate LinearProgressIndicator exist.
      expect(find.byKey(const ValueKey('hubs-onboarding-card')), findsOneWidget);
      final progressFinder = find.byKey(const ValueKey('hubs-onboarding-progress-bar'));
      expect(progressFinder, findsOneWidget);
      final indicator = tester.widget<LinearProgressIndicator>(progressFinder);
      // Determinate progress bar (never null / indeterminate).
      expect(indicator.value, isNotNull);
      // Steps done: Hub live (0), Operator (1), Notifications default true (4) -> 3/5
      expect(indicator.value, closeTo(3 / 5, 0.001));
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hubs-onboarding-count-badge')),
          matching: find.text('3/5'),
        ),
        findsOneWidget,
      );

      // All 5 checklist steps are present and >= 48dp tall.
      for (var i = 0; i < 5; i++) {
        final stepFinder = find.byKey(ValueKey('hubs-onboarding-step-$i'));
        await tester.scrollUntilVisible(
          stepFinder,
          140,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(stepFinder, findsOneWidget);
        expect(tester.getSize(stepFinder).height, greaterThanOrEqualTo(48));
      }

      // First incomplete step is Step 2 (Connect at least one AI bot) -> highlighted with Next pill.
      final step2 = find.byKey(const ValueKey('hubs-onboarding-step-2'));
      expect(
        find.descendant(
          of: step2,
          matching: find.byKey(const ValueKey('hubs-onboarding-next-pill')),
        ),
        findsOneWidget,
      );
      expect(find.text('Next'), findsOneWidget);

      // Tapping Step 3 routes to Chats tab (index 0).
      final step3 = find.byKey(const ValueKey('hubs-onboarding-step-3'));
      await tester.ensureVisible(step3);
      await tester.pumpAndSettle();
      await tester.tap(step3);
      await tester.pumpAndSettle();
      expect(openedTab, 0);

      // Tapping Step 2 opens Get Started onboarding sheet.
      await tester.ensureVisible(step2);
      await tester.pumpAndSettle();
      await tester.tap(step2);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('get-started-checklist-section')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('get-started-close-btn')));
      await tester.pumpAndSettle();

      // Tapping Step 0 navigates to OnboardingScreen.
      final step0 = find.byKey(const ValueKey('hubs-onboarding-step-0'));
      await tester.ensureVisible(step0);
      await tester.pumpAndSettle();
      await tester.tap(step0);
      await tester.pumpAndSettle();
      expect(find.byType(OnboardingScreen), findsOneWidget);
    });
  });

  group('#179 & #180 — Pairing Import Normalization/Preview & Share QR + Secret Warning', () {
    test('parseHubPairingFragmentUri normalizes whitespace and accepts https:///dashboard# links', () {
      final webLink = parseHubPairingFragmentUri(
        '  \n https://hub.example.com/dashboard#name=Cloud%20Hub&token=sec-99 \n ',
      );
      expect(webLink.ok, isTrue);
      expect(webLink.payload!.url, 'https://hub.example.com');
      expect(webLink.payload!.name, 'Cloud Hub');
      expect(webLink.payload!.token, 'sec-99');

      final wrapped = parseHubPairingFragmentUri(
        '<peersbridge://pair#url=https%3A%2F%2Fteam.example.com&name=Team>',
      );
      expect(wrapped.ok, isTrue);
      expect(wrapped.payload!.url, 'https://team.example.com');
      expect(wrapped.payload!.name, 'Team');
      expect(wrapped.payload!.token, isEmpty);
    });

    testWidgets('Import dialog shows live preview badges; Share dialog shows QR and secret warning', (tester) async {
      final fake = _R8FakeHub();
      addTearDown(fake.dispose);
      final controller = HubController(
        enableNotifications: false,
        defaultLanguage: AppLanguage.en,
        clientFactory: fake.buildClient,
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(controller.dispose);
      await controller.init();
      await controller.addAndActivateHub(
        name: 'Office Hub',
        url: 'https://office.example.test',
        token: 'office-secret-77',
      );

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.light,
            home: Scaffold(body: HubsTab(controller: controller)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) Import dialog preview badges with https://.../dashboard# link
      await tester.tap(find.byKey(const ValueKey('hubs-pairing-import-btn')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('hubs-pairing-input')),
        'https://remote.example.test/dashboard#name=RemoteLab&token=abc',
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('hubs-pairing-preview-badges')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hubs-pairing-preview-url')),
          matching: find.text('https://remote.example.test'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hubs-pairing-preview-name')),
          matching: find.text('RemoteLab'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hubs-pairing-preview-token-badge')),
          matching: find.text('Token Included'),
        ),
        findsOneWidget,
      );

      // Without token -> Token Excluded
      await tester.enterText(
        find.byKey(const ValueKey('hubs-pairing-input')),
        'peersbridge://pair#url=https%3A%2F%2Fremote.example.test&name=NoTok',
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hubs-pairing-preview-token-badge')),
          matching: find.text('Token Excluded'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      // 2) Share dialog shows pure QR view + secret warning only when include-token is ON
      await tester.tap(find.byKey(const ValueKey('hubs-pairing-share-btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('hubs-pairing-qr-view')), findsOneWidget);
      expect(find.byKey(const ValueKey('pure-qr-custom-paint')), findsOneWidget);
      expect(find.byKey(const ValueKey('hubs-pairing-secret-warning')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('hubs-pairing-include-token-switch')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('hubs-pairing-secret-warning')), findsOneWidget);
      expect(find.text('One-time link — do not share publicly'), findsOneWidget);
    });
  });

  group('#181 & #182 — OnboardingScreen URL Auto-Normalization & Error Recovery', () {
    test('validateOnboardingHubUrl & sanitizeConnectionErrorForCopy work accurately', () {
      const s = AppStrings(isEnglish: true);

      final bare = validateOnboardingHubUrl('hub.example.com', s);
      expect(bare.isValid, isTrue);
      expect(bare.autoNormalized, isTrue);
      expect(bare.normalizedUrl, 'https://hub.example.com');

      final local = validateOnboardingHubUrl('127.0.0.1:7899', s);
      expect(local.isValid, isTrue);
      expect(local.autoNormalized, isTrue);
      expect(local.normalizedUrl, 'http://127.0.0.1:7899');

      final badScheme = validateOnboardingHubUrl('ftp://hub.example.com', s);
      expect(badScheme.isValid, isFalse);
      expect(badScheme.error, isNotNull);

      final withSpaces = validateOnboardingHubUrl('https://hub example.com', s);
      expect(withSpaces.isValid, isFalse);

      final sanitized = sanitizeConnectionErrorForCopy(
        'HTTP 401 Bearer my-real-secret-88 CF_Authorization=jwt123 token=leaked1',
        hubUrl: 'https://hub.example.com/dashboard#secret=abc',
        token: 'my-real-secret-88',
      );
      expect(sanitized, contains('Hub: https://hub.example.com'));
      expect(sanitized, isNot(contains('my-real-secret-88')));
      expect(sanitized, isNot(contains('jwt123')));
      expect(sanitized, isNot(contains('leaked1')));
      expect(sanitized, contains('[REDACTED]'));
    });

    testWidgets('shows live URL auto-scheme hint, validation error, sanitized Copy Error & Open Auth Sheet', (tester) async {
      final fake = _R8FakeHub(
        failConnectionWithStatus: 401,
        failBody: 'Invalid token Bearer super-secret-tok-99',
      );
      addTearDown(fake.dispose);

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

      final controller = HubController(
        enableNotifications: false,
        defaultLanguage: AppLanguage.en,
        clientFactory: fake.buildClient,
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(controller.dispose);
      await controller.init();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          darkTheme: buildDarkTheme(),
          themeMode: ThemeMode.dark,
          home: OnboardingScreen(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      final urlField = find.byKey(const ValueKey('onboarding-url-field'));

      // Invalid scheme -> inline validation error
      await tester.enterText(urlField, 'ftp://wrong.example.com');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('onboarding-url-validation-error')), findsOneWidget);

      // Bare hostname -> live auto-https:// hint
      await tester.enterText(urlField, 'hub.example.com');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('onboarding-url-validation-error')), findsNothing);
      expect(find.byKey(const ValueKey('onboarding-url-normalized-hint')), findsOneWidget);
      expect(find.textContaining('https://hub.example.com'), findsWidgets);

      // Enter secret token & run failing test
      await tester.enterText(find.byType(TextField).at(1), 'super-secret-tok-99');
      await tester.tap(find.text('Test Connection'));
      await tester.pumpAndSettle();

      // URL field auto-normalized to https://hub.example.com
      expect(tester.widget<TextField>(urlField).controller?.text, 'https://hub.example.com');

      // Recovery buttons visible and >= 48dp
      final copyErrBtn = find.byKey(const ValueKey('onboarding-copy-error-btn'));
      final openAuthBtn = find.byKey(const ValueKey('onboarding-open-auth-sheet-btn'));
      expect(copyErrBtn, findsOneWidget);
      expect(openAuthBtn, findsOneWidget);
      expect(tester.getSize(copyErrBtn).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(openAuthBtn).height, greaterThanOrEqualTo(48));

      // Copy Error copies sanitized text with ZERO secret leakage
      await tester.tap(copyErrBtn);
      await tester.pumpAndSettle();
      expect(copiedText, isNotNull);
      expect(copiedText, contains('https://hub.example.com'));
      expect(copiedText, isNot(contains('super-secret-tok-99')));

      // Open Auth Sheet opens showHubAuthSheet
      await tester.tap(openAuthBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('hub-auth-token-field')), findsOneWidget);
    });
  });

  group('#183, #185, #186, #187 — Language Toggle, 0-Hub Empty State, Delete Confirm & Reauth Tile', () {
    testWidgets('0-hub empty state shows >=48dp Add Hub / Try Demo CTAs without hiding onboarding card, and quick KO/EN toggle works', (tester) async {
      final controller = HubController(
        enableNotifications: false,
        defaultLanguage: AppLanguage.ko,
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(controller.dispose);
      await controller.init();
      expect(controller.hubs, isEmpty);

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: controller,
          builder: (_, _) => MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: ThemeMode.light,
            home: Scaffold(body: HubsTab(controller: controller)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 0-hub empty card visible with >= 48dp CTAs
      expect(find.byKey(const ValueKey('hubs-empty-state-card')), findsOneWidget);
      final addBtn = find.byKey(const ValueKey('hubs-empty-add-hub-btn'));
      final demoBtn = find.byKey(const ValueKey('hubs-empty-try-demo-btn'));
      expect(tester.getSize(addBtn).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(addBtn).width, greaterThanOrEqualTo(48));
      expect(tester.getSize(demoBtn).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(demoBtn).width, greaterThanOrEqualTo(48));

      // Onboarding card & dismiss button MUST NOT be hidden!
      expect(find.byKey(const ValueKey('hubs-onboarding-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('hubs-onboarding-dismiss-btn')), findsOneWidget);

      // Persistent KO/EN quick toggle (#183)
      final langToggle = find.byKey(const ValueKey('hubs-language-toggle'));
      expect(langToggle, findsOneWidget);
      expect(tester.getSize(langToggle).height, greaterThanOrEqualTo(48));
      await tester.tap(langToggle);
      await tester.pumpAndSettle();
      expect(controller.appLanguage, AppLanguage.en);
      expect(find.text('No hubs connected yet'), findsOneWidget);

      // Try Demo activates demo mode
      await tester.tap(demoBtn);
      await tester.pumpAndSettle();
      expect(controller.isDemoMode, isTrue);
      expect(find.byKey(const ValueKey('hubs-empty-state-card')), findsNothing);
    });

    testWidgets('Hub delete button requires confirmation dialog naming hub, and hubs-reauth-tile shows timestamp & lastError', (tester) async {
      final fake = _R8FakeHub();
      addTearDown(fake.dispose);
      final controller = HubController(
        enableNotifications: false,
        defaultLanguage: AppLanguage.en,
        clientFactory: fake.buildClient,
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(controller.dispose);
      await controller.init();
      await controller.addAndActivateHub(
        name: 'Staging Hub',
        url: 'https://staging.example.test',
        token: 'tok-staging',
      );
      controller.recordApiAuthFailure(
        HubApiException(
          'Session cookie expired',
          statusCode: 401,
          authGate: AuthGateType.cloudflareAccess,
        ),
      );

      final hubId = controller.activeHub!.id;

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

      // #187: hubs-reauth-tile shows last check/auth timestamp & concise lastError
      expect(find.byKey(const ValueKey('hubs-reauth-tile')), findsOneWidget);
      expect(find.byKey(const ValueKey('hubs-reauth-last-time')), findsOneWidget);
      expect(find.byKey(const ValueKey('hubs-reauth-last-error')), findsOneWidget);
      expect(find.textContaining('Session cookie expired'), findsOneWidget);

      // Tapping hubs-reauth-tile still opens HubAuthSheet
      await tester.tap(find.byKey(const ValueKey('hubs-reauth-tile')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('hub-auth-token-field')), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();

      // #186: Delete opens confirmation dialog naming 'Staging Hub'; Cancel keeps it
      final deleteBtn = find.byKey(ValueKey('hub-delete-btn-$hubId'));
      expect(deleteBtn, findsOneWidget);
      await tester.tap(deleteBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('hub-delete-confirm-dialog')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('hub-delete-confirm-dialog')),
          matching: find.textContaining('Staging Hub'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('hub-delete-cancel-btn')));
      await tester.pumpAndSettle();
      expect(controller.hubs.length, 1);

      // Confirm actually deletes the hub
      await tester.tap(deleteBtn);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('hub-delete-confirm-btn')));
      await tester.pumpAndSettle();
      expect(controller.hubs, isEmpty);
      expect(find.byKey(const ValueKey('hubs-empty-state-card')), findsOneWidget);
    });
  });

  group('360x640 @ 1.3x Text Scale Zero-Overflow Verification (Light & Dark)', () {
    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      testWidgets('HubsTab & dialogs + OnboardingScreen have zero overflow at 360x640@1.3x in $mode', (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fake = _R8FakeHub();
        addTearDown(fake.dispose);
        final controller = HubController(
          enableNotifications: false,
          defaultLanguage: AppLanguage.ko,
          clientFactory: fake.buildClient,
          standaloneUpdateFetcher: (_) async => null,
        );
        addTearDown(controller.dispose);
        await controller.init();

        // 1) 0-hub HubsTab + onboarding checklist at 360x640 @ 1.3x
        await tester.pumpWidget(
          ListenableBuilder(
            listenable: controller,
            builder: (_, _) => MaterialApp(
              theme: buildLightTheme(),
              darkTheme: buildDarkTheme(),
              themeMode: mode,
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(ctx).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: child!,
              ),
              home: Scaffold(body: HubsTab(controller: controller)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '0-hub HubsTab in $mode');

        // 2) Add hub + reauth error + share dialog (with QR & secret warning)
        await controller.addAndActivateHub(
          name: 'Compact Screen Hub',
          url: 'https://compact.example.test',
          token: 'secret-compact-token',
        );
        controller.recordApiAuthFailure(
          HubApiException('Cloudflare Access expired', statusCode: 401),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'Active HubsTab in $mode');

        final shareBtn = find.byKey(const ValueKey('hubs-pairing-share-btn'));
        await tester.scrollUntilVisible(
          shareBtn,
          160,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(shareBtn);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('hubs-pairing-include-token-switch')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'Share dialog QR+warning in $mode');
        await tester.tap(find.text('닫기'));
        await tester.pumpAndSettle();

        // 3) OnboardingScreen with bare-host hint & failed test recovery buttons
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: mode,
            builder: (ctx, child) => MediaQuery(
              data: MediaQuery.of(ctx).copyWith(
                textScaler: const TextScaler.linear(1.3),
              ),
              child: child!,
            ),
            home: OnboardingScreen(controller: controller),
          ),
        );
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('onboarding-url-field')),
          'hub.example.com',
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'OnboardingScreen in $mode');
      });
    }
  });
}
