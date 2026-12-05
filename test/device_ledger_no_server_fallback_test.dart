// Local-first always (owner, 05-12 e): for a company whose Business data lives
// on this device, the server's Business data routes are never a data source —
// not even while the branch context is briefly missing (signed in again,
// offline start, a denied refresh). The screens keep the device's own data.
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/branches/data/branch_scope.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Recorder extends Interceptor {
  final paths = <String>[];
  @override
  void onRequest(RequestOptions o, RequestInterceptorHandler h) {
    paths.add(o.path);
    h.resolve(Response(requestOptions: o, statusCode: 200, data: {'data': []}));
  }
}

void main() {
  const org = '0f683120-9e30-4876-ac15-6dd2decafaa6';

  test('ledger data routes vs. the agreed online services', () {
    for (final p in [
      '/banking/accounts', '/products', '/products/x/units', '/invoices',
      '/customers/1', '/returns', '/reconciliation/bank', '/business-reports/home',
      '/business/transactions', '/business/payment-options', '/expenses',
      '/employees/0f683120-9e30-4876-ac15-6dd2decafaa6/salary',
    ]) {
      expect(isDeviceLedgerDataPath(p), isTrue, reason: p);
    }
    for (final p in [
      '/inventory/falcon/analyze', '/inventory/falcon/chat', '/branches/select',
      '/business/project-settings', '/business-relay/pull', '/business-sara/query',
      '/employees', '/employees/lookup', '/employees/invitations/me',
      '/invoices/designs/paper', '/merchant-links/overview', '/push/devices',
    ]) {
      expect(isDeviceLedgerDataPath(p), isFalse, reason: p);
    }
  });

  group('requests', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await BranchScope.clear();
    });
    tearDown(BranchScope.clear);

    Future<(ApiClient, _Recorder)> client() async {
      final client = ApiClient(dio: Dio(BaseOptions(baseUrl: 'http://x/api/v1')));
      final rec = _Recorder();
      client.dio.interceptors.addAll([const DeviceLedgerGuardInterceptor(), rec]);
      return (client, rec);
    }

    test('device-ledger company without a context: nothing asked of the server',
        () async {
      if (!DirectoryPilotBuild.enabled) return markTestSkipped('pilot build only');
      BranchScope.organizationId = org;
      BranchScope.branchId = 'b';
      DeviceLedgerOrganizations.remember(org);
      final (c, rec) = await client();
      await expectLater(
        c.get('/banking/accounts'),
        throwsA(isA<DioException>().having((e) => e.error, 'error', 'device_ledger_local_only')),
      );
      expect(rec.paths, isEmpty);
    });
  });

  group('requests (guard)', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await BranchScope.clear();
    });
    tearDown(BranchScope.clear);

    test('a company without device data still reaches the server', () async {
      BranchScope.organizationId = 'not-a-device-ledger-org';
      final client = ApiClient(dio: Dio(BaseOptions(baseUrl: 'http://x/api/v1')));
      final rec = _Recorder();
      client.dio.interceptors.addAll([const DeviceLedgerGuardInterceptor(), rec]);
      await client.get('/banking/accounts');
      expect(rec.paths, ['/banking/accounts']);
    });
  });
}
