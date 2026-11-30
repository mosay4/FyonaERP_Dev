// A database whose customers, suppliers, cash and banks are ONE chart of
// accounts sorted into groups, whose balances are in a journal and whose
// quantities are in the invoice lines (owner, 30-11: such a file gave its
// products only). Recognised by itself, checked row by row, imported into a
// real branch exactly; the same file again adds nothing.
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/import/business_import.dart';
import 'package:fyona_flutter/core/import/import_plan.dart';
import 'package:fyona_flutter/core/import/import_schema.dart';
import 'package:fyona_flutter/core/import/import_session.dart';
import 'package:fyona_flutter/core/import/import_source.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/core_business/data/local_commerce/local_commerce_api.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../support/directory_test_keys.dart';
import '../support/temp_dirs.dart';
import 'support/ledger_app_db.dart';

String _id() => const Uuid().v4();

void main() {
  sqfliteFfiInit();
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('fyona-ledgerapp-'));
  tearDown(() => deleteTempDir(dir));

  TableAnalysis t(ImportSession s, String n) => s.analysis.firstWhere((x) => x.table.name == n);
  ImportReview r(ImportSession s, String n) => s.reviews.entries.firstWhere((x) => x.key.table.name == n).value;

  test('accounts sorted into boxes: customers, suppliers, cash and banks, products with units and quantities', () async {
    await buildBoxLedgerDb('${dir.path}/acc.db3');
    final s = await ImportSession.analyze(await readImportFile(File('${dir.path}/acc.db3')),
        currency: 'YER', enabled: {'YER', 'SAR', 'USD'});
    expect({for (final a in s.analysis) a.table.name: (a.role, a.reason)}, {
      'Boxes': (TableRole.history, 'groups'),
      'Accounts': (TableRole.history, 'merged'),
      'Accounts · العملاء': (TableRole.customers, null),
      'Accounts · الموردين': (TableRole.suppliers, null),
      'Accounts · الصناديق والبنوك': (TableRole.accounts, null),
      'Acc_op': (TableRole.history, 'read_for_balances'),
      'items': (TableRole.products, null),
      'subitems': (TableRole.units, null),
      'inv_inf': (TableRole.history, 'history'),
      'inv_infdt': (TableRole.history, 'read_for_stock'),
      'priceaff_infdt': (TableRole.unsupported, 'empty'),
      'money_types': (TableRole.currencies, null),
      'stors': (TableRole.unknown, 'unclear'),
      'tempserverAccounts': (TableRole.unsupported, 'empty'),
      'tempitems': (TableRole.unsupported, 'empty'),
      'users_server': (TableRole.unsupported, 'no_place'),
    });
    // «ر.ي» of the file's local currency.
    expect(s.context.fileCurrency, 'YER');
    expect(t(s, 'subitems').link?.parent.name, 'items');
    expect(t(s, 'items').mapping, allOf(containsPair('name', 'name'), containsPair('unit', 'unit_name'),
        containsPair('category', 'itemclass'), containsPair('branch', 'store_name')));
    expect(t(s, 'items').mapping.containsKey('currency'), isFalse, reason: 'current_bal is no currency');

    await s.buildReviews();
    Map<String, Map<String, String?>> rows(String n) => {for (final x in r(s, n).rows) x['name']!: x.values};
    // Customers: journal (a payment voucher of 120.00), an opening balance on
    // the «عليه» side, and one with nothing.
    final c = r(s, 'Accounts · العملاء');
    expect(c.acceptedCount, 3);
    expect(c.toPreview().parties.map((p) => (p.name, p.amountMinor, p.phone)).toSet(), {
      ('عميل الاختبار الأول', 1200000, null),
      ('عميل الاختبار الثاني', 25000, '770000111'),
      ('عميل بلا حركة', 0, null),
    });
    // Suppliers: an opening balance on the «له» side; another whose opening
    // balance is ALSO a journal entry — counted once.
    final sp = r(s, 'Accounts · الموردين');
    expect(sp.acceptedCount, 2);
    expect(sp.toPreview().parties.map((p) => (p.name, p.amountMinor, p.phone)).toSet(), {
      ('مورد الاختبار', 5000000, '788889999'),
      ('مورد بقيد افتتاحي', 90000, null),
    });
    // Cash and banks: purchases and the voucher out, the sale in.
    expect(rows('Accounts · الصناديق والبنوك').map((k, v) => MapEntry(k, v['balance'])), {
      'الصندوق': '16000.00', 'البنك': '0.00', 'حساب محفظة': '7765.00', 'محفظة رقمية': '30.00',
    });
    // Sales, purchases and salaries accounts are not cards.
    expect([...rows('Accounts · العملاء').keys, ...rows('Accounts · الموردين').keys], isNot(contains('مبيعات نقدا')));
    // Products: opening + purchases (a box of 5 is 5 pieces) − sales.
    final p = r(s, 'items').toPreview().products;
    expect({for (final x in p) x.name: x.stock}, {'خاتم أزرق': '17', 'خاتم فضة': '9', 'قلادة فضة': '0'});
    final ring = p.firstWhere((x) => x.name == 'خاتم أزرق');
    expect(ring.units.map((u) => (u.name, u.factor, u.sale)), [('علبة', '5', '15000')]);
    expect(ring.category, 'خواتم');
  });

  test('an English tree of accounts with a debit / credit journal (voided lines left out)', () async {
    await buildTreeLedgerDb('${dir.path}/gl.db');
    final s = await ImportSession.analyze(await readImportFile(File('${dir.path}/gl.db')), currency: 'SAR', enabled: {'SAR'});
    expect({for (final a in s.analysis) a.table.name: a.role}, {
      'gl_accounts': TableRole.history,
      'gl_accounts · Accounts Receivable': TableRole.customers,
      'gl_accounts · Accounts Payable': TableRole.suppliers,
      'gl_accounts · Cash and Bank': TableRole.accounts,
      'journal_lines': TableRole.history,
    });
    await s.buildReviews();
    expect(r(s, 'gl_accounts · Accounts Receivable').toPreview().parties.map((p) => (p.name, p.amountMinor, p.phone)).toSet(), {
      ('Acme Trading', 200000, '+966500000001'),
      ('Blue Sky LLC', 0, null),
    });
    expect(r(s, 'gl_accounts · Accounts Payable').toPreview().parties.single.amountMinor, 700000);
    expect({for (final a in r(s, 'gl_accounts · Cash and Bank').toPreview().accounts) a.name: a.amountMinor},
        {'حساب الكاش': 20000, 'Al Rajhi Bank': 150000});
  });

  if (!DirectoryPilotBuild.signupEnabled) return;

  test('imported into a real branch exactly; the same file again adds nothing', () async {
    await buildBoxLedgerDb('${dir.path}/acc.db3');
    final file = File('${dir.path}/acc.db3');
    final w = DirectoryWorkspace(server: DirectoryPilotBuild.baseUrl, accountId: _id(), organizationId: _id());
    final scope = DirectoryAccess(workspace: w, branchId: _id(),
        readable: DirectoryPartyKind.values.toSet(), writable: DirectoryPartyKind.values.toSet(), financialCutover: true);
    final store = DirectoryPilotStore(root: () async => Directory('${dir.path}/ledger'), keys: FixtureDirectoryKeys());
    await store.remember(scope, {
      'status': 'active', 'business_setup_completed': true,
      'sections': {'business': {'active': true, 'end_date': DateTime.now().add(const Duration(days: 2)).toIso8601String()}},
    });
    final registry = await ImportRegistry.open('${dir.path}/imports.sqlite', '');
    final inv = LocalInventoryApi(ApiClient(dio: Dio()), LocalCommerceBridge(store, () => scope, (_) => true));
    BusinessImporter importer() => BusinessImporter(
          store: store, access: scope, registry: registry,
          createProduct: inv.createProduct, deleteProduct: inv.deleteProduct,
          categories: inv.categories, createCategory: inv.createCategory,
          createUnit: inv.createUnit, addBarcode: inv.addBarcode, picture: (_) async => null);
    try {
      final sha = '${await sha256.bind(file.openRead()).first}';
      Future<ImportSession> review() async {
        final s = await ImportSession.analyze(await readImportFile(file), currency: 'YER', enabled: {'YER'});
        s.existing = await importer().existingNames();
        s.imported = {
          for (final a in s.importable) a.table.name: await importer().importedRows('$sha|${a.table.name}', a.role.target!),
        };
        await s.buildReviews();
        return s;
      }

      final s = await review();
      for (final e in s.reviews.entries) {
        await importer().apply(e.value.toPreview(), fileSha: '$sha|${e.key.table.name}', fileName: 'acc.db3');
      }
      final g = BusinessLedgerAccess(scope, BusinessLedgerAction.values.toSet());
      final customers = await store.search(scope, DirectoryPartyKind.customer, '');
      final suppliers = await store.search(scope, DirectoryPartyKind.supplier, '');
      expect(customers.map((x) => x.name).toSet(), {'عميل الاختبار الأول', 'عميل الاختبار الثاني', 'عميل بلا حركة'});
      expect(suppliers.map((x) => x.name).toSet(), {'مورد الاختبار', 'مورد بقيد افتتاحي'});
      final rep = await store.withLedger(g, () => scope, (l) => l.debtReport(g, currency: 'YER'));
      expect((rep['customers'] as Map)['total'], '12250.00');
      expect((rep['suppliers'] as Map)['total'], '50900.00');
      final accounts = await store.withLedger(g, () => scope, (l) => l.accounts(g));
      expect({for (final a in accounts) a['bank_name']: a['balance_minor']},
          {'كاش': 1600000, 'البنك': 0, 'حساب محفظة': 776500, 'محفظة رقمية': 3000});
      final products = {for (final x in await inv.listProducts()) x['name']: x};
      expect(products.keys.toSet(), {'خاتم أزرق', 'خاتم فضة', 'قلادة فضة'});
      expect(num.parse('${products['خاتم أزرق']!['stock']}'), 17);
      expect(num.parse('${products['خاتم فضة']!['stock']}'), 9);
      // The same file again: everything is already here.
      final again = await review();
      expect(again.readyCount, 0);
    } finally {
      await registry.close();
      await store.close();
    }
  });
}
