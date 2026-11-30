part of 'directory_database.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Restoring a FYONA backup into a branch that already has records (owner,
// 30-11): «the missing only, nothing doubled, also when restored twice».
//
// A record is the same record on every device and in every backup by its
// fixed id. A branch of the backup is compared with the same branch here:
//
// * nothing in the backup is missing here → nothing is written;
// * this branch has nothing the backup lacks → the backup is this branch at a
//   later moment: the missing records are added and the records that moved on
//   take the backup's values (the branch becomes exactly the backup);
// * both sides have records the other lacks → the missing records are added,
//   the records here keep their own values, and every balance that both
//   sides moved (an account, a debt, an invoice, a stock quantity, a lot) is
//   this branch's balance plus the movements that were missing — nothing is
//   counted twice. Before any balance is touched, the part of it that its
//   movements do not explain must be the same on both sides (it is their
//   common past); if it is not, or the two sides changed the same document
//   differently, the branch is refused whole and nothing is written.
//
// Everything of one branch is one transaction, and one ordinary operation
// for the account's other devices. A second restore of the same backup
// finds nothing missing.
// ─────────────────────────────────────────────────────────────────────────────

/// Why a branch could not take the backup on top of its own records.
enum BusinessRestoreMergeProblem {
  /// The same document was changed differently here and in the backup.
  changedOnBothSides,

  /// A balance moved on both sides in a way its movements do not explain.
  balanceUnexplained,

  /// Adding the missing movements would take stock, cash or a debt past
  /// what is allowed (below zero, paid more than owed).
  wouldCrossLimit,

  /// The backup has a bank/cash account that was opened again here.
  sameAccountTwice,

  /// A record of the backup cannot be stored beside the records here.
  conflict,
}

final class BusinessRestoreMergeRefused implements Exception {
  const BusinessRestoreMergeRefused(this.problem, [this.table]);
  final BusinessRestoreMergeProblem problem;
  final String? table;
  @override
  String toString() => 'BusinessRestoreMergeRefused(${problem.name}${table == null ? '' : ', $table'})';
}

/// What a restore on top of existing records did to one branch.
/// [mode]: `present` (nothing was missing), `ahead` (the backup was this
/// branch later on) or `merged` (both sides had their own records).
typedef BusinessRestoreMerge = ({String mode, int added, int updated});

/// Live relay state of the shared cash box: never brought into a branch in
/// use (a waiting withdrawal of the backup must not be published again).
const _mergeSkipTables = {
  BusinessCashSync._accounts,
  BusinessCashSync._queue,
  BusinessCashSync._decisions,
  BusinessCashSync._conflictReads,
  _cashSuspended,
};

/// Records with a name or settings of their own: when both sides changed
/// one, the record here is kept (never a reason to refuse).
const _mergeEntityTables = {
  DirectoryDatabase._table,
  'directory_fixtures',
  DirectoryDatabase._groupTable,
  DirectoryDatabase._deleted,
  BusinessLedger._commands,
  'business_ledger_policy',
  BusinessLedger._accounts,
  'business_cutover_archives',
  'business_cutover_rows',
  _bankProjections,
  _openingProjectionReceipts,
  _commerceReceipts,
  _commerceBranches,
  _commerceProducts,
  _commerceUnits,
  _commerceBarcodes,
  _commercePrices,
  _commerceStock,
  ..._inventoryCatalogTables,
  _partyShares,
  _employeeGrants,
};

/// Settings of a product: brought only with a product that is itself
/// missing here (a product here keeps its own units, prices and barcodes).
const _mergeProductChildren = {
  _commerceUnits: 'product_id',
  _commerceBarcodes: 'product_id',
  _commercePrices: 'product_id',
  _commerceCategoryLinks: 'id',
};

/// A row is the same row by these columns where the primary key is local
/// to one file or one device's first write.
const _mergeKeys = <String, List<String>>{
  BusinessLedger._legs: ['branch_id', 'command_id', 'account_id'],
  _commerceStock: ['branch_id', 'product_id'],
  _commerceBalances: ['branch_id', 'invoice_id'],
};

/// Local to one file or shown per device: not part of a row's content.
const _mergeLocalColumns = <String, Set<String>>{
  BusinessLedger._legs: {'sequence', 'balance_minor'},
  _commerceStock: {'id'},
  _commerceBalances: {'id'},
};

/// Follows the paid amount (set again when a payment is added).
const _mergeDerivedStatus = {
  _commerceInvoices: {'cancelled', 'draft'},
  _commerceBalances: {'cancelled'},
};

/// A balance and the movements that move it: `balance = common past + Σ`.
typedef _MergeBalance = ({
  String table,
  String column,
  String key,
  List<({String table, String key, String amount})> movements,
});

// Stock is kept in thousandths, a movement in millionths, rounded half to
// even exactly as the sale and the purchase round it.
const _mergeMilli = '''
  (CASE WHEN m.quantity_micro < 0 THEN -1 ELSE 1 END) * (abs(m.quantity_micro) / 1000 +
    (CASE WHEN (abs(m.quantity_micro) % 1000) * 2 > 1000
            OR ((abs(m.quantity_micro) % 1000) * 2 = 1000 AND (abs(m.quantity_micro) / 1000) % 2 = 1)
          THEN 1 ELSE 0 END))
''';

const List<_MergeBalance> _mergeBalances = [
  (
    table: BusinessLedger._accounts,
    column: 'balance_minor',
    key: 'id',
    movements: [(table: BusinessLedger._legs, key: 'account_id', amount: 'm.delta_minor')],
  ),
  (
    table: BusinessLedger._debts,
    column: 'paid_minor',
    key: 'id',
    movements: [
      (table: BusinessLedger._parts, key: 'invoice_id', amount: 'm.applied_minor'),
      (table: 'business_imported_opening_payments', key: 'invoice_id', amount: 'm.applied_minor'),
    ],
  ),
  (
    table: _commerceStock,
    column: 'quantity_milli',
    key: 'product_id',
    movements: [(table: _commerceMovements, key: 'product_id', amount: _mergeMilli)],
  ),
  (
    table: _commerceLots,
    column: 'remaining_micro',
    key: 'id',
    movements: [
      (table: _commerceConsumptions, key: 'lot_id', amount: '-(m.quantity_micro - m.restored_micro)'),
    ],
  ),
  // No movement of its own: equal on both sides or the branch is refused.
  (table: _commerceConsumptions, column: 'restored_micro', key: 'id', movements: []),
  (
    table: _commerceInvoices,
    column: 'paid_minor',
    key: 'id',
    movements: [(table: _commercePayments, key: 'invoice_id', amount: 'm.applied_minor')],
  ),
  (
    table: _commerceInvoices,
    column: 'balance_minor',
    key: 'id',
    movements: [(table: _commercePayments, key: 'invoice_id', amount: '-m.applied_minor')],
  ),
  (
    table: _commerceBalances,
    column: 'paid_minor',
    key: 'invoice_id',
    movements: [(table: _commercePayments, key: 'invoice_id', amount: 'm.applied_minor')],
  ),
  (
    table: _employeeDebts,
    column: 'remaining_minor',
    key: 'debt_id',
    movements: [(table: _employeeDebtLegs, key: 'debt_id', amount: '-m.delta_minor')],
  ),
];

Set<String> _mergeBalanceColumns(String table) => {
      for (final b in _mergeBalances)
        if (b.table == table) b.column,
    };

/// One table of the backup against the same table here.
final class _MergeTable {
  _MergeTable(this.name, this.columns, this.keys, this.content);
  final String name;

  /// Columns both sides have, in this database's order.
  final List<String> columns;
  final List<String> keys;

  /// What makes two rows with the same key different.
  final List<String> content;

  /// `a` (backup) is the same row as `l` (here).
  String get same => keys.map((k) => 'a."$k" = l."$k"').join(' AND ');
  String differs(Iterable<String> columns) => columns.map((c) => 'a."$c" IS NOT l."$c"').join(' OR ');
}

extension BusinessRestoreMergeLedger on BusinessLedger {
  /// Brings what [source] (a branch archive of the same account, made with
  /// [code]) has and this branch lacks. See the note at the top of the file.
  Future<BusinessRestoreMerge> mergeBackup(
    BusinessLedgerAccess access, {
    required File source,
    required BusinessBackupCode code,
    required bool Function() allowed,
    int maxBytes = businessBackupMaxBytes,
  }) async {
    final branch = _branch(access, BusinessLedgerAction.manageBackup);
    _requireBackupAccess(access, allowed);
    final length = await source.length();
    if (length <= 0) throw _badBackup;
    if (length > maxBytes) throw const BusinessBackupRejected(BusinessBackupProblem.tooLarge);
    final op = const Uuid().v4();
    var made = false;
    BusinessRestoreMergeRefused? refused;
    late final BusinessRestoreMerge result;
    try {
      result = await _withArchive(_directory, source, code, restore: true, (db) async {
        await _checkCipherArchive(db);
        return db.transaction((txn) async {
          _requireBackupAccess(access, allowed);
          await _requireMainSchema(txn);
          final (version, tables) = await _requireArchiveSchema(txn);
          final manifest = await _readBackupManifest(txn, access.directory, null, version, tables);
          final counts = manifest['counts'] as Map;
          for (final table in tables) {
            if (await _archiveCount(txn, '$_archive.$table') != counts[table] ||
                (await txn.rawQuery('SELECT 1 FROM $_archive.$table WHERE branch_id IS NOT ? LIMIT 1', [branch]))
                    .isNotEmpty) {
              throw _badBackup;
            }
          }
          await _directory._syncBegin(txn, op);
          await txn.execute('PRAGMA defer_foreign_keys = ON');
          try {
            final r = await _mergeArchive(txn, branch, tables);
            if ((await txn.rawQuery('PRAGMA main.foreign_key_check')).isNotEmpty) {
              throw const BusinessRestoreMergeRefused(BusinessRestoreMergeProblem.conflict);
            }
            made = await _directory._syncSeal(txn, op);
            _requireBackupAccess(access, allowed);
            return r;
          } on DatabaseException catch (e) {
            // A unique number or a limit of the stored rows refused it: the
            // whole branch is left as it was (the transaction is undone).
            refused = BusinessRestoreMergeRefused(
              '$e'.contains('CHECK') ? BusinessRestoreMergeProblem.wouldCrossLimit : BusinessRestoreMergeProblem.conflict,
            );
            rethrow;
          }
        }, exclusive: true);
      });
    } on BusinessBackupRejected {
      if (refused != null) throw refused!;
      rethrow;
    }
    if (made) businessSyncLocalWrites.add(op);
    return result;
  }

  Future<BusinessRestoreMerge> _mergeArchive(Transaction txn, String branch, List<String> archived) async {
    final tables = <_MergeTable>[];
    for (final name in archived) {
      if (_mergeSkipTables.contains(name)) continue;
      final inArchive = (await _columns(txn, _archive, name)).toSet();
      final info = await txn.rawQuery('PRAGMA main.table_info("$name")');
      final columns = [
        for (final c in info)
          if (inArchive.contains(c['name'])) c['name'] as String,
      ];
      final primary = [
        for (final c in [...info]..sort((x, y) => (x['pk'] as int).compareTo(y['pk'] as int)))
          if ((c['pk'] as int) > 0) c['name'] as String,
      ];
      final keys = _mergeKeys[name] ?? primary;
      if (keys.isEmpty || !columns.toSet().containsAll(keys)) throw _badBackup;
      final local = _mergeLocalColumns[name] ?? const <String>{};
      tables.add(_MergeTable(name, columns, keys, [
        for (final c in columns)
          if (!keys.contains(c) && !local.contains(c)) c,
      ]));
    }

    Future<int> count(String sql, [List<Object?> args = const []]) async =>
        ((await txn.rawQuery(sql, args)).single.values.single as num).toInt();
    Future<int> missingHere(_MergeTable t) => count(
        'SELECT COUNT(*) FROM $_archive."${t.name}" a WHERE NOT EXISTS (SELECT 1 FROM main."${t.name}" l WHERE ${t.same})');
    String keyList(_MergeTable t) => t.keys.map((k) => '"$k"').join(', ');

    var onlyBackup = 0, onlyHere = 0;
    for (final t in tables) {
      onlyBackup += await missingHere(t);
      onlyHere += await count(
          'SELECT COUNT(*) FROM (SELECT ${keyList(t)} FROM main."${t.name}" WHERE branch_id = ? '
          'EXCEPT SELECT ${keyList(t)} FROM $_archive."${t.name}")',
          [branch]);
    }
    if (onlyBackup == 0) return (mode: 'present', added: 0, updated: 0);

    final lastLeg = await count('SELECT COALESCE(MAX(sequence), 0) FROM main.${BusinessLedger._legs}');
    Future<int> changes() => count('SELECT changes()');

    /// Adds the backup's rows of [t] that are not here ([where]: only those).
    Future<int> addMissing(_MergeTable t, {String? where, bool tolerant = false}) async {
      final legs = t.name == BusinessLedger._legs;
      final columns = [
        for (final c in t.columns)
          if (!(legs && c == 'sequence')) c,
      ];
      final fields = columns.map((c) => '"$c"').join(', ');
      await txn.execute('''
        INSERT ${tolerant ? 'OR IGNORE ' : ''}INTO main."${t.name}" ($fields)
        SELECT ${columns.map((c) => 'a."$c"').join(', ')} FROM $_archive."${t.name}" a
        WHERE NOT EXISTS (SELECT 1 FROM main."${t.name}" l WHERE ${t.same})
          ${where == null ? '' : 'AND ($where)'}
        ORDER BY ${legs ? 'a.sequence' : 'a.rowid'}
      ''');
      return changes();
    }

    /// A statement line shows its account's balance after it, on this device.
    Future<void> lineBalances() => txn.execute('''
      UPDATE main.${BusinessLedger._legs} AS g SET balance_minor =
        (SELECT x.balance_minor FROM main.${BusinessLedger._accounts} x
          WHERE x.branch_id = g.branch_id AND x.id = g.account_id)
        - COALESCE((SELECT SUM(n.delta_minor) FROM main.${BusinessLedger._legs} n
          WHERE n.branch_id = g.branch_id AND n.account_id = g.account_id AND n.sequence > g.sequence), 0)
      WHERE g.branch_id = ? AND g.sequence > ?
    ''', [branch, lastLeg]);

    var added = 0, updated = 0;

    if (onlyHere == 0) {
      // The backup is this branch at a later moment: become exactly it.
      for (final t in tables) {
        if (t.content.isNotEmpty) {
          final set = t.content.map((c) => '"$c"').join(', ');
          await txn.execute('''
            UPDATE main."${t.name}" AS l SET ($set) =
              (SELECT ${t.content.map((c) => 'a."$c"').join(', ')} FROM $_archive."${t.name}" a WHERE ${t.same})
            WHERE l.branch_id = ? AND EXISTS
              (SELECT 1 FROM $_archive."${t.name}" a WHERE ${t.same} AND (${t.differs(t.content)}))
          ''', [branch]);
          updated += await changes();
        }
        added += await addMissing(t);
      }
      await lineBalances();
      for (final t in tables) {
        final left = await missingHere(t) +
            (t.content.isEmpty
                ? 0
                : await count('SELECT COUNT(*) FROM $_archive."${t.name}" a CROSS JOIN main."${t.name}" l '
                    'ON ${t.same} WHERE ${t.differs(t.content)}'));
        if (left != 0) throw BusinessRestoreMergeRefused(BusinessRestoreMergeProblem.conflict, t.name);
      }
      return (mode: 'ahead', added: added, updated: updated);
    }

    // ── both sides have their own records ─────────────────────────────────
    // 1. A document changed differently on the two sides cannot be merged.
    for (final t in tables) {
      if (_mergeEntityTables.contains(t.name)) continue;
      final balances = _mergeBalanceColumns(t.name);
      final status = _mergeDerivedStatus[t.name];
      final content = [
        for (final c in t.content)
          if (!balances.contains(c) && !(status != null && c == 'status')) c,
      ];
      final closed = status == null ? null : status.map((s) => "'$s'").join(', ');
      final unlike = [
        if (content.isNotEmpty) t.differs(content),
        if (closed != null) '(a.status IS NOT l.status AND (a.status IN ($closed) OR l.status IN ($closed)))',
      ];
      if (unlike.isEmpty) continue;
      final n = await count('SELECT COUNT(*) FROM $_archive."${t.name}" a CROSS JOIN main."${t.name}" l '
          'ON ${t.same} WHERE ${unlike.join(' OR ')}');
      if (n != 0) throw BusinessRestoreMergeRefused(BusinessRestoreMergeProblem.changedOnBothSides, t.name);
    }

    // 2. Every balance both sides hold, from this branch's own value and
    //    the movements that are missing here (read before anything is added).
    final byName = {for (final t in tables) t.name: t};
    final moves = <({_MergeBalance balance, Object? key, int value})>[];
    for (final b in _mergeBalances) {
      final t = byName[b.table];
      if (t == null) continue;
      Future<Map<Object?, int>> sums(String schema, String table, String key, String amount, {bool missing = false}) async {
        final m = byName[table];
        if (m == null) return const {};
        final rows = await txn.rawQuery('''
          SELECT m."$key" AS k, COALESCE(SUM($amount), 0) AS s FROM $schema."$table" m
          WHERE m.branch_id = ?
            ${missing ? 'AND NOT EXISTS (SELECT 1 FROM main."$table" l WHERE ${m.keys.map((c) => 'm."$c" = l."$c"').join(' AND ')})' : ''}
          GROUP BY m."$key"
        ''', [branch]);
        return {for (final r in rows) r['k']: (r['s'] as num).toInt()};
      }

      final here = <Object?, int>{}, there = <Object?, int>{}, missing = <Object?, int>{};
      void into(Map<Object?, int> total, Map<Object?, int> part) =>
          part.forEach((k, v) => total[k] = (total[k] ?? 0) + v);
      for (final m in b.movements) {
        into(here, await sums('main', m.table, m.key, m.amount));
        into(there, await sums(_archive, m.table, m.key, m.amount));
        into(missing, await sums(_archive, m.table, m.key, m.amount, missing: true));
      }
      final both = await txn.rawQuery(
          'SELECT l."${b.key}" AS k, l."${b.column}" AS mine, a."${b.column}" AS theirs '
          'FROM $_archive."${b.table}" a CROSS JOIN main."${b.table}" l ON ${t.same}');
      for (final row in both) {
        final k = row['k'];
        final mine = (row['mine'] as num).toInt(), theirs = (row['theirs'] as num).toInt();
        final add = missing[k] ?? 0;
        if (mine == theirs && add == 0) continue;
        if (mine - (here[k] ?? 0) != theirs - (there[k] ?? 0)) {
          throw BusinessRestoreMergeRefused(BusinessRestoreMergeProblem.balanceUnexplained, b.table);
        }
        if (add != 0) moves.add((balance: b, key: k, value: mine + add));
      }
    }

    // 3. The missing records.
    await txn.execute('DROP TABLE IF EXISTS temp._bk_merge_products');
    await txn.execute(
        'CREATE TEMP TABLE _bk_merge_products AS SELECT id FROM main.$_commerceProducts WHERE branch_id = ?', [branch]);
    final newAccounts = {
      for (final r in await txn.rawQuery(
          'SELECT a.id FROM $_archive.${BusinessLedger._accounts} a WHERE NOT EXISTS '
          '(SELECT 1 FROM main.${BusinessLedger._accounts} l WHERE l.branch_id = a.branch_id AND l.id = a.id)'))
        r['id'],
    };
    for (final t in tables) {
      // Removed in the backup, still in use here: stays.
      if (t.name == DirectoryDatabase._deleted) continue;
      final child = _mergeProductChildren[t.name];
      added += await addMissing(t,
          where: child == null ? null : 'NOT EXISTS (SELECT 1 FROM temp._bk_merge_products p WHERE p.id = a."$child")',
          tolerant: _mergeEntityTables.contains(t.name));
    }
    await txn.execute('DROP TABLE temp._bk_merge_products');

    // 4. The balances, then what follows them.
    final paid = <Object?>{};
    for (final m in moves) {
      await txn.rawUpdate(
          'UPDATE main."${m.balance.table}" SET "${m.balance.column}" = ? WHERE branch_id = ? AND "${m.balance.key}" = ?',
          [m.value, branch, m.key]);
      updated++;
      if (m.balance.table == _commerceInvoices) paid.add(m.key);
    }
    for (final id in paid) {
      await txn.rawUpdate('''
        UPDATE main.$_commerceInvoices SET status = CASE WHEN balance_minor = 0 THEN 'paid'
          WHEN paid_minor > 0 THEN 'partially_paid' ELSE 'confirmed' END
        WHERE branch_id = ? AND id = ? AND status NOT IN ('cancelled', 'draft')
      ''', [branch, id]);
      await txn.rawUpdate('''
        UPDATE main.$_commerceBalances SET status = CASE
          WHEN (SELECT i.balance_minor FROM main.$_commerceInvoices i
                 WHERE i.branch_id = $_commerceBalances.branch_id AND i.id = $_commerceBalances.invoice_id) = 0 THEN 'paid'
          WHEN paid_minor > 0 THEN 'partial' ELSE 'open' END
        WHERE branch_id = ? AND invoice_id = ? AND status != 'cancelled'
      ''', [branch, id]);
    }
    await lineBalances();

    // 5. Nothing may end past its limit, and no account may exist twice.
    for (final m in moves) {
      final row = (await txn.rawQuery(
          'SELECT * FROM main."${m.balance.table}" WHERE branch_id = ? AND "${m.balance.key}" = ?', [branch, m.key])).single;
      for (final floor in _syncFloors) {
        if (floor.table == m.balance.table && floor.column == m.balance.column && await floor.crossed(txn, row)) {
          throw BusinessRestoreMergeRefused(BusinessRestoreMergeProblem.wouldCrossLimit, m.balance.table);
        }
      }
    }
    if (newAccounts.isNotEmpty) {
      final slots = <String, List<Object?>>{};
      for (final a in await txn.query(BusinessLedger._accounts,
          columns: ['id', 'bank_name', 'currency', 'account_type'],
          where: 'branch_id = ? AND closed_us IS NULL',
          whereArgs: [branch])) {
        final name = a['bank_name'] as String;
        final type = _isLedgerCash(name) ? _shownCashType(a['account_type'] as String) : a['account_type'] as String;
        (slots['${_slotKey(name)}|${a['currency']}|$type'] ??= []).add(a['id']);
      }
      if (slots.values.any((ids) => ids.length > 1 && ids.any(newAccounts.contains))) {
        throw const BusinessRestoreMergeRefused(BusinessRestoreMergeProblem.sameAccountTwice, BusinessLedger._accounts);
      }
    }
    // Every record of the backup that belongs here is here now.
    for (final t in tables) {
      if (_mergeEntityTables.contains(t.name)) continue;
      if (await missingHere(t) != 0) throw BusinessRestoreMergeRefused(BusinessRestoreMergeProblem.conflict, t.name);
    }
    return (mode: 'merged', added: added, updated: updated);
  }
}
