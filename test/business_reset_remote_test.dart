import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/security/device_identity.dart';
import 'package:fyona_flutter/features/branches/data/branch_scope.dart';
import 'package:fyona_flutter/features/core_business/presentation/providers/remote_business_reset.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Owner 06-12: a reset on one device empties every other device that has
/// the app open (any branch), says which device did it, and offers the
/// restart; the device that reset is never told about its own reset.
void main() {
  final shown = <BusinessResetNotice>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    RemoteBusinessReset.resetForTest();
    DeviceKeyIdentity.cachedDeviceId = 'dev-me';
    shown.clear();
    onRemoteBusinessReset = (n) async => shown.add(n);
    await BranchScope.save(
        token: 'old-token', branchId: 'b-1', branchName: 'الفرع', allMode: false, organizationId: 'o-1');
  });

  tearDown(() => onRemoteBusinessReset = showRemoteBusinessResetNotice);

  test('the 409 of a stale branch token is read as a reset with its device', () {
    final n = BusinessResetNotice.fromError({
      'success': false,
      'detail': {
        'code': 'business_reset',
        'reset': {
          'reset_id': 'r-1',
          'device_id': 'dev-other',
          'device_name': 'S22 Ultra',
          'device_model': 'SM-S908U',
          'device_os': 'Android 15',
          'at': '2026-12-06T13:14:16+00:00',
        },
      },
    });
    expect(n, isNotNull);
    expect(n!.deviceName, 'S22 Ultra');
    expect(n.deviceModel, 'SM-S908U');
    expect(n.at, isNotNull);
    expect(BusinessResetNotice.fromError({'detail': {'code': 'other'}}), isNull);
    expect(BusinessResetNotice.fromError('text'), isNull);
  });

  test('another device: branch forgotten and the notice shown once', () async {
    const n = BusinessResetNotice(resetId: 'r-1', deviceId: 'dev-other', deviceName: 'S22');
    await RemoteBusinessReset.handle(n);
    await RemoteBusinessReset.handle(n); // the push and the 409 both arrive
    expect(shown.map((e) => e.deviceName), ['S22']);
    expect(BranchScope.token, isNull);
    expect(BranchScope.branchId, isNull);
  });

  test('this device reset: its own reset is ignored', () async {
    await RemoteBusinessReset.handle(const BusinessResetNotice(deviceId: 'dev-me'));
    expect(shown, isEmpty);
    expect(BranchScope.token, 'old-token');
    RemoteBusinessReset.selfResetting();
    await RemoteBusinessReset.handle(const BusinessResetNotice(deviceId: ''));
    expect(shown, isEmpty);
  });

  testWidgets('the notice names the device and offers the restart', (tester) async {
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      home: Scaffold(
        body: BusinessResetDialog(
          notice: BusinessResetNotice(
            deviceName: 'S22 Ultra - AL-Qershi',
            deviceModel: 'SM-S908U',
            deviceOs: 'Android 15',
            at: DateTime(2026, 12, 6, 16, 14),
          ),
        ),
      ),
    ));
    expect(find.text('The Business account was reset'), findsOneWidget);
    expect(find.text('S22 Ultra - AL-Qershi'), findsOneWidget);
    expect(find.text('SM-S908U'), findsOneWidget);
    expect(find.text('Android 15'), findsOneWidget);
    expect(find.byKey(const Key('business_reset_restart')), findsOneWidget);
    expect(find.text('Restart the app'), findsOneWidget);
  });
}
