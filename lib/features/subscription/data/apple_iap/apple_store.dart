import '../../../../core/diagnostics/client_diagnostics.dart';
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';

/// A product as the App Store sells it in THIS user's storefront: the price
/// shown is Apple's own localized price (never computed by FYONA).
@immutable
class AppleProduct {
  final String id;
  final String price;
  final double rawPrice;
  final String currencyCode;
  const AppleProduct({required this.id, required this.price, required this.rawPrice, required this.currencyCode});
}

enum AppleTxnStatus { purchased, restored, pending, canceled, error }

@immutable
class AppleTxn {
  final String productId;
  final AppleTxnStatus status;

  /// StoreKit 2 jwsRepresentation (verified by the FYONA server).
  final String jws;
  final Object? handle;
  final String? errorMessage;
  const AppleTxn({required this.productId, required this.status, required this.jws, this.handle, this.errorMessage});
}

/// The App Store, behind an interface so the payment logic is testable
/// without a device (StoreKit Testing / Sandbox run the real one).
abstract class AppleStore {
  bool get supported;
  Future<bool> available();

  /// App Store storefront country (ISO 3166-1 alpha-3) — Apple's own answer,
  /// never guessed from IP or currency.
  Future<String> storefront();
  Future<Map<String, AppleProduct>> products(Set<String> ids);
  Stream<List<AppleTxn>> get updates;
  Future<void> buy(String productId, {required String accountToken});
  Future<void> restore();
  Future<void> finish(AppleTxn txn);
}

class StoreKitAppleStore implements AppleStore {
  static bool _registered = false;
  final Map<String, ProductDetails> _details = {};

  StoreKitAppleStore() {
    if (supported && !_registered) {
      InAppPurchaseStoreKitPlatform.registerPlatform();
      _registered = true;
    }
  }

  InAppPurchasePlatform get _p => InAppPurchasePlatform.instance;

  @override
  bool get supported => !kIsWeb && Platform.isIOS;

  @override
  Future<bool> available() async => supported && await _p.isAvailable();

  @override
  Future<String> storefront() async =>
      supported ? (await (_p as InAppPurchaseStoreKitPlatform).countryCode()).toUpperCase() : '';

  @override
  Future<Map<String, AppleProduct>> products(Set<String> ids) async {
    if (!supported) return const {};
    final r = await _p.queryProductDetails(ids);
    if (r.productDetails.length < ids.length) {
      // What the App Store answered (counts and its error code only).
      unawaited(ClientDiagnostics.record('iap_products',
          'found=${r.productDetails.length} missing=${r.notFoundIDs.length} err=${r.error?.code ?? '-'} ${r.error?.message ?? ''}'));
    }
    final out = <String, AppleProduct>{};
    for (final d in r.productDetails) {
      _details[d.id] = d;
      out[d.id] = AppleProduct(id: d.id, price: d.price, rawPrice: d.rawPrice, currencyCode: d.currencyCode);
    }
    return out;
  }

  @override
  Stream<List<AppleTxn>> get updates => supported
      ? _p.purchaseStream.map((list) => [
            for (final p in list)
              AppleTxn(
                productId: p.productID,
                status: switch (p.status) {
                  PurchaseStatus.purchased => AppleTxnStatus.purchased,
                  PurchaseStatus.restored => AppleTxnStatus.restored,
                  PurchaseStatus.pending => AppleTxnStatus.pending,
                  PurchaseStatus.canceled => AppleTxnStatus.canceled,
                  PurchaseStatus.error => AppleTxnStatus.error,
                },
                jws: p.verificationData.serverVerificationData,
                handle: p,
                errorMessage: p.error?.message,
              ),
          ])
      : const Stream.empty();

  @override
  Future<void> buy(String productId, {required String accountToken}) async {
    final d = _details[productId] ?? (await _p.queryProductDetails({productId})).productDetails.firstOrNull;
    if (d == null) throw StateError('product_unavailable');
    await _p.buyNonConsumable(purchaseParam: PurchaseParam(productDetails: d, applicationUserName: accountToken));
  }

  @override
  Future<void> restore() => _p.restorePurchases();

  @override
  Future<void> finish(AppleTxn txn) async {
    final h = txn.handle;
    if (h is PurchaseDetails && h.purchaseID != null) await _p.completePurchase(h);
  }
}
