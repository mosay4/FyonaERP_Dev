// Owner 08-12: the iPhone consent is a short, tidy glass card with Sara's
// photo in an animated glass ring — it must fit a small phone in both
// themes and answer exactly what was chosen.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/privacy/ai_consent.dart';

void main() {
  for (final dark in [false, true]) {
    for (final answer in [true, false]) {
      testWidgets('glass consent (${dark ? 'dark' : 'light'}) returns $answer', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(320, 568));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.runAsync(() => AppLocalizations.preload('ar'));
        bool? result;
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ar'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: ThemeData(brightness: dark ? Brightness.dark : Brightness.light),
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async => result = await showGeneralDialog<bool>(
                    context: context,
                    pageBuilder: (_, _, _) => const AiConsentDialog(),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byKey(const Key('ai-consent-dialog')), findsOneWidget);
        expect(find.byType(SaraGlassAvatar), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.byKey(Key(answer ? 'ai-consent-accept' : 'ai-consent-decline')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(result, answer);
        expect(find.byKey(const Key('ai-consent-dialog')), findsNothing);
      });
    }
  }
}
