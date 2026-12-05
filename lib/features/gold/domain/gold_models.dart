// FYONA Gold Wallet (owner, 05-12 e) — the user's gold, kept on the device.
//
// Money rules:
// * Raw gold value, making charge (المصنعية) and resale value are separate.
//   The making charge is part of what the user paid, never value they get
//   back: it is not counted as profit nor as recoverable value.
// * A sale can never exceed the grams held in that karat.
// * Cost uses the average-cost method per karat; a sale realizes
//   (sale price − average gold cost) × grams.
// * Amounts keep the currency they were entered in, plus the USD rate of
//   that moment, so a later change of display currency never rewrites the
//   past.

const double gramsPerTroyOunce = 31.1034768;

enum GoldKarat {
  k24(24, 0.999),
  k22(22, 0.916),
  k21(21, 0.875),
  k18(18, 0.750),
  k14(14, 0.585),
  k12(12, 0.500),
  k10(10, 0.417),
  k9(9, 0.375);

  const GoldKarat(this.value, this.purity);
  final int value;
  final double purity;

  static GoldKarat of(int value) =>
      GoldKarat.values.firstWhere((k) => k.value == value, orElse: () => GoldKarat.k24);

  /// Price of one gram of this karat from the spot price of a troy ounce.
  double gramPrice(double spotPerOunce) => spotPerOunce / gramsPerTroyOunce * purity;
}

enum GoldItemType {
  jewelry,
  coin,
  bar;

  static GoldItemType of(String? name) =>
      GoldItemType.values.firstWhere((t) => t.name == name, orElse: () => GoldItemType.jewelry);
}

enum GoldEntryKind { buy, sell }

/// One purchase or sale, as the user entered it.
class GoldEntry {
  const GoldEntry({
    required this.id,
    required this.kind,
    required this.karat,
    required this.grams,
    required this.pricePerGram,
    required this.currency,
    required this.usdRate,
    required this.at,
    this.type = GoldItemType.jewelry,
    this.makingPerGram = 0,
    this.note = '',
  });

  final String id;
  final GoldEntryKind kind;
  final GoldKarat karat;
  final double grams;

  /// Gold price per gram paid / received, WITHOUT the making charge.
  final double pricePerGram;

  /// Making charge per gram paid on a purchase (0: none).
  final double makingPerGram;
  final String currency;

  /// Units of [currency] per 1 USD when the entry was made.
  final double usdRate;
  final DateTime at;
  final GoldItemType type;
  final String note;

  double get goldAmount => grams * pricePerGram;
  double get makingAmount => grams * makingPerGram;

  Map<String, Object?> toJson() => {
        'id': id,
        'kind': kind.name,
        'karat': karat.value,
        'grams': grams,
        'price_per_gram': pricePerGram,
        'making_per_gram': makingPerGram,
        'currency': currency,
        'usd_rate': usdRate,
        'at': at.toUtc().toIso8601String(),
        'type': type.name,
        'note': note,
      };

  static GoldEntry fromJson(Map<String, Object?> j) => GoldEntry(
        id: '${j['id']}',
        kind: j['kind'] == 'sell' ? GoldEntryKind.sell : GoldEntryKind.buy,
        karat: GoldKarat.of((j['karat'] as num?)?.toInt() ?? 24),
        grams: (j['grams'] as num?)?.toDouble() ?? 0,
        pricePerGram: (j['price_per_gram'] as num?)?.toDouble() ?? 0,
        makingPerGram: (j['making_per_gram'] as num?)?.toDouble() ?? 0,
        currency: '${j['currency'] ?? 'USD'}',
        usdRate: (j['usd_rate'] as num?)?.toDouble() ?? 1,
        at: DateTime.tryParse('${j['at']}') ?? DateTime.fromMillisecondsSinceEpoch(0),
        type: GoldItemType.of(j['type'] as String?),
        note: '${j['note'] ?? ''}',
      );
}

class GoldRuleError implements Exception {
  const GoldRuleError(this.code);

  /// `sell_exceeds_holding`, `invalid_grams`, `invalid_price`.
  final String code;
  @override
  String toString() => 'GoldRuleError($code)';
}

/// What the user holds in one karat, in USD (the pivot currency).
class GoldHolding {
  const GoldHolding({
    required this.karat,
    required this.grams,
    required this.goldCostUsd,
    required this.makingCostUsd,
  });

  final GoldKarat karat;
  final double grams;

  /// Average gold cost of the grams still held (no making charge).
  final double goldCostUsd;

  /// Making charge paid for the grams still held (sunk, not recoverable).
  final double makingCostUsd;

  double get averageGoldCostUsdPerGram => grams <= 0 ? 0 : goldCostUsd / grams;
}

/// The whole wallet, rebuilt from the entries (oldest first).
class GoldPortfolio {
  GoldPortfolio._(this.holdings, this.realizedUsd, this.entries);

  final Map<GoldKarat, GoldHolding> holdings;

  /// Realized gain/loss of past sales on the gold itself (USD).
  final double realizedUsd;
  final List<GoldEntry> entries;

  static const _eps = 1e-9;

  double get totalGrams => holdings.values.fold(0, (a, h) => a + h.grams);

  /// Pure-gold grams (24K equivalent).
  double get fineGrams => holdings.values.fold(0, (a, h) => a + h.grams * h.karat.purity);

  double get goldCostUsd => holdings.values.fold(0, (a, h) => a + h.goldCostUsd);
  double get makingCostUsd => holdings.values.fold(0, (a, h) => a + h.makingCostUsd);

  double held(GoldKarat k) => holdings[k]?.grams ?? 0;

  /// Rebuilds the wallet; throws [GoldRuleError] when [entries] break a rule
  /// (e.g. selling more than held).
  static GoldPortfolio from(Iterable<GoldEntry> entries) {
    final sorted = entries.toList()..sort((a, b) => a.at.compareTo(b.at));
    final grams = <GoldKarat, double>{};
    final cost = <GoldKarat, double>{};
    final making = <GoldKarat, double>{};
    var realized = 0.0;
    for (final e in sorted) {
      validate(e);
      final rate = e.usdRate <= 0 ? 1.0 : e.usdRate;
      final g = grams[e.karat] ?? 0;
      if (e.kind == GoldEntryKind.buy) {
        grams[e.karat] = g + e.grams;
        cost[e.karat] = (cost[e.karat] ?? 0) + e.goldAmount / rate;
        making[e.karat] = (making[e.karat] ?? 0) + e.makingAmount / rate;
      } else {
        if (e.grams > g + _eps) throw const GoldRuleError('sell_exceeds_holding');
        final share = g <= 0 ? 0.0 : e.grams / g;
        final soldCost = (cost[e.karat] ?? 0) * share;
        final soldMaking = (making[e.karat] ?? 0) * share;
        realized += e.goldAmount / rate - soldCost;
        grams[e.karat] = (g - e.grams).abs() < _eps ? 0 : g - e.grams;
        cost[e.karat] = (cost[e.karat] ?? 0) - soldCost;
        making[e.karat] = (making[e.karat] ?? 0) - soldMaking;
      }
    }
    final holdings = <GoldKarat, GoldHolding>{
      for (final k in grams.keys)
        if ((grams[k] ?? 0) > _eps)
          k: GoldHolding(
            karat: k,
            grams: grams[k]!,
            goldCostUsd: cost[k] ?? 0,
            makingCostUsd: making[k] ?? 0,
          ),
    };
    return GoldPortfolio._(holdings, realized, List.unmodifiable(sorted));
  }

  static void validate(GoldEntry e) {
    if (!(e.grams > 0) || e.grams.isInfinite) throw const GoldRuleError('invalid_grams');
    if (e.pricePerGram < 0 || e.makingPerGram < 0 || e.pricePerGram.isNaN) {
      throw const GoldRuleError('invalid_price');
    }
  }

  /// Would adding [e] keep the wallet valid? (A sale back-dated before the
  /// purchase it needs is refused too.)
  GoldPortfolio adding(GoldEntry e) => GoldPortfolio.from([...entries, e]);

  GoldValuation value(GoldQuote quote, {double buybackDiscount = 0}) {
    var raw = 0.0;
    for (final h in holdings.values) {
      raw += h.grams * h.karat.gramPrice(quote.spotUsdPerOunce);
    }
    final rawUsd = raw;
    final resaleUsd = rawUsd * (1 - buybackDiscount.clamp(0, 0.5));
    return GoldValuation(
      rawGoldUsd: rawUsd,
      resaleUsd: resaleUsd,
      goldCostUsd: goldCostUsd,
      makingCostUsd: makingCostUsd,
      realizedUsd: realizedUsd,
      fx: quote.fx,
    );
  }
}

/// Values in USD with the display currency rate; [inCurrency] converts.
class GoldValuation {
  const GoldValuation({
    required this.rawGoldUsd,
    required this.resaleUsd,
    required this.goldCostUsd,
    required this.makingCostUsd,
    required this.realizedUsd,
    required this.fx,
  });

  final double rawGoldUsd;
  final double resaleUsd;
  final double goldCostUsd;
  final double makingCostUsd;
  final double realizedUsd;

  /// Display currency units per USD.
  final double fx;

  /// Unrealized gain on the gold itself (market value − gold cost).
  double get unrealizedUsd => rawGoldUsd - goldCostUsd;

  /// What selling today would really leave after the sunk making charge.
  double get netIfSoldUsd => resaleUsd - goldCostUsd - makingCostUsd;

  double inCurrency(double usd) => usd * fx;
}

/// A price the app may show, with its age and where it came from.
class GoldQuote {
  const GoldQuote({
    required this.spotUsdPerOunce,
    required this.currency,
    required this.fx,
    required this.updatedAt,
    required this.status,
    this.sources = const [],
    this.changePct24h,
    this.marketClosed = false,
  });

  final double spotUsdPerOunce;
  final String currency;

  /// [currency] units per USD.
  final double fx;
  final DateTime updatedAt;

  /// `live`, `delayed`, `stale` (server) or `saved` (last copy on the device,
  /// offline). Never shown as live unless the server said so just now.
  final String status;
  final List<String> sources;
  final double? changePct24h;

  bool get isLive => status == 'live';

  /// Weekend / holiday: the last price is the close, not a live quote.
  final bool marketClosed;

  double gramPrice(GoldKarat k) => k.gramPrice(spotUsdPerOunce) * fx;

  GoldQuote asSaved() => GoldQuote(
        spotUsdPerOunce: spotUsdPerOunce,
        currency: currency,
        fx: fx,
        updatedAt: updatedAt,
        status: 'saved',
        sources: sources,
        changePct24h: changePct24h,
      );

  Map<String, Object?> toJson() => {
        'spot_usd_oz': spotUsdPerOunce,
        'currency': currency,
        'fx_rate': fx,
        'updated_at': updatedAt.toUtc().toIso8601String(),
        'status': status,
        'sources': sources,
        'change_pct_24h': changePct24h,
        'market': marketClosed ? 'closed' : 'open',
      };

  static GoldQuote? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final spot = (raw['spot_usd_oz'] ?? raw['spot_usd_per_oz'] ?? raw['spot']) as num?;
    final fx = (raw['fx_rate'] ?? raw['fx']) as num?;
    // The server sends `ts` in epoch seconds; saved copies keep updated_at.
    final ts = raw['ts'];
    final at = ts is num
        ? DateTime.fromMillisecondsSinceEpoch((ts * 1000).round(), isUtc: true)
        : DateTime.tryParse('${raw['updated_at']}');
    if (spot == null || spot <= 0 || at == null) return null;
    final sources = raw['sources_used'] ?? raw['sources'];
    return GoldQuote(
      spotUsdPerOunce: spot.toDouble(),
      currency: '${raw['currency'] ?? 'USD'}',
      fx: (fx ?? 1).toDouble(),
      updatedAt: at,
      status: '${raw['status'] ?? 'stale'}',
      sources: [
        if (sources is List)
          for (final s in sources)
            if (s is Map && s['used'] != false) '${s['name']}' else if (s is String) s,
      ],
      changePct24h: (raw['change_pct_24h'] as num?)?.toDouble(),
      marketClosed: raw['market'] == 'closed',
    );
  }
}
