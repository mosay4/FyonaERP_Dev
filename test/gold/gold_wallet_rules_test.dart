// Gold Wallet money rules (owner, 05-12 e): karat math, average cost,
// never selling more than held, making charge kept apart from value and
// profit, offline storage in an encrypted file that survives a restart.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/gold/data/gold_store.dart';
import 'package:fyona_flutter/features/gold/domain/gold_models.dart';

class _Keys implements GoldKeyStore {
  final m = <String, String>{};
  @override
  Future<String?> read(String id) async => m[id];
  @override
  Future<void> write(String id, String key) async => m[id] = key;
}

GoldEntry _e(String id, GoldEntryKind kind, double grams, double price,
        {GoldKarat karat = GoldKarat.k21, double making = 0, int day = 1, String cur = 'SAR', double rate = 3.75}) =>
    GoldEntry(
      id: id,
      kind: kind,
      karat: karat,
      grams: grams,
      pricePerGram: price,
      makingPerGram: making,
      currency: cur,
      usdRate: rate,
      at: DateTime.utc(2026, 1, day),
    );

void main() {
  test('karat gram prices from the ounce', () {
    const spot = 3110.34768; // 100 USD per gram of pure gold
    expect(GoldKarat.k24.gramPrice(spot), closeTo(99.9, 1e-9));
    expect(GoldKarat.k21.gramPrice(spot), closeTo(87.5, 1e-9));
    expect(GoldKarat.k18.gramPrice(spot), closeTo(75.0, 1e-9));
    expect(GoldKarat.values.map((k) => k.value), [24, 22, 21, 18, 14, 12, 10, 9]);
  });

  test('average cost, partial sale, realized gain on the gold only', () {
    final p = GoldPortfolio.from([
      _e('b1', GoldEntryKind.buy, 10, 375, making: 37.5, day: 1), // 100 USD/g + 10 making
      _e('b2', GoldEntryKind.buy, 10, 450, day: 2), // 120 USD/g
      _e('s1', GoldEntryKind.sell, 5, 487.5, day: 3), // 130 USD/g
    ]);
    expect(p.held(GoldKarat.k21), 15);
    // Average gold cost 110/g; 5 g sold at 130 → +100 USD realized.
    expect(p.realizedUsd, closeTo(100, 1e-6));
    expect(p.goldCostUsd, closeTo(1650, 1e-6));
    // Making 100 USD on b1, a quarter of the held grams sold → 75 remain.
    expect(p.makingCostUsd, closeTo(75, 1e-6));
  });

  test('a sale never exceeds what is held in that karat', () {
    final p = GoldPortfolio.from([_e('b1', GoldEntryKind.buy, 10, 375)]);
    expect(() => p.adding(_e('s1', GoldEntryKind.sell, 10.5, 400, day: 2)),
        throwsA(isA<GoldRuleError>().having((e) => e.code, 'code', 'sell_exceeds_holding')));
    // Other karats are separate.
    expect(() => p.adding(_e('s2', GoldEntryKind.sell, 1, 400, karat: GoldKarat.k18, day: 2)),
        throwsA(isA<GoldRuleError>()));
    // A sale dated before the purchase it needs is refused too.
    expect(() => GoldPortfolio.from([
          _e('b1', GoldEntryKind.buy, 10, 375, day: 5),
          _e('s1', GoldEntryKind.sell, 1, 400, day: 2),
        ]), throwsA(isA<GoldRuleError>()));
    expect(p.adding(_e('s3', GoldEntryKind.sell, 10, 400, day: 2)).totalGrams, 0);
  });

  test('value: raw gold, resale and making charge stay separate', () {
    final p = GoldPortfolio.from([_e('b1', GoldEntryKind.buy, 10, 375, making: 75)]); // 100 USD/g + 20 USD/g making
    final quote = GoldQuote(
      spotUsdPerOunce: 105 / 0.875 * gramsPerTroyOunce, // 21K = 105 USD/g
      currency: 'SAR', fx: 3.75, updatedAt: _t, status: 'live');
    final v = p.value(quote, buybackDiscount: 0.02);
    final rawPerGram = GoldKarat.k21.gramPrice(quote.spotUsdPerOunce);
    expect(rawPerGram, closeTo(105, 1e-9));
    expect(v.rawGoldUsd, closeTo(10 * rawPerGram, 1e-6));
    expect(v.unrealizedUsd, closeTo(10 * rawPerGram - 1000, 1e-6));
    expect(v.makingCostUsd, closeTo(200, 1e-6));
    // Selling today: the making charge is not recovered.
    expect(v.netIfSoldUsd, closeTo(v.resaleUsd - 1000 - 200, 1e-6));
    expect(v.inCurrency(v.rawGoldUsd), closeTo(v.rawGoldUsd * 3.75, 1e-6));
  });

  test('bad numbers are refused', () {
    expect(() => GoldPortfolio.from([_e('b', GoldEntryKind.buy, 0, 1)]), throwsA(isA<GoldRuleError>()));
    expect(() => GoldPortfolio.from([_e('b', GoldEntryKind.buy, 1, -1)]), throwsA(isA<GoldRuleError>()));
  });

  test('a saved quote is never shown as live', () {
    final q = GoldQuote.fromJson({
      'spot_usd_oz': 3800, 'currency': 'SAR', 'fx_rate': 3.75,
      'updated_at': '2026-12-05T10:00:00Z', 'status': 'live',
    })!;
    expect(q.isLive, isTrue);
    expect(q.asSaved().status, 'saved');
    expect(q.asSaved().isLive, isFalse);
    expect(GoldQuote.fromJson({'spot_usd_oz': 0, 'updated_at': 'x'}), isNull);
  });

  group('encrypted store', () {
    late Directory root;
    late _Keys keys;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('fyona-gold-');
      keys = _Keys();
    });
    tearDown(() => root.delete(recursive: true));

    test('entries survive closing and reopening; invalid sale not stored', () async {
      var s = await GoldStore.open(root: root, owner: 'user-1', keys: keys);
      await s.add(_e('b1', GoldEntryKind.buy, 10, 375));
      await expectLater(s.add(_e('s1', GoldEntryKind.sell, 11, 400, day: 2)), throwsA(isA<GoldRuleError>()));
      await s.setJson('last_quote', {'spot_usd_oz': 3800});
      await s.close();
      s = await GoldStore.open(root: root, owner: 'user-1', keys: keys);
      expect((await s.entries()).map((e) => e.id), ['b1']);
      expect((await s.getJson('last_quote'))?['spot_usd_oz'], 3800);
      // A purchase a later sale needs cannot be deleted.
      await s.add(_e('s2', GoldEntryKind.sell, 4, 400, day: 3));
      await expectLater(s.remove('b1'), throwsA(isA<GoldRuleError>()));
      await s.close();
      // The file is not readable without its key.
      final file = root.listSync().whereType<File>().first;
      expect(String.fromCharCodes(file.readAsBytesSync().take(15)), isNot('SQLite format 3'));
      await expectLater(GoldStore.open(root: root, owner: 'user-1', keys: _Keys()),
          throwsA(isA<GoldStoreUnavailable>()));
    });
  });
}

final _t = DateTime.utc(2026, 12, 5);
