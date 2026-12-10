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
import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

class _ClearUnansweredFakeHub {
  _ClearUnansweredFakeHub({
    required this.messages,
    this.peerUnansweredCount = 2,
    this.oldestUnansweredAt,
    this.fallbackStatusCode,
    this.failClear = false,
  });

  final List<StreamController<List<int>>> _sse = [];
  final List<Map<String, dynamic>> messages;
  int peerUnansweredCount;
  String? oldestUnansweredAt;

  /// If set (e.g. 404 or 405), `/messages/clear-unanswered` responds with this
  /// status code so the client exercises `/api/messages/clear-unanswered`.
  int? fallbackStatusCode;

  /// When true, both clear endpoints respond with HTTP 500 to test rollback.
  bool failClear;

  final List<({String path, Map<String, dynamic> body, String? authHeader})>
  clearRequests = [];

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

      if (req.method == 'POST' &&
          (p == '/messages/clear-unanswered' ||
              p == '/api/messages/clear-unanswered')) {
        final decoded = rawBody.trim().isEmpty
            ? <String, dynamic>{}
            : Map<String, dynamic>.from(jsonDecode(rawBody) as Map);
        clearRequests.add((
          path: p,
          body: decoded,
          authHeader: req.headers['Authorization'],
        ));

        if (p == '/messages/clear-unanswered' && fallbackStatusCode != null) {
          return _jsonResp({'error': 'not_found'}, fallbackStatusCode!);
        }
        if (failClear) {
          return _jsonResp({'error': 'db_locked'}, 500);
        }

        final nowIso = DateTime.now().toUtc().toIso8601String();
        final reqIds = (decoded['ids'] as List?)
            ?.map((e) => (e as num).toInt())
            .toSet();
        final reqPeer = decoded['peer_id']?.toString();
        final reqRoom = decoded['room_id']?.toString();
        final clearAll = decoded['all'] == true;

        var cleared = 0;
        for (final m in messages) {
          final existing = m['unanswered_cleared_at']?.toString().trim() ?? '';
          if (existing.isNotEmpty) continue;
          final id = (m['id'] as num?)?.toInt() ?? 0;
          final matches =
              clearAll ||
              (reqIds != null && reqIds.contains(id)) ||
              (reqPeer != null && m['to_id'] == reqPeer) ||
              (reqRoom != null && m['room_id'] == reqRoom);
          if (matches &&
              m['delivered'] == 1 &&
              (m['replied_at'] == null ||
                  m['replied_at'].toString().trim().isEmpty)) {
            m['unanswered_cleared_at'] = nowIso;
            cleared++;
          }
        }
        if (clearAll || reqPeer == 'b1' || reqRoom == 'direct:b1') {
          peerUnansweredCount = 0;
          oldestUnansweredAt = null;
        } else if (cleared > 0 && peerUnansweredCount > 0) {
          peerUnansweredCount = (peerUnansweredCount - cleared).clamp(
            0,
            peerUnansweredCount,
          );
        }
        return _jsonResp({'ok': true, 'cleared': cleared});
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
              'unanswered_count': peerUnansweredCount,
              'oldest_unanswered_at': oldestUnansweredAt,
            },
          ],
          'recent_messages': messages,
          'rooms': const [],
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
  _ClearUnansweredFakeHub fake, {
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
    token: 'tok-secret',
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

  group('Model parsing for unansweredClearedAt & PeerInfo unanswered stats', () {
    test('ChatMessage parses unanswered_cleared_at and supports copyWith', () {
      final cleared = ChatMessage.fromJson({
        'id': 20,
        'from_id': 'me1',
        'to_id': 'b1',
        'text': '점검 부탁',
        'sent_at': '2026-12-10T01:00:00Z',
        'delivered': 1,
        'unanswered_cleared_at': '2026-12-10T01:10:00Z',
      });
      expect(cleared.unansweredClearedAt, '2026-12-10T01:10:00Z');

      final blank = ChatMessage.fromJson({
        'id': 21,
        'from_id': 'me1',
        'to_id': 'b1',
        'text': '빈 값',
        'sent_at': '2026-12-10T01:00:00Z',
        'delivered': 1,
        'unanswered_cleared_at': '   ',
      });
      expect(blank.unansweredClearedAt, isNull);

      final updated = blank.copyWith(
        unansweredClearedAt: '2026-12-10T01:15:00Z',
      );
      expect(updated.unansweredClearedAt, '2026-12-10T01:15:00Z');
      expect(updated.copyWith(delivered: true).unansweredClearedAt,
          '2026-12-10T01:15:00Z');
    });

    test('PeerInfo parses unanswered_count & oldest_unanswered_at and preserves in copyWith/withResolvedHostAgent', () {
      final peer = PeerInfo.fromJson({
        'id': 'b1',
        'alias': '운영봇',
        'role': 'openbot',
        'status': 'online',
        'unanswered_count': 3,
        'oldest_unanswered_at': '2026-12-10T00:50:00Z',
      });
      expect(peer.unansweredCount, 3);
      expect(peer.oldestUnansweredAt, '2026-12-10T00:50:00Z');

      final resolved = peer.withResolvedHostAgent(
        const HostAgentMeta(id: 'a1', name: 'OpsAgent'),
      );
      expect(resolved.unansweredCount, 3);
      expect(resolved.oldestUnansweredAt, '2026-12-10T00:50:00Z');

      final zeroed = peer.copyWith(unansweredCount: 0);
      expect(zeroed.unansweredCount, 0);
      expect(zeroed.oldestUnansweredAt, '2026-12-10T00:50:00Z');

      final defaults = PeerInfo.fromJson({
        'id': 'b2',
        'status': 'online',
      });
      expect(defaults.unansweredCount, 0);
      expect(defaults.oldestUnansweredAt, isNull);
    });
  });

  group('HubApiClient.clearUnanswered endpoint & 404/405 fallback', () {
    test('posts to /messages/clear-unanswered with Bearer header and falls back to /api/messages/clear-unanswered on 404 and 405', () async {
      for (final statusCode in [null, 404, 405]) {
        final fake = _ClearUnansweredFakeHub(
          messages: [
            {
              'id': 10,
              'from_id': 'me1',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text': '답장 대기 1',
              'sent_at': '2026-12-10T01:00:00Z',
              'delivered': 1,
            },
          ],
          peerUnansweredCount: 1,
          fallbackStatusCode: statusCode,
        );
        addTearDown(fake.dispose);
        final client = fake.buildClient(
          const HubProfile(
            id: 'h1',
            name: 'Hub',
            url: 'https://hub.example.test',
            token: 'tok-secret',
          ),
        );

        final cleared = await client.clearUnanswered(
          peerId: 'b1',
          roomId: 'direct:b1',
        );
        expect(cleared, 1);

        if (statusCode == null) {
          expect(fake.clearRequests.length, 1);
          expect(fake.clearRequests.first.path, '/messages/clear-unanswered');
          expect(fake.clearRequests.first.authHeader, 'Bearer tok-secret');
          expect(fake.clearRequests.first.body, {
            'peer_id': 'b1',
            'room_id': 'direct:b1',
          });
        } else {
          expect(fake.clearRequests.length, 2);
          expect(fake.clearRequests[0].path, '/messages/clear-unanswered');
          expect(fake.clearRequests[1].path, '/api/messages/clear-unanswered');
          expect(fake.clearRequests[1].authHeader, 'Bearer tok-secret');
        }
      }
    });
  });

  group('HubController unanswered filtering & optimistic clear/rollback', () {
    test('skips messages with unansweredClearedAt in unansweredMessageIdsForRoom & unansweredCountForRoom', () async {
      final now = DateTime.utc(2026, 12, 10, 4, 0, 0);
      final fake = _ClearUnansweredFakeHub(
        peerUnansweredCount: 1,
        oldestUnansweredAt: now
            .subtract(const Duration(minutes: 5))
            .toIso8601String(),
        messages: [
          {
            'id': 1,
            'from_id': 'me1',
            'to_id': 'b1',
            'room_id': 'direct:b1',
            'text': '이미 해제된 메시지',
            'sent_at': now.subtract(const Duration(minutes: 10)).toIso8601String(),
            'delivered': 1,
            'unanswered_cleared_at': now
                .subtract(const Duration(minutes: 2))
                .toIso8601String(),
          },
          {
            'id': 2,
            'from_id': 'me1',
            'to_id': 'b1',
            'room_id': 'direct:b1',
            'text': '아직 답장 대기 중',
            'sent_at': now.subtract(const Duration(minutes: 5)).toIso8601String(),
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
        [2],
      );
      expect(controller.unansweredCountForRoom('direct:b1', now: now), 1);
      expect(controller.botAwaitingCountForRoom('direct:b1', now: now), 1);

      final cleared = await controller.clearUnansweredForRoom('direct:b1');
      expect(cleared, 1);
      expect(
        controller.unansweredMessageIdsForRoom('direct:b1', now: now),
        isEmpty,
      );
      expect(controller.unansweredCountForRoom('direct:b1', now: now), 0);
      expect(controller.botAwaitingCountForRoom('direct:b1', now: now), 0);
      expect(controller.peerById('b1')?.unansweredCount, 0);
    });

    test('rolls back optimistic state when clearUnanswered API fails', () async {
      final now = DateTime.utc(2026, 12, 10, 4, 0, 0);
      final fake = _ClearUnansweredFakeHub(
        peerUnansweredCount: 2,
        oldestUnansweredAt: now
            .subtract(const Duration(minutes: 8))
            .toIso8601String(),
        failClear: true,
        messages: [
          {
            'id': 11,
            'from_id': 'me1',
            'to_id': 'b1',
            'room_id': 'direct:b1',
            'text': '첫 번째 대기',
            'sent_at': now.subtract(const Duration(minutes: 8)).toIso8601String(),
            'delivered': 1,
          },
          {
            'id': 12,
            'from_id': 'me1',
            'to_id': 'b1',
            'room_id': 'direct:b1',
            'text': '두 번째 대기',
            'sent_at': now.subtract(const Duration(minutes: 4)).toIso8601String(),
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
        [11, 12],
      );
      expect(controller.unansweredCountForRoom('direct:b1', now: now), 2);

      await expectLater(
        controller.clearUnansweredForRoom('direct:b1'),
        throwsA(isA<HubApiException>()),
      );

      // Optimistic clear must be completely rolled back.
      expect(
        controller.unansweredMessageIdsForRoom('direct:b1', now: now),
        [11, 12],
      );
      expect(controller.unansweredCountForRoom('direct:b1', now: now), 2);
      expect(controller.peerById('b1')?.unansweredCount, 2);
    });
  });

  group('ChatRoomScreen & ChatsTab UI: clear button, snackbars, badges & 360x640 @ 1.3x', () {
    List<Map<String, dynamic>> buildTwoAwaitingMessages() {
      final now = DateTime.now().toUtc();
      return [
        {
          'id': 101,
          'from_id': 'me1',
          'from_alias': 'CEO',
          'to_id': 'b1',
          'room_id': 'direct:b1',
          'text': '배포 상태 확인해 주세요.',
          'sent_at': now.subtract(const Duration(minutes: 12)).toIso8601String(),
          'delivered': 1,
        },
        {
          'id': 102,
          'from_id': 'me1',
          'from_alias': 'CEO',
          'to_id': 'b1',
          'room_id': 'direct:b1',
          'text': '에러 로그도 같이 공유 부탁드립니다.',
          'sent_at': now.subtract(const Duration(minutes: 5)).toIso8601String(),
          'delivered': 1,
        },
      ];
    }

    testWidgets(
      'tapping Clear button permanently dismisses jump banner and shows confirmation snackbar',
      (tester) async {
        final fake = _ClearUnansweredFakeHub(
          messages: buildTwoAwaitingMessages(),
          peerUnansweredCount: 2,
        );
        final controller = await _createController(fake, language: AppLanguage.ko);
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

        expect(
          find.text('⏳ 봇 답장 대기 2건 · 이동 (1/2)'),
          findsOneWidget,
        );
        final clearBtn = find.byKey(const ValueKey('chat-unanswered-clear-btn'));
        expect(clearBtn, findsOneWidget);
        final clearSize = tester.getSize(clearBtn);
        expect(clearSize.width, greaterThanOrEqualTo(48.0));
        expect(clearSize.height, greaterThanOrEqualTo(48.0));

        await tester.tap(clearBtn);
        await tester.pumpAndSettle();

        // API called, banner gone, non-persistent confirmation snackbar shown.
        expect(fake.clearRequests.length, 1);
        expect(
          find.byKey(const Key('chat-unanswered-jump-chip')),
          findsNothing,
        );
        expect(clearBtn, findsNothing);
        expect(find.byType(SnackBar), findsOneWidget);
        expect(find.textContaining('해제했습니다'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'API failure rolls back banner and shows actionable Retry error snackbar that succeeds on retry',
      (tester) async {
        final fake = _ClearUnansweredFakeHub(
          messages: buildTwoAwaitingMessages(),
          peerUnansweredCount: 2,
          failClear: true,
        );
        final controller = await _createController(fake, language: AppLanguage.ko);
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

        final clearBtn = find.byKey(const ValueKey('chat-unanswered-clear-btn'));
        expect(clearBtn, findsOneWidget);

        await tester.tap(clearBtn);
        await tester.pumpAndSettle();

        // Rolled back: banner is still visible, and actionable error snackbar is shown.
        expect(
          find.byKey(const Key('chat-unanswered-jump-chip')),
          findsOneWidget,
        );
        expect(clearBtn, findsOneWidget);
        expect(find.byType(SnackBar), findsOneWidget);
        expect(find.textContaining('실패했습니다'), findsOneWidget);
        final retryFinder = find.text('다시 시도');
        expect(retryFinder, findsOneWidget);

        // Fix backend and tap Retry action on the snackbar.
        fake.failClear = false;
        await tester.tap(retryFinder);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('chat-unanswered-jump-chip')),
          findsNothing,
        );
        expect(clearBtn, findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'ChatsTab shows 봇 답장 대기 N / Awaiting bot N badge and removes room from Needs You after clear',
      (tester) async {
        final fake = _ClearUnansweredFakeHub(
          messages: buildTwoAwaitingMessages(),
          peerUnansweredCount: 2,
        );
        final controller = await _createController(fake, language: AppLanguage.ko);
        addTearDown(() async {
          controller.dispose();
          await fake.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            home: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => ChatsTab(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final badgeFinder = find.byKey(
          const ValueKey('chat-awaiting-bot-badge-direct:b1'),
        );
        expect(badgeFinder, findsOneWidget);
        expect(find.text('봇 답장 대기 2'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('chats-needs-you-header')),
          findsOneWidget,
        );

        // Clear unanswered -> badge and Needs-You header disappear cleanly.
        await controller.clearUnansweredForRoom('direct:b1');
        await tester.pumpAndSettle();

        expect(badgeFinder, findsNothing);
        expect(find.text('봇 답장 대기 2'), findsNothing);
        expect(
          find.byKey(const ValueKey('chats-needs-you-header')),
          findsNothing,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'physical 360x640 @ 1.3x zero overflow, >= 48dp Clear button, and WCAG AA >= 4.5:1 contrast in light (KO) & dark (EN)',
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

        for (final entry in [
          (
            name: 'light-ko',
            theme: buildLightTheme(),
            lang: AppLanguage.ko,
            bg: const Color(0xFFFFFBEB),
            expectedClearText: '해제',
            expectedBadgeText: '봇 답장 대기 2',
          ),
          (
            name: 'dark-en',
            theme: buildDarkTheme(),
            lang: AppLanguage.en,
            bg: const Color(0xFF2B2110),
            expectedClearText: 'Clear',
            expectedBadgeText: 'Awaiting bot 2',
          ),
        ]) {
          final fake = _ClearUnansweredFakeHub(
            messages: buildTwoAwaitingMessages(),
            peerUnansweredCount: 2,
          );
          final controller = await _createController(fake, language: entry.lang);

          // 1. ChatRoomScreen at 360x640 @ 1.3x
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

          final clearBtn = find.byKey(
            const ValueKey('chat-unanswered-clear-btn'),
          );
          expect(clearBtn, findsOneWidget, reason: entry.name);
          final size = tester.getSize(clearBtn);
          expect(size.width, greaterThanOrEqualTo(48.0), reason: entry.name);
          expect(size.height, greaterThanOrEqualTo(48.0), reason: entry.name);

          final clearTextWidget = tester.widget<Text>(
            find.descendant(
              of: clearBtn,
              matching: find.text(entry.expectedClearText),
            ),
          );
          expect(
            _contrastRatio(clearTextWidget.style!.color!, entry.bg),
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} Clear button WCAG AA >= 4.5:1',
          );

          // Drain ChatRoomScreen's 1.2s highlight timer before switching widgets.
          await tester.pump(const Duration(milliseconds: 1300));

          // 2. ChatsTab at 360x640 @ 1.3x
          await tester.pumpWidget(
            MaterialApp(
              theme: entry.theme,
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(
                  ctx,
                ).copyWith(textScaler: const TextScaler.linear(1.3)),
                child: child!,
              ),
              home: ChatsTab(controller: controller),
            ),
          );
          await tester.pumpAndSettle();

          final badgeFinder = find.byKey(
            const ValueKey('chat-awaiting-bot-badge-direct:b1'),
          );
          expect(badgeFinder, findsOneWidget, reason: entry.name);
          final badgeText = tester.widget<Text>(
            find.descendant(
              of: badgeFinder,
              matching: find.text(entry.expectedBadgeText),
            ),
          );
          expect(
            _contrastRatio(badgeText.style!.color!, entry.bg),
            greaterThanOrEqualTo(4.5),
            reason: '${entry.name} ChatsTab badge WCAG AA >= 4.5:1',
          );

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          controller.dispose();
          addTearDown(fake.dispose);
        }

        expect(
          overflowErrors,
          isEmpty,
          reason:
              'Expected zero overflows at physical 360x640 @ 1.3x: $overflowErrors',
        );
      },
    );
  });
}
