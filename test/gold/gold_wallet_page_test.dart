// Gold Wallet screens (owner, 05-12 e): off by default, turned on from its
// own page; buying and selling are saved on the device at once; a sale above
// the grams held is refused on screen; an old price is never shown as live.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/gold/data/gold_api.dart';
import 'package:fyona_flutter/features/gold/data/gold_store.dart';
import 'package:fyona_flutter/features/gold/domain/gold_models.dart';
import 'package:fyona_flutter/features/gold/presentation/gold_providers.dart';
import 'package:fyona_flutter/features/gold/presentation/gold_theme.dart';
import 'package:fyona_flutter/features/gold/presentation/gold_wallet_page.dart';
import 'package:fyona_flutter/shared/providers/current_user_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Keys implements GoldKeyStore {
  final m = <String, String>{};
  @override
  Future<String?> read(String id) async => m[id];
  @override
  Future<void> write(String id, String key) async => m[id] = key;
}

class _Api implements GoldApi {
  _Api(this.status);
  final String status;
  int priceCalls = 0;

  @override
  Future<GoldQuote?> price(String currency) async {
    priceCalls++;
    return GoldQuote(
      spotUsdPerOunce: 3113.4611, // 24K (.999) = 100.00 USD/g
      currency: 'USD',
      fx: 1,
      updatedAt: DateTime.now().toUtc().subtract(const Duration(minutes: 20)),
      status: status,
      sources: const ['test'],
      changePct24h: .5,
    );
  }

  @override
  Future<Map<String, Object?>> history(String range, String currency) async => {
        'points': [
          for (var i = 0; i < 30; i++) [DateTime.utc(2026, 11, i + 1).millisecondsSinceEpoch, 3000.0 + i * 4],
        ],
      };

  @override
  Future<Map<String, Object?>> analysis() async => const {};

  @override
  Future<Map<String, Object?>> events({String? since}) async => const {'events': []};

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  setUpAll(() => GoldSfx.muted = true);

  late Directory root;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('fyona-gold-ui-');
  });
  tearDown(() => root.delete(recursive: true));

  Future<void> open(WidgetTester tester, _Api api) async {
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final keys = _Keys();
    await tester.pumpWidget(ProviderScope(
      overrides: [
        currentUserIdProvider.overrideWithValue('user-gold'),
        goldStoreRootProvider.overrideWithValue(() async => root),
        goldKeysProvider.overrideWithValue(keys),
        goldApiProvider.overrideWithValue(api),
      ],
      child: const MaterialApp(locale: Locale('en'), home: GoldWalletPage()),
    ));
  }

  Future<void> until(WidgetTester tester, Finder f) async {
    for (var i = 0; i < 120; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 30));
      if (f.evaluate().isNotEmpty) return;
    }
    expect(f, findsWidgets);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  }

  testWidgets('off by default: the page offers to turn it on, then shows the wallet', (tester) async {
    final api = _Api('live');
    await open(tester, api);
    await until(tester, find.byKey(const Key('gold-enable')));
    expect(find.text('Add gold'), findsNothing);
    expect(api.priceCalls, 0, reason: 'nothing is fetched while the feature is off');

    await tester.tap(find.byKey(const Key('gold-enable')));
    await until(tester, find.text('Add gold'));
    await until(tester, find.textContaining('100.00 USD'));
    expect(find.text('Live'), findsOneWidget);
    final sp = await SharedPreferences.getInstance();
    expect(sp.getBool('gold_wallet_enabled_v1_user-gold'), isTrue);
    await close(tester);
  });

  testWidgets('buy then an oversized sale is refused; the wallet value follows', (tester) async {
    SharedPreferences.setMockInitialValues({'gold_wallet_enabled_v1_user-gold': true});
    await open(tester, _Api('live'));
    await until(tester, find.textContaining('100.00 USD'));

    await tester.tap(find.text('Add gold'));
    await until(tester, find.byKey(const Key('gold-grams')));
    await tester.pump(const Duration(milliseconds: 600)); // sheet finished sliding in
    await tester.enterText(find.byKey(const Key('gold-grams')), '10');
    await tester.enterText(find.byKey(const Key('gold-price')), '90');
    await tester.tap(find.byKey(const Key('gold-save')));
    await until(tester, find.text('10 g'));
    // 10 g × 100 = 1,000 USD now; cost 900 → +100.
    expect(find.text('1,000.00 USD'), findsOneWidget);
    expect(find.text('900.00 USD'), findsOneWidget, reason: 'gold cost, making kept apart');
    expect(find.textContaining('+100.00 USD'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 600)); // sheet closed
    await tester.tap(find.text('Sell'));
    await until(tester, find.byKey(const Key('gold-grams')));
    await tester.pump(const Duration(milliseconds: 600)); // sheet finished sliding in
    await tester.enterText(find.byKey(const Key('gold-grams')), '15');
    await tester.tap(find.byKey(const Key('gold-save')));
    await until(tester, find.textContaining('More than you hold'));
    expect(find.byKey(const Key('gold-save')), findsOneWidget, reason: 'the sheet stays open');
    await close(tester);
  });

  testWidgets('a delayed price is labelled, never shown as live', (tester) async {
    SharedPreferences.setMockInitialValues({'gold_wallet_enabled_v1_user-gold': true});
    await open(tester, _Api('delayed'));
    await until(tester, find.text('Delayed'));
    expect(find.text('Live'), findsNothing);
    expect(find.text('20 min ago'), findsOneWidget);
    await close(tester);
  });
}
