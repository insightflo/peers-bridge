import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/hubbot_report_card.dart';

/// EXACT screenshot text the CEO compared against (`1797061582413.png`):
/// a 🐝 HubBot status report with a task list, a warning block and 2 choices.
const String kScreenshotReportText = '📊 업무 배분 점검 결과\n'
    '현재 업무\n'
    '- #6 해커톤 진행 — 헌터 (in_progress)\n'
    '- #31 결제 API 리팩터링 — 스카우트 (review)\n'
    '- #33 랜딩 페이지 QA — 세이지 (queued)\n'
    '⚠️ 배분 문제점 발견\n'
    '헌터에게 3건이 몰려 있어 조정이 필요해.\n'
    '[선택지]\n'
    '- 재배분 제안 보기\n'
    '- 지금 그대로 유지\n';

/// Backend schema payload (`title`, `subtitle?`, `items[]`, `callout?`,
/// `actions[]`) wrapped in an explicit `hubbot-card` fence.
Map<String, dynamic> buildExplicitPayload() => <String, dynamic>{
  'title': '📊 업무 배분 점검 결과',
  'subtitle': '현재 업무 3건 · 자동 점검',
  'items': <Map<String, dynamic>>[
    <String, dynamic>{
      'id': '6',
      'title': '해커톤 진행',
      'meta': '헌터',
      'badge': '진행 중',
      'tone': 'info',
    },
    <String, dynamic>{
      'id': '31',
      'title': '결제 API 리팩터링',
      'meta': '스카우트',
      'badge': '리뷰 중',
      'tone': 'review',
    },
    <String, dynamic>{
      'id': '33',
      'title': '랜딩 페이지 QA',
      'meta': '세이지',
      'badge': '대기 중',
      'tone': 'neutral',
    },
  ],
  'callout': <String, dynamic>{
    'tone': 'warning',
    'title': '⚠️ 배분 문제점 발견',
    'body': '헌터에게 3건이 몰려 있어 조정이 필요해.',
  },
  'actions': <Map<String, dynamic>>[
    <String, dynamic>{
      'label': '재배분 제안 보기',
      'prompt': '재배분 제안 보기',
      'primary': true,
    },
    <String, dynamic>{
      'label': '전체 보기',
      'action': 'expand',
      'primary': false,
    },
  ],
};

String buildExplicitFence({String suffix = ''}) =>
    '점검을 마쳤습니다.\n'
    '```hubbot-card\n'
    '${jsonEncode(buildExplicitPayload())}\n'
    '```'
    '${suffix.isEmpty ? '' : '\n$suffix'}';

/// Fixed-size light/dark harness that mirrors the real chat gutter (16dp).
Widget _harness({
  required Widget child,
  required ThemeData theme,
  double textScale = 1.0,
}) {
  return MaterialApp(
    theme: theme,
    builder: (ctx, inner) => MediaQuery(
      data: MediaQuery.of(
        ctx,
      ).copyWith(textScaler: TextScaler.linear(textScale)),
      child: inner!,
    ),
    home: Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: child,
      ),
    ),
  );
}

/// Physical 360x640 phone surface (1.0 DPR) with automatic reset.
void _usePhoneSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(360, 640);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// Collects every `RenderFlex overflowed` / clipped-text report raised while
/// pumping a widget tree, so a single expectation can prove zero overflow.
List<String> captureOverflow(WidgetTester tester) {
  final errors = <String>[];
  final previous = FlutterError.onError;
  FlutterError.onError = (details) {
    final message = details.exceptionAsString();
    if (message.contains('overflowed') ||
        message.contains('A RenderFlex overflowed')) {
      errors.add(message);
      return;
    }
    previous?.call(details);
  };
  addTearDown(() => FlutterError.onError = previous);
  return errors;
}

// ---------------------------------------------------------------------------
// Minimal fake hub so the real `ChatRoomScreen` (`direct:hubbot`) can run.
// ---------------------------------------------------------------------------

class _FakeHub {
  final List<StreamController<List<int>>> _sse = [];
  int _nextMessageId = 100;

  http.StreamedResponse _json(Object data, [int status = 200]) {
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(data))),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient.streaming((req, bodyStream) async {
      await bodyStream.bytesToString();
      final p = req.url.path;
      if (p == '/api/stream') {
        final ctrl = StreamController<List<int>>();
        _sse.add(ctrl);
        return http.StreamedResponse(
          ctrl.stream,
          200,
          headers: const {'content-type': 'text/event-stream'},
        );
      }
      if (p == '/api/snapshot') {
        return _json({
          'peers': [
            {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
          ],
          'recent_messages': const [],
          'rooms': const [],
          'tasks': const [],
          'task_counts': const {},
          'hubbot': {
            'id': 'hubbot',
            'name': 'hubbot',
            'display_name': '허브봇',
            'kind': 'hubbot',
            'is_builtin': true,
            'status': 'online',
            'online': true,
            'room_id': 'direct:hubbot',
            'activity': 'idle',
            'activity_detail': '',
            'summary': '내 봇·업무·설정을 안내하는 기본 내장 AI',
            'mode': 'autonomous',
            'provider': 'chatgpt-sub',
            'auth_type': 'subscription',
            'model': 'gpt-5.2',
            'configured': true,
            'confirm_before_action': true,
            'auto_welcome': true,
            'avatar_id': 'spark',
            'avatar_color': 'teal',
            'proactive_watchdog': true,
            'stall_threshold_minutes': 25,
            'needs_you_count': 3,
            'active_memories_count': 2,
            'running_missions_count': 1,
            'last_message': {
              'id': 7,
              'from_id': 'hubbot',
              'text': '안녕하세요! 허브봇입니다.',
              'created_at': '2026-12-08T01:00:00Z',
            },
          },
        });
      }
      if (p == '/api/messages' && req.method == 'GET') {
        return _json({'messages': const [], 'has_more': false});
      }
      if (p == '/api/messages' && req.method == 'POST') {
        return _json({'ok': true, 'id': _nextMessageId++});
      }
      if (p == '/hubbot/config') {
        return _json({
          'configured': true,
          'mode': 'autonomous',
          'provider': 'chatgpt-sub',
          'auth_type': 'subscription',
          'model': 'gpt-5.2',
          'base_url': '',
          'api_key_set': false,
          'api_key_hint': '',
          'confirm_before_action': true,
          'auto_welcome': true,
          'proactive_watchdog': true,
          'stall_threshold_minutes': 25,
          'system_prompt': '',
          'providers': const [
            {
              'id': 'chatgpt-sub',
              'label': 'ChatGPT 구독',
              'auth_type': 'subscription',
            },
          ],
          'cli_status': const [],
        });
      }
      if (p == '/hubbot/briefing') {
        return _json({
          'summary': '확인이 필요한 작업이 3건 있습니다.',
          'needs_you_count': 3,
          'pending_approvals': const ['결제 승인: 호스팅 비용'],
          'stalled_tasks': const ['알림 정리 작업이 25분째 멈춤'],
          'degraded_bots': const [],
          'idle_bots': const [],
          'proactive_watchdog': true,
          'stall_threshold_minutes': 25,
        });
      }
      if (p == '/api/version') {
        return _json({
          'server_version': kAppVersion,
          'app_version': kAppVersion,
          'update_available': false,
        });
      }
      if (p == '/api/voice/config') return _json({'livekit_enabled': false});
      if (p == '/api/telephony/config') return _json({'enabled': false});
      if (p == '/api/peers') return _json({'peers': const []});
      if (p == '/health') return _json({'status': 'ok'});
      return _json(const {});
    });

    return HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: mock,
    );
  }

  Future<void> dispose() async {
    for (final c in _sse) {
      if (!c.isClosed) await c.close();
    }
  }
}

Future<HubController> _createController(_FakeHub fake) async {
  SharedPreferences.setMockInitialValues({});
  final controller = HubController(
    enableNotifications: false,
    reconnectDelays: const [Duration(milliseconds: 20)],
    maxReconnectAttempts: 1,
    clientFactory: fake.buildClient,
  );
  await controller.init();
  await controller.addAndActivateHub(
    name: 'Report card hub',
    url: 'https://hub.example.test',
    token: 'tok',
  );
  return controller;
}

/// Real `ChatRoomScreen` for `direct:hubbot` on a 360x640 phone surface.
Future<HubController> _pumpHubBotRoom(
  WidgetTester tester, {
  required ThemeData theme,
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = const Size(360, 640);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final fake = _FakeHub();
  final controller = await _createController(fake);
  addTearDown(() async {
    controller.dispose();
    await fake.dispose();
  });

  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (ctx, inner) => MediaQuery(
        data: MediaQuery.of(
          ctx,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: inner!,
      ),
      home: ChatRoomScreen(controller: controller, roomId: 'direct:hubbot'),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 80));
  return controller;
}

const List<String> _kQuickToolLabels = <String>[
  '앱·모듈',
  '설정·제어',
  '검색',
  '담당자',
  '음성 통화',
  '소리·스피커',
  '새로고침',
  '더보기',
];

Map<String, dynamic> buildMetricsPayload() => <String, dynamic>{
  ...buildExplicitPayload(),
  'metrics': <String>['업무 3', '확인 필요 1'],
};

/// EXACT `#3386` live payload (`zai/glm-5.3`): a `hubbot-card` fence wrapped in
/// an extra ```` ``` ```` fence, plain-string `items[]`, plain-string `callout`
/// and chat prose before/after. This used to leak raw JSON into the chat room.
Map<String, dynamic> buildNestedStringPayload() => <String, dynamic>{
  'title': '해커톤 진행 여부 — 현재 상태',
  'subtitle': '업무 #6 · 담당: 헌터 (OpenBot-Mac) · 상태: in_progress',
  'items': <String>[
    '✅ 헌터가 온라인 상태이고 작업중(working)으로 표시됨',
    '⏳ 그런데 방금 헌터에게 상태 보고를 요청했고 아직 답이 없음',
    '⚠️ 마지막 응답이 12분 전이라 실제 진행 여부는 아직 미확인',
    '📌 업무 #6 은 in_progress 상태로 남아 있음',
  ],
  'callout': "결론: '진행 중'으로 등록은 되어 있으나 실제 진행 여부는 확인되지 않았습니다.",
  'actions': <String>[],
};

const String kNestedProseBefore =
    '지난번 요청 확인했습니다. 업무 #6 상태를 다시 봤습니다.';
const String kNestedProseAfter =
    '정리하면 위와 같습니다. 추가 확인이 필요하면 말씀해 주세요.';
const String kNestedCalloutBody =
    "'진행 중'으로 등록은 되어 있으나 실제 진행 여부는 확인되지 않았습니다.";
const List<String> kNestedItemTitles = <String>[
  '헌터가 온라인 상태이고 작업중(working)으로 표시됨',
  '그런데 방금 헌터에게 상태 보고를 요청했고 아직 답이 없음',
  '마지막 응답이 12분 전이라 실제 진행 여부는 아직 미확인',
  '업무 #6 은 in_progress 상태로 남아 있음',
];

/// `#3386` message body: prose → outer ``` fence → hubbot-card fence → prose.
String buildNestedStringFence() =>
    '$kNestedProseBefore\n'
    '```\n'
    '```hubbot-card\n'
    '${const JsonEncoder.withIndent('  ').convert(buildNestedStringPayload())}\n'
    '```\n'
    '```\n'
    '$kNestedProseAfter';

/// Truncated / malformed `hubbot-card` payload with prose around it.
const String kBrokenFenceMessage =
    '업무 #6 상태를 확인하는 중입니다.\n'
    '```hubbot-card\n'
    '{"title": "해커톤 진행 여부", "items": [\n'
    '```\n'
    '확인 후 다시 알려드리겠습니다.';

void main() {
  group('Explicit hubbot-card JSON (Path A)', () {
    test('parses the fenced block, strips decorative emoji and keeps the '
        'surrounding chat text as rest', () {
      final parse = parseHubBotReportCard(buildExplicitFence());
      expect(parse, isNotNull);
      final card = parse!.card;

      // Decorative 📊 is stripped from the card title.
      expect(card.title, '업무 배분 점검 결과');
      expect(card.subtitle, '현재 업무 3건 · 자동 점검');
      expect(card.items, hasLength(3));

      expect(card.items[0].id, '6');
      expect(card.items[0].title, '해커톤 진행');
      expect(card.items[0].meta, '헌터');
      expect(card.items[0].badge, '진행 중');
      expect(card.items[0].tone, HubBotTone.info);

      expect(card.items[1].badge, '리뷰 중');
      expect(card.items[1].tone, HubBotTone.review);
      expect(card.items[2].badge, '대기 중');
      expect(card.items[2].tone, HubBotTone.neutral);

      // ⚠️ is stripped from the callout title; body is preserved.
      expect(card.callout, isNotNull);
      expect(card.callout!.title, '배분 문제점 발견');
      expect(card.callout!.body, '헌터에게 3건이 몰려 있어 조정이 필요해.');
      expect(card.callout!.tone, HubBotTone.warning);

      expect(card.actions, hasLength(2));
      expect(card.primaryAction!.label, '재배분 제안 보기');
      expect(card.primaryAction!.sendText, '재배분 제안 보기');
      expect(card.secondaryAction!.label, '전체 보기');

      // Chat prose outside the fence stays available for the plain body.
      expect(parse.hasRest, isTrue);
      expect(parse.rest, '점검을 마쳤습니다.');
    });

    test('malformed hubbot-card payload falls through instead of throwing', () {
      const broken = '```hubbot-card\n{"title": "깨진 카드", \n```\n'
          '- #6 해커톤 진행 — 헌터 (in_progress)\n'
          '- #31 결제 API 리팩터링 — 스카우트 (review)\n';
      final parse = parseHubBotReportCard(broken);
      // Markdown auto-parse still recovers a usable card from the task lines.
      expect(parse, isNotNull);
      expect(parse!.card.items, hasLength(2));
    });

    testWidgets('renders title, subtitle, 3 task rows, status pills, warning '
        'callout and fires both CTA callbacks', (tester) async {
      final parse = parseHubBotReportCard(buildExplicitFence())!;
      final tapped = <String>[];
      var expanded = 0;

      await tester.pumpWidget(
        _harness(
          theme: buildLightTheme(),
          child: HubBotReportCard(
            data: parse.card,
            onAction: (action) => tapped.add('${action.label}|${action.sendText}'),
            onExpand: () => expanded++,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('hubbot-report-card')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('hubbot-report-card-tasks')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hubbot-report-card-callout')),
        findsOneWidget,
      );

      expect(find.text('업무 배분 점검 결과'), findsOneWidget);
      expect(find.text('현재 업무 3건 · 자동 점검'), findsOneWidget);

      // Bold `#id title` rows + muted meta.
      expect(find.text('#6 해커톤 진행'), findsOneWidget);
      expect(find.text('#31 결제 API 리팩터링'), findsOneWidget);
      expect(find.text('#33 랜딩 페이지 QA'), findsOneWidget);
      expect(find.text('헌터'), findsOneWidget);
      expect(find.text('스카우트'), findsOneWidget);
      expect(find.text('세이지'), findsOneWidget);

      // Soft status pills.
      expect(find.text('진행 중'), findsOneWidget);
      expect(find.text('리뷰 중'), findsOneWidget);
      expect(find.text('대기 중'), findsOneWidget);

      // Amber warning callout with vector triangle + 3px left accent bar.
      expect(find.text('배분 문제점 발견'), findsOneWidget);
      expect(
        find.text('헌터에게 3건이 몰려 있어 조정이 필요해.'),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);
      final accent = tester.widget<Container>(
        find.byKey(const ValueKey('hubbot-report-card-callout-accent')),
      );
      expect(accent.constraints?.maxWidth, 3);
      expect(accent.color, AppColors.docAmber);

      // Two full-width CTAs with 44dp+ touch height.
      final primaryCta = find.byKey(
        const ValueKey(HubBotReportCard.primaryCtaKey),
      );
      final secondaryCta = find.byKey(
        const ValueKey(HubBotReportCard.secondaryCtaKey),
      );
      expect(primaryCta, findsOneWidget);
      expect(secondaryCta, findsOneWidget);
      expect(
        tester.getSize(primaryCta).height,
        greaterThanOrEqualTo(44.0),
      );
      expect(
        tester.getSize(secondaryCta).height,
        greaterThanOrEqualTo(44.0),
      );
      // Two columns share the row evenly instead of stacking/clipping.
      final primaryRect = tester.getRect(primaryCta);
      final secondaryRect = tester.getRect(secondaryCta);
      expect(primaryRect.top, secondaryRect.top);
      expect(primaryRect.right, lessThanOrEqualTo(secondaryRect.left));

      await tester.tap(primaryCta);
      await tester.pump();
      expect(tapped, <String>['재배분 제안 보기|재배분 제안 보기']);
      // The explicit secondary action is a real action, not the expand hook.
      await tester.tap(secondaryCta);
      await tester.pump();
      expect(tapped.last, '전체 보기|전체 보기');
      expect(expanded, 0);
    });

    testWidgets('falls back to a `전체 보기 >` secondary CTA wired to onExpand '
        'when only one action exists', (tester) async {
      var expanded = 0;
      const data = HubBotReportCardData(
        title: '업무 배분 점검 결과',
        items: <HubBotReportItem>[
          HubBotReportItem(
            id: '6',
            title: '해커톤 진행',
            meta: '헌터',
            badge: '진행 중',
            tone: HubBotTone.info,
          ),
        ],
        actions: <HubBotReportAction>[
          HubBotReportAction(label: '재배분 제안 보기', primary: true),
        ],
      );

      await tester.pumpWidget(
        _harness(
          theme: buildDarkTheme(),
          child: HubBotReportCard(data: data, onExpand: () => expanded++),
        ),
      );
      await tester.pumpAndSettle();

      final secondaryCta = find.byKey(
        const ValueKey(HubBotReportCard.secondaryCtaKey),
      );
      expect(secondaryCta, findsOneWidget);
      expect(find.text('전체 보기'), findsOneWidget);
      expect(
        find.descendant(
          of: secondaryCta,
          matching: find.byIcon(Icons.chevron_right_rounded),
        ),
        findsOneWidget,
      );

      await tester.tap(secondaryCta);
      await tester.pump();
      expect(expanded, 1);
    });
  });

  group('Nested double fence + string items/callout (#3386 live payload)', () {
    test('unwraps the outer fence and promotes string items and the string '
        'callout', () {
      final parse = parseHubBotReportCard(buildNestedStringFence());
      expect(parse, isNotNull);
      final card = parse!.card;

      expect(card.title, '해커톤 진행 여부 — 현재 상태');
      expect(
        card.subtitle,
        '업무 #6 · 담당: 헌터 (OpenBot-Mac) · 상태: in_progress',
      );
      expect(card.rawFallback, isNull);
      expect(card.items, hasLength(4));
      expect(card.items.map((i) => i.title), kNestedItemTitles);
      expect(card.items.map((i) => i.tone), <HubBotTone>[
        HubBotTone.success,
        HubBotTone.review,
        HubBotTone.warning,
        HubBotTone.neutral,
      ]);
      expect(card.items.map((i) => i.badge), <String>[
        '완료',
        '리뷰 중',
        '주의',
        '메모',
      ]);
      expect(
        card.items.every((i) => (i.id ?? '').isEmpty),
        isTrue,
        reason: 'string rows must never degrade into blank id-only rows',
      );

      expect(card.callout, isNotNull);
      expect(card.callout!.tone, HubBotTone.warning);
      expect(card.callout!.title, '요약');
      expect(card.callout!.body, kNestedCalloutBody);
      expect(card.actions, isEmpty);

      // The WHOLE outer fence is gone — no stray ``` above/below the card.
      expect(parse.rest, contains(kNestedProseBefore));
      expect(parse.rest, contains(kNestedProseAfter));
      expect(parse.rest.contains('```'), isFalse);
      expect(parse.rest.contains('hubbot-card'), isFalse);
      expect(parse.rest.contains('"items"'), isFalse);
    });

    test('a plain single fence with the same string items/callout also '
        'normalizes', () {
      final card = parseHubBotReportCard(
        '```hubbot-card\n'
        '${jsonEncode(buildNestedStringPayload())}\n'
        '```',
      )!.card;
      expect(card.items.map((i) => i.title), kNestedItemTitles);
      expect(card.callout!.title, '요약');
      expect(card.callout!.tone, HubBotTone.warning);
    });

    testWidgets('renders the native card with title, subtitle, all 4 promoted '
        'rows, the warning callout and zero raw JSON', (tester) async {
      final card = parseHubBotReportCard(buildNestedStringFence())!.card;
      await tester.pumpWidget(
        _harness(
          theme: buildLightTheme(),
          child: HubBotReportCard(data: card),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('hubbot-report-card')), findsOneWidget);
      expect(find.text('해커톤 진행 여부 — 현재 상태'), findsOneWidget);
      expect(
        find.text('업무 #6 · 담당: 헌터 (OpenBot-Mac) · 상태: in_progress'),
        findsOneWidget,
      );
      for (final title in kNestedItemTitles) {
        expect(find.text(title), findsOneWidget);
      }
      expect(
        find.byKey(const ValueKey('hubbot-report-card-callout')),
        findsOneWidget,
      );
      expect(find.text('요약'), findsOneWidget);
      expect(find.text(kNestedCalloutBody), findsOneWidget);

      final rendered = tester
          .widgetList<Text>(find.byType(Text))
          .map((widget) => widget.data ?? '')
          .join('\n');
      expect(rendered.contains('```'), isFalse);
      expect(rendered.contains('hubbot-card'), isFalse);
      expect(rendered.contains('"items"'), isFalse);
      expect(rendered.contains('{'), isFalse);
    });

    final themes = <String, ThemeData Function()>{
      'light': buildLightTheme,
      'dark': buildDarkTheme,
    };
    for (final entry in themes.entries) {
      testWidgets('has ZERO RenderFlex overflow at 360x640 @ textScale 1.3 in '
          '${entry.key}', (tester) async {
        _usePhoneSurface(tester);
        final overflow = captureOverflow(tester);
        final card = parseHubBotReportCard(buildNestedStringFence())!.card;

        await tester.pumpWidget(
          _harness(
            theme: entry.value(),
            textScale: 1.3,
            child: HubBotReportCard(data: card),
          ),
        );
        await tester.pumpAndSettle();

        expect(overflow, isEmpty);
        for (final pill in <String>['완료', '리뷰 중', '주의', '메모']) {
          expect(
            tester.renderObject<RenderParagraph>(find.text(pill)).size.width,
            lessThanOrEqualTo(360),
            reason: '${entry.key}: "$pill" pill overflows 360dp',
          );
        }
        final subtitle = tester.renderObject<RenderParagraph>(
          find.text('업무 #6 · 담당: 헌터 (OpenBot-Mac) · 상태: in_progress'),
        );
        // Two-line ellipsis is the intended treatment for a long subtitle.
        expect(subtitle.size.width, lessThanOrEqualTo(360));
      });
    }
  });

  group('Malformed hubbot-card fence — quiet collapsed fallback', () {
    test('collapses the raw fence instead of dumping JSON into the body', () {
      final parse = parseHubBotReportCard(kBrokenFenceMessage);
      expect(parse, isNotNull);
      expect(parse!.card.rawFallback, isNotNull);
      expect(parse.card.rawFallback, contains('"title"'));
      expect(parse.card.rawFallback!.contains('```'), isFalse);
      expect(parse.card.title, '구조화 카드 형식 오류');
      expect(parse.rest, contains('업무 #6 상태를 확인하는 중입니다.'));
      expect(parse.rest, contains('확인 후 다시 알려드리겠습니다.'));
      expect(parse.rest.contains('```'), isFalse);
      expect(parse.rest.contains('"title"'), isFalse);
    });

    testWidgets('shows a collapsed summary and reveals the raw payload only on '
        'expand', (tester) async {
      final card = parseHubBotReportCard(kBrokenFenceMessage)!.card;
      await tester.pumpWidget(
        _harness(
          theme: buildDarkTheme(),
          child: HubBotReportCard(data: card),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('hubbot-report-card-fallback')),
        findsOneWidget,
      );
      expect(find.text('구조화 카드 형식 오류 — 원문 보기'), findsOneWidget);
      expect(find.textContaining('"title"'), findsNothing);

      await tester.tap(find.text('구조화 카드 형식 오류 — 원문 보기'));
      await tester.pumpAndSettle();
      expect(find.textContaining('"title"'), findsOneWidget);
    });
  });

  group('Markdown auto-parser (Path B) on the screenshot report', () {
    test('detects the document report shape without any explicit fence', () {
      final parse = parseHubBotReportCard(kScreenshotReportText);
      expect(parse, isNotNull);
      final card = parse!.card;

      expect(card.title, '업무 배분 점검 결과');
      expect(card.subtitle, '현재 업무');
      expect(card.items, hasLength(3));

      expect(card.items[0].id, '6');
      expect(card.items[0].title, '해커톤 진행');
      expect(card.items[0].meta, '헌터');
      expect(card.items[0].badge, '진행 중');
      expect(card.items[0].tone, HubBotTone.info);

      expect(card.items[1].id, '31');
      expect(card.items[1].title, '결제 API 리팩터링');
      expect(card.items[1].meta, '스카우트');
      expect(card.items[1].badge, '리뷰 중');
      expect(card.items[1].tone, HubBotTone.review);

      expect(card.items[2].id, '33');
      expect(card.items[2].title, '랜딩 페이지 QA');
      expect(card.items[2].meta, '세이지');
      expect(card.items[2].badge, '대기 중');
      expect(card.items[2].tone, HubBotTone.neutral);

      // Amber warning block + its body sentence.
      expect(card.callout, isNotNull);
      expect(card.callout!.title, '배분 문제점 발견');
      expect(card.callout!.body, '헌터에게 3건이 몰려 있어 조정이 필요해.');

      // `[선택지]` maps to at most 2 CTAs, first one primary.
      expect(card.actions, hasLength(2));
      expect(card.primaryAction!.label, '재배분 제안 보기');
      expect(card.secondaryAction!.label, '지금 그대로 유지');
      expect(card.secondaryAction!.primary, isFalse);

      // Everything was consumed by the card — no leftover markdown body.
      expect(parse.hasRest, isFalse);
    });

    test('normalizes every English/Korean status token into a Korean pill', () {
      const raw = '📌 현재 업무\n'
          '- #1 빌드 파이프라인 — 헌터 (in_progress)\n'
          '- #2 코드 리뷰 — 스카우트 (review)\n'
          '- #3 문서 정리 — 세이지 (queued)\n'
          '- #4 배포 — 헌터 (done)\n'
          '- #5 서명 — 세이지 (blocked)\n';
      final card = parseHubBotReportCard(raw)!.card;
      expect(card.title, '현재 업무');
      expect(
        card.items.map((i) => i.badge).toList(),
        <String>['진행 중', '리뷰 중', '대기 중', '완료', '막힘'],
      );
      expect(
        card.items.map((i) => i.tone).toList(),
        <HubBotTone>[
          HubBotTone.info,
          HubBotTone.review,
          HubBotTone.neutral,
          HubBotTone.success,
          HubBotTone.danger,
        ],
      );
      // No actions section in the message -> no CTA row.
      expect(card.actions, isEmpty);
    });

    test('leaves ordinary chat replies, prose and bare hashtags alone', () {
      expect(parseHubBotReportCard('네, 알겠습니다!'), isNull);
      expect(parseHubBotReportCard(''), isNull);
      expect(
        parseHubBotReportCard('이슈 #42 관련해서 확인 부탁드립니다.\n'
            '내일 오전에 다시 이야기해요.'),
        isNull,
      );
      // A single non-bulleted task line is not enough signal on its own.
      expect(parseHubBotReportCard('#6 해커톤 진행 (in_progress)'), isNull);
    });

    test('tone helper accepts backend tone names and status aliases', () {
      expect(hubBotToneFromName('info'), HubBotTone.info);
      expect(hubBotToneFromName('review'), HubBotTone.review);
      expect(hubBotToneFromName('done'), HubBotTone.success);
      expect(hubBotToneFromName('blocked'), HubBotTone.danger);
      expect(hubBotToneFromName('warn'), HubBotTone.warning);
      expect(hubBotToneFromName('진행 중'), HubBotTone.info);
      expect(hubBotToneFromName('whatever'), HubBotTone.neutral);
      expect(stripDecorativePrefix('🐝 허브봇 리포트'), '허브봇 리포트');
      expect(stripDecorativePrefix('✅ 완료'), '완료');
    });

    testWidgets('renders the auto-parsed screenshot report natively', (
      tester,
    ) async {
      final parse = parseHubBotReportCard(kScreenshotReportText)!;
      final tapped = <HubBotReportAction>[];

      await tester.pumpWidget(
        _harness(
          theme: buildLightTheme(),
          child: HubBotReportCard(
            data: parse.card,
            onAction: tapped.add,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('hubbot-report-card')), findsOneWidget);
      expect(find.text('업무 배분 점검 결과'), findsOneWidget);
      expect(find.text('#6 해커톤 진행'), findsOneWidget);
      expect(find.text('#31 결제 API 리팩터링'), findsOneWidget);
      expect(find.text('#33 랜딩 페이지 QA'), findsOneWidget);
      expect(find.text('진행 중'), findsOneWidget);
      expect(find.text('리뷰 중'), findsOneWidget);
      expect(find.text('대기 중'), findsOneWidget);
      expect(find.text('배분 문제점 발견'), findsOneWidget);
      expect(find.text('재배분 제안 보기'), findsOneWidget);
      expect(find.text('지금 그대로 유지'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey(HubBotReportCard.primaryCtaKey)),
      );
      await tester.pump();
      expect(tapped.single.sendText, '재배분 제안 보기');
    });
  });

  group('Layout safety — 360x640 @ textScale 1.3, light & dark', () {
    final themes = <String, ThemeData Function()>{
      'light': buildLightTheme,
      'dark': buildDarkTheme,
    };

    for (final entry in themes.entries) {
      testWidgets(
        'explicit card has ZERO RenderFlex overflow and no clipped CTA labels '
        'in ${entry.key}',
        (tester) async {
          _usePhoneSurface(tester);
          final overflow = captureOverflow(tester);
          final card = parseHubBotReportCard(buildExplicitFence())!.card;

          await tester.pumpWidget(
            _harness(
              theme: entry.value(),
              textScale: 1.3,
              child: HubBotReportCard(data: card),
            ),
          );
          await tester.pumpAndSettle();

          expect(overflow, isEmpty);
          for (final label in <String>['재배분 제안 보기', '전체 보기']) {
            final paragraph = tester.renderObject<RenderParagraph>(
              find.text(label),
            );
            expect(
              paragraph.didExceedMaxLines,
              isFalse,
              reason: '${entry.key}: CTA label "$label" is clipped at 1.3x',
            );
            expect(
              paragraph.size.height,
              lessThanOrEqualTo(paragraph.size.width * 2),
            );
          }
          final primaryRect = tester.getRect(
            find.byKey(const ValueKey(HubBotReportCard.primaryCtaKey)),
          );
          final secondaryRect = tester.getRect(
            find.byKey(const ValueKey(HubBotReportCard.secondaryCtaKey)),
          );
          expect(primaryRect.left, greaterThanOrEqualTo(0));
          expect(secondaryRect.right, lessThanOrEqualTo(360));
        },
      );

      testWidgets(
        'auto-parsed screenshot report has ZERO RenderFlex overflow and no '
        'clipped CTA labels in ${entry.key}',
        (tester) async {
          _usePhoneSurface(tester);
          final overflow = captureOverflow(tester);
          final card = parseHubBotReportCard(kScreenshotReportText)!.card;

          await tester.pumpWidget(
            _harness(
              theme: entry.value(),
              textScale: 1.3,
              child: HubBotReportCard(data: card),
            ),
          );
          await tester.pumpAndSettle();

          expect(overflow, isEmpty);
          for (final label in <String>['재배분 제안 보기', '지금 그대로 유지']) {
            final paragraph = tester.renderObject<RenderParagraph>(
              find.text(label),
            );
            expect(
              paragraph.didExceedMaxLines,
              isFalse,
              reason: '${entry.key}: CTA label "$label" is clipped at 1.3x',
            );
          }
          // Task pills stay on one line and never push the row out.
          for (final pill in <String>['진행 중', '리뷰 중', '대기 중']) {
            expect(
              tester.renderObject<RenderParagraph>(find.text(pill)).size.width,
              lessThanOrEqualTo(360),
            );
          }
        },
      );
    }
  });

  group('Status-dot pills & optional metric chips (1797064106670.png)', () {
    test('parses the optional `metrics` array on the explicit card schema', () {
      final card = parseHubBotReportCard(
        '```hubbot-card\n${jsonEncode(buildMetricsPayload())}\n```',
      )!.card;

      expect(card.metrics, <String>['업무 3', '확인 필요 1']);
      // Metrics never disturb the task rows / callout / CTAs.
      expect(card.items, hasLength(3));
      expect(card.callout, isNotNull);
      // A payload without `metrics` keeps an empty list (backward compatible).
      final plain = parseHubBotReportCard(buildExplicitFence())!.card;
      expect(plain.metrics, isEmpty);
      // `HubBotCardSpec` is the backend/web name for the same contract.
      const spec = HubBotCardSpec(
        title: '업무 배분 점검 결과',
        metrics: <String>['업무 3'],
      );
      expect(spec.metrics, <String>['업무 3']);
    });

    testWidgets('renders compact tabular metric chips beside the subtitle', (
      tester,
    ) async {
      final card = parseHubBotReportCard(
        '```hubbot-card\n${jsonEncode(buildMetricsPayload())}\n```',
      )!.card;

      await tester.pumpWidget(
        _harness(
          theme: buildLightTheme(),
          child: HubBotReportCard(data: card),
        ),
      );
      await tester.pumpAndSettle();

      final chips = find.byKey(const ValueKey('hubbot-report-card-metrics'));
      expect(chips, findsOneWidget);
      expect(
        find.descendant(of: chips, matching: find.text('업무 3')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: chips, matching: find.text('확인 필요 1')),
        findsOneWidget,
      );
      // Subtitle stays visible next to the chips.
      expect(find.text('현재 업무 3건 · 자동 점검'), findsOneWidget);
    });

    test('maps every status tone to the exact 6dp dot color', () {
      expect(hubBotStatusDotColor(HubBotTone.info), const Color(0xFF0284C7));
      expect(hubBotStatusDotColor(HubBotTone.review), const Color(0xFFD97706));
      expect(hubBotStatusDotColor(HubBotTone.neutral), const Color(0xFF64748B));
      expect(hubBotStatusDotColor(HubBotTone.success), const Color(0xFF059669));
      expect(hubBotStatusDotColor(HubBotTone.danger), const Color(0xFFDC2626));
    });

    testWidgets('prepends a crisp 6dp colored dot inside each status pill while '
        'keeping find.text exact for all five tones', (tester) async {
      const raw = '📌 현재 업무\n'
          '- #1 빌드 파이프라인 — 헌터 (in_progress)\n'
          '- #2 코드 리뷰 — 스카우트 (review)\n'
          '- #3 문서 정리 — 세이지 (queued)\n'
          '- #4 배포 — 헌터 (done)\n'
          '- #5 서명 — 세이지 (blocked)\n';
      final card = parseHubBotReportCard(raw)!.card;

      await tester.pumpWidget(
        _harness(theme: buildLightTheme(), child: HubBotReportCard(data: card)),
      );
      await tester.pumpAndSettle();

      const labels = <String>['진행 중', '리뷰 중', '대기 중', '완료', '막힘'];
      for (final label in labels) {
        expect(find.text(label), findsOneWidget, reason: 'exact pill: $label');
      }

      final dots = find.byKey(const ValueKey('hubbot-report-card-status-dot'));
      expect(dots, findsNWidgets(labels.length));
      const expected = <Color>[
        Color(0xFF0284C7),
        Color(0xFFD97706),
        Color(0xFF64748B),
        Color(0xFF059669),
        Color(0xFFDC2626),
      ];
      for (var i = 0; i < labels.length; i++) {
        expect(tester.getSize(dots.at(i)), const Size(6, 6));
        final decoration =
            tester.widget<Container>(dots.at(i)).decoration
                as BoxDecoration;
        expect(decoration.shape, BoxShape.circle);
        expect(decoration.color, expected[i], reason: 'dot color $i');
        // The dot sits before (left of) its exact label inside the pill row.
        final dotRect = tester.getRect(dots.at(i));
        final labelRect = tester.getRect(find.text(labels[i]));
        expect(dotRect.right, lessThanOrEqualTo(labelRect.left + 0.5));
        expect(dotRect.center.dy, closeTo(labelRect.center.dy, 4));
      }
    });
  });

  group('Bell quick-tools popover (Header diet)', () {
    testWidgets('keeps the 🔍 search + ⋮ overflow and adds the 🔔 bell without '
        'breaking the existing overflow menu', (tester) async {
      await _pumpHubBotRoom(tester, theme: buildLightTheme());

      expect(find.byKey(const Key('chat-search-toggle')), findsOneWidget);
      expect(
        find.byKey(const Key('chat-quick-tools-bell-btn')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('chat-room-menu-btn')), findsOneWidget);
      // Unread blue dot is shown while needs-you alerts exist.
      expect(
        find.byKey(const ValueKey('chat-quick-tools-bell-badge')),
        findsOneWidget,
      );
      // Subtle green Online dot in the header.
      expect(
        find.byKey(const ValueKey('chat-hubbot-online-dot')),
        findsOneWidget,
      );
      // Popover starts closed.
      expect(
        find.byKey(const Key('chat-quick-tools-popover')),
        findsNothing,
      );

      // The single ⋮ overflow menu still carries every HubBot tool.
      await tester.tap(find.byKey(const Key('chat-room-menu-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('chat-hubbot-settings-btn')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('chat-hubbot-ops-btn')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('opens on 🔔 with the warm amber needs-you box, all 8 quick '
        'tools and the settings footer', (tester) async {
      await _pumpHubBotRoom(tester, theme: buildLightTheme());

      await tester.tap(find.byKey(const Key('chat-quick-tools-bell-btn')));
      await tester.pumpAndSettle();

      final popover = find.byKey(const Key('chat-quick-tools-popover'));
      expect(popover, findsOneWidget);
      expect(
        find.descendant(
          of: popover,
          matching: find.text('알림 및 빠른 도구'),
        ),
        findsOneWidget,
      );

      // Warm amber needs-you box (scoped: the alert banner repeats the count).
      final needsYou = find.byKey(const ValueKey('chat-quick-tools-needs-you'));
      expect(needsYou, findsOneWidget);
      expect(
        find.descendant(of: needsYou, matching: find.text('확인 필요 3건')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: needsYou,
          matching: find.text('승인·멈춤 작업이 기다리고 있습니다.'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('chat-quick-tools-scan-btn')),
        findsOneWidget,
      );
      expect(find.text('지금 점검'), findsOneWidget);
      expect(find.byKey(const Key('chat-quick-tools-ops-btn')), findsOneWidget);
      expect(find.text('규칙·미션'), findsOneWidget);

      // `빠른 도구` 4x2 grid — every label renders exactly once.
      expect(
        find.descendant(of: popover, matching: find.text('빠른 도구')),
        findsOneWidget,
      );
      for (final label in _kQuickToolLabels) {
        expect(
          find.descendant(of: popover, matching: find.text(label)),
          findsOneWidget,
          reason: 'quick tool "$label" is missing from the grid',
        );
      }

      // Footer action.
      expect(
        find.byKey(const ValueKey('chat-quick-tools-settings-btn')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('chat-quick-tools-settings-btn')),
          matching: find.text('알림 및 도구 설정'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('dismisses on the close button and on an outside tap', (
      tester,
    ) async {
      await _pumpHubBotRoom(tester, theme: buildLightTheme());

      final bell = find.byKey(const Key('chat-quick-tools-bell-btn'));
      final popover = find.byKey(const Key('chat-quick-tools-popover'));

      await tester.tap(bell);
      await tester.pumpAndSettle();
      expect(popover, findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('chat-quick-tools-close-btn')));
      await tester.pumpAndSettle();
      expect(popover, findsNothing);

      await tester.tap(bell);
      await tester.pumpAndSettle();
      expect(popover, findsOneWidget);

      // Outside tap (bottom of the chat canvas) closes it again.
      await tester.tapAt(const Offset(20, 600));
      await tester.pumpAndSettle();
      expect(popover, findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('quick tool taps close the popover and run their action', (
      tester,
    ) async {
      await _pumpHubBotRoom(tester, theme: buildLightTheme());

      final popover = find.byKey(const Key('chat-quick-tools-popover'));
      await tester.tap(find.byKey(const Key('chat-quick-tools-bell-btn')));
      await tester.pumpAndSettle();
      expect(popover, findsOneWidget);

      // `검색` toggles the in-room search bar and dismisses the popover.
      await tester.tap(
        find.descendant(of: popover, matching: find.text('검색')),
      );
      await tester.pumpAndSettle();
      expect(popover, findsNothing);
      expect(find.byKey(const Key('chat-search-bar')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Bell popover layout safety — 360x640 @ textScale 1.3', () {
    final themes = <String, ThemeData Function()>{
      'light': buildLightTheme,
      'dark': buildDarkTheme,
    };

    for (final entry in themes.entries) {
      testWidgets(
        'popover open in ${entry.key} has ZERO RenderFlex overflow and stays '
        'inside the 360dp surface',
        (tester) async {
          final overflow = captureOverflow(tester);
          await _pumpHubBotRoom(
            tester,
            theme: entry.value(),
            textScale: 1.3,
          );

          await tester.tap(find.byKey(const Key('chat-quick-tools-bell-btn')));
          await tester.pumpAndSettle();

          final popover = find.byKey(const Key('chat-quick-tools-popover'));
          expect(popover, findsOneWidget);
          expect(overflow, isEmpty);

          final rect = tester.getRect(popover);
          expect(rect.width, lessThanOrEqualTo(336));
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(360));
          // Fully on-screen (never clipped by the 640dp phone height).
          expect(rect.bottom, lessThanOrEqualTo(640));

          // Every quick tool label stays on a single, unclipped line.
          for (final label in _kQuickToolLabels) {
            final paragraph = tester.renderObject<RenderParagraph>(
              find.descendant(of: popover, matching: find.text(label)),
            );
            expect(
              paragraph.didExceedMaxLines,
              isFalse,
              reason: '${entry.key}: quick tool "$label" is clipped at 1.3x',
            );
          }
          // Needs-you copy + footer stay readable.
          for (final text in <String>[
            '알림 및 빠른 도구',
            '지금 점검',
            '규칙·미션',
            '알림 및 도구 설정',
          ]) {
            final paragraph = tester.renderObject<RenderParagraph>(
              find.descendant(of: popover, matching: find.text(text)),
            );
            expect(
              paragraph.didExceedMaxLines,
              isFalse,
              reason: '${entry.key}: "$text" is clipped at 1.3x',
            );
          }
          expect(tester.takeException(), isNull);
        },
      );
    }
  });
}
