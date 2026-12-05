import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/main.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

class _FakeI18nHub {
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
      if (p.endsWith('/api/snapshot')) {
        return _jsonResp({
          'peers': [
            {
              'id': 'op01',
              'alias': 'Operator',
              'role': 'human',
              'status': 'online',
            },
            {
              'id': 'host-mac',
              'alias': 'OpenBot-Mac',
              'role': 'peer',
              'kind': 'openbot-host',
              'status': 'online',
              'agents': [
                {'id': 'main', 'name': '운영봇'},
                {'id': 'a2', 'name': '리서처'},
              ],
            },
            {
              'id': 'bot-default',
              'alias': 'OpenBot-Mac-Rep',
              'alias_custom': false,
              'role': 'openbot',
              'kind': 'openbot',
              'status': 'online',
              'host_id': 'host-mac',
              'agent_id': 'main',
            },
            {
              'id': 'bot-custom',
              'alias': 'My Custom Bot',
              'alias_custom': 1,
              'display_name': '리서처',
              'role': 'openbot',
              'kind': 'openbot',
              'status': 'online',
              'host_id': 'host-mac',
              'agent_id': 'a2',
            },
          ],
          'recent_messages': [],
          'rooms': [],
          'tasks': [],
          'task_counts': {},
          'auto_task_enabled': false,
        });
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
      if (p.endsWith('/api/voice/config')) {
        return _jsonResp({'livekit_enabled': false});
      }
      return _jsonResp({'ok': true});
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

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('AppStrings resolution', () {
    test('resolves explicit ko and en regardless of system locale', () {
      final ko = AppStrings.forLanguage(AppLanguage.ko, const Locale('en', 'US'));
      expect(ko.isKorean, isTrue);
      expect(ko.isEnglish, isFalse);
      expect(ko.t('허브', 'Hubs'), '허브');

      final en = AppStrings.forLanguage(AppLanguage.en, const Locale('ko', 'KR'));
      expect(en.isEnglish, isTrue);
      expect(en.isKorean, isFalse);
      expect(en.t('허브', 'Hubs'), 'Hubs');
    });

    test('resolves system locale to Korean for ko and English otherwise', () {
      final sysKo = AppStrings.forLanguage(
        AppLanguage.system,
        const Locale('ko', 'KR'),
      );
      expect(sysKo.isKorean, isTrue);
      expect(sysKo.t('대화방', 'Chats'), '대화방');

      final sysEn = AppStrings.forLanguage(
        AppLanguage.system,
        const Locale('en', 'US'),
      );
      expect(sysEn.isEnglish, isTrue);
      expect(sysEn.t('대화방', 'Chats'), 'Chats');

      final sysOther = AppStrings.forLanguage(
        AppLanguage.system,
        const Locale('ja', 'JP'),
      );
      expect(sysOther.isEnglish, isTrue);
      expect(sysOther.t('대화방', 'Chats'), 'Chats');
    });
  });

  group('HubController language preference & persistence', () {
    test('persists language choice under peers_bridge.language.v1', () async {
      final c1 = HubController(
        enableNotifications: false,
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(c1.dispose);
      await c1.init();

      expect(c1.appLanguage, AppLanguage.ko);
      expect(c1.effectiveLocale, const Locale('ko'));
      expect(c1.roomTitle('all'), '전체 대화방');

      await c1.setAppLanguage(AppLanguage.en);
      expect(c1.appLanguage, AppLanguage.en);
      expect(c1.effectiveLocale, const Locale('en'));
      expect(c1.roomTitle('all'), 'All Bots');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('peers_bridge.language.v1'), 'en');

      // Reload fresh controller — restored preference wins over defaultLanguage.
      final c2 = HubController(
        enableNotifications: false,
        defaultLanguage: AppLanguage.system,
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(c2.dispose);
      await c2.init();
      expect(c2.appLanguage, AppLanguage.en);
      expect(c2.effectiveLocale, const Locale('en'));
    });

    test('defaultLanguage=system detects device locale when unset', () async {
      final koCtrl = HubController(
        enableNotifications: false,
        defaultLanguage: AppLanguage.system,
        systemLocaleProvider: () => const Locale('ko', 'KR'),
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(koCtrl.dispose);
      await koCtrl.init();
      expect(koCtrl.appLanguage, AppLanguage.system);
      expect(koCtrl.effectiveLocale, isNull);
      expect(koCtrl.strings.isKorean, isTrue);

      final enCtrl = HubController(
        enableNotifications: false,
        defaultLanguage: AppLanguage.system,
        systemLocaleProvider: () => const Locale('en', 'US'),
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(enCtrl.dispose);
      await enCtrl.init();
      expect(enCtrl.appLanguage, AppLanguage.system);
      expect(enCtrl.effectiveLocale, isNull);
      expect(enCtrl.strings.isEnglish, isTrue);
      expect(enCtrl.roomTitle('all'), 'All Bots');
    });
  });

  group('PeerInfo.aliasCustom handling', () {
    test('parses alias_custom boolean and integer flags and prioritizes custom alias', () {
      final customTrue = PeerInfo.fromJson({
        'id': 'p1',
        'alias': 'Custom Name',
        'alias_custom': true,
        'display_name': 'Host Display',
        'agent_name': 'Agent Name',
        'status': 'online',
      });
      expect(customTrue.aliasCustom, isTrue);
      expect(customTrue.label, 'Custom Name');

      final customInt = PeerInfo.fromJson({
        'id': 'p2',
        'alias': 'Custom Int',
        'alias_custom': 1,
        'display_name': 'Host Display',
        'status': 'online',
      });
      expect(customInt.aliasCustom, isTrue);
      expect(customInt.label, 'Custom Int');

      final nonCustom = PeerInfo.fromJson({
        'id': 'p3',
        'alias': 'OpenBot-Mac-Rep',
        'alias_custom': false,
        'display_name': '운영봇',
        'status': 'online',
      });
      expect(nonCustom.aliasCustom, isFalse);
      expect(nonCustom.label, '운영봇');
    });

    test('withResolvedHostAgent preserves aliasCustom and avoids overwriting custom alias', () {
      final customPeer = PeerInfo.fromJson({
        'id': 'p1',
        'alias': 'My Custom Lead',
        'alias_custom': true,
        'host_id': 'h1',
        'agent_id': 'main',
        'status': 'online',
      });
      final resolvedCustom = customPeer.withResolvedHostAgent(
        const HostAgentMeta(id: 'main', name: '운영봇', activity: 'working'),
      );
      expect(resolvedCustom.aliasCustom, isTrue);
      expect(resolvedCustom.agentName, isNull);
      expect(resolvedCustom.label, 'My Custom Lead');
      expect(resolvedCustom.isWorking, isTrue);

      final defaultPeer = PeerInfo.fromJson({
        'id': 'p2',
        'alias': 'OpenBot-Mac-Rep',
        'host_id': 'h1',
        'agent_id': 'main',
        'status': 'online',
      });
      final resolvedDefault = defaultPeer.withResolvedHostAgent(
        const HostAgentMeta(id: 'main', name: '운영봇'),
      );
      expect(resolvedDefault.aliasCustom, isFalse);
      expect(resolvedDefault.agentName, '운영봇');
      expect(resolvedDefault.label, '운영봇');
    });
  });

  group('UI language switching & Edit Peer prefill', () {
    testWidgets('OnboardingScreen top-right toggle switches KO <-> EN', (tester) async {
      final controller = HubController(
        enableNotifications: false,
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(controller.dispose);
      await controller.init();

      await tester.pumpWidget(PeersBridgeApp(controller: controller));
      await tester.pumpAndSettle();

      expect(find.text('허브 연결'), findsOneWidget);
      expect(find.text('🌐 EN'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('onboarding-language-toggle')));
      await tester.pumpAndSettle();

      expect(controller.appLanguage, AppLanguage.en);
      expect(find.text('Connect'), findsOneWidget);
      expect(find.text('1-Click Deploy'), findsOneWidget);
      expect(find.text('Local Server'), findsOneWidget);
      expect(find.text('🌐 한국어'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('onboarding-language-toggle')));
      await tester.pumpAndSettle();

      expect(controller.appLanguage, AppLanguage.ko);
      expect(find.text('허브 연결'), findsOneWidget);
    });

    testWidgets('HubsTab switches language live and updates HomeShell tabs', (tester) async {
      final fake = _FakeI18nHub();
      addTearDown(fake.dispose);
      final controller = HubController(
        enableNotifications: false,
        clientFactory: fake.buildClient,
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(controller.dispose);
      await controller.init();
      await controller.addAndActivateHub(
        url: 'https://hub.example.test',
        token: '',
        name: 'Test Hub',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => HomeShell(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('대화방'), findsOneWidget);
      expect(find.text('허브'), findsOneWidget);

      // Navigate to Hubs tab
      await tester.tap(find.text('허브'));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('hubs-language-selector')),
        200,
        scrollable: find.descendant(
          of: find.byType(HubsTab),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('hubs-language-selector')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('hubs-language-selector')), findsOneWidget);

      // Switch to English
      await tester.tap(find.text('English'));
      await tester.pumpAndSettle();

      expect(controller.appLanguage, AppLanguage.en);
      expect(find.text('Chats'), findsOneWidget);
      expect(find.text('Board'), findsOneWidget);
      expect(find.text('Bots'), findsOneWidget);
      expect(find.text('Hubs'), findsOneWidget);
      expect(find.text('Language / 언어'), findsOneWidget);

      // Switch to System with en_US test dispatcher locale -> remains English
      tester.platformDispatcher.localeTestValue = const Locale('en', 'US');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);

      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('hubs-language-selector')),
          matching: find.text('System'),
        ),
      );
      await tester.pumpAndSettle();
      expect(controller.appLanguage, AppLanguage.system);
      expect(find.text('Chats'), findsOneWidget);

      // Switch back to Korean
      await tester.tap(find.text('한국어'));
      await tester.pumpAndSettle();
      expect(controller.appLanguage, AppLanguage.ko);
      expect(find.text('대화방'), findsOneWidget);
    });

    testWidgets('PeersTab edit sheet pre-fills displayed label for default peer and custom alias for custom peer', (tester) async {
      final fake = _FakeI18nHub();
      addTearDown(fake.dispose);
      final controller = HubController(
        enableNotifications: false,
        clientFactory: fake.buildClient,
        standaloneUpdateFetcher: (_) async => null,
      );
      addTearDown(controller.dispose);
      await controller.init();
      await controller.addAndActivateHub(
        url: 'https://hub.example.test',
        token: '',
        name: 'Test Hub',
      );
      await controller.setAppLanguage(AppLanguage.en);

      await tester.pumpWidget(
        MaterialApp(
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => PeersTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // English PeersTab header & resolved names
      expect(find.text('Registered Bots (2)'), findsOneWidget);
      expect(find.text('운영봇'), findsOneWidget);
      expect(find.text('My Custom Bot'), findsOneWidget);

      // Open Edit sheet for bot-default -> pre-filled with resolved displayed name '운영봇' (not 'OpenBot-Mac-Rep')
      await tester.tap(find.byKey(const ValueKey('peer-edit-bot-default')));
      await tester.pumpAndSettle();

      expect(find.text('Name (Alias)'), findsOneWidget);
      final defaultField = tester.widget<TextField>(
        find.byKey(const ValueKey('edit-peer-alias-field')),
      );
      expect(defaultField.controller?.text, '운영봇');

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      // Open Edit sheet for bot-custom -> pre-filled with custom alias 'My Custom Bot'
      await tester.tap(find.byKey(const ValueKey('peer-edit-bot-custom')));
      await tester.pumpAndSettle();

      final customField = tester.widget<TextField>(
        find.byKey(const ValueKey('edit-peer-alias-field')),
      );
      expect(customField.controller?.text, 'My Custom Bot');
    });
  });
}
