import 'dart:convert';
import 'dart:io';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../../features/core_business/data/local_directory/directory_database.dart';
import '../../features/core_business/data/local_directory/directory_pilot.dart';
import '../../features/core_business/data/local_directory/directory_scope.dart';
import '../../features/personal/data/ledger/personal_ledger_backup.dart';
import '../../features/personal/data/ledger/personal_ledger_database.dart';
import '../../features/personal/domain/services/backup/backup_integrity.dart';
import '../../features/personal/domain/services/backup/backup_snapshot.dart';
import '../../features/personal/domain/services/backup_service.dart' as v1;
import '../storage/free_space.dart';
import 'backup_worker.dart';

/// Applying a verified v2 copy goes through the app's OWN, proven restore
/// paths — never by swapping the live database — so every accounting,
/// sync and permission rule that already protects a restore still applies:
///
/// * Personal: the copy is read into the regular v4 snapshot and handed to
///   the existing restore (validation, merge by stable ids, and the
///   restored rows reach the user's other devices through the relay).
/// * Business: the copy produces the regular per-branch archive, applied by
///   the existing branch restore (only into an empty branch, marked as a
///   recovered ledger that cannot publish to the relay until re-approved).
abstract final class BackupBridges {
  /// Personal extras stored with every run.
  static Future<Map<String, dynamic>> personalExtras(v1.BackupService svc) async {
    final id = svc.boundIdentity;
    return {
      'prefs': await BackupSnapshotBuilder.readUserPrefs(),
      if (id != null) 'local_user_id': id.localUserId,
      if (id != null) 'user_uuid': id.serverUserUuid,
    };
  }

  /// The v4 snapshot of a restored Personal ledger copy.
  static Future<Map<String, dynamic>> personalSnapshot(
      Database copy, Map<String, dynamic>? extras, {required int localUserId, required String appVersion}) async {
    final user = (extras?['local_user_id'] as num?)?.toInt() ?? localUserId;
    Future<List<Map<String, dynamic>>> table(String t) async {
      if (t == PersonalLedgerBackup.mirrorTable) {
        final rows = await copy.rawQuery('SELECT seq, user_id, entity_type, id, data_json, updated_us '
            'FROM ${PersonalLedgerDatabase.rows} WHERE deleted = 0 ORDER BY seq ASC');
        return [
          for (final r in rows)
            {
              'id': r['seq'], 'user_id': r['user_id'], 'entity_type': r['entity_type'], 'remote_id': r['id'],
              'data_json': r['data_json'],
              'updated_at': DateTime.fromMicrosecondsSinceEpoch((r['updated_us'] as num).toInt()).toIso8601String(),
            },
        ];
      }
      if (PersonalLedgerDatabase.legacyTables.contains(t)) {
        return [for (final r in await copy.query(t)) Map<String, dynamic>.from(r)];
      }
      return const []; // users / file_uploads are not part of the ledger
    }

    Future<List<Map<String, dynamic>>> mirror(String type) async => [
          for (final r in await copy.rawQuery(
              'SELECT data_json FROM ${PersonalLedgerDatabase.rows} '
              'WHERE user_id = ? AND entity_type = ? AND deleted = 0 ORDER BY seq ASC',
              [user, type]))
            if (_map(r['data_json']) case final m?) m,
        ];

    return BackupSnapshotBuilder.build(
      localUserId: localUserId,
      serverUserUuid: '${extras?['user_uuid'] ?? ''}',
      appVersion: appVersion,
      source: 'backup-v2',
      tableSource: table,
      mirrorSource: mirror,
      preferences: (extras?['prefs'] as Map?)?.cast<String, dynamic>() ?? const {},
    );
  }

  static Map<String, dynamic>? _map(Object? json) {
    try {
      final m = jsonDecode('$json');
      return m is Map && m.isNotEmpty ? Map<String, dynamic>.from(m) : null;
    } catch (_) {
      return null;
    }
  }

  /// Rebuilt Personal copy → existing restore.
  static Future<v1.RestoreResult> applyPersonal(v1.BackupService svc, String copyPath, String dbKeyHex,
      Map<String, dynamic>? extras, {required String appVersion, void Function(String, double)? onProgress}) async {
    final id = svc.boundIdentity;
    if (id == null) throw StateError('no identity');
    final db = await openLedgerFile(copyPath, dbKeyHex);
    Map<String, dynamic> snap;
    try {
      snap = await personalSnapshot(db, extras, localUserId: id.localUserId, appVersion: appVersion);
    } finally {
      await db.close();
    }
    final hmac = await svc.cachedHmacKey();
    final sealed = BackupIntegrity.sealSnapshot(snap, hmacKeyB64: hmac);
    return svc.restoreFromBackup(sealed,
        userId: id.localUserId, serverUserUuid: id.serverUserUuid, onProgress: onProgress);
  }

  /// Rebuilt Business copy → per-branch archive → existing branch restore.
  /// Branches of the last whole-account restore that did not come back
  /// (branch id → exact reason); empty when every branch did.
  static final lastRestoreSkipped = <String, String>{};

  /// What the last whole-account restore did to each branch that came back:
  /// `restored` (it was empty), `ahead` / `merged` (what it lacked was
  /// added) or `present` (it lacked nothing).
  static final lastRestoreOutcome = <String, String>{};

  static Future<BusinessBackupRestore> applyBusiness({
    required String copyPath,
    required String dbKeyHex,
    required DirectoryAccess access,
    required DirectoryPilotStore live,
    required bool Function() allowed,
    void Function(String stage, double done)? onProgress,
  }) async {
    // The branch archive is about the copy's size; the live branch then
    // grows by as much while the copy is already deleted.
    await FreeSpace.require(File(copyPath).parent.path, await File(copyPath).length() + freeSpaceMargin);
    onProgress?.call('preparing', 0);
    final work = Directory('${File(copyPath).parent.path}/bk2-apply-${DateTime.now().microsecondsSinceEpoch}');
    await work.create(recursive: true);
    final storage = access.workspace.storageId;
    final copyFile = DirectoryDatabase.filePath(work, access.workspace);
    await File(copyPath).rename(copyFile);
    final copy = DirectoryPilotStore(root: () async => work, keys: _CopyKeys(storage, dbKeyHex));
    // The temporary copy only extracts the branch archive. The real gate
    // (live entitlement, owner, empty branch) is the live restore below.
    // It is opened with the plain scope: the phone's scope carries this
    // device's writer session, which a temporary copy does not have — the
    // copy refused it and every restore stopped before its first write
    // (owner, 28→30-11: «ما سمح التطبيق بالكتابة»).
    final plain = _plainScope(access, access.branchId);
    await copy.remember(plain, {
      'status': 'active', 'business_setup_completed': true,
      'sections': {'business': {'active': true, 'end_date': DateTime.now().add(const Duration(days: 1)).toIso8601String()}},
    });
    // The whole account (owner, 28-11 and 30-11): every branch in the copy
    // comes back, from whichever branch is open, whether a branch here is
    // empty or already has records:
    // * an empty branch takes the app's own branch restore (verified, all or
    //   nothing);
    // * a branch with records takes only what it lacks (mergeBackup): its
    //   balances are never counted twice, also when restored again.
    // A branch that could not come back does not undo the others: it is
    // named, with the exact reason.
    lastRestoreSkipped.clear();
    lastRestoreOutcome.clear();
    final inCopy = await copy.withSync(plain, (db) => db.branchesWithData());
    final order = [
      if (inCopy.contains(access.branchId)) access.branchId,
      ...inCopy.where((b) => b != access.branchId),
    ];
    var restored = 0, already = 0, shared = false;
    Object? firstError;
    try {
      for (var i = 0; i < order.length; i++) {
        final scope = _plainScope(access, order[i]);
        if (order[i] != access.branchId) {
          await copy.remember(scope, {
            'status': 'active', 'business_setup_completed': true,
            'sections': {'business': {'active': true, 'end_date': DateTime.now().add(const Duration(days: 1)).toIso8601String()}},
          });
        }
        final grant = BusinessLedgerAccess(scope, {BusinessLedgerAction.manageBackup}, wholeAccount: true);
        final archive = File('${work.path}/branch-$i.fybackup');
        final code = BusinessBackupCode.generate();
        void progress(double f) => onProgress?.call('applying', (i + f) / order.length);
        try {
          // Same archive format and rules as a branch backup, but no 64 MB
          // cap: SQLite copies the rows page by page on disk.
          try {
            await copy.withLedger(grant, () => scope, (l) => l.captureBackup(grant,
                id: const Uuid().v4(), destination: archive, code: code, allowed: allowed,
                maxBytes: businessBackupRebuildMaxBytes));
          } on BusinessBackupRejected catch (e) {
            // Nothing of this branch is in the backup's ledger tables.
            if (e.problem == BusinessBackupProblem.nothingToBackUp) continue;
            rethrow;
          }
          try {
            final r = await live.withLedger(grant, () => scope,
                (l) => l.restoreBackup(grant, source: archive, code: code, allowed: allowed,
                    maxBytes: businessBackupRebuildMaxBytes, onProgress: onProgress == null ? null : progress));
            shared = shared || r.hasSharedHistory;
            lastRestoreOutcome[order[i]] = 'restored';
            restored++;
          } on BusinessBackupRejected catch (e) {
            if (e.problem != BusinessBackupProblem.notEmpty) rethrow;
            final m = await live.withLedger(grant, () => scope,
                (l) => l.mergeBackup(grant, source: archive, code: code, allowed: allowed,
                    maxBytes: businessBackupRebuildMaxBytes));
            lastRestoreOutcome[order[i]] = m.mode;
            if (m.mode == 'present') {
              already++;
            } else {
              restored++;
            }
            progress(1);
          }
        } on DirectoryAccessDenied {
          // The account, organization or owner changed: stop everything.
          rethrow;
        } on BusinessRestoreMergeRefused catch (e) {
          firstError ??= e;
          lastRestoreSkipped[order[i]] = 'merge:${e.problem.name}';
        } on BusinessBackupRejected catch (e) {
          firstError ??= e;
          lastRestoreSkipped[order[i]] = 'rejected:${e.problem.name}';
        } catch (e) {
          firstError ??= e;
          final text = '$e';
          lastRestoreSkipped[order[i]] = text.length > 160 ? text.substring(0, 160) : text;
        } finally {
          if (await archive.exists()) await archive.delete();
        }
      }
      if (lastRestoreOutcome.isEmpty) {
        // Not one branch came back: the reason is the failure itself.
        if (firstError != null) throw firstError;
        throw const BusinessBackupRejected(BusinessBackupProblem.nothingToBackUp);
      }
      return (alreadyRestored: restored == 0 && already > 0, hasSharedHistory: shared);
    } finally {
      await copy.close();
      if (await work.exists()) await work.delete(recursive: true);
    }
  }
}

/// Opens a rebuilt Business backup copy read-only for comparing (merge
/// preview): [run] gets the copy and every branch it holds. The copy file
/// is removed afterwards, whatever happens.
Future<T> withBusinessCopy<T>({
  required String copyPath,
  required String dbKeyHex,
  required DirectoryAccess access,
  required Future<T> Function(DirectoryPilotStore copy, Set<String> branches) run,
}) async {
  final work = Directory('${File(copyPath).parent.path}/bk2-merge-${DateTime.now().microsecondsSinceEpoch}');
  await work.create(recursive: true);
  final copy = DirectoryPilotStore(root: () async => work, keys: _CopyKeys(access.workspace.storageId, dbKeyHex));
  try {
    await File(copyPath).rename(DirectoryDatabase.filePath(work, access.workspace));
    final plain = _plainScope(access, access.branchId);
    await copy.remember(plain, {
      'status': 'active', 'business_setup_completed': true,
      'sections': {'business': {'active': true, 'end_date': DateTime.now().add(const Duration(days: 1)).toIso8601String()}},
    });
    final branches = await copy.withSync(plain, (db) => db.branchesWithData());
    return await run(copy, branches);
  } finally {
    await copy.close();
    if (await work.exists()) await work.delete(recursive: true);
    if (await File(copyPath).exists()) await File(copyPath).delete();
  }
}

/// [a]'s rights on [branchId] of the same account, without what belongs to
/// this device's live session (writer session, cash link).
DirectoryAccess _plainScope(DirectoryAccess a, String branchId) => DirectoryAccess(
      workspace: a.workspace,
      branchId: branchId,
      readable: {for (final k in DirectoryPartyKind.values) if (a.canRead(k)) k},
      writable: {for (final k in DirectoryPartyKind.values) if (a.canCreate(k)) k},
      financialCutover: a.financialCutover,
      member: a.member,
    );

final class _CopyKeys implements DirectoryKeyStore {
  _CopyKeys(String id, String key) : _m = {id: key};
  final Map<String, String> _m;
  @override
  Future<String?> read(String workspaceId) async => _m[workspaceId];
  @override
  Future<void> write(String workspaceId, String key) async => _m[workspaceId] = key;
}
