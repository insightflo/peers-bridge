import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/notification_service.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

void main() {
  test('HubSnapshot resolves Korean agent names from host agents[]', () {
    final snap = HubSnapshot.fromJson({
      'peers': [
        {
          'id': 'rl2wcxi2',
          'alias': 'OpenBot-Mac',
          'role': 'peer',
          'kind': 'openbot-host',
          'status': 'online',
          'agents': [
            {'id': 'main', 'name': '운영봇'},
            {'id': 'e7d1e4c4-24fc-45a0-8bdf-f7a318b1211e', 'name': '리서처'},
          ],
        },
        {
          'id': 'krru4prd',
          'alias': 'OpenBot-Mac-Rep',
          'role': 'openbot',
          'kind': 'openbot',
          'status': 'online',
          'host_id': 'rl2wcxi2',
          'agent_id': 'main',
        },
        {
          'id': 'mgjqq5rv',
          'alias': 'OpenBot-Mac-agent-e7d1e4c4-24fc-45a0-8bdf-f7a318b1211e',
          'role': 'openbot',
          'kind': 'openbot',
          'status': 'online',
          'host_id': 'rl2wcxi2',
          'agent_id': 'e7d1e4c4-24fc-45a0-8bdf-f7a318b1211e',
        },
      ],
      'recent_messages': [],
      'rooms': [],
      'tasks': [],
      'task_counts': {},
    });

    final byId = {for (final p in snap.peers) p.id: p};
    expect(byId['krru4prd']?.label, '운영봇');
    expect(byId['mgjqq5rv']?.label, '리서처');
  });

  testWidgets(
      'Unnamed group room resolves member Korean names and ChatRoomScreen uses Signal Hub palette',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final mockClient = MockClient((req) async {
      final path = req.url.path;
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
                'id': 'host-win',
                'alias': 'OpenBot-Windows',
                'role': 'openbot',
                'kind': 'openbot-host',
                'status': 'online',
                'agents': [
                  {'id': 'main', 'name': '윈도우봇'},
                ],
              },
              {
                'id': 'host-a1',
                'alias': 'OpenBot-Cloud',
                'role': 'openbot',
                'kind': 'openbot-host',
                'status': 'online',
                'agents': [
                  {'id': 'main', 'name': '클라우드봇'},
                ],
              },
              {
                'id': 'host-in',
                'alias': 'OpenBot-Linux',
                'role': 'openbot',
                'kind': 'openbot-host',
                'status': 'online',
                'agents': [
                  {'id': 'main', 'name': '리눅스봇'},
                ],
              },
              {
                'id': 'p-mac',
                'alias': 'OpenBot-Mac-Rep',
                'role': 'openbot',
                'kind': 'openbot',
                'status': 'online',
                'host_id': 'host-mac',
                'agent_id': 'main',
              },
              {
                'id': 'p-win',
                'alias': 'OpenBot-Windows-Rep',
                'role': 'openbot',
                'kind': 'openbot',
                'status': 'online',
                'host_id': 'host-win',
                'agent_id': 'main',
              },
              {
                'id': 'p-a1',
                'alias': 'OpenBot-Cloud-Rep',
                'role': 'openbot',
                'kind': 'openbot',
                'status': 'online',
                'host_id': 'host-a1',
                'agent_id': 'main',
              },
              {
                'id': 'p-in',
                'alias': 'OpenBot-Linux-Rep',
                'role': 'openbot',
                'kind': 'openbot',
                'status': 'online',
                'host_id': 'host-in',
                'agent_id': 'main',
              },
              {
                'id': 'p-researcher',
                'alias': 'OpenBot-Mac-agent-a2',
                'role': 'openbot',
                'kind': 'openbot',
                'status': 'online',
                'host_id': 'host-mac',
                'agent_id': 'a2',
              },
            ],
            'rooms': [
              {
                'id': 'grp:mx90x5nz',
                'name': '',
                'members': [
                  'p-win',
                  'p-a1',
                  'p-in',
                  'p-mac',
                  'p-researcher',
                  'stale-removed-id',
                ],
              },
            ],
            'recent_messages': [
              {
                'id': 10,
                'from_id': 'p-mac',
                'to_id': 'me1',
                'from_alias': 'OpenBot-Mac-Rep',
                'text': '신규 배포 준비 완료했습니다.',
                'sent_at': '2026-12-05T13:00:00Z',
                'room_id': 'grp:mx90x5nz',
              },
              {
                'id': 11,
                'from_id': 'me1',
                'to_id': 'p-mac',
                'from_alias': 'CEO',
                'text': '좋아 진행해줘',
                'sent_at': '2026-12-05T13:01:00Z',
                'room_id': 'grp:mx90x5nz',
              },
            ],
            'tasks': [],
            'task_counts': {},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/messages')) {
        return http.Response(
          jsonEncode({'messages': [], 'has_more': false}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 200);
    });

    final controller = HubController(
      enableNotifications: false,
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

    // Unnamed group room uses resolved Korean member names and ignores stale IDs.
    expect(controller.roomTitle('grp:mx90x5nz'), '윈도우봇, 클라우드봇, 리눅스봇 외 2명');
    expect(controller.roomMemberCount('grp:mx90x5nz'), 5);
    expect(controller.roomTitle('direct:p-mac'), '운영봇');
    expect(controller.roomTitle('direct:p-researcher'), '리서처');

    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: ChatRoomScreen(
          controller: controller,
          roomId: 'grp:mx90x5nz',
        ),
      ),
    );
    await tester.pumpAndSettle();

    // AppBar shows resolved Korean room title, never raw grp:mx90x5nz.
    expect(find.text('윈도우봇, 클라우드봇, 리눅스봇 외 2명'), findsOneWidget);
    expect(find.text('grp:mx90x5nz'), findsNothing);
    // Peer message sender & member strip render resolved Korean name instead of OpenBot-Mac-Rep.
    expect(find.text('운영봇'), findsAtLeastNWidgets(1));
    expect(find.text('OpenBot-Mac-Rep'), findsNothing);
    // Both peer and self messages render cleanly.
    expect(find.text('신규 배포 준비 완료했습니다.'), findsOneWidget);
    expect(find.text('좋아 진행해줘'), findsOneWidget);

    // Verify self bubble uses Signal Hub teal instead of Kakao yellow.
    final myBubbleContainer = tester.widget<Container>(
      find.ancestor(
        of: find.text('좋아 진행해줘'),
        matching: find.byWidgetPredicate(
          (w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).color == AppColors.myBubbleDark,
        ),
      ),
    );
    expect(
      (myBubbleContainer.decoration as BoxDecoration).color,
      AppColors.myBubbleDark,
    );

    controller.dispose();
  });

  test('extractMessageChoices parses Korean and English choice blocks', () {
    final parsed = extractMessageChoices(
      '배포 방식을 골라주세요.\n\n[선택지]\n1. 지금 바로 배포\n2. 테스트 후 배포',
    );
    expect(parsed.bodyText, '배포 방식을 골라주세요.');
    expect(parsed.choices, ['지금 바로 배포', '테스트 후 배포']);

    final plain = extractMessageChoices('일반 메시지입니다.');
    expect(plain.choices, isEmpty);
  });

  testWidgets(
      'Read receipts, fan-out collapse, read-ack POST, typing indicators, and quick choices work end-to-end',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final now = DateTime.now().toUtc();
    final tMsg = now.subtract(const Duration(seconds: 25)).toIso8601String();
    final tFanout1 = now.subtract(const Duration(seconds: 20)).toIso8601String();
    final tFanout2 = now.subtract(const Duration(seconds: 19)).toIso8601String();
    final tFanout3 = now.subtract(const Duration(seconds: 18)).toIso8601String();

    final readAckIds = <int>[];
    final sentPayloads = <Map<String, dynamic>>[];

    final mockClient = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/messages/read')) {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        readAckIds.addAll((body['ids'] as List).cast<int>());
        return http.Response(jsonEncode({'ok': true}), 200);
      }
      if (path.endsWith('/api/messages') && req.method == 'POST') {
        sentPayloads.add(jsonDecode(req.body) as Map<String, dynamic>);
        return http.Response(jsonEncode({'ok': true, 'id': 99}), 201);
      }
      if (path.endsWith('/api/snapshot')) {
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
              {
                'id': 'host-mac',
                'alias': 'OpenBot-Mac',
                'role': 'peer',
                'kind': 'openbot-host',
                'status': 'online',
                'agents': [
                  {
                    'id': 'main',
                    'name': '운영봇',
                    'activity': 'working',
                    'activity_detail': 'APK 빌드 로그 분석 중…',
                    'activity_updated_at': tMsg,
                  },
                ],
              },
              {
                'id': 'p-mac',
                'alias': 'OpenBot-Mac-Rep',
                'role': 'openbot',
                'kind': 'openbot',
                'status': 'online',
                'host_id': 'host-mac',
                'agent_id': 'main',
              },
              {
                'id': 'p-win',
                'alias': '윈도우봇',
                'role': 'openbot',
                'kind': 'openbot',
                'status': 'online',
              },
              {
                'id': 'p-a1',
                'alias': '클라우드봇',
                'role': 'openbot',
                'kind': 'openbot',
                'status': 'online',
              },
            ],
            'rooms': [
              {
                'id': 'grp:team1',
                'name': '릴리즈팀',
                'members': ['p-mac', 'p-win', 'p-a1'],
              },
            ],
            'recent_messages': [
              // Incoming unread bot message with quick choices and server-supplied reply preview
              {
                'id': 50,
                'from_id': 'p-mac',
                'to_id': 'me1',
                'from_alias': 'OpenBot-Mac-Rep',
                'text': '진행할까요?\n\n[선택지]\n- 예, 진행\n- 보류',
                'sent_at': tMsg,
                'delivered': false,
                'room_id': 'grp:team1',
                'reply_to_id': 12,
                'reply_to_from_id': 'me1',
                'reply_to_text': '이전 지시 내용',
              },
              // 3 fan-out messages from "나" within 2s: 1 delivered, 2 undelivered -> unread badge "2"
              {
                'id': 51,
                'from_id': 'me1',
                'to_id': 'p-mac',
                'text': '모두 상태 보고해줘',
                'sent_at': tFanout1,
                'delivered': true,
                'room_id': 'grp:team1',
              },
              {
                'id': 52,
                'from_id': 'me1',
                'to_id': 'p-win',
                'text': '모두 상태 보고해줘',
                'sent_at': tFanout2,
                'delivered': false,
                'room_id': 'grp:team1',
              },
              {
                'id': 53,
                'from_id': 'me1',
                'to_id': 'p-a1',
                'text': '모두 상태 보고해줘',
                'sent_at': tFanout3,
                'delivered': false,
                'room_id': 'grp:team1',
              },
            ],
            'tasks': [],
            'task_counts': {},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/messages')) {
        return http.Response(
          jsonEncode({'messages': [], 'has_more': false}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 200);
    });

    final controller = HubController(
      enableNotifications: false,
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

    // 1) Host agent activity inherited by child peer p-mac.
    expect(controller.peerById('p-mac')?.isWorking, isTrue);
    expect(controller.peerById('p-mac')?.activityDetail, 'APK 빌드 로그 분석 중…');

    // 2) Fan-out messages collapse into 1 bubble with undeliveredCount == 2.
    final timeline = controller.timelineForRoom('grp:team1');
    expect(timeline.length, 2);
    expect(timeline.last.recipients.length, 3);
    expect(timeline.last.undeliveredCount, 2);

    // 3) Typing peers detect working (p-mac) and queued (p-win, p-a1).
    final typing = controller.typingPeersForRoom('grp:team1');
    expect(typing.any((t) => t.peer.id == 'p-mac' && t.phase == 'working'), isTrue);
    expect(typing.any((t) => t.peer.id == 'p-win' && t.phase == 'queued'), isTrue);

    // 4) ChatsTab shows live typing indicator preview for the room.
    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: ChatsTab(controller: controller),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('입력 중…'), findsWidgets);

    // 5) ChatRoomScreen renders unread count '2', typing bubble, server quote fallback, and quick choices.
    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: ChatRoomScreen(controller: controller, roomId: 'grp:team1'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    // Incoming message 50 was acked to POST /api/messages/read.
    expect(readAckIds, contains(50));
    // Fan-out collapsed into a single bubble showing unread count '2'.
    expect(find.text('모두 상태 보고해줘'), findsOneWidget);
    expect(find.byKey(const ValueKey('unread-count-51')), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('unread-count-51'))).data,
      '2',
    );
    // Live work status bar renders host-resolved live activity detail once (no duplicate typing bubble).
    expect(find.textContaining('APK 빌드 로그 분석 중…'), findsOneWidget);
    // Server-supplied quoted reply fallback renders (2.5px blue accent bar +
    // author + single-line quote body) even without msg #12 loaded.
    expect(find.byKey(const ValueKey('msg-quote-jump-50')), findsOneWidget);
    expect(find.text('이전 지시 내용'), findsOneWidget);
    // Quick choice button renders and sends immediately as a reply when tapped.
    expect(find.text('예, 진행'), findsOneWidget);
    await tester.ensureVisible(find.text('예, 진행'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('예, 진행'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(sentPayloads.isNotEmpty, isTrue);
    expect(sentPayloads.last['text'], '예, 진행');
    expect(sentPayloads.last['reply_to_id'], 50);

    // Cleanly unmount typing timers/animations before test ends.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    controller.dispose();
  });

  testWidgets(
    'ChatRoomScreen reveals bottom-right scroll-to-latest button when scrolled up and jumps back to bottom on tap',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final base = DateTime.now().toUtc().subtract(const Duration(minutes: 40));
      final messages = List.generate(30, (i) {
        return {
          'id': 100 + i,
          'from_id': i.isEven ? 'bot1' : 'me1',
          'to_id': i.isEven ? 'me1' : 'bot1',
          'text': '메시지 #$i — 스크롤 테스트용 긴 본문 내용입니다.',
          'sent_at': base.add(Duration(minutes: i)).toIso8601String(),
          'delivered': true,
          'room_id': 'direct:bot1',
        };
      });

      final mock = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/api/snapshot')) {
          return http.Response(
            jsonEncode({
              'peers': [
                {'id': 'me1', 'alias': 'Me', 'role': 'human', 'status': 'online'},
                {'id': 'bot1', 'alias': '테스트봇', 'role': 'openbot', 'status': 'online'},
              ],
              'rooms': [],
              'recent_messages': messages,
              'tasks': [],
              'task_counts': {},
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/messages')) {
          return http.Response(
            jsonEncode({'messages': messages, 'has_more': false}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/stream')) {
          return http.Response(': ok\n\n', 200);
        }
        return http.Response(jsonEncode({'ok': true}), 200);
      });

      final controller = HubController(
        enableNotifications: false,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          httpClient: mock,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'http://127.0.0.1:7899',
        token: '',
        name: 'Test',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatRoomScreen(controller: controller, roomId: 'direct:bot1'),
        ),
      );
      await tester.pumpAndSettle();

      // Initially at the latest message -> scroll-to-bottom button is hidden (opacity 0).
      final opacityFinder = find.ancestor(
        of: find.byKey(const ValueKey('chat-scroll-to-bottom-btn')),
        matching: find.byType(AnimatedOpacity),
      );
      expect(tester.widget<AnimatedOpacity>(opacityFinder).opacity, 0.0);

      // Scroll up away from the bottom.
      await tester.drag(find.byType(ListView), const Offset(0, 600));
      await tester.pumpAndSettle();
      expect(tester.widget<AnimatedOpacity>(opacityFinder).opacity, 1.0);

      // Tap the bottom-right arrow -> jumps back to latest and hides button.
      await tester.tap(find.byKey(const ValueKey('chat-scroll-to-bottom-btn')));
      await tester.pumpAndSettle();
      expect(tester.widget<AnimatedOpacity>(opacityFinder).opacity, 0.0);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'ChatRoomScreen long-press opens partial text selection & copy sheet with SelectableText',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      const fullMessage =
          '첫 번째 줄: 배포 완료\n두 번째 줄: 토큰 abc-123-xyz 만 일부 복사 테스트';
      final messages = [
        {
          'id': 301,
          'from_id': 'bot1',
          'to_id': 'me1',
          'text': fullMessage,
          'sent_at': DateTime.now().toUtc().toIso8601String(),
          'delivered': true,
          'room_id': 'direct:bot1',
        },
      ];

      final mock = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/api/snapshot')) {
          return http.Response(
            jsonEncode({
              'peers': [
                {'id': 'me1', 'alias': 'Me', 'role': 'human', 'status': 'online'},
                {'id': 'bot1', 'alias': '테스트봇', 'role': 'openbot', 'status': 'online'},
              ],
              'rooms': [],
              'recent_messages': messages,
              'tasks': [],
              'task_counts': {},
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/messages')) {
          return http.Response(
            jsonEncode({'messages': messages, 'has_more': false}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response(jsonEncode({'ok': true}), 200);
      });

      final controller = HubController(
        enableNotifications: false,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          httpClient: mock,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'http://127.0.0.1:7899',
        token: '',
        name: 'Test',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatRoomScreen(controller: controller, roomId: 'direct:bot1'),
        ),
      );
      await tester.pumpAndSettle();

      // Long-press the message bubble to open the action sheet.
      await tester.longPress(find.text(fullMessage));
      await tester.pumpAndSettle();

      expect(find.text('전체 복사'), findsOneWidget);
      final partialCopyTile = find.byKey(
        const ValueKey('msg-action-partial-copy'),
      );
      expect(partialCopyTile, findsOneWidget);

      // Tap partial selection & copy action.
      await tester.tap(partialCopyTile);
      await tester.pumpAndSettle();

      final selectableFinder = find.byKey(
        const ValueKey('partial-copy-selectable-text'),
      );
      expect(selectableFinder, findsOneWidget);
      final selectable = tester.widget<SelectableText>(selectableFinder);
      expect(selectable.data, fullMessage);
      expect(selectable.enableInteractiveSelection, isTrue);
      expect(
        find.text('복사할 부분을 길게 누르거나 드래그해서 선택하세요.'),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'ChatRoomScreen Live Work Status Bar shows active bot & host sub-agent work, opens detail sheet, and hides when idle',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final now = DateTime.now().toUtc();
      final startedAt = now.subtract(const Duration(seconds: 84)).toIso8601String();
      var isBusy = true;

      final mock = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/api/snapshot')) {
          return http.Response(
            jsonEncode({
              'peers': [
                {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
                {
                  'id': 'host-mac',
                  'alias': 'OpenBot-Mac',
                  'role': 'peer',
                  'kind': 'openbot-host',
                  'status': 'online',
                  'agents': [
                    {
                      'id': 'main',
                      'name': '운영봇',
                      'activity': isBusy ? 'working' : 'idle',
                      'activity_detail': isBusy ? '배포 스크립트 검증 중…' : '',
                      'activity_updated_at': isBusy ? startedAt : null,
                    },
                    {
                      'id': 'sub-qa',
                      'name': 'QA서브',
                      'activity': isBusy ? 'working' : 'idle',
                      'activity_detail': isBusy ? '통합 테스트 실행 중…' : '',
                      'activity_updated_at': isBusy ? startedAt : null,
                    },
                  ],
                },
                {
                  'id': 'p-mac',
                  'alias': 'OpenBot-Mac-Rep',
                  'role': 'openbot',
                  'kind': 'openbot',
                  'status': 'online',
                  'host_id': 'host-mac',
                  'agent_id': 'main',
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
        if (path.endsWith('/api/messages')) {
          return http.Response(
            jsonEncode({'messages': [], 'has_more': false}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response(jsonEncode({'ok': true}), 200);
      });

      final controller = HubController(
        enableNotifications: false,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          httpClient: mock,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'http://127.0.0.1:7899',
        token: '',
        name: 'Signal Hub',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatRoomScreen(controller: controller, roomId: 'direct:p-mac'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      final barFinder = find.byKey(const ValueKey('chat-work-status-bar'));
      expect(barFinder, findsOneWidget);
      // Must stay a compact strip so it doesn't crowd the chat viewport
      // (redesign: elevated 2-line status + timer + stop pill).
      expect(tester.getSize(barFinder).height, lessThanOrEqualTo(56));
      expect(
        find.descendant(
          of: barFinder,
          matching: find.text('운영봇 작업 중'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: barFinder,
          matching: find.textContaining('배포 스크립트 검증 중…'),
        ),
        findsOneWidget,
      );
      // Host sub-agent QA서브 is counted in the +1 pill.
      expect(
        find.descendant(of: barFinder, matching: find.text('+1')),
        findsOneWidget,
      );

      // Tapping the bar opens the detail sheet listing both primary bot & sub-agent.
      await tester.tap(barFinder);
      await tester.pump(const Duration(milliseconds: 300));

      final sheetFinder = find.byKey(const ValueKey('chat-work-detail-sheet'));
      expect(sheetFinder, findsOneWidget);
      expect(
        find.descendant(of: sheetFinder, matching: find.text('실시간 작업 현황')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheetFinder, matching: find.text('운영봇')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheetFinder, matching: find.text('배포 스크립트 검증 중…')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheetFinder, matching: find.text('QA서브')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheetFinder, matching: find.text('통합 테스트 실행 중…')),
        findsOneWidget,
      );

      // Close bottom sheet and verify bar disappears when all agents become idle.
      Navigator.of(tester.element(sheetFinder)).pop();
      await tester.pump(const Duration(milliseconds: 300));

      isBusy = false;
      await controller.refresh();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const ValueKey('chat-work-status-bar')), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'PeersTab groups bots under host server and supports editing and deleting bots',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      var botAlias = 'cli-host 런타임 리드';
      var botSummary = '초기 요약';
      var botDeleted = false;
      final patchBodies = <Map<String, dynamic>>[];
      final deletedPaths = <String>[];

      final mock = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/api/snapshot')) {
          return http.Response(
            jsonEncode({
              'peers': [
                {
                  'id': 'host-herdr',
                  'alias': 'Herdr-Mac',
                  'role': 'peer',
                  'kind': 'openbot-host',
                  'status': 'online',
                  'agents': [
                    {'id': 'cli-host', 'name': botAlias},
                  ],
                },
                if (!botDeleted)
                  {
                    'id': 'bot-cli-host',
                    'alias': botAlias,
                    'role': 'openbot',
                    'kind': 'openbot',
                    'host_id': 'host-herdr',
                    'agent_id': 'cli-host',
                    'status': 'online',
                    'summary': botSummary,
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
        if (req.method == 'PATCH' && path.endsWith('/api/peers/bot-cli-host')) {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          patchBodies.add(body);
          botAlias = (body['alias'] ?? botAlias).toString();
          botSummary = (body['summary'] ?? botSummary).toString();
          return http.Response(
            jsonEncode({
              'id': 'bot-cli-host',
              'alias': botAlias,
              'summary': botSummary,
              'status': 'online',
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.method == 'DELETE' && path.endsWith('/api/peers/bot-cli-host')) {
          deletedPaths.add(req.url.toString());
          botDeleted = true;
          return http.Response(jsonEncode({'ok': true}), 200);
        }
        if (path.endsWith('/api/stream')) {
          return http.Response(': ok\n\n', 200);
        }
        return http.Response(jsonEncode({'ok': true}), 200);
      });

      final controller = HubController(
        enableNotifications: false,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          httpClient: mock,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'http://127.0.0.1:7899',
        token: '',
        name: 'Test',
      );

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

      // Host server header is displayed with child count.
      expect(find.text('Herdr-Mac (1)'), findsOneWidget);
      expect(find.text('cli-host 런타임 리드'), findsOneWidget);

      // Tap Edit on the bot card, update alias & summary, and save.
      await tester.tap(find.byKey(const ValueKey('peer-edit-bot-cli-host')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('edit-peer-alias-field')),
        'cli-host 핵심 리드',
      );
      await tester.enterText(
        find.byKey(const ValueKey('edit-peer-summary-field')),
        '런타임 운영 리드',
      );
      await tester.tap(find.byKey(const ValueKey('edit-peer-save-btn')));
      await tester.pumpAndSettle();

      expect(patchBodies.length, 1);
      expect(patchBodies.first['alias'], 'cli-host 핵심 리드');
      expect(patchBodies.first['summary'], '런타임 운영 리드');
      expect(find.text('cli-host 핵심 리드'), findsOneWidget);

      // Tap Delete -> confirm -> sends DELETE /api/peers/bot-cli-host?force=1 and removes card.
      await tester.tap(find.byKey(const ValueKey('peer-delete-bot-cli-host')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('peer-delete-confirm-btn')));
      await tester.pumpAndSettle();

      expect(deletedPaths.length, 1);
      expect(deletedPaths.first, contains('force=1'));
      expect(find.byKey(const ValueKey('peer-edit-bot-cli-host')), findsNothing);
      expect(
        find.byKey(const ValueKey('peer-delete-bot-cli-host')),
        findsNothing,
      );
      expect(
        find.byKey(
          const ValueKey('peers-host-agent-register-host-herdr-cli-host'),
        ),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'ChatRoomScreen collapses long messages with View All button opening full-screen viewer',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final longBody = List.generate(
        18,
        (i) => '라인 ${i + 1}: 아주 긴 분석 리포트 본문 내용입니다. 세부 항목을 확인하세요.',
      ).join('\n');
      final now = DateTime.now().millisecondsSinceEpoch;
      final messages = [
        {
          'id': 501,
          'from_id': 'p-mac',
          'from_alias': 'ops-bot',
          'from_display_name': '운영봇',
          'to_id': 'op01',
          'text': '짧은 인사 메시지입니다.',
          'timestamp': now - 60000,
          'delivered': true,
        },
        {
          'id': 502,
          'from_id': 'p-mac',
          'from_alias': 'ops-bot',
          'from_display_name': '운영봇',
          'to_id': 'op01',
          'text': longBody,
          'timestamp': now - 10000,
          'delivered': true,
        },
      ];

      http.StreamedResponse jsonResp(Object data) => http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(data))),
        200,
        headers: const {'content-type': 'application/json; charset=utf-8'},
      );

      final client = MockClient.streaming((req, body) async {
        await body.toBytes();
        if (req.url.path == '/api/snapshot') {
          return jsonResp({
            'peers': [
              {
                'id': 'op01',
                'alias': 'CEO',
                'role': 'human',
                'status': 'online',
              },
              {
                'id': 'p-mac',
                'alias': 'ops-bot',
                'display_name': '운영봇',
                'role': 'openbot',
                'status': 'online',
              },
            ],
            'rooms': const [],
            'recent_messages': messages,
            'tasks': const [],
            'task_counts': const {
              'queued': 0,
              'in_progress': 0,
              'review': 0,
              'done': 0,
            },
            'auto_task_enabled': false,
          });
        }
        if (req.url.path == '/api/messages') {
          return jsonResp({
            'messages': messages,
            'has_more': false,
            'next_before_id': null,
          });
        }
        return jsonResp({'ok': true});
      });

      final controller = HubController(
        enableNotifications: false,
        clientFactory: (profile) => HubApiClient(
          baseUrl: profile.url,
          token: profile.token,
          httpClient: client,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'http://127.0.0.1:7899',
        token: '',
        name: 'Signal Hub',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatRoomScreen(controller: controller, roomId: 'direct:p-mac'),
        ),
      );
      await tester.pumpAndSettle();

      // Short message has no View All row; long message has it.
      expect(find.byKey(const ValueKey('msg-view-all-501')), findsNothing);
      final viewAllFinder = find.byKey(const ValueKey('msg-view-all-502'));
      expect(viewAllFinder, findsOneWidget);
      expect(
        find.descendant(of: viewAllFinder, matching: find.text('전체보기')),
        findsOneWidget,
      );

      // Tapping View All opens full-screen viewer with complete text (line 18).
      await tester.ensureVisible(viewAllFinder);
      await tester.tap(viewAllFinder);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('full-message-viewer')), findsOneWidget);
      expect(
        find.textContaining('라인 18: 아주 긴 분석 리포트'),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'HomeShell navigates to the target ChatRoomScreen or Board tab when a notification is tapped',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'peers_bridge.github_star_state.v1': 'starred',
      });
      final now = DateTime.now().millisecondsSinceEpoch;
      http.StreamedResponse jsonResp(Object data) => http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(data))),
        200,
        headers: const {'content-type': 'application/json; charset=utf-8'},
      );
      final client = MockClient.streaming((req, body) async {
        await body.toBytes();
        if (req.url.path == '/api/snapshot') {
          return jsonResp({
            'peers': [
              {
                'id': 'op01',
                'alias': 'CEO',
                'role': 'human',
                'status': 'online',
              },
              {
                'id': 'p-mac',
                'alias': 'ops-bot',
                'display_name': '운영봇',
                'role': 'openbot',
                'status': 'online',
              },
            ],
            'rooms': const [],
            'recent_messages': [
              {
                'id': 701,
                'from_id': 'p-mac',
                'from_alias': 'ops-bot',
                'from_display_name': '운영봇',
                'to_id': 'op01',
                'text': '알림 탭 이동 테스트 메시지입니다.',
                'timestamp': now - 5000,
                'delivered': false,
              },
            ],
            'tasks': const [],
            'task_counts': const {
              'queued': 0,
              'in_progress': 0,
              'review': 0,
              'done': 0,
            },
            'auto_task_enabled': false,
          });
        }
        if (req.url.path == '/api/messages') {
          return jsonResp({
            'messages': [
              {
                'id': 701,
                'from_id': 'p-mac',
                'from_alias': 'ops-bot',
                'from_display_name': '운영봇',
                'to_id': 'op01',
                'text': '알림 탭 이동 테스트 메시지입니다.',
                'timestamp': now - 5000,
                'delivered': false,
              },
            ],
            'has_more': false,
            'next_before_id': null,
          });
        }
        return jsonResp({'ok': true});
      });

      final controller = HubController(
        enableNotifications: false,
        clientFactory: (profile) => HubApiClient(
          baseUrl: profile.url,
          token: profile.token,
          httpClient: client,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'http://127.0.0.1:7899',
        token: '',
        name: 'Signal Hub',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: HomeShell(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      // Simulate tapping a notification for direct:p-mac.
      NotificationService.instance.dispatchTapForTest('direct:p-mac');
      await tester.pumpAndSettle();

      expect(find.byType(ChatRoomScreen), findsOneWidget);
      expect(find.text('알림 탭 이동 테스트 메시지입니다.'), findsOneWidget);
      expect(controller.currentlyOpenRoomId, 'direct:p-mac');

      // Simulate tapping a review-task notification (/board).
      NotificationService.instance.dispatchTapForTest('/board');
      await tester.pumpAndSettle();

      expect(find.byType(ChatRoomScreen), findsNothing);
      expect(find.text('새 업무'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'ChatRoomScreen opens directly at the newest message and SnackBars support close icon + swipe dismiss',
    (tester) async {
      // Verify global themes enable close icon & horizontal swipe dismissal.
      for (final theme in [buildDarkTheme(), buildLightTheme()]) {
        expect(theme.snackBarTheme.showCloseIcon, isTrue);
        expect(
          theme.snackBarTheme.dismissDirection,
          DismissDirection.horizontal,
        );
      }

      SharedPreferences.setMockInitialValues({});
      final now = DateTime.now().millisecondsSinceEpoch;
      final manyMessages = List.generate(
        35,
        (i) => {
          'id': 800 + i,
          'from_id': i.isEven ? 'p-mac' : 'op01',
          'from_alias': i.isEven ? 'ops-bot' : 'CEO',
          'from_display_name': i.isEven ? '운영봇' : 'CEO',
          'to_id': i.isEven ? 'op01' : 'p-mac',
          'text': '메시지 #$i\n대화 본문 테스트 라인입니다.',
          'timestamp': now - (35 - i) * 30000,
          'delivered': true,
        },
      );

      http.StreamedResponse jsonResp(Object data) => http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(data))),
        200,
        headers: const {'content-type': 'application/json; charset=utf-8'},
      );
      final client = MockClient.streaming((req, body) async {
        await body.toBytes();
        if (req.url.path == '/api/snapshot') {
          return jsonResp({
            'peers': [
              {
                'id': 'op01',
                'alias': 'CEO',
                'role': 'human',
                'status': 'online',
              },
              {
                'id': 'p-mac',
                'alias': 'ops-bot',
                'display_name': '운영봇',
                'role': 'openbot',
                'status': 'online',
              },
            ],
            'rooms': const [],
            'recent_messages': manyMessages,
            'tasks': const [],
            'task_counts': const {
              'queued': 0,
              'in_progress': 0,
              'review': 0,
              'done': 0,
            },
            'auto_task_enabled': false,
          });
        }
        if (req.url.path == '/api/messages') {
          return jsonResp({
            'messages': manyMessages,
            'has_more': false,
            'next_before_id': null,
          });
        }
        return jsonResp({'ok': true});
      });

      final controller = HubController(
        enableNotifications: false,
        clientFactory: (profile) => HubApiClient(
          baseUrl: profile.url,
          token: profile.token,
          httpClient: client,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'http://127.0.0.1:7899',
        token: '',
        name: 'Signal Hub',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatRoomScreen(controller: controller, roomId: 'direct:p-mac'),
        ),
      );
      await tester.pumpAndSettle();

      // The newest message (#34) must be immediately visible without scrolling.
      expect(find.textContaining('메시지 #34'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'Bot-to-bot messages isolate into peer:A:B rooms, never pollute direct/all, and render dialogue in ChatsTab & ChatRoomScreen',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final now = DateTime.now().toUtc();
      final t1 = now.subtract(const Duration(seconds: 60)).toIso8601String();
      final t2 = now.subtract(const Duration(seconds: 40)).toIso8601String();
      final t3 = now.subtract(const Duration(seconds: 20)).toIso8601String();

      final mock = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/api/snapshot')) {
          return http.Response(
            jsonEncode({
              'peers': [
                {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
                {
                  'id': 'p-mac',
                  'alias': 'mac-bot',
                  'display_name': '운영봇',
                  'role': 'openbot',
                  'status': 'online',
                },
                {
                  'id': 'p-pve',
                  'alias': 'pve-bot',
                  'display_name': '서버봇',
                  'role': 'openbot',
                  'status': 'online',
                },
              ],
              'rooms': [],
              'recent_messages': [
                // Human <-> p-mac 1:1 message
                {
                  'id': 901,
                  'from_id': 'p-mac',
                  'to_id': 'me1',
                  'text': '운영자님, 1:1 보고입니다.',
                  'sent_at': t1,
                  'delivered': true,
                },
                // Bot-to-bot message without explicit room_id
                {
                  'id': 902,
                  'from_id': 'p-mac',
                  'to_id': 'p-pve',
                  'text': '서버 디스크 용량 확인해줘',
                  'sent_at': t2,
                  'delivered': true,
                },
                // Reply in reverse order (p-pve -> p-mac) with uncanonicalized peer: room_id
                {
                  'id': 903,
                  'from_id': 'p-pve',
                  'to_id': 'p-mac',
                  'text': '확인 완료, 여유 공간 72%입니다.',
                  'sent_at': t3,
                  'delivered': true,
                  'room_id': 'peer:p-pve:p-mac',
                },
              ],
              'tasks': [],
              'task_counts': {},
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/messages')) {
          final rid = req.url.queryParameters['room_id'] ?? '';
          if (rid == 'direct:p-mac') {
            // Simulate legacy/buggy server returning a leaked bot-to-bot row inside direct:p-mac
            return http.Response(
              jsonEncode({
                'messages': [
                  {
                    'id': 901,
                    'from_id': 'p-mac',
                    'to_id': 'me1',
                    'text': '운영자님, 1:1 보고입니다.',
                    'sent_at': t1,
                    'delivered': true,
                  },
                  {
                    'id': 904,
                    'from_id': 'p-mac',
                    'to_id': 'p-pve',
                    'text': '직접방으로 새면 안 되는 봇끼리 메시지',
                    'sent_at': t3,
                    'delivered': true,
                  },
                ],
                'has_more': false,
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response(
            jsonEncode({'messages': [], 'has_more': false}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response(jsonEncode({'ok': true}), 200);
      });

      final controller = HubController(
        enableNotifications: false,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          httpClient: mock,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'http://127.0.0.1:7899',
        token: '',
        name: 'Signal Hub',
      );

      // Defense-in-depth: even after loading direct:p-mac, leaked bot-to-bot message is reclassified.
      await controller.loadRoomInitial('direct:p-mac');

      // Bot-to-bot messages NEVER appear inside direct:p-mac or all.
      expect(
        controller.messagesForRoom('direct:p-mac').map((m) => m.id).toList(),
        [901],
      );
      expect(controller.messagesForRoom('all'), isEmpty);

      // Canonical peer:p-mac:p-pve room holds all bot-to-bot messages.
      expect(controller.botToBotRooms.length, 1);
      final pairRoom = controller.botToBotRooms.first;
      expect(pairRoom.id, 'peer:p-mac:p-pve');
      expect(pairRoom.peerAId, 'p-mac');
      expect(pairRoom.peerBId, 'p-pve');
      expect(
        controller.messagesForRoom('peer:p-mac:p-pve').map((m) => m.id).toList(),
        [902, 903, 904],
      );
      expect(controller.roomTitle('peer:p-mac:p-pve'), '운영봇 ↔ 서버봇');

      // ChatsTab renders the '봇끼리 대화' section and the pair room row.
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatsTab(controller: controller),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('봇끼리 대화'), findsOneWidget);
      final pairTile = find.byKey(const ValueKey('peer-room-peer:p-mac:p-pve'));
      expect(pairTile, findsOneWidget);
      expect(find.text('운영봇 ↔ 서버봇'), findsOneWidget);

      // Tapping the pair room opens ChatRoomScreen with Bot-to-Bot header, placeholder, and two-sided bot bubbles.
      await tester.tap(pairTile);
      await tester.pumpAndSettle();

      expect(find.byType(ChatRoomScreen), findsOneWidget);
      expect(find.text('🤖 봇끼리 대화'), findsOneWidget);
      expect(find.text('두 봇에게 개입/메시지 보내기…'), findsOneWidget);
      expect(find.text('서버 디스크 용량 확인해줘'), findsOneWidget);
      expect(find.text('확인 완료, 여유 공간 72%입니다.'), findsOneWidget);

      // Peer B bubble uses distinct slate/indigo surface, NOT human Mint-Teal.
      final peerBBubble = tester.widget<Container>(
        find.ancestor(
          of: find.text('확인 완료, 여유 공간 72%입니다.'),
          matching: find.byWidgetPredicate(
            (w) =>
                w is Container &&
                w.decoration is BoxDecoration &&
                (w.decoration as BoxDecoration).color == const Color(0xFF2B2D4A),
          ),
        ),
      );
      expect(
        (peerBBubble.decoration as BoxDecoration).color,
        isNot(AppColors.myBubbleDark),
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    },
  );

  testWidgets(
    'Creating a Bot-to-Bot Group Room sends bot_relay: true, shows 봇 단톡 badge, and collapses bot fan-out',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final createdRoomBodies = <Map<String, dynamic>>[];
      final dynamicRooms = <Map<String, dynamic>>[];
      final now = DateTime.now().toUtc();
      final tFan1 = now.subtract(const Duration(seconds: 10)).toIso8601String();
      final tFan2 = now.subtract(const Duration(seconds: 9)).toIso8601String();

      final mock = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/api/rooms') && req.method == 'POST') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          createdRoomBodies.add(body);
          final created = {
            'id': 'grp:relay1',
            'name': body['name'] ?? '봇 협업방',
            'members': body['members'] ?? ['p-mac', 'p-pve'],
            'bot_relay': body['bot_relay'] == true,
          };
          dynamicRooms
            ..clear()
            ..add(created);
          return http.Response(
            jsonEncode(created),
            201,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/snapshot')) {
          return http.Response(
            jsonEncode({
              'peers': [
                {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
                {
                  'id': 'p-mac',
                  'alias': 'mac-bot',
                  'display_name': '운영봇',
                  'role': 'openbot',
                  'status': 'online',
                },
                {
                  'id': 'p-pve',
                  'alias': 'pve-bot',
                  'display_name': '서버봇',
                  'role': 'openbot',
                  'status': 'online',
                },
              ],
              'rooms': dynamicRooms,
              'recent_messages': [
                if (dynamicRooms.isNotEmpty) ...[
                  {
                    'id': 950,
                    'from_id': 'p-mac',
                    'to_id': 'me1',
                    'text': '서버봇님 배포 준비됐나요?',
                    'sent_at': tFan1,
                    'delivered': true,
                    'room_id': 'grp:relay1',
                  },
                  {
                    'id': 951,
                    'from_id': 'p-mac',
                    'to_id': 'p-pve',
                    'text': '서버봇님 배포 준비됐나요?',
                    'sent_at': tFan2,
                    'delivered': false,
                    'room_id': 'grp:relay1',
                  },
                ],
              ],
              'tasks': [],
              'task_counts': {},
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (path.endsWith('/api/messages')) {
          return http.Response(
            jsonEncode({'messages': [], 'has_more': false}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response(jsonEncode({'ok': true}), 200);
      });

      final controller = HubController(
        enableNotifications: false,
        clientFactory: (p) => HubApiClient(
          baseUrl: p.url,
          token: p.token,
          httpClient: mock,
        ),
      );
      await controller.init();
      await controller.addAndActivateHub(
        url: 'http://127.0.0.1:7899',
        token: '',
        name: 'Signal Hub',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => ChatsTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open "새 그룹방" bottom sheet.
      await tester.tap(find.text('새 그룹방'));
      await tester.pumpAndSettle();

      // Enter room name, select both bots, and enable bot_relay switch.
      await tester.enterText(find.byType(TextField), '봇 협업방');
      await tester.tap(find.widgetWithText(FilterChip, '운영봇'));
      await tester.tap(find.widgetWithText(FilterChip, '서버봇'));
      final relaySwitch = find.byKey(
        const ValueKey('create-room-bot-relay-switch'),
      );
      expect(relaySwitch, findsOneWidget);
      await tester.tap(relaySwitch);
      await tester.pumpAndSettle();

      // Submit room creation.
      await tester.tap(find.text('그룹방 생성'));
      await tester.pumpAndSettle();

      // Verify POST /api/rooms payload included bot_relay: true.
      expect(createdRoomBodies.length, 1);
      expect(createdRoomBodies.first['name'], '봇 협업방');
      expect(createdRoomBodies.first['bot_relay'], isTrue);
      expect(controller.roomById('grp:relay1')?.botRelay, isTrue);

      // Bot fan-out inside grp:relay1 collapses into 1 crisp bubble.
      final timeline = controller.timelineForRoom('grp:relay1');
      expect(timeline.length, 1);
      expect(timeline.first.recipients.length, 2);

      // ChatRoomScreen shows the 🤖 봇 단톡 indicator in its subtitle.
      expect(find.byType(ChatRoomScreen), findsOneWidget);
      expect(find.textContaining('🤖 봇 단톡'), findsOneWidget);

      // Pop back to ChatsTab and verify the '봇 단톡' badge renders on the room row.
      Navigator.of(tester.element(find.byType(ChatRoomScreen))).pop();
      await tester.pumpAndSettle();
      expect(find.text('봇 협업방'), findsOneWidget);
      expect(find.text('봇 단톡'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
    },
  );
}
