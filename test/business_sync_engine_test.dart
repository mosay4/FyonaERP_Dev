import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_party.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/core_business/data/local_ledger/business_money.dart';
import 'package:uuid/uuid.dart';

import 'support/directory_test_keys.dart';

String _id() => const Uuid().v4();
const _customer = DirectoryPartyKind.customer;

/// The server, as the devices see it: sequence on arrival, one inbox per
/// device, delete once every device stored it. Mirrors business_relay.py.
final class _Relay {
  int head = 0;
  final ops = <String, ({int seq, String from, Map<String, Object?> payload, String? branch})>{};
  final inbox = <String, Set<String>>{};

  void register(String replica) => inbox.putIfAbsent(replica, () => {});

  /// Recovery switch (08-12): the server refuses every write (503).
  bool frozen = false;

  /// The server stored the push but its answer never reached the phone.
  bool loseReply = false;

  Future<void> push(_Device d) async {
    if (frozen) throw const SocketException('503 write freeze');
    final out = await d.db.syncOutbox();
    final sequenced = <String, int>{};
    for (final op in out) {
      final seen = ops[op.id];
      final seq = seen?.seq ?? ++head;
      if (seen == null) {
        ops[op.id] = (seq: seq, from: d.replica, payload: op.payload, branch: op.branchId);
        for (final other in inbox.keys) {
          if (other != d.replica) inbox[other]!.add(op.id);
        }
      }
      sequenced[op.id] = seq;
    }
    if (loseReply) return;
    await d.db.syncPushed(sequenced);
  }

  Future<void> pull(_Device d) async {
    final ids = inbox[d.replica]!.toList()
      ..sort((a, b) => ops[a]!.seq.compareTo(ops[b]!.seq));
    final stored = await d.db.syncApply([
      for (final id in ids)
        (
          id: id,
          seq: ops[id]!.seq,
          kind: 'ops',
          branchId: ops[id]!.branch,
          payload: ops[id]!.payload,
        ),
    ], drained: true, head: head);
    for (final id in stored) {
      inbox[d.replica]!.remove(id);
      if (!inbox.values.any((box) => box.contains(id))) ops.remove(id);
    }
  }

  Future<void> sync(List<_Device> devices) async {
    for (final d in devices) {
      await push(d);
    }
    for (final d in devices) {
      await pull(d);
    }
  }
}

final class _Device {
  _Device(this.db, this.replica, this.access, this.directory);
  final DirectoryDatabase db;
  final String replica;
  final BusinessLedgerAccess access;
  final DirectoryAccess directory;
  BusinessLedger get ledger => db.ledger;

  Future<int> balance(String account) async => (await ledger.accounts(access))
      .singleWhere((row) => row['id'] == account)['balance_minor'] as int;
}

void main() {
  final workspace = DirectoryWorkspace(
    server: 'http://localhost:18083/api/v1',
    accountId: _id(),
    organizationId: _id(),
  );
  final branch = _id();
  final roots = <Directory>[];
  final devices = <_Device>[];
  late _Relay relay;

  Future<_Device> device(String name) async {
    final root = await Directory.systemTemp.createTemp('fyona-sync-');
    roots.add(root);
    final db = await DirectoryDatabase.open(
      root: root,
      workspace: workspace,
      keys: FixtureDirectoryKeys(),
    );
    final replica = await db.syncReplicaId();
    await db.syncSetAuthor(userId: workspace.accountId, name: name);
    relay.register(replica);
    final directory = DirectoryAccess(
      workspace: workspace,
      branchId: branch,
      readable: {_customer, DirectoryPartyKind.supplier},
      writable: {_customer, DirectoryPartyKind.supplier},
      financialCutover: true,
    );
    final d = _Device(
      db,
      replica,
      BusinessLedgerAccess(directory, BusinessLedgerAction.values.toSet()),
      directory,
    );
    devices.add(d);
    return d;
  }

  setUp(() => relay = _Relay());

  tearDown(() async {
    for (final d in devices) {
      await d.db.close();
    }
    devices.clear();
    for (final root in roots) {
      await root.delete(recursive: true);
    }
    roots.clear();
  });

  Future<String> openAccount(_Device d, {int opening = 0}) async {
    final id = _id();
    await d.ledger.createAccount(
      d.access,
      commandId: id,
      bankName: 'الصندوق',
      accountName: 'كاش',
      accountNumber: '1',
      currency: 'SAR',
      openingMinor: opening,
    );
    return id;
  }

  test('what one device records appears on the other, exactly once', () async {
    final a = await device('أحمد');
    final b = await device('سالم');
    final till = await openAccount(a, opening: 50000);
    final customer = await a.db.create(a.directory, _customer, name: 'عميل');
    final debt = _id();
    await a.ledger.recordOpeningDebt(
      a.access,
      DirectoryPartyReference(scope: a.directory, kind: _customer, id: customer.id),
      commandId: debt,
      amountMinor: 10000,
      currency: 'SAR',
    );
    await relay.sync([a, b]);
    // Syncing again changes nothing (no duplicates).
    await relay.sync([a, b]);

    expect(await b.balance(till), 50000);
    final parties = await b.db.search(b.directory, _customer, '');
    expect(parties.map((p) => p.name), ['عميل']);
    // Every device stored everything: nothing is left on the relay.
    expect(relay.ops, isEmpty);
  });

  test('the same remaining debt collected on two devices offline: the first '
      'to reach the server wins, the other is cancelled with a notice', () async {
    final a = await device('أحمد');
    final b = await device('سالم');
    final tillA = await openAccount(a);
    final customer = await a.db.create(a.directory, _customer, name: 'عميل');
    final ref = DirectoryPartyReference(scope: a.directory, kind: _customer, id: customer.id);
    final debt = _id();
    await a.ledger.recordOpeningDebt(a.access, ref, commandId: debt, amountMinor: 10000, currency: 'SAR');
    await relay.sync([a, b]);

    // Both offline: each collects the full 100 SAR into the same till.
    await a.ledger.settle(a.access, ref, commandId: _id(), accountId: tillA, amountMinor: 10000, currency: 'SAR', invoiceId: debt);
    await b.ledger.settle(
      b.access,
      DirectoryPartyReference(scope: b.directory, kind: _customer, id: customer.id),
      commandId: _id(), accountId: tillA, amountMinor: 10000, currency: 'SAR', invoiceId: debt,
    );
    // Locally both succeeded, as if online.
    expect(await a.balance(tillA), 10000);
    expect(await b.balance(tillA), 10000);

    // Salem's device reaches the internet first.
    await relay.push(b);
    await relay.push(a);
    await relay.pull(a);
    await relay.pull(b);

    for (final d in [a, b]) {
      // One collection only, on every device.
      expect(await d.balance(tillA), 10000, reason: 'till on ${d.replica}');
    }
    // Ahmad is told his collection was cancelled because Salem did it first.
    final notices = await a.db.syncNotices();
    expect(notices, hasLength(1));
    expect(notices.single.kind, 'debtOverpaid');
    expect(notices.single.details['by_name'], 'سالم');
    expect(await b.db.syncNotices(), isEmpty);
  });

  test('two collections that both fit are both kept (not a conflict)', () async {
    final a = await device('أحمد');
    final b = await device('سالم');
    final till = await openAccount(a);
    final customer = await a.db.create(a.directory, _customer, name: 'عميل');
    final ref = DirectoryPartyReference(scope: a.directory, kind: _customer, id: customer.id);
    final debt = _id();
    await a.ledger.recordOpeningDebt(a.access, ref, commandId: debt, amountMinor: 10000, currency: 'SAR');
    await relay.sync([a, b]);
    await a.ledger.settle(a.access, ref, commandId: _id(), accountId: till, amountMinor: 3000, currency: 'SAR', invoiceId: debt);
    await b.ledger.settle(
      b.access,
      DirectoryPartyReference(scope: b.directory, kind: _customer, id: customer.id),
      commandId: _id(), accountId: till, amountMinor: 4000, currency: 'SAR', invoiceId: debt,
    );
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    for (final d in [a, b]) {
      expect(await d.balance(till), 7000);
    }
    expect(await a.db.syncNotices(), isEmpty);
    expect(await b.db.syncNotices(), isEmpty);
  });

  test('a new device receives everything through a snapshot', () async {
    final a = await device('أحمد');
    final till = await openAccount(a, opening: 2500);
    await a.db.create(a.directory, _customer, name: 'قديم');
    await relay.sync([a]);
    final c = await device('جهاز جديد');
    final snapshot = await a.db.syncSnapshot();
    expect(snapshot, isNotNull);
    await c.db.syncApplySnapshot(snapshot!);
    expect(await c.balance(till), 2500);
    expect((await c.db.search(c.directory, _customer, '')).map((p) => p.name), ['قديم']);
    // Later work keeps flowing normally.
    await c.db.create(c.directory, _customer, name: 'جديد');
    await relay.sync([a, c]);
    expect(
      (await a.db.search(a.directory, _customer, '')).map((p) => p.name).toSet(),
      {'قديم', 'جديد'},
    );
  });

  Future<String> stockedProduct(_Device d, int pieces) async {
    final supplier = await d.db.create(d.directory, DirectoryPartyKind.supplier, name: 'مورد');
    final purchase = await d.ledger.issueCommerceDocument(
      d.access,
      kind: BusinessInvoiceKind.purchase,
      commandId: _id(),
      currency: 'YER_OLD',
      partyId: supplier.id,
      lines: [
        CommerceIssueLine(
          description: 'منتج',
          quantity: '$pieces',
          unitMinor: 300000,
          newProduct: {'name': 'منتج', 'unit': 'قطعة', 'sell_price': '5000'},
        ),
      ],
      payments: const [],
    );
    final doc = await d.ledger.commerceInvoice(
      d.access,
      BusinessInvoiceKind.purchase,
      purchase['id'] as String,
    );
    return ((doc!['items'] as List).single as Map)['product_id'] as String;
  }

  Future<num> stock(_Device d, String product) async =>
      (await d.ledger.commerceProducts(d.access))
          .singleWhere((p) => p['id'] == product)['stock'] as num;

  test('the same remaining stock sold on two devices offline: the first sale '
      'to reach the server stays, the other invoice is cancelled', () async {
    final a = await device('أحمد');
    final b = await device('سالم');
    final product = await stockedProduct(a, 50);
    final customer = await a.db.create(a.directory, _customer, name: 'قاسم');
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    expect(await stock(b, product), 50);

    Future<Map<String, Object?>> sellAll(_Device d) =>
        d.ledger.issueCommerceDocument(
          d.access,
          kind: BusinessInvoiceKind.sale,
          commandId: _id(),
          currency: 'YER_OLD',
          partyId: customer.id,
          lines: [
            CommerceIssueLine(
              description: 'منتج',
              quantity: '50',
              unitMinor: 500000,
              productId: product,
            ),
          ],
          payments: const [],
        );
    final first = await sellAll(a);
    final second = await sellAll(b);
    // Both succeeded locally, as if online.
    expect(await stock(a, product), 0);
    expect(await stock(b, product), 0);

    await relay.push(b); // Salem reaches the server first
    await relay.push(a);
    await relay.sync([a, b]);
    await relay.sync([a, b]);

    for (final d in [a, b]) {
      expect(await stock(d, product), 0, reason: 'stock on ${d.replica}');
      // Only Salem's invoice remains.
      expect(
        await d.ledger.commerceInvoice(d.access, BusinessInvoiceKind.sale, first['id'] as String),
        isNull,
        reason: 'cancelled invoice on ${d.replica}',
      );
      expect(
        await d.ledger.commerceInvoice(d.access, BusinessInvoiceKind.sale, second['id'] as String),
        isNotNull,
      );
    }
    final notices = await a.db.syncNotices();
    expect(notices.map((n) => n.kind), ['stockShort']);
    expect(notices.single.details['by_name'], 'سالم');
    expect(await b.db.syncNotices(), isEmpty);
  });

  test('the same bank account opened on two devices offline is kept once',
      () async {
    final a = await device('أحمد');
    final b = await device('سالم');
    await relay.sync([a, b]);
    Future<String> open(_Device d) async {
      final id = _id();
      await d.ledger.createAccount(
        d.access,
        commandId: id,
        bankName: 'كريمي',
        accountName: 'كريمي',
        accountNumber: '1',
        currency: 'YER_OLD',
        managed: true,
      );
      return id;
    }

    final mine = await open(a);
    final theirs = await open(b);
    // Ahmad later deposits into his copy: it goes with it.
    await a.ledger.move(a.access, commandId: _id(), accountId: mine, amountMinor: 1000, withdraw: false);
    await relay.push(b);
    await relay.push(a);
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    for (final d in [a, b]) {
      final banks = (await d.ledger.accounts(d.access))
          .where((r) => r['bank_name'] == 'كريمي')
          .map((r) => r['id'])
          .toList();
      expect(banks, [theirs], reason: 'accounts on ${d.replica}');
    }
    final kinds = (await a.db.syncNotices()).map((n) => n.kind).toSet();
    expect(kinds, {'duplicate', 'dependent'});
  });

  test('a refund approved beyond the balance ("this time") stays negative on '
      'every device after sync (owner 07-12)', () async {
    final a = await device('المالك');
    final b = await device('الموظف');
    final till = await openAccount(a, opening: 0);
    final party = (await a.db.create(a.directory, _customer, name: 'محمد')).id;
    final invoice = (await a.ledger.issueCommerceDocument(
      a.access,
      kind: BusinessInvoiceKind.sale,
      commandId: _id(),
      currency: 'SAR',
      partyId: party,
      lines: const [
        CommerceIssueLine(description: 'خدمة', quantity: '1', unitMinor: 10000, isService: true),
      ],
      payments: [
        CommerceIssuePayment(accountId: till, originalMinor: 10000, paymentCurrency: 'SAR'),
      ],
    ))['id'] as String;
    await a.ledger.move(a.access, commandId: _id(), accountId: till, amountMinor: 10000, withdraw: true);
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    expect(await b.balance(till), 0);
    final item = ((await b.ledger.commerceInvoice(b.access, BusinessInvoiceKind.sale, invoice))!['items'] as List)
        .single['id'] as String;
    await b.ledger.confirmCommerceReturn(
      b.access,
      commandId: _id(),
      kind: BusinessInvoiceKind.sale,
      invoiceId: invoice,
      lines: [CommerceReturnLine(itemId: item, quantity: '1')],
      refundAccountId: till,
      expectedRefundMinor: 10000,
      allowNegative: true,
    );
    expect(await b.balance(till), -10000);
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    for (final d in [a, b]) {
      expect(await d.balance(till), -10000, reason: 'till on ${d.replica}');
      expect(await d.db.syncNotices(), isEmpty);
    }
  });

  test('the same cash withdrawn on two devices: the first one stays', () async {
    final a = await device('أحمد');
    final b = await device('سالم');
    final till = await openAccount(a, opening: 10000);
    await relay.sync([a, b]);
    await a.ledger.move(a.access, commandId: _id(), accountId: till, amountMinor: 10000, withdraw: true);
    await b.ledger.move(b.access, commandId: _id(), accountId: till, amountMinor: 10000, withdraw: true);
    await relay.push(a);
    await relay.push(b);
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    for (final d in [a, b]) {
      expect(await d.balance(till), 0, reason: 'till on ${d.replica}');
    }
    expect((await b.db.syncNotices()).map((n) => n.kind), ['balanceShort']);
    expect(await a.db.syncNotices(), isEmpty);
  });

  test('an employee works on their own phone; what they did after the owner '
      'removed the permission (in server order) is cancelled', () async {
    final owner = await device('المالك');
    // The employee's phone: its own account, the employer's organization.
    final staffId = _id();
    final staffWorkspace = DirectoryWorkspace(
      server: workspace.server,
      accountId: staffId,
      organizationId: workspace.organizationId,
    );
    final root = await Directory.systemTemp.createTemp('fyona-sync-staff-');
    roots.add(root);
    final staffDb = await DirectoryDatabase.open(
      root: root,
      workspace: staffWorkspace,
      keys: FixtureDirectoryKeys(),
    );
    final staffReplica = await staffDb.syncReplicaId();
    await staffDb.syncSetAuthor(userId: staffId, name: 'الموظف خالد');
    relay.register(staffReplica);
    final staffAccess = DirectoryAccess(
      workspace: staffWorkspace,
      branchId: branch,
      readable: {_customer, DirectoryPartyKind.supplier},
      writable: {_customer, DirectoryPartyKind.supplier},
      member: true,
    );
    final staff = _Device(
      staffDb,
      staffReplica,
      BusinessLedgerAccess(staffAccess, BusinessLedgerAction.values.toSet()),
      staffAccess,
    );
    devices.add(staff);

    // The owner records the employee (offline-capable) and links the account.
    final employee = await owner.db.createLocalEmployee(owner.directory, {
      'full_name': 'خالد',
      'permissions': {'customers': true, 'sales': true},
    });
    await owner.db.markEmployeeServer(owner.directory, employee['id'] as String, linkedUserId: staffId);
    await relay.sync([owner, staff]);
    expect(await staff.db.memberPermissions(staffAccess, staffId), {'customers': true, 'sales': true});
    // The employee's device holds its own file (name, photo) from the sync.
    expect((await staff.db.memberRecord(staffAccess, staffId))?['full_name'], 'خالد');
    // Owner 07-12 (employees page kept reloading): the list marks every
    // linked employee again at each refresh. The same values write nothing,
    // so no operation is made for the other devices to fetch.
    expect(await owner.db.syncOutbox(), isEmpty);
    await owner.db.markEmployeeServer(owner.directory, employee['id'] as String, linkedUserId: staffId);
    expect(await owner.db.syncOutbox(), isEmpty);

    // Both offline: the owner removes «customers»; then the employee adds one.
    await owner.db.updateLocalEmployee(owner.directory, employee['id'] as String, {
      'permissions': {'customers': false, 'sales': true},
    });
    final added = await staff.db.create(staffAccess, _customer, name: 'عميل الموظف');
    await relay.push(owner); // the owner reaches the server first
    await relay.push(staff);
    await relay.sync([owner, staff]);
    await relay.sync([owner, staff]);

    for (final d in [owner, staff]) {
      final names = (await d.db.search(d.directory, _customer, '')).map((p) => p.id);
      expect(names, isNot(contains(added.id)), reason: 'on ${d.replica}');
    }
    expect((await staff.db.syncNotices()).map((n) => n.kind), ['revoked']);
    expect(await owner.db.syncNotices(), isEmpty);
  });

  test('owner 09-12 (server weight): a small change of a row with a photo '
      'does not send the photo again — and the other device keeps it', () async {
    final a = await device('أ');
    final b = await device('ب');
    final photo = 'data:image/jpeg;base64,${'A' * 200000}';
    final employee = await a.db.createLocalEmployee(a.directory, {
      'full_name': 'خالد',
      'photo_base64': photo,
      'permissions': {'sales': true},
    });
    final id = employee['id'] as String;
    await relay.sync([a, b]);
    expect((await b.db.localEmployee(b.directory, id))?['photo_url'], photo);

    await a.db.updateLocalEmployee(a.directory, id, {'full_name': 'خالد علي'});
    final out = await a.db.syncOutbox();
    expect(out, isNotEmpty);
    for (final op in out) {
      expect(jsonEncode(op.payload).length, lessThan(20000),
          reason: 'the unchanged photo travelled again (was 2 × 200 KB)');
    }
    await relay.sync([a, b]);
    final seen = await b.db.localEmployee(b.directory, id);
    expect(seen?['full_name'], 'خالد علي');
    expect(seen?['photo_url'], photo, reason: 'the photo stays as it was');

    // A changed photo still travels whole.
    final other = 'data:image/jpeg;base64,${'B' * 200000}';
    await a.db.updateLocalEmployee(a.directory, id, {'photo_base64': other});
    await relay.sync([a, b]);
    expect((await b.db.localEmployee(b.directory, id))?['photo_url'], other);
  });

  test('owner 09-12: one operation this device cannot store does not stop '
      'the operations after it for ever', () async {
    final a = await device('أ');
    final b = await device('ب');
    final bad = _id();
    // An operation this version cannot read (its key is not a list).
    final stored = await b.db.syncApply([
      (
        id: bad,
        seq: 1,
        kind: 'ops',
        branchId: branch,
        payload: {
          'changes': [
            {'t': 'business_employees', 'pk': 'not-a-list', 'k': 'insert', 'new': {'id': _id()}},
          ],
        },
      ),
    ], drained: true, head: 1);
    expect(stored, [bad], reason: 'kept on this device: the relay may forget it');
    expect(await b.db.syncHeldCount(), 1);
    relay.head = 1;

    // What comes after it still arrives.
    final customer = await a.db.create(a.directory, _customer, name: 'عميل بعد العطل');
    await relay.sync([a, b]);
    expect((await b.db.search(b.directory, _customer, '')).map((p) => p.id),
        contains(customer.id));
    expect(await b.db.syncHeldCount(), 1, reason: 'still waiting, still counted');
  });

  test('recovery switch 08-12: work saved during a write freeze stays on '
      'the phone and arrives exactly once after it, even when a reply is lost',
      () async {
    final a = await device('أحمد');
    final b = await device('سالم');
    final till = await openAccount(a, opening: 50000);
    final customer = await a.db.create(a.directory, _customer, name: 'عميل');
    final ref = DirectoryPartyReference(scope: a.directory, kind: _customer, id: customer.id);
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    final before = relay.head;

    relay.frozen = true;
    final debt = _id();
    await a.ledger.recordOpeningDebt(a.access, ref, commandId: debt, amountMinor: 10000, currency: 'SAR');
    await a.ledger.settle(a.access, ref, commandId: _id(), accountId: till, amountMinor: 3000, currency: 'SAR', invoiceId: debt);
    // The phone keeps working from its own copy while the server is frozen.
    expect(await a.balance(till), 53000);
    for (var round = 0; round < 3; round++) {
      await expectLater(relay.push(a), throwsA(isA<SocketException>()));
    }
    final waiting = (await a.db.syncOutbox()).length;
    expect(waiting, greaterThanOrEqualTo(2));

    // Unfrozen: the first send is stored but its answer is lost; the phone
    // sends again — the relay keeps one copy of each.
    relay.frozen = false;
    relay.loseReply = true;
    await relay.push(a);
    expect((await a.db.syncOutbox()).length, waiting);
    relay.loseReply = false;
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    expect(relay.head - before, waiting, reason: 'each operation sequenced once');
    expect(await a.db.syncOutbox(), isEmpty);
    for (final d in [a, b]) {
      expect(await d.balance(till), 53000, reason: 'on ${d.replica}');
    }
    expect(await a.db.syncNotices(), isEmpty);
    expect(await b.db.syncNotices(), isEmpty);
  });

  test('owner 08-12: an employee of two branches has each branch\'s own '
      'permissions and salary; one branch never changes the other', () async {
    final owner = await device('المالك');
    final branchB = _id();
    final ownerB = DirectoryAccess(
      workspace: workspace,
      branchId: branchB,
      readable: {_customer, DirectoryPartyKind.supplier},
      writable: {_customer, DirectoryPartyKind.supplier},
      financialCutover: true,
    );
    final staffId = _id();
    final staffWorkspace = DirectoryWorkspace(
      server: workspace.server,
      accountId: staffId,
      organizationId: workspace.organizationId,
    );
    final root = await Directory.systemTemp.createTemp('fyona-sync-staff-br-');
    roots.add(root);
    final staffDb = await DirectoryDatabase.open(
      root: root,
      workspace: staffWorkspace,
      keys: FixtureDirectoryKeys(),
    );
    final staffReplica = await staffDb.syncReplicaId();
    await staffDb.syncSetAuthor(userId: staffId, name: 'الموظف خالد');
    relay.register(staffReplica);
    DirectoryAccess staffIn(String b) => DirectoryAccess(
      workspace: staffWorkspace,
      branchId: b,
      readable: {_customer, DirectoryPartyKind.supplier},
      writable: {_customer, DirectoryPartyKind.supplier},
      member: true,
      financialCutover: true,
    );
    final staffA = staffIn(branch);
    final staffB = staffIn(branchB);
    final staff = _Device(
      staffDb,
      staffReplica,
      BusinessLedgerAccess(staffA, BusinessLedgerAction.values.toSet()),
      staffA,
    );
    devices.add(staff);

    final employee = await owner.db.createLocalEmployee(owner.directory, {
      'full_name': 'خالد',
      'salary': 1000,
      'permissions': {'customers': true, 'banks': true, 'sales': true},
      'branch_ids': [branch, branchB],
    });
    final id = employee['id'] as String;
    await owner.db.markEmployeeServer(owner.directory, id, linkedUserId: staffId);
    // In branch B the owner turns banks off and gives another salary.
    await owner.db.updateLocalEmployee(ownerB, id, {
      'salary': 700,
      'permissions': {'customers': true, 'banks': false, 'sales': true},
    });
    Map perms(Map<String, Object?>? row) =>
        row!['permissions'] as Map;
    final inA = await owner.db.localEmployee(owner.directory, id);
    final inB = await owner.db.localEmployee(ownerB, id);
    expect(perms(inA)['banks'], true);
    expect(perms(inB)['banks'], false);
    expect(inA!['salary'], 1000);
    expect(inB!['salary'], 700);
    // Each branch's employees list shows that branch's own values.
    expect((await owner.db.localEmployees(ownerB)).single['salary'], 700);

    await relay.sync([owner, staff]);
    expect((await staff.db.memberPermissions(staffA, staffId))!['banks'], true);
    expect((await staff.db.memberPermissions(staffB, staffId))!['banks'], false);

    // Branch A change later: branch B keeps its own (and the reverse).
    await owner.db.updateLocalEmployee(owner.directory, id, {
      'permissions': {'customers': false, 'banks': true, 'sales': true},
    });
    await relay.sync([owner, staff]);
    expect((await staff.db.memberPermissions(staffA, staffId))!['customers'], false);
    expect((await staff.db.memberPermissions(staffB, staffId))!['customers'], true);
    expect((await staff.db.memberPermissions(staffB, staffId))!['banks'], false);

    // A (modified) app opens a bank account in each branch: the one in
    // branch B (banks off there) is cancelled on every device; A stays.
    final keptAccount = _id();
    await staff.ledger.createAccount(
      BusinessLedgerAccess(staffA, BusinessLedgerAction.values.toSet()),
      commandId: keptAccount,
      bankName: 'بنك أ',
      accountName: 'أ',
      accountNumber: '1',
      currency: 'SAR',
    );
    final cancelled = _id();
    await staff.ledger.createAccount(
      BusinessLedgerAccess(staffB, BusinessLedgerAction.values.toSet()),
      commandId: cancelled,
      bankName: 'بنك ب',
      accountName: 'ب',
      accountNumber: '2',
      currency: 'SAR',
    );
    await relay.sync([owner, staff]);
    await relay.sync([owner, staff]);
    final ownerAccountsB = await owner.ledger.accounts(
      BusinessLedgerAccess(ownerB, BusinessLedgerAction.values.toSet()),
    );
    expect(ownerAccountsB.map((a) => a['account_id'] ?? a['id']), isNot(contains(cancelled)));
    expect((await owner.ledger.accounts(owner.access)).map((a) => a['account_id'] ?? a['id']), contains(keptAccount));
    expect((await staff.db.syncNotices()).map((n) => n.kind), ['revoked']);
  });

  test('red team 06-12: a delete needs its own permission (an employee '
      'without «customers.delete» cannot remove a customer)', () async {
    final owner = await device('المالك');
    final staffId = _id();
    final staffWorkspace = DirectoryWorkspace(
      server: workspace.server,
      accountId: staffId,
      organizationId: workspace.organizationId,
    );
    final root = await Directory.systemTemp.createTemp('fyona-sync-staff-del-');
    roots.add(root);
    final staffDb = await DirectoryDatabase.open(
      root: root,
      workspace: staffWorkspace,
      keys: FixtureDirectoryKeys(),
    );
    final staffReplica = await staffDb.syncReplicaId();
    await staffDb.syncSetAuthor(userId: staffId, name: 'الموظف خالد');
    relay.register(staffReplica);
    final staffAccess = DirectoryAccess(
      workspace: staffWorkspace,
      branchId: branch,
      readable: {_customer, DirectoryPartyKind.supplier},
      writable: {_customer, DirectoryPartyKind.supplier},
      member: true,
    );
    final staff = _Device(
      staffDb,
      staffReplica,
      BusinessLedgerAccess(staffAccess, BusinessLedgerAction.values.toSet()),
      staffAccess,
    );
    devices.add(staff);
    final employee = await owner.db.createLocalEmployee(owner.directory, {
      'full_name': 'خالد',
      'permissions': {'customers': true, 'customers.delete': false, 'sales': true},
    });
    await owner.db.markEmployeeServer(owner.directory, employee['id'] as String, linkedUserId: staffId);
    final kept = await owner.db.create(owner.directory, _customer, name: 'عميل المالك');
    await relay.sync([owner, staff]);
    await relay.sync([owner, staff]);

    // A modified app on the employee's phone removes the owner's customer.
    await staff.ledger.deleteUnlinkedParty(
      staff.access,
      DirectoryPartyReference(scope: staffAccess, kind: _customer, id: kept.id),
      commandId: _id(),
    );
    await relay.sync([owner, staff]);
    await relay.sync([owner, staff]);

    for (final d in [owner, staff]) {
      final ids = (await d.db.search(d.directory, _customer, '')).map((p) => p.id);
      expect(ids, contains(kept.id), reason: 'on ${d.replica}');
    }
    expect((await staff.db.syncNotices()).map((n) => n.kind), ['revoked']);
  });

  test('reconciliation: before 60,500, actual 50,000 -> one -10,500 '
      'adjustment, same on both devices', () async {
    final a = await device('أحمد');
    final b = await device('سالم');
    final pocket = await openAccount(a, opening: 6050000);
    await relay.sync([a, b]);
    final recon = _id();
    final checked = await a.ledger.checkBankReconciliation(
      a.access,
      id: recon,
      entries: [(accountId: pocket, actualMinor: 5000000, expectedMinor: null)],
      allowed: () => true,
    );
    final line = (checked['lines'] as List).single as Map;
    expect(line['system'], 60500);
    expect(line['actual'], 50000);
    expect(line['diff'], -10500);
    final approved = await a.ledger.approveBankReconciliation(
      a.access,
      id: recon,
      entries: [(accountId: pocket, actualMinor: 5000000, expectedMinor: 6050000)],
      allowed: () => true,
    );
    final settled = (approved['settlements'] as List).single as Map;
    expect(settled['before'], 60500);
    expect(settled['after'], 50000);
    expect(settled['diff'], -10500);
    await relay.sync([a, b]);
    for (final d in [a, b]) {
      expect(await d.balance(pocket), 5000000, reason: 'on ${d.replica}');
      final legs = await d.ledger.bankHistory(d.access, [pocket], includeBalances: true);
      final adjustment = legs.singleWhere(
        (l) => '${l['tx_type']}'.startsWith('reconciliation'),
      );
      // The statement shows the difference (a decrease of 10,500), never
      // the full balance, and the balance after it.
      expect(adjustment['tx_type'], 'reconciliation_decrease');
      expect(adjustment['amount'], '10500.00');
      expect(adjustment['running_balance'], '50000.00');
    }
  });
}
