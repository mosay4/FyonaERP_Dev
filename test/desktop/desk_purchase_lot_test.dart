// Computer + barcode scanner (owner 11-12): a GS1 label on a purchase keeps
// its batch and expiry on the line, and another batch is another line.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/desktop/desk_barcode.dart';
import 'package:fyona_flutter/core/desktop/desktop_edition.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/purchases/data/purchase_api.dart';
import 'package:fyona_flutter/features/purchases/presentation/providers/purchase_providers.dart';
import 'package:fyona_flutter/features/purchases/presentation/widgets/purchase_items_section.dart';

class _Purchases extends PurchaseApi {
  _Purchases() : super(ApiClient(dio: Dio()));
  final asked = <String>{};
  @override
  Future<Map<String, dynamic>> resolveBarcode(String code) async {
    asked.add(code);
    return {
      'product': {'id': 'p1', 'name': 'حليب', 'cost': 3},
      'unit': {'id': 'u1', 'name': 'قطعة', 'factor': 1},
    };
  }
}

void main() {
  var now = 0;
  setUp(() {
    DesktopEdition.debugOverride = true;
    DeskBarcode.resetAll();
    DeskBarcode.clockMs = () => now += 1000;
  });
  tearDown(() {
    DesktopEdition.debugOverride = null;
    DeskBarcode.clockMs = DeskBarcode.realMs;
  });

  testWidgets('batch and expiry stay with the purchase line', (tester) async {
    await tester.runAsync(() => AppLocalizations.preload('ar'));
    final api = _Purchases();
    final c = ProviderContainer(
      overrides: [purchaseApiProvider.overrideWithValue(api)],
    );
    addTearDown(c.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const Scaffold(
            body: SingleChildScrollView(child: PurchaseItemsSection()),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    Future<void> scan(String code) async {
      expect(DeskBarcode.submit(code, source: 'COM3'), isTrue);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    const a = ']C101062810000000141727123110AB7\x1D21S1';
    await scan(a);
    await scan(a);
    await scan(']C101062810000000141728063010CD8');
    await scan('6281000000014');
    expect(api.asked, {'6281000000014'});
    final lines = [
      for (final i in c.read(purchaseDraftProvider).items)
        (i.lotNumber, i.expiryDate, i.quantity),
    ];
    expect(lines, [
      ('AB7', DateTime(2027, 12, 31), 2.0),
      ('CD8', DateTime(2028, 6, 30), 1.0),
      (null, null, 1.0),
    ]);
    expect(find.textContaining('AB7'), findsWidgets);

    // The separator was not sent: nothing is guessed, the merchant is told.
    await scan('010628100000001410XY17271231');
    expect(c.read(purchaseDraftProvider).items.last.quantity, 2);
    expect(find.text(AppLocalizations.t('deskLotCheck')), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
  });
}
