// Consistency audit 08-12 — scenarios 4 and 5: several linked customers and
// suppliers worked on concurrently by several devices (the debt copy each
// party receives is built from debts()+sharedDetails() on the publishing
// device), and employee payroll/debts recorded on two devices offline.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/core_business/data/local_ledger/business_money.dart';

import 'support/consistency_audit_harness.dart';

void main() {
  late AuditFleet fleet;
  setUp(() => fleet = AuditFleet());
  tearDown(() => fleet.close());

  /// What [d] would publish to [party]: per-currency totals and operations.
  Future<Map<String, Object?>> shareView(AuditDevice d, DirectoryPartyKind kind, String party) async {
    final ref = d.party(kind, party);
    final rows = await d.ledger.debts(d.access, ref);
    final details = await d.ledger.sharedDetails(d.access, ref, [for (final r in rows) r['id'] as String]);
    final totals = <String, List<int>>{};
    for (final r in rows) {
      final t = totals.putIfAbsent(r['currency'] as String, () => [0, 0, 0]);
      t[0] += r['total_minor'] as int;
      t[1] += r['paid_minor'] as int;
      t[2] += r['remaining_minor'] as int;
    }
    final payments = details['payments'] as Map;
    return {
      'totals': (totals.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))
          .map((e) => '${e.key}:${e.value}')
          .toList(),
      'ops': [
        for (final r in (rows.toList()..sort((a, b) => '${a['id']}'.compareTo('${b['id']}'))))
          {
            'id': r['id'],
            'total': r['total_minor'],
            'paid': r['paid_minor'],
            'remaining': r['remaining_minor'],
            'payments': [
              for (final p in (payments[r['id']] as List? ?? const []))
                '${(p as Map)['currency']}:${p['amount_minor']}'
            ]..sort(),
          },
      ],
    };
  }

  test('S4: two customers and a supplier, three devices working offline at '
      'once: every device would publish the same copy to each party, the '
      'copies add up, and no party sees another party\'s operations', () async {
    final owner = await fleet.device('المالك');
    final a = await fleet.device('أحمد');
    final b = await fleet.device('سالم');
    final relay = fleet.relay;
    final sar = await fleet.openAccount(owner, opening: 100000);
    final yer = await fleet.openAccount(owner, currency: 'YER_OLD', name: 'صندوق ريال');
    final x = (await owner.db.create(owner.directory, auditCustomer, name: 'زبون س')).id;
    final y = (await owner.db.create(owner.directory, auditCustomer, name: 'زبون ص')).id;
    final s = (await owner.db.create(owner.directory, auditSupplier, name: 'مورد ع')).id;
    final xSar = auditId(), xYer = auditId(), ySar = auditId(), sSar = auditId();
    await owner.ledger.recordOpeningDebt(owner.access, owner.party(auditCustomer, x), commandId: xSar, amountMinor: 10000, currency: 'SAR');
    await owner.ledger.recordOpeningDebt(owner.access, owner.party(auditCustomer, x), commandId: xYer, amountMinor: 500000, currency: 'YER_OLD');
    await owner.ledger.recordOpeningDebt(owner.access, owner.party(auditCustomer, y), commandId: ySar, amountMinor: 20000, currency: 'SAR');
    await owner.ledger.recordOpeningDebt(owner.access, owner.party(auditSupplier, s), commandId: sSar, amountMinor: 15000, currency: 'SAR');
    final xInvoice = (await owner.ledger.issueCommerceDocument(
      owner.access,
      kind: BusinessInvoiceKind.sale,
      commandId: auditId(),
      currency: 'SAR',
      partyId: x,
      lines: const [CommerceIssueLine(description: 'خدمة', quantity: '1', unitMinor: 6000, isService: true)],
      payments: const [],
    ))['id'] as String;
    await relay.settle([owner, a, b]);

    // All three offline at once.
    await a.ledger.settle(a.access, a.party(auditCustomer, x), commandId: auditId(), accountId: sar, amountMinor: 4000, currency: 'SAR', invoiceId: xSar);
    await a.ledger.settle(a.access, a.party(auditCustomer, x), commandId: auditId(), accountId: sar, amountMinor: 1000, currency: 'SAR', invoiceId: xInvoice);
    await b.ledger.settle(b.access, b.party(auditCustomer, x), commandId: auditId(), accountId: sar, amountMinor: 2000, currency: 'SAR', invoiceId: xSar);
    await b.ledger.settle(b.access, b.party(auditCustomer, x), commandId: auditId(), accountId: yer, amountMinor: 200000, currency: 'YER_OLD', invoiceId: xYer);
    await b.ledger.settle(b.access, b.party(auditCustomer, y), commandId: auditId(), accountId: sar, amountMinor: 20000, currency: 'SAR', invoiceId: ySar);
    await b.ledger.settle(b.access, b.party(auditSupplier, s), commandId: auditId(), accountId: sar, amountMinor: 5000, currency: 'SAR', invoiceId: sSar);
    await owner.ledger.settle(owner.access, owner.party(auditCustomer, x), commandId: auditId(), accountId: sar, amountMinor: 2500, currency: 'SAR', invoiceId: xInvoice);
    await owner.ledger.recordOpeningDebt(owner.access, owner.party(auditCustomer, y), commandId: auditId(), amountMinor: 3000, currency: 'SAR');
    await relay.push(b);
    await relay.push(owner);
    await relay.push(a);
    await relay.settle([owner, a, b]);

    final views = <String, Map<String, Object?>>{};
    for (final d in [owner, a, b]) {
      views['$d'] = {
        'x': await shareView(d, auditCustomer, x),
        'y': await shareView(d, auditCustomer, y),
        's': await shareView(d, auditSupplier, s),
        'sar': await d.balance(sar),
        'yer': await d.balance(yer),
      };
    }
    final reference = jsonEncode(views['$owner']);
    printOnFailure(const JsonEncoder.withIndent(' ').convert(views));
    for (final d in [a, b]) {
      expect(jsonEncode(views['$d']), reference, reason: 'copy differs on $d');
    }
    final xv = views['$owner']!['x'] as Map;
    expect(xv['totals'], ['SAR:[16000, 9500, 6500]', 'YER_OLD:[500000, 200000, 300000]']);
    final yv = views['$owner']!['y'] as Map;
    expect(yv['totals'], ['SAR:[23000, 20000, 3000]']);
    final sv = views['$owner']!['s'] as Map;
    expect(sv['totals'], ['SAR:[15000, 5000, 10000]']);
    // Isolation: each copy holds only its own party's operations.
    final xIds = {for (final o in xv['ops'] as List) (o as Map)['id']};
    expect(xIds, {xSar, xYer, xInvoice});
    expect({for (final o in yv['ops'] as List) (o as Map)['id']}.intersection(xIds), isEmpty);
    expect({for (final o in sv['ops'] as List) (o as Map)['id']}, {sSar});
    // Money: 100000 + 4000 + 1000 + 2000 + 20000 - 5000 + 2500.
    expect(views['$owner']!['sar'], 124500);
    expect(views['$owner']!['yer'], 200000);
  });

  test('S5a: the same salary paid from the same till on two owner devices '
      'offline: one is cancelled everywhere with its payroll and receipt', () async {
    final o1 = await fleet.device('المالك - الهاتف');
    final o2 = await fleet.device('المالك - اللوحي');
    final relay = fleet.relay;
    final till = await fleet.openAccount(o1, opening: 10000);
    final employee = (await o1.db.createLocalEmployee(o1.directory, {'full_name': 'خالد'}))['id'] as String;
    await relay.settle([o1, o2]);
    final op1 = await o1.op(() => o1.ledger.payEmployeeSalary(o1.access, commandId: auditId(), employeeId: employee, amountMinor: 8000, currency: 'SAR', accountId: till, period: '2026-12'));
    final op2 = await o2.op(() => o2.ledger.payEmployeeSalary(o2.access, commandId: auditId(), employeeId: employee, amountMinor: 8000, currency: 'SAR', accountId: till, period: '2026-12'));
    await relay.push(o2);
    await relay.push(o1);
    await relay.settle([o1, o2]);
    final seen = <String, Object?>{};
    for (final d in [o1, o2]) {
      seen['$d'] = {
        'till': await d.balance(till),
        'payroll': (await d.rows('business_employee_payroll')).length,
        'receipts': (await d.rows('business_employee_receipts')).length,
        'op1': await d.db.syncOperationStatus(op1),
        'op2': await d.db.syncOperationStatus(op2),
      };
    }
    printOnFailure('S5a: $seen');
    for (final d in [o1, o2]) {
      expect(await d.balance(till), 2000, reason: '$seen');
      expect((await d.rows('business_employee_payroll')).length, 1, reason: '$seen');
      expect((await d.rows('business_employee_receipts')).length, 1, reason: '$seen');
      expect(await d.db.syncOperationStatus(op1), 'rejected', reason: '$seen');
    }
  });

  test('S5b: an employee debt settled on two devices offline beyond what '
      'is left; and two partial settlements that close it', () async {
    final o1 = await fleet.device('المالك - الهاتف');
    final o2 = await fleet.device('المالك - اللوحي');
    final relay = fleet.relay;
    final till = await fleet.openAccount(o1, opening: 0);
    final employee = (await o1.db.createLocalEmployee(o1.directory, {'full_name': 'خالد'}))['id'] as String;
    final debt = auditId();
    await o1.ledger.createEmployeeDebt(o1.access, commandId: debt, employeeId: employee, amountMinor: 5000, currency: 'SAR');
    final debt2 = auditId();
    await o1.ledger.createEmployeeDebt(o1.access, commandId: debt2, employeeId: employee, amountMinor: 5000, currency: 'SAR');
    await relay.settle([o1, o2]);
    // Overpay: 5000 + 3000 against 5000 left.
    final op1 = await o1.op(() => o1.ledger.settleEmployeeDebt(o1.access, commandId: auditId(), debtId: debt, amountMinor: 5000, accountId: till));
    final op2 = await o2.op(() => o2.ledger.settleEmployeeDebt(o2.access, commandId: auditId(), debtId: debt, amountMinor: 3000, accountId: till));
    // Two partial settlements that close debt2: 3000 + 2000.
    await o1.ledger.settleEmployeeDebt(o1.access, commandId: auditId(), debtId: debt2, amountMinor: 3000, accountId: till);
    await o2.ledger.settleEmployeeDebt(o2.access, commandId: auditId(), debtId: debt2, amountMinor: 2000, accountId: till);
    await relay.push(o1);
    await relay.push(o2);
    await relay.settle([o1, o2]);
    final seen = <String, Object?>{};
    for (final d in [o1, o2]) {
      seen['$d'] = {
        'till': await d.balance(till),
        'debts': [
          for (final r in await d.rows('business_employee_debts'))
            {'id': r['debt_id'] == debt ? 'debt' : 'debt2', 'remaining': r['remaining_minor'], 'closed': r['closed_us'] != null}
        ],
        'legs': (await d.rows('business_employee_debt_legs')).length,
        'receipts': (await d.rows('business_employee_receipts')).length,
        'op1': await d.db.syncOperationStatus(op1),
        'op2': await d.db.syncOperationStatus(op2),
      };
    }
    printOnFailure('S5b: $seen');
    expect('${seen['$o1']}', '${seen['$o2']}', reason: 'devices disagree');
    for (final d in [o1, o2]) {
      expect(await d.balance(till), 10000, reason: '$seen');
      expect(await d.db.syncOperationStatus(op2), 'rejected', reason: '$seen');
      for (final r in await d.rows('business_employee_debts')) {
        expect(r['remaining_minor'], 0, reason: '$seen');
        expect(r['closed_us'], isNotNull, reason: 'a fully settled employee debt stays open on $d: $seen');
      }
    }
  });

  test('S5c: the same command id replayed on a second device (e.g. a retried '
      'request from a restored copy) is counted once', () async {
    final o1 = await fleet.device('المالك - الهاتف');
    final o2 = await fleet.device('المالك - اللوحي');
    final relay = fleet.relay;
    final till = await fleet.openAccount(o1, opening: 10000);
    final employee = (await o1.db.createLocalEmployee(o1.directory, {'full_name': 'خالد'}))['id'] as String;
    await relay.settle([o1, o2]);
    final command = auditId();
    await o1.ledger.payEmployeeSalary(o1.access, commandId: command, employeeId: employee, amountMinor: 3000, currency: 'SAR', accountId: till);
    await o2.ledger.payEmployeeSalary(o2.access, commandId: command, employeeId: employee, amountMinor: 3000, currency: 'SAR', accountId: till);
    await relay.settle([o1, o2]);
    final seen = {for (final d in [o1, o2]) '$d': await d.balance(till)};
    printOnFailure('S5c: $seen');
    for (final d in [o1, o2]) {
      expect(await d.balance(till), 7000, reason: 'salary counted twice on $d: $seen');
      expect((await d.rows('business_employee_payroll')).length, 1);
    }
  });
}
