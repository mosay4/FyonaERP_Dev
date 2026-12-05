import 'dart:math';

import '../domain/gold_models.dart';
import 'gold_store.dart';

/// What Personal Sara can do in the Gold Wallet: the same rules as the
/// buttons (a sale never above the grams held), on the same device file,
/// then a re-read of what was written. Buying and selling go through the
/// chat's confirmation card (the tools are marked requiresConfirmation).
class GoldSaraTools {
  GoldSaraTools({
    required this.enabled,
    required this.store,
    required this.quote,
    required this.currency,
    this.onChanged,
  });

  final bool Function() enabled;
  final Future<GoldStore> Function() store;

  /// The price on screen (live or the last saved one, with its status).
  final Future<GoldQuote?> Function() quote;
  final String Function() currency;
  final void Function()? onChanged;

  static const route = '/personal/gold';
  static const readTools = {'get_gold_wallet'};
  static const writeTools = {'add_gold', 'sell_gold'};
  static final all = {...readTools, ...writeTools};

  Future<GoldToolOutcome> run(String tool, Map<String, dynamic> p) async {
    if (!enabled()) {
      return const GoldToolOutcome(false,
          'محفظة الذهب مطفأة. افتحها من القائمة الجانبية في القسم الشخصي وفعّلها أولاً.',
          'The Gold Wallet is off. Open it from the Personal side menu and turn it on first.',
          code: 'GOLD_OFF');
    }
    switch (tool) {
      case 'get_gold_wallet':
        return _wallet();
      case 'add_gold':
      case 'sell_gold':
        return _write(tool == 'add_gold' ? GoldEntryKind.buy : GoldEntryKind.sell, p);
    }
    return const GoldToolOutcome(false, 'أداة غير معروفة', 'Unknown tool', code: 'UNKNOWN');
  }

  static double? _num(Object? v) => v is num ? v.toDouble() : double.tryParse('${v ?? ''}'.replaceAll(',', ''));

  Future<GoldToolOutcome> _wallet() async {
    final s = await store();
    final p = await s.portfolio();
    final q = await quote();
    final cur = currency();
    final v = q == null ? null : p.value(q, buybackDiscount: 0.02);
    final data = <String, dynamic>{
      'currency': cur,
      'total_grams': double.parse(p.totalGrams.toStringAsFixed(3)),
      'holdings': [
        for (final h in p.holdings.values)
          {'karat': h.karat.value, 'grams': double.parse(h.grams.toStringAsFixed(3))},
      ],
      if (q != null) ...{
        'price_status': q.status,
        'price_time_utc': q.updatedAt.toUtc().toIso8601String(),
        'gram_24k': double.parse(q.gramPrice(GoldKarat.k24).toStringAsFixed(2)),
        'gram_21k': double.parse(q.gramPrice(GoldKarat.k21).toStringAsFixed(2)),
        'gram_18k': double.parse(q.gramPrice(GoldKarat.k18).toStringAsFixed(2)),
        'price_currency': q.currency,
      },
      if (v != null) ...{
        'value_now': double.parse(v.inCurrency(v.rawGoldUsd).toStringAsFixed(2)),
        'gold_cost': double.parse(v.inCurrency(v.goldCostUsd).toStringAsFixed(2)),
        'making_paid_not_recoverable': double.parse(v.inCurrency(v.makingCostUsd).toStringAsFixed(2)),
        'unrealized_gain': double.parse(v.inCurrency(v.unrealizedUsd).toStringAsFixed(2)),
      },
    };
    final live = q?.isLive == true;
    return GoldToolOutcome(true,
        live ? 'هذه محفظة الذهب بسعر مباشر.' : 'هذه محفظة الذهب بآخر سعر محفوظ (ليس مباشراً).',
        live ? 'Here is the Gold Wallet at a live price.' : 'Here is the Gold Wallet at the last saved price (not live).',
        data: data);
  }

  Future<GoldToolOutcome> _write(GoldEntryKind kind, Map<String, dynamic> p) async {
    final karatValue = _num(p['karat'])?.round();
    final grams = _num(p['grams']);
    final known = GoldKarat.values.where((k) => k.value == karatValue);
    if (known.isEmpty) {
      return const GoldToolOutcome(false, 'حدد العيار: 24 أو 22 أو 21 أو 18 أو 14...', 'Say the karat: 24, 22, 21, 18, 14…',
          code: 'KARAT');
    }
    if (grams == null || grams <= 0) {
      return const GoldToolOutcome(false, 'حدد الوزن بالجرام.', 'Say the weight in grams.', code: 'GRAMS');
    }
    final karat = known.first;
    final cur = '${p['currency'] ?? ''}'.trim().toUpperCase().isEmpty ? currency() : '${p['currency']}'.trim().toUpperCase();
    final q = await quote();
    var price = _num(p['price_per_gram']);
    // No price given: the shown price, only when it is in that currency.
    if ((price == null || price <= 0) && q != null && q.currency == cur) price = q.gramPrice(karat);
    if (price == null || price <= 0) {
      return const GoldToolOutcome(false, 'كم سعر الجرام؟', 'What was the price per gram?', code: 'PRICE');
    }
    final rate = q != null && q.currency == cur ? q.fx : (cur == 'USD' ? 1.0 : null);
    if (rate == null) {
      return const GoldToolOutcome(false, 'ما عندي سعر صرف محفوظ لهذه العملة. افتح محفظة الذهب مرة والإنترنت شغّال.',
          'No saved exchange rate for this currency. Open the Gold Wallet once while online.',
          code: 'FX');
    }
    final making = kind == GoldEntryKind.buy ? max(0.0, _num(p['making_per_gram']) ?? 0) : 0.0;
    final type = GoldItemType.of('${p['item_type'] ?? ''}');
    final s = await store();
    final id = List.generate(16, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    try {
      await s.add(GoldEntry(
        id: id,
        kind: kind,
        karat: karat,
        grams: grams,
        pricePerGram: price,
        makingPerGram: making,
        currency: cur,
        usdRate: rate,
        at: DateTime.now().toUtc(),
        type: type,
      ));
    } on GoldRuleError catch (e) {
      if (e.code == 'sell_exceeds_holding') {
        final held = (await s.portfolio()).held(karat);
        return GoldToolOutcome(false,
            'ما ينفع: عندك ${held.toStringAsFixed(2)} جرام فقط من عيار ${karat.value}.',
            'Not possible: you hold only ${held.toStringAsFixed(2)} g of ${karat.value}K.',
            code: 'SELL_EXCEEDS');
      }
      return const GoldToolOutcome(false, 'تحقق من الأرقام.', 'Check the numbers.', code: 'INVALID');
    }
    // Re-read: success only when the entry is really on the device.
    final saved = (await s.entries()).any((e) => e.id == id);
    if (!saved) {
      return const GoldToolOutcome(false, 'ما تأكدت من الحفظ.', 'Could not confirm the save.', code: 'NOT_VERIFIED');
    }
    onChanged?.call();
    final held = (await s.portfolio()).held(karat);
    final verb = kind == GoldEntryKind.buy ? ('أضفت', 'Added') : ('سجّلت بيع', 'Recorded selling');
    return GoldToolOutcome(true,
        '${verb.$1} ${grams.toStringAsFixed(2)} جرام عيار ${karat.value}. عندك الآن ${held.toStringAsFixed(2)} جرام من هذا العيار.',
        '${verb.$2} ${grams.toStringAsFixed(2)} g of ${karat.value}K. You now hold ${held.toStringAsFixed(2)} g of it.',
        entityId: id,
        data: {'karat': karat.value, 'grams': grams, 'price_per_gram': price, 'currency': cur, 'held_after': held});
  }
}

class GoldToolOutcome {
  const GoldToolOutcome(this.success, this.ar, this.en, {this.code, this.data, this.entityId});
  final bool success;
  final String ar;
  final String en;
  final String? code;
  final Map<String, dynamic>? data;
  final String? entityId;
}
