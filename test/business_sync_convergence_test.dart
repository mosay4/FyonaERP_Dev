import 'dart:convert';
import 'dart:math';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/desktop/desktop_edition.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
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

  /// The order of what was delivered and deleted (business_relay_delivered).
  final delivered = <String, int>{};

  void register(String replica) => inbox.putIfAbsent(replica, () => {});

  /// Recovery switch (08-12): the server refuses every write (503).
  bool frozen = false;

  /// Another device of the account is switched off: the server keeps every
  /// operation for it.
  bool retain = false;

  /// The server stored the push but its answer never reached the phone.
  bool loseReply = false;

  Future<void> push(_Device d) async {
    if (frozen) throw const SocketException('503 write freeze');
    final out = await d.db.syncOutbox();
    final sequenced = <String, int>{};
    for (final op in out) {
      final seen = ops[op.id];
      final seq = seen?.seq ?? delivered[op.id] ?? ++head;
      if (seen == null && !delivered.containsKey(op.id)) {
        delivered[op.id] = seq;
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

  /// [answerFirst]: as the computer does — what it sent and got no answer for
  /// is asked about after the delivery arrived and before it is stored.
  Future<void> pull(_Device d, {bool answerFirst = false}) async {
    final ids = inbox[d.replica]!.toList()
      ..sort((a, b) => ops[a]!.seq.compareTo(ops[b]!.seq));
    final head = this.head;
    if (answerFirst) {
      await push(d);
      if (loseReply) return; // no answer: nothing is stored this round
    }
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
      if (!retain && !inbox.values.any((box) => box.contains(id))) ops.remove(id);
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


  const tables = [
    'business_local_accounts',
    'business_local_bank_legs',
    'business_commerce_products',
    'business_commerce_stock',
    'business_commerce_stock_movements',
    'business_commerce_lots',
    'business_commerce_lot_consumptions',
    'business_commerce_invoices',
    'business_commerce_invoice_lines',
    'business_commerce_invoice_payments',
    'business_commerce_party_balances',
    'business_commerce_returns',
    'business_commerce_return_lines',
  ];

  Future<Map<String, Map<String, Object?>>> rows(_Device d, String table) async {
    final keys = BusinessSyncEngine.syncKeyOf(table)!;
    return {
      for (final row in await d.db.syncRowsOf(table, branch))
        keys.map((k) => '${row[k]}').join('|'): row,
    };
  }

  /// Every shared row of every money/stock table is the same on both phones.
  Future<List<String>> differences(_Device a, _Device b) async {
    final out = <String>[];
    for (final table in tables) {
      final ra = await rows(a, table);
      final rb = await rows(b, table);
      for (final key in {...ra.keys, ...rb.keys}) {
        final x = ra[key];
        final y = rb[key];
        if (x == null || y == null) {
          out.add('$table $key: only on ${x == null ? 'B' : 'A'}');
          continue;
        }
        for (final col in x.keys) {
          // Each phone's own arrival order of the movements of one account.
          if (table == 'business_local_bank_legs' &&
              (col == 'sequence' || col == 'balance_minor')) {
            continue;
          }
          if ('${x[col]}' != '${y[col]}') {
            out.add('$table $key.$col: A=${x[col]} B=${y[col]}');
          }
        }
      }
    }
    return out;
  }

  Future<void> scenario(int seed) async {
    final rnd = Random(seed);
    final a = await device('التاجر');
    final b = await device('الموظف');
    final devs = [a, b];
    final cash = _id();
    await a.ledger.createAccount(a.access,
        commandId: cash, bankName: 'الصندوق', accountName: 'كاش',
        accountNumber: '1', currency: 'SAR', openingMinor: 5000000);
    final supplier = await a.db.create(a.directory, DirectoryPartyKind.supplier, name: 'مورد');
    final customer = await a.db.create(a.directory, _customer, name: 'عميل');
    final products = <String>[];
    for (var i = 0; i < 2; i++) {
      final p = await a.ledger.issueCommerceDocument(a.access,
          kind: BusinessInvoiceKind.purchase, commandId: _id(), currency: 'SAR',
          partyId: supplier.id,
          lines: [
            CommerceIssueLine(description: 'منتج $i', quantity: '1000', unitMinor: 300,
                newProduct: {'name': 'منتج $i', 'unit': 'كيلو', 'sell_price': '5'}),
          ],
          payments: const []);
      final doc = await a.ledger.commerceInvoice(a.access, BusinessInvoiceKind.purchase, p['id'] as String);
      products.add(((doc!['items'] as List).single as Map)['product_id'] as String);
    }
    await relay.sync(devs);
    await relay.sync(devs);
    expect(await differences(a, b), isEmpty, reason: 'seed $seed after setup');

    final invoices = <({String id, BusinessInvoiceKind kind})>[];
    Future<void> act(_Device d) async {
      final product = products[rnd.nextInt(products.length)];
      try {
        switch (rnd.nextInt(6)) {
          case 0:
          case 1: // sale: cash, credit or part paid
            final qty = 1 + rnd.nextInt(9);
            final total = qty * 500;
            final paid = [0, total, total ~/ 2][rnd.nextInt(3)];
            final r = await d.ledger.issueCommerceDocument(d.access,
                kind: BusinessInvoiceKind.sale, commandId: _id(), currency: 'SAR',
                partyId: customer.id,
                lines: [CommerceIssueLine(description: 'بيع', quantity: '$qty', unitMinor: 500, productId: product)],
                payments: [
                  if (paid > 0) CommerceIssuePayment(accountId: cash, originalMinor: paid, paymentCurrency: 'SAR'),
                ]);
            invoices.add((id: r['id'] as String, kind: BusinessInvoiceKind.sale));
          case 2: // purchase
            final qty = 1 + rnd.nextInt(20);
            final r = await d.ledger.issueCommerceDocument(d.access,
                kind: BusinessInvoiceKind.purchase, commandId: _id(), currency: 'SAR',
                partyId: supplier.id,
                lines: [CommerceIssueLine(description: 'شراء', quantity: '$qty', unitMinor: 300, productId: product)],
                payments: [
                  if (rnd.nextBool()) CommerceIssuePayment(accountId: cash, originalMinor: qty * 300, paymentCurrency: 'SAR'),
                ]);
            invoices.add((id: r['id'] as String, kind: BusinessInvoiceKind.purchase));
          case 3:
          case 4: // return part of an invoice this phone knows
            if (invoices.isEmpty) return;
            final inv = invoices[rnd.nextInt(invoices.length)];
            final doc = await d.ledger.commerceInvoice(d.access, inv.kind, inv.id);
            if (doc == null) return;
            final line = (doc['items'] as List).first as Map;
            await d.ledger.confirmCommerceReturn(d.access,
                commandId: _id(), kind: inv.kind, invoiceId: inv.id,
                refundAccountId: cash, allowNegative: false,
                lines: [CommerceReturnLine(itemId: line['id'] as String, quantity: '1', restock: rnd.nextBool())]);
          case 5: // quantity adjustment
            final now = (await d.ledger.commerceProducts(d.access))
                .singleWhere((p) => p['id'] == product)['stock'] as num;
            await d.ledger.adjustCommerceStock(d.access,
                productId: product, commandId: _id(),
                mode: rnd.nextBool() ? BusinessStockAdjustment.add : BusinessStockAdjustment.remove,
                amountMilli: (1 + rnd.nextInt(5)) * 1000,
                expectedMilli: (now * 1000).round(), reason: 'جرد');
        }
      } on BusinessLedgerError {
        // Refused on this phone (not enough stock, fully returned…): fine.
      } on DirectoryAccessDenied {
        // Same.
      }
    }

    for (var step = 0; step < 40; step++) {
      await act(devs[rnd.nextInt(2)]);
      switch (rnd.nextInt(6)) {
        case 0:
          await relay.sync(devs);
        case 1:
          await relay.push(devs[rnd.nextInt(2)]);
        case 2:
          await relay.pull(devs[rnd.nextInt(2)]);
        default: // stays offline
      }
    }
    for (var i = 0; i < 4; i++) {
      await relay.sync(devs);
    }
    expect((await a.db.syncOutbox()).length + (await b.db.syncOutbox()).length, 0,
        reason: 'seed $seed: everything left');
    final diff = await differences(a, b);
    expect(diff, isEmpty, reason: 'seed $seed: ${diff.take(12).join('\n')}');
    for (final product in products) {
      num of(_Device d, List<Map<String, dynamic>> all) =>
          all.singleWhere((p) => p['id'] == product)['stock'] as num;
      expect(of(a, await a.ledger.commerceProducts(a.access)),
          of(b, await b.ledger.commerceProducts(b.access)),
          reason: 'seed $seed: stock of $product');
    }
  }


  /// A shop with one product (1000 in stock), on the merchant's phone.
  Future<({String cash, String customer, String product})> shop(_Device a) async {
    final cash = _id();
    await a.ledger.createAccount(a.access,
        commandId: cash, bankName: 'الصندوق', accountName: 'كاش',
        accountNumber: '1', currency: 'SAR', openingMinor: 5000000);
    final supplier = await a.db.create(a.directory, DirectoryPartyKind.supplier, name: 'مورد');
    final customer = await a.db.create(a.directory, _customer, name: 'عميل');
    final p = await a.ledger.issueCommerceDocument(a.access,
        kind: BusinessInvoiceKind.purchase, commandId: _id(), currency: 'SAR',
        partyId: supplier.id,
        lines: [
          CommerceIssueLine(description: 'فراوله', quantity: '1000', unitMinor: 300,
              newProduct: {'name': 'فراوله', 'unit': 'كيلو', 'sell_price': '5'}),
        ],
        payments: const []);
    final doc = await a.ledger.commerceInvoice(a.access, BusinessInvoiceKind.purchase, p['id'] as String);
    return (
      cash: cash,
      customer: customer.id,
      product: ((doc!['items'] as List).single as Map)['product_id'] as String,
    );
  }

  Future<void> sell(_Device d, ({String cash, String customer, String product}) s, int qty,
          {bool paid = false}) =>
      d.ledger.issueCommerceDocument(d.access,
          kind: BusinessInvoiceKind.sale, commandId: _id(), currency: 'SAR', partyId: s.customer,
          lines: [CommerceIssueLine(description: 'بيع', quantity: '$qty', unitMinor: 500, productId: s.product)],
          payments: [
            if (paid) CommerceIssuePayment(accountId: s.cash, originalMinor: qty * 500, paymentCurrency: 'SAR'),
          ]);

  Future<num> stock(_Device d, String product) async =>
      (await d.ledger.commerceProducts(d.access)).singleWhere((x) => x['id'] == product)['stock'] as num;

  /// What the relay queued for [d] is taken away (it never arrives)…
  Set<String> lose(_Device d) {
    final ids = {...relay.inbox[d.replica]!};
    relay.inbox[d.replica]!.clear();
    return ids;
  }

  for (final answered in [true, false]) {
    test('12-12: the relay has this computer\'s sale but its answer was lost, and '
        'another device sold the same pieces after it — both keep the first '
        '(${answered ? 'asked again before storing' : 'still no answer: the round is repeated'})', () async {
      DesktopEdition.debugOverride = true;
      addTearDown(() => DesktopEdition.debugOverride = null);
      final a = await device('الكمبيوتر');
      final b = await device('الجوال');
      final s = await shop(a);
      await relay.sync([a, b]);
      await relay.sync([a, b]);
      await sell(a, s, 600);
      await sell(b, s, 700);
      relay.loseReply = true;
      await relay.push(a); // first in order; the computer does not know it
      relay.loseReply = false;
      await relay.push(b);
      relay.loseReply = !answered;
      await relay.pull(a, answerFirst: true);
      relay.loseReply = false;
      await relay.pull(b);
      for (var i = 0; i < 3; i++) {
        await relay.pull(a, answerFirst: true);
        await relay.push(b);
        await relay.pull(b);
      }
      expect(await differences(a, b), isEmpty);
      expect(await stock(a, s.product), 400);
      expect(await stock(b, s.product), 400);
      expect(await a.db.syncNotices(), isEmpty);
      expect(await b.db.syncNotices(), hasLength(1));
    });
  }

  test('owner 09-12: a branch taken from the employee and given back — the '
      'sales made meanwhile arrive late and both phones show the same stock', () async {
    final a = await device('التاجر');
    final b = await device('الموظف');
    relay.retain = true;
    final s = await shop(a);
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    // The branch is taken away: four sales (3+1+1+1) never reach the employee.
    for (final q in [3, 1, 1, 1]) {
      await sell(a, s, q, paid: q == 3);
    }
    await relay.push(a);
    final missed = lose(b);
    expect(missed, isNotEmpty);
    // The branch is given back: both keep working.
    await sell(a, s, 2);
    await relay.sync([a, b]);
    await sell(b, s, 1);
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    expect(await stock(a, s.product), 991);
    expect(await stock(b, s.product), 997, reason: 'the reported fault: 6 apart');
    // The server queues what was missed (business_relay.branches_granted),
    // together with operations the phone already has: stored once, by id.
    relay.inbox[b.replica]!.addAll({...missed, ...relay.ops.keys}
      ..removeWhere((id) => relay.ops[id]!.from == b.replica));
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    expect(await stock(b, s.product), 991);
    expect(await differences(a, b), isEmpty);
    expect(await b.db.syncHeldCount(), 0);
  });

  test('owner 09-12: an operation that needs rows this phone never received '
      'waits on the phone — it does not stop what comes after it, and it is '
      'applied when the missing rows arrive', () async {
    final a = await device('التاجر');
    final b = await device('الموظف');
    final s = await shop(a);
    await relay.push(a);
    final missed = lose(b); // the product, the customer, the account
    await sell(a, s, 4, paid: true);
    final later = _id();
    await a.ledger.createAccount(a.access,
        commandId: later, bankName: 'بنك', accountName: 'جاري',
        accountNumber: '2', currency: 'SAR', openingMinor: 700);
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    expect(await b.db.syncHeldCount(), greaterThan(0));
    // What came after the waiting operation is there.
    expect(await b.balance(later), 700);
    relay.inbox[b.replica]!.addAll(missed);
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    expect(await b.db.syncHeldCount(), 0);
    expect(await stock(b, s.product), 996);
    expect(await differences(a, b), isEmpty);
  });

  test('owner 09-12: a phone restored from an old copy while the others kept '
      'working is rebuilt from the operations log — nothing lost, nothing doubled', () async {
    final a = await device('التاجر');
    final b = await device('الموظف');
    relay.retain = true;
    final s = await shop(a);
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    await sell(a, s, 5, paid: true);
    await relay.sync([a, b]);
    await relay.sync([a, b]);
    final old = await a.db.syncSnapshot(); // the old backup
    expect(old, isNotNull);
    // Newer work on both phones after the backup; the server keeps it.
    for (var i = 0; i < 6; i++) {
      final d = i.isEven ? a : b;
      await sell(d, s, i + 1, paid: i % 3 == 0);
      await relay.push(d);
      await relay.sync([a, b]);
    }
    await relay.sync([a, b]);
    expect(await differences(a, b), isEmpty);
    // The restored phone: the old copy first, then every operation the
    // server holds — the ones inside the copy included.
    final c = await device('جوال مستعاد');
    await c.db.syncApplySnapshot(Map<String, Object?>.from(jsonDecode(jsonEncode(old)) as Map));
    expect(await stock(c, s.product), 995);
    relay.inbox[c.replica]!.addAll(relay.ops.keys);
    await relay.pull(c);
    await relay.pull(c);
    expect(await stock(c, s.product), await stock(b, s.product));
    expect(await stock(c, s.product), 995 - 21);
    expect(await differences(c, b), isEmpty);
    // It works on from there, like any phone.
    await sell(c, s, 2);
    await relay.sync([a, b, c]);
    await relay.sync([a, b, c]);
    expect(await differences(a, c), isEmpty);
    expect(await differences(a, b), isEmpty);
  });

  for (final seed in [for (var s = 1; s <= 12; s++) s]) {
    test('owner 09-12: merchant and employee work offline and in any order — '
        'both phones end with the same quantities, balances, invoices and '
        'returns (seed $seed)', () async {
      await scenario(seed);
    }, timeout: const Timeout(Duration(minutes: 3))); // slow build machines
  }
}
