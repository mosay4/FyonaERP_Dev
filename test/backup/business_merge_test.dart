import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/backup/backup_bridges.dart';
import 'package:fyona_flutter/core/backup/backup_merge.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/core_business/data/local_commerce/local_commerce_api.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:uuid/uuid.dart';

import '../support/directory_test_keys.dart';

String _id() => const Uuid().v4();

/// «Add only what is missing» (owner, 29-11), on real ledgers: the backup
/// is an earlier state of the same account; since then the account changed
/// (a reset, new records). The merge never changes or doubles anything.
void main() {
  if (!DirectoryPilotBuild.signupEnabled) return;
  final workspace = DirectoryWorkspace(server: DirectoryPilotBuild.baseUrl, accountId: _id(), organizationId: _id());
  final branchId = _id();
  DirectoryAccess scopeOf(String b) => DirectoryAccess(
      workspace: workspace,
      branchId: b,
      readable: DirectoryPartyKind.values.toSet(),
      writable: DirectoryPartyKind.values.toSet(),
      financialCutover: true);
  final a = scopeOf(branchId);
  final entitlement = {
    'status': 'active',
    'business_setup_completed': true,
    'sections': {
      'business': {'active': true, 'end_date': DateTime.now().add(const Duration(days: 1)).toIso8601String()},
    },
  };

  test('preview names what is missing, here, changed or possibly entered again; only customers and suppliers '
      'are added, with their own ids, never twice; balances untouched', () async {
    final root = await Directory.systemTemp.createTemp('fyona-merge-');
    addTearDown(() => root.delete(recursive: true));
    final keys = FixtureDirectoryKeys();
    final client = ApiClient(dio: Dio());
    final liveRoot = Directory('${root.path}/live');
    var live = DirectoryPilotStore(root: () async => liveRoot, keys: keys);
    await live.remember(a, entitlement);
    Future<void> account(DirectoryPilotStore s, String name, int minor) async {
      final g = BusinessLedgerAccess(a, BusinessLedgerAction.values.toSet());
      await s.withLedger(g, () => a, (l) => l.createAccount(g, commandId: _id(),
          bankName: 'Cash', accountName: name, accountNumber: '1', currency: 'SAR', openingMinor: minor));
    }
    LocalInventoryApi inventory(DirectoryPilotStore s) => LocalInventoryApi(client, LocalCommerceBridge(s, () => a, (_) => true));

    // What both share: the state when the backup was taken.
    await live.add(a, DirectoryPartyKind.customer, name: 'خالد');
    await inventory(live).createProduct({'name': 'قلم', 'unit': 'قطعة', 'price': 2.0, 'stock': 10});
    await account(live, 'Till', 50000);
    await live.close();

    // The backup: that state plus what was added before the reset.
    final backupRoot = Directory('${root.path}/backup');
    await File(DirectoryDatabase.filePath(backupRoot, workspace)).parent.create(recursive: true);
    await File(DirectoryDatabase.filePath(liveRoot, workspace)).copy(DirectoryDatabase.filePath(backupRoot, workspace));
    final backup = DirectoryPilotStore(root: () async => backupRoot, keys: keys);
    await backup.remember(a, entitlement);
    final zaid = await backup.add(a, DirectoryPartyKind.customer, name: 'زيد');
    final sami = await backup.add(a, DirectoryPartyKind.customer, name: 'سامي');
    await backup.add(a, DirectoryPartyKind.supplier, name: 'مورد الورق');
    await inventory(backup).createProduct({'name': 'دفتر', 'unit': 'قطعة', 'price': 5.0, 'stock': 20});
    await account(backup, 'Bank', 90000);
    await backup.close();

    // The account now: «زيد» was entered again by hand (a new id), and a
    // new customer came in.
    live = DirectoryPilotStore(root: () async => liveRoot, keys: keys);
    await live.add(a, DirectoryPartyKind.customer, name: 'زيد');
    await live.add(a, DirectoryPartyKind.customer, name: 'نورة');
    Future<List<String>> names(DirectoryPartyKind k) async =>
        [for (final p in await live.search(a, k, '')) p.name]..sort();
    final balancesBefore = await live.withSync(a, (db) => db.syncRowsOf('business_local_accounts', branchId));
    final productsBefore = (await inventory(live).listProducts()).length;

    Future<MergePlan> plan() async {
      final copy = '${root.path}/copy-${_id()}.sqlite';
      await File(DirectoryDatabase.filePath(backupRoot, workspace)).copy(copy);
      return withBusinessCopy(
        copyPath: copy,
        dbKeyHex: keys.memory[workspace.storageId]!,
        access: a,
        run: (c, branches) => BackupMerge.preview(copy: c, live: live, scopeOf: scopeOf, branches: branches),
      );
    }

    var p = await plan();
    final customers = p.total('customers');
    expect(customers.present, 1, reason: 'خالد: the same record');
    expect(customers.similar, 1, reason: 'زيد: entered again with a new id — review, never added');
    expect(customers.missing, 1, reason: 'سامي');
    expect(p.total('suppliers').missing, 1);
    expect(p.total('products').present, 1);
    expect(p.total('products').missing, 1);
    expect(p.total('accounts').present, 1);
    expect(p.total('accounts').missing, 1);
    expect(p.financialMissing, greaterThan(0));
    expect(p.addable, 2); // سامي + the supplier
    expect(p.missing.values.expand((r) => r).any((r) => r['id'] == zaid.id), isFalse);

    // Apply: the two are added with their own ids.
    expect(await BackupMerge.applyParties(plan: p, live: live, scopeOf: scopeOf, allowed: () => true), 2);
    expect(await names(DirectoryPartyKind.customer), ['خالد', 'زيد', 'سامي', 'نورة']..sort());
    expect(await names(DirectoryPartyKind.supplier), ['مورد الورق']);
    expect((await live.search(a, DirectoryPartyKind.customer, 'سامي')).single.id, sami.id);

    // Again (or after a cut): nothing more, nothing twice.
    expect(await BackupMerge.applyParties(plan: p, live: live, scopeOf: scopeOf, allowed: () => true), 0);
    p = await plan();
    expect(p.addable, 0);
    expect(p.total('customers').present, 2);
    expect(await names(DirectoryPartyKind.customer), ['خالد', 'زيد', 'سامي', 'نورة']..sort());

    // Nothing financial was written: balances and products as they were.
    expect(await live.withSync(a, (db) => db.syncRowsOf('business_local_accounts', branchId)), balancesBefore);
    expect((await inventory(live).listProducts()).length, productsBefore);

    // Refused while adding (e.g. the branch changed): nothing is added.
    final again = DirectoryPilotStore(root: () async => backupRoot, keys: keys);
    await again.add(a, DirectoryPartyKind.customer, name: 'ليلى');
    await again.close();
    p = await plan();
    expect(p.addable, 1);
    await expectLater(BackupMerge.applyParties(plan: p, live: live, scopeOf: scopeOf, allowed: () => false),
        throwsA(isA<DirectoryAccessDenied>()));
    expect(await names(DirectoryPartyKind.customer), ['خالد', 'زيد', 'سامي', 'نورة']..sort());
    await live.close();
  });
}
