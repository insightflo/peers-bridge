import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

class NotificationService {
  NotificationService._();
  static final NotificationService instance = NotificationService._();

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;
  int _nextId = 1000;

  Future<void> init() async {
    if (_initialized || kIsWeb) return;
    try {
      const androidSettings =
          AndroidInitializationSettings('@mipmap/ic_launcher');
      const iosSettings = DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      );
      const settings = InitializationSettings(
        android: androidSettings,
        iOS: iosSettings,
      );
      await _plugin.initialize(settings);
      _initialized = true;
    } catch (_) {
      // Gracefully ignore in widget tests or headless platforms.
    }
  }

  Future<bool> requestPermission() async {
    await init();
    if (!_initialized) return true;
    try {
      final androidImpl = _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      final androidOk = await androidImpl?.requestNotificationsPermission();

      final iosImpl = _plugin.resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin>();
      final iosOk = await iosImpl?.requestPermissions(
        alert: true,
        badge: true,
        sound: true,
      );
      return (androidOk ?? true) && (iosOk ?? true);
    } catch (_) {
      return false;
    }
  }

  Future<void> showAlert({
    required String title,
    required String body,
    String? payload,
    int? id,
  }) async {
    await init();
    if (!_initialized) return;
    try {
      const androidDetails = AndroidNotificationDetails(
        'peers_bridge_messages',
        'peers-bridge 알림',
        channelDescription: 'AI 봇 답장 및 업무 검토 알림',
        importance: Importance.high,
        priority: Priority.high,
        playSound: true,
        enableVibration: true,
      );
      const iosDetails = DarwinNotificationDetails();
      const details = NotificationDetails(
        android: androidDetails,
        iOS: iosDetails,
      );
      await _plugin.show(
        id ?? _nextId++,
        title,
        body,
        details,
        payload: payload,
      );
    } catch (_) {}
  }
}
