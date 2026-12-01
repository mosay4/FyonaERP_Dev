import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/shared/widgets/reset_motion_dialog.dart';

/// The reset of ONE branch shows the same motion as the reset of the whole
/// business account, with the branch's own words (owner, 01-12).
void main() {
  Future<void> pump(WidgetTester tester, Widget dialog) async {
    await tester.runAsync(() => AppLocalizations.preload('ar'));
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('ar'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: Scaffold(body: Center(child: dialog)),
    ));
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('a branch: the same motion, the branch texts', (tester) async {
    await pump(tester, const ResetMotionDialog(titleKey: 'branchResetWorking', hintKey: 'branchResetWorkingHint'));
    final l10n = AppLocalizations.of(tester.element(find.byType(ResetMotionDialog)));
    expect(find.text(l10n.translate('branchResetWorking')), findsOneWidget);
    expect(find.text(l10n.translate('branchResetWorkingHint')), findsOneWidget);
    expect(find.text(l10n.translate('profileResetWorking')), findsNothing);
    // The account cards that the light sweeps away.
    expect(find.byIcon(Icons.account_balance_rounded), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2400));
    expect(find.byIcon(Icons.restart_alt_rounded), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the whole account keeps its own texts', (tester) async {
    await pump(tester, const ResetMotionDialog());
    final l10n = AppLocalizations.of(tester.element(find.byType(ResetMotionDialog)));
    expect(find.text(l10n.translate('profileResetWorking')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
