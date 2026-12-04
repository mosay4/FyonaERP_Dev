import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/shared/providers/platform_controls_provider.dart';
import 'package:fyona_flutter/shared/widgets/maintenance_page.dart';

class _Down extends PlatformControlsNotifier {
  @override
  Future<PlatformControls> build() async => PlatformControls.fromJson(const {
        'maintenance': {'all': true, 'business': true, 'personal': true},
        'disabled_buttons': {'personal': ['personal/debts']},
      });

  @override
  Future<void> refresh() async {}
}

// Owner 04-12: one short, dedicated text per case; no overflow from the
// smallest phone to a wide desktop window, in Arabic and English.
Future<void> _pump(WidgetTester tester, String key, String lang, Size size) async {
  await tester.runAsync(() => AppLocalizations.preload(lang));
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final router = GoRouter(
    initialLocation: '/maintenance?key=$key',
    routes: [
      GoRoute(path: '/maintenance', builder: (_, _) => const MaintenancePage()),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(ProviderScope(
    overrides: [platformControlsProvider.overrideWith(_Down.new)],
    child: MaterialApp.router(
      routerConfig: router,
      locale: Locale(lang),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
    ),
  ));
  await tester.pump(const Duration(milliseconds: 1200)); // entrance done
}

void main() {
  const cases = {
    'business': ('قسم الأعمال تحت الصيانة', 'Business is under maintenance'),
    'personal': ('القسم الشخصي تحت الصيانة', 'Personal is under maintenance'),
    'all': ('فيونا تحت الصيانة', 'FYONA is under maintenance'),
  };
  for (final entry in cases.entries) {
    for (final lang in ['ar', 'en']) {
      for (final size in const [Size(320, 568), Size(411, 891), Size(1366, 768)]) {
        testWidgets('${entry.key} $lang ${size.width.toInt()}', (tester) async {
          await _pump(tester, entry.key, lang, size);
          expect(tester.takeException(), isNull);
          final title = lang == 'ar' ? entry.value.$1 : entry.value.$2;
          expect(find.text(title), findsOneWidget);
          // Sections and the whole app: device notification promised.
          expect(
            find.text(lang == 'ar'
                ? 'سيصلك إشعار على جهازك فور العودة'
                : "You'll get a notification on your device the moment it's back"),
            findsOneWidget,
          );
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 4));
        });
      }
    }
  }

  testWidgets('a single feature promises an in-app notice only', (tester) async {
    await _pump(tester, '/personal/debts', 'ar', const Size(360, 740));
    expect(tester.takeException(), isNull);
    expect(find.text('سيصلك إشعار داخل التطبيق فور العودة'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 4));
  });
}
