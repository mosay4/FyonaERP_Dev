// Consistency audit 08-12 — scenarios 3 and 6: the owner edits or deletes
// an invoice offline while an employee records a payment on it offline
// (and the offline payment reaches the server after the other device moved
// on). Every device must agree, and the agreed state must be coherent.
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_party.dart';
import 'package:fyona_flutter/features/core_business/data/local_ledger/business_money.dart';

import 'support/consistency_audit_harness.dart';

void main() {
  late AuditFleet fleet;
  setUp(() => fleet = AuditFleet());
  tearDown(() => fleet.close());

  Future<
      ({
        AuditDevice owner,
        AuditDevice staff,
        String till,
        String party,
        String debt,
      })> openingSetup() async {
    final owner = await fleet.device('المالك');
    final staff = await fleet.device('الموظف');
    final till = await fleet.openAccount(owner);
    final party = (await owner.db.create(owner.directory, auditCustomer, name: 'عميل')).id;
    final debt = auditId();
    await owner.ledger.recordOpeningDebt(owner.access, owner.party(auditCustomer, party),
        commandId: debt, amountMinor: 10000, currency: 'SAR');
    await fleet.relay.settle([owner, staff]);
    return (owner: owner, staff: staff, till: till, party: party, debt: debt);
  }

  Future<void> race(AuditDevice first, AuditDevice second) async {
    await fleet.relay.push(first);
    await fleet.relay.push(second);
    await fleet.relay.settle([first, second]);
  }

  for (final ownerFirst in [true, false]) {
    final order = ownerFirst ? 'owner first' : 'employee first';
    test('S3a: owner deletes an opening debt while the employee collects '
        '4,000 on it ($order)', () async {
      final s = await openingSetup();
      final revision = (await s.owner.rows('business_local_debts')).single['revision'] as int;
      await s.owner.ledger.deleteOpeningDebt(
        s.owner.access,
        DirectoryDebtInvoiceReference(party: s.owner.party(auditCustomer, s.party), id: s.debt),
        commandId: auditId(),
        revision: revision,
      );
      await s.staff.ledger.settle(s.staff.access, s.staff.party(auditCustomer, s.party),
          commandId: auditId(), accountId: s.till, amountMinor: 4000, currency: 'SAR', invoiceId: s.debt);
      await race(ownerFirst ? s.owner : s.staff, ownerFirst ? s.staff : s.owner);
      final seen = <String, Object?>{};
      for (final d in [s.owner, s.staff]) {
        final row = (await d.rows('business_local_debts')).single;
        seen['$d'] = {
          'cancelled': row['cancelled_us'] != null,
          'paid': row['paid_minor'],
          'till': await d.balance(s.till),
          'visible_debts': (await d.ledger.debts(d.access, d.party(auditCustomer, s.party))).length,
          'notices': [for (final n in await d.db.syncNotices()) n.kind],
        };
      }
      printOnFailure('S3a ($order): $seen');
      expect('${seen['${s.owner}']}'.replaceAll(RegExp(r'notices: \[[^\]]*\]'), ''),
          '${seen['${s.staff}']}'.replaceAll(RegExp(r'notices: \[[^\]]*\]'), ''),
          reason: 'devices disagree: $seen');
      for (final d in [s.owner, s.staff]) {
        final row = (await d.rows('business_local_debts')).single;
        final cancelled = row['cancelled_us'] != null;
        final till = await d.balance(s.till);
        // Coherent: a cancelled debt keeps no collection in the till; a live
        // debt's collections are all in the till.
        if (cancelled) {
          expect(till, 0, reason: 'cancelled debt but its collection stays in the till on $d: $seen');
        } else {
          expect(till, row['paid_minor'], reason: 'on $d: $seen');
        }
      }
    });

    test('S3b / S6: owner lowers an opening debt 100 → 80 while the employee '
        'collects 30 on it offline ($order)', () async {
      final s = await openingSetup();
      final revision = (await s.owner.rows('business_local_debts')).single['revision'] as int;
      await s.owner.ledger.editOpeningDebt(
        s.owner.access,
        DirectoryDebtInvoiceReference(party: s.owner.party(auditCustomer, s.party), id: s.debt),
        commandId: auditId(),
        itemId: s.debt,
        revision: revision,
        line: BusinessOpeningDebtLine('1', '80'),
      );
      await s.staff.ledger.settle(s.staff.access, s.staff.party(auditCustomer, s.party),
          commandId: auditId(), accountId: s.till, amountMinor: 3000, currency: 'SAR', invoiceId: s.debt);
      await race(ownerFirst ? s.owner : s.staff, ownerFirst ? s.staff : s.owner);
      final seen = <String, Object?>{};
      for (final d in [s.owner, s.staff]) {
        final row = (await d.rows('business_local_debts')).single;
        seen['$d'] = {
          'total': row['total_minor'],
          'paid': row['paid_minor'],
          'unit': row['opening_unit_minor'],
          'revision': row['revision'],
          'edits': (await d.rows('business_opening_debt_edits')).length,
          'till': await d.balance(s.till),
          'notices': [for (final n in await d.db.syncNotices()) n.kind],
        };
      }
      printOnFailure('S3b ($order): $seen');
      for (final d in [s.owner, s.staff]) {
        final row = (await d.rows('business_local_debts')).single;
        expect(row['total_minor'], 8000, reason: 'owner edit lost on $d: $seen');
        expect(row['paid_minor'], 3000, reason: '$seen');
        expect(await d.balance(s.till), 3000, reason: '$seen');
      }
    });

    test('S3c: owner deletes a sale invoice while the employee collects '
        '4,000 on it offline ($order)', () async {
      final owner = await fleet.device('المالك');
      final staff = await fleet.device('الموظف');
      final till = await fleet.openAccount(owner);
      final party = (await owner.db.create(owner.directory, auditCustomer, name: 'محمد')).id;
      final invoice = (await owner.ledger.issueCommerceDocument(
        owner.access,
        kind: BusinessInvoiceKind.sale,
        commandId: auditId(),
        currency: 'SAR',
        partyId: party,
        lines: const [CommerceIssueLine(description: 'خدمة', quantity: '1', unitMinor: 10000, isService: true)],
        payments: const [],
      ))['id'] as String;
      await fleet.relay.settle([owner, staff]);
      await owner.ledger.deleteOpeningDebt(
        owner.access,
        DirectoryDebtInvoiceReference(party: owner.party(auditCustomer, party), id: invoice),
        commandId: auditId(),
        revision: 0,
      );
      await staff.ledger.settle(staff.access, staff.party(auditCustomer, party),
          commandId: auditId(), accountId: till, amountMinor: 4000, currency: 'SAR', invoiceId: invoice);
      await race(ownerFirst ? owner : staff, ownerFirst ? staff : owner);
      final seen = <String, Object?>{};
      for (final d in [owner, staff]) {
        final row = (await d.rows('business_commerce_invoices')).single;
        seen['$d'] = {
          'deleted': row['deleted_us'] != null,
          'status': row['status'],
          'balance': row['balance_minor'],
          'paid': row['paid_minor'],
          'till': await d.balance(till),
          'notices': [for (final n in await d.db.syncNotices()) n.kind],
        };
      }
      printOnFailure('S3c ($order): $seen');
      expect('${seen['${owner}']}'.replaceAll(RegExp(r'notices: \[[^\]]*\]'), ''),
          '${seen['${staff}']}'.replaceAll(RegExp(r'notices: \[[^\]]*\]'), ''),
          reason: 'devices disagree: $seen');
      for (final d in [owner, staff]) {
        final row = (await d.rows('business_commerce_invoices')).single;
        if (row['deleted_us'] != null) {
          expect(await d.balance(till), 0, reason: '$seen');
        } else {
          expect(await d.balance(till), row['paid_minor'], reason: '$seen');
          expect(row['balance_minor'], 10000 - (row['paid_minor'] as int), reason: '$seen');
        }
      }
    });
  }
}
