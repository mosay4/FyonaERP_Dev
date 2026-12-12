// Computer + barcode scanners (owner 11-12, final requirements): every way a
// scanner can reach Windows, every common symbology, connect / unplug /
// re-plug, echoes from two channels, and a fast series of scans on the sale
// invoice adding up exactly.
//
// Simulated here: HID keyboard (USB and Bluetooth reach Flutter as the same
// key events — only the timing differs), and COM-port scanners (USB Virtual
// COM / CDC, RS-232 through an adapter, Bluetooth SPP all appear in Windows
// as a COM port) through a fake port backend.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/desktop/desk_barcode.dart';
import 'package:fyona_flutter/core/desktop/desk_input_device.dart';
import 'package:fyona_flutter/core/desktop/desk_serial_scanner.dart';
import 'package:fyona_flutter/core/desktop/desktop_edition.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/sales/data/sales_api.dart';
import 'package:fyona_flutter/features/sales/presentation/providers/sale_providers.dart';
import 'package:fyona_flutter/features/sales/presentation/widgets/sale_items_section.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

/// Keys come exactly this far apart, however slow the test machine is.
void _keysEvery(int ms) {
  var t = 0;
  DeskBarcode.keyMs = () => t += ms;
  addTearDown(() => DeskBarcode.keyMs = DeskBarcode.realMs);
}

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

class _FakePort implements DeskPortLink {
  _FakePort(this.baud, this.onData, this.onGone);
  final int baud;
  final void Function(Uint8List, int) onData;
  final void Function() onGone;
  bool closed = false;
  void send(String s, [int? at]) => bytes(utf8.encode(s), at);
  void bytes(List<int> b, [int? at]) {
    if (!closed) {
      onData(
        Uint8List.fromList(b),
        at ?? DateTime.now().millisecondsSinceEpoch,
      );
    }
  }

  @override
  void close() => closed = true;
}

class _FakeBackend implements DeskSerialBackend {
  final present = <DeskPort>[];
  final busy = <String>{};
  final printers = <String>{};
  final opened = <String, _FakePort>{};
  final openCalls = <String>[];
  void unplug(String name) => present.removeWhere((p) => p.name == name);
  @override
  Future<List<DeskPort>> ports() async => [...present];
  @override
  Set<String> printerPorts() => printers;
  @override
  DeskPortLink open(
    String name, {
    required int baud,
    required void Function(bool ok) onOpen,
    required void Function(Uint8List data, int at) onData,
    required void Function() onGone,
  }) {
    openCalls.add(name);
    final port = _FakePort(baud, onData, onGone);
    if (!busy.contains(name)) opened[name] = port;
    scheduleMicrotask(() => onOpen(!busy.contains(name)));
    return port;
  }
}

const _cdc = DeskPort('COM3',
    instance: r'USB\VID_0C2E&PID_0B6A&MI_00\7&1', label: 'Honeywell 1470g');
const _adapter = DeskPort('COM7',
    instance: r'FTDIBUS\VID_0403+PID_6001+A5\0000',
    label: 'USB Serial Port (COM7) FTDI');
const _spp = DeskPort('COM9',
    instance: r'BTHENUM\{00001101}_VID&0001\7&2&0&00112233AABB_C00000000',
    label: 'Standard Serial over Bluetooth link (COM9)');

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
    SharedPreferences.setMockInitialValues({});
    DesktopEdition.debugOverride = true;
    DeskBarcode.resetAll();
    DeskBarcode.maxGap = const Duration(milliseconds: 300);
    fakeNow = 0;
    DeskBarcode.clockMs = () => fakeNow;
  });
  tearDown(() {
    DesktopEdition.debugOverride = null;
    DeskBarcode.maxGap = DeskBarcode.defaultMaxGap;
    DeskBarcode.clockMs = DeskBarcode.realMs;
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
      _keysEvery(40);
      final scans = await hostTarget(tester);
      await _typeText(tester, '96385074');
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
    var now = 0;
    setUp(() => now = 0);

    (DeskSerialScanners, List<(String, String)>) scanners(_FakeBackend b) {
      final codes = <(String, String)>[];
      final s = DeskSerialScanners(b, (c, p, _) {
        codes.add((c, p.name));
        return true;
      }, clock: () => now);
      addTearDown(s.stop);
      return (s, codes);
    }

    Future<void> settle() => Future<void>.delayed(Duration.zero);

    test('decoder: CR, LF, CRLF, Tab and ETX end a label; GS is kept', () {
      final d = DeskScanDecoder();
      expect(d.feed(utf8.encode('96385074\r')), ['96385074']);
      expect(d.feed(utf8.encode('01234565\r\n')), ['01234565']);
      expect(d.feed(utf8.encode('FY-01\t')), ['FY-01']);
      expect(d.feed([0x02, ...utf8.encode('ABC123'), 0x03]), ['ABC123']);
      expect(d.feed([0x41, 0x1D, 0x42, 0x0D]), ['A\x1DB']);
      expect(d.feed(utf8.encode('NOEND')), isEmpty);
      expect(d.flush(), ['NOEND']);
    });

    test('a label split over many reads (UTF-8 QR)', () {
      final d = DeskScanDecoder();
      final qr = utf8.encode('https://fyona.app/p?q=عصير\r');
      final out = <String>[];
      for (var i = 0; i < qr.length; i += 3) {
        out.addAll(d.feed(qr.sublist(i, (i + 3).clamp(0, qr.length))));
      }
      expect(out, ['https://fyona.app/p?q=عصير']);
    });

    test('found without any setting; unplug and plug back', () async {
      final b = _FakeBackend()..present.addAll([_cdc, _adapter, _spp]);
      final (s, codes) = scanners(b);
      await s.rescan();
      await settle();
      expect(s.listening.toSet(), {'COM3', 'COM7', 'COM9'});
      b.opened['COM3']!.send('6281000000014\r');
      b.opened['COM7']!.send('96385074\r');
      b.opened['COM9']!.send('036000291452\r');
      expect(codes, [
        ('6281000000014', 'COM3'),
        ('96385074', 'COM7'),
        ('036000291452', 'COM9'),
      ]);
      b.unplug('COM3');
      b.opened['COM3']!.onGone();
      expect(s.listening.toSet(), {'COM7', 'COM9'});
      b.present.add(_cdc);
      await s.rescan();
      await settle();
      b.opened['COM3']!.send('01234565\r');
      expect(codes.last, ('01234565', 'COM3'));
    });

    test('a label without a terminator ends with a pause', () async {
      final b = _FakeBackend()..present.add(_cdc);
      final (s, codes) = scanners(b);
      await s.rescan();
      await settle();
      b.opened['COM3']!.send('9638');
      b.opened['COM3']!.send('5074');
      expect(codes, isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(codes, [('96385074', 'COM3')]);
    });

    test('a busy app: labels that waited together stay apart', () async {
      final b = _FakeBackend()..present.add(_cdc);
      final (s, codes) = scanners(b);
      await s.rescan();
      await settle();
      // No terminator; 300 ms apart at the scanner, together in the app.
      for (var i = 0; i < 3; i++) {
        b.opened['COM3']!.send('9638', 1000 + i * 300);
        b.opened['COM3']!.send('5074', 1010 + i * 300);
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(codes, List.filled(3, ('96385074', 'COM3')));
    });

    test('printers, scales, displays, modems and GPS are never opened',
        () async {
      final b = _FakeBackend()
        ..printers.add('COM1')
        ..present.addAll(const [
          DeskPort('COM1', label: 'Communications Port'),
          DeskPort('COM4', label: 'CAS Scale USB Serial'),
          DeskPort('COM5', label: 'Customer Display VFD'),
          DeskPort('COM6', label: 'Some device', kind: 'Modem'),
          DeskPort('CNCB0', label: 'com0com - serial port emulator'),
          DeskPort('COM8', label: 'u-blox GNSS receiver'),
          DeskPort('COM10',
              instance: r'BTHENUM\{00001101}_LOCALMFG&0000\7&2&0&_000000000000'),
        ]);
      final (s, _) = scanners(b);
      await s.rescan();
      await settle();
      expect(b.openCalls, isEmpty);
    });

    test('an unnamed scale is given back at its first message', () async {
      for (final message in [
        'ST,GS,+  0.500kg\r\n',
        '  1.250 kg\r\n',
        '+0012.5\r\n',
        '0.500\r\n',
      ]) {
        final b = _FakeBackend()..present.add(_adapter);
        final (s, codes) = scanners(b);
        await s.rescan();
        await settle();
        b.opened['COM7']!.send(message);
        expect(codes, isEmpty, reason: message);
        expect(b.opened['COM7']!.closed, isTrue);
        now += 600000;
        await s.rescan();
        expect(b.openCalls, hasLength(1), reason: 'left alone afterwards');
        b.unplug('COM7');
        await s.rescan();
        b.present.add(_adapter);
        await s.rescan();
        expect(b.openCalls, hasLength(2), reason: 'a new plug, a new look');
      }
    });

    test('another program in front: unknown ports are given back', () async {
      final b = _FakeBackend()..present.addAll([_cdc, _adapter]);
      final (s, _) = scanners(b);
      await s.rescan();
      await settle();
      s.active = false;
      expect(b.opened['COM7']!.closed, isTrue);
      expect(b.opened['COM3']!.closed, isFalse, reason: 'a named scanner');
      await s.rescan();
      expect(b.openCalls, hasLength(2));
      s.active = true;
      await settle();
      await settle();
      expect(s.listening.toSet(), {'COM3', 'COM7'});
    });

    test('a port that gave a real item number is remembered', () async {
      final b = _FakeBackend()..present.add(_adapter);
      final (s, _) = scanners(b);
      await s.rescan();
      await settle();
      b.opened['COM7']!.send('6281000000014\r');
      expect(_adapter.role, DeskPortRole.scanner);
      s.active = false;
      expect(b.opened['COM7']!.closed, isFalse);
    });

    test('a busy or distant port is asked less and less often', () async {
      final b = _FakeBackend()
        ..present.add(_spp)
        ..busy.add('COM9');
      final (s, _) = scanners(b);
      for (now = 0; now < 120000; now += 2000) {
        await s.rescan();
        await settle();
      }
      expect(b.openCalls.length, inInclusiveRange(3, 6));
      b.busy.clear();
      now += 60000;
      await s.rescan();
      await settle();
      expect(s.listening, ['COM9']);
    });

    test('an RS-232 scanner at another speed is found', () async {
      final b = _FakeBackend()..present.add(_adapter);
      final (s, codes) = scanners(b);
      await s.rescan();
      await settle();
      b.opened['COM7']!.bytes([0x80, 0x98, 0x00, 0xE6, 0x86, 0x0D]);
      await settle();
      expect(b.opened['COM7']!.baud, 115200);
      b.opened['COM7']!.send('96385074\r');
      expect(codes, [('96385074', 'COM7')]);
    });
  });

  group('the device behind the keys', () {
    const scanner = 11, hand = 22;
    final usage = {
      for (var c = 0; c < 10; c++) c: [0x0B, 2, 3, 4, 5, 6, 7, 8, 9, 10][c],
    };
    final digits = {
      for (var c = 0; c < 10; c++)
        c: LogicalKeyboardKey(0x30 + c),
    };

    Future<void> digit(WidgetTester t, int device, int d) async {
      DeskKeyboards.onRawKey(device, usage[d]!);
      await t.sendKeyDownEvent(digits[d]!, character: '$d');
      await t.sendKeyUpEvent(digits[d]!);
    }

    Future<void> type(WidgetTester t, int device, String code,
        {bool enter = true}) async {
      for (final ch in code.split('')) {
        await digit(t, device, int.parse(ch));
      }
      if (!enter) return;
      DeskKeyboards.onRawKey(device, 0x1C);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
    }

    void plug() => DeskKeyboards.setDevices([
          DeskKeyboard(scanner,
              path: r'\\?\HID#VID_0C2E&PID_0901#7&1', product: 'Honeywell 1400g'),
          DeskKeyboard(hand, path: r'\\?\HID#VID_046D&PID_C31C#6&2',
              product: 'Logitech USB Keyboard'),
        ]);

    testWidgets('a slow scanner is read: speed does not decide',
        (tester) async {
      DeskBarcode.maxGap = DeskBarcode.defaultMaxGap;
      _keysEvery(90);
      plug();
      final scans = await hostTarget(tester);
      await type(tester, scanner, '96385074');
      await tester.pump(const Duration(seconds: 1));
      expect(scans, ['96385074']);
    });

    testWidgets('a person\'s keyboard is never a scan when a scanner is there',
        (tester) async {
      plug();
      final scans = await hostTarget(tester);
      for (var i = 0; i < 6; i++) {
        DeskKeyboards.onRawKey(hand, 0x0E);
        await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      }
      await type(tester, hand, '96385074');
      await tester.pump(const Duration(seconds: 1));
      expect(scans, isEmpty);
      await type(tester, scanner, '96385074');
      await tester.pump(const Duration(seconds: 1));
      expect(scans, ['96385074']);
    });

    testWidgets('someone types while the scanner reads: both stay whole',
        (tester) async {
      plug();
      final scans = await hostTarget(tester);
      for (final (a, b) in const [(9, 1), (6, 2), (3, 3), (8, 4), (5, 5)]) {
        await digit(tester, scanner, a);
        await digit(tester, hand, b);
      }
      await type(tester, scanner, '074');
      await tester.pump(const Duration(seconds: 1));
      expect(scans, ['96385074']);
    });

    testWidgets('the same key held by a person at that moment is not lost',
        (tester) async {
      plug();
      final scans = await hostTarget(tester);
      await digit(tester, scanner, 9);
      DeskKeyboards.onRawKey(hand, usage[6]!);
      await tester.sendKeyDownEvent(digits[6]!, character: '6');
      // Windows calls the scanner's own «6» a repeat of the held one.
      DeskKeyboards.onRawKey(scanner, usage[6]!);
      await tester.sendKeyRepeatEvent(digits[6]!, character: '6');
      // The person's key repeating itself is theirs.
      DeskKeyboards.onRawKey(hand, usage[6]!);
      await tester.sendKeyRepeatEvent(digits[6]!, character: '6');
      await tester.sendKeyUpEvent(digits[6]!);
      await type(tester, scanner, '385074');
      await tester.pump(const Duration(seconds: 1));
      expect(scans, ['96385074']);
    });

    testWidgets('a scanner without Enter, and its short codes',
        (tester) async {
      plug();
      final scans = await hostTarget(tester);
      await type(tester, scanner, '96385074', enter: false);
      await tester.pump(const Duration(milliseconds: 300));
      await type(tester, scanner, '12', enter: false);
      await tester.pump(const Duration(milliseconds: 300));
      expect(scans, ['96385074', '12']);
    });

    testWidgets('an unnamed scanner is recognised after two labels',
        (tester) async {
      const id = 33;
      DeskKeyboards.setDevices([DeskKeyboard(id, path: 'generic', product: 'HID')]);
      final scans = await hostTarget(tester);
      await type(tester, id, '96385074');
      expect(DeskKeyboards.hasScanner, isFalse);
      fakeNow += 1000;
      await type(tester, id, '01234565');
      expect(DeskKeyboards.hasScanner, isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(scans, ['96385074', '01234565']);
    });

    testWidgets('keys the app was too busy to see in time: labels stay whole',
        (tester) async {
      plug();
      final scans = await hostTarget(tester);
      // Two labels without Enter, 400 ms apart, handled at one moment.
      var at = 1000;
      for (final code in ['96385074', '96385074']) {
        for (final ch in code.split('')) {
          final d = int.parse(ch);
          DeskKeyboards.onRawKey(scanner, usage[d]!, at: at += 3);
          await tester.sendKeyDownEvent(digits[d]!, character: ch);
          await tester.sendKeyUpEvent(digits[d]!);
        }
        at += 400;
      }
      await tester.pump(const Duration(seconds: 1));
      expect(scans, ['96385074', '96385074']);
    });

    testWidgets('outside a products screen the scanner simply types',
        (tester) async {
      plug();
      await tester.pumpWidget(
          const MaterialApp(home: Scaffold(body: TextField(autofocus: true))));
      DeskKeyboards.onRawKey(scanner, usage[5]!);
      expect(
        await tester.sendKeyDownEvent(digits[5]!, character: '5'),
        isFalse,
        reason: 'not taken from the field',
      );
      await tester.sendKeyUpEvent(digits[5]!);
    });

    testWidgets('GS sent as Ctrl+] is kept; Arabic layout reads Latin codes',
        (tester) async {
      plug();
      final labels = <DeskScan>[];
      await tester.pumpWidget(MaterialApp(
        home: DeskScanTarget(
            onLabel: labels.add, child: const Scaffold(body: SizedBox())),
      ));
      await type(tester, scanner, '0106281000000014', enter: false);
      await type(tester, scanner, '10', enter: false);
      // «A» with the Arabic layout on.
      DeskKeyboards.onRawKey(scanner, 0x1E);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA, character: 'ش');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      await type(tester, scanner, '7', enter: false);
      DeskKeyboards.onRawKey(scanner, 0x1D);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      DeskKeyboards.onRawKey(scanner, 0x1B);
      await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await type(tester, scanner, '17271231');
      await tester.pump(const Duration(seconds: 1));
      expect(labels.single.code, '6281000000014');
      expect(labels.single.gs1!.lot, 'a7');
      expect(labels.single.gs1!.expiry, DateTime(2027, 12, 31));
    });
  });

  group('one scan counts once, every real scan counts', () {
    void read(String source, String device, {int at = 5000, String code = '6281000000014'}) =>
        expect(DeskBarcode.submit(code, source: source, device: device, at: at), isTrue);

    testWidgets('two scanners, same product, same instant → both count',
        (tester) async {
      final scans = await hostTarget(tester);
      read('pos:1', 'A');
      read('keyboard:2', 'B');
      read('COM3', 'C', at: 5001);
      await tester.pump();
      expect(scans, hasLength(3));
    });

    testWidgets('a device Windows cannot name never loses a scan',
        (tester) async {
      final scans = await hostTarget(tester);
      read('COM3', '');
      read('keyboard', '');
      read('pos:1', 'A');
      await tester.pump();
      expect(scans, hasLength(3));
    });

    testWidgets('one scan on two channels of one device → once',
        (tester) async {
      final scans = await hostTarget(tester);
      read('COM3', 'A');
      read('keyboard:7', 'A', at: 5300); // typing is slower than 120 ms
      await tester.pump();
      expect(scans, hasLength(1));
    });

    testWidgets('a long label typed for seconds is still the same scan',
        (tester) async {
      final scans = await hostTarget(tester);
      final qr = '${'FY-QR-' * 30}1';
      read('COM3', 'A', at: 5000, code: qr);
      expect(
        DeskBarcode.submit(qr, source: 'keyboard:7', device: 'A', from: 5200, at: 14000),
        isTrue,
      );
      // Read again later, on both channels: another scan, once.
      read('COM3', 'A', at: 16000, code: qr);
      DeskBarcode.submit(qr, source: 'keyboard:7', device: 'A', from: 16200, at: 25000);
      await tester.pump();
      expect(scans, hasLength(2));
    });

    testWidgets('typed keys carry when the label began', (tester) async {
      final scans = await hostTarget(tester);
      DeskKeyboards.setDevices([
        DeskKeyboard(11, path: 'p11', product: 'Barcode Scanner', device: 'A'),
      ]);
      const code = '1234567890123456789012345678901234567890';
      read('COM3', 'A', at: 9000, code: code);
      const usage = [0x0B, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A];
      final keys = [
        LogicalKeyboardKey.digit0, LogicalKeyboardKey.digit1, LogicalKeyboardKey.digit2, //
        LogicalKeyboardKey.digit3, LogicalKeyboardKey.digit4, LogicalKeyboardKey.digit5,
        LogicalKeyboardKey.digit6, LogicalKeyboardKey.digit7, LogicalKeyboardKey.digit8,
        LogicalKeyboardKey.digit9,
      ];
      var at = 9100;
      for (final c in code.split('').map(int.parse)) {
        DeskKeyboards.onRawKey(11, usage[c], at: at += 90); // 3.6 s in all
        await tester.sendKeyEvent(keys[c], character: '$c');
      }
      await tester.pump(const Duration(seconds: 1));
      expect(scans, [code]);
    });

    testWidgets('fast repeats on both channels: one per scan, in any order',
        (tester) async {
      final scans = await hostTarget(tester);
      for (var i = 0; i < 5; i++) {
        read('COM3', 'A', at: 5000 + i * 60);
      }
      for (var i = 0; i < 5; i++) {
        read('keyboard:7', 'A', at: 5050 + i * 90);
      }
      for (var i = 0; i < 4; i++) {
        read(i.isEven ? 'COM3' : 'keyboard:7', 'A', at: 20000 + i * 10);
        read(i.isEven ? 'keyboard:7' : 'COM3', 'A', at: 20005 + i * 10);
      }
      await tester.pump();
      expect(scans, hasLength(9));
    });

    testWidgets('the two channels may write one label differently',
        (tester) async {
      final scans = await hostTarget(tester);
      read('pos:1', 'A', code: '01062810000000141726123110AB7\x1D21S1');
      read('keyboard:7', 'A', code: ']C101062810000000141726123110AB721S1');
      read('pos:1', 'A', code: '036000291452');
      read('keyboard:7', 'A', code: '0036000291452');
      await tester.pump();
      expect(scans, hasLength(2));
    });

    testWidgets('stored scans sent together by one scanner all count',
        (tester) async {
      final scans = await hostTarget(tester);
      for (var i = 0; i < 5; i++) {
        read('COM3', 'A');
      }
      await tester.pump();
      expect(scans, hasLength(5));
    });

    testWidgets('two keyboard scanners of one model at once', (tester) async {
      final scans = await hostTarget(tester);
      DeskKeyboards.setDevices([
        for (final (id, d) in [(11, 'A'), (12, 'B')])
          DeskKeyboard(id, path: 'p$id', product: 'Barcode Scanner', device: d),
      ]);
      const codes = {9: 0x0A, 6: 0x07, 3: 0x04, 8: 0x09, 5: 0x06, 0: 0x0B, 7: 0x08, 4: 0x05};
      const keys = {
        9: LogicalKeyboardKey.digit9, 6: LogicalKeyboardKey.digit6, 3: LogicalKeyboardKey.digit3, //
        8: LogicalKeyboardKey.digit8, 5: LogicalKeyboardKey.digit5, 0: LogicalKeyboardKey.digit0,
        7: LogicalKeyboardKey.digit7, 4: LogicalKeyboardKey.digit4,
      };
      for (final n in [9, 6, 3, 8, 5, 0, 7, 4]) {
        for (final id in [11, 12]) {
          DeskKeyboards.onRawKey(id, codes[n]!, at: 9000);
          await tester.sendKeyEvent(keys[n]!, character: '$n');
        }
      }
      await tester.pump(const Duration(seconds: 1));
      expect(scans, ['96385074', '96385074']);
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
