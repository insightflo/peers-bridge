import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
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
}
