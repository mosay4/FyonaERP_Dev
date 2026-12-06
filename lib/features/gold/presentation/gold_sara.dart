import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/connectivity_service.dart';
import '../domain/gold_models.dart';
import 'gold_analysis_page.dart';
import 'gold_providers.dart';
import 'gold_theme.dart';

/// The numbers Sara needs for one answer about the user's own gold. Sent
/// for that answer only; the server keeps nothing.
Map<String, Object?> goldAdvicePosition(GoldPortfolio? p, String currency, double? fx) => {
      'currency': currency,
      if (p != null && p.totalGrams > 0 && fx != null)
        'position': {
          'currency': currency,
          'holdings': [
            for (final h in p.holdings.values)
              {
                'karat': '${h.karat.value}K',
                'grams': double.parse(h.grams.toStringAsFixed(3)),
                // Average gold cost per gram (making excluded) in [currency].
                'avg_cost': double.parse((h.averageGoldCostUsdPerGram * fx).toStringAsFixed(4)),
              },
          ],
        },
    };

/// Sara's short answer from the device study (offline). A direction is
/// only given where the study calls one; otherwise «no recommendation»,
/// with the strongest saved reasons — never an invented confidence.
Map<String, Object?> goldDeviceAdvice(Map<String, Object?> study, String intent) {
  final h = study['horizons'] is Map ? study['horizons'] as Map : const {};
  final week = h['1w'] is Map ? h['1w'] as Map : const {};
  final dir = '${week['direction'] ?? 'none'}';
  final risk = study['risk'] is Map ? (study['risk'] as Map)['level'] : null;
  final action = switch ((dir, intent)) {
    ('up', 'buy') => 'buy',
    ('up', _) => 'hold',
    ('down', 'sell') => 'sell',
    ('down', _) => 'wait',
    _ => 'no_recommendation',
  };
  final reasons = [for (final r in (study['reasons'] as List? ?? const [])) if (r is Map) r];
  final until = DateTime.tryParse('${study['data_until'] ?? ''}')?.toLocal();
  final day = until == null ? '' : '${until.year}/${until.month}/${until.day}';
  String lines(String lang) => [
        lang == 'ar' ? 'بدون إنترنت: تحليل داخلي على بياناتك المحفوظة حتى $day.' : 'Offline: on-device study of data saved up to $day.',
        for (final r in reasons.take(2)) '${r[lang] ?? ''}',
      ].join('\n');
  return {
    'action': action,
    'direction': dir,
    'confidence': week['confidence'],
    'risk': risk,
    'reason': {'ar': lines('ar'), 'en': lines('en')},
    '_local': true,
  };
}

/// Sara inside the Gold Wallet: three quick questions, answers of three
/// lines at most, from the analysis engine (never invented).
class GoldSaraCard extends ConsumerWidget {
  const GoldSaraCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final questions = [
      ('sell', gt(context, 'هل أبيع؟', 'Should I sell?')),
      ('buy', gt(context, 'هل أشتري؟', 'Should I buy?')),
      ('now', gt(context, 'ماذا أفعل الآن؟', 'What now?')),
    ];
    return GoldCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(
            padding: const EdgeInsets.all(2),
            decoration: const BoxDecoration(shape: BoxShape.circle, gradient: GoldTheme.goldGradient),
            child: const CircleAvatar(radius: 18, backgroundImage: AssetImage('assets/images/sara_avatar.jpg')),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(gt(context, 'اسأل سارة عن ذهبك', 'Ask Sara about your gold'),
                style: GoldTheme.style(context, size: 14, weight: FontWeight.w800)),
          ),
        ]),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final (intent, label) in questions)
            ActionChip(
              key: Key('gold-sara-$intent'),
              label: Text(label),
              labelStyle: GoldTheme.style(context, size: 12.5, weight: FontWeight.w700),
              side: BorderSide(color: GoldTheme.gold.withValues(alpha: .5)),
              backgroundColor: GoldTheme.gold.withValues(alpha: .08),
              onPressed: () {
                HapticFeedback.selectionClick();
                showModalBottomSheet<void>(
                  context: context,
                  backgroundColor: GoldTheme.surface(context),
                  showDragHandle: true,
                  builder: (_) => GoldSaraAnswer(intent: intent, question: label),
                );
              },
            ),
        ]),
      ]),
    );
  }
}

class GoldSaraAnswer extends ConsumerStatefulWidget {
  const GoldSaraAnswer({super.key, required this.intent, required this.question});
  final String intent;
  final String question;
  @override
  ConsumerState<GoldSaraAnswer> createState() => _GoldSaraAnswerState();
}

class _GoldSaraAnswerState extends ConsumerState<GoldSaraAnswer> {
  Map<String, Object?>? _answer;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ask();
  }

  /// No internet (or no server answer): Sara answers from the device's own
  /// study of the last saved data, saying so.
  Future<bool> _askDevice() async {
    try {
      final store = await ref.read(goldStoreProvider.future);
      final local = await goldLocalAnalysis(store);
      if (local == null || !mounted) return false;
      setState(() => _answer = goldDeviceAdvice(local, widget.intent));
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _ask() async {
    if (!ref.read(connectivityServiceProvider).isOnline) {
      if (!await _askDevice() && mounted) setState(() => _error = 'offline');
      return;
    }
    try {
      final portfolio = await ref.read(goldPortfolioProvider.future);
      final currency = ref.read(goldCurrencyProvider);
      final q = ref.read(goldQuoteProvider);
      final a = await ref.read(goldApiProvider).advice({
        'question': widget.intent,
        ...goldAdvicePosition(portfolio, currency, q != null && q.currency == currency ? q.fx : null),
      });
      if (!mounted) return;
      setState(() => _answer = a);
      final action = '${a['action'] ?? ''}';
      GoldSfx.play(action == 'buy' || action == 'sell' ? 'opportunity' : 'open');
    } catch (_) {
      if (await _askDevice()) return;
      if (mounted) setState(() => _error = 'failed');
    }
  }

  @override
  Widget build(BuildContext context) {
    final ar = Localizations.localeOf(context).languageCode == 'ar';
    final a = _answer;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(widget.question, textAlign: TextAlign.center, style: GoldTheme.style(context, size: 17, weight: FontWeight.w900)),
          const SizedBox(height: 16),
          if (_error != null)
            Text(
              _error == 'offline'
                  ? gt(context, 'سارة تحتاج إنترنت للتحليل. تقدر تشوف آخر تحليل محفوظ من «التحليل».',
                      'Sara needs internet to analyse. See the last saved analysis under «Analysis».')
                  : gt(context, 'ما قدرت أحلل الآن. جرّب بعد شوي.', 'I could not analyse right now. Try again shortly.'),
              textAlign: TextAlign.center,
              style: GoldTheme.style(context, color: GoldTheme.muted(context)),
            )
          else if (a == null)
            const Center(child: Padding(padding: EdgeInsets.all(18), child: CircularProgressIndicator(color: GoldTheme.gold)))
          else
            _AnswerView(a: a, ar: ar),
        ]),
      ),
    );
  }
}

class _AnswerView extends StatelessWidget {
  const _AnswerView({required this.a, required this.ar});
  final Map<String, Object?> a;
  final bool ar;

  @override
  Widget build(BuildContext context) {
    final signal = GoldSignal('', {
      'direction': a['direction'],
      'confidence': a['confidence'],
      'risk': a['risk'] is Map ? (a['risk'] as Map)['level'] : a['risk'],
      'abstain': a['action'] == 'no_recommendation',
    });
    final (dirLabel, color, icon) = goldDirection(context, signal);
    final action = '${a['action'] ?? 'no_recommendation'}';
    final actionLabel = switch (action) {
      'buy' => gt(context, 'شراء', 'Buy'),
      'sell' => gt(context, 'بيع', 'Sell'),
      'hold' => gt(context, 'احتفظ', 'Hold'),
      'wait' => gt(context, 'انتظر', 'Wait'),
      _ => gt(context, 'لا توصية الآن', 'No recommendation now'),
    };
    final reason = a['reason'];
    final text = '${reason is Map ? reason[ar ? 'ar' : 'en'] ?? '' : reason ?? ''}'.split('\n').take(3).join('\n');
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 500),
      curve: Curves.easeOutBack,
      builder: (_, t, child) => Transform.scale(scale: .92 + .08 * t, child: Opacity(opacity: t.clamp(0, 1), child: child)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(gradient: GoldTheme.heroGradient, borderRadius: BorderRadius.circular(18)),
          child: Row(children: [
            const CircleAvatar(radius: 20, backgroundImage: AssetImage('assets/images/sara_avatar.jpg')),
            const SizedBox(width: 12),
            Expanded(
              child: Text(actionLabel, style: GoldTheme.style(context, size: 20, weight: FontWeight.w900, color: Colors.white)),
            ),
            Icon(icon, color: color == GoldTheme.muted(context) ? Colors.white70 : color),
            const SizedBox(width: 4),
            Text(dirLabel, style: GoldTheme.style(context, size: 13, weight: FontWeight.w800, color: Colors.white)),
          ]),
        ),
        const SizedBox(height: 10),
        Wrap(spacing: 8, children: [
          if (signal.confidence != null && !signal.abstained)
            Chip(label: Text(gt(context, 'الثقة ${(signal.confidence! * 100).toStringAsFixed(0)}%', 'Confidence ${(signal.confidence! * 100).toStringAsFixed(0)}%'))),
          if (signal.risk.isNotEmpty) Chip(label: Text(goldRiskLabel(context, signal.risk))),
        ]),
        if (text.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(text, style: GoldTheme.style(context, size: 14, weight: FontWeight.w600, height: 1.6)),
        ],
      ]),
    );
  }
}
