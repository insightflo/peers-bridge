import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/peers_tab.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/widgets/voice_settings_sheet.dart';

class _ConfigurableVoiceDemoClient extends DemoHubApiClient {
  @override
  Future<VoiceSttConfig> saveVoiceConfig({
    String provider = '',
    String directApiKey = '',
    String directModel = '',
    String ttsProvider = '',
    String ttsApiKey = '',
    String ttsModel = '',
    String ttsVoice = '',
    String url = '',
    String apiKey = '',
    String apiSecret = '',
    String model = 'deepgram/nova-3',
    String language = 'ko',
  }) async {
    return VoiceSttConfig(
      provider: provider.isNotEmpty ? provider : 'none',
      directSttEnabled: directApiKey.isNotEmpty,
      directProvider: directApiKey.isNotEmpty ? provider : '',
      directModel: directModel,
      livekitEnabled: url.isNotEmpty && apiKey.isNotEmpty && apiSecret.isNotEmpty,
      workerOnline: url.isNotEmpty,
      ttsProvider: ttsProvider.isNotEmpty ? ttsProvider : 'device',
      ttsEnabled: ttsApiKey.isNotEmpty,
      model: model,
      language: language,
      source: 'test',
    );
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('effectiveVoiceEngine honors Direct STT even when LiveKit is enabled', () async {
    final controller = HubController(
      enableNotifications: false,
      clientFactory: (_) => _ConfigurableVoiceDemoClient(),
    );
    addTearDown(controller.dispose);
    await controller.enterDemoMode();

    await controller.saveVoiceConfig(
      provider: 'deepgram',
      directApiKey: 'dg-test-key',
      url: 'wss://demo.livekit.cloud',
      apiKey: 'lk-key',
      apiSecret: 'lk-secret',
    );
    expect(controller.voiceConfig.directSttEnabled, isTrue);
    expect(controller.voiceConfig.livekitEnabled, isTrue);
    expect(controller.effectiveVoiceEngine, 'cloud');

    await controller.saveVoiceConfig(
      provider: 'livekit',
      directApiKey: 'dg-test-key',
      url: 'wss://demo.livekit.cloud',
      apiKey: 'lk-key',
      apiSecret: 'lk-secret',
    );
    expect(controller.effectiveVoiceEngine, 'livekit');

    await controller.setVoiceEnginePref('device');
    expect(controller.effectiveVoiceEngine, 'device');
  });

  testWidgets(
    'VoiceSettingsSheet lists per-bot voices and saves selection via BotVoicePickerSheet',
    (tester) async {
      final controller = HubController(enableNotifications: false);
      addTearDown(controller.dispose);
      await controller.enterDemoMode();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  onPressed: () => showVoiceSettingsSheet(ctx, controller),
                  child: const Text('Open Voice Settings'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Voice Settings'));
      await tester.pumpAndSettle();

      final perBotSection = find.byKey(const ValueKey('voice-per-bot-section'));
      await tester.scrollUntilVisible(
        perBotSection,
        240,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      expect(perBotSection, findsOneWidget);

      final scoutRow = find.byKey(const ValueKey('voice-sheet-bot-scout'));
      expect(scoutRow, findsOneWidget);
      await tester.tap(scoutRow);
      await tester.pumpAndSettle();

      // Picker sheet opened; pick a voice option and save.
      final saveBtn = find.byKey(const ValueKey('bot-voice-save-btn'));
      expect(saveBtn, findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('bot-voice-opt-auto')));
      await tester.pumpAndSettle();
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();
      expect(saveBtn, findsNothing);
    },
  );

  testWidgets(
    'ChatRoomScreen 1:1 menu and PeersTab card expose 1-tap bot voice picker',
    (tester) async {
      final controller = HubController(enableNotifications: false);
      addTearDown(controller.dispose);
      await controller.enterDemoMode();

      await tester.pumpWidget(
        MaterialApp(
          home: ChatRoomScreen(
            controller: controller,
            roomId: 'direct:scout',
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('chat-room-menu-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('chat-room-bot-voice-item')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('chat-room-bot-voice-item')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('bot-voice-save-btn')), findsOneWidget);
      await tester.tap(find.text('취소'));
      await tester.pumpAndSettle();

      // Also verify PeersTab card has a 1-tap voice button for scout.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: PeersTab(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('peer-voice-scout')), findsOneWidget);
    },
  );
}
