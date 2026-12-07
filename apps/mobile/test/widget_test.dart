import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/main.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

http.Response _jsonResp(Object data, [int status = 200]) => http.Response(
      jsonEncode(data),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );

http.Client _buildFakeHubHttpClient({bool rejectAuth = false}) {
  return MockClient((request) async {
    final path = request.url.path;
    if (path == '/health') {
      return _jsonResp({'status': 'ok', 'peers': 2});
    }
    if (rejectAuth) {
      return _jsonResp({'error': 'unauthorized'}, 401);
    }
    if (path == '/api/peers') {
      return _jsonResp({
        'peers': [
          {
            'id': 'op01',
            'alias': 'Operator',
            'role': 'human',
            'status': 'online',
          },
          {
            'id': 'bot01',
            'alias': 'Researcher',
            'display_name': '리서처',
            'role': 'openbot',
            'status': 'online',
            'activity': 'working',
            'activity_detail': '리포트 작성 중',
          },
        ],
      });
    }
    if (path == '/api/snapshot') {
      return _jsonResp({
        'peers': [
          {
            'id': 'op01',
            'alias': 'Operator',
            'role': 'human',
            'status': 'online',
          },
          {
            'id': 'bot01',
            'alias': 'Researcher',
            'display_name': '리서처',
            'role': 'openbot',
            'status': 'online',
            'activity': 'idle',
          },
        ],
        'recent_messages': [
          {
            'id': 42,
            'from_id': 'bot01',
            'to_id': 'op01',
            'from_display_name': '리서처',
            'text': '모바일 앱 연결 완료!',
            'sent_at': '2026-12-05T08:00:00Z',
            'room_id': 'direct:bot01',
          },
        ],
        'rooms': [
          {
            'id': 'grp:release',
            'name': '배포 점검팀',
            'members': ['bot01'],
          },
        ],
        'tasks': [
          {
            'id': 7,
            'title': 'APK 빌드 검증',
            'status': 'review',
            'priority': 'high',
            'assignees': ['bot01'],
            'responded': ['bot01'],
            'latest_update': '1차 빌드 통과',
          },
        ],
        'task_counts': {'queued': 0, 'in_progress': 0, 'review': 1, 'done': 0},
        'auto_task_enabled': false,
      });
    }
    if (path == '/api/messages' && request.method == 'GET') {
      return _jsonResp({
        'messages': [
          {
            'id': 42,
            'from_id': 'bot01',
            'to_id': 'op01',
            'from_display_name': '리서처',
            'text': '모바일 앱 연결 완료!',
            'sent_at': '2026-12-05T08:00:00Z',
            'room_id': 'direct:bot01',
          },
        ],
        'has_more': false,
        'next_before_id': 42,
      });
    }
    if (path == '/api/stream') {
      return http.Response(': connected\n\n', 200);
    }
    return _jsonResp({'ok': true});
  });
}

void main() {
  test('normalizeHubUrl handles schemes and dashboard suffixes', () {
    expect(
      normalizeHubUrl('my-hub.up.railway.app/dashboard/'),
      'https://my-hub.up.railway.app',
    );
    expect(
      normalizeHubUrl('127.0.0.1:7899/board'),
      'http://127.0.0.1:7899',
    );
    expect(
      normalizeHubUrl('http://10.0.2.2:7899/'),
      'http://10.0.2.2:7899',
    );
  });

  test('HubApiClient testConnection verifies health and 401 auth', () async {
    final okClient = HubApiClient(
      baseUrl: 'https://hub.example.com',
      token: 'good-token',
      httpClient: _buildFakeHubHttpClient(),
    );
    final resOk = await okClient.testConnection();
    expect(resOk.ok, isTrue);
    expect(resOk.peerCount, 2);

    final badClient = HubApiClient(
      baseUrl: 'https://hub.example.com',
      token: 'wrong-token',
      httpClient: _buildFakeHubHttpClient(rejectAuth: true),
    );
    final resBad = await badClient.testConnection();
    expect(resBad.ok, isFalse);
    expect(resBad.unauthorized, isTrue);
  });

  testWidgets('Onboarding shows 1-click deploy tabs and connects to HomeShell',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final controller = HubController(
      enableNotifications: false,
      clientFactory: (profile) => HubApiClient(
        baseUrl: profile.url,
        token: profile.token,
        httpClient: _buildFakeHubHttpClient(),
      ),
    );
    await controller.init();

    await tester.pumpWidget(PeersBridgeApp(controller: controller));
    await tester.pumpAndSettle();

    expect(find.text('허브 연결'), findsOneWidget);
    expect(find.text('1클릭 배포'), findsOneWidget);
    expect(find.text('로컬 서버'), findsOneWidget);

    // Switch to 1-Click Deploy tab and confirm providers render
    await tester.tap(find.text('1클릭 배포'));
    await tester.pumpAndSettle();
    expect(find.text('Railway'), findsOneWidget);
    expect(find.text('Zeabur'), findsOneWidget);

    // Activate a hub and confirm HomeShell tabs & snapshot data appear
    await controller.addAndActivateHub(
      url: 'https://hub.example.com',
      token: 'secret',
      name: '테스트 허브',
    );
    await tester.pumpAndSettle();

    expect(find.text('테스트 허브'), findsOneWidget);
    expect(find.text('대화방'), findsOneWidget);
    expect(find.text('현황판'), findsOneWidget);
    expect(find.text('배포 점검팀'), findsOneWidget);
    expect(find.text('리서처'), findsAtLeastNWidgets(1));

    // Switch to Task Board tab and verify task card
    await tester.tap(find.text('현황판'));
    await tester.pumpAndSettle();
    expect(find.text('APK 빌드 검증'), findsOneWidget);

    controller.dispose();
  });
}
