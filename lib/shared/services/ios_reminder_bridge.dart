import 'dart:io';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/timezone.dart' as tz;

import 'notification_service.dart';

/// iPhone side of the personal reminders (debts + recurring rules).
///
/// Android schedules them through its native exact-alarm channel, which has
/// no iPhone counterpart: the call failed silently and an iPhone never got
/// the reminder. Here the same reminder is handed to the system as a
/// scheduled local notification, so it shows at its time with the app
/// closed. Same ids as the Android request codes; a new schedule for an id
/// replaces the old one. Never throws.
class IosReminderBridge {
  IosReminderBridge._();

  /// Test seam: force the platform answer.
  static bool? debugIsIos;
  static bool get active => debugIsIos ?? Platform.isIOS;

  static FlutterLocalNotificationsPlugin get _plugin =>
      NotificationService.sharedPlugin ?? FlutterLocalNotificationsPlugin();

  static const NotificationDetails _details = NotificationDetails(
    iOS: DarwinNotificationDetails(
      presentAlert: true,
      presentBanner: true,
      presentList: true,
      presentSound: true,
    ),
  );

  static Future<void> schedule({
    required int id,
    required int millis,
    required String title,
    required String body,
    String? route,
  }) async {
    if (!active) return;
    try {
      final at = DateTime.fromMillisecondsSinceEpoch(millis);
      if (!at.isAfter(DateTime.now())) return;
      await _plugin.zonedSchedule(
        id: id,
        scheduledDate: tz.TZDateTime.from(at.toUtc(), tz.UTC),
        notificationDetails: _details,
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        title: title,
        body: body,
        payload: route,
      );
    } catch (_) {}
  }

  static Future<void> showNow({
    required int id,
    required String title,
    required String body,
    String? route,
  }) async {
    if (!active) return;
    try {
      await _plugin.show(
        id: id,
        title: title,
        body: body,
        notificationDetails: _details,
        payload: route,
      );
    } catch (_) {}
  }

  static Future<void> cancel(int id) async {
    if (!active) return;
    try {
      await _plugin.cancel(id: id);
    } catch (_) {}
  }
}
