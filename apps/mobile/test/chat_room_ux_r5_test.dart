import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _R5FakeHub {
  _R5FakeHub({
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
               'text': '첫 번째 운영 점검 완료했습니다.',
               'sent_at': '2026-12-09T01:05:00Z',
               'delivered': 1,
             },
             {
               'id': 2,
               'from_id': 'me1',
               'from_alias': 'CEO',
               'to_id': 'b1',
               'room_id': 'direct:b1',
               'text': '수고했습니다. 다음 단계 진행하세요.',
               'sent_at': '2026-12-09T01:12:00Z',
               'delivered': 1,
             },
           ],
       rooms =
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
  _R5FakeHub fake, {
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

  group('Issue #53 — formatRoomTranscriptMarkdown pure static helper', () {
    test(
      'formats messages chronologically with exact Markdown structure, attachments, and fallbacks',
      () {
        final msgs = <ChatMessage>[
          const ChatMessage(
            id: 20,
            fromId: 'me1',
            toId: 'b1',
            fromAlias: 'CEO',
            text: '배포 승인합니다.',
            sentAt: '2026-12-09T09:15:00Z',
          ),
          const ChatMessage(
            id: 10,
            fromId: 'b1',
            toId: 'me1',
            fromDisplayName: '운영봇',
            text: '릴리즈 체크리스트 완료했습니다.',
            sentAt: '2026-12-09T09:05:00Z',
            attachments: [
              MessageAttachment(
                id: 'att-1',
                name: 'release-notes.md',
                size: 1024,
                mime: 'text/markdown',
              ),
            ],
          ),
          const ChatMessage(
            id: 30,
            fromId: 'b2',
            toId: 'me1',
            fromAlias: '리서치봇',
            text: '   ',
            sentAt: 'invalid-ts',
          ),
        ];

        final md = ChatRoomScreen.formatRoomTranscriptMarkdown(
          roomTitle: '운영 점검 그룹방',
          messages: msgs,
          senderLabelResolver: (m) => m.fromId == 'me1' ? '나' : m.senderLabel,
          emptyBodyPlaceholder: '(내용 없음)',
          useLocalTime: false,
        );

        expect(
          md,
          '# 운영 점검 그룹방\n\n'
          '**운영봇** (09:05):\n'
          '릴리즈 체크리스트 완료했습니다.\n'
          '📎 release-notes.md\n\n'
          '**나** (09:15):\n'
          '배포 승인합니다.\n\n'
          '**리서치봇** (--:--):\n'
          '(내용 없음)\n',
        );
      },
    );

    test('handles empty messages list cleanly', () {
      final md = ChatRoomScreen.formatRoomTranscriptMarkdown(
        roomTitle: 'Empty Room',
        messages: const [],
      );
      expect(md, '# Empty Room\n');
    });
  });

  group('Issue #53 — Per-Room Goal / Pinned Note Banner', () {
    testWidgets(
      'persists per-room goal in SharedPreferences, collapses/expands on tap, edits/clears via dialog, dismisses, and reloads cleanly on didUpdateWidget room switch',
      (tester) async {
        final fake = _R5FakeHub(
          messages: [
            {
              'id': 1,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '1:1 메시지',
              'sent_at': '2026-12-09T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 2,
              'from_id': 'b2',
              'from_alias': '리서치봇',
              'to_id': 'me1',
              'room_id': 'grp:ops',
              'text': '그룹방 메시지',
              'sent_at': '2026-12-09T02:00:00Z',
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
        final roomNotifier = ValueNotifier<String>('direct:b1');
        addTearDown(roomNotifier.dispose);

        // Pre-seed a goal for the second room so room-switch reload is verified.
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'peers_bridge.roomGoal.$hubId.grp:ops',
          '그룹방 고정 목표: v0.8 릴리즈 전 장애 0건 유지',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ValueListenableBuilder<String>(
              valueListenable: roomNotifier,
              builder: (_, roomId, _) =>
                  ChatRoomScreen(controller: controller, roomId: roomId),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Initially no goal for direct:b1 -> banner hidden.
        expect(
          find.byKey(const ValueKey('chat-room-goal-banner')),
          findsNothing,
        );

        // Open overflow menu and tap Room Goal action.
        await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-room-goal-action')),
          findsOneWidget,
        );
        expect(find.text('방 목표 / 고정 메모'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('chat-room-goal-action')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-room-goal-dialog')),
          findsOneWidget,
        );

        const longGoal =
            '이번 주 배포 목표: 모바일 채팅 UX 라운드 5 완료\n'
            '체크포인트 1: Room Goal 배너 영구 저장\n'
            '체크포인트 2: Markdown 대화록 복사 검증';
        await tester.enterText(
          find.byKey(const ValueKey('chat-room-goal-input')),
          longGoal,
        );
        await tester.tap(find.byKey(const ValueKey('chat-room-goal-save-btn')));
        await tester.pumpAndSettle();

        // Banner appears under AppBar and persists in SharedPreferences.
        expect(
          find.byKey(const ValueKey('chat-room-goal-banner')),
          findsOneWidget,
        );
        expect(
          prefs.getString('peers_bridge.roomGoal.$hubId.direct:b1'),
          longGoal,
        );

        // Collapsed by default (maxLines: 2).
        Text goalTextWidget = tester.widget<Text>(
          find.byKey(const ValueKey('chat-room-goal-text')),
        );
        expect(goalTextWidget.maxLines, 2);

        // Tap banner body -> expands (maxLines: null).
        await tester.tap(find.byKey(const ValueKey('chat-room-goal-toggle')));
        await tester.pumpAndSettle();
        goalTextWidget = tester.widget<Text>(
          find.byKey(const ValueKey('chat-room-goal-text')),
        );
        expect(goalTextWidget.maxLines, isNull);

        // Tap again -> collapses back to maxLines: 2.
        await tester.tap(find.byKey(const ValueKey('chat-room-goal-toggle')));
        await tester.pumpAndSettle();
        goalTextWidget = tester.widget<Text>(
          find.byKey(const ValueKey('chat-room-goal-text')),
        );
        expect(goalTextWidget.maxLines, 2);

        // Edit & Dismiss buttons are >= 48x48dp and have Tooltip.
        final editBtn = find.byKey(const ValueKey('chat-room-goal-edit-btn'));
        final dismissBtn = find.byKey(
          const ValueKey('chat-room-goal-dismiss-btn'),
        );
        expect(tester.getSize(editBtn).width, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(editBtn).height, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(dismissBtn).width, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(dismissBtn).height, greaterThanOrEqualTo(48.0));
        expect(
          find.descendant(of: editBtn, matching: find.byType(Tooltip)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: dismissBtn, matching: find.byType(Tooltip)),
          findsOneWidget,
        );

        // Dismiss banner -> hidden for current room session, still stored in prefs.
        await tester.tap(dismissBtn);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-room-goal-banner')),
          findsNothing,
        );
        expect(
          prefs.getString('peers_bridge.roomGoal.$hubId.direct:b1'),
          longGoal,
        );

        // Switch room via didUpdateWidget -> resets dismissal & loads grp:ops goal cleanly!
        roomNotifier.value = 'grp:ops';
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-room-goal-banner')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('chat-room-goal-banner')),
            matching: find.text('그룹방 고정 목표: v0.8 릴리즈 전 장애 0건 유지'),
          ),
          findsOneWidget,
        );

        // Switch back to direct:b1 -> reloads direct:b1 goal cleanly (dismiss reset).
        roomNotifier.value = 'direct:b1';
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-room-goal-banner')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('chat-room-goal-banner')),
            matching: find.text(longGoal),
          ),
          findsOneWidget,
        );

        // Tap Edit button on banner -> Clear removes banner and deletes key from prefs.
        await tester.tap(editBtn);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-room-goal-dialog')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey('chat-room-goal-clear-btn')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('chat-room-goal-banner')),
          findsNothing,
        );
        expect(
          prefs.getString('peers_bridge.roomGoal.$hubId.direct:b1'),
          isNull,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('Issue #53 — Copy Room Transcript (Markdown)', () {
    testWidgets(
      'copies chronological Markdown transcript to clipboard with SnackBar confirmation (KO & EN)',
      (tester) async {
        String? copiedClipboardText;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (MethodCall call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>;
              copiedClipboardText = args['text'] as String?;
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

        final fake = _R5FakeHub();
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

        await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-copy-transcript-action')),
          findsOneWidget,
        );
        expect(find.text('Copy Transcript'), findsOneWidget);
        expect(find.text('Room Goal'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('chat-copy-transcript-action')),
        );
        await tester.pumpAndSettle();

        final t1 = DateFormat('HH:mm')
            .format(DateTime.parse('2026-12-09T01:05:00Z').toLocal());
        final t2 = DateFormat('HH:mm')
            .format(DateTime.parse('2026-12-09T01:12:00Z').toLocal());
        expect(
          copiedClipboardText,
          '# 운영봇\n\n'
          '**운영봇** ($t1):\n'
          '첫 번째 운영 점검 완료했습니다.\n\n'
          '**Me** ($t2):\n'
          '수고했습니다. 다음 단계 진행하세요.\n',
        );
        expect(find.byType(SnackBar), findsOneWidget);
        expect(find.textContaining('Copied room transcript'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group(
    'A11y, WCAG AA Contrast & Physical 360x640 @ TextScaler 1.3 Zero-Overflow',
    () {
      testWidgets(
        'zero overflow, >= 48x48dp targets, and WCAG AA >= 4.5:1 contrast across Room Goal banner (collapsed/expanded), Room Goal dialog, and overflow menu in BOTH light & dark themes at physical 360x640 @ 1.3x',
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

          const goalText =
              '긴 방 목표 텍스트 테스트: 360x640 1.3배 글꼴 환경에서도 라이트/다크 모드 모두 오버플로우 없이 표시되어야 하며 탭하여 펼치기와 접기가 동작합니다.';

          for (final entry in [
            (
              name: 'light',
              theme: buildLightTheme(),
              bannerBg: const Color(0xFFF0FDFA),
              dialogBg: AppColors.lightCard,
              saveBtnBg: AppColors.chatUnreadLight,
            ),
            (
              name: 'dark',
              theme: buildDarkTheme(),
              bannerBg: AppColors.primaryBg,
              dialogBg: AppColors.darkPanel,
              saveBtnBg: AppColors.teal,
            ),
          ]) {
            final fake = _R5FakeHub();
            final controller = await _createController(fake);
            final hubId = controller.activeHub!.id;
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString(
              'peers_bridge.roomGoal.$hubId.direct:b1',
              goalText,
            );

            await tester.pumpWidget(
              MaterialApp(
                theme: entry.theme,
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(
                    ctx,
                  ).copyWith(textScaler: const TextScaler.linear(1.3)),
                  child: child!,
                ),
                home: ChatRoomScreen(
                  controller: controller,
                  roomId: 'direct:b1',
                ),
              ),
            );
            await tester.pumpAndSettle();

            // 1) Verify Room Goal banner collapsed & expanded at 360x640 @ 1.3x.
            final banner = find.byKey(const ValueKey('chat-room-goal-banner'));
            expect(banner, findsOneWidget);

            final goalBodyText = tester.widget<Text>(
              find.byKey(const ValueKey('chat-room-goal-text')),
            );
            expect(
              _contrastRatio(goalBodyText.style!.color!, entry.bannerBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} room goal body contrast',
            );

            final headerText = tester.widget<Text>(
              find.descendant(of: banner, matching: find.text('방 목표')),
            );
            expect(
              _contrastRatio(headerText.style!.color!, entry.bannerBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} room goal header contrast',
            );

            final editBtn = find.byKey(
              const ValueKey('chat-room-goal-edit-btn'),
            );
            final dismissBtn = find.byKey(
              const ValueKey('chat-room-goal-dismiss-btn'),
            );
            expect(tester.getSize(editBtn).width, greaterThanOrEqualTo(48.0));
            expect(tester.getSize(editBtn).height, greaterThanOrEqualTo(48.0));
            expect(
              tester.getSize(dismissBtn).width,
              greaterThanOrEqualTo(48.0),
            );
            expect(
              tester.getSize(dismissBtn).height,
              greaterThanOrEqualTo(48.0),
            );

            final editIcon = tester.widget<Icon>(
              find.descendant(of: editBtn, matching: find.byType(Icon)),
            );
            expect(
              _contrastRatio(editIcon.color!, entry.bannerBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} room goal edit icon contrast',
            );

            // Expand banner at 360x640 @ 1.3x -> zero overflow.
            await tester.tap(
              find.byKey(const ValueKey('chat-room-goal-toggle')),
            );
            await tester.pumpAndSettle();

            // 2) Open Room Goal dialog from banner Edit button -> verify >=48dp & WCAG AA.
            await tester.tap(editBtn);
            await tester.pumpAndSettle();
            expect(
              find.byKey(const ValueKey('chat-room-goal-dialog')),
              findsOneWidget,
            );

            final cancelBtn = find.byKey(
              const ValueKey('chat-room-goal-cancel-btn'),
            );
            final clearBtn = find.byKey(
              const ValueKey('chat-room-goal-clear-btn'),
            );
            final saveBtn = find.byKey(
              const ValueKey('chat-room-goal-save-btn'),
            );
            for (final btn in [cancelBtn, clearBtn, saveBtn]) {
              expect(tester.getSize(btn).width, greaterThanOrEqualTo(48.0));
              expect(tester.getSize(btn).height, greaterThanOrEqualTo(48.0));
            }

            final cancelFg = tester
                .widget<TextButton>(cancelBtn)
                .style!
                .foregroundColor!
                .resolve({})!;
            expect(
              _contrastRatio(cancelFg, entry.dialogBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} dialog cancel contrast',
            );
            final clearFg = tester
                .widget<TextButton>(clearBtn)
                .style!
                .foregroundColor!
                .resolve({})!;
            expect(
              _contrastRatio(clearFg, entry.dialogBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} dialog clear contrast',
            );
            final saveFg = tester
                .widget<FilledButton>(saveBtn)
                .style!
                .foregroundColor!
                .resolve({})!;
            expect(
              _contrastRatio(saveFg, entry.saveBtnBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} dialog save contrast',
            );

            await tester.tap(cancelBtn);
            await tester.pumpAndSettle();

            // 3) Open overflow menu at 360x640 @ 1.3x -> verify both actions render cleanly.
            await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
            await tester.pumpAndSettle();
            expect(
              find.byKey(const ValueKey('chat-room-goal-action')),
              findsOneWidget,
            );
            expect(
              find.byKey(const ValueKey('chat-copy-transcript-action')),
              findsOneWidget,
            );
            await tester.tap(
              find.byKey(const ValueKey('chat-copy-transcript-action')),
            );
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
                'Expected zero overflows/constraint errors at physical 360x640 @ 1.3x in light & dark: $overflowErrors',
          );
        },
      );
    },
  );
}
