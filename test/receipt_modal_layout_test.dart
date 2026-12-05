import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/shared/widgets/receipt/receipt_card.dart';
import 'package:fyona_flutter/shared/widgets/receipt/receipt_data.dart';
import 'package:fyona_flutter/shared/widgets/receipt/receipt_modal.dart';

/// Owner 05-12: the receipt needed scrolling to reach Save / Share / PDF,
/// a deposit showed an empty «من», and the reference was a 36-char UUID.
void main() {
  test('reference ids are short and tidy', () {
    expect(shortReference('#TX-a15b8ea2-2ce3-4b45-8826-05598da67359'), 'TX-A15B8EA2');
    expect(shortReference('a15b8ea2-2ce3-4b45-8826-05598da67359'), 'TX-A15B8EA2');
    expect(shortReference('INV-1042'), 'INV-1042');
    expect(shortReference('  '), isNull);
  });

  testWidgets('a long receipt and its actions fit a small phone without scrolling', (t) async {
    t.view.physicalSize = const Size(750, 1334); // iPhone SE
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.runAsync(() => AppLocalizations.preload('ar'));
    await t.pumpWidget(MaterialApp(
      locale: const Locale('ar'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: ReceiptModal(
        data: ReceiptData(
          title: 'إيداع',
          amount: 100,
          currencySymbol: r'$',
          dateTime: '2026/12/05 4:46',
          referenceNumber: '#TX-a15b8ea2-2ce3-4b45-8826-05598da67359',
          senderName: '',
          details: [for (var i = 0; i < 8; i++) ReceiptDetail(label: 'سطر $i', value: 'قيمة $i')],
        ),
      ),
    ));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.byType(Scrollable), findsNothing);
    final screen = Offset.zero & const Size(375, 667);
    for (final icon in [Icons.close_rounded, Icons.save_alt_rounded, Icons.ios_share_rounded, Icons.picture_as_pdf_rounded]) {
      expect(screen.contains(t.getCenter(find.byIcon(icon))), isTrue, reason: '$icon');
    }
    expect(find.byIcon(Icons.arrow_upward), findsNothing); // no empty «من»
    expect(find.text('TX-A15B8EA2'), findsOneWidget);
  });
}
