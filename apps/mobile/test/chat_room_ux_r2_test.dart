import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _R2FakeHub {
  _R2FakeHub({
    List<Map<String, dynamic>>? messages,
    List<Map<String, dynamic>>? rooms,
  }) : messages =
           messages ??
           [
             {
               'id': 1,
               'from_id': 'b1',
               'from_alias': '운영봇',
               'to_id': 'me1',
               'room_id': 'direct:b1',
               'text': '안녕하세요! 라운드2 점검 시작합니다.',
               'sent_at': '2026-12-09T01:00:00Z',
               'delivered': 1,
             },
           ],
       rooms =
           rooms ??
           [
             {
               'id': 'grp:ops',
               'name': '운영 점검 그룹방 이름이 길어져도 안전하게 말줄임 처리되는지 확인',
               'members': ['b1', 'b2'],
             },
           ];

  final List<StreamController<List<int>>> _sse = [];
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> rooms;
  int nextMsgId = 500;

  http.StreamedResponse _jsonResp(Object data, [int status = 200]) {
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(data))),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient.streaming((req, bodyStream) async {
      final rawBody = await bodyStream.bytesToString();
      Map<String, dynamic> decoded = {};
      if (rawBody.trim().isNotEmpty) {
        try {
          final obj = jsonDecode(rawBody);
          if (obj is Map<String, dynamic>) decoded = obj;
        } catch (_) {}
      }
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
              'id': 'me1',
              'alias': 'CEO',
              'role': 'human',
              'status': 'online',
            },
            {
              'id': 'b1',
              'alias': '운영봇',
              'display_name': '운영봇',
              'role': 'openbot',
              'status': 'online',
            },
            {
              'id': 'b2',
              'alias': '리서치봇',
              'display_name': '리서치봇',
              'role': 'openbot',
              'status': 'online',
            },
          ],
          'recent_messages': messages,
          'rooms': rooms,
          'tasks': const [],
          'task_counts': const {},
        });
      }

      if (p.endsWith('/api/messages') && req.method == 'GET') {
        final roomParam = req.url.queryParameters['room_id'];
        final filtered = roomParam == null || roomParam.isEmpty
            ? messages
            : messages.where((m) => m['room_id'] == roomParam).toList();
        return _jsonResp({'messages': filtered, 'has_more': false});
      }

      if (p.endsWith('/api/messages') && req.method == 'POST') {
        final id = nextMsgId++;
        messages.add({
          'id': id,
          'from_id': decoded['from_id'] ?? 'me1',
          'from_alias': 'CEO',
          'to_id': decoded['to_id'] ?? 'b1',
          'room_id': decoded['room_id'] ?? 'direct:b1',
          'text': decoded['text'] ?? '',
          'reply_to_id': decoded['reply_to_id'],
          'sent_at': '2026-12-09T02:00:00Z',
          'delivered': 1,
        });
        return _jsonResp({'ok': true, 'id': id});
      }

      if (p.endsWith('/api/messages/ack') && req.method == 'POST') {
        return _jsonResp({'ok': true});
      }

      if (p.endsWith('/api/tasks') && req.method == 'GET') {
        return _jsonResp({'tasks': const [], 'counts': const {}});
      }

      if (p.endsWith('/api/voice/config')) {
        return _jsonResp({'livekit_enabled': false});
      }

      if (p.endsWith('/api/version')) {
        return _jsonResp({
          'server_version': kAppVersion,
          'app_version': kAppVersion,
          'update_available': false,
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

  Future<void> dispose() async {
    for (final c in _sse) {
      if (!c.isClosed) await c.close();
    }
  }
}

Future<HubController> _createController(
  _R2FakeHub fake, {
  AppLanguage language = AppLanguage.ko,
  Map<String, Object> initialPrefs = const {},
}) async {
  SharedPreferences.setMockInitialValues({
    'peers_bridge.language.v1': language == AppLanguage.en ? 'en' : 'ko',
    ...initialPrefs,
  });
  final controller = HubController(
    enableNotifications: false,
    reconnectDelays: const [Duration(milliseconds: 20)],
    maxReconnectAttempts: 1,
    clientFactory: fake.buildClient,
  );
  await controller.init();
  await controller.addAndActivateHub(
    name: 'Test Hub',
    url: 'https://hub.example.test',
    token: 'tok',
  );
  return controller;
}

double _relativeLuminance(Color c) {
  double lin(double channel) => channel <= 0.03928
      ? channel / 12.92
      : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
}

double _contrastRatio(Color fg, Color bg) {
  final blendedFg = Color.alphaBlend(fg, bg);
  final l1 = _relativeLuminance(blendedFg);
  final l2 = _relativeLuminance(bg);
  final lighter = math.max(l1, l2);
  final darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Issue #22 (M3) — Slash Prompt Templates / Quick Macros', () {
    testWidgets(
      'opens on /, ignores URLs and paths, keeps @mention exclusive, replaces /query, and preserves draft persistence',
      (tester) async {
        final fake = _R2FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'all'),
          ),
        );
        await tester.pumpAndSettle();

        final composer = find.byType(TextField).last;

        // 1. Typing '/' opens slash popup with 4 built-in KO macros.
        await tester.enterText(composer, '/');
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('chat-slash-menu')), findsOneWidget);
        expect(find.text('/요약'), findsOneWidget);
        expect(find.text('/진행상황'), findsOneWidget);
        expect(find.text('/승인요청'), findsOneWidget);
        expect(find.text('/버그체크'), findsOneWidget);

        // 2. URLs and paths MUST NOT open or keep slash popup open.
        for (final nonTrigger in [
          'https://example.com/foo',
          '참고 링크 https://example.com/bar',
          '/Users/kwak/project',
          'path/to/file',
        ]) {
          await tester.enterText(composer, nonTrigger);
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('chat-slash-menu')),
            findsNothing,
            reason: 'Slash popup should NOT open for "$nonTrigger"',
          );
        }

        // 3. Mutually exclusive with @mention autocomplete.
        await tester.enterText(composer, '@운');
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('chat-mention-menu')), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-slash-menu')), findsNothing);

        // Mention followed by space and /요 -> slash wins cleanly without clobbering @운영봇.
        await tester.enterText(composer, '@운영봇 /요');
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('chat-mention-menu')), findsNothing);
        expect(find.byKey(const ValueKey('chat-slash-menu')), findsOneWidget);
        expect(find.text('/요약'), findsOneWidget);
        expect(find.text('/버그체크'), findsNothing);

        // 4. Tapping macro replaces ONLY '/요', moves cursor to end, and persists draft.
        await tester.tap(find.byKey(const ValueKey('slash-macro-builtin_summary')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('chat-slash-menu')), findsNothing);
        final ctrl = tester.widget<TextField>(composer).controller!;
        expect(ctrl.text, '@운영봇 핵심 내용 3줄로 요약해 줘.');
        expect(ctrl.selection.baseOffset, ctrl.text.length);

        await tester.pump(const Duration(milliseconds: 300));
        final prefs = await SharedPreferences.getInstance();
        final hubId = controller.activeHub?.id ?? 'default';
        expect(
          prefs.getString('peers_bridge.draft.$hubId.all'),
          '@운영봇 핵심 내용 3줄로 요약해 줘.',
        );

        // 5. Korean IME safety: active non-collapsed composing does not replace text.
        await tester.enterText(composer, '/');
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('chat-slash-menu')), findsOneWidget);
        ctrl.value = const TextEditingValue(
          text: '/요',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 1, end: 2),
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('slash-macro-builtin_summary')));
        await tester.pump();
        expect(ctrl.text, '/요');
      },
    );

    testWidgets(
      'EN built-in macros, / button toggle insertion, and Manage Macros sheet CRUD persistence',
      (tester) async {
        final fake = _R2FakeHub();
        final controller = await _createController(
          fake,
          language: AppLanguage.en,
        );
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        // Tap '/' button without typing '/' -> opens picker with EN built-ins.
        await tester.tap(find.byKey(const Key('chat-slash-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('chat-slash-menu')), findsOneWidget);
        expect(find.text('/summary'), findsOneWidget);
        expect(find.text('/status'), findsOneWidget);
        expect(find.text('/approve'), findsOneWidget);
        expect(find.text('/bug'), findsOneWidget);

        // Open Manage Macros sheet and add a custom macro.
        await tester.tap(find.byKey(const Key('chat-slash-manage-btn')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('slash-macros-manage-sheet')),
          findsOneWidget,
        );

        await tester.enterText(
          find.byKey(const ValueKey('slash-macro-cmd-field')),
          'deploy',
        );
        await tester.enterText(
          find.byKey(const ValueKey('slash-macro-prompt-field')),
          'Run pre-deploy checklist and report blockers.',
        );
        await tester.tap(find.byKey(const ValueKey('slash-macro-save-btn')));
        await tester.pumpAndSettle();

        expect(find.text('/deploy'), findsOneWidget);

        // Close sheet and verify persistence in SharedPreferences.
        Navigator.of(
          tester.element(find.byKey(const ValueKey('slash-macros-manage-sheet'))),
        ).pop();
        await tester.pumpAndSettle();

        final prefs = await SharedPreferences.getInstance();
        final rawSaved = prefs.getString('peers_bridge.slashMacros');
        expect(rawSaved, isNotNull);
        expect(rawSaved, contains('deploy'));

        // Rebuild screen cleanly -> custom macro reloads and inserts via '/' button.
        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(
              key: const ValueKey('rebuilt-room'),
              controller: controller,
              roomId: 'direct:b1',
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('chat-slash-btn')));
        await tester.pumpAndSettle();
        final slashListScrollable = find.descendant(
          of: find.byKey(const ValueKey('chat-slash-menu')),
          matching: find.byType(Scrollable),
        );
        await tester.scrollUntilVisible(
          find.text('/deploy'),
          60,
          scrollable: slashListScrollable,
        );
        await tester.pumpAndSettle();
        expect(find.text('/deploy'), findsOneWidget);
        await tester.tap(find.text('/deploy'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<TextField>(find.byType(TextField).last).controller?.text,
          'Run pre-deploy checklist and report blockers.',
        );

        // Edit custom macro, then delete and verify removal from SharedPreferences.
        await tester.tap(find.byKey(const Key('chat-slash-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('chat-slash-manage-btn')));
        await tester.pumpAndSettle();

        final editFinder = find.byTooltip('Edit');
        expect(editFinder, findsOneWidget);
        await tester.tap(editFinder);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('slash-macro-prompt-field')),
          'Updated deploy checklist prompt.',
        );
        await tester.tap(find.byKey(const ValueKey('slash-macro-save-btn')));
        await tester.pumpAndSettle();
        expect(prefs.getString('peers_bridge.slashMacros'), contains('Updated deploy checklist'));

        final deleteFinder = find.byTooltip('Delete');
        expect(deleteFinder, findsOneWidget);
        await tester.tap(deleteFinder);
        await tester.pumpAndSettle();
        expect(prefs.getString('peers_bridge.slashMacros'), isNull);
      },
    );
  });

  group('Issue #23 (M4) — Starred Messages & Saved Sheet Jump', () {
    testWidgets(
      'stars/unstars via long-press, persists per (hubId, roomId), reloads on didUpdateWidget & hub switch',
      (tester) async {
        final fake = _R2FakeHub(
          messages: [
            {
              'id': 11,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '중요한 결정 사항입니다.',
              'sent_at': '2026-12-09T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 21,
              'from_id': 'b2',
              'from_alias': '리서치봇',
              'to_id': 'me1',
              'room_id': 'direct:b2',
              'text': '다른 방의 메시지입니다.',
              'sent_at': '2026-12-09T01:05:00Z',
              'delivered': 1,
            },
          ],
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        // Long-press msg 11 -> star it.
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-11')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('msg-action-star')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('msg-action-star')));
        await tester.pumpAndSettle();

        // Star indicator rendered with ★ and Semantics.
        final starFinder = find.byKey(const ValueKey('msg-star-indicator-11'));
        expect(starFinder, findsOneWidget);
        expect(find.text('★'), findsOneWidget);

        // Persisted in SharedPreferences under peers_bridge.starred.<hubId>.direct:b1.
        final prefs = await SharedPreferences.getInstance();
        final hub1Id = controller.activeHub!.id;
        expect(
          prefs.getStringList('peers_bridge.starred.$hub1Id.direct:b1'),
          ['11'],
        );

        // Switch room via didUpdateWidget (same State) -> b2 does NOT show b1's star.
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b2'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('msg-star-indicator-21')), findsNothing);

        // Switch back to direct:b1 via didUpdateWidget -> star reloads cleanly.
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('msg-star-indicator-11')), findsOneWidget);

        // Switch activeHub -> reloads starred state for the new hub (empty).
        await controller.addAndActivateHub(
          name: 'Second Hub',
          url: 'https://hub2.example.test',
          token: 'tok2',
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('msg-star-indicator-11')), findsNothing);

        // Switch back to Hub 1 -> star reappears.
        await controller.selectHub(hub1Id);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('msg-star-indicator-11')), findsOneWidget);

        // Long-press msg 11 again -> Unstar removes indicator and storage key.
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-11')));
        await tester.pumpAndSettle();
        expect(find.text('즐겨찾기 해제'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('msg-action-star')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('msg-star-indicator-11')), findsNothing);
        expect(
          prefs.getStringList('peers_bridge.starred.$hub1Id.direct:b1'),
          isNull,
        );
      },
    );

    testWidgets(
      'Saved Messages sheet lists newest first, supports unstar, and jumps to offscreen starred message',
      (tester) async {
        final fake = _R2FakeHub(
          messages: [
            for (var i = 1; i <= 55; i++)
              {
                'id': i,
                'from_id': i.isOdd ? 'b1' : 'me1',
                'from_alias': i.isOdd ? '운영봇' : 'CEO',
                'to_id': i.isOdd ? 'me1' : 'b1',
                'room_id': 'all',
                'text': '오프스크린 즐겨찾기 테스트 메시지 #$i — 긴 목록 점프 확인용 본문입니다.',
                'sent_at': DateTime.utc(2026, 12, 9, 1, 0)
                    .add(Duration(minutes: i * 2))
                    .toIso8601String(),
                'delivered': 1,
              },
          ],
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        final hubId = controller.activeHub!.id;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList('peers_bridge.starred.$hubId.all', ['5', '54']);

        // Wide 800x600 viewport in 'all' room -> overflow menu MUST still be visible!
        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'all'),
          ),
        );
        await tester.pumpAndSettle();

        // Msg 5 should be offscreen initially (at bottom near msg 55).
        expect(find.byKey(const ValueKey('msg-bubble-5')), findsNothing);

        // Open overflow menu on wide screen in 'all' room -> see count badge '2'.
        expect(find.byKey(const ValueKey('chat-room-menu-btn')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('chat-menu-starred')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('chat-menu-starred-badge')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('chat-menu-starred-badge')),
            matching: find.text('2'),
          ),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('chat-menu-starred')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('starred-messages-sheet')),
          findsOneWidget,
        );

        // Newest first: item 54 above item 5.
        final y54 = tester
            .getTopLeft(find.byKey(const ValueKey('starred-item-54')))
            .dy;
        final y5 = tester
            .getTopLeft(find.byKey(const ValueKey('starred-item-5')))
            .dy;
        expect(y54, lessThan(y5));

        // Unstar item 54 right inside the sheet.
        await tester.tap(find.byKey(const ValueKey('starred-unstar-54')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('starred-item-54')), findsNothing);
        expect(find.byKey(const ValueKey('starred-item-5')), findsOneWidget);

        // Tap item 5 -> closes sheet and jumps to offscreen msg 5!
        await tester.tap(find.byKey(const ValueKey('starred-item-5')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('starred-messages-sheet')),
          findsNothing,
        );
        expect(find.byKey(const ValueKey('msg-bubble-5')), findsOneWidget);

        // Drain 1.2s highlight timer cleanly.
        await tester.pump(const Duration(milliseconds: 1300));

        // Verify empty-state Saved Messages sheet in history room (wide viewport overflow menu still accessible).
        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(
              key: const ValueKey('history-room'),
              controller: controller,
              roomId: 'history',
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('chat-slash-btn')), findsNothing);
        expect(find.byKey(const ValueKey('chat-room-menu-btn')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('chat-menu-starred')));
        await tester.pumpAndSettle();
        expect(find.textContaining('저장된 메시지가 없습니다'), findsOneWidget);
      },
    );
  });

  group('Issue #24 (M5) — 5-Min Grouping, Time-Gap Pills & Density Toggle', () {
    testWidgets(
      'collapses sender at +3m, breaks at +7m, breaks at unread divider, and shows time-gap pill at +35m',
      (tester) async {
        final base = DateTime.utc(2026, 12, 9, 1, 0);
        final fake = _R2FakeHub(
          messages: [
            {
              'id': 1,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '첫 번째 메시지 (0분)',
              'sent_at': base.toIso8601String(),
              'delivered': 1,
            },
            {
              'id': 2,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '두 번째 메시지 (+3분 — 같은 그룹)',
              'sent_at': base.add(const Duration(minutes: 3)).toIso8601String(),
              'delivered': 1,
            },
            {
              'id': 3,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '세 번째 메시지 (+10분 — +7분이라 그룹 분리)',
              'sent_at': base
                  .add(const Duration(minutes: 10))
                  .toIso8601String(),
              'delivered': 1,
            },
            {
              'id': 4,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '네 번째 메시지 (+45분 — +35분 시간 간격 필)',
              'sent_at': base
                  .add(const Duration(minutes: 45))
                  .toIso8601String(),
              'delivered': 1,
            },
            {
              'id': 5,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '다섯 번째 메시지 (+46분 — 안읽음 구분선으로 그룹 분리)',
              'sent_at': base
                  .add(const Duration(minutes: 46))
                  .toIso8601String(),
              'delivered': 0,
            },
          ],
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        // Full-width document bot replies are taller than the old narrow
        // bubbles, so bring the top of the timeline into the built range first.
        await tester.drag(find.byType(ListView).first, const Offset(0, 400));
        await tester.pumpAndSettle();

        // Msg 1: first in group -> sender header + avatar shown.
        expect(find.byKey(const ValueKey('msg-sender-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('msg-avatar-1')), findsOneWidget);

        // Msg 2 (+3 min): collapsed into same burst -> no repeated sender header or avatar!
        expect(find.byKey(const ValueKey('msg-sender-2')), findsNothing);
        expect(find.byKey(const ValueKey('msg-avatar-2')), findsNothing);
        expect(find.byKey(const ValueKey('time-gap-2')), findsNothing);

        // Msg 3 (+7 min after msg 2): breaks group -> sender header shown, no time-gap pill (< 30m).
        expect(find.byKey(const ValueKey('msg-sender-3')), findsOneWidget);
        expect(find.byKey(const ValueKey('msg-avatar-3')), findsOneWidget);
        expect(find.byKey(const ValueKey('time-gap-3')), findsNothing);

        // Msg 4 (+35 min after msg 3): time-gap pill rendered + breaks group!
        expect(find.byKey(const ValueKey('time-gap-4')), findsOneWidget);
        expect(find.byKey(const ValueKey('msg-sender-4')), findsOneWidget);

        // Back to the bottom for the unread-divider boundary check.
        await tester.drag(find.byType(ListView).first, const Offset(0, -600));
        await tester.pumpAndSettle();

        // Msg 5 (+1 min after msg 4, but has unread divider): breaks group cleanly!
        expect(find.byKey(const Key('chat-unread-divider')), findsOneWidget);
        expect(find.byKey(const ValueKey('msg-sender-5')), findsOneWidget);
      },
    );

    testWidgets(
      'Comfortable <-> Compact density toggle updates avatar & bubble padding and persists to SharedPreferences',
      (tester) async {
        final fake = _R2FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        // Default Comfortable: avatar 36x36, bubble padding 11.5x8.
        final comfyAvatarSize = tester.getSize(
          find.byKey(const ValueKey('msg-avatar-1')),
        );
        expect(comfyAvatarSize.width, 36.0);
        expect(comfyAvatarSize.height, 36.0);
        final comfyBubble = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('msg-bubble-1')),
        );
        expect(
          comfyBubble.padding,
          const EdgeInsets.symmetric(horizontal: 11.5, vertical: 8),
        );

        // Toggle to Compact via AppBar PopupMenuButton.
        await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('chat-menu-density')));
        await tester.pumpAndSettle();

        final compactAvatarSize = tester.getSize(
          find.byKey(const ValueKey('msg-avatar-1')),
        );
        expect(compactAvatarSize.width, 28.0);
        expect(compactAvatarSize.height, 28.0);
        final compactBubble = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('msg-bubble-1')),
        );
        expect(
          compactBubble.padding,
          const EdgeInsets.symmetric(horizontal: 9, vertical: 5.5),
        );

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('peers_bridge.chatDensity'), 'compact');

        // Rebuild screen -> Compact preference persists!
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(
              key: const ValueKey('rebuilt-compact'),
              controller: controller,
              roomId: 'direct:b1',
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.getSize(find.byKey(const ValueKey('msg-avatar-1'))).width,
          28.0,
        );
      },
    );
  });

  group('Accessibility, WCAG AA Contrast, Touch Targets & 360x640 @ 1.3x', () {
    testWidgets(
      'meets WCAG AA (>= 4.5:1), >= 48x48 dp targets, Tooltip+Semantics, and zero overflow at 360x640 @ 1.3x in BOTH light & dark themes',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final overflowErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          if (details.exceptionAsString().contains('overflowed')) {
            overflowErrors.add(details);
          } else {
            prevOnError?.call(details);
          }
        };
        addTearDown(() => FlutterError.onError = prevOnError);

        final base = DateTime.utc(2026, 12, 9, 1, 0);
        for (final entry in [
          (name: 'light', theme: buildLightTheme(), lang: AppLanguage.ko),
          (name: 'dark', theme: buildDarkTheme(), lang: AppLanguage.en),
        ]) {
          final isDark = entry.theme.brightness == Brightness.dark;
          final fake = _R2FakeHub(
            messages: [
              {
                'id': 1,
                'from_id': 'b1',
                'from_alias': '운영봇',
                'to_id': 'me1',
                'room_id': 'direct:b1',
                'text': '첫 번째 메시지 (즐겨찾기 + 대비 검증)',
                'sent_at': base.toIso8601String(),
                'delivered': 1,
              },
              {
                'id': 2,
                'from_id': 'me1',
                'from_alias': 'CEO',
                'to_id': 'b1',
                'room_id': 'direct:b1',
                'text': '35분 뒤 내 메시지 (시간 간격 필 + 즐겨찾기 검증)',
                'sent_at': base
                    .add(const Duration(minutes: 35))
                    .toIso8601String(),
                'delivered': 1,
              },
            ],
          );
          final controller = await _createController(
            fake,
            language: entry.lang,
          );
          final hubId = controller.activeHub!.id;
          final prefs = await SharedPreferences.getInstance();
          await prefs.setStringList(
            'peers_bridge.starred.$hubId.direct:b1',
            ['1', '2'],
          );

          await tester.pumpWidget(
            MaterialApp(
              theme: entry.theme,
              home: MediaQuery(
                data: const MediaQueryData(
                  size: Size(360, 640),
                  textScaler: TextScaler.linear(1.3),
                ),
                child: ChatRoomScreen(
                  controller: controller,
                  roomId: 'direct:b1',
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          // 1. Slash button >= 48x48 dp + Tooltip + Semantics.
          final slashBtnFinder = find.byKey(const Key('chat-slash-btn'));
          final slashBtnSize = tester.getSize(slashBtnFinder);
          expect(slashBtnSize.width, greaterThanOrEqualTo(48.0));
          expect(slashBtnSize.height, greaterThanOrEqualTo(48.0));
          final slashBtnWidget = tester.widget<IconButton>(slashBtnFinder);
          expect(slashBtnWidget.tooltip, isNotNull);
          expect(
            find.ancestor(
              of: slashBtnFinder,
              matching: find.byType(Semantics),
            ),
            findsWidgets,
          );

          // 2. Star indicators on BOTH peer (id 1) and my (id 2) bubbles meet WCAG AA >= 4.5:1.
          for (final msgId in [1, 2]) {
            final starBoxFinder = find.byKey(
              ValueKey('msg-star-indicator-$msgId'),
            );
            expect(starBoxFinder, findsOneWidget);
            final starBox = tester.widget<Container>(starBoxFinder);
            final starBg = (starBox.decoration! as BoxDecoration).color!;
            final starText = tester.widget<Text>(
              find.descendant(of: starBoxFinder, matching: find.byType(Text)),
            );
            final ratio = _contrastRatio(starText.style!.color!, starBg);
            expect(
              ratio,
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} star indicator #$msgId contrast $ratio',
            );
          }

          // 3. Time-gap pill meets WCAG AA >= 4.5:1.
          final gapFinder = find.byKey(const ValueKey('time-gap-2'));
          expect(gapFinder, findsOneWidget);
          final gapBox = tester.widget<Container>(gapFinder);
          final gapBg = (gapBox.decoration! as BoxDecoration).color!;
          final gapText = tester.widget<Text>(
            find.descendant(of: gapFinder, matching: find.byType(Text)),
          );
          final gapRatio = _contrastRatio(gapText.style!.color!, gapBg);
          expect(
            gapRatio,
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} time-gap pill contrast $gapRatio',
          );

          // 4. Open slash macro popup -> verify active '/' button contrast, >= 48dp row height,
          //    >= 48x48 Manage Macros button, and command text contrast.
          await tester.tap(slashBtnFinder);
          await tester.pumpAndSettle();
          final slashMenuFinder = find.byKey(const ValueKey('chat-slash-menu'));
          expect(slashMenuFinder, findsOneWidget);
          final slashMenuBg =
              (tester.widget<Container>(slashMenuFinder).decoration!
                      as BoxDecoration)
                  .color!;
          final firstMacroRow = find.byKey(
            const ValueKey('slash-macro-builtin_summary'),
          );
          expect(tester.getSize(firstMacroRow).height, greaterThanOrEqualTo(48.0));
          final cmdText = tester.widget<Text>(
            find
                .descendant(of: firstMacroRow, matching: find.byType(Text))
                .first,
          );
          expect(
            _contrastRatio(cmdText.style!.color!, slashMenuBg),
            greaterThanOrEqualTo(4.5),
          );

          final manageBtnFinder = find.byKey(const Key('chat-slash-manage-btn'));
          final manageSize = tester.getSize(manageBtnFinder);
          expect(manageSize.width, greaterThanOrEqualTo(48.0));
          expect(manageSize.height, greaterThanOrEqualTo(48.0));

          // 5. Open Manage Macros sheet at 360x640 @ 1.3x -> verify zero overflow & Save button contrast.
          await tester.tap(manageBtnFinder);
          await tester.pumpAndSettle();
          final saveBtnFinder = find.byKey(const ValueKey('slash-macro-save-btn'));
          expect(tester.getSize(saveBtnFinder).height, greaterThanOrEqualTo(48.0));
          final saveBtn = tester.widget<FilledButton>(saveBtnFinder);
          final saveBg = saveBtn.style!.backgroundColor!.resolve(const {})!;
          final saveFg = saveBtn.style!.foregroundColor!.resolve(const {})!;
          expect(_contrastRatio(saveFg, saveBg), greaterThanOrEqualTo(4.5));
          Navigator.of(tester.element(saveBtnFinder)).pop();
          await tester.pumpAndSettle();

          // 6. Open overflow menu -> verify starred count badge contrast, then open Saved Messages sheet
          //    and verify >= 48x48 unstar button with Tooltip+Semantics and zero overflow.
          await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
          await tester.pumpAndSettle();
          final badgeFinder = find.byKey(
            const ValueKey('chat-menu-starred-badge'),
          );
          final badgeBg =
              (tester.widget<Container>(badgeFinder).decoration!
                      as BoxDecoration)
                  .color!;
          final badgeText = tester.widget<Text>(
            find.descendant(of: badgeFinder, matching: find.byType(Text)),
          );
          expect(
            _contrastRatio(badgeText.style!.color!, badgeBg),
            greaterThanOrEqualTo(4.5),
          );

          await tester.tap(find.byKey(const ValueKey('chat-menu-starred')));
          await tester.pumpAndSettle();
          final unstarBtnFinder = find.byKey(const ValueKey('starred-unstar-1'));
          final unstarSize = tester.getSize(unstarBtnFinder);
          expect(unstarSize.width, greaterThanOrEqualTo(48.0));
          expect(unstarSize.height, greaterThanOrEqualTo(48.0));
          expect(tester.widget<IconButton>(unstarBtnFinder).tooltip, isNotNull);

          final sheetSurface = isDark ? AppColors.darkPanel : AppColors.lightCard;
          final unstarIcon = tester.widget<Icon>(
            find.descendant(of: unstarBtnFinder, matching: find.byType(Icon)),
          );
          expect(
            _contrastRatio(unstarIcon.color!, sheetSurface),
            greaterThanOrEqualTo(4.5),
          );

          Navigator.of(tester.element(unstarBtnFinder)).pop();
          await tester.pumpAndSettle();

          // Switch to compact mode too on 360x640 @ 1.3x.
          await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('chat-menu-density')));
          await tester.pumpAndSettle();

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          controller.dispose();
          addTearDown(fake.dispose);
        }

        expect(
          overflowErrors,
          isEmpty,
          reason:
              'Expected zero RenderFlex overflows at 360x640 with 1.3x textScaler in light & dark',
        );
      },
    );
  });

  group('Board -> ChatRoom pending source-message jump seam', () {
    testWidgets(
      'setPendingJumpMessage jumps directly to target message on open, skips scroll-to-bottom, and highlights the bubble',
      (tester) async {
        final base = DateTime.utc(2026, 12, 9, 1, 0);
        final msgs = List.generate(
          55,
          (i) => {
            'id': i + 1,
            'from_id': i.isEven ? 'b1' : 'me1',
            'from_alias': i.isEven ? '운영봇' : 'CEO',
            'to_id': i.isEven ? 'me1' : 'b1',
            'room_id': 'all',
            'text': '소스 점프 테스트 메시지 #${i + 1}',
            'sent_at': base.add(Duration(minutes: i * 2)).toIso8601String(),
            'delivered': 1,
          },
        );
        final fake = _R2FakeHub(messages: msgs);
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        controller.setPendingJumpMessage('all', 25);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'all'),
          ),
        );
        await tester.pumpAndSettle();

        // Pending jump was consumed and landed directly on msg 25 without yanking to bottom (msg 55).
        expect(controller.takePendingJumpMessageId('all'), isNull);
        final targetFinder = find.byKey(const ValueKey('msg-bubble-25'));
        expect(targetFinder, findsOneWidget);
        expect(find.byKey(const ValueKey('msg-bubble-55')), findsNothing);

        // Target bubble is visibly highlighted with the lightTeal border.
        final highlightedBubble = tester.widget<AnimatedContainer>(targetFinder);
        final highlightedDeco = highlightedBubble.decoration! as BoxDecoration;
        expect(
          highlightedDeco.border,
          Border.all(color: AppColors.lightTeal, width: 1.8),
        );

        // Highlight timer clears cleanly after 1.2s without pending timer leaks.
        await tester.pump(const Duration(milliseconds: 1300));
        await tester.pumpAndSettle();
        final clearedBubble = tester.widget<AnimatedContainer>(targetFinder);
        final clearedDeco = clearedBubble.decoration! as BoxDecoration;
        expect(clearedDeco.border, isNull);
      },
    );
  });

  group('Compact 1-row composer & slash task-mode toggle (360x640)', () {
    testWidgets(
      'keeps resting TextField single-line <= 52dp, preserves touch targets, and toggles task mode via slash header + 1-tap prefix',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final fake = _R2FakeHub();
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Resting composer TextField stays compact single-line height (<= 52dp at 1.0x).
        final composerField = find.byType(TextField).last;
        final restingSize = tester.getSize(composerField);
        expect(restingSize.height, lessThanOrEqualTo(52.0));

        // Touch target invariants: chat-slash-btn >= 48x48, voice-mic-btn & chat-send-btn unshrunk.
        final slashSize = tester.getSize(find.byKey(const Key('chat-slash-btn')));
        expect(slashSize.width, greaterThanOrEqualTo(48.0));
        expect(slashSize.height, greaterThanOrEqualTo(48.0));

        final micSize = tester.getSize(find.byKey(const ValueKey('voice-mic-btn')));
        expect(micSize.width, greaterThanOrEqualTo(40.0));
        expect(micSize.height, greaterThanOrEqualTo(40.0));

        final sendSize = tester.getSize(find.byKey(const ValueKey('chat-send-btn')));
        expect(sendSize.width, greaterThanOrEqualTo(42.0));
        expect(sendSize.height, greaterThanOrEqualTo(42.0));

        // Main composer row no longer has a dedicated push_pin icon at rest.
        expect(find.byKey(const Key('chat-task-mode-prefix-btn')), findsNothing);

        // Open '/' popup -> chat-slash-task-toggle is visible with >= 48x48 target.
        await tester.tap(find.byKey(const Key('chat-slash-btn')));
        await tester.pumpAndSettle();
        final taskToggle = find.byKey(const Key('chat-slash-task-toggle'));
        expect(taskToggle, findsOneWidget);
        final toggleSize = tester.getSize(taskToggle);
        expect(toggleSize.width, greaterThanOrEqualTo(48.0));
        expect(toggleSize.height, greaterThanOrEqualTo(48.0));

        // Toggle task mode ON -> compact amber prefix appears inside TextField.
        await tester.tap(taskToggle);
        await tester.pumpAndSettle();
        final prefixBtn = find.byKey(const Key('chat-task-mode-prefix-btn'));
        expect(prefixBtn, findsOneWidget);

        // Prefix stays compact horizontally while filling TextField height cleanly,
        // and TextField stays single-line <= 52dp.
        final activeFieldSize = tester.getSize(composerField);
        expect(activeFieldSize.height, lessThanOrEqualTo(52.0));
        final prefixSize = tester.getSize(prefixBtn);
        expect(prefixSize.width, lessThanOrEqualTo(40.0));
        expect(prefixSize.height, greaterThanOrEqualTo(36.0));

        // 1-tap on active prefix turns task mode OFF immediately.
        await tester.tap(prefixBtn);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('chat-task-mode-prefix-btn')), findsNothing);
      },
    );
  });
}
