// Consistency audit (08-12): shared fixture for the multi-device financial
// contradiction tests. Not a test file itself. Mirrors the relay used in
// test/business_sync_engine_test.dart (business_relay.py semantics).
import 'dart:io';

import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_party.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/core_business/data/local_ledger/business_money.dart';
import 'package:uuid/uuid.dart';

import 'directory_test_keys.dart';

String auditId() => const Uuid().v4();
const auditCustomer = DirectoryPartyKind.customer;
const auditSupplier = DirectoryPartyKind.supplier;

final class AuditRelay {
  int head = 0;
  final ops = <String,
      ({int seq, String from, Map<String, Object?> payload, String? branch})>{};
  final inbox = <String, Set<String>>{};

  void register(String replica) => inbox.putIfAbsent(replica, () => {});

  /// Pushes the device's outbox; returns the op ids sequenced, in order.
  Future<List<String>> push(AuditDevice d) async {
    final out = await d.db.syncOutbox();
    final sequenced = <String, int>{};
    for (final op in out) {
      final seen = ops[op.id];
      final seq = seen?.seq ?? ++head;
      if (seen == null) {
        ops[op.id] =
            (seq: seq, from: d.replica, payload: op.payload, branch: op.branchId);
        for (final other in inbox.keys) {
          if (other != d.replica) inbox[other]!.add(op.id);
        }
      }
      sequenced[op.id] = seq;
    }
    await d.db.syncPushed(sequenced);
    return sequenced.keys.toList();
  }

  Future<void> pull(AuditDevice d) async {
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

  Future<void> sync(List<AuditDevice> devices) async {
    for (final d in devices) {
      await push(d);
    }
    for (final d in devices) {
      await pull(d);
    }
  }

  /// Sync until quiet (two rounds is what the engine needs for notices).
  Future<void> settle(List<AuditDevice> devices) async {
    await sync(devices);
    await sync(devices);
    await sync(devices);
  }
}

final class AuditDevice {
  AuditDevice(this.db, this.replica, this.access, this.directory, this.name);
  final DirectoryDatabase db;
  final String replica;
  final BusinessLedgerAccess access;
  final DirectoryAccess directory;
  final String name;
  BusinessLedger get ledger => db.ledger;

  @override
  String toString() => name;

  DirectoryPartyReference party(DirectoryPartyKind kind, String id) =>
      DirectoryPartyReference(scope: directory, kind: kind, id: id);

  Future<int> balance(String account) async => (await ledger.accounts(access))
      .singleWhere((row) => row['id'] == account)['balance_minor'] as int;

  Future<num> stock(String product) async =>
      (await ledger.commerceProducts(access))
          .singleWhere((p) => p['id'] == product)['stock'] as num;

  /// Ids of operations waiting in the outbox (latest last).
  Future<List<String>> outboxIds() async =>
      [for (final o in await db.syncOutbox()) o.id];

  /// Runs [action] and returns the id of the sync operation it produced.
  Future<String> op(Future<Object?> Function() action) async {
    final before = (await outboxIds()).toSet();
    await action();
    final made = (await outboxIds()).where((id) => !before.contains(id)).toList();
    if (made.length != 1) {
      throw StateError('expected one operation, got ${made.length}');
    }
    return made.single;
  }

  Future<List<Map<String, Object?>>> rows(String table) =>
      db.syncRowsOf(table, directory.branchId);
}

final class AuditFleet {
  AuditFleet();
  final workspace = DirectoryWorkspace(
    server: 'http://localhost:18083/api/v1',
    accountId: auditId(),
    organizationId: auditId(),
  );
  final branch = auditId();
  final roots = <Directory>[];
  final devices = <AuditDevice>[];
  final relay = AuditRelay();

  Future<AuditDevice> device(String name) async {
    final root = await Directory.systemTemp.createTemp('fyona-audit-');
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
      readable: {auditCustomer, auditSupplier},
      writable: {auditCustomer, auditSupplier},
      financialCutover: true,
    );
    final d = AuditDevice(
      db,
      replica,
      BusinessLedgerAccess(directory, BusinessLedgerAction.values.toSet()),
      directory,
      name,
    );
    devices.add(d);
    return d;
  }

  Future<void> close() async {
    for (final d in devices) {
      await d.db.close();
    }
    for (final root in roots) {
      if (await root.exists()) await root.delete(recursive: true);
    }
  }

  Future<String> openAccount(AuditDevice d,
      {int opening = 0, String currency = 'SAR', String name = 'الصندوق'}) async {
    final id = auditId();
    await d.ledger.createAccount(
      d.access,
      commandId: id,
      bankName: name,
      accountName: 'كاش',
      accountNumber: '1',
      currency: currency,
      openingMinor: opening,
    );
    return id;
  }

  Future<String> stockedProduct(AuditDevice d, int pieces) async {
    final supplier =
        await d.db.create(d.directory, auditSupplier, name: 'مورد ${auditId().substring(0, 4)}');
    final purchase = await d.ledger.issueCommerceDocument(
      d.access,
      kind: BusinessInvoiceKind.purchase,
      commandId: auditId(),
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
}
