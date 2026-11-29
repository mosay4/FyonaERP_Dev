part of 'directory_database.dart';

// ─────────────────────────────────────────────────────────────────────────────
// «Add only what is missing» from a FYONA backup into an account that already
// has data (owner, 29-11).
//
// Records are matched by their fixed ids. Nothing here ever changes or
// deletes a record of this device. What is added goes through the ledger's
// single write path, so it travels to the other devices as an ordinary
// operation and is never applied twice (the same id is skipped next time,
// also after an interrupted run).
//
// Safe to add, when no record here looks like the same thing under another id:
//   customers, suppliers, products (their units, prices, barcodes, category).
// Only compared and shown, never written automatically (money and stock):
//   invoices, payments, returns, debts, bank/cash movements, stock movements.
//   Adding those needs the operation history replayed with its floors (stock,
//   cash, debts) and a person's review where the same sale may have been
//   entered again by hand after a reset — under a new id it cannot be told
//   apart from a different sale with certainty.
// ─────────────────────────────────────────────────────────────────────────────

/// One part of the comparison (e.g. customers): already here, to be added,
/// and needing a person's review (looks like a record here under another id).
final class BusinessMergeCount {
  int present = 0;
  int add = 0;
  int review = 0;

  /// In the backup, removed here afterwards: left removed.
  int deletedHere = 0;
  int get missing => add + review;
}

/// A record not added because something here looks like it.
typedef BusinessMergeReview = ({String section, String id, String name, String reason});

/// The comparison of one branch of a backup with the same branch here.
final class BusinessMergePlan {
  BusinessMergePlan(this.branchId);
  final String branchId;

  /// customers · suppliers · products (added) · invoices · payments ·
  /// returns · debts · bank · stock (compared only).
  final Map<String, BusinessMergeCount> sections = {
    for (final s in businessMergeSections) s: BusinessMergeCount(),
  };
  final List<BusinessMergeReview> review = [];

  /// Products to be added that hold stock in the backup: added with no
  /// quantity (stock is a money matter: it comes with its movements).
  int stockNotAdded = 0;

  /// Rows to insert, by table, in insertion order (parents first).
  final Map<String, List<Map<String, Object?>>> rows = {};

  int get toAdd => [for (final s in businessMergeSafe) sections[s]!.add].fold(0, (a, b) => a + b);
  int get financialMissing =>
      [for (final s in businessMergeFinancial) sections[s]!.missing].fold(0, (a, b) => a + b);
  int get reviewCount => review.length;
}

const businessMergeSafe = ['customers', 'suppliers', 'products'];
const businessMergeFinancial = ['invoices', 'payments', 'returns', 'debts', 'bank', 'stock'];
const businessMergeSections = [...businessMergeSafe, ...businessMergeFinancial];

/// Money and stock records compared by id (never written by the merge).
const Map<String, String> _mergeFinancialTables = {
  'business_commerce_invoices': 'invoices',
  'business_commerce_invoice_payments': 'payments',
  'business_commerce_returns': 'returns',
  'business_local_debts': 'debts',
  'business_ledger_commands': 'bank',
  'business_commerce_stock_movements': 'stock',
};

/// What the merge reads of one branch (rows by table).
const List<String> _mergeReadTables = [
  'directory_parties',
  'business_deleted_directory_parties',
  'business_commerce_catalogue',
  'business_commerce_categories',
  'business_commerce_category_links',
  'business_commerce_products',
  'business_commerce_units',
  'business_commerce_prices',
  'business_commerce_barcodes',
  'business_commerce_stock',
];

/// Insertion order of what the merge adds (parents before children).
const List<String> _mergeWriteOrder = [
  'business_commerce_catalogue',
  'business_commerce_categories',
  'directory_parties',
  'business_commerce_products',
  'business_commerce_units',
  'business_commerce_prices',
  'business_commerce_barcodes',
  'business_commerce_category_links',
];

String _mergeFold(Object? s) => '${s ?? ''}'.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
String _mergeDigits(Object? s) => '${s ?? ''}'.replaceAll(RegExp(r'\D'), '');

extension BusinessMerge on DirectoryDatabase {
  /// The rows of [branchId] the merge compares (read only).
  Future<Map<String, List<Map<String, Object?>>>> mergeRead(String branchId) => _read((db) async {
        final out = <String, List<Map<String, Object?>>>{};
        final tables = {
          for (final r in await db.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table'")) '${r['name']}',
        };
        for (final t in [..._mergeReadTables, ..._mergeFinancialTables.keys]) {
          if (!tables.contains(t)) {
            out[t] = const [];
            continue;
          }
          final financial = _mergeFinancialTables.containsKey(t);
          out[t] = [
            for (final r in await db.rawQuery(
                financial ? 'SELECT id FROM "$t" WHERE branch_id = ?' : 'SELECT * FROM "$t" WHERE branch_id = ?',
                [branchId]))
              Map<String, Object?>.of(r),
          ];
        }
        return out;
      });

  /// Every customer/supplier here, any branch («kind:id»).
  Future<Set<String>> mergePartyKeys() => _read((db) async => {
        for (final r in await db.rawQuery('SELECT kind, id FROM directory_parties')) '${r['kind']}:${r['id']}',
      });

  /// Adds the plan's rows that are still missing here, in one write (all or
  /// nothing) that travels to the other devices like any other change.
  /// Returns how many rows were added. [allowed] is checked right before.
  Future<int> mergeAdd(BusinessMergePlan plan, {required bool Function() allowed}) async {
    if (plan.rows.values.every((r) => r.isEmpty)) return 0;
    return _transaction((txn) async {
      if (!allowed()) throw const DirectoryAccessDenied();
      var added = 0;
      for (final table in _mergeWriteOrder) {
        final rows = plan.rows[table];
        if (rows == null || rows.isEmpty) continue;
        final columns = {for (final c in await txn.rawQuery('PRAGMA table_info("$table")')) '${c['name']}'};
        for (final row in rows) {
          final values = {
            for (final MapEntry(:key, :value) in row.entries)
              if (columns.contains(key)) key: value,
          };
          // Never over anything here: an existing key is left as it is.
          await txn.insert(table, values, conflictAlgorithm: ConflictAlgorithm.ignore);
          final n = await txn.rawQuery('SELECT changes() AS n');
          if (((n.first['n'] as num?) ?? 0) > 0) added++;
        }
      }
      return added;
    }, exclusive: true);
  }
}

/// Compares one branch of the backup ([copy]) with the same branch here
/// ([live]); [liveParties]: every customer/supplier id here (a party id is
/// unique in the whole ledger). Pure: no database is touched.
BusinessMergePlan planBusinessMerge(
  String branchId,
  Map<String, List<Map<String, Object?>>> copy,
  Map<String, List<Map<String, Object?>>> live, {
  required Set<String> liveParties,
}) {
  final plan = BusinessMergePlan(branchId);
  List<Map<String, Object?>> rowsOf(Map<String, List<Map<String, Object?>>> m, String t) => m[t] ?? const [];
  void add(String table, Map<String, Object?> row) => (plan.rows[table] ??= []).add(row);

  // ── customers and suppliers ──────────────────────────────────────────────
  final deletedHere = {
    for (final d in rowsOf(live, 'business_deleted_directory_parties')) '${d['kind']}:${d['party_id']}',
  };
  final liveNames = {
    for (final p in rowsOf(live, 'directory_parties')) '${p['kind']}:${_mergeFold(p['folded_name'] ?? p['name'])}',
  };
  final livePhones = {
    for (final p in rowsOf(live, 'directory_parties'))
      if (_mergeDigits(p['phone']).length >= 6) '${p['kind']}:${_mergeDigits(p['phone'])}',
  };
  for (final p in rowsOf(copy, 'directory_parties')) {
    final kind = '${p['kind']}';
    final section = kind == 'supplier' ? 'suppliers' : 'customers';
    final c = plan.sections[section]!;
    final key = '$kind:${p['id']}';
    if (liveParties.contains(key)) {
      c.present++;
    } else if (deletedHere.contains(key)) {
      c.deletedHere++;
    } else if (liveNames.contains('$kind:${_mergeFold(p['folded_name'] ?? p['name'])}')) {
      c.review++;
      plan.review.add((section: section, id: '${p['id']}', name: '${p['name']}', reason: 'same_name'));
    } else if (_mergeDigits(p['phone']).length >= 6 && livePhones.contains('$kind:${_mergeDigits(p['phone'])}')) {
      c.review++;
      plan.review.add((section: section, id: '${p['id']}', name: '${p['name']}', reason: 'same_phone'));
    } else {
      c.add++;
      add('directory_parties', p);
    }
  }

  // ── products (with their units, prices, barcodes and category) ──────────
  final liveProducts = {for (final p in rowsOf(live, 'business_commerce_products')) '${p['id']}'};
  final liveProductNames = {
    for (final p in rowsOf(live, 'business_commerce_products'))
      if (p['deleted_us'] == null) _mergeFold(p['name']),
  };
  final liveBarcodes = {
    for (final b in rowsOf(live, 'business_commerce_barcodes')) _mergeFold(b['barcode']),
    for (final p in rowsOf(live, 'business_commerce_products'))
      if (_mergeFold(p['barcode']).isNotEmpty) _mergeFold(p['barcode']),
  };
  final copyStock = {
    for (final s in rowsOf(copy, 'business_commerce_stock')) '${s['product_id']}': (s['quantity_milli'] as num?) ?? 0,
  };
  final adding = <String>{};
  final c = plan.sections['products']!;
  for (final p in rowsOf(copy, 'business_commerce_products')) {
    final id = '${p['id']}';
    if (liveProducts.contains(id)) {
      c.present++;
      continue;
    }
    if (p['deleted_us'] != null) continue; // removed in the backup itself
    final codes = {
      if (_mergeFold(p['barcode']).isNotEmpty) _mergeFold(p['barcode']),
      for (final b in rowsOf(copy, 'business_commerce_barcodes'))
        if ('${b['product_id']}' == id) _mergeFold(b['barcode']),
    };
    final String? why = liveProductNames.contains(_mergeFold(p['name']))
        ? 'same_name'
        : codes.any(liveBarcodes.contains)
            ? 'same_barcode'
            : null;
    if (why != null) {
      c.review++;
      plan.review.add((section: 'products', id: id, name: '${p['name']}', reason: why));
      continue;
    }
    c.add++;
    adding.add(id);
    add('business_commerce_products', p);
    if ((copyStock[id] ?? 0) > 0) plan.stockNotAdded++;
  }
  if (adding.isNotEmpty) {
    for (final t in ['business_commerce_units', 'business_commerce_prices', 'business_commerce_barcodes']) {
      for (final r in rowsOf(copy, t)) {
        if (adding.contains('${r['product_id']}')) add(t, r);
      }
    }
    // The category comes along when it is not here under another id.
    final liveCategories = {for (final k in rowsOf(live, 'business_commerce_categories')) '${k['id']}'};
    final liveCategoryNames = {for (final k in rowsOf(live, 'business_commerce_categories')) _mergeFold(k['name'])};
    final copyCategories = {for (final k in rowsOf(copy, 'business_commerce_categories')) '${k['id']}': k};
    final newCategories = <String>{};
    for (final l in rowsOf(copy, 'business_commerce_category_links')) {
      if (!adding.contains('${l['id']}')) continue;
      final cat = '${l['category_id']}';
      if (liveCategories.contains(cat)) {
        add('business_commerce_category_links', l);
      } else if (copyCategories[cat] case final k? when !liveCategoryNames.contains(_mergeFold(k['name']))) {
        if (newCategories.add(cat)) add('business_commerce_categories', k);
        add('business_commerce_category_links', l);
      }
    }
    if (newCategories.isNotEmpty && rowsOf(live, 'business_commerce_catalogue').isEmpty) {
      for (final k in rowsOf(copy, 'business_commerce_catalogue')) {
        add('business_commerce_catalogue', k);
      }
    }
  }

  // ── money and stock: compared, never written ─────────────────────────────
  for (final MapEntry(key: table, value: section) in _mergeFinancialTables.entries) {
    final here = {for (final r in rowsOf(live, table)) '${r['id']}'};
    final s = plan.sections[section]!;
    for (final r in rowsOf(copy, table)) {
      if (here.contains('${r['id']}')) {
        s.present++;
      } else {
        s.review++;
      }
    }
  }
  return plan;
}
