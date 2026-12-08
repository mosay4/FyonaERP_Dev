part of 'directory_database.dart';

const _partyShares = 'business_local_party_shares';

/// Owner 07-12: the link STATE (pending/accepted/rejected) of each party,
/// synced to every device of the business — an employee saw «غير مرتبط» for
/// a customer the owner had linked. Never the opaque key: that stays on the
/// owner's devices only.
const _partyLinkStates = 'business_party_link_states';

Future<void> _createPartyLinkStates(DatabaseExecutor db) => db.execute('''
  CREATE TABLE IF NOT EXISTS $_partyLinkStates (
    branch_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    party_id TEXT NOT NULL,
    status TEXT NOT NULL,
    updated_us INTEGER NOT NULL,
    link_id TEXT,
    PRIMARY KEY (branch_id, kind, party_id)
  )
''').then((_) => _addPartyLinkId(db));

/// Owner 08-12: an employee with the chat permission saw no chat for a linked
/// customer — only the state was synced, not the conversation. The link id
/// (the conversation, never the opaque sharing key) now travels with it.
Future<void> _addPartyLinkId(DatabaseExecutor db) async {
  final cols = {
    for (final c in await db.rawQuery('PRAGMA table_info($_partyLinkStates)')) c['name'],
  };
  if (!cols.contains('link_id')) {
    await db.execute('ALTER TABLE $_partyLinkStates ADD COLUMN link_id TEXT');
  }
}

Future<void> _createBusinessPartyShares(DatabaseExecutor db) => db.execute('''
  CREATE TABLE $_partyShares (
    branch_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    party_id TEXT NOT NULL,
    party_key TEXT NOT NULL UNIQUE,
    status_json TEXT,
    snapshot_hash TEXT,
    PRIMARY KEY (branch_id, kind, party_id),
    FOREIGN KEY (branch_id, kind, party_id)
      REFERENCES ${DirectoryDatabase._table} (branch_id, kind, id)
  )
''');

extension BusinessPartyShares on BusinessLedger {
  Future<String> trackShare(
    BusinessLedgerAccess access,
    DirectoryPartyReference party,
  ) {
    final branch = _branch(access, BusinessLedgerAction.sharePartyDebt);
    party.requireScope(access.directory, write: true);
    return _directory._transaction((txn) async {
      if (await _syncFrozen(txn, branch)) {
        throw const DirectoryAccessDenied();
      }
      await _directory._scopedParty(
        txn,
        access.directory,
        party.kind,
        party.id,
      );
      final key = const Uuid().v4();
      await txn.insert(_partyShares, {
        'branch_id': branch,
        'kind': party.kind.name,
        'party_id': party.id,
        'party_key': key,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      final rows = await txn.query(
        _partyShares,
        columns: ['party_key'],
        where: 'branch_id = ? AND kind = ? AND party_id = ?',
        whereArgs: [branch, party.kind.name, party.id],
      );
      return rows.single['party_key'] as String;
    }, exclusive: true);
  }

  Future<List<Map<String, Object?>>> trackedShares(
    BusinessLedgerAccess access, {
    DirectoryPartyReference? party,
    bool forTransport = false,
  }) {
    final branch = _branch(access, BusinessLedgerAction.sharePartyDebt);
    party?.requireScope(access.directory);
    return _directory._read((db) async {
      if (forTransport && await _syncFrozen(db, branch)) return [];
      return db.rawQuery(
        '''
      SELECT s.*, d.deleted_us
      FROM $_partyShares s LEFT JOIN ${DirectoryDatabase._deleted} d
        ON d.branch_id = s.branch_id AND d.kind = s.kind AND d.party_id = s.party_id
      WHERE s.branch_id = ?
      ${party == null ? '' : 'AND s.kind = ? AND s.party_id = ?'}
      ORDER BY s.kind, s.party_id
    ''',
        [branch, ?party?.kind.name, ?party?.id],
      );
    });
  }

  Future<bool> saveShareStatus(
    BusinessLedgerAccess access,
    String opaqueKey,
    Map<String, dynamic> status,
    String? snapshotHash,
  ) async {
    final branch = _branch(access, BusinessLedgerAction.sharePartyDebt);
    final json = jsonEncode(status);
    final changed = await _directory._transaction((db) async {
      final n = await db.rawUpdate(
        '''
      UPDATE $_partyShares SET status_json = ?, snapshot_hash = ?
      WHERE branch_id = ? AND party_key = ?
        AND (status_json IS NOT ? OR snapshot_hash IS NOT ?)
    ''',
        [json, snapshotHash, branch, opaqueKey, json, snapshotHash],
      );
      final state = '${status['status'] ?? ''}';
      final linkId = state == 'accepted' && '${status['id'] ?? ''}'.isNotEmpty
          ? '${status['id']}'
          : null;
      if (state.isNotEmpty) {
        final row = (await db.query(
          _partyShares,
          columns: ['kind', 'party_id'],
          where: 'branch_id = ? AND party_key = ?',
          whereArgs: [branch, opaqueKey],
        )).singleOrNull;
        if (row != null) {
          final known = (await db.query(
            _partyLinkStates,
            columns: ['status', 'link_id'],
            where: 'branch_id = ? AND kind = ? AND party_id = ?',
            whereArgs: [branch, row['kind'], row['party_id']],
          )).singleOrNull;
          if (known?['status'] != state || known?['link_id'] != linkId) {
            await db.insert(
              _partyLinkStates,
              {
                'branch_id': branch,
                'kind': row['kind'],
                'party_id': row['party_id'],
                'status': state,
                'link_id': linkId,
                'updated_us': DateTime.now().toUtc().microsecondsSinceEpoch,
              },
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }
      }
      return n;
    });
    return changed > 0;
  }

  /// The synced link state of [party] (any device of the business, the
  /// employee's too). Null when never shared.
  Future<String?> partyLinkState(
    BusinessLedgerAccess access,
    DirectoryPartyReference party,
  ) async => (await partyLink(access, party))?['status'] as String?;

  /// State and conversation id ({status, link_id}) of [party].
  Future<Map<String, Object?>?> partyLink(
    BusinessLedgerAccess access,
    DirectoryPartyReference party,
  ) {
    party.requireScope(access.directory);
    return _directory._read((db) async => (await db.query(
          _partyLinkStates,
          columns: ['status', 'link_id'],
          where: 'branch_id = ? AND kind = ? AND party_id = ?',
          whereArgs: [party.scope.branchId, party.kind.name, party.id],
        )).singleOrNull);
  }
}

/// What the linked customer/supplier sees inside each shared operation (owner
/// 07-12: a shared debt opened «with no details at all» — no product, no
/// quantity, no unit price, no total — and new sections never reached the
/// other side). Read under the same debt grant as [BusinessLedger.debts].
extension BusinessPartyShareDetails on BusinessLedger {
  Future<Map<String, Object?>> sharedDetails(
    BusinessLedgerAccess access,
    DirectoryPartyReference party,
    List<String> operationIds,
  ) {
    final branch = _branch(access, BusinessLedgerAction.readDebt);
    _partyScope(access, party);
    return _directory._transaction((txn) async {
      await _directory._scopedParty(
        txn,
        access.directory,
        party.kind,
        party.id,
      );
      final ids = operationIds.toSet();
      final lines = <String, List<Map<String, Object?>>>{};
      final payments = <String, List<Map<String, Object?>>>{};
      final commerce = await txn.rawQuery(
        '''
        SELECT l.invoice_id, l.id, l.description, l.unit_name, l.quantity_micro,
          l.unit_minor, l.total_minor
        FROM $_commerceLines l JOIN $_commerceInvoices i
          ON i.branch_id = l.branch_id AND i.id = l.invoice_id
        WHERE l.branch_id = ? AND i.party_kind = ? AND i.party_id = ?
          AND i.deleted_us IS NULL AND i.status NOT IN ('draft','cancelled')
        ORDER BY l.rowid
        ''',
        [branch, party.kind.name, party.id],
      );
      for (final l in commerce) {
        final invoice = l['invoice_id'] as String;
        if (!ids.contains(invoice)) continue;
        (lines[invoice] ??= []).add({
          'name': l['description'],
          if ((l['unit_name'] as String?)?.isNotEmpty == true)
            'unit': l['unit_name'],
          'qty': commerceMicroDecimal(l['quantity_micro'] as int),
          'unit_minor': l['unit_minor'],
          'total_minor': l['total_minor'],
        });
      }
      final commercePaid = await txn.rawQuery(
        '''
        SELECT p.invoice_id, p.method, p.date, p.payment_currency,
          p.original_minor, p.applied_minor
        FROM $_commercePayments p JOIN $_commerceInvoices i
          ON i.branch_id = p.branch_id AND i.id = p.invoice_id
        WHERE p.branch_id = ? AND i.party_kind = ? AND i.party_id = ?
          AND i.deleted_us IS NULL
        ORDER BY p.date, p.created_us, p.id
        ''',
        [branch, party.kind.name, party.id],
      );
      for (final p in commercePaid) {
        final invoice = p['invoice_id'] as String;
        if (!ids.contains(invoice)) continue;
        (payments[invoice] ??= []).add({
          'method': p['method'],
          'date': p['date'],
          'currency': p['payment_currency'],
          'amount_minor': p['original_minor'],
        });
      }
      final opening = await txn.rawQuery(
        '''
        SELECT id, opening_quantity, opening_unit_minor, total_minor
        FROM ${BusinessLedger._debts}
        WHERE branch_id = ? AND kind = ? AND party_id = ? AND cancelled_us IS NULL
        ''',
        [branch, party.kind.name, party.id],
      );
      for (final d in opening) {
        final id = d['id'] as String;
        if (!ids.contains(id)) continue;
        lines[id] = [
          {
            'name': 'رصيد افتتاحي',
            'qty': d['opening_quantity'],
            'unit_minor': d['opening_unit_minor'] ?? d['total_minor'],
            'total_minor': d['total_minor'],
          },
        ];
      }
      final openingPaid = await txn.rawQuery(
        '''
        SELECT invoice_id, method, date, payment_currency, original_minor
        FROM business_local_payment_parts
        WHERE branch_id = ?
        ORDER BY date, rowid
        ''',
        [branch],
      );
      for (final p in openingPaid) {
        final invoice = p['invoice_id'] as String;
        if (!ids.contains(invoice) || !lines.containsKey(invoice)) continue;
        (payments[invoice] ??= []).add({
          'method': p['method'],
          'date': p['date'],
          'currency': p['payment_currency'],
          'amount_minor': p['original_minor'],
        });
      }
      final groups = await txn.rawQuery(
        '''
        SELECT id, name FROM ${DirectoryDatabase._groupTable}
        WHERE branch_id = ? AND kind = ? AND party_id = ?
        ORDER BY created_us DESC, id
        ''',
        [branch, party.kind.name, party.id],
      );
      return {'lines': lines, 'payments': payments, 'groups': groups};
    });
  }
}
