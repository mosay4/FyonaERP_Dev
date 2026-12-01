import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The verification code fills itself from its SMS on Android (owner,
/// 01-12) — Google's SMS Retriever: no SMS permission, nothing to allow.
/// The app sends its own hash ([appHash]) with the request, the server puts
/// it on the SMS's last line, and Play services hands that one message to
/// the app. iPhone fills it from the keyboard (one-time-code field).
abstract final class SmsCodeListener {
  static const _channel = MethodChannel('fyona/sms_code');
  static String? _hash;
  static bool _asked = false;
  static void Function(String text)? _onMessage;

  static bool get _android => !kIsWeb && Platform.isAndroid;

  /// This install's 11-character SMS hash (null off Android).
  static Future<String?> appHash() async {
    if (!_android) return null;
    if (_asked) return _hash;
    _asked = true;
    try {
      _hash = await _channel.invokeMethod<String>('appHash');
    } catch (_) {
      _hash = null;
    }
    return _hash;
  }

  /// Waits (up to 5 minutes) for the code SMS; [onMessage] gets its text.
  static Future<void> listen(void Function(String text) onMessage) async {
    if (!_android) return;
    _onMessage = onMessage;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'message' && call.arguments is String) {
        _onMessage?.call(call.arguments as String);
      }
    });
    try {
      await _channel.invokeMethod<bool>('listen');
    } catch (_) {}
  }

  static Future<void> stop() async {
    _onMessage = null;
    if (!_android) return;
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }
}
