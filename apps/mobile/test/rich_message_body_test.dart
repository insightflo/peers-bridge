import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/rich_message_body.dart';

const String _kWideSubscriptionTable = '''
**전체 구독 현황 (2026-12-07, 환율: \$1=₩1,317.6 / ₱1=₩20.56)**

| 서비스 | 계정 | 플랜 | 갱신일 | 갱신 | 당월 결제 | 차월 예상 | 비고 |
|---|---|---|---|---:|---:|---:|---|
| ChatGPT | demo_user01 | Go | 12/7 | on | ₱300 / ₩6,168 | ₱300 / ₩6,168 | 오늘 결제일 |
| Command Code | insightflo | GOAT | — | off | 0 | 0 | Ambassador 무료 ~2027-01 |
| ElevenLabs | insightflo | Creator | 12/15 | on | \$22 | \$22 | 음성 STT/TTS |
| Deepgram | insightflo | PayGo | — | on | \$5 | \$5 | Nova-3 |
| LiveKit | insightflo | Ship | 12/20 | on | \$0 | \$0 | 실시간 통화 |
| Claude | insightflo | Max | 12/25 | on | \$100 | \$100 | 메인 개발 |
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('containsMarkdownTable and buildSmartMessagePreview keep intact rows', () {
    expect(containsMarkdownTable(_kWideSubscriptionTable), isTrue);
    expect(containsMarkdownTable('일반 채팅 메시지입니다.'), isFalse);

    final preview = buildSmartMessagePreview(_kWideSubscriptionTable);
    expect(containsMarkdownTable(preview), isTrue);
    expect(preview, contains('| ChatGPT |'));
    expect(preview, contains('| Deepgram |'));
    expect(preview, isNot(contains('| Claude |')));
  });

  testWidgets('RichMessageBody renders wide 8-column table without overflow on 360x640', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    for (final theme in [buildLightTheme(), buildDarkTheme()]) {
      final isDark = theme.brightness == Brightness.dark;
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(16),
              child: RichMessageBody(
                text: _kWideSubscriptionTable,
                baseStyle: TextStyle(
                  fontSize: 13.5,
                  height: 1.44,
                  color: isDark ? AppColors.darkText : AppColors.lightText,
                ),
                isDark: isDark,
                isMine: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('md-table-container')), findsOneWidget);
      expect(find.byType(Table), findsOneWidget);
      // Literal markdown bold delimiters are stripped and rendered as styled text.
      expect(find.textContaining('**전체 구독 현황'), findsNothing);
      expect(find.textContaining('전체 구독 현황 (2026-12-07'), findsOneWidget);
      expect(find.text('ChatGPT'), findsOneWidget);
      expect(find.text('Command Code'), findsOneWidget);
    }
  });

  testWidgets('RichMessageBody renders fenced code, inline code, links, and mentions', (
    tester,
  ) async {
    String? openedUrl;
    const sample = '''
### 배포 요약
@운영봇 확인 부탁해: `v0.5.3` [릴리스 링크](https://example.com/v0.5.3)

```bash
flutter test
```
''';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: Scaffold(
          body: RichMessageBody(
            text: sample,
            baseStyle: const TextStyle(fontSize: 13.5, color: Colors.white),
            isDark: true,
            isMine: false,
            onOpenUrl: (u) => openedUrl = u,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('배포 요약'), findsOneWidget);
    expect(find.text('flutter test'), findsOneWidget);
    expect(find.textContaining('@운영봇'), findsOneWidget);
    expect(find.textContaining('v0.5.3'), findsOneWidget);
    expect(openedUrl, isNull);
  });

  testWidgets('ChatRoomScreen renders table in collapsed bubble and full viewer', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final mockClient = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/api/snapshot')) {
        return http.Response(
          jsonEncode({
            'peers': [
              {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
              {'id': 'subs1', 'alias': '도우미', 'role': 'openbot', 'status': 'online'},
            ],
            'rooms': [],
            'recent_messages': [
              {
                'id': 701,
                'from_id': 'subs1',
                'from_alias': '도우미',
                'to_id': 'me1',
                'room_id': 'direct:subs1',
                'text': _kWideSubscriptionTable,
                'sent_at': '2026-12-07T01:08:00Z',
                'delivered': true,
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
      token: 'tok',
      name: 'Table Hub',
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildLightTheme(),
        home: ChatRoomScreen(controller: controller, roomId: 'direct:subs1'),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    // Collapsed bubble already renders a real Table widget (not broken pipes) + View All button.
    expect(find.byKey(const ValueKey('md-table-container')), findsOneWidget);
    expect(find.byKey(const ValueKey('msg-view-all-701')), findsOneWidget);

    // Tapping View All opens full-message viewer showing the complete table including row 6 (Claude).
    await tester.ensureVisible(find.byKey(const ValueKey('msg-view-all-701')));
    await tester.tap(find.byKey(const ValueKey('msg-view-all-701')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('full-message-viewer')), findsOneWidget);
    expect(find.text('Claude'), findsOneWidget);
    expect(find.text('ChatGPT'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    controller.dispose();
  });
}
