import 'dart:io';

import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// معالج فارغ يُبقي العملية حيّة (CPU + WiFi Lock) أثناء الرفع والمتابعة في الخلفية.
@pragma('vm:entry-point')
void unpackBackgroundStartCallback() {
  FlutterForegroundTask.setTaskHandler(_IdleTaskHandler());
}

class _IdleTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}

/// خدمة العمل في الخلفية لأندرويد (آمنة: أي فشل هنا لا يوقف عملية الرفع أو المتابعة).
class BackgroundService {
  BackgroundService._();

  static bool _initialized = false;
  static String _lastText = '';

  static bool get supported => Platform.isAndroid;

  static void init() {
    if (!supported || _initialized) return;
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'apk_unpack_background',
        channelName: 'محوّل APK السحابي - الخلفية',
        channelDescription: 'يُبقي رفع الملف ومتابعة التحليل السحابي مستمرين عند الخروج من التطبيق',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
    _initialized = true;
  }

  /// يطلب إذن الإشعارات (أندرويد 13+) واستثناء توفير البطارية.
  static Future<void> requestPermissions() async {
    if (!supported) return;
    try {
      await FlutterForegroundTask.requestNotificationPermission();
      final ignoring = await FlutterForegroundTask.isIgnoringBatteryOptimizations;
      if (!ignoring) {
        await FlutterForegroundTask.requestIgnoreBatteryOptimization();
      }
    } catch (_) {}
  }

  static Future<void> start(String text) async {
    if (!supported) return;
    try {
      init();
      _lastText = text;
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.updateService(
          notificationTitle: 'محوّل APK السحابي',
          notificationText: text,
        );
      } else {
        await FlutterForegroundTask.startService(
          serviceId: 5821,
          notificationTitle: 'محوّل APK السحابي',
          notificationText: text,
          callback: unpackBackgroundStartCallback,
        );
      }
    } catch (_) {}
  }

  static Future<void> update(String text) async {
    if (!supported || text == _lastText) return;
    _lastText = text;
    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.updateService(
          notificationTitle: 'محوّل APK السحابي',
          notificationText: text,
        );
      }
    } catch (_) {}
  }

  static Future<void> stop() async {
    if (!supported) return;
    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.stopService();
      }
    } catch (_) {}
  }
}
