import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

const _hubId = 'hub-1';
const _hubUrl = 'https://hub.example.com';

/// Demo-backed client whose initial snapshot fetch stays pending until the
/// test explicitly releases it, simulating a slow WAN/TLS handshake.
class _PendingSnapshotDemoClient extends DemoHubApiClient {
  final Completer<HubSnapshot> _snapshot = Completer<HubSnapshot>();
  bool snapshotRequested = false;

  @override
  Future<HubSnapshot> fetchSnapshot() {
    snapshotRequested = true;
    return _snapshot.future;
  }

  void completeSnapshot() {
    _snapshot.complete(super.fetchSnapshot());
  }

  void failSnapshot([Object error = const FormatException('offline')]) {
    if (!_snapshot.isCompleted) {
      _snapshot.completeError(error);
    }
  }
}

void _seedHubPrefs() {
  SharedPreferences.setMockInitialValues({
    'peers_bridge.hubs.v1': jsonEncode([
      {
        'id': _hubId,
        'name': 'Test Hub',
        'url': _hubUrl,
        'token': 'tok',
      },
    ]),
    'peers_bridge.active_hub.v1': _hubId,
  });
}

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'init(waitForConnect: false) returns immediately and hydrates snapshot later',
    () async {
      _seedHubPrefs();
      _PendingSnapshotDemoClient? client;
      final controller = HubController(
        enableNotifications: false,
        clientFactory: (_) => client = _PendingSnapshotDemoClient(),
      );
      addTearDown(controller.dispose);

      var notifications = 0;
      controller.addListener(() => notifications++);

      final stopwatch = Stopwatch()..start();
      await controller.init(waitForConnect: false);
      stopwatch.stop();

      expect(
        stopwatch.elapsed,
        lessThan(const Duration(milliseconds: 200)),
        reason: 'init must not await the hub snapshot fetch',
      );
      expect(controller.initialized, isTrue);
      expect(controller.activeHub?.id, _hubId);

      // The background bootstrap kicks the snapshot fetch off on its own.
      await _waitUntil(() => client?.snapshotRequested == true);
      expect(
        controller.connectionState,
        isNot(HubConnectionState.live),
        reason: 'snapshot has not resolved yet',
      );

      final beforeRelease = notifications;
      client!.completeSnapshot();

      await _waitUntil(
        () => controller.connectionState == HubConnectionState.live,
      );
      expect(controller.peers, isNotEmpty);
      expect(
        notifications,
        greaterThan(beforeRelease),
        reason: 'listeners must be notified once the snapshot populates',
      );
    },
  );

  test(
    'disposing during a pending bootstrap never throws when the fetch settles',
    () async {
      _seedHubPrefs();
      _PendingSnapshotDemoClient? client;
      final controller = HubController(
        enableNotifications: false,
        clientFactory: (_) => client = _PendingSnapshotDemoClient(),
      );

      await controller.init(waitForConnect: false);
      await _waitUntil(() => client?.snapshotRequested == true);
      controller.dispose();

      client!.completeSnapshot();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Errors racing disposal are swallowed by the guarded bootstrap.
      _seedHubPrefs();
      _PendingSnapshotDemoClient? failing;
      final controller2 = HubController(
        enableNotifications: false,
        clientFactory: (_) => failing = _PendingSnapshotDemoClient(),
      );
      await controller2.init(waitForConnect: false);
      await _waitUntil(() => failing?.snapshotRequested == true);
      controller2.dispose();

      failing!.failSnapshot();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    },
  );

  test('default init() still awaits connectActiveHub before returning', () async {
    _seedHubPrefs();
    _PendingSnapshotDemoClient? client;
    final controller = HubController(
      enableNotifications: false,
      clientFactory: (_) => client = _PendingSnapshotDemoClient(),
    );
    addTearDown(controller.dispose);

    var initDone = false;
    final pending = controller.init().then((_) => initDone = true);

    await _waitUntil(() => client?.snapshotRequested == true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      initDone,
      isFalse,
      reason: 'default init must block on the hub snapshot fetch',
    );

    client!.completeSnapshot();
    await pending;

    expect(initDone, isTrue);
    expect(controller.connectionState, HubConnectionState.live);
    expect(controller.peers, isNotEmpty);
  });
}
