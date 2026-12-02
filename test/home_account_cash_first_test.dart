import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/features/personal/data/models/personal_models.dart';
import 'package:fyona_flutter/features/personal/presentation/pages/widgets/home_account_card.dart';

/// Cash is always the first card (right-most in Arabic) in both sections,
/// even when a bank was added before it (owner, 02-12).
void main() {
  for (final distinct in [false, true]) {
    testWidgets('cash first (business: $distinct)', (tester) async {
      await tester.runAsync(() => AppLocalizations.preload('ar'));
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('ar'),
        home: Scaffold(
          body: HomeAccountCard(distinctAccountTypes: distinct, accounts: [
            PersonalBankAccount(id: '1', bankName: 'جيب', balance: 5, currency: 'USD'),
            PersonalBankAccount(id: '2', bankName: 'كاش', balance: 7, currency: 'USD', accountType: 'cash'),
          ]),
        ),
      ));
      await tester.pumpAndSettle();
      // Page 0 (the visible one) is cash: the bank card is not the focused one.
      expect(tester.getCenter(find.byType(PageView)).dx,
          closeTo(tester.getCenter(find.text(cashDisplayName()).first).dx, 40));
    });
  }
}
