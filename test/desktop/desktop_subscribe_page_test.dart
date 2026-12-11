// «تفعيل الاشتراك» on the computer: the glass page lays out with the real
// theme and lists the admin's bank-transfer accounts with their logos.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/theme/app_theme.dart';
import 'package:fyona_flutter/features/subscription/data/payment_methods_config.dart';
import 'package:fyona_flutter/features/subscription/presentation/pages/desktop_subscribe_page.dart';

void main() {
  testWidgets('subscribe page shows the transfer accounts', (tester) async {
    await tester.runAsync(() => AppLocalizations.preload('ar'));
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const DesktopSubscribePage(
            plan: {
              'price': 120,
              'currency': 'USD',
              'duration_days': 365,
              'name_ar': 'اشتراك التاجر',
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);
    expect(find.text('تفعيل اشتراك التاجر'), findsOneWidget);
    expect(find.text('تحويل بنكي'), findsWidgets);
    // Like the phone: countries closed until tapped.
    expect(find.text('بنك القطيبي'), findsNothing);
    await tester.tap(find.textContaining('اليمن'));
    await tester.pumpAndSettle();
    // Yemen: the four methods, details closed.
    expect(find.text('بنك القطيبي'), findsOneWidget);
    final q = PaymentMethodsConfig.builtIn('qutaibi').number;
    final k = PaymentMethodsConfig.builtIn('kuraimi');
    expect(find.text(q), findsNothing);
    // One method opens alone…
    await tester.tap(find.text('بنك القطيبي'));
    await tester.pumpAndSettle();
    expect(find.text(q), findsOneWidget);
    expect(find.byType(Image), findsWidgets);
    // …and opening another closes it.
    await tester.tap(find.text(k.title));
    await tester.pumpAndSettle();
    expect(find.text(q), findsNothing);
    expect(find.text(k.number), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
