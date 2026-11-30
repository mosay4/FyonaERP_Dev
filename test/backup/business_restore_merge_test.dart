// Restoring a whole Business backup into branches that already have records
// (owner, 30-11): from any branch, the missing only, nothing doubled, also
// when restored twice. Everything here is made by the app's own operations.
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/backup/backup_bridges.dart';
import 'package:fyona_flutter/core/backup/backup_crypto.dart';
import 'package:fyona_flutter/core/backup/backup_worker.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/core_business/data/local_commerce/local_commerce_api.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_party.dart';
import 'package:uuid/uuid.dart';

import '../support/directory_test_keys.dart';

String _id() => const Uuid().v4();
const _entitled = {
  'status': 'active', 'business_setup_completed': true,
  'sections': {'business': {'active': true, 'end_date': '2999-01-01T00:00:00.000'}},
};

/// One phone of the account: its own ledger file and key.
class _Phone {
  _Phone(this.workspace, this.branches);
  final DirectoryWorkspace workspace;
  final List<DirectoryAccess> branches;
  late final Directory root;
  late final FixtureDirectoryKeys keys;
  late final DirectoryPilotStore store;
  final client = ApiClient(dio: Dio());

  Future<void> open() async {
    root = await Directory.systemTemp.createTemp('fyona-merge-');
    keys = FixtureDirectoryKeys();
    store = DirectoryPilotStore(root: () async => root, keys: keys);
    for (final b in branches) {
      await store.remember(b, _entitled);
    }
  }

  Future<void> close() async {
    await store.close();
    await root.delete(recursive: true);
  }

  BusinessLedgerAccess grant(DirectoryAccess s) => BusinessLedgerAccess(s, BusinessLedgerAction.values.toSet());
  LocalInventoryApi inventory(DirectoryAccess s) => LocalInventoryApi(client, LocalCommerceBridge(store, () => s, (_) => true));
  LocalSalesApi sales(DirectoryAccess s) => LocalSalesApi(client, LocalCommerceBridge(store, () => s, (_) => true));

  Future<String> account(DirectoryAccess s, String name, int openingMinor) async {
    final g = grant(s);
    final id = _id();
    await store.withLedger(g, () => s, (l) => l.createAccount(g, commandId: id,
        bankName: name, accountName: 'Till', accountNumber: '1', currency: 'SAR', openingMinor: openingMinor));
    return ((await store.withLedger(g, () => s, (l) => l.accounts(g))).firstWhere((a) => a['bank_name'] == name))['id'] as String;
  }

  Future<Map> sell(DirectoryAccess s, String customer, String product, int qty, {String? paidInto, double paid = 0}) =>
      sales(s).issueSale({
        'currency': 'SAR', 'customer_id': customer, 'idempotency_key': _id(),
        'items': [{'product_id': product, 'description': 'x', 'quantity': qty, 'unit_price': 10.0, 'discount': 0}],
        if (paidInto != null)
          'payments': [{'bank_account_id': paidInto, 'amount': paid, 'payment_method': 'cash', 'currency': 'SAR'}],
      });

  Future<void> collect(DirectoryAccess s, String customer, String invoice, String into, int minor) {
    final g = grant(s);
    return store.withLedger(g, () => s, (l) => l.settle(g,
        DirectoryPartyReference(scope: s, kind: DirectoryPartyKind.customer, id: customer),
        commandId: _id(), accountId: into, amountMinor: minor, currency: 'SAR', invoiceId: invoice));
  }

  Future<int> balance(DirectoryAccess s, String account) async {
    final g = grant(s);
    return (await store.withLedger(g, () => s, (l) => l.accounts(g))).firstWhere((a) => a['id'] == account)['balance_minor'] as int;
  }

  Future<num> stock(DirectoryAccess s, String product) async =>
      (await inventory(s).listProducts()).firstWhere((p) => p['id'] == product)['stock'] as num;

  Future<Map<String, dynamic>> invoice(DirectoryAccess s, String id) => sales(s).getInvoice(id);

  /// Every business record of this phone, comparable between phones (what
  /// is local to one file or one device is left out).
  Future<Map<String, List<String>>> records() async {
    await store.close();
    final db = await openLedgerFile(DirectoryDatabase.filePath(root, workspace), keys.memory[workspace.storageId]!);
    final out = <String, List<String>>{};
    try {
      for (final t in await db.rawQuery(
          "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '\\_bk\\_%' ESCAPE '\\' "
          "AND name NOT LIKE 'business_sync_%' AND name NOT IN ('business_backup_recoveries', 'employee_read_copy', 'business_employees') "
          'ORDER BY name')) {
        final n = '${t['name']}';
        final rows = [
          for (final r in await db.rawQuery('SELECT * FROM "$n"'))
            '${(Map.of(r)..remove('sequence')..removeWhere((k, _) => n == 'business_local_bank_legs' && k == 'balance_minor')).entries.map((e) => '${e.key}=${e.value}').join('|')}',
        ]..sort();
        out[n] = rows;
      }
    } finally {
      await db.close();
    }
    return out;
  }

  /// A whole-account backup of this phone, as a rebuilt verified copy file.
  Future<({String Function() copy, String dbKey})> backup() async {
    final path = DirectoryDatabase.filePath(root, workspace);
    final dbKey = keys.memory[workspace.storageId]!;
    final keyBytes = await BackupKeys.keyBytes(await BackupKeys.newKey());
    final local = '${root.path}/backups-${_id()}';
    final r = await runBackupJob(BackupJob(dbPath: path, dbKeyHex: dbKey, backupKey: keyBytes, wrappedKey: const {},
        scope: 'business:test', localRoot: local, state: const {}));
    expect(r.error, isNull);
    final dir = await Directory.systemTemp.createTemp('fyona-merge-copy-');
    addTearDown(() => dir.delete(recursive: true));
    final file = '${dir.path}/copy-${_id()}.sqlite';
    expect((await runRestoreJob(setRoot: local, backupId: r.state['id'] as String, backupKey: keyBytes,
        targetPath: file, dbKeyHex: dbKey)).problems, isEmpty);
    // Each restore consumes its copy: hand out a fresh one every time.
    return (copy: () {
      final next = '${dir.path}/copy-${_id()}.sqlite';
      File(file).copySync(next);
      return next;
    }, dbKey: dbKey);
  }
}

void main() {
  if (!DirectoryPilotBuild.signupEnabled) return;
  late DirectoryWorkspace workspace;
  late DirectoryAccess a, b, c;
  DirectoryAccess scope(String id) => DirectoryAccess(workspace: workspace, branchId: id,
      readable: DirectoryPartyKind.values.toSet(), writable: DirectoryPartyKind.values.toSet(), financialCutover: true);

  setUp(() {
    workspace = DirectoryWorkspace(server: DirectoryPilotBuild.baseUrl, accountId: _id(), organizationId: _id());
    a = scope(_id());
    b = scope(_id());
    c = scope(_id()); // a branch with no records anywhere
  });

  /// Two branches with money, stock, a paid sale and a sale on credit.
  Future<({_Phone phone, String tillA, String tillB, String buyerA, String buyerB, String itemA, String itemB, String creditA})>
      business() async {
    final phone = _Phone(workspace, [a, b, c]);
    await phone.open();
    addTearDown(phone.close);
    final tillA = await phone.account(a, 'Cash', 150000);
    final tillB = await phone.account(b, 'Cash', 20000);
    final buyerA = (await phone.store.add(a, DirectoryPartyKind.customer, name: 'عميل أ')).id;
    final buyerB = (await phone.store.add(b, DirectoryPartyKind.customer, name: 'عميل ب')).id;
    final itemA = '${(await phone.inventory(a).createProduct({'name': 'صنف أ', 'unit': 'قطعة', 'price': 10.0, 'stock': 50}))['id']}';
    final itemB = '${(await phone.inventory(b).createProduct({'name': 'صنف ب', 'unit': 'قطعة', 'price': 10.0, 'stock': 50}))['id']}';
    await phone.sell(a, buyerA, itemA, 2, paidInto: tillA, paid: 20);
    final credit = await phone.sell(a, buyerA, itemA, 5); // 50.00 owed
    await phone.sell(b, buyerB, itemB, 1, paidInto: tillB, paid: 10);
    return (phone: phone, tillA: tillA, tillB: tillB, buyerA: buyerA, buyerB: buyerB, itemA: itemA, itemB: itemB,
        creditA: '${credit['id']}');
  }

  Future<void> restore(_Phone on, ({String Function() copy, String dbKey}) backup, DirectoryAccess from) =>
      BackupBridges.applyBusiness(copyPath: backup.copy(), dbKeyHex: backup.dbKey, access: from, live: on.store, allowed: () => true);

  test('the same backup over the same records, from any branch, twice: nothing is added or doubled', () async {
    final w = await business();
    final backup = await w.phone.backup();
    final before = await w.phone.records();
    // From a branch that has no records at all (the old code: «nothingToBackUp»),
    // from the other branch, and from the first (the old code: «only into an empty branch»).
    for (final from in [c, b, a, a]) {
      final r = await BackupBridges.applyBusiness(
          copyPath: backup.copy(), dbKeyHex: backup.dbKey, access: from, live: w.phone.store, allowed: () => true);
      expect(r.alreadyRestored, isTrue);
      expect(BackupBridges.lastRestoreSkipped, isEmpty);
      expect(BackupBridges.lastRestoreOutcome, {a.branchId: 'present', b.branchId: 'present'});
      expect(await w.phone.records(), before);
    }
    expect(await w.phone.balance(a, w.tillA), 150000 + 2000);
    expect(await w.phone.stock(a, w.itemA), 43);
  });

  test('an older backup over newer records changes nothing', () async {
    final w = await business();
    final backup = await w.phone.backup();
    await w.phone.sell(a, w.buyerA, w.itemA, 3, paidInto: w.tillA, paid: 30);
    await w.phone.collect(a, w.buyerA, w.creditA, w.tillA, 1500);
    await w.phone.store.add(b, DirectoryPartyKind.supplier, name: 'مورد جديد');
    final before = await w.phone.records();
    await restore(w.phone, backup, b);
    expect(BackupBridges.lastRestoreSkipped, isEmpty);
    expect(await w.phone.records(), before);
    expect(await w.phone.balance(a, w.tillA), 150000 + 2000 + 3000 + 1500);
  });

  test('a newer backup over an older restore: the missing comes, the phone becomes the backup, twice the same', () async {
    final w = await business();
    final first = await w.phone.backup();
    final other = _Phone(workspace, [a, b, c]);
    await other.open();
    addTearDown(other.close);
    await restore(other, first, c); // an empty phone: every branch comes back
    expect(BackupBridges.lastRestoreOutcome, {a.branchId: 'restored', b.branchId: 'restored'});

    // The business goes on (the first phone), then a newer backup.
    await w.phone.sell(a, w.buyerA, w.itemA, 4, paidInto: w.tillA, paid: 40);
    await w.phone.collect(a, w.buyerA, w.creditA, w.tillA, 2000);
    final newItem = '${(await w.phone.inventory(b).createProduct({'name': 'صنف جديد', 'unit': 'قطعة', 'price': 7.0, 'stock': 9}))['id']}';
    await w.phone.inventory(a).updateProduct(w.itemA, {'name': 'صنف أ معدل', 'price': 12.0});
    await w.phone.store.add(b, DirectoryPartyKind.customer, name: 'عميل لاحق');
    final second = await w.phone.backup();

    for (var round = 0; round < 2; round++) {
      await restore(other, second, round == 0 ? b : a);
      expect(BackupBridges.lastRestoreSkipped, isEmpty);
      expect(BackupBridges.lastRestoreOutcome,
          round == 0 ? {a.branchId: 'ahead', b.branchId: 'ahead'} : {a.branchId: 'present', b.branchId: 'present'});
      expect(await other.balance(a, w.tillA), 150000 + 2000 + 4000 + 2000);
      expect(await other.stock(a, w.itemA), 50 - 2 - 5 - 4);
      expect(await other.stock(b, newItem), 9);
      expect((await other.invoice(a, w.creditA))['paid_amount'], 20);
    }
    final mine = await w.phone.records(), theirs = await other.records();
    for (final t in mine.keys) {
      expect(theirs[t], mine[t], reason: 'table $t');
    }
  });

  test('both sides worked on: the missing movements are added once, balances are never doubled', () async {
    final w = await business();
    final first = await w.phone.backup();
    final other = _Phone(workspace, [a, b, c]);
    await other.open();
    addTearDown(other.close);
    await restore(other, first, a);

    // The second phone works on its own…
    final walkIn = (await other.store.add(a, DirectoryPartyKind.customer, name: 'عميل الجوال الثاني')).id;
    await other.sell(a, walkIn, w.itemA, 3, paidInto: w.tillA, paid: 30);
    await other.collect(a, w.buyerA, w.creditA, w.tillA, 1000); // 10.00 of the 50.00 owed
    // …and so does the first, on the same account, product and invoice.
    await w.phone.sell(a, w.buyerA, w.itemA, 4, paidInto: w.tillA, paid: 40);
    await w.phone.collect(a, w.buyerA, w.creditA, w.tillA, 2500); // 25.00 of the same 50.00
    await w.phone.sell(b, w.buyerB, w.itemB, 2, paidInto: w.tillB, paid: 20);
    final second = await w.phone.backup();

    // A third phone of the account, in the second phone's state right now:
    // it will receive the merge as an ordinary operation.
    final third = _Phone(workspace, [a, b, c]);
    await third.open();
    addTearDown(third.close);
    await restore(third, await other.backup(), a);
    final sentBefore = {for (final o in await other.store.withSync(a, (db) => db.syncOutbox(limit: 100000))) o.id};

    for (var round = 0; round < 3; round++) {
      await restore(other, second, round.isEven ? b : c);
      expect(BackupBridges.lastRestoreSkipped, isEmpty, reason: 'round $round');
      expect(BackupBridges.lastRestoreOutcome[a.branchId], round == 0 ? 'merged' : 'present');
      // opening + first sale + this phone's sale and collection + the backup's sale and collection
      expect(await other.balance(a, w.tillA), 150000 + 2000 + 3000 + 1000 + 4000 + 2500, reason: 'round $round');
      expect(await other.stock(a, w.itemA), 50 - 2 - 5 - 3 - 4, reason: 'round $round');
      final credit = await other.invoice(a, w.creditA);
      expect(credit['paid_amount'], 35, reason: 'round $round');
      expect(credit['balance'] ?? credit['remaining_amount'] ?? credit['balance_due'], 15, reason: '$credit');
      expect(await other.balance(b, w.tillB), 20000 + 1000 + 2000);
      expect(await other.stock(b, w.itemB), 47);
      expect((await other.store.search(a, DirectoryPartyKind.customer, '')).map((p) => p.name).toSet(),
          {'عميل أ', 'عميل الجوال الثاني'});
      expect((await other.sales(a).saleInvoices()).length, 4);
    }
    // The merge left as operations for the account's other devices: a
    // phone that was in the same state ends with the same records.
    final ops = [
      for (final o in await other.store.withSync(a, (db) => db.syncOutbox(limit: 100000)))
        if (!sentBefore.contains(o.id)) o,
    ];
    expect(ops, isNotEmpty);
    var seq = 1000;
    await third.store.withSync(a, (db) => db.syncApply([
          for (final o in ops) (id: o.id, seq: seq++, kind: 'ops', branchId: o.branchId, payload: o.payload),
        ], drained: true, head: seq));
    expect(await third.balance(a, w.tillA), await other.balance(a, w.tillA));
    expect(await third.stock(a, w.itemA), await other.stock(a, w.itemA));
    expect((await third.invoice(a, w.creditA))['paid_amount'], 35);
    expect(await third.balance(b, w.tillB), await other.balance(b, w.tillB));
    final mine = await other.records(), theirs = await third.records();
    for (final t in mine.keys) {
      expect(theirs[t], mine[t], reason: 'table $t on the third phone');
    }

    // The app keeps working on the merged branch.
    await other.sell(a, walkIn, w.itemA, 1, paidInto: w.tillA, paid: 10);
    expect(await other.stock(a, w.itemA), 35);
  });

  test('a branch whose two sides cannot be merged safely is left untouched; the other branches still come back', () async {
    final w = await business();
    final first = await w.phone.backup();
    final other = _Phone(workspace, [a, b, c]);
    await other.open();
    addTearDown(other.close);
    await restore(other, first, a);

    // Both sides pay the same 50.00 invoice in full: together it is paid twice.
    await other.collect(a, w.buyerA, w.creditA, w.tillA, 5000);
    await w.phone.collect(a, w.buyerA, w.creditA, w.tillA, 5000);
    await w.phone.sell(b, w.buyerB, w.itemB, 2, paidInto: w.tillB, paid: 20);
    final second = await w.phone.backup();
    final before = await other.records();

    await restore(other, second, a);
    expect(BackupBridges.lastRestoreSkipped.keys, [a.branchId]);
    expect(BackupBridges.lastRestoreSkipped[a.branchId], startsWith('merge:'));
    expect(BackupBridges.lastRestoreOutcome, {b.branchId: 'ahead'});
    final after = await other.records();
    for (final t in before.keys) {
      expect(after[t]!.where((r) => r.contains(a.branchId)), before[t]!.where((r) => r.contains(a.branchId)), reason: 'table $t');
    }
    expect(await other.balance(a, w.tillA), 150000 + 2000 + 5000);
    expect(await other.stock(b, w.itemB), 47);
  });
}
