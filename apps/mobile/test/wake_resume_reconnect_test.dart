import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _StreamingMockClient extends http.BaseClient {
  _StreamingMockClient(this.handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request)
      handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      handler(request);
}

http.StreamedResponse _jsonStreamResponse(
  Map<String, dynamic> body, {
  int statusCode = 200,
}) {
  final bytes = utf8.encode(jsonEncode(body));
  return http.StreamedResponse(
    Stream<List<int>>.value(bytes),
    statusCode,
    headers: {'content-type': 'application/json'},
  );
}

Map<String, dynamic> _minimalSnapshot() => {
  'peers': [
    {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
    {'id': 'bot1', 'alias': 'Helper', 'role': 'openbot', 'status': 'online'},
  ],
  'rooms': [],
  'recent_messages': [],
  'tasks': [],
  'task_counts': {'queued': 0, 'in_progress': 0, 'review': 0, 'done': 0},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Issue #11 — SSE idle watchdog (half-open TCP detection)', () {
    test(
      'silent half-open SSE stream throws TimeoutException and triggers controller reconnect',
      () async {
        SharedPreferences.setMockInitialValues({});
        final sseControllers = <StreamController<List<int>>>[];
        var sseCalls = 0;

        final client = _StreamingMockClient((req) async {
          if (req.url.path.endsWith('/api/snapshot')) {
            return _jsonStreamResponse(_minimalSnapshot());
          }
          if (req.url.path.endsWith('/api/stream')) {
            sseCalls++;
            final sc = StreamController<List<int>>();
            sseControllers.add(sc);
            // Stream opens with 200 OK text/event-stream, then goes completely silent.
            return http.StreamedResponse(
              sc.stream,
              200,
              headers: {'content-type': 'text/event-stream'},
            );
          }
          return _jsonStreamResponse({});
        });

        final states = <HubConnectionState>[];
        final controller = HubController(
          enableNotifications: false,
          reconnectDelays: const [Duration(milliseconds: 40)],
          maxReconnectAttempts: 2,
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: client,
            sseIdleTimeout: const Duration(milliseconds: 90),
          ),
        );
        controller.addListener(() => states.add(controller.connectionState));
        addTearDown(() async {
          controller.dispose();
          for (final sc in sseControllers) {
            if (!sc.isClosed) await sc.close();
          }
        });

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Idle Watchdog Hub',
        );

        expect(controller.connectionState, HubConnectionState.live);
        expect(sseCalls, 1);

        // Wait longer than the 90ms idle timeout so watchdog fires and enters reconnecting.
        await Future<void>.delayed(const Duration(milliseconds: 140));

        expect(states, contains(HubConnectionState.reconnecting));
      },
    );

    test(
      'keepalive comments reset SSE idle watchdog so quiet healthy hubs stay connected',
      () async {
        final sc = StreamController<List<int>>();
        final client = _StreamingMockClient((req) async {
          if (req.url.path.endsWith('/api/stream')) {
            return http.StreamedResponse(
              sc.stream,
              200,
              headers: {'content-type': 'text/event-stream'},
            );
          }
          return _jsonStreamResponse({});
        });

        final api = HubApiClient(
          baseUrl: 'https://hub.example.test',
          token: 'tok',
          httpClient: client,
        );

        Object? streamError;
        final received = <SseEvent>[];
        final sub = api
            .connectSse(idleTimeout: const Duration(milliseconds: 100))
            .listen(
              received.add,
              onError: (Object err) => streamError = err,
            );
        addTearDown(() async {
          await sub.cancel();
          if (!sc.isClosed) await sc.close();
        });

        // Emit `: keepalive\n\n` every 45ms for 225ms (> 2x the 100ms idleTimeout).
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 45));
          sc.add(utf8.encode(': keepalive\n\n'));
        }
        // Then emit a real event to confirm the stream is still alive & parsing.
        sc.add(utf8.encode('event: snapshot\ndata: {"peers":[]}\n\n'));
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(streamError, isNull);
        expect(received.length, 1);
        expect(received.first.event, 'snapshot');
      },
    );

    test(
      'HubApiClient.connectSse(idleTimeout: ...) directly times out silent stream',
      () async {
        final sc = StreamController<List<int>>();
        final client = _StreamingMockClient((req) async {
          if (req.url.path.endsWith('/api/stream')) {
            return http.StreamedResponse(
              sc.stream,
              200,
              headers: {'content-type': 'text/event-stream'},
            );
          }
          return _jsonStreamResponse({});
        });

        final api = HubApiClient(
          baseUrl: 'https://hub.example.test',
          token: 'tok',
          httpClient: client,
        );

        final errorCompleter = Completer<Object>();
        final sub = api
            .connectSse(idleTimeout: const Duration(milliseconds: 80))
            .listen(
              (_) {},
              onError: (Object err) {
                if (!errorCompleter.isCompleted) errorCompleter.complete(err);
              },
            );
        addTearDown(() async {
          await sub.cancel();
          if (!sc.isClosed) await sc.close();
        });

        final err = await errorCompleter.future.timeout(
          const Duration(milliseconds: 500),
        );
        expect(err, isA<TimeoutException>());
      },
    );
  });

  group('Issue #11 — Wake/Resume liveness probe & guards', () {
    test(
      'resumeForegroundStream(probeIfActive: true) transitions live -> reconnecting when /health fails and guards overlapping probes',
      () async {
        SharedPreferences.setMockInitialValues({});
        var failHealth = false;
        var healthCalls = 0;
        final healthGate = Completer<void>();

        final mock = MockClient((req) async {
          final path = req.url.path;
          if (path.endsWith('/api/snapshot')) {
            return http.Response(
              jsonEncode(_minimalSnapshot()),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (path.endsWith('/health')) {
            healthCalls++;
            if (!healthGate.isCompleted) {
              await healthGate.future;
            }
            if (failHealth) {
              return http.Response('Bad Gateway', 502);
            }
            return http.Response(
              jsonEncode({'status': 'ok'}),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response('{}', 200);
        });

        final controller = HubController(
          enableNotifications: false,
          reconnectDelays: const [Duration(seconds: 5)],
          maxReconnectAttempts: 3,
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: mock,
          ),
        );
        addTearDown(controller.dispose);

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Resume Probe Hub',
        );
        expect(controller.connectionState, HubConnectionState.live);
        expect(controller.isForegroundPaused, isFalse);

        // Trigger overlapping resumed probes while /health is in-flight.
        failHealth = true;
        controller.resumeForegroundStream(probeIfActive: true);
        controller.resumeForegroundStream(probeIfActive: true);
        controller.resumeForegroundStream(probeIfActive: true);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(healthCalls, 1);

        // Release the failed /health response -> must transition to reconnecting!
        healthGate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(controller.connectionState, HubConnectionState.reconnecting);
      },
    );

    test(
      'pauseForegroundStream() -> resumeForegroundStream() calls /health and transitions live -> reconnecting on failure',
      () async {
        SharedPreferences.setMockInitialValues({});
        var failHealth = false;
        var healthCalls = 0;

        final sseControllers = <StreamController<List<int>>>[];
        final client = _StreamingMockClient((req) async {
          final path = req.url.path;
          if (path.endsWith('/api/snapshot')) {
            return _jsonStreamResponse(_minimalSnapshot());
          }
          if (path.endsWith('/api/stream')) {
            final sc = StreamController<List<int>>();
            sseControllers.add(sc);
            return http.StreamedResponse(
              sc.stream,
              200,
              headers: {'content-type': 'text/event-stream'},
            );
          }
          if (path.endsWith('/health')) {
            healthCalls++;
            if (failHealth) {
              return http.StreamedResponse(
                Stream<List<int>>.value(utf8.encode('Bad Gateway')),
                502,
              );
            }
            return _jsonStreamResponse({'status': 'ok'});
          }
          return _jsonStreamResponse({});
        });

        final controller = HubController(
          enableNotifications: false,
          reconnectDelays: const [Duration(seconds: 5)],
          maxReconnectAttempts: 3,
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: client,
          ),
        );
        addTearDown(() async {
          controller.dispose();
          for (final sc in sseControllers) {
            if (!sc.isClosed) await sc.close();
          }
        });

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Paused Resume Hub',
        );
        expect(controller.connectionState, HubConnectionState.live);

        // Normal background -> foreground transition.
        controller.pauseForegroundStream();
        expect(controller.isForegroundPaused, isTrue);

        failHealth = true;
        controller.resumeForegroundStream();
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(controller.isForegroundPaused, isFalse);
        expect(healthCalls, 1);
        expect(controller.connectionState, HubConnectionState.reconnecting);
      },
    );

    test(
      'Demo Mode stays live on resumeForegroundStream(probeIfActive: true)',
      () async {
        SharedPreferences.setMockInitialValues({});
        final controller = HubController(enableNotifications: false);
        addTearDown(controller.dispose);

        await controller.init();
        await controller.enterDemoMode();
        expect(controller.isDemoMode, isTrue);
        expect(controller.connectionState, HubConnectionState.live);

        controller.resumeForegroundStream(probeIfActive: true);
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(controller.connectionState, HubConnectionState.live);
      },
    );
  });

  group('Issue #11 — HomeShell unified connection banner', () {
    testWidgets(
      'HomeShell displays unified connection banner for disconnected state with 1-tap Retry',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        var snapshotCalls = 0;
        final mock = MockClient((req) async {
          if (req.url.path.endsWith('/api/snapshot')) {
            snapshotCalls++;
            return http.Response(
              jsonEncode(_minimalSnapshot()),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response('{}', 200);
        });

        final controller = HubController(
          enableNotifications: false,
          defaultLanguage: AppLanguage.en,
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: mock,
          ),
        );
        addTearDown(controller.dispose);

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Banner Hub',
        );
        expect(snapshotCalls, 1);

        // Transition to disconnected explicitly.
        controller.disconnect();
        expect(controller.connectionState, HubConnectionState.disconnected);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => HomeShell(controller: controller),
            ),
          ),
        );
        await tester.pump();

        expect(find.byKey(const ValueKey('home-connection-banner')), findsOneWidget);
        expect(find.text('Disconnected from hub'), findsOneWidget);
        final retryBtn = find.byKey(const ValueKey('home-connection-retry-btn'));
        expect(retryBtn, findsOneWidget);

        // Tapping Retry calls controller.reconnect() and recovers to LIVE.
        await tester.tap(retryBtn);
        await tester.pumpAndSettle();

        expect(snapshotCalls, greaterThanOrEqualTo(2));
        expect(controller.connectionState, HubConnectionState.live);
        expect(find.byKey(const ValueKey('home-connection-banner')), findsNothing);
      },
    );

    testWidgets(
      'HomeShell connecting state renders 1-tap Retry button with >= 48x48 dp touch target',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final snapshotGate = Completer<void>();
        final sseControllers = <StreamController<List<int>>>[];
        var snapshotCalls = 0;

        final client = _StreamingMockClient((req) async {
          if (req.url.path.endsWith('/api/snapshot')) {
            snapshotCalls++;
            if (snapshotCalls == 2 && !snapshotGate.isCompleted) {
              await snapshotGate.future;
            }
            return _jsonStreamResponse(_minimalSnapshot());
          }
          if (req.url.path.endsWith('/api/stream')) {
            final sc = StreamController<List<int>>();
            sseControllers.add(sc);
            return http.StreamedResponse(
              sc.stream,
              200,
              headers: {'content-type': 'text/event-stream'},
            );
          }
          return _jsonStreamResponse({});
        });

        final controller = HubController(
          enableNotifications: false,
          defaultLanguage: AppLanguage.en,
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: client,
          ),
        );
        addTearDown(() async {
          if (!snapshotGate.isCompleted) snapshotGate.complete();
          controller.dispose();
          for (final sc in sseControllers) {
            if (!sc.isClosed) await sc.close();
          }
        });

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Connecting Banner Hub',
        );

        // Trigger reconnect so state stays in `connecting` while snapshot #2 is pending.
        final reconnectFuture = controller.reconnect();
        await tester.pump();
        expect(controller.connectionState, HubConnectionState.connecting);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => HomeShell(controller: controller),
            ),
          ),
        );
        await tester.pump();

        expect(find.byKey(const ValueKey('home-connection-banner')), findsOneWidget);
        expect(find.text('Connecting to hub…'), findsOneWidget);
        final retryBtn = find.byKey(const ValueKey('home-connection-retry-btn'));
        expect(retryBtn, findsOneWidget);
        final retrySize = tester.getSize(retryBtn);
        expect(retrySize.width, greaterThanOrEqualTo(48.0));
        expect(retrySize.height, greaterThanOrEqualTo(48.0));

        // Let the in-flight connect settle cleanly.
        snapshotGate.complete();
        await tester.runAsync(() => reconnectFuture);
        await tester.pumpAndSettle();
        expect(controller.connectionState, HubConnectionState.live);
      },
    );
  });
}
