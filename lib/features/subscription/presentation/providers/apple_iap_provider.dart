import 'package:flutter/services.dart' show PlatformException;
import '../../../../core/diagnostics/client_diagnostics.dart';
import '../../../../core/network/api_endpoints.dart';
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/di/providers.dart';
import '../../../auth/di/auth_providers.dart';
import '../../data/apple_iap/apple_store.dart';
import '../../data/payment_methods_cache.dart';
import 'subscription_providers.dart';

/// Development builds show the Apple button even before Apple is ready
/// (disabled, «قيد التفعيل»); store builds never show a disabled pay button.
const bool kPaymentsPreview = bool.fromEnvironment('FYONA_PAYMENTS_PREVIEW') || kDebugMode;

/// FYONA plan → App Store product (must match the server's table).
const applePlanProducts = {
  'personal': 'fyona.personal.yearly',
  'business': 'fyona.business.yearly',
  'premium': 'fyona.super.yearly',
};

enum AppleOutcome { none, activated, pending, cancelled, otherAccount, conflict, expired, nothingToRestore, failed }

@immutable
class AppleIapState {
  final bool supported;
  final bool preview;
  final bool loading;
  final bool serverEnabled;
  final bool storeAvailable;
  final String storefront;
  final Set<String> externalStorefronts;
  final Map<String, AppleProduct> products;
  final bool busy;
  final AppleOutcome outcome;
  final String? message;
  /// This run's check (server + App Store) has finished successfully.
  final bool verified;
  /// Apple could take payments at the last verified check (saved state):
  /// the button shows at once, locked until [ready].
  final bool cachedReady;

  const AppleIapState({
    this.supported = false,
    this.preview = kPaymentsPreview,
    this.loading = false,
    this.serverEnabled = false,
    this.storeAvailable = false,
    this.storefront = '',
    this.externalStorefronts = const {},
    this.products = const {},
    this.busy = false,
    this.outcome = AppleOutcome.none,
    this.message,
    this.verified = false,
    this.cachedReady = false,
  });

  /// Apple can take the payment right now.
  bool get ready => supported && serverEnabled && storeAvailable && products.isNotEmpty;

  /// Show the Apple button (enabled when [ready]; disabled only in dev builds).
  bool get showApple => supported && (ready || preview || (cachedReady && !verified));

  /// Methods other than Apple (Stripe link-out, bank transfer) on THIS device:
  /// always outside iOS; on iOS only in storefronts where Apple allows them.
  bool get externalAllowed => !supported || externalStorefronts.contains(storefront);

  /// Bank transfer / card may be USED now: outside iOS always; on iOS only
  /// once this run confirmed the storefront (a saved one only shows them).
  bool get externalVerified => !supported || (verified && externalAllowed);

  AppleProduct? productFor(String plan) => products[applePlanProducts[plan]];

  AppleIapState copyWith({
    bool? loading, bool? serverEnabled, bool? storeAvailable, String? storefront,
    Set<String>? externalStorefronts, Map<String, AppleProduct>? products, bool? busy,
    AppleOutcome? outcome, String? message, bool clearMessage = false,
    bool? verified, bool? cachedReady,
  }) => AppleIapState(
        supported: supported,
        preview: preview,
        loading: loading ?? this.loading,
        serverEnabled: serverEnabled ?? this.serverEnabled,
        storeAvailable: storeAvailable ?? this.storeAvailable,
        storefront: storefront ?? this.storefront,
        externalStorefronts: externalStorefronts ?? this.externalStorefronts,
        products: products ?? this.products,
        busy: busy ?? this.busy,
        outcome: outcome ?? this.outcome,
        message: clearMessage ? null : (message ?? this.message),
        verified: verified ?? this.verified,
        cachedReady: cachedReady ?? this.cachedReady,
      );
}

final appleStoreProvider = Provider<AppleStore>((ref) => StoreKitAppleStore());

/// Overridable in tests: a store build (false) never shows a disabled button.
final applePaymentsPreviewProvider = Provider<bool>((ref) => kPaymentsPreview);

final appleIapProvider = StateNotifierProvider<AppleIapController, AppleIapState>(
  (ref) => AppleIapController(ref, ref.watch(appleStoreProvider),
      preview: ref.watch(applePaymentsPreviewProvider)),
);

class AppleIapController extends StateNotifier<AppleIapState> {
  AppleIapController(this._ref, this._store, {bool preview = kPaymentsPreview})
      : super(_seed(AppleIapState(supported: _store.supported, preview: preview),
            PaymentMethodsCache.memory)) {
    if (state.supported && PaymentMethodsCache.memory == null) {
      PaymentMethodsCache.read().then((saved) {
        if (mounted && saved != null && !state.verified) state = _seed(state, saved);
      });
    }
  }

  /// The last verified answer, shown before this run's check finishes.
  static AppleIapState _seed(AppleIapState s, PaymentMethodsSnapshot? saved) {
    if (!s.supported || saved == null) return s;
    return s.copyWith(
      serverEnabled: saved.appleEnabled,
      storefront: saved.storefront,
      externalStorefronts: saved.externalStorefronts,
      cachedReady: saved.appleReady,
    );
  }

  final Ref _ref;
  final AppleStore _store;
  StreamSubscription<List<AppleTxn>>? _sub;
  bool _restoring = false;
  bool _restoredAny = false;
  Future<void> _queue = Future.value();

  /// Listens to App Store transactions (purchases, renewals, Ask to Buy,
  /// anything left unfinished) — once per app run, iOS only.
  void attach() {
    if (!state.supported || _sub != null) return;
    _sub = _store.updates.listen((list) {
      for (final t in list) {
        _queue = _queue.then((_) => _handle(t));
      }
    });
  }

  Future<void> load() async {
    if (!state.supported) return;
    attach();
    state = state.copyWith(loading: true);
    try {
      final r = await _ref.read(apiClientProvider).get<dynamic>('/payments/apple/config');
      final data = r.data is Map && r.data['data'] is Map ? r.data['data'] as Map : const {};
      final enabled = data['enabled'] == true;
      final ids = <String>{
        for (final p in (data['products'] as List? ?? const [])) if (p is Map) '${p['product_id']}',
      };
      final external = <String>{
        for (final s in (data['external_purchase_storefronts'] as List? ?? const [])) '$s'.toUpperCase(),
      };
      final available = await _store.available();
      // The storefront is only a hint for the extra methods. StoreKit has no
      // answer for it on some devices (no App Store account yet); that must
      // never stop the plans themselves from loading.
      var storefront = '';
      if (available) {
        try {
          storefront = await _store.storefront();
        } catch (e) {
          unawaited(ClientDiagnostics.record('iap_storefront', _diag(e)));
        }
      }
      final products = available && ids.isNotEmpty ? await _store.products(ids) : const <String, AppleProduct>{};
      if (products.isEmpty) {
        unawaited(ClientDiagnostics.record(
            'iap_empty', 'on=$enabled store=$available ids=${ids.length} sf=$storefront'));
      }
      state = state.copyWith(
        loading: false, serverEnabled: enabled, storeAvailable: available, storefront: storefront,
        externalStorefronts: external, products: products, verified: true);
      state = state.copyWith(cachedReady: state.ready);
      unawaited(PaymentMethodsCache.update((old) => old.copyWith(
            appleEnabled: enabled,
            appleReady: state.ready,
            storefront: storefront,
            externalStorefronts: external,
          )));
    } catch (e) {
      unawaited(ClientDiagnostics.record('iap_load', _diag(e)));
      state = state.copyWith(loading: false);
    }
    if (!state.ready) _report();
  }

  /// Sends the recorded reasons now (they are otherwise sent on next resume).
  void _report() {
    try {
      final dio = _ref.read(apiClientProvider).dio;
      unawaited(Future<void>.delayed(const Duration(milliseconds: 300))
          .then((_) => ClientDiagnostics.flush(dio, ApiEndpoints.pushDiagnostics))
          .catchError((_) {}));
    } catch (_) {}
  }

  /// Error class/code only (no user data) for the diagnostics line.
  static String _diag(Object e) => e is PlatformException ? 'px ${e.code}' : '${e.runtimeType}';

  Future<void> buy(String plan) async {
    final product = applePlanProducts[plan];
    final user = _ref.read(authStateProvider).user;
    if (!state.ready || product == null || user == null || state.busy) return;
    state = state.copyWith(busy: true, outcome: AppleOutcome.none, clearMessage: true);
    try {
      // appAccountToken = the FYONA user id: the server refuses this purchase
      // on any other account.
      await _store.buy(product, accountToken: user.id);
    } catch (e) {
      state = state.copyWith(busy: false, outcome: AppleOutcome.failed);
    }
  }

  Future<void> restore() async {
    if (!state.supported || state.busy) return;
    _restoring = true;
    _restoredAny = false;
    state = state.copyWith(busy: true, outcome: AppleOutcome.none, clearMessage: true);
    try {
      await _store.restore();
      // Restored transactions arrive on the stream; give them a moment.
      await Future<void>.delayed(const Duration(seconds: 3));
      await _queue;
      if (!_restoredAny) state = state.copyWith(outcome: AppleOutcome.nothingToRestore);
    } catch (_) {
      state = state.copyWith(outcome: AppleOutcome.failed);
    } finally {
      _restoring = false;
      state = state.copyWith(busy: false);
    }
  }

  Future<void> _handle(AppleTxn t) async {
    switch (t.status) {
      case AppleTxnStatus.pending:
        state = state.copyWith(busy: false, outcome: AppleOutcome.pending);
        return;
      case AppleTxnStatus.canceled:
        state = state.copyWith(busy: false, outcome: AppleOutcome.cancelled);
        return;
      case AppleTxnStatus.error:
        state = state.copyWith(busy: false, outcome: AppleOutcome.failed, message: t.errorMessage);
        return;
      case AppleTxnStatus.purchased:
      case AppleTxnStatus.restored:
        if (t.status == AppleTxnStatus.restored) _restoredAny = true;
        await _submit(t, restore: t.status == AppleTxnStatus.restored || _restoring);
    }
  }

  Future<void> _submit(AppleTxn t, {required bool restore}) async {
    if (t.jws.isEmpty) {
      state = state.copyWith(busy: false, outcome: AppleOutcome.failed);
      return;
    }
    try {
      final r = await _ref.read(apiClientProvider).post<dynamic>('/payments/apple/transactions',
          data: {'signed_transaction': t.jws, 'source': restore ? 'restore' : 'app'});
      final data = r.data is Map && r.data['data'] is Map ? r.data['data'] as Map : const {};
      final outcome = switch ('${data['status']}') {
        'active' => AppleOutcome.activated,
        'conflict' => AppleOutcome.conflict,
        'expired' || 'revoked' || 'upgraded' => AppleOutcome.expired,
        _ => AppleOutcome.failed,
      };
      // The server has the transaction for good: tell Apple it was delivered.
      await _store.finish(t);
      if (outcome == AppleOutcome.activated) {
        _ref.invalidate(subscriptionStatusProvider);
        unawaited(_ref.read(authStateProvider.notifier).refreshProfile().catchError((_) {}));
      }
      if (!(restore && outcome == AppleOutcome.expired && state.outcome == AppleOutcome.activated)) {
        state = state.copyWith(busy: false, outcome: outcome);
      }
    } on DioException catch (e) {
      final code = e.response?.statusCode ?? 0;
      final detail = e.response?.data is Map ? (e.response!.data as Map)['detail'] : null;
      final msg = detail is Map ? '${detail['message_ar'] ?? ''}' : null;
      if (code == 409) {
        await _store.finish(t); // definitive: it belongs to another FYONA account
        state = state.copyWith(busy: false, outcome: AppleOutcome.otherAccount, message: msg);
      } else if (code >= 400 && code < 500 && code != 401 && code != 408 && code != 429) {
        await _store.finish(t);
        state = state.copyWith(busy: false, outcome: AppleOutcome.failed, message: msg);
      } else {
        // Network / server down: keep it unfinished — StoreKit re-delivers it
        // at the next launch, so the purchase is never lost.
        state = state.copyWith(busy: false, outcome: AppleOutcome.failed);
      }
    } catch (_) {
      state = state.copyWith(busy: false, outcome: AppleOutcome.failed);
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }
}
