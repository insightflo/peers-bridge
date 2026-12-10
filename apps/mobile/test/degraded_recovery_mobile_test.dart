import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/kubai_icon.dart';

double _relativeLuminance(Color c) {
  double linearize(double v) => v <= 0.03928
      ? v / 12.92
      : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * linearize(c.r) +
      0.7152 * linearize(c.g) +
      0.0722 * linearize(c.b);
}

double _contrastRatio(Color fg, Color bg) {
  final l1 = _relativeLuminance(fg);
  final l2 = _relativeLuminance(bg);
  final lighter = math.max(l1, l2);
  final darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

class _DegradedFakeHub {
  _DegradedFakeHub({
    this.failReconnect = false,
    this.recoverOnReconnect = false,
    this.reconnectCompleter,
  });

  final List<StreamController<List<int>>> _sse = [];
  String? backendStatus = 'degraded';
  String? backendError =
      'OpenBot API unreachable: connection refused (127.0.0.1:18789)';
  bool failReconnect;
  bool recoverOnReconnect;
  Completer<void>? reconnectCompleter;
  int snapshotRequests = 0;

  final List<({String path, Map<String, dynamic> body, String? authHeader})>
  reconnectRequests = [];

  http.StreamedResponse _jsonResp(Object data, [int status = 200]) {
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(data))),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient.streaming((req, bodyStream) async {
      final rawBody = await bodyStream.bytesToString();
      final p = req.url.path;

      if (p.endsWith('/api/stream')) {
        final ctrl = StreamController<List<int>>();
        _sse.add(ctrl);
        return http.StreamedResponse(
          ctrl.stream,
          200,
          headers: const {'content-type': 'text/event-stream'},
        );
      }

      if (req.method == 'POST' &&
          (p.startsWith('/peers/') || p.startsWith('/api/peers/')) &&
          p.endsWith('/reconnect')) {
        final decoded = rawBody.trim().isEmpty
            ? <String, dynamic>{}
            : Map<String, dynamic>.from(jsonDecode(rawBody) as Map);
        reconnectRequests.add((
          path: p,
          body: decoded,
          authHeader: req.headers['Authorization'],
        ));

        if (reconnectCompleter != null && !reconnectCompleter!.isCompleted) {
          await reconnectCompleter!.future;
        }

        if (failReconnect) {
          return _jsonResp({'error': 'bridge_offline'}, 500);
        }
        if (recoverOnReconnect) {
          backendStatus = 'ok';
          backendError = null;
        }
        return _jsonResp({
          'ok': true,
          'target_id': 'b1',
          'mode': decoded['mode'] ?? 'probe',
          'delivered_via': 'sse',
        });
      }

      if (p.endsWith('/api/snapshot')) {
        snapshotRequests++;
        return _jsonResp({
          'peers': [
            {
              'id': 'me1',
              'alias': 'CEO',
              'role': 'human',
              'status': 'online',
            },
            {
              'id': 'b1',
              'alias': '오대표',
              'display_name': '오대표',
              'role': 'bot',
              'kind': 'openbot',
              'host_id': 'host-1',
              'status': 'online',
              'backend_status': backendStatus,
              'backend_error': backendError,
            },
            {
              'id': 'b2',
              'alias': '정상봇',
              'display_name': '정상봇',
              'role': 'bot',
              'kind': 'mcp',
              'status': 'online',
              'backend_status': 'ok',
            },
          ],
          'recent_messages': const [],
          'rooms': const [],
          'tasks': const [],
          'task_counts': const {},
        });
      }

      if (p.endsWith('/api/messages') && req.method == 'GET') {
        return _jsonResp({'messages': const [], 'has_more': false});
      }

      if (p.endsWith('/api/voice/config')) {
        return _jsonResp({'livekit_enabled': false});
      }

      if (p.endsWith('/api/version')) {
        return _jsonResp({
          'server_version': kAppVersion,
          'app_version': kAppVersion,
          'update_available': false,
        });
      }

      return _jsonResp({});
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

Future<HubController> _createController(
  _DegradedFakeHub fake, {
  AppLanguage language = AppLanguage.ko,
}) async {
  SharedPreferences.setMockInitialValues({
    'peers_bridge.language.v1': language == AppLanguage.en ? 'en' : 'ko',
  });
  final controller = HubController(
    enableNotifications: false,
    reconnectDelays: const [Duration(milliseconds: 20)],
    maxReconnectAttempts: 1,
    clientFactory: fake.buildClient,
  );
  await controller.init();
  await controller.addAndActivateHub(
    name: 'Test Hub',
    url: 'https://hub.example.test',
    token: 'tok-degraded',
  );
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PeerInfo degraded model & PeerReconnectResult', () {
    test('fromJson, copyWith, withResolvedHostAgent, and derived getters', () {
      final degraded = PeerInfo.fromJson({
        'id': 'b1',
        'alias': 'OpenBot A1',
        'kind': 'openbot',
        'host_id': 'h1',
        'status': 'online',
        'backend_status': 'degraded',
        'backend_error': 'API unreachable',
      });
      expect(degraded.backendStatus, 'degraded');
      expect(degraded.backendError, 'API unreachable');
      expect(degraded.isBackendDegraded, isTrue);
      expect(degraded.supportsReconnect, isTrue);

      // Offline peers are NOT considered degraded (offline takes precedence).
      final offlineDegraded = degraded.copyWith(status: 'offline');
      expect(offlineDegraded.isBackendDegraded, isFalse);
      expect(offlineDegraded.backendStatus, 'degraded');
      expect(offlineDegraded.backendError, 'API unreachable');

      // Healthy online peer is not degraded.
      final healthy = degraded.copyWith(
        backendStatus: 'ok',
        backendError: '',
      );
      expect(healthy.isBackendDegraded, isFalse);

      // withResolvedHostAgent preserves backendStatus & backendError.
      final resolved = degraded.withResolvedHostAgent(
        const HostAgentMeta(id: 'a1', name: 'Agent 1', activity: 'idle'),
      );
      expect(resolved.backendStatus, 'degraded');
      expect(resolved.backendError, 'API unreachable');
      expect(resolved.isBackendDegraded, isTrue);

      // supportsReconnect is false for plain non-degraded MCP peer.
      final plainMcp = PeerInfo.fromJson({
        'id': 'm1',
        'kind': 'mcp',
        'status': 'online',
      });
      expect(plainMcp.supportsReconnect, isFalse);

      // PeerReconnectResult parses all fields.
      final res = PeerReconnectResult.fromJson({
        'ok': true,
        'target_id': 'b1',
        'mode': 'restart',
        'delivered_via': 'sse',
      });
      expect(res.ok, isTrue);
      expect(res.targetId, 'b1');
      expect(res.mode, 'restart');
      expect(res.deliveredVia, 'sse');
      expect(res.error, isNull);
    });
  });

  group('HubApiClient.reconnectPeer', () {
    test('uses non-/api route first with bearer auth and mode payload', () async {
      final seen = <({String method, String path, String? auth, String body})>[];
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'secret-token',
        httpClient: MockClient((req) async {
          seen.add((
            method: req.method,
            path: req.url.path,
            auth: req.headers['Authorization'],
            body: req.body,
          ));
          return http.Response(
            jsonEncode({
              'ok': true,
              'target_id': 'peer/1',
              'mode': 'probe',
              'delivered_via': 'sse',
            }),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }),
      );

      final result = await client.reconnectPeer('peer/1');
      expect(result.ok, isTrue);
      expect(result.targetId, 'peer/1');
      expect(result.mode, 'probe');
      expect(result.deliveredVia, 'sse');
      expect(seen, hasLength(1));
      expect(seen.first.method, 'POST');
      expect(seen.first.path, '/peers/peer%2F1/reconnect');
      expect(seen.first.auth, 'Bearer secret-token');
      expect(jsonDecode(seen.first.body), {'mode': 'probe'});
    });

    test('falls back to /api/peers/<id>/reconnect on 404 and 405', () async {
      for (final statusCode in [404, 405]) {
        final paths = <String>[];
        final client = HubApiClient(
          baseUrl: 'https://hub.example.test',
          token: 'tok-fb',
          httpClient: MockClient((req) async {
            paths.add(req.url.path);
            if (req.url.path == '/peers/b1/reconnect') {
              return http.Response(
                jsonEncode({'error': 'not_found'}),
                statusCode,
                headers: const {'content-type': 'application/json'},
              );
            }
            return http.Response(
              jsonEncode({
                'ok': true,
                'target_id': 'b1',
                'mode': 'restart',
                'delivered_via': 'poll',
              }),
              200,
              headers: const {'content-type': 'application/json'},
            );
          }),
        );

        final res = await client.reconnectPeer('b1', mode: 'restart');
        expect(res.ok, isTrue);
        expect(res.mode, 'restart');
        expect(res.deliveredVia, 'poll');
        expect(paths, ['/peers/b1/reconnect', '/api/peers/b1/reconnect']);
      }
    });

    test('does NOT fallback on Cloudflare Access auth gate (HTML 403)', () async {
      final paths = <String>[];
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok-cf',
        httpClient: MockClient((req) async {
          paths.add(req.url.path);
          return http.Response(
            '<!DOCTYPE html><html>Cloudflare Access</html>',
            403,
            headers: const {'content-type': 'text/html'},
          );
        }),
      );

      await expectLater(
        () => client.reconnectPeer('b1'),
        throwsA(
          isA<HubApiException>().having((e) => e.isAuthGate, 'isAuthGate', true),
        ),
      );
      expect(paths, ['/peers/b1/reconnect']);
    });
  });

  group('HubController.reconnectPeer', () {
    test('guards concurrent requests, refreshes on success, and clears in finally', () async {
      final gate = Completer<void>();
      final fake = _DegradedFakeHub(
        recoverOnReconnect: true,
        reconnectCompleter: gate,
      );
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      expect(controller.peerById('b1')?.isBackendDegraded, isTrue);
      final beforeSnapshots = fake.snapshotRequests;

      final firstFuture = controller.reconnectPeer('b1', mode: 'probe');
      expect(controller.isReconnectingPeer('b1'), isTrue);

      // Second concurrent call is guarded.
      final dup = await controller.reconnectPeer('b1', mode: 'probe');
      expect(dup.ok, isFalse);

      gate.complete();
      final res = await firstFuture;
      expect(res.ok, isTrue);
      expect(controller.isReconnectingPeer('b1'), isFalse);
      expect(fake.snapshotRequests, greaterThan(beforeSnapshots));
      expect(controller.peerById('b1')?.isBackendDegraded, isFalse);
    });

    test('clears in-flight flag on failure and on hub switch', () async {
      final fake = _DegradedFakeHub(failReconnect: true);
      final controller = await _createController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      final errRes = await controller.reconnectPeer('b1', mode: 'probe');
      expect(errRes.ok, isFalse);
      expect(errRes.error, isNotEmpty);
      expect(controller.isReconnectingPeer('b1'), isFalse);

      // In-flight flag also clears immediately if hub switches mid-flight.
      final gate = Completer<void>();
      fake.failReconnect = false;
      fake.reconnectCompleter = gate;
      final pending = controller.reconnectPeer('b1', mode: 'restart');
      expect(controller.isReconnectingPeer('b1'), isTrue);

      await controller.addAndActivateHub(
        name: 'Hub Two',
        url: 'https://hub2.example.test',
        token: 'tok-2',
      );
      expect(controller.isReconnectingPeer('b1'), isFalse);
      gate.complete();
      await pending;
      expect(controller.isReconnectingPeer('b1'), isFalse);
    });
  });

  group('PeersTab degraded UI', () {
    testWidgets('shows degraded badge, error, >=48dp probe/restart buttons, confirmation, and snackbar', (tester) async {
      final fake = _DegradedFakeHub();
      final controller = await _createController(fake, language: AppLanguage.ko);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: Scaffold(body: PeersTab(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('peer-degraded-badge-b1')), findsOneWidget);
      expect(find.text('API 끊김'), findsOneWidget);
      expect(find.byKey(const ValueKey('peer-degraded-error-b1')), findsOneWidget);
      expect(find.byKey(const ValueKey('peer-degraded-badge-b2')), findsNothing);

      final probeFinder = find.byKey(const ValueKey('peer-probe-btn-b1'));
      final restartFinder = find.byKey(const ValueKey('peer-restart-btn-b1'));
      expect(probeFinder, findsOneWidget);
      expect(restartFinder, findsOneWidget);

      // Verify >= 48dp touch targets.
      expect(tester.getSize(probeFinder).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(probeFinder).width, greaterThanOrEqualTo(48));
      expect(tester.getSize(restartFinder).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(restartFinder).width, greaterThanOrEqualTo(48));

      // Uses KubaiDuoIcon (not raw emoji).
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('peer-degraded-badge-b1')),
          matching: find.byType(KubaiDuoIcon),
        ),
        findsOneWidget,
      );

      // Tap Probe -> sends mode='probe' directly without dialog + shows snackbar.
      await tester.ensureVisible(probeFinder);
      await tester.tap(probeFinder);
      await tester.pumpAndSettle();
      expect(fake.reconnectRequests, hasLength(1));
      expect(fake.reconnectRequests.first.path, '/peers/b1/reconnect');
      expect(fake.reconnectRequests.first.body, {'mode': 'probe'});
      expect(find.byType(SnackBar), findsOneWidget);

      // Tap Restart -> opens confirmation dialog first.
      await tester.ensureVisible(restartFinder);
      await tester.tap(restartFinder);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(fake.reconnectRequests, hasLength(1));

      // Cancel dialog -> no additional request.
      await tester.tap(find.text('취소'));
      await tester.pumpAndSettle();
      expect(fake.reconnectRequests, hasLength(1));

      // Re-open & confirm restart -> sends mode='restart'.
      await tester.tap(restartFinder);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('peer-restart-confirm-btn')));
      await tester.pumpAndSettle();
      expect(fake.reconnectRequests, hasLength(2));
      expect(fake.reconnectRequests.last.body, {'mode': 'restart'});
    });

    testWidgets('zero RenderFlex overflow at 360x640 @ 1.3x in light & dark themes', (tester) async {
      final fake = _DegradedFakeHub();
      final controller = await _createController(fake, language: AppLanguage.ko);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      for (final theme in [buildLightTheme(), buildDarkTheme()]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(360, 640),
                textScaler: TextScaler.linear(1.3),
              ),
              child: Scaffold(body: PeersTab(controller: controller)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    });
  });

  group('ChatRoomScreen degraded header & banner', () {
    testWidgets('shows degraded header subtitle, banner, restart confirm, and recovers on probe', (tester) async {
      final fake = _DegradedFakeHub(recoverOnReconnect: true);
      final controller = await _createController(fake, language: AppLanguage.ko);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
        ),
      );
      await tester.pumpAndSettle();

      // Header subtitle shows degraded status instead of Online.
      expect(
        find.byKey(const ValueKey('chat-header-degraded-subtitle')),
        findsOneWidget,
      );
      expect(find.text('API 끊김'), findsOneWidget);
      expect(find.text('● 온라인'), findsNothing);

      // Banner & action buttons present with >= 48dp touch targets.
      expect(find.byKey(const ValueKey('chat-degraded-banner')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('chat-degraded-error-text')),
        findsOneWidget,
      );
      final probeBtn = find.byKey(const ValueKey('chat-degraded-probe-btn'));
      final restartBtn = find.byKey(const ValueKey('chat-degraded-restart-btn'));
      expect(probeBtn, findsOneWidget);
      expect(restartBtn, findsOneWidget);
      expect(tester.getSize(probeBtn).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(restartBtn).height, greaterThanOrEqualTo(48));

      // Restart asks for confirmation first; cancel sends no request.
      await tester.tap(restartBtn);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('취소'));
      await tester.pumpAndSettle();
      expect(fake.reconnectRequests, isEmpty);

      // Tap Probe -> sends probe, fake recovers to 'ok', banner disappears + snackbar shows.
      await tester.tap(probeBtn);
      await tester.pumpAndSettle();
      expect(fake.reconnectRequests, hasLength(1));
      expect(fake.reconnectRequests.first.body, {'mode': 'probe'});
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-degraded-banner')), findsNothing);
      expect(find.text('● 온라인'), findsOneWidget);
    });

    testWidgets('zero RenderFlex overflow at 360x640 @ 1.3x in light & dark themes + WCAG AA contrast', (tester) async {
      // Verify WCAG AA >= 4.5:1 contrast for light & dark degraded surfaces.
      const lightAccent = Color(0xFF92400E);
      const lightDetail = Color(0xFF78350F);
      const lightBannerBg = Color(0xFFFFFBEB);
      const darkBannerBg = Color(0xFF2B2111);
      expect(_contrastRatio(lightAccent, AppColors.chatHeaderLight), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(lightAccent, lightBannerBg), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(lightDetail, lightBannerBg), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.amber, AppColors.chatHeaderDark), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.amber, darkBannerBg), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.darkText, darkBannerBg), greaterThanOrEqualTo(4.5));

      final fake = _DegradedFakeHub();
      final controller = await _createController(fake, language: AppLanguage.en);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      for (final theme in [buildLightTheme(), buildDarkTheme()]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(360, 640),
                textScaler: TextScaler.linear(1.3),
              ),
              child: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('API Degraded'), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-degraded-banner')), findsOneWidget);
      }
    });
  });
}
