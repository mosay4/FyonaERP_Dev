// iPhone «pages on top of each other» (owner 05-12): transparent pages slid
// over each other with the Cupertino transition and the lower one showed
// through. Each page now paints the theme background under itself on iOS,
// and on Android too (owner 06-12: a bank card opened from the home screen
// showed both pages); each platform keeps its own animation. Tab switches
// stay instant.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/router/app_router.dart' show tabRootPage;
import 'package:fyona_flutter/core/theme/app_theme.dart';
import 'package:fyona_flutter/core/theme/opaque_page_transitions.dart';
import 'package:go_router/go_router.dart';

class _GlassPage extends StatelessWidget {
  const _GlassPage(this.label);
  final String label;
  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.transparent, // like most FYONA pages
    body: Center(child: Text(label)),
  );
}

void main() {
  test('iOS and Android use the opaque builders, Android keeps its animation', () {
    for (final theme in [AppTheme.darkTheme, AppTheme.lightTheme]) {
      final builders = theme.pageTransitionsTheme.builders;
      expect(builders[TargetPlatform.iOS], isA<OpaqueCupertinoPageTransitionsBuilder>());
      final android = builders[TargetPlatform.android];
      expect(android, isA<OpaqueAndroidPageTransitionsBuilder>());
      expect(
        (android as OpaqueAndroidPageTransitionsBuilder).inner.runtimeType,
        const PageTransitionsTheme().builders[TargetPlatform.android].runtimeType,
      );
    }
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('pushed transparent page during the slide ($platform)', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      try {
        final theme = AppTheme.darkTheme;
        final nav = GlobalKey<NavigatorState>();
        await tester.pumpWidget(MaterialApp(
          navigatorKey: nav,
          theme: theme,
          home: const _GlassPage('lower'),
        ));
        nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => const _GlassPage('upper')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150)); // mid-transition
        expect(find.text('lower'), findsOneWidget); // still animating out
        final backdrop = find.ancestor(
          of: find.text('upper'),
          matching: find.byWidgetPredicate(
            (w) => w is ColoredBox && w.color == theme.scaffoldBackgroundColor,
          ),
        );
        expect(backdrop, findsWidgets, reason: 'the upper page hides the lower one');
        await tester.pumpAndSettle();
        expect(find.text('upper'), findsOneWidget);
        expect(find.text('lower'), findsNothing); // opaque route: lower not painted
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets('iPhone: fast repeated tab switches never leave two tabs on screen', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      final router = GoRouter(
        initialLocation: '/home',
        routes: [
          ShellRoute(
            builder: (_, _, child) => Scaffold(body: child),
            routes: [
              GoRoute(path: '/home', pageBuilder: (_, s) => tabRootPage(s, const _GlassPage('home'))),
              GoRoute(path: '/banks', pageBuilder: (_, s) => tabRootPage(s, const _GlassPage('banks'))),
              GoRoute(path: '/goals', pageBuilder: (_, s) => tabRootPage(s, const _GlassPage('goals'))),
              GoRoute(path: '/budget', pageBuilder: (_, s) => tabRootPage(s, const _GlassPage('budget'))),
            ],
          ),
        ],
      );
      await tester.pumpWidget(MaterialApp.router(theme: AppTheme.darkTheme, routerConfig: router));
      await tester.pumpAndSettle();
      const order = ['/banks', '/home', '/goals', '/budget', '/banks', '/goals', '/home', '/budget'];
      for (var round = 0; round < 3; round++) {
        for (final path in order) {
          router.go(path);
          await tester.pump(); // no settling between taps
          await tester.pump(const Duration(milliseconds: 16));
          final shown = ['home', 'banks', 'goals', 'budget']
              .where((l) => find.text(l).evaluate().isNotEmpty)
              .toList();
          expect(shown, [path.substring(1)], reason: 'after go($path)');
        }
      }
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
