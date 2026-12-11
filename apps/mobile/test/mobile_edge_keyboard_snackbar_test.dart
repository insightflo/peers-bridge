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
import 'package:peers_bridge_mobile/main.dart';
import 'package:peers_bridge_mobile/models/hub_models.dart';
import 'package:peers_bridge_mobile/screens/board_tab.dart';
import 'package:peers_bridge_mobile/screens/chat_room_screen.dart';
import 'package:peers_bridge_mobile/screens/home_shell.dart';
import 'package:peers_bridge_mobile/screens/hubs_tab.dart';
import 'package:peers_bridge_mobile/services/background_alert_service.dart';
import 'package:peers_bridge_mobile/services/hub_api_client.dart';
import 'package:peers_bridge_mobile/state/hub_controller.dart';
import 'package:peers_bridge_mobile/theme/app_theme.dart';
import 'package:peers_bridge_mobile/widgets/app_sheet.dart';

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

class _FakeMobileHub {
  _FakeMobileHub({
    List<Map<String, dynamic>>? messages,
    List<Map<String, dynamic>>? tasks,
  }) : messages =
           messages ??
           [
             {
               'id': 10,
               'from_id': 'b1',
               'from_alias': '운영봇',
               'to_id': 'me1',
               'room_id': 'direct:b1',
               'text': '초안 검토 부탁드립니다.',
               'sent_at': '2026-12-09T01:00:00Z',
               'delivered': 1,
             },
             {
               'id': 11,
               'from_id': 'me1',
               'from_alias': 'CEO',
               'to_id': 'b1',
               'room_id': 'direct:b1',
               'reply_to_id': 10,
               'text': '좋습니다. 바로 진행해 주세요.',
               'sent_at': '2026-12-09T01:05:00Z',
               'delivered': 1,
             },
           ],
       tasks =
           tasks ??
           [
             {
               'id': 42,
               'title': '모바일 엣지투엣지 시트 검증',
               'description': '하단 내비게이션 바와 겹치지 않는지 확인',
               'status': 'in_progress',
               'priority': 'high',
               'assignees': ['b1'],
               'created_at': '2026-12-09T01:00:00Z',
               'updated_at': '2026-12-09T01:02:00Z',
             },
           ];

  final List<StreamController<List<int>>> _sse = [];
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> tasks;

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
      if (p.endsWith('/health')) {
        return _jsonResp({'status': 'ok', 'peers': 2});
      }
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
          ],
          'recent_messages': messages,
          'rooms': const [],
          'tasks': tasks,
          'task_counts': {
            'queued': 0,
            'in_progress': tasks.length,
            'review': 0,
            'done': 0,
          },
          'auto_task_enabled': false,
        });
      }
      if (p.endsWith('/api/messages') && req.method == 'GET') {
        return _jsonResp({
          'messages': messages,
          'has_more': false,
          'next_before_id': null,
        });
      }
      if (p.endsWith('/api/tasks') && req.method == 'GET') {
        return _jsonResp({'tasks': tasks});
      }
      return _jsonResp({'ok': true});
    });
    return HubApiClient(
      baseUrl: profile.url,
      token: profile.token,
      httpClient: mock,
    );
  }

  Future<void> dispose() async {
    for (final c in _sse) {
      await c.close();
    }
    _sse.clear();
  }
}

Future<HubController> _initFakeController(
  _FakeMobileHub hub, {
  BackgroundAlertService? backgroundAlertService,
  bool seedActiveHub = true,
}) async {
  SharedPreferences.setMockInitialValues(
    seedActiveHub
        ? {
            'peers_bridge.hubs.v1': jsonEncode([
              {
                'id': 'hub1',
                'name': 'Test Hub',
                'url': 'https://hub1.example.test',
                'token': 'tok',
              },
            ]),
            'peers_bridge.active_hub.v1': 'hub1',
          }
        : {},
  );
  final controller = HubController(
    defaultLanguage: AppLanguage.ko,
    enableNotifications: false,
    backgroundAlertService: backgroundAlertService,
    clientFactory: hub.buildClient,
  );
  await controller.init();
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('1. AppSheetSafeArea & edge-to-edge modal bottom sheets', () {
    testWidgets(
      'applies 48dp nav-bar inset when keyboard closed and exact 300dp with zero double-padding when keyboard open',
      (tester) async {
        const screenSize = Size(360, 640);
        tester.view.physicalSize = screenSize;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        // Case A: keyboard closed, 48dp 3-button bottom nav bar.
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: screenSize,
              padding: EdgeInsets.only(bottom: 48),
              viewPadding: EdgeInsets.only(bottom: 48),
              viewInsets: EdgeInsets.zero,
            ),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: AppSheetSafeArea(
                  child: Container(
                    key: const ValueKey('sheet-bottom-cta'),
                    height: 48,
                    color: Colors.teal,
                  ),
                ),
              ),
            ),
          ),
        );

        final rectClosed = tester.getRect(
          find.byKey(const ValueKey('sheet-bottom-cta')),
        );
        expect(screenSize.height - rectClosed.bottom, 48.0);

        // Case B: keyboard open (300dp). Flutter reduces padding.bottom to 0.
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: screenSize,
              padding: EdgeInsets.zero,
              viewPadding: EdgeInsets.only(bottom: 48),
              viewInsets: EdgeInsets.only(bottom: 300),
            ),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: AppSheetSafeArea(
                  child: Container(
                    key: const ValueKey('sheet-bottom-cta'),
                    height: 48,
                    color: Colors.teal,
                  ),
                ),
              ),
            ),
          ),
        );

        final rectOpen = tester.getRect(
          find.byKey(const ValueKey('sheet-bottom-cta')),
        );
        // Must be exact 300dp (NOT 348dp double-padded).
        expect(screenSize.height - rectOpen.bottom, 300.0);
      },
    );

    testWidgets(
      'nested AppSheetSafeArea consumes bottom viewInsets exactly once (300dp, not 600dp)',
      (tester) async {
        const screenSize = Size(412, 915);
        tester.view.physicalSize = screenSize;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: screenSize,
              viewPadding: EdgeInsets.only(bottom: 48),
              viewInsets: EdgeInsets.only(bottom: 300),
            ),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: AppSheetSafeArea(
                  child: AppSheetSafeArea(
                    child: Container(
                      key: const ValueKey('nested-sheet-bottom-cta'),
                      height: 48,
                      color: Colors.teal,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        final rect = tester.getRect(
          find.byKey(const ValueKey('nested-sheet-bottom-cta')),
        );
        // Nested layers must still apply exact 300dp (NOT 600dp).
        expect(screenSize.height - rect.bottom, 300.0);
      },
    );

    testWidgets(
      '_ReplyThreadSheet renders bottom reply CTA cleanly above 48dp bottom nav bar without overflow at 360x640 @ 1.3x',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        tester.view.padding = const FakeViewPadding(bottom: 48);
        tester.view.viewPadding = const FakeViewPadding(bottom: 48);
        tester.view.viewInsets = FakeViewPadding.zero;
        addTearDown(tester.view.reset);

        final hub = _FakeMobileHub();
        final controller = await _initFakeController(hub);
        addTearDown(() async {
          controller.dispose();
          await hub.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            builder: (ctx, child) => MediaQuery(
              data: MediaQuery.of(ctx).copyWith(
                textScaler: const TextScaler.linear(1.3),
              ),
              child: child!,
            ),
            home: ChatRoomScreen(
              controller: controller,
              roomId: 'direct:b1',
            ),
          ),
        );
        await tester.pumpAndSettle();

        final pillFinder = find.byKey(const ValueKey('msg-thread-pill-10'));
        expect(pillFinder, findsOneWidget);
        await tester.tap(pillFinder);
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('reply-thread-sheet')), findsOneWidget);
        final replyBtn = find.byKey(const Key('reply-thread-reply-btn'));
        expect(replyBtn, findsOneWidget);
        final btnRect = tester.getRect(replyBtn);
        // Button must sit strictly above the 48dp system nav bar (640 - 48 = 592).
        expect(btnRect.bottom, lessThanOrEqualTo(640.0 - 48.0));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '_TaskDetailSheet keeps SafeArea inside DraggableScrollableSheet above 48dp nav bar without overflow at 360x640 @ 1.3x',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        tester.view.padding = const FakeViewPadding(bottom: 48);
        tester.view.viewPadding = const FakeViewPadding(bottom: 48);
        tester.view.viewInsets = FakeViewPadding.zero;
        addTearDown(tester.view.reset);

        final hub = _FakeMobileHub();
        final controller = await _initFakeController(hub);
        addTearDown(() async {
          controller.dispose();
          await hub.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            builder: (ctx, child) => MediaQuery(
              data: MediaQuery.of(ctx).copyWith(
                textScaler: const TextScaler.linear(1.3),
              ),
              child: child!,
            ),
            home: Scaffold(body: BoardTab(controller: controller)),
          ),
        );
        await tester.pumpAndSettle();

        final taskCard = find.byKey(const ValueKey('task-card-tap-42'));
        expect(taskCard, findsOneWidget);
        await tester.tap(taskCard);
        await tester.pumpAndSettle();

        final sheetList = find.byKey(const ValueKey('task-detail-sheet-42'));
        expect(sheetList, findsOneWidget);
        // AppSheetSafeArea must be INSIDE DraggableScrollableSheet (descendant).
        expect(
          find.descendant(
            of: find.byType(DraggableScrollableSheet),
            matching: find.byType(AppSheetSafeArea),
          ),
          findsOneWidget,
        );
        // ListView bottom must sit cleanly above the 48dp navigation bar.
        final listRect = tester.getRect(sheetList);
        expect(listRect.bottom, lessThanOrEqualTo(640.0 - 48.0));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('2. SnackBar WCAG AA contrast, theme caching & persistence', () {
    test(
      'dark and light SnackBarThemeData actionTextColor meets WCAG AA >= 4.5:1 contrast',
      () {
        final darkSnack = buildDarkTheme().snackBarTheme;
        final lightSnack = buildLightTheme().snackBarTheme;

        expect(darkSnack.actionTextColor, isNotNull);
        expect(darkSnack.backgroundColor, isNotNull);
        expect(lightSnack.actionTextColor, isNotNull);
        expect(lightSnack.backgroundColor, isNotNull);

        final darkRatio = _contrastRatio(
          darkSnack.actionTextColor!,
          darkSnack.backgroundColor!,
        );
        final lightRatio = _contrastRatio(
          lightSnack.actionTextColor!,
          lightSnack.backgroundColor!,
        );

        expect(darkRatio, greaterThanOrEqualTo(4.5));
        expect(lightRatio, greaterThanOrEqualTo(4.5));
      },
    );

    testWidgets(
      'PeersBridgeApp caches ThemeData identity and keeps SnackBar close icon visible across controller.notifyListeners()',
      (tester) async {
        final hub = _FakeMobileHub();
        final controller = await _initFakeController(hub);
        addTearDown(() async {
          controller.dispose();
          await hub.dispose();
        });

        await tester.pumpWidget(PeersBridgeApp(controller: controller));
        await tester.pumpAndSettle();

        final appBefore = tester.widget<MaterialApp>(find.byType(MaterialApp));
        final lightBefore = appBefore.theme;
        final darkBefore = appBefore.darkTheme;

        final scaffoldCtx = tester.element(find.byType(HomeShell));
        ScaffoldMessenger.of(scaffoldCtx).showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 5),
            persist: false,
            content: const Text(
              '앱이 닫혀도 알림을 받으려면 알림 권한과 배터리 제한 해제를 허용해 주세요.',
            ),
            action: SnackBarAction(label: '배터리 설정', onPressed: () {}),
          ),
        );
        await tester.pumpAndSettle();
        final snackCloseIcon = find.descendant(
          of: find.byType(SnackBar),
          matching: find.byIcon(Icons.close),
        );
        expect(snackCloseIcon, findsOneWidget);

        // Trigger controller rebuild (simulating SSE event / heartbeat).
        // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
        controller.notifyListeners();

        // Pump through what used to be the 200ms AnimatedTheme lerp window.
        for (final stepMs in [16, 50, 100, 150, 220]) {
          await tester.pump(Duration(milliseconds: stepMs));
          expect(
            snackCloseIcon,
            findsOneWidget,
            reason: 'Close icon must never drop during frame +${stepMs}ms',
          );
        }

        final appAfter = tester.widget<MaterialApp>(find.byType(MaterialApp));
        expect(identical(appAfter.theme, lightBefore), isTrue);
        expect(identical(appAfter.darkTheme, darkBefore), isTrue);
      },
    );

    testWidgets(
      'HubsTab background-push permission SnackBar sets persist: false and auto-dismisses after duration',
      (tester) async {
        const bgChannel = MethodChannel(BackgroundAlertService.channelName);
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(bgChannel, (call) async {
          switch (call.method) {
            case 'start':
              return true;
            case 'stop':
              return true;
            case 'isRunning':
              return true;
            case 'getPermissionStatus':
              return <String, dynamic>{
                'notificationsGranted': true,
                'micGranted': false,
                'batteryOptimizationIgnored': false,
                'backgroundServiceRunning': true,
              };
            default:
              return null;
          }
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(bgChannel, null);
        });

        final bgService = BackgroundAlertService(isAndroidOverride: true);
        final hub = _FakeMobileHub();
        final controller = await _initFakeController(
          hub,
          backgroundAlertService: bgService,
        );
        addTearDown(() async {
          controller.dispose();
          await hub.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(
              body: HubsTab(controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final bgSwitchFinder = find.widgetWithText(
          SwitchListTile,
          '백그라운드 푸시 유지 (Android)',
        );
        await tester.scrollUntilVisible(
          bgSwitchFinder,
          250,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        await tester.tap(bgSwitchFinder);
        await tester.pumpAndSettle();

        final snackFinder = find.byType(SnackBar);
        expect(snackFinder, findsOneWidget);
        final snackWidget = tester.widget<SnackBar>(snackFinder);
        expect(snackWidget.persist, isFalse);

        // Advance past the 5s SnackBar duration + exit animation; must auto-dismiss.
        await tester.pump(const Duration(seconds: 6));
        await tester.pumpAndSettle();
        expect(find.byType(SnackBar), findsNothing);
      },
    );
  });

  group('3. Keyboard & Focus dismissal across tabs, routes, and composer', () {
    testWidgets(
      'HomeShell tab switching unfocuses focused TextField in IndexedStack tab',
      (tester) async {
        final hub = _FakeMobileHub();
        final controller = await _initFakeController(hub);
        addTearDown(() async {
          controller.dispose();
          await hub.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: HomeShell(
              controller: controller,
              initialTabIndex: 1, // BoardTab with board-quick-add-field
            ),
          ),
        );
        await tester.pumpAndSettle();

        final quickAdd = find.byKey(const ValueKey('board-quick-add-field'));
        expect(quickAdd, findsOneWidget);
        await tester.tap(quickAdd);
        await tester.pumpAndSettle();

        final fieldWidget = tester.widget<TextField>(quickAdd);
        final hasFocusBefore =
            fieldWidget.focusNode?.hasFocus ??
            (FocusManager.instance.primaryFocus != null);
        expect(hasFocusBefore, isTrue);
        expect(FocusManager.instance.primaryFocus, isNotNull);

        // Switch to Chats tab via bottom NavigationBar.
        await tester.tap(find.text('대화방').last);
        await tester.pumpAndSettle();

        // Focused TextField must no longer hold primary focus.
        expect(
          FocusManager.instance.primaryFocus?.context?.widget,
          isNot(isA<EditableText>()),
        );
      },
    );

    testWidgets(
      'DismissKeyboardNavigatorObserver unfocuses on PageRoute push/pop/replace but NOT on ModalBottomSheetRoute pop',
      (tester) async {
        final observer = DismissKeyboardNavigatorObserver();
        final composerFocus = FocusNode(debugLabel: 'composer');
        addTearDown(composerFocus.dispose);

        late BuildContext rootCtx;

        await tester.pumpWidget(
          MaterialApp(
            navigatorObservers: [observer],
            home: Builder(
              builder: (ctx) {
                rootCtx = ctx;
                return Scaffold(
                  body: TextField(
                    key: const ValueKey('observer-test-field'),
                    focusNode: composerFocus,
                  ),
                );
              },
            ),
          ),
        );

        // 1. Focus composer, open ModalBottomSheetRoute, pop it -> composer MUST KEEP focus.
        composerFocus.requestFocus();
        await tester.pumpAndSettle();
        expect(composerFocus.hasFocus, isTrue);

        unawaited(
          showModalBottomSheet<void>(
            context: rootCtx,
            builder: (sheetCtx) => SizedBox(
              height: 160,
              child: Center(
                child: TextButton(
                  key: const ValueKey('close-test-sheet-btn'),
                  onPressed: () => Navigator.of(sheetCtx).pop(),
                  child: const Text('Close'),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('close-test-sheet-btn')));
        await tester.pumpAndSettle();
        expect(
          composerFocus.hasFocus,
          isTrue,
          reason:
              'Closing a ModalBottomSheetRoute over a PageRoute must NOT dismiss composer focus',
        );

        // 2. Push a full PageRoute -> must unfocus.
        final secondFocus = FocusNode(debugLabel: 'second');
        addTearDown(secondFocus.dispose);

        unawaited(
          Navigator.of(rootCtx).push(
            MaterialPageRoute<void>(
              builder: (pageCtx) => Scaffold(
                body: Column(
                  children: [
                    TextField(
                      key: const ValueKey('second-page-field'),
                      focusNode: secondFocus,
                    ),
                    TextButton(
                      key: const ValueKey('replace-page-btn'),
                      onPressed: () {
                        Navigator.of(pageCtx).pushReplacement(
                          MaterialPageRoute<void>(
                            builder: (_) => const Scaffold(
                              body: Text('Replaced Page'),
                            ),
                          ),
                        );
                      },
                      child: const Text('Replace'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(composerFocus.hasFocus, isFalse);

        // 3. Focus field on second PageRoute, then pushReplacement -> must unfocus.
        secondFocus.requestFocus();
        await tester.pumpAndSettle();
        expect(secondFocus.hasFocus, isTrue);

        await tester.tap(find.byKey(const ValueKey('replace-page-btn')));
        await tester.pumpAndSettle();
        expect(secondFocus.hasFocus, isFalse);

        // 4. Focus a field on replaced PageRoute, then pop -> must unfocus.
        final thirdFocus = FocusNode(debugLabel: 'third');
        addTearDown(thirdFocus.dispose);
        unawaited(
          Navigator.of(rootCtx).push(
            MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                body: TextField(focusNode: thirdFocus),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        thirdFocus.requestFocus();
        await tester.pumpAndSettle();
        expect(thirdFocus.hasFocus, isTrue);

        Navigator.of(rootCtx).pop();
        await tester.pumpAndSettle();
        expect(thirdFocus.hasFocus, isFalse);
      },
    );

    testWidgets(
      'ChatRoomScreen ListView uses onDrag dismiss and composer TapRegion keeps focus on internal/slash taps while unfocusing on outside taps',
      (tester) async {
        final hub = _FakeMobileHub();
        final controller = await _initFakeController(hub);
        addTearDown(() async {
          controller.dispose();
          await hub.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(
              controller: controller,
              roomId: 'direct:b1',
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Timeline ListView must dismiss keyboard on drag.
        final listView = tester.widget<ListView>(find.byType(ListView).first);
        expect(
          listView.keyboardDismissBehavior,
          ScrollViewKeyboardDismissBehavior.onDrag,
        );

        // Focus composer TextField.
        final composerField = find.byType(TextField).last;
        await tester.tap(composerField);
        await tester.pumpAndSettle();

        final composerWidget = tester.widget<TextField>(composerField);
        final textFocus = composerWidget.focusNode!;
        expect(textFocus.hasFocus, isTrue);

        // Tapping '/' button inside composer TapRegion preserves focus & opens slash menu.
        await tester.tap(find.byKey(const Key('chat-slash-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('chat-slash-menu')), findsOneWidget);
        expect(textFocus.hasFocus, isTrue);

        // Tapping a macro inside slash menu (same TapRegion group) preserves focus.
        await tester.tap(find.byKey(const ValueKey('slash-macro-builtin_summary')));
        await tester.pumpAndSettle();
        expect(textFocus.hasFocus, isTrue);

        // Tapping outside the composer (AppBar title area) dismisses focus.
        await tester.tap(find.byType(AppBar));
        await tester.pumpAndSettle();
        expect(textFocus.hasFocus, isFalse);
      },
    );

    testWidgets(
      'ChatRoomScreen composer shares EditableText TapRegion so Paste toolbar and selection handles keep focus and insert clipboard text while outside tap still unfocuses',
      (tester) async {
        const pastedText = '붙여넣기 테스트 텍스트';
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (MethodCall methodCall) async {
            if (methodCall.method == 'Clipboard.hasStrings') {
              return const <String, dynamic>{'value': true};
            }
            if (methodCall.method == 'Clipboard.getData') {
              return const <String, dynamic>{'text': pastedText};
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

        final hub = _FakeMobileHub();
        final controller = await _initFakeController(hub);
        addTearDown(() async {
          controller.dispose();
          await hub.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildDarkTheme(),
            home: ChatRoomScreen(
              controller: controller,
              roomId: 'direct:b1',
            ),
          ),
        );
        await tester.pumpAndSettle();

        final composerField = find.byType(TextField).last;
        final composerWidget = tester.widget<TextField>(composerField);
        final textFocus = composerWidget.focusNode!;
        final textCtrl = composerWidget.controller!;

        // Composer must use Flutter's official EditableText TapRegion groupId.
        expect(composerWidget.groupId, EditableText);

        // Focus composer TextField.
        await tester.tap(composerField);
        await tester.pumpAndSettle();
        expect(textFocus.hasFocus, isTrue);

        // Show native selection toolbar (Paste) in the app Overlay.
        final editableState = tester.state<EditableTextState>(
          find.descendant(
            of: composerField,
            matching: find.byType(EditableText),
          ),
        );
        editableState.showToolbar();
        await tester.pumpAndSettle();

        // Paste button must render inside the overlay toolbar.
        final pasteButton = find.text('Paste');
        expect(pasteButton, findsOneWidget);

        // Tapping Paste must NOT dismiss focus and MUST insert clipboard text.
        await tester.tap(pasteButton);
        await tester.pumpAndSettle();
        expect(textFocus.hasFocus, isTrue);
        expect(textCtrl.text, pastedText);

        // Tapping an overlay TextFieldTapRegion (simulating selection handle /
        // context menu) must also preserve composer focus.
        var handleTapped = false;
        final overlayEntry = OverlayEntry(
          builder: (_) => Positioned(
            top: 140,
            left: 48,
            child: TextFieldTapRegion(
              child: Material(
                child: GestureDetector(
                  key: const ValueKey('mock-selection-handle'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => handleTapped = true,
                  child: const SizedBox(width: 48, height: 48),
                ),
              ),
            ),
          ),
        );
        Overlay.of(tester.element(composerField)).insert(overlayEntry);
        addTearDown(() {
          if (overlayEntry.mounted) {
            overlayEntry.remove();
          }
        });
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('mock-selection-handle')));
        await tester.pumpAndSettle();
        expect(handleTapped, isTrue);
        expect(textFocus.hasFocus, isTrue);

        overlayEntry.remove();
        await tester.pumpAndSettle();

        // Tapping outside the composer (message list) must STILL unfocus cleanly.
        await tester.tap(
          find
              .descendant(
                of: find.byType(ListView).first,
                matching: find.text('초안 검토 부탁드립니다.'),
              )
              .first,
        );
        await tester.pumpAndSettle();
        expect(textFocus.hasFocus, isFalse);
      },
    );
  });
}
