import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'gold_providers.dart';
import 'gold_theme.dart';

/// One horizon of the engine's answer, read defensively from the server.
class GoldSignal {
  GoldSignal(this.horizon, Map raw)
      : direction = '${raw['direction'] ?? 'none'}',
        probability = (raw['probability'] as num?)?.toDouble(),
        confidence = (raw['confidence'] as num?)?.toDouble(),
        risk = '${raw['risk'] ?? raw['risk_level'] ?? ''}',
        abstained = raw['abstain'] == true || raw['direction'] == null || raw['direction'] == 'none',
        reasons = [
          for (final r in (raw['reasons'] as List? ?? const []))
            if (r is Map) r else if (r is String) {'ar': r, 'en': r},
        ],
        support = [for (final v in (raw['support'] as List? ?? const [])) if (v is num) v.toDouble()],
        resistance = [for (final v in (raw['resistance'] as List? ?? const [])) if (v is num) v.toDouble()],
        model = '${raw['model'] ?? ''}',
        metrics = raw['metrics'] is Map ? Map<String, Object?>.from(raw['metrics'] as Map) : const {};

  final String horizon;
  final String direction;
  final double? probability;
  final double? confidence;
  final String risk;
  final bool abstained;
  final List<Map> reasons;
  final List<double> support;
  final List<double> resistance;
  final String model;
  final Map<String, Object?> metrics;

  static List<GoldSignal> from(Map<String, Object?>? doc) {
    final h = doc?['horizons'];
    // Server shape: risk, levels and reasons are shared by the horizons;
    // the measured accuracy is per horizon under model.oos.
    if (h is Map && doc != null) {
      final risk = doc['risk'];
      final levels = doc['levels'] is Map ? doc['levels'] as Map : const {};
      List<double> lv(Object? l) => [
            for (final x in (l is List ? l : const []))
              if (x is Map && x['level'] is num) (x['level'] as num).toDouble() else if (x is num) x.toDouble(),
          ];
      return [
        for (final e in h.entries)
          if (e.value is Map)
            () {
              final v = e.value as Map;
              final model = v['model'] is Map ? v['model'] as Map : const {};
              final oos = model['oos'] is Map ? model['oos'] as Map : const {};
              return GoldSignal('${e.key}', {
                ...v,
                'risk': risk is Map ? risk['level'] : risk,
                'reasons': doc['reasons'] ?? const [],
                'support': lv(levels['support']),
                'resistance': lv(levels['resistance']),
                'model': model['name'],
                'metrics': {'oos_accuracy': oos['accuracy'], 'baseline_accuracy': oos['baseline_accuracy']},
              });
            }(),
      ];
    }
    if (h is Map) {
      return [for (final e in h.entries) if (e.value is Map) GoldSignal('${e.key}', e.value as Map)];
    }
    if (h is List) {
      return [for (final e in h) if (e is Map) GoldSignal('${e['horizon'] ?? ''}', e)];
    }
    return const [];
  }
}

class GoldAnalysisPage extends ConsumerWidget {
  const GoldAnalysisPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final doc = ref.watch(goldAnalysisProvider);
    return Scaffold(
      backgroundColor: GoldTheme.page(context),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: GoldTheme.text(context),
        centerTitle: true,
        title: Text(gt(context, 'التحليل', 'Analysis'), style: GoldTheme.style(context, size: 17, weight: FontWeight.w800)),
      ),
      body: doc.when(
        loading: () => const Center(child: CircularProgressIndicator(color: GoldTheme.gold)),
        error: (_, _) => _empty(context),
        data: (d) {
          final signals = GoldSignal.from(d);
          if (d == null || signals.isEmpty) return _empty(context);
          final g = d['generated_at'];
          final at = g is num
              ? DateTime.fromMillisecondsSinceEpoch((g * 1000).round(), isUtc: true)
              : DateTime.tryParse('${g ?? d['_saved_at'] ?? ''}');
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (d['_local'] == true)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: GoldCard(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    child: Row(children: [
                      Icon(Icons.phone_iphone_rounded, size: 18, color: GoldTheme.accent(context)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          gt(context,
                              'تحليل داخلي على جهازك من آخر بيانات محفوظة (حتى ${_day(d['data_until'])}). يتحدّث تلقائياً عند رجوع الإنترنت.',
                              'On-device study of the last saved data (up to ${_day(d['data_until'])}). Updates by itself when internet returns.'),
                          style: GoldTheme.style(context, size: 12, weight: FontWeight.w600),
                        ),
                      ),
                    ]),
                  ),
                ),
              if (d['_offline'] == true || at != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    [
                      if (d['_offline'] == true) gt(context, 'بدون إنترنت: آخر تحليل محفوظ', 'Offline: last saved analysis'),
                      if (at != null) goldAge(context, at),
                    ].join(' · '),
                    style: GoldTheme.style(context, size: 12, color: GoldTheme.muted(context)),
                  ),
                ),
              for (var i = 0; i < signals.length; i++)
                TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: 1),
                  duration: Duration(milliseconds: 400 + 120 * i),
                  curve: Curves.easeOutCubic,
                  builder: (_, t, child) => Opacity(
                    opacity: t,
                    child: Transform.translate(offset: Offset(0, 18 * (1 - t)), child: child),
                  ),
                  child: Padding(padding: const EdgeInsets.only(bottom: 12), child: _SignalCard(signals[i])),
                ),
              const SizedBox(height: 8),
              Text(
                gt(context,
                    'النسب المعروضة هي دقة النموذج المقاسة على بيانات لم يتدرّب عليها، وليست ضماناً. المحرك يمتنع عن التوصية عندما لا تكفي الأدلة.',
                    'Figures are the model\'s accuracy measured on data it was not trained on, not a guarantee. The engine abstains when evidence is insufficient.'),
                textAlign: TextAlign.center,
                style: GoldTheme.style(context, size: 11, weight: FontWeight.w500, color: GoldTheme.muted(context)),
              ),
            ],
          );
        },
      ),
    );
  }

  static String _day(Object? iso) {
    final t = DateTime.tryParse('${iso ?? ''}');
    if (t == null) return '—';
    final l = t.toLocal();
    return '${l.year}/${l.month.toString().padLeft(2, '0')}/${l.day.toString().padLeft(2, '0')}';
  }

  Widget _empty(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(gt(context, 'التحليل غير متاح الآن. يحتاج إنترنت أول مرة.', 'Analysis is not available now. It needs internet the first time.'),
              textAlign: TextAlign.center, style: GoldTheme.style(context, color: GoldTheme.muted(context))),
        ),
      );
}

String goldHorizonLabel(BuildContext c, String h) => switch (h) {
      '1d' => gt(c, 'يوم', 'Day'),
      '1w' => gt(c, 'أسبوع', 'Week'),
      '1m' => gt(c, 'شهر', 'Month'),
      _ => h,
    };

(String, Color, IconData) goldDirection(BuildContext c, GoldSignal s) {
  if (s.abstained) return (gt(c, 'لا توصية', 'No call'), GoldTheme.muted(c), Icons.remove_rounded);
  return s.direction == 'up'
      ? (gt(c, 'صعود', 'Up'), GoldTheme.up, Icons.trending_up_rounded)
      : (gt(c, 'هبوط', 'Down'), GoldTheme.down, Icons.trending_down_rounded);
}

String goldRiskLabel(BuildContext c, String r) => switch (r) {
      'low' => gt(c, 'مخاطرة منخفضة', 'Low risk'),
      'medium' => gt(c, 'مخاطرة متوسطة', 'Medium risk'),
      'high' => gt(c, 'مخاطرة عالية', 'High risk'),
      _ => '',
    };

class _SignalCard extends StatelessWidget {
  const _SignalCard(this.s);
  final GoldSignal s;

  @override
  Widget build(BuildContext context) {
    final (label, color, icon) = goldDirection(context, s);
    final ar = Localizations.localeOf(context).languageCode == 'ar';
    final acc = s.metrics['oos_accuracy'] ?? s.metrics['accuracy'];
    final base = s.metrics['baseline_accuracy'] ?? s.metrics['baseline'];
    return GoldCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Text(goldHorizonLabel(context, s.horizon), style: GoldTheme.style(context, size: 13, color: GoldTheme.muted(context))),
          const Spacer(),
          Icon(icon, color: color),
          const SizedBox(width: 4),
          Text(label, style: GoldTheme.style(context, size: 16, weight: FontWeight.w900, color: color)),
        ]),
        if (!s.abstained && s.confidence != null) ...[
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(99),
            child: TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: s.confidence!.clamp(0, 1)),
              duration: const Duration(milliseconds: 900),
              curve: Curves.easeOutCubic,
              builder: (_, v, _) => LinearProgressIndicator(
                value: v,
                minHeight: 8,
                color: GoldTheme.gold,
                backgroundColor: GoldTheme.line(context),
              ),
            ),
          ),
          const SizedBox(height: 4),
          Text(gt(context, 'الثقة الفعلية ${(s.confidence! * 100).toStringAsFixed(0)}%', 'Measured confidence ${(s.confidence! * 100).toStringAsFixed(0)}%'),
              style: GoldTheme.style(context, size: 12, weight: FontWeight.w700)),
        ],
        if (s.risk.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(goldRiskLabel(context, s.risk), style: GoldTheme.style(context, size: 12, color: GoldTheme.muted(context))),
          ),
        for (final r in s.reasons.take(3))
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Padding(padding: EdgeInsets.only(top: 6), child: Icon(Icons.circle, size: 6, color: GoldTheme.gold)),
              const SizedBox(width: 8),
              Expanded(child: Text('${r[ar ? 'ar' : 'en'] ?? r['text'] ?? ''}', style: GoldTheme.style(context, size: 12.5, weight: FontWeight.w500))),
            ]),
          ),
        if (s.support.isNotEmpty || s.resistance.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              [
                if (s.support.isNotEmpty) gt(context, 'دعم ${s.support.first.toStringAsFixed(0)}', 'Support ${s.support.first.toStringAsFixed(0)}'),
                if (s.resistance.isNotEmpty) gt(context, 'مقاومة ${s.resistance.first.toStringAsFixed(0)}', 'Resistance ${s.resistance.first.toStringAsFixed(0)}'),
              ].join(' · '),
              style: GoldTheme.style(context, size: 12, weight: FontWeight.w700, color: GoldTheme.accent(context)),
            ),
          ),
        if (acc is num)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              gt(context,
                  'دقة النموذج خارج التدريب ${(acc * 100).toStringAsFixed(1)}%${base is num ? ' (المرجع ${(base * 100).toStringAsFixed(1)}%)' : ''}',
                  'Out-of-sample accuracy ${(acc * 100).toStringAsFixed(1)}%${base is num ? ' (baseline ${(base * 100).toStringAsFixed(1)}%)' : ''}'),
              style: GoldTheme.style(context, size: 11, color: GoldTheme.muted(context)),
            ),
          ),
      ]),
    );
  }
}
