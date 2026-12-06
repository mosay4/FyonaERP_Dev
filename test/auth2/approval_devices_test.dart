import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/security/device_identity.dart';
import 'package:fyona_flutter/core/theme/app_theme.dart';
import 'package:fyona_flutter/features/auth/auth2/auth2_api.dart';
import 'package:fyona_flutter/features/auth/auth2/auth2_models.dart';
import 'package:fyona_flutter/features/auth/auth2/security/approval_dialog.dart';
import 'package:fyona_flutter/features/auth/auth2/security/approvals_page.dart';
import 'package:fyona_flutter/features/auth/auth2/security/business_reset_verify_page.dart';
import 'package:fyona_flutter/features/auth/auth2/security/change_password_page.dart';
import 'package:fyona_flutter/features/auth/auth2/security/change_phone_page.dart';
import 'package:fyona_flutter/features/auth/auth2/security/devices_page.dart';
import 'package:fyona_flutter/features/auth/di/auth_providers.dart';
import 'package:fyona_flutter/features/auth/presentation/providers/auth_provider.dart';
import 'package:fyona_flutter/shared/models/user_model.dart';

import '../support/auth2_fakes.dart';
import '../test_utils.dart';

DateTime _now = DateTime.now();

Future<void> _advance(WidgetTester tester, int seconds) async {
  for (var i = 0; i < seconds; i++) {
    _now = _now.add(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
  }
}

PendingApproval _approval({int expiresInSeconds = 120, String id = 'ap-1'}) {
  final created = DateTime.now().subtract(const Duration(seconds: 20));
  return PendingApproval(
    approvalId: id,
    deviceName: 'Pixel 9',
    deviceModel: 'GKWS6',
    os: 'Android',
    osVersion: '15',
    locationHint: 'Sana’a, YE',
    createdAt: created,
    expiresAt: DateTime.now().add(Duration(seconds: expiresInSeconds)),
  );
}

TrustedDevice _device(String id,
        {bool primary = false, bool current = false, bool trusted = true, String name = ''}) =>
    TrustedDevice(
      deviceId: id,
      name: name.isEmpty ? 'Device $id' : name,
      model: 'M-$id',
      os: 'Android',
      osVersion: '15',
      appVersion: '1.4.133',
      isPrimary: primary,
      trusted: trusted,
      lastSeen: DateTime(2026, 11, 26, 9, 30),
      createdAt: DateTime(2026, 11, 1),
      current: current,
    );

Future<ProviderContainer> _pumpPage(
  WidgetTester tester,
  Widget page,
  FakeAuth2Api api, {
  UserModel? user,
  String locale = 'en',
  double textScale = 1,
}) async {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 2.6;
  addTearDown(tester.view.reset);
  final container = ProviderContainer(overrides: [
    auth2ApiProvider.overrideWithValue(api),
    deviceKeyIdentityProvider.overrideWithValue(FakeDeviceKeyIdentity()),
    authStateProvider.overrideWith((ref) => FakeAuthNotifier(
          ref,
          AuthState(
            status: AuthStatus.authenticated,
            user: user ??
                const UserModel(
                  id: 'u-1',
                  organizationId: 'o-1',
                  phone: '+967771234567',
                  phoneMasked: '+967771234567',
                  phoneComplete: true,
                ),
          ),
        )),
  ]);
  addTearDown(container.dispose);
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      locale: Locale(locale),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: AppTheme.darkTheme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: page,
    ),
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  return container;
}

void main() {
  setUpAll(() async {
    await ensureTestLocalization('en');
    await ensureTestLocalization('ar');
  });

  group('approval popup', () {
    testWidgets('shows device, OS, location, time, code, countdown and the warning',
        (tester) async {
      _now = DateTime.now();
      final api = FakeAuth2Api()
        ..approval = ApprovalCode(code: '482913', expiresAt: DateTime.now().add(const Duration(seconds: 90)));
      final a = _approval();
      api.pending = [a];
      await _pumpPage(
          tester, ApprovalDialog(approval: a, clock: () => _now), api);
      await tester.pump();
      expect(find.text('Sign-in attempt'), findsOneWidget);
      expect(find.textContaining('Pixel 9'), findsOneWidget);
      expect(find.text('Android 15'), findsOneWidget);
      expect(find.text('Sana’a, YE'), findsOneWidget);
      expect(find.text(formatApprovalTime(a.createdAt)), findsOneWidget);
      expect(_codeShown('482913'), findsOneWidget);
      expect(find.byKey(const Key('approval_countdown')), findsOneWidget);
      expect(find.textContaining('never share the code'), findsOneWidget);
      // The code was fetched with a FRESH device proof.
      final call = api.last('approvalCode');
      expect(call.args['nonce'], startsWith('nonce-'));
      expect(call.args['signature'], isNotEmpty);
    });

    testWidgets('Arabic, large phone font: code in boxes, both buttons one line (owner, 04-12)',
        (tester) async {
      _now = DateTime.now();
      final api = FakeAuth2Api()
        ..approval = ApprovalCode(code: '400167', expiresAt: DateTime.now().add(const Duration(minutes: 4)));
      final a = _approval();
      api.pending = [a];
      await _pumpPage(tester, ApprovalDialog(approval: a, clock: () => _now), api,
          locale: 'ar', textScale: 1.35);
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'no overflow');
      expect(_codeShown('400167'), findsOneWidget);
      // Six separate boxes, in order, left to right.
      final digits = tester
          .widgetList<Text>(find.descendant(of: _codeShown('400167'), matching: find.byType(Text)))
          .map((t) => t.data)
          .toList();
      expect(digits, ['4', '0', '0', '1', '6', '7']);
      final close = tester.getSize(find.byKey(const Key('approval_close')));
      final deny = tester.getSize(find.byKey(const Key('approval_deny')));
      expect(close.height, deny.height, reason: 'same size, side by side');
      expect(deny.height, lessThanOrEqualTo(48), reason: 'no second line');
      final label = find.descendant(
          of: find.byKey(const Key('approval_deny')), matching: find.text('ليس أنا — رفض'));
      expect(label, findsOneWidget);
      final line = tester.getSize(label).height;
      expect(line, lessThan(44), reason: 'one line, inside the button');
    });

    testWidgets('the code disappears at expiry and never comes back', (tester) async {
      _now = DateTime.now();
      final api = FakeAuth2Api()
        ..approval = ApprovalCode(code: '111222', expiresAt: DateTime.now().add(const Duration(seconds: 3)));
      final a = _approval(expiresInSeconds: 60);
      api.pending = [a];
      await _pumpPage(tester, ApprovalDialog(approval: a, clock: () => _now), api);
      await tester.pump();
      expect(_codeShown('111222'), findsOneWidget);
      await _advance(tester, 5);
      expect(find.byKey(const Key('approval_code')), findsNothing);
      expect(find.byKey(const Key('approval_expired')), findsOneWidget);
      expect(find.byKey(const Key('approval_deny')), findsNothing);
      await _advance(tester, 5);
      expect(find.byKey(const Key('approval_code')), findsNothing);
    });

    testWidgets('an already expired request never fetches nor shows a code', (tester) async {
      _now = DateTime.now();
      final api = FakeAuth2Api()
        ..approval = ApprovalCode(code: '999999', expiresAt: DateTime.now().add(const Duration(minutes: 5)));
      final a = _approval(expiresInSeconds: -1);
      await _pumpPage(tester, ApprovalDialog(approval: a, clock: () => _now), api);
      await tester.pump();
      expect(api.names(), isNot(contains('approvalCode')));
      expect(_codeShown('999999'), findsNothing);
      expect(find.byKey(const Key('approval_expired')), findsOneWidget);
    });

    testWidgets('success elsewhere (no longer pending) hides the code', (tester) async {
      _now = DateTime.now();
      final api = FakeAuth2Api()
        ..approval = ApprovalCode(code: '333444', expiresAt: DateTime.now().add(const Duration(minutes: 2)));
      final a = _approval();
      api.pending = [a];
      await _pumpPage(
          tester,
          ApprovalDialog(approval: a, clock: () => _now, pendingPoll: const Duration(seconds: 1)),
          api);
      await tester.pump();
      expect(_codeShown('333444'), findsOneWidget);
      api.pending = [];
      await _advance(tester, 2);
      expect(_codeShown('333444'), findsNothing);
      expect(find.byKey(const Key('approval_done')), findsOneWidget);
    });

    testWidgets('notification center route opens the popup; Deny calls the server',
        (tester) async {
      final api = FakeAuth2Api()
        ..approval = ApprovalCode(code: '555666', expiresAt: DateTime.now().add(const Duration(minutes: 2)));
      api.pending = [_approval(id: 'ap-9')];
      await _pumpPage(tester, const ApprovalsPage(focusId: 'ap-9'), api);
      await pumpFor(tester);
      expect(find.byKey(const Key('approval_dialog')), findsOneWidget);
      expect(_codeShown('555666'), findsOneWidget);
      await tester.tap(find.byKey(const Key('approval_deny')));
      await pumpFor(tester);
      expect(api.last('denyApproval').args['id'], 'ap-9');
      expect(find.byKey(const Key('approval_dialog')), findsNothing);
      expect(find.byKey(const Key('approvals_empty')), findsOneWidget);
    });
  });

  group('devices page', () {
    testWidgets('lists primary / current / trusted; revoke after confirm', (tester) async {
      final api = FakeAuth2Api()
        ..deviceList = [
          _device('b', current: true),
          _device('a', primary: true, name: 'Galaxy S24'),
          _device('c', trusted: false),
        ];
      await _pumpPage(tester, const DevicesPage(), api);
      await pumpFor(tester);
      expect(find.byKey(const Key('badge_primary_a')), findsOneWidget);
      expect(find.byKey(const Key('badge_current_b')), findsOneWidget);
      expect(find.text('Not trusted'), findsOneWidget);
      // Primary listed first.
      final aY = tester.getTopLeft(find.byKey(const Key('device_a'))).dy;
      final bY = tester.getTopLeft(find.byKey(const Key('device_b'))).dy;
      expect(aY, lessThan(bY));

      // Not primary here → no «make primary»; the primary is protected.
      expect(find.byKey(const Key('device_primary_c')), findsNothing);
      expect(find.byKey(const Key('device_revoke_a')), findsNothing);
      expect(find.byKey(const Key('device_protected_a')), findsOneWidget);
      // Details in clear rows.
      expect(find.text('M-a'), findsOneWidget);
      expect(find.text('Android 15'), findsNWidgets(3));
      await tester.ensureVisible(find.byKey(const Key('device_revoke_c')));
      await pumpFor(tester);
      await tester.tap(find.byKey(const Key('device_revoke_c')));
      await pumpFor(tester);
      expect(find.text('Remove this device?'), findsOneWidget);
      await tester.tap(find.byKey(const Key('confirm_ok')));
      await pumpFor(tester);
      expect(api.last('revokeDevice').args['id'], 'c');
      expect(find.byKey(const Key('device_c')), findsNothing);
    });

    testWidgets('the current device cannot revoke itself; rename works', (tester) async {
      final api = FakeAuth2Api()..deviceList = [_device('a', primary: true, current: true)];
      await _pumpPage(tester, const DevicesPage(), api);
      await pumpFor(tester);
      expect(find.byKey(const Key('device_revoke_a')), findsNothing);
      await tester.tap(find.byKey(const Key('device_rename_a')));
      await pumpFor(tester);
      await tester.enterText(find.byKey(const Key('rename_input')), 'My phone');
      await tester.tap(find.byKey(const Key('rename_save')));
      await pumpFor(tester);
      expect(api.last('renameDevice').args['name'], 'My phone');
      expect(find.text('My phone'), findsOneWidget);
    });

    testWidgets('three actions, Arabic, large font: every label whole (owner, 04-12)',
        (tester) async {
      final api = FakeAuth2Api()
        ..deviceList = [_device('a', primary: true, current: true), _device('b')];
      await _pumpPage(tester, const DevicesPage(), api, locale: 'ar', textScale: 1.3);
      await pumpFor(tester);
      expect(tester.takeException(), isNull, reason: 'no overflow');
      final rename = find.byKey(const Key('device_rename_b'));
      final primary = find.byKey(const Key('device_primary_b'));
      final revoke = find.byKey(const Key('device_revoke_b'));
      await tester.ensureVisible(revoke);
      await pumpFor(tester);
      // Rename and make primary share a row; removal has its own row.
      expect(tester.getTopLeft(rename).dy, tester.getTopLeft(primary).dy);
      expect(tester.getTopLeft(revoke).dy, greaterThan(tester.getBottomLeft(primary).dy));
      for (final b in [rename, primary, revoke]) {
        final text = tester.widget<Text>(find.descendant(of: b, matching: find.byType(Text)));
        expect(text.overflow, isNot(TextOverflow.ellipsis));
        expect(text.maxLines, 1);
      }
      expect(find.descendant(of: primary, matching: find.text('جعله الجهاز الأساسي')), findsOneWidget);
      expect(find.descendant(of: rename, matching: find.text('إعادة التسمية')), findsOneWidget);
    });

    testWidgets('make primary from the primary device uses a device proof', (tester) async {
      final api = FakeAuth2Api()
        ..deviceList = [_device('a', primary: true, current: true), _device('b')];
      await _pumpPage(tester, const DevicesPage(), api);
      await pumpFor(tester);
      await tester.tap(find.byKey(const Key('device_primary_b')));
      await pumpFor(tester);
      await tester.tap(find.byKey(const Key('confirm_ok')));
      await pumpFor(tester);
      expect(api.last('makePrimary').args['id'], 'b');
      expect(api.last('makePrimary').args['nonce'], startsWith('nonce-'));
    });

    testWidgets('a password-login session binds this device and lists it (owner, 01-12)',
        (tester) async {
      final api = FakeAuth2Api()
        ..unbound = true
        ..deviceList = [_device('a', primary: true, current: true)];
      await _pumpPage(tester, const DevicesPage(), api);
      await pumpFor(tester);
      expect(api.names(), containsAllInOrder(['devices', 'enrollDevice', 'devices']));
      expect(api.last('enrollDevice').args['nonce'], startsWith('nonce-'));
      expect(find.byKey(const Key('devices_error')), findsNothing);
      expect(find.byKey(const Key('badge_primary_a')), findsOneWidget);
      expect(find.text('Trusted'), findsOneWidget);
    });

    testWidgets('a load failure is a clear card with a retry button', (tester) async {
      final api = _FailingDevicesApi();
      await _pumpPage(tester, const DevicesPage(), api);
      await pumpFor(tester);
      expect(find.byKey(const Key('devices_error')), findsOneWidget);
      expect(find.text('Could not show the devices'), findsOneWidget);
      api.fail = false;
      await tester.tap(find.byKey(const Key('devices_retry')));
      await pumpFor(tester);
      expect(find.byKey(const Key('devices_error')), findsNothing);
      expect(find.byKey(const Key('device_a')), findsOneWidget);
    });

    testWidgets('«I lost my primary device» starts a cancellable 48 h claim', (tester) async {
      final api = FakeAuth2Api()
        ..deviceList = [_device('a', primary: true), _device('b', current: true)];
      await _pumpPage(tester, const DevicesPage(), api);
      await pumpFor(tester);
      await tester.tap(find.byKey(const Key('lost_primary')));
      await pumpFor(tester);
      expect(find.textContaining('48 hours'), findsOneWidget);
      await tester.tap(find.byKey(const Key('confirm_ok')));
      await pumpFor(tester);
      expect(api.names(), contains('claimPrimary'));
      expect(find.byKey(const Key('claim_banner')), findsOneWidget);
      expect(find.byKey(const Key('lost_primary')), findsNothing);
      await tester.tap(find.byKey(const Key('claim_cancel')));
      await pumpFor(tester);
      expect(api.names(), contains('cancelClaimPrimary'));
    });
  });

  group('business reset verification (owner 06-12)', () {
    testWidgets('secondary device: code from the primary device gives the grant', (tester) async {
      final api = FakeAuth2Api();
      const options = BusinessResetOptions(
          isPrimary: false, canDevice: true, canWhatsapp: true,
          primaryName: 'S22 Ultra', phoneHint: '7******67');
      String? grant;
      await _pumpPage(
          tester,
          Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  key: const Key('open'),
                  onPressed: () async {
                    grant = await Navigator.of(context).push<String>(MaterialPageRoute(
                        builder: (_) => const BusinessResetVerifyPage(options: options)));
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
          api);
      await tester.tap(find.byKey(const Key('open')));
      await pumpFor(tester);
      expect(find.byKey(const Key('reset_code_device')), findsOneWidget);
      expect(find.byKey(const Key('reset_code_whatsapp')), findsOneWidget);
      await tester.tap(find.byKey(const Key('reset_code_device')));
      await pumpFor(tester);
      expect(api.last('businessResetCode').args['channel'], 'device');
      await tester.enterText(find.byKey(const Key('otp_input')), api.validCode);
      await pumpFor(tester);
      final call = api.last('businessResetAuthorize').args;
      expect(call['mode'], 'code');
      expect(call['code'], api.validCode);
      expect(call['nonce'], isNotNull);
      expect(grant, 'grant-code');
    });

    testWidgets('WhatsApp is offered too', (tester) async {
      final api = FakeAuth2Api();
      const options = BusinessResetOptions(isPrimary: false, canDevice: false, canWhatsapp: true);
      await _pumpPage(tester, const BusinessResetVerifyPage(options: options), api);
      expect(find.byKey(const Key('reset_code_device')), findsNothing);
      await tester.tap(find.byKey(const Key('reset_code_whatsapp')));
      await pumpFor(tester);
      expect(api.last('businessResetCode').args['channel'], 'whatsapp');
      expect(find.byKey(const Key('otp_input')), findsOneWidget);
    });
  });

  group('change password page (owner 06-12)', () {
    testWidgets('primary device: new password twice, no old password, no code', (tester) async {
      final api = FakeAuth2Api();
      await _pumpPage(tester, const ChangePasswordPage(), api);
      await pumpFor(tester);
      expect(find.byKey(const Key('pw_current')), findsNothing);
      expect(find.byKey(const Key('pw_way_forgot')), findsNothing);
      await tester.enterText(find.byKey(const Key('pw_new')), 'N3w-Passw0rd!');
      await tester.enterText(find.byKey(const Key('pw_confirm')), 'N3w-Passw0rd!');
      await tester.ensureVisible(find.byKey(const Key('pw_submit')));
      await tester.tap(find.byKey(const Key('pw_submit')));
      await pumpFor(tester);
      final call = api.last('passwordChange').args;
      expect(call['mode'], 'primary');
      expect(call['current_password'], isNull);
      expect(call['nonce'], isNotNull); // the device key proves it
      expect(find.byKey(const Key('pw_done')), findsOneWidget);
    });

    testWidgets('secondary device: old password, or a code from the primary device', (tester) async {
      final api = FakeAuth2Api()
        ..pwOptions = const PasswordChangeOptions(
            isPrimary: false, canCode: true, hasPassword: true, primaryName: 'iPhone 15');
      await _pumpPage(tester, const ChangePasswordPage(), api);
      await pumpFor(tester);
      expect(find.byKey(const Key('pw_current')), findsOneWidget);
      // Mismatch is caught before any call.
      await tester.enterText(find.byKey(const Key('pw_current')), 'Old-Passw0rd!');
      await tester.enterText(find.byKey(const Key('pw_new')), 'N3w-Passw0rd!');
      await tester.enterText(find.byKey(const Key('pw_confirm')), 'Other-Passw0rd!');
      await tester.ensureVisible(find.byKey(const Key('pw_submit')));
      await tester.tap(find.byKey(const Key('pw_submit')));
      await pumpFor(tester);
      expect(api.names(), isNot(contains('passwordChange')));
      // Forgot: the code goes to the primary device.
      await tester.tap(find.byKey(const Key('pw_way_forgot')));
      await pumpFor(tester);
      expect(find.byKey(const Key('pw_current')), findsNothing);
      await tester.enterText(find.byKey(const Key('pw_confirm')), 'N3w-Passw0rd!');
      await tester.ensureVisible(find.byKey(const Key('pw_submit')));
      await tester.tap(find.byKey(const Key('pw_submit')));
      await pumpFor(tester);
      expect(api.names(), contains('passwordChangeCode'));
      expect(find.byKey(const Key('otp_input')), findsOneWidget);
      await tester.enterText(find.byKey(const Key('otp_input')), api.validCode);
      await pumpFor(tester);
      final call = api.last('passwordChange').args;
      expect(call['mode'], 'code');
      expect(call['code'], api.validCode);
      expect(find.byKey(const Key('pw_done')), findsOneWidget);
    });
  });

  group('change phone', () {
    testWidgets('no password: new number → OTP → success; user phone updated', (tester) async {
      final api = FakeAuth2Api();
      final container = await _pumpPage(tester, const ChangePhonePage(), api);
      expect(find.textContaining('+967771234567'), findsOneWidget);
      // Straight to the new number: the trusted device's key is the proof
      // (owner, 01-12: no password).
      expect(find.byKey(const Key('reauth_password')), findsNothing);
      await tester.tap(find.byKey(const Key('country_button')));
      await pumpFor(tester);
      await tester.enterText(find.byKey(const Key('country_search')), 'Saudi');
      await tester.pump();
      await tester.tap(find.byKey(const Key('country_SA')));
      await pumpFor(tester);
      await tester.enterText(find.byKey(const Key('phone_input')), '0501234567');
      await tester.tap(find.byKey(const Key('change_phone_send')));
      await pumpFor(tester);
      final start = api.last('phoneChangeStart');
      expect(start.args['phone'], '+966501234567');
      expect(start.args['password'], isNull);
      expect(start.args['nonce'], startsWith('nonce-'));
      expect(find.byKey(const Key('otp_input')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('otp_input')), '123456');
      await pumpFor(tester);
      expect(api.last('phoneChangeVerify').args['code'], '123456');
      expect(find.byKey(const Key('change_phone_done')), findsOneWidget);
      expect(container.read(authStateProvider).user?.phone, '+966501234567');
    });

    testWidgets('the primary device signed in by password changes the number (owner, 01-12)',
        (tester) async {
      final api = FakeAuth2Api()..unbound = true;
      await _pumpPage(tester, const ChangePhonePage(), api);
      await tester.enterText(find.byKey(const Key('phone_input')), '+966501234567');
      await tester.tap(find.byKey(const Key('change_phone_send')));
      await pumpFor(tester);
      expect(api.names(), contains('enrollDevice'));
      expect(api.names().where((n) => n == 'phoneChangeStart').length, 2);
      expect(find.byKey(const Key('otp_input')), findsOneWidget);
    });

    testWidgets('a taken number shows the server message and stays', (tester) async {
      final api = FakeAuth2Api()
        ..startError = const Auth2Exception(
            code: 'phone_taken', messageEn: 'This number is already used', messageAr: 'الرقم مستخدم');
      await _pumpPage(tester, const ChangePhonePage(), api);
      await tester.enterText(find.byKey(const Key('phone_input')), '+966501234567');
      await tester.tap(find.byKey(const Key('change_phone_send')));
      await pumpFor(tester);
      expect(find.text('This number is already used'), findsOneWidget);
      expect(find.byKey(const Key('otp_input')), findsNothing);
    });
  });
}

class _FailingDevicesApi extends FakeAuth2Api {
  bool fail = true;

  @override
  Future<List<TrustedDevice>> devices() async {
    if (fail) throw const Auth2Exception(code: 'network');
    return [_device('a', primary: true, current: true)];
  }
}

/// The code shows as one box per digit (owner, 04-12).
Finder _codeShown(String code) =>
    find.byWidgetPredicate((w) => w is ApprovalCodeBoxes && w.code == code);
