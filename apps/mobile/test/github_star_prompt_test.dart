import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

class _LiveFakeHub {
  final List<StreamController<List<int>>> _sse = [];

  http.StreamedResponse _jsonResp(Object data) {
    final bytes = utf8.encode(jsonEncode(data));
    return http.StreamedResponse(
      Stream.value(bytes),
      200,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient.streaming((req, bodyStream) async {
      await bodyStream.drain<void>();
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
      if (p.endsWith('/api/state')) {
        return _jsonResp({
          'peers': [
            {
              'id': 'me1',
              'alias': 'CEO',
              'kind': 'human',
              'online': true,
              'last_seen': '2026-12-06T00:00:00Z',
            },
          ],
          'recent_messages': [],
          'rooms': [],
        });
      }
      if (p.endsWith('/api/rooms')) {
        return _jsonResp({'rooms': []});
      }
      if (p.endsWith('/api/tasks')) {
        return _jsonResp({
          'tasks': [],
          'counts': {},
          'auto_task_enabled': false,
        });
      }
      if (p.endsWith('/api/voice/config')) {
        return _jsonResp({'livekit_enabled': false});
      }
      if (p.endsWith('/api/version')) {
        return _jsonResp({
          'server_version': kAppVersion,
          'app_version': kAppVersion,
          'update_available': false,
          'app_update_available': false,
          'server_update_available': false,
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

  void dispose() {
    for (final s in _sse) {
      if (!s.isClosed) s.close();
    }
    _sse.clear();
  }
}

Future<HubController> _createLiveController(_LiveFakeHub fake) async {
  final c = HubController(
    clientFactory: fake.buildClient,
    enableNotifications: false,
    standaloneUpdateFetcher: (_) async => null,
  );
  await c.init();
  await c.addAndActivateHub(
    name: 'Test Hub',
    url: 'https://hub.example.test',
    token: '',
  );
  return c;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
      'HomeShell shows GitHub Star banner and hides permanently on Already Starred',
      (tester) async {
    final fake = _LiveFakeHub();
    addTearDown(fake.dispose);
    final launched = <Uri>[];
    final controller = await _createLiveController(fake);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: AnimatedBuilder(
          animation: controller,
          builder: (_, _) => HomeShell(
            controller: controller,
            launcher: (uri) async {
              launched.add(uri);
              return true;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('github-star-banner')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('github-star-already-btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('github-star-banner')), findsNothing);
    expect(controller.githubStarred, isTrue);
    expect(launched, isEmpty);

    // Persists across fresh controller restart
    final reloaded = HubController(
      clientFactory: fake.buildClient,
      enableNotifications: false,
      standaloneUpdateFetcher: (_) async => null,
    );
    addTearDown(reloaded.dispose);
    await reloaded.init();
    expect(reloaded.githubStarred, isTrue);
    expect(reloaded.shouldShowGithubStarPrompt, isFalse);
  });

  testWidgets(
      'Tapping Star opens GitHub repo and hides banner permanently',
      (tester) async {
    final fake = _LiveFakeHub();
    addTearDown(fake.dispose);
    final launched = <Uri>[];
    final controller = await _createLiveController(fake);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: AnimatedBuilder(
          animation: controller,
          builder: (_, _) => HomeShell(
            controller: controller,
            launcher: (uri) async {
              launched.add(uri);
              return true;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('github-star-go-btn')));
    await tester.pumpAndSettle();

    expect(launched, [Uri.parse(HubController.kGithubRepoUrl)]);
    expect(controller.githubStarred, isTrue);
    expect(find.byKey(const ValueKey('github-star-banner')), findsNothing);
  });

  testWidgets('Dismissing Star banner snoozes it without marking starred',
      (tester) async {
    final fake = _LiveFakeHub();
    addTearDown(fake.dispose);
    final controller = await _createLiveController(fake);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: AnimatedBuilder(
          animation: controller,
          builder: (_, _) => HomeShell(controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('github-star-dismiss-btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('github-star-banner')), findsNothing);
    expect(controller.githubStarred, isFalse);
    expect(controller.shouldShowGithubStarPrompt, isFalse);
  });

  testWidgets('HubsTab hides GitHub Star card once starred', (tester) async {
    final fake = _LiveFakeHub();
    addTearDown(fake.dispose);
    final controller = await _createLiveController(fake);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => HubsTab(
              controller: controller,
              launcher: (_) async => true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('hubs-github-star-already-btn')),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('hubs-github-star-card')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('hubs-github-star-already-btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('hubs-github-star-card')), findsNothing);
  });
}
