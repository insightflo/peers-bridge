// App ↔ server update sync: models, API client, controller, and UI for
// `GET /api/version` + `POST /api/system/update`.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

http.Response _json(Object data, [int status = 200]) => http.Response(
  jsonEncode(data),
  status,
  headers: const {'content-type': 'application/json; charset=utf-8'},
);

const _apkUrl =
    'https://github.com/acme/peers_bridge/releases/download/v0.2.0/app-release.apk';
const _releaseUrl = 'https://github.com/acme/peers_bridge/releases/tag/v0.2.0';
const _updateCmd = 'cd /opt/peers-bridge && git pull && ./restart.sh';

Map<String, dynamic> _versionPayload({
  bool outdated = true,
  bool selfUpdateEnabled = true,
  String serverVersion = '0.1.9',
}) => {
  'server_version': serverVersion,
  'app_version': '0.2.0',
  'repo': 'acme/peers_bridge',
  'latest_release': {
    'version': '0.2.0',
    'tag': 'v0.2.0',
    'html_url': _releaseUrl,
    'apk_url': _apkUrl,
    'published_at': '2026-12-01T00:00:00Z',
    'notes': 'Update sync',
  },
  'checked_at': '2026-12-05T00:00:00Z',
  'check_error': null,
  'server_update_available': outdated,
  'app_update_available': outdated,
  'version_mismatch': outdated,
  'update_available': outdated,
  'deploy_mode': 'railway',
  'self_update_enabled': selfUpdateEnabled,
  'update_command': _updateCmd,
  'updating': false,
};

/// Recorded request against the fake hub.
class _Req {
  _Req(this.method, this.url, this.body);
  final String method;
  final Uri url;
  final String body;
  bool get isRefresh => url.queryParameters['refresh'] == '1';
}

/// Fake hub: serves a minimal snapshot + SSE, and routes `/api/version` and
/// `/api/system/update` through the [version] / [update] handlers so each test
/// can swap behaviour without rebuilding the client.
class _FakeHub {
  _FakeHub({
    Map<String, dynamic> Function()? version,
    Future<http.Response> Function()? update,
    Future<http.Response> Function(String peerId)? peerUpdate,
  }) : _version = version ?? _versionPayload,
       _update = update ?? (() async => _json({'ok': true, 'status': 'done'})),
       _peerUpdate =
           peerUpdate ??
           ((_) async => _json({
             'ok': true,
             'mode': 'remote_bridge',
             'status': 'queued',
             'detail': 'Bridge update queued',
             'target_id': 'bot-remote',
           }));

  final Map<String, dynamic> Function() _version;
  final Future<http.Response> Function() _update;
  final Future<http.Response> Function(String peerId) _peerUpdate;
  final List<_Req> requests = [];
  int versionStatus = 200;

  /// Keeps SSE responses open (like a real hub) so the controller never
  /// schedules a reconnect timer; a pending Timer would trip the widget-test
  /// binding's `!timersPending` invariant before tearDown can run.
  final List<StreamController<List<int>>> _sseStreams = [];

  late final http.Client client = MockClient.streaming((
    request,
    bodyStream,
  ) async {
    final body = await bodyStream.bytesToString();
    requests.add(_Req(request.method, request.url, body));
    final path = request.url.path;
    if (path == '/api/stream') {
      final ctrl = StreamController<List<int>>();
      ctrl.add(utf8.encode(': connected\n\n'));
      _sseStreams.add(ctrl);
      return http.StreamedResponse(
        ctrl.stream,
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    }
    final http.Response resp;
    if (path == '/api/snapshot') {
      resp = _json({
        'peers': [
          {
            'id': 'op01',
            'alias': 'Operator',
            'role': 'human',
            'status': 'online',
          },
          {
            'id': 'bot-remote',
            'alias': 'RemoteBot',
            'kind': 'openbot',
            'status': 'online',
            'client_adapter': 'openbot_bridge.py',
            'update_available': true,
          },
        ],
        'recent_messages': [],
        'rooms': [],
        'tasks': [],
        'task_counts': {},
      });
    } else if (path == '/api/version') {
      resp = _json(_version(), versionStatus);
    } else if (path == '/api/system/update') {
      resp = await _update();
    } else if (path.startsWith('/api/peers/') && path.endsWith('/update')) {
      final segments = path.split('/');
      final peerId = segments.length > 3
          ? Uri.decodeComponent(segments[3])
          : '';
      resp = await _peerUpdate(peerId);
    } else {
      resp = _json({'ok': true});
    }
    return http.StreamedResponse(
      Stream.value(resp.bodyBytes),
      resp.statusCode,
      headers: resp.headers,
      reasonPhrase: resp.reasonPhrase,
    );
  });

  void dispose() {
    for (final s in _sseStreams) {
      s.close();
    }
  }

  Iterable<_Req> get(String path) =>
      requests.where((r) => r.method == 'GET' && r.url.path == path);
  Iterable<_Req> post(String path) =>
      requests.where((r) => r.method == 'POST' && r.url.path == path);
}

HubController _controller(_FakeHub hub, {String appVersion = '0.1.9'}) {
  addTearDown(hub.dispose);
  return HubController(
    enableNotifications: false,
    appVersion: appVersion,
    clientFactory: (profile) => HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: hub.client,
    ),
  );
}

/// Scrolls HubsTab's lazily-built ListView until the version-sync card is
/// built. The card sits under 앱 설정 (per spec), below the default 800×600
/// test viewport, so finders miss it until it is scrolled into the cache.
Future<void> _revealSyncCard(WidgetTester tester) async {
  final scrollable = find
      .descendant(of: find.byType(HubsTab), matching: find.byType(Scrollable))
      .first;
  await tester.scrollUntilVisible(
    find.text('버전 및 업데이트 동기화'),
    200,
    scrollable: scrollable,
  );
  await tester.pumpAndSettle();
}

/// Connects [controller] to the fake hub and lets the non-blocking auto
/// version check (fired after `connectActiveHub` succeeds) settle. Widget
/// tests must pass [settle] backed by `tester.pump()` because the test
/// binding is fake-async and `Future.delayed` alone never advances.
Future<void> _connect(
  HubController controller, {
  Future<void> Function()? settle,
}) async {
  await controller.addAndActivateHub(url: 'https://hub.test', token: 'secret');
  final tick = settle ?? () => Future<void>.delayed(Duration.zero);
  for (var i = 0; i < 5; i++) {
    await tick();
  }
}

void main() {
  group('HubApiClient', () {
    test('fetchVersionInfo parses outdated app/server state', () async {
      final hub = _FakeHub();
      final api = HubApiClient(
        baseUrl: 'https://hub.test',
        token: 'secret',
        httpClient: hub.client,
      );

      final info = await api.fetchVersionInfo(appVersion: '0.1.9');

      expect(info.serverVersion, '0.1.9');
      expect(info.appVersion, '0.2.0');
      expect(info.repo, 'acme/peers_bridge');
      expect(info.checkedAt, '2026-12-05T00:00:00Z');
      expect(info.checkError, isNull);
      expect(info.deployMode, 'railway');
      expect(info.selfUpdateEnabled, isTrue);
      expect(info.updateCommand, _updateCmd);
      expect(info.updating, isFalse);
      expect(info.serverUpdateAvailable, isTrue);
      expect(info.appUpdateAvailable, isTrue);
      expect(info.versionMismatch, isTrue);
      expect(info.updateAvailable, isTrue);
      expect(info.latestRelease, isNotNull);
      expect(info.latestRelease!.version, '0.2.0');
      expect(info.latestRelease!.tag, 'v0.2.0');
      expect(info.latestRelease!.htmlUrl, _releaseUrl);
      expect(info.latestRelease!.apkUrl, _apkUrl);
      expect(info.latestRelease!.publishedAt, '2026-12-01T00:00:00Z');
      expect(info.latestRelease!.notes, 'Update sync');

      final req = hub.get('/api/version').single;
      expect(req.url.queryParameters['app_version'], '0.1.9');
      expect(req.isRefresh, isFalse);
    });

    test('fetchVersionInfo reports up-to-date and sends refresh=1', () async {
      final hub = _FakeHub(
        version: () => _versionPayload(outdated: false, serverVersion: '0.2.0'),
      );
      final api = HubApiClient(
        baseUrl: 'https://hub.test',
        token: 'secret',
        httpClient: hub.client,
      );

      final info = await api.fetchVersionInfo(refresh: true);

      expect(info.updateAvailable, isFalse);
      expect(info.appUpdateAvailable, isFalse);
      expect(info.serverUpdateAvailable, isFalse);
      expect(info.versionMismatch, isFalse);
      final req = hub.get('/api/version').single;
      expect(req.url.queryParameters['app_version'], kAppVersion);
      expect(req.isRefresh, isTrue);
    });

    test('VersionInfo tolerates missing fields (older hub)', () {
      final info = VersionInfo.fromJson({'ok': true});
      expect(info.serverVersion, '');
      expect(info.latestRelease, isNull);
      expect(info.updateAvailable, isFalse);
      expect(info.updateCommand, '');
    });

    test('triggerServerUpdate returns ok result on 200', () async {
      final hub = _FakeHub(
        update: () async =>
            _json({'ok': true, 'status': 'restarting', 'output': 'pulled'}),
      );
      final api = HubApiClient(
        baseUrl: 'https://hub.test',
        token: 'secret',
        httpClient: hub.client,
      );

      final res = await api.triggerServerUpdate();

      expect(res.ok, isTrue);
      expect(res.status, 'restarting');
      expect(res.output, 'pulled');
      expect(res.error, isNull);
      final req = hub.post('/api/system/update').single;
      expect(req.body, '{}');
    });

    test(
      'triggerServerUpdate handles 403 self_update_disabled cleanly',
      () async {
        for (final status in [403, 409]) {
          final hub = _FakeHub(
            update: () async => _json({
              'ok': false,
              'error': 'self_update_disabled',
              'message': 'Self-update is disabled on this hub.',
              'update_command': _updateCmd,
            }, status),
          );
          final api = HubApiClient(
            baseUrl: 'https://hub.test',
            token: 'secret',
            httpClient: hub.client,
          );

          final res = await api.triggerServerUpdate();

          expect(res.ok, isFalse, reason: 'status $status');
          expect(res.error, 'self_update_disabled');
          expect(res.message, 'Self-update is disabled on this hub.');
          expect(res.updateCommand, _updateCmd);
        }
      },
    );

    test('triggerServerUpdate still throws on non-JSON 5xx', () async {
      final hub = _FakeHub(
        update: () async =>
            http.Response('Internal Server Error', 500, reasonPhrase: 'oops'),
      );
      final api = HubApiClient(
        baseUrl: 'https://hub.test',
        token: 'secret',
        httpClient: hub.client,
      );
      await expectLater(
        api.triggerServerUpdate(),
        throwsA(isA<HubApiException>()),
      );
    });

    test(
      'triggerPeerUpdate posts empty JSON to encoded peer endpoint',
      () async {
        final hub = _FakeHub(
          peerUpdate: (peerId) async {
            expect(peerId, 'bot space');
            return _json({
              'ok': true,
              'mode': 'remote_bridge',
              'status': 'queued',
              'detail': 'Bridge update queued',
              'target_id': peerId,
              'room_id': 'direct:bot space',
              'message_id': 42,
            });
          },
        );
        final api = HubApiClient(
          baseUrl: 'https://hub.test',
          token: 'secret',
          httpClient: hub.client,
        );

        final res = await api.triggerPeerUpdate('bot space');

        expect(res.ok, isTrue);
        expect(res.mode, 'remote_bridge');
        expect(res.status, 'queued');
        expect(res.detail, 'Bridge update queued');
        expect(res.targetId, 'bot space');
        expect(res.roomId, 'direct:bot space');
        expect(res.messageId, 42);
        final req = hub.post('/api/peers/bot%20space/update').single;
        expect(req.body, '{}');
      },
    );

    test('triggerPeerUpdate converts JSON 4xx into a clean failure', () async {
      final hub = _FakeHub(
        peerUpdate: (_) async => _json({
          'ok': false,
          'mode': 'remote_bridge',
          'status': 'failed',
          'detail': 'already updating',
          'target_id': 'bot-remote',
        }, 409),
      );
      final api = HubApiClient(
        baseUrl: 'https://hub.test',
        token: 'secret',
        httpClient: hub.client,
      );

      final res = await api.triggerPeerUpdate('bot-remote');

      expect(res.ok, isFalse);
      expect(res.status, 'failed');
      expect(res.detail, 'already updating');
    });
  });

  group('HubController', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test(
      'checkForUpdates populates versionInfo and drives hasUpdateAlert',
      () async {
        var payload = _versionPayload();
        final hub = _FakeHub(version: () => payload);
        final controller = _controller(hub);
        addTearDown(controller.dispose);
        await _connect(controller);

        // Non-blocking auto check after connect has already run.
        expect(hub.get('/api/version'), isNotEmpty);
        expect(controller.versionInfo, isNotNull);
        expect(controller.versionInfo!.updateAvailable, isTrue);
        expect(controller.hasUpdateAlert, isTrue);

        // Dismiss hides the banner but keeps versionInfo.
        controller.dismissUpdateBanner();
        expect(controller.updateBannerDismissed, isTrue);
        expect(controller.hasUpdateAlert, isFalse);
        expect(controller.versionInfo!.updateAvailable, isTrue);

        // Hub gets updated → next check clears the alert.
        payload = _versionPayload(outdated: false, serverVersion: '0.2.0');
        await controller.checkForUpdates(refresh: true);
        expect(controller.versionInfo!.updateAvailable, isFalse);
        expect(controller.hasUpdateAlert, isFalse);
        expect(hub.get('/api/version').last.isRefresh, isTrue);
        expect(controller.checkingUpdates, isFalse);

        // App up to date with GitHub Release while server is older -> NO app update alert!
        payload = {
          ..._versionPayload(outdated: false, serverVersion: '0.1.9'),
          'server_update_available': true,
          'app_update_available': false,
          'version_mismatch': true,
          'update_available': true,
        };
        await controller.checkForUpdates(refresh: true);
        expect(controller.hasUpdateAlert, isFalse);
      },
    );

    test('checkForUpdates is fail-open on 404 and network errors', () async {
      final hub = _FakeHub();
      final controller = _controller(hub);
      addTearDown(controller.dispose);
      await _connect(controller);
      final before = controller.versionInfo;
      expect(before, isNotNull);

      hub.versionStatus = 404;
      await controller.checkForUpdates(refresh: true);
      expect(controller.versionInfo, same(before));
      expect(controller.lastError, isNull);
      expect(controller.connectionState, HubConnectionState.live);
      expect(controller.checkingUpdates, isFalse);

      hub.versionStatus = 500;
      await controller.checkForUpdates(refresh: true);
      expect(controller.versionInfo, same(before));
      expect(controller.lastError, isNull);
    });

    test('version state resets on disconnect and hub switch', () async {
      final hub = _FakeHub();
      final controller = _controller(hub);
      addTearDown(controller.dispose);
      await _connect(controller);
      controller.dismissUpdateBanner();
      expect(controller.versionInfo, isNotNull);

      controller.disconnect();
      expect(controller.versionInfo, isNull);
      expect(controller.updateBannerDismissed, isFalse);
      expect(controller.hasUpdateAlert, isFalse);

      await _connect(controller);
      expect(controller.versionInfo, isNotNull);
      expect(controller.hasUpdateAlert, isTrue);

      await controller.addAndActivateHub(
        url: 'https://other.test',
        token: 't2',
      );
      expect(controller.activeHub!.url, 'https://other.test');
      // Fresh hub → banner dismissal is forgotten and info re-fetched.
      expect(controller.updateBannerDismissed, isFalse);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(controller.versionInfo, isNotNull);
    });

    test(
      'triggerServerUpdate (enabled, 200) toggles flag and refreshes',
      () async {
        final gate = Completer<http.Response>();
        final hub = _FakeHub(update: () => gate.future);
        final controller = _controller(hub);
        addTearDown(controller.dispose);
        await _connect(controller);
        hub.requests.clear();

        expect(controller.triggeringServerUpdate, isFalse);
        final pending = controller.triggerServerUpdate();
        await Future<void>.delayed(Duration.zero);
        expect(controller.triggeringServerUpdate, isTrue);
        expect(hub.post('/api/system/update').single.body, '{}');

        gate.complete(_json({'ok': true, 'status': 'done'}));
        final res = await pending;

        expect(res.ok, isTrue);
        expect(controller.triggeringServerUpdate, isFalse);
        // Success triggers a forced re-check of versions.
        expect(hub.get('/api/version').single.isRefresh, isTrue);
      },
    );

    test(
      'triggerServerUpdate (disabled, 403) returns clean failure, no refresh',
      () async {
        final hub = _FakeHub(
          version: () => _versionPayload(selfUpdateEnabled: false),
          update: () async => _json({
            'ok': false,
            'error': 'self_update_disabled',
            'message': 'Run it manually.',
            'update_command': _updateCmd,
          }, 403),
        );
        final controller = _controller(hub);
        addTearDown(controller.dispose);
        await _connect(controller);
        hub.requests.clear();

        final res = await controller.triggerServerUpdate();

        expect(res.ok, isFalse);
        expect(res.error, 'self_update_disabled');
        expect(res.message, 'Run it manually.');
        expect(res.updateCommand, _updateCmd);
        expect(controller.triggeringServerUpdate, isFalse);
        expect(hub.get('/api/version'), isEmpty);
        expect(controller.lastError, isNull);
      },
    );

    test('triggerPeerUpdate exposes progress and refreshes peers', () async {
      final gate = Completer<http.Response>();
      final hub = _FakeHub(peerUpdate: (_) => gate.future);
      final controller = _controller(hub);
      addTearDown(controller.dispose);
      await _connect(controller);
      hub.requests.clear();

      final pending = controller.triggerPeerUpdate('bot-remote');
      await Future<void>.delayed(Duration.zero);
      expect(controller.updatingPeerIds, contains('bot-remote'));

      gate.complete(
        _json({
          'ok': true,
          'mode': 'remote_bridge',
          'status': 'queued',
          'detail': 'Bridge update queued',
          'target_id': 'bot-remote',
        }),
      );
      final res = await pending;

      expect(res.ok, isTrue);
      expect(res.status, 'queued');
      expect(controller.updatingPeerIds, isNot(contains('bot-remote')));
      expect(hub.get('/api/snapshot'), hasLength(1));
      expect(controller.lastError, isNull);
    });

    test('triggerPeerUpdate without a hub resolves to clean failure', () async {
      final controller = _controller(_FakeHub());
      addTearDown(controller.dispose);
      final res = await controller.triggerPeerUpdate('bot-remote');
      expect(res.ok, isFalse);
      expect(res.status, 'failed');
      expect(res.targetId, 'bot-remote');
    });

    test(
      'triggerServerUpdate without a hub resolves to not_connected',
      () async {
        final controller = _controller(_FakeHub());
        addTearDown(controller.dispose);
        final res = await controller.triggerServerUpdate();
        expect(res.ok, isFalse);
        expect(res.error, 'not_connected');
      },
    );
  });

  group('Widgets', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    testWidgets('HomeShell shows the update banner when outdated', (
      tester,
    ) async {
      final hub = _FakeHub();
      final controller = _controller(hub);
      addTearDown(controller.dispose);
      await _connect(controller, settle: tester.pump);

      await tester.pumpWidget(
        MaterialApp(
          home: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => HomeShell(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('새 업데이트 있음'), findsOneWidget);
      expect(find.textContaining('앱 v0.1.9 → v0.2.0'), findsOneWidget);
      expect(find.textContaining('서버 v0.1.9 → v0.2.0'), findsOneWidget);

      // Banner sits between the AppBar and the tab body.
      final bannerDy = tester.getTopLeft(find.textContaining('새 업데이트 있음')).dy;
      expect(
        bannerDy,
        greaterThan(tester.getBottomLeft(find.byType(AppBar)).dy - 1),
      );

      // Jump button lands on the 허브 tab (index 3) with the sync card.
      await tester.tap(find.text('허브 탭'));
      await tester.pumpAndSettle();
      await _revealSyncCard(tester);
      expect(find.text('버전 및 업데이트 동기화'), findsOneWidget);
      expect(find.textContaining('새 업데이트 있음'), findsOneWidget);

      // Close dismisses the banner (state lives in the controller).
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(find.textContaining('새 업데이트 있음'), findsNothing);
      expect(controller.updateBannerDismissed, isTrue);
    });

    testWidgets('HomeShell hides the banner when up to date', (tester) async {
      final hub = _FakeHub(
        version: () => _versionPayload(outdated: false, serverVersion: '0.2.0'),
      );
      final controller = _controller(hub);
      addTearDown(controller.dispose);
      await _connect(controller, settle: tester.pump);
      expect(controller.versionInfo!.updateAvailable, isFalse);

      await tester.pumpWidget(
        MaterialApp(
          home: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => HomeShell(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('새 업데이트 있음'), findsNothing);
    });

    testWidgets('HubsTab renders version sync card with APK download', (
      tester,
    ) async {
      final hub = _FakeHub();
      final controller = _controller(hub);
      addTearDown(controller.dispose);
      await _connect(controller, settle: tester.pump);

      final opened = <Uri>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HubsTab(
              controller: controller,
              launcher: (uri) async {
                opened.add(uri);
                return true;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _revealSyncCard(tester);
      expect(find.text('버전 및 업데이트 동기화'), findsOneWidget);
      expect(find.text('앱 버전'), findsOneWidget);
      // App row + server row both read v0.1.9 (injected appVersion, server).
      expect(find.text('v0.1.9'), findsNWidgets(2));
      expect(find.text('v0.2.0'), findsOneWidget); // latest release row
      expect(find.text('업데이트 필요'), findsOneWidget);
      expect(find.text('앱·서버 버전 차이'), findsNothing);
      expect(find.text('다시 확인'), findsOneWidget);
      expect(find.text('최신 Android APK 다운로드 · 설치'), findsOneWidget);
      expect(find.text('서버 지금 업데이트'), findsOneWidget);
      expect(find.text('업데이트 명령 복사'), findsNothing);

      await tester.tap(find.text('최신 Android APK 다운로드 · 설치'));
      await tester.pumpAndSettle();
      expect(opened, [Uri.parse(_apkUrl)]);

      // 다시 확인 forces a refresh=1 version check.
      hub.requests.clear();
      await tester.tap(find.text('다시 확인'));
      for (var i = 0; i < 5; i++) {
        await tester.pump();
      }
      expect(hub.get('/api/version').single.isRefresh, isTrue);
    });

    testWidgets('HubsTab falls back to copyable command when self-update off', (
      tester,
    ) async {
      final hub = _FakeHub(
        version: () => _versionPayload(selfUpdateEnabled: false),
      );
      final controller = _controller(hub);
      addTearDown(controller.dispose);
      await _connect(controller, settle: tester.pump);

      final clipboardCalls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          clipboardCalls.add(call);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: HubsTab(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      await _revealSyncCard(tester);
      expect(find.text('서버 지금 업데이트'), findsNothing);
      expect(find.text('자동 업데이트가 꺼져 있어 허브 관리자가 업데이트해야 합니다.'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('hub-manual-update-toggle')),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == _updateCmd,
        ),
        findsNothing,
      );
      expect(find.text('업데이트 명령 복사'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('hub-manual-update-toggle')));
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == _updateCmd,
        ),
        findsOneWidget,
      );
      expect(find.text('업데이트 명령 복사'), findsOneWidget);

      await tester.tap(find.text('업데이트 명령 복사'));
      await tester.pumpAndSettle();

      final setData = clipboardCalls.where(
        (c) => c.method == 'Clipboard.setData',
      );
      expect(setData, hasLength(1));
      expect((setData.single.arguments as Map)['text'], _updateCmd);
      expect(find.text('업데이트 명령을 복사했습니다.'), findsOneWidget);
      expect(hub.post('/api/system/update'), isEmpty);
    });

    testWidgets('HubsTab shows server-update SnackBar feedback', (
      tester,
    ) async {
      final hub = _FakeHub(
        update: () async => _json({'ok': true, 'status': 'done'}),
      );
      final controller = _controller(hub);
      addTearDown(controller.dispose);
      await _connect(controller, settle: tester.pump);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HubsTab(controller: controller, launcher: (_) async => true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _revealSyncCard(tester);
      await tester.tap(find.text('서버 지금 업데이트'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('서버 업데이트 완료'), findsOneWidget);
      expect(hub.post('/api/system/update'), hasLength(1));
    });
  });
}
