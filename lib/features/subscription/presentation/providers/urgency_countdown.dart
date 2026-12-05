import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Per-plan urgency countdown of the plans page (admin value:
/// GET /api/v1/controls → urgency_countdown).
///
/// Owner 05-12:
/// - leaving the page (or the app going to the background) keeps the value;
///   coming back continues from where it stopped (time away is NOT counted);
/// - at zero it shows 00:00 for about a second, then starts again from the
///   admin value and keeps looping;
/// - a countdown that was left at zero starts fresh;
/// - when the admin changes the value it starts from the new value.
class UrgencyCountdowns {
  UrgencyCountdowns();

  static const prefsKey = 'urgency_countdown_v1';

  final Map<String, _Entry> _entries = {};

  /// The time to show for [plan], or null when there is no countdown
  /// (admin value 0 or less). Starts / resets the plan's countdown when it is
  /// new or the admin value ([adminSeconds]) changed.
  Duration? display(String plan, int adminSeconds) {
    if (adminSeconds <= 0) return null;
    final e = _entries[plan];
    if (e == null || e.sig != adminSeconds) {
      _entries[plan] = _Entry(remaining: adminSeconds, sig: adminSeconds);
      return Duration(seconds: adminSeconds);
    }
    return Duration(seconds: e.remaining);
  }

  /// One second passed while the page is visible.
  void tick() {
    for (final e in _entries.values) {
      if (e.remaining > 0) {
        e.remaining -= 1; // reaching 0 shows 00:00 for this second
      } else {
        e.remaining = e.sig; // then it loops from the admin value
      }
    }
  }

  Future<void> restore([SharedPreferences? prefs]) async {
    try {
      final sp = prefs ?? await SharedPreferences.getInstance();
      final raw = sp.getString(prefsKey);
      if (raw == null) return;
      final map = jsonDecode(raw);
      if (map is! Map) return;
      for (final entry in map.entries) {
        final v = entry.value;
        if (v is! Map) continue;
        final sig = (v['sig'] as num?)?.toInt() ?? 0;
        var remaining = (v['remaining_seconds'] as num?)?.toInt() ?? 0;
        if (sig <= 0) continue;
        if (remaining <= 0 || remaining > sig) remaining = sig; // finished → fresh
        _entries['${entry.key}'] = _Entry(remaining: remaining, sig: sig);
      }
    } catch (_) {}
  }

  Future<void> persist([SharedPreferences? prefs]) async {
    try {
      final sp = prefs ?? await SharedPreferences.getInstance();
      final now = DateTime.now().toUtc().toIso8601String();
      await sp.setString(prefsKey, jsonEncode({
        for (final e in _entries.entries)
          e.key: {
            'remaining_seconds': e.value.remaining,
            'paused_at': now,
            'sig': e.value.sig,
          },
      }));
    } catch (_) {}
  }
}

class _Entry {
  _Entry({required this.remaining, required this.sig});
  int remaining;
  final int sig;
}
