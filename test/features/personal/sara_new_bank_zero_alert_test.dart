// Owner 11-12: a bank created at zero must not get «رصيد وصل للصفر».
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/personal/services/smart_insights/sara_insight_engine.dart';

SaraInsightInput _at(Map<String, double> balances) => SaraInsightInput(
      now: DateTime(2026, 12, 11, 10),
      baseCurrency: 'SAR',
      accounts: [
        for (final e in balances.entries)
          InsightAccount(id: e.key, name: e.key, currency: 'SAR', balance: e.value),
      ],
    );

void main() {
  test('a new bank at zero is not «reached zero»', () {
    var had = SaraInsightEngine.withMoney(_at({'old': 500}));
    final withNew = _at({'old': 500, 'new': 0});
    expect(SaraInsightEngine.newlyEmptied(withNew, had), isEmpty);
    had = SaraInsightEngine.withMoney(withNew);
    // still zero, no operation yet: still nothing
    expect(SaraInsightEngine.newlyEmptied(_at({'old': 500, 'new': 0}), had), isEmpty);
  });

  test('after its first operation, falling back to zero alerts once', () {
    var had = SaraInsightEngine.withMoney(_at({'new': 0}));
    final funded = _at({'new': 200});
    expect(SaraInsightEngine.newlyEmptied(funded, had), isEmpty);
    had = SaraInsightEngine.withMoney(funded);
    final empty = _at({'new': 0});
    expect(SaraInsightEngine.newlyEmptied(empty, had).map((a) => a.id), ['new']);
    had = SaraInsightEngine.withMoney(empty);
    // staying at zero does not repeat
    expect(SaraInsightEngine.newlyEmptied(_at({'new': 0}), had), isEmpty);
  });

  test('overdrawn below zero counts too; the first look never alerts', () {
    expect(SaraInsightEngine.newlyEmptied(_at({'a': -5}), null), isEmpty);
    final had = SaraInsightEngine.withMoney(_at({'a': 10}));
    expect(SaraInsightEngine.newlyEmptied(_at({'a': -5}), had).length, 1);
  });
}
