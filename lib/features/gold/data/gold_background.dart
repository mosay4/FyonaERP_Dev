import 'dart:convert';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart' show Color;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../domain/gold_models.dart';
import '../presentation/gold_alerts.dart';

/// Gold alerts while the app is closed (iPhone, and Android builds with push).
///
/// The server sends the market pulse (price, FX, market events) to the topic
/// [goldTopic] — market data only. The phone keeps a small copy of its alert
/// choices here (not the wallet: grams and money stay in the encrypted file)
/// and decides by itself, in the background, whether to show a notification.
/// The same alert state is used by the open app, so nothing fires twice.
abstract final class GoldBackground {
  static const goldTopic = 'gold_market_v1';
  static const _mirrorKey = 'gold_bg_v1';
  static const _stateKey = 'gold_alert_state_v1';

  /// The open app writes the choices the background needs.
  static Future<void> mirror({
    required bool enabled,
    required String currency,
    required GoldAlertSettings settings,
    required String lang,
  }) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString(_mirrorKey, jsonEncode({
      'enabled': enabled,
      'currency': currency,
      'settings': settings.toJson(),
      'lang': lang,
    }));
    await syncTopic(enabled && settings.any);
  }

  static Future<Map<String, Object?>> loadState() async {
    final sp = await SharedPreferences.getInstance();
    try {
      final v = jsonDecode(sp.getString(_stateKey) ?? '{}');
      return v is Map ? Map<String, Object?>.from(v) : {};
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveState(Map<String, Object?> state) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString(_stateKey, jsonEncode(state));
  }

  /// Wallet turned off: the background stops (and leaves the topic).
  static Future<void> disable() async {
    final sp = await SharedPreferences.getInstance();
    final raw = sp.getString(_mirrorKey);
    if (raw != null) {
      try {
        final m = Map<String, Object?>.from(jsonDecode(raw) as Map);
        await sp.setString(_mirrorKey, jsonEncode({...m, 'enabled': false}));
      } catch (_) {}
    }
    await syncTopic(false);
  }

  static bool? _subscribed;

  /// Subscribed only while the wallet is on and at least one alert is on.
  static Future<void> syncTopic(bool on) async {
    if (_subscribed == on) return;
    try {
      if (Firebase.apps.isEmpty) return; // builds without push: open-app alerts only
      if (on) {
        await FirebaseMessaging.instance.subscribeToTopic(goldTopic);
      } else {
        await FirebaseMessaging.instance.unsubscribeFromTopic(goldTopic);
      }
      _subscribed = on;
    } catch (_) {}
  }

  static FlutterLocalNotificationsPlugin? _plugin;

  static Future<void> _show(String kind, String key, String title, String body) async {
    var p = _plugin;
    if (p == null) {
      p = FlutterLocalNotificationsPlugin();
      await p.initialize(
        settings: const InitializationSettings(
          android: AndroidInitializationSettings('@drawable/ic_launcher'),
          iOS: DarwinInitializationSettings(
            requestAlertPermission: false,
            requestBadgePermission: false,
            requestSoundPermission: false,
          ),
        ),
      );
      _plugin = p;
    }
    await p.show(
      id: 770000 + key.hashCode.abs() % 100000,
      title: title,
      body: body,
      notificationDetails: goldNotificationDetails(kind),
      payload: '/personal/gold',
    );
  }

  /// The pulse → the quote in the user's currency (null if unusable).
  static GoldQuote? quoteOf(Map<String, dynamic> data, String currency) {
    final spot = double.tryParse('${data['spot_usd_oz'] ?? ''}');
    final ts = double.tryParse('${data['ts'] ?? ''}');
    if (spot == null || spot <= 0 || ts == null) return null;
    double? fx = currency == 'USD' ? 1.0 : null;
    try {
      final m = jsonDecode('${data['fx'] ?? '{}'}');
      if (m is Map && m[currency] is num) fx = (m[currency] as num).toDouble();
    } catch (_) {}
    if (fx == null) return null;
    return GoldQuote(
      spotUsdPerOunce: spot,
      currency: currency,
      fx: fx,
      updatedAt: DateTime.fromMillisecondsSinceEpoch((ts * 1000).round(), isUtc: true),
      status: '${data['status'] ?? 'stale'}',
      marketClosed: data['market'] == 'closed',
    );
  }

  static List<Map<String, Object?>> eventsOf(Map<String, dynamic> data) {
    try {
      final v = jsonDecode('${data['events'] ?? '[]'}');
      return [for (final e in (v is List ? v : const [])) if (e is Map) Map<String, Object?>.from(e)];
    } catch (_) {
      return const [];
    }
  }

  /// Background or foreground: one market pulse. Returns the alerts shown.
  static Future<int> handlePulse(
    Map<String, dynamic> data, {
    Future<void> Function(String kind, String key, String title, String body)? show,
  }) async {
    if (data['type'] != 'gold_tick') return 0;
    final sp = await SharedPreferences.getInstance();
    Map<String, Object?> m;
    try {
      m = Map<String, Object?>.from(jsonDecode(sp.getString(_mirrorKey) ?? '{}') as Map);
    } catch (_) {
      return 0;
    }
    if (m['enabled'] != true) return 0;
    final settings = GoldAlertSettings.fromJson(
        m['settings'] is Map ? Map<String, Object?>.from(m['settings'] as Map) : null);
    if (!settings.any) return 0;
    final q = quoteOf(data, '${m['currency'] ?? 'USD'}');
    if (q == null) return 0;
    final state = await loadState();
    final r = goldAlertDecide(settings, q, state, events: eventsOf(data));
    await saveState({...r.state, 'events_since': state['events_since']});
    if (r.fire.isEmpty) return 0;
    final ar = m['lang'] != 'en';
    final post = show ?? _show;
    var n = 0;
    for (final (kind, key, textAr, textEn) in r.fire) {
      await post(kind, key, ar ? 'محفظة الذهب' : 'Gold Wallet', ar ? textAr : textEn);
      n++;
    }
    return n;
  }
}

/// Same look and sound per kind in the app and in the background.
NotificationDetails goldNotificationDetails(String kind) {
  const sounds = {'up': 'gold_up', 'down': 'gold_down', 'opportunity': 'gold_opportunity'};
  final sound = sounds[kind] ?? 'gold_alert';
  return NotificationDetails(
    android: AndroidNotificationDetails(
      'gold_${sound}_channel',
      'FYONA Gold',
      channelDescription: 'Gold Wallet alerts',
      importance: Importance.high,
      priority: Priority.high,
      autoCancel: true,
      icon: 'ic_launcher',
      color: const Color(0xFF000000),
      sound: RawResourceAndroidNotificationSound(sound),
    ),
    iOS: DarwinNotificationDetails(presentAlert: true, presentBadge: true, presentSound: true, sound: '$sound.wav'),
  );
}
