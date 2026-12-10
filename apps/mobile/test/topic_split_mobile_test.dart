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
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

double _relativeLuminance(Color c) {
  double linearize(double ch) =>
      ch <= 0.03928 ? ch / 12.92 : math.pow((ch + 0.055) / 1.055, 2.4).toDouble();
  final r = linearize(c.r);
  final g = linearize(c.g);
  final b = linearize(c.b);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

double _contrastRatio(Color a, Color b) {
  final la = _relativeLuminance(a);
  final lb = _relativeLuminance(b);
  final lighter = math.max(la, lb);
  final darker = math.min(la, lb);
  return (lighter + 0.05) / (darker + 0.05);
}

class _RecordedSplitRequest {
  _RecordedSplitRequest(this.method, this.path, this.body);

  final String method;
  final String path;
  final Map<String, dynamic> body;
}

class _TopicSplitFakeHub {
  _TopicSplitFakeHub({this.includeSplitRoomInSnapshot = true});

  final bool includeSplitRoomInSnapshot;

  final List<StreamController<List<int>>> _sse = [];
  final List<_RecordedSplitRequest> requests = [];

  int _nextTaskId = 70;
  int _nextMsgId = 500;

  final List<Map<String, dynamic>> rooms = [
    {
      'id': 'grp:launch',
      'name': 'Launch Crew',
      'members': ['scout', 'builder'],
      'updated_at': '2026-12-10T09:00:00Z',
      'bot_relay': true,
    },
    {
      'id': 'task:42',
      'name': '📋 #42 Existing Topic',
      'members': ['scout'],
      'updated_at': '2026-12-10T09:00:00Z',
      'bot_relay': false,
    },
  ];

  final List<Map<String, dynamic>> tasks = [
    {
      'id': 42,
      'title': 'Existing Topic',
      'description': 'Existing topic room task',
      'status': 'in_progress',
      'priority': 'normal',
      'assignees': ['scout', 'builder'],
      'responded': <String>[],
      'room_id': 'task:42',
      'latest_update': '',
      'created_at': '2026-12-10T09:00:00Z',
      'updated_at': '2026-12-10T09:00:00Z',
      'updates': <Map<String, dynamic>>[],
    },
  ];

  final List<Map<String, dynamic>> messages = [
    {
      'id': 101,
      'from_id': 'me',
      'from_alias': 'Operator',
      'to_id': 'scout',
      'room_id': 'direct:scout',
      'text': '결제 웹훅 타임아웃 원인을 찾아주세요',
      'sent_at': '2026-12-10T09:01:00Z',
      'delivered': 1,
    },
    {
      'id': 102,
      'from_id': 'scout',
      'from_alias': 'Scout',
      'to_id': 'me',
      'room_id': 'direct:scout',
      'text': '로그상 재시도 큐가 밀려 있습니다.',
      'sent_at': '2026-12-10T09:02:00Z',
      'delivered': 1,
    },
    {
      'id': 103,
      'from_id': 'me',
      'from_alias': 'Operator',
      'to_id': 'scout',
      'room_id': 'direct:scout',
      'text': '📌 업무 #42 "기존 주제방" 전용 주제방(task:42)으로 대화를 분리했습니다.',
      'sent_at': '2026-12-10T09:03:00Z',
      'delivered': 1,
      'replied_at': '2026-12-10T09:03:00Z',
      'unanswered_cleared_at': '2026-12-10T09:03:00Z',
    },
    {
      'id': 201,
      'from_id': 'me',
      'from_alias': 'Operator',
      'to_id': 'scout',
      'room_id': 'grp:launch',
      'text': '그룹방 배포 일정 점검합시다',
      'sent_at': '2026-12-10T09:04:00Z',
      'delivered': 1,
    },
    {
      'id': 301,
      'from_id': 'scout',
      'from_alias': 'Scout',
      'to_id': 'me',
      'room_id': 'task:42',
      'text': '기존 주제방 진행 중입니다.',
      'sent_at': '2026-12-10T09:05:00Z',
      'delivered': 1,
    },
  ];

  http.StreamedResponse _jsonResp(Object data, {int statusCode = 200}) {
    final bytes = utf8.encode(jsonEncode(data));
    return http.StreamedResponse(
      Stream.value(bytes),
      statusCode,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  HubApiClient buildClient(HubProfile profile) {
    final mock = MockClient.streaming((req, bodyStream) async {
      final rawBody = await bodyStream.bytesToString();
      var decoded = <String, dynamic>{};
      if (rawBody.trim().isNotEmpty) {
        try {
          final obj = jsonDecode(rawBody);
          if (obj is Map<String, dynamic>) decoded = obj;
        } catch (_) {}
      }
      final p = req.url.path;
      requests.add(_RecordedSplitRequest(req.method, p, decoded));

      if (p.endsWith('/api/stream')) {
        final ctrl = StreamController<List<int>>();
        _sse.add(ctrl);
        return http.StreamedResponse(
          ctrl.stream,
          200,
          headers: const {'content-type': 'text/event-stream'},
        );
      }

      if (req.method == 'POST' &&
          (p == '/tasks/split-from-room' ||
              p == '/api/tasks/split-from-room')) {
        final taskId = _nextTaskId++;
        final topicRoomId = 'task:$taskId';
        final title =
            (decoded['title']?.toString().trim().isNotEmpty == true)
            ? decoded['title'].toString().trim()
            : '분리된 업무 #$taskId';
        final assignees = (decoded['assignees'] as List? ?? const ['scout'])
            .map((e) => e.toString())
            .toList();
        final sourceRoomId = decoded['source_room_id']?.toString() ?? '';

        final briefingId = _nextMsgId++;
        final noticeId = decoded['post_source_notice'] == false
            ? null
            : _nextMsgId++;

        final taskJson = <String, dynamic>{
          'id': taskId,
          'title': title,
          'description': 'Split from $sourceRoomId',
          'status': 'in_progress',
          'priority': decoded['priority'] ?? 'normal',
          'assignees': assignees,
          'responded': <String>[],
          'room_id': topicRoomId,
          'source_message_id': decoded['anchor_message_id'],
          'latest_message_id': briefingId,
          'latest_update': 'Split from chat',
          'created_at': '2026-12-10T09:10:00Z',
          'updated_at': '2026-12-10T09:10:00Z',
          'updates': <Map<String, dynamic>>[],
        };
        final roomJson = <String, dynamic>{
          'id': topicRoomId,
          'name': '📋 #$taskId $title',
          'members': assignees,
          'updated_at': '2026-12-10T09:10:00Z',
          'bot_relay': assignees.length > 1,
        };

        messages.add({
          'id': briefingId,
          'from_id': 'me',
          'from_alias': 'Operator',
          'to_id': assignees.first,
          'room_id': topicRoomId,
          'text': '[대화에서 분리된 업무 #$taskId] $title',
          'sent_at': '2026-12-10T09:10:00Z',
          'delivered': 1,
        });
        if (noticeId != null) {
          messages.add({
            'id': noticeId,
            'from_id': 'me',
            'from_alias': 'Operator',
            'to_id': assignees.first,
            'room_id': sourceRoomId,
            'text': '📌 업무 #$taskId "$title" 전용 주제방($topicRoomId)으로 대화를 분리했습니다.',
            'sent_at': '2026-12-10T09:10:01Z',
            'delivered': 1,
            'replied_at': '2026-12-10T09:10:01Z',
            'unanswered_cleared_at': '2026-12-10T09:10:01Z',
          });
        }
        if (includeSplitRoomInSnapshot) {
          tasks.insert(0, taskJson);
          rooms.add(roomJson);
        }

        return _jsonResp({
          'ok': true,
          'task': taskJson,
          'room': roomJson,
          'source_room_id': sourceRoomId,
          'context_count': 2,
          'dispatched': decoded['notify_bots'] == false
              ? const <int>[]
              : <int>[briefingId],
          'briefing_message_id': briefingId,
          'source_notice_id': noticeId,
        }, statusCode: 201);
      }

      if (p.endsWith('/api/snapshot')) {
        return _jsonResp({
          'peers': [
            {
              'id': 'me',
              'alias': 'Operator',
              'role': 'human',
              'status': 'online',
            },
            {
              'id': 'scout',
              'alias': 'Scout',
              'role': 'claude',
              'status': 'online',
            },
            {
              'id': 'builder',
              'alias': 'Builder',
              'role': 'codex',
              'status': 'online',
            },
          ],
          'recent_messages': messages,
          'rooms': rooms,
          'tasks': tasks,
          'task_counts': {'in_progress': tasks.length},
        });
      }

      if (p.endsWith('/api/messages') && req.method == 'GET') {
        final qRoom = req.url.queryParameters['room_id'];
        final filtered = qRoom == null || qRoom.isEmpty
            ? messages
            : messages.where((m) => m['room_id'] == qRoom).toList();
        return _jsonResp({'messages': filtered, 'has_more': false});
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

      return _jsonResp({'ok': true});
    });

    return HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: mock,
    );
  }

  Future<void> dispose() async {
    for (final ctrl in _sse) {
      await ctrl.close();
    }
  }
}

Future<HubController> _bootController(
  _TopicSplitFakeHub fake, {
  AppLanguage language = AppLanguage.ko,
}) async {
  SharedPreferences.setMockInitialValues({});
  final controller = HubController(
    clientFactory: fake.buildClient,
    enableNotifications: false,
    defaultLanguage: language,
  );
  await controller.init();
  await controller.addAndActivateHub(
    url: 'https://hub.example.test',
    token: 'tok-split',
    name: 'Split Test Hub',
  );
  return controller;
}

Widget _wrapScreen({
  required Widget child,
  required ThemeData theme,
  double textScale = 1.3,
}) {
  return MaterialApp(
    theme: theme,
    builder: (context, inner) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
      ),
      child: inner!,
    ),
    home: child,
  );
}

void main() {
  group('TaskSplitResult model & HubApiClient.splitRoomToTask', () {
    test('TaskSplitResult.fromJson defaults omitted room.id to task:<id>', () {
      final parsed = TaskSplitResult.fromJson({
        'ok': true,
        'task': {
          'id': 88,
          'title': 'Fallback Room ID',
          'status': 'in_progress',
          'assignees': ['scout'],
        },
        'room': {'name': 'Topic 88', 'members': ['scout']},
        'source_room_id': 'direct:scout',
        'context_count': 3,
        'dispatched': [901],
        'briefing_message_id': 901,
        'source_notice_id': 902,
      });

      expect(parsed.task.id, 88);
      expect(parsed.room.id, 'task:88');
      expect(parsed.sourceRoomId, 'direct:scout');
      expect(parsed.contextCount, 3);
      expect(parsed.dispatched, [901]);
      expect(parsed.briefingMessageId, 901);
      expect(parsed.sourceNoticeId, 902);
    });

    test('tries non-/api POST /tasks/split-from-room FIRST without fallback on 201', () async {
      final paths = <String>[];
      final mock = MockClient.streaming((req, bodyStream) async {
        await bodyStream.bytesToString();
        paths.add(req.url.path);
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({
                'ok': true,
                'task': {
                  'id': 51,
                  'title': 'Webhook fix',
                  'status': 'in_progress',
                  'assignees': ['scout'],
                  'room_id': 'task:51',
                },
                'room': {
                  'id': 'task:51',
                  'name': '📋 #51 Webhook fix',
                  'members': ['scout'],
                },
                'source_room_id': 'direct:scout',
                'context_count': 4,
                'dispatched': [300],
                'briefing_message_id': 300,
                'source_notice_id': 301,
              }),
            ),
          ),
          201,
          headers: const {'content-type': 'application/json'},
        );
      });

      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok-1',
        httpClient: mock,
      );
      final res = await client.splitRoomToTask(
        sourceRoomId: 'direct:scout',
        title: 'Webhook fix',
        assignees: const ['scout'],
        fromId: 'me',
      );

      expect(paths, ['/tasks/split-from-room']);
      expect(res.room.id, 'task:51');
      expect(res.contextCount, 4);
    });

    for (final code in [404, 405]) {
      test('falls back to /api/tasks/split-from-room on non-auth-gate HTTP $code', () async {
        final paths = <String>[];
        final mock = MockClient.streaming((req, bodyStream) async {
          await bodyStream.bytesToString();
          paths.add(req.url.path);
          if (req.url.path == '/tasks/split-from-room') {
            return http.StreamedResponse(
              Stream.value(utf8.encode(jsonEncode({'error': 'not_found'}))),
              code,
              headers: const {'content-type': 'application/json'},
            );
          }
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'ok': true,
                  'task': {
                    'id': 52,
                    'title': 'Fallback split',
                    'status': 'in_progress',
                    'assignees': ['scout'],
                  },
                  'room': {
                    'id': 'task:52',
                    'name': '📋 #52 Fallback split',
                    'members': ['scout'],
                  },
                  'source_room_id': 'direct:scout',
                  'context_count': 1,
                }),
              ),
            ),
            201,
            headers: const {'content-type': 'application/json'},
          );
        });

        final client = HubApiClient(
          baseUrl: 'https://hub.example.test',
          token: 'tok-1',
          httpClient: mock,
        );
        final res = await client.splitRoomToTask(sourceRoomId: 'direct:scout');
        expect(paths, ['/tasks/split-from-room', '/api/tasks/split-from-room']);
        expect(res.task.id, 52);
        expect(res.room.id, 'task:52');
      });
    }

    test('NEVER falls back on HTTP 401', () async {
      final paths = <String>[];
      final mock = MockClient.streaming((req, bodyStream) async {
        await bodyStream.bytesToString();
        paths.add(req.url.path);
        return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({'error': 'unauthorized'}))),
          401,
          headers: const {'content-type': 'application/json'},
        );
      });

      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'bad-tok',
        httpClient: mock,
      );
      await expectLater(
        client.splitRoomToTask(sourceRoomId: 'direct:scout'),
        throwsA(
          isA<HubApiException>().having((e) => e.statusCode, 'status', 401),
        ),
      );
      expect(paths, ['/tasks/split-from-room']);
    });

    test('NEVER falls back on HTTP 403', () async {
      final paths = <String>[];
      final mock = MockClient.streaming((req, bodyStream) async {
        await bodyStream.bytesToString();
        paths.add(req.url.path);
        return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({'error': 'forbidden'}))),
          403,
          headers: const {'content-type': 'application/json'},
        );
      });

      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'bad-tok',
        httpClient: mock,
      );
      await expectLater(
        client.splitRoomToTask(sourceRoomId: 'direct:scout'),
        throwsA(
          isA<HubApiException>().having((e) => e.statusCode, 'status', 403),
        ),
      );
      expect(paths, ['/tasks/split-from-room']);
    });

    test('NEVER falls back on Cloudflare Access HTML even with 404 status', () async {
      final paths = <String>[];
      final mock = MockClient.streaming((req, bodyStream) async {
        await bodyStream.bytesToString();
        paths.add(req.url.path);
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              '<!DOCTYPE html><html><title>Sign in ・ Cloudflare Access</title></html>',
            ),
          ),
          404,
          headers: const {'content-type': 'text/html; charset=utf-8'},
        );
      });

      final client = HubApiClient(
        baseUrl: 'https://hub.example.test',
        token: 'tok',
        httpClient: mock,
      );
      await expectLater(
        client.splitRoomToTask(sourceRoomId: 'direct:scout'),
        throwsA(
          isA<HubApiException>().having((e) => e.isAuthGate, 'isAuthGate', true),
        ),
      );
      expect(paths, ['/tasks/split-from-room']);
    });
  });

  group('DemoHubClient & HubController.splitRoomToTask', () {
    test('DemoHubApiClient creates topic room and posts literal (task:<id>) notice', () async {
      final demo = DemoHubApiClient(korean: true, replyDelay: Duration.zero);
      addTearDown(demo.close);

      final result = await demo.splitRoomToTask(
        sourceRoomId: 'direct:scout',
        title: '배포 체크리스트 분리',
        contextMode: 'recent',
        recentCount: 5,
      );

      expect(result.room.id, 'task:${result.task.id}');
      expect(result.sourceRoomId, 'direct:scout');
      expect(result.sourceNoticeId, isNotNull);

      final sourcePage = await demo.fetchRoomMessages('direct:scout');
      final notice = sourcePage.messages.firstWhere(
        (m) => m.id == result.sourceNoticeId,
      );
      expect(
        notice.text,
        '📌 업무 #${result.task.id} "배포 체크리스트 분리" 전용 주제방(task:${result.task.id})으로 대화를 분리했습니다.',
      );
      expect(notice.text, contains('(task:${result.task.id})'));
    });

    test('HubController.splitRoomToTask upserts task:<id> room immediately & keeps roomMembers coherent', () async {
      final fake = _TopicSplitFakeHub(includeSplitRoomInSnapshot: false);
      final controller = await _bootController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      // Verify existing task:42 prefers fresh task.assignees (scout + builder)
      // even when stale room.members only has [scout].
      final existingMembers = controller
          .roomMembers('task:42')
          .map((p) => p.id)
          .toList();
      expect(existingMembers, ['scout', 'builder']);

      final result = await controller.splitRoomToTask(
        sourceRoomId: 'direct:scout',
        title: '즉시 업서트 테스트',
        assignees: const ['scout', 'builder'],
        contextMode: 'recent',
        recentCount: 5,
      );

      final roomId = result.room.id;
      expect(roomId, startsWith('task:'));
      expect(controller.roomById(roomId), isNotNull);
      expect(controller.roomTitle(roomId), contains('즉시 업서트 테스트'));
      expect(
        controller.roomMembers(roomId).map((p) => p.id).toList(),
        ['scout', 'builder'],
      );
    });
  });

  group('ChatRoomScreen Topic Split UI & Responsive Accessibility (360x640 @ 1.3x)', () {
    Future<void> setCompactViewport(WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
    }

    testWidgets('overflow menu item visible on direct/grp and hidden on task/history', (
      tester,
    ) async {
      await setCompactViewport(tester);
      final fake = _TopicSplitFakeHub();
      final controller = await _bootController(fake);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      Future<bool> hasSplitMenuItem(String roomId) async {
        await tester.pumpWidget(
          _wrapScreen(
            theme: buildDarkTheme(),
            child: ChatRoomScreen(controller: controller, roomId: roomId),
          ),
        );
        await tester.pumpAndSettle();
        final menuBtn = find.byType(PopupMenuButton<String>);
        expect(menuBtn, findsOneWidget);
        await tester.tap(menuBtn);
        await tester.pumpAndSettle();
        final found = find
            .byKey(const ValueKey('chat-menu-split-topic'))
            .evaluate()
            .isNotEmpty;
        // Close popup menu cleanly.
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();
        return found;
      }

      expect(await hasSplitMenuItem('direct:scout'), isTrue);
      expect(await hasSplitMenuItem('grp:launch'), isTrue);
      expect(await hasSplitMenuItem('task:42'), isFalse);
      expect(await hasSplitMenuItem('history'), isFalse);
      expect(tester.takeException(), isNull);
    });

    for (final isDark in [true, false]) {
      testWidgets(
        'long-press msg-action-split-topic submits and navigates to task:<id> (${isDark ? 'dark' : 'light'}, 360x640 @ 1.3x)',
        (tester) async {
          await setCompactViewport(tester);
          final fake = _TopicSplitFakeHub();
          final controller = await _bootController(fake);
          addTearDown(() async {
            controller.dispose();
            await fake.dispose();
          });

          await tester.pumpWidget(
            _wrapScreen(
              theme: isDark ? buildDarkTheme() : buildLightTheme(),
              child: ChatRoomScreen(
                controller: controller,
                roomId: 'direct:scout',
              ),
            ),
          );
          await tester.pumpAndSettle();

          // Long-press first message bubble.
          final bubble = find.byKey(const ValueKey('msg-bubble-101'));
          expect(bubble, findsOneWidget);
          await tester.longPress(bubble);
          await tester.pumpAndSettle();

          // Existing msg-action-add-task must remain untouched, with
          // msg-action-split-topic right after it.
          final addTaskItem = find.byKey(const ValueKey('msg-action-add-task'));
          final splitItem = find.byKey(
            const ValueKey('msg-action-split-topic'),
          );
          expect(addTaskItem, findsOneWidget);
          expect(splitItem, findsOneWidget);

          await tester.ensureVisible(splitItem);
          await tester.pumpAndSettle();
          await tester.tap(splitItem);
          await tester.pumpAndSettle();

          // Sheet opens with "이 메시지부터" pre-selected.
          expect(
            find.byKey(const ValueKey('split-topic-sheet')),
            findsOneWidget,
          );
          final fromHereChip = tester.widget<ChoiceChip>(
            find.byKey(const ValueKey('split-topic-scope-from_message')),
          );
          expect(fromHereChip.selected, isTrue);

          // Preview banner displays count and snippet.
          expect(
            find.byKey(const ValueKey('split-topic-preview-banner')),
            findsOneWidget,
          );
          expect(find.textContaining('가져갈 대화'), findsOneWidget);

          // Deselecting all bots disables submit and shows hint.
          final scoutChip = find.byKey(
            const ValueKey('split-topic-assignee-scout'),
          );
          await tester.ensureVisible(scoutChip);
          await tester.pumpAndSettle();
          await tester.tap(scoutChip);
          await tester.pumpAndSettle();

          expect(
            find.byKey(const ValueKey('split-topic-no-assignee-hint')),
            findsOneWidget,
          );
          final disabledBtn = tester.widget<FilledButton>(
            find.byKey(const ValueKey('split-topic-submit-btn')),
          );
          expect(disabledBtn.onPressed, isNull);

          // Re-select Scout so submit becomes enabled again.
          await tester.tap(scoutChip);
          await tester.pumpAndSettle();

          final submitFinder = find.byKey(
            const ValueKey('split-topic-submit-btn'),
          );
          await tester.ensureVisible(submitFinder);
          await tester.pumpAndSettle();

          // Verify touch target >= 48dp and WCAG AA contrast >= 4.5:1.
          final submitSize = tester.getSize(submitFinder);
          expect(submitSize.height, greaterThanOrEqualTo(48.0));
          final submitWidget = tester.widget<FilledButton>(submitFinder);
          final bg = submitWidget.style?.backgroundColor?.resolve({});
          final fg = submitWidget.style?.foregroundColor?.resolve({});
          expect(bg, isNotNull);
          expect(fg, isNotNull);
          expect(_contrastRatio(bg!, fg!), greaterThanOrEqualTo(4.5));

          // Submit -> navigates directly to new task:<id> ChatRoomScreen.
          await tester.tap(submitFinder);
          await tester.pumpAndSettle();

          final splitReq = fake.requests.firstWhere(
            (r) => r.path == '/tasks/split-from-room',
          );
          expect(splitReq.body['source_room_id'], 'direct:scout');
          expect(splitReq.body['context_mode'], 'from_message');
          expect(splitReq.body['anchor_message_id'], 101);

          final pushedScreens = tester
              .widgetList<ChatRoomScreen>(find.byType(ChatRoomScreen))
              .toList();
          expect(pushedScreens.last.roomId, 'task:70');
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets('English locale sheet renders zero Hangul characters', (
      tester,
    ) async {
      await setCompactViewport(tester);
      final fake = _TopicSplitFakeHub();
      final controller = await _bootController(fake, language: AppLanguage.en);
      addTearDown(() async {
        controller.dispose();
        await fake.dispose();
      });

      await tester.pumpWidget(
        _wrapScreen(
          theme: buildLightTheme(),
          child: ChatRoomScreen(
            controller: controller,
            roomId: 'direct:scout',
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('chat-menu-split-topic')));
      await tester.pumpAndSettle();

      final sheetFinder = find.byKey(const ValueKey('split-topic-sheet'));
      expect(sheetFinder, findsOneWidget);

      // Replace title with English so we test all UI chrome copy for Hangul.
      await tester.enterText(
        find.byKey(const ValueKey('split-topic-title-field')),
        'Webhook Timeout Triage',
      );
      await tester.tap(find.byKey(const ValueKey('split-topic-scope-none')));
      await tester.pumpAndSettle();

      final hangul = RegExp(r'[\uAC00-\uD7A3]');
      final sheetTexts = tester
          .widgetList<Text>(
            find.descendant(of: sheetFinder, matching: find.byType(Text)),
          )
          .map((t) => t.data ?? '')
          .toList();
      for (final text in sheetTexts) {
        expect(
          hangul.hasMatch(text),
          isFalse,
          reason: 'Unexpected Hangul in English UI: "$text"',
        );
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'notice bubble containing (task:42) renders clickable jump chip and navigates to task:42',
      (tester) async {
        await setCompactViewport(tester);
        final fake = _TopicSplitFakeHub();
        final controller = await _bootController(fake);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          _wrapScreen(
            theme: buildDarkTheme(),
            child: ChatRoomScreen(
              controller: controller,
              roomId: 'direct:scout',
            ),
          ),
        );
        await tester.pumpAndSettle();

        final jumpChip = find.byKey(const Key('split-topic-jump-42'));
        expect(jumpChip, findsOneWidget);
        expect(find.text('업무 #42 주제방 열기'), findsOneWidget);

        // Touch target >= 48dp and WCAG AA contrast >= 4.5:1.
        expect(tester.getSize(jumpChip).height, greaterThanOrEqualTo(48.0));
        final btn = tester.widget<OutlinedButton>(jumpChip);
        final bg = btn.style?.backgroundColor?.resolve({});
        final fg = btn.style?.foregroundColor?.resolve({});
        expect(bg, isNotNull);
        expect(fg, isNotNull);
        expect(_contrastRatio(bg!, fg!), greaterThanOrEqualTo(4.5));

        await tester.ensureVisible(jumpChip);
        await tester.pumpAndSettle();
        await tester.tap(jumpChip);
        await tester.pumpAndSettle();

        final screens = tester
            .widgetList<ChatRoomScreen>(find.byType(ChatRoomScreen))
            .toList();
        expect(screens.last.roomId, 'task:42');
        expect(tester.takeException(), isNull);
      },
    );
  });
}
