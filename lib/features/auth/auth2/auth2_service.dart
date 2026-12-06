import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../core/security/device_identity.dart';
import 'auth2_api.dart';
import 'auth2_models.dart';

/// Device-proof purposes (docs/AUTH_PLAN.md → "Proof purposes").
abstract final class ProofPurpose {
  static const registerVerify = 'register_verify';
  static const login = 'login';
  static const loginVerify = 'login_verify';
  static const social = 'social';
  static const socialPhoneVerify = 'social_phone_verify';
  static const refresh = 'refresh';
  static const approvalCode = 'approval_code';
  static const makePrimary = 'make_primary';
  static const phoneChange = 'phone_change';
  static const enroll = 'enroll';
  static const passwordReset = 'password_reset';
  static const register = 'register';
  static const accountVerify = 'account_verify';
  static const accountDelete = 'account_delete';
  static const passwordChange = 'password_change';
  static const businessReset = 'business_reset';
}

class EnrolledDevice {
  final bool trusted;
  final bool primary;
  const EnrolledDevice({required this.trusted, required this.primary});
}

class DeviceProof {
  final String nonce;
  final String signature;
  const DeviceProof(this.nonce, this.signature);
}

/// auth2 calls with the device descriptor and fresh device proofs attached.
class Auth2Service {
  Auth2Service(this.api, this.identity);

  final Auth2Api api;
  final DeviceKeyIdentity identity;

  static String newIdempotencyKey() => const Uuid().v4();

  Future<DeviceProof> proof(String purpose) async {
    final id = await identity.deviceId();
    final nonce = await api.nonce(id);
    final sig = await identity.signProof(nonce: nonce, purpose: purpose);
    return DeviceProof(nonce, sig);
  }

  Future<OtpChallenge> registerStart({
    required String fullName,
    required String phoneE164,
    required String password,
    required String idempotencyKey,
  }) async =>
      api.registerStart(
        fullName: fullName,
        phoneE164: phoneE164,
        password: password,
        device: await identity.descriptor(),
        idempotencyKey: idempotencyKey,
      );

  /// Sign-up without a code (owner, 04-12).
  Future<Auth2Authenticated> register({
    required String fullName,
    required String phoneE164,
    required String password,
  }) async {
    final p = await proof(ProofPurpose.register);
    return api.register(
      fullName: fullName,
      phoneE164: phoneE164,
      password: password,
      device: await identity.descriptor(),
      nonce: p.nonce,
      signature: p.signature,
    );
  }

  /// The one verification after a paid subscription; [phoneE164] corrects
  /// the number.
  Future<OtpChallenge> accountVerifyStart({
    String? phoneE164,
    required String idempotencyKey,
  }) async {
    final p = await proof(ProofPurpose.accountVerify);
    return api.accountVerifyStart(
      phoneE164: phoneE164,
      nonce: p.nonce,
      signature: p.signature,
      idempotencyKey: idempotencyKey,
    );
  }

  Future<Auth2Authenticated> registerVerify(String challengeId, String code) async {
    final p = await proof(ProofPurpose.registerVerify);
    return api.registerVerify(
        challengeId: challengeId, code: code, nonce: p.nonce, signature: p.signature);
  }

  Future<Auth2LoginResult> login(String phoneE164, String password) async {
    final device = await identity.descriptor();
    DeviceProof? p;
    try {
      p = await proof(ProofPurpose.login);
    } on Auth2Exception catch (e) {
      // A device unknown to the server may get no nonce: log in without a
      // proof (the server then asks for verification).
      if (e.isNetwork) rethrow;
    }
    return api.login(
      phoneE164: phoneE164,
      password: password,
      device: device,
      nonce: p?.nonce,
      signature: p?.signature,
    );
  }

  Future<OtpChallenge> loginVerifyStart(String verificationId, String channel) =>
      api.loginVerifyStart(verificationId: verificationId, channel: channel);

  Future<Auth2Authenticated> loginVerify(String challengeId, String code) async {
    final p = await proof(ProofPurpose.loginVerify);
    return api.loginVerify(
        challengeId: challengeId, code: code, nonce: p.nonce, signature: p.signature);
  }

  Future<Auth2LoginResult> social({
    required String provider,
    required String idToken,
    String? authorizationCode,
    String? rawNonce,
    String? fullName,
  }) async {
    final device = await identity.descriptor();
    DeviceProof? p;
    try {
      p = await proof(ProofPurpose.social);
    } on Auth2Exception catch (e) {
      if (e.isNetwork) rethrow;
    }
    return api.social(
      provider: provider,
      idToken: idToken,
      authorizationCode: authorizationCode,
      rawNonce: rawNonce,
      fullName: fullName,
      device: device,
      nonce: p?.nonce,
      signature: p?.signature,
    );
  }

  Future<OtpChallenge> socialPhoneStart(
          String socialSession, String phoneE164, String idempotencyKey) =>
      api.socialPhoneStart(
          socialSession: socialSession,
          phoneE164: phoneE164,
          idempotencyKey: idempotencyKey);

  Future<Auth2Authenticated> socialPhoneComplete(String socialSession, String phoneE164) async {
    final p = await proof(ProofPurpose.socialPhoneVerify);
    return api.socialPhoneComplete(
        socialSession: socialSession, phoneE164: phoneE164, nonce: p.nonce, signature: p.signature);
  }

  Future<Auth2Authenticated> socialPhoneVerify(String challengeId, String code) async {
    final p = await proof(ProofPurpose.socialPhoneVerify);
    return api.socialPhoneVerify(
        challengeId: challengeId, code: code, nonce: p.nonce, signature: p.signature);
  }

  Future<void> reauth(String password) => api.reauth(password);

  Future<ApprovalCode> approvalCode(String approvalId) async {
    final p = await proof(ProofPurpose.approvalCode);
    return api.approvalCode(approvalId, nonce: p.nonce, signature: p.signature);
  }

  Future<void> makePrimary(String deviceId) async {
    final p = await proof(ProofPurpose.makePrimary);
    await api.makePrimary(deviceId, nonce: p.nonce, signature: p.signature);
  }

  /// Binds this signed-in session to this install's device key. A session
  /// opened by the password login has no device key on the server, so even
  /// the account's own primary device was «غير موثوق» (owner, 01-12). The
  /// server makes it the trusted primary device when the account has none.
  Future<EnrolledDevice> enroll() async {
    final p = await proof(ProofPurpose.enroll);
    final j = await api.enrollDevice(
        device: await identity.descriptor(), nonce: p.nonce, signature: p.signature);
    return EnrolledDevice(trusted: j['trusted'] == true, primary: j['is_primary'] == true);
  }

  /// Runs [call]; when the server does not know this device yet
  /// (`device_not_trusted`), binds it once and runs [call] again.
  /// Once per app run: a device the server keeps «not trusted» after binding
  /// (a second device awaiting approval) is not re-bound on every poll.
  Future<T> bound<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on Auth2Exception catch (e) {
      if (e.code != 'device_not_trusted' || _enrolled) rethrow;
      _enrolled = true;
      await enroll();
      return call();
    }
  }

  bool _enrolled = false;

  Future<List<TrustedDevice>> devices() => bound(api.devices);

  Future<List<PendingApproval>> pendingApprovals() => bound(api.pendingApprovals);

  Future<BusinessResetOptions> businessResetOptions() =>
      bound(api.businessResetOptions);

  /// A secondary device asks for the reset code: `device` (shown on the
  /// primary device) or `whatsapp` (to the account's number).
  Future<OtpChallenge> businessResetCode(String channel) =>
      bound(() => api.businessResetCode(channel));

  /// The grant /branches/reset-all needs. [mode]: `primary` or `code`.
  Future<String> businessResetAuthorize({
    required String mode,
    String? challengeId,
    String? code,
  }) =>
      bound(() async {
        final p = await proof(ProofPurpose.businessReset);
        return api.businessResetAuthorize(
          mode: mode,
          challengeId: challengeId,
          code: code,
          nonce: p.nonce,
          signature: p.signature,
        );
      });

  Future<PasswordChangeOptions> passwordChangeOptions() =>
      bound(api.passwordChangeOptions);

  /// A secondary device asks the primary device for a code.
  Future<OtpChallenge> passwordChangeCode() => bound(api.passwordChangeCode);

  /// Changes the password. [mode]: `current` (old password), `primary`
  /// (this is the primary device) or `code` (the primary device's code).
  /// Returns whether every device (this one too) was signed out.
  Future<bool> passwordChange({
    required String mode,
    required String newPassword,
    String? currentPassword,
    String? challengeId,
    String? code,
    bool signOutAll = false,
  }) =>
      bound(() async {
        DeviceProof? p;
        if (mode != 'current') p = await proof(ProofPurpose.passwordChange);
        return api.passwordChange(
          mode: mode,
          newPassword: newPassword,
          currentPassword: currentPassword,
          challengeId: challengeId,
          code: code,
          signOutAll: signOutAll,
          nonce: p?.nonce,
          signature: p?.signature,
        );
      });

  Future<OtpChallenge> phoneChangeStart({
    required String newPhoneE164,
    String? password,
    required String idempotencyKey,
  }) async {
    return bound(() async {
      final p = await proof(ProofPurpose.phoneChange);
      return api.phoneChangeStart(
        newPhoneE164: newPhoneE164,
        password: password,
        nonce: p.nonce,
        signature: p.signature,
        idempotencyKey: idempotencyKey,
      );
    });
  }

  Future<void> accountDelete({String? password}) => bound(() async {
        final p = await proof(ProofPurpose.accountDelete);
        await api.accountDelete(
            password: password, nonce: p.nonce, signature: p.signature);
      });

  Future<OtpChallenge> passwordForgot(String phoneE164) async =>
      api.passwordForgot(phoneE164: phoneE164, device: await identity.descriptor());

  /// The new password; this device (which asked for the code) signs in at
  /// once when the server accepts its proof (owner, 04-12).
  Future<Auth2Authenticated?> passwordReset({
    required String challengeId,
    required String code,
    required String newPassword,
  }) async {
    DeviceProof? p;
    try {
      p = await proof(ProofPurpose.passwordReset);
    } on Auth2Exception catch (e) {
      if (e.isNetwork) rethrow;
    }
    return api.passwordReset(
      challengeId: challengeId,
      code: code,
      newPassword: newPassword,
      nonce: p?.nonce,
      signature: p?.signature,
    );
  }
}

final auth2ServiceProvider = Provider<Auth2Service>((ref) =>
    Auth2Service(ref.watch(auth2ApiProvider), ref.watch(deviceKeyIdentityProvider)));
