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

class _UnansweredFakeHub {
  _UnansweredFakeHub({
    required this.messages,
    List<Map<String, dynamic>>? rooms,
  }) : rooms =
           rooms ??
           [
             {
               'id': 'grp:ops',
               'name': '운영 점검 그룹방',
               'members': ['b1', 'b2'],
             },
           ];

  final List<StreamController<List<int>>> _sse = [];
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> rooms;

  http.StreamedResponse _jsonResp(Object data, [int status = 200]) {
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
        final filtered =
            roomParam == null || roomParam.isEmpty || roomParam == 'history'
            ? messages
            : messages.where((m) => m['room_id'] == roomParam).toList();
        return _jsonResp({'messages': filtered, 'has_more': false});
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
  _UnansweredFakeHub fake, {
  AppLanguage language = AppLanguage.ko,
}) async {
  SharedPreferences.setMockInitialValues({
    'peers_bridge.language.v1': language == AppLanguage.en ? 'en' : 'ko',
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
  return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.722 * lin(c.b);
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

  group('ChatMessage.repliedAt parsing & copyWith', () {
    test('parses replied_at when present and defaults to null when absent or blank', () {
      final withReply = ChatMessage.fromJson({
        'id': 10,
        'from_id': 'me1',
        'to_id': 'b1',
        'text': '점검 요청',
        'sent_at': '2026-12-09T01:00:00Z',
        'delivered': 1,
        'replied_at': '2026-12-09T01:01:30Z',
        'from_kind': 'human',
      });
      expect(withReply.repliedAt, '2026-12-09T01:01:30Z');
      expect(withReply.fromKind, 'human');

      final preserved = withReply.copyWith(delivered: true);
      expect(preserved.repliedAt, '2026-12-09T01:01:30Z');
      expect(preserved.fromKind, 'human');

      final absent = ChatMessage.fromJson({
        'id': 11,
        'from_id': 'me1',
        'to_id': 'b1',
        'text': '미응답 요청',
        'sent_at': '2026-12-09T01:00:00Z',
        'delivered': 1,
      });
      expect(absent.repliedAt, isNull);
      expect(absent.fromKind, isNull);

      final blank = ChatMessage.fromJson({
        'id': 12,
        'from_id': 'me1',
        'to_id': 'b1',
        'text': '빈 문자열',
        'sent_at': '2026-12-09T01:00:00Z',
        'delivered': 1,
        'replied_at': '   ',
      });
      expect(blank.repliedAt, isNull);
    });
  });

  group('HubController.unansweredMessageIdsForRoom', () {
    test(
      'returns chronological delivered non-system bot-targeted messages >= 2m old without repliedAt',
      () async {
        final now = DateTime.utc(2026, 12, 9, 10, 0, 0);
        final fake = _UnansweredFakeHub(
          messages: [
            // 1: Already answered via replied_at -> excluded
            {
              'id': 1,
              'from_id': 'me1',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '이미 응답됨',
              'sent_at': now.subtract(const Duration(minutes: 10)).toIso8601String(),
              'delivered': 1,
              'replied_at': now.subtract(const Duration(minutes: 9)).toIso8601String(),
            },
            // 2: System message -> excluded
            {
              'id': 2,
              'from_id': 'system',
              'from_kind': 'system',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '시스템 안내',
              'sent_at': now.subtract(const Duration(minutes: 8)).toIso8601String(),
              'delivered': 1,
            },
            // 3: Targeting human -> excluded
            {
              'id': 3,
              'from_id': 'b1',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '봇 응답',
              'sent_at': now.subtract(const Duration(minutes: 7)).toIso8601String(),
              'delivered': 1,
            },
            // 4: Delivered, >= 2m old, no replied_at -> INCLUDED (#1)
            {
              'id': 4,
              'from_id': 'me1',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '첫 번째 미응답 질문',
              'sent_at': now.subtract(const Duration(minutes: 5)).toIso8601String(),
              'delivered': 1,
            },
            // 5: Undelivered -> excluded
            {
              'id': 5,
              'from_id': 'me1',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '아직 미전달',
              'sent_at': now.subtract(const Duration(minutes: 4)).toIso8601String(),
              'delivered': 0,
            },
            // 6: Delivered, >= 2m old, no replied_at -> INCLUDED (#2)
            {
              'id': 6,
              'from_id': 'me1',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '두 번째 미응답 질문',
              'sent_at': now.subtract(const Duration(minutes: 2, seconds: 5)).toIso8601String(),
              'delivered': 1,
            },
            // 7: Younger than 2m -> excluded
            {
              'id': 7,
              'from_id': 'me1',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '방금 보낸 질문',
              'sent_at': now.subtract(const Duration(seconds: 45)).toIso8601String(),
              'delivered': 1,
            },
          ],
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        expect(
          controller.unansweredMessageIdsForRoom('direct:b1', now: now),
          [4, 6],
        );
        expect(
          controller.unansweredMessageIdsForRoom('history', now: now),
          isEmpty,
        );
        expect(
          controller.unansweredMessageIdsForRoom('peer:b1:b2', now: now),
          isEmpty,
        );
      },
    );

    test(
      'falls back to trailing non-operator unread messages matching unansweredCountForRoom when repliedAt is unpopulated',
      () async {
        final now = DateTime.utc(2026, 12, 9, 10, 0, 0);
        final fake = _UnansweredFakeHub(
          messages: [
            {
              'id': 1,
              'from_id': 'me1',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '확인 부탁',
              'sent_at': now.subtract(const Duration(minutes: 6)).toIso8601String(),
              'delivered': 1,
            },
            {
              'id': 2,
              'from_id': 'b1',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '첫 번째 답변',
              'sent_at': now.subtract(const Duration(minutes: 4)).toIso8601String(),
              'delivered': 1,
            },
            {
              'id': 3,
              'from_id': 'b1',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '추가 질문이 있습니다',
              'sent_at': now.subtract(const Duration(minutes: 3)).toIso8601String(),
              'delivered': 1,
            },
          ],
        );
        final controller = await _createController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        expect(controller.unansweredCountForRoom('direct:b1'), 2);
        expect(
          controller.unansweredMessageIdsForRoom('direct:b1', now: now),
          [2, 3],
        );
      },
    );
  });

  group('ChatRoomScreen auto-jump & cycling unanswered jump chip', () {
    List<Map<String, dynamic>> buildLongRoomWithThreeUnanswered() {
      final now = DateTime.now().toUtc();
      final msgs = <Map<String, dynamic>>[];
      // 1..50: alternating answered conversation between me1 and b1 (all replied).
      for (var i = 1; i <= 50; i++) {
        final isBot = i.isEven;
        final sent = now.subtract(Duration(minutes: 120 - i));
        msgs.add({
          'id': i,
          'from_id': isBot ? 'b1' : 'me1',
          'from_alias': isBot ? '운영봇' : 'CEO',
          'to_id': isBot ? 'me1' : 'b1',
          'room_id': 'grp:ops',
          'text': '이전 대화 메시지 #$i',
          'sent_at': sent.toIso8601String(),
          'delivered': 1,
          if (!isBot)
            'replied_at': sent.add(const Duration(seconds: 30)).toIso8601String(),
        });
      }
      // 51, 52, 53: three unanswered messages to b2 (delivered, >= 2m old, no replied_at).
      // Plus filler messages from b1 afterward so #51 is far offscreen from the bottom.
      msgs.add({
        'id': 51,
        'from_id': 'me1',
        'from_alias': 'CEO',
        'to_id': 'b2',
        'room_id': 'grp:ops',
        'text': '가장 오래된 미응답 요청 #51',
        'sent_at': now.subtract(const Duration(minutes: 25)).toIso8601String(),
        'delivered': 1,
      });
      for (var i = 52; i <= 65; i++) {
        msgs.add({
          'id': i,
          'from_id': 'b1',
          'from_alias': '운영봇',
          'to_id': 'me1',
          'room_id': 'grp:ops',
          'text': '중간 진행 로그 #$i — 상태 정상 유지 중입니다.',
          'sent_at': now.subtract(Duration(minutes: 24 - (i - 52))).toIso8601String(),
          'delivered': 1,
        });
      }
      msgs.add({
        'id': 66,
        'from_id': 'me1',
        'from_alias': 'CEO',
        'to_id': 'b2',
        'room_id': 'grp:ops',
        'text': '두 번째 미응답 요청 #66',
        'sent_at': now.subtract(const Duration(minutes: 9)).toIso8601String(),
        'delivered': 1,
      });
      for (var i = 67; i <= 78; i++) {
        msgs.add({
          'id': i,
          'from_id': 'b1',
          'from_alias': '운영봇',
          'to_id': 'me1',
          'room_id': 'grp:ops',
          'text': '후속 로그 #$i — 계속 모니터링 중입니다.',
          'sent_at': now.subtract(Duration(minutes: 8)).toIso8601String(),
          'delivered': 1,
        });
      }
      msgs.add({
        'id': 79,
        'from_id': 'me1',
        'from_alias': 'CEO',
        'to_id': 'b2',
        'room_id': 'grp:ops',
        'text': '세 번째 미응답 요청 #79',
        'sent_at': now.subtract(const Duration(minutes: 4)).toIso8601String(),
        'delivered': 1,
      });
      for (var i = 80; i <= 90; i++) {
        msgs.add({
          'id': i,
          'from_id': 'b1',
          'from_alias': '운영봇',
          'to_id': 'me1',
          'room_id': 'grp:ops',
          'text': '최신 로그 #$i',
          'sent_at': now.subtract(const Duration(minutes: 1)).toIso8601String(),
          'delivered': 1,
        });
      }
      return msgs;
    }

    testWidgets(
      'auto-jumps ONCE to oldest unanswered message on open and cycles 1/3 -> 2/3 -> 3/3 -> 1/3 on chip tap',
      (tester) async {
        final fake = _UnansweredFakeHub(
          messages: buildLongRoomWithThreeUnanswered(),
        );
        final controller = await _createController(fake, language: AppLanguage.ko);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'grp:ops'),
          ),
        );
        await tester.pumpAndSettle();

        // Chip is visible with tabular figures & initial (1/3) counter.
        final chipFinder = find.byKey(const Key('chat-unanswered-jump-chip'));
        expect(chipFinder, findsOneWidget);
        expect(tester.getSize(chipFinder).height, greaterThanOrEqualTo(48.0));
        expect(find.text('⏳ 봇 답장 대기 3건 · 이동 (1/3)'), findsOneWidget);

        final labelText = tester.widget<Text>(
          find.byKey(const Key('chat-unanswered-jump-label')),
        );
        expect(
          labelText.style?.fontFeatures,
          contains(const FontFeature.tabularFigures()),
        );

        // Oldest unanswered message (#51) is mounted & highlighted, not bottom (#90).
        final msg51Finder = find.byKey(const ValueKey('msg-bubble-51'));
        expect(msg51Finder, findsOneWidget);
        expect(find.byKey(const ValueKey('msg-bubble-90')), findsNothing);
        final bubble51 = tester.widget<AnimatedContainer>(msg51Finder);
        expect(
          (bubble51.decoration! as BoxDecoration).border,
          Border.all(color: AppColors.lightTeal, width: 1.8),
        );

        // Tap 1 -> jumps to second unanswered (#66) and updates label to (2/3).
        await tester.tap(chipFinder);
        await tester.pumpAndSettle();
        expect(find.text('⏳ 봇 답장 대기 3건 · 이동 (2/3)'), findsOneWidget);
        final msg66Finder = find.byKey(const ValueKey('msg-bubble-66'));
        expect(msg66Finder, findsOneWidget);
        final bubble66 = tester.widget<AnimatedContainer>(msg66Finder);
        expect(
          (bubble66.decoration! as BoxDecoration).border,
          Border.all(color: AppColors.lightTeal, width: 1.8),
        );

        // Tap 2 -> jumps to third unanswered (#79) and updates label to (3/3).
        await tester.tap(chipFinder);
        await tester.pumpAndSettle();
        expect(find.text('⏳ 봇 답장 대기 3건 · 이동 (3/3)'), findsOneWidget);
        final msg79Finder = find.byKey(const ValueKey('msg-bubble-79'));
        expect(msg79Finder, findsOneWidget);
        final bubble79 = tester.widget<AnimatedContainer>(msg79Finder);
        expect(
          (bubble79.decoration! as BoxDecoration).border,
          Border.all(color: AppColors.lightTeal, width: 1.8),
        );

        // Tap 3 -> wraps back to oldest unanswered (#51) and updates label to (1/3).
        await tester.tap(chipFinder);
        await tester.pumpAndSettle();
        expect(find.text('⏳ 봇 답장 대기 3건 · 이동 (1/3)'), findsOneWidget);
        expect(find.byKey(const ValueKey('msg-bubble-51')), findsOneWidget);

        // Highlight timer clears cleanly after 1.2s.
        await tester.pump(const Duration(milliseconds: 1300));
        await tester.pumpAndSettle();
        final cleared51 = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('msg-bubble-51')),
        );
        expect((cleared51.decoration! as BoxDecoration).border, isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'does NOT override explicit setPendingJumpMessage on open, while still letting user tap chip to jump to unanswered',
      (tester) async {
        final fake = _UnansweredFakeHub(
          messages: buildLongRoomWithThreeUnanswered(),
        );
        final controller = await _createController(fake, language: AppLanguage.en);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        // Explicit jump (e.g. Board -> Chat / Search / Bookmark) to msg #15.
        controller.setPendingJumpMessage('grp:ops', 15);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'grp:ops'),
          ),
        );
        await tester.pumpAndSettle();

        // Explicit jump won: landed on #15 with highlight, NOT #51.
        expect(controller.takePendingJumpMessageId('grp:ops'), isNull);
        final msg15Finder = find.byKey(const ValueKey('msg-bubble-15'));
        expect(msg15Finder, findsOneWidget);
        expect(find.byKey(const ValueKey('msg-bubble-51')), findsNothing);
        final bubble15 = tester.widget<AnimatedContainer>(msg15Finder);
        expect(
          (bubble15.decoration! as BoxDecoration).border,
          Border.all(color: AppColors.teal, width: 1.8),
        );

        // Jump chip is still shown in EN and first tap jumps to oldest unanswered (#51).
        final chipFinder = find.byKey(const Key('chat-unanswered-jump-chip'));
        expect(chipFinder, findsOneWidget);
        expect(find.text('⏳ Awaiting bot (3) · Jump (1/3)'), findsOneWidget);

        await tester.tap(chipFinder);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('msg-bubble-51')), findsOneWidget);
        expect(find.text('⏳ Awaiting bot (3) · Jump (1/3)'), findsOneWidget);

        // Next tap advances to #66 (2/3).
        await tester.tap(chipFinder);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('msg-bubble-66')), findsOneWidget);
        expect(find.text('⏳ Awaiting bot (3) · Jump (2/3)'), findsOneWidget);

        await tester.pump(const Duration(milliseconds: 1300));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'physical 360x640 @ 1.3x zero-overflow, >= 48dp touch target, Semantics, and WCAG AA >= 4.5:1 contrast in BOTH light and dark themes',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final overflowErrors = <String>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          final msg = details.exceptionAsString();
          if (msg.contains('overflowed') ||
              msg.contains('RenderFlex') ||
              msg.contains('hasSize') ||
              msg.contains('unbounded')) {
            overflowErrors.add(msg);
          }
          prevOnError?.call(details);
        };
        addTearDown(() => FlutterError.onError = prevOnError);

        final now = DateTime.now().toUtc();
        final msgs = [
          {
            'id': 1,
            'from_id': 'me1',
            'from_alias': 'CEO',
            'to_id': 'b1',
            'room_id': 'direct:b1',
            'text': '첫 번째 미응답 메시지입니다.',
            'sent_at': now.subtract(const Duration(minutes: 15)).toIso8601String(),
            'delivered': 1,
          },
          {
            'id': 2,
            'from_id': 'me1',
            'from_alias': 'CEO',
            'to_id': 'b1',
            'room_id': 'direct:b1',
            'text': '두 번째 미응답 메시지입니다.',
            'sent_at': now.subtract(const Duration(minutes: 6)).toIso8601String(),
            'delivered': 1,
          },
        ];

        for (final entry in [
          (
            name: 'light-ko',
            theme: buildLightTheme(),
            lang: AppLanguage.ko,
            chipBg: const Color(0xFFFFFBEB),
            expectedText: '⏳ 봇 답장 대기 2건 · 이동 (1/2)',
          ),
          (
            name: 'dark-en',
            theme: buildDarkTheme(),
            lang: AppLanguage.en,
            chipBg: const Color(0xFF2B2110),
            expectedText: '⏳ Awaiting bot (2) · Jump (1/2)',
          ),
        ]) {
          final fake = _UnansweredFakeHub(messages: msgs);
          final controller = await _createController(fake, language: entry.lang);

          await tester.pumpWidget(
            MaterialApp(
              theme: entry.theme,
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(
                  ctx,
                ).copyWith(textScaler: const TextScaler.linear(1.3)),
                child: child!,
              ),
              home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
            ),
          );
          await tester.pumpAndSettle();

          final chipFinder = find.byKey(const Key('chat-unanswered-jump-chip'));
          expect(chipFinder, findsOneWidget, reason: entry.name);
          expect(find.text(entry.expectedText), findsOneWidget, reason: entry.name);

          final chipSize = tester.getSize(chipFinder);
          expect(
            chipSize.height,
            greaterThanOrEqualTo(48.0),
            reason: '${entry.name} chip touch height >= 48dp',
          );

          final labelWidget = tester.widget<Text>(
            find.byKey(const Key('chat-unanswered-jump-label')),
          );
          expect(
            _contrastRatio(labelWidget.style!.color!, entry.chipBg),
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} chip label WCAG AA >= 4.5:1',
          );

          final iconWidget = tester.widget<Icon>(
            find.descendant(of: chipFinder, matching: find.byType(Icon)),
          );
          expect(
            _contrastRatio(iconWidget.color!, entry.chipBg),
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} chip icon WCAG AA >= 4.5:1',
          );

          final semantics = tester.getSemantics(chipFinder);
          expect(semantics.label, contains(entry.expectedText));

          // Tap chip at 360x640 @ 1.3x -> cycles cleanly with zero overflow.
          await tester.tap(chipFinder);
          await tester.pumpAndSettle();

          await tester.pump(const Duration(milliseconds: 1300));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          controller.dispose();
          addTearDown(fake.dispose);
        }

        expect(
          overflowErrors,
          isEmpty,
          reason:
              'Expected zero overflows/constraint errors at physical 360x640 @ 1.3x in light & dark: $overflowErrors',
        );
      },
    );
  });
}
