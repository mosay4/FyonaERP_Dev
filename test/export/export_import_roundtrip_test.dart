// FYONA's own export comes back through the smart import (owner, 30-11):
// the owner's exact case — two products, one customer and one supplier
// with nothing owed — exported, then read, reviewed and SAVED into another
// branch the way the smart import window does it, then compared with the
// source. Before the fix the customers/suppliers sheet had 0 rows and the
// review refused the whole file with «no data in the file».
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:fyona_flutter/core/import/presentation/smart_import_page.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/features/inventory/presentation/providers/inventory_providers.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/export/accounting_export_service.dart';
import 'package:fyona_flutter/core/export/accounting_export_writer.dart';
import 'package:fyona_flutter/core/import/business_import.dart';
import 'package:fyona_flutter/core/import/import_plan.dart';
import 'package:fyona_flutter/core/import/import_schema.dart';
import 'package:fyona_flutter/core/import/import_session.dart';
import 'package:fyona_flutter/core/import/import_source.dart';
import 'package:fyona_flutter/core/media/media_store.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/core_business/data/local_commerce/local_commerce_api.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_party.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../support/directory_test_keys.dart';

String _id() => const Uuid().v4();

Map<String, dynamic> _entitlement() => {
      'status': 'active', 'business_setup_completed': true,
      'sections': {'business': {'active': true, 'end_date': DateTime.now().add(const Duration(days: 2)).toIso8601String()}},
    };

void main() {
  if (!DirectoryPilotBuild.signupEnabled) {
    test('export → smart import round trip', () {}, skip: 'needs the QA directory defines');
    return;
  }
  sqfliteFfiInit();
  late Directory root;
  late DirectoryPilotStore store;
  late MediaStore media;
  final client = ApiClient(dio: Dio());
  final workspace = DirectoryWorkspace(server: DirectoryPilotBuild.baseUrl, accountId: _id(), organizationId: _id());
  DirectoryAccess branch(String id) => DirectoryAccess(workspace: workspace, branchId: id,
      readable: DirectoryPartyKind.values.toSet(), writable: DirectoryPartyKind.values.toSet(), financialCutover: true);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('fyona-roundtrip-');
    store = DirectoryPilotStore(root: () async => root, keys: FixtureDirectoryKeys());
    media = MediaStore(Directory('${root.path}/media'));
    MediaStore.rootProvider = () async => media.root;
    MediaStore.reset();
    await MediaStore.instance();
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });

  for (final format in [ExportFormat.xlsx, ExportFormat.csv]) {
    test('${format.name}: 2 products, a customer and a supplier with no balance — exported, imported into another '
        'branch, saved, equal to the source; a second import adds nothing', () async {
      final a = branch(_id()), b = branch(_id());
      for (final s in [a, b]) {
        await store.remember(s, _entitlement());
      }
      // ---- What the owner did in «تجربة الدليل»: the app's own paths.
      final invA = LocalInventoryApi(client, LocalCommerceBridge(store, () => a, (_) => true));
      final photo = await media.put(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, ...List.generate(4000, (i) => i % 251)]),
          mime: 'image/jpeg');
      await invA.createProduct({'name': 'تونه', 'unit': 'حبة', 'price': 12.5, 'cost': 9.0, 'stock': 30, 'image': photo});
      await invA.createProduct({'name': 'زبادي', 'unit': 'حبة', 'price': 3.0, 'cost': 2.0, 'stock': 0});
      await store.add(a, DirectoryPartyKind.customer, name: 'محمد', phone: '0501111111');
      await store.add(a, DirectoryPartyKind.supplier, name: 'احمد');

      // ---- Export everything.
      final out = await exportBusinessAccounting(store: store, access: a, cutoff: DateTime.now(), arabic: true,
          work: Directory('${root.path}/work'), into: File('${root.path}/export.${format.name == 'csv' ? 'zip' : 'xlsx'}'),
          media: media, format: format, appVersion: 'test');

      // ---- The smart import: read, analyse, review (as the window does).
      final tables = await readImportFile(out.file);
      final images = await readImportImages(out.file);
      final s = await ImportSession.analyze(tables, images: images, currency: 'SAR', enabled: {'SAR'},
          currentBranchName: 'فرع ب');
      await s.buildReviews(); // threw «empty» before the fix
      final byRole = <TableRole, int>{};
      for (final e in s.reviews.entries) {
        byRole[e.key.role] = (byRole[e.key.role] ?? 0) + e.value.acceptedCount;
      }
      final partyRows = [
        for (final e in s.reviews.entries)
          if (e.key.role.target == ImportTarget.parties) ...e.value.rows.where((r) => r.accepted),
      ];
      expect({for (final r in partyRows) r['name']: r['kind']}, {'محمد': 'customer', 'احمد': 'supplier'},
          reason: 'both parties, each with its own kind, though nothing is owed');
      final productRows = [
        for (final e in s.reviews.entries)
          if (e.key.role.target == ImportTarget.products) ...e.value.rows.where((r) => r.accepted),
      ];
      expect(productRows.map((r) => r['name']).toSet(), {'تونه', 'زبادي'});

      // ---- Save into branch ب (the smart import's own importer).
      final registry = await ImportRegistry.open('${root.path}/imports.sqlite', '');
      final invB = LocalInventoryApi(client, LocalCommerceBridge(store, () => b, (_) => true));
      final imp = BusinessImporter(store: store, access: b, registry: registry,
          createProduct: invB.createProduct, deleteProduct: invB.deleteProduct,
          categories: invB.categories, createCategory: invB.createCategory);
      Future<void> save() async {
        for (final e in s.reviews.entries.where((e) => e.value.acceptedCount > 0)) {
          await imp.apply(e.value.toPreview(), fileSha: 'roundtrip-${format.name}', fileName: out.file.path);
        }
      }

      await save();
      Future<Map<String, String>> parties(DirectoryAccess x) async => {
            for (final k in [DirectoryPartyKind.customer, DirectoryPartyKind.supplier])
              for (final p in await store.search(x, k, '')) p.name: k.name,
          };
      expect(await parties(b), await parties(a), reason: 'same customers and suppliers, same kinds');
      Future<Map<String, (double, double)>> products(LocalInventoryApi inv) async => {
            for (final p in await inv.listProducts())
              '${p['name']}': ((p['price'] as num).toDouble(), (p['stock'] as num).toDouble()),
          };
      expect(await products(invB), await products(invA), reason: 'same products, prices and quantities');
      final g = BusinessLedgerAccess(b, BusinessLedgerAction.values.toSet());
      for (final k in [DirectoryPartyKind.customer, DirectoryPartyKind.supplier]) {
        for (final p in await store.search(b, k, '')) {
          final debts = await store.withLedger(
              g, () => b, (l) => l.debts(g, DirectoryPartyReference(scope: b, kind: k, id: p.id)));
          expect(debts, isEmpty, reason: '${p.name}: nothing owed in the source, nothing owed after the import');
        }
      }

      // ---- The same file again: nothing is added twice.
      s.reviews.clear();
      await s.buildReviews();
      // What the first import saved is refused as «already imported».
      await expectLater(save(), throwsA(isA<ImportRefused>().having((e) => e.code, 'code', 'already_imported')));
      expect((await store.search(b, DirectoryPartyKind.customer, '')).length, 1);
      expect((await store.search(b, DirectoryPartyKind.supplier, '')).length, 1);
      expect((await invB.listProducts()).length, 2);
      await registry.close();
    });
  }

  testWidgets('the smart import window itself: FYONA\'s export opens, reviews without «no data», and is saved into '
      'the open branch', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    tester.view.physicalSize = const Size(1000, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final a = branch(_id()), b = branch(_id());
    final client = ApiClient(dio: Dio());
    final invB = LocalInventoryApi(client, LocalCommerceBridge(store, () => b, (_) => true));
    late File file;
    late ImportRegistry registry;
    await tester.runAsync(() async {
      for (final s in [a, b]) {
        await store.remember(s, _entitlement());
      }
      final invA = LocalInventoryApi(client, LocalCommerceBridge(store, () => a, (_) => true));
      await invA.createProduct({'name': 'تونه', 'unit': 'حبة', 'price': 12.5, 'cost': 9.0, 'stock': 30});
      await invA.createProduct({'name': 'زبادي', 'unit': 'حبة', 'price': 3.0, 'cost': 2.0, 'stock': 0});
      await store.add(a, DirectoryPartyKind.customer, name: 'محمد', phone: '0501111111');
      await store.add(a, DirectoryPartyKind.supplier, name: 'احمد');
      file = (await exportBusinessAccounting(store: store, access: a, cutoff: DateTime.now(), arabic: true,
              work: Directory('${root.path}/work'), into: File('${root.path}/FYONA-export.xlsx'), media: media,
              appVersion: 'test'))
          .file;
      registry = await ImportRegistry.open('${root.path}/imports.sqlite', '');
      await AppLocalizations.preload('ar');
      await tester.pumpWidget(ProviderScope(
        overrides: [
          businessLocalLedgerScopeProvider.overrideWithValue(b),
          directoryPilotStoreProvider.overrideWithValue(store),
          inventoryApiProvider.overrideWithValue(invB),
          smartImportRegistryProvider.overrideWithValue((_) async => registry),
          smartImportConfirmProvider.overrideWithValue((_, _, _) async => true),
          smartImportBranchesProvider.overrideWith((ref) async => [
                {'id': b.branchId, 'name': 'فرع ب'},
              ]),
          smartImportSaraProvider.overrideWithValue(SmartImportSara(schema: (_) async => const [], agent: (_, _) async => null)),
        ],
        child: MaterialApp(
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: SmartImportPage(initialFile: file),
        ),
      ));
    });
    bool shows(String t) => find.textContaining(t, skipOffstage: false).evaluate().isNotEmpty;
    Future<void> until(bool Function() done, {int max = 300}) async {
      for (var i = 0; i < max && !done(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    // The file is read and its tables recognised.
    await until(() {
      final w = find.byKey(const Key('si-review')).evaluate();
      return w.isNotEmpty && ((w.first.widget is ButtonStyleButton) ? (w.first.widget as ButtonStyleButton).onPressed != null : true);
    });
    expect(find.byKey(const Key('si-review')), findsOneWidget);
    await tester.tap(find.byKey(const Key('si-review')));
    await until(() => find.byKey(const Key('si-next')).evaluate().isNotEmpty || shows(AppLocalizations.t('siErr_empty')));
    expect(shows(AppLocalizations.t('siErr_empty')), isFalse, reason: 'FYONA\'s own file is never «no data»');
    // The review lists the customer, the supplier and the products.
    expect(shows('محمد'), isTrue);
    expect(shows('احمد'), isTrue);
    await tester.tap(find.byKey(const Key('si-next')));
    await until(() => find.byKey(const Key('si-apply')).evaluate().isNotEmpty);
    expect(find.byKey(const Key('si-apply')), findsOneWidget);
    // Save (the fingerprint / code check answered yes).
    await tester.ensureVisible(find.byKey(const Key('si-apply')));
    await tester.tap(find.byKey(const Key('si-apply')));
    var saved = false;
    await until(() => saved, max: 400);
    await tester.runAsync(() async {
      for (var i = 0; i < 100 && !saved; i++) {
        saved = (await invB.listProducts()).length == 2 &&
            (await store.search(b, DirectoryPartyKind.supplier, '')).isNotEmpty;
        if (!saved) await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 20));
      }
    });
    final result = (await tester.runAsync(() async => (
          customers: [for (final p in await store.search(b, DirectoryPartyKind.customer, '')) p.name],
          suppliers: [for (final p in await store.search(b, DirectoryPartyKind.supplier, '')) p.name],
          products: {for (final p in await invB.listProducts()) '${p['name']}': (p['price'] as num).toDouble()},
        )))!;
    expect(result.customers, ['محمد']);
    expect(result.suppliers, ['احمد']);
    expect(result.products, {'تونه': 12.5, 'زبادي': 3.0});
    await tester.runAsync(registry.close);
  });

  test('a file whose every chosen table is empty is still «no data»', () async {
    final a = branch(_id());
    await store.remember(a, _entitlement());
    final out = await exportBusinessAccounting(store: store, access: a, cutoff: DateTime.now(), arabic: true,
        work: Directory('${root.path}/work'), into: File('${root.path}/empty.xlsx'), media: media, appVersion: 'test');
    final s = await ImportSession.analyze(await readImportFile(out.file), currency: 'SAR', enabled: {'SAR'});
    if (s.importable.isEmpty) return; // nothing chosen at all: refused earlier, as before
    await expectLater(s.buildReviews(), throwsA(isA<ImportRejected>().having((e) => e.code, 'code', 'empty')));
  });
}
