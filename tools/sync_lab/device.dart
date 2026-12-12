// One device of the sync lab (run.sh). The same file runs beside the phone's
// released source and beside the computer's.
// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:uuid/uuid.dart';

import '../support/directory_test_keys.dart';
import 'extra.dart';

final _env = Platform.environment;
final _role = _env['SYNC_ROLE']!;
final _phone = _role == 'phone';
final _dir = Directory(_env['SYNC_DIR']!);

const _tables = [
  'business_directory_parties', 'business_local_accounts', 'business_local_bank_legs',
  'business_local_debts', 'business_local_payment_parts',
  'business_commerce_products', 'business_commerce_stock', 'business_commerce_stock_movements',
  'business_commerce_lots', 'business_commerce_lot_consumptions', 'business_commerce_invoices',
  'business_commerce_invoice_lines', 'business_commerce_invoice_payments',
  'business_commerce_party_balances', 'business_commerce_returns', 'business_commerce_return_lines', //
];

void main() {
  late DirectoryWorkspace workspace;
  late String branch;
  late BusinessLedgerAccess access;
  late DirectoryDatabase db;
  var counter = 0;
  final alias = <String, String>{}; // random ids of people, by name
  String id() => const Uuid().v5(Namespace.url.value, 'fyona-lab-$_role-${counter++}');

  Future<void> open() async {
    final root = Directory('${_dir.path}/store-$_role')..createSync(recursive: true);
    db = await DirectoryDatabase.open(
      root: root, workspace: workspace, keys: FixtureDirectoryKeys(root),
    );
  }

  void setup(String account, String org, String b) {
    edition();
    branch = b;
    workspace = DirectoryWorkspace(server: 'http://localhost:18083/api/v1', accountId: account, organizationId: org);
    const kinds = {DirectoryPartyKind.customer, DirectoryPartyKind.supplier};
    access = BusinessLedgerAccess(
      DirectoryAccess(workspace: workspace, branchId: branch, readable: kinds, writable: kinds, financialCutover: true),
      BusinessLedgerAction.values.toSet(),
    );
  }

  Future<List<Map<String, Object?>>> rows(String t) => db.syncRowsOf(t, branch);

  Future<Map<String, Object?>> issue(BusinessInvoiceKind kind, String party, List<CommerceIssueLine> lines,
          {String? cash, int paid = 0}) =>
      db.ledger.issueCommerceDocument(access,
          kind: kind, commandId: id(), currency: 'SAR', partyId: party, lines: lines,
          payments: [if (paid > 0) CommerceIssuePayment(accountId: cash!, originalMinor: paid, paymentCurrency: 'SAR')]);

  Future<void> giveBack(BusinessInvoiceKind kind, String invoice, String cash, int qty, bool restock, String? lot) async {
    final doc = await db.ledger.commerceInvoice(access, kind, invoice);
    if (doc == null) return;
    await db.ledger.confirmCommerceReturn(access,
        commandId: id(), kind: kind, invoiceId: invoice, refundAccountId: cash, allowNegative: false,
        lines: [returnLine('${((doc['items'] as List).first as Map)['id']}', qty, restock, lot)]);
  }

  CommerceIssueLine bought(String? product, int qty, String lot, {Map<String, Object?>? fresh}) => CommerceIssueLine(
      description: 'شراء', quantity: '$qty', unitMinor: 300, productId: product, lotNumber: lot,
      expiryDate: '2027-06-30', newProduct: fresh);

  Future<num> stockOf(String p) async =>
      (await db.ledger.commerceProducts(access)).singleWhere((x) => x['id'] == p)['stock'] as num;

  /// The books hold: batches = stock, batch = in less out, money = its legs.
  Future<void> sound() async {
    final lots = await rows('business_commerce_lots');
    final taken = await rows('business_commerce_lot_consumptions');
    for (final s in await rows('business_commerce_stock')) {
      final own = lots.where((l) => l['product_id'] == s['product_id']);
      expect(own.fold<int>(0, (n, l) => n + (l['remaining_micro'] as int)), (s['quantity_milli'] as int) * 1000,
          reason: '$_role: batches add up to the stock');
    }
    for (final l in lots) {
      final used = taken.where((t) => t['lot_id'] == l['id']).fold<int>(
          0, (n, t) => n + (t['quantity_micro'] as int) - (t['restored_micro'] as int));
      expect(l['remaining_micro'], (l['received_micro'] as int) - used, reason: '$_role: batch ${l['lot_number']}');
      expect(l['remaining_micro'] as int, greaterThanOrEqualTo(0));
    }
    for (final a in await rows('business_local_accounts')) {
      final legs = (await rows('business_local_bank_legs')).where((l) => l['account_id'] == a['id']);
      expect(legs.fold<int>(0, (n, l) => n + (l['delta_minor'] as int)), a['balance_minor'],
          reason: '$_role: the balance is the sum of its movements');
    }
  }

  Future<void> dump(String name, {bool economic = false}) async {
    final out = <String, Object?>{};
    for (final t in _tables) {
      List<Map<String, Object?>> list;
      try {
        list = await rows(t);
      } catch (_) {
        continue;
      }
      final lines = [
        for (final r in list)
          jsonEncode({
            for (final k in r.keys.toList()..sort())
              // Each device's own order of one account's movements; the
              // mirror runs at another moment.
              if (!(t == 'business_local_bank_legs' && (k == 'sequence' || k == 'balance_minor')) &&
                  !(economic && (k.endsWith('_us') || k.endsWith('_at') || k.contains('date') || k == 'digest')))
                k: r[k],
          }),
      ].map((l) => alias.entries.fold(l, (x, e) => x.replaceAll(e.key, e.value))).toList()..sort();
      out[t] = lines;
    }
    File('${_dir.path}/$name-$_role.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert(out));
  }

  test('mirror: one list of work, the same books', () async {
    if (_env['SYNC_MODE'] != 'mirror') return;
    setup('11111111-1111-4111-8111-111111111111', '22222222-2222-4222-8222-222222222222',
        '33333333-3333-4333-8333-333333333333');
    String fixed(String s) => const Uuid().v5(Namespace.url.value, 'mirror-$s');
    await open();
    for (var seed = 1; seed <= 5; seed++) {
      final rnd = Random(seed);
      var n = 0;
      String next() => fixed('$seed-${n++}');
      final cash = next();
      await db.ledger.createAccount(access, commandId: cash, bankName: 'الصندوق $seed', accountName: 'كاش',
          accountNumber: '$seed', currency: 'SAR', openingMinor: 3000000);
      final buyer = (await db.create(access.directory, DirectoryPartyKind.customer, name: 'عميل $seed')).id;
      final seller = (await db.create(access.directory, DirectoryPartyKind.supplier, name: 'مورد $seed')).id;
      alias.addAll({buyer: 'buyer-$seed', seller: 'seller-$seed'});
      final known = <(BusinessInvoiceKind, String)>[];
      String? product;
      Future<void> put(BusinessInvoiceKind kind, List<CommerceIssueLine> lines, int paid) async {
        final r = await db.ledger.issueCommerceDocument(access, kind: kind, commandId: next(), currency: 'SAR',
            partyId: kind == BusinessInvoiceKind.sale ? buyer : seller, lines: lines,
            payments: [if (paid > 0) CommerceIssuePayment(accountId: cash, originalMinor: paid, paymentCurrency: 'SAR')]);
        known.add((kind, '${r['id']}'));
      }

      await put(BusinessInvoiceKind.purchase, [
        bought(null, 50, 'L0', fresh: {'name': 'منتج $seed', 'unit': 'قطعة', 'sell_price': '5'}),
      ], 0);
      final doc = await db.ledger.commerceInvoice(access, BusinessInvoiceKind.purchase, known.first.$2);
      product = '${((doc!['items'] as List).single as Map)['product_id']}';
      for (var i = 0; i < 80; i++) {
        final q = 1 + rnd.nextInt(9), act = rnd.nextInt(6), flag = rnd.nextBool(), pick = rnd.nextInt(1000);
        try {
          switch (act) {
            case 0:
              await put(BusinessInvoiceKind.purchase, [bought(product, q, 'L${pick % 4}')], flag ? q * 300 : 0);
            case 1 || 2:
              await put(BusinessInvoiceKind.sale, [saleLine(product, q, 500, null)], flag ? q * 500 : q * 250);
            case 3 || 4:
              final (kind, inv) = known[pick % known.length];
              final d = await db.ledger.commerceInvoice(access, kind, inv);
              await db.ledger.confirmCommerceReturn(access, commandId: next(), kind: kind, invoiceId: inv,
                  refundAccountId: cash, allowNegative: false,
                  lines: [returnLine('${((d!['items'] as List).first as Map)['id']}', 1 + q % 3, flag, null)]);
            default:
              await db.ledger.adjustCommerceStock(access, productId: product, commandId: next(),
                  mode: flag ? BusinessStockAdjustment.add : BusinessStockAdjustment.remove,
                  amountMilli: q * 1000, expectedMilli: (await stockOf(product) * 1000).round(), reason: 'جرد');
          }
        } on BusinessLedgerError {
          // Refused: the other source must refuse it too (the rows say so).
        }
      }
      await sound();
    }
    await dump('mirror', economic: true);
    await db.close();
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('phone and computer through the relay', () async {
    if (_env['SYNC_MODE'] != 'relay') return;
    final who = jsonDecode(File('${_dir.path}/who.json').readAsStringSync()) as Map;
    setup('${who['account']}', '${who['org']}', '${who['branch']}');
    await open();
    final http = Dio(BaseOptions(
      baseUrl: 'http://127.0.0.1:${_env['SYNC_PORT']}/api/v1/business-relay',
      headers: {'Authorization': 'Bearer ${who[_role]}'},
      receiveTimeout: const Duration(seconds: 60),
      validateStatus: (_) => true,
    ));
    var loseAnswers = 0;
    final places = <String, int>{}; // the server's order, as this device saw it
    final trace = <String>[];
    Future<Map> send(String path, Map<String, Object?> body) async {
      final r = await http.post<Map<String, dynamic>>(path, data: body);
      if (r.statusCode != 200) {
        File('${_dir.path}/gone').writeAsStringSync(_role);
        fail('$_role $path: ${r.statusCode} ${r.data}');
      }
      if (path == '/push' && loseAnswers > 0) {
        loseAnswers--;
        trace.add('answer lost');
        throw const SocketException('the answer was lost on the way');
      }
      return r.data!['data'] as Map;
    }

    final replica = await db.syncReplicaId();
    await db.syncSetAuthor(userId: '${who['account']}', name: _phone ? 'الجوال' : 'الكمبيوتر');

    Future<void> push() async {
      while (true) {
        final out = await db.syncOutbox(limit: 100);
        if (out.isEmpty) return;
        final reply = await send('/push', {
          'replica_id': replica,
          'items': [for (final op in out) {'id': op.id, 'branch_id': op.branchId, 'kind': 'ops', 'payload': op.payload}],
        });
        final got = {for (final i in reply['items'] as List) '${(i as Map)['id']}': i['seq'] as int};
        places.addAll(got);
        trace.add('sent ${got.values.toList()}');
        await db.syncPushed(got);
      }
    }

    /// As BusinessSyncRuntime.receive. Whether nothing more waited.
    Future<bool> receive() async {
      final batch = await send('/pull', {'replica_id': replica, 'wait': 0});
      if (batch['resync_required'] == true && !await db.syncResyncPending()) {
        await db.syncMarkResync(true);
        await send('/snapshot/request', {'replica_id': replica});
      }
      final ack = <String>[], ops = <BusinessSyncDelivery>[], wanted = <(String, String, Set<String>?)>[];
      final items = batch['items'] as List;
      for (final raw in items) {
        final item = raw as Map;
        final payload = jsonDecode(utf8.decode(base64Decode('${item['payload']}'))) as Map;
        switch (item['kind']) {
          case 'snapshot_request':
            wanted.add(('${item['id']}', '${payload['replica_id']}', (payload['branch_ids'] as List?)?.cast<String>().toSet()));
          case 'snapshot':
            await db.syncApplySnapshot(Map<String, Object?>.from(payload));
            await send('/snapshot/applied', {'replica_id': replica});
            ack.add('${item['id']}');
          default:
            final verified = Map<String, Object?>.from(payload);
            if (item['actor_user_id'] case final String a) verified['author_user'] = a;
            ops.add((id: '${item['id']}', seq: item['seq'] as int?, kind: 'ops', branchId: item['branch_id'] as String?, payload: verified));
        }
      }
      final drained = batch['drained'] == true;
      if (ops.isNotEmpty || drained) {
        // The computer's runtime asks for the place of its own work first.
        // The released phone does not: a lost answer followed by someone
        // else's conflicting work leaves the two different (known fault,
        // SYNC_PHONE_FAULT=1 shows it; test/business_sync_convergence_test).
        if (!_phone || _env['SYNC_PHONE_FAULT'] != '1') {
          loseAnswers = 0;
          await push();
        }
        for (final o in ops) {
          if (o.seq != null) places[o.id] = o.seq!;
        }
        trace.add('got ${[for (final o in ops) o.seq]} head ${batch['head']}${drained ? '' : ' more'}');
        ack.addAll(await db.syncApply(ops, drained: drained, head: (batch['head'] as num?)?.toInt() ?? 0));
      }
      if (ack.isNotEmpty) await send('/ack', {'replica_id': replica, 'ids': ack});
      if (drained) {
        for (final (item, target, branches) in wanted) {
          await push();
          final copy = await db.syncSnapshot(branchIds: branches);
          if (copy == null) continue;
          await send('/snapshot/serve', {'replica_id': replica, 'target': target, 'payload': copy});
          await send('/ack', {'replica_id': replica, 'ids': [item]});
        }
      }
      return drained && items.isEmpty;
    }

    var stage = 0;
    /// Both devices are at the same point of the story.
    Future<void> meet([String note = '']) async {
      stage++;
      File('${_dir.path}/stage-$stage-$_role').writeAsStringSync(note);
      final other = File('${_dir.path}/stage-$stage-${_phone ? 'computer' : 'phone'}');
      final until = DateTime.now().add(const Duration(minutes: 4));
      while (!other.existsSync()) {
        if (DateTime.now().isAfter(until) || File('${_dir.path}/gone').existsSync()) fail('$_role: the other device never reached stage $stage');
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
    }

    /// Everything each one has reaches the other.
    Future<void> settle() async {
      for (var round = 0; round < 3; round++) {
        await push();
        await meet();
        while (!await receive()) {}
        await meet();
      }
      expect(await db.syncOutbox(), isEmpty, reason: '$_role: everything left');
      expect(await db.syncHeldCount(), 0, reason: '$_role: nothing is waiting');
      await sound();
    }

    /// What this device decided, in the server's order, and who was told.
    Future<void> explain(String name) async {
      final applied = await db.syncAppliedOps();
      File('${_dir.path}/$name-$_role.log').writeAsStringSync([
        for (final MapEntry(:key, :value) in places.entries)
          if (!applied.contains(key)) 'cancelled $value $key',
        for (final n in await db.syncNotices()) 'told ${places[n.opId]} ${n.opId} ${n.kind} ${n.details}',
      ].join('\n'));
      print('TRACE ${trace.reversed.take(60).toList().reversed.join(' | ')}');
      await meet();
      if (_phone) return;
      final x = File('${_dir.path}/$name-phone.log').readAsLinesSync().toSet();
      final y = File('${_dir.path}/$name-computer.log').readAsLinesSync().toSet();
      print('DECIDED phone only:\n${x.difference(y).join('\n')}\nDECIDED computer only:\n${y.difference(x).join('\n')}');
    }

    Future<void> check(String name) async {
      await dump(name);
      await meet();
      final a = File('${_dir.path}/$name-phone.json').readAsStringSync();
      final b = File('${_dir.path}/$name-computer.json').readAsStringSync();
      if (a != b) {
        await explain(name);
        final x = a.split('\n').toSet(), y = b.split('\n').toSet();
        fail('$name: the books differ\nphone only: ${x.difference(y).take(6).join('\n')}\ncomputer only: ${y.difference(x).take(6).join('\n')}');
      }
      if (_phone) print('SAME  $name  ${a.split('\n').length} rows');
      await meet();
    }

    final cash = const Uuid().v5(Namespace.url.value, 'lab-cash');
    final plan = File('${_dir.path}/plan.json');
    if (_phone) {
      await send('/register', {'replica_id': replica});
      await db.ledger.createAccount(access, commandId: cash, bankName: 'الصندوق', accountName: 'كاش',
          accountNumber: '1', currency: 'SAR', openingMinor: 9000000);
      final buyer = (await db.create(access.directory, DirectoryPartyKind.customer, name: 'عميل')).id;
      final seller = (await db.create(access.directory, DirectoryPartyKind.supplier, name: 'مورد')).id;
      final first = await issue(BusinessInvoiceKind.purchase, seller, [
        bought(null, 60, 'AB', fresh: {'name': 'ماء', 'unit': 'قطعة', 'sell_price': '5'}),
      ]);
      final doc = await db.ledger.commerceInvoice(access, BusinessInvoiceKind.purchase, '${first['id']}');
      final p = '${((doc!['items'] as List).single as Map)['product_id']}';
      await issue(BusinessInvoiceKind.purchase, seller, [bought(p, 60, 'CD')]);
      final s = await issue(BusinessInvoiceKind.sale, buyer, [saleLine(p, 10, 500, null)]);
      plan.writeAsStringSync(jsonEncode({'buyer': buyer, 'seller': seller, 'product': p, 'sale': s['id']}));
      await push();
    }
    await meet();
    if (!_phone) {
      // A computer added to a shop that already works: it takes a full copy.
      final reg = await send('/register', {'replica_id': replica});
      expect(reg['resync_required'], isTrue);
      await db.syncMarkResync(true);
      await send('/snapshot/request', {'replica_id': replica});
    }
    await meet();
    await settle();
    await check('1-new-computer');

    final p = jsonDecode(plan.readAsStringSync()) as Map;
    final product = '${p['product']}', buyer = '${p['buyer']}', seller = '${p['seller']}';

    // One sale, returned in parts on both while offline.
    await giveBack(BusinessInvoiceKind.sale, '${p['sale']}', cash, 2, true, named ? 'AB' : null);
    // The same batch sold on both; enough of it for both.
    await issue(BusinessInvoiceKind.sale, buyer, [saleLine(product, 5, 500, named ? 'CD' : null)], cash: cash, paid: 2500);
    await settle();
    await check('2-offline-sales-and-returns');

    // Busy days: each works alone for a while, answers get lost, the program
    // is closed and opened with work not sent yet.
    for (var day = 1; day <= 6; day++) {
      final rnd = Random(day * 10 + (_phone ? 1 : 2));
      final known = <(BusinessInvoiceKind, String)>[];
      for (final i in await rows('business_commerce_invoices')) {
        known.add((i['invoice_type'] == 'sale' ? BusinessInvoiceKind.sale : BusinessInvoiceKind.purchase, '${i['id']}'));
      }
      for (var i = 0; i < 20; i++) {
        final q = 1 + rnd.nextInt(5);
        final lot = ['AB', 'CD', 'EF', null][rnd.nextInt(4)];
        try {
          switch (rnd.nextInt(6)) {
            case 0:
              known.add((BusinessInvoiceKind.purchase,
                  '${(await issue(BusinessInvoiceKind.purchase, seller, [bought(product, q * 3, lot ?? 'EF')], cash: cash, paid: rnd.nextBool() ? q * 900 : 0))['id']}'));
            case 1 || 2:
              known.add((BusinessInvoiceKind.sale,
                  '${(await issue(BusinessInvoiceKind.sale, buyer, [saleLine(product, q, 500, lot)], cash: cash, paid: rnd.nextBool() ? q * 500 : 0))['id']}'));
            case 3 || 4:
              final (kind, inv) = known[rnd.nextInt(known.length)];
              await giveBack(kind, inv, cash, 1, rnd.nextInt(4) > 0, lot);
            default:
              await db.ledger.adjustCommerceStock(access, productId: product, commandId: id(),
                  mode: rnd.nextBool() ? BusinessStockAdjustment.add : BusinessStockAdjustment.remove,
                  amountMilli: 1000, expectedMilli: (await stockOf(product) * 1000).round(), reason: 'جرد');
          }
        } on BusinessLedgerError {
          // Not enough left, or returned already.
        }
        if (rnd.nextInt(7) == 0) {
          loseAnswers = rnd.nextInt(2);
          try {
            await push();
          } on SocketException {
            // Sent again later; the relay knows it already.
          }
        }
        if (rnd.nextInt(9) == 0) await receive();
      }
      loseAnswers = 0;
      if (day.isEven) {
        await db.close();
        await open();
      }
      await settle();
      await check('3-day-$day');
    }

    // Both sell everything that is left, offline: one stands.
    final left = (await stockOf(product)).toInt();
    final before = (await db.syncNotices()).length;
    if (left > 0) await issue(BusinessInvoiceKind.sale, buyer, [saleLine(product, left, 500, null)]);
    await settle();
    await check('4-last-pieces-sold-twice');
    expect(await stockOf(product), 0, reason: 'sold once, not twice');
    final told = (await db.syncNotices()).length - before;
    File('${_dir.path}/told-$_role').writeAsStringSync('$told');
    await meet();
    final all = [for (final r in ['phone', 'computer']) int.parse(File('${_dir.path}/told-$r').readAsStringSync())];
    expect(all.reduce((a, b) => a + b), 1, reason: 'exactly one device is told');
    if (_phone) print('SAME  one of the two sales was cancelled and its device told ($left pieces)');
    await db.close();
  }, timeout: const Timeout(Duration(minutes: 25)));
}
