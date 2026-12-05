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

class PeersBridgeApp extends StatelessWidget {
  const PeersBridgeApp({super.key, required this.controller});

  final HubController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        return MaterialApp(
          title: 'peers-bridge',
          debugShowCheckedModeBanner: false,
          themeMode: controller.themeMode,
          theme: buildLightTheme(),
          darkTheme: buildDarkTheme(),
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
