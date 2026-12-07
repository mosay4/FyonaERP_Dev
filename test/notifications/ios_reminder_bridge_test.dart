// Owner 07-12: every notification must show with the app closed. Debt and
// recurring reminders went only through Android's native alarm channel, so an
// iPhone never scheduled them. This proves the iPhone path hands them to the
// system scheduler (which fires with the app closed).
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/shared/services/ios_reminder_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dexterous.com/flutter/local_notifications');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    IosReminderBridge.debugIsIos = true;
    // On a phone the plugin registrant does this at start-up.
    IOSFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    IosReminderBridge.debugIsIos = null;
  });

  test('a future reminder is scheduled with the system at its exact instant',
      () async {
    final at = DateTime.now().add(const Duration(hours: 3));
    await IosReminderBridge.schedule(
      id: 4242,
      millis: at.millisecondsSinceEpoch,
      title: 'دين مستحق',
      body: 'موعد السداد اليوم',
      route: '/personal/debts?id=d1',
    );
    final call = calls.singleWhere((c) => c.method == 'zonedSchedule');
    final args = Map<String, Object?>.from(call.arguments as Map);
    expect(args['id'], 4242);
    expect(args['title'], 'دين مستحق');
    expect(args['payload'], '/personal/debts?id=d1');
    expect(args['timeZoneName'], 'Etc/UTC');
    final utc = at.toUtc();
    expect(args['scheduledDateTime'].toString().startsWith(
        '${utc.year.toString().padLeft(4, '0')}-${utc.month.toString().padLeft(2, '0')}-${utc.day.toString().padLeft(2, '0')}T${utc.hour.toString().padLeft(2, '0')}:${utc.minute.toString().padLeft(2, '0')}'), isTrue);
    final ios = Map<String, Object?>.from(args['platformSpecifics'] as Map);
    expect(ios['presentAlert'], true);
    expect(ios['presentSound'], true);
  });

  test('a past reminder is not scheduled, and cancel reaches the system',
      () async {
    await IosReminderBridge.schedule(
      id: 7,
      millis: DateTime.now().subtract(const Duration(minutes: 1)).millisecondsSinceEpoch,
      title: 't',
      body: 'b',
    );
    expect(calls.where((c) => c.method == 'zonedSchedule'), isEmpty);
    await IosReminderBridge.cancel(7);
    expect(calls.where((c) => c.method == 'cancel').length, 1);
  });

  test('Android is untouched: the bridge does nothing there', () async {
    IosReminderBridge.debugIsIos = false;
    await IosReminderBridge.schedule(
      id: 9,
      millis: DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      title: 't',
      body: 'b',
    );
    await IosReminderBridge.cancel(9);
    expect(calls, isEmpty);
  });
}
