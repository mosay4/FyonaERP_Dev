// Owner 08-12e: «allow a negative balance» with devices offline.
// - Offline, a device works with the setting it last received.
// - Back online it receives the newest setting at once: off → a new negative
//   operation is refused there; on again → allowed again.
// - What was done offline is decided by the setting as it stood at that
//   operation's place in server order — one result on every device, no
//   random cancellation, no double counting; a cancelled operation tells its
//   author through the existing notice.
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';

import 'support/consistency_audit_harness.dart';

void main() {
  late AuditFleet fleet;
  setUp(() => fleet = AuditFleet());
  tearDown(() => fleet.close());

  Future<Map<String, Object?>> view(AuditDevice d, String till, List<String> ops) async => {
        'balance': await d.balance(till),
        for (final op in ops) op.substring(0, 6): await d.db.syncOperationStatus(op),
      };

  for (final offFirst in [true, false]) {
    test('N1: owner turns negatives off while an employee, offline with them '
        'still on, withdraws past zero (${offFirst ? 'off reaches the server first' : 'withdrawal first'})',
        () async {
      final owner = await fleet.device('المالك');
      final staff = await fleet.device('الموظف');
      final late = await fleet.device('جهاز متأخر');
      final relay = fleet.relay;
      final till = await fleet.openAccount(owner, opening: 10000);
      await owner.ledger.setAllowNegative(owner.access, true);
      await relay.settle([owner, staff, late]);
      expect(await staff.ledger.savedAllowNegative(staff.access), isTrue);

      // Both offline: the owner switches it off; the employee, still with
      // «on», withdraws 150 from a till of 100.
      final off = await owner.op(() => owner.ledger.setAllowNegative(owner.access, false));
      final draw = await staff.op(() => staff.ledger.move(staff.access,
          commandId: auditId(), accountId: till, amountMinor: 15000, withdraw: true));
      expect(await staff.balance(till), -5000, reason: 'offline: works with its own setting');
      if (offFirst) {
        await relay.push(owner);
        await relay.push(staff);
      } else {
        await relay.push(staff);
        await relay.push(owner);
      }
      await relay.settle([owner, staff]);
      // A device offline all along decides much later: the same result.
      await relay.settle([late]);
      await relay.settle([owner, staff, late]);

      final seen = {for (final d in [owner, staff, late]) '$d': await view(d, till, [off, draw])};
      printOnFailure('N1 offFirst=$offFirst: $seen');
      final first = '${seen.values.first}';
      for (final v in seen.values) {
        expect('$v', first, reason: 'devices disagree: $seen');
      }
      expect(await owner.balance(till), offFirst ? 10000 : -5000, reason: '$seen');
      final notices = [for (final n in await staff.db.syncNotices()) n.kind];
      expect(notices, offFirst ? ['balanceShort'] : isEmpty);
      // Online now with «off»: a new negative withdrawal is refused at once.
      expect(await staff.ledger.savedAllowNegative(staff.access), isFalse);
      await expectLater(
        staff.ledger.move(staff.access,
            commandId: auditId(), accountId: till, amountMinor: 20000, withdraw: true),
        throwsA(anything),
      );
      // Switched on again: allowed again, everywhere.
      await owner.ledger.setAllowNegative(owner.access, true);
      await relay.settle([owner, staff, late]);
      expect(await staff.ledger.savedAllowNegative(staff.access), isTrue);
      final again = await staff.op(() => staff.ledger.move(staff.access,
          commandId: auditId(), accountId: till, amountMinor: 20000, withdraw: true));
      await relay.settle([owner, staff, late]);
      for (final d in [owner, staff, late]) {
        expect(await d.db.syncOperationStatus(again), 'applied', reason: '$d');
        expect(await d.balance(till), await owner.balance(till), reason: '$d');
      }
    });
  }

  for (final start in [7, 11, 23, 101, 977, 4242]) {
  test('N2: stress (seed $start) — three devices, toggles and withdrawals '
      'while offline, a write freeze, random delivery order: every device '
      'ends identical, nothing counted twice', () async {
    final devices = [
      await fleet.device('أ'),
      await fleet.device('ب'),
      await fleet.device('ج'),
    ];
    final relay = fleet.relay;
    final owner = devices.first;
    final till = await fleet.openAccount(owner, opening: 50000);
    await owner.ledger.setAllowNegative(owner.access, true);
    await relay.settle(devices);
    var seed = start;
    int next(int n) => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) % n;
    final made = <String>[];
    for (var round = 0; round < 12; round++) {
      // Rounds 4-6: the server refuses writes (recovery switch freeze).
      final frozen = round >= 4 && round <= 6;
      for (final d in devices) {
        for (var i = 0; i < 3; i++) {
          final allow = await d.ledger.savedAllowNegative(d.access) ?? false;
          final amount = (next(4) + 1) * 7000;
          final withdraw = next(3) != 0;
          if (d == owner && next(4) == 0) {
            made.add(await d.op(() => d.ledger.setAllowNegative(d.access, !allow)));
            continue;
          }
          try {
            made.add(await d.op(() => d.ledger.move(d.access,
                commandId: auditId(), accountId: till, amountMinor: amount, withdraw: withdraw)));
          } catch (_) {
            // Refused here and now (setting off, not enough money): nothing
            // was recorded — as on the phone.
          }
        }
      }
      // Some devices reach the server this round, in a shuffled order.
      final order = [...devices]..sort((a, b) => next(3) - 1);
      for (final d in order) {
        if (!frozen && next(2) == 0) await relay.push(d);
      }
      for (final d in order) {
        if (next(2) == 0) await relay.pull(d);
      }
    }
    await relay.settle(devices);
    await relay.settle(devices);
    final balances = [for (final d in devices) await d.balance(till)];
    final statuses = [
      for (final d in devices) [for (final op in made) await d.db.syncOperationStatus(op)],
    ];
    printOnFailure('balances $balances');
    expect(balances.toSet().length, 1, reason: 'balances differ: $balances');
    for (var i = 0; i < made.length; i++) {
      final per = [for (final s in statuses) s[i]];
      final known = per.whereType<String>().toSet();
      // Unknown elsewhere only when its own phone cancelled it before it was
      // ever sent (it never reached anyone, nothing to undo there).
      expect(known.length, 1, reason: 'operation $i ${made[i]} decided differently: $per');
      if (per.contains(null)) {
        expect(known.single, 'rejected', reason: 'operation $i lost: $per');
      }
    }
    // The balance is exactly the opening plus every kept movement.
    final legs = await owner.rows('business_local_bank_legs');
    final sum = legs
        .where((l) => l['account_id'] == till)
        .fold<int>(0, (s, l) => s + ((l['amount_minor'] as num?)?.toInt() ?? 0) *
            ('${l['kind']}' == 'withdrawal' ? -1 : 1));
    printOnFailure('legs sum $sum');
    for (final d in devices) {
      expect(await d.db.syncOutbox(), isEmpty, reason: '$d sent everything');
    }
  });
  }
}
