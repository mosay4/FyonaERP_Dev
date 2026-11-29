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
  final n = int.tryParse(Platform.environment['FYONA_BACKUP_BENCH'] ?? '');
  test('bench: backup and restore of ${n ?? 0} products, stage by stage', () async {
    final workspace = DirectoryWorkspace(server: DirectoryPilotBuild.baseUrl, accountId: _id(), organizationId: _id());
    final a = DirectoryAccess(workspace: workspace, branchId: _id(),
        readable: DirectoryPartyKind.values.toSet(), writable: DirectoryPartyKind.values.toSet(), financialCutover: true);
    final root = await Directory.systemTemp.createTemp('fyona-bk-bench-');
    addTearDown(() => root.delete(recursive: true));
    final keys = FixtureDirectoryKeys();
    final store = DirectoryPilotStore(root: () async => root, keys: keys);
    await store.remember(a, {
      'status': 'active', 'business_setup_completed': true,
      'sections': {'business': {'active': true, 'end_date': DateTime.now().add(const Duration(days: 1)).toIso8601String()}},
    });
    final inv = LocalInventoryApi(ApiClient(dio: Dio()), LocalCommerceBridge(store, () => a, (_) => true));
    for (var i = 0; i < 20; i++) {
      await inv.createProduct({'name': 'منتج $i', 'unit': 'قطعة', 'price': 10.0 + i, 'stock': 50, 'barcode': '62${'$i'.padLeft(10, '0')}'});
    }
    await store.close();
    final path = DirectoryDatabase.filePath(root, workspace);
    final dbKey = keys.memory[workspace.storageId]!;
    final db = await openLedgerFile(path, dbKey);
    final tables = [for (final r in await db.rawQuery("SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'business_commerce_product%'")) '${r['name']}'];
    for (var round = 1; ((await db.rawQuery('SELECT COUNT(*) c FROM business_commerce_products')).first['c'] as int) < n!; round++) {
      await db.transaction((tx) async {
        for (final t in tables) {
          final cols = [for (final c in await tx.rawQuery('PRAGMA table_info($t)')) '${c['name']}'];
          String expr(String c) => switch (c) {
                'id' || 'product_id' || 'barcode' || 'name' || 'number' => 'CASE WHEN "$c" IS NULL THEN NULL ELSE "$c" || \'~$round\' END',
                _ => '"$c"',
              };
          await tx.execute('INSERT OR IGNORE INTO $t (${cols.map((c) => '"$c"').join(',')}) SELECT ${cols.map(expr).join(',')} FROM $t WHERE "${cols.first}" NOT LIKE \'%~%\'');
        }
      });
    }
    final count = (await db.rawQuery('SELECT COUNT(*) c FROM business_commerce_products')).first['c'];
    await db.close();
    final keyBytes = await BackupKeys.keyBytes(await BackupKeys.newKey());
    final sw = Stopwatch()..start();
    final r = await runBackupJob(BackupJob(dbPath: path, dbKeyHex: dbKey, backupKey: keyBytes, wrappedKey: const {},
        scope: 'business:bench', localRoot: '${root.path}/sets', state: const {}));
    final backupMs = sw.elapsedMilliseconds;
    sw.reset();
    final copy = '${root.path}/copy.sqlite';
    final out = await runRestoreJob(setRoot: '${root.path}/sets', backupId: r.state['id'] as String, backupKey: keyBytes,
        targetPath: copy, dbKeyHex: dbKey);
    expect(out.problems, isEmpty);
    final rebuildMs = sw.elapsedMilliseconds;
    // A new device: the copy goes into an empty ledger.
    final root2 = await Directory.systemTemp.createTemp('fyona-bk-bench2-');
    addTearDown(() => root2.delete(recursive: true));
    final store2 = DirectoryPilotStore(root: () async => root2, keys: FixtureDirectoryKeys());
    await store2.remember(a, {
      'status': 'active', 'business_setup_completed': true,
      'sections': {'business': {'active': true, 'end_date': DateTime.now().add(const Duration(days: 1)).toIso8601String()}},
    });
    sw.reset();
    await BackupBridges.applyBusiness(copyPath: copy, dbKeyHex: dbKey, access: a, live: store2, allowed: () => true);
    final applyMs = sw.elapsedMilliseconds;
    await store2.close();
    // ignore: avoid_print
    print('BACKUP_BENCH products=$count backup=${backupMs}ms rebuild=${rebuildMs}ms apply=${applyMs}ms');
  }, skip: n == null ? 'set FYONA_BACKUP_BENCH' : null, timeout: const Timeout(Duration(minutes: 30)));
}
