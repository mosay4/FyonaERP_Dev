import 'dart:math' as math;

/// The Gold Wallet's on-device study: when there is no internet the phone
/// analyses the last prices it saved (daily closes + the last quote) with
/// the same kinds of measures the server uses — trend, momentum, RSI,
/// volatility/risk, support and resistance — and answers in the server's
/// document shape, marked `_local` with the date its data stops at.
///
/// Direction calls follow the server's last measured verdict: a horizon is
/// only called when the server's out-of-sample test found the model
/// significant AND the local signal agrees; otherwise it abstains. The
/// phone never makes up a confidence.
class GoldLocalEngine {
  GoldLocalEngine._();

  static double _mean(Iterable<double> v) => v.isEmpty ? double.nan : v.reduce((a, b) => a + b) / v.length;

  static double? sma(List<double> c, int n) => c.length < n ? null : _mean(c.sublist(c.length - n));

  /// Wilder RSI.
  static double? rsi(List<double> c, [int n = 14]) {
    if (c.length <= n) return null;
    var gain = 0.0, loss = 0.0;
    for (var i = 1; i <= n; i++) {
      final d = c[i] - c[i - 1];
      if (d >= 0) {
        gain += d;
      } else {
        loss -= d;
      }
    }
    gain /= n;
    loss /= n;
    for (var i = n + 1; i < c.length; i++) {
      final d = c[i] - c[i - 1];
      gain = (gain * (n - 1) + math.max(d, 0)) / n;
      loss = (loss * (n - 1) + math.max(-d, 0)) / n;
    }
    if (loss == 0) return 100;
    return 100 - 100 / (1 + gain / loss);
  }

  static double? momentum(List<double> c, int days) =>
      c.length <= days ? null : c.last / c[c.length - 1 - days] - 1;

  /// Annualised volatility of daily log returns over the last [n] days.
  static double? volatility(List<double> c, [int n = 21]) {
    if (c.length <= n) return null;
    final r = [for (var i = c.length - n; i < c.length; i++) math.log(c[i] / c[i - 1])];
    final m = _mean(r);
    final v = r.map((x) => (x - m) * (x - m)).reduce((a, b) => a + b) / (r.length - 1);
    return math.sqrt(v) * math.sqrt(252);
  }

  /// Swing lows / highs (local extremes over ±[w] days) of the last year,
  /// nearest below / above [price].
  static ({List<double> support, List<double> resistance}) levels(List<double> c, double price, {int w = 5}) {
    final start = math.max(w, c.length - 260);
    final lows = <double>[], highs = <double>[];
    for (var i = start; i < c.length - w; i++) {
      final win = c.sublist(i - w, i + w + 1);
      if (c[i] == win.reduce(math.min)) lows.add(c[i]);
      if (c[i] == win.reduce(math.max)) highs.add(c[i]);
    }
    final s = lows.where((x) => x < price).toList()..sort((a, b) => b.compareTo(a));
    final r = highs.where((x) => x > price).toList()..sort();
    return (support: s.take(2).toList(), resistance: r.take(2).toList());
  }

  /// [daily]: (time, close per troy ounce) oldest first, any currency.
  /// [last]: the last known price (same unit), appended if newer.
  /// [server]: the last saved server analysis (for model significance).
  static Map<String, Object?>? analyse(
    List<(DateTime, double)> daily, {
    (DateTime, double)? last,
    Map<String, Object?>? server,
    DateTime? now,
  }) {
    final pts = [...daily];
    if (last != null && (pts.isEmpty || last.$1.isAfter(pts.last.$1))) pts.add(last);
    if (pts.length < 30) return null;
    final c = [for (final p in pts) p.$2];
    final price = c.last;
    final ma20 = sma(c, 20), ma50 = sma(c, 50), ma200 = sma(c, 200);
    final r = rsi(c);
    final m1 = momentum(c, 21), m3 = momentum(c, 63);
    final vol = volatility(c);
    final volYear = volatility(c, math.min(252, c.length - 1));
    final lv = levels(c, price);

    // Trend score from price vs averages and momentum (−1 … +1).
    final votes = <double>[
      if (ma20 != null) price > ma20 ? 1 : -1,
      if (ma50 != null) price > ma50 ? 1 : -1,
      if (ma200 != null) price > ma200 ? 1 : -1,
      if (ma20 != null && ma50 != null) ma20 > ma50 ? 1 : -1,
      if (m1 != null) m1 > 0 ? 1 : -1,
      if (m3 != null) m3 > 0 ? 1 : -1,
    ];
    final trend = votes.isEmpty ? 0.0 : _mean(votes);
    final localDir = trend >= .5 ? 'up' : (trend <= -.5 ? 'down' : 'none');

    final riskLevel = vol == null
        ? 'medium'
        : (volYear != null && vol > volYear * 1.3) || vol > .25
            ? 'high'
            : vol < .12
                ? 'low'
                : 'medium';

    final serverH = server?['horizons'] is Map ? server!['horizons'] as Map : const {};
    final horizons = <String, Object?>{};
    for (final h in const ['1d', '1w', '1m']) {
      final s = serverH[h] is Map ? serverH[h] as Map : const {};
      final model = s['model'] is Map ? s['model'] as Map : const {};
      final significant = model['significant'] == true;
      final serverDir = '${s['direction'] ?? 'none'}';
      // Called only when the measured model is significant and agrees.
      final call = significant && serverDir != 'none' && serverDir == localDir;
      horizons[h] = {
        'horizon': h,
        'direction': call ? localDir : 'none',
        'abstain': !call,
        'abstain_reasons': [
          if (!significant) 'MODEL_NOT_SIGNIFICANT',
          if (significant && serverDir != localDir) 'WEAK_SIGNAL',
          'OFFLINE_LOCAL_STUDY',
        ],
        'confidence': call ? s['confidence'] : null,
        'model': {'name': 'device_trend_study', 'significant': significant, 'oos': model['oos'] ?? const {}},
      };
    }

    final reasons = <Map<String, Object?>>[
      if (ma200 != null)
        price > ma200
            ? {'code': 'ABOVE_MA200', 'ar': 'السعر فوق متوسط 200 يوم (اتجاه طويل صاعد).', 'en': 'Price is above its 200-day average (long uptrend).'}
            : {'code': 'BELOW_MA200', 'ar': 'السعر تحت متوسط 200 يوم (اتجاه طويل ضعيف).', 'en': 'Price is below its 200-day average (weak long trend).'},
      if (m1 != null)
        {
          'code': 'MOMENTUM_1M',
          'ar': 'الزخم خلال شهر ${(m1 * 100).toStringAsFixed(1)}%.',
          'en': 'One-month momentum ${(m1 * 100).toStringAsFixed(1)}%.',
        },
      if (r != null && (r > 70 || r < 30))
        r > 70
            ? {'code': 'RSI_HIGH', 'ar': 'مؤشر القوة النسبية مرتفع (${r.toStringAsFixed(0)}): تشبّع شرائي محتمل.', 'en': 'RSI high (${r.toStringAsFixed(0)}): possibly overbought.'}
            : {'code': 'RSI_LOW', 'ar': 'مؤشر القوة النسبية منخفض (${r.toStringAsFixed(0)}): تشبّع بيعي محتمل.', 'en': 'RSI low (${r.toStringAsFixed(0)}): possibly oversold.'},
      if (vol != null)
        {
          'code': 'VOLATILITY',
          'ar': 'التذبذب السنوي ${(vol * 100).toStringAsFixed(0)}%.',
          'en': 'Annualised volatility ${(vol * 100).toStringAsFixed(0)}%.',
        },
    ];

    return {
      'available': true,
      '_local': true,
      'data_until': pts.last.$1.toUtc().toIso8601String(),
      'generated_at': (now ?? DateTime.now()).toUtc().toIso8601String(),
      'price': price,
      'horizons': horizons,
      'risk': {'level': riskLevel, 'vol_annualized': vol},
      'levels': {
        'support': [for (final s in lv.support) {'level': s}],
        'resistance': [for (final s in lv.resistance) {'level': s}],
      },
      'indicators': {'rsi14': r, 'momentum_1m': m1, 'momentum_3m': m3, 'ma20': ma20, 'ma50': ma50, 'ma200': ma200},
      'trend_score': trend,
      'reasons': reasons,
    };
  }
}
