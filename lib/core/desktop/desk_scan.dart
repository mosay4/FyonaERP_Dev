import 'dart:convert';

/// What a barcode scanner read, with nothing thrown away (owner 11-12).
///
/// [raw] is the label exactly as the scanner sent it, separators included.
/// [code] is the product code the screens look up: for a GS1 label it is the
/// item number (GTIN) alone — the batch, dates and serial of the label are in
/// [gs1], never glued onto the code.
class DeskScan {
  const DeskScan({
    required this.raw,
    required this.code,
    this.symbology = '',
    this.gs1,
  });

  final String raw;
  final String code;

  /// The AIM identifier (`]C1`) or the name Windows gives the symbology.
  final String symbology;
  final Gs1Data? gs1;

  /// GS (FNC1): ends a GS1 field of variable length.
  static const separator = '\x1D';

  static final _aim = RegExp(r'^\][A-Za-z][0-9A-Za-z]');

  /// Control characters that frame a message (STX, ETX, CR…) — not GS, RS
  /// and EOT, which are part of the data.
  static final _frame = RegExp(r'[\x00-\x03\x05-\x1C\x1F\x7F�]');
  static final _control = RegExp(r'[\x00-\x1F\x7F�]');

  static DeskScan parse(String input, {String symbology = ''}) {
    var raw = input.replaceAll(_frame, '').trim();
    var kind = symbology;
    if (_aim.hasMatch(raw) && raw.length > 3) {
      kind = raw.substring(0, 3);
      raw = raw.substring(3).trim();
    }
    final gs1 = Gs1Data.tryParse(raw, declared: _isGs1(kind));
    return DeskScan(
      raw: raw,
      code: gs1?.itemCode ?? raw.replaceAll(_control, '').trim(),
      symbology: kind,
      gs1: gs1,
    );
  }

  /// Labels that say themselves that they carry GS1 data.
  static bool _isGs1(String kind) =>
      const {']C1', ']e0', ']e1', ']e2', ']d2', ']Q3', ']J1'}.contains(kind) ||
      RegExp(
        r'gs1|ean.?128|ucc.?128|databar',
        caseSensitive: false,
      ).hasMatch(kind);
}

/// The fields of a GS1 label (GS1 General Specifications).
class Gs1Data {
  Gs1Data._(this.fields, {this.uncertain = false});

  /// Every field in label order: (identifier, value). Nothing is dropped,
  /// known or not.
  final List<(String, String)> fields;

  /// The scanner did not send the separators and a field of variable length
  /// may have run into the next one. The item number is still exact; batch
  /// and dates are then left to the merchant instead of being guessed.
  final bool uncertain;

  String? _first(String ai) {
    for (final (id, value) in fields) {
      if (id == ai) return value;
    }
    return null;
  }

  String? get gtin => _first('01');
  String? get lot => uncertain ? null : _first('10');
  String? get serial => uncertain ? null : _first('21');

  /// «Use by» (17), else «best before» (15), else the date of 7003.
  DateTime? get expiry {
    if (uncertain) return null;
    final long = _first('7003');
    return gs1Date(_first('17')) ??
        gs1Date(_first('15')) ??
        (long == null ? null : gs1Date(long.substring(0, 6)));
  }

  DateTime? get produced => uncertain ? null : gs1Date(_first('11'));

  /// The item number in the form printed under its ordinary barcode.
  String? get itemCode => switch (gtin) {
    null => null,
    final g => gtinShort(g),
  };

  // Identifier → length of its value; negative = variable, up to that many.
  static const _lengths = <String, int>{
    '00': 18, '01': 14, '02': 14, '03': 14, '10': -20, '11': 6, '12': 6, //
    '13': 6, '15': 6, '16': 6, '17': 6, '20': 2, '21': -20, '22': -20,
    '30': -8, '37': -8, '90': -30, '91': -90, '92': -90, '93': -90,
    '94': -90, '95': -90, '96': -90, '97': -90, '98': -90, '99': -90,
    '235': -28, '240': -30, '241': -30, '242': -6, '243': -20, '250': -30,
    '251': -30, '253': -30, '254': -20, '255': -25, '400': -30, '401': -30,
    '402': 17, '403': -30, '410': 13, '411': 13, '412': 13, '413': 13,
    '414': 13, '415': 13, '416': 13, '417': 13, '420': -20, '421': -12,
    '422': 3, '423': -15, '424': 3, '425': -15, '426': 3, '427': -3,
    '710': -20, '711': -20, '712': -20, '713': -20, '714': -20, '715': -20,
    '7001': 13, '7002': -30, '7003': 10, '7004': -4, '7005': -12, '7006': 6,
    '7007': -12, '7008': -3, '7009': -10, '7010': -2, '7011': -10,
    '7020': -20, '7021': -20, '7022': -20, '7023': -30, '8001': 14,
    '8002': -20, '8003': -30, '8004': -30, '8005': 6, '8006': 18, '8007': -34,
    '8008': -12, '8010': -30, '8011': -12, '8012': -20, '8013': -25,
    '8017': 18, '8018': 18, '8019': -10, '8020': -25, '8110': -70,
    '8111': 4, '8112': -70, '8200': -70,
  };

  /// The identifier at the start of [s] and the length of its value.
  static (String, int)? _identifier(String s) {
    for (final n in const [2, 3, 4]) {
      if (s.length <= n) break;
      final length = _lengths[s.substring(0, n)];
      if (length != null) return (s.substring(0, n), length);
    }
    if (s.length > 4 && RegExp(r'^\d{4}').hasMatch(s)) {
      final ai = s.substring(0, 4);
      final group = int.parse(ai.substring(0, 2));
      // Weights and measures (31xx–36xx), amounts (39xx), certifications.
      if (group >= 31 && group <= 36) return (ai, 6);
      if (ai.startsWith('390') || ai.startsWith('392')) return (ai, -15);
      if (ai.startsWith('391') || ai.startsWith('393')) return (ai, -18);
      if (ai.startsWith('394')) return (ai, 4);
      if (ai.startsWith('395')) return (ai, 6);
      if (ai.startsWith('703') || ai.startsWith('723')) return (ai, -30);
    }
    return null;
  }

  static const _dates = {'11', '12', '13', '15', '16', '17'};

  static bool _valid(String ai, String value) {
    if (ai == '01' || ai == '02') return gtinValid(value);
    if (_dates.contains(ai)) return gs1Date(value) != null;
    final length = _lengths[ai] ?? 6;
    return length < 0 ? value.isNotEmpty : value.length == length;
  }

  /// Reads a label, or null when it is not GS1 data. An ordinary code that
  /// merely starts with «01» stays an ordinary code: unless the label says it
  /// is GS1 ([declared]), it must carry a valid item number and read cleanly
  /// to its end.
  static Gs1Data? tryParse(String raw, {bool declared = false}) {
    final link = _digitalLink(raw);
    if (link != null) return link;
    if (raw.startsWith('(')) return _bracketed(raw);
    var s = raw;
    while (s.startsWith(DeskScan.separator)) {
      s = s.substring(1);
    }
    final separated = s.contains(DeskScan.separator);
    final fields = <(String, String)>[];
    var uncertain = false;
    while (s.isNotEmpty) {
      final found = _identifier(s);
      if (found == null) return null;
      final (ai, length) = found;
      s = s.substring(ai.length);
      final String value;
      if (length > 0) {
        if (s.length < length) return null;
        value = s.substring(0, length);
        s = s.substring(length);
      } else {
        final end = s.indexOf(DeskScan.separator);
        value = end < 0 ? s : s.substring(0, end);
        if (value.length > -length) return null;
        s = end < 0 ? '' : s.substring(end);
        // No separator anywhere and the tail looks like more fields: the
        // scanner may have dropped them.
        if (!separated && end < 0 && _hidesField(value, declared)) {
          uncertain = true;
        }
      }
      if (!_valid(ai, value)) return null;
      fields.add((ai, value));
      while (s.startsWith(DeskScan.separator)) {
        s = s.substring(1);
      }
    }
    if (fields.isEmpty) return null;
    final data = Gs1Data._(List.unmodifiable(fields), uncertain: uncertain);
    if (declared || separated) return data;
    return data.gtin == null ? null : data;
  }

  /// Whether another field could start inside [value]: a date, an item
  /// number, or (when the label does not declare itself) a serial number.
  static bool _hidesField(String value, bool declared) {
    for (var i = 1; i < value.length - 2; i++) {
      final found = _identifier(value.substring(i));
      if (found == null) continue;
      final (ai, length) = found;
      final rest = value.substring(i + ai.length);
      if (_dates.contains(ai) &&
          rest.length >= 6 &&
          gs1Date(rest.substring(0, 6)) != null) {
        return true;
      }
      if (length > 0 && ai == '01' && rest.length >= 14) return true;
      if (!declared && ai == '21' && rest.length >= 4) return true;
    }
    return false;
  }

  /// `(01)06281…(17)261231(10)AB1`, as some scanners are set to write it.
  static Gs1Data? _bracketed(String raw) {
    final parts = RegExp(r'\((\d{2,4})\)([^(]*)').allMatches(raw).toList();
    if (parts.isEmpty || parts.map((m) => m[0]).join() != raw) return null;
    final fields = <(String, String)>[
      for (final m in parts)
        (m[1]!, m[2]!.replaceAll(DeskScan.separator, '').trim()),
    ];
    if (!fields.every((f) => _valid(f.$1, f.$2))) return null;
    return Gs1Data._(List.unmodifiable(fields));
  }

  /// A GS1 Digital Link: `https://…/01/06281…/10/AB1?17=261231`.
  static Gs1Data? _digitalLink(String raw) {
    if (!raw.startsWith('http')) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null) return null;
    try {
      final path = uri.pathSegments;
      final at = path.indexOf('01');
      if (at < 0 || at + 1 >= path.length) return null;
      final gtin = path[at + 1].padLeft(14, '0');
      if (!gtinValid(gtin)) return null;
      final fields = <(String, String)>[('01', gtin)];
      for (var i = at + 2; i + 1 < path.length; i += 2) {
        if (_valid(path[i], path[i + 1])) fields.add((path[i], path[i + 1]));
      }
      for (final e in uri.queryParameters.entries) {
        if (RegExp(r'^\d{2,4}$').hasMatch(e.key) && _valid(e.key, e.value)) {
          fields.add((e.key, e.value));
        }
      }
      return Gs1Data._(List.unmodifiable(fields));
    } on FormatException {
      return null;
    }
  }
}

/// YYMMDD of a GS1 label. Day 00 means the last day of the month; the century
/// is the one closest to today (GS1 rule).
DateTime? gs1Date(String? value) {
  if (value == null || !RegExp(r'^\d{6}$').hasMatch(value)) return null;
  final yy = int.parse(value.substring(0, 2));
  final month = int.parse(value.substring(2, 4));
  final day = int.parse(value.substring(4));
  if (month < 1 || month > 12) return null;
  final now = DateTime.now().year;
  final diff = yy - now % 100;
  var year = now - now % 100 + yy;
  if (diff >= 51) year -= 100;
  if (diff <= -50) year += 100;
  if (day == 0) return DateTime(year, month + 1, 0);
  final date = DateTime(year, month, day);
  return date.month == month ? date : null;
}

/// 8, 12, 13 or 14 digits whose last one is the right check digit.
bool gtinValid(String code) {
  if (!RegExp(r'^(\d{8}|\d{12,14})$').hasMatch(code)) return false;
  var sum = 0;
  for (var i = 0; i < code.length - 1; i++) {
    final weight = (code.length - 1 - i).isOdd ? 3 : 1;
    sum += (code.codeUnitAt(i) - 0x30) * weight;
  }
  return (10 - sum % 10) % 10 == code.codeUnitAt(code.length - 1) - 0x30;
}

/// GTIN-14 as printed on the piece: EAN-8, UPC-A or EAN-13. A carton's
/// number (first digit 1–9) stays whole: it is not the piece.
String gtinShort(String gtin14) {
  if (gtin14.length != 14 || gtin14[0] != '0') return gtin14;
  if (gtin14.startsWith('000000')) return gtin14.substring(6);
  if (gtin14.startsWith('00')) return gtin14.substring(2);
  return gtin14.substring(1);
}

/// The same item number in the other forms scanners send it: UPC-A with or
/// without its leading zero, the 14-digit form, UPC-E in short or in full.
/// The scanned form is always first; nothing here ever names another item.
List<String> deskLookupKeys(String code) {
  final keys = <String>{code};
  if (gtinValid(code)) {
    final full = code.padLeft(14, '0');
    if (full[0] == '0') {
      keys.add(full.substring(1));
      if (full.startsWith('00')) keys.add(full.substring(2));
      if (full.startsWith('000000')) keys.add(full.substring(6));
    }
    keys.add(full);
  }
  final upcA = upcEToA(code);
  if (upcA != null) keys.addAll([upcA, '0$upcA']);
  return keys.toList();
}

/// UPC-E (8 digits, first 0 or 1) in full, when its check digit agrees.
String? upcEToA(String code) {
  if (!RegExp(r'^[01]\d{7}$').hasMatch(code)) return null;
  final d = code.substring(1, 7);
  final body = switch (d[5]) {
    '0' || '1' || '2' => '${d.substring(0, 2)}${d[5]}0000${d.substring(2, 5)}',
    '3' => '${d.substring(0, 3)}00000${d.substring(3, 5)}',
    '4' => '${d.substring(0, 4)}00000${d[4]}',
    _ => '${d.substring(0, 5)}0000${d[5]}',
  };
  final upcA = '${code[0]}$body${code[7]}';
  return gtinValid(upcA) ? upcA : null;
}

/// A label's bytes as text: UTF-8, or one character per byte when they are
/// not (old labels) — never replaced by «?».
String deskDecodeBytes(List<int> bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return latin1.decode(bytes);
  }
}

/// How many pieces of a line were read from labels that name their batch
/// (lot «''»: the label has only a date; expiry «''»: only a batch).
typedef DeskLotCount = ({String lot, String expiry, double quantity});

/// The batch a label names; null when it names none or it is not certain.
(String, String)? deskLotOf(Gs1Data? gs1) {
  final lot = gs1?.lot ?? '';
  final expiry = gs1?.expiry?.toIso8601String().split('T').first ?? '';
  return lot.isEmpty && expiry.isEmpty ? null : (lot, expiry);
}

/// [lots] of a line of [quantity] pieces after [add] more were scanned from
/// a label. Pieces taken off the line by hand leave it last scanned first.
List<DeskLotCount> deskCountLot(
  List<DeskLotCount> lots,
  Gs1Data? gs1,
  double add, {
  required double quantity,
}) {
  var room = quantity;
  final out = <DeskLotCount>[];
  for (final l in lots) {
    if (room <= 0) break;
    final n = l.quantity < room ? l.quantity : room;
    out.add((lot: l.lot, expiry: l.expiry, quantity: n));
    room -= n;
  }
  final named = deskLotOf(gs1);
  if (named == null) return out;
  final (lot, expiry) = named;
  final at = out.indexWhere((l) => l.lot == lot && l.expiry == expiry);
  if (at < 0) return [...out, (lot: lot, expiry: expiry, quantity: add)];
  out[at] = (lot: lot, expiry: expiry, quantity: out[at].quantity + add);
  return out;
}

/// The same for the books.
List<Map<String, Object?>> deskLotsBody(List<DeskLotCount> lots) => [
  for (final l in lots)
    {
      if (l.lot.isNotEmpty) 'lot_number': l.lot,
      if (l.expiry.isNotEmpty) 'expiry_date': l.expiry,
      'quantity': l.quantity,
    },
];

/// Whether a batch in the books ([lot], [expiry]) is the one a label names.
bool deskSameLot((String, String) named, Object? lot, Object? expiry) {
  final date = '${expiry ?? ''}'.split('T').first;
  if (named.$1 != '${lot ?? ''}') return false;
  if (named.$1.isEmpty) return named.$2 == date;
  return named.$2.isEmpty || date.isEmpty || named.$2 == date;
}
