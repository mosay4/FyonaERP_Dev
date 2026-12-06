// Gold Wallet with no internet (owner, 06-12): the phone studies the last
// saved data itself, never invents a direction, and alerts from the market
// pulse are decided on the device (one shared state, no double alerts).
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/gold/data/gold_background.dart';
import 'package:fyona_flutter/features/gold/domain/gold_local_engine.dart';
import 'package:fyona_flutter/features/gold/domain/gold_models.dart';
import 'package:fyona_flutter/features/gold/presentation/gold_alerts.dart';
import 'package:fyona_flutter/features/gold/presentation/gold_sara.dart';
import 'package:shared_preferences/shared_preferences.dart';

List<(DateTime, double)> _series(double Function(int i) f, [int n = 300]) =>
    [for (var i = 0; i < n; i++) (DateTime.utc(2025, 1, 1).add(Duration(days: i)), f(i))];

Map<String, Object?> _server({required bool significant, String dir = 'up'}) => {
      'horizons': {
        for (final h in ['1d', '1w', '1m'])
          h: {
            'direction': significant ? dir : 'none',
            'confidence': significant ? .61 : null,
            'model': {'significant': significant, 'oos': {'accuracy': .58, 'baseline_accuracy': .52}},
          },
      },
    };

void main() {
  group('on-device study', () {
    test('indicators are right on known series', () {
      final flat = [for (var i = 0; i < 30; i++) 100.0];
      expect(GoldLocalEngine.sma(flat, 20), 100);
      final up = [for (var i = 0; i < 30; i++) 100.0 + i];
      expect(GoldLocalEngine.rsi(up), 100, reason: 'only gains');
      expect(GoldLocalEngine.momentum(up, 10), closeTo(129 / 119 - 1, 1e-12));
      expect(GoldLocalEngine.volatility(flat), 0);
    });

    test('too little saved data → no study (no made-up answer)', () {
      expect(GoldLocalEngine.analyse(_series((i) => 100, 20)), isNull);
    });

    test('clear uptrend but the measured model is not significant → abstains', () {
      final d = GoldLocalEngine.analyse(_series((i) => 3000 + i * 3.0), server: _server(significant: false))!;
      expect(d['_local'], isTrue);
      expect(d['trend_score'], greaterThan(.5));
      final h = (d['horizons'] as Map)['1w'] as Map;
      expect(h['direction'], 'none');
      expect(h['abstain'], isTrue);
      expect(h['confidence'], isNull);
      expect(h['abstain_reasons'], contains('MODEL_NOT_SIGNIFICANT'));
    });

    test('significant model that agrees with the local trend → called, with the server\'s measured confidence', () {
      final d = GoldLocalEngine.analyse(_series((i) => 3000 + i * 3.0), server: _server(significant: true))!;
      final h = (d['horizons'] as Map)['1w'] as Map;
      expect(h['direction'], 'up');
      expect(h['confidence'], .61);
    });

    test('significant model that disagrees → abstains (weak signal)', () {
      final d = GoldLocalEngine.analyse(_series((i) => 3000 - i * 3.0), server: _server(significant: true))!;
      final h = (d['horizons'] as Map)['1w'] as Map;
      expect(h['abstain'], isTrue);
      expect(h['abstain_reasons'], contains('WEAK_SIGNAL'));
    });

    test('the last quote extends the saved series and sets the data date', () {
      final s = _series((i) => 3000 + 50 * math.sin(i / 9));
      final last = (s.last.$1.add(const Duration(days: 2)), 3333.0);
      final d = GoldLocalEngine.analyse(s, last: last)!;
      expect(d['price'], 3333.0);
      expect(d['data_until'], last.$1.toIso8601String());
      final lv = d['levels'] as Map;
      for (final x in lv['support'] as List) {
        expect((x as Map)['level'] as double, lessThan(3333));
      }
    });

    test('Sara offline answer: says it is on-device, at most 3 lines, no invented confidence', () {
      final d = GoldLocalEngine.analyse(_series((i) => 3000 + i * 3.0), server: _server(significant: false))!;
      final a = goldDeviceAdvice(d, 'buy');
      expect(a['action'], 'no_recommendation');
      expect(a['confidence'], isNull);
      final ar = (a['reason'] as Map)['ar'] as String;
      expect(ar.split('\n').length, lessThanOrEqualTo(3));
      expect(ar, contains('بدون إنترنت'));
    });
  });

  group('market pulse in the background', () {
    final pulse = {
      'type': 'gold_tick',
      'spot_usd_oz': '3200.000',
      'status': 'live',
      'market': 'open',
      'ts': '1796500000',
      'fx': jsonEncode({'SAR': 3.75}),
      'events': jsonEncode([
        {'id': 'ev1', 'kind': 'opportunity', 'title': {'ar': 'فرصة شراء محتملة', 'en': 'Possible buy'}},
      ]),
    };

    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('wallet off or no alert on → nothing', () async {
      expect(await GoldBackground.handlePulse(pulse, show: (_, _, _, _) async => fail('shown')), 0);
      await GoldBackground.mirror(enabled: true, currency: 'SAR', settings: const GoldAlertSettings(), lang: 'ar');
      expect(await GoldBackground.handlePulse(pulse, show: (_, _, _, _) async => fail('shown')), 0);
    });

    test('target in the user\'s currency + opted-in event fire once each', () async {
      await GoldBackground.mirror(
        enabled: true,
        currency: 'SAR',
        lang: 'ar',
        settings: const GoldAlertSettings(
          opportunity: true,
          // 21K at 3200 USD/oz = 3200/31.1035*.875*3.75 ≈ 337.6 SAR
          targets: [GoldTarget(karat: GoldKarat.k21, price: 330, currency: 'SAR', above: true)],
        ),
      );
      final shown = <(String, String)>[];
      Future<void> show(String kind, String key, String title, String body) async => shown.add((kind, body));
      expect(await GoldBackground.handlePulse(pulse, show: show), 2);
      expect(shown.map((s) => s.$1), containsAll(['up', 'opportunity']));
      expect(shown.any((s) => s.$2.contains('فرصة شراء محتملة')), isTrue);
      // The same pulse again (or the open app seeing the same price): silent.
      expect(await GoldBackground.handlePulse(pulse, show: show), 0);
    });

    test('a currency missing from the pulse is never guessed', () {
      expect(GoldBackground.quoteOf(pulse, 'KWD'), isNull);
      expect(GoldBackground.quoteOf(pulse, 'SAR')!.gramPrice(GoldKarat.k24), closeTo(3200 / 31.1034768 * .999 * 3.75, 1e-6));
      expect(GoldBackground.quoteOf(pulse, 'USD')!.fx, 1);
    });

    test('other pushes are ignored', () async {
      expect(await GoldBackground.handlePulse({'type': 'avatar_updated'}), 0);
    });
  });
}
