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
import 'package:peers_bridge_mobile/screens/onboarding_screen.dart';
import 'package:peers_bridge_mobile/services/app_update_service.dart';
import 'package:peers_bridge_mobile/services/background_alert_service.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/play_store_update_service.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

http.Response _json(Object data, [int status = 200]) => http.Response(
  jsonEncode(data),
  status,
  headers: const {'content-type': 'application/json; charset=utf-8'},
);

const _apkUrl =
    'https://github.com/insightflo/peers-bridge/releases/download/v0.9.0/peers-bridge-android.apk';

class _PlayFakeHub {
  final List<StreamController<List<int>>> _sseStreams = [];

  late final http.Client client = MockClient.streaming((
    request,
    bodyStream,
  ) async {
    await bodyStream.bytesToString();
    final path = request.url.path;
    if (path == '/api/stream') {
      final ctrl = StreamController<List<int>>();
      ctrl.add(utf8.encode(': connected\n\n'));
      _sseStreams.add(ctrl);
      return http.StreamedResponse(
        ctrl.stream,
        200,
        headers: const {'content-type': 'text/event-stream'},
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
        ],
        'recent_messages': [],
        'rooms': [],
        'tasks': [],
        'task_counts': {},
      });
    } else if (path == '/api/version') {
      resp = _json({
        'server_version': '0.4.0',
        'app_version': '0.9.0',
        'repo': 'insightflo/peers-bridge',
        'latest_release': {
          'version': '0.9.0',
          'tag': 'v0.9.0',
          'html_url':
              'https://github.com/insightflo/peers-bridge/releases/tag/v0.9.0',
          'apk_url': _apkUrl,
          'published_at': '2026-12-06T00:00:00Z',
        },
        'server_update_available': true,
        'app_update_available': true,
        'version_mismatch': true,
        'update_available': true,
        'self_update_enabled': true,
        'update_command': 'git pull',
      });
    } else {
      resp = _json({'ok': true});
    }
    return http.StreamedResponse(
      Stream.value(resp.bodyBytes),
      resp.statusCode,
      headers: resp.headers,
    );
  });

  void dispose() {
    for (final s in _sseStreams) {
      s.close();
    }
  }
}

Future<void> _connect(
  HubController controller,
  Future<void> Function() tick,
) async {
  await controller.addAndActivateHub(url: 'https://hub.test', token: 'secret');
  for (var i = 0; i < 5; i++) {
    await tick();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const bgChannel = MethodChannel(BackgroundAlertService.channelName);
  const playUpdateChannel = MethodChannel(PlayStoreUpdateService.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() => SharedPreferences.setMockInitialValues({}));

  tearDown(() {
    messenger.setMockMethodCallHandler(bgChannel, null);
    messenger.setMockMethodCallHandler(playUpdateChannel, null);
  });

  group('Play Store build constants', () {
    test('distribution constants and store/privacy URLs are well-formed', () {
      expect(kIsPlayStoreBuild, equals(kDistributionChannel == 'play'));
      expect(
        kPlayStoreUrl,
        'https://play.google.com/store/apps/details?id=si.insightflo.peers_bridge_mobile',
      );
      expect(
        kPrivacyPolicyUrl,
        'https://github.com/insightflo/peers-bridge/blob/main/docs/PRIVACY_POLICY.md',
      );
      expect(Uri.parse(kPlayStoreUrl).scheme, 'https');
      expect(Uri.parse(kPrivacyPolicyUrl).scheme, 'https');
    });
  });

  group('Play Store foreground service opt-in default', () {
    test(
      'Play build defaults backgroundAlertsEnabled to false even when enableNotifications is true',
      () async {
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(bgChannel, (call) async {
          calls.add(call);
          if (call.method == 'getPermissionStatus') {
            return {
              'notificationsGranted': true,
              'micGranted': true,
              'batteryOptimizationIgnored': true,
              'backgroundServiceRunning': false,
            };
          }
          return true;
        });
        final hub = _PlayFakeHub();
        addTearDown(hub.dispose);
        SharedPreferences.setMockInitialValues({
          'peers_bridge.hubs.v1': jsonEncode([
            {
              'id': 'hub1',
              'name': 'Test Hub',
              'url': 'https://hub.test',
              'token': 'secret',
            },
          ]),
          'peers_bridge.active_hub.v1': 'hub1',
        });

        final controller = HubController(
          enableNotifications: true,
          isPlayStoreBuild: true,
          appUpdateService: AppUpdateService(isAndroidOverride: true),
          backgroundAlertService: BackgroundAlertService(
            channel: bgChannel,
            isAndroidOverride: true,
          ),
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: hub.client,
          ),
        );
        addTearDown(() async {
          controller.disconnect();
          controller.dispose();
          await Future<void>.delayed(Duration.zero);
        });

        expect(controller.backgroundAlertsEnabled, isFalse);
        expect(controller.supportsInAppApkUpdate, isFalse);

        await controller.init();
        expect(controller.backgroundAlertsEnabled, isFalse);
        expect(calls.where((c) => c.method == 'start'), isEmpty);

        // User-initiated opt-in starts the foreground service.
        await controller.setBackgroundAlertsEnabled(true);
        expect(controller.backgroundAlertsEnabled, isTrue);
        expect(calls.where((c) => c.method == 'start'), hasLength(1));
      },
    );
  });

  group('Play Store UI compliance & official In-App Updates', () {
    testWidgets(
      'Play build ignores GitHub Releases for app updates (prevents premature Play Store prompts) while keeping server updates',
      (tester) async {
        messenger.setMockMethodCallHandler(playUpdateChannel, (call) async {
          if (call.method == 'checkUpdate') {
            return {
              'ok': true,
              'available': false,
              'downloaded': false,
            };
          }
          return null;
        });

        final hub = _PlayFakeHub();
        addTearDown(hub.dispose);
        var standaloneCalled = false;
        final controller = HubController(
          enableNotifications: false,
          isPlayStoreBuild: true,
          appVersion: '0.4.0',
          playStoreUpdateService: PlayStoreUpdateService(
            channel: playUpdateChannel,
            isAndroidOverride: true,
          ),
          standaloneUpdateFetcher: (_) async {
            standaloneCalled = true;
            return null;
          },
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: hub.client,
          ),
        );
        addTearDown(controller.dispose);
        await _connect(controller, tester.pump);

        // Even though /api/version reported GitHub v0.9.0 with app_update_available=true,
        // Play Store build MUST NOT mark an app update when Google Play has none.
        expect(standaloneCalled, isFalse);
        expect(controller.hasPlayStoreUpdate, isFalse);
        expect(controller.hasUpdateAlert, isFalse);
        expect(controller.versionInfo?.appUpdateAvailable, isFalse);
        expect(controller.versionInfo?.serverUpdateAvailable, isTrue);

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

        final scrollable = find
            .descendant(of: find.byType(HubsTab), matching: find.byType(Scrollable))
            .first;

        // Privacy Policy row exists and opens kPrivacyPolicyUrl.
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('hubs-privacy-policy-tile')),
          200,
          scrollable: scrollable,
        );
        await tester.pumpAndSettle();
        expect(find.text('개인정보처리방침'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('hubs-privacy-policy-tile')));
        await tester.pumpAndSettle();
        expect(opened, [Uri.parse(kPrivacyPolicyUrl)]);

        // Version card shows Up to date (Google Play) for app, hides both APK and premature Play button, keeps server update.
        await tester.scrollUntilVisible(
          find.text('버전 및 업데이트 동기화'),
          200,
          scrollable: scrollable,
        );
        await tester.scrollUntilVisible(
          find.text('서버 지금 업데이트'),
          200,
          scrollable: scrollable,
        );
        await tester.pumpAndSettle();

        expect(find.text('최신 상태 (Google Play)'), findsOneWidget);
        expect(find.text('최신 Android APK 다운로드 · 설치'), findsNothing);
        expect(find.byKey(const ValueKey('hubs-play-store-update-tile')), findsNothing);
        expect(find.text('서버 지금 업데이트'), findsOneWidget);
      },
    );

    testWidgets(
      'Play build uses Google Play In-App Updates when store update is live (and falls back to Play Store URL, never APK)',
      (tester) async {
        final playCalls = <String>[];
        var fallbackNext = false;
        messenger.setMockMethodCallHandler(playUpdateChannel, (call) async {
          playCalls.add(call.method);
          if (call.method == 'checkUpdate') {
            return {
              'ok': true,
              'available': true,
              'downloaded': false,
              'availableVersionCode': 99,
              'flexibleAllowed': true,
              'immediateAllowed': true,
            };
          }
          if (call.method == 'startUpdate') {
            return {
              'ok': !fallbackNext,
              'started': !fallbackNext,
              'completed': false,
              'fallbackToStore': fallbackNext,
              'mode': 'flexible',
            };
          }
          return null;
        });

        final hub = _PlayFakeHub();
        addTearDown(hub.dispose);
        final controller = HubController(
          enableNotifications: false,
          isPlayStoreBuild: true,
          appVersion: '0.4.0',
          playStoreUpdateService: PlayStoreUpdateService(
            channel: playUpdateChannel,
            isAndroidOverride: true,
          ),
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: hub.client,
          ),
        );
        addTearDown(controller.dispose);
        await _connect(controller, tester.pump);

        expect(controller.hasPlayStoreUpdate, isTrue);
        expect(controller.hasUpdateAlert, isTrue);

        final opened = <Uri>[];
        await tester.pumpWidget(
          MaterialApp(
            home: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => HomeShell(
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

        // Official Play update banner appears (never GitHub APK banner).
        expect(find.byKey(const ValueKey('home-play-update-banner')), findsOneWidget);
        expect(find.textContaining('새 업데이트 있음'), findsNothing);

        // Tapping triggers native Google Play In-App Update flow.
        await tester.tap(find.byKey(const ValueKey('home-play-update-action')));
        await tester.pumpAndSettle();
        expect(playCalls, contains('startUpdate'));
        expect(opened, isEmpty);

        // If Play In-App flow signals fallbackToStore, opens kPlayStoreUrl (never .apk).
        fallbackNext = true;
        await tester.tap(find.byKey(const ValueKey('home-play-update-action')));
        await tester.pumpAndSettle();
        expect(opened, [Uri.parse(kPlayStoreUrl)]);
        expect(opened.any((u) => u.toString().endsWith('.apk')), isFalse);
      },
    );

    testWidgets(
      'HomeShell hides update banner on Play Store builds when only GitHub has a newer tag',
      (tester) async {
        messenger.setMockMethodCallHandler(playUpdateChannel, (call) async {
          if (call.method == 'checkUpdate') {
            return {'ok': true, 'available': false, 'downloaded': false};
          }
          return null;
        });

        final hub = _PlayFakeHub();
        addTearDown(hub.dispose);
        final controller = HubController(
          enableNotifications: false,
          isPlayStoreBuild: true,
          appVersion: '0.4.0',
          playStoreUpdateService: PlayStoreUpdateService(
            channel: playUpdateChannel,
            isAndroidOverride: true,
          ),
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: hub.client,
          ),
        );
        addTearDown(controller.dispose);
        await _connect(controller, tester.pump);
        expect(controller.hasUpdateAlert, isFalse);

        await tester.pumpWidget(
          MaterialApp(
            home: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => HomeShell(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('home-play-update-banner')), findsNothing);
        expect(find.textContaining('새 업데이트 있음'), findsNothing);
        expect(find.text('지금 업데이트'), findsNothing);
      },
    );

    testWidgets(
      'OnboardingScreen hides GitHub APK update banner and never fetches GitHub on Play Store builds',
      (tester) async {
        messenger.setMockMethodCallHandler(playUpdateChannel, (call) async {
          if (call.method == 'checkUpdate') {
            return {'ok': true, 'available': false, 'downloaded': false};
          }
          return null;
        });

        var standaloneCalled = false;
        final controller = HubController(
          enableNotifications: false,
          isPlayStoreBuild: true,
          appVersion: '0.4.0',
          playStoreUpdateService: PlayStoreUpdateService(
            channel: playUpdateChannel,
            isAndroidOverride: true,
          ),
          standaloneUpdateFetcher: (_) async {
            standaloneCalled = true;
            return VersionInfo.fromJson({
              'server_version': '0.4.0',
              'app_version': '0.9.0',
              'latest_release': {
                'version': '0.9.0',
                'tag': 'v0.9.0',
                'apk_url': _apkUrl,
              },
              'app_update_available': true,
              'update_available': true,
            });
          },
        );
        addTearDown(controller.dispose);
        await controller.checkForUpdates();
        expect(standaloneCalled, isFalse);
        expect(controller.hasUpdateAlert, isFalse);

        await tester.pumpWidget(
          MaterialApp(home: OnboardingScreen(controller: controller)),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('새 앱 버전'), findsNothing);
        expect(find.text('지금 업데이트'), findsNothing);
      },
    );

    testWidgets(
      'OnboardingScreen 1-tap Demo Mode enters HomeShell with demo banner and exits cleanly',
      (tester) async {
        final controller = HubController(
          enableNotifications: false,
          isPlayStoreBuild: true,
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => controller.activeHub != null
                  ? HomeShell(controller: controller)
                  : OnboardingScreen(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final demoBtn = find.byKey(const Key('onboarding-demo-btn'));
        await tester.scrollUntilVisible(
          demoBtn,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(demoBtn, findsOneWidget);

        await tester.tap(demoBtn);
        await tester.pumpAndSettle();

        expect(controller.isDemoMode, isTrue);
        expect(controller.connectionState, HubConnectionState.live);
        expect(find.byKey(const Key('home-demo-banner')), findsOneWidget);

        await tester.tap(find.byKey(const Key('home-demo-exit-btn')));
        await tester.pumpAndSettle();

        expect(controller.isDemoMode, isFalse);
        expect(controller.activeHub, isNull);
        expect(find.byType(OnboardingScreen), findsOneWidget);
      },
    );
  });
}
