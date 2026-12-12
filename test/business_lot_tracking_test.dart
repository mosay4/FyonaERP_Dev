// Batches (GS1 lot and expiry) through purchases, sales and returns, on one
// device and between devices that worked offline. The rule checked after
// every step: the batches of a product add up to its stock exactly, and each
// batch holds what came in less what really left it.
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/desktop/desktop_edition.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_party.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/core_business/data/local_ledger/business_money.dart';
import 'package:uuid/uuid.dart';

import 'support/directory_test_keys.dart';

String _id() => const Uuid().v4();
const _sale = BusinessInvoiceKind.sale, _purchase = BusinessInvoiceKind.purchase;

class _Device {
  _Device(this.db, this.replica, this.access);
  final DirectoryDatabase db;
  final String replica;
  final BusinessLedgerAccess access;
  BusinessLedger get ledger => db.ledger;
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
  // The relay as devices see it: sequence on arrival, a box per device.
  final sent = <String, ({int seq, Map<String, Object?> payload, String? branch})>{};
  final box = <String, Set<String>>{};

  Future<_Device> device(String name) async {
    final root = await Directory.systemTemp.createTemp('fyona-lots-');
    roots.add(root);
    final db = await DirectoryDatabase.open(
      root: root,
      workspace: workspace,
      keys: FixtureDirectoryKeys(),
    );
    final replica = await db.syncReplicaId();
    await db.syncSetAuthor(userId: workspace.accountId, name: name);
    box[replica] = {};
    final d = _Device(
      db,
      replica,
      BusinessLedgerAccess(
        DirectoryAccess(
          workspace: workspace,
          branchId: branch,
          readable: DirectoryPartyKind.values.toSet(),
          writable: DirectoryPartyKind.values.toSet(),
          financialCutover: true,
        ),
        BusinessLedgerAction.values.toSet(),
      ),
    );
    devices.add(d);
    return d;
  }

  Future<void> sync() async {
    for (final d in devices) {
      final out = <String, int>{};
      for (final op in await d.db.syncOutbox()) {
        final seq = sent[op.id]?.seq ?? sent.length + 1;
        if (!sent.containsKey(op.id)) {
          sent[op.id] = (seq: seq, payload: op.payload, branch: op.branchId);
          for (final e in box.entries) {
            if (e.key != d.replica) e.value.add(op.id);
          }
        }
        out[op.id] = seq;
      }
      await d.db.syncPushed(out);
    }
    for (final d in devices) {
      final ids = box[d.replica]!.toList()
        ..sort((a, b) => sent[a]!.seq.compareTo(sent[b]!.seq));
      final stored = await d.db.syncApply([
        for (final id in ids)
          (id: id, seq: sent[id]!.seq, kind: 'ops', branchId: sent[id]!.branch, payload: sent[id]!.payload),
      ], drained: true, head: sent.length);
      box[d.replica]!.removeAll(stored);
    }
  }

  late _Device d;
  late String buyer, seller;

  setUp(() async {
    DesktopEdition.debugOverride = true;
    sent.clear();
    box.clear();
    d = await device('الكمبيوتر');
    buyer = (await d.db.create(d.access.directory, DirectoryPartyKind.customer, name: 'عميل')).id;
    seller = (await d.db.create(d.access.directory, DirectoryPartyKind.supplier, name: 'مورد')).id;
  });
  tearDown(() async {
    DesktopEdition.debugOverride = null;
    for (final x in devices) {
      await x.db.close();
    }
    devices.clear();
    for (final r in roots) {
      await r.delete(recursive: true);
    }
    roots.clear();
  });

  Future<Map<String, Object?>> issue(_Device x, BusinessInvoiceKind kind, List<CommerceIssueLine> lines, {String? command}) =>
      x.ledger.issueCommerceDocument(x.access,
          kind: kind, commandId: command ?? _id(), currency: 'SAR',
          partyId: kind == _sale ? buyer : seller, lines: lines);

  CommerceLotScan scan(String? lot, num n, [String? expiry]) =>
      CommerceLotScan(quantity: '$n', lotNumber: lot, expiryDate: expiry);

  Future<String> newProduct() async {
    final r = await issue(d, _purchase, [
      const CommerceIssueLine(
        description: 'ماء', quantity: '10', unitMinor: 100, lotNumber: 'AB', expiryDate: '2026-12-31',
        newProduct: {'name': 'ماء', 'unit': 'قطعة', 'sell_price': '5'}, //
      ),
    ]);
    final doc = await d.ledger.commerceInvoice(d.access, _purchase, '${r['id']}');
    return '${((doc!['items'] as List).single as Map)['product_id']}';
  }

  Future<String> buy(_Device x, String p, num n, String? lot, [String? expiry]) async =>
      '${(await issue(x, _purchase, [
        CommerceIssueLine(description: 'شراء', quantity: '$n', unitMinor: 200, productId: p, lotNumber: lot, expiryDate: expiry),
      ]))['id']}';

  Future<String> sell(_Device x, String p, num n, [List<CommerceLotScan> scans = const []]) async =>
      '${(await issue(x, _sale, [
        CommerceIssueLine(description: 'بيع', quantity: '$n', unitMinor: 500, productId: p, lotScans: scans),
      ]))['id']}';

  Future<List<String>> lines(_Device x, BusinessInvoiceKind kind, String invoice) async => [
        for (final i in (await x.ledger.commerceInvoice(x.access, kind, invoice))!['items'] as List) '${i['id']}',
      ];

  Future<Map<String, Object?>> giveBack(_Device x, BusinessInvoiceKind kind, String invoice, num n,
          {List<CommerceLotScan> scans = const [], bool restock = true, String? line, String? command}) async =>
      x.ledger.confirmCommerceReturn(x.access,
          commandId: command ?? _id(), kind: kind, invoiceId: invoice,
          lines: [
            CommerceReturnLine(
                itemId: line ?? (await lines(x, kind, invoice)).first, quantity: '$n', restock: restock, lotScans: scans),
          ]);

  Future<List<Map<String, Object?>>> rows(_Device x, String table) => x.db.syncRowsOf(table, branch);

  /// What is left of each batch number, after checking the books add up.
  Future<Map<String, num>> left(_Device x, String p) async {
    final lots = [for (final l in await rows(x, 'business_commerce_lots')) if (l['product_id'] == p) l];
    final taken = await rows(x, 'business_commerce_lot_consumptions');
    final out = <String, num>{};
    var sum = 0;
    for (final l in lots) {
      final n = l['remaining_micro'] as int;
      var used = 0;
      for (final t in taken) {
        if (t['lot_id'] != l['id']) continue;
        expect(t['restored_micro'] as int, inInclusiveRange(0, t['quantity_micro'] as int));
        used += (t['quantity_micro'] as int) - (t['restored_micro'] as int);
      }
      expect(n, (l['received_micro'] as int) - used, reason: 'batch ${l['lot_number']}: in less out');
      sum += n;
      final key = '${l['lot_number'] ?? '-'}';
      out[key] = (out[key] ?? 0) + n / 1000000;
    }
    final stock = [for (final s in await rows(x, 'business_commerce_stock')) if (s['product_id'] == p) s].single;
    expect(sum, (stock['quantity_milli'] as int) * 1000, reason: 'batches add up to the stock');
    return out;
  }

  Future<Object?> cost(_Device x, String invoice) async => [
        for (final l in await rows(x, 'business_commerce_invoice_lines'))
          if (l['invoice_id'] == invoice) l['cost_total_minor'],
      ].single;

  test('a sale takes the scanned batch; without one, the oldest as always', () async {
    final p = await newProduct(); // AB × 10
    await buy(d, p, 10, 'CD', '2027-06-30');
    await sell(d, p, 2);
    expect(await left(d, p), {'AB': 8, 'CD': 10}, reason: 'no label: oldest first, as before');
    final s = await sell(d, p, 5, [scan('CD', 3, '2027-06-30')]);
    expect(await left(d, p), {'AB': 6, 'CD': 7}, reason: 'three were CD, two unnamed');
    expect(await cost(d, s), 3 * 200 + 2 * 100, reason: 'the cost of the batches that left');
  });

  test('a label never sells more of a batch than there is, nor than the line', () async {
    final p = await newProduct();
    await buy(d, p, 2, 'CD');
    await sell(d, p, 5, [scan('CD', 5)]);
    expect(await left(d, p), {'AB': 7, 'CD': 0});
    await buy(d, p, 4, 'EF');
    await sell(d, p, 1, [scan('EF', 3)]); // two were taken off the line by hand
    expect(await left(d, p), {'AB': 7, 'CD': 0, 'EF': 3});
    await sell(d, p, 1, [scan('ZZ', 1)]); // a batch the books do not know
    expect(await left(d, p), {'AB': 6, 'CD': 0, 'EF': 3});
    await expectLater(sell(d, p, 10, [scan('EF', 10)]), throwsA(isA<BusinessLedgerError>()));
    expect(await left(d, p), {'AB': 6, 'CD': 0, 'EF': 3}, reason: 'a refused sale leaves nothing behind');
  });

  test('the same number with another date is another batch', () async {
    final p = await newProduct();
    await buy(d, p, 3, 'L', '2027-01-31');
    await buy(d, p, 3, 'L', '2027-05-31');
    await sell(d, p, 2, [scan('L', 2, '2027-05-31')]);
    final by = {
      for (final l in await rows(d, 'business_commerce_lots'))
        if (l['lot_number'] == 'L') l['expiry_date']: (l['remaining_micro'] as int) ~/ 1000000,
    };
    expect(by, {'2027-01-31': 3, '2027-05-31': 1});
    await left(d, p);
  });

  test('a customer return goes back to the batch that was sold', () async {
    final p = await newProduct();
    await buy(d, p, 10, 'CD');
    final s = await sell(d, p, 5, [scan('CD', 3)]); // CD 3 + AB 2
    expect(await left(d, p), {'AB': 8, 'CD': 7});
    await giveBack(d, _sale, s, 1, scans: [scan('AB', 1)]);
    expect(await left(d, p), {'AB': 9, 'CD': 7});
    await giveBack(d, _sale, s, 2, scans: [scan('CD', 2)]);
    expect(await left(d, p), {'AB': 9, 'CD': 9});
    await giveBack(d, _sale, s, 2);
    expect(await left(d, p), {'AB': 10, 'CD': 10}, reason: 'all back where it came from');
    await expectLater(giveBack(d, _sale, s, 1), throwsA(isA<BusinessLedgerError>()));
    expect(await left(d, p), {'AB': 10, 'CD': 10});
  });

  test('a return of a batch that this invoice never took stays with its own', () async {
    final p = await newProduct();
    await buy(d, p, 10, 'CD');
    final s = await sell(d, p, 2); // AB
    await giveBack(d, _sale, s, 1, scans: [scan('CD', 1)]);
    expect(await left(d, p), {'AB': 9, 'CD': 10}, reason: 'CD may not exceed what came in');
  });

  test('damaged goods do not come back to any batch', () async {
    final p = await newProduct();
    final s = await sell(d, p, 3);
    await giveBack(d, _sale, s, 1, restock: false);
    expect(await left(d, p), {'AB': 7});
    await giveBack(d, _sale, s, 2);
    expect(await left(d, p), {'AB': 9});
  });

  test('a supplier return leaves from its own batch', () async {
    final p = await newProduct();
    final r = await issue(d, _purchase, [
      CommerceIssueLine(description: 'ش', quantity: '4', unitMinor: 200, productId: p, lotNumber: 'CD'),
      CommerceIssueLine(description: 'ش', quantity: '4', unitMinor: 200, productId: p, lotNumber: 'EF'),
    ]);
    final invoice = '${r['id']}';
    final lots = await d.ledger.commerceLineLots(d.access, _purchase, invoice);
    final ef = lots.singleWhere((l) => l['lot_number'] == 'EF');
    expect(ef['quantity'], 4);
    await giveBack(d, _purchase, invoice, 3, line: '${ef['invoice_item_id']}', scans: [scan('EF', 3)]);
    expect(await left(d, p), {'AB': 10, 'CD': 4, 'EF': 1});
  });

  test('more of a purchase line is more of the same batch', () async {
    final p = await newProduct();
    final invoice = await buy(d, p, 4, 'CD', '2027-06-30');
    final line = (await lines(d, _purchase, invoice)).single;
    await d.ledger.editOpeningDebt(
      d.access,
      DirectoryDebtInvoiceReference(
        party: DirectoryPartyReference(scope: d.access.directory, kind: DirectoryPartyKind.supplier, id: seller),
        id: invoice,
      ),
      commandId: _id(), itemId: line, revision: 0,
      line: BusinessOpeningDebtLine('6', '2'),
    );
    expect(await left(d, p), {'AB': 10, 'CD': 6});
    expect([
      for (final l in await rows(d, 'business_commerce_lots'))
        if (l['lot_number'] == 'CD') l['expiry_date'],
    ], ['2027-06-30', '2027-06-30']);
  });

  test('a carton counts as its pieces', () async {
    final p = await newProduct(); // AB × 10
    await buy(d, p, 24, 'CD');
    final units = (await d.ledger.commerceInventoryProduct(d.access, p))!;
    expect(units['lots'], hasLength(2));
    final s = '${(await issue(d, _sale, [
      CommerceIssueLine(description: 'كرتون', quantity: '2', unitMinor: 5000, productId: p, factor: '6', lotScans: [scan('CD', 2)]),
    ]))['id']}';
    expect(await left(d, p), {'AB': 10, 'CD': 12});
    expect((await d.ledger.commerceLineLots(d.access, _sale, s)).single['quantity'], 2);
    await giveBack(d, _sale, s, 1, scans: [scan('CD', 1)]);
    expect(await left(d, p), {'AB': 10, 'CD': 18});
  });

  test('the same command sent twice moves the batches once', () async {
    final p = await newProduct();
    await buy(d, p, 10, 'CD');
    final line = [
      CommerceIssueLine(description: 'بيع', quantity: '4', unitMinor: 500, productId: p, lotScans: [scan('CD', 4)]),
    ];
    final command = _id(), back = _id();
    final first = await issue(d, _sale, line, command: command);
    expect((await issue(d, _sale, line, command: command))['id'], first['id']);
    expect(await left(d, p), {'AB': 10, 'CD': 6});
    for (var i = 0; i < 2; i++) {
      await giveBack(d, _sale, '${first['id']}', 1, command: back, scans: [scan('CD', 1)]);
    }
    expect(await left(d, p), {'AB': 10, 'CD': 7});
  });

  test('two devices offline: sales and returns by batch meet exactly', () async {
    final p = await newProduct();
    await buy(d, p, 10, 'CD');
    final s = await sell(d, p, 6, [scan('CD', 4)]); // CD 6, AB 8
    final b = await device('الجوال');
    // The second device starts from everything sent so far.
    await sync();
    box[b.replica]!.addAll(sent.keys);
    await sync();
    expect(await left(b, p), {'AB': 8, 'CD': 6});

    await sell(d, p, 2, [scan('CD', 2)]);
    await giveBack(b, _sale, s, 2, scans: [scan('CD', 2)]);
    await sell(b, p, 3); // a phone: oldest first
    expect(await left(d, p), {'AB': 8, 'CD': 4});
    expect(await left(b, p), {'AB': 5, 'CD': 8});
    await sync();
    await sync();
    for (final x in [d, b]) {
      expect(await left(x, p), {'AB': 5, 'CD': 6});
      expect(await x.db.syncNotices(), isEmpty);
    }
  });

  test('two devices sell the last of one batch offline: one stands, books agree', () async {
    final p = await newProduct(); // AB × 10
    final b = await device('الجهاز الثاني');
    await sync();
    box[b.replica]!.addAll(sent.keys);
    await sync();
    await sell(d, p, 7, [scan('AB', 7)]);
    await sell(b, p, 7, [scan('AB', 7)]);
    await sync();
    await sync();
    expect(await left(d, p), {'AB': 3});
    expect(await left(b, p), {'AB': 3});
    expect(await b.db.syncNotices(), hasLength(1), reason: 'the later one is told');
  });

  // The rule all devices share today (phones too): a batch is a limit of its
  // own. The later sale is cancelled and its author told, although another
  // batch had enough. Changing it on the computer alone would leave the
  // computer and the phones with different books.
  test('two devices empty the same batch while another has enough: later one is cancelled and told', () async {
    final p = await newProduct(); // AB × 10
    await buy(d, p, 10, 'CD');
    final b = await device('الجهاز الثاني');
    await sync();
    box[b.replica]!.addAll(sent.keys);
    await sync();
    await sell(d, p, 7);
    await sell(b, p, 7);
    await sync();
    await sync();
    expect(await left(d, p), {'AB': 3, 'CD': 10});
    expect(await left(b, p), {'AB': 3, 'CD': 10});
    expect(await b.db.syncNotices(), hasLength(1));
  });

  for (var seed = 1; seed <= 6; seed++) {
    test('a busy day in random order keeps every batch exact (#$seed)', () async {
      final rnd = Random(seed);
      final p = await newProduct();
      await buy(d, p, 12, 'CD', '2027-06-30');
      final b = await device('الجهاز الثاني');
      await sync();
      box[b.replica]!.addAll(sent.keys);
      await sync();
      final known = <_Device, List<(BusinessInvoiceKind, String)>>{d: [], b: []};
      const names = ['AB', 'CD', 'EF', 'ZZ'];
      for (var i = 0; i < 40; i++) {
        final x = rnd.nextInt(3) == 0 ? b : d;
        try {
          switch (rnd.nextInt(6)) {
            case 0:
              known[x]!.add((_purchase, await buy(x, p, 1 + rnd.nextInt(9), names[rnd.nextInt(3)], '2027-06-30')));
            case 1 || 2:
              final n = 1 + rnd.nextInt(6);
              known[x]!.add((_sale, await sell(x, p, n, [
                for (var k = rnd.nextInt(3); k > 0; k--) scan(names[rnd.nextInt(4)], 1 + rnd.nextInt(4)),
              ])));
            case 3 || 4:
              if (known[x]!.isEmpty) continue;
              final (kind, id) = known[x]![rnd.nextInt(known[x]!.length)];
              // Cancelled since by an earlier sale of the other device.
              if (await x.ledger.commerceInvoice(x.access, kind, id) == null) continue;
              await giveBack(x, kind, id, 1 + rnd.nextInt(3),
                  restock: rnd.nextInt(5) > 0, scans: [scan(names[rnd.nextInt(4)], 1 + rnd.nextInt(3))]);
            default:
              await sync();
          }
        } on BusinessLedgerError {
          // Not enough left, or returned already: refused whole.
        }
        await left(x, p);
      }
      await sync();
      await sync();
      expect(await left(b, p), await left(d, p), reason: 'both devices agree');
    });
  }
}
