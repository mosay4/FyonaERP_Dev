import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fyona_flutter/features/subscription/presentation/providers/urgency_countdown.dart';

/// Owner 05-12 (prompt 1/4): the plans-page countdown resumes where it
/// stopped, loops at zero and follows admin changes.
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('leave and return keeps the value (time away is not counted)', () async {
    final a = UrgencyCountdowns();
    expect(a.display('personal', 300), const Duration(seconds: 300));
    for (var i = 0; i < 25; i++) {
      a.tick();
    }
    await a.persist();
    final b = UrgencyCountdowns();
    await b.restore();
    expect(b.display('personal', 300), const Duration(seconds: 275));
  });

  test('zero shows 00:00 for a second then restarts from the admin value', () {
    final c = UrgencyCountdowns();
    c.display('business', 60);
    for (var i = 0; i < 60; i++) {
      c.tick();
    }
    expect(c.display('business', 60), Duration.zero);
    c.tick();
    expect(c.display('business', 60), const Duration(seconds: 60));
    c.tick();
    expect(c.display('business', 60), const Duration(seconds: 59));
  });

  test('a countdown left at zero starts fresh on re-entry', () async {
    final c = UrgencyCountdowns();
    c.display('premium', 60);
    for (var i = 0; i < 60; i++) {
      c.tick();
    }
    await c.persist();
    final d = UrgencyCountdowns();
    await d.restore();
    expect(d.display('premium', 60), const Duration(seconds: 60));
  });

  test('admin value change resets to the new value', () async {
    final c = UrgencyCountdowns();
    c.display('personal', 300);
    c.tick();
    await c.persist();
    final d = UrgencyCountdowns();
    await d.restore();
    expect(d.display('personal', 600), const Duration(seconds: 600));
    expect(d.display('personal', 0), isNull);
  });
}
