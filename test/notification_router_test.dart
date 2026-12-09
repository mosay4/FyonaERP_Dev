import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/router/route_names.dart';
import 'package:fyona_flutter/core/router/shell_keys.dart';
import 'package:fyona_flutter/shared/services/notification_router.dart';
import 'package:go_router/go_router.dart';

/// Central NotificationRouter: payload → absolute route.
///
/// - absolute routes (incl. query params) pass through untouched
/// - slash-less payloads are repaired, ids are never dropped
/// - unknown named payloads open the notification inbox
void main() {
  group('pending navigation readiness', () {
    late GoRouter router;

    setUp(() {
      router = GoRouter(
        navigatorKey: rootNavigatorKey,
        initialLocation: '/splash',
        routes: [
          for (final path in ['/splash', '/ready', '/job-requests'])
            GoRoute(
              path: path,
              builder: (context, state) => const SizedBox.shrink(),
            ),
        ],
      );
    });

    Future<void> mountRouter(WidgetTester tester) async {
      await tester.pumpWidget(
        WidgetsApp.router(color: const Color(0xFFFFFFFF), routerConfig: router),
      );
      await tester.pumpAndSettle();
      addTearDown(() async {
        router.go('/ready');
        await tester.pumpAndSettle();
        NotificationRouter.flushPending();
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox.shrink());
        router.dispose();
      });
    }

    testWidgets('flush retains splash taps and delivers once ready', (
      tester,
    ) async {
      await mountRouter(tester);
      expect(NotificationRouter.pendingCountForTests, isEmpty);
      NotificationRouter.queuePending('/job-requests?invite=exact');

      expect(NotificationRouter.flushPending(), 0);
      expect(NotificationRouter.pendingCountForTests, [
        '/job-requests?invite=exact',
      ]);
      expect(router.routeInformationProvider.value.uri.path, '/splash');

      router.go('/ready');
      await tester.pumpAndSettle();

      expect(NotificationRouter.flushPending(), 1);
      await tester.pumpAndSettle();
      expect(
        router.routeInformationProvider.value.uri.toString(),
        '/job-requests?invite=exact',
      );
      expect(NotificationRouter.pendingCountForTests, isEmpty);
      expect(NotificationRouter.flushPending(), 0);
    });

    testWidgets('navigate queues known splash taps without navigating', (
      tester,
    ) async {
      await mountRouter(tester);
      expect(NotificationRouter.pendingCountForTests, isEmpty);
      final context = rootNavigatorKey.currentContext!;

      for (var i = 0; i < 2; i++) {
        expect(
          NotificationRouter.navigate(context, '/job-requests?invite=exact'),
          isFalse,
        );
      }
      expect(NotificationRouter.navigate(context, ''), isFalse);
      await tester.pumpAndSettle();

      expect(router.routeInformationProvider.value.uri.path, '/splash');
      expect(NotificationRouter.pendingCountForTests, [
        '/job-requests?invite=exact',
      ]);
    });
  });

  group('owner 09-12: a tap bounced to the home screen is delivered again', () {
    testWidgets('the guard answers «home» once (section just switched): the '
        'tap still ends on its debt', (tester) async {
      NotificationRouter.resetForTests();
      var bounce = true;
      final router = GoRouter(
        navigatorKey: rootNavigatorKey,
        initialLocation: RouteNames.dashboard,
        redirect: (context, state) async {
          if (state.matchedLocation == '/personal/merchant-partner' && bounce) {
            bounce = false;
            // The guard still sees the old section.
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return RouteNames.personalDashboard;
          }
          return null;
        },
        routes: [
          for (final path in [
            RouteNames.dashboard,
            RouteNames.personalDashboard,
            '/personal/merchant-partner',
          ])
            GoRoute(path: path, builder: (context, state) => const SizedBox.shrink()),
        ],
      );
      await tester.pumpWidget(
        WidgetsApp.router(color: const Color(0xFFFFFFFF), routerConfig: router),
      );
      await tester.pumpAndSettle();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        router.dispose();
        NotificationRouter.resetForTests();
      });
      const tap = '/personal/merchant-partner?link=L1&op=OP9';
      expect(
        NotificationRouter.navigate(rootNavigatorKey.currentContext!, tap),
        isTrue,
      );
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle();
      expect(router.routeInformationProvider.value.uri.toString(), tap);
    });

    testWidgets('a guard that always answers «home» does not loop', (tester) async {
      NotificationRouter.resetForTests();
      var asked = 0;
      final router = GoRouter(
        navigatorKey: rootNavigatorKey,
        initialLocation: RouteNames.dashboard,
        redirect: (context, state) {
          if (state.matchedLocation == '/customers/detail') {
            asked++;
            return RouteNames.dashboard;
          }
          return null;
        },
        routes: [
          for (final path in [RouteNames.dashboard, '/customers/detail', '/other'])
            GoRoute(path: path, builder: (context, state) => const SizedBox.shrink()),
        ],
      );
      await tester.pumpWidget(
        WidgetsApp.router(color: const Color(0xFFFFFFFF), routerConfig: router),
      );
      await tester.pumpAndSettle();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        router.dispose();
        NotificationRouter.resetForTests();
      });
      router.go('/other');
      await tester.pumpAndSettle();
      NotificationRouter.navigate(rootNavigatorKey.currentContext!, '/customers/detail?id=7');
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();
      expect(asked, lessThanOrEqualTo(NotificationRouter.maxBounces + 1));
      expect(router.routeInformationProvider.value.uri.path, RouteNames.dashboard);
    });
  });

  group('resolveRoute absolute passthrough', () {
    test('subscription invoice keeps params', () {
      expect(
        NotificationRouter.resolveRoute(
          '/subscription/invoice?invoice_no=INV-1&period=yearly',
        ),
        '/subscription/invoice?invoice_no=INV-1&period=yearly',
      );
    });

    test('recurring detail keeps id', () {
      expect(
        NotificationRouter.resolveRoute('/personal/recurring/detail?id=r1'),
        '/personal/recurring/detail?id=r1',
      );
    });

    test('personal debts keeps debtId', () {
      expect(
        NotificationRouter.resolveRoute('/personal/debts?debtId=d1'),
        '/personal/debts?debtId=d1',
      );
    });

    test('notifications list with id preserved', () {
      expect(
        NotificationRouter.resolveRoute('/notifications?id=42'),
        '/notifications?id=42',
      );
    });
  });

  group('resolveRoute slash-less fix', () {
    test('notifications?id=X gains slash, keeps id', () {
      expect(
        NotificationRouter.resolveRoute('notifications?id=99'),
        '/notifications?id=99',
      );
    });

    test('bare notifications', () {
      expect(
        NotificationRouter.resolveRoute('notifications'),
        RouteNames.notifications,
      );
    });

    test('slash-less personal route repaired', () {
      expect(
        NotificationRouter.resolveRoute('personal/debts?debtId=x'),
        '/personal/debts?debtId=x',
      );
    });

    test('slash-less subscription route repaired', () {
      expect(
        NotificationRouter.resolveRoute('subscription/pending'),
        '/subscription/pending',
      );
    });
  });

  group('resolveRoute keywords', () {
    test('sara opens the assistant', () {
      expect(NotificationRouter.resolveRoute('sara'), RouteNames.personalAi);
    });

    test('sessions', () {
      expect(NotificationRouter.resolveRoute('sessions'), RouteNames.sessions);
    });

    test('suggestions + admin variant', () {
      expect(
        NotificationRouter.resolveRoute('suggestions'),
        RouteNames.suggestions,
      );
      expect(
        NotificationRouter.resolveRoute('admin_suggestions'),
        RouteNames.suggestions,
      );
    });

    test('home defaults to personal, custom home honored', () {
      expect(
        NotificationRouter.resolveRoute('home'),
        RouteNames.personalDashboard,
      );
      expect(
        NotificationRouter.resolveRoute(
          'home',
          homeRoute: RouteNames.dashboard,
        ),
        RouteNames.dashboard,
      );
    });

    test('maintenance rows open the notifications list', () {
      expect(
        NotificationRouter.resolveRoute('maintenance-feature-x'),
        RouteNames.notifications,
      );
      expect(
        NotificationRouter.resolveRoute('maintenance_personal'),
        RouteNames.notifications,
      );
    });
  });

  group('resolveRoute unknown safe', () {
    test('unknown named payload opens the inbox (never a dead tap)', () {
      expect(NotificationRouter.resolveRoute('foobar'), '/notifications');
    });

    test('empty / blank payload is null', () {
      expect(NotificationRouter.resolveRoute(''), isNull);
      expect(NotificationRouter.resolveRoute('   '), isNull);
    });

    test('lookalike prefixes do not match', () {
      expect(NotificationRouter.resolveRoute('sara_extra'), '/notifications');
      expect(NotificationRouter.resolveRoute('homely'), '/notifications');
    });
  });
}
