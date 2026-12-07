import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/employees/data/employee_api.dart';
import 'package:fyona_flutter/features/employees/data/employment_cache.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Owner 07-12: «التوظيف» disappeared from the side menu the moment the
/// internet was off, and came late when it was on. The employee's own
/// employment is kept on the device and read from it first.
void main() {
  late bool reachable;
  late int requests;

  EmployeeApi api({bool Function()? online, String account = 'me'}) {
    final dio = Dio(BaseOptions(baseUrl: 'https://fixture.test'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) {
          requests++;
          if (!reachable) {
            return handler.reject(
              DioException.connectionError(
                requestOptions: request,
                reason: 'offline',
              ),
            );
          }
          final data = request.path.endsWith('/invitations/me')
              ? {
                  'invitations': [
                    {
                      'id': 'inv-1',
                      'status': 'accepted',
                      'organization': {'id': 'org-1', 'name': 'متجر'},
                    },
                  ],
                }
              : request.path.contains('/invitations/')
              ? {'id': 'inv-1', 'status': 'accepted', 'detail': 'full'}
              : {
                  'employee': {'id': 'emp-1', 'full_name': 'خالد'},
                };
          handler.resolve(
            Response(
              requestOptions: request,
              statusCode: 200,
              data: {'data': data},
            ),
          );
        },
      ),
    );
    addTearDown(() => dio.close(force: true));
    return EmployeeApi(
      ApiClient(dio: dio),
      account: () => account,
      online: online,
    );
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    EmploymentCache.resetForTest();
    reachable = true;
    requests = 0;
  });

  test('the employment seen online stays readable without internet', () async {
    expect((await api().myInvitations()).single['id'], 'inv-1');
    expect((await api().myProfile(organizationId: 'org-1'))['employee'], {
      'id': 'emp-1',
      'full_name': 'خالد',
    });

    // A new app start, no internet: the saved copy answers.
    EmploymentCache.resetForTest();
    reachable = false;
    final offline = api();
    expect((await offline.myInvitations()).single['status'], 'accepted');
    expect((await offline.savedInvitations())!.single['id'], 'inv-1');
    // The store's page was never opened alone: its row of the list serves.
    expect((await offline.invitation('inv-1'))['id'], 'inv-1');
    expect(
      (await offline.myProfile(organizationId: 'org-1'))['employee'],
      containsPair('full_name', 'خالد'),
    );
  });

  test('known offline: the copy answers at once, no request is tried', () async {
    await api().myInvitations();
    requests = 0;
    reachable = false;
    final rows = await api(online: () => false).myInvitations();
    expect(rows.single['id'], 'inv-1');
    expect(requests, 0);
  });

  test('nothing saved and no internet is an error, never an invented list', () async {
    reachable = false;
    await expectLater(api().myInvitations(), throwsA(isA<DioException>()));
  });

  test('one account never reads another account\'s employment', () async {
    await api().myInvitations();
    reachable = false;
    await expectLater(
      api(account: 'someone-else').myInvitations(),
      throwsA(isA<DioException>()),
    );
  });

  test('a live answer replaces the copy (the store removed the employee)', () async {
    await api().myInvitations();
    await EmploymentCache.write('me', 'invitations', <Object>[]);
    reachable = false;
    expect(await api().myInvitations(), isEmpty);
  });
}
