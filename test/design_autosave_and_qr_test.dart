import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/features/invoices/data/invoice_design_models.dart';
import 'package:fyona_flutter/features/invoices/presentation/pdf/invoice_pdf.dart';
import 'package:fyona_flutter/features/invoices/presentation/widgets/invoice_qr_scan.dart';
import 'package:fyona_flutter/features/personal/presentation/pages/receipt_design_editor_page.dart';
import 'package:fyona_flutter/features/personal/presentation/providers/receipt_design_models.dart';
import 'package:fyona_flutter/features/personal/presentation/providers/receipt_design_provider.dart';
import 'package:fyona_flutter/shared/widgets/design_exit_guard.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Owner, 02-12: design edits save at once; leaving asks the three choices
/// («بدون حفظ» puts the old design back). The printed QR carries the full
/// invoice number; a receipt on an A4 printer prints on an A4 page.
void main() {
  test('a scanned QR matches the full or the short invoice number', () {
    const full = 'INV-20261203-4DAF502718C45245BA5728D264E50019';
    expect(invoiceNumberFromQr(' $full '), full);
    expect(sameInvoiceNumber(full, full), isTrue);
    expect(sameInvoiceNumber(full, 'INV-4DAF5027'), isTrue);
    expect(sameInvoiceNumber(full, 'INV-99999999'), isFalse);
  });

  test('a receipt for an office printer is an A4 page', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final inv = {'invoice_number': 'INV-1', 'invoice_type': 'sale', 'items': []};
    final pdf = await buildInvoicePdf(inv, InvoiceDesignPreset.defaults('thermal'),
        templateId: 'thermal', isPurchase: false, onSheet: true);
    final text = String.fromCharCodes(pdf);
    expect(RegExp(r'MediaBox\s*\[0 0 595\.2\d* 841\.8').hasMatch(text), isTrue);
  });

  testWidgets('personal receipt design: autosave, then «خروج بدون حفظ» restores', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(() => AppLocalizations.preload('ar'));
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.runAsync(() => container.read(personalReceiptDesignProvider.notifier).load());
    final before = container.read(personalReceiptDesignProvider.notifier).getPreset('debt').showBrandLogo;
    final router = GoRouter(initialLocation: '/e', routes: [
      GoRoute(path: '/', builder: (_, _) => const Text('hub'), routes: [
        GoRoute(path: 'e', builder: (_, _) => const ReceiptDesignEditorPage(section: PersonalReceiptSection.debt)),
      ]),
    ]);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        locale: const Locale('ar'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        routerConfig: router,
      ),
    ));
    await tester.pumpAndSettle();
    final sw = find.descendant(
        of: find.ancestor(of: find.text('إظهار الشعار'), matching: find.byType(Row)).first,
        matching: find.byType(Switch));
    await tester.tap(sw);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    expect(container.read(personalReceiptDesignProvider)['debt']!.showBrandLogo, !before,
        reason: 'saved without pressing save');
    expect(designLeaveGuard, isNotNull);
    await tester.tap(find.byIcon(Icons.arrow_back_ios_new));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('design-exit-dialog')), findsOneWidget);
    await tester.tap(find.byKey(const Key('design-exit-discard')));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    expect(find.text('hub'), findsOneWidget);
    expect(container.read(personalReceiptDesignProvider)['debt']!.showBrandLogo, before);
  });
}
