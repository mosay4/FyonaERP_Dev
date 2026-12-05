// Gold alerts (owner, 05-12 e): all off by default; each fires once (no
// repeats), at most six a day; a target fires when reached.
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/gold/domain/gold_models.dart';
import 'package:fyona_flutter/features/gold/presentation/gold_alerts.dart';

GoldQuote _q(double spot) => GoldQuote(
      spotUsdPerOunce: spot,
      currency: 'USD',
      fx: 1,
      updatedAt: DateTime.utc(2026, 12, 5),
      status: 'live',
      sources: const ['t'],
    );

void main() {
  final t0 = DateTime.utc(2026, 12, 5, 10);

  test('defaults: nothing on, nothing fires', () {
    const s = GoldAlertSettings();
    expect(s.any, isFalse);
    var r = goldAlertDecide(s, _q(3000), {}, now: t0);
    r = goldAlertDecide(s, _q(3300), r.state, now: t0.add(const Duration(minutes: 5)));
    expect(r.fire, isEmpty);
    expect(GoldAlertSettings.fromJson(null).any, isFalse);
  });

  test('a rise fires once; the same rise does not repeat', () {
    const s = GoldAlertSettings(up: true, movePct: 1);
    var r = goldAlertDecide(s, _q(3000), {}, now: t0);
    expect(r.fire, isEmpty, reason: 'first price is only the reference');
    r = goldAlertDecide(s, _q(3040), r.state, now: t0.add(const Duration(minutes: 1)));
    expect(r.fire.map((f) => f.$1), ['up']);
    r = goldAlertDecide(s, _q(3041), r.state, now: t0.add(const Duration(minutes: 2)));
    expect(r.fire, isEmpty);
  });

  test('a fall is silent when only rises are on', () {
    const s = GoldAlertSettings(up: true);
    var r = goldAlertDecide(s, _q(3000), {}, now: t0);
    r = goldAlertDecide(s, _q(2900), r.state, now: t0.add(const Duration(minutes: 1)));
    expect(r.fire, isEmpty);
  });

  test('target price fires when reached and not again for 12 h', () {
    const s = GoldAlertSettings(
        targets: [GoldTarget(karat: GoldKarat.k24, price: 100, currency: 'USD', above: true)]);
    var r = goldAlertDecide(s, _q(3000), {}, now: t0); // 24K ≈ 96.45
    expect(r.fire, isEmpty);
    r = goldAlertDecide(s, _q(3120), r.state, now: t0.add(const Duration(minutes: 1))); // ≈ 100.3
    expect(r.fire, hasLength(1));
    r = goldAlertDecide(s, _q(3130), r.state, now: t0.add(const Duration(hours: 2)));
    expect(r.fire, isEmpty);
  });

  test('server events: only the kinds turned on, each id once, six a day at most', () {
    const s = GoldAlertSettings(opportunity: true);
    final events = [
      for (var i = 0; i < 10; i++) {'id': 'e$i', 'kind': 'opportunity_buy', 'ar': 'فرصة', 'en': 'Opportunity'},
      {'id': 'r1', 'kind': 'risk_up', 'en': 'Risk'},
    ];
    var r = goldAlertDecide(s, _q(3000), {}, events: events, now: t0);
    expect(r.fire, hasLength(6));
    expect(r.fire.every((f) => f.$1 == 'opportunity'), isTrue);
    r = goldAlertDecide(s, _q(3000), r.state, events: events.take(3).toList(), now: t0.add(const Duration(hours: 1)));
    expect(r.fire, isEmpty);
  });
}
