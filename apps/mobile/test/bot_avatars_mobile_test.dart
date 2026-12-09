import 'dart:async';
import 'dart:convert';
import 'dart:io';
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
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/bot_avatar.dart';

double _relativeLuminance(Color c) {
  double lin(double ch) =>
      ch <= 0.03928 ? ch / 12.92 : math.pow((ch + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
}

double _contrastRatio(Color a, Color b) {
  final la = _relativeLuminance(a);
  final lb = _relativeLuminance(b);
  final lighter = math.max(la, lb);
  final darker = math.min(la, lb);
  return (lighter + 0.05) / (darker + 0.05);
}

class _AvatarTestHarness {
  _AvatarTestHarness() {
    peers = [
      {
        'id': 'ceo-1',
        'alias': 'CEO',
        'role': 'human',
        'kind': 'peer',
        'status': 'online',
      },
      {
        'id': 'bot-muse',
        'alias': 'Muse',
        'role': 'muse',
        'kind': 'service',
        'status': 'online',
      },
      {
        'id': 'bot-hermes',
        'alias': 'Hermes',
        'role': 'hermes',
        'kind': 'mcp',
        'status': 'online',
        'avatar_character': 'hermes',
        'avatar_shape': 'squircle',
        'avatar_color': 'ocean',
      },
    ];
  }

  late List<Map<String, dynamic>> peers;
  final List<Map<String, dynamic>> avatarPosts = [];
  final List<StreamController<List<int>>> _sseControllers = [];

  Future<HubController> createController({
    AppLanguage lang = AppLanguage.ko,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final mock = MockClient.streaming((req, bodyStream) async {
      final bodyText = await utf8.decodeStream(bodyStream);
      final path = req.url.path;
      if (req.method == 'GET' && path.endsWith('/api/stream')) {
        final ctrl = StreamController<List<int>>();
        _sseControllers.add(ctrl);
        return http.StreamedResponse(
          ctrl.stream,
          200,
          headers: const {'content-type': 'text/event-stream'},
        );
      }
      if (req.method == 'GET' && path.endsWith('/api/snapshot')) {
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({
                'peers': peers,
                'rooms': const <Map<String, dynamic>>[],
                'recent_messages': [
                  {
                    'id': 101,
                    'from_id': 'bot-muse',
                    'to_id': 'ceo-1',
                    'room_id': 'direct:bot-muse',
                    'text': 'Hello from Muse!',
                    'sent_at': '2026-12-09T04:00:00Z',
                    'delivered': true,
                  },
                ],
                'tasks': const <Map<String, dynamic>>[],
                'task_counts': const {
                  'queued': 0,
                  'in_progress': 0,
                  'review': 0,
                  'done': 0,
                },
                'approvals': const <Map<String, dynamic>>[],
              }),
            ),
          ),
          200,
          headers: const {'content-type': 'application/json'},
        );
      }
      if (req.method == 'GET' && path.endsWith('/api/messages')) {
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({
                'messages': [
                  {
                    'id': 101,
                    'from_id': 'bot-muse',
                    'to_id': 'ceo-1',
                    'room_id': 'direct:bot-muse',
                    'text': 'Hello from Muse!',
                    'sent_at': '2026-12-09T04:00:00Z',
                    'delivered': true,
                  },
                ],
                'has_more': false,
              }),
            ),
          ),
          200,
          headers: const {'content-type': 'application/json'},
        );
      }
      if (req.method == 'POST' && path.endsWith('/avatar')) {
        final decoded = jsonDecode(bodyText) as Map<String, dynamic>;
        final segs = path.split('/');
        final peerId = Uri.decodeComponent(segs[segs.length - 2]);
        avatarPosts.add({'peerId': peerId, 'body': decoded});
        for (final p in peers) {
          if (p['id'] == peerId) {
            p['avatar_character'] = decoded['character'] ?? '';
            p['avatar_shape'] = decoded['shape'] ?? '';
            p['avatar_color'] = decoded['color'] ?? '';
          }
        }
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({
                'ok': true,
                'id': peerId,
                'avatar_character': decoded['character'] ?? '',
                'avatar_shape': decoded['shape'] ?? '',
                'avatar_color': decoded['color'] ?? '',
              }),
            ),
          ),
          200,
          headers: const {'content-type': 'application/json'},
        );
      }
      return http.StreamedResponse(
        Stream.value(utf8.encode('{"ok":true}')),
        200,
        headers: const {'content-type': 'application/json'},
      );
    });

    final controller = HubController(
      enableNotifications: false,
      defaultLanguage: lang,
      maxReconnectAttempts: 0,
      reconnectDelays: const [Duration(milliseconds: 10)],
      standaloneUpdateFetcher: (_) async => null,
      clientFactory: (profile) => HubApiClient(
        baseUrl: profile.url,
        token: profile.token,
        httpClient: mock,
      ),
    );
    await controller.init();
    await controller.addAndActivateHub(
      name: 'Avatar Test Hub',
      url: 'https://hub.example.test',
      token: 'test-token',
    );
    await controller.refresh();
    return controller;
  }

  void dispose() {
    for (final ctrl in _sseControllers) {
      if (!ctrl.isClosed) ctrl.close();
    }
    _sseControllers.clear();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Bot Character Avatars — Assets, Model & Pure Resolver', () {
    test('all 14 canonical PNG assets exist with valid PNG headers', () {
      expect(kBotAvatarCharacters.length, 14);
      expect(kBotAvatarShapes.length, 4);
      expect(kBotAvatarColors.length, 8);
      expect(
        kBotAvatarCharacters.map((c) => c.id).toList(),
        equals([
          'openbot',
          'grokbot',
          'muse',
          'claude',
          'codex',
          'herdr',
          'hermes',
          'nous',
          'pickle',
          'bui',
          'radar',
          'spark',
          'shield',
          'sunbeam',
        ]),
      );
      const pngMagic = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
      for (final spec in kBotAvatarCharacters) {
        final file = File(spec.assetPath);
        expect(
          file.existsSync(),
          isTrue,
          reason: 'Missing bundled asset: ${spec.assetPath}',
        );
        final bytes = file.readAsBytesSync();
        expect(bytes.length, greaterThan(100));
        expect(bytes.sublist(0, 8), equals(pngMagic));
      }
    });

    test('all 8 color palettes meet WCAG AA >= 4.5:1 contrast in dark & light', () {
      for (final c in kBotAvatarColors) {
        final darkRatio = _contrastRatio(c.darkBg, c.darkFg);
        final lightRatio = _contrastRatio(c.lightBg, c.lightFg);
        expect(
          darkRatio,
          greaterThanOrEqualTo(4.5),
          reason: 'Dark palette ${c.id} contrast $darkRatio < 4.5',
        );
        expect(
          lightRatio,
          greaterThanOrEqualTo(4.5),
          reason: 'Light palette ${c.id} contrast $lightRatio < 4.5',
        );
      }
    });

    test('PeerInfo.fromJson parses avatar fields and copyWith preserves/updates them', () {
      final peer = PeerInfo.fromJson({
        'id': 'bot-1',
        'alias': 'Hermes',
        'role': 'mcp',
        'status': 'online',
        'avatar_character': 'hermes',
        'avatar_shape': 'hex',
        'avatar_color': 'ocean',
      });
      expect(peer.avatarCharacter, 'hermes');
      expect(peer.avatarShape, 'hex');
      expect(peer.avatarColor, 'ocean');

      final preserved = peer.copyWith(status: 'offline');
      expect(preserved.avatarCharacter, 'hermes');
      expect(preserved.avatarShape, 'hex');
      expect(preserved.avatarColor, 'ocean');

      final updated = peer.copyWith(
        avatarCharacter: 'nous',
        avatarShape: 'badge',
        avatarColor: 'amber',
      );
      expect(updated.avatarCharacter, 'nous');
      expect(updated.avatarShape, 'badge');
      expect(updated.avatarColor, 'amber');

      final defaultPeer = PeerInfo.fromJson({
        'id': 'bot-2',
        'status': 'online',
      });
      expect(defaultPeer.avatarCharacter, '');
      expect(defaultPeer.avatarShape, '');
      expect(defaultPeer.avatarColor, '');
    });

    test('resolveBotAvatar smart auto-mapping covers all 14 characters including hermes & nous plus overrides & hash fallback', () {
      final cases = <(PeerInfo, String, String)>[
        (const PeerInfo(id: 'p1', alias: 'OpenBot', status: 'online'), 'openbot', 'coral'),
        (const PeerInfo(id: 'p2', alias: 'GrokBot', status: 'online'), 'grokbot', 'indigo'),
        (const PeerInfo(id: 'p3', alias: '뮤즈1', status: 'online'), 'muse', 'mint'),
        (const PeerInfo(id: 'p4', alias: 'Claude Code', status: 'online'), 'claude', 'amber'),
        (const PeerInfo(id: 'p5', alias: 'Codex', status: 'online'), 'codex', 'emerald'),
        (const PeerInfo(id: 'p6', alias: '리드', role: 'herdr', status: 'online'), 'herdr', 'ocean'),
        (const PeerInfo(id: 'p7', alias: '헤르메스', status: 'online'), 'hermes', 'ocean'),
        (const PeerInfo(id: 'p8', alias: 'Hermes Agent', status: 'online'), 'hermes', 'ocean'),
        (const PeerInfo(id: 'p9', alias: 'Nous', status: 'online'), 'nous', 'amber'),
        (const PeerInfo(id: 'p10', alias: '피클', status: 'online'), 'pickle', 'mint'),
        (const PeerInfo(id: 'p11', alias: '부이', status: 'online'), 'bui', 'amber'),
        (const PeerInfo(id: 'p12', alias: '헌터', status: 'online'), 'radar', 'ocean'),
        (const PeerInfo(id: 'p13', alias: '브랜미', status: 'online'), 'spark', 'rose'),
        (const PeerInfo(id: 'p14', alias: '시스', status: 'online'), 'shield', 'slate'),
        (const PeerInfo(id: 'p15', alias: '맥모닝', status: 'online'), 'sunbeam', 'amber'),
      ];

      for (final (peer, expectedChar, expectedColor) in cases) {
        final r = resolveBotAvatar(peer);
        expect(r.character, expectedChar, reason: 'peer=${peer.alias}');
        expect(r.color, expectedColor, reason: 'peer=${peer.alias}');
        expect(r.shape, 'circle');
        expect(r.isCustom, isFalse);
      }

      // Explicit override beats auto inference
      const overridden = PeerInfo(
        id: 'p-muse',
        alias: 'Muse',
        role: 'muse',
        status: 'online',
        avatarCharacter: 'nous',
        avatarShape: 'hex',
        avatarColor: 'rose',
      );
      final rOver = resolveBotAvatar(overridden);
      expect(rOver.character, 'nous');
      expect(rOver.shape, 'hex');
      expect(rOver.color, 'rose');
      expect(rOver.autoCharacter, 'muse');
      expect(rOver.isCustom, isTrue);

      // Deterministic fallback hash for unknown bot
      const custom1 = PeerInfo(id: 'mystery-bot-99', alias: 'Zeta', status: 'online');
      final r1 = resolveBotAvatar(custom1);
      final r2 = resolveBotAvatar(custom1);
      expect(r1, equals(r2));
      expect(kBotAvatarCharacterIds.contains(r1.character), isTrue);
      expect(kBotAvatarColorIds.contains(r1.color), isTrue);
    });

    test('DemoHubApiClient supports updatePeerAvatar cleanly', () async {
      final demo = DemoHubApiClient(korean: true);
      addTearDown(demo.close);
      final resp = await demo.updatePeerAvatar(
        'scout',
        character: 'hermes',
        shape: 'badge',
        color: 'ocean',
      );
      expect(resp['ok'], isTrue);
      expect(resp['avatar_character'], 'hermes');
      expect(resp['avatar_shape'], 'badge');
      expect(resp['avatar_color'], 'ocean');

      final snap = await demo.fetchSnapshot();
      final scout = snap.peers.firstWhere((p) => p.id == 'scout');
      expect(scout.avatarCharacter, 'hermes');
      expect(scout.avatarShape, 'badge');
      expect(scout.avatarColor, 'ocean');
    });
  });

  group('Bot Avatar Picker & Screen Integration', () {
    testWidgets('showBotAvatarPickerSheet selects character/shape/color and calls updatePeerAvatar', (tester) async {
      final harness = _AvatarTestHarness();
      final controller = await harness.createController(lang: AppLanguage.ko);
      addTearDown(() {
        controller.dispose();
        harness.dispose();
      });

      final musePeer = controller.peerById('bot-muse')!;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showBotAvatarPickerSheet(ctx, controller, musePeer),
                child: const Text('Open Picker'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Picker'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('bot-avatar-picker-sheet')), findsOneWidget);
      expect(find.byKey(const ValueKey('bot-avatar-live-preview')), findsOneWidget);
      expect(find.byKey(const ValueKey('bot-avatar-char-auto')), findsOneWidget);

      // Select hermes character
      final hermesTile = find.byKey(const ValueKey('bot-avatar-char-hermes'));
      await tester.ensureVisible(hermesTile);
      await tester.tap(hermesTile);
      await tester.pumpAndSettle();

      // Select hex shape
      final hexChip = find.byKey(const ValueKey('bot-avatar-shape-hex'));
      await tester.ensureVisible(hexChip);
      expect(tester.getSize(hexChip).height, greaterThanOrEqualTo(48));
      await tester.tap(hexChip);
      await tester.pumpAndSettle();

      // Select ocean color swatch
      final oceanSwatch = find.byKey(const ValueKey('bot-avatar-color-ocean'));
      await tester.ensureVisible(oceanSwatch);
      expect(tester.getSize(oceanSwatch).width, greaterThanOrEqualTo(48));
      expect(tester.getSize(oceanSwatch).height, greaterThanOrEqualTo(48));
      await tester.tap(oceanSwatch);
      await tester.pumpAndSettle();

      // Save
      final saveBtn = find.byKey(const ValueKey('bot-avatar-save-btn'));
      expect(tester.getSize(saveBtn).height, greaterThanOrEqualTo(48));
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      expect(harness.avatarPosts.length, 1);
      expect(harness.avatarPosts.single['peerId'], 'bot-muse');
      expect(harness.avatarPosts.single['body'], {
        'character': 'hermes',
        'shape': 'hex',
        'color': 'ocean',
      });
      final updated = controller.peerById('bot-muse')!;
      expect(updated.avatarCharacter, 'hermes');
      expect(updated.avatarShape, 'hex');
      expect(updated.avatarColor, 'ocean');
    });

    testWidgets('PeersTab quick action sheet opens avatar picker & ChatsTab + ChatRoomScreen render BotAvatarWidget', (tester) async {
      final harness = _AvatarTestHarness();
      final controller = await harness.createController(lang: AppLanguage.ko);
      addTearDown(() {
        controller.dispose();
        harness.dispose();
      });

      // 1) PeersTab renders BotAvatarWidget and quick action sheet has 🎨 아바타 꾸미기
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(body: PeersTab(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('peer-card-avatar-bot-muse')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('peer-card-bot-muse')));
      await tester.pumpAndSettle();

      final avatarAction = find.byKey(const ValueKey('peer-quick-avatar-bot-muse'));
      expect(avatarAction, findsOneWidget);
      await tester.ensureVisible(avatarAction);
      await tester.tap(avatarAction);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('bot-avatar-picker-sheet')), findsOneWidget);

      // Dismiss picker
      Navigator.of(
        tester.element(find.byKey(const ValueKey('bot-avatar-picker-sheet'))),
      ).pop();
      await tester.pumpAndSettle();

      // 2) ChatsTab renders BotAvatarWidget on 1:1 bot tile
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: Scaffold(body: ChatsTab(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat-tile-avatar-bot-muse')), findsOneWidget);

      // 3) ChatRoomScreen renders AppBar BotAvatarWidget (tapping opens picker) + message avatar
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatRoomScreen(
            controller: controller,
            roomId: 'direct:bot-muse',
          ),
        ),
      );
      await tester.pumpAndSettle();

      final appBarAvatar = find.byKey(const ValueKey('chat-appbar-bot-avatar-bot-muse'));
      expect(appBarAvatar, findsOneWidget);
      expect(find.byKey(const ValueKey('msg-avatar-101')), findsOneWidget);

      await tester.tap(appBarAvatar);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('bot-avatar-picker-sheet')), findsOneWidget);
    });

    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      testWidgets(
        'zero overflow at physical 360x640 @ 1.3x text scale in ${mode.name} theme',
        (tester) async {
          tester.view.physicalSize = const Size(360, 640);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final errors = <FlutterErrorDetails>[];
          final prevOnError = FlutterError.onError;
          FlutterError.onError = (details) {
            errors.add(details);
          };
          addTearDown(() => FlutterError.onError = prevOnError);

          final harness = _AvatarTestHarness();
          final controller = await harness.createController(
            lang: AppLanguage.ko,
          );
          addTearDown(() {
            controller.dispose();
            harness.dispose();
          });

          final theme = mode == ThemeMode.dark
              ? buildDarkTheme()
              : buildLightTheme();
          final musePeer = controller.peerById('bot-muse')!;

          // A) Avatar picker sheet at 360x640 @ 1.3x
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(ctx).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => ElevatedButton(
                    onPressed: () =>
                        showBotAvatarPickerSheet(ctx, controller, musePeer),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('bot-avatar-picker-sheet')),
            findsOneWidget,
          );
          expect(
            tester
                .getSize(find.byKey(const ValueKey('bot-avatar-random-btn')))
                .height,
            greaterThanOrEqualTo(48),
          );
          expect(
            tester
                .getSize(find.byKey(const ValueKey('bot-avatar-save-btn')))
                .height,
            greaterThanOrEqualTo(48),
          );

          // B) ChatRoomScreen with AppBar bot avatar + incoming bot avatar at 360x640 @ 1.3x
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(ctx).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: child!,
              ),
              home: ChatRoomScreen(
                controller: controller,
                roomId: 'direct:bot-muse',
              ),
            ),
          );
          await tester.pumpAndSettle();

          final overflowErrors = errors
              .where((e) => e.toString().contains('overflowed'))
              .toList();
          expect(
            overflowErrors,
            isEmpty,
            reason: 'Overflow detected in ${mode.name} @ 360x640 1.3x: $overflowErrors',
          );
        },
      );
    }
  });
}
