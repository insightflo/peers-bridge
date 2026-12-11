import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/hubbot_ops_sheet.dart';
import 'package:peers_bridge_mobile/screens/hubbot_settings_sheet.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

const _builtinSkillIds = ['pstack', 'neverstuck', 'mistology', 'dreaming', 'rrsi'];

Map<String, dynamic> _skillsPayload() => <String, dynamic>{
  'ok': true,
  'skills': [
    for (final id in _builtinSkillIds)
      {
        'id': id,
        'name': '$id skill',
        'category': 'execution',
        'license': 'MIT',
        'source_url': 'https://example.test/$id',
        'summary': '$id summary',
        'enabled': true,
      },
  ],
  'enabled_skills': _builtinSkillIds,
};

Map<String, dynamic> _dreamPayload({bool dryRun = false}) => <String, dynamic>{
  'ok': true,
  'dream': {
    'ok': true,
    'run_id': 7,
    'dry_run': dryRun,
    'scanned_messages': 11,
    'scanned_tasks': 3,
    'scanned_approvals': 2,
    'scanned_memories': 4,
    'duplicates_found': 2,
    'merged_count': dryRun ? 0 : 2,
    'contradictions_found': 1,
    'stale_rules': 1,
    'patterns_extracted': 3,
    'summary': '중복 2건 병합, 모순 1건 표시',
    'last_dream_at': 1765000000000,
  },
};

Map<String, dynamic> _evolutionPayload(int id, {String status = 'proposed'}) =>
    <String, dynamic>{
      'id': id,
      'component': 'memory',
      'hypothesis': '통합 가설 $id',
      'hypothesis_hash': 'hash-$id',
      'diff_summary': 'diff $id',
      'evidence': 'evidence $id',
      'score_before': 0.4,
      'score_after': 0.6,
      'status': status,
      'critic_note': '안전 심사 통과',
      'target_memory_id': 3,
      'created_at': '2026-12-08T00:00:00Z',
      'decided_at': null,
    };

Map<String, dynamic> _evolutionsPayload() => <String, dynamic>{
  'ok': true,
  'evolutions': [_evolutionPayload(1)],
};

Map<String, dynamic> _hubBotSnapshotPayload() => <String, dynamic>{
  'id': 'hubbot',
  'name': 'hubbot',
  'display_name': '허브봇',
  'kind': 'hubbot',
  'is_builtin': true,
  'status': 'online',
  'online': true,
  'room_id': 'direct:hubbot',
  'activity': 'idle',
  'mode': 'autonomous',
  'avatar_id': 'spark',
  'enabled_skills': ['pstack', 'rrsi'],
  'last_dream_at': 1765000000000,
  'pending_evolutions_count': 2,
};

// ---------------------------------------------------------------------------
// Test doubles
// ---------------------------------------------------------------------------

/// Older hub: advertises the HubBot itself but none of the optional skill pack
/// routes (404/405/501), exactly like a pre-skill-pack broker.
class _OldHubDemoClient extends DemoHubApiClient {
  _OldHubDemoClient() : super(replyDelay: const Duration(milliseconds: 20));

  @override
  Future<List<HubBotSkill>> fetchHubBotSkills() async =>
      const <HubBotSkill>[];

  @override
  Future<List<HubBotEvolution>> fetchHubBotEvolutions({
    int limit = 30,
  }) async => const <HubBotEvolution>[];

  @override
  Future<HubBotDreamResult?> runHubBotDream({bool dryRun = false}) async =>
      null;
}

/// Demo hub with three proposed evolutions so accept / reject / prune can all
/// be exercised in one sheet render.
class _EvolvingDemoClient extends DemoHubApiClient {
  _EvolvingDemoClient() : super(replyDelay: const Duration(milliseconds: 20)) {
    _evolutions = [
      for (var id = 1; id <= 3; id++)
        HubBotEvolution(
          id: id,
          component: 'memory',
          hypothesis: '통합 가설 $id',
          hypothesisHash: 'hash-$id',
          diffSummary: 'diff $id',
          evidence: 'evidence $id',
          scoreBefore: 0.4,
          scoreAfter: 0.6,
          status: 'proposed',
          criticNote: '안전 심사 통과',
          createdAt: '2026-12-08T00:00:00Z',
        ),
    ];
  }

  List<HubBotEvolution> _evolutions = const [];

  @override
  Future<List<HubBotEvolution>> fetchHubBotEvolutions({
    int limit = 30,
  }) async => List<HubBotEvolution>.unmodifiable(_evolutions.take(limit));

  @override
  Future<HubBotEvolution?> decideHubBotEvolution(
    int id,
    String decision, {
    String? note,
  }) async {
    final index = _evolutions.indexWhere((e) => e.id == id);
    if (index < 0) return null;
    final status = switch (decision.trim().toLowerCase()) {
      'accept' => 'accepted',
      'reject' => 'rejected',
      'prune' => 'pruned',
      final other => other,
    };
    final current = _evolutions[index];
    _evolutions = [
      for (final e in _evolutions)
        if (e.id == id)
          HubBotEvolution(
            id: current.id,
            component: current.component,
            hypothesis: current.hypothesis,
            hypothesisHash: current.hypothesisHash,
            diffSummary: current.diffSummary,
            evidence: current.evidence,
            scoreBefore: current.scoreBefore,
            scoreAfter: current.scoreAfter,
            status: status,
            criticNote: current.criticNote,
            createdAt: current.createdAt,
            decidedAt: '2026-12-08T01:00:00Z',
          )
        else
          e,
    ];
    return _evolutions.firstWhere((e) => e.id == id);
  }
}

Future<HubController> _createController({
  required HubApiClient Function(HubProfile profile) factory,
}) async {
  SharedPreferences.setMockInitialValues({});
  final controller = HubController(
    enableNotifications: false,
    reconnectDelays: const [Duration(milliseconds: 20)],
    maxReconnectAttempts: 1,
    clientFactory: factory,
  );
  await controller.init();
  await controller.addAndActivateHub(
    url: kDemoHubUrl,
    token: kDemoHubToken,
    name: 'HubBot Skills Demo',
  );
  return controller;
}

Widget _scaledApp(Widget child) => MaterialApp(
  theme: buildLightTheme(),
  home: MediaQuery(
    data: const MediaQueryData(
      size: Size(360, 640),
      textScaler: TextScaler.linear(1.3),
    ),
    child: Scaffold(body: child),
  ),
);

void _setPhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(360, 640);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 80));
  await tester.pump(const Duration(milliseconds: 80));
}

HubApiClient _statusClient(int status) => HubApiClient(
  baseUrl: 'https://hub.example.test',
  token: 'tok',
  httpClient: MockClient(
    (req) async => http.Response(
      jsonEncode({'error': 'unsupported route'}),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('HubBot skill pack models', () {
    test('HubBotInfo parses the additive skill fields', () {
      final info = HubBotInfo.fromJson(_hubBotSnapshotPayload());
      expect(info.enabledSkills, ['pstack', 'rrsi']);
      expect(info.lastDreamAt, 1765000000000);
      expect(info.pendingEvolutionsCount, 2);
    });

    test('HubBotInfo defaults the skill fields on an older hub', () {
      final info = HubBotInfo.fromJson(const {'id': 'hubbot'});
      expect(info.enabledSkills, isEmpty);
      expect(info.lastDreamAt, isNull);
      expect(info.pendingEvolutionsCount, 0);
    });

    test('HubBotSkill parses both list shapes and enabled_skills', () {
      final skills = HubBotSkill.parseAll(
        _skillsPayload()['skills'],
        enabledSkills: const ['pstack', 'rrsi'],
      );
      expect(skills, hasLength(5));
      expect(skills.first.id, 'pstack');
      expect(skills.first.license, 'MIT');
      expect(skills.first.sourceUrl, 'https://example.test/pstack');
      expect(skills.first.enabled, isTrue);
      expect(skills[1].enabled, isFalse);

      final plain = HubBotSkill.parseAll(_skillsPayload()['skills']);
      expect(plain.every((s) => s.enabled), isTrue);
      expect(HubBotSkill.parseAll('garbage'), isEmpty);
      expect(HubBotSkill.parseAll([{'no_id': 1}, 'x']), isEmpty);
    });

    test('HubBotDreamResult parses run_id and tolerates an empty payload', () {
      final dream = HubBotDreamResult.fromJson(
        _dreamPayload()['dream'] as Map<String, dynamic>,
      );
      expect(dream.runId, 7);
      expect(dream.dryRun, isFalse);
      expect(dream.mergedCount, 2);
      expect(dream.contradictionsFound, 1);
      expect(dream.lastDreamAt, 1765000000000);
      expect(dream.statsLabel, contains('중복 2'));

      final empty = HubBotDreamResult.fromJson(const {});
      expect(empty.runId, 0);
      expect(empty.isEmpty, isTrue);
    });

    test('HubBotEvolution parses canonical proposals and garbage', () {
      final evolutions = HubBotEvolution.parseAll(
        _evolutionsPayload()['evolutions'],
      );
      expect(evolutions, hasLength(1));
      final evolution = evolutions.single;
      expect(evolution.id, 1);
      expect(evolution.component, 'memory');
      expect(evolution.diffSummary, 'diff 1');
      expect(evolution.targetMemoryId, 3);
      expect(evolution.isProposed, isTrue);
      expect(evolution.criticNote, '안전 심사 통과');
      expect(HubBotEvolution.parseAll(null), isEmpty);
      expect(HubBotEvolution.parseAll(['nope']), isEmpty);
    });
  });

  group('HubApiClient skill pack fail-open', () {
    for (final status in [404, 405, 501]) {
      test('HTTP $status degrades reads to empty without throwing', () async {
        final client = _statusClient(status);
        addTearDown(client.close);
        expect(await client.fetchHubBotSkills(), isEmpty);
        expect(await client.fetchHubBotEvolutions(), isEmpty);
        expect(await client.runHubBotDream(), isNull);
        expect(await client.decideHubBotEvolution(1, 'accept'), isNull);
      });
    }

    test('runHubBotDream always sends dry_run explicitly', () async {
      final bodies = <Map<String, dynamic>>[];
      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok',
        httpClient: MockClient((req) async {
          if (req.url.path == '/hubbot/dream') {
            bodies.add(
              jsonDecode(req.body) as Map<String, dynamic>,
            );
            return http.Response(
              jsonEncode(_dreamPayload()),
              200,
              headers: const {
                'content-type': 'application/json; charset=utf-8',
              },
            );
          }
          return http.Response('{}', 404, headers: const {
            'content-type': 'application/json; charset=utf-8',
          });
        }),
      );
      addTearDown(client.close);

      final result = await client.runHubBotDream();
      expect(result, isNotNull);
      expect(result!.runId, 7);
      expect(bodies, hasLength(1));
      expect(bodies.single.containsKey('dry_run'), isTrue);
      expect(bodies.single['dry_run'], isFalse);
    });
  });

  group('DemoHubApiClient skill pack parity', () {
    test('seeds all five skills enabled plus a dream and a proposal', () async {
      final client = DemoHubApiClient(replyDelay: const Duration(milliseconds: 20));
      addTearDown(client.close);

      final skills = await client.fetchHubBotSkills();
      expect(skills, hasLength(5));
      expect(skills.map((s) => s.id), _builtinSkillIds);
      expect(skills.every((s) => s.enabled), isTrue);

      final enabledAfterUpdate = await client.updateHubBotSkills(['pstack']);
      expect(
        enabledAfterUpdate.where((s) => s.enabled).map((s) => s.id),
        ['pstack'],
      );

      final dream = await client.runHubBotDream();
      expect(dream, isNotNull);
      expect(dream!.dryRun, isFalse);
      expect(dream.runId, greaterThan(1));

      final evolutions = await client.fetchHubBotEvolutions();
      expect(evolutions, isNotEmpty);
      final decided = await client.decideHubBotEvolution(
        evolutions.first.id,
        'accept',
      );
      expect(decided?.status, 'accepted');
      final refreshed = await client.fetchHubBotEvolutions();
      expect(refreshed.first.status, 'accepted');
    });
  });

  group('HubBotSettingsSheet skill pack', () {
    testWidgets(
      'renders all five skill toggles and persists changes at 360x640 @ 1.3x',
      (tester) async {
        _setPhoneViewport(tester);
        late DemoHubApiClient demoClient;
        final controller = await _createController(
          factory: (_) {
            demoClient = DemoHubApiClient(
              replyDelay: const Duration(milliseconds: 20),
            );
            return demoClient;
          },
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          _scaledApp(HubBotSettingsSheet(controller: controller)),
        );
        await _settle(tester);

        expect(
          find.byKey(const ValueKey('hubbot-settings-sheet')),
          findsOneWidget,
        );

        await tester.tap(find.text('운영 옵션').first);
        await _settle(tester);

        expect(
          find.byKey(const ValueKey('hubbot-pane-options')),
          findsOneWidget,
        );
        for (final id in _builtinSkillIds) {
          expect(
            find.byKey(ValueKey('hubbot-skill-$id-switch')),
            findsOneWidget,
            reason: 'skill $id switch should render',
          );
        }
        // Existing options remain after the skill section.
        expect(
          find.byKey(const ValueKey('hubbot-confirm-before-action-switch')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        // Toggle the first skill off and verify it persists locally + on hub.
        await tester.tap(
          find.byKey(const ValueKey('hubbot-skill-pstack-switch')),
        );
        await _settle(tester);

        final local = controller.hubBotSkills;
        expect(local.firstWhere((s) => s.id == 'pstack').enabled, isFalse);
        final hubSkills = await demoClient.fetchHubBotSkills();
        expect(hubSkills.firstWhere((s) => s.id == 'pstack').enabled, isFalse);
        expect(tester.takeException(), isNull);

        // Scroll the whole options pane to the bottom: still zero overflow.
        await tester.drag(
          find.byKey(const ValueKey('hubbot-settings-scroll')),
          const Offset(0, -900),
        );
        await _settle(tester);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('older hub hides the skill section with zero errors', (
      tester,
    ) async {
      _setPhoneViewport(tester);
      final controller = await _createController(
        factory: (_) => _OldHubDemoClient(),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _scaledApp(HubBotSettingsSheet(controller: controller)),
      );
      await _settle(tester);

      await tester.tap(find.text('운영 옵션').first);
      await _settle(tester);

      expect(
        find.byKey(const ValueKey('hubbot-pane-options')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('hubbot-skill-pstack-switch')),
          findsNothing);
      expect(
        find.byKey(const ValueKey('hubbot-confirm-before-action-switch')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('hubbot-feedback')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('HubBotOpsSheet skill pack', () {
    testWidgets(
      'runs Dreaming and accepts/rejects/prunes RRSI proposals at 360x640 @ 1.3x',
      (tester) async {
        _setPhoneViewport(tester);
        final controller = await _createController(
          factory: (_) => _EvolvingDemoClient(),
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          _scaledApp(HubBotOpsSheet(controller: controller)),
        );
        await _settle(tester);

        await tester.tap(find.text('공유 규칙').first);
        await _settle(tester);

        expect(
          find.byKey(const ValueKey('hubbot-ops-pane-memories')),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('hubbot-dream-card')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('hubbot-dream-run-btn')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('hubbot-dream-run-btn')),
        );
        await _settle(tester);
        await tester.pump(const Duration(milliseconds: 80));

        expect(controller.lastHubBotDream, isNotNull);
        expect(controller.lastHubBotDream!.dryRun, isFalse);
        expect(
          find.byKey(const ValueKey('hubbot-dream-summary')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        // RRSI proposals: three cards, each with accept/reject/prune.
        expect(find.byKey(const ValueKey('hubbot-evolutions-section')),
            findsOneWidget);
        for (var id = 1; id <= 3; id++) {
          await tester.ensureVisible(
            find.byKey(ValueKey('hubbot-evo-accept-$id')),
          );
          await tester.pump();
          expect(find.byKey(ValueKey('hubbot-evo-accept-$id')),
              findsOneWidget);
          expect(find.byKey(ValueKey('hubbot-evo-reject-$id')),
              findsOneWidget);
          expect(find.byKey(ValueKey('hubbot-evo-prune-$id')),
              findsOneWidget);
        }
        expect(tester.takeException(), isNull);

        await tester.ensureVisible(
          find.byKey(const ValueKey('hubbot-evo-accept-1')),
        );
        await tester.tap(find.byKey(const ValueKey('hubbot-evo-accept-1')));
        await _settle(tester);
        expect(controller.hubBotEvolutions.first.status, 'accepted');
        expect(find.byKey(const ValueKey('hubbot-evo-accept-1')), findsNothing);
        expect(find.text('승인됨'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.ensureVisible(
          find.byKey(const ValueKey('hubbot-evo-reject-2')),
        );
        await tester.tap(find.byKey(const ValueKey('hubbot-evo-reject-2')));
        await _settle(tester);
        expect(
          controller.hubBotEvolutions.firstWhere((e) => e.id == 2).status,
          'rejected',
        );
        expect(find.text('거절됨'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.ensureVisible(
          find.byKey(const ValueKey('hubbot-evo-prune-3')),
        );
        await tester.tap(find.byKey(const ValueKey('hubbot-evo-prune-3')));
        await _settle(tester);
        expect(
          controller.hubBotEvolutions.firstWhere((e) => e.id == 3).status,
          'pruned',
        );
        expect(find.text('정리됨'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Scroll the pane to the bottom: still zero overflow.
        await tester.drag(
          find.byKey(const ValueKey('hubbot-ops-scroll')),
          const Offset(0, -600),
        );
        await _settle(tester);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('older hub hides Dream and RRSI sections with zero errors', (
      tester,
    ) async {
      _setPhoneViewport(tester);
      final controller = await _createController(
        factory: (_) => _OldHubDemoClient(),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _scaledApp(HubBotOpsSheet(controller: controller)),
      );
      await _settle(tester);

      await tester.tap(find.text('공유 규칙').first);
      await _settle(tester);

      expect(
        find.byKey(const ValueKey('hubbot-ops-pane-memories')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('hubbot-dream-card')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('hubbot-evolutions-section')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('hubbot-ops-feedback')), findsNothing);
      expect(tester.takeException(), isNull);

      // Dream is still tappable but degrades silently on an older hub.
      await tester.tap(find.byKey(const ValueKey('hubbot-dream-run-btn')));
      await _settle(tester);
      expect(controller.lastHubBotDream, isNull);
      expect(find.byKey(const ValueKey('hubbot-ops-feedback')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
