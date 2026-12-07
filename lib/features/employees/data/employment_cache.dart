import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// What this account last learnt about its employment (the stores it works
/// for, its own file in each), kept on the device: the «التوظيف» entry and
/// its pages open at once and work without internet, like the rest of the
/// app. The server stays the source — every live answer replaces the copy.
abstract final class EmploymentCache {
  static final Map<String, Object?> _memory = {};

  static String _key(String account, String name) =>
      'employment_v1_${account}_$name';

  /// The copy already in memory (no waiting), if this run has read it.
  static Object? peek(String? account, String name) =>
      account == null ? null : _memory[_key(account, name)];

  static Future<Object?> read(String? account, String name) async {
    if (account == null) return null;
    final key = _key(account, name);
    if (_memory.containsKey(key)) return _memory[key];
    try {
      final raw = (await SharedPreferences.getInstance()).getString(key);
      final value = raw == null ? null : jsonDecode(raw);
      // A live answer that arrived meanwhile is newer than the disk.
      return _memory.putIfAbsent(key, () => value);
    } catch (_) {
      return null;
    }
  }

  static Future<void> write(String? account, String name, Object value) async {
    if (account == null) return;
    final key = _key(account, name);
    _memory[key] = value;
    try {
      await (await SharedPreferences.getInstance()).setString(
        key,
        jsonEncode(value),
      );
    } catch (_) {
      // A cache write failure never breaks the screen.
    }
  }

  static List<Map<String, dynamic>>? rows(Object? value) => value is List
      ? [
          for (final row in value.whereType<Map>())
            Map<String, dynamic>.from(row),
        ]
      : null;

  static void resetForTest() => _memory.clear();
}
