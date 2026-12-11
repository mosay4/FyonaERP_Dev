// Computer + USB barcode scanner (owner 11-12): a fast burst ending in Enter
// goes to the screen on top; typing by hand is never a scan; the characters
// the burst left in a focused field are taken back out.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/desktop/desk_barcode.dart';
import 'package:fyona_flutter/core/desktop/desktop_edition.dart';

const _digits = {
  '0': LogicalKeyboardKey.digit0,
  '1': LogicalKeyboardKey.digit1,
  '2': LogicalKeyboardKey.digit2,
  '3': LogicalKeyboardKey.digit3,
  '4': LogicalKeyboardKey.digit4,
  '5': LogicalKeyboardKey.digit5,
  '6': LogicalKeyboardKey.digit6,
  '7': LogicalKeyboardKey.digit7,
  '8': LogicalKeyboardKey.digit8,
  '9': LogicalKeyboardKey.digit9,
};

Future<void> _type(
  WidgetTester tester,
  String code, {
  Duration gap = Duration.zero,
}) async {
  for (final ch in code.split('')) {
    if (gap > Duration.zero)
      await tester.runAsync(() => Future<void>.delayed(gap));
    await tester.sendKeyDownEvent(_digits[ch]!, character: ch);
    await tester.sendKeyUpEvent(_digits[ch]!);
  }
  await tester.sendKeyEvent(LogicalKeyboardKey.enter);
}

void main() {
  setUp(() {
    DesktopEdition.debugOverride = true;
    DeskBarcode.resetAll();
    // Test machines can be slow between simulated keys; real scanners are
    // well under the default 45 ms.
    DeskBarcode.maxGap = const Duration(milliseconds: 300);
  });
  tearDown(() {
    DesktopEdition.debugOverride = null;
    DeskBarcode.maxGap = DeskBarcode.defaultMaxGap;
  });

  testWidgets('a fast burst + Enter is a scan for the screen on top', (
    tester,
  ) async {
    final scans = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: DeskScanTarget(
          onScan: scans.add,
          child: const Scaffold(body: SizedBox()),
        ),
      ),
    );
    await _type(tester, '6281000123456');
    await tester.pump(const Duration(milliseconds: 100));
    expect(scans, ['6281000123456']);
  });

  testWidgets('typing by hand is never a scan', (tester) async {
    final scans = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: DeskScanTarget(
          onScan: scans.add,
          child: const Scaffold(body: SizedBox()),
        ),
      ),
    );
    await _type(tester, '12345', gap: const Duration(milliseconds: 500));
    await tester.pump();
    expect(scans, isEmpty);
  });

  testWidgets('a dialog on top (no scan target) gets nothing', (tester) async {
    final scans = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: DeskScanTarget(
          onScan: scans.add,
          child: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => const AlertDialog(),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await _type(tester, '99887766');
    await tester.pump(const Duration(milliseconds: 100));
    expect(scans, isEmpty);
  });

  testWidgets('the scan is taken back out of a focused field', (tester) async {
    final scans = <String>[];
    final ctrl = TextEditingController(text: 'abc');
    await tester.pumpWidget(
      MaterialApp(
        home: DeskScanTarget(
          onScan: scans.add,
          child: Scaffold(body: TextField(controller: ctrl, autofocus: true)),
        ),
      ),
    );
    await tester.pump();
    // What the platform's text input would have typed into the field.
    ctrl.text = 'abc5555';
    await _type(tester, '5555');
    await tester.pump(const Duration(milliseconds: 100));
    expect(scans, ['5555']);
    expect(ctrl.text, 'abc');
  });

  testWidgets('phones: no scanner handling at all', (tester) async {
    DesktopEdition.debugOverride = false;
    final scans = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: DeskScanTarget(
          onScan: scans.add,
          child: const Scaffold(body: SizedBox()),
        ),
      ),
    );
    await _type(tester, '123456');
    await tester.pump();
    expect(scans, isEmpty);
  });
}
