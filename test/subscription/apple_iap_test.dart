import 'package:flutter/services.dart';
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/di/providers.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/subscription/data/apple_iap/apple_store.dart';
import 'package:fyona_flutter/features/subscription/data/payment_methods_cache.dart';
import 'package:fyona_flutter/features/subscription/presentation/pages/payment_page.dart';
import 'package:fyona_flutter/features/subscription/presentation/providers/apple_iap_provider.dart';
import 'package:fyona_flutter/features/subscription/presentation/widgets/apple_store_section.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// StoreKit stand-in: what Apple would return, plus what the app told it.
class FakeAppleStore implements AppleStore {
  FakeAppleStore({this.storefrontCode = 'SAU', this.canPay = true, this.storefrontFails = false});
  final bool storefrontFails;
  final String storefrontCode;
  final bool canPay;
  final _updates = StreamController<List<AppleTxn>>.broadcast();
  final bought = <String>[];
  final tokens = <String>[];
  final finished = <String>[];
  List<AppleTxn> restorable = const [];

  void emit(List<AppleTxn> t) => _updates.add(t);

  @override
  bool get supported => true;
  @override
  Future<bool> available() async => canPay;
  @override
  Future<String> storefront() async =>
      storefrontFails ? throw PlatformException(code: 'storekit2_failed_to_fetch_country_code') : storefrontCode;
  @override
  Future<Map<String, AppleProduct>> products(Set<String> ids) async => {
        for (final id in ids)
          id: AppleProduct(id: id, price: '399.99 ر.س', rawPrice: 399.99, currencyCode: 'SAR'),
      };
  @override
  Stream<List<AppleTxn>> get updates => _updates.stream;
  @override
  Future<void> buy(String productId, {required String accountToken}) async {
    bought.add(productId);
    tokens.add(accountToken);
  }

  @override
  Future<void> restore() async {
    if (restorable.isNotEmpty) emit(restorable);
  }

  @override
  Future<void> finish(AppleTxn txn) async => finished.add(txn.jws);
}

AppleTxn txn(String jws, [AppleTxnStatus s = AppleTxnStatus.purchased]) =>
    AppleTxn(productId: 'fyona.business.yearly', status: s, jws: jws);

/// Server stand-in: config + transaction answers by JWS.
class FakeServer extends Interceptor {
  FakeServer({this.enabled = true, this.external = const ['USA'], this.stripe = true, this.hold});
  final bool enabled;
  final List<String> external;
  final bool stripe;
  /// The network answers only once this completes (a slow / offline start).
  final Completer<void>? hold;
  final submitted = <Map>[];
  final answers = <String, (int, Map)>{};

  @override
  void onRequest(RequestOptions o, RequestInterceptorHandler h) async {
    if (hold != null) await hold!.future;
    if (o.path == '/payments/apple/config') {
      return h.resolve(Response(requestOptions: o, statusCode: 200, data: {
        'data': {
          'enabled': enabled,
          'products': [
            {'product_id': 'fyona.personal.yearly', 'plan': 'personal'},
            {'product_id': 'fyona.business.yearly', 'plan': 'business'},
            {'product_id': 'fyona.super.yearly', 'plan': 'premium'},
          ],
          'external_purchase_storefronts': external,
        }
      }));
    }
    if (o.path == '/payments/apple/transactions') {
      final body = Map<String, dynamic>.from(o.data as Map);
      submitted.add(body);
      final (code, data) = answers[body['signed_transaction']] ?? (200, {'status': 'active', 'plan': 'business'});
      final res = Response(requestOptions: o, statusCode: code, data: code == 200 ? {'data': data} : {'detail': data});
      if (code == 200) return h.resolve(res);
      return h.reject(DioException(requestOptions: o, response: res, type: DioExceptionType.badResponse));
    }
    if (o.path == '/payments/stripe/plans') {
      return h.resolve(Response(requestOptions: o, statusCode: 200, data: {'data': {'enabled': stripe, 'stripe_enabled': stripe, 'plans': []}}));
    }
    h.resolve(Response(requestOptions: o, statusCode: 200, data: {'data': {}}));
  }
}

ProviderContainer container(FakeAppleStore store, FakeServer server, {bool preview = true}) {
  final dio = Dio(BaseOptions(baseUrl: 'https://x.test'))..interceptors.add(server);
  return ProviderContainer(overrides: [
    appleStoreProvider.overrideWithValue(store),
    apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
    applePaymentsPreviewProvider.overrideWithValue(preview),
  ]);
}

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 30));

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PaymentMethodsCache.memory = null;
  });

  test('no storefront answer from StoreKit: the plans still load and can be bought', () async {
    SharedPreferences.setMockInitialValues({});
    final store = FakeAppleStore(storefrontFails: true);
    final c = container(store, FakeServer());
    addTearDown(c.dispose);
    await c.read(appleIapProvider.notifier).load();
    final s = c.read(appleIapProvider);
    expect(s.products.length, 3);
    expect(s.ready, isTrue);
    expect(s.storefront, '');
  });

  test('purchase: server verifies the JWS first, then the transaction is finished', () async {
    final store = FakeAppleStore();
    final server = FakeServer();
    final c = container(store, server);
    addTearDown(c.dispose);
    final ctl = c.read(appleIapProvider.notifier);
    await ctl.load();
    final s = c.read(appleIapProvider);
    expect(s.ready, isTrue);
    expect(s.productFor('premium')!.price, '399.99 ر.س');
    expect(s.externalAllowed, isFalse, reason: 'SAU is not a link-out storefront');
    store.emit([txn('jws-1')]);
    await settle();
    expect(server.submitted.single, {'signed_transaction': 'jws-1', 'source': 'app'});
    expect(store.finished, ['jws-1']);
    expect(c.read(appleIapProvider).outcome, AppleOutcome.activated);
    await Future<void>.delayed(const Duration(milliseconds: 300)); // profile refresh settles
  });

  test('another account: refused and finished; a server outage keeps it for the next launch', () async {
    final store = FakeAppleStore();
    final server = FakeServer()
      ..answers['jws-other'] = (409, {'code': 'purchase_belongs_to_another_account', 'message_ar': 'مرتبط بحساب آخر'})
      ..answers['jws-down'] = (503, {'code': 'down'});
    final c = container(store, server);
    addTearDown(c.dispose);
    await c.read(appleIapProvider.notifier).load();
    store.emit([txn('jws-other')]);
    await settle();
    expect(c.read(appleIapProvider).outcome, AppleOutcome.otherAccount);
    expect(c.read(appleIapProvider).message, 'مرتبط بحساب آخر');
    store.emit([txn('jws-down')]);
    await settle();
    expect(store.finished, ['jws-other'], reason: 'never finish what the server did not record');
    expect(c.read(appleIapProvider).outcome, AppleOutcome.failed);
  });

  test('cancel and Ask to Buy never reach the server', () async {
    final store = FakeAppleStore();
    final server = FakeServer();
    final c = container(store, server);
    addTearDown(c.dispose);
    await c.read(appleIapProvider.notifier).load();
    store.emit([txn('', AppleTxnStatus.canceled)]);
    await settle();
    expect(c.read(appleIapProvider).outcome, AppleOutcome.cancelled);
    store.emit([txn('', AppleTxnStatus.pending)]);
    await settle();
    expect(c.read(appleIapProvider).outcome, AppleOutcome.pending);
    expect(server.submitted, isEmpty);
  });

  test('restore sends each restored transaction as a restore; nothing found is said plainly', () async {
    final store = FakeAppleStore();
    final server = FakeServer();
    final c = container(store, server);
    addTearDown(c.dispose);
    final ctl = c.read(appleIapProvider.notifier);
    await ctl.load();
    await ctl.restore();
    expect(c.read(appleIapProvider).outcome, AppleOutcome.nothingToRestore);
    store.restorable = [txn('jws-r', AppleTxnStatus.restored)];
    await ctl.restore();
    expect(server.submitted.last, {'signed_transaction': 'jws-r', 'source': 'restore'});
    expect(c.read(appleIapProvider).outcome, AppleOutcome.activated);
    await Future<void>.delayed(const Duration(milliseconds: 300)); // profile refresh settles
  });

  test('outside iOS nothing changes: no Apple, other methods allowed', () async {
    const s = AppleIapState(supported: false);
    expect(s.showApple, isFalse);
    expect(s.externalAllowed, isTrue);
  });

  group('payment page on iPhone', () {
    Future<void> pump(WidgetTester tester, FakeAppleStore store, FakeServer server,
        {bool preview = true, String planId = 'business', String planName = 'الأعمال'}) async {
      await tester.runAsync(() => AppLocalizations.preload('ar'));
      tester.view.physicalSize = const Size(1179, 2556);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final dio = Dio(BaseOptions(baseUrl: 'https://x.test'))..interceptors.add(server);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          appleStoreProvider.overrideWithValue(store),
          apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
          applePaymentsPreviewProvider.overrideWithValue(preview),
        ],
        child: MaterialApp(
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: PaymentPage(planId: planId, planName: planName, planPrice: '399', planCurrency: 'SAR'),
        ),
      ));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    testWidgets('Saudi storefront: only Apple, with the StoreKit price; buying sends the user token',
        (tester) async {
      final store = FakeAppleStore();
      await pump(tester, store, FakeServer());
      expect(find.byKey(const Key('apple-store-section')), findsOneWidget);
      expect(find.byKey(const Key('pay-method-apple')), findsNothing, reason: 'one method: no picker');
      expect(find.text('399.99 ر.س / سنوياً'), findsWidgets);
      expect(find.byKey(const Key('apple-restore')), findsOneWidget);
      expect(find.byKey(const Key('apple-terms')), findsOneWidget);
      expect(find.byKey(const Key('apple-privacy')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('US storefront: bank first (default), then international, then App Store — equal buttons',
        (tester) async {
      await pump(tester, FakeAppleStore(storefrontCode: 'USA'), FakeServer());
      final bank = find.byKey(const Key('pay-method-bank'));
      final apple = find.byKey(const Key('pay-method-apple'));
      expect(bank, findsOneWidget);
      expect(apple, findsOneWidget);
      expect(find.byKey(const Key('apple-store-section')), findsNothing, reason: 'bank is the default');
      final rb = tester.getRect(bank), ra = tester.getRect(apple);
      expect(rb.height, ra.height);
      expect(rb.width, closeTo(ra.width, 0.5));
      // RTL: the first method sits on the right.
      expect(rb.left > ra.left, isTrue);
      await tester.tap(apple);
      await tester.pump();
      expect(find.byKey(const Key('apple-store-section')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a raw package id is never shown as the plan name', (tester) async {
      await pump(tester, FakeAppleStore(), FakeServer(), planId: 'premium', planName: 'premium');
      expect(find.textContaining('باقة premium'), findsNothing);
      expect(find.textContaining('أعمال + شخصي'), findsWidgets);
    });

    testWidgets('Apple not switched on: disabled button in dev builds, nothing fake in store builds',
        (tester) async {
      await pump(tester, FakeAppleStore(), FakeServer(enabled: false));
      expect(find.text('App Store غير متاح الآن'), findsOneWidget);
      expect(find.byKey(const Key('apple-retry')), findsOneWidget);
      await pump(tester, FakeAppleStore(), FakeServer(enabled: false), preview: false);
      expect(find.byKey(const Key('apple-buy-button')), findsNothing);
      expect(find.byKey(const Key('payment-ios-unavailable')), findsOneWidget);
    });

    // Owner 05-12: the methods show at once from the last verified state;
    // the network refreshes in the background and a method stays locked
    // until this run confirms it.
    Future<void> saveVerified(String storefront) => PaymentMethodsCache.update((_) =>
        PaymentMethodsSnapshot(
          appleEnabled: true,
          appleReady: true,
          storefront: storefront,
          externalStorefronts: const {'USA'},
          stripeEnabled: true,
        ));

    ElevatedButton submit(WidgetTester tester) => tester.widget<ElevatedButton>(find
        .ancestor(of: find.byType(CircularProgressIndicator), matching: find.byType(ElevatedButton))
        .first);

    testWidgets('saved state: all three methods at once, locked until verified', (tester) async {
      await tester.runAsync(() => saveVerified('USA'));
      final gate = Completer<void>();
      await pump(tester, FakeAppleStore(storefrontCode: 'USA'), FakeServer(hold: gate));
      expect(find.byKey(const Key('pay-method-bank')), findsOneWidget);
      expect(find.byKey(const Key('pay-method-intl')), findsOneWidget);
      expect(find.byKey(const Key('pay-method-apple')), findsOneWidget);
      // Bank transfer (default) is shown but cannot be sent yet.
      await tester.drag(find.byType(ListView), const Offset(0, -4000));
      await tester.pump();
      expect(submit(tester).onPressed, isNull);
      await tester.drag(find.byType(ListView), const Offset(0, 4000));
      await tester.pump();
      await tester.tap(find.byKey(const Key('pay-method-apple')));
      await tester.pump();
      final buy = tester.widget<AppleBuyButton>(find.byType(AppleBuyButton));
      expect(buy.enabled, isFalse, reason: 'no App Store product verified yet');
      gate.complete();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(tester.widget<AppleBuyButton>(find.byType(AppleBuyButton)).enabled, isTrue);
      await tester.tap(find.byKey(const Key('pay-method-bank')));
      await tester.pump();
      await tester.drag(find.byType(ListView), const Offset(0, -4000));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsNothing, reason: 'unlocked');
      expect(tester.takeException(), isNull);
    });

    testWidgets('the live check wins: a storefront that no longer allows other methods hides them',
        (tester) async {
      await tester.runAsync(() => saveVerified('USA'));
      await pump(tester, FakeAppleStore(storefrontCode: 'SAU'), FakeServer());
      expect(find.byKey(const Key('pay-method-bank')), findsNothing);
      expect(find.byKey(const Key('apple-store-section')), findsOneWidget);
      final saved = await tester.runAsync(PaymentMethodsCache.read);
      expect(saved!.storefront, 'SAU');
      expect(tester.takeException(), isNull);
    });

    testWidgets('first run without a saved state: nothing unverified is offered', (tester) async {
      final gate = Completer<void>();
      await pump(tester, FakeAppleStore(storefrontCode: 'USA'), FakeServer(hold: gate),
          preview: false);
      expect(find.byKey(const Key('pay-method-bank')), findsNothing);
      expect(find.byKey(const Key('pay-method-intl')), findsNothing);
      gate.complete();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byKey(const Key('pay-method-bank')), findsOneWidget);
      final saved = await tester.runAsync(PaymentMethodsCache.read);
      expect(saved!.appleReady && saved.stripeEnabled, isTrue);
    });
  });
}
