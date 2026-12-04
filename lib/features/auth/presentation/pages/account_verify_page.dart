import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/theme/app_colors.dart';
import '../../../../shared/models/user_model.dart';
import '../../../subscription/presentation/providers/subscription_providers.dart';
import '../../auth2/account_verification.dart';
import '../../auth2/auth2_api.dart';
import '../../auth2/auth2_models.dart';
import '../../auth2/auth2_service.dart';
import '../../auth2/auth2_strings.dart';
import '../../auth2/widgets/auth2_widgets.dart';
import '../../auth2/widgets/otp_view.dart';
import '../../auth2/widgets/phone_field.dart';
import '../providers/auth_provider.dart';

/// The one number verification after a paid subscription (owner, 04-12).
/// Personal: shown when entering the section; Business / Super: after the
/// system customization questions. The subscription is kept whatever
/// happens here; the number can be corrected before the code is sent.
class AccountVerifyPage extends ConsumerStatefulWidget {
  const AccountVerifyPage({super.key});

  @override
  ConsumerState<AccountVerifyPage> createState() => _AccountVerifyPageState();
}

class _AccountVerifyPageState extends ConsumerState<AccountVerifyPage> {
  final _phone = PhoneFieldController();
  OtpChallenge? _challenge;
  String? _sentTo;
  bool _editing = false;
  bool _busy = false;
  String? _error;
  String _idemKey = Auth2Service.newIdempotencyKey();
  String? _idemPhone;

  @override
  void initState() {
    super.initState();
    final phone = ref.read(authProvider).user?.phone;
    if (phone != null && phone.startsWith('+')) _phone.setE164(phone);
  }

  @override
  void dispose() {
    _phone.dispose();
    super.dispose();
  }

  String? get _accountPhone => ref.read(authProvider).user?.phone;

  Future<void> _send() async {
    if (_busy) return;
    final phone = _phone.e164;
    if (phone.isEmpty) {
      setState(() => _error = a2(context, 'errPhone'));
      return;
    }
    if (_idemPhone != phone) {
      _idemPhone = phone;
      _idemKey = Auth2Service.newIdempotencyKey();
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final challenge = await ref.read(auth2ServiceProvider).accountVerifyStart(
            phoneE164: phone == _accountPhone ? null : phone,
            idempotencyKey: _idemKey,
          );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _challenge = challenge;
        _sentTo = phone;
        _editing = false;
      });
    } on Auth2Exception catch (e) {
      if (!mounted) return;
      if (e.code == 'already_verified' || e.code == 'verification_not_needed') {
        await _done();
        return;
      }
      setState(() {
        _busy = false;
        _error = auth2ErrorTextOf(context, e);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = auth2ErrorTextOf(context, e);
      });
    }
  }

  Future<void> _verify(String code) async {
    final challenge = _challenge!;
    final user = await ref
        .read(auth2ApiProvider)
        .accountVerify(challengeId: challenge.challengeId, code: code);
    final sentTo = _sentTo;
    ref.read(authProvider.notifier).applyUserUpdate((u) {
      if (user['id'] != null) {
        try {
          return UserModel.fromJson(user)
              .copyWith(preferredUsageMode: u.preferredUsageMode);
        } catch (_) {}
      }
      return sentTo == null
          ? u
          : u.copyWith(phone: sentTo, phoneMasked: sentTo, phoneComplete: true);
    });
    await _done();
  }

  Future<void> _done() async {
    ref.read(accountVerificationProvider.notifier).markVerified();
    ref.invalidate(subscriptionStatusProvider);
    if (mounted) context.go('/account-entry');
  }

  Future<OtpChallenge> _resend(String id, String? channel) async {
    final next = await ref.read(auth2ApiProvider).otpResend(id, channel: channel);
    if (mounted) setState(() => _challenge = next);
    return next;
  }

  @override
  Widget build(BuildContext context) {
    final challenge = _challenge;
    return Auth2Shell(
      onBack: challenge != null
          ? () => setState(() {
                _challenge = null;
                _error = null;
              })
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Auth2Title(
            a2(context, 'accountVerifyTitle'),
            subtitle: challenge == null ? a2(context, 'accountVerifySubtitle') : null,
          ),
          if (challenge != null)
            OtpView(
              key: ValueKey(challenge.challengeId),
              challenge: challenge,
              destination: _sentTo ?? '',
              onVerify: _verify,
              loadStatus: ref.read(auth2ApiProvider).otpStatus,
              resend: _resend,
            )
          else ...[
            if (_editing)
              PhoneField(
                controller: _phone,
                autofocus: true,
                textInputAction: TextInputAction.done,
                onSubmitted: () => _send(),
              )
            else
              // The number the account signed up with, ready (owner, 04-12).
              Container(
                margin: const EdgeInsets.symmetric(vertical: 8),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: BoxDecoration(
                  color: AppColors.primary.withAlpha(14),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AppColors.primary.withAlpha(70)),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(Icons.phone_iphone_rounded, size: 20, color: AppColors.primary),
                    const SizedBox(width: 10),
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          _phone.e164,
                          key: const Key('account_verify_phone'),
                          textDirection: TextDirection.ltr,
                          style: const TextStyle(
                            fontFamily: 'Cairo',
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Auth2ErrorBox(_error!),
            ],
            const SizedBox(height: 16),
            Auth2PrimaryButton(
              key: const Key('account_verify_send'),
              label: a2(context, 'accountVerifySend'),
              loading: _busy,
              onPressed: _busy ? null : _send,
            ),
            if (!_editing)
              TextButton(
                key: const Key('account_verify_correct'),
                onPressed: _busy ? null : () => setState(() => _editing = true),
                child: Text(
                  a2(context, 'accountVerifyCorrect'),
                  style: const TextStyle(fontFamily: 'Cairo'),
                ),
              ),
            TextButton(
              onPressed: _busy
                  ? null
                  : () => ref.read(authProvider.notifier).logout(),
              child: Text(
                a2(context, 'accountVerifyLater'),
                style: const TextStyle(fontFamily: 'Cairo'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
