import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/gold_models.dart';
import 'gold_alerts.dart';
import 'gold_analysis_page.dart';
import 'gold_entry_sheet.dart';
import 'gold_history_page.dart';
import 'gold_providers.dart';
import 'gold_sara.dart';
import 'gold_theme.dart';

/// محفظة الذهب | Gold Wallet — Personal section only, off by default.
class GoldWalletPage extends ConsumerStatefulWidget {
  const GoldWalletPage({super.key});

  static const route = '/personal/gold';

  @override
  ConsumerState<GoldWalletPage> createState() => _GoldWalletPageState();
}

class _GoldWalletPageState extends ConsumerState<GoldWalletPage> {
  GoldKarat _karat = GoldKarat.k24;
  String _range = '1m';
  bool _played = false;

  @override
  Widget build(BuildContext context) {
    final enabled = ref.watch(goldEnabledProvider);
    if (enabled && !_played) {
      _played = true;
      GoldSfx.play('open');
    }
    return Scaffold(
      backgroundColor: GoldTheme.page(context),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        centerTitle: true,
        foregroundColor: GoldTheme.text(context),
        title: Row(mainAxisSize: MainAxisSize.min, children: [
          const GoldMark(size: 26),
          const SizedBox(width: 8),
          Text(gt(context, 'محفظة الذهب', 'Gold Wallet'),
              style: GoldTheme.style(context, size: 17, weight: FontWeight.w800)),
        ]),
        actions: [if (enabled) _Menu(onCurrency: _pickCurrency)],
      ),
      body: AnimatedSwitcher(
        duration: const Duration(milliseconds: 450),
        child: enabled ? _body(context) : _GoldIntro(key: const ValueKey('intro')),
      ),
    );
  }

  Future<void> _pickCurrency() async {
    final current = ref.read(goldCurrencyProvider);
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: GoldTheme.surface(context),
      showDragHandle: true,
      builder: (c) => _CurrencySheet(current: current),
    );
    if (picked != null) await ref.read(goldCurrencyProvider.notifier).set(picked);
  }

  Widget _body(BuildContext context) {
    final quote = ref.watch(goldQuoteProvider);
    final portfolio = ref.watch(goldPortfolioProvider);
    final currency = ref.watch(goldCurrencyProvider);
    // Alerts are checked against every fresh price while the wallet is open.
    ref.listen(goldQuoteProvider, (_, q) {
      if (q != null && q.isLive) GoldAlertEngine.check(ref, q);
    });
    return RefreshIndicator(
      key: const ValueKey('wallet'),
      color: GoldTheme.gold,
      onRefresh: () async {
        await ref.read(goldQuoteProvider.notifier).refresh();
        ref.invalidate(goldHistoryProvider(_range));
      },
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
        children: [
          _PriceHero(
            quote: quote,
            karat: _karat,
            currency: currency,
            onKarat: (k) {
              HapticFeedback.selectionClick();
              setState(() => _karat = k);
            },
          ),
          const SizedBox(height: 14),
          _ChartCard(
            range: _range,
            karat: _karat,
            quote: quote,
            onRange: (r) => setState(() => _range = r),
          ),
          const SizedBox(height: 14),
          portfolio.when(
            data: (p) => _WalletCard(portfolio: p, quote: quote, currency: currency),
            loading: () => const _Skeleton(height: 150),
            error: (e, _) => GoldCard(
              child: Text(gt(context, 'تعذّر فتح المحفظة على هذا الجهاز', 'The wallet could not be opened on this device'),
                  style: GoldTheme.style(context)),
            ),
          ),
          const SizedBox(height: 14),
          const GoldSaraCard(),
          const SizedBox(height: 14),
          _Actions(karat: _karat),
          const SizedBox(height: 14),
          Text(
            gt(context,
                'الأسعار للاسترشاد وليست عرض بيع أو شراء. التحليل احتمالي ولا يضمن حركة السوق.',
                'Prices are indicative, not an offer. The analysis is probabilistic and guarantees nothing.'),
            textAlign: TextAlign.center,
            style: GoldTheme.style(context, size: 11, weight: FontWeight.w500, color: GoldTheme.muted(context)),
          ),
        ],
      ),
    );
  }
}

class _Menu extends ConsumerWidget {
  const _Menu({required this.onCurrency});
  final VoidCallback onCurrency;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return PopupMenuButton<String>(
      icon: const Icon(Icons.more_vert_rounded),
      color: GoldTheme.surface(context),
      onSelected: (v) async {
        if (v == 'currency') onCurrency();
        if (v == 'off') {
          final ok = await showDialog<bool>(
            context: context,
            builder: (c) => AlertDialog(
              backgroundColor: GoldTheme.surface(c),
              title: Text(gt(c, 'إيقاف محفظة الذهب؟', 'Turn off the Gold Wallet?'), style: GoldTheme.style(c, size: 16)),
              content: Text(
                  gt(c, 'بياناتك تبقى محفوظة في جهازك وترجع لما تشغّلها.', 'Your data stays on this device and comes back when you turn it on.'),
                  style: GoldTheme.style(c, weight: FontWeight.w500)),
              actions: [
                TextButton(onPressed: () => Navigator.pop(c, false), child: Text(gt(c, 'إلغاء', 'Cancel'))),
                TextButton(onPressed: () => Navigator.pop(c, true), child: Text(gt(c, 'إيقاف', 'Turn off'))),
              ],
            ),
          );
          if (ok == true) await ref.read(goldEnabledProvider.notifier).set(false);
        }
      },
      itemBuilder: (c) => [
        PopupMenuItem(value: 'currency', child: Text(gt(c, 'العملة', 'Currency'), style: GoldTheme.style(c))),
        PopupMenuItem(value: 'off', child: Text(gt(c, 'إيقاف الميزة', 'Turn off'), style: GoldTheme.style(c))),
      ],
    );
  }
}

class _GoldIntro extends ConsumerWidget {
  const _GoldIntro({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final points = [
      (Icons.show_chart_rounded, gt(context, 'سعر الذهب لحظياً بكل العيارات والعملات', 'Live gold prices in every karat and currency')),
      (Icons.account_balance_wallet_rounded, gt(context, 'محفظتك: الشراء والبيع والأرباح، بدون إنترنت', 'Your holdings, buys, sells and gains — offline too')),
      (Icons.insights_rounded, gt(context, 'تحليل رياضي وسارة تجاوبك: أبيع؟ أشتري؟', 'Quant analysis, and Sara answers: sell? buy?')),
    ];
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 40),
      children: [
        Center(
          child: Container(
            width: 132,
            height: 132,
            decoration: const BoxDecoration(shape: BoxShape.circle, gradient: GoldTheme.heroGradient),
            child: const Center(child: GoldShimmer(child: GoldMark(size: 84))),
          ),
        ),
        const SizedBox(height: 22),
        Text(gt(context, 'محفظة الذهب', 'Gold Wallet'),
            textAlign: TextAlign.center, style: GoldTheme.style(context, size: 24, weight: FontWeight.w900)),
        const SizedBox(height: 6),
        Text(gt(context, 'تابع الذهب سواء تملكه أو لا', 'Follow gold whether you own it or not'),
            textAlign: TextAlign.center,
            style: GoldTheme.style(context, size: 14, weight: FontWeight.w500, color: GoldTheme.muted(context))),
        const SizedBox(height: 26),
        for (final (icon, text) in points)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: GoldCard(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(children: [
                Icon(icon, color: GoldTheme.accent(context)),
                const SizedBox(width: 12),
                Expanded(child: Text(text, style: GoldTheme.style(context))),
              ]),
            ),
          ),
        const SizedBox(height: 18),
        SizedBox(
          height: 54,
          child: DecoratedBox(
            decoration: BoxDecoration(gradient: GoldTheme.goldGradient, borderRadius: BorderRadius.circular(16)),
            child: TextButton(
              key: const Key('gold-enable'),
              onPressed: () async {
                HapticFeedback.mediumImpact();
                await ref.read(goldEnabledProvider.notifier).set(true);
              },
              child: Text(gt(context, 'تفعيل محفظة الذهب', 'Turn on the Gold Wallet'),
                  style: GoldTheme.style(context, size: 16, weight: FontWeight.w800, color: GoldTheme.burgundyDeep)),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Text(gt(context, 'تقدر توقفها أي وقت. بياناتك تبقى في جهازك.', 'Turn it off any time. Your data stays on your device.'),
            textAlign: TextAlign.center,
            style: GoldTheme.style(context, size: 12, weight: FontWeight.w500, color: GoldTheme.muted(context))),
      ],
    );
  }
}

class _PriceHero extends StatelessWidget {
  const _PriceHero({required this.quote, required this.karat, required this.currency, required this.onKarat});
  final GoldQuote? quote;
  final GoldKarat karat;
  final String currency;
  final ValueChanged<GoldKarat> onKarat;

  @override
  Widget build(BuildContext context) {
    final q = quote;
    final change = q?.changePct24h;
    final up = (change ?? 0) >= 0;
    final (label, color) = q != null && q.marketClosed && !q.isLive
        ? (gt(context, 'السوق مغلق · سعر الإغلاق', 'Market closed · last close'), const Color(0xFFF2B33D))
        : switch (q?.status) {
      'live' => (gt(context, 'مباشر', 'Live'), GoldTheme.up),
      'delayed' => (gt(context, 'متأخر', 'Delayed'), const Color(0xFFF2B33D)),
      'stale' => (gt(context, 'قديم', 'Old'), GoldTheme.down),
      'saved' => (gt(context, 'آخر سعر محفوظ', 'Last saved price'), const Color(0xFFB9A9AE)),
      _ => (gt(context, 'جاري التحميل', 'Loading'), const Color(0xFFB9A9AE)),
    };
    return Container(
      decoration: BoxDecoration(
        gradient: GoldTheme.heroGradient,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: GoldTheme.gold.withValues(alpha: .35)),
        boxShadow: [BoxShadow(color: GoldTheme.burgundy.withValues(alpha: .35), blurRadius: 24, offset: const Offset(0, 10))],
      ),
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(color: color.withValues(alpha: .16), borderRadius: BorderRadius.circular(99)),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              _Pulse(color: color, active: q?.isLive == true),
              const SizedBox(width: 6),
              Text(label, style: GoldTheme.style(context, size: 11.5, weight: FontWeight.w700, color: color)),
            ]),
          ),
          const Spacer(),
          if (q != null)
            Text(goldAge(context, q.updatedAt),
                style: GoldTheme.style(context, size: 11.5, weight: FontWeight.w500, color: Colors.white70)),
        ]),
        const SizedBox(height: 12),
        Text(gt(context, 'جرام عيار ${karat.value}', '1 gram, ${karat.value}K'),
            style: GoldTheme.style(context, size: 13, weight: FontWeight.w600, color: GoldTheme.goldLight)),
        const SizedBox(height: 2),
        Semantics(
          liveRegion: true,
          child: q == null
              ? const SizedBox(height: 44, child: Align(alignment: AlignmentDirectional.centerStart, child: _Dots()))
              : TweenAnimationBuilder<double>(
                  tween: Tween(end: q.gramPrice(karat)),
                  duration: const Duration(milliseconds: 650),
                  curve: Curves.easeOutCubic,
                  builder: (_, v, _) => FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: AlignmentDirectional.centerStart,
                    child: GoldShimmer(
                      enabled: q.isLive,
                      child: Text(goldMoney(v, currency, digits: 2),
                          style: GoldTheme.style(context, size: 34, weight: FontWeight.w900, color: Colors.white)),
                    ),
                  ),
                ),
        ),
        if (q != null)
          Row(children: [
            if (change != null) ...[
              Icon(up ? Icons.arrow_drop_up_rounded : Icons.arrow_drop_down_rounded,
                  color: up ? GoldTheme.up : GoldTheme.down),
              Text('${change.abs().toStringAsFixed(2)}%',
                  style: GoldTheme.style(context, size: 12.5, weight: FontWeight.w700, color: up ? GoldTheme.up : GoldTheme.down)),
              const SizedBox(width: 10),
            ],
            Flexible(
              child: Text(
                gt(context, 'الأونصة ${goldMoney(q.spotUsdPerOunce, 'USD', digits: 2)}',
                    'Ounce ${goldMoney(q.spotUsdPerOunce, 'USD', digits: 2)}'),
                overflow: TextOverflow.ellipsis,
                style: GoldTheme.style(context, size: 12, weight: FontWeight.w500, color: Colors.white70),
              ),
            ),
          ]),
        const SizedBox(height: 12),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            for (final k in const [GoldKarat.k24, GoldKarat.k22, GoldKarat.k21, GoldKarat.k18, GoldKarat.k14])
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 8),
                child: GestureDetector(
                  onTap: () => onKarat(k),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 250),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                    decoration: BoxDecoration(
                      gradient: k == karat ? GoldTheme.goldGradient : null,
                      color: k == karat ? null : Colors.white.withValues(alpha: .08),
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: Text('${k.value}K',
                        style: GoldTheme.style(context,
                            size: 12.5,
                            weight: FontWeight.w800,
                            color: k == karat ? GoldTheme.burgundyDeep : Colors.white)),
                  ),
                ),
              ),
          ]),
        ),
      ]),
    );
  }
}

class _Pulse extends StatefulWidget {
  const _Pulse({required this.color, required this.active});
  final Color color;
  final bool active;
  @override
  State<_Pulse> createState() => _PulseState();
}

class _PulseState extends State<_Pulse> with SingleTickerProviderStateMixin {
  late final _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400))..repeat();
  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _c,
        builder: (_, _) => Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            color: widget.color,
            shape: BoxShape.circle,
            boxShadow: widget.active
                ? [BoxShadow(color: widget.color.withValues(alpha: 1 - _c.value), blurRadius: 2 + 8 * _c.value, spreadRadius: 4 * _c.value)]
                : null,
          ),
        ),
      );
}

class _Dots extends StatelessWidget {
  const _Dots();
  @override
  Widget build(BuildContext context) =>
      const SizedBox(width: 40, child: LinearProgressIndicator(color: GoldTheme.gold, backgroundColor: Colors.white10));
}

class _Skeleton extends StatelessWidget {
  const _Skeleton({required this.height});
  final double height;
  @override
  Widget build(BuildContext context) => Container(
        height: height,
        decoration: BoxDecoration(color: GoldTheme.surface(context), borderRadius: BorderRadius.circular(20)),
      );
}

/// History points as (time, spot USD per ounce) from the server document.
List<(DateTime, double)> goldHistoryPoints(Map<String, Object?>? doc) {
  final raw = doc?['points'];
  final out = <(DateTime, double)>[];
  if (raw is! List) return out;
  for (final p in raw) {
    Object? t, v;
    if (p is List && p.length >= 2) {
      t = p[0];
      v = p[1];
    } else if (p is Map) {
      t = p['t'] ?? p['time'] ?? p['date'];
      v = p['spot_usd_oz'] ?? p['p'] ?? p['price'] ?? p['close'];
    }
    final at = t is num
        ? DateTime.fromMillisecondsSinceEpoch(t > 1e11 ? t.toInt() : (t * 1000).toInt(), isUtc: true)
        : DateTime.tryParse('$t');
    if (at != null && v is num && v > 0) out.add((at, v.toDouble()));
  }
  out.sort((a, b) => a.$1.compareTo(b.$1));
  return out;
}

class _ChartCard extends ConsumerWidget {
  const _ChartCard({required this.range, required this.karat, required this.quote, required this.onRange});
  final String range;
  final GoldKarat karat;
  final GoldQuote? quote;
  final ValueChanged<String> onRange;

  static const ranges = ['1d', '1w', '1m', '1y', '5y'];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final doc = ref.watch(goldHistoryProvider(range));
    // Points come per troy ounce already in the chosen currency.
    final pts = goldHistoryPoints(doc.valueOrNull);
    final offline = doc.valueOrNull?['_offline'] == true;
    final values = [for (final p in pts) karat.gramPrice(p.$2)];
    final up = values.length < 2 || values.last >= values.first;
    final lineColor = up ? GoldTheme.up : GoldTheme.down;
    return GoldCard(
      padding: const EdgeInsets.fromLTRB(12, 14, 12, 10),
      child: Column(children: [
        Row(children: [
          for (final r in ranges)
            Expanded(
              child: GestureDetector(
                onTap: () => onRange(r),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 220),
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  decoration: BoxDecoration(
                    color: r == range ? GoldTheme.accent(context).withValues(alpha: .14) : null,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(_label(context, r),
                      textAlign: TextAlign.center,
                      style: GoldTheme.style(context,
                          size: 12,
                          weight: r == range ? FontWeight.w800 : FontWeight.w600,
                          color: r == range ? GoldTheme.accent(context) : GoldTheme.muted(context))),
                ),
              ),
            ),
        ]),
        const SizedBox(height: 10),
        SizedBox(
          height: 170,
          child: values.length < 2
              ? Center(
                  child: doc.isLoading
                      ? const CircularProgressIndicator(color: GoldTheme.gold, strokeWidth: 2)
                      : Text(gt(context, 'لا توجد بيانات محفوظة لهذه الفترة', 'No saved data for this period'),
                          style: GoldTheme.style(context, size: 12, color: GoldTheme.muted(context))),
                )
              : LineChart(
                  LineChartData(
                    minY: values.reduce(math.min) * .998,
                    maxY: values.reduce(math.max) * 1.002,
                    gridData: const FlGridData(show: false),
                    borderData: FlBorderData(show: false),
                    titlesData: const FlTitlesData(show: false),
                    lineTouchData: LineTouchData(
                      touchTooltipData: LineTouchTooltipData(
                        getTooltipColor: (_) => GoldTheme.burgundyDeep,
                        getTooltipItems: (spots) => [
                          for (final s in spots)
                            LineTooltipItem(goldMoney(s.y, '${doc.valueOrNull?['currency'] ?? quote?.currency ?? 'USD'}', digits: 2),
                                GoldTheme.style(context, size: 11, color: GoldTheme.goldLight)),
                        ],
                      ),
                    ),
                    lineBarsData: [
                      LineChartBarData(
                        spots: [for (var i = 0; i < values.length; i++) FlSpot(i.toDouble(), values[i])],
                        isCurved: true,
                        curveSmoothness: .18,
                        barWidth: 2.4,
                        color: lineColor,
                        dotData: const FlDotData(show: false),
                        belowBarData: BarAreaData(
                          show: true,
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [GoldTheme.gold.withValues(alpha: .28), GoldTheme.gold.withValues(alpha: 0)],
                          ),
                        ),
                      ),
                    ],
                  ),
                  duration: const Duration(milliseconds: 600),
                  curve: Curves.easeOutCubic,
                ),
        ),
        if (offline)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(gt(context, 'بدون إنترنت: آخر نسخة محفوظة', 'Offline: last saved copy'),
                style: GoldTheme.style(context, size: 11, color: GoldTheme.muted(context))),
          ),
      ]),
    );
  }

  static String _label(BuildContext c, String r) => switch (r) {
        '1d' => gt(c, 'يوم', '1D'),
        '1w' => gt(c, 'أسبوع', '1W'),
        '1m' => gt(c, 'شهر', '1M'),
        '1y' => gt(c, 'سنة', '1Y'),
        _ => gt(c, '5 سنوات', '5Y'),
      };
}

class _WalletCard extends ConsumerWidget {
  const _WalletCard({required this.portfolio, required this.quote, required this.currency});
  final GoldPortfolio portfolio;
  final GoldQuote? quote;
  final String currency;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final q = quote;
    if (portfolio.totalGrams <= 0) {
      return GoldCard(
        child: Row(children: [
          const GoldMark(size: 40),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              gt(context, 'ما عندك ذهب مسجّل. تقدر تتابع السوق، أو تضيف ذهبك من «إضافة ذهب».',
                  'No gold recorded. Follow the market, or add yours with «Add gold».'),
              style: GoldTheme.style(context, size: 13, weight: FontWeight.w500),
            ),
          ),
        ]),
      );
    }
    final v = q == null ? null : portfolio.value(q, buybackDiscount: 0.02);
    final gain = v?.unrealizedUsd;
    return GoldCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Text(gt(context, 'قيمة ذهبك', 'Your gold'),
              style: GoldTheme.style(context, size: 13, color: GoldTheme.muted(context))),
          const Spacer(),
          Text(goldGrams(portfolio.totalGrams), style: GoldTheme.style(context, size: 13, weight: FontWeight.w800)),
        ]),
        const SizedBox(height: 6),
        Text(v == null ? '—' : goldMoney(v.inCurrency(v.rawGoldUsd), currency),
            style: GoldTheme.style(context, size: 26, weight: FontWeight.w900)),
        if (v != null && gain != null) ...[
          const SizedBox(height: 4),
          Text(
            '${gain >= 0 ? '+' : '−'}${goldMoney(v.inCurrency(gain.abs()), currency)}  '
            '(${v.goldCostUsd <= 0 ? 0 : (gain / v.goldCostUsd * 100).toStringAsFixed(1)}%)',
            style: GoldTheme.style(context, size: 13.5, weight: FontWeight.w800, color: gain >= 0 ? GoldTheme.up : GoldTheme.down),
          ),
          const SizedBox(height: 12),
          _row(context, gt(context, 'تكلفة الذهب', 'Gold cost'), goldMoney(v.inCurrency(v.goldCostUsd), currency)),
          _row(context, gt(context, 'المصنعية المدفوعة (لا تُسترد)', 'Making paid (not recoverable)'),
              goldMoney(v.inCurrency(v.makingCostUsd), currency)),
          _row(context, gt(context, 'قيمة إعادة البيع التقديرية', 'Estimated resale value'),
              goldMoney(v.inCurrency(v.resaleUsd), currency)),
          if (portfolio.realizedUsd.abs() > 0.004)
            _row(context, gt(context, 'أرباح مبيعات سابقة', 'Realized on past sales'),
                goldMoney(v.inCurrency(portfolio.realizedUsd), currency)),
          if (q != null && !q.isLive)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(gt(context, 'محسوبة على سعر ${goldAge(context, q.updatedAt)}', 'Valued at the price from ${goldAge(context, q.updatedAt)}'),
                  style: GoldTheme.style(context, size: 11, color: GoldTheme.muted(context))),
            ),
        ],
      ]),
    );
  }

  Widget _row(BuildContext c, String a, String b) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(children: [
          Expanded(child: Text(a, style: GoldTheme.style(c, size: 12.5, weight: FontWeight.w500, color: GoldTheme.muted(c)))),
          Text(b, style: GoldTheme.style(c, size: 12.5, weight: FontWeight.w700)),
        ]),
      );
}

class _Actions extends ConsumerWidget {
  const _Actions({required this.karat});
  final GoldKarat karat;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Five main buttons (owner: six at most).
    final items = [
      (Icons.add_rounded, gt(context, 'إضافة ذهب', 'Add gold'), () => showGoldEntrySheet(context, GoldEntryKind.buy, karat)),
      (Icons.sell_rounded, gt(context, 'بيع', 'Sell'), () => showGoldEntrySheet(context, GoldEntryKind.sell, karat)),
      (Icons.insights_rounded, gt(context, 'التحليل', 'Analysis'),
          () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const GoldAnalysisPage()))),
      (Icons.notifications_active_rounded, gt(context, 'التنبيهات', 'Alerts'),
          () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const GoldAlertsPage()))),
      (Icons.receipt_long_rounded, gt(context, 'السجل', 'History'),
          () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const GoldHistoryPage()))),
    ];
    return Row(children: [
      for (final (icon, label, onTap) in items)
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3),
            child: GoldCard(
              padding: const EdgeInsets.symmetric(vertical: 12),
              onTap: () {
                HapticFeedback.lightImpact();
                onTap();
              },
              child: Column(children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: const BoxDecoration(shape: BoxShape.circle, gradient: GoldTheme.goldGradient),
                  child: Icon(icon, size: 20, color: GoldTheme.burgundyDeep),
                ),
                const SizedBox(height: 6),
                FittedBox(child: Text(label, style: GoldTheme.style(context, size: 11.5, weight: FontWeight.w700))),
              ]),
            ),
          ),
        ),
    ]);
  }
}

class _CurrencySheet extends ConsumerWidget {
  const _CurrencySheet({required this.current});
  final String current;

  static const common = ['SAR', 'YER', 'AED', 'KWD', 'QAR', 'BHD', 'OMR', 'EGP', 'JOD', 'IQD', 'SYP', 'MAD', 'TRY', 'USD', 'EUR', 'GBP', 'INR'];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SafeArea(
      child: SizedBox(
        height: 420,
        child: GridView.count(
          crossAxisCount: 4,
          padding: const EdgeInsets.all(16),
          childAspectRatio: 1.6,
          mainAxisSpacing: 8,
          crossAxisSpacing: 8,
          children: [
            for (final c in common)
              InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => Navigator.pop(context, c),
                child: Container(
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    gradient: c == current ? GoldTheme.goldGradient : null,
                    border: Border.all(color: GoldTheme.line(context)),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(c,
                      style: GoldTheme.style(context,
                          weight: FontWeight.w800, color: c == current ? GoldTheme.burgundyDeep : null)),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
