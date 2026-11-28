// Files from other accounting systems (Odoo-style database, QuickBooks-style
// export): the rules alone place every table in FYONA's four sections, the
// rows are read exactly, and nothing else is imported.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/import/import_plan.dart';
import 'package:fyona_flutter/core/import/import_schema.dart';
import 'package:fyona_flutter/core/import/import_session.dart';
import 'package:fyona_flutter/core/import/import_source.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<File> _db(Directory dir, String name, List<String> sql) async {
  final path = '${dir.path}/$name';
  final db = await databaseFactoryFfi.openDatabase(path);
  for (final s in sql) {
    await db.execute(s);
  }
  await db.close();
  return File(path);
}

void main() {
  sqfliteFfiInit();
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('fyona-other-systems-'));
  tearDown(() => dir.delete(recursive: true));

  Future<Map<String, TableRole>> roles(File f) async {
    final s = await ImportSession.analyze(await readImportFile(f), enabled: {'SAR', 'USD'}, currency: 'SAR');
    return {for (final a in s.analysis) a.table.name: a.role};
  }

  test('QuickBooks-style export: customers, vendors, items, accounts', () async {
    final f = await _db(dir, 'qb.db', [
      'CREATE TABLE Customers (Id INTEGER PRIMARY KEY, DisplayName TEXT, PrimaryPhone TEXT, Balance REAL, CurrencyRef TEXT)',
      "INSERT INTO Customers VALUES (1, 'Acme LLC', '0501', 120.5, 'USD'), (2, 'Bright Co', '0502', 0, 'USD')",
      'CREATE TABLE Vendors (Id INTEGER PRIMARY KEY, DisplayName TEXT, PrimaryPhone TEXT, Balance REAL, CurrencyRef TEXT)',
      "INSERT INTO Vendors VALUES (1, 'Paper Supply', '0601', 75, 'USD')",
      'CREATE TABLE Items (Id INTEGER PRIMARY KEY, Name TEXT, Sku TEXT, UnitPrice REAL, PurchaseCost REAL, QtyOnHand REAL)',
      "INSERT INTO Items VALUES (1, 'Pen', 'P-1', 2.5, 1.2, 100), (2, 'Notebook', 'N-1', 7, 4, 40)",
      'CREATE TABLE Accounts (Id INTEGER PRIMARY KEY, Name TEXT, AccountType TEXT, CurrentBalance REAL, CurrencyRef TEXT)',
      "INSERT INTO Accounts VALUES (1, 'Checking', 'Bank', 5000, 'USD')",
      'CREATE TABLE Invoices (Id INTEGER PRIMARY KEY, DocNumber TEXT, CustomerRef INTEGER, TotalAmt REAL, TxnDate TEXT)',
      "INSERT INTO Invoices VALUES (1, '1001', 1, 120.5, '2026-11-01')",
    ]);
    final r = await roles(f);
    expect(r['Customers'], TableRole.customers);
    expect(r['Vendors'], TableRole.suppliers);
    expect(r['Items'], TableRole.products);
    expect(r['Accounts'], TableRole.accounts);
    expect(r['Invoices']!.importable, isFalse, reason: 'history is never imported');
  });

  test('Odoo-style database: partners, products with stock, journals', () async {
    final f = await _db(dir, 'odoo.db', [
      'CREATE TABLE res_partner (id INTEGER PRIMARY KEY, name TEXT, phone TEXT, customer_rank INTEGER, supplier_rank INTEGER)',
      "INSERT INTO res_partner VALUES (1, 'عميل أودو', '0501', 1, 0), (2, 'مورد أودو', '0601', 0, 1)",
      'CREATE TABLE product_template (id INTEGER PRIMARY KEY, name TEXT, barcode TEXT, list_price REAL, standard_price REAL)',
      "INSERT INTO product_template VALUES (1, 'قلم', '6281', 2.5, 1.2), (2, 'دفتر', '6282', 7, 4)",
      'CREATE TABLE stock_quant (id INTEGER PRIMARY KEY, product_id INTEGER, quantity REAL)',
      'INSERT INTO stock_quant VALUES (1, 1, 100), (2, 2, 40)',
      'CREATE TABLE account_move (id INTEGER PRIMARY KEY, name TEXT, partner_id INTEGER, amount_total REAL, date TEXT)',
      "INSERT INTO account_move VALUES (1, 'INV/2026/0001', 1, 50, '2026-11-01')",
    ]);
    final r = await roles(f);
    expect(r['product_template'], TableRole.products);
    expect(r['stock_quant'], TableRole.stock);
    expect(r['res_partner']!.target, ImportTarget.parties);
    expect(r['account_move']!.importable, isFalse, reason: '${r['account_move']}');
  });
}
