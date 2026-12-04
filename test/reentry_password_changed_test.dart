import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fyona_flutter/core/services/audit_service.dart';
import 'package:fyona_flutter/core/services/connectivity_service.dart';
import 'package:fyona_flutter/core/storage/secure_storage.dart';
import 'package:fyona_flutter/features/auth/auth2/auth2_api.dart';
import 'package:fyona_flutter/features/auth/auth2/auth2_models.dart';
import 'package:fyona_flutter/core/security/device_identity.dart';
import 'package:fyona_flutter/features/auth/data/datasources/auth_local_data_source.dart';
import 'package:fyona_flutter/features/auth/domain/repositories/auth_repository.dart';
import 'package:fyona_flutter/features/auth/domain/services/auth_service.dart'
    show AuthService;
import 'package:fyona_flutter/features/auth/domain/services/firebase_auth_service.dart';
import 'package:fyona_flutter/features/auth/presentation/providers/auth_provider.dart';
import 'package:fyona_flutter/shared/models/user_model.dart';

import 'support/auth2_fakes.dart';
import 'test_utils.dart';

/// Owner, 04-12: the password was changed on another phone. The primary
/// device's gate must not loop on «session expired»: the saved (old)
/// password is refused, so the gate asks for the new one, which opens the
/// account directly (trusted device, no code) and becomes the saved one.

class _Repo implements AuthRepository {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Audit implements AuditService {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Local extends AuthLocalDataSource {
  _Local({this.phone, this.password}) : super(storage: SecureStorageService());
  String? phone;
  String? password;
  bool bioEnabled = true;

  @override
  Future<String?> getBiometricEmail() async => phone;
  @override
  Future<String?> getBiometricPassword() async => password;
  @override
  Future<void> clearBiometricPassword() async => password = null;
  @override
  Future<bool> getBiometricEnabled() async => bioEnabled;
  @override
  Future<void> saveBiometricCredentials(
      {required String email, required String password}) async {
    phone = email;
    this.password = password;
  }

  @override
  Future<bool> hasBiometricSnapshot() async => false;
  @override
  Future<String?> getUsageMode() async => 'business';
  @override
  Future<String?> getAccessToken() async => 'dead';
}

class _Service extends AuthService {
  _Service() : super(repository: _Repo(), auditService: _Audit());
  bool alive = false;
  // False while the notifier's own start-up check runs (it then settles on
  // «logged out» at once); the test then parks the gate itself.
  bool started = false;
  @override
  Future<bool> hasSession() async => started;
  @override
  Future<UserModel?> getProfile() async =>
      alive ? const UserModel(id: 'u1') : null;
}

class _Notifier extends AuthNotifier {
  _Notifier(_Service s, _Local l, Ref ref)
      : super(s, l, FirebaseAuthService(), ref);
  final List<String?> completedWith = [];

  @override
  Future<void> completeAuth2(Auth2Authenticated result,
      {String? password, bool rememberMe = false, String? usageMode}) async {
    completedWith.add(password);
    state = state.copyWith(
        status: AuthStatus.authenticated, user: result.response.user);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async => null);
    await ensureTestLocalization();
  });

  Future<({ProviderContainer c, _Notifier n, _Local local, FakeAuth2Api api})>
      setUpGate({String? savedPassword = 'wrong', bool online = true}) async {
    final api = FakeAuth2Api();
    final local = _Local(phone: '+967771234567', password: savedPassword);
    final service = _Service();
    late _Notifier notifier;
    final c = ProviderContainer(overrides: [
      auth2ApiProvider.overrideWithValue(api),
      deviceKeyIdentityProvider.overrideWithValue(FakeDeviceKeyIdentity()),
      connectivityServiceProvider
          .overrideWithValue(ConnectivityService(debugOnline: online)),
      authProvider.overrideWith((ref) => notifier = _Notifier(service, local, ref)),
    ]);
    c.read(authProvider);
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    service.started = true;
    notifier.state = const AuthState(
      status: AuthStatus.sessionExpired,
      user: UserModel(id: 'u1', phone: '+967771234567'),
    );
    return (c: c, n: notifier, local: local, api: api);
  }

  test('the refused saved password switches the gate to «new password»',
      () async {
    final g = await setUpGate();
    addTearDown(g.c.dispose);
    final message = await g.n.reloginWithSavedCredentials();
    expect(message, isNotNull);
    expect(g.n.state.status, AuthStatus.sessionExpired);
    expect(g.n.state.passwordChanged, isTrue);
    // The old password is not kept to be retried by a later fingerprint.
    expect(g.local.password, isNull);
    expect(g.local.phone, '+967771234567');
  });

  test('the new password opens the account and becomes the saved one',
      () async {
    final g = await setUpGate();
    addTearDown(g.c.dispose);
    await g.n.reloginWithSavedCredentials();
    final error = await g.n.reenterWithTypedPassword('NewSecret#1');
    expect(error, isNull);
    expect(g.n.state.isAuthenticated, isTrue);
    expect(g.n.state.passwordChanged, isFalse);
    expect(g.n.completedWith, ['NewSecret#1']);
    expect(g.local.password, 'NewSecret#1');
    // Phone + new password on this trusted device: no verification code.
    expect(g.api.names().where((n) => n == 'loginVerifyStart'), isEmpty);
  });

  test('a wrong typed password stays on the gate with «wrong password»',
      () async {
    final g = await setUpGate();
    addTearDown(g.c.dispose);
    await g.n.reloginWithSavedCredentials();
    final error = await g.n.reenterWithTypedPassword('wrong');
    expect(error, isNotNull);
    expect(g.n.state.status, AuthStatus.sessionExpired);
    expect(g.n.state.passwordChanged, isTrue);
  });

  test('PIN online with a dead session re-signs in or asks for the password',
      () async {
    // Saved password still valid → signed in again ('' = done).
    final ok = await setUpGate(savedPassword: 'Str0ng-Passw0rd!');
    addTearDown(ok.c.dispose);
    expect(await ok.n.checkSessionBeforeLocalEntry(), '');
    expect(ok.n.state.isAuthenticated, isTrue);
    // Saved password changed elsewhere → «new password» gate, not a loop.
    final changed = await setUpGate();
    addTearDown(changed.c.dispose);
    final msg = await changed.n.checkSessionBeforeLocalEntry();
    expect(msg, isNotEmpty);
    expect(changed.n.state.passwordChanged, isTrue);
    expect(changed.n.state.isAuthenticated, isFalse);
  });

  test('offline the PIN still opens the cached account (no network check)',
      () async {
    final g = await setUpGate(online: false);
    addTearDown(g.c.dispose);
    expect(await g.n.checkSessionBeforeLocalEntry(), isNull);
    expect(g.api.calls, isEmpty);
  });
}
