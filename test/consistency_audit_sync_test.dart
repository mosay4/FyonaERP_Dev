// Consistency audit 08-12 — scenarios 1, 2: concurrent offline money/stock
// work on several devices must end identical on every device.
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_ledger/business_money.dart';

import 'support/consistency_audit_harness.dart';

void main() {
  late AuditFleet fleet;
  setUp(() => fleet = AuditFleet());
  tearDown(() => fleet.close());

  for (final saleFirst in [true, false]) {
    test('S1a: the same debt collected in full by two employees offline '
        '(${saleFirst ? 'A' : 'B'} reaches the server first); a third device '
        'catches up in one batch', () async {
      final a = await fleet.device('أحمد');
      final b = await fleet.device('سالم');
      final c = await fleet.device('المالك');
      final relay = fleet.relay;
      final till = await fleet.openAccount(a);
      final customer = await a.db.create(a.directory, auditCustomer, name: 'عميل');
      final debt = auditId();
      await a.ledger.recordOpeningDebt(a.access, a.party(auditCustomer, customer.id),
          commandId: debt, amountMinor: 10000, currency: 'SAR');
      await relay.settle([a, b, c]);

      final opA = await a.op(() => a.ledger.settle(a.access, a.party(auditCustomer, customer.id),
          commandId: auditId(), accountId: till, amountMinor: 10000, currency: 'SAR', invoiceId: debt));
      final opB = await b.op(() => b.ledger.settle(b.access, b.party(auditCustomer, customer.id),
          commandId: auditId(), accountId: till, amountMinor: 10000, currency: 'SAR', invoiceId: debt));
      final first = saleFirst ? a : b;
      final second = saleFirst ? b : a;
      await relay.push(first);
      await relay.push(second);
      await relay.pull(first);
      await relay.pull(second);
      await relay.settle([a, b, c]);

      final loser = saleFirst ? opB : opA;
      final winner = saleFirst ? opA : opB;
      for (final d in [a, b, c]) {
        expect(await d.balance(till), 10000, reason: 'till on $d');
        final row = (await d.rows('business_local_debts')).single;
        expect(row['paid_minor'], 10000, reason: 'paid on $d');
        expect(await d.db.syncOperationStatus(loser), 'rejected', reason: 'loser on $d');
        expect(await d.db.syncOperationStatus(winner), 'applied', reason: 'winner on $d');
      }
    });
  }

  test('S1b: the same cash withdrawn on two devices; a later deposit; the '
      'owner device that was offline catches up in one batch', () async {
    final a = await fleet.device('أحمد');
    final b = await fleet.device('سالم');
    final c = await fleet.device('المالك');
    final relay = fleet.relay;
    final till = await fleet.openAccount(a, opening: 10000);
    await relay.settle([a, b, c]);
    // c goes offline from here on.
    final opA = await a.op(() => a.ledger.move(a.access, commandId: auditId(), accountId: till, amountMinor: 10000, withdraw: true));
    final opB = await b.op(() => b.ledger.move(b.access, commandId: auditId(), accountId: till, amountMinor: 10000, withdraw: true));
    await relay.push(a); // A first
    await relay.push(b);
    await relay.pull(b); // B learns of A: its own withdrawal is cancelled
    await relay.pull(a);
    expect(await a.balance(till), 0);
    expect(await b.balance(till), 0);
    // Later, online, A deposits the day's takings.
    await a.ledger.move(a.access, commandId: auditId(), accountId: till, amountMinor: 10000, withdraw: false);
    await relay.settle([a, b]);
    // The owner's phone comes online and receives everything at once.
    await relay.settle([a, b, c]);

    final seen = <String, Object?>{};
    for (final d in [a, b, c]) {
      seen['$d'] = {
        'balance': await d.balance(till),
        'A': await d.db.syncOperationStatus(opA),
        'B': await d.db.syncOperationStatus(opB),
      };
    }
    printOnFailure('S1b per device: $seen');
    for (final d in [a, b, c]) {
      expect(await d.balance(till), 10000, reason: 'till on $d: $seen');
      expect(await d.db.syncOperationStatus(opB), 'rejected', reason: 'B withdrawal on $d: $seen');
    }
  });

  test('S1b2: two devices only — A withdraws (sent), then deposits offline '
      'before hearing of B\'s concurrent withdrawal', () async {
    final a = await fleet.device('أحمد');
    final b = await fleet.device('سالم');
    final relay = fleet.relay;
    final till = await fleet.openAccount(a, opening: 10000);
    await relay.settle([a, b]);
    final opA = await a.op(() => a.ledger.move(a.access, commandId: auditId(), accountId: till, amountMinor: 10000, withdraw: true));
    final opB = await b.op(() => b.ledger.move(b.access, commandId: auditId(), accountId: till, amountMinor: 10000, withdraw: true));
    await relay.push(a); // A's withdrawal reaches the server first
    await relay.push(b);
    await relay.pull(b); // B: its own withdrawal is cancelled
    // A, before pulling, records a deposit (still offline for receiving).
    await a.ledger.move(a.access, commandId: auditId(), accountId: till, amountMinor: 10000, withdraw: false);
    await relay.settle([a, b]);
    final seen = <String, Object?>{};
    for (final d in [a, b]) {
      seen['$d'] = {
        'balance': await d.balance(till),
        'A': await d.db.syncOperationStatus(opA),
        'B': await d.db.syncOperationStatus(opB),
        'notices': [for (final n in await d.db.syncNotices()) n.kind],
      };
    }
    printOnFailure('S1b2 per device: $seen');
    expect(await a.balance(till), await b.balance(till), reason: '$seen');
    expect(await a.db.syncOperationStatus(opB), await b.db.syncOperationStatus(opB), reason: '$seen');
  });

  test('S1c: the last stock sold on two devices; a later restock; the owner '
      'device that was offline catches up in one batch', () async {
    final a = await fleet.device('أحمد');
    final b = await fleet.device('سالم');
    final c = await fleet.device('المالك');
    final relay = fleet.relay;
    final product = await fleet.stockedProduct(a, 50);
    final customer = await a.db.create(a.directory, auditCustomer, name: 'قاسم');
    await relay.settle([a, b, c]);
    Future<Map<String, Object?>> sellAll(AuditDevice d) => d.ledger.issueCommerceDocument(
          d.access,
          kind: BusinessInvoiceKind.sale,
          commandId: auditId(),
          currency: 'YER_OLD',
          partyId: customer.id,
          lines: [
            CommerceIssueLine(description: 'منتج', quantity: '50', unitMinor: 500000, productId: product),
          ],
          payments: const [],
        );
    final first = await sellAll(a);
    final second = await sellAll(b);
    await relay.push(a);
    await relay.push(b);
    await relay.pull(b);
    await relay.pull(a);
    // Later, online, A restocks 50 from a supplier.
    final vendor = await a.db.create(a.directory, auditSupplier, name: 'مورد ثان');
    await a.ledger.issueCommerceDocument(
      a.access,
      kind: BusinessInvoiceKind.purchase,
      commandId: auditId(),
      currency: 'YER_OLD',
      partyId: vendor.id,
      lines: [CommerceIssueLine(description: 'منتج', quantity: '50', unitMinor: 300000, productId: product)],
      payments: const [],
    );
    await relay.settle([a, b]);
    await relay.settle([a, b, c]);

    final seen = <String, Object?>{};
    for (final d in [a, b, c]) {
      seen['$d'] = {
        'stock': await d.stock(product),
        'second_invoice_exists': await d.ledger.commerceInvoice(
                d.access, BusinessInvoiceKind.sale, second['id'] as String) !=
            null,
        'first_invoice_exists': await d.ledger.commerceInvoice(
                d.access, BusinessInvoiceKind.sale, first['id'] as String) !=
            null,
      };
    }
    printOnFailure('S1c per device: $seen');
    for (final d in [a, b, c]) {
      expect(await d.stock(product), 50, reason: 'stock on $d: $seen');
      expect(
        await d.ledger.commerceInvoice(d.access, BusinessInvoiceKind.sale, second['id'] as String),
        isNull,
        reason: 'B sale on $d: $seen',
      );
    }
  });

  test('S1d: two partial collections that together pay a sale invoice in '
      'full: balance 0 and status «paid» on every device', () async {
    final a = await fleet.device('أحمد');
    final b = await fleet.device('سالم');
    final relay = fleet.relay;
    final till = await fleet.openAccount(a);
    final party = (await a.db.create(a.directory, auditCustomer, name: 'محمد')).id;
    final invoice = (await a.ledger.issueCommerceDocument(
      a.access,
      kind: BusinessInvoiceKind.sale,
      commandId: auditId(),
      currency: 'SAR',
      partyId: party,
      lines: const [CommerceIssueLine(description: 'خدمة', quantity: '1', unitMinor: 10000, isService: true)],
      payments: const [],
    ))['id'] as String;
    await relay.settle([a, b]);
    await a.ledger.settle(a.access, a.party(auditCustomer, party),
        commandId: auditId(), accountId: till, amountMinor: 3000, currency: 'SAR', invoiceId: invoice);
    await b.ledger.settle(b.access, b.party(auditCustomer, party),
        commandId: auditId(), accountId: till, amountMinor: 7000, currency: 'SAR', invoiceId: invoice);
    await relay.settle([a, b]);
    final seen = <String, Object?>{};
    for (final d in [a, b]) {
      final row = (await d.rows('business_commerce_invoices')).single;
      final bal = (await d.rows('business_commerce_party_balances'));
      seen['$d'] = {
        'balance_minor': row['balance_minor'],
        'paid_minor': row['paid_minor'],
        'status': row['status'],
        'party_balance': [for (final r in bal) {'paid': r['paid_minor'], 'amount': r['amount_minor'], 'status': r['status']}],
        'till': await d.balance(till),
      };
    }
    printOnFailure('S1d per device: $seen');
    for (final d in [a, b]) {
      final row = (await d.rows('business_commerce_invoices')).single;
      expect(row['balance_minor'], 0, reason: '$seen');
      expect(row['paid_minor'], 10000, reason: '$seen');
      expect(await d.balance(till), 10000, reason: '$seen');
      expect(row['status'], 'paid', reason: 'invoice status on $d: $seen');
      for (final r in await d.rows('business_commerce_party_balances')) {
        expect(r['status'], 'paid', reason: 'party balance status on $d: $seen');
      }
    }
  });

  test('S1e: a sale invoice over-collected on two devices; the second device '
      'also made an unrelated collection into the same till afterwards', () async {
    final a = await fleet.device('أحمد');
    final b = await fleet.device('سالم');
    final relay = fleet.relay;
    final till = await fleet.openAccount(a);
    final party = (await a.db.create(a.directory, auditCustomer, name: 'محمد')).id;
    final other = (await a.db.create(a.directory, auditCustomer, name: 'علي')).id;
    final invoice = (await a.ledger.issueCommerceDocument(
      a.access,
      kind: BusinessInvoiceKind.sale,
      commandId: auditId(),
      currency: 'SAR',
      partyId: party,
      lines: const [CommerceIssueLine(description: 'خدمة', quantity: '1', unitMinor: 10000, isService: true)],
      payments: const [],
    ))['id'] as String;
    final otherDebt = auditId();
    await a.ledger.recordOpeningDebt(a.access, a.party(auditCustomer, other),
        commandId: otherDebt, amountMinor: 500, currency: 'SAR');
    await relay.settle([a, b]);
    final opA = await a.op(() => a.ledger.settle(a.access, a.party(auditCustomer, party),
        commandId: auditId(), accountId: till, amountMinor: 10000, currency: 'SAR', invoiceId: invoice));
    final opB = await b.op(() => b.ledger.settle(b.access, b.party(auditCustomer, party),
        commandId: auditId(), accountId: till, amountMinor: 6000, currency: 'SAR', invoiceId: invoice));
    // Unrelated: B collects 500 from another customer into the same till.
    final opB2 = await b.op(() => b.ledger.settle(b.access, b.party(auditCustomer, other),
        commandId: auditId(), accountId: till, amountMinor: 500, currency: 'SAR', invoiceId: otherDebt));
    await relay.push(a);
    await relay.push(b);
    await relay.settle([a, b]);
    final seen = <String, Object?>{};
    for (final d in [a, b]) {
      seen['$d'] = {
        'till': await d.balance(till),
        'A': await d.db.syncOperationStatus(opA),
        'B': await d.db.syncOperationStatus(opB),
        'B2_unrelated': await d.db.syncOperationStatus(opB2),
        'other_paid': (await d.rows('business_local_debts')).single['paid_minor'],
        'notices': [for (final n in await d.db.syncNotices()) n.kind],
      };
    }
    printOnFailure('S1e per device: $seen');
    for (final d in [a, b]) {
      expect(await d.balance(till), 10500, reason: '$seen');
      expect(await d.db.syncOperationStatus(opB), 'rejected', reason: '$seen');
      expect(await d.db.syncOperationStatus(opB2), 'applied', reason: 'unrelated op on $d: $seen');
    }
  });

  test('S2: an operation delivered twice, and a payment delivered before '
      'the debt it pays (separate batches), end like in-order delivery', () async {
    final a = await fleet.device('أحمد');
    final b = await fleet.device('سالم');
    final relay = fleet.relay;
    final till = await fleet.openAccount(a);
    final customer = await a.db.create(a.directory, auditCustomer, name: 'عميل');
    final setup = await relay.push(a);
    final debt = auditId();
    final opDebt = await a.op(() => a.ledger.recordOpeningDebt(a.access, a.party(auditCustomer, customer.id),
        commandId: debt, amountMinor: 10000, currency: 'SAR'));
    final opPay = await a.op(() => a.ledger.settle(a.access, a.party(auditCustomer, customer.id),
        commandId: auditId(), accountId: till, amountMinor: 4000, currency: 'SAR', invoiceId: debt));
    await relay.push(a);
    final payloads = {for (final e in relay.ops.entries) e.key: e.value};
    BusinessSyncDelivery item(String id) => (
          id: id,
          seq: payloads[id]!.seq,
          kind: 'ops',
          branchId: payloads[id]!.branch,
          payload: payloads[id]!.payload,
        );
    // b: setup in order, then the payment, then the payment again, then the
    // debt, then everything again.
    await b.db.syncApply([for (final id in setup) item(id)], drained: false, head: payloads[setup.last]!.seq);
    await b.db.syncApply([item(opPay)], drained: false, head: payloads[opPay]!.seq);
    await b.db.syncApply([item(opPay)], drained: false, head: payloads[opPay]!.seq);
    await b.db.syncApply([item(opDebt)], drained: false, head: payloads[opPay]!.seq);
    await b.db.syncApply([for (final id in payloads.keys) item(id)], drained: true, head: relay.head);

    final rowA = (await a.rows('business_local_debts')).single;
    final rowB = (await b.rows('business_local_debts')).single;
    printOnFailure('S2 a=$rowA\nb=$rowB');
    expect(await b.balance(till), await a.balance(till));
    expect(await a.balance(till), 4000);
    expect(rowB['paid_minor'], rowA['paid_minor']);
    expect(rowB['total_minor'], rowA['total_minor']);
    expect((await b.rows('business_local_payment_parts')).length, 1);
    expect(await b.db.syncNotices(), isEmpty);
  });
}
