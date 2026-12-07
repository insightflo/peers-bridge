import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/onboarding_screen.dart';
import 'package:peers_bridge_mobile/services/app_update_service.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/web_auth_service.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

void main() {
  test('Cloudflare Access HTML login response fails immediately with auth gate', () async {
    final mock = MockClient((req) async {
      if (req.url.path == '/health') {
        return http.Response(
          jsonEncode({'status': 'ok', 'peers': 3}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response(
        '<!doctype html><html><title>Sign in · Cloudflare Access</title></html>',
        200,
        headers: {'content-type': 'text/html; charset=utf-8'},
      );
    });

    final api = HubApiClient(
      baseUrl: 'https://hub.example.test',
      token: 'tok',
      httpClient: mock,
    );
    final testRes = await api.testConnection();
    expect(testRes.ok, isFalse);
    expect(testRes.unauthorized, isTrue);
    expect(testRes.message, contains('Cloudflare Access'));

    SharedPreferences.setMockInitialValues({});
    final controller = HubController(
      enableNotifications: false,
      reconnectDelays: const [Duration(milliseconds: 10)],
      maxReconnectAttempts: 3,
      clientFactory: (p) => HubApiClient(
        baseUrl: p.url,
        token: p.token,
        httpClient: mock,
      ),
    );
    await controller.init();
    await controller.addAndActivateHub(
      url: 'https://hub.example.test',
      token: 'tok',
      name: 'CF Hub',
    );
    // Auth-gate error stops immediately without entering retry loop
    expect(controller.connectionState, HubConnectionState.error);
    expect(controller.reconnectAttempt, 0);
    expect(controller.lastError, contains('Cloudflare Access'));
    controller.disconnect();
  });

  test('Transient failures show steady reconnecting progress then fail after max attempts', () async {
    var snapshotCalls = 0;
    final states = <HubConnectionState>[];
    final mock = MockClient((req) async {
      if (req.url.path == '/api/snapshot') {
        snapshotCalls++;
        return http.Response('Service Unavailable', 503);
      }
      return http.Response('error', 503);
    });

    SharedPreferences.setMockInitialValues({});
    final controller = HubController(
      enableNotifications: false,
      reconnectDelays: const [
        Duration(milliseconds: 15),
        Duration(milliseconds: 15),
        Duration(milliseconds: 15),
      ],
      maxReconnectAttempts: 3,
      clientFactory: (p) => HubApiClient(
        baseUrl: p.url,
        token: p.token,
        httpClient: mock,
      ),
    );
    controller.addListener(() => states.add(controller.connectionState));

    await controller.init();
    await controller.addAndActivateHub(
      url: 'https://hub.example.test',
      token: 'tok',
      name: 'Flaky Hub',
    );

    // Wait for all 3 bounded retries to complete
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(controller.connectionState, HubConnectionState.error);
    expect(controller.reconnectAttempt, 3);
    expect(snapshotCalls, 4); // 1 initial + 3 retries, then STOPS
    expect(states.contains(HubConnectionState.reconnecting), isTrue);
    // Never falsely flashed LIVE during failures
    expect(states.contains(HubConnectionState.live), isFalse);
    // Error only appeared at the end (no error->reconnecting->error blinking!)
    final firstErrorIdx = states.indexOf(HubConnectionState.error);
    expect(firstErrorIdx, greaterThan(0));
    expect(
      states.sublist(firstErrorIdx).every((s) => s == HubConnectionState.error),
      isTrue,
    );
    controller.disconnect();
  });

  testWidgets('HomeShell renders LinearProgressIndicator while reconnecting and error banner after cap',
      (tester) async {
    final mock = MockClient((req) async {
      return http.Response('Gateway Timeout', 504);
    });

    SharedPreferences.setMockInitialValues({});
    final controller = HubController(
      enableNotifications: false,
      reconnectDelays: const [
        Duration(milliseconds: 80),
        Duration(milliseconds: 80),
      ],
      maxReconnectAttempts: 2,
      clientFactory: (p) => HubApiClient(
        baseUrl: p.url,
        token: p.token,
        httpClient: mock,
      ),
    );
    await controller.init();
    await controller.addAndActivateHub(
      url: 'https://hub.example.test',
      token: 'tok',
      name: 'Test Hub',
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: AnimatedBuilder(
          animation: controller,
          builder: (_, _) => HomeShell(controller: controller),
        ),
      ),
    );

    // During reconnect: progress bar visible, error banner NOT flashing
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.textContaining('허브에 다시 연결 중… (1/2)'), findsOneWidget);
    expect(find.text('허브 연결 실패'), findsNothing);

    // Wait for retries to finish -> switches cleanly to error banner
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();

    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.text('허브 연결 실패'), findsOneWidget);
    expect(find.text('다시 연결'), findsOneWidget);

    controller.disconnect();
  });

  testWidgets('Onboarding hides service auth by default and reveals Cloudflare Access when detected',
      (tester) async {
    final seenCfIds = <String>[];
    final seenCfSecrets = <String>[];
    final mock = MockClient((req) async {
      final cfId = req.headers['CF-Access-Client-Id'] ?? '';
      final cfSecret = req.headers['CF-Access-Client-Secret'] ?? '';
      if (cfId.isNotEmpty) seenCfIds.add(cfId);
      if (cfSecret.isNotEmpty) seenCfSecrets.add(cfSecret);

      if (req.url.path == '/health') {
        return http.Response(
          jsonEncode({'status': 'ok', 'peers': 1}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (cfId != 'id-123.access' || cfSecret != 'sec-456') {
        return http.Response(
          '<!doctype html><html><title>Sign in · Cloudflare Access</title></html>',
          200,
          headers: {'content-type': 'text/html'},
        );
      }
      if (req.url.path == '/api/peers') {
        return http.Response(
          jsonEncode({'peers': [{'id': 'p1', 'alias': 'Bot1', 'status': 'online'}]}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.url.path == '/api/snapshot') {
        return http.Response(
          jsonEncode({
            'peers': [{'id': 'p1', 'alias': 'Bot1', 'status': 'online'}],
            'rooms': [],
            'tasks': [],
            'task_counts': {},
            'recent_messages': [],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.url.path == '/api/stream') {
        return http.Response(': connected\n\n', 200);
      }
      return http.Response(jsonEncode({'ok': true}), 200);
    });

    SharedPreferences.setMockInitialValues({});
    final controller = HubController(
      enableNotifications: false,
      clientFactory: (p) => HubApiClient(
        baseUrl: p.url,
        token: p.token,
        extraHeaders: p.serviceAuthHeaders,
        httpClient: mock,
      ),
    );
    await controller.init();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: OnboardingScreen(controller: controller),
      ),
    );

    // By default, Cloudflare Access fields are NOT shown (clean UI for 1-click deploys)
    expect(find.text('CF-Access-Client-Id'), findsNothing);

    await tester.enterText(find.byType(TextField).at(0), 'https://cf.example.test');
    await tester.enterText(find.byType(TextField).at(1), 'hub-tok');
    await tester.tap(find.text('연결 테스트'));
    await tester.pumpAndSettle();

    // Auto-detected Cloudflare Access -> reveals dedicated Cloudflare inputs!
    expect(find.text('🔐 Cloudflare Access 인증 감지됨'), findsOneWidget);
    expect(find.text('CF-Access-Client-Id'), findsOneWidget);
    expect(find.text('CF-Access-Client-Secret'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, 'CF-Access-Client-Id'), 'id-123.access');
    await tester.enterText(find.widgetWithText(TextField, 'CF-Access-Client-Secret'), 'sec-456');
    await tester.drag(find.byType(ListView).first, const Offset(0, -300));
    await tester.pumpAndSettle();
    await tester.tap(find.text('연결 테스트'));
    await tester.pumpAndSettle();

    expect(find.textContaining('연결 성공!'), findsOneWidget);
    expect(seenCfIds, contains('id-123.access'));
    expect(seenCfSecrets, contains('sec-456'));

    controller.disconnect();
  });

  test('Detects HTTP Basic Auth and custom proxy HTML gates distinctly', () async {
    final basicMock = MockClient((req) async {
      if (req.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      return http.Response(
        'Unauthorized',
        401,
        headers: {'www-authenticate': 'Basic realm="Protected"'},
      );
    });
    final basicApi = HubApiClient(
      baseUrl: 'https://basic.example.test',
      token: '',
      httpClient: basicMock,
    );
    final basicRes = await basicApi.testConnection();
    expect(basicRes.ok, isFalse);
    expect(basicRes.authGate, AuthGateType.basicAuth);

    final ssoMock = MockClient((req) async {
      if (req.url.path == '/health') {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      return http.Response(
        '<!doctype html><html><body>Authelia Login</body></html>',
        200,
        headers: {'content-type': 'text/html'},
      );
    });
    final ssoApi = HubApiClient(
      baseUrl: 'https://sso.example.test',
      token: 'tok',
      httpClient: ssoMock,
    );
    final ssoRes = await ssoApi.testConnection();
    expect(ssoRes.ok, isFalse);
    expect(ssoRes.authGate, AuthGateType.customProxy);
  });

  test('Standalone GitHub Release fallback detects newer app version even without hub connection', () async {
    final ghMock = MockClient((req) async {
      return http.Response(
        jsonEncode({
          'tag_name': 'v0.9.0',
          'html_url': 'https://github.com/insightflo/peers-bridge/releases/tag/v0.9.0',
          'published_at': '2026-12-05T12:00:00Z',
          'body': 'Standalone update test',
          'assets': [
            {
              'name': 'peers-bridge-android.apk',
              'browser_download_url':
                  'https://github.com/insightflo/peers-bridge/releases/download/v0.9.0/peers-bridge-android.apk',
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final direct = await HubApiClient.fetchLatestReleaseFromGitHub(
      appVersion: '0.3.2',
      httpClient: ghMock,
    );
    expect(direct, isNotNull);
    expect(direct!.appUpdateAvailable, isTrue);
    expect(direct.updateAvailable, isTrue);
    expect(direct.latestRelease?.apkUrl, endsWith('peers-bridge-android.apk'));

    final upToDate = await HubApiClient.fetchLatestReleaseFromGitHub(
      appVersion: '0.9.0',
      httpClient: ghMock,
    );
    expect(upToDate!.appUpdateAvailable, isFalse);
    expect(upToDate.updateAvailable, isFalse);

    // HubController falls back to standalone GitHub check when no hub is configured
    SharedPreferences.setMockInitialValues({});
    final controller = HubController(
      enableNotifications: false,
      appVersion: '0.3.2',
      standaloneUpdateFetcher: (v) => HubApiClient.fetchLatestReleaseFromGitHub(
        appVersion: v,
        httpClient: ghMock,
      ),
    );
    await controller.init();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.hasUpdateAlert, isTrue);
    expect(controller.versionInfo?.latestRelease?.version, '0.9.0');
    controller.disconnect();
  });

  testWidgets('HomeShell launches interactive Cloudflare WebView login and reconnects with Cookie',
      (tester) async {
    final seenCookies = <String>[];
    final mock = MockClient((req) async {
      final cookie = req.headers['Cookie'] ?? '';
      if (cookie.isNotEmpty) seenCookies.add(cookie);
      if (cookie != 'CF_Authorization=jwt-ok') {
        return http.Response(
          '<!doctype html><html><title>Sign in · Cloudflare Access</title></html>',
          200,
          headers: {'content-type': 'text/html'},
        );
      }
      if (req.url.path == '/health') {
        return http.Response(
          jsonEncode({'status': 'ok', 'peers': 1}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.url.path == '/api/peers') {
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'p1', 'alias': 'Bot1', 'status': 'online'},
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.url.path == '/api/snapshot') {
        return http.Response(
          jsonEncode({
            'peers': [{'id': 'p1', 'alias': 'Bot1', 'status': 'online'}],
            'rooms': [],
            'tasks': [],
            'task_counts': {},
            'recent_messages': [],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.url.path == '/api/stream') {
        return http.Response(': connected\n\n', 200);
      }
      return http.Response(jsonEncode({'ok': true}), 200);
    });

    final fakeWebAuth = _FakeWebAuthService('CF_Authorization=jwt-ok');

    SharedPreferences.setMockInitialValues({});
    final controller = HubController(
      enableNotifications: false,
      webAuthService: fakeWebAuth,
      clientFactory: (p) => HubApiClient(
        baseUrl: p.url,
        token: p.token,
        extraHeaders: p.serviceAuthHeaders,
        httpClient: mock,
      ),
    );
    await controller.init();
    await controller.addAndActivateHub(
      url: 'https://peers.example.test',
      token: 'hub-tok',
      name: 'CF Hub',
    );
    expect(controller.connectionState, HubConnectionState.error);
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

    expect(find.text('🔐 Cloudflare 로그인'), findsOneWidget);
    await tester.tap(find.text('🔐 Cloudflare 로그인'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('post-auth-connect-dialog')), findsOneWidget);
    expect(find.byKey(const ValueKey('post-auth-connect-btn')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('post-auth-connect-btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));

    expect(fakeWebAuth.openedUrl, 'https://peers.example.test');
    expect(seenCookies, contains('CF_Authorization=jwt-ok'));
    expect(controller.lastAuthGate, AuthGateType.none);
    expect(controller.peers.map((p) => p.alias), contains('Bot1'));
    expect(controller.activeHub?.extraHeaders['Cookie'], 'CF_Authorization=jwt-ok');

    controller.disconnect();
  });

  testWidgets(
    'Interactive Cloudflare login clears stale Service Token headers and upgrades http to https',
    (tester) async {
      final seenHeaders = <Map<String, String>>[];
      final mock = MockClient((req) async {
        seenHeaders.add(Map<String, String>.from(req.headers));
        final hasSt = req.headers.keys.any(
          (k) => k.toLowerCase() == 'cf-access-client-id',
        );
        final cookie = req.headers['Cookie'] ?? '';
        // Simulate Cloudflare Strict Service Token Auth: if stale CF-Access-Client-Id
        // is present OR scheme is still http, reject with 302 to Cloudflare Access.
        if (hasSt ||
            req.url.scheme != 'https' ||
            !cookie.contains('CF_Authorization=fresh-jwt')) {
          return http.Response(
            '',
            302,
            headers: {
              'location':
                  'https://team.cloudflareaccess.com/cdn-cgi/access/login/peers.example.test',
            },
          );
        }
        if (req.url.path == '/health') {
          return http.Response(
            jsonEncode({'status': 'ok', 'peers': 1}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/peers') {
          return http.Response(
            jsonEncode({
              'peers': [
                {'id': 'b1', 'alias': 'BotOk', 'status': 'online'},
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/snapshot') {
          return http.Response(
            jsonEncode({
              'peers': [
                {'id': 'b1', 'alias': 'BotOk', 'status': 'online'},
              ],
              'rooms': [],
              'tasks': [],
              'task_counts': {},
              'recent_messages': [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/stream') {
          return http.Response(': connected\n\n', 200);
        }
        return http.Response(jsonEncode({'ok': true}), 200);
      });

      final fakeWebAuth = _FakeSessionWebAuthService(
        const WebAuthSession(
          cookie: 'CF_Authorization=fresh-jwt',
          userAgent: 'Mozilla/5.0 Mobile Chrome/131.0',
          finalOrigin: 'https://peers.example.test',
        ),
      );

      SharedPreferences.setMockInitialValues({});
      final controller = HubController(
        enableNotifications: false,
        webAuthService: fakeWebAuth,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          extraHeaders: p.serviceAuthHeaders,
          httpClient: mock,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'http://peers.example.test',
        token: 'hub-tok',
        name: 'Stale ST Hub',
        cfAccessClientId: 'stale-id.access',
        cfAccessClientSecret: 'stale-secret',
        extraHeaders: const {'cookie': 'CF_Authorization=old'},
      );
      expect(controller.connectionState, HubConnectionState.error);
      expect(controller.lastAuthGate, AuthGateType.cloudflareAccess);
      expect(controller.lastError, contains('HTTP 302'));
      expect(controller.lastError, contains('ST헤더:있음'));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => HomeShell(controller: controller),
          ),
        ),
      );

      await tester.tap(find.text('🔐 Cloudflare 로그인'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('post-auth-connect-btn')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('post-auth-connect-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));

      expect(controller.activeHub?.url, 'https://peers.example.test');
      expect(controller.activeHub?.cfAccessClientId, isEmpty);
      expect(controller.activeHub?.cfAccessClientSecret, isEmpty);
      expect(
        controller.activeHub?.extraHeaders['Cookie'],
        'CF_Authorization=fresh-jwt',
      );
      expect(
        controller.activeHub?.extraHeaders['User-Agent'],
        'Mozilla/5.0 Mobile Chrome/131.0',
      );
      expect(controller.lastAuthGate, AuthGateType.none);
      expect(controller.peers.map((p) => p.alias), contains('BotOk'));
      expect(
        seenHeaders.last.keys.any(
          (k) => k.toLowerCase() == 'cf-access-client-id',
        ),
        isFalse,
      );

      controller.disconnect();
    },
  );

  test(
    'HubApiClient preserves Cookie and Authorization across same-host http->https 301 redirect',
    () async {
      final seenUris = <Uri>[];
      final seenAuth = <String>[];
      final seenCookies = <String>[];
      final mock = MockClient((req) async {
        seenUris.add(req.url);
        seenAuth.add(req.headers['Authorization'] ?? '');
        seenCookies.add(req.headers['Cookie'] ?? '');
        if (req.url.scheme == 'http') {
          return http.Response(
            '',
            301,
            headers: {
              'location': 'https://peers.example.test/api/snapshot',
            },
          );
        }
        return http.Response(
          jsonEncode({
            'peers': [],
            'rooms': [],
            'tasks': [],
            'task_counts': {},
            'recent_messages': [],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final client = HubApiClient(
        baseUrl: 'http://peers.example.test',
        token: 'secret-tok',
        extraHeaders: const {'Cookie': 'CF_Authorization=jwt-keep'},
        httpClient: mock,
      );
      await client.fetchSnapshot();
      expect(seenUris.length, 2);
      expect(seenUris[0].scheme, 'http');
      expect(seenUris[1].scheme, 'https');
      expect(seenAuth[1], 'Bearer secret-tok');
      expect(seenCookies[1], 'CF_Authorization=jwt-keep');
      client.close();
    },
  );

  test(
    'HubApiClient does not false-positive Cloudflare Access on valid JSON chat messages mentioning Cloudflare Access',
    () async {
      final mock = MockClient((req) async {
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'b1', 'alias': 'OpenBot', 'status': 'online'},
            ],
            'rooms': [],
            'tasks': [],
            'task_counts': {},
            'recent_messages': [
              {
                'id': 42,
                'from_id': 'b1',
                'to_id': 'me',
                'text':
                    'Fix Cloudflare Access sessions and /cdn-cgi/access redirect on dry-mud.cloudflareaccess.com',
                'sent_at': '2026-12-05T15:00:00Z',
                'delivered': true,
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final client = HubApiClient(
        baseUrl: 'https://peers.example.test',
        token: 'secret-tok',
        extraHeaders: const {'Cookie': 'CF_Authorization=jwt-ok'},
        httpClient: mock,
      );
      final snap = await client.fetchSnapshot();
      expect(snap.peers.length, 1);
      expect(snap.recentMessages.length, 1);
      expect(snap.recentMessages.first.text, contains('Cloudflare Access'));
      client.close();
    },
  );

  test('In-app APK updater reports progress and triggers native installer', () async {
    final ghMock = MockClient((req) async {
      return http.Response(
        jsonEncode({
          'tag_name': 'v0.9.9',
          'html_url': 'https://github.com/insightflo/peers-bridge/releases/tag/v0.9.9',
          'assets': [
            {
              'name': 'peers-bridge-android.apk',
              'browser_download_url':
                  'https://github.com/insightflo/peers-bridge/releases/download/v0.9.9/peers-bridge-android.apk',
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final fakeUpdater = _FakeAppUpdateService();
    final progressValues = <double?>[];

    SharedPreferences.setMockInitialValues({});
    final controller = HubController(
      enableNotifications: false,
      appVersion: '0.3.4',
      appUpdateService: fakeUpdater,
      standaloneUpdateFetcher: (v) => HubApiClient.fetchLatestReleaseFromGitHub(
        appVersion: v,
        httpClient: ghMock,
      ),
    );
    controller.addListener(() {
      if (controller.appUpdating) progressValues.add(controller.appUpdateProgress);
    });
    await controller.init();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.hasUpdateAlert, isTrue);

    final res = await controller.downloadAndInstallAppUpdate();
    expect(res.ok, isTrue);
    expect(fakeUpdater.requestedUrl, endsWith('peers-bridge-android.apk'));
    expect(progressValues, contains(0.5));
    expect(progressValues, contains(1.0));
    expect(controller.appUpdating, isFalse);
    controller.disconnect();
  });
}

class _FakeWebAuthService extends WebAuthService {
  _FakeWebAuthService(this._cookie) : super(isAndroidOverride: true);
  final String _cookie;
  String? openedUrl;

  @override
  Future<String?> openInteractiveLogin(String hubUrl) async {
    openedUrl = hubUrl;
    return _cookie;
  }
}

class _FakeSessionWebAuthService extends WebAuthService {
  _FakeSessionWebAuthService(this._session) : super(isAndroidOverride: true);
  final WebAuthSession _session;
  String? openedUrl;

  @override
  Future<WebAuthSession?> openInteractiveLoginSession(String hubUrl) async {
    openedUrl = hubUrl;
    return _session;
  }
}

class _FakeAppUpdateService extends AppUpdateService {
  _FakeAppUpdateService() : super(isAndroidOverride: true);
  String? requestedUrl;

  @override
  Future<AppUpdateInstallResult> downloadAndInstall(
    String apkUrl, {
    void Function(double? fraction, int receivedBytes, int totalBytes)?
    onProgress,
  }) async {
    requestedUrl = apkUrl;
    onProgress?.call(0.5, 25 * 1024 * 1024, 50 * 1024 * 1024);
    onProgress?.call(1.0, 50 * 1024 * 1024, 50 * 1024 * 1024);
    return const AppUpdateInstallResult(ok: true, message: '설치 화면을 열었습니다.');
  }
}
