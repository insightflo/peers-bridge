import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

void main() {
  group('PeerInfo adapter update metadata', () {
    test(
      'fromJson parses client_version, client_adapter, update_available and defaults',
      () {
        final outdated = PeerInfo.fromJson({
          'id': 'p1',
          'alias': 'OldBridge',
          'kind': 'openbot-host',
          'status': 'online',
          'client_version': '0.3.30',
          'client_adapter': 'openbot_bridge.py',
          'update_available': true,
        });
        expect(outdated.clientVersion, '0.3.30');
        expect(outdated.clientAdapter, 'openbot_bridge.py');
        expect(outdated.updateAvailable, isTrue);
        expect(outdated.updateMode, 'remote_bridge');
        expect(outdated.remoteUpdateStatus, isNull);
        expect(outdated.remoteUpdateDetail, isNull);
        expect(
          outdated.adapterUpdateCommand,
          'python3 openbot_bridge.py --self-update',
        );

        final legacyHost = PeerInfo.fromJson({
          'id': 'p2',
          'alias': 'LegacyHost',
          'kind': 'openbot-host',
          'status': 'online',
          'client_version': null,
          'client_adapter': null,
          'update_available': 1,
        });
        expect(legacyHost.clientVersion, isNull);
        expect(legacyHost.clientAdapter, isNull);
        expect(legacyHost.updateAvailable, isTrue);
        expect(
          legacyHost.adapterUpdateCommand,
          'python3 openbot_bridge.py --self-update',
        );

        final upToDate = PeerInfo.fromJson({
          'id': 'p3',
          'alias': 'CurrentBot',
          'kind': 'mcp',
          'status': 'online',
        });
        expect(upToDate.clientVersion, isNull);
        expect(upToDate.clientAdapter, isNull);
        expect(upToDate.updateAvailable, isFalse);
        expect(upToDate.updateMode, 'bot_chat');
        expect(
          upToDate.adapterUpdateCommand,
          'python3 ~/.peers-bridge/peers_client.py update',
        );
      },
    );

    test('fromJson parses explicit update mode and remote update status', () {
      final peer = PeerInfo.fromJson({
        'id': 'p-remote',
        'alias': 'RemoteBot',
        'kind': 'mcp',
        'status': 'online',
        'update_mode': 'bot_chat',
        'remote_update_status': 'queued',
        'remote_update_detail': 'Waiting for the bot bridge',
      });
      expect(peer.updateMode, 'bot_chat');
      expect(peer.remoteUpdateStatus, 'queued');
      expect(peer.remoteUpdateDetail, 'Waiting for the bot bridge');

      final human = PeerInfo.fromJson({
        'id': 'me',
        'role': 'human',
        'status': 'online',
      });
      expect(human.updateMode, 'manual');
    });

    test(
      'adapterUpdateCommand maps explicit and fallback adapters accurately',
      () {
        expect(
          const PeerInfo(
            id: 'a',
            status: 'online',
            clientAdapter: 'herdr_bridge.py',
          ).adapterUpdateCommand,
          'python3 herdr_bridge.py --self-update',
        );
        expect(
          const PeerInfo(
            id: 'b',
            status: 'online',
            clientAdapter: 'service_bridge.py',
          ).adapterUpdateCommand,
          'python3 service_bridge.py --self-update',
        );
        expect(
          const PeerInfo(
            id: 'c',
            status: 'online',
            clientAdapter: 'peers_client.py',
          ).adapterUpdateCommand,
          'python3 ~/.peers-bridge/peers_client.py update',
        );
        expect(
          const PeerInfo(
            id: 'd',
            status: 'online',
            kind: 'openbot',
            clientAdapter: '   ',
          ).adapterUpdateCommand,
          'python3 openbot_bridge.py --self-update',
        );
        expect(
          const PeerInfo(
            id: 'e',
            status: 'online',
            kind: 'mcp',
          ).adapterUpdateCommand,
          'python3 ~/.peers-bridge/peers_client.py update',
        );
      },
    );

    test(
      'HubSnapshot preserves update fields when resolving host agent metadata',
      () {
        final snap = HubSnapshot.fromJson({
          'peers': [
            {
              'id': 'host-1',
              'alias': 'OpenBot-Mac',
              'kind': 'openbot-host',
              'status': 'online',
              'client_version': '0.3.30',
              'client_adapter': 'openbot_bridge.py',
              'update_available': true,
              'agents': [
                {'id': 'main', 'name': '운영봇'},
              ],
            },
            {
              'id': 'child-1',
              'alias': 'OpenBot-Mac-Rep',
              'kind': 'openbot',
              'status': 'online',
              'host_id': 'host-1',
              'agent_id': 'main',
              'client_version': '0.3.30',
              'client_adapter': 'openbot_bridge.py',
              'update_available': true,
              'update_mode': 'remote_bridge',
              'remote_update_status': 'queued',
              'remote_update_detail': 'Bridge update queued',
            },
          ],
          'recent_messages': [],
          'rooms': [],
          'tasks': [],
          'task_counts': {},
        });

        final child = snap.peers.firstWhere((p) => p.id == 'child-1');
        expect(child.label, '운영봇');
        expect(child.clientVersion, '0.3.30');
        expect(child.clientAdapter, 'openbot_bridge.py');
        expect(child.updateAvailable, isTrue);
        expect(child.updateMode, 'remote_bridge');
        expect(child.remoteUpdateStatus, 'queued');
        expect(child.remoteUpdateDetail, 'Bridge update queued');
      },
    );
  });

  group('PeersTab adapter update badge & bottom sheet', () {
    Future<HubController> buildController({
      AppLanguage language = AppLanguage.ko,
    }) async {
      SharedPreferences.setMockInitialValues({});
      final mockClient = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/api/version')) {
          return http.Response(
            jsonEncode({
              'server_version': '0.3.39',
              'app_version': '0.3.39',
              'update_available': false,
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/snapshot')) {
          return http.Response(
            jsonEncode({
              'peers': [
                {
                  'id': 'me1',
                  'alias': 'CEO',
                  'role': 'human',
                  'status': 'online',
                },
                {
                  'id': 'host-legacy',
                  'alias': 'OpenBot-Cloud',
                  'role': 'peer',
                  'kind': 'openbot-host',
                  'status': 'online',
                  'client_version': null,
                  'client_adapter': null,
                  'update_available': true,
                  'agents': [
                    {'id': 'main', 'name': '클라우드봇'},
                  ],
                },
                {
                  'id': 'bot-fresh',
                  'alias': 'OpenBot-Cloud-Rep',
                  'role': 'openbot',
                  'kind': 'openbot',
                  'status': 'online',
                  'host_id': 'host-legacy',
                  'agent_id': 'main',
                  'client_version': '0.3.39',
                  'client_adapter': 'openbot_bridge.py',
                  'update_available': false,
                },
                {
                  'id': 'bot-outdated',
                  'alias': 'Herdr-Worker',
                  'role': 'peer',
                  'kind': 'herdr',
                  'status': 'offline',
                  'client_version': '0.3.31',
                  'client_adapter': 'herdr_bridge.py',
                  'update_available': true,
                },
              ],
              'rooms': [],
              'recent_messages': [],
              'tasks': [],
              'task_counts': {},
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 200);
      });

      final controller = HubController(
        enableNotifications: false,
        defaultLanguage: language,
        clientFactory: (profile) => HubApiClient(
          baseUrl: profile.url,
          token: profile.token,
          httpClient: mockClient,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'https://hub.example.com',
        token: 'secret',
        name: 'Signal Hub',
      );
      await controller.checkForUpdates();
      return controller;
    }

    testWidgets(
      'renders outdated badge on host & offline peer card, opens update sheet, and copies command',
      (tester) async {
        String? copiedClipboardText;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>;
              copiedClipboardText = args['text']?.toString();
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });

        // Use a narrow 320px phone width to verify zero RenderFlex overflow.
        tester.view.physicalSize = const Size(320, 700);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final controller = await buildController(language: AppLanguage.ko);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => PeersTab(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Outdated host & outdated offline bot show the badge; up-to-date bot does not.
        expect(
          find.byKey(const ValueKey('peer-update-host-legacy')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('peer-update-bot-outdated')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('peer-update-bot-fresh')),
          findsNothing,
        );
        expect(find.text('⬆️ 업데이트'), findsNWidgets(2));

        // Scroll badge clear of the bottom-right FAB before tapping.
        await tester.drag(find.byType(ListView), const Offset(0, -120));
        await tester.pumpAndSettle();

        // Tap outdated bot badge -> primary sheet is 1-click friendly; manual CLI stays collapsed.
        await tester.tap(
          find.byKey(const ValueKey('peer-update-bot-outdated')),
        );
        await tester.pumpAndSettle();

        expect(find.text('⬆️ Herdr-Worker 업데이트'), findsOneWidget);
        expect(find.text('0.3.31 → 0.3.39'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('peer-update-run-btn')),
          findsOneWidget,
        );
        expect(find.text('⬆️ 지금 자동 업데이트'), findsOneWidget);
        expect(
          find.text('python3 herdr_bridge.py --self-update'),
          findsNothing,
        );
        expect(find.textContaining('PEERS_AUTO_UPDATE=1'), findsNothing);
        expect(
          find.byKey(const ValueKey('peer-update-advanced-toggle')),
          findsOneWidget,
        );

        // Expand Advanced -> manual command, copy button, and compatibility tip appear.
        await tester.tap(
          find.byKey(const ValueKey('peer-update-advanced-toggle')),
        );
        await tester.pumpAndSettle();
        expect(
          find.text('python3 herdr_bridge.py --self-update'),
          findsOneWidget,
        );
        expect(find.textContaining('PEERS_AUTO_UPDATE=1'), findsOneWidget);

        // Tap Copy Command -> writes to Clipboard and shows SnackBar.
        await tester.tap(find.byKey(const ValueKey('adapter-update-copy-btn')));
        await tester.pumpAndSettle();
        expect(copiedClipboardText, 'python3 herdr_bridge.py --self-update');
        expect(find.text('업데이트 명령 복사 완료'), findsOneWidget);

        // Dismiss sheet and tap legacy host badge -> shows legacy → 0.3.39 and openbot_bridge command.
        Navigator.of(tester.element(find.text('⬆️ Herdr-Worker 업데이트'))).pop();
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('peer-update-host-legacy')));
        await tester.pumpAndSettle();

        expect(find.text('⬆️ OpenBot-Cloud 업데이트'), findsOneWidget);
        expect(find.text('이전 버전 → 0.3.39'), findsOneWidget);
        expect(
          find.text('python3 openbot_bridge.py --self-update'),
          findsNothing,
        );
        await tester.tap(
          find.byKey(const ValueKey('peer-update-advanced-toggle')),
        );
        await tester.pumpAndSettle();
        expect(
          find.text('python3 openbot_bridge.py --self-update'),
          findsOneWidget,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
      },
    );

    testWidgets('renders English labels when AppLanguage.en is active', (
      tester,
    ) async {
      final controller = await buildController(language: AppLanguage.en);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => PeersTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('⬆️ Update'), findsNWidgets(2));

      await tester.tap(find.byKey(const ValueKey('peer-update-bot-outdated')));
      await tester.pumpAndSettle();

      expect(find.text('⬆️ Update Herdr-Worker'), findsOneWidget);
      expect(find.text('0.3.31 → 0.3.39'), findsOneWidget);
      expect(find.text('⬆️ Update Automatically'), findsOneWidget);
      expect(find.text('Copy Command'), findsNothing);
      expect(find.textContaining('PEERS_AUTO_UPDATE=1'), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey('peer-update-advanced-toggle')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Copy Command'), findsOneWidget);
      expect(find.textContaining('PEERS_AUTO_UPDATE=1'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    });
  });
}
