import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart';
import '../../../../core/di/providers.dart';
import '../../../../core/services/connectivity_service.dart';
import '../../../../core/network/api_client.dart' show serverBaseUrlProvider;
import '../../data/employee_api.dart';
import '../../data/employment_cache.dart';
import '../../data/employee_local_finance.dart';
import '../../data/employee_device_finance.dart';
import '../../data/employee_permissions.dart';
import '../../../branches/data/branch_api.dart';
import '../../../branches/data/branch_scope.dart';
import '../../../branches/data/branch_epoch.dart';
import '../../../core_business/data/local_directory/directory_pilot.dart';
import '../../../core_business/data/local_directory/directory_scope.dart';
import '../../../core_business/data/local_ledger/business_relay_identity.dart';
import '../../../../shared/providers/current_user_provider.dart';
import '../../../personal/data/models/personal_models.dart';
import 'employee_device_finance_provider.dart';
import '../../../core_business/data/local_directory/directory_database.dart';
import '../../../core_business/data/local_directory/directory_secure_storage.dart';
import '../../../core_business/presentation/providers/business_sync_provider.dart';

/// The device-ledger writer for employee payroll and debts. It exists only
/// while a registered Business ledger is selected; otherwise every call in
/// this feature keeps using the connected API unchanged.
final employeeLocalFinanceProvider = Provider<EmployeeLocalFinance>((ref) {
  final selected = ref.watch(businessLocalLedgerScopeProvider);
  final container = ref.container;
  var active = true;
  ref.onDispose(() => active = false);
  return EmployeeLocalFinance(
    scope: () =>
        active &&
            selected != null &&
            BranchScope.branchId == selected.branchId &&
            BranchScope.organizationId == selected.workspace.organizationId &&
            sameDirectoryScope(
              selected,
              container.read(businessLocalLedgerScopeProvider),
            )
        ? selected
        : null,
    store: () => container.read(directoryPilotStoreProvider),
    allowed: () =>
        active &&
        container.read(employeeCanProvider('employees')) &&
        !BranchScope.readOnly,
    cashSession: () async {
      if (!active || selected == null || !businessCashRelayEnabled) return null;
      return readBusinessCashSession(
        container.read(secureStorageProvider),
        selected.workspace.accountId,
      );
    },
  );
});

final employeePaymentAccountsProvider = FutureProvider.autoDispose
    .family<List<PersonalBankAccount>, String>((ref, branchId) async {
      if (ref.watch(employeeDeviceSelectionProvider) != null) {
        throw const DirectoryAccessDenied();
      }
      final local = ref.watch(businessLocalLedgerScopeProvider);
      if (local != null) {
        if (branchId != local.branchId) throw const DirectoryAccessDenied();
        final rows = await ref
            .read(employeeLocalFinanceProvider)
            .bankAccounts();
        return [
          for (final row in rows)
            PersonalBankAccount.fromServer({
              'id': row['id'],
              'bank_name': row['bank_name'],
              'balance': (row['balance_minor'] as int) / 100.0,
              'currency': row['currency'],
              'account_type': row['account_type'],
            }),
        ];
      }
      final response = await ref
          .watch(apiClientProvider)
          .get(
            '/business/payment-options',
            queryParameters: {'branch_id': branchId},
          );
      final raw = response.data is Map ? response.data['data'] : response.data;
      return [
        for (final row in (raw as List? ?? const []).whereType<Map>())
          PersonalBankAccount.fromServer({
            ...Map<String, dynamic>.from(row),
            'balance': num.tryParse('${row['balance'] ?? 0}') ?? 0,
          }),
      ];
    });

final employeeSalarySummaryProvider = FutureProvider.autoDispose
    .family<Map<String, dynamic>, String>(
      (ref, id) => ref.watch(employeeApiProvider).salary(id),
    );
final employeeDebtSummaryProvider = FutureProvider.autoDispose
    .family<Map<String, dynamic>, String>(
      (ref, id) => ref.watch(employeeApiProvider).debts(id),
    );

final employeeApiProvider = Provider<EmployeeApi>((ref) {
  final finance = ref.watch(employeeLocalFinanceProvider);
  return EmployeeApi(
    ref.watch(apiClientProvider),
    localFinance: () =>
        ref.read(businessLocalLedgerScopeProvider) == null ? null : finance,
    employeeDeviceSelected: () =>
        ref.read(employeeDeviceSelectionProvider) != null,
    account: () => ref.read(currentUserProvider)?.id,
    online: () => ref.read(connectivityServiceProvider).isOnline,
    // The new employee's device gets the store's branch pictures.
    onEmployeeLinked: () => unawaited(
      ref.read(branchApiProvider).resendPictures().catchError((_) {}),
    ),
  );
});

/// The employment this device already knows (no network, no waiting): the
/// side menu shows «التوظيف» from it at once, online or not, while the live
/// list refreshes behind it.
final savedEmploymentProvider =
    FutureProvider<List<Map<String, dynamic>>>((ref) async {
      final account = ref.watch(currentUserProvider.select((u) => u?.id));
      return EmploymentCache.rows(
            await EmploymentCache.read(account, 'invitations'),
          ) ??
          const [];
    });

/// True when this account has a job request or a store it works for, as far
/// as the device knows right now.
bool hasEmployment(WidgetRef ref) {
  final account = ref.watch(currentUserProvider.select((u) => u?.id));
  final rows =
      ref.watch(myInvitationsProvider).valueOrNull ??
      EmploymentCache.rows(EmploymentCache.peek(account, 'invitations')) ??
      ref.watch(savedEmploymentProvider).valueOrNull ??
      const <Map<String, dynamic>>[];
  return rows.any((e) => e['status'] == 'pending' || e['status'] == 'accepted');
}
final employeesProvider =
    FutureProvider.autoDispose<List<Map<String, dynamic>>>((ref) {
      ref.watch(branchEpochProvider);
      return ref.watch(employeeApiProvider).list();
    });
final myInvitationsProvider =
    FutureProvider.autoDispose<List<Map<String, dynamic>>>((ref) async {
      final api = ref.watch(employeeApiProvider);
      return _employmentRead(
        ref,
        api.myInvitations,
        (copy) => [copy.employment],
      );
    });
final myEmployeeFinanceProvider =
    FutureProvider.autoDispose<Map<String, dynamic>>(
      (ref) => _myFinance(ref, null),
    );
final myEmployeeProfileProvider =
    FutureProvider.autoDispose<Map<String, dynamic>>(
      (ref) => _myProfile(ref, null),
    );

final myEmployeeProfileForProvider = FutureProvider.autoDispose
    .family<Map<String, dynamic>, String>((ref, org) => _myProfile(ref, org));

final employeeWorkspaceCompanyProvider = Provider<Map<String, dynamic>?>((ref) {
  ref.watch(branchEpochProvider);
  final companies = ref.watch(branchAccessProvider).valueOrNull ?? const [];
  for (final company in companies) {
    if ('${company['organization_id']}' == BranchScope.organizationId &&
        company['role'] == 'member') {
      return company;
    }
  }
  return null;
});

final employeeInvitationProvider = FutureProvider.autoDispose
    .family<Map<String, dynamic>, String>((ref, id) async {
      final api = ref.watch(employeeApiProvider);
      return _employmentRead(ref, () => api.invitation(id), (copy) {
        if (copy.employment['id'] != id) throw const DirectoryAccessDenied();
        return copy.employment;
      });
    });

Future<T> _employmentRead<T>(
  Ref ref,
  Future<T> Function() live,
  T Function(EmployeeReadCopy) saved,
) async {
  if (ref.watch(employeeDeviceSelectionProvider) == null) return live();
  final cached = ref
      .watch(employeeDeviceCopyProvider.future)
      .then<EmployeeReadCopy?>((copy) => copy, onError: (Object _) => null);
  if (ref.watch(connectivityServiceProvider).isOnline) {
    try {
      return await live();
    } on DioException catch (error) {
      if (!const {
        DioExceptionType.connectionError,
        DioExceptionType.connectionTimeout,
        DioExceptionType.receiveTimeout,
        DioExceptionType.sendTimeout,
      }.contains(error.type)) {
        rethrow;
      }
    }
  }
  final copy = await cached;
  if (copy == null || !DateTime.now().isBefore(copy.expires)) {
    throw const DirectoryAccessDenied();
  }
  return saved(copy);
}

final employeeFinanceForProvider = FutureProvider.autoDispose
    .family<Map<String, dynamic>, String>(_myFinance);

Future<Map<String, dynamic>> _myFinance(Ref ref, String? id) async {
  final selected = ref.watch(employeeDeviceSelectionProvider);
  if (selected == null) {
    final own = id == null ? null : await _ownStoreFinance(ref, id);
    if (own != null) return own;
    return ref.watch(employeeApiProvider).myFinance(employeeId: id);
  }
  if (id != null && id != selected.employee)
    throw const DirectoryAccessDenied();
  final copy = await ref.watch(employeeDeviceCopyProvider.future);
  if (copy?.finance case final Map<String, dynamic> data) return data;
  throw const DirectoryAccessDenied();
}

/// «راتبي» and «ديوني» opened from OUTSIDE the store's workspace (the
/// employment page in Personal): the records are on this device once the
/// employee has worked in that store, so they are read from its copy —
/// with or without internet. Null when nothing of that store is here yet.
Future<Map<String, dynamic>?> _ownStoreFinance(Ref ref, String employeeId) async {
  final account = ref.read(currentUserProvider)?.id;
  final server = ref.read(serverBaseUrlProvider);
  if (account == null) return null;
  final saved = EmploymentCache.rows(
    await EmploymentCache.read(account, 'invitations'),
  );
  final job = saved
      ?.where(
        (row) =>
            row['status'] == 'accepted' &&
            '${(row['employee'] as Map?)?['id'] ?? row['employee_id']}' ==
                employeeId,
      )
      .firstOrNull;
  final org = '${(job?['organization'] as Map?)?['id'] ?? ''}';
  final branches = [
    for (final id in job?['branch_ids'] as List? ?? const []) '$id',
    for (final b in (job?['branches'] as List? ?? const []).whereType<Map>())
      '${b['id']}',
  ].toSet().where(isDirectoryId).toList();
  if (job == null || branches.isEmpty) return null;
  // That store is the workspace open right now: the usual read serves it.
  bool elsewhere() =>
      ref.read(directoryPilotAccessProvider)?.workspace.organizationId != org;
  if (!elsewhere()) return null;
  try {
    if (!validDirectoryPilotScope(server, account, org, branches.first)) {
      return null;
    }
    final workspace = DirectoryWorkspace(
      server: server,
      accountId: account,
      organizationId: org,
    );
    if (!await File(
      DirectoryDatabase.filePath(await businessDirectoryRoot(), workspace),
    ).exists()) {
      return null;
    }
    final salary = <Object?>[], debts = <Object?>[];
    final balances = <String, double>{};
    for (final branch in branches) {
      final scope = DirectoryAccess(
        workspace: workspace,
        branchId: branch,
        readable: const {},
        writable: const {},
        financialCutover: true,
        member: true,
      );
      final view = await EmployeeLocalFinance(
        scope: () => elsewhere() ? scope : null,
        store: () => ref.read(directoryPilotStoreProvider),
        allowed: () => false,
      ).myFinance(employeeId: employeeId);
      salary.addAll(view['salary'] as List);
      debts.addAll(view['debts'] as List);
      (view['balances'] as Map).forEach(
        (k, v) => balances['$k'] = (balances['$k'] ?? 0) + (v as num),
      );
    }
    return {
      'employee_id': employeeId,
      'organization_id': org,
      'salary': salary,
      'debts': debts,
      'balances': balances,
    };
  } catch (_) {
    // No readable copy here: the connected answer is used instead.
    return null;
  }
}

Future<Map<String, dynamic>> _myProfile(Ref ref, String? org) async {
  final selected = ref.watch(employeeDeviceSelectionProvider);
  if (selected == null || (org != null && org != selected.organization)) {
    // The employee's file as the store keeps it on its devices: the photo
    // the merchant chose lives there (never on the server), and without
    // internet the whole file comes from it.
    final scope = ref.watch(businessLocalLedgerScopeProvider);
    final user = ref.watch(currentUserProvider);
    Map<String, Object?>? own;
    if (scope != null &&
        scope.member &&
        user != null &&
        (org == null || org == scope.workspace.organizationId)) {
      ref.watch(businessSyncRevisionProvider);
      try {
        own = await ref
            .read(directoryPilotStoreProvider)
            .withSync(scope, (db) => db.memberRecord(scope, user.id));
      } catch (_) {}
    }
    try {
      final live = await ref
          .watch(employeeApiProvider)
          .myProfile(organizationId: org);
      final employee = live['employee'];
      final photo = '${own?['photo_url'] ?? ''}'.trim();
      if (employee is Map &&
          photo.isNotEmpty &&
          '${employee['id']}' == '${own?['id']}') {
        return {
          ...live,
          'employee': {...employee, 'photo_url': photo},
        };
      }
      return live;
    } catch (e) {
      if (own == null || !isConnectionError(e)) rethrow;
      return {
        'employee': Map<String, dynamic>.from(own),
        'organization': {'id': scope!.workspace.organizationId},
      };
    }
  }
  final copy = await ref.watch(employeeDeviceCopyProvider.future);
  return copy?.profile ?? (throw const DirectoryAccessDenied());
}

/// A dialog opened before an unlink or account switch must not keep a
/// printable copy alive once its source is no longer authorized.
Widget protectEmployeeReceipt(
  EmployeeReadSelection selection,
  String id,
  String collection,
  Widget receipt,
) => Consumer(
  builder: (context, ref, _) {
    if (ref.watch(employeeDeviceSelectionProvider) != selection) {
      return const SizedBox.shrink();
    }
    final snapshot = ref.watch(employeeDeviceCopyProvider);
    final view = snapshot.isLoading ? null : snapshot.asData?.value;
    final rows = view?.finance?[collection] as List? ?? const [];
    return rows.whereType<Map>().any((row) => row['id'] == id)
        ? receipt
        : const SizedBox.shrink();
  },
);

/// An employee device's own permissions as synced from the owner through the
/// relay — the owner can change them offline and they arrive on reconnect.
final localMemberPermissionsProvider = FutureProvider<Map<String, bool>?>((ref) async {
  ref.watch(businessSyncRevisionProvider);
  final scope = ref.watch(businessLocalLedgerScopeProvider);
  final user = ref.watch(currentUserProvider);
  if (scope == null || !scope.member || user == null) return null;
  return ref
      .read(directoryPilotStoreProvider)
      .withSync(scope, (db) => db.memberPermissions(scope, user.id));
});

/// The server's grant for the selected branch (owner 08-12: each branch of
/// an employee has its own permissions), else the company-wide one.
Object? _branchGrant(Map c) {
  final perBranch = c['branch_permissions'];
  final branch = BranchScope.branchId;
  if (perBranch is Map && branch != null && perBranch[branch] is Map) {
    return perBranch[branch];
  }
  return c['permissions'];
}

final employeePermissionsProvider = Provider<Map<String, bool>>((ref) {
  ref.watch(branchEpochProvider);
  final synced = ref.watch(localMemberPermissionsProvider).valueOrNull;
  final companies = ref.watch(branchAccessProvider).valueOrNull ?? const [];
  final org = BranchScope.organizationId;
  if (synced != null) {
    // Owner 07-12: a permission turned OFF applies as soon as either source
    // knows it — the relay copy (offline changes) or the server's live
    // grant (refreshed every 25 s) — never held back by the older one.
    final server = companies
        .where((c) =>
            '${c['organization_id']}' == org && '${c['role']}' == 'member')
        .map(_branchGrant)
        .whereType<Map>()
        .firstOrNull;
    return {
      for (final e in synced.entries)
        e.key: e.value && (server == null || !server.containsKey(e.key) || server[e.key] == true),
      if (server != null)
        for (final e in server.entries)
          if (!synced.containsKey('${e.key}')) '${e.key}': false,
      'employees': false,
    };
  }
  for (final c in companies) {
    if ('${c['organization_id']}' == org && '${c['role']}' == 'member') {
      final raw = _branchGrant(c);
      if (raw is Map) {
        return {
          for (final e in raw.entries) '${e.key}': e.value == true,
          'employees': false,
        };
      }
      return defaultEmployeePermissions(value: false);
    }
  }
  if (BranchScope.token != null &&
      BranchScope.organizationId != null &&
      ref.watch(currentUserProvider)?.organizationId !=
          BranchScope.organizationId) {
    return defaultEmployeePermissions(value: false);
  }
  return {...defaultEmployeePermissions(), 'employees': true};
});

/// True when the active employee workspace grants [key] (or its parent).
/// Merchant accounts always have every permission.
/// Rights that add, edit, delete, move or settle something. «جميع الفروع» is
/// a read-only view: these are off for everyone (owner included) while it is
/// selected, so every button guarded by them disappears; reading rights stay.
const businessWriteRights = {
  'banks.add_delete',
  'banks.transfer',
  'debts.add',
  'debts.settle',
  'customers.add',
  'customers.edit',
  'customers.delete',
  'suppliers.add',
  'suppliers.edit',
  'suppliers.delete',
  'inventory.add',
  'inventory.edit',
  'inventory.delete',
  'inventory.count',
  'inventory.transfer',
  'sales.create',
  'purchases.create',
  'reconciliation.equalize',
  'reconciliation.bank',
  'reconciliation.inventory',
};

final employeeCanProvider = Provider.family<bool, String>((ref, key) {
  if (businessWriteRights.contains(key)) {
    ref.watch(branchEpochProvider);
    if (BranchScope.readOnly) return false;
  }
  final perms = ref.watch(employeePermissionsProvider);
  final user = ref.watch(currentUserProvider);
  final foreign =
      BranchScope.organizationId != null &&
      user != null &&
      BranchScope.organizationId != user.organizationId;
  if (ref.watch(employeeWorkspaceCompanyProvider) == null && !foreign)
    return true;
  return employeePermissionAllowed(perms, key);
});

/// What each report needs besides «reports.view». A report follows ITS OWN
/// sections only (owner 07-12): with Banks and Inventory switched off the
/// debts and sales reports still open — only the reports made of money or
/// stock, and the summaries that add everything together, are hidden.
const _reportNeeds = <String, List<String>>{
  'inventory': ['inventory'],
  'debts': ['debts.details'],
  'sales': ['sales.view', 'purchases.view'],
  'money': ['banks.balances', 'banks.details', 'transactions'],
};
const _summaryNeeds = [
  'banks.balances',
  'sales.view',
  'purchases.view',
  'income',
  'expenses',
  'debts.details',
];

/// True when at least one report is open to this employee: the «التقارير»
/// tab leaves the bottom bar instead of opening an empty page.
final employeeAnyReportProvider = Provider<bool>(
  (ref) => const ['sales', 'money', 'inventory', 'debts', 'overview'].any(
    (kind) => ref.watch(employeeReportCanProvider(kind)),
  ),
);

final employeeReportCanProvider = Provider.family<bool, String>((ref, kind) {
  final keys = ['reports.view', ...(_reportNeeds[kind] ?? _summaryNeeds)];
  return keys.every((key) => ref.watch(employeeCanProvider(key)));
});
