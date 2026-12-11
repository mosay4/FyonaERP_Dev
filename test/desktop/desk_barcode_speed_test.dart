// Computer + barcode scanner (owner 11-12): scan → product from the
// device's own encrypted store (no internet), timed with thousands of
// products. Target: well under 100 ms per scan.
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/core_business/data/local_commerce/local_commerce_api.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:uuid/uuid.dart';

import '../support/directory_test_keys.dart';

String _id() => const Uuid().v4();

void main() {
  test(
    'scan lookups stay fast with thousands of products (offline)',
    () async {
      final root = await Directory.systemTemp.createTemp('fyona-scan-speed-');
      final store = DirectoryPilotStore(
        root: () async => root,
        keys: FixtureDirectoryKeys(),
      );
      addTearDown(() async {
        await store.close();
        await root.delete(recursive: true);
      });
      final access = DirectoryAccess(
        workspace: DirectoryWorkspace(
          server: DirectoryPilotBuild.baseUrl,
          accountId: _id(),
          organizationId: _id(),
        ),
        branchId: _id(),
        readable: DirectoryPartyKind.values.toSet(),
        writable: DirectoryPartyKind.values.toSet(),
        financialCutover: true,
      );
      await store.remember(access, {
        'status': 'active',
        'business_setup_completed': true,
        'sections': {
          'business': {
            'active': true,
            'end_date': DateTime.now()
                .add(const Duration(days: 1))
                .toIso8601String(),
          },
        },
      });
      final inventory = LocalInventoryApi(
        ApiClient(dio: Dio()),
        LocalCommerceBridge(store, () => access, (_) => true),
      );
      const n = 3000;
      for (var i = 0; i < n; i++) {
        await inventory.createProduct({
          'name': 'Item $i',
          'unit': 'قطعة',
          'price': 1.0 + i,
          'barcode': '62810${i.toString().padLeft(8, '0')}',
        });
      }
      // Warm-up, then time 300 scans spread over the catalogue.
      await inventory.resolveBarcode('6281000000001');
      final times = <int>[];
      for (var k = 0; k < 300; k++) {
        final i = (k * 997) % n;
        final sw = Stopwatch()..start();
        final r = await inventory.resolveBarcode(
          '62810${i.toString().padLeft(8, '0')}',
        );
        sw.stop();
        expect(r['product']['name'], 'Item $i');
        times.add(sw.elapsedMicroseconds);
      }
      final unknown = Stopwatch()..start();
      await expectLater(
        () => inventory.resolveBarcode('0000000000000'),
        throwsA(anything),
      );
      unknown.stop();
      times.sort();
      final median = times[times.length ~/ 2] / 1000;
      final p95 = times[(times.length * .95).floor()] / 1000;
      final worst = times.last / 1000;
      // ignore: avoid_print
      print(
        'SCAN-SPEED products=$n median=${median.toStringAsFixed(2)}ms '
        'p95=${p95.toStringAsFixed(2)}ms max=${worst.toStringAsFixed(2)}ms '
        'unknown=${(unknown.elapsedMicroseconds / 1000).toStringAsFixed(2)}ms',
      );
      expect(p95, lessThan(100));
    },
    timeout: const Timeout(Duration(minutes: 10)),
    skip: DirectoryPilotBuild.enabled ? null : 'needs the device-ledger build',
  );
}
