import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

class _R4FakeHub {
  _R4FakeHub({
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
               'text': '기본 메시지입니다.',
               'sent_at': '2026-12-09T01:00:00Z',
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
  _R4FakeHub fake, {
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

  group('Issue #41 — Room Media, Files & Links Gallery Bottom Sheet', () {
    testWidgets(
      'extracts images, non-image files, and sanitized safe URLs newest-first, deduplicates per (msg, url), filters with >=48dp ChoiceChips, copies links, and opens attachments',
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

        final launchedUris = <Uri>[];
        final fake = _R4FakeHub(
          messages: [
            {
              'id': 10,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text':
                  '문서 참고: [배포 가이드](https://docs.example.com/guide). 중복 링크 (https://docs.example.com/guide), 위험 링크 [xss](javascript:alert(1)) 및 [proto](//evil.example/a).',
              'sent_at': '2026-12-09T01:00:00Z',
              'delivered': 1,
              'attachments': [
                {
                  'id': 'att-img-1',
                  'name': 'architecture.png',
                  'size': 24576,
                  'mime': 'image/png',
                },
              ],
            },
            {
              'id': 11,
              'from_id': 'me1',
              'from_alias': 'CEO',
              'to_id': 'b1',
              'room_id': 'direct:b1',
              'text':
                  '리포트 확인 https://status.example.com/v2],; 그리고 <https://api.example.com/health> 및 [내부스펙](/docs/api).',
              'sent_at': '2026-12-09T02:00:00Z',
              'delivered': 1,
              'attachments': [
                {
                  'id': 'att-pdf-1',
                  'name': 'quarterly-report.pdf',
                  'size': 102400,
                  'mime': 'application/pdf',
                },
              ],
            },
            {
              'id': 12,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '최신 확인: https://docs.example.com/guide!',
              'sent_at': '2026-12-09T03:00:00Z',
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
            home: ChatRoomScreen(
              controller: controller,
              roomId: 'direct:b1',
              attachmentLauncher: (uri) async {
                launchedUris.add(uri);
                return true;
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Open overflow menu and verify gallery entry + count badge (1 img + 1 pdf + 5 safe deduped links = 7).
        await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-room-gallery-action')),
          findsOneWidget,
        );
        final badgeFinder = find.byKey(
          const ValueKey('chat-room-gallery-badge'),
        );
        expect(badgeFinder, findsOneWidget);
        expect(
          find.descendant(of: badgeFinder, matching: find.text('7')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('chat-room-gallery-action')),
        );
        await tester.pumpAndSettle();

        final gallerySheet = find.byKey(const ValueKey('room-gallery-sheet'));
        expect(gallerySheet, findsOneWidget);

        // Verify all 3 filter ChoiceChips exist and have >= 48dp height.
        for (final chipKey in const [
          ValueKey('gallery-filter-all'),
          ValueKey('gallery-filter-media'),
          ValueKey('gallery-filter-links'),
        ]) {
          final chipFinder = find.byKey(chipKey);
          expect(chipFinder, findsOneWidget);
          expect(
            tester.getSize(chipFinder).height,
            greaterThanOrEqualTo(48.0),
            reason: '$chipKey must be >= 48dp tall',
          );
        }

        // Unsafe URLs must never appear inside the gallery sheet.
        expect(
          find.descendant(
            of: gallerySheet,
            matching: find.textContaining('javascript:'),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: gallerySheet,
            matching: find.textContaining('evil.example'),
          ),
          findsNothing,
        );

        // Newest-first ordering: msg 12 link appears above msg 11 pdf.
        final newestLink = find.byKey(const ValueKey('gallery-item-link-12-0'));
        final midPdf = find.byKey(const ValueKey('gallery-item-att-11-0'));
        expect(newestLink, findsOneWidget);
        expect(midPdf, findsOneWidget);
        expect(
          tester.getTopLeft(newestLink).dy,
          lessThan(tester.getTopLeft(midPdf).dy),
        );

        // Filter to Links only -> attachments hidden, sanitized URLs present inside gallery sheet.
        await tester.tap(find.byKey(const ValueKey('gallery-filter-links')));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: gallerySheet,
            matching: find.text('architecture.png'),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: gallerySheet,
            matching: find.text('quarterly-report.pdf'),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: gallerySheet,
            matching: find.text('https://status.example.com/v2'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: gallerySheet,
            matching: find.text('https://api.example.com/health'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: gallerySheet, matching: find.text('/docs/api')),
          findsOneWidget,
        );

        // Tap link -> copies sanitized URL (without trailing '],;') to clipboard with SnackBar.
        await tester.tap(find.byKey(const ValueKey('gallery-item-link-11-0')));
        await tester.pumpAndSettle();
        expect(copiedClipboardText, 'https://status.example.com/v2');
        expect(find.byType(SnackBar), findsOneWidget);

        // Filter to Media & Files -> only image + pdf shown inside gallery sheet.
        await tester.tap(find.byKey(const ValueKey('gallery-filter-media')));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: gallerySheet,
            matching: find.text('quarterly-report.pdf'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: gallerySheet,
            matching: find.text('architecture.png'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: gallerySheet,
            matching: find.text('https://status.example.com/v2'),
          ),
          findsNothing,
        );

        // Tap attachment -> pops gallery and invokes attachmentLauncher.
        await tester.tap(find.byKey(const ValueKey('gallery-item-att-11-0')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('room-gallery-sheet')), findsNothing);
        expect(launchedUris.length, 1);
        expect(launchedUris.single.toString(), contains('att-pdf-1'));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'Jump to message button (>=48x48dp) pops _RoomGallerySheet first and scrolls to + highlights offscreen source message',
      (tester) async {
        final messages = <Map<String, dynamic>>[
          {
            'id': 1,
            'from_id': 'b1',
            'from_alias': '운영봇',
            'to_id': 'me1',
            'room_id': 'direct:b1',
            'text': '초기 아키텍처 문서: https://early.example.com/spec',
            'sent_at': '2026-12-09T00:01:00Z',
            'delivered': 1,
          },
          for (var i = 2; i <= 45; i++)
            {
              'id': i,
              'from_id': i.isEven ? 'me1' : 'b1',
              'from_alias': i.isEven ? 'CEO' : '운영봇',
              'to_id': i.isEven ? 'b1' : 'me1',
              'room_id': 'direct:b1',
              'text': '중간 대화 메시지 #$i — 스크롤 오프스크린 테스트용 본문입니다.',
              'sent_at':
                  '2026-12-09T01:${(i % 60).toString().padLeft(2, '0')}:00Z',
              'delivered': 1,
            },
        ];
        final fake = _R4FakeHub(messages: messages);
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

        // Message #1 is offscreen at the top of the 45-message list.
        expect(find.byKey(const ValueKey('msg-bubble-1')), findsNothing);

        await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('chat-room-gallery-action')),
        );
        await tester.pumpAndSettle();

        final jumpBtn = find.byKey(const ValueKey('gallery-jump-link-1-0'));
        expect(jumpBtn, findsOneWidget);
        final jumpSize = tester.getSize(jumpBtn);
        expect(jumpSize.width, greaterThanOrEqualTo(48.0));
        expect(jumpSize.height, greaterThanOrEqualTo(48.0));
        expect(
          find.descendant(of: jumpBtn, matching: find.byType(Tooltip)),
          findsOneWidget,
        );

        await tester.tap(jumpBtn);
        await tester.pumpAndSettle();

        // Gallery sheet popped BEFORE jump, and offscreen message #1 is now mounted & highlighted.
        expect(find.byKey(const ValueKey('room-gallery-sheet')), findsNothing);
        final msg1Bubble = find.byKey(const ValueKey('msg-bubble-1'));
        expect(msg1Bubble, findsOneWidget);
        final container = tester.widget<AnimatedContainer>(msg1Bubble);
        expect(
          (container.decoration! as BoxDecoration).border,
          Border.all(color: AppColors.teal, width: 1.8),
        );

        await tester.pump(const Duration(milliseconds: 1300));
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'shows clean actionable empty state (EN) with no count badge when room has zero media, files, or links',
      (tester) async {
        final fake = _R4FakeHub(
          messages: [
            {
              'id': 1,
              'from_id': 'b1',
              'from_alias': 'OpsBot',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': 'Plain status update with no links or attachments.',
              'sent_at': '2026-12-09T01:00:00Z',
              'delivered': 1,
            },
          ],
        );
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
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
        await tester.pumpAndSettle();
        expect(find.text('Media, Files & Links'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('chat-room-gallery-badge')),
          findsNothing,
        );

        await tester.tap(
          find.byKey(const ValueKey('chat-room-gallery-action')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('room-gallery-empty-state')),
          findsOneWidget,
        );
        final ctaFinder = find.byKey(const ValueKey('room-gallery-empty-cta'));
        expect(ctaFinder, findsOneWidget);
        expect(find.text('Back to chat'), findsOneWidget);
        expect(tester.getSize(ctaFinder).height, greaterThanOrEqualTo(48.0));

        await tester.tap(ctaFinder);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('room-gallery-sheet')), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('Issue #42 — Fullscreen Code & Markdown Artifact Reader Sheet', () {
    testWidgets(
      'fenced code block renders >=48x48dp code-artifact-expand-btn beside Copy, opens _CodeArtifactSheet with line numbers, wrap toggle, and 1-tap clipboard copy',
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

        const codeSnippet =
            'Future<void> deployRelease(String version) async {\n'
            '  final config = loadConfig(environment: "production", verboseLoggingEnabled: true);\n'
            '  await verifyArtifactSignature(version, config);\n'
            '}';
        final fake = _R4FakeHub(
          messages: [
            {
              'id': 20,
              'from_id': 'b1',
              'from_alias': '운영봇',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '배포 스크립트입니다:\n```dart\n$codeSnippet\n```',
              'sent_at': '2026-12-09T01:10:00Z',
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
            theme: buildDarkTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        final copyBtn = find.byKey(const ValueKey('code-block-copy-btn'));
        final expandBtn = find.byKey(
          const ValueKey('code-artifact-expand-btn'),
        );
        expect(copyBtn, findsOneWidget);
        expect(expandBtn, findsOneWidget);
        expect(tester.getSize(expandBtn).width, greaterThanOrEqualTo(48.0));
        expect(tester.getSize(expandBtn).height, greaterThanOrEqualTo(48.0));
        expect(
          find.descendant(of: expandBtn, matching: find.byType(Tooltip)),
          findsOneWidget,
        );

        await tester.tap(expandBtn);
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('code-artifact-sheet')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('code-artifact-line-count')),
            matching: find.text('4줄'),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('code-artifact-line-numbers')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('code-artifact-horizontal-scroll')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('code-artifact-selectable-code')),
          findsOneWidget,
        );

        // Toggle line wrap ON -> switches to wrapped ListView with SelectableText per line.
        final wrapToggle = find.byKey(
          const ValueKey('code-artifact-wrap-toggle'),
        );
        expect(wrapToggle, findsOneWidget);
        expect(tester.getSize(wrapToggle).height, greaterThanOrEqualTo(48.0));
        await tester.tap(wrapToggle);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('code-artifact-wrapped-list')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('code-artifact-horizontal-scroll')),
          findsNothing,
        );
        expect(find.byType(SelectableText), findsWidgets);

        // Toggle line wrap OFF -> restores horizontal scroll cleanly.
        await tester.tap(wrapToggle);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('code-artifact-horizontal-scroll')),
          findsOneWidget,
        );

        // 1-tap Copy button copies exact code & shows SnackBar.
        final sheetCopyBtn = find.byKey(
          const ValueKey('code-artifact-copy-btn'),
        );
        expect(sheetCopyBtn, findsOneWidget);
        expect(tester.getSize(sheetCopyBtn).height, greaterThanOrEqualTo(48.0));
        await tester.tap(sheetCopyBtn);
        await tester.pumpAndSettle();

        expect(copiedClipboardText, codeSnippet);
        expect(find.byType(SnackBar), findsOneWidget);

        // Close sheet cleanly.
        await tester.tap(
          find.byKey(const ValueKey('code-artifact-close-btn')),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('code-artifact-sheet')), findsNothing);

        await tester.pump(const Duration(milliseconds: 1700));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      '_showMessageActions offers Read Fullscreen only for >=300-char or fenced-code messages and opens distraction-free _MarkdownReaderSheet',
      (tester) async {
        final longText = List.generate(
          10,
          (i) =>
              'Section ${i + 1}: Detailed operational report summarizing deployment verification metrics and health checks.',
        ).join('\n');
        expect(longText.length, greaterThanOrEqualTo(300));

        final fake = _R4FakeHub(
          messages: [
            {
              'id': 30,
              'from_id': 'b1',
              'from_alias': 'OpsBot',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': 'Short ok.',
              'sent_at': '2026-12-09T01:00:00Z',
              'delivered': 1,
            },
            {
              'id': 31,
              'from_id': 'b1',
              'from_alias': 'OpsBot',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': '```python\nprint("hello")\n```',
              'sent_at': '2026-12-09T01:05:00Z',
              'delivered': 1,
            },
            {
              'id': 32,
              'from_id': 'b1',
              'from_alias': 'OpsBot',
              'to_id': 'me1',
              'room_id': 'direct:b1',
              'text': longText,
              'sent_at': '2026-12-09T01:10:00Z',
              'delivered': 1,
            },
          ],
        );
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
            theme: buildLightTheme(),
            home: ChatRoomScreen(controller: controller, roomId: 'direct:b1'),
          ),
        );
        await tester.pumpAndSettle();

        // 1) Short plain message: NO Read Fullscreen action.
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-30')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('msg-action-read-fullscreen')),
          findsNothing,
        );
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // 2) Short message with fenced code: Read Fullscreen IS shown.
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-31')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('msg-action-read-fullscreen')),
          findsOneWidget,
        );
        expect(find.text('Read Fullscreen'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('msg-action-read-fullscreen')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('markdown-reader-sheet')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey('markdown-reader-close-btn')),
        );
        await tester.pumpAndSettle();

        // 3) >= 300-char message: Read Fullscreen IS shown and renders full text.
        await tester.longPress(find.byKey(const ValueKey('msg-bubble-32')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('msg-action-read-fullscreen')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey('msg-action-read-fullscreen')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('markdown-reader-sheet')),
          findsOneWidget,
        );
        expect(find.textContaining('Section 10:'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('markdown-reader-close-btn')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('markdown-reader-sheet')),
          findsNothing,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group(
    'A11y, WCAG AA Contrast & Physical 360x640 @ TextScaler 1.3 Zero-Overflow',
    () {
      testWidgets(
        'zero overflow and WCAG AA >= 4.5:1 contrast across Gallery Sheet, Code Artifact Sheet (wrap/scroll), and Markdown Reader in BOTH light & dark themes at physical 360x640 @ 1.3x',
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

          final longMarkdown =
              '## 배포 요약 보고서\n'
              '링크 참고: https://release.example.com/v0.8.0/changelog-very-long-url-path.\n\n'
              '```typescript-react-very-long-language-identifier\n'
              'export async function runDeploymentPipeline(clusterId: string, dryRunModeEnabled: boolean): Promise<boolean> {\n'
              '  console.log("Deploying cluster with strict verification enabled:", clusterId, dryRunModeEnabled);\n'
              '  return true;\n'
              '}\n'
              '```\n\n'
              '${List.filled(6, '추가 검증 항목과 롤백 시나리오를 확인했습니다.').join(' ')}';

          for (final entry in [
            (
              name: 'light',
              theme: buildLightTheme(),
              sheetBg: AppColors.lightCard,
              codePaneBg: const Color(0xFFF8FAFC),
              chipSelectedBg: const Color(0xFFD8F3EE),
              chipUnselectedBg: AppColors.lightCard,
              primaryBtnBg: AppColors.chatUnreadLight,
            ),
            (
              name: 'dark',
              theme: buildDarkTheme(),
              sheetBg: AppColors.darkPanel,
              codePaneBg: AppColors.darkBg,
              chipSelectedBg: AppColors.primaryBg,
              chipUnselectedBg: AppColors.darkCard,
              primaryBtnBg: AppColors.teal,
            ),
          ]) {
            final fake = _R4FakeHub(
              messages: [
                {
                  'id': 50,
                  'from_id': 'b1',
                  'from_alias': '운영봇',
                  'to_id': 'me1',
                  'room_id': 'direct:b1',
                  'text': longMarkdown,
                  'sent_at': '2026-12-09T04:00:00Z',
                  'delivered': 1,
                  'attachments': [
                    {
                      'id': 'att-50',
                      'name': 'very-long-deployment-screenshot-2026.png',
                      'size': 51200,
                      'mime': 'image/png',
                    },
                  ],
                },
              ],
            );
            final controller = await _createController(fake);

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

            // 1) Code block expand button in narrow bubble at 360x640 @ 1.3x.
            final expandBtn = find.byKey(
              const ValueKey('code-artifact-expand-btn'),
            );
            expect(expandBtn, findsOneWidget);
            expect(tester.getSize(expandBtn).width, greaterThanOrEqualTo(48.0));
            expect(
              tester.getSize(expandBtn).height,
              greaterThanOrEqualTo(48.0),
            );

            // Open _CodeArtifactSheet and verify horizontal scroll + wrap mode + WCAG AA contrast.
            await tester.tap(expandBtn);
            await tester.pumpAndSettle();
            expect(
              find.byKey(const ValueKey('code-artifact-sheet')),
              findsOneWidget,
            );

            final selectableCode = tester.widget<SelectableText>(
              find.byKey(const ValueKey('code-artifact-selectable-code')),
            );
            expect(
              _contrastRatio(selectableCode.style!.color!, entry.codePaneBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} code text contrast',
            );
            final lineNumsText = tester.widget<Text>(
              find.descendant(
                of: find.byKey(const ValueKey('code-artifact-line-numbers')),
                matching: find.byType(Text),
              ),
            );
            expect(
              _contrastRatio(lineNumsText.style!.color!, entry.codePaneBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} line numbers contrast',
            );

            final copyBtn = find.byKey(
              const ValueKey('code-artifact-copy-btn'),
            );
            final copyBtnWidget = tester.widget<FilledButton>(copyBtn);
            final copyFg = copyBtnWidget.style!.foregroundColor!.resolve({})!;
            expect(
              _contrastRatio(copyFg, entry.primaryBtnBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} code copy button contrast',
            );

            // Switch to line wrap ON at 360x640 @ 1.3x -> zero overflow.
            final wrapToggle = find.byKey(
              const ValueKey('code-artifact-wrap-toggle'),
            );
            expect(
              tester.getSize(wrapToggle).height,
              greaterThanOrEqualTo(48.0),
            );
            await tester.tap(wrapToggle);
            await tester.pumpAndSettle();
            expect(
              find.byKey(const ValueKey('code-artifact-wrapped-list')),
              findsOneWidget,
            );

            await tester.tap(
              find.byKey(const ValueKey('code-artifact-close-btn')),
            );
            await tester.pumpAndSettle();

            // 2) Open _RoomGallerySheet at 360x640 @ 1.3x and verify chip sizes & WCAG AA contrast.
            await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
            await tester.pumpAndSettle();
            await tester.tap(
              find.byKey(const ValueKey('chat-room-gallery-action')),
            );
            await tester.pumpAndSettle();
            expect(
              find.byKey(const ValueKey('room-gallery-sheet')),
              findsOneWidget,
            );

            final allChip = find.byKey(const ValueKey('gallery-filter-all'));
            final mediaChip = find.byKey(
              const ValueKey('gallery-filter-media'),
            );
            final linksChip = find.byKey(
              const ValueKey('gallery-filter-links'),
            );
            for (final cf in [allChip, mediaChip, linksChip]) {
              expect(tester.getSize(cf).height, greaterThanOrEqualTo(48.0));
            }

            final selectedChipText = tester.widget<Text>(
              find.descendant(of: allChip, matching: find.byType(Text)).first,
            );
            expect(
              _contrastRatio(selectedChipText.style!.color!, entry.chipSelectedBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} selected gallery chip contrast',
            );
            final unselectedChipText = tester.widget<Text>(
              find.descendant(of: linksChip, matching: find.byType(Text)).first,
            );
            expect(
              _contrastRatio(
                unselectedChipText.style!.color!,
                entry.chipUnselectedBg,
              ),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} unselected gallery chip contrast',
            );

            final jumpBtn = find.byKey(
              const ValueKey('gallery-jump-att-50-0'),
            );
            expect(tester.getSize(jumpBtn).width, greaterThanOrEqualTo(48.0));
            expect(tester.getSize(jumpBtn).height, greaterThanOrEqualTo(48.0));
            final jumpIcon = tester.widget<Icon>(
              find.descendant(of: jumpBtn, matching: find.byType(Icon)),
            );
            expect(
              _contrastRatio(jumpIcon.color!, entry.sheetBg),
              greaterThanOrEqualTo(4.5),
              reason: '${entry.name} gallery jump icon contrast',
            );

            await tester.tap(
              find.byKey(const ValueKey('room-gallery-close-btn')),
            );
            await tester.pumpAndSettle();

            // 3) Open _MarkdownReaderSheet from _showMessageActions at 360x640 @ 1.3x.
            await tester.longPress(find.byKey(const ValueKey('msg-bubble-50')));
            await tester.pumpAndSettle();
            await tester.tap(
              find.byKey(const ValueKey('msg-action-read-fullscreen')),
            );
            await tester.pumpAndSettle();
            expect(
              find.byKey(const ValueKey('markdown-reader-sheet')),
              findsOneWidget,
            );
            final readerCopyBtn = find.byKey(
              const ValueKey('markdown-reader-copy-btn'),
            );
            expect(
              tester.getSize(readerCopyBtn).width,
              greaterThanOrEqualTo(48.0),
            );
            expect(
              tester.getSize(readerCopyBtn).height,
              greaterThanOrEqualTo(48.0),
            );
            await tester.tap(
              find.byKey(const ValueKey('markdown-reader-close-btn')),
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

  group('R4 Seam — ChatRoomScreen <-> HubController chatDensity unification', () {
    testWidgets(
      'toggling density in ChatRoomScreen updates controller.chatDensity and controller.setChatDensity reflects in ChatRoomScreen',
      (tester) async {
        final fake = _R4FakeHub();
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

        expect(controller.chatDensity, 'comfortable');
        expect(
          tester.getSize(find.byKey(const ValueKey('msg-avatar-1'))).width,
          36.0,
        );
        expect(
          tester
              .widget<AnimatedContainer>(
                find.byKey(const ValueKey('msg-bubble-1')),
              )
              .padding,
          const EdgeInsets.symmetric(horizontal: 11.5, vertical: 8),
        );

        // Toggle density from ChatRoomScreen overflow menu -> updates HubController immediately.
        await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('chat-menu-density')));
        await tester.pumpAndSettle();

        expect(controller.chatDensity, 'compact');
        expect(
          tester.getSize(find.byKey(const ValueKey('msg-avatar-1'))).width,
          28.0,
        );
        expect(
          tester
              .widget<AnimatedContainer>(
                find.byKey(const ValueKey('msg-bubble-1')),
              )
              .padding,
          const EdgeInsets.symmetric(horizontal: 9, vertical: 5.5),
        );
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('peers_bridge.chatDensity'), 'compact');

        // Vice versa: updating HubController (e.g. from HubsTab SegmentedButton) reflects live in ChatRoomScreen.
        await controller.setChatDensity('comfortable');
        await tester.pumpAndSettle();

        expect(controller.chatDensity, 'comfortable');
        expect(
          tester.getSize(find.byKey(const ValueKey('msg-avatar-1'))).width,
          36.0,
        );
        expect(
          tester
              .widget<AnimatedContainer>(
                find.byKey(const ValueKey('msg-bubble-1')),
              )
              .padding,
          const EdgeInsets.symmetric(horizontal: 11.5, vertical: 8),
        );

        await controller.setChatDensity('compact');
        await tester.pumpAndSettle();
        expect(
          tester.getSize(find.byKey(const ValueKey('msg-avatar-1'))).width,
          28.0,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });
}
