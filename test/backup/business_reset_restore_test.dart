import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/backup/backup_bridges.dart';
import 'package:fyona_flutter/core/backup/backup_crypto.dart';
import 'package:fyona_flutter/core/backup/backup_engine.dart';
import 'package:fyona_flutter/core/backup/backup_worker.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_party.dart';
import 'package:fyona_flutter/features/core_business/data/local_commerce/local_commerce_api.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../support/directory_test_keys.dart';

String _id() => const Uuid().v4();

/// Every app table, row by row (the backup log itself excluded).
Future<Map<String, List<Map<String, Object?>>>> dumpAll(Database db) async {
  final out = <String, List<Map<String, Object?>>>{};
  final tables = await db.rawQuery(
      "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name <> '_bk_changes' ORDER BY name");
  for (final t in tables) {
    final n = '${t['name']}';
    out[n] = await db.rawQuery('SELECT * FROM "$n" ORDER BY 1, 2');
  }
  return out;
}

void main() {
  if (!DirectoryPilotBuild.signupEnabled) return;
  final workspace = DirectoryWorkspace(server: DirectoryPilotBuild.baseUrl, accountId: _id(), organizationId: _id());
  DirectoryAccess branch(String id) => DirectoryAccess(workspace: workspace, branchId: id,
      readable: DirectoryPartyKind.values.toSet(), writable: DirectoryPartyKind.values.toSet(), financialCutover: true);
  final entitlement = {
    'status': 'active', 'business_setup_completed': true,
    'sections': {'business': {'active': true, 'end_date': DateTime.now().add(const Duration(days: 1)).toIso8601String()}},
  };

  test('reset of the account, then a restore from the backup: every branch comes back, nothing missing', () async {
    final root = await Directory.systemTemp.createTemp('fyona-bk-reset-');
    addTearDown(() => root.delete(recursive: true));
    final keys = FixtureDirectoryKeys();
    final store = DirectoryPilotStore(root: () async => root, keys: keys);
    final a = branch(_id()), b = branch(_id());
    final client = ApiClient(dio: Dio());
    for (final (s, name) in [(a, 'أ'), (b, 'ب')]) {
      await store.remember(s, entitlement);
      final g = BusinessLedgerAccess(s, BusinessLedgerAction.values.toSet());
      await store.withLedger(g, () => s, (l) => l.createAccount(g, commandId: _id(),
          bankName: 'Cash', accountName: 'Till $name', accountNumber: '1', currency: 'SAR', openingMinor: 150000));
      await store.add(s, DirectoryPartyKind.customer, name: 'عميل $name');
      final inv = LocalInventoryApi(client, LocalCommerceBridge(store, () => s, (_) => true));
      for (var i = 0; i < 5; i++) {
        await inv.createProduct({'name': 'منتج $name $i', 'unit': 'قطعة', 'price': 10.0 + i, 'stock': 50});
      }
    }
    final path = DirectoryDatabase.filePath(root, workspace);
    final dbKey = keys.memory[workspace.storageId]!;
    final keyBytes = await BackupKeys.keyBytes(await BackupKeys.newKey());
    final local = '${root.path}/backups';
    final r = await runBackupJob(BackupJob(dbPath: path, dbKeyHex: dbKey, backupKey: keyBytes, wrappedKey: const {},
        scope: 'business:test', localRoot: local, state: const {}));
    expect(r.error, isNull);

    // The reset (this phone): everything emptied.
    await store.withSync(a, (db) => db.syncWipe());
    expect(await store.search(a, DirectoryPartyKind.customer, ''), isEmpty);

    // Restore the backup on the same phone, from branch a.
    final copy = '${root.path}/copy.sqlite';
    expect((await runRestoreJob(setRoot: local, backupId: r.state['id'] as String, backupKey: keyBytes,
        targetPath: copy, dbKeyHex: dbKey)).problems, isEmpty);
    await BackupBridges.applyBusiness(copyPath: copy, dbKeyHex: dbKey, access: a, live: store, allowed: () => true);
    for (final (s, name) in [(a, 'أ'), (b, 'ب')]) {
      expect((await store.search(s, DirectoryPartyKind.customer, '')).map((p) => p.name), ['عميل $name'], reason: 'branch $name');
      final inv = LocalInventoryApi(client, LocalCommerceBridge(store, () => s, (_) => true));
      expect((await inv.listProducts()).length, 5, reason: 'products of branch $name');
    }
    await store.close();
  });
}
