import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/onboarding_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/web_auth_service.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _FakePostAuthWebService extends WebAuthService {
  _FakePostAuthWebService(this.session) : super(isAndroidOverride: true);

  final WebAuthSession? session;
  String? openedUrl;

  @override
  Future<WebAuthSession?> openInteractiveLoginSession(String hubUrl) async {
    openedUrl = hubUrl;
    return session;
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('kAppVersion matches pubspec.yaml version', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final match = RegExp(
      r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)',
      multiLine: true,
    ).firstMatch(pubspec);
    expect(match, isNotNull);
    expect(kAppVersion, match!.group(1));
  });

  testWidgets(
    'OnboardingScreen opens 3-step post-auth dialog after Cloudflare login, runs Step 2 test, and connects on Step 3 CTA',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final sseControllers = <StreamController<List<int>>>[];
      addTearDown(() {
        for (final c in sseControllers) {
          if (!c.isClosed) c.close();
        }
      });

      final mock = MockClient.streaming((req, bodyStream) async {
        await bodyStream.drain<void>();
        final cookie = req.headers['Cookie'] ?? '';
        if (req.url.path == '/health' && cookie.isEmpty) {
          return http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode({'status': 'ok', 'peers': 2}))),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (!cookie.contains('CF_Authorization=fresh-jwt')) {
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                '<!doctype html><html><title>Sign in · Cloudflare Access</title></html>',
              ),
            ),
            200,
            headers: const {'content-type': 'text/html; charset=utf-8'},
          );
        }
        if (req.url.path == '/health') {
          return http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode({'status': 'ok', 'peers': 2}))),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/peers') {
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'peers': [
                    {'id': 'b1', 'alias': 'Alpha', 'status': 'online'},
                    {'id': 'b2', 'alias': 'Beta', 'status': 'online'},
                  ],
                }),
              ),
            ),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/snapshot') {
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'peers': [
                    {'id': 'b1', 'alias': 'Alpha', 'status': 'online'},
                    {'id': 'b2', 'alias': 'Beta', 'status': 'online'},
                  ],
                  'rooms': [],
                  'tasks': [],
                  'task_counts': {},
                  'recent_messages': [],
                }),
              ),
            ),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/stream') {
          final ctrl = StreamController<List<int>>();
          ctrl.add(utf8.encode(': connected\n\n'));
          sseControllers.add(ctrl);
          return http.StreamedResponse(
            ctrl.stream,
            200,
            headers: const {'content-type': 'text/event-stream'},
          );
        }
        return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({'ok': true}))),
          200,
          headers: const {'content-type': 'application/json'},
        );
      });

      final fakeWebAuth = _FakePostAuthWebService(
        const WebAuthSession(
          cookie: 'CF_Authorization=fresh-jwt',
          userAgent: 'TestAgent/1.0',
          finalOrigin: 'https://cf-hub.example.test',
        ),
      );

      final controller = HubController(
        enableNotifications: false,
        webAuthService: fakeWebAuth,
        standaloneUpdateFetcher: (_) async => null,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          extraHeaders: p.serviceAuthHeaders,
          httpClient: mock,
        ),
      );
      addTearDown(controller.dispose);
      await controller.init();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: OnboardingScreen(controller: controller),
        ),
      );

      await tester.enterText(
        find.byType(TextField).at(0),
        'https://cf-hub.example.test',
      );
      await tester.enterText(find.byType(TextField).at(1), 'hub-secret-token');
      await tester.tap(find.text('연결 테스트'));
      await tester.pumpAndSettle();

      // Cloudflare Access card appears -> open Cloudflare login.
      expect(find.text('Cloudflare 로그인 화면 열기'), findsOneWidget);
      await tester.tap(find.text('Cloudflare 로그인 화면 열기'));
      await tester.pumpAndSettle();

      expect(fakeWebAuth.openedUrl, 'https://cf-hub.example.test');

      // 3-step guided dialog is open with Step 1 checked, Step 2 succeeded, and Step 3 CTA visible.
      expect(
        find.byKey(const ValueKey('post-auth-connect-dialog')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('post-auth-step-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('post-auth-step-2')), findsOneWidget);
      expect(find.byKey(const ValueKey('post-auth-step-3')), findsOneWidget);
      expect(find.text('✅ 인증 완료'), findsOneWidget);
      expect(find.text('✅ 허브 연결 성공'), findsOneWidget);
      expect(find.textContaining('등록된 피어 2개'), findsOneWidget);
      expect(find.text('🚀 지금 연결하기'), findsOneWidget);
      expect(find.text('← 설정 화면으로 돌아가기'), findsOneWidget);

      // Hub is NOT activated until user taps Step 3 Connect Now.
      expect(controller.activeHub, isNull);

      await tester.tap(find.byKey(const ValueKey('post-auth-connect-btn')));
      await tester.pumpAndSettle();

      // Dialog closes and hub is added + activated with the captured Cloudflare cookie.
      expect(
        find.byKey(const ValueKey('post-auth-connect-dialog')),
        findsNothing,
      );
      expect(controller.activeHub, isNotNull);
      expect(controller.activeHub!.url, 'https://cf-hub.example.test');
      expect(controller.activeHub!.token, 'hub-secret-token');
      expect(
        controller.activeHub!.extraHeaders['Cookie'],
        'CF_Authorization=fresh-jwt',
      );
      expect(controller.activeHub!.extraHeaders['User-Agent'], 'TestAgent/1.0');
      expect(controller.connectionState, HubConnectionState.live);
    },
  );

  testWidgets(
    '3-step dialog shows failure reason, hides connect CTA, and returns cleanly to onboarding form preserving cookie',
    (tester) async {
      var rejectToken = true;
      final mock = MockClient((req) async {
        final cookie = req.headers['Cookie'] ?? '';
        if (req.url.path == '/health') {
          return http.Response(
            jsonEncode({'status': 'ok', 'peers': 1}),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (!cookie.contains('CF_Authorization=jwt-valid')) {
          return http.Response(
            '<!doctype html><html><title>Sign in · Cloudflare Access</title></html>',
            200,
            headers: const {'content-type': 'text/html; charset=utf-8'},
          );
        }
        if (rejectToken) {
          return http.Response('Unauthorized', 401);
        }
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'b1', 'alias': 'Alpha', 'status': 'online'},
            ],
          }),
          200,
          headers: const {'content-type': 'application/json'},
        );
      });

      final fakeWebAuth = _FakePostAuthWebService(
        const WebAuthSession(cookie: 'CF_Authorization=jwt-valid'),
      );

      final controller = HubController(
        enableNotifications: false,
        webAuthService: fakeWebAuth,
        standaloneUpdateFetcher: (_) async => null,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          extraHeaders: p.serviceAuthHeaders,
          httpClient: mock,
        ),
      );
      addTearDown(controller.dispose);
      await controller.init();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: OnboardingScreen(controller: controller),
        ),
      );

      await tester.enterText(
        find.byType(TextField).at(0),
        'https://cf-fail.example.test',
      );
      await tester.enterText(find.byType(TextField).at(1), 'wrong-token');
      await tester.tap(find.text('연결 테스트'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Cloudflare 로그인 화면 열기'));
      await tester.pumpAndSettle();

      // Step 2 failed -> failure reason shown, connect button NOT shown, back + retry shown.
      expect(
        find.byKey(const ValueKey('post-auth-connect-dialog')),
        findsOneWidget,
      );
      expect(find.text('✅ 인증 완료'), findsOneWidget);
      expect(find.text('❌ 연결 테스트 실패'), findsOneWidget);
      expect(find.textContaining('토큰이 일치하지 않습니다 (401)'), findsAtLeastNWidgets(1));
      expect(find.byKey(const ValueKey('post-auth-connect-btn')), findsNothing);
      expect(find.byKey(const ValueKey('post-auth-retry-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('post-auth-back-btn')), findsOneWidget);

      // Tapping Back directly from failed state closes dialog cleanly and returns to onboarding form.
      await tester.tap(find.byKey(const ValueKey('post-auth-back-btn')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('post-auth-connect-dialog')),
        findsNothing,
      );
      expect(controller.activeHub, isNull);
      expect(find.textContaining('로그인 세션이 저장되었습니다'), findsOneWidget);

      // Scroll down to verify the failure test result is preserved on the form and no Connect Now CTA is shown.
      await tester.drag(find.byType(ListView).first, const Offset(0, -300));
      await tester.pumpAndSettle();
      expect(find.textContaining('토큰이 일치하지 않습니다 (401)'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('test-result-connect-now-btn')),
        findsNothing,
      );

      // Re-open Cloudflare login, then verify Retry Test inside the 3-step dialog recovers live.
      await tester.drag(find.byType(ListView).first, const Offset(0, 300));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cloudflare 다시 로그인'));
      await tester.pumpAndSettle();
      expect(find.text('❌ 연결 테스트 실패'), findsOneWidget);

      rejectToken = false;
      await tester.tap(find.byKey(const ValueKey('post-auth-retry-btn')));
      await tester.pumpAndSettle();
      expect(find.text('✅ 허브 연결 성공'), findsOneWidget);
      expect(find.byKey(const ValueKey('post-auth-connect-btn')), findsOneWidget);

      // Tapping Back to Setup after retry succeeds preserves both cookie and ok test result.
      await tester.tap(find.byKey(const ValueKey('post-auth-back-btn')));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView).first, const Offset(0, -300));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('test-result-connect-now-btn')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Manual Test Connection success card shows inline Connect Now CTA and connects on tap',
    (tester) async {
      final sseControllers = <StreamController<List<int>>>[];
      addTearDown(() {
        for (final c in sseControllers) {
          if (!c.isClosed) c.close();
        }
      });

      final mock = MockClient.streaming((req, bodyStream) async {
        await bodyStream.drain<void>();
        if (req.url.path == '/health') {
          return http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode({'status': 'ok', 'peers': 1}))),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/peers') {
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'peers': [
                    {'id': 'b1', 'alias': 'Alpha', 'status': 'online'},
                  ],
                }),
              ),
            ),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/snapshot') {
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'peers': [
                    {'id': 'b1', 'alias': 'Alpha', 'status': 'online'},
                  ],
                  'rooms': [],
                  'tasks': [],
                  'task_counts': {},
                  'recent_messages': [],
                }),
              ),
            ),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/stream') {
          final ctrl = StreamController<List<int>>();
          ctrl.add(utf8.encode(': connected\n\n'));
          sseControllers.add(ctrl);
          return http.StreamedResponse(
            ctrl.stream,
            200,
            headers: const {'content-type': 'text/event-stream'},
          );
        }
        return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({'ok': true}))),
          200,
          headers: const {'content-type': 'application/json'},
        );
      });

      final controller = HubController(
        enableNotifications: false,
        standaloneUpdateFetcher: (_) async => null,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          httpClient: mock,
        ),
      );
      addTearDown(controller.dispose);
      await controller.init();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: OnboardingScreen(controller: controller),
        ),
      );

      await tester.enterText(
        find.byType(TextField).at(0),
        'https://direct.example.test',
      );
      await tester.enterText(find.byType(TextField).at(1), 'direct-tok');
      await tester.tap(find.text('연결 테스트'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('test-result-connect-now-btn')),
        findsOneWidget,
      );
      expect(find.text('🚀 바로 연결하기'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('test-result-connect-now-btn')));
      await tester.pumpAndSettle();

      expect(controller.activeHub?.url, 'https://direct.example.test');
      expect(controller.connectionState, HubConnectionState.live);
    },
  );

  testWidgets(
    'HomeShell re-auth shows 3-step failure dialog with English copy and does not overwrite hub when test fails',
    (tester) async {
      final mock = MockClient((req) async {
        final cookie = req.headers['Cookie'] ?? '';
        if (req.url.path == '/health' && cookie.contains('CF_Authorization=new-jwt')) {
          return http.Response(
            jsonEncode({'status': 'ok'}),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/peers' && cookie.contains('CF_Authorization=new-jwt')) {
          return http.Response('Unauthorized', 401);
        }
        return http.Response(
          '<!doctype html><html><title>Sign in · Cloudflare Access</title></html>',
          200,
          headers: const {'content-type': 'text/html'},
        );
      });

      final fakeWebAuth = _FakePostAuthWebService(
        const WebAuthSession(cookie: 'CF_Authorization=new-jwt'),
      );

      final controller = HubController(
        enableNotifications: false,
        defaultLanguage: AppLanguage.en,
        webAuthService: fakeWebAuth,
        standaloneUpdateFetcher: (_) async => null,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          extraHeaders: p.serviceAuthHeaders,
          httpClient: mock,
        ),
      );
      addTearDown(controller.dispose);
      await controller.init();
      await controller.addAndActivateHub(
        url: 'https://reauth.example.test',
        token: 'bad-token',
        name: 'CF Hub',
      );
      expect(controller.lastAuthGate, AuthGateType.cloudflareAccess);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => HomeShell(controller: controller),
          ),
        ),
      );

      await tester.tap(find.text('🔐 Cloudflare Login'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('post-auth-connect-dialog')),
        findsOneWidget,
      );
      expect(find.text('✅ Sign-In Complete'), findsOneWidget);
      expect(find.text('❌ Connection Test Failed'), findsOneWidget);
      expect(find.byKey(const ValueKey('post-auth-connect-btn')), findsNothing);
      expect(find.text('← Back to Settings'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('post-auth-back-btn')));
      await tester.pumpAndSettle();

      // Dialog closed, did NOT overwrite saved hub cookie because test failed.
      expect(
        find.byKey(const ValueKey('post-auth-connect-dialog')),
        findsNothing,
      );
      expect(controller.activeHub?.extraHeaders['Cookie'], isNull);
    },
  );
}
