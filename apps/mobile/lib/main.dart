import 'package:flutter/material.dart';

import 'l10n/app_strings.dart';
import 'screens/home_shell.dart';
import 'screens/onboarding_screen.dart';
import 'services/notification_service.dart';
import 'state/hub_controller.dart';
import 'theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await NotificationService.instance.init();
  final controller = HubController(defaultLanguage: AppLanguage.system);
  await controller.init();
  runApp(PeersBridgeApp(controller: controller));
}

class PeersBridgeApp extends StatefulWidget {
  const PeersBridgeApp({super.key, required this.controller});

  final HubController controller;

  @override
  State<PeersBridgeApp> createState() => _PeersBridgeAppState();
}

class _PeersBridgeAppState extends State<PeersBridgeApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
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
          theme: buildLightTheme(),
          darkTheme: buildDarkTheme(),
          builder: (context, child) {
            final scale = controller.fontScale;
            if ((scale - 1.0).abs() < 0.001) {
              return child!;
            }
            final media = MediaQuery.of(context);
            final baseScale = MediaQuery.textScalerOf(context).scale(1.0);
            final combined = (baseScale * scale).clamp(0.85, 2.0).toDouble();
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
