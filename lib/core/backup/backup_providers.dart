import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/ai/domain/agent/chat_persistence.dart';
import '../../features/branches/data/branch_api.dart';
import '../../features/branches/data/branch_scope.dart';
import '../../features/core_business/data/local_directory/directory_database.dart';
import '../../features/core_business/data/local_directory/directory_pilot.dart';
import '../../features/core_business/data/local_directory/directory_scope.dart';
import '../../features/core_business/data/local_directory/directory_secure_storage.dart';
import '../../features/personal/data/ledger/personal_ledger.dart';
import '../../features/personal/di/personal_providers.dart';
import '../di/providers.dart';
import '../media/media_store.dart';
import '../../shared/providers/current_user_provider.dart';
import 'account_backup_keys.dart';
import 'backup_bridges.dart';
import 'backup_cloud.dart';
import 'backup_coordinator.dart';

enum BackupKind { personal, business }

/// `ref.read` of a Ref or a WidgetRef.
typedef BackupRead = T Function<T>(ProviderListenable<T> provider);

/// The account's backup keys (server-derived, cached in the keystore).
final accountBackupKeysProvider = Provider<AccountBackupKeys>((ref) => AccountBackupKeys(ref.read(apiClientProvider)));

final backupCoordinatorProvider = Provider<BackupCoordinator>((ref) {
  final c = BackupCoordinator(remoteFor: (s) => ApiBackupRemote(ref.read(apiClientProvider), s));
  ref.onDispose(c.stop);
  return c;
});

/// The Business branch whose ledger this device may back up: the owner's
/// own device ledger only (employees and connected branches: none).
DirectoryAccess? backupBusinessScope(BackupRead read) {
  final scope = read(businessLocalLedgerScopeProvider);
  if (scope == null || scope.member) return null;
  return scope;
}

/// Same conditions as the existing branch backups: the branch is still the
/// selected, writable one when the restore commits.
bool backupBusinessAllowed(BackupRead read, DirectoryAccess scope, {String? actor}) =>
    backupBusinessDenial(read, scope, actor: actor) == null;

/// Why a Business restore may not write now, or null when it may (owner,
/// 29-11: the old single message «not all branches / not the owner» was
/// shown for any of these, also when only the token was being renewed).
///
/// The scope was resolved (owner, device ledger, this branch) when the
/// restore began. Every write checks again that the same account is
/// signed in and the same writable branch of the same organization is
/// selected. While the account's token is being renewed the branch scope
/// is briefly not resolvable; that alone does not stop a restore — a
/// different branch, organization or account always does, as does
/// «All branches», read-only or an employee scope.
String? backupBusinessDenial(BackupRead read, DirectoryAccess scope, {String? actor}) {
  if (BranchScope.allMode) return 'all_branches';
  if (BranchScope.readOnly) return 'read_only';
  if (BranchScope.organizationId != scope.workspace.organizationId) return 'org_changed';
  if (BranchScope.branchId != scope.branchId) return 'branch_changed';
  if (scope.member) return 'not_owner';
  if (actor != null) {
    final user = read(currentUserProvider)?.id;
    if (user == null) return 'signed_out';
    if (user != actor) return 'account_changed';
  }
  final live = read(businessLocalLedgerScopeProvider);
  if (live == null) return actor == null ? 'branch_changed' : null;
  if (live.member) return 'not_owner';
  if (!sameDirectoryScope(live, scope)) return 'branch_changed';
  return null;
}

/// Why a restore of a whole Business backup (every branch) may not write
/// now, or null when it may (owner, 30-11: the restore is for the whole
/// account, so it never depends on the branch open on the screen — moving
/// between branches, or the app selecting one by itself, does not stop
/// it). Still checked on every write: the same account is signed in, the
/// same organization is the one open, and it is its owner (never an
/// employee). [scope] was resolved when the restore began.
String? backupAccountDenial(BackupRead read, DirectoryAccess scope, {required String? actor}) {
  if (scope.member) return 'not_owner';
  final user = read(currentUserProvider)?.id;
  if (user == null) return 'signed_out';
  if (actor != null && user != actor) return 'account_changed';
  final org = BranchScope.organizationId;
  if (org != null && org != scope.workspace.organizationId) return 'org_changed';
  final live = read(businessLocalLedgerScopeProvider);
  if (live != null && live.workspace.organizationId == scope.workspace.organizationId && live.member) {
    return 'not_owner';
  }
  return null;
}

/// How the backup screens find their space (tests give their own ledger).
/// It reads through the app's container, never through a screen.
final backupSpaceResolverProvider = Provider<Future<BackupSpace?> Function(BackupKind kind)>((ref) {
  final container = ref.container;
  return (kind) => resolveBackupSpace(container.read, kind);
});

Future<BackupSpace?> resolveBackupSpace(BackupRead read, BackupKind kind) async {
  try {
    if (kind == BackupKind.personal) {
      final db = await PersonalLedger.active();
      final key = await PersonalLedger.keys.read(db.storageId);
      if (key == null) return null;
      final svc = read(backupServiceProvider);
      return BackupSpace(
        id: 'p-${db.storageId.substring(0, 20)}',
        section: MediaSection.personal,
        dbPath: db.path,
        dbKeyHex: key,
        extras: () => BackupBridges.personalExtras(svc),
        accountKey: () async {
          final user = read(currentUserProvider)?.id;
          return user == null ? null : read(accountBackupKeysProvider).personal('$user');
        },
      );
    }
    final scope = backupBusinessScope(read);
    if (scope == null) return null;
    final key = await const SecureDirectoryKeys().read(scope.workspace.storageId);
    if (key == null) return null;
    return BackupSpace(
      id: 'b-${scope.workspace.storageId.substring(0, 20)}',
      section: MediaSection.business,
      dbPath: DirectoryDatabase.filePath(await businessDirectoryRoot(), scope.workspace),
      dbKeyHex: key,
      // With every run: the account's branches (id + name, so a restore after
      // a reset brings them back) and the Business Sara conversation.
      extras: () => businessBackupExtras(read),
      accountKey: () => read(accountBackupKeysProvider).business(scope.workspace.organizationId),
    );
  } catch (_) {
    return null;
  }
}

/// Starts the background schedule (every 2 minutes; disabled spaces are
/// skipped inside the coordinator).
final backupSchedulerProvider = Provider<void>((ref) {
  final c = ref.read(backupCoordinatorProvider);
  c.start(() async => [
        for (final k in BackupKind.values)
          if (await resolveBackupSpace(ref.read, k) case final s?) s,
      ]);
});

/// Business data kept outside the ledger, saved with every backup run.
Future<Map<String, dynamic>> businessBackupExtras(BackupRead read) async {
  final out = <String, dynamic>{};
  try {
    final rows = await read(branchApiProvider).list().timeout(const Duration(seconds: 6));
    out['branches'] = [
      for (final b in rows)
        if (b['id'] != null && b['is_archived'] != true) {'id': '${b['id']}', 'name': '${b['name'] ?? ''}'},
    ];
  } catch (_) {
    // Offline: the next run adds them.
  }
  try {
    final user = read(currentUserProvider)?.id;
    if (user != null) {
      out['sara_business'] = [
        for (final m in await ChatPersistence.instance.loadMessages('${user}_business')) m.toJson(),
      ];
    }
  } catch (_) {}
  return out;
}
