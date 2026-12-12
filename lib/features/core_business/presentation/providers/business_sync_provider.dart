import '../../../../core/desktop/desktop_edition.dart';
import '../../../../core/diagnostics/client_diagnostics.dart';
import '../../../../core/background/background_sync.dart';
import 'dart:async';

import '../../../../core/utils/currency_formatter.dart';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/directory_pilot_build.dart';
import '../../../../core/di/providers.dart' show secureStorageProvider;
import '../../../../core/services/connectivity_service.dart';
import '../../../../core/utils/document_number.dart';
import '../../../../shared/providers/current_user_provider.dart';
import '../../../ai/domain/agent/chat_persistence.dart';
import '../../../branches/data/branch_scope.dart';
import 'remote_business_reset.dart';
import '../../data/local_directory/directory_database.dart';
import '../../data/local_directory/directory_pilot.dart';
import '../../data/local_directory/directory_scope.dart';
import '../../data/local_ledger/business_relay_identity.dart';
import 'business_ledger_session.dart';
import 'business_relay_http_provider.dart';

/// Bumped whenever operations from other devices were stored here, so open
/// screens re-read the local database (no network wait, no spinner).
final businessSyncRevisionProvider = StateProvider<int>((ref) => 0);

/// Unread system notices (e.g. an operation cancelled because another device
/// did the same thing first).
final businessSyncNoticesProvider =
    FutureProvider<List<BusinessSyncNotice>>((ref) async {
      ref.watch(businessSyncRevisionProvider);
      final scope = ref.watch(businessLocalLedgerScopeProvider);
      if (scope == null) return const [];
      final store = ref.watch(directoryPilotStoreProvider);
      return store.withSync(scope, (db) => db.syncNotices(), write: false);
    });

Future<void> markBusinessSyncNoticesRead(Ref ref) async {
  try {
    final scope = ref.read(businessLocalLedgerScopeProvider);
    if (scope == null) return;
    await ref
        .read(directoryPilotStoreProvider)
        .withSync(scope, (db) => db.syncMarkNoticesRead());
    ref.read(businessSyncRevisionProvider.notifier).state++;
  } catch (_) {}
}

/// Moves this device's Business operations to the relay and stores the
/// operations of the other devices. Saving never waits for it.
///
/// * Sending: right after every local save (and on reconnect/resume).
/// * Receiving: a long poll held open by the relay, so the other device's work
///   shows up within a second or two while both are online.
final _businessSyncRuntimeProvider = Provider.autoDispose<void>((ref) {
  if (!DirectoryPilotBuild.enabled) return;
  final scope = ref.watch(businessLocalLedgerScopeProvider);
  if (scope == null || scope.workspace.server != DirectoryPilotBuild.baseUrl) {
    return;
  }
  // A context of an earlier session (BranchScope.heldToken) only reads the
  // device ledger: nothing is exchanged with the relay until the server signs
  // the fresh one (a branch switch rebuilds this runtime).
  if (BranchScope.token == null) return;
  final network = ref.watch(connectivityServiceProvider);
  final http = ref.watch(businessRelayHttpProvider);
  final store = ref.watch(directoryPilotStoreProvider);
  final secure = ref.watch(secureStorageProvider);
  final cancel = CancelToken();
  String? replica;
  Future<void>? registering;
  var pushing = false, pushAgain = false, listening = false;
  int? heldReported;

  bool current() =>
      !cancel.isCancelled &&
      sameDirectoryScope(scope, ref.read(businessLocalLedgerScopeProvider));

  bool awake() =>
      current() &&
      network.isOnline &&
      BackgroundSync.mayRun;

  Future<Map<String, dynamic>> send(
    String path,
    Map<String, Object?> body, {
    Duration? receive,
  }) async {
    final auth = await readBusinessRelayIdentity(
      secure,
      scope.workspace.accountId,
    );
    if (auth == null ||
        !current() ||
        !network.isOnline ||
        BranchScope.token == null) {
      throw const DirectoryAccessDenied();
    }
    final response = await http.post<Map<String, dynamic>>(
      '${scope.workspace.server}/business-relay$path',
      data: body,
      cancelToken: cancel,
      options: Options(
        followRedirects: false,
        receiveTimeout: receive,
        headers: {
          'Authorization': 'Bearer ${auth.accessToken}',
          // Names the organization this device works in (an employee works
          // in the employer's).
          if (BranchScope.token != null) 'X-Branch-Token': BranchScope.token!,
        },
      ),
    );
    final data = response.data?['data'];
    if (data is! Map<String, dynamic>) {
      throw const FormatException('Invalid relay response');
    }
    return data;
  }

  /// A device the relay no longer knows (e.g. retired) registers again and
  /// rejoins with a full copy.
  void forgetOn403(Object error) {
    if (error is DioException && error.response?.statusCode == 403) {
      replica = null;
    }
  }

  Future<T> local<T>(Future<T> Function(DirectoryDatabase db) action) =>
      store.withSync(scope, action);

  var migrated = false;

  /// Once per branch: a branch that still holds Business data on the server
  /// (from before local mode) is moved onto this owner device, then carried
  /// to the other devices by the relay. Retries are safe: the same export is
  /// returned and an existing receipt is never imported twice.
  Future<void> migrateLegacy() async {
    if (migrated || scope.member) return;
    final auth = await readBusinessRelayIdentity(secure, scope.workspace.accountId);
    if (auth == null || !current() || !network.isOnline) return;
    final headers = {
      'Authorization': 'Bearer ${auth.accessToken}',
      if (BranchScope.token != null) 'X-Branch-Token': BranchScope.token!,
    };
    final base = '${scope.workspace.server}/local-migration';
    final status = (await http.get<Map<String, dynamic>>(
      '$base/status',
      queryParameters: {'branch_id': scope.branchId},
      cancelToken: cancel,
      options: Options(headers: headers),
    )).data?['data'];
    Future<void> purge(String snapshotId, String digest) => http.post<Map<String, dynamic>>(
      '$base/purge',
      data: {'branch_id': scope.branchId, 'snapshot_id': snapshotId, 'digest': digest},
      cancelToken: cancel,
      options: Options(headers: headers, receiveTimeout: const Duration(minutes: 3)),
    );
    if (status is Map && status['purge_pending'] == true) {
      // Stored here earlier; the server still holds the old rows.
      await purge('${status['snapshot_id']}', '${status['digest']}');
    }
    if (status is! Map || status['needed'] != true) {
      migrated = true;
      return;
    }
    final export = (await http.post<Map<String, dynamic>>(
      '$base/export',
      data: {'branch_id': scope.branchId, 'server': scope.workspace.server},
      cancelToken: cancel,
      options: Options(headers: headers, receiveTimeout: const Duration(minutes: 3)),
    )).data?['data'];
    if (export is! Map || '${export['body']}'.isEmpty) return;
    final digest = '${export['digest']}';
    var receipt = await local((db) => db.cutoverFixtureReceipt(scope, live: true));
    receipt ??= await local(
      (db) => db.importCutoverFixture(
        scope,
        payload: base64Decode('${export['body']}'),
        expectedDigest: digest,
        live: true,
      ),
    );
    final BusinessCutoverReceipt done = receipt!;
    await local((db) => db.projectFixtureCommerce(scope, done, live: true));
    await http.post<Map<String, dynamic>>(
      '$base/ack',
      data: {
        'branch_id': scope.branchId,
        'snapshot_id': done.snapshotId,
        'digest': done.digest,
      },
      cancelToken: cancel,
      options: Options(headers: headers),
    );
    // The device holds it now: the server forgets the legacy rows.
    await purge(done.snapshotId, done.digest);
    migrated = true;
    ref.read(businessSyncRevisionProvider.notifier).state++;
    ref.read(businessBankRevisionProvider.notifier).state++;
    ref.read(businessOperationsRevisionProvider.notifier).state++;
  }

  void changed() {
    if (!current()) return;
    ref.read(businessSyncRevisionProvider.notifier).state++;
    ref.read(businessBankRevisionProvider.notifier).state++;
    ref.read(businessOperationsRevisionProvider.notifier).state++;
  }

  Future<String> ready() async {
    final known = replica;
    if (known != null) return known;
    await (registering ??= () async {
      final id = await local((db) => db.syncReplicaId());
      final user = ref.read(currentUserProvider);
      if (user != null) {
        await local(
          (db) => db.syncSetAuthor(
            userId: user.id,
            name: (user.fullName ?? user.username ?? '').trim(),
          ),
        );
      }
      final reg = await send('/register', {'replica_id': id});
      if (reg['resync_required'] == true) {
        await local((db) => db.syncMarkResync(true));
      }
      replica = id;
    }().whenComplete(() => registering = null));
    return replica!;
  }

  /// Everything saved here leaves the device; nothing made here is lost even
  /// before a resync.
  Future<void> push() async {
    final id = await ready();
    try {
      await migrateLegacy();
    } catch (_) {
      // Retried on the next round; nothing is lost on either side.
    }
    while (current()) {
      final out = await local((db) => db.syncOutbox(limit: 100));
      if (out.isEmpty) break;
      final notices = <String, Map<String, Object?>>{};
      if (!scope.member) {
        for (final op in out) {
          try {
            final n = await local((db) => db.syncEmployeeNotice(op.id));
            final text = n == null ? null : employeeFinanceNotice(n);
            if (text != null) notices[op.id] = text;
          } catch (_) {}
        }
      }
      Future<Map> pushItems(bool withNotices) => send('/push', {
        'replica_id': id,
        'items': [
          for (final op in out)
            {
              'id': op.id,
              'branch_id': op.branchId,
              'kind': 'ops',
              'payload': op.payload,
              if (withNotices)
                if (notices[op.id] case final notice?) 'notice': notice,
            },
        ],
      });
      Map reply;
      try {
        reply = await pushItems(notices.isNotEmpty);
      } on DioException catch (e) {
        // A server without the employee notice refuses the extra field: the
        // operations themselves must still leave (never stuck in the outbox).
        if (notices.isEmpty || e.response?.statusCode != 422) rethrow;
        reply = await pushItems(false);
      }
      await local(
        (db) => db.syncPushed({
          for (final item in reply['items'] as List)
            '${(item as Map)['id']}': item['seq'] as int,
        }),
      );
    }
    if (await local((db) => db.syncResyncPending())) {
      await send('/snapshot/request', {'replica_id': id});
    }
  }

  void pushSoon() {
    if (!awake()) return;
    if (pushing) {
      pushAgain = true;
      return;
    }
    pushing = true;
    unawaited(() async {
      try {
        do {
          pushAgain = false;
          await push();
        } while (pushAgain && awake());
      } catch (error) {
        // Offline, expired login, server busy: it waits in the outbox.
        forgetOn403(error);
        if (error is DioException && error.response?.statusCode == 410) {
          // Access was removed: what was done here after that is cancelled,
          // and the user is told why.
          try {
            await local((db) => db.syncRejectOutbox());
            changed();
          } catch (_) {}
        }
      } finally {
        pushing = false;
      }
    }());
  }

  /// 12-12 (computer edition): work that left without an answer may already
  /// stand BEFORE what was just received. Asking again gives its place (the
  /// relay never counts it twice); without an answer nothing is stored now
  /// and the round is repeated.
  Future<void> placeOwnWork() async {
    if ((await local((db) => db.syncOutbox(limit: 1))).isEmpty) return;
    try {
      await push();
    } on DioException catch (e) {
      // Refused: it has no place there. What others did is still stored.
      final status = e.response?.statusCode ?? 0;
      if (status < 400 || status >= 500 || status == 408 || status == 429) rethrow;
    }
  }

  /// One receive round. Returns whether the relay had nothing more.
  Future<bool> receive({required int wait}) async {
    final id = await ready();
    final batch = await send(
      '/pull',
      {'replica_id': id, 'wait': wait},
      receive: Duration(seconds: wait + 20),
    );
    final items = [
      for (final raw in batch['items'] as List? ?? const [])
        Map<String, Object?>.from(raw as Map),
    ];
    if (batch['resync_required'] == true &&
        !await local((db) => db.syncResyncPending())) {
      await local((db) => db.syncMarkResync(true));
      await send('/snapshot/request', {'replica_id': id});
    }
    final ack = <String>[];
    final requests = <({String id, String target, List<String>? branches})>[];
    final ops = <BusinessSyncDelivery>[];
    var stored = false;
    BusinessResetNotice? resetByOther;
    for (final item in items) {
      final payload = jsonDecode(
        utf8.decode(base64Decode(item['payload'] as String)),
      );
      switch (item['kind']) {
        case 'snapshot_request':
          // Owner 09-12 (an operation that never reached a newly joined
          // device): the copy was made BEFORE the operations waiting in
          // this same batch were stored, so it left without them. It is
          // made below, after everything received is stored.
          requests.add((
            id: item['id'] as String,
            target: (payload as Map)['replica_id'] as String,
            branches: (payload['branch_ids'] as List?)?.cast<String>(),
          ));
        case 'reset':
          // The owner reset the whole account (another device): this copy
          // of the workspace is emptied, with its Sara conversation.
          await local((db) => db.syncWipe());
          try {
            final user = ref.read(currentUserProvider)?.id;
            if (user != null) ChatPersistence.instance.clearMessages('${user}_business');
          } catch (_) {}
          DocumentSerials.put(const {});
          ack.add(item['id'] as String);
          stored = true;
          final who = (payload as Map)['reset'];
          resetByOther = BusinessResetNotice.fromJson(who is Map ? who : const {});
        case 'snapshot':
          await local(
            (db) => db.syncApplySnapshot(Map<String, Object?>.from(payload as Map)),
          );
          await send('/snapshot/applied', {'replica_id': id});
          ack.add(item['id'] as String);
          stored = true;
        default:
          // Red team 06-12: WHO wrote an operation is what the server saw
          // (the signed-in account that pushed it), never what the sending
          // device wrote inside it — a modified employee app could otherwise
          // sign as the owner and skip the permission check below.
          final verified = Map<String, Object?>.from(payload as Map);
          final actor = item['actor_user_id'];
          if (actor is String && actor.isNotEmpty) verified['author_user'] = actor;
          ops.add((
            id: item['id'] as String,
            seq: item['seq'] as int?,
            kind: 'ops',
            branchId: item['branch_id'] as String?,
            payload: verified,
          ));
      }
    }
    final drained = batch['drained'] == true;
    // Even with nothing new, a drained inbox lets this device decide its own
    // pending conflicts for good.
    if (ops.isNotEmpty || drained) {
      if (DesktopEdition.enabled) await placeOwnWork();
      ack.addAll(
        await local(
          (db) => db.syncApply(
            ops,
            drained: drained,
            head: (batch['head'] as num?)?.toInt() ?? 0,
          ),
        ),
      );
      stored = stored || ops.isNotEmpty;
      // Owner 09-12: operations waiting for rows this phone never received
      // are reported (count only), so a gap is seen and not guessed.
      try {
        final held = await local((db) => db.syncHeldCount());
        if (held != heldReported) {
          heldReported = held;
          ClientDiagnostics.record('biz_sync_held', '$held');
        }
      } catch (_) {}
    }
    if (ack.isNotEmpty) {
      await send('/ack', {'replica_id': id, 'ids': ack});
    }
    // A full copy is handed over only when nothing received is still
    // waiting to be stored here; otherwise the request stays on the relay
    // and comes again with the next round.
    if (requests.isNotEmpty && drained) {
      for (final request in requests) {
        await push(); // a copy is complete only with nothing unsent
        final snapshot = await local(
          (db) => db.syncSnapshot(branchIds: request.branches?.toSet()),
        );
        if (snapshot == null) continue;
        await send('/snapshot/serve', {
          'replica_id': id,
          'target': request.target,
          'payload': snapshot,
        });
        await send('/ack', {'replica_id': id, 'ids': [request.id]});
      }
    }
    if (resetByOther != null) {
      // Owner 06-12: no device stays inside a branch after a reset. The
      // reset is acknowledged above (so it never comes again); the branch
      // choice is forgotten, the user is told which device reset, and the
      // app restarts fresh.
      unawaited(RemoteBusinessReset.handle(resetByOther, alreadyWiped: true));
      return true;
    }
    if (stored) changed();
    return drained && items.isEmpty;
  }

  void listen() {
    if (listening || !awake()) return;
    listening = true;
    unawaited(() async {
      var quiet = false;
      try {
        while (awake()) {
          try {
            quiet = await receive(wait: quiet ? 20 : 0);
          } catch (error) {
            forgetOn403(error);
            quiet = false;
            if (!awake()) break;
            await Future<void>.delayed(const Duration(seconds: 5));
          }
        }
      } finally {
        listening = false;
      }
    }());
  }

  void wake() {
    pushSoon();
    listen();
  }

  final writes = businessSyncLocalWrites.stream.listen((_) {
    // Saved offline and the app is then closed or killed: the «when
    // online» job must already exist (owner 09-12).
    BackgroundSync.requestSoon();
    pushSoon();
  });
  final untrack = BackgroundSync.trackWork(
    () async => pushing || (await local((db) => db.syncOutbox(limit: 1))).isNotEmpty,
  );
  final subscription = network.onConnectivityChanged.listen((online) {
    if (online) wake();
  });
  final lifecycle = AppLifecycleListener(onResume: wake);
  // Owner 08-12: a background run (app closed or in the background).
  void backgroundWake() => wake();
  BackgroundSync.wake.addListener(backgroundWake);
  final timer = Timer.periodic(const Duration(seconds: 30), (_) => wake());
  scheduleMicrotask(wake);
  ref.onDispose(() {
    BackgroundSync.wake.removeListener(backgroundWake);
    untrack();
    cancel.cancel();
    writes.cancel();
    subscription.cancel();
    lifecycle.dispose();
    timer.cancel();
  });
});

/// Mounted once inside the Business UI.
class BusinessSyncRuntime extends ConsumerWidget {
  const BusinessSyncRuntime({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(_businessSyncRuntimeProvider);
    return child;
  }
}


/// The employee's notice for a salary/debt operation (Arabic like the rest of
/// the employment notices; amount in the user's money format and the
/// currency's Arabic name — never «YER_OLD»).
Map<String, Object?>? employeeFinanceNotice(Map<String, Object?> n) {
  final minor = n['amount_minor'];
  final currency = '${n['currency'] ?? ''}';
  if (minor is! int || currency.isEmpty) return null;
  final title = switch (n['kind']) {
    'salary' => 'تم صرف راتبك',
    'debt_settlement' => 'تم تسجيل سداد دين',
    'debt' => 'تم تسجيل دين',
    _ => null,
  };
  if (title == null) return null;
  return {
    'user_id': n['user_id'],
    'title': title,
    'body': formatAmountProse(minor / 100, currency),
    'route': '/employee-profile',
  };
}

/// The same runtime, kept alive by the background sync while the app is
/// closed (owner 08-12).
final businessSyncBackgroundRuntime = _businessSyncRuntimeProvider;
