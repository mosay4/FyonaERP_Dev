import 'dart:async';
import 'dart:convert';
import '../../../core/network/api_client.dart';
import '../../core_business/data/local_directory/directory_database.dart';
import '../../core_business/data/local_directory/directory_scope.dart';
import 'package:dio/dio.dart';

import 'employee_local_finance.dart';
import 'employment_cache.dart';

class EmployeeApi {
  static String message(Object e) {
    if (e is DirectoryAccessDenied) {
      return 'ما عندك صلاحية لهذي العملية الآن';
    }
    if (e is BusinessCashEqualizationPending) {
      return 'في طلب تصحيح معلّق؛ انتظر قراره أول';
    }
    if (e is BusinessLedgerError) {
      return switch (e.problem) {
        BusinessLedgerProblem.invalidAmount => 'اكتب مبلغ صحيح أكبر من صفر',
        BusinessLedgerProblem.insufficientBalance => 'الرصيد في الحساب ما يكفي',
        BusinessLedgerProblem.currencyMismatch => 'اختر حساب بنفس عملة العملية',
        BusinessLedgerProblem.sharedCashRequiresArbitration =>
          'هذا الحساب المشترك ما يتحرك إلا بموافقة الطرفين',
        BusinessLedgerProblem.invalidEmployee =>
          'بيانات الموظف أو العملية غير مكتملة',
        _ => 'تعذر تنفيذ العملية',
      };
    }
    try {
      final dynamic d = (e as dynamic).response?.data;
      final v = d is Map ? (d['detail'] ?? d['message']) : null;
      if (v is Map) return '${v['message'] ?? ''}';
      if (v is String) return v;
    } catch (_) {}
    return 'تعذر تنفيذ العملية';
  }

  EmployeeApi(
    this._client, {
    EmployeeLocalFinance? Function()? localFinance,
    bool Function()? employeeDeviceSelected,
    String? Function()? account,
    bool Function()? online,
    void Function()? onEmployeeLinked,
  }) : _localFinance = localFinance,
       _onEmployeeLinked = onEmployeeLinked,
       _employeeDeviceSelected = employeeDeviceSelected,
       _account = account,
       _online = online;
  final ApiClient _client;
  final EmployeeLocalFinance? Function()? _localFinance;
  final bool Function()? _employeeDeviceSelected;
  final String? Function()? _account;
  final bool Function()? _online;

  /// An employee's account has just joined the store (first time seen here).
  final void Function()? _onEmployeeLinked;

  static bool _unreachable(Object e) =>
      e is DioException &&
      (e.type == DioExceptionType.connectionError ||
          e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout ||
          e.response == null && e.type == DioExceptionType.unknown);

  /// The employee's own employment reads: the live answer when the server is
  /// reachable (and it becomes the device copy); without internet the copy,
  /// at once — never a wait for a request that cannot arrive.
  Future<T> _employment<T extends Object>(
    String name,
    Future<T> Function() live,
    T? Function(Object? saved) decode,
  ) async {
    final account = _account?.call();
    if (_online?.call() == false) {
      final saved = decode(await EmploymentCache.read(account, name));
      if (saved != null) return saved;
    }
    try {
      final value = await live();
      // Only for the account that asked (a sign-out mid-request).
      if (account == _account?.call()) {
        await EmploymentCache.write(account, name, value);
      }
      return value;
    } catch (e) {
      if (!_unreachable(e)) rethrow;
      final saved = decode(await EmploymentCache.read(account, name));
      if (saved == null) rethrow;
      return saved;
    }
  }

  /// The saved employment list, never the network.
  Future<List<Map<String, dynamic>>?> savedInvitations() async =>
      EmploymentCache.rows(
        await EmploymentCache.read(_account?.call(), 'invitations'),
      );

  EmployeeLocalFinance? _managementSource() {
    if (_employeeDeviceSelected?.call() == true)
      throw const DirectoryAccessDenied();
    return _localFinance?.call();
  }

  Map<String, dynamic> _data(dynamic body) => body is Map && body['data'] is Map
      ? Map<String, dynamic>.from(body['data'])
      : {};

  /// Employees recorded on this device: the screens never wait for the
  /// network; the server learns identity/permissions in the background.
  EmployeeLocalFinance? _records() {
    if (_employeeDeviceSelected?.call() == true) return null;
    return _localFinance?.call();
  }

  /// Tells the server, when online, what account linking and access control
  /// need about the employees recorded here (and learns who is linked).
  Future<List<Map>> syncEmployeesWithServer() async {
    final local = _records();
    if (local == null) return const [];
    for (final row in await local.employeesForServer()) {
      final id = row['id'] as String;
      final body = {
        'full_name': row['full_name'],
        if (row['phone'] != null) 'phone': row['phone'],
        if (row['employee_code'] != null) 'employee_code': row['employee_code'],
        'salary_currency': row['salary_currency'],
        'permissions': jsonDecode('${row['permissions'] ?? '{}'}'),
        if (row['branch_ids'] != null) 'branch_ids': jsonDecode('${row['branch_ids']}'),
        // Owner 08-12: each branch's own permissions (server checks the
        // branch a request is made in).
        if (row['branch_profiles'] != null)
          'branch_permissions': {
            for (final e in employeeBranchProfiles(row['branch_profiles']).entries)
              if (e.value['permissions'] is Map) e.key: e.value['permissions'],
          },
      };
      if (row['deleted_us'] != null) {
        try {
          await _client.delete('/employees/$id');
        } on DioException catch (e) {
          if (e.response?.statusCode != 404) rethrow;
        }
      } else if (row['server_state'] == 'new') {
        await _client.post('/employees', data: {'id': id, ...body});
      } else {
        await _client.put('/employees/$id', data: body);
      }
      await local.markEmployeeServer(id);
    }
    final r = await _client.get('/employees');
    final server = ((_data(r.data)['employees'] as List?) ?? const []).whereType<Map>().toList();
    final linkedHere = {
      for (final row in await local.employees())
        '${row['id']}': row['linked_user_id'],
    };
    var joined = false;
    for (final e in server) {
      if (e['linked_user_id'] == null) continue;
      final newlyLinked =
          linkedHere.containsKey('${e['id']}') &&
          linkedHere['${e['id']}'] != '${e['linked_user_id']}';
      joined |= newlyLinked;
      try {
        await local.markEmployeeServer(
          '${e['id']}',
          linkedUserId: '${e['linked_user_id']}',
          userName: e['user_name'] as String?,
          userCode: e['user_code'] as String?,
          // Owner 08-12: a just-accepted employee gets each branch's own
          // permissions on the server at the next sync.
          synced: !newlyLinked,
        );
      } catch (_) {}
    }
    if (joined) _onEmployeeLinked?.call();
    return server;
  }

  Future<List<Map<String, dynamic>>> list() async {
    final local = _records();
    if (local != null) {
      // The server knows each employment request's state (pending,
      // rejected, accepted); the device list shows it (owner 07-12). Never
      // waits long: offline the device list shows as it is.
      // Without internet the last known request states stay (a waiting
      // request must not fall back to «غير مرتبط» only because the phone is
      // offline).
      final account = _account?.call();
      Map<String, String> invitations = const {};
      Map<String, String> avatars = const {};
      try {
        final server = await syncEmployeesWithServer().timeout(const Duration(seconds: 3));
        avatars = {
          for (final e in server)
            if ((e['user_avatar'] ?? '').toString().isNotEmpty)
              '${e['id']}': '${e['user_avatar']}',
        };
        invitations = {
          for (final e in server)
            if (e['invitation'] case final Map invitation)
              '${e['id']}': '${invitation['status'] ?? ''}',
        };
        await EmploymentCache.write(account, 'employee_requests', invitations);
      } catch (_) {
        final saved = await EmploymentCache.read(account, 'employee_requests');
        if (saved is Map) {
          invitations = {for (final e in saved.entries) '${e.key}': '${e.value}'};
        }
      }
      return [
        for (final row in await local.employees())
          {
            ...row,
            if (invitations['${row['id']}'] case final String status)
              'invitation': {'status': status},
            if (avatars['${row['id']}'] case final String avatar)
              'user_avatar': avatar,
          },
      ];
    }
    final r = await _client.get('/employees');
    return ((_data(r.data)['employees'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  Future<Map<String, dynamic>> lookup(String code) async {
    final r = await _client.get(
      '/employees/lookup',
      queryParameters: {'code': code},
    );
    return Map<String, dynamic>.from((_data(r.data)['user'] as Map?) ?? {});
  }

  Future<Map<String, dynamic>> create(Map<String, dynamic> body) async {
    final local = _records();
    if (local != null && body['link_code'] != null) {
      // Owner 07-12: an employee saved with a link number vanished from the
      // list — it went to the server only, while the list of a device-ledger
      // Business reads this device. It is recorded here first, then the
      // server learns it and the employment request is sent.
      final code = '${body['link_code']}';
      final result = await local.createEmployee(Map.of(body)..remove('link_code'));
      final id = '${(result['employee'] as Map)['id']}';
      try {
        final invitation = await invite(
          id,
          code,
          {
            for (final e in ((body['permissions'] as Map?) ?? const {}).entries)
              '${e.key}': e.value == true,
          },
          branchIds: (body['branch_ids'] as List?)?.map((b) => '$b').toList(),
        );
        return {...result, 'invitation': invitation};
      } catch (e) {
        // The employee stays saved; the list offers «ربط الموظف» again.
        return {...result, 'invitation': null, 'invite_error': EmployeeApi.message(e)};
      }
    }
    if (local != null) {
      final result = await local.createEmployee(body);
      unawaited(syncEmployeesWithServer().catchError((_) => const <Map>[]));
      return result;
    }
    final r = await _client.post('/employees', data: body);
    return _data(r.data);
  }

  Future<Map<String, dynamic>> update(
    String id,
    Map<String, dynamic> body,
  ) async {
    final local = _records();
    if (local != null) {
      final result = await local.updateEmployee(id, body);
      unawaited(syncEmployeesWithServer().catchError((_) => const <Map>[]));
      return result;
    }
    final r = await _client.put('/employees/$id', data: body);
    return _data(r.data);
  }

  Future<Map<String, dynamic>> invite(
    String id,
    String code,
    Map<String, bool> permissions, {
    List<String>? branchIds,
  }) async {
    // Linking needs the server (online only): it must know the employee.
    if (_records() != null) await syncEmployeesWithServer();
    final r = await _client.post(
      '/employees/$id/invite',
      data: {
        'code': code,
        'permissions': permissions,
        if (branchIds != null) 'branch_ids': branchIds,
      },
    );
    return _data(r.data);
  }

  Future<void> remove(String id) async {
    final local = _records();
    if (local != null) {
      await local.removeEmployee(id);
      unawaited(syncEmployeesWithServer().catchError((_) => const <Map>[]));
      return;
    }
    await _client.delete('/employees/$id');
  }

  Future<Map<String, dynamic>> unlink(String id) async {
    final r = await _client.post('/employees/$id/unlink');
    final result = _data(r.data);
    if (result['organization_id'] == null) {
      throw StateError('Invalid unlink response');
    }
    return result;
  }

  Future<Map<String, dynamic>> salary(String id) async {
    final local = _managementSource();
    if (local != null) return local.salaryLedger(id);
    final r = await _client.get('/employees/$id/salary');
    return _data(r.data);
  }

  Future<Map<String, dynamic>> paySalary(
    String id,
    Map<String, dynamic> body,
  ) async {
    final local = _managementSource();
    if (local != null) return local.paySalary(id, body);
    final r = await _client.post('/employees/$id/salary', data: body);
    return _data(r.data);
  }

  Future<Map<String, dynamic>> debts(String id) async {
    final local = _managementSource();
    if (local != null) return local.debtsLedger(id);
    final r = await _client.get('/employees/$id/debts');
    return _data(r.data);
  }

  Future<Map<String, dynamic>> addDebt(
    String id,
    Map<String, dynamic> body,
  ) async {
    final local = _managementSource();
    if (local != null) return local.addDebt(id, body);
    final r = await _client.post('/employees/$id/debts', data: body);
    return _data(r.data);
  }

  Future<List<Map<String, dynamic>>> myInvitations() =>
      _employment('invitations', () async {
        final r = await _client.get('/employees/invitations/me');
        return ((_data(r.data)['invitations'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }, EmploymentCache.rows);

  Future<Map<String, dynamic>> respond(String id, bool accept) async {
    final r = await _client.post(
      '/employees/invitations/$id/respond',
      data: {'accept': accept},
    );
    return _data(r.data);
  }

  Future<Map<String, dynamic>> myFinance({String? employeeId}) async {
    if (_employeeDeviceSelected?.call() == true)
      throw const DirectoryAccessDenied();
    final local = _localFinance?.call();
    if (local != null) return local.myFinance(employeeId: employeeId);
    final r = await _client.get(
      '/employees/me/finance',
      queryParameters: {if (employeeId != null) 'employee_id': employeeId},
    );
    return _data(r.data);
  }

  static Map<String, dynamic>? _map(Object? saved) =>
      saved is Map && saved.isNotEmpty ? Map<String, dynamic>.from(saved) : null;

  Future<Map<String, dynamic>> invitation(String id) async {
    try {
      return await _employment('invitation_$id', () async {
        final r = await _client.get('/employees/invitations/$id');
        return _data(r.data);
      }, _map);
    } catch (e) {
      if (!_unreachable(e)) rethrow;
      // Never opened alone before: the row of the saved list is the same.
      final row = (await savedInvitations())
          ?.where((row) => '${row['id']}' == id)
          .firstOrNull;
      if (row == null) rethrow;
      return row;
    }
  }

  Future<Map<String, dynamic>> myProfile({String? organizationId}) =>
      _employment('profile_${organizationId ?? 'own'}', () async {
        final r = await _client.get(
          '/employees/me/profile',
          queryParameters: {
            if (organizationId != null) 'organization_id': organizationId,
          },
        );
        return _data(r.data);
      }, _map);

  Future<void> heartbeat({bool online = true, String? scopeToken}) async {
    try {
      await _client.dio.post(
        '/employees/me/heartbeat?online=$online',
        options: scopeToken == null
            ? null
            : Options(
                headers: {'X-Branch-Token': scopeToken},
                extra: {
                  'branchScopeSnapshot': true,
                  'branchScopeIdentity': scopeToken,
                },
              ),
      );
    } catch (_) {}
  }
}
