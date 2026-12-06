import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';

class _AuthExpiringDemoClient extends DemoHubApiClient {
  bool expireSend = false;

  @override
  Future<void> sendMessage({
    String? fromId,
    String? toId,
    List<String>? toIds,
    required String text,
    String? roomId,
    int? replyToId,
    bool createTask = false,
    List<String>? attachments,
  }) async {
    if (expireSend) {
      throw HubApiException(
        'Cloudflare Access 세션이 만료되었습니다.',
        statusCode: 302,
        authGate: AuthGateType.cloudflareAccess,
      );
    }
    return super.sendMessage(
      fromId: fromId,
      toId: toId,
      toIds: toIds,
      text: text,
      roomId: roomId,
      replyToId: replyToId,
      createTask: createTask,
      attachments: attachments,
    );
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
    'HubsTab always exposes Hub Auth & Re-Login menu and opens HubAuthSheet',
    (tester) async {
      final controller = HubController(
        enableNotifications: false,
        clientFactory: (_) => _AuthExpiringDemoClient(),
      );
      addTearDown(controller.dispose);
      await controller.addAndActivateHub(
        name: 'My Hub',
        url: 'https://hub.example.com',
        token: 'old-token',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: HubsTab(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      final reauthTile = find.byKey(const ValueKey('hubs-reauth-tile'));
      expect(reauthTile, findsOneWidget);
      await tester.tap(reauthTile);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('hub-auth-token-field')), findsOneWidget);
      expect(find.byKey(const ValueKey('hub-auth-save-btn')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('hub-auth-token-field')),
        'fresh-token-123',
      );
      await tester.tap(find.byKey(const ValueKey('hub-auth-save-btn')));
      await tester.pumpAndSettle();

      expect(controller.activeHub?.token, 'fresh-token-123');
    },
  );

  testWidgets(
    'ChatRoomScreen surfaces re-login banner and SnackBar action when send hits expired Cloudflare auth',
    (tester) async {
      final controller = HubController(
        enableNotifications: false,
        clientFactory: (_) => _AuthExpiringDemoClient()..expireSend = true,
      );
      addTearDown(controller.dispose);
      await controller.addAndActivateHub(
        name: 'My Hub',
        url: 'https://hub.example.com',
        token: 'tok',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => ChatRoomScreen(
              controller: controller,
              roomId: 'direct:scout',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('chat-auth-expired-banner')), findsNothing);

      // Type and send a message that triggers expired Cloudflare auth.
      await tester.enterText(find.byType(TextField).last, '테스트 메시지');
      await tester.pump();
      await tester.tap(find.byType(FilledButton).last);
      await tester.pumpAndSettle();

      expect(controller.needsReauth, isTrue);
      expect(
        find.byKey(const ValueKey('chat-auth-expired-banner')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('chat-auth-relogin-btn')), findsOneWidget);
      // Typed text is preserved in the composer so the user can retry right after re-auth.
      expect(find.text('테스트 메시지'), findsOneWidget);
    },
  );
}
