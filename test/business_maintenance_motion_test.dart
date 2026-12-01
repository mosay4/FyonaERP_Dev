// Business maintenance: stopped keys are detected per section, and the
// maintenance motion opens, plays and closes itself.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/shared/providers/platform_controls_provider.dart';
import 'package:fyona_flutter/shared/widgets/maintenance_motion.dart';

PlatformControls _ctrl(Map<String, dynamic> json) => PlatformControls.fromJson(json);

void main() {
  test('business button and inner feature are detected', () {
    final c = _ctrl({
      'disabled_buttons': {
        'personal': <String>[],
        'business': ['business/sales', 'business/inventory/falcon'],
      },
    });
    expect(isUnderMaintenance(c, kBusinessTileMaintenanceKey['bizSaleInvoice']!), isTrue);
    expect(isUnderMaintenance(c, 'business/inventory/falcon'), isTrue);
    expect(isUnderMaintenance(c, kBusinessTileMaintenanceKey['bizPurchaseInvoice']!), isFalse);
    expect(isUnderMaintenance(c, 'personal/budgets'), isFalse);
  });

  test('whole section and whole app', () {
    final biz = _ctrl({'maintenance': {'business': true}});
    expect(isUnderMaintenance(biz, 'business/sales'), isTrue);
    expect(isUnderMaintenance(biz, 'personal/budgets'), isFalse);
    final all = _ctrl({'maintenance': {'all': true}});
    expect(isUnderMaintenance(all, 'personal/budgets'), isTrue);
    expect(isUnderMaintenance(null, 'business/sales'), isFalse);
  });

  testWidgets('maintenance motion shows and auto-closes', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) => Scaffold(
        body: Center(child: ElevatedButton(
          onPressed: () => showMaintenanceMotion(context, label: 'فاتورة مبيعات'),
          child: const Text('open'),
        )),
      )),
    ));
    await tester.tap(find.text('open'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('فاتورة مبيعات'), findsWidgets);
    expect(find.byType(MaintenanceBadge), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('فاتورة مبيعات'), findsNothing);
  });
}
