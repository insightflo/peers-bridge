import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/main.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

class _TrackingHubApiClient extends HubApiClient {
  _TrackingHubApiClient({
    required super.baseUrl,
    required super.token,
  });

  int snapshotCalls = 0;
  int sseConnectCalls = 0;
  int sseCancelCalls = 0;
  int activeSseStreams = 0;
  bool failNextSnapshot = false;
  final List<ChatMessage> snapshotMessages = [];
  StreamController<SseEvent>? currentSseController;

  @override
  Future<HubSnapshot> fetchSnapshot() async {
    snapshotCalls++;
    if (failNextSnapshot) {
      throw HubApiException('Transient failure', statusCode: 503);
    }
    return HubSnapshot(
      peers: const [
        PeerInfo(
          id: 'op01',
          alias: 'Operator',
          role: 'human',
          status: 'online',
        ),
        PeerInfo(
          id: 'bot01',
          alias: 'Assistant',
          role: 'openbot',
          status: 'online',
        ),
      ],
      recentMessages: List<ChatMessage>.from(snapshotMessages),
      rooms: const [],
      tasks: const [],
      taskCounts: const {'queued': 0, 'in_progress': 0, 'review': 0, 'done': 0},
      autoTaskEnabled: false,
    );
  }

  @override
  Future<VersionInfo> fetchVersionInfo({
    String appVersion = kAppVersion,
    bool refresh = false,
  }) async {
    return VersionInfo(
      serverVersion: appVersion,
      appVersion: appVersion,
      repo: 'insightflo/peers-bridge',
      serverUpdateAvailable: false,
      appUpdateAvailable: false,
      versionMismatch: false,
      updateAvailable: false,
    );
  }

  @override
  Future<VoiceSttConfig> fetchVoiceConfig() async => const VoiceSttConfig();

  @override
  Future<Map<String, dynamic>> probeHealth({
    Duration timeout = const Duration(seconds: 6),
  }) async => const {'status': 'ok'};

  @override
  Stream<SseEvent> connectSse({
    Duration idleTimeout = const Duration(seconds: 45),
  }) {
    sseConnectCalls++;
    activeSseStreams++;
    late final StreamController<SseEvent> sc;
    sc = StreamController<SseEvent>(
      onCancel: () {
        activeSseStreams--;
        sseCancelCalls++;
        if (currentSseController == sc) {
          currentSseController = null;
        }
      },
    );
    currentSseController = sc;
    return sc.stream;
  }

  @override
  void close() {
    currentSseController?.close();
    super.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Battery lifecycle SSE pause/resume', () {
    test(
      'pauseForegroundStream cancels active SSE stream and blocks reconnect timers',
      () async {
        SharedPreferences.setMockInitialValues({});
        late _TrackingHubApiClient fakeClient;
        final controller = HubController(
          enableNotifications: false,
          reconnectDelays: const [
            Duration(milliseconds: 20),
            Duration(milliseconds: 20),
          ],
          maxReconnectAttempts: 3,
          clientFactory: (p) {
            fakeClient = _TrackingHubApiClient(baseUrl: p.url, token: p.token);
            return fakeClient;
          },
        );
        addTearDown(controller.dispose);

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Test Hub',
        );

        expect(controller.isForegroundPaused, isFalse);
        expect(fakeClient.snapshotCalls, 1);
        expect(fakeClient.sseConnectCalls, 1);
        expect(fakeClient.activeSseStreams, 1);

        // Backgrounding cancels the active SSE stream immediately.
        controller.pauseForegroundStream();
        await Future<void>.delayed(Duration.zero);

        expect(controller.isForegroundPaused, isTrue);
        expect(fakeClient.activeSseStreams, 0);
        expect(fakeClient.sseCancelCalls, 1);

        // Wait longer than reconnect delays to confirm no reconnect timer fires.
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(fakeClient.sseConnectCalls, 1);
        expect(fakeClient.snapshotCalls, 1);
        expect(fakeClient.activeSseStreams, 0);
      },
    );

    test(
      'pauseForegroundStream cancels an already scheduled reconnect timer',
      () async {
        SharedPreferences.setMockInitialValues({});
        late _TrackingHubApiClient fakeClient;
        final controller = HubController(
          enableNotifications: false,
          reconnectDelays: const [Duration(milliseconds: 40)],
          maxReconnectAttempts: 3,
          clientFactory: (p) {
            fakeClient = _TrackingHubApiClient(baseUrl: p.url, token: p.token);
            fakeClient.failNextSnapshot = true;
            return fakeClient;
          },
        );
        addTearDown(controller.dispose);

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Flaky Hub',
        );

        expect(controller.connectionState, HubConnectionState.reconnecting);
        expect(fakeClient.snapshotCalls, 1);

        // Pause before the 40ms reconnect timer fires.
        controller.pauseForegroundStream();
        await Future<void>.delayed(const Duration(milliseconds: 100));

        // Reconnect timer must not have fired while backgrounded.
        expect(fakeClient.snapshotCalls, 1);
        expect(fakeClient.sseConnectCalls, 0);

        // Resume restores connectivity and triggers catch-up refresh.
        fakeClient.failNextSnapshot = false;
        controller.resumeForegroundStream();
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(controller.isForegroundPaused, isFalse);
        expect(fakeClient.sseConnectCalls, 1);
        expect(fakeClient.activeSseStreams, 1);
        expect(fakeClient.snapshotCalls, 2);
      },
    );

    test(
      'resumeForegroundStream re-opens SSE and triggers catch-up refresh',
      () async {
        SharedPreferences.setMockInitialValues({});
        late _TrackingHubApiClient fakeClient;
        final controller = HubController(
          enableNotifications: false,
          clientFactory: (p) {
            fakeClient = _TrackingHubApiClient(baseUrl: p.url, token: p.token);
            return fakeClient;
          },
        );
        addTearDown(controller.dispose);

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Test Hub',
        );

        controller.pauseForegroundStream();
        await Future<void>.delayed(Duration.zero);
        expect(fakeClient.activeSseStreams, 0);

        // Simulate a message that arrived while the app was backgrounded.
        fakeClient.snapshotMessages.add(
          const ChatMessage(
            id: 42,
            fromId: 'bot01',
            toId: 'op01',
            text: 'Missed while backgrounded',
            sentAt: '2026-12-07T06:00:00Z',
            delivered: false,
          ),
        );

        controller.resumeForegroundStream();
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(controller.isForegroundPaused, isFalse);
        expect(fakeClient.sseConnectCalls, 2);
        expect(fakeClient.activeSseStreams, 1);
        expect(fakeClient.snapshotCalls, 2);
        expect(
          controller.messagesForRoom('direct:bot01').map((m) => m.id),
          contains(42),
        );
      },
    );

    test(
      'repeated pause/resume calls are idempotent and safe in Demo Mode',
      () async {
        SharedPreferences.setMockInitialValues({});
        late _TrackingHubApiClient fakeClient;
        final controller = HubController(
          enableNotifications: false,
          clientFactory: (p) {
            fakeClient = _TrackingHubApiClient(baseUrl: p.url, token: p.token);
            return fakeClient;
          },
        );
        addTearDown(controller.dispose);

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Test Hub',
        );

        // Resume before pause is a no-op.
        controller.resumeForegroundStream();
        await Future<void>.delayed(Duration.zero);
        expect(fakeClient.sseConnectCalls, 1);
        expect(fakeClient.snapshotCalls, 1);

        // Multiple pauses only cancel once.
        controller.pauseForegroundStream();
        controller.pauseForegroundStream();
        controller.pauseForegroundStream();
        await Future<void>.delayed(Duration.zero);
        expect(controller.isForegroundPaused, isTrue);
        expect(fakeClient.sseCancelCalls, 1);
        expect(fakeClient.activeSseStreams, 0);

        // Multiple resumes only re-open SSE and refresh once.
        controller.resumeForegroundStream();
        controller.resumeForegroundStream();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(controller.isForegroundPaused, isFalse);
        expect(fakeClient.sseConnectCalls, 2);
        expect(fakeClient.snapshotCalls, 2);
        expect(fakeClient.activeSseStreams, 1);

        // Demo Mode: repeated pause/resume cycles stay safe and idempotent.
        final demoController = HubController(enableNotifications: false);
        addTearDown(demoController.dispose);
        await demoController.init();
        await demoController.enterDemoMode();
        expect(demoController.isDemoMode, isTrue);
        expect(demoController.isForegroundPaused, isFalse);

        demoController.pauseForegroundStream();
        demoController.pauseForegroundStream();
        expect(demoController.isForegroundPaused, isTrue);

        demoController.resumeForegroundStream();
        demoController.resumeForegroundStream();
        expect(demoController.isForegroundPaused, isFalse);
        expect(demoController.peers, isNotEmpty);
      },
    );

    testWidgets(
      'PeersBridgeApp pauses and resumes foreground stream on AppLifecycleState changes',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late _TrackingHubApiClient fakeClient;
        final controller = HubController(
          enableNotifications: false,
          clientFactory: (p) {
            fakeClient = _TrackingHubApiClient(baseUrl: p.url, token: p.token);
            return fakeClient;
          },
        );
        addTearDown(controller.dispose);

        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'tok',
          name: 'Lifecycle Hub',
        );

        await tester.pumpWidget(PeersBridgeApp(controller: controller));
        await tester.pump();

        expect(controller.isForegroundPaused, isFalse);
        expect(fakeClient.activeSseStreams, 1);

        // Follow valid Flutter AppLifecycleState transitions:
        // resumed -> inactive -> hidden -> paused
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();
        expect(controller.isForegroundPaused, isFalse);
        expect(fakeClient.activeSseStreams, 1);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        await tester.pump();
        expect(controller.isForegroundPaused, isTrue);
        expect(fakeClient.activeSseStreams, 0);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(controller.isForegroundPaused, isTrue);
        expect(fakeClient.activeSseStreams, 0);

        // paused -> hidden -> inactive -> resumed
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(controller.isForegroundPaused, isFalse);
        expect(fakeClient.activeSseStreams, 1);
        expect(fakeClient.sseConnectCalls, 2);
        expect(fakeClient.snapshotCalls, 2);

        // resumed -> inactive -> hidden -> paused -> detached
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.detached,
        );
        await tester.pump();
        expect(controller.isForegroundPaused, isTrue);
        expect(fakeClient.activeSseStreams, 0);

        // Restore resumed state for binding cleanliness.
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(controller.isForegroundPaused, isFalse);
        expect(fakeClient.activeSseStreams, 1);
      },
    );
  });
}
