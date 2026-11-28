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
bool backupBusinessAllowed(BackupRead read, DirectoryAccess scope) =>
    !BranchScope.allMode &&
    !BranchScope.readOnly &&
    BranchScope.branchId == scope.branchId &&
    BranchScope.organizationId == scope.workspace.organizationId &&
    sameDirectoryScope(read(businessLocalLedgerScopeProvider), scope);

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
