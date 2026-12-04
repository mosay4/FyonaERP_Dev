import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../subscription/presentation/providers/subscription_providers.dart';
import '../presentation/providers/auth_provider.dart';

/// Verification after payment (owner, 04-12): an account signs up without a
/// code; once a paid subscription is confirmed (electronic payment or an
/// approved receipt) its number is verified ONCE, at the account level, and
/// never again for renewals or between sections.
///
/// The server is the authority: it refuses the paid sections until then
/// (`phone_verification_required`) and says so in the subscription status
/// the app already polls (`account_verification`) — no extra request.
class AccountVerificationState {
  const AccountVerificationState({this.required = false});

  /// Paid, number not verified yet: the system opens after verification.
  final bool required;
}

class AccountVerificationNotifier extends StateNotifier<AccountVerificationState> {
  AccountVerificationNotifier() : super(const AccountVerificationState());

  /// From the subscription status (`account_verification.required`).
  void applyStatus(Map<String, dynamic>? status) {
    final box = status?['account_verification'];
    if (box is! Map) return;
    final required = box['required'] == true;
    if (required != state.required) {
      state = AccountVerificationState(required: required);
    }
  }

  /// The server refused a request with `phone_verification_required`.
  void markRequired() {
    if (!state.required) state = const AccountVerificationState(required: true);
  }

  void markVerified() {
    if (state.required) state = const AccountVerificationState();
  }
}

final StateNotifierProvider<AccountVerificationNotifier, AccountVerificationState>
    accountVerificationProvider =
    StateNotifierProvider<AccountVerificationNotifier, AccountVerificationState>((ref) {
  final notifier = AccountVerificationNotifier();
  ref.listen<AsyncValue<Map<String, dynamic>>>(subscriptionStatusProvider, (_, next) {
    notifier.applyStatus(next.valueOrNull);
  }, fireImmediately: true);
  // Another account on this device starts from its own status.
  ref.listen(authProvider.select((a) => a.isAuthenticated ? a.user?.id : null),
      (previous, next) {
    if (previous != next) notifier.markVerified();
  });
  return notifier;
});

/// Is this server answer the «verify your number first» refusal?
bool isPhoneVerificationRequired(int? status, Object? body) {
  if (status != 403 || body is! Map) return false;
  final detail = body['detail'];
  final code = detail is Map ? detail['code'] : body['message'];
  return code == 'phone_verification_required';
}
