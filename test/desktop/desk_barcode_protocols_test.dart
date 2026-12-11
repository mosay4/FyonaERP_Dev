// Computer + barcode scanners (owner 11-12, final requirements): every way a
// scanner can reach Windows, every common symbology, connect / unplug /
// re-plug, echoes from two channels, and a fast series of scans on the sale
// invoice adding up exactly.
//
// Simulated here: HID keyboard (USB and Bluetooth reach Flutter as the same
// key events — only the timing differs), and COM-port scanners (USB Virtual
// COM / CDC, RS-232 through an adapter, Bluetooth SPP all appear in Windows
// as a COM port) through a fake port backend.
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/desktop/desk_barcode.dart';
import 'package:fyona_flutter/core/desktop/desk_serial_scanner.dart';
import 'package:fyona_flutter/core/desktop/desktop_edition.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/sales/data/sales_api.dart';
import 'package:fyona_flutter/features/sales/presentation/providers/sale_providers.dart';
import 'package:fyona_flutter/features/sales/presentation/widgets/sale_items_section.dart';

/// Every symbology the owner listed, as the scanner sends it.
const symbologies = {
  'EAN-8': '96385074',
  'EAN-13': '6281000123456',
  'UPC-A': '036000291452',
  'UPC-E': '01234565',
  'Code 39': 'FY-01 \$/+%.A',
  'Code 128': 'Ab12-xY_99#',
  'QR': 'https://fyona.app/p?id=7&q=عصير',
  'Data Matrix': '010628100012345617261231',
};

Future<void> _typeText(
  WidgetTester tester,
  String text, {
  Duration gap = Duration.zero,
  LogicalKeyboardKey end = LogicalKeyboardKey.enter,
}) async {
  for (final ch in text.split('')) {
    if (gap > Duration.zero) {
      await tester.runAsync(() => Future<void>.delayed(gap));
    }
    // The scanner's key; the character it produces is what counts.
    const key = LogicalKeyboardKey.keyA;
    await tester.sendKeyDownEvent(key, character: ch);
    await tester.sendKeyUpEvent(key);
  }
  await tester.sendKeyEvent(end);
}

class _FakePort implements DeskSerialPort {
  final pending = <Uint8List>[];
  bool gone = false;
  bool closed = false;
  void send(String s) => pending.add(Uint8List.fromList(utf8.encode(s)));
  @override
  Uint8List? read() {
    if (gone) return null;
    if (pending.isEmpty) return Uint8List(0);
    return pending.removeAt(0);
  }

  @override
  void close() => closed = true;
}

class _FakeBackend implements DeskSerialBackend {
  final present = <String>{};
  final busy = <String>{};
  final printers = <String>{};
  final opened = <String, _FakePort>{};
  final openCalls = <String>[];
  @override
  List<String> ports() => [...present];
  @override
  Set<String> printerPorts() => printers;
  @override
  DeskSerialPort? open(String name) {
    openCalls.add(name);
    if (busy.contains(name)) return null;
    return opened[name] = _FakePort();
  }
}

class _Sales extends SalesApi {
  _Sales() : super(ApiClient(dio: Dio()));
  final asked = <String>[];
  static const catalogue = {
    '6281000000011': ('p1', 'ماء', 2.0),
    '6281000000028': ('p2', 'عصير', 3.5),
    '6281000000035': ('p3', 'خبز', 1.25),
  };
  @override
  Future<Map<String, dynamic>> resolveBarcode(String code) async {
    asked.add(code);
    final hit = catalogue[code];
    if (hit == null) throw Exception('not found');
    return {
      'product': {'id': hit.$1, 'name': hit.$2, 'stock': 1000},
      'unit': {'id': 'u-${hit.$1}', 'name': 'قطعة', 'factor': 1},
      'suggested_quantity': 1,
      'suggested_price': hit.$3,
    };
  }
}

void main() {
  var fakeNow = 0;
  setUp(() {
    DesktopEdition.debugOverride = true;
    DeskBarcode.resetAll();
    DeskBarcode.maxGap = const Duration(milliseconds: 300);
    fakeNow = 0;
    DeskBarcode.clockMs = () => fakeNow;
  });
  tearDown(() {
    DesktopEdition.debugOverride = null;
    DeskBarcode.maxGap = DeskBarcode.defaultMaxGap;
    DeskBarcode.clockMs = () => DateTime.now().millisecondsSinceEpoch;
  });

  Future<List<String>> hostTarget(WidgetTester tester) async {
    final scans = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: DeskScanTarget(
          onScan: scans.add,
          child: const Scaffold(body: TextField(autofocus: true)),
        ),
      ),
    );
    await tester.pump();
    return scans;
  }

  group('HID keyboard (USB / Bluetooth)', () {
    for (final entry in symbologies.entries) {
      testWidgets('${entry.key} arrives intact', (tester) async {
        final scans = await hostTarget(tester);
        fakeNow += 1000;
        await _typeText(tester, entry.value);
        await tester.pump(const Duration(milliseconds: 100));
        expect(scans, [entry.value]);
      });
    }

    testWidgets('scanner set to end with Tab', (tester) async {
      final scans = await hostTarget(tester);
      await _typeText(tester, '6281000123456', end: LogicalKeyboardKey.tab);
      await tester.pump(const Duration(milliseconds: 100));
      expect(scans, ['6281000123456']);
    });

    testWidgets('AIM symbology prefix is removed', (tester) async {
      final scans = await hostTarget(tester);
      await _typeText(tester, ']E06281000123456');
      await tester.pump(const Duration(milliseconds: 100));
      expect(scans, ['6281000123456']);
    });

    testWidgets('Bluetooth jitter (20-40 ms between keys) is still a scan', (
      tester,
    ) async {
      DeskBarcode.maxGap = DeskBarcode.defaultMaxGap;
      final scans = await hostTarget(tester);
      await _typeText(
        tester,
        '96385074',
        gap: const Duration(milliseconds: 25),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(scans, ['96385074']);
    });

    testWidgets('normal typing and Enter stay with the field', (tester) async {
      final scans = await hostTarget(tester);
      await _typeText(tester, 'abc123', gap: const Duration(milliseconds: 400));
      await tester.pump();
      expect(scans, isEmpty);
    });

    testWidgets('keyboard shortcuts (Ctrl+…) are never part of a scan', (
      tester,
    ) async {
      final scans = await hostTarget(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      for (final k in [
        LogicalKeyboardKey.keyS,
        LogicalKeyboardKey.keyP,
        LogicalKeyboardKey.keyN,
        LogicalKeyboardKey.keyF,
      ]) {
        await tester.sendKeyEvent(k);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(scans, isEmpty);
    });

    testWidgets('fewer than 4 characters is typing, not a scan', (
      tester,
    ) async {
      final scans = await hostTarget(tester);
      await _typeText(tester, '12');
      await tester.pump();
      expect(scans, isEmpty);
    });
  });

  group('COM-port scanners (Virtual COM / RS-232 / Bluetooth SPP)', () {
    test('decoder: CR, LF, CRLF, Tab, ETX and a pause all end a code', () {
      final d = DeskScanDecoder();
      expect(d.feed(utf8.encode('96385074\r'), 0), ['96385074']);
      expect(d.feed(utf8.encode('036000291452\n'), 10), ['036000291452']);
      expect(d.feed(utf8.encode('01234565\r\n'), 20), ['01234565']);
      expect(d.feed(utf8.encode('FY-01\t'), 30), ['FY-01']);
      expect(d.feed([0x02, ...utf8.encode('ABC123'), 0x03], 40), ['ABC123']);
      expect(d.feed(utf8.encode('NOEND123'), 50), isEmpty);
      expect(d.tick(80), isEmpty, reason: 'still within the pause');
      expect(d.tick(120), ['NOEND123']);
    });

    test('decoder: a code split over many reads, UTF-8 QR, GS1 separators', () {
      final d = DeskScanDecoder();
      final qr = utf8.encode('https://fyona.app/p?q=عصير\r');
      final out = <String>[];
      for (var i = 0; i < qr.length; i += 3) {
        out.addAll(d.feed(qr.sublist(i, (i + 3).clamp(0, qr.length)), i));
      }
      expect(out, ['https://fyona.app/p?q=عصير']);
      expect(
        d.feed([
          ...utf8.encode(']d2010628100012345617'),
          0x1D,
          ...utf8.encode('10AB\r'),
        ], 0),
        ['01062810001234561710AB'],
      );
    });

    test('every symbology through a COM port', () {
      for (final entry in symbologies.entries) {
        final d = DeskScanDecoder();
        expect(d.feed(utf8.encode('${entry.value}\r\n'), 0), [
          entry.value,
        ], reason: entry.key);
      }
    });

    test(
      'found without any setting, unplug, plug back, printers left alone',
      () {
        final backend = _FakeBackend()
          ..present.addAll({'COM1', 'COM3', 'COM7'})
          ..printers.add('COM1');
        var now = 0;
        final codes = <(String, String)>[];
        final s = DeskSerialScanners(
          backend,
          (c, p) => codes.add((c, p)),
          clock: () => now,
        );
        s.rescan();
        expect(s.listening.toSet(), {
          'COM3',
          'COM7',
        }, reason: 'COM1 is a printer port');
        expect(backend.openCalls, isNot(contains('COM1')));

        backend.opened['COM3']!.send('6281000123456\r');
        backend.opened['COM7']!.send('96385074\r');
        s.poll();
        expect(codes, [('6281000123456', 'COM3'), ('96385074', 'COM7')]);

        // Unplugged: the read fails → dropped and closed.
        final old = backend.opened['COM3']!..gone = true;
        backend.present.remove('COM3');
        now += 10;
        s.poll();
        expect(old.closed, isTrue);
        expect(s.listening, ['COM7']);

        // Plugged back (new port object) → picked up at the next rescan.
        backend.present.add('COM3');
        now += 2000;
        s.rescan();
        expect(s.listening.toSet(), {'COM3', 'COM7'});
        backend.opened['COM3']!.send('01234565\r');
        s.poll();
        expect(codes.last, ('01234565', 'COM3'));
      },
    );

    test('a busy port is retried later, not hammered', () {
      final backend = _FakeBackend()
        ..present.add('COM4')
        ..busy.add('COM4');
      var now = 0;
      final s = DeskSerialScanners(backend, (_, _) {}, clock: () => now);
      s.rescan();
      now += 2000;
      s.rescan();
      expect(backend.openCalls, ['COM4'], reason: 'waits before retrying');
      backend.busy.clear();
      now += 6000;
      s.rescan();
      expect(s.listening, ['COM4']);
    });

    test('a Bluetooth SPP scanner that drops and reconnects keeps working', () {
      final backend = _FakeBackend()..present.add('COM9');
      var now = 0;
      final codes = <String>[];
      final s = DeskSerialScanners(
        backend,
        (c, _) => codes.add(c),
        clock: () => now,
      );
      for (var round = 0; round < 5; round++) {
        now += 2000;
        s.rescan();
        backend.opened['COM9']!.send('ROUND$round\r');
        s.poll();
        backend.opened['COM9']!.gone = true; // link lost
        now += 10;
        s.poll();
        expect(s.listening, isEmpty);
      }
      expect(codes, [for (var r = 0; r < 5; r++) 'ROUND$r']);
    });

    test('no CPU / memory build-up: 10 000 polls of idle ports', () {
      final backend = _FakeBackend()..present.addAll({'COM3', 'COM5'});
      var now = 0;
      final s = DeskSerialScanners(backend, (_, _) {}, clock: () => now);
      s.rescan();
      final sw = Stopwatch()..start();
      for (var i = 0; i < 10000; i++) {
        now++;
        s.poll();
      }
      sw.stop();
      // ignore: avoid_print
      print('IDLE-POLL 10000 polls x 2 ports: ${sw.elapsedMilliseconds} ms');
      expect(sw.elapsedMilliseconds, lessThan(1000));
    });
  });

  group('one scan counts once, every real scan counts', () {
    testWidgets('same code from keyboard and COM of one device → once', (
      tester,
    ) async {
      final scans = await hostTarget(tester);
      fakeNow = 1000;
      expect(DeskBarcode.submit('6281000123456', source: 'COM3'), isTrue);
      fakeNow = 1040;
      DeskBarcode.submit('6281000123456');
      await tester.pump();
      expect(scans, ['6281000123456']);
    });

    testWidgets('an echo a few ms later → once', (tester) async {
      final scans = await hostTarget(tester);
      fakeNow = 1000;
      DeskBarcode.submit('96385074', source: 'COM3');
      fakeNow = 1010;
      DeskBarcode.submit('96385074', source: 'COM3');
      await tester.pump();
      expect(scans, ['96385074']);
    });

    testWidgets('scanning the same product again (real rescan) → twice', (
      tester,
    ) async {
      final scans = await hostTarget(tester);
      fakeNow = 1000;
      DeskBarcode.submit('96385074');
      fakeNow = 1200;
      DeskBarcode.submit('96385074');
      await tester.pump();
      expect(scans, ['96385074', '96385074']);
    });
  });

  group('sale invoice', () {
    Future<(ProviderContainer, _Sales)> host(WidgetTester tester) async {
      await tester.runAsync(() => AppLocalizations.preload('ar'));
      final api = _Sales();
      final container = ProviderContainer(
        overrides: [salesApiProvider.overrideWithValue(api)],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: const Locale('ar'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: const Scaffold(
              body: SingleChildScrollView(child: SaleItemsSection()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return (container, api);
    }

    testWidgets('300 fast scans: one line per product, exact quantities', (
      tester,
    ) async {
      final (container, api) = await host(tester);
      final codes = _Sales.catalogue.keys.toList();
      final expected = <String, int>{};
      for (var i = 0; i < 300; i++) {
        final code = codes[(i * 7) % 3];
        fakeNow += 150; // a fast cashier: ~7 scans a second
        DeskBarcode.submit(code, source: i.isEven ? 'keyboard' : 'COM3');
        expected[code] = (expected[code] ?? 0) + 1;
      }
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final items = container.read(saleDraftProvider).items;
      expect(items.length, 3);
      for (final it in items) {
        final code = _Sales.catalogue.entries
            .firstWhere((e) => e.value.$1 == it.productId)
            .key;
        expect(it.quantity, expected[code], reason: it.description);
        expect(it.unitPrice, _Sales.catalogue[code]!.$3);
      }
      expect(api.asked.length, 300, reason: 'no scan lost');
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('an unknown code adds nothing', (tester) async {
      final (container, _) = await host(tester);
      fakeNow += 1000;
      DeskBarcode.submit('0000000000000');
      await tester.pump(const Duration(milliseconds: 200));
      expect(container.read(saleDraftProvider).items, isEmpty);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('a line with its own lot is not merged into', (tester) async {
      final (container, _) = await host(tester);
      container
          .read(saleDraftProvider.notifier)
          .addItem(
            const SaleItem(
              productId: 'p1',
              unitId: 'u-p1',
              description: 'ماء',
              unitName: 'قطعة',
              quantity: 1,
              unitPrice: 2,
              lotNumber: 'L-7',
            ),
          );
      fakeNow += 1000;
      DeskBarcode.submit('6281000000011');
      await tester.pump(const Duration(milliseconds: 200));
      final items = container.read(saleDraftProvider).items;
      expect(items.length, 2);
      expect(items.first.quantity, 1);
      await tester.pump(const Duration(seconds: 2));
    });
  });
}
