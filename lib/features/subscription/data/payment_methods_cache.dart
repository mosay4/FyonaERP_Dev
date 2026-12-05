import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// The payment methods this device last VERIFIED (owner 05-12): our server's
/// answer plus, on iPhone, the App Store storefront and products. The
/// subscription screen shows its method buttons from it at once, refreshes
/// in the background, and keeps every method locked until this run's
/// check confirms it. Only facts, no keys, prices or account data.
class PaymentMethodsSnapshot {
  const PaymentMethodsSnapshot({
    this.appleEnabled = false,
    this.appleReady = false,
    this.storefront = '',
    this.externalStorefronts = const {},
    this.stripeEnabled = false,
  });

  final bool appleEnabled;
  final bool appleReady;
  final String storefront;
  final Set<String> externalStorefronts;
  final bool stripeEnabled;

  PaymentMethodsSnapshot copyWith({
    bool? appleEnabled,
    bool? appleReady,
    String? storefront,
    Set<String>? externalStorefronts,
    bool? stripeEnabled,
  }) => PaymentMethodsSnapshot(
    appleEnabled: appleEnabled ?? this.appleEnabled,
    appleReady: appleReady ?? this.appleReady,
    storefront: storefront ?? this.storefront,
    externalStorefronts: externalStorefronts ?? this.externalStorefronts,
    stripeEnabled: stripeEnabled ?? this.stripeEnabled,
  );

  Map<String, dynamic> toJson() => {
    'apple_enabled': appleEnabled,
    'apple_ready': appleReady,
    'storefront': storefront,
    'external': externalStorefronts.toList(),
    'stripe_enabled': stripeEnabled,
  };

  static PaymentMethodsSnapshot fromJson(Map m) => PaymentMethodsSnapshot(
    appleEnabled: m['apple_enabled'] == true,
    appleReady: m['apple_ready'] == true,
    storefront: '${m['storefront'] ?? ''}'.toUpperCase(),
    externalStorefronts: {
      for (final s in (m['external'] as List? ?? const [])) '$s'.toUpperCase(),
    },
    stripeEnabled: m['stripe_enabled'] == true,
  );
}

class PaymentMethodsCache {
  static const _key = 'fyona.payment_methods.v1';

  /// The last value read or written in this run (instant on reopen).
  static PaymentMethodsSnapshot? memory;

  static Future<PaymentMethodsSnapshot?> read() async {
    if (memory != null) return memory;
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_key);
      if (raw == null) return null;
      return memory = PaymentMethodsSnapshot.fromJson(jsonDecode(raw) as Map);
    } catch (_) {
      return null;
    }
  }

  static Future<void> update(
    PaymentMethodsSnapshot Function(PaymentMethodsSnapshot old) change,
  ) async {
    final next = change(await read() ?? const PaymentMethodsSnapshot());
    memory = next;
    try {
      await (await SharedPreferences.getInstance()).setString(_key, jsonEncode(next.toJson()));
    } catch (_) {}
  }
}
