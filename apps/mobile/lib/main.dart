import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'l10n/app_strings.dart';
import 'screens/home_shell.dart';
import 'screens/onboarding_screen.dart';
import 'services/notification_service.dart';
import 'state/hub_controller.dart';
import 'theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Notification setup is plugin work that does not gate the first frame.
  unawaited(NotificationService.instance.init().catchError((_) {}));
  final controller = HubController(defaultLanguage: AppLanguage.system);
  // Local prefs load only; the hub snapshot fetch continues in the background
  // so the native splash is released as soon as the first frame is ready.
  await controller.init(waitForConnect: false);
  runApp(PeersBridgeApp(controller: controller));
}

/// Unfocuses active text inputs and hides the soft keyboard whenever a full
/// [PageRoute] transition occurs (push/pop/remove/replace), while leaving
/// [PopupRoute] / [ModalBottomSheetRoute] overlays untouched so closing a
/// transient sheet or menu does not dismiss the underlying composer keyboard.
class DismissKeyboardNavigatorObserver extends NavigatorObserver {
  void _dismissKeyboard() {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(
      SystemChannels.textInput
          .invokeMethod<void>('TextInput.hide')
          .catchError((_) {}),
    );
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      _dismissKeyboard();
    }
    super.didPush(route, previousRoute);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      _dismissKeyboard();
    }
    super.didPop(route, previousRoute);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      _dismissKeyboard();
    }
    super.didRemove(route, previousRoute);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (newRoute is PageRoute || oldRoute is PageRoute) {
      _dismissKeyboard();
    }
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
  }
}

class PeersBridgeApp extends StatefulWidget {
  const PeersBridgeApp({super.key, required this.controller});

  final HubController controller;

  @override
  State<PeersBridgeApp> createState() => _PeersBridgeAppState();
}

class _PeersBridgeAppState extends State<PeersBridgeApp>
    with WidgetsBindingObserver {
  late final ThemeData _lightTheme;
  late final ThemeData _darkTheme;
  late final DismissKeyboardNavigatorObserver _keyboardObserver;

  @override
  void initState() {
    super.initState();
    _lightTheme = buildLightTheme();
    _darkTheme = buildDarkTheme();
    _keyboardObserver = DismissKeyboardNavigatorObserver();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        FocusManager.instance.primaryFocus?.unfocus(
          disposition: UnfocusDisposition.scope,
        );
        unawaited(
          SystemChannels.textInput
              .invokeMethod<void>('TextInput.hide')
              .catchError((_) {}),
        );
        widget.controller.pauseForegroundStream();
      case AppLifecycleState.detached:
        widget.controller.pauseForegroundStream();
      case AppLifecycleState.resumed:
        widget.controller.resumeForegroundStream(probeIfActive: true);
      case AppLifecycleState.inactive:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        return MaterialApp(
          title: 'peers-bridge',
          debugShowCheckedModeBanner: false,
          themeMode: controller.themeMode,
          theme: _lightTheme,
          darkTheme: _darkTheme,
          navigatorObservers: <NavigatorObserver>[_keyboardObserver],
          builder: (context, child) {
            final scale = controller.fontScale;
            if ((scale - 1.0).abs() < 0.001) {
              return child!;
            }
            final media = MediaQuery.of(context);
            final baseScale = MediaQuery.textScalerOf(context).scale(1.0);
            final combined = baseScale * scale;
            return MediaQuery(
              data: media.copyWith(textScaler: TextScaler.linear(combined)),
              child: child!,
            );
          },
          home: !controller.initialized
              ? const Scaffold(
                  body: Center(child: CircularProgressIndicator()),
                )
              : (controller.activeHub == null
                  ? OnboardingScreen(controller: controller)
                  : HomeShell(controller: controller)),
        );
      },
    );
  }
}
