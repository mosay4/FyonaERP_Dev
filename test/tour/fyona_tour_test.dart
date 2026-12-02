import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/tour/fyona_tour.dart';
import 'package:fyona_flutter/shared/widgets/fyona_dev_credit.dart';
import 'package:shared_preferences/shared_preferences.dart';

TourStep _step(String title, {String? anchor, int? skipTo}) => TourStep(
      title: title,
      points: const ['نقطة أولى', 'نقطة ثانية'],
      anchor: anchor,
      skipTo: skipTo,
      art: (_) => const SizedBox(width: 10, height: 10),
    );

Future<BuildContext> _pump(WidgetTester tester) async {
  late BuildContext ctx;
  await tester.pumpWidget(MaterialApp(
    locale: const Locale('ar'),
    home: Scaffold(
      body: Builder(builder: (c) {
        ctx = c;
        return const Center(child: TourAnchor(id: 'demo.btn', child: SizedBox(width: 60, height: 40)));
      }),
    ),
  ));
  return ctx;
}

/// The overlay loops its drawing forever, so settle by time, not idleness.
Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 150));
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FyonaTour.enabled = true;
  });
  tearDown(() => FyonaTour.enabled = false);

  testWidgets('skip on Sara shows the long-press step; once per device', (tester) async {
    final ctx = await _pump(tester);
    final steps = [_step('سارة', anchor: 'demo.btn', skipTo: 1), _step('الضغط المطوّل')];
    final run = FyonaTour.maybeRun(ctx, 'demo', steps, delay: Duration.zero);
    await _settle(tester);
    expect(find.text('سارة'), findsOneWidget);
    await tester.tap(find.byKey(const Key('tour-skip')));
    await _settle(tester);
    expect(find.text('الضغط المطوّل'), findsOneWidget);
    await tester.tap(find.byKey(const Key('tour-next')));
    await _settle(tester);
    expect(find.text('الضغط المطوّل'), findsNothing);
    expect(await run, isTrue);
    expect(await FyonaTour.maybeRun(ctx, 'demo', steps, delay: Duration.zero), isFalse);
  });

  testWidgets('✕ leaves the whole explainer and counts it as seen', (tester) async {
    final ctx = await _pump(tester);
    final run = FyonaTour.maybeRun(ctx, 'x2', [_step('أ', anchor: 'demo.btn'), _step('ب')], delay: Duration.zero);
    await _settle(tester);
    await tester.tap(find.byKey(const Key('tour-close')));
    await _settle(tester);
    expect(find.text('أ'), findsNothing);
    expect(find.text('ب'), findsNothing);
    expect(await run, isTrue);
    expect(await FyonaTour.isDone('x2'), isTrue);
  });

  testWidgets('a tour waits for its anchor', (tester) async {
    final ctx = await _pump(tester);
    final played = await tester.runAsync(
        () => FyonaTour.maybeRun(ctx, 'x', [_step('a')], delay: Duration.zero, requireAnchor: 'missing'));
    expect(played, isFalse);
    expect(await FyonaTour.isDone('x'), isFalse);
  });

  testWidgets('FYONA DEV credit links to the company site', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Center(child: FyonaDevCredit()))));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('fyona-dev-credit')), findsOneWidget);
    expect(FyonaDevCredit.site.toString(), 'https://dev.fyonacompany.com');
  });
}
