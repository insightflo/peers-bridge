import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/hubbot_ops_sheet.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

Map<String, dynamic> _routinePayload({
  int id = 1,
  String title = '해커톤 진행 점검',
  String scheduleKind = 'interval',
  int intervalMinutes = 120,
  String timeOfDay = '09:00',
  List<dynamic> daysOfWeek = const <dynamic>[],
  bool enabled = true,
  String lastStatus = 'idle',
  String lastSummary = '',
  int nextRunAt = 1765000000000,
  int runCount = 0,
  List<Map<String, dynamic>> recentRuns = const <Map<String, dynamic>>[],
}) => <String, dynamic>{
  'id': id,
  'title': title,
  'prompt': '진행 상황을 요약해서 알려줘.',
  'schedule_kind': scheduleKind,
  'interval_minutes': intervalMinutes,
  'time_of_day': timeOfDay,
  'days_of_week': daysOfWeek,
  'timezone': 'Asia/Seoul',
  'notify_policy': 'changes_only',
  'allow_bot_outreach': true,
  'quiet_hours_start': '',
  'quiet_hours_end': '',
  'enabled': enabled,
  'next_run_at': nextRunAt,
  'last_run_at': 0,
  'last_status': lastStatus,
  'last_summary': lastSummary,
  'run_count': runCount,
  'consecutive_failures': 0,
  'created_at': 1764000000000,
  'updated_at': 1764000000000,
  'recent_runs': recentRuns,
};

Map<String, dynamic> _runPayload({
  int id = 3,
  String trigger = 'schedule',
  String status = 'ok',
  bool notified = true,
}) => <String, dynamic>{
  'id': id,
  'routine_id': 1,
  'trigger': trigger,
  'status': status,
  'notified': notified,
  'actions': <String>['get_fleet_status'],
  'summary': '봇 3대 온라인',
  'started_at': 1765000000000,
  'finished_at': 1765000001200,
};

Map<String, dynamic> _listPayload() => <String, dynamic>{
  'ok': true,
  'routines': <Map<String, dynamic>>[_routinePayload()],
};

HubApiClient _mockClient(
  Future<http.Response> Function(http.Request request) handler,
) => HubApiClient(
  baseUrl: 'https://hub.example.test',
  token: 'tok',
  httpClient: MockClient(handler),
);

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: const {'content-type': 'application/json; charset=utf-8'},
);

Future<HubController> _createController({
  AppLanguage language = AppLanguage.ko,
  HubApiClient Function(HubProfile profile)? factory,
}) async {
  SharedPreferences.setMockInitialValues({});
  final controller = HubController(
    defaultLanguage: language,
    enableNotifications: false,
    reconnectDelays: const [Duration(milliseconds: 20)],
    maxReconnectAttempts: 1,
    clientFactory: factory,
  );
  await controller.init();
  await controller.addAndActivateHub(
    url: kDemoHubUrl,
    token: kDemoHubToken,
    name: 'HubBot Routines Demo',
  );
  return controller;
}

/// The smallest phone the brief wants verified (`360x640 @ 1.3x`).
const _phoneSize = Size(360, 640);

/// Roomier surface for *interaction* tests so every control is on screen and
/// taps never depend on scroll fling timing.
const _tallSize = Size(430, 1000);

Widget _sheetApp({
  required HubController controller,
  bool dark = false,
  Size size = _tallSize,
  TextScaler textScaler = const TextScaler.linear(1.3),
}) => MaterialApp(
  theme: dark ? buildDarkTheme() : buildLightTheme(),
  home: MediaQuery(
    data: MediaQueryData(size: size, textScaler: textScaler),
    child: Scaffold(body: HubBotOpsSheet(controller: controller)),
  ),
);

void _setViewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 80));
  await tester.pump(const Duration(milliseconds: 80));
}

Future<void> _openRoutinesTab(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('hubbot-ops-tab-routines')));
  await _settle(tester);
}

/// Scrolls [finder] into view (the sheet body scrolls at 360x640 @ 1.3x) and
/// taps it, so taps never silently miss an off-screen button.
Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await _settle(tester);
  await tester.tap(finder);
  await _settle(tester);
}

Future<void> _tapKey(WidgetTester tester, String key) =>
    _tapVisible(tester, find.byKey(ValueKey(key)));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('HubBotRoutine models', () {
    test('parses the shared routine contract and run history', () {
      final routine = HubBotRoutine.fromJson(
        _routinePayload(
          recentRuns: <Map<String, dynamic>>[_runPayload()],
          runCount: 2,
          lastStatus: 'ok',
          lastSummary: '봇 3대 온라인 · 대기 중인 승인 없음.',
        ),
      );
      expect(routine.id, 1);
      expect(routine.title, '해커톤 진행 점검');
      expect(routine.prompt, contains('진행 상황'));
      expect(routine.scheduleKind, 'interval');
      expect(routine.intervalMinutes, 120);
      expect(routine.timeOfDay, '09:00');
      expect(routine.timezone, 'Asia/Seoul');
      expect(routine.notifyPolicy, 'changes_only');
      expect(routine.allowBotOutreach, isTrue);
      expect(routine.enabled, isTrue);
      expect(routine.nextRunAt, 1765000000000);
      expect(routine.runCount, 2);
      expect(routine.lastSummary, contains('봇 3대 온라인'));
      expect(routine.recentRuns, hasLength(1));

      final run = routine.recentRuns.single;
      expect(run.routineId, 1);
      expect(run.trigger, 'schedule');
      expect(run.notified, isTrue);
      expect(run.actions, <String>['get_fleet_status']);
      expect(run.historyLabel(true), contains('성공'));
      expect(run.historyLabel(false), contains('OK'));
    });

    test('defaults every field on an empty / garbage payload', () {
      final empty = HubBotRoutine.fromJson(const <String, dynamic>{});
      expect(empty.id, 0);
      expect(empty.title, '');
      expect(empty.scheduleKind, 'interval');
      expect(empty.intervalMinutes, 120);
      expect(empty.enabled, isTrue);
      expect(empty.allowBotOutreach, isTrue);
      expect(empty.recentRuns, isEmpty);
      expect(HubBotRoutine.parseAll(null), isEmpty);
      expect(HubBotRoutine.parseAll('nope'), isEmpty);
      expect(HubBotRoutine.parseAll(<dynamic>['x', 3]), isEmpty);
      expect(HubBotRoutineRun.parseAll(<dynamic>['x']), isEmpty);
    });

    test('accepts named weekdays, numeric flags and JSON action strings', () {
      final routine = HubBotRoutine.fromJson(<String, dynamic>{
        'id': '7',
        'title': '주간 리뷰',
        'schedule_kind': 'weekly',
        'days_of_week': <dynamic>['mon', '월', 3, 'fri'],
        'enabled': 0,
        'allow_bot_outreach': 1,
        'last_status': 'error',
        'recent_runs': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 9,
            'trigger': 'manual',
            'status': 'silent',
            'notified': 0,
            'actions': '[{"action": "list_tasks"}, "get_fleet_status"]',
          },
        ],
      });
      expect(routine.id, 7);
      expect(routine.daysOfWeek, <int>[1, 3, 5]);
      expect(routine.enabled, isFalse);
      expect(routine.allowBotOutreach, isTrue);
      expect(routine.statusLabel(true), '일시정지');
      expect(routine.recentRuns.single.actions, <String>[
        'list_tasks',
        'get_fleet_status',
      ]);
      expect(routine.recentRuns.single.notified, isFalse);
    });

    test('statusLabel covers 활성 / 일시정지 / 실행 중 / 오류', () {
      expect(
        HubBotRoutine.fromJson(_routinePayload()).statusLabel(true),
        '활성',
      );
      expect(
        HubBotRoutine.fromJson(
          _routinePayload(enabled: false),
        ).statusLabel(true),
        '일시정지',
      );
      expect(
        HubBotRoutine.fromJson(
          _routinePayload(lastStatus: 'running'),
        ).statusLabel(true),
        '실행 중',
      );
      expect(
        HubBotRoutine.fromJson(
          _routinePayload(lastStatus: 'error'),
        ).statusLabel(true),
        '오류',
      );
      expect(
        HubBotRoutine.fromJson(
          _routinePayload(lastStatus: 'error'),
        ).statusLabel(false),
        'Error',
      );
    });

    test('scheduleLabel formats interval / daily / weekly in KO and EN', () {
      final interval = HubBotRoutine.fromJson(
        _routinePayload(intervalMinutes: 120),
      );
      expect(interval.scheduleLabel(true), '2시간마다');
      expect(interval.scheduleLabel(false), 'Every 2h');

      final minutes = HubBotRoutine.fromJson(
        _routinePayload(intervalMinutes: 45),
      );
      expect(minutes.scheduleLabel(true), '45분마다');
      expect(minutes.scheduleLabel(false), 'Every 45m');

      final daily = HubBotRoutine.fromJson(
        _routinePayload(scheduleKind: 'daily', timeOfDay: '09:00'),
      );
      expect(daily.scheduleLabel(true), '매일 09:00');
      expect(daily.scheduleLabel(false), 'Daily 09:00');

      final weekly = HubBotRoutine.fromJson(
        _routinePayload(
          scheduleKind: 'weekly',
          timeOfDay: '09:00',
          daysOfWeek: <dynamic>[1, 3, 5],
        ),
      );
      expect(weekly.scheduleLabel(true), '매주 월·수·금 09:00');
      expect(weekly.scheduleLabel(false), 'Weekly Mon·Wed·Fri 09:00');
    });

    test('notifyPolicyLabel maps the three broker policies', () {
      expect(
        HubBotRoutine.fromJson(
          _routinePayload(),
        ).notifyPolicyLabel(true),
        '변경 시만',
      );
      expect(
        HubBotRoutine.fromJson(
          <String, dynamic>{'notify_policy': 'always'},
        ).notifyPolicyLabel(false),
        'Always',
      );
      expect(
        HubBotRoutine.fromJson(
          <String, dynamic>{'notify_policy': 'on_blocker'},
        ).notifyPolicyLabel(true),
        '막힘 시만',
      );
    });
  });

  group('HubApiClient routines', () {
    test('fetchHubBotRoutines parses the routines list', () async {
      final client = _mockClient((req) async {
        expect(req.method, 'GET');
        expect(req.url.path, '/hubbot/routines');
        return _json(_listPayload());
      });
      addTearDown(client.close);

      final routines = await client.fetchHubBotRoutines();
      expect(routines, hasLength(1));
      expect(routines.single.id, 1);
      expect(routines.single.title, '해커톤 진행 점검');
    });

    test('fetchHubBotRoutines retries /api and fails open on legacy hubs',
        () async {
      final paths = <String>[];
      final client = _mockClient((req) async {
        paths.add(req.url.path);
        if (req.url.path == '/api/hubbot/routines') {
          return _json(_listPayload());
        }
        return _json(<String, dynamic>{'error': 'not found'}, 404);
      });
      addTearDown(client.close);
      final routines = await client.fetchHubBotRoutines();
      expect(paths, <String>['/hubbot/routines', '/api/hubbot/routines']);
      expect(routines, hasLength(1));

      final legacy = _mockClient(
        (req) async => _json(<String, dynamic>{'error': 'nope'}, 404),
      );
      addTearDown(legacy.close);
      expect(await legacy.fetchHubBotRoutines(), isEmpty);
    });

    test('createHubBotRoutine posts the schedule payload', () async {
      Map<String, dynamic>? body;
      String? method;
      final client = _mockClient((req) async {
        method = req.method;
        expect(req.url.path, '/hubbot/routines');
        body = jsonDecode(req.body) as Map<String, dynamic>;
        return _json(<String, dynamic>{
          'ok': true,
          'routine': _routinePayload(id: 5, scheduleKind: 'weekly'),
        });
      });
      addTearDown(client.close);

      final routine = await client.createHubBotRoutine(<String, dynamic>{
        'title': '주간 리뷰',
        'prompt': '요약해 줘',
        'schedule_kind': 'weekly',
        'time_of_day': '09:00',
        'days_of_week': <int>[1, 3, 5],
        'notify_policy': 'always',
        'allow_bot_outreach': false,
      });
      expect(method, 'POST');
      expect(body!['title'], '주간 리뷰');
      expect(body!['days_of_week'], <int>[1, 3, 5]);
      expect(routine.id, 5);
      expect(routine.scheduleKind, 'weekly');
    });

    test('updateHubBotRoutine PATCHes only the supplied fields', () async {
      Map<String, dynamic>? body;
      String? method;
      final client = _mockClient((req) async {
        method = req.method;
        expect(req.url.path, '/hubbot/routines/9');
        body = jsonDecode(req.body) as Map<String, dynamic>;
        return _json(<String, dynamic>{
          'ok': true,
          'routine': _routinePayload(id: 9, enabled: false),
        });
      });
      addTearDown(client.close);

      final routine = await client.updateHubBotRoutine(9, <String, dynamic>{
        'enabled': false,
      });
      expect(method, 'PATCH');
      expect(body, <String, dynamic>{'enabled': false});
      expect(routine.enabled, isFalse);
    });

    test('deleteHubBotRoutine DELETEs by id', () async {
      String? method;
      final client = _mockClient((req) async {
        method = req.method;
        expect(req.url.path, '/hubbot/routines/9');
        return _json(<String, dynamic>{'ok': true, 'deleted_id': 9});
      });
      addTearDown(client.close);

      await client.deleteHubBotRoutine(9);
      expect(method, 'DELETE');
    });

    test('runHubBotRoutineNow always sends a non-empty {} JSON body',
        () async {
      String? body;
      String? contentType;
      String? method;
      final client = _mockClient((req) async {
        method = req.method;
        expect(req.url.path, '/hubbot/routines/4/run');
        body = req.body;
        contentType = req.headers['Content-Type'];
        return _json(<String, dynamic>{
          'ok': true,
          'routine': _routinePayload(
            id: 4,
            lastStatus: 'ok',
            lastSummary: '봇 3대 온라인',
            runCount: 1,
          ),
          'run': _runPayload(trigger: 'manual'),
        });
      });
      addTearDown(client.close);

      final routine = await client.runHubBotRoutineNow(4);
      expect(method, 'POST');
      // Bodyless/chunked POSTs crash req.json() behind cloudflared.
      expect(body, isNotNull);
      expect(body, isNotEmpty);
      expect(jsonDecode(body!) as Map<String, dynamic>, isEmpty);
      expect(contentType, contains('application/json'));
      expect(routine.lastStatus, 'ok');
      expect(routine.runCount, 1);
    });
  });

  group('DemoHubApiClient routines parity', () {
    test('demo hub previews create / pause / run / delete in memory', () async {
      final demo = DemoHubApiClient(replyDelay: const Duration(milliseconds: 1));
      addTearDown(demo.close);

      expect(await demo.fetchHubBotRoutines(), isEmpty);

      final created = await demo.createHubBotRoutine(<String, dynamic>{
        'title': '주간 리뷰',
        'prompt': '지난주 업무를 요약해 줘.',
        'schedule_kind': 'daily',
        'time_of_day': '18:30',
        'notify_policy': 'always',
        'allow_bot_outreach': false,
      });
      expect(created.id, greaterThan(0));
      expect(created.title, '주간 리뷰');
      expect(created.scheduleKind, 'daily');
      expect(created.timeOfDay, '18:30');
      expect(created.notifyPolicy, 'always');
      expect(created.allowBotOutreach, isFalse);
      expect(created.nextRunAt, greaterThan(0));

      final paused = await demo.updateHubBotRoutine(created.id, <String, dynamic>{
        'enabled': false,
      });
      expect(paused.enabled, isFalse);
      expect(paused.nextRunAt, 0);
      final resumed = await demo.updateHubBotRoutine(created.id, <String, dynamic>{
        'enabled': true,
      });
      expect(resumed.enabled, isTrue);
      expect(resumed.nextRunAt, greaterThan(0));

      final ran = await demo.runHubBotRoutineNow(created.id);
      expect(ran.lastStatus, 'ok');
      expect(ran.runCount, 1);
      expect(ran.lastRunAt, greaterThan(0));
      expect(ran.recentRuns, hasLength(1));
      expect(ran.recentRuns.single.trigger, 'manual');

      expect(await demo.fetchHubBotRoutines(), hasLength(1));
      await demo.deleteHubBotRoutine(created.id);
      expect(await demo.fetchHubBotRoutines(), isEmpty);
      await expectLater(
        demo.deleteHubBotRoutine(created.id),
        throwsA(isA<HubApiException>()),
      );
    });
  });

  group('HubController routines', () {
    test('controller stores routines and survives a missing route', () async {
      final controller = await _createController(
        factory: (profile) => DemoHubApiClient(
          replyDelay: const Duration(milliseconds: 1),
        ),
      );
      addTearDown(controller.dispose);

      expect(controller.hubBotRoutines, isEmpty);
      await controller.createHubBotRoutine(<String, dynamic>{
        'title': '점검',
        'prompt': '상태를 알려 줘',
      });
      expect(controller.hubBotRoutines, hasLength(1));
      final id = controller.hubBotRoutines.single.id;

      await controller.updateHubBotRoutine(id, <String, dynamic>{
        'enabled': false,
      });
      expect(controller.hubBotRoutines.single.enabled, isFalse);

      await controller.runHubBotRoutineNow(id);
      expect(controller.hubBotRoutines.single.runCount, 1);

      await controller.deleteHubBotRoutine(id);
      expect(controller.hubBotRoutines, isEmpty);
    });

    test('legacy hub 404 keeps the list empty without throwing', () async {
      final controller = await _createController(
        factory: (profile) => _mockClient(
          (req) async => _json(<String, dynamic>{'error': 'nope'}, 404),
        ),
      );
      addTearDown(controller.dispose);
      expect(await controller.fetchHubBotRoutines(), isEmpty);
      expect(controller.hubBotRoutines, isEmpty);
    });
  });

  group('HubBotOpsSheet routines tab', () {
    testWidgets('creates, toggles, runs and confirm-deletes a routine', (
      tester,
    ) async {
      _setViewport(tester, _tallSize);
      final controller = await _createController(
        factory: (profile) => DemoHubApiClient(
          replyDelay: const Duration(milliseconds: 1),
        ),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(_sheetApp(controller: controller));
      await _settle(tester);

      // The new 4th tab keeps the existing labels intact.
      expect(find.text('확인 필요'), findsOneWidget);
      expect(find.text('공유 규칙'), findsOneWidget);
      expect(find.text('루틴'), findsOneWidget);
      expect(find.text('미션'), findsOneWidget);

      await _openRoutinesTab(tester);
      expect(
        find.byKey(const ValueKey('hubbot-ops-pane-routines')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hubbot-routine-create-card')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('hubbot-routine-empty')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Empty validation is inline next to the action.
      await _tapKey(tester, 'hubbot-routine-create-btn');
      expect(
        find.text('루틴 이름과 지시 내용을 모두 입력해 주세요.'),
        findsOneWidget,
      );
      expect(controller.hubBotRoutines, isEmpty);

      await tester.enterText(
        find.byKey(const ValueKey('hubbot-routine-title-field')),
        '해커톤 점검',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hubbot-routine-prompt-field')),
        '진행 상황을 요약해 줘.',
      );
      await tester.pump();
      await _tapKey(tester, 'hubbot-routine-interval-plus');
      expect(
        find.byKey(const ValueKey('hubbot-routine-interval-label')),
        findsOneWidget,
      );
      await _tapKey(tester, 'hubbot-routine-create-btn');

      expect(controller.hubBotRoutines, hasLength(1));
      final routine = controller.hubBotRoutines.single;
      expect(routine.title, '해커톤 점검');
      expect(routine.intervalMinutes, 180);
      expect(routine.scheduleLabel(true), '3시간마다');

      expect(
        find.byKey(ValueKey('hubbot-routine-card-${routine.id}')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('hubbot-routine-empty')), findsNothing);
      expect(tester.takeException(), isNull);

      // Run now: summary lands on the card.
      await _tapKey(tester, 'hubbot-routine-run-${routine.id}');
      expect(controller.hubBotRoutines.single.runCount, 1);
      expect(
        find.byKey(ValueKey('hubbot-routine-summary-${routine.id}')),
        findsOneWidget,
      );

      // Toggle OFF -> paused badge, then back ON.
      await _tapKey(tester, 'hubbot-routine-toggle-${routine.id}');
      expect(controller.hubBotRoutines.single.enabled, isFalse);
      expect(find.text('일시정지'), findsWidgets);
      await _tapKey(tester, 'hubbot-routine-toggle-${routine.id}');
      expect(controller.hubBotRoutines.single.enabled, isTrue);

      // Destructive delete is gated by an AlertDialog; cancel keeps the row.
      await _tapKey(tester, 'hubbot-routine-delete-${routine.id}');
      expect(
        find.byKey(ValueKey('hubbot-routine-delete-dialog-${routine.id}')),
        findsOneWidget,
      );
      await _tapKey(tester, 'hubbot-routine-delete-cancel');
      expect(controller.hubBotRoutines, hasLength(1));

      await _tapKey(tester, 'hubbot-routine-delete-${routine.id}');
      await _tapKey(tester, 'hubbot-routine-delete-confirm');
      expect(controller.hubBotRoutines, isEmpty);
      expect(
        find.byKey(ValueKey('hubbot-routine-card-${routine.id}')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('daily and weekly schedules build the right labels', (
      tester,
    ) async {
      _setViewport(tester, _tallSize);
      final controller = await _createController(
        factory: (profile) => DemoHubApiClient(
          replyDelay: const Duration(milliseconds: 1),
        ),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(_sheetApp(controller: controller));
      await _settle(tester);
      await _openRoutinesTab(tester);

      await tester.enterText(
        find.byKey(const ValueKey('hubbot-routine-title-field')),
        '아침 브리핑',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hubbot-routine-prompt-field')),
        '오늘 할 일을 알려 줘.',
      );
      await _tapKey(tester, 'hubbot-routine-kind-daily');
      await _tapKey(tester, 'hubbot-routine-create-btn');

      expect(controller.hubBotRoutines.single.scheduleLabel(true), '매일 09:00');

      await _tapKey(tester, 'hubbot-routine-kind-weekly');
      // Weekday chips are all reachable at 360x640 @ 1.3x.
      await _tapKey(tester, 'hubbot-routine-day-0');
      await tester.enterText(
        find.byKey(const ValueKey('hubbot-routine-title-field')),
        '주간 리뷰',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hubbot-routine-prompt-field')),
        '주간 요약.',
      );
      await _tapKey(tester, 'hubbot-routine-create-btn');

      final weekly = controller.hubBotRoutines.first;
      expect(weekly.scheduleKind, 'weekly');
      expect(weekly.daysOfWeek, <int>[0, 1, 2, 3, 4, 5]);
      expect(weekly.scheduleLabel(true), '매주 일·월·화·수·목·금 09:00');
      expect(tester.takeException(), isNull);
    });

    for (final dark in <bool>[false, true]) {
      for (final language in <AppLanguage>[AppLanguage.ko, AppLanguage.en]) {
        testWidgets(
          '0 RenderFlex overflow at 360x640 @ 1.3x '
          '(${dark ? 'dark' : 'light'} / ${language.name})',
          (tester) async {
            _setViewport(tester, _phoneSize);
            final controller = await _createController(
              language: language,
              factory: (profile) => DemoHubApiClient(
                korean: language != AppLanguage.en,
                replyDelay: const Duration(milliseconds: 1),
              ),
            );
            addTearDown(controller.dispose);
            await controller.createHubBotRoutine(<String, dynamic>{
              'title': language == AppLanguage.en
                  ? 'Hackathon progress check'
                  : '해커톤 진행 상황 점검',
              'prompt': 'Report progress and line up the next targets.',
              'schedule_kind': 'weekly',
              'time_of_day': '09:00',
              'days_of_week': <int>[1, 3, 5],
              'notify_policy': 'on_blocker',
              'allow_bot_outreach': true,
            });

            await tester.pumpWidget(
              _sheetApp(
                controller: controller,
                dark: dark,
                size: _phoneSize,
              ),
            );
            await _settle(tester);
            await _openRoutinesTab(tester);

            expect(
              find.byKey(const ValueKey('hubbot-ops-pane-routines')),
              findsOneWidget,
            );
            expect(
              find.byKey(const ValueKey('hubbot-routine-create-card')),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);

            // Scroll the whole sheet to prove nothing overflows below the fold.
            await tester.drag(
              find.byKey(const ValueKey('hubbot-ops-scroll')),
              const Offset(0, -600),
            );
            await _settle(tester);
            expect(tester.takeException(), isNull);

            // And every other tab still renders at this scale.
            for (final tabKey in <String>[
              'hubbot-ops-tab-needs-you',
              'hubbot-ops-tab-memories',
              'hubbot-ops-tab-missions',
            ]) {
              await tester.ensureVisible(find.byKey(ValueKey(tabKey)));
              await tester.tap(find.byKey(ValueKey(tabKey)));
              await _settle(tester);
              expect(tester.takeException(), isNull);
            }
          },
        );
      }
    }

    testWidgets('EN locale keeps the tab strip labels in English', (
      tester,
    ) async {
      _setViewport(tester, _tallSize);
      final controller = await _createController(
        language: AppLanguage.en,
        factory: (profile) => DemoHubApiClient(
          korean: false,
          replyDelay: const Duration(milliseconds: 1),
        ),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(_sheetApp(controller: controller));
      await _settle(tester);

      expect(find.text('Needs You'), findsOneWidget);
      expect(find.text('Shared Rules'), findsOneWidget);
      expect(find.text('Routines'), findsOneWidget);
      expect(find.text('Missions'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
