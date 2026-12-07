import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_party.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/personal/data/peer_store.dart';
import 'package:uuid/uuid.dart';

import 'support/directory_test_keys.dart';

const _customer = DirectoryPartyKind.customer;
String _id() => const Uuid().v4();

/// Owner 07-12: a shared debt opened at the customer «with no details at
/// all» (product, quantity, unit price, total), an inventory invoice showed
/// «paid in full», and a new section never reached the customer.
void main() {
  final workspace = DirectoryWorkspace(
    server: 'http://localhost:18083/api/v1',
    accountId: _id(),
    organizationId: _id(),
  );
  final scope = DirectoryAccess(
    workspace: workspace,
    branchId: _id(),
    readable: {_customer},
    writable: {_customer},
  );
  final access = BusinessLedgerAccess(scope, BusinessLedgerAction.values.toSet());
  late Directory root;
  late DirectoryDatabase db;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('fyona-share-details-');
    db = await DirectoryDatabase.open(
      root: root,
      workspace: workspace,
      keys: FixtureDirectoryKeys(),
    );
  });
  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });

  test('quick product, inventory product with a partial payment, and a section reach the customer copy', () async {
    final till = _id();
    await db.ledger.createAccount(
      access,
      commandId: till,
      bankName: 'Cash',
      accountName: 'Cash',
      accountNumber: '1',
      currency: 'YER_OLD',
      openingMinor: 0,
    );
    final row = await db.create(scope, _customer, name: 'محمد');
    final party = DirectoryPartyReference(scope: scope, kind: _customer, id: row.id);
    final product = (await db.ledger.createCommerceProduct(
      access,
      commandId: _id(),
      name: 'شاي',
      unit: 'كرتون',
      price: 150,
      stock: 10,
      prices: [
        {'currency': 'YER_OLD', 'price': 150},
      ],
    ))['id'] as String;
    final groupId = _id();
    await db.createGroup(scope, _customer, row.id, 'قسم جديد', commandId: groupId);

    final quick = await db.ledger.issueCommerceDocument(
      access,
      kind: BusinessInvoiceKind.sale,
      commandId: _id(),
      currency: 'YER_OLD',
      partyId: row.id,
      lines: const [
        CommerceIssueLine(
          description: 'منتج سريع',
          quantity: '3',
          unitMinor: 15000,
          isService: true,
        ),
      ],
      payments: const [],
    );
    final stock = await db.ledger.issueCommerceDocument(
      access,
      kind: BusinessInvoiceKind.sale,
      commandId: _id(),
      currency: 'YER_OLD',
      partyId: row.id,
      groupId: groupId,
      lines: [
        CommerceIssueLine(
          description: 'شاي',
          quantity: '2',
          unitMinor: 15000,
          productId: product,
        ),
      ],
      payments: [
        CommerceIssuePayment(
          accountId: till,
          originalMinor: 10000,
          paymentCurrency: 'YER_OLD',
        ),
      ],
    );

    final rows = await db.ledger.debts(access, party);
    final byId = {for (final r in rows) r['id']: r};
    expect(byId[stock['id']]!['remaining_minor'], 20000,
        reason: 'inventory invoice keeps its unpaid remainder');
    expect(byId[stock['id']]!['paid_minor'], 10000);
    expect(byId[quick['id']]!['remaining_minor'], 45000);

    final details = await db.ledger.sharedDetails(
      access,
      party,
      [for (final r in rows) r['id'] as String],
    );
    final lines = details['lines'] as Map;
    expect((lines[quick['id']] as List).single, {
      'name': 'منتج سريع',
      'qty': '3',
      'unit_minor': 15000,
      'total_minor': 45000,
    });
    expect((lines[stock['id']] as List).single['name'], 'شاي');
    expect((lines[stock['id']] as List).single['unit'], 'كرتون');
    expect((lines[stock['id']] as List).single['total_minor'], 30000);
    expect(((details['payments'] as Map)[stock['id']] as List).single['amount_minor'], 10000);
    expect((details['groups'] as List).single['name'], 'قسم جديد');

    // The customer's views, built from such a copy.
    final snapshot = <String, dynamic>{
      'kind': 'customer',
      'debts': [
        {'currency': 'YER_OLD', 'remaining_minor': 65000, 'paid_minor': 10000},
      ],
      'operations': [
        for (final r in rows)
          {
            'id': 'op-${r['id']}',
            'number': r['number'],
            'date': r['invoice_date'],
            'currency': r['currency'],
            'total_minor': r['total_minor'],
            'remaining_minor': r['remaining_minor'],
            'paid_minor': r['paid_minor'],
            if (r['group_id'] != null) 'group_id': 'g1',
            'items': lines[r['id']] ?? const [],
            'payments': (details['payments'] as Map)[r['id']] ?? const [],
          },
      ],
      'groups': [
        {'id': 'g1', 'name': 'قسم جديد'},
      ],
    };
    final overview = PeerDebtViews.overview(snapshot, 'link');
    expect((overview['groups'] as List).single, {'id': 'g1', 'name': 'قسم جديد', 'count': 1});
    final individual = overview['individual'] as List;
    expect(individual.single['id'], 'op-${quick['id']}');
    expect(individual.single['items'].single['name'], 'منتج سريع');
    expect(individual.single['items'].single['qty'], '3');
    expect(individual.single['items'].single['price'], '150.00');
    expect(individual.single['items'].single['total'], '450.00');
    final section = PeerDebtViews.overview(snapshot, 'link', groupId: 'g1');
    final inSection = (section['individual'] as List).single;
    expect(inSection['status'], 'partial');
    expect(inSection['remaining'], '200.00');
    expect(section['remaining_total'], '200.00');
    expect(inSection['payments'].single['amount'], '100.00');
  }, skip: false);
}
