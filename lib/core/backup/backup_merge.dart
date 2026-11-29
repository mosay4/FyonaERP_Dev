import 'dart:convert';
import 'dart:io';

import '../../features/core_business/data/local_directory/directory_database.dart';
import '../../features/core_business/data/local_directory/directory_pilot.dart';
import '../../features/core_business/data/local_directory/directory_scope.dart';

/// «Add only what is missing» from a FYONA Business backup into an account
/// that already has data (owner, 29-11).
///
/// Nothing here deletes or changes a record that exists. A record is the
/// same record on every device by its fixed id (the keys the device sync
/// uses), so:
///
/// * same id, same content → already here (skipped);
/// * same id, different content → changed since the backup (review; the
///   live record is kept);
/// * id not here, but a record of the same kind with the same name is →
///   possibly the same thing entered again (review, never added);
/// * id not here and nothing similar → missing (would be added).
///
/// Only customers and suppliers are ever written ([applyParties]): they
/// carry no amount of their own, so adding one cannot change a balance.
/// Products (their stock), invoices, debts, payments, accounts and stock
/// movements are compared and shown, never written: adding them changes
/// balances and stock, and an invoice entered again after a reset gets a
/// new id, so it cannot be told from a missing one with certainty. That
/// part waits for the owner's decision.
class BackupMerge {
  BackupMerge._();

  /// The same account's other branches, with [a]'s rights.
  static DirectoryAccess Function(String branchId) scopesLike(DirectoryAccess a) => (b) => DirectoryAccess(
        workspace: a.workspace,
        branchId: b,
        readable: {for (final k in DirectoryPartyKind.values) if (a.canRead(k)) k},
        writable: {for (final k in DirectoryPartyKind.values) if (a.canCreate(k)) k},
        financialCutover: a.financialCutover,
        member: a.member,
      );

  /// What is compared, in the order it is shown.
  static const categories = <MergeCategory>[
    MergeCategory('customers', 'directory_parties', kind: 'customer', name: 'name', writable: true),
    MergeCategory('suppliers', 'directory_parties', kind: 'supplier', name: 'name', writable: true),
    MergeCategory('products', 'business_commerce_products', name: 'name'),
    MergeCategory('accounts', 'business_local_accounts'),
    MergeCategory('invoices', 'business_commerce_invoices'),
    MergeCategory('debts', 'business_local_debts'),
    MergeCategory('payments', 'business_commerce_invoice_payments'),
    MergeCategory('stock', 'business_commerce_stock_movements'),
    MergeCategory('returns', 'business_commerce_returns'),
  ];

  /// Compares the backup [copy] (a verified, rebuilt ledger of the same
  /// account) with [live], branch by branch. Read-only on both.
  static Future<MergePlan> preview({
    required DirectoryPilotStore copy,
    required DirectoryPilotStore live,
    required DirectoryAccess Function(String branchId) scopeOf,
    required Iterable<String> branches,
  }) async {
    final out = <String, Map<String, MergeCount>>{};
    final missing = <String, List<Map<String, Object?>>>{};
    for (final b in branches) {
      final s = scopeOf(b);
      final counts = <String, MergeCount>{};
      final rowsCache = <String, (List<Map<String, Object?>>, List<Map<String, Object?>>)>{};
      for (final c in categories) {
        final pair = rowsCache[c.table] ??= (
          await copy.withSync(s, (db) => db.syncRowsOf(c.table, b)),
          await live.withSync(s, (db) => db.syncRowsOf(c.table, b)),
        );
        final key = BusinessSyncEngine.syncKeyOf(c.table)!;
        String idOf(Map<String, Object?> r) => jsonEncode([for (final k in key) r[k]]);
        bool mine(Map<String, Object?> r) => c.kind == null || r['kind'] == c.kind;
        final here = {for (final r in pair.$2.where(mine)) idOf(r): r};
        final names = c.name == null
            ? const <String>{}
            : {for (final r in pair.$2.where(mine)) _fold('${r[c.name] ?? ''}')};
        final deleted = c.table == 'directory_parties'
            ? {
                for (final r in await live.withSync(s, (db) => db.syncRowsOf('business_deleted_directory_parties', b)))
                  if (r['kind'] == c.kind) '${r['party_id']}',
              }
            : const <String>{};
        final n = MergeCount();
        for (final r in pair.$1.where(mine)) {
          final live = here[idOf(r)];
          if (live != null) {
            if (_same(live, r)) {
              n.present++;
            } else {
              n.changed++;
            }
          } else if (deleted.contains('${r['id']}')) {
            n.deletedHere++;
          } else if (c.name != null && names.contains(_fold('${r[c.name] ?? ''}'))) {
            n.similar++;
          } else {
            n.missing++;
            if (c.writable) (missing['$b/${c.key}'] ??= []).add(r);
          }
        }
        counts[c.key] = n;
      }
      out[b] = counts;
    }
    return MergePlan(out, missing);
  }

  /// Adds the missing customers and suppliers of [plan] with their own ids
  /// (through the app's own path, so they reach the account's other
  /// devices like any new customer). Re-running adds nothing twice: a
  /// record already here is skipped. Returns how many were added.
  static Future<int> applyParties({
    required MergePlan plan,
    required DirectoryPilotStore live,
    required DirectoryAccess Function(String branchId) scopeOf,
    required bool Function() allowed,
  }) async {
    var added = 0;
    for (final MapEntry(key: where, value: rows) in plan.missing.entries) {
      final branch = where.split('/').first;
      final s = scopeOf(branch);
      for (final r in rows) {
        final kind = DirectoryPartyKind.values.byName('${r['kind']}');
        final id = '${r['id']}';
        if (await live.withSync(s, (db) => db.syncRowsOf('directory_parties', branch))
            .then((all) => all.any((x) => x['kind'] == r['kind'] && x['id'] == id))) {
          continue;
        }
        await live.add(s, kind,
            name: '${r['name']}', phone: r['phone'] as String?, id: id, stillAllowed: allowed);
        added++;
      }
    }
    return added;
  }

  static String _fold(String name) => name.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  static bool _same(Map<String, Object?> a, Map<String, Object?> b) {
    for (final k in {...a.keys, ...b.keys}) {
      // When and where a row was written is not its content (a customer
      // added back by the merge gets this device's time).
      if (k == 'rowid' || k == 'origin' || k.endsWith('_us')) continue;
      if ('${a[k]}' != '${b[k]}') return false;
    }
    return true;
  }

  /// The merge copy is a temporary file: never left behind.
  static Future<void> discard(String path) async {
    final f = File(path);
    if (await f.exists()) await f.delete();
  }
}

/// One kind of record compared by the merge.
class MergeCategory {
  const MergeCategory(this.key, this.table, {this.kind, this.name, this.writable = false});
  final String key;
  final String table;
  final String? kind;

  /// Column compared to catch the same thing entered again (new id).
  final String? name;

  /// Whether the merge may add it (customers and suppliers only).
  final bool writable;
}

/// How the records of one kind in the backup stand against this account.
class MergeCount {
  int missing = 0;
  int present = 0;
  int changed = 0;
  int similar = 0;
  int deletedHere = 0;

  int get review => changed + similar;
  int get total => missing + present + changed + similar + deletedHere;
}

class MergePlan {
  MergePlan(this.branches, this.missing);

  /// branch id → category key → counts.
  final Map<String, Map<String, MergeCount>> branches;

  /// 'branch/category' → the backup's rows that may be added (customers and
  /// suppliers only).
  final Map<String, List<Map<String, Object?>>> missing;

  MergeCount total(String category) {
    final t = MergeCount();
    for (final b in branches.values) {
      final n = b[category];
      if (n == null) continue;
      t
        ..missing += n.missing
        ..present += n.present
        ..changed += n.changed
        ..similar += n.similar
        ..deletedHere += n.deletedHere;
    }
    return t;
  }

  int get addable => missing.values.fold(0, (a, r) => a + r.length);

  /// Financial records in the backup that are not here (shown, not added).
  int get financialMissing => [
        for (final c in BackupMerge.categories)
          if (!c.writable) total(c.key).missing,
      ].fold(0, (a, b) => a + b);
}
