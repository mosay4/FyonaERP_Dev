// Personal Sara in the Gold Wallet (owner, 05-12 e): the same device file
// and the same rules as the buttons; a sale above the grams held is refused;
// a saved price is reported as saved, never as live; nothing while it is off.
import 'package:fyona_flutter/features/gold/gold_feature.dart';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/ai/domain/agent/tool_registry.dart';
import 'package:fyona_flutter/features/gold/data/gold_sara_tools.dart';
import 'package:fyona_flutter/features/gold/data/gold_store.dart';
import 'package:fyona_flutter/features/gold/domain/gold_models.dart';

class _Keys implements GoldKeyStore {
  final m = <String, String>{};
  @override
  Future<String?> read(String id) async => m[id];
  @override
  Future<void> write(String id, String key) async => m[id] = key;
}

void main() {
  late Directory root;
  late GoldStore store;
  var on = true;
  var changed = 0;
  GoldQuote? quote;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('fyona-gold-sara-');
    store = await GoldStore.open(root: root, owner: 'u', keys: _Keys());
    on = true;
    changed = 0;
    quote = GoldQuote(
      spotUsdPerOunce: 3110.3477, // 24K = 100 USD/g → 375 SAR/g
      currency: 'SAR',
      fx: 3.75,
      updatedAt: DateTime.now().toUtc(),
      status: 'live',
      sources: const ['t'],
    );
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });

  GoldSaraTools tools() => GoldSaraTools(
        enabled: () => on,
        store: () async => store,
        quote: () async => quote,
        currency: () => 'SAR',
        onChanged: () => changed++,
      );

  test('buy with the current price, then an oversized sale is refused', () async {
    final t = tools();
    final buy = await t.run('add_gold', {'karat': 21, 'grams': 10});
    expect(buy.success, isTrue, reason: buy.en);
    expect(changed, 1);
    final e = (await store.entries()).single;
    expect(e.pricePerGram, closeTo(375 * .875, 1e-3), reason: 'the shown 21K price');
    expect(e.makingPerGram, 0);

    final sell = await t.run('sell_gold', {'karat': 21, 'grams': 12});
    expect(sell.success, isFalse);
    expect(sell.code, 'SELL_EXCEEDS');
    expect(await store.entries(), hasLength(1), reason: 'nothing written');

    final ok = await t.run('sell_gold', {'karat': '21', 'grams': '4', 'price_per_gram': 340});
    expect(ok.success, isTrue);
    expect((await store.portfolio()).held(GoldKarat.k21), closeTo(6, 1e-9));
  });

  test('a saved price is reported as not live, with its time', () async {
    quote = quote!.asSaved();
    await tools().run('add_gold', {'karat': 24, 'grams': 2, 'price_per_gram': 360});
    final r = await tools().run('get_gold_wallet', {});
    expect(r.success, isTrue);
    expect(r.data!['price_status'], 'saved');
    expect(r.data!['price_time_utc'], isNotNull);
    expect(r.en, contains('not live'));
    expect(r.data!['total_grams'], 2);
  });

  test('turned off: Sara does nothing and says how to turn it on', () async {
    on = false;
    final r = await tools().run('add_gold', {'karat': 21, 'grams': 1});
    expect(r.success, isFalse);
    expect(r.code, 'GOLD_OFF');
    expect(await store.entries(), isEmpty);
  });

  test('buy and sell need the confirmation card; the wallet read does not', () {
    ToolDefinition def(String n) => AgentToolRegistry.tools.firstWhere((t) => t.name == n);
    expect(def('add_gold').requiresConfirmation, isTrue);
    expect(def('sell_gold').requiresConfirmation, isTrue);
    expect(def('get_gold_wallet').requiresConfirmation, isFalse);
  }, skip: kGoldFeatureEnabled ? false : 'Gold Wallet parked (run with --dart-define=FYONA_GOLD=true)');

  test('parked: Sara is not offered any gold tool', () {
    final names = AgentToolRegistry.tools.map((t) => t.name).toSet();
    expect(names.intersection(GoldSaraTools.all.toSet()), isEmpty);
  }, skip: kGoldFeatureEnabled ? 'Gold Wallet enabled in this build' : false);
}
