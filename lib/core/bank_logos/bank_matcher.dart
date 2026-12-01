// FYONA Bank Logo Engine — name matching (pure Dart, same rules as the
// server's bank_logo_engine.py so both sides agree on every name).
//
// Tolerates typos (per word), Arabic spelling variants (أ/إ/آ/ا, ى/ي, ة/ه,
// diacritics, tatweel, Arabic-Indic digits), «ال»/«Al» prefixes,
// abbreviations (YKB, SNB) and both scripts through each institution's
// aliases. Doubt — a weak score, or two institutions too close — gives NO
// match: a wrong logo is worse than none (owner, 01-12).

class BankInstitution {
  final String id;
  final String country; // ISO2 or '*'
  final String type; // bank | islamic_bank | microfinance | wallet | exchange | payment | central
  final String en;
  final String ar;
  final List<String> aliases;

  /// A logo shipped inside the app (no network needed).
  final String? asset;

  const BankInstitution({
    required this.id,
    required this.country,
    required this.type,
    required this.en,
    required this.ar,
    this.aliases = const [],
    this.asset,
  });

  Iterable<String> get names sync* {
    if (en.isNotEmpty) yield en;
    if (ar.isNotEmpty) yield ar;
    yield* aliases;
  }

  bool get isWallet => type == 'wallet' || type == 'payment';

  String displayName(bool arabic) => arabic && ar.isNotEmpty ? ar : (en.isNotEmpty ? en : ar);

  factory BankInstitution.fromJson(Map<String, dynamic> j, {String? asset}) => BankInstitution(
        id: '${j['id']}',
        country: '${j['country'] ?? '*'}',
        type: '${j['type'] ?? 'bank'}',
        en: '${j['en'] ?? ''}',
        ar: '${j['ar'] ?? ''}',
        aliases: [for (final a in (j['aliases'] as List? ?? const [])) '$a'],
        asset: asset,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'country': country,
        'type': type,
        'en': en,
        'ar': ar,
        'aliases': aliases,
      };
}

class BankMatch {
  /// The institution, only when the engine is sure.
  final BankInstitution? institution;
  final double confidence;

  /// The best candidates (for «re-search» in the edit sheet).
  final List<(BankInstitution, double)> candidates;

  const BankMatch(this.institution, this.confidence, this.candidates);

  static const none = BankMatch(null, 0, []);
}

abstract final class BankMatcher {
  static final _diacritics = RegExp('[ً-ْـٰ]');
  static final _punct = RegExp(r'[^\p{L}\p{N}\s]|_', unicode: true);
  static const _map = {
    'أ': 'ا', 'إ': 'ا', 'آ': 'ا', 'ٱ': 'ا', 'ى': 'ي', 'ة': 'ه', 'ؤ': 'و', 'ئ': 'ي',
    '٠': '0', '١': '1', '٢': '2', '٣': '3', '٤': '4', '٥': '5', '٦': '6', '٧': '7', '٨': '8', '٩': '9',
  };

  static const _stop = {
    'bank', 'the', 'of', 'and', 'for', 'al', 'el', 'بنك', 'مصرف', 'و', 'شركه', 'شركة',
    'limited', 'ltd', 'plc', 'group', 'company', 'co', 'inc', 'ysc', 'saog', 'psc', 'pjsc',
    'corporation', 'corp', 'sa', 'ag', 'llc', 'للتمويل', 'الاصغر', 'اصغر', 'تمويل',
    'microfinance', 'islamic', 'الاسلامي', 'اسلامي', 'international', 'الدولي', 'دولي',
    'محفظه', 'wallet', 'app', 'mobile', 'موبايل', 'online', 'digital', 'e',
  };

  /// Names people give their OWN money places: never an institution. The
  /// personal cash account is literally «كاش»; «محفظتي» is «my wallet».
  static final Set<String> generic = {
    for (final x in const [
      'كاش', 'cash', 'نقد', 'نقدي', 'نقدا', 'نقدية', 'الصندوق', 'صندوق', 'خزينة', 'الخزينة',
      'خزنة', 'محفظة', 'المحفظة', 'محفظتي', 'حسابي', 'wallet', 'my wallet', 'safe', 'box',
      'بنك', 'البنك', 'مصرف', 'bank', 'حساب', 'account', 'جيبي', 'فلوسي', 'مدخرات', 'savings',
      'petty cash', 'عهدة', 'العهدة', 'توفير', 'الادخار', 'ادخار',
    ])
      norm(x),
  };

  static String norm(String s) {
    var out = s.toLowerCase().replaceAll(_diacritics, '');
    final b = StringBuffer();
    for (final ch in out.split('')) {
      b.write(_map[ch] ?? ch);
    }
    out = b.toString().replaceAll(_punct, ' ');
    return out.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).join(' ');
  }

  static final _ascii = RegExp(r'^[\x00-\x7F]+$');

  // Latin only: in Arabic one letter changes the word («مصري» ≠ «مصرف»).
  static final List<String> _longStop =
      [for (final w in _stop) if (w.length >= 4 && _ascii.hasMatch(w)) w];

  /// A stop word, also mistyped («bnak»).
  static bool _isStop(String t) {
    if (_stop.contains(t)) return true;
    return t.length >= 4 &&
        _ascii.hasMatch(t) &&
        _longStop.any((w) => (t.length - w.length).abs() <= 1 && _lev(t, w) <= 1);
  }

  static List<String> tokens(String s) {
    final out = <String>[];
    for (var t in norm(s).split(' ')) {
      if (t.isEmpty) continue;
      if (t.startsWith('ال') && t.length > 4) {
        t = t.substring(2);
      } else if (t.startsWith('al') && t.length > 5 && t != 'alinma') {
        t = t.substring(2);
      }
      if (t.length > 1 && !_isStop(t)) out.add(t);
    }
    return out;
  }

  static bool isGeneric(String query) {
    final q = norm(query);
    return q.isEmpty || generic.contains(q) || tokens(query).isEmpty;
  }

  /// Edit distance where swapping two neighbours is ONE edit («Bnak»).
  static int _lev(String a, String b) {
    if (a == b) return 0;
    final d = List.generate(a.length + 1, (_) => List<int>.filled(b.length + 1, 0));
    for (var i = 0; i <= a.length; i++) {
      d[i][0] = i;
    }
    for (var j = 0; j <= b.length; j++) {
      d[0][j] = j;
    }
    for (var i = 1; i <= a.length; i++) {
      for (var j = 1; j <= b.length; j++) {
        final cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        var v = d[i - 1][j] + 1;
        if (d[i][j - 1] + 1 < v) v = d[i][j - 1] + 1;
        if (d[i - 1][j - 1] + cost < v) v = d[i - 1][j - 1] + cost;
        if (i > 1 &&
            j > 1 &&
            a.codeUnitAt(i - 1) == b.codeUnitAt(j - 2) &&
            a.codeUnitAt(i - 2) == b.codeUnitAt(j - 1) &&
            d[i - 2][j - 2] + 1 < v) {
          v = d[i - 2][j - 2] + 1;
        }
        d[i][j] = v;
      }
    }
    return d[a.length][b.length];
  }

  /// 1 for the same word; 0.95 for one typo (5+ letters); 0.85 for two
  /// typos in a long word (8+); else 0.
  static double tokSim(String a, String b) {
    if (a == b) return 1;
    if ((a.length < b.length ? a.length : b.length) < 5) return 0;
    final d = _lev(a, b);
    if (d == 1) return 0.95;
    if (d == 2 && (a.length < b.length ? a.length : b.length) >= 8) return 0.85;
    return 0;
  }

  /// Soft Jaccard over meaningful words (each word may carry a typo).
  static double nameSim(String a, String b) {
    final ta = tokens(a), tb = tokens(b);
    if (ta.isEmpty || tb.isEmpty) {
      final na = norm(a);
      return na.isNotEmpty && na == norm(b) ? 1 : 0;
    }
    final used = <int>{};
    var total = 0.0;
    for (final x in ta) {
      var best = 0.0;
      var bj = -1;
      for (var j = 0; j < tb.length; j++) {
        if (used.contains(j)) continue;
        final s = tokSim(x, tb[j]);
        if (s > best) {
          best = s;
          bj = j;
        }
      }
      if (bj >= 0 && best > 0) {
        used.add(bj);
        total += best;
      }
    }
    return total / (ta.length + tb.length - total);
  }

  static double score(String query, BankInstitution e) {
    final q = norm(query);
    var best = 0.0;
    for (final n in e.names) {
      if (n.isEmpty) continue;
      final nn = norm(n);
      if (nn == q) return 1;
      if (q.length <= 5 && q.replaceAll(' ', '') == nn.replaceAll(' ', '')) {
        best = best < 0.97 ? 0.97 : best;
      }
      final s = nameSim(query, n);
      if (s > best) best = s;
    }
    return best;
  }

  /// [countries]: where the user lives / works (phone, currencies) — breaks
  /// ties between namesakes («البنك الأهلي» in Yemen vs Egypt vs Saudi).
  static BankMatch match(String query, Iterable<BankInstitution> pool,
      {Set<String> countries = const {}}) {
    if (isGeneric(query)) return BankMatch.none;
    final scored = <(BankInstitution, double)>[];
    for (final e in pool) {
      var s = score(query, e);
      if (s < 0.45) continue;
      if (countries.isNotEmpty) {
        if (countries.contains(e.country)) {
          s += 0.04;
        } else if (e.country != '*') {
          s -= 0.04;
        }
      }
      scored.add((e, s > 1 ? 1.0 : s));
    }
    if (scored.isEmpty) return BankMatch.none;
    scored.sort((a, b) => b.$2.compareTo(a.$2));
    final s1 = scored.first.$2;
    final s2 = scored.length > 1 ? scored[1].$2 : 0.0;
    final sure = s1 >= 0.86 && (s1 - s2) >= 0.08;
    return BankMatch(sure ? scored.first.$1 : null, s1, scored.take(6).toList());
  }
}
