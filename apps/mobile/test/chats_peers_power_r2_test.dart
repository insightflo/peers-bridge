import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/chats_tab.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';

double _linearChannel(double channel) {
  return channel <= 0.03928
      ? channel / 12.92
      : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();
}

double _relativeLuminance(Color c) {
  final r = _linearChannel(c.r);
  final g = _linearChannel(c.g);
  final b = _linearChannel(c.b);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

double _contrastRatio(Color fg, Color bg) {
  final blendedFg = fg.a < 1.0 ? Color.alphaBlend(fg, bg) : fg;
  final l1 = _relativeLuminance(blendedFg);
  final l2 = _relativeLuminance(bg);
  final lighter = math.max(l1, l2);
  final darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

class _ChatsPeersR2Harness {
  _ChatsPeersR2Harness({bool multiApprovals = true}) {
    peers = <Map<String, dynamic>>[
      {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
      {
        'id': 'bot_z',
        'alias': 'ZetaBot',
        'role': 'devops',
        'status': 'online',
        'activity': 'working',
        'activity_updated_at': '2026-12-08T01:00:00Z',
        'undelivered_count': 1,
        'notify_muted': false,
        'muted': false,
      },
      {
        'id': 'bot_a',
        'alias': 'AlphaBot',
        'role': 'research',
        'status': 'online',
        'activity': 'idle',
        'activity_updated_at': '2026-12-08T05:00:00Z',
        'undelivered_count': 5,
        'notify_muted': false,
        'muted': false,
      },
      {
        'id': 'bot_off',
        'alias': 'MidnightBot',
        'role': 'ops',
        'status': 'offline',
        'activity': 'idle',
        'last_seen': '2026-12-07T10:00:00Z',
        'undelivered_count': 0,
        'notify_muted': false,
        'muted': false,
      },
    ];
    approvals = <Map<String, dynamic>>[
      {
        'id': 201,
        'requester_id': 'bot_z',
        'requester_alias': 'ZetaBot',
        'target_human_id': 'me1',
        'source_room_id': 'direct:bot_z',
        'source_room_label': 'ZetaBot',
        'title': 'Approve prod canary',
        'summary': 'Ship v2.5 canary to 10% traffic.',
        'status': 'pending',
        'created_at': '2026-12-08T04:00:00Z',
      },
      if (multiApprovals)
        {
          'id': 202,
          'requester_id': 'bot_a',
          'requester_alias': 'AlphaBot',
          'target_human_id': 'me1',
          'source_room_id': 'direct:bot_a',
          'source_room_label': 'AlphaBot',
          'title': 'Approve schema migration',
          'summary': 'Add index on tasks table.',
          'status': 'pending',
          'created_at': '2026-12-08T04:05:00Z',
        },
      if (multiApprovals)
        {
          'id': 203,
          'requester_id': 'bot_a',
          'requester_alias': 'AlphaBot',
          'target_human_id': 'me1',
          'source_room_id': 'direct:bot_a',
          'source_room_label': 'AlphaBot',
          'title': 'Approve cache purge',
          'summary': 'Flush stale CDN keys.',
          'status': 'pending',
          'created_at': '2026-12-08T04:10:00Z',
        },
    ];
  }

  late List<Map<String, dynamic>> peers;
  late List<Map<String, dynamic>> approvals;
  final List<Map<String, dynamic>> approvalDecisions = [];
  final List<String> wokenPeers = [];
  final List<Map<String, dynamic>> notifyMuteRequests = [];

  Future<HubController> createController({
    AppLanguage language = AppLanguage.en,
    Map<String, Object> initialPrefs = const {},
  }) async {
    SharedPreferences.setMockInitialValues(initialPrefs);
    final mock = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/snapshot')) {
        final pendingCount = approvals.where((a) => a['status'] == 'pending').length;
        return http.Response(
          jsonEncode({
            'peers': peers,
            'rooms': [
              {
                'id': 'grp:ops',
                'name': 'Ops Room',
                'members': ['me1', 'bot_z', 'bot_a'],
                'bot_relay': false,
              },
            ],
            'recent_messages': [
              {
                'id': 301,
                'from_id': 'bot_a',
                'from_alias': 'AlphaBot',
                'to_id': 'me1',
                'room_id': 'direct:bot_a',
                'text': 'Unread report waiting',
                'sent_at': '2026-12-08T05:00:00Z',
                'delivered': false,
              },
              {
                'id': 302,
                'from_id': 'me1',
                'from_alias': 'CEO',
                'to_id': 'bot_off',
                'room_id': 'direct:bot_off',
                'text': 'Goodnight archive',
                'sent_at': '2026-12-08T01:00:00Z',
                'delivered': true,
              },
            ],
            'tasks': <Map<String, dynamic>>[],
            'task_counts': <String, int>{},
            'approvals': approvals,
            'pending_approvals_count': pendingCount,
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path.endsWith('/api/approvals')) {
        return http.Response(
          jsonEncode({'approvals': approvals}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      final decideMatch = RegExp(r'/api/approvals/(\d+)/decide$').firstMatch(path);
      if (req.method == 'POST' && decideMatch != null) {
        final id = int.parse(decideMatch.group(1)!);
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final decision = (body['decision'] ?? '').toString();
        final note = (body['note'] ?? '').toString().trim();
        if (decision == 'revised' && note.isEmpty) {
          return http.Response(
            jsonEncode({'error': 'revision_note_required'}),
            400,
            headers: {'content-type': 'application/json'},
          );
        }
        approvalDecisions.add({'id': id, ...body});
        final item = approvals.firstWhere((a) => a['id'] == id);
        item['status'] = decision;
        if (note.isNotEmpty) item['decision_note'] = note;
        return http.Response(
          jsonEncode({'approval': item}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      final notifyMatch = RegExp(r'/api/peers/([^/]+)/notify-mute$').firstMatch(path);
      if (req.method == 'POST' && notifyMatch != null) {
        final peerId = Uri.decodeComponent(notifyMatch.group(1)!);
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        notifyMuteRequests.add({'peer_id': peerId, ...body});
        final peer = peers.firstWhere((p) => p['id'] == peerId);
        peer['notify_muted'] = body['notify_muted'] == true;
        return http.Response(
          jsonEncode({'ok': true, 'peer': peer}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      final wakeMatch = RegExp(r'/api/peers/([^/]+)/wake$').firstMatch(path);
      if (req.method == 'POST' && wakeMatch != null) {
        final peerId = Uri.decodeComponent(wakeMatch.group(1)!);
        wokenPeers.add(peerId);
        return http.Response(
          jsonEncode({'ok': true, 'detail': 'Wake dispatched to $peerId'}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      final muteMatch = RegExp(r'/api/peers/([^/]+)/mute$').firstMatch(path);
      if (req.method == 'POST' && muteMatch != null) {
        final peerId = Uri.decodeComponent(muteMatch.group(1)!);
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final peer = peers.firstWhere((p) => p['id'] == peerId);
        peer['muted'] = body['muted'] == true;
        return http.Response(
          jsonEncode({'ok': true}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.method == 'GET' && path.endsWith('/api/messages')) {
        return http.Response(
          jsonEncode({'messages': <Map<String, dynamic>>[], 'has_more': false}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 200, headers: {'content-type': 'application/json'});
    });

    final controller = HubController(
      enableNotifications: false,
      defaultLanguage: language,
      clientFactory: (profile) => HubApiClient(
        baseUrl: profile.url,
        token: profile.token,
        httpClient: mock,
      ),
    );
    await controller.init();
    await controller.addAndActivateHub(
      url: 'https://hub.example.test',
      token: 'tok',
      name: 'R2 Shell Hub',
    );
    return controller;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Issue #21 — ChatsTab pinned rooms, swipe actions & long-press sheet', () {
    testWidgets('Non-destructive swipe pins/unpins room, persists in SharedPreferences, and skips system rooms', (tester) async {
      final harness = _ChatsPeersR2Harness(multiApprovals: false);
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => ChatsTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // System rooms 'all' and 'history' must NOT be wrapped in Dismissible
      expect(find.byKey(const ValueKey('chat-room-dismissible-all')), findsNothing);
      expect(find.byKey(const ValueKey('chat-room-dismissible-history')), findsNothing);

      // Swipe startToEnd on quiet room direct:bot_off -> pins it non-destructively
      final targetDismissible = find.byKey(
        const ValueKey('chat-room-dismissible-direct:bot_off'),
      );
      expect(targetDismissible, findsOneWidget);
      await tester.drag(targetDismissible, const Offset(350, 0));
      await tester.pumpAndSettle();

      // Still present in widget tree (confirmDismiss returned false!) & pinned header appears
      expect(find.byKey(const ValueKey('chat-room-row-direct:bot_off')), findsOneWidget);
      expect(find.byKey(const ValueKey('chats-pinned-header')), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-pinned-badge-direct:bot_off')), findsOneWidget);

      // Pinned room renders ABOVE Needs You section
      final pinnedY = tester
          .getTopLeft(find.byKey(const ValueKey('chat-room-row-direct:bot_off')))
          .dy;
      final needsYouY = tester
          .getTopLeft(find.byKey(const ValueKey('chats-needs-you-header')))
          .dy;
      expect(pinnedY, lessThan(needsYouY));

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('peers_bridge.pinnedRooms'), contains('direct:bot_off'));

      // Remount verifies persistence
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
      expect(find.byKey(const ValueKey('chats-pinned-header')), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-pinned-badge-direct:bot_off')), findsOneWidget);
    });

    testWidgets('Non-destructive endToStart swipe marks unread room read, then toggles mute; long-press sheet mirrors actions', (tester) async {
      final harness = _ChatsPeersR2Harness(multiApprovals: false);
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => ChatsTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(controller.unreadCountForRoom('direct:bot_a'), greaterThan(0));

      // First endToStart swipe marks direct:bot_a as read
      await tester.drag(
        find.byKey(const ValueKey('chat-room-dismissible-direct:bot_a')),
        const Offset(-350, 0),
      );
      await tester.pumpAndSettle();
      expect(controller.unreadCountForRoom('direct:bot_a'), 0);
      expect(find.byKey(const ValueKey('chat-room-row-direct:bot_a')), findsOneWidget);

      // Let the 2s SnackBar finish before swiping the row near the bottom
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      // Second endToStart swipe (now 0 unread) toggles notify mute on bot_a
      await tester.drag(
        find.byKey(const ValueKey('chat-room-dismissible-direct:bot_a')),
        const Offset(-350, 0),
      );
      await tester.pumpAndSettle();
      expect(controller.peerById('bot_a')?.notifyMuted, isTrue);

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      // Long-press quick action sheet exposes Pin, Mark Read, and Unmute
      await tester.longPress(find.byKey(const ValueKey('chat-room-row-direct:bot_a')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('room-action-pin-direct:bot_a')), findsOneWidget);
      expect(find.byKey(const ValueKey('room-action-read-direct:bot_a')), findsOneWidget);
      expect(find.byKey(const ValueKey('room-action-mute-direct:bot_a')), findsOneWidget);

      final pinTileSize = tester.getSize(
        find.byKey(const ValueKey('room-action-pin-direct:bot_a')),
      );
      expect(pinTileSize.height, greaterThanOrEqualTo(48.0));

      await tester.tap(find.byKey(const ValueKey('room-action-pin-direct:bot_a')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat-pinned-badge-direct:bot_a')), findsOneWidget);
    });
  });

  group('Issue #21 — ChatsTab Multi-Approval Batch Triage Sheet', () {
    testWidgets('Multi-approval banner opens batch sheet, guards empty revise note, and approves/rejects/revises items', (tester) async {
      final harness = _ChatsPeersR2Harness(multiApprovals: true);
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => ChatsTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final triageAllBtn = find.byKey(const ValueKey('chats-triage-all-approvals-btn'));
      expect(triageAllBtn, findsOneWidget);
      final triageBtnSize = tester.getSize(triageAllBtn);
      expect(triageBtnSize.width, greaterThanOrEqualTo(48.0));
      expect(triageBtnSize.height, greaterThanOrEqualTo(48.0));

      // Tapping multi-approval banner opens batch sheet (not ChatRoomScreen)
      await tester.tap(find.byKey(const ValueKey('chats-pending-approvals-banner')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('approval-batch-triage-sheet')), findsOneWidget);
      expect(find.byKey(const ValueKey('batch-approval-card-201')), findsOneWidget);
      expect(find.byKey(const ValueKey('batch-approval-card-202')), findsOneWidget);

      // Gate 1: Revise button is disabled while note is empty
      final revise201Disabled = tester.widget<OutlinedButton>(
        find.byKey(const ValueKey('batch-approval-revise-201')),
      );
      expect(revise201Disabled.onPressed, isNull);

      // 1) Approve #201
      await tester.tap(find.byKey(const ValueKey('batch-approval-approve-201')));
      await tester.pumpAndSettle();
      expect(harness.approvalDecisions.last['id'], 201);
      expect(harness.approvalDecisions.last['decision'], 'approved');
      expect(find.byKey(const ValueKey('batch-approval-card-201')), findsNothing);

      // 2) Reject #202
      await tester.tap(find.byKey(const ValueKey('batch-approval-reject-202')));
      await tester.pumpAndSettle();
      expect(harness.approvalDecisions.last['id'], 202);
      expect(harness.approvalDecisions.last['decision'], 'rejected');

      // 3) Revise #203 after entering non-empty note
      await tester.enterText(
        find.byKey(const ValueKey('batch-approval-note-203')),
        'Scope purge to /assets/* only',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('batch-approval-revise-203')));
      await tester.pumpAndSettle();
      expect(harness.approvalDecisions.last['id'], 203);
      expect(harness.approvalDecisions.last['decision'], 'revised');
      expect(
        harness.approvalDecisions.last['note'],
        'Scope purge to /assets/* only',
      );
      expect(controller.pendingApprovals, isEmpty);

      // Dismiss cleanly without controller leak
      Navigator.of(
        tester.element(find.byKey(const ValueKey('approval-batch-triage-sheet'))),
      ).pop();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('Issue #21 — PeersTab Sort & Peer Quick Action Sheet', () {
    testWidgets('PeersTab sorts by Status, Name, Queued, and Activity deterministically', (tester) async {
      final harness = _ChatsPeersR2Harness(multiApprovals: false);
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => PeersTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Default Status sort: ZetaBot (working) above AlphaBot (idle)
      final zetaStatusY = tester.getTopLeft(find.byKey(const ValueKey('peer-card-bot_z'))).dy;
      final alphaStatusY = tester.getTopLeft(find.byKey(const ValueKey('peer-card-bot_a'))).dy;
      expect(zetaStatusY, lessThan(alphaStatusY));

      // Sort by Name -> AlphaBot above ZetaBot
      await tester.tap(find.byKey(const Key('peers-sort-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('peers-sort-option-name')));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('peer-card-bot_a'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('peer-card-bot_z'))).dy),
      );

      // Sort by Queued -> AlphaBot (5) above ZetaBot (1)
      await tester.tap(find.byKey(const Key('peers-sort-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('peers-sort-option-queued')));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('peer-card-bot_a'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('peer-card-bot_z'))).dy),
      );

      // Sort by Activity -> AlphaBot (05:00Z) above ZetaBot (01:00Z)
      await tester.tap(find.byKey(const Key('peers-sort-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('peers-sort-option-activity')));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('peer-card-bot_a'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('peer-card-bot_z'))).dy),
      );
    });

    testWidgets('Tapping peer card opens quick action sheet with >=48dp rows, Wake for offline, and Chat navigation', (tester) async {
      final harness = _ChatsPeersR2Harness(multiApprovals: false);
      final controller = await harness.createController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => PeersTab(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) Offline peer card opens sheet WITH Wake row
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('peer-card-bot_off')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const ValueKey('peer-card-bot_off')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('peer-quick-action-sheet-bot_off')), findsOneWidget);
      final wakeTile = find.byKey(const ValueKey('peer-quick-wake-bot_off'));
      expect(wakeTile, findsOneWidget);
      expect(tester.getSize(wakeTile).height, greaterThanOrEqualTo(48.0));

      await tester.tap(wakeTile);
      await tester.pumpAndSettle();
      expect(harness.wokenPeers, ['bot_off']);

      // 2) Online peer card opens sheet WITHOUT Wake row, and Chat navigates to ChatRoomScreen
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('peer-card-bot_z')),
        -200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const ValueKey('peer-card-bot_z')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('peer-quick-wake-bot_z')), findsNothing);
      final chatTile = find.byKey(const ValueKey('peer-quick-chat-bot_z'));
      expect(chatTile, findsOneWidget);
      expect(tester.getSize(chatTile).height, greaterThanOrEqualTo(48.0));

      await tester.tap(chatTile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(ChatRoomScreen), findsOneWidget);
    });

    testWidgets('ChatsTab & PeersTab R2 surfaces have WCAG AA contrast, >=48dp controls & ZERO overflow at 360x640 @ 1.3x in light & dark', (tester) async {
      // WCAG AA contrast assertions for light & dark interactive surfaces
      expect(_contrastRatio(Colors.white, AppColors.chatUnreadLight), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.darkBg, AppColors.teal), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.amberLightText, AppColors.lightCard), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(AppColors.roseLightText, AppColors.lightCard), greaterThanOrEqualTo(4.5));

      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      for (final theme in [buildLightTheme(), buildDarkTheme()]) {
        final harness = _ChatsPeersR2Harness(multiApprovals: true);
        final controller = await harness.createController(
          initialPrefs: {
            'peers_bridge.pinnedRooms': ['direct:bot_off'],
          },
        );

        Widget wrapScaled(Widget child) => MaterialApp(
          theme: theme,
          builder: (ctx, w) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(
              textScaler: const TextScaler.linear(1.3),
            ),
            child: w!,
          ),
          home: AnimatedBuilder(
            animation: controller,
            builder: (_, _) => child,
          ),
        );

        // ChatsTab with pinned room + multi-approval banner + batch sheet
        await tester.pumpWidget(wrapScaled(ChatsTab(controller: controller)));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.tap(find.byKey(const ValueKey('chats-triage-all-approvals-btn')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        Navigator.of(
          tester.element(find.byKey(const ValueKey('approval-batch-triage-sheet'))),
        ).pop();
        await tester.pumpAndSettle();

        // PeersTab with sort control + quick action sheet
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pumpWidget(wrapScaled(PeersTab(controller: controller)));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final sortSize = tester.getSize(find.byKey(const Key('peers-sort-btn')));
        expect(sortSize.width, greaterThanOrEqualTo(48.0));
        expect(sortSize.height, greaterThanOrEqualTo(48.0));

        await tester.tap(find.byKey(const ValueKey('peer-label-bot_z')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('peer-quick-action-sheet-bot_z')), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        controller.dispose();
      }
    });
  });
}
