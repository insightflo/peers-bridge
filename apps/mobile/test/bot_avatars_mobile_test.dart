import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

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

    test('all 8 velvety 3D slime palettes match master spec hexes and guarantee >=7.3:1 eye contrast', () {
      const expected = <String, List<int>>{
        'indigo': [0xFFF0D9FF, 0xFFC89DF8, 0xFF916BE2, 0xFFB38AF0, 0xFFFFF5FF],
        'slate': [0xFFE3EAF7, 0xFFA4B5D0, 0xFF6C7E9E, 0xFF8EA1BE, 0xFFF5F8FF],
        'coral': [0xFFFFDEC9, 0xFFF69D7A, 0xFFD66847, 0xFFE78260, 0xFFFFF5EE],
        'rose': [0xFFFFD4EE, 0xFFF190C8, 0xFFC85C9E, 0xFFDF75B4, 0xFFFFF2FA],
        'mint': [0xFFCEFEE6, 0xFF6EE4B0, 0xFF36B17D, 0xFF51CB96, 0xFFF0FFF7],
        'emerald': [0xFFD9FBC0, 0xFF88DA6A, 0xFF4CA83D, 0xFF69C253, 0xFFF3FFE8],
        'ocean': [0xFFCEF1FF, 0xFF6DC9F6, 0xFF3695D4, 0xFF50B0E6, 0xFFF0FAFF],
        'amber': [0xFFFFF2BF, 0xFFFACD5F, 0xFFDA9825, 0xFFECB340, 0xFFFFFBE8],
      };

      expect(kBotAvatarColors.length, expected.length);
      for (final entry in expected.entries) {
        final p = findBotAvatarColor(entry.key);
        expect(p.id, entry.key);
        expect(p.slimeTop.toARGB32(), entry.value[0], reason: '${entry.key} top');
        expect(p.slimeMid.toARGB32(), entry.value[1], reason: '${entry.key} mid');
        expect(p.slimeDeep.toARGB32(), entry.value[2], reason: '${entry.key} deep');
        expect(p.slimeRim.toARGB32(), entry.value[3], reason: '${entry.key} rim');
        expect(p.slimeGlow.toARGB32(), entry.value[4], reason: '${entry.key} glow');

        final eyeContrast = _contrastRatio(p.slimeMid, SlimeAvatarPainter.kEyeInk);
        expect(
          eyeContrast,
          greaterThanOrEqualTo(7.3),
          reason: 'Slime mid ${entry.key} vs charcoal eye contrast $eyeContrast < 7.3',
        );
      }
    });

    test('all 4 buildSlimeBodyPathForShape silhouettes are distinct, match shape labels/highlights, and trigger shouldRepaint on shape change', () {
      const expectedLabels = <String, (String, String)>{
        'circle': ('원형', 'Circle'),
        'squircle': ('네모', 'Square'),
        'hex': ('육각', 'Hexagon'),
        'badge': ('물결', 'Scallop'),
      };
      expect(kBotAvatarShapes.map((s) => s.id).toList(), ['circle', 'squircle', 'hex', 'badge']);
      for (final spec in kBotAvatarShapes) {
        final pair = expectedLabels[spec.id]!;
        expect(spec.nameKo, pair.$1, reason: '${spec.id} KO label');
        expect(spec.nameEn, pair.$2, reason: '${spec.id} EN label');
      }

      // Verify exact Web-parity cushion highlights per body shape.
      expect(findBotAvatarShape('circle').highlight.cx, 36);
      expect(findBotAvatarShape('circle').highlight.cy, 26);
      expect(findBotAvatarShape('circle').highlight.rx, 19);
      expect(findBotAvatarShape('circle').highlight.ry, 10);
      expect(findBotAvatarShape('circle').highlight.rotationDeg, -28);

      expect(findBotAvatarShape('squircle').highlight.cx, 35);
      expect(findBotAvatarShape('squircle').highlight.cy, 25);
      expect(findBotAvatarShape('squircle').highlight.rx, 22);
      expect(findBotAvatarShape('squircle').highlight.ry, 10);
      expect(findBotAvatarShape('squircle').highlight.rotationDeg, -22);

      expect(findBotAvatarShape('hex').highlight.cx, 37);
      expect(findBotAvatarShape('hex').highlight.cy, 25);
      expect(findBotAvatarShape('hex').highlight.rx, 19);
      expect(findBotAvatarShape('hex').highlight.ry, 10);
      expect(findBotAvatarShape('hex').highlight.rotationDeg, -24);

      expect(findBotAvatarShape('badge').highlight.cx, 37);
      expect(findBotAvatarShape('badge').highlight.cy, 27);
      expect(findBotAvatarShape('badge').highlight.rx, 18);
      expect(findBotAvatarShape('badge').highlight.ry, 9);
      expect(findBotAvatarShape('badge').highlight.rotationDeg, -24);

      // Compute dense point-in-path silhouette signatures to prove all 4 body
      // paths are geometrically distinct for the same character ('openbot').
      final signatures = <String, String>{};
      final lengths = <String, double>{};
      final palette = findBotAvatarColor('coral');

      for (final shapeSpec in kBotAvatarShapes) {
        final path = buildSlimeBodyPathForShape(shapeSpec.id);
        expect(identical(buildSlimeBodyPath(shapeSpec.id), path), isTrue);
        final bounds = path.getBounds();
        expect(bounds.isEmpty, isFalse, reason: '${shapeSpec.id} path empty');
        expect(bounds.left, greaterThanOrEqualTo(8.0), reason: '${shapeSpec.id} left');
        expect(bounds.right, lessThanOrEqualTo(92.0), reason: '${shapeSpec.id} right');
        expect(bounds.top, greaterThanOrEqualTo(7.5), reason: '${shapeSpec.id} top');
        expect(bounds.bottom, lessThanOrEqualTo(92.5), reason: '${shapeSpec.id} bottom');

        final buf = StringBuffer();
        for (var y = 10.0; y <= 90.0; y += 2.0) {
          for (var x = 10.0; x <= 90.0; x += 2.0) {
            buf.write(path.contains(Offset(x, y)) ? '1' : '0');
          }
        }
        signatures[shapeSpec.id] = buf.toString();

        var totalLen = 0.0;
        for (final metric in path.computeMetrics()) {
          totalLen += metric.length;
        }
        lengths[shapeSpec.id] = totalLen;
        expect(totalLen, greaterThan(200.0));

        // Paint same character ('openbot') in every shape & state with balanced save/restore.
        for (final state in BotSlimeState.values) {
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder);
          final initialSaves = canvas.getSaveCount();
          final painter = SlimeAvatarPainter(
            character: 'openbot',
            shape: shapeSpec.id,
            palette: palette,
            slimeState: state,
            progress: state == BotSlimeState.online ? 0.88 : 0.35,
          );
          painter.paint(canvas, const Size(76, 76));
          expect(
            canvas.getSaveCount(),
            initialSaves,
            reason: 'Unbalanced canvas save/restore for ${shapeSpec.id}/${state.name}',
          );
          final picture = recorder.endRecording();
          picture.dispose();
        }
      }

      expect(
        signatures.values.toSet().length,
        4,
        reason: 'All 4 body shapes must produce 4 distinct geometric silhouettes',
      );
      expect(lengths.values.every((len) => len > 200.0), isTrue);
      // Spot-check defining silhouette geometry: squircle fills corners outside circle,
      // and hex reaches a taller vertical span [8..92] than circle [9..91] and squircle [10..90].
      expect(
        buildSlimeBodyPathForShape('squircle').contains(const Offset(80, 20)),
        isTrue,
      );
      expect(
        buildSlimeBodyPathForShape('circle').contains(const Offset(80, 20)),
        isFalse,
      );
      expect(
        buildSlimeBodyPathForShape('hex').getBounds().top,
        lessThan(buildSlimeBodyPathForShape('circle').getBounds().top),
      );
      expect(
        buildSlimeBodyPathForShape('circle').getBounds().top,
        lessThan(buildSlimeBodyPathForShape('squircle').getBounds().top),
      );

      // Verify SlimeAvatarPainter.shouldRepaint responds immediately to shape changes.
      final basePainter = SlimeAvatarPainter(
        character: 'openbot',
        shape: 'circle',
        palette: palette,
      );
      final samePainter = SlimeAvatarPainter(
        character: 'openbot',
        shape: 'circle',
        palette: palette,
      );
      expect(basePainter.shouldRepaint(samePainter), isFalse);

      for (final otherShape in const ['squircle', 'hex', 'badge']) {
        final morphedPainter = SlimeAvatarPainter(
          character: 'openbot',
          shape: otherShape,
          palette: palette,
        );
        expect(
          morphedPainter.shouldRepaint(basePainter),
          isTrue,
          reason: 'shouldRepaint must return true when shape changes circle -> $otherShape',
        );
        expect(
          basePainter.shouldRepaint(morphedPainter),
          isTrue,
          reason: 'shouldRepaint must return true when shape changes $otherShape -> circle',
        );
      }
    });

    test('all 14 SlimeAvatarPainter character eye styles build valid paths and paint cleanly across all shapes, palettes & states', () {
      final eyeStyles = <SlimeEyeStyle>{};
      for (var i = 0; i < kBotAvatarCharacters.length; i++) {
        final spec = kBotAvatarCharacters[i];
        eyeStyles.add(spec.eyeStyle);
        final path = buildSlimeBodyPath(spec.id);
        final bounds = path.getBounds();
        expect(bounds.isEmpty, isFalse, reason: '${spec.id} path empty');
        expect(bounds.left, greaterThanOrEqualTo(6.0), reason: '${spec.id} left');
        expect(bounds.right, lessThanOrEqualTo(94.0), reason: '${spec.id} right');
        expect(bounds.top, greaterThanOrEqualTo(8.0), reason: '${spec.id} top');
        expect(bounds.bottom, lessThanOrEqualTo(93.0), reason: '${spec.id} bottom');

        // Paint each character across all 3 states & rotating shapes/palettes onto a real Canvas.
        final shapeId = kBotAvatarShapes[i % kBotAvatarShapes.length].id;
        for (final state in BotSlimeState.values) {
          final palette = kBotAvatarColors[spec.id.hashCode.abs() % kBotAvatarColors.length];
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder);
          final initialSaves = canvas.getSaveCount();
          final painter = SlimeAvatarPainter(
            character: spec.id,
            shape: shapeId,
            palette: palette,
            slimeState: state,
            progress: state == BotSlimeState.online ? 0.88 : 0.35,
          );
          painter.paint(canvas, const Size(76, 76));
          expect(canvas.getSaveCount(), initialSaves);
          final picture = recorder.endRecording();
          picture.dispose();
        }
      }
      expect(eyeStyles.length, 14);
    });

    test('resolveBotSlimeState and SlimeAvatarPainter motion curves handle online, busy, and offline', () {
      expect(resolveBotSlimeState(status: 'offline'), BotSlimeState.offline);
      expect(
        resolveBotSlimeState(status: 'OFFLINE', isBusy: true),
        BotSlimeState.offline,
      );
      expect(resolveBotSlimeState(status: 'busy'), BotSlimeState.busy);
      expect(
        resolveBotSlimeState(status: 'online', isBusy: true),
        BotSlimeState.busy,
      );
      expect(
        resolveBotSlimeState(status: 'online', activity: 'working'),
        BotSlimeState.busy,
      );
      expect(resolveBotSlimeState(status: 'online'), BotSlimeState.online);
      expect(resolveBotSlimeState(), BotSlimeState.online);

      final blinkFrame = SlimeAvatarPainter.computeMotionFrame(
        state: BotSlimeState.online,
        t: 0.88,
        animated: true,
      );
      expect(blinkFrame.eyeScaleY, closeTo(0.08, 0.02));

      final openFrame = SlimeAvatarPainter.computeMotionFrame(
        state: BotSlimeState.online,
        t: 0.0,
        animated: true,
      );
      expect(openFrame.eyeScaleY, 1.0);

      final busyFrame = SlimeAvatarPainter.computeMotionFrame(
        state: BotSlimeState.busy,
        t: 0.25,
        animated: true,
      );
      expect(busyFrame.bodyScaleX, greaterThan(1.05));
      expect(busyFrame.bodyScaleY, lessThan(0.95));

      final busyGlance = SlimeAvatarPainter.computeMotionFrame(
        state: BotSlimeState.busy,
        t: 0.0,
        animated: true,
      );
      expect(busyGlance.eyeDx.abs(), greaterThan(2.0));

      final offlineStatic = SlimeAvatarPainter.computeMotionFrame(
        state: BotSlimeState.offline,
        t: 0.5,
        animated: false,
      );
      expect(offlineStatic.bodyScaleX, greaterThan(1.0));
      expect(offlineStatic.bodyScaleY, lessThan(1.0));
      expect(offlineStatic.bodyDy, greaterThan(0.0));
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

      // Verify KO body-shape labels and mini 22dp non-animated slime chips
      for (final (shapeId, koLabel) in const [
        ('circle', '원형'),
        ('squircle', '네모'),
        ('hex', '육각'),
        ('badge', '물결'),
      ]) {
        final chipFinder = find.byKey(ValueKey('bot-avatar-shape-$shapeId'));
        await tester.ensureVisible(chipFinder);
        expect(tester.getSize(chipFinder).height, greaterThanOrEqualTo(48));
        expect(
          find.descendant(of: chipFinder, matching: find.text(koLabel)),
          findsOneWidget,
        );
        final miniPreviewFinder = find.byKey(
          ValueKey('bot-avatar-shape-preview-$shapeId'),
        );
        expect(miniPreviewFinder, findsOneWidget);
        final miniWidget = tester.widget<BotAvatarWidget>(miniPreviewFinder);
        expect(miniWidget.size, 22);
        expect(miniWidget.animate, isFalse);
      }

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

      // Select ocean color swatch and verify live slime preview, tiles, and shape chips update
      final oceanSwatch = find.byKey(const ValueKey('bot-avatar-color-ocean'));
      await tester.ensureVisible(oceanSwatch);
      expect(tester.getSize(oceanSwatch).width, greaterThanOrEqualTo(48));
      expect(tester.getSize(oceanSwatch).height, greaterThanOrEqualTo(48));
      await tester.tap(oceanSwatch);
      await tester.pumpAndSettle();

      SlimeAvatarPainter painterIn(Finder ancestor) {
        final cp = tester.widget<CustomPaint>(
          find
              .descendant(of: ancestor, matching: find.byType(CustomPaint))
              .first,
        );
        return cp.painter! as SlimeAvatarPainter;
      }

      SlimeAvatarPainter previewPainter() =>
          painterIn(find.byKey(const ValueKey('bot-avatar-live-preview')));

      expect(previewPainter().character, 'hermes');
      expect(previewPainter().shape, 'hex');
      expect(previewPainter().palette.id, 'ocean');

      // Every character tile reflects the selected draft shape + draft color immediately.
      final openbotTile = find.byKey(const ValueKey('bot-avatar-char-openbot'));
      await tester.ensureVisible(openbotTile);
      final tilePainter = painterIn(openbotTile);
      expect(tilePainter.character, 'openbot');
      expect(tilePainter.shape, 'hex');
      expect(tilePainter.palette.id, 'ocean');

      // Each of the 4 mini shape chip slimes shows its own body shape + draft eyes & color.
      for (final shapeId in const ['circle', 'squircle', 'hex', 'badge']) {
        final miniPainter = painterIn(
          find.byKey(ValueKey('bot-avatar-shape-preview-$shapeId')),
        );
        expect(miniPainter.shape, shapeId);
        expect(miniPainter.character, 'hermes');
        expect(miniPainter.palette.id, 'ocean');
        expect(miniPainter.isAnimating, isFalse);
      }

      // Test 3-chip state preview row (Online / Busy / Sleep, >=48dp)
      final busyChip = find.byKey(const ValueKey('bot-avatar-preview-state-busy'));
      final sleepChip = find.byKey(const ValueKey('bot-avatar-preview-state-offline'));
      final onlineChip = find.byKey(const ValueKey('bot-avatar-preview-state-online'));
      expect(tester.getSize(onlineChip).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(busyChip).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(sleepChip).height, greaterThanOrEqualTo(48));

      await tester.tap(busyChip);
      await tester.pumpAndSettle();
      expect(previewPainter().slimeState, BotSlimeState.busy);

      await tester.tap(sleepChip);
      await tester.pumpAndSettle();
      expect(previewPainter().slimeState, BotSlimeState.offline);

      await tester.tap(onlineChip);
      await tester.pumpAndSettle();
      expect(previewPainter().slimeState, BotSlimeState.online);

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

    testWidgets('BotAvatarWidget renders frameless slimes across all 4 body shapes & 14 eye styles, offline sleepy state, forceAnimateInTest frames, and disableAnimations safety', (tester) async {
      SlimeAvatarPainter painterInside(Key key) {
        final finder = find.byKey(key);
        // Frameless floating 3D slime: zero outer ClipOval/ClipRRect/ClipPath backdrop,
        // and a single CustomPaint painting SlimeAvatarPainter directly.
        expect(
          find.descendant(of: finder, matching: find.byType(ClipOval)),
          findsNothing,
        );
        expect(
          find.descendant(of: finder, matching: find.byType(ClipRRect)),
          findsNothing,
        );
        expect(
          find.descendant(of: finder, matching: find.byType(ClipPath)),
          findsNothing,
        );
        final cpFinder = find.descendant(
          of: finder,
          matching: find.byType(CustomPaint),
        );
        expect(cpFinder, findsOneWidget);
        final cp = tester.widget<CustomPaint>(cpFinder);
        return cp.painter! as SlimeAvatarPainter;
      }

      // 1) Render all 4 body shapes for the same character ('openbot') + all 14 character
      //    eye styles + offline sleepy state safely with pumpAndSettle().
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final shapeSpec in kBotAvatarShapes)
                    BotAvatarWidget(
                      key: ValueKey('slime-shape-${shapeSpec.id}'),
                      characterOverride: 'openbot',
                      shapeOverride: shapeSpec.id,
                      colorOverride: 'coral',
                      size: 48,
                    ),
                  for (var i = 0; i < kBotAvatarCharacters.length; i++)
                    BotAvatarWidget(
                      key: ValueKey('slime-grid-${kBotAvatarCharacters[i].id}'),
                      characterOverride: kBotAvatarCharacters[i].id,
                      shapeOverride:
                          kBotAvatarShapes[i % kBotAvatarShapes.length].id,
                      colorOverride:
                          kBotAvatarColors[i % kBotAvatarColors.length].id,
                      size: 44,
                    ),
                  const BotAvatarWidget(
                    key: ValueKey('slime-offline-explicit'),
                    characterOverride: 'grokbot',
                    shapeOverride: 'squircle',
                    colorOverride: 'slate',
                    slimeState: BotSlimeState.offline,
                    size: 48,
                  ),
                  const BotAvatarWidget(
                    key: ValueKey('slime-offline-peer'),
                    peer: PeerInfo(
                      id: 'sleepy-bot',
                      alias: 'Muse',
                      status: 'offline',
                    ),
                    size: 48,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      for (final shapeSpec in kBotAvatarShapes) {
        final key = ValueKey('slime-shape-${shapeSpec.id}');
        final p = painterInside(key);
        expect(p.character, 'openbot');
        expect(p.shape, shapeSpec.id);
        expect(p.palette.id, 'coral');
        expect(tester.getSize(find.byKey(key)), const Size(48, 48));
      }

      for (var i = 0; i < kBotAvatarCharacters.length; i++) {
        final charId = kBotAvatarCharacters[i].id;
        final p = painterInside(ValueKey('slime-grid-$charId'));
        expect(p.character, charId);
        expect(p.shape, kBotAvatarShapes[i % kBotAvatarShapes.length].id);
        expect(p.palette.id, kBotAvatarColors[i % kBotAvatarColors.length].id);
        expect(p.slimeState, BotSlimeState.online);
        // Default TestWidgetsFlutterBinding skips unbounded ticker for pumpAndSettle safety.
        expect(p.isAnimating, isFalse);
      }

      final offlineExplicit = painterInside(
        const ValueKey('slime-offline-explicit'),
      );
      expect(offlineExplicit.shape, 'squircle');
      expect(offlineExplicit.slimeState, BotSlimeState.offline);
      expect(offlineExplicit.isAnimating, isFalse);

      final offlinePeer = painterInside(const ValueKey('slime-offline-peer'));
      expect(offlinePeer.slimeState, BotSlimeState.offline);

      // 2) forceAnimateInTest: true advances animation frames on pump(500ms).
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: const Scaffold(
            body: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  BotAvatarWidget(
                    key: ValueKey('slime-live-online'),
                    characterOverride: 'openbot',
                    colorOverride: 'indigo',
                    slimeState: BotSlimeState.online,
                    forceAnimateInTest: true,
                    size: 64,
                  ),
                  BotAvatarWidget(
                    key: ValueKey('slime-live-busy'),
                    characterOverride: 'spark',
                    colorOverride: 'coral',
                    slimeState: BotSlimeState.busy,
                    forceAnimateInTest: true,
                    size: 64,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final onlinePainter = painterInside(const ValueKey('slime-live-online'));
      final busyPainter = painterInside(const ValueKey('slime-live-busy'));
      expect(onlinePainter.isAnimating, isTrue);
      expect(busyPainter.isAnimating, isTrue);
      final onlineStart = onlinePainter.effectiveProgress;
      final busyStart = busyPainter.effectiveProgress;

      await tester.pump(const Duration(milliseconds: 500));
      final onlineAfter = onlinePainter.effectiveProgress;
      final busyAfter = busyPainter.effectiveProgress;
      expect(onlineAfter, isNot(equals(onlineStart)));
      expect(busyAfter, isNot(equals(busyStart)));

      // 3) disableAnimations: true keeps slime static even with forceAnimateInTest: true.
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: const Scaffold(
              body: Center(
                child: BotAvatarWidget(
                  key: ValueKey('slime-reduced-motion'),
                  characterOverride: 'openbot',
                  colorOverride: 'mint',
                  slimeState: BotSlimeState.busy,
                  forceAnimateInTest: true,
                  size: 64,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final reducedPainter = painterInside(
        const ValueKey('slime-reduced-motion'),
      );
      expect(reducedPainter.isAnimating, isFalse);
      expect(reducedPainter.animation, isNull);
      expect(reducedPainter.effectiveProgress, 0.0);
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
          for (final stateKey in const [
            ValueKey('bot-avatar-preview-state-online'),
            ValueKey('bot-avatar-preview-state-busy'),
            ValueKey('bot-avatar-preview-state-offline'),
          ]) {
            expect(
              tester.getSize(find.byKey(stateKey)).height,
              greaterThanOrEqualTo(48),
            );
            await tester.tap(find.byKey(stateKey));
            await tester.pumpAndSettle();
          }
          for (final shapeId in const ['circle', 'squircle', 'hex', 'badge']) {
            final chip = find.byKey(ValueKey('bot-avatar-shape-$shapeId'));
            await tester.ensureVisible(chip);
            expect(tester.getSize(chip).height, greaterThanOrEqualTo(48));
            await tester.tap(chip);
            await tester.pumpAndSettle();
          }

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
