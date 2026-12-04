import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/router/route_names.dart';
import 'package:fyona_flutter/core/security/device_identity.dart';
import 'package:fyona_flutter/core/services/connectivity_service.dart';
import 'package:fyona_flutter/core/theme/app_theme.dart';
import 'package:fyona_flutter/features/auth/auth2/account_verification.dart';
import 'package:fyona_flutter/features/auth/auth2/auth2_api.dart';
import 'package:fyona_flutter/features/auth/auth2/social_sign_in.dart';
import 'package:fyona_flutter/features/auth/di/auth_providers.dart' show authStateProvider;
import 'package:fyona_flutter/features/auth/presentation/pages/account_verify_page.dart';
import 'package:fyona_flutter/features/auth/presentation/providers/auth_provider.dart';
import 'package:fyona_flutter/features/subscription/presentation/providers/subscription_providers.dart';
import 'package:fyona_flutter/shared/models/user_model.dart';

import '../support/auth2_fakes.dart';
import '../test_utils.dart';

/// Verification after payment (owner, 04-12): the one screen, the state the
/// app keeps, and the server refusal that opens it.
void main() {
  setUpAll(() async {
    await ensureTestLocalization('ar');
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('state', () {
    test('follows the subscription status the app already polls', () {
      final n = AccountVerificationNotifier();
      expect(n.state.required, isFalse);
      n.applyStatus({'account_verification': {'verified': false, 'required': true}});
      expect(n.state.required, isTrue);
      n.applyStatus({'status': 'active'}); // an older server: unchanged
      expect(n.state.required, isTrue);
      n.applyStatus({'account_verification': {'verified': true, 'required': false}});
      expect(n.state.required, isFalse);
      n.markRequired();
      expect(n.state.required, isTrue);
      n.markVerified();
      expect(n.state.required, isFalse);
    });

    test('recognises the server refusal', () {
      expect(
          isPhoneVerificationRequired(403, {
            'success': false,
            'detail': {'code': 'phone_verification_required'},
          }),
          isTrue);
      expect(isPhoneVerificationRequired(403, {'message': 'phone_verification_required'}),
          isTrue);
      expect(isPhoneVerificationRequired(403, {'detail': 'اشتراك قسم الأعمال مطلوب'}),
          isFalse);
      expect(
          isPhoneVerificationRequired(401, {
            'detail': {'code': 'phone_verification_required'},
          }),
          isFalse);
    });
  });

  group('screen', () {
    late FakeAuth2Api api;
    late ProviderContainer container;

    Future<void> pumpPage(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 2.6;
      addTearDown(tester.view.reset);
      api = FakeAuth2Api();
      container = ProviderContainer(overrides: [
        auth2ApiProvider.overrideWithValue(api),
        deviceKeyIdentityProvider.overrideWithValue(FakeDeviceKeyIdentity()),
        socialSignInProvider.overrideWithValue(FakeSocialSignIn()),
        connectivityServiceProvider.overrideWithValue(ConnectivityService(debugOnline: true)),
        // Like the server: required until the account is verified.
        subscriptionStatusProvider.overrideWith((_) async {
          final done = api.names().contains('accountVerify') &&
              !api.calls.any((c) => c.name == 'accountVerify' && c.args['code'] != '123456');
          return {
            'account_verification': {'verified': done, 'required': !done},
          };
        }),
        authStateProvider.overrideWith((ref) => FakeAuthNotifier(
              ref,
              const AuthState(
                status: AuthStatus.authenticated,
                user: UserModel(id: 'u1', phone: '+967771234567'),
              ),
            )),
      ]);
      addTearDown(container.dispose);
      container.read(accountVerificationProvider);
      await container.read(subscriptionStatusProvider.future);
      final router = GoRouter(
        initialLocation: RouteNames.accountVerify,
        routes: [
          GoRoute(path: RouteNames.accountVerify, builder: (_, _) => const AccountVerifyPage()),
          GoRoute(
            path: '/account-entry',
            builder: (_, _) => const Scaffold(body: Center(child: Text('HOME'))),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          theme: AppTheme.darkTheme,
          routerConfig: router,
        ),
      ));
      await pumpFor(tester);
    }

    testWidgets('one code to the account number, then into the system', (tester) async {
      await pumpPage(tester);
      expect(container.read(accountVerificationProvider).required, isTrue);
      expect(find.text('توثيق رقم الهاتف'), findsOneWidget);
      expect(find.byKey(const Key('account_verify_phone')), findsOneWidget);
      expect(api.names(), isNot(contains('accountVerifyStart')),
          reason: 'nothing is sent before the user asks');

      await tester.tap(find.byKey(const Key('account_verify_send')));
      await pumpFor(tester);
      final start = api.last('accountVerifyStart');
      expect(start.args['phone'], isNull, reason: 'the account number, not a new one');
      expect(start.args['signature'], isNotNull);

      await tester.enterText(find.byKey(const Key('otp_input')), '123456');
      await pumpFor(tester);
      expect(api.last('accountVerify').args['code'], '123456');
      expect(container.read(accountVerificationProvider).required, isFalse);
      expect(find.text('HOME'), findsOneWidget);
      await pumpFor(tester, const Duration(seconds: 1));
    });

    testWidgets('a wrong code keeps the user on the screen', (tester) async {
      await pumpPage(tester);
      await tester.tap(find.byKey(const Key('account_verify_send')));
      await pumpFor(tester);
      await tester.enterText(find.byKey(const Key('otp_input')), '000000');
      await pumpFor(tester);
      expect(container.read(accountVerificationProvider).required, isTrue);
      expect(find.text('HOME'), findsNothing);
      await pumpFor(tester, const Duration(seconds: 1));
    });

    testWidgets('the number can be corrected before the code is sent', (tester) async {
      await pumpPage(tester);
      await tester.tap(find.byKey(const Key('account_verify_correct')));
      await pumpFor(tester);
      await tester.enterText(find.byKey(const Key('phone_input')), '772223344');
      await pumpFor(tester);
      await tester.tap(find.byKey(const Key('account_verify_send')));
      await pumpFor(tester);
      expect(api.last('accountVerifyStart').args['phone'], '+967772223344');
      await pumpFor(tester, const Duration(seconds: 1));
    });
  });
}
