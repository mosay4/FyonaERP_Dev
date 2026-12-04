import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/shared/widgets/fyona_dev_credit.dart';

Future<void> _pump(WidgetTester tester, String lang) async {
  await tester.pumpWidget(MaterialApp(
    locale: Locale(lang),
    supportedLocales: const [Locale('ar'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: const Scaffold(body: Center(child: FyonaDevCredit())),
  ));
  await tester.pump(const Duration(seconds: 3));
}

void main() {
  // Owner 04-12: Arabic «بواسطة» right after DEV; English «by» before the F.
  testWidgets('Arabic: بواسطة to the right of DEV', (tester) async {
    await _pump(tester, 'ar');
    final by = tester.getRect(find.byKey(const Key('fyona-dev-by')));
    final mark = tester.getRect(find.byType(Image));
    expect(find.text('بواسطة'), findsOneWidget);
    expect(by.left, greaterThan(mark.right));
    expect(tester.takeException(), isNull);
  });

  testWidgets('English: by before the F', (tester) async {
    await _pump(tester, 'en');
    final by = tester.getRect(find.byKey(const Key('fyona-dev-by')));
    final mark = tester.getRect(find.byType(Image));
    expect(find.text('by'), findsOneWidget);
    expect(by.right, lessThanOrEqualTo(mark.left));
    expect(tester.takeException(), isNull);
  });
}
