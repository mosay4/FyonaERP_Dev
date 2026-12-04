import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/features/dashboard/presentation/pages/widgets/business_bottom_nav.dart';
import 'package:fyona_flutter/features/personal/presentation/providers/merchant_unread_provider.dart';

/// Owner, 04-12: fast repeated taps between the bottom tabs, then Home,
/// closed the app (pages stacked up until Android killed it). A tab now
/// replaces the page, so nothing piles up however fast the taps come.
void main() {
  Future<GoRouter> pump(WidgetTester tester) async {
    await tester.runAsync(() => AppLocalizations.preload('ar'));
    final container = ProviderContainer(overrides: [
      debtUnreadProvider('merchant').overrideWith((ref) => Stream.value(0)),
    ]);
    addTearDown(container.dispose);
    Widget page(String name) => Scaffold(body: Center(child: Text(name)));
    final router = GoRouter(initialLocation: '/dashboard', routes: [
      ShellRoute(
        builder: (_, _, child) => Scaffold(
          body: child,
          bottomNavigationBar: const BusinessBottomNav(),
        ),
        routes: [
          GoRoute(path: '/dashboard', builder: (_, _) => page('HOME')),
          GoRoute(path: '/banks', builder: (_, _) => page('BANKS')),
          GoRoute(path: '/debts', builder: (_, _) => page('DEBTS')),
          GoRoute(path: '/reports', builder: (_, _) => page('REPORTS')),
        ],
      ),
    ]);
    addTearDown(router.dispose);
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
    return router;
  }

  testWidgets('30 fast taps across the tabs, then Home: one page, nothing stacked',
      (tester) async {
    final router = await pump(tester);
    const icons = [
      Icons.monetization_on_outlined, // debts
      Icons.assessment_outlined, // reports
      Icons.account_balance_outlined, // banks
    ];
    for (var i = 0; i < 30; i++) {
      await tester.tap(find.byIcon(icons[i % icons.length]));
      await tester.pump(const Duration(milliseconds: 15));
    }
    await tester.pumpAndSettle();
    expect(router.canPop(), isFalse, reason: 'tabs replace, never stack');

    await tester.tap(find.byIcon(Icons.home_rounded));
    await tester.pumpAndSettle();
    expect(find.text('HOME'), findsOneWidget);
    expect(router.canPop(), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('tapping the open tab again does not reopen it', (tester) async {
    final router = await pump(tester);
    await tester.tap(find.byIcon(Icons.assessment_outlined));
    await tester.pumpAndSettle();
    for (var i = 0; i < 10; i++) {
      await tester.tap(find.byIcon(Icons.assessment_outlined));
      await tester.pump(const Duration(milliseconds: 10));
    }
    await tester.pumpAndSettle();
    expect(find.text('REPORTS'), findsOneWidget);
    expect(router.canPop(), isFalse);
  });
}
