import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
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
                'id': 'p-hunter',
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
                  'p-hunter',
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
    expect(controller.roomTitle('direct:p-hunter'), '리서처');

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
    // Peer message sender renders resolved Korean name instead of OpenBot-Mac-Rep.
    expect(find.text('운영봇'), findsOneWidget);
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
}
