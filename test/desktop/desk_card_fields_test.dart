// The computer's in-app card fields (owner 11-12, round 3): the drawn
// fields (test machine / while the secure fields load) lay out cleanly.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/subscription/presentation/widgets/desk_card_fields.dart';

void main() {
  testWidgets('card fields preview shows number, expiry and CVC', (
    tester,
  ) async {
    var unavailable = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 520,
            child: DeskCardFields(
              controller: DeskCardFieldsController(),
              frameUrl: 'https://example.invalid/card-frame',
              publishableKey: 'pk_test',
              lang: 'ar',
              labels: const {
                'number': 'رقم البطاقة',
                'exp': 'تاريخ الانتهاء',
                'cvc': 'CVC',
              },
              preview: true,
              onComplete: (_) {},
              onResult: (_, _) {},
              onUnavailable: () => unavailable = true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('رقم البطاقة'), findsOneWidget);
    expect(find.text('1234 1234 1234 1234'), findsOneWidget);
    expect(find.text('MM / YY'), findsOneWidget);
    expect(unavailable, isFalse);
  });
}
