import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:peers_bridge_mobile/l10n/app_strings.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/voice_call_screen.dart';
import 'package:peers_bridge_mobile/services/demo_hub_client.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/services/voice_service.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/voice_settings_sheet.dart';

Future<void> _sendNativeCall(
  WidgetTester tester,
  String channelName,
  String method,
  dynamic arguments,
) async {
  const codec = StandardMethodCodec();
  final data = codec.encodeMethodCall(MethodCall(method, arguments));
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    channelName,
    data,
    (_) {},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('LocalSttModelStatus & VoiceService MethodChannel contract', () {
    test('LocalSttModelStatus.empty and fromMap safely normalize Kotlin types', () {
      final empty = LocalSttModelStatus.empty();
      expect(empty.installed, isFalse);
      expect(empty.downloading, isFalse);
      expect(empty.phase, 'idle');
      expect(empty.progress, 0.0);
      expect(empty.bytesDownloaded, 0);
      expect(empty.bytesTotal, 0);
      expect(empty.diskBytes, 0);
      expect(empty.modelId, 'cohere-transcribe-2.0-nano');
      expect(empty.error, isNull);

      final parsed = LocalSttModelStatus.fromMap({
        'installed': false,
        'downloading': true,
        'phase': 'DOWNLOADING',
        'progress': 0.5,
        'bytesDownloaded': 142000000.0,
        'bytesTotal': 297795584,
        'diskBytes': 0,
        'modelId': 'cohere-transcribe-2.0-nano',
        'error': '',
      });
      expect(parsed.installed, isFalse);
      expect(parsed.downloading, isTrue);
      expect(parsed.phase, 'downloading');
      expect(parsed.progress, 0.5);
      expect(parsed.bytesDownloaded, 142000000);
      expect(parsed.bytesTotal, 297795584);
      expect(parsed.modelId, 'cohere-transcribe-2.0-nano');
      expect(parsed.error, isNull);

      final unknownNormalized = LocalSttModelStatus.fromMap({
        'installed': true,
        'downloading': false,
        'phase': 'weird_unknown_phase',
        'progress': 1.75,
        'bytesDownloaded': -10,
        'bytesTotal': -5,
        'diskBytes': 297795584,
        'modelId': '',
        'error': 'checksum mismatch',
      });
      expect(unknownNormalized.phase, 'idle');
      expect(unknownNormalized.progress, 1.0);
      expect(unknownNormalized.bytesDownloaded, 0);
      expect(unknownNormalized.bytesTotal, 0);
      expect(unknownNormalized.diskBytes, 297795584);
      expect(unknownNormalized.modelId, 'cohere-transcribe-2.0-nano');
      expect(unknownNormalized.error, 'checksum mismatch');
    });

    testWidgets(
      'VoiceService round-trips all local STT methods, onLocalModelProgress, and processing voice state',
      (tester) async {
        const channelName = 'si.insightflo.peers_bridge/voice_cohere_contract';
        const channel = MethodChannel(channelName);
        final calls = <MethodCall>[];

        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            calls.add(call);
            switch (call.method) {
              case 'localModelStatus':
                return <String, dynamic>{
                  'installed': true,
                  'downloading': false,
                  'phase': 'ready',
                  'progress': 1.0,
                  'bytesDownloaded': 297795584,
                  'bytesTotal': 297795584,
                  'diskBytes': 297795584,
                  'modelId': 'cohere-transcribe-2.0-nano',
                  'error': null,
                };
              case 'downloadLocalModel':
              case 'cancelLocalModelDownload':
              case 'deleteLocalModel':
              case 'startLocalStt':
              case 'stopLocalStt':
                return true;
              case 'stopStt':
                return null;
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          );
        });

        final service = VoiceService(
          channel: channel,
          isAndroidOverride: true,
        );

        final status = await service.localModelStatus();
        expect(status.installed, isTrue);
        expect(status.phase, 'ready');
        expect(status.diskBytes, 297795584);

        expect(await service.downloadLocalModel(), isTrue);
        expect(await service.cancelLocalModelDownload(), isTrue);
        expect(await service.deleteLocalModel(), isTrue);
        expect(await service.startLocalStt(language: 'ko-KR'), isTrue);
        expect(await service.stopLocalStt(), isTrue);
        await service.stopStt();

        expect(
          calls.map((c) => c.method).toList(),
          [
            'localModelStatus',
            'downloadLocalModel',
            'cancelLocalModelDownload',
            'deleteLocalModel',
            'startLocalStt',
            'stopLocalStt',
            'stopStt',
          ],
        );
        expect(
          (calls[4].arguments as Map)['language'],
          'ko-KR',
        );

        final progressEvents = <LocalSttModelStatus>[];
        final voiceEvents = <VoiceEvent>[];
        final sub1 = service.localModelProgress.listen(progressEvents.add);
        final sub2 = service.events.listen(voiceEvents.add);
        addTearDown(() async {
          await sub1.cancel();
          await sub2.cancel();
        });

        await _sendNativeCall(
          tester,
          channelName,
          'onLocalModelProgress',
          {
            'installed': false,
            'downloading': true,
            'phase': 'unpacking',
            'progress': 0.92,
            'bytesDownloaded': 297795584,
            'bytesTotal': 297795584,
            'diskBytes': 0,
            'modelId': 'cohere-transcribe-2.0-nano',
          },
        );
        await _sendNativeCall(
          tester,
          channelName,
          'onVoiceState',
          {
            'state': 'processing',
            'engine': 'local',
            'message': '로컬 AI 음성 변환 중…',
          },
        );
        await tester.pump();

        expect(progressEvents.length, 1);
        expect(progressEvents.single.phase, 'unpacking');
        expect(progressEvents.single.progress, 0.92);

        expect(voiceEvents.length, 1);
        expect(voiceEvents.single.kind, VoiceEventKind.state);
        expect(voiceEvents.single.state, 'processing');
        expect(voiceEvents.single.engine, 'local');
        expect(voiceEvents.single.message, '로컬 AI 음성 변환 중…');

        // Unsupported / missing plugin falls back to empty cleanly.
        final unsupported = VoiceService(
          channel: const MethodChannel('si.insightflo.peers_bridge/unregistered'),
          isAndroidOverride: false,
        );
        expect(await unsupported.localModelStatus(), LocalSttModelStatus.empty());
        expect(await unsupported.downloadLocalModel(), isFalse);
        expect(await unsupported.startLocalStt(), isFalse);
        expect(await unsupported.stopLocalStt(), isFalse);
      },
    );
  });

  group('HubController local STT engine selection', () {
    test('effectiveVoiceEngine handles local installed vs uninstalled fallback without altering auto/device', () async {
      const channel = MethodChannel('si.insightflo.peers_bridge/voice_ctrl_test');
      var modelInstalled = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'localModelStatus') {
              return <String, dynamic>{
                'installed': modelInstalled,
                'downloading': false,
                'phase': modelInstalled ? 'ready' : 'idle',
                'progress': modelInstalled ? 1.0 : 0.0,
                'bytesDownloaded': 0,
                'bytesTotal': 0,
                'diskBytes': modelInstalled ? 297795584 : 0,
                'modelId': 'cohere-transcribe-2.0-nano',
              };
            }
            if (call.method == 'deleteLocalModel') {
              modelInstalled = false;
              return true;
            }
            return true;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final voiceService = VoiceService(
        channel: channel,
        isAndroidOverride: true,
      );
      final controller = HubController(
        enableNotifications: false,
        voiceService: voiceService,
      );
      addTearDown(controller.dispose);
      await controller.init();

      // Default stays 'auto'.
      expect(controller.voiceEnginePref, 'auto');
      expect(controller.effectiveVoiceEngine, 'device');

      // Selecting 'local' while not installed safely downgrades to 'device'.
      await controller.setVoiceEnginePref('local');
      expect(controller.voiceEnginePref, 'local');
      expect(controller.isLocalSttReady, isFalse);
      expect(controller.effectiveVoiceEngine, 'device');
      expect(await controller.enableLocalSttAsDefault(), isFalse);

      // Once installed, effectiveVoiceEngine resolves to 'local'.
      modelInstalled = true;
      await controller.refreshLocalSttStatus();
      expect(controller.isLocalSttReady, isTrue);
      expect(controller.effectiveVoiceEngine, 'local');

      // Switching to 'device' or 'auto' still obeys existing priority.
      await controller.setVoiceEnginePref('device');
      expect(controller.effectiveVoiceEngine, 'device');

      expect(await controller.enableLocalSttAsDefault(), isTrue);
      expect(controller.voiceEnginePref, 'local');
      expect(controller.effectiveVoiceEngine, 'local');

      // Deleting model while 'local' is selected downgrades safely to 'device'.
      expect(await controller.deleteLocalSttModel(), isTrue);
      expect(controller.isLocalSttReady, isFalse);
      expect(controller.effectiveVoiceEngine, 'device');
    });
  });

  group('VoiceSettingsSheet on-device Cohere Nano card', () {
    Future<void> openSheet(
      WidgetTester tester, {
      required HubController controller,
      required ThemeData theme,
      Size surfaceSize = const Size(360, 640),
    }) async {
      tester.view.physicalSize = surfaceSize;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  key: const Key('open-voice-settings'),
                  onPressed: () => showVoiceSettingsSheet(ctx, controller),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('open-voice-settings')));
      await tester.pumpAndSettle();
    }

    testWidgets(
      'renders all 4 states (uninstalled -> downloading/unpacking -> installed + set-default + delete -> error) in KO dark 360x640 with zero overflow',
      (tester) async {
        const channel = MethodChannel('si.insightflo.peers_bridge/voice_sheet_ko');
        final nativeCalls = <String>[];
        var installed = false;

        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            nativeCalls.add(call.method);
            switch (call.method) {
              case 'localModelStatus':
                return <String, dynamic>{
                  'installed': installed,
                  'downloading': false,
                  'phase': installed ? 'ready' : 'idle',
                  'progress': installed ? 1.0 : 0.0,
                  'bytesDownloaded': 0,
                  'bytesTotal': 0,
                  'diskBytes': installed ? 297795584 : 0,
                  'modelId': 'cohere-transcribe-2.0-nano',
                };
              case 'downloadLocalModel':
                return true;
              case 'cancelLocalModelDownload':
                return true;
              case 'deleteLocalModel':
                installed = false;
                return true;
            }
            return true;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          );
        });

        final voiceService = VoiceService(
          channel: channel,
          isAndroidOverride: true,
        );
        final controller = HubController(
          enableNotifications: false,
          defaultLanguage: AppLanguage.ko,
          voiceService: voiceService,
          clientFactory: (_) => DemoHubApiClient(korean: true),
        );
        addTearDown(controller.dispose);
        await controller.enterDemoMode();

        await openSheet(
          tester,
          controller: controller,
          theme: buildDarkTheme(),
          surfaceSize: const Size(360, 640),
        );

        final card = find.byKey(const Key('local-cohere-stt-card'));
        await tester.ensureVisible(card);
        await tester.pumpAndSettle();
        expect(card, findsOneWidget);
        expect(tester.takeException(), isNull);

        // 1) Uninstalled: tapping '로컬 AI' shows inline download prompt; download button visible.
        final localSegment = find.descendant(
          of: find.byKey(const Key('voice-engine-selector')),
          matching: find.text('로컬 AI'),
        );
        await tester.ensureVisible(localSegment);
        await tester.pumpAndSettle();
        await tester.tap(localSegment);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('local-stt-download-hint')), findsOneWidget);
        await tester.ensureVisible(find.byKey(const Key('local-stt-download-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('local-stt-download-btn')), findsOneWidget);
        expect(find.text('모델 다운로드 (284 MB)'), findsOneWidget);

        // Tap Download -> triggers native downloadLocalModel.
        await tester.tap(find.byKey(const Key('local-stt-download-btn')));
        await tester.pumpAndSettle();
        expect(nativeCalls, contains('downloadLocalModel'));

        // 2a) Downloading progress state.
        voiceService.emitLocalModelProgressForTest(
          const LocalSttModelStatus(
            installed: false,
            downloading: true,
            phase: 'downloading',
            progress: 0.45,
            bytesDownloaded: 134217728,
            bytesTotal: 297795584,
            diskBytes: 0,
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        expect(find.text('45%'), findsOneWidget);
        expect(find.text('128 MB / 284 MB'), findsOneWidget);
        expect(find.byKey(const Key('local-stt-cancel-btn')), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 2b) Unpacking state.
        voiceService.emitLocalModelProgressForTest(
          const LocalSttModelStatus(
            installed: false,
            downloading: true,
            phase: 'unpacking',
            progress: 0.95,
            bytesDownloaded: 297795584,
            bytesTotal: 297795584,
            diskBytes: 0,
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.text('압축 해제 · 무결성 검증 중...'), findsOneWidget);
        expect(find.text('95%'), findsOneWidget);

        // Cancel button triggers cancelLocalModelDownload.
        await tester.ensureVisible(find.byKey(const Key('local-stt-cancel-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('local-stt-cancel-btn')));
        await tester.pumpAndSettle();
        expect(nativeCalls, contains('cancelLocalModelDownload'));

        // 3) Installed state + Set as default + Delete.
        installed = true;
        voiceService.emitLocalModelProgressForTest(
          const LocalSttModelStatus(
            installed: true,
            downloading: false,
            phase: 'ready',
            progress: 1.0,
            bytesDownloaded: 297795584,
            bytesTotal: 297795584,
            diskBytes: 297795584,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('설치 완료 · 오프라인 준비됨'), findsOneWidget);
        expect(find.text('284 MB'), findsOneWidget);
        expect(find.byKey(const Key('local-stt-use-default-btn')), findsOneWidget);
        expect(find.byKey(const Key('local-stt-delete-btn')), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Set as default switches CTA to active indicator and persists pref.
        await tester.ensureVisible(find.byKey(const Key('local-stt-use-default-btn')));
        await tester.tap(find.byKey(const Key('local-stt-use-default-btn')));
        await tester.pumpAndSettle();
        expect(controller.voiceEnginePref, 'local');
        expect(controller.effectiveVoiceEngine, 'local');
        expect(find.byKey(const Key('local-stt-active-indicator')), findsOneWidget);

        // Delete button shows confirmation dialog, confirming deletes model.
        await tester.ensureVisible(find.byKey(const Key('local-stt-delete-btn')));
        await tester.tap(find.byKey(const Key('local-stt-delete-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('local-stt-delete-confirm-btn')), findsOneWidget);
        await tester.tap(find.byKey(const Key('local-stt-delete-confirm-btn')));
        await tester.pumpAndSettle();
        expect(nativeCalls, contains('deleteLocalModel'));
        expect(controller.isLocalSttReady, isFalse);

        // 4) Error state + Retry button.
        voiceService.emitLocalModelProgressForTest(
          const LocalSttModelStatus(
            installed: false,
            downloading: false,
            phase: 'error',
            progress: 0.0,
            bytesDownloaded: 0,
            bytesTotal: 0,
            diskBytes: 0,
            error: '네트워크 연결이 끊어졌습니다.',
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('local-stt-error-banner')), findsOneWidget);
        expect(find.text('네트워크 연결이 끊어졌습니다.'), findsOneWidget);
        expect(find.byKey(const Key('local-stt-retry-btn')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'renders cleanly in EN light theme on 360x640 with zero overflow',
      (tester) async {
        const channel = MethodChannel('si.insightflo.peers_bridge/voice_sheet_en');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            if (call.method == 'localModelStatus') {
              return <String, dynamic>{
                'installed': true,
                'downloading': false,
                'phase': 'ready',
                'progress': 1.0,
                'bytesDownloaded': 297795584,
                'bytesTotal': 297795584,
                'diskBytes': 297795584,
                'modelId': 'cohere-transcribe-2.0-nano',
              };
            }
            return true;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          );
        });

        final voiceService = VoiceService(
          channel: channel,
          isAndroidOverride: true,
        );
        final controller = HubController(
          enableNotifications: false,
          defaultLanguage: AppLanguage.en,
          voiceService: voiceService,
          clientFactory: (_) => DemoHubApiClient(korean: false),
        );
        addTearDown(controller.dispose);
        await controller.enterDemoMode();

        await openSheet(
          tester,
          controller: controller,
          theme: buildLightTheme(),
          surfaceSize: const Size(360, 640),
        );

        final selector = find.byKey(const Key('voice-engine-selector'));
        expect(find.byKey(const Key('local-cohere-stt-card')), findsOneWidget);
        expect(
          find.descendant(of: selector, matching: find.text('Auto')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: selector, matching: find.text('Local AI')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: selector, matching: find.text('Device')),
          findsOneWidget,
        );
        expect(find.text('Installed · Ready offline'), findsOneWidget);
        expect(find.text('Use as Default Engine'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    double contrastRatio(Color a, Color b) {
      final l1 = a.computeLuminance();
      final l2 = b.computeLuminance();
      return (math.max(l1, l2) + 0.05) / (math.min(l1, l2) + 0.05);
    }

    void expectFilledButtonWcagAaContrast(
      WidgetTester tester,
      Key buttonKey, {
      required Color expectedBg,
      required Color expectedFg,
      required double minContrast,
    }) {
      final finder = find.byKey(buttonKey);
      expect(finder, findsOneWidget);

      final button = tester.widget<FilledButton>(finder);
      final bg = button.style?.backgroundColor?.resolve(<WidgetState>{});
      final fg = button.style?.foregroundColor?.resolve(<WidgetState>{});
      expect(bg, expectedBg);
      expect(fg, expectedFg);

      final material = tester.widget<Material>(
        find.descendant(of: finder, matching: find.byType(Material)).first,
      );
      final labelContext = tester.element(
        find.descendant(of: finder, matching: find.byType(Text)).first,
      );
      final renderedBg = material.color;
      final renderedFg = DefaultTextStyle.of(labelContext).style.color;
      expect(renderedBg, expectedBg);
      expect(renderedFg, expectedFg);
      expect(
        contrastRatio(renderedBg!, renderedFg!),
        greaterThanOrEqualTo(minContrast),
      );
    }

    testWidgets(
      'local STT card primary FilledButtons meet WCAG AA contrast (>= 4.5:1) in both light and dark themes',
      (tester) async {
        for (final entry in <({
          String name,
          ThemeData theme,
          Color expectedBg,
          Color expectedFg,
          double minContrast,
        })>[
          (
            name: 'light',
            theme: buildLightTheme(),
            expectedBg: AppColors.chatUnreadLight,
            expectedFg: Colors.white,
            minContrast: 4.5,
          ),
          (
            name: 'dark',
            theme: buildDarkTheme(),
            expectedBg: AppColors.teal,
            expectedFg: AppColors.darkBg,
            minContrast: 8.0,
          ),
        ]) {
          final channel = MethodChannel(
            'si.insightflo.peers_bridge/voice_sheet_contrast_${entry.name}',
          );
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            (call) async {
              if (call.method == 'localModelStatus') {
                return <String, dynamic>{
                  'installed': false,
                  'downloading': false,
                  'phase': 'idle',
                  'progress': 0.0,
                  'bytesDownloaded': 0,
                  'bytesTotal': 0,
                  'diskBytes': 0,
                  'modelId': 'cohere-transcribe-2.0-nano',
                };
              }
              return true;
            },
          );
          addTearDown(() {
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
              channel,
              null,
            );
          });

          final voiceService = VoiceService(
            channel: channel,
            isAndroidOverride: true,
          );
          final controller = HubController(
            enableNotifications: false,
            defaultLanguage: AppLanguage.en,
            voiceService: voiceService,
            clientFactory: (_) => DemoHubApiClient(korean: false),
          );
          addTearDown(controller.dispose);
          await controller.enterDemoMode();

          await openSheet(
            tester,
            controller: controller,
            theme: entry.theme,
            surfaceSize: const Size(360, 640),
          );

          // 1) Download Model button (uninstalled idle state)
          expectFilledButtonWcagAaContrast(
            tester,
            const Key('local-stt-download-btn'),
            expectedBg: entry.expectedBg,
            expectedFg: entry.expectedFg,
            minContrast: entry.minContrast,
          );

          // 2) Use as Default Engine button (installed ready state)
          voiceService.emitLocalModelProgressForTest(
            const LocalSttModelStatus(
              installed: true,
              downloading: false,
              phase: 'ready',
              progress: 1.0,
              bytesDownloaded: 297795584,
              bytesTotal: 297795584,
              diskBytes: 297795584,
            ),
          );
          await tester.pumpAndSettle();
          expectFilledButtonWcagAaContrast(
            tester,
            const Key('local-stt-use-default-btn'),
            expectedBg: entry.expectedBg,
            expectedFg: entry.expectedFg,
            minContrast: entry.minContrast,
          );

          // 3) Retry button (error state)
          voiceService.emitLocalModelProgressForTest(
            const LocalSttModelStatus(
              installed: false,
              downloading: false,
              phase: 'error',
              progress: 0.0,
              bytesDownloaded: 0,
              bytesTotal: 0,
              diskBytes: 0,
              error: 'Download interrupted',
            ),
          );
          await tester.pumpAndSettle();
          expectFilledButtonWcagAaContrast(
            tester,
            const Key('local-stt-retry-btn'),
            expectedBg: entry.expectedBg,
            expectedFg: entry.expectedFg,
            minContrast: entry.minContrast,
          );

          // Close bottom sheet cleanly before next theme iteration.
          Navigator.of(
            tester.element(find.byKey(const Key('local-cohere-stt-card'))),
          ).pop();
          await tester.pumpAndSettle();
        }
      },
    );
  });

  group('ChatRoomScreen & VoiceCallScreen local STT wiring', () {
    testWidgets(
      'ChatRoomScreen routes mic tap to startLocalStt, flushes with stopLocalStt, and populates composer on final local transcript',
      (tester) async {
        const channel = MethodChannel('si.insightflo.peers_bridge/voice_chat_local');
        final nativeCalls = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            nativeCalls.add(call);
            if (call.method == 'localModelStatus') {
              return <String, dynamic>{
                'installed': true,
                'downloading': false,
                'phase': 'ready',
                'progress': 1.0,
                'bytesDownloaded': 297795584,
                'bytesTotal': 297795584,
                'diskBytes': 297795584,
                'modelId': 'cohere-transcribe-2.0-nano',
              };
            }
            return true;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          );
        });

        final voiceService = VoiceService(
          channel: channel,
          isAndroidOverride: true,
        );
        final sentMessages = <Map<String, dynamic>>[];

        final mockClient = MockClient((req) async {
          final path = req.url.path;
          if (path.endsWith('/api/voice/config')) {
            return http.Response(
              jsonEncode({'language': 'ko'}),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (path.endsWith('/api/messages') && req.method == 'POST') {
            sentMessages.add(jsonDecode(req.body) as Map<String, dynamic>);
            return http.Response(jsonEncode({'ok': true, 'id': 99}), 201);
          }
          if (path.endsWith('/api/snapshot')) {
            return http.Response(
              jsonEncode({
                'peers': [
                  {'id': 'me1', 'alias': 'CEO', 'role': 'human', 'status': 'online'},
                  {'id': 'b1', 'alias': '운영봇', 'role': 'openbot', 'status': 'online'},
                ],
                'rooms': [],
                'recent_messages': [],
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
          voiceService: voiceService,
          clientFactory: (profile) => HubApiClient(
            baseUrl: profile.url,
            token: profile.token,
            httpClient: mockClient,
          ),
        );
        await controller.init();
        await controller.addAndActivateHub(
          url: 'https://hub.example.test',
          token: 'secret',
          name: 'Local STT Hub',
        );
        expect(await controller.enableLocalSttAsDefault(), isTrue);
        expect(controller.effectiveVoiceEngine, 'local');

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(
              controller: controller,
              roomId: 'direct:b1',
              voiceService: voiceService,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Tap mic -> invokes startLocalStt and displays '로컬 AI' badge.
        await tester.tap(find.byKey(const ValueKey('voice-mic-btn')));
        await tester.pumpAndSettle();
        expect(nativeCalls.last.method, 'startLocalStt');
        expect((nativeCalls.last.arguments as Map)['language'], 'ko-KR');
        expect(find.byKey(const Key('chat-voice-engine-badge')), findsOneWidget);
        expect(find.text('로컬 AI'), findsOneWidget);

        // Tap Done -> invokes stopLocalStt (flushes PCM), NOT stopStt.
        await tester.tap(find.text('완료'));
        await tester.pump();
        expect(nativeCalls.last.method, 'stopLocalStt');
        expect(find.text('음성 변환 중…'), findsOneWidget);

        // Native emits processing state, then final local transcript, then idle.
        voiceService.emitForTest(
          const VoiceEvent(
            kind: VoiceEventKind.state,
            state: 'processing',
            engine: 'local',
          ),
        );
        await tester.pump();
        expect(find.text('음성 변환 중…'), findsOneWidget);

        voiceService.emitForTest(
          const VoiceEvent(
            kind: VoiceEventKind.transcript,
            text: '온디바이스 로컬 음성인식 테스트입니다',
            isFinal: true,
            engine: 'local',
          ),
        );
        voiceService.emitForTest(
          const VoiceEvent(
            kind: VoiceEventKind.state,
            state: 'idle',
            engine: 'local',
          ),
        );
        await tester.pumpAndSettle();

        final textField = tester.widget<TextField>(find.byType(TextField));
        expect(textField.controller?.text, '온디바이스 로컬 음성인식 테스트입니다');
        expect(sentMessages, isEmpty); // Confirm-before-send!
        controller.dispose();
      },
    );

    testWidgets(
      'VoiceCallScreen turn mode uses startLocalStt/stopLocalStt and falls back to device STT if local start fails',
      (tester) async {
        const channel = MethodChannel('si.insightflo.peers_bridge/voice_call_local');
        final nativeCalls = <String>[];
        var localStartShouldSucceed = true;

        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            nativeCalls.add(call.method);
            if (call.method == 'localModelStatus') {
              return <String, dynamic>{
                'installed': true,
                'downloading': false,
                'phase': 'ready',
                'progress': 1.0,
                'bytesDownloaded': 297795584,
                'bytesTotal': 297795584,
                'diskBytes': 297795584,
                'modelId': 'cohere-transcribe-2.0-nano',
              };
            }
            if (call.method == 'startLocalStt') {
              return localStartShouldSucceed;
            }
            return true;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          );
        });

        final voiceService = VoiceService(
          channel: channel,
          isAndroidOverride: true,
        );
        final controller = HubController(
          enableNotifications: false,
          voiceService: voiceService,
          clientFactory: (_) => DemoHubApiClient(korean: true),
        );
        addTearDown(controller.dispose);
        await controller.enterDemoMode();
        await controller.refreshLocalSttStatus();
        expect(await controller.enableLocalSttAsDefault(), isTrue);

        final peer = controller.peers.firstWhere((p) => !p.isHuman && !p.isHost);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: VoiceCallScreen(
              controller: controller,
              peer: peer,
              voiceService: voiceService,
              callTokenLoader: (_, {roomId, language}) async =>
                  throw Exception('turn-mode-only'),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // 1) Local STT starts and flushes with stopLocalStt.
        final speakBtn = find.byKey(const ValueKey('voice-call-turn-speak-btn'));
        expect(speakBtn, findsOneWidget);
        await tester.tap(speakBtn);
        await tester.pump();
        expect(nativeCalls.last, 'startLocalStt');

        await tester.tap(speakBtn);
        await tester.pump();
        expect(nativeCalls.last, 'stopLocalStt');

        // Emit idle to return to idle state.
        voiceService.emitForTest(
          const VoiceEvent(
            kind: VoiceEventKind.state,
            state: 'idle',
            engine: 'local',
          ),
        );
        await tester.pump();

        // 2) If startLocalStt returns false, safely fall back to startDeviceStt.
        localStartShouldSucceed = false;
        await tester.tap(speakBtn);
        await tester.pump();
        expect(nativeCalls.last, 'startDeviceStt');
      },
    );
  });
}
