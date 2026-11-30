import 'import_plan.dart';
import 'import_schema.dart';
import 'import_source.dart';

/// Smart import, step 0: the file read as an ACCOUNTING DATABASE, before
/// the table-by-table rules (owner, 30-11: a database of another system
/// gave its products only — its customers, suppliers, cash and banks were
/// in one «accounts» table sorted into groups, their balances in a journal
/// and the quantities in the invoice lines).
///
/// Systems name things differently but are built the same few ways. Each
/// way is recognised from the DATA (keys that really point at each other,
/// names that really say what a group is), never from one system's names:
///
/// * a chart of accounts — one accounts table whose rows belong to groups
///   (a groups table, or a parent account in the same table) named
///   customers / suppliers / cash / banks in any common language: split
///   into a customers, a suppliers and a cash-and-banks table;
/// * their balances — the opening balance plus every debit and credit of a
///   journal pointing at the account (an opening balance already entered
///   in the journal is not counted twice);
/// * today's quantity of a product the products table does not hold — its
///   opening quantity plus purchases minus sales of the invoice lines
///   (returns the other way), in base units;
/// * a product's units — a table pointing at the products with a unit name
///   and how many base units it holds;
/// * empty and temporary tables — said so, never imported.
///
/// What is not sure is left to the usual rules and to Sara.
class ImportStructure {
  /// Tables to analyse, in the file's order, with the tables built here
  /// placed right after the table they come from.
  final tables = <ImportTable>[];

  /// The analysis decided here (by table name); every other table goes
  /// through the usual rules.
  final decided = <String, TableAnalysis>{};

  /// The file's own local currency, when its currencies table says which
  /// one is local (its name or symbol read as a currency: «ر.ي» → YER).
  String? fileCurrency;
}

/// Test hook: why each pattern was (not) taken.
void Function(String)? importStructureTrace;

Future<ImportStructure> understandImportStructure(List<ImportTable> input) async {
  final out = ImportStructure();
  final p = {for (final t in input) t: _Profile(t)};
  for (final x in p.values) {
    await x.load();
  }
  final built = <ImportTable, List<ImportTable>>{};

  void decide(ImportTable t, TableRole role, Map<String, String> mapping, {String? reason}) {
    out.decided[t.name] = TableAnalysis(t, role, mapping, reason: reason, by: 'structure');
  }

  // ── empty and temporary tables ───────────────────────────────────────
  for (final x in p.values) {
    if (x.count == 0) {
      decide(x.t, TableRole.unsupported, const {}, reason: 'empty');
    } else if (_temporary(x.t.name)) {
      decide(x.t, TableRole.unsupported, const {}, reason: 'temp');
    }
  }
  final live = [
    for (final x in p.values)
      if (!out.decided.containsKey(x.t.name)) x,
  ];

  // ── chart of accounts → customers, suppliers, cash and banks ─────────
  // Every table that could be a chart, the one with the most accounts in
  // known groups first (a small groups table can look like a tree too).
  final charts = <(_Profile, _Groups)>[];
  for (final chart in live) {
    final key = chart.key, name = chart.nameColumn;
    if (key == null || name == null) continue;
    // Accounts have names of their own (an invoice table repeats them).
    final names = chart.values(name);
    if (names.isEmpty || names.toSet().length < names.length * .9) continue;
    final groups = await _accountGroups(chart, live);
    importStructureTrace?.call('chart ${chart.t.name} key=$key name=$name groups=${groups?.byAccount.length}');
    if (groups != null) charts.add((chart, groups));
  }
  charts.sort((a, b) => b.$2.byAccount.length.compareTo(a.$2.byAccount.length));
  for (final (chart, groups) in charts) {
    if (out.decided.containsKey(chart.t.name) || (groups.table != null && out.decided.containsKey(groups.table!.t.name) && groups.table != chart)) {
      continue;
    }
    final journal = await _journal(chart, live, out.decided);
    final tables = await _splitAccounts(chart, groups, journal);
    if (tables.isEmpty) continue;
    built[chart.t] = [for (final b in tables) b.table];
    for (final b in tables) {
      out.decided[b.table.name] = TableAnalysis(b.table, b.role, b.mapping, by: 'structure');
    }
    decide(chart.t, TableRole.history, const {}, reason: 'merged');
    if (groups.table != null && groups.table != chart) decide(groups.table!.t, TableRole.history, const {}, reason: 'groups');
    if (journal != null) decide(journal.table.t, TableRole.history, const {}, reason: 'read_for_balances');
  }

  // ── products: units, and quantities from the invoice lines ───────────
  for (final prod in live) {
    if (out.decided.containsKey(prod.t.name)) continue;
    final key = prod.key, name = prod.nameColumn;
    if (key == null || name == null) continue;
    final keys = prod.values(key).toSet();
    if (keys.length < 2) continue;
    final children = [
      for (final c in live)
        if (c != prod && !out.decided.containsKey(c.t.name))
          if (_namedPointer(c, prod) case final col?) (c, col),
    ];
    final lines = [
      for (final (c, col) in children)
        if (c.quantityColumn(exclude: {col}) != null && c.priceColumn != null && !_quote(c.t.name)) (c, col),
    ];
    final units = [
      for (final (c, col) in children)
        if (!lines.any((l) => l.$1 == c) && c.unitNameColumn != null && c.factorColumn != null) (c, col),
    ];
    importStructureTrace?.call('products ${prod.t.name} key=$key name=$name children=${[for (final c in children) '${c.$1.t.name}.${c.$2}']} lines=${lines.length} units=${units.length}');
    if (lines.isEmpty && units.isEmpty) continue;
    // A stock table of its own (quantities, no prices): the usual rules
    // read the quantities from it.
    final stockTable = children.any(
      (x) => !lines.any((l) => l.$1 == x.$1) && !units.any((u) => u.$1 == x.$1) && x.$1.quantityColumn(exclude: {x.$2}) != null,
    );
    final products = autoMapColumns(ImportTarget.products, prod.t.columns);
    // Only a real products table (a name and a price, a cost or a code).
    if (!products.containsKey('name') || !['sale_price', 'cost_price', 'barcode', 'sku'].any(products.containsKey)) {
      continue;
    }
    products.removeWhere((field, col) => col == key && field != 'barcode' && field != 'sku');
    final cat = prod.t.columns.where((c) => _has(c, const ['class', 'category', 'تصنيف', 'فئه', 'مجموعه'])).firstOrNull;
    if (cat != null && !products.containsKey('category') && !products.containsValue(cat)) products['category'] = cat;
    for (final (u, col) in units) {
      final m = <String, String>{'name': u.unitNameColumn!, 'factor': u.factorColumn!};
      final pr = u.t.columns.where((c) => c != col && _has(c, const ['price', 'سعر']) && !_has(c, const ['2', 'cost'])).firstOrNull;
      final co = u.t.columns.where((c) => c != col && _has(c, const ['cost', 'تكلفه', 'شراء'])).firstOrNull;
      if (pr != null) m['sale_price'] = pr;
      if (co != null) m['cost_price'] = co;
      decide(u.t, TableRole.units, m);
    }
    // Today's quantity: the products table's own, when it holds one.
    final own = prod.t.columns.where((c) => _currentQuantity(c)).toList();
    final ownHas = own.any((c) => prod.values(c).any((v) => (double.tryParse(importDecimal(v) ?? '') ?? 0) != 0));
    ImportTable table = prod.t;
    if (ownHas) {
      products['stock'] ??= own.firstWhere((c) => prod.values(c).any((v) => (double.tryParse(importDecimal(v) ?? '') ?? 0) != 0));
    } else if (lines.isNotEmpty && !stockTable) {
      final moved = await _stockFromLines(prod, key, lines, live);
      if (moved != null) {
        products.remove('stock');
        const col = 'الكمية (محسوبة من الفواتير)';
        final opening = prod.t.columns.where((c) => _opening(c)).firstOrNull;
        final ki = prod.t.columns.indexOf(key), oi = opening == null ? -1 : prod.t.columns.indexOf(opening);
        final src = prod.t;
        table = ImportTable(src.name, [...src.columns, col], () async* {
          await for (final r in src.rows()) {
            final k = ki < r.length ? importKey(r[ki] ?? '') : '';
            var milli = moved.byProduct[k] ?? BigInt.zero;
            if (oi >= 0 && oi < r.length) milli += _milli(r[oi]) ?? BigInt.zero;
            yield [...r, _fromMilli(milli)];
          }
        });
        products['stock'] = col;
        for (final l in moved.used) {
          decide(l.t, TableRole.history, const {}, reason: 'read_for_stock');
        }
        for (final h in moved.headers) {
          if (!out.decided.containsKey(h.t.name)) decide(h.t, TableRole.history, const {}, reason: 'history');
        }
      }
    }
    for (final (l, _) in lines) {
      if (!out.decided.containsKey(l.t.name)) decide(l.t, TableRole.history, const {}, reason: 'history');
    }
    // A text column wins over a number column of the same kind (unit_name
    // over unit_no, store_name over store_no).
    for (final f in const ['unit', 'branch', 'category']) {
      final c = products[f];
      if (c == null || prod.textual(c) || prod.values(c).isEmpty && !prod.t.columns.any(prod.textual)) continue;
      final head = _words(c).difference(const {'no', 'id', 'code', 'num', 'number', 'رقم'});
      final alt = prod.t.columns.where((x) => x != c && prod.textual(x) && _words(x).intersection(head).isNotEmpty).firstOrNull;
      if (alt != null && !products.containsValue(alt)) products[f] = alt;
    }
    // «current_bal» is no currency.
    if (products['currency'] case final c? when _has(c, const ['current', 'bal', 'balance', 'رصيد'])) products.remove('currency');
    out.decided[prod.t.name] = TableAnalysis(table, TableRole.products, products, by: 'structure');
    if (table != prod.t) built[prod.t] = [table];
  }

  // ── the file's local currency ────────────────────────────────────────
  // A currencies table: one row flagged local / default, and a column
  // that names a DIFFERENT currency on each row («ر.ي», «ر.س», «$») —
  // a column of bare words («ريال» for two of them) does not decide.
  for (final x in live) {
    if (out.decided.containsKey(x.t.name) || x.count > 500 || x.count < 2) continue;
    final flag = x.t.columns.where((c) =>
        _has(c, const ['local', 'default', 'base', 'main', 'primary', 'محلي', 'محليه', 'افتراضي', 'رئيسي', 'اساسي']) &&
        x.values(c).isNotEmpty && x.values(c).every((v) => v == '0' || v == '1') && x.values(c).where((v) => v == '1').length == 1);
    if (flag.isEmpty) continue;
    final rows = <List<String?>>[];
    await for (final r in x.t.rows()) {
      rows.add(r);
    }
    final fi = x.t.columns.indexOf(flag.first);
    String? local;
    var best = 1;
    for (var i = 0; i < x.t.columns.length; i++) {
      final codes = [for (final r in rows) i < r.length ? importCurrency(r[i], null) : null];
      final distinct = codes.whereType<String>().toSet().length;
      final flagged = [for (var k = 0; k < rows.length; k++) if (fi < rows[k].length && _truthy(rows[k][fi])) codes[k]].firstOrNull;
      if (flagged != null && distinct > best && codes.whereType<String>().length == distinct) {
        best = distinct;
        local = flagged;
      }
    }
    if (local != null) {
      out.fileCurrency = local;
      decide(x.t, TableRole.currencies, const {});
      break;
    }
  }

  for (final t in input) {
    final b = built[t];
    if (b != null && b.length == 1 && b.single.name == t.name) {
      out.tables.add(b.single); // the same table with its quantities
      continue;
    }
    out.tables.add(t);
    out.tables.addAll(b ?? const []);
  }
  return out;
}

// ── profiles ───────────────────────────────────────────────────────────

/// What one table is made of: its first rows per column (enough to see
/// keys, names and numbers), its own key and its name column.
class _Profile {
  _Profile(this.t);
  final ImportTable t;
  int count = 0;
  final _cols = <String, List<String>>{};
  static const _sample = 20000;

  Future<void> load() async {
    for (final c in t.columns) {
      _cols[c] = [];
    }
    // The first rows tell what a table is; a huge table is not read to
    // its end here (only a pattern that needs every row reads it all).
    await for (final r in t.rows()) {
      if (count >= _sample) {
        more = true;
        break;
      }
      for (var i = 0; i < t.columns.length && i < r.length; i++) {
        final v = r[i]?.trim();
        if (v != null && v.isNotEmpty) _cols[t.columns[i]]!.add(importKey(v));
      }
      count++;
    }
  }

  /// More rows than were read.
  bool more = false;
  List<String> values(String column) => _cols[column] ?? const [];

  late final String? key = () {
    if (count == 0) return null;
    String? fallback;
    for (final c in t.columns) {
      final v = values(c);
      if (v.length != count || v.toSet().length != v.length) continue;
      if (!v.every((x) => RegExp(r'^-?\d+$').hasMatch(x) || x.length <= 40)) continue;
      if (importIsKey(c) || _has(c, const ['id', 'no', 'code', 'رقم', 'كود'])) return c;
      fallback ??= v.every((x) => RegExp(r'^\d+$').hasMatch(x)) ? c : null;
    }
    return fallback;
  }();

  bool textual(String c) {
    final v = values(c);
    if (v.isEmpty) return false;
    final words = v.where((x) => double.tryParse(x) == null && RegExp(r'\p{L}', unicode: true).hasMatch(x)).length;
    return words / v.length >= .8;
  }

  /// The column that names each row (the most varied text named «name»).
  late final String? nameColumn = () {
    final named = [
      for (final c in t.columns)
        if (textual(c) && _has(c, const ['name', 'title', 'اسم', 'الاسم', 'nom', 'nombre', 'ad', 'isim', 'bezeichnung'])) c,
    ];
    final pool = named.isNotEmpty
        ? named
        : [
            for (final c in t.columns)
              if (textual(c)) c,
          ];
    if (pool.isEmpty) return null;
    pool.sort((a, b) => values(b).toSet().length.compareTo(values(a).toSet().length));
    return pool.first;
  }();

  List<String> numeric() => [
    for (final c in t.columns)
      if (values(c).isNotEmpty && values(c).where((x) => importDecimal(x) != null).length / values(c).length >= .9) c,
  ];

  String? quantityColumn({Set<String> exclude = const {}}) {
    final c = [
      for (final x in numeric())
        if (!exclude.contains(x) && _quantity(x) && !_factor(x)) x,
    ];
    return c.firstOrNull;
  }

  String? get priceColumn => numeric()
      .where((c) => _has(c, const ['price', 'cost', 'total', 'amount', 'سعر', 'تكلفه', 'اجمالي', 'مبلغ', 'prix', 'precio']))
      .firstOrNull;

  String? get unitNameColumn => [
    for (final c in t.columns)
      if (textual(c) && (_words(c).contains('unit') || _words(c).contains('uom') || _has(c, const ['وحده'])) ||
          textual(c) && _words(c).contains('unidad'))
        c,
  ].firstOrNull;

  String? get factorColumn {
    final c = [
      for (final x in numeric())
        if (_factor(x)) x,
    ];
    c.sort((a, b) => values(b).length.compareTo(values(a).length));
    return c.firstOrNull;
  }
}

Set<String> _words(String column) {
  final out = <String>{};
  for (var w in importWords(column).split(' ')) {
    if (w.isEmpty) continue;
    out.add(w);
    for (final pre in const ['وال', 'بال', 'لل', 'ال']) {
      if (w.startsWith(pre) && w.length > pre.length + 2) {
        out.add(w.substring(pre.length));
        break;
      }
    }
  }
  return out;
}

/// The column's title has one of [hints] (a whole word, or inside a word
/// of 4+ letters: «itemclass», «openbal»).
bool _has(String column, List<String> hints) {
  final w = _words(column);
  final joined = importWords(column).replaceAll(' ', '');
  return hints.any((h) {
    final f = importWords(h);
    return w.contains(f) ||
        (f.length >= 4 && joined.contains(f.replaceAll(' ', ''))) ||
        (f.contains(' ') && importWords(column).contains(f));
  });
}

bool _temporary(String name) {
  final w = importWords(name).replaceAll(' ', '');
  return (w.startsWith('temp') && !w.startsWith('templat')) ||
      w.startsWith('tmp') ||
      w.contains('cache') ||
      w == 'androidmetadata' ||
      w.startsWith('sqlite');
}

bool _quote(String name) => _has(name, const ['quot', 'offer', 'proforma', 'estimate', 'price', 'عرض', 'عروض', 'تسعير', 'draft', 'مسوده']);

bool _quantity(String c) =>
    _has(c, const ['qty', 'quantity', 'quant', 'كميه', 'الكميه', 'عدد', 'cantidad', 'quantite', 'miktar', 'menge', 'pieces']);

bool _factor(String c) =>
    _has(c, const ['unitqty', 'unit qty', 'factor', 'conversion', 'معامل', 'ratio', 'contains', 'per unit', 'qty per', 'pack size']);

bool _currentQuantity(String c) =>
    _has(c, const ['current bal', 'currentbal', 'on hand', 'onhand', 'stock', 'qty', 'quantity', 'الكميه', 'الرصيد الحالي', 'المتوفر']) &&
    !_opening(c) &&
    !_has(c, const ['min', 'max', 'reorder', 'limit', 'حد']);

bool _opening(String c) => _has(c, const ['open', 'opening', 'افتتاح', 'begin', 'initial', 'اول المده', 'start']);

bool _truthy(String? v) {
  final s = v?.trim().toLowerCase();
  return s == '1' || s == 'true' || s == 'yes' || s == 'y' || s == 't' || s == 'نعم';
}

BigInt? _milli(String? v) {
  final d = importRound(importDecimal(v), 3)?.value;
  if (d == null) return null;
  final neg = d.startsWith('-');
  final p = (neg ? d.substring(1) : d).split('.');
  final m = BigInt.parse('${p[0]}${(p.length > 1 ? p[1] : '').padRight(3, '0')}');
  return neg ? -m : m;
}

String _fromMilli(BigInt m) {
  final neg = m.isNegative;
  final t = m.abs().toString().padLeft(4, '0');
  final txt = '${t.substring(0, t.length - 3)}.${t.substring(t.length - 3)}'.replaceFirst(RegExp(r'\.?0+$'), '');
  return '${neg ? '-' : ''}${txt.isEmpty ? '0' : txt}';
}

String _fromMinor(int m) {
  final neg = m < 0;
  final t = m.abs().toString().padLeft(3, '0');
  return '${neg ? '-' : ''}${t.substring(0, t.length - 2)}.${t.substring(t.length - 2)}';
}

/// The columns of [c] whose values (almost) all are [keys], best first:
/// the one named like [prefer], then the one filled on most rows. Its own
/// key never counts; nor does a «0» (none), nor a yes/no column.
List<String> _pointers(_Profile c, Set<String> keys, {String? prefer, double min = .95}) {
  final ranked = <(double, String)>[];
  final rows = c.count;
  for (final col in c.t.columns) {
    if (col == c.key) continue;
    final all = c.values(col);
    final v = all.where((x) => x != '0').toList();
    if (v.isEmpty) continue;
    if (keys.length > 2 && all.every((x) => x == '0' || x == '1')) continue;
    final hit = v.where(keys.contains).length / v.length;
    if (hit < min) continue;
    final same = prefer != null && importWords(col) == importWords(prefer);
    final shared = prefer != null && _words(col).intersection(_words(prefer).difference(const {'id', 'no'})).isNotEmpty;
    final filled = rows == 0 ? 0 : v.length / rows;
    ranked.add(((same ? 4 : 0) + (shared ? 2 : 0) + hit + filled + (v.toSet().length > 1 ? .5 : 0), col));
  }
  ranked.sort((a, b) => b.$1.compareTo(a.$1));
  return [for (final r in ranked) r.$2];
}

String? _pointer(_Profile c, Set<String> keys, {String? prefer, double min = .95}) =>
    _pointers(c, keys, prefer: prefer, min: min).firstOrNull;

String _one(String w) => w.endsWith('ies') && w.length > 4
    ? '${w.substring(0, w.length - 3)}y'
    : w.endsWith('es') && w.length > 4 && !w.endsWith('ses')
        ? w.substring(0, w.length - 2)
        : w.endsWith('s') && w.length > 3
            ? w.substring(0, w.length - 1)
            : w;

/// [col] is named after what it points at: the parent's own key name, a
/// word of that key, or the LAST word of the parent table's name — what
/// its rows are («item_id», «main_item_id» → items; «product_id» is not a
/// pointer at «product_units», whose rows are units).
bool _named(String col, _Profile parent) {
  const generic = {'id', 'no', 'code', 'key', 'num', 'number', 'رقم', 'كود', 'main', 'old', 'new', 'tbl', 'table'};
  if (importWords(col) == importWords(parent.key ?? '')) return true;
  final mine = {for (final w in _words(col)) _one(w)}.difference(generic);
  final table = importWords(parent.t.name).split(' ').where((w) => w.isNotEmpty && !generic.contains(w)).toList();
  final theirs = {
    for (final w in _words(parent.key ?? '')) _one(w),
    if (table.isNotEmpty) _one(table.last),
    if (table.isNotEmpty) ..._words(table.last),
  }.difference(generic);
  return mine.intersection(theirs).isNotEmpty;
}

/// The pointer of [c] at [parent] that is named after it.
String? _namedPointer(_Profile c, _Profile parent, {double min = .95}) => _pointers(c, parent.values(parent.key!).toSet(),
        prefer: parent.key, min: min)
    .where((col) => _named(col, parent))
    .firstOrNull;

// ── the kinds of account groups, in the languages most systems use ─────

enum _Kind { customers, suppliers, cash, other }

const _kindWords = <_Kind, List<String>>{
  _Kind.customers: [
    'عملاء',
    'عميل',
    'زبائن',
    'زبون',
    'مدينون',
    'مدينين',
    'ذمم مدينه',
    'customers',
    'customer',
    'clients',
    'client',
    'debtors',
    'debtor',
    'receivable',
    'receivables',
    'accounts receivable',
    'clientes',
    'cliente',
    'clienti',
    'kunden',
    'musteri',
    'musteriler',
    'müşteri',
    'müşteriler',
    'alicilar',
    'مشتریان',
    'pelanggan',
    'ग्राहक',
  ],
  _Kind.suppliers: [
    'موردين',
    'موردون',
    'مورد',
    'مزودين',
    'مزودون',
    'دائنون',
    'دائنين',
    'ذمم دائنه',
    'suppliers',
    'supplier',
    'vendors',
    'vendor',
    'creditors',
    'creditor',
    'payable',
    'payables',
    'accounts payable',
    'proveedores',
    'proveedor',
    'fournisseurs',
    'fournisseur',
    'fornitori',
    'lieferanten',
    'tedarikci',
    'tedarikçi',
    'tedarikciler',
    'saticilar',
    'تامین کنندگان',
    'pemasok',
  ],
  _Kind.cash: [
    'صندوق',
    'صناديق',
    'نقديه',
    'نقد',
    'نقود',
    'خزينه',
    'خزائن',
    'خزنه',
    'كاش',
    'بنك',
    'بنوك',
    'مصرف',
    'مصارف',
    'محفظه',
    'محافظ',
    'cash',
    'petty cash',
    'till',
    'treasury',
    'bank',
    'banks',
    'wallet',
    'wallets',
    'caja',
    'cajas',
    'banco',
    'bancos',
    'caisse',
    'banque',
    'banques',
    'cassa',
    'banca',
    'kasse',
    'kasa',
    'banka',
    'بانک',
    'kas',
  ],
  _Kind.other: [
    'مصاريف',
    'مصروفات',
    'مبيعات',
    'مشتريات',
    'ايرادات',
    'ايراد',
    'تكاليف',
    'موظفين',
    'رواتب',
    'اصول',
    'خصوم',
    'راس المال',
    'حقوق الملكيه',
    'مخزون',
    'ضرائب',
    'expenses',
    'expense',
    'sales',
    'purchases',
    'revenue',
    'revenues',
    'income',
    'costs',
    'employees',
    'salaries',
    'payroll',
    'assets',
    'liabilities',
    'equity',
    'capital',
    'inventory',
    'taxes',
    'tax',
  ],
};

/// Words a GROUP's name is made of (and nothing else): «العملاء»,
/// «الصناديق والبنوك», «Accounts Receivable». A customer's own name
/// («عميل 2», «عميل أودو») is no group.
final Set<String> _groupWords = {
  for (final list in _kindWords.values)
    for (final v in list) ...importWords(v).split(' '),
  'و', 'and', '&', 'y', 'et', 've', 'und', 'e', 'حسابات', 'حساب', 'accounts', 'account', 'group', 'groups', 'مجموعه',
  'مجموعات', 'other', 'others', 'اخرى', 'عام', 'عامه', 'general', 'main', 'رئيسي', 'رئيسيه', 'local', 'محلي', 'محليه',
  'اجل', 'نقدا', 'نقدي', 'cuentas', 'comptes', 'hesaplar', 'trade', 'تجاريه', 'تجاري',
};

bool _pureGroupName(String name) {
  final tokens = importWords(name).split(' ').where((t) => t.isNotEmpty).toList();
  if (tokens.isEmpty) return false;
  bool known(String t) {
    if (_groupWords.contains(t)) return true;
    for (final pre in const ['وال', 'بال', 'لل', 'ال', 'و']) {
      if (t.startsWith(pre) && t.length > pre.length + 1 && known(t.substring(pre.length))) return true;
    }
    return false;
  }

  return tokens.every(known);
}

_Kind? _kindOf(String? name) {
  if (name == null || !_pureGroupName(name)) return null;
  final w = _words(name);
  final full = importWords(name);
  bool hit(String v) {
    final f = importWords(v);
    return f.contains(' ') ? full.contains(f) : w.contains(f);
  }

  // A group's own words decide; «الصناديق والبنوك» is one kind. A name
  // with two sides («العملاء والموردين») or another kind's word too («cash
  // sales») is not one side: never imported as one.
  final found = {
    for (final e in _kindWords.entries)
      if (e.value.any(hit)) e.key,
  };
  if (found.isEmpty) return null;
  if (found.length == 1) return found.single;
  return _Kind.other;
}

/// The groups of a chart's accounts: account key → kind.
class _Groups {
  _Groups(this.table, this.byAccount, this.groupNames);
  final _Profile? table;
  final Map<String, _Kind> byAccount;

  /// kind → the group names it came from (shown in the table's title).
  final Map<_Kind, Set<String>> groupNames;
}

Future<_Groups?> _accountGroups(_Profile chart, List<_Profile> all) async {
  final key = chart.key!;
  _Groups? best;
  var bestHits = 0;
  // A groups table: a column of the accounts points at it.
  for (final g in all) {
    if (g == chart || g.key == null || g.count > 5000 || g.count >= chart.count) continue;
    final gKeys = g.values(g.key!).toSet();
    for (final col in _pointers(chart, gKeys, min: .9).where((c) => _named(c, g)).take(4)) {
      // The group's name column: the one that says the most kinds.
      String? nameCol;
      var named = 0;
      for (final c in g.t.columns.where(g.textual)) {
        final n = g.values(c).where((v) => (_kindOf(v) ?? _Kind.other) != _Kind.other).length;
        if (n > named) {
          named = n;
          nameCol = c;
        }
      }
      if (nameCol == null) continue;
      final kinds = <String, _Kind>{}, names = <String, String>{};
      final ki = g.t.columns.indexOf(g.key!), ni = g.t.columns.indexOf(nameCol);
      await for (final r in g.t.rows()) {
        final k = ki < r.length ? importKey(r[ki] ?? '') : '';
        final n = ni < r.length ? r[ni]?.trim() : null;
        final kind = _kindOf(n);
        if (kind != null && kind != _Kind.other) {
          kinds[k] = kind;
          names[k] = n!;
        }
      }
      final ai = chart.t.columns.indexOf(key), ci = chart.t.columns.indexOf(col);
      final by = <String, _Kind>{};
      final groupNames = <_Kind, Set<String>>{};
      await for (final r in chart.t.rows()) {
        final a = ai < r.length ? importKey(r[ai] ?? '') : '';
        final gk = ci < r.length ? importKey(r[ci] ?? '') : '';
        final kind = kinds[gk];
        if (kind == null || a.isEmpty) continue;
        by[a] = kind;
        (groupNames[kind] ??= {}).add(names[gk]!);
      }
      if (by.length > bestHits) {
        bestHits = by.length;
        best = _Groups(g, by, groupNames);
      }
    }
  }
  // A tree: a column of the accounts points at another account (its
  // parent); a group is the nearest parent whose name says its kind.
  final keys = chart.values(key).toSet();
  for (final col in chart.t.columns) {
    if (col == key || !_has(col, const ['parent', 'father', 'main', 'رئيسي', 'اب', 'الاب', 'up', 'master', 'tree'])) continue;
    final v = chart.values(col).where((x) => x != '0').toList();
    if (v.isEmpty || v.where(keys.contains).length / v.length < .95) continue;
    final parent = <String, String>{}, name = <String, String>{};
    final ai = chart.t.columns.indexOf(key), pi = chart.t.columns.indexOf(col), ni = chart.t.columns.indexOf(chart.nameColumn!);
    await for (final r in chart.t.rows()) {
      final a = ai < r.length ? importKey(r[ai] ?? '') : '';
      if (a.isEmpty) continue;
      final pk = pi < r.length ? importKey(r[pi] ?? '') : '';
      if (pk.isNotEmpty && pk != '0' && pk != a) parent[a] = pk;
      name[a] = ni < r.length ? (r[ni] ?? '').trim() : '';
    }
    final parents = parent.values.toSet();
    final by = <String, _Kind>{};
    final groupNames = <_Kind, Set<String>>{};
    for (final a in name.keys) {
      if (parents.contains(a)) continue; // a group itself, not an account
      var up = parent[a];
      for (var depth = 0; up != null && depth < 30; depth++) {
        final kind = _kindOf(name[up]);
        if (kind != null) {
          if (kind != _Kind.other) {
            by[a] = kind;
            (groupNames[kind] ??= {}).add(name[up]!);
          }
          break;
        }
        up = parent[up];
      }
    }
    if (by.length > bestHits) {
      bestHits = by.length;
      best = _Groups(chart, by, groupNames);
    }
  }
  return bestHits == 0 ? null : best;
}

// ── the journal: every debit and credit of each account ─────────────────

class _Journal {
  _Journal(this.table, this.debit, this.credit, this.opening, this.currencies);
  final _Profile table;
  final Map<String, int> debit, credit;

  /// Accounts whose opening balance is a journal entry already.
  final Set<String> opening;

  /// Accounts whose entries are in more than one currency.
  final Map<String, Set<String>> currencies;
}

bool _debitSide(String c) {
  final w = _words(c);
  return _has(c, const ['debit', 'مدين', 'عليه', 'debe', 'debit amount', 'borc', 'soll']) ||
      w.containsAll(const ['on', 'him']) ||
      w.length == 1 && w.single == 'dr';
}

bool _creditSide(String c) {
  final w = _words(c);
  return (_has(c, const ['credit', 'دائن', 'haber', 'alacak', 'haben']) && !_has(c, const ['limit', 'حد', 'max'])) ||
      w.containsAll(const ['for', 'him']) ||
      w.length == 1 && (w.single == 'cr' || w.single == 'له');
}

Future<_Journal?> _journal(_Profile chart, List<_Profile> all, Map<String, TableAnalysis> decided) async {
  final keys = chart.values(chart.key!).toSet();
  _Journal? best;
  var bestRows = 0;
  for (final j in all) {
    if (j == chart || decided.containsKey(j.t.name)) continue;
    final col = _namedPointer(j, chart);
    if (col == null) continue;
    final nums = j.numeric();
    final d = nums.where(_debitSide).firstOrNull, c = nums.where(_creditSide).firstOrNull;
    if (d == null || c == null) continue;
    final ai = j.t.columns.indexOf(col), di = j.t.columns.indexOf(d), ci = j.t.columns.indexOf(c);
    final gone = [
      for (var i = 0; i < j.t.columns.length; i++)
        if (_has(j.t.columns[i], const ['deleted', 'cancel', 'cancelled', 'canceled', 'void', 'voided', 'ملغي', 'محذوف', 'ملغاه'])) i,
    ];
    final cur = j.t.columns.indexWhere(
      (x) =>
          _has(x, const ['currency', 'money', 'عمله', 'cur']) && importIsKey(x) ||
          _has(x, const ['money no', 'currency id', 'cur id', 'رقم العمله']),
    );
    final text = [
      for (var i = 0; i < j.t.columns.length; i++)
        if (j.textual(j.t.columns[i])) i,
    ];
    final debit = <String, int>{}, credit = <String, int>{}, opening = <String>{}, currencies = <String, Set<String>>{};
    var rows = 0;
    await for (final r in j.t.rows()) {
      if (gone.any((i) => i < r.length && _truthy(r[i]))) continue;
      final a = ai < r.length ? importKey(r[ai] ?? '') : '';
      if (!keys.contains(a)) continue;
      int amount(int i) => i < r.length ? importMinor(importRound(importDecimal(r[i]), 2)?.value) ?? 0 : 0;
      debit[a] = (debit[a] ?? 0) + amount(di);
      credit[a] = (credit[a] ?? 0) + amount(ci);
      if (text.any((i) => i < r.length && _has(r[i] ?? '', const ['افتتاحي', 'افتتاحيه', 'opening', 'apertura', 'ouverture', 'acilis']))) {
        opening.add(a);
      }
      if (cur >= 0 && cur < r.length) (currencies[a] ??= {}).add(importKey(r[cur] ?? ''));
      rows++;
    }
    if (rows > bestRows) {
      bestRows = rows;
      best = _Journal(j, debit, credit, opening, currencies);
    }
  }
  return best;
}

// ── the accounts, split by kind ─────────────────────────────────────────

typedef _Built = ({ImportTable table, TableRole role, Map<String, String> mapping});

Future<List<_Built>> _splitAccounts(_Profile chart, _Groups groups, _Journal? journal) async {
  final t = chart.t;
  final ki = t.columns.indexOf(chart.key!), ni = t.columns.indexOf(chart.nameColumn!);
  final phones = [
    for (var i = 0; i < t.columns.length; i++)
      if (_has(t.columns[i], const ['phone', 'mobile', 'tel', 'جوال', 'هاتف', 'موبايل', 'telefono', 'telephone', 'cell', 'whatsapp'])) i,
  ];
  int col(bool Function(String) f) => t.columns.indexWhere(f);
  final openI = col((c) => _opening(c) && chart.numeric().contains(c));
  final currentI = col(
    (c) =>
        chart.numeric().contains(c) &&
        _has(c, const ['current bal', 'currentbal', 'balance', 'الرصيد', 'رصيد', 'saldo', 'bakiye']) &&
        !_opening(c),
  );
  final flagD = col((c) => _debitSide(c) && chart.values(c).every((v) => v == '0' || v == '1'));
  final flagC = col((c) => _creditSide(c) && chart.values(c).every((v) => v == '0' || v == '1'));
  final rows = <_Kind, List<List<String?>>>{};
  await for (final r in t.rows()) {
    final a = ki < r.length ? importKey(r[ki] ?? '') : '';
    final kind = groups.byAccount[a];
    if (kind == null) continue;
    String? at(int i) => i < 0 || i >= r.length ? null : r[i]?.trim();
    int minor(int i) => importMinor(importRound(importDecimal(at(i)), 2)?.value) ?? 0;
    // The account's own side: a customer, a cash box or a bank owes / holds
    // what is debited to it; a supplier is owed what is credited.
    final natural = kind == _Kind.suppliers ? -1 : 1;
    var net = 0; // debit − credit
    var known = true;
    if (journal != null) {
      net = (journal.debit[a] ?? 0) - (journal.credit[a] ?? 0);
      if ((journal.currencies[a]?.length ?? 0) > 1) known = false;
    } else if (currentI >= 0 && minor(currentI) != 0) {
      net = minor(currentI) * natural;
    }
    if (openI >= 0 && !(journal?.opening.contains(a) ?? false) && (journal != null || currentI < 0 || minor(currentI) == 0)) {
      final o = minor(openI);
      final side = flagD >= 0 && _truthy(at(flagD)) && !(flagC >= 0 && _truthy(at(flagC)))
          ? 1
          : flagC >= 0 && _truthy(at(flagC)) && !(flagD >= 0 && _truthy(at(flagD)))
          ? -1
          : natural;
      net += o * side;
    }
    final phone = phones.map(at).where((p) => p != null && p.replaceAll(RegExp(r'\D'), '').length >= 6).firstOrNull;
    // Several currencies in one account are not added together.
    final debit = !known ? 'عملات متعددة' : _fromMinor(net > 0 ? net : 0);
    final credit = !known ? 'عملات متعددة' : _fromMinor(net < 0 ? -net : 0);
    (rows[kind] ??= []).add(switch (kind) {
      _Kind.cash => [a, at(ni), !known ? 'عملات متعددة' : _fromMinor(net)],
      _ => [a, at(ni), phone, debit, credit],
    });
  }
  final out = <_Built>[];
  for (final kind in const [_Kind.customers, _Kind.suppliers, _Kind.cash]) {
    final list = rows[kind];
    if (list == null || list.isEmpty) continue;
    final title = '${t.name} · ${(groups.groupNames[kind] ?? const {}).join('، ')}';
    final cash = kind == _Kind.cash;
    final columns = cash ? const ['الرقم', 'الاسم', 'الرصيد'] : const ['الرقم', 'الاسم', 'الجوال', 'مدين', 'دائن'];
    out.add((
      table: ImportTable(title, columns, () => Stream.fromIterable(list)),
      role: switch (kind) {
        _Kind.customers => TableRole.customers,
        _Kind.suppliers => TableRole.suppliers,
        _ => TableRole.accounts,
      },
      mapping: cash ? {'name': 'الاسم', 'balance': 'الرصيد'} : {'name': 'الاسم', 'phone': 'الجوال', 'debit': 'مدين', 'credit': 'دائن'},
    ));
  }
  return out;
}

// ── quantities from the invoice lines ───────────────────────────────────

enum _Way { inward, outward }

const _inWords = [
  'شراء',
  'مشتريات',
  'مشترى',
  'purchase',
  'purchases',
  'buy',
  'bought',
  'receipt',
  'received',
  'وارد',
  'استلام',
  'ادخال',
  'compra',
  'compras',
  'achat',
  'achats',
  'alis',
  'alış',
  'einkauf',
  'grn',
  'خريد',
];
const _outWords = [
  'بيع',
  'مبيعات',
  'مبيع',
  'sale',
  'sales',
  'sal',
  'sell',
  'sold',
  'صادر',
  'صرف',
  'issue',
  'venta',
  'ventas',
  'vente',
  'ventes',
  'satis',
  'satış',
  'verkauf',
  'فروش',
];
const _returnWords = ['مرتجع', 'مردود', 'return', 'returns', 'devolucion', 'retour', 'iade', 'refund'];

_Way? _wayOf(String text) {
  final w = _words(text);
  final i = _inWords.any((x) => w.contains(importWords(x))), o = _outWords.any((x) => w.contains(importWords(x)));
  if (i == o) return null;
  final back = _returnWords.any((x) => w.contains(importWords(x)));
  final way = i ? _Way.inward : _Way.outward;
  return back ? (way == _Way.inward ? _Way.outward : _Way.inward) : way;
}

class _Moved {
  final byProduct = <String, BigInt>{};
  final used = <_Profile>[];

  /// The documents (invoice headers) the lines belong to.
  final headers = <_Profile>{};
}

Future<_Moved?> _stockFromLines(_Profile prod, String key, List<(_Profile, String)> lines, List<_Profile> all) async {
  final moved = _Moved();
  for (final (l, col) in lines) {
    final qty = l.quantityColumn(exclude: {col});
    if (qty == null) continue;
    final factor = l.factorColumn;
    // The line's own flags (is_purchase / is_sale…), or its type in words.
    final flags = <int, _Way>{
      for (var i = 0; i < l.t.columns.length; i++)
        if (l.values(l.t.columns[i]).every((v) => v == '0' || v == '1') && l.values(l.t.columns[i]).isNotEmpty)
          if (_wayOf(l.t.columns[i]) case final w?) i: w,
    };
    final typeText = [
      for (var i = 0; i < l.t.columns.length; i++)
        if (l.textual(l.t.columns[i]) &&
            l.values(l.t.columns[i]).where((v) => _wayOf(v) != null).length >= l.values(l.t.columns[i]).length * .8)
          i,
    ];
    // …or the type of its document (header table).
    final header = <String, _Way>{};
    var hi = -1;
    for (final h in all) {
      if (h == l || h == prod || h.key == null || hi >= 0) continue;
      // A document type column: (nearly) every row says buy or sell.
      final typeCols = [
        for (final c in h.t.columns)
          if (h.textual(c) && h.values(c).isNotEmpty && h.values(c).where((v) => _wayOf(v) != null).length >= h.values(c).length * .8) c,
      ];
      if (typeCols.isEmpty) continue;
      final p = _pointer(l, h.values(h.key!).toSet(), prefer: h.key);
      if (p == null || p == col) continue;
      hi = l.t.columns.indexOf(p);
      moved.headers.add(h);
      final k = h.t.columns.indexOf(h.key!), ti = h.t.columns.indexOf(typeCols.first);
      await for (final r in h.t.rows()) {
        final way = ti < r.length ? _wayOf(r[ti] ?? '') : null;
        if (way != null && k < r.length) header[importKey(r[k] ?? '')] = way;
      }
    }
    if (flags.isEmpty && typeText.isEmpty && header.isEmpty) continue;
    final gone = [
      for (var i = 0; i < l.t.columns.length; i++)
        if (_has(l.t.columns[i], const ['deleted', 'cancel', 'cancelled', 'canceled', 'void', 'ملغي', 'محذوف'])) i,
    ];
    final pi = l.t.columns.indexOf(col), qi = l.t.columns.indexOf(qty), fi = factor == null ? -1 : l.t.columns.indexOf(factor);
    final sums = <String, BigInt>{};
    var rows = 0, unknown = 0;
    await for (final r in l.t.rows()) {
      if (gone.any((i) => i < r.length && _truthy(r[i]))) continue;
      rows++;
      String? at(int i) => i < 0 || i >= r.length ? null : r[i];
      _Way? way;
      for (final e in flags.entries) {
        if (_truthy(at(e.key))) {
          if (way != null && way != e.value) {
            way = null;
            break;
          }
          way = e.value;
        }
      }
      for (final i in typeText) {
        way ??= _wayOf(at(i) ?? '');
      }
      if (way == null && hi >= 0) way = header[importKey(at(hi) ?? '')];
      final q = _milli(at(qi));
      if (way == null || q == null) {
        unknown++;
        continue;
      }
      final f = fi < 0 ? null : importDecimal(at(fi));
      var base = q;
      if (f != null && f != '0' && f != '1') {
        final fm = _milli(f)!;
        base = (q * fm) ~/ BigInt.from(1000);
      }
      final k = importKey(at(pi) ?? '');
      sums[k] = (sums[k] ?? BigInt.zero) + (way == _Way.inward ? base : -base);
    }
    // A table whose lines cannot all be told in or out is not used: a
    // quantity built on a guess is worse than none.
    if (rows == 0 || unknown > rows * .02) continue;
    for (final e in sums.entries) {
      moved.byProduct[e.key] = (moved.byProduct[e.key] ?? BigInt.zero) + e.value;
    }
    moved.used.add(l);
  }
  return moved.used.isEmpty ? null : moved;
}
