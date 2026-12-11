// Computer + barcode scanner (owner 11-12): on the sale invoice a scan adds
// the product line straight away — no picker, no window.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/desktop/desk_barcode.dart';
import 'package:fyona_flutter/core/desktop/desktop_edition.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/sales/data/sales_api.dart';
import 'package:fyona_flutter/features/sales/presentation/providers/sale_providers.dart';
import 'package:fyona_flutter/features/sales/presentation/widgets/sale_items_section.dart';

class _Sales extends SalesApi {
  _Sales() : super(ApiClient(dio: Dio()));
  final asked = <String>[];
  @override
  Future<Map<String, dynamic>> resolveBarcode(String code) async {
    asked.add(code);
    return {
      'product': {'id': 'p1', 'name': 'عصير مانجو', 'stock': 10},
      'unit': {'id': 'u1', 'name': 'قطعة', 'factor': 1},
      'suggested_quantity': 1,
      'suggested_price': 3,
    };
  }
}

void main() {
  setUp(() {
    DesktopEdition.debugOverride = true;
    DeskBarcode.resetAll();
    DeskBarcode.maxGap = const Duration(milliseconds: 300);
  });
  tearDown(() {
    DesktopEdition.debugOverride = null;
    DeskBarcode.maxGap = DeskBarcode.defaultMaxGap;
  });

  testWidgets('a scan on the sale invoice adds the product', (tester) async {
    await tester.runAsync(() => AppLocalizations.preload('ar'));
    final api = _Sales();
    final container = ProviderContainer(
      overrides: [salesApiProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const Scaffold(
            body: SingleChildScrollView(child: SaleItemsSection()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final ch in '12345678'.split('')) {
      final key = LogicalKeyboardKey(0x00000000030 + int.parse(ch));
      await tester.sendKeyDownEvent(key, character: ch);
      await tester.sendKeyUpEvent(key);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 200));
    expect(api.asked, ['12345678']);
    final items = container.read(saleDraftProvider).items;
    expect(items.length, 1);
    expect(items.single.productId, 'p1');
    await tester.pump(const Duration(seconds: 1));
  });
}
