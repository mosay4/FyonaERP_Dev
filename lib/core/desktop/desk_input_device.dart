import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'desk_scan.dart';

/// Makers whose USB products are scanners (USB-IF vendor ids).
const _scannerMakers = {
  '05E0', // Symbol / Zebra
  '0C2E', // Honeywell / Metrologic
  '0536', // Hand Held Products (Honeywell)
  '05F9', // Datalogic / PSC
  '080C', // Datalogic
  '065A', // Opticon
  '1EAB', // Newland
};

final _scannerName = RegExp(
  r'bar.?code|scanner|\bscan\b|imager|honeywell|metrologic|datalogic|newland|'
  r'opticon|symbol tech|\bqr\b|\b[12]d reader',
  caseSensitive: false,
);

final _vid = RegExp(r'VID[_&](?:[0-9A-F]{4})?([0-9A-F]{4})');

/// The device says itself that it is a barcode scanner.
bool deskNamesScanner(String path, String name) {
  final vid = _vid.firstMatch(path.toUpperCase())?[1];
  return (vid != null && _scannerMakers.contains(vid)) ||
      _scannerName.hasMatch(name);
}

/// Ids of devices this computer has learned to be scanners (kept on the
/// computer only; a hardware id, nothing of the merchant's).
class DeskLearnedDevices {
  DeskLearnedDevices._();
  static const _key = 'desk_scanner_devices';
  static final ids = <String>{};
  static final changed = ValueNotifier<int>(0);

  static Future<void> load() async {
    try {
      ids.addAll(
        (await SharedPreferences.getInstance()).getStringList(_key) ??
            const [],
      );
      changed.value++;
    } catch (_) {}
  }

  static void add(String id) {
    if (id.isEmpty || !ids.add(id)) return;
    _save();
  }

  static void remove(String id) {
    if (ids.remove(id)) _save();
  }

  static void _save() {
    final list = ids.toList();
    unawaited(() async {
      try {
        await (await SharedPreferences.getInstance()).setStringList(_key, list);
      } catch (_) {}
    }());
  }
}

/// One keyboard-type device: a person's keyboard, or a scanner that types.
class DeskKeyboard {
  DeskKeyboard(
    this.id, {
    this.path = '',
    this.product = '',
    this.device = '',
  });

  final int id;
  final String path;
  final String product;

  /// The physical device (the same for every channel of one scanner).
  final String device;

  /// The device itself says what it is.
  bool get named => deskNamesScanner(path, product);

  /// It ends its labels with Enter or Tab (seen once): no need to guess the
  /// end of a label by a pause.
  bool endsLabels = false;

  int _scans = 0;
  int _slow = 0;

  /// A person has been seen typing on it.
  bool get human => _human;
  bool _human = false;

  bool get isScanner =>
      named || (!_human && DeskLearnedDevices.ids.contains(path));

  /// A whole label arrived from it. Twice without anybody typing on it: it
  /// is a scanner, whatever its name.
  void sawScan() {
    endsLabels = true;
    _slow = 0;
    if (_human || path.isEmpty) return;
    if (++_scans >= 2) DeskLearnedDevices.add(path);
  }

  /// Keys no scanner sends, or several keys at a person's pace.
  void sawHand({bool certain = false}) {
    if (_human) return;
    _slow = certain ? 5 : _slow + 1;
    if (_slow < 5) return;
    _human = true;
    if (path.isNotEmpty) DeskLearnedDevices.remove(path);
  }
}

/// Which device is behind each key (Windows only: Raw Input names it a moment
/// before the key itself arrives).
class DeskKeyboards {
  DeskKeyboards._();

  static final _devices = <int, DeskKeyboard>{};
  static final _pending = <(int, int, int, int?)>[]; // device, usage, when, at

  /// When Windows got the key [take] last named (null when not known): a
  /// busy app handles keys late, and a label must not look torn or repeated.
  static int? takenAt;
  static final _watch = Stopwatch()..start();

  static Iterable<DeskKeyboard> get all => _devices.values;

  /// A separate scanner is connected, so the person's keyboard is not one.
  static bool get hasScanner => _devices.values.any((d) => d.isScanner);

  static void setDevices(List<DeskKeyboard> list) {
    final keep = {for (final d in list) d.id: d};
    _devices.removeWhere((id, _) => id != 0 && !keep.containsKey(id));
    for (final d in list) {
      // Known only by its number until now (a key came before the list), or
      // the number belongs to another device since.
      final known = _devices[d.id];
      if (known == null || known.path != d.path) _devices[d.id] = d;
    }
  }

  /// A key went down on device [id].
  static void onRawKey(
    int id,
    int scanCode, {
    bool extended = false,
    int? at,
  }) {
    final usage = deskUsageOfScanCode(scanCode, extended: extended);
    if (usage == null) return;
    final now = _watch.elapsedMilliseconds;
    _pending
      ..removeWhere((e) => now - e.$3 > 2000)
      ..add((id, usage, now, at));
  }

  /// The device behind the key that just arrived; null when unknown.
  static DeskKeyboard? take(PhysicalKeyboardKey key) {
    takenAt = null;
    final usage = key.usbHidUsage & 0xFFFF;
    final at = _pending.indexWhere((e) => e.$2 == usage);
    if (at < 0) return null;
    final id = _pending[at].$1;
    takenAt = _pending[at].$4;
    _pending.removeRange(0, at + 1);
    return _devices.putIfAbsent(id, () => DeskKeyboard(id));
  }

  /// For tests.
  static void reset() {
    _devices.clear();
    _pending.clear();
    takenAt = null;
  }
}

/// Set-1 scan code → USB HID usage (the numbering of PhysicalKeyboardKey).
int? deskUsageOfScanCode(int code, {bool extended = false}) {
  if (extended) {
    return const {
      0x1C: 0x58, 0x1D: 0xE4, 0x35: 0x54, 0x38: 0xE6, 0x47: 0x4A, //
      0x48: 0x52, 0x49: 0x4B, 0x4B: 0x50, 0x4D: 0x4F, 0x4F: 0x4D,
      0x50: 0x51, 0x51: 0x4E, 0x52: 0x49, 0x53: 0x4C,
    }[code];
  }
  const table = <int>[
    0, 0x29, 0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, //
    0x2D, 0x2E, 0x2A, 0x2B, 0x14, 0x1A, 0x08, 0x15, 0x17, 0x1C, 0x18, 0x0C,
    0x12, 0x13, 0x2F, 0x30, 0x28, 0xE0, 0x04, 0x16, 0x07, 0x09, 0x0A, 0x0B,
    0x0D, 0x0E, 0x0F, 0x33, 0x34, 0x35, 0xE1, 0x31, 0x1D, 0x1B, 0x06, 0x19,
    0x05, 0x11, 0x10, 0x36, 0x37, 0x38, 0xE5, 0x55, 0xE2, 0x2C, 0x39, 0x3A,
    0x3B, 0x3C, 0x3D, 0x3E, 0x3F, 0x40, 0x41, 0x42, 0x43, 0x53, 0x47, 0x5F,
    0x60, 0x61, 0x56, 0x5C, 0x5D, 0x5E, 0x57, 0x59, 0x5A, 0x5B, 0x62, 0x63,
  ];
  if (code == 0x56) return 0x64;
  if (code <= 0 || code >= table.length) return null;
  return table[code];
}

/// The character a scanner meant by this key (scanners type as a US
/// keyboard), for when Windows is set to another language: with the Arabic
/// layout on, «AB12» would otherwise arrive as «لاِ12».
String? deskUsCharacter(PhysicalKeyboardKey key, {required bool shift}) {
  final u = key.usbHidUsage & 0xFFFF;
  if (u >= 0x04 && u <= 0x1D) {
    final c = String.fromCharCode(0x61 + u - 0x04);
    return shift ? c.toUpperCase() : c;
  }
  if (u >= 0x1E && u <= 0x27) {
    return (shift ? '!@#\$%^&*()' : '1234567890')[u - 0x1E];
  }
  const plain = {
    0x2C: ' ', 0x2D: '-', 0x2E: '=', 0x2F: '[', 0x30: ']', 0x31: '\\', //
    0x33: ';', 0x34: "'", 0x35: '`', 0x36: ',', 0x37: '.', 0x38: '/',
  };
  const shifted = {
    0x2C: ' ', 0x2D: '_', 0x2E: '+', 0x2F: '{', 0x30: '}', 0x31: '|', //
    0x33: ':', 0x34: '"', 0x35: '~', 0x36: '<', 0x37: '>', 0x38: '?',
  };
  return (shift ? shifted : plain)[u];
}

/// The Windows side (windows/runner/desk_scanner.cpp).
class DeskScannerChannel {
  DeskScannerChannel._();
  static const _channel = MethodChannel('fyona/desk_scanner');

  /// FYONA is the program in front.
  static final active = ValueNotifier<bool>(true);

  /// HID POS scanners and what became of each («listening», «busy»…).
  static final posScanners = ValueNotifier<Map<String, String>>(const {});

  static Future<void> start({
    required void Function(
      String raw,
      String symbology,
      String scanner,
      String device,
      int? at,
    )
    onPos,
    required void Function() onDevices,
  }) async {
    _channel.setMethodCallHandler((call) async {
      final a = (call.arguments as Map?) ?? const {};
      switch (call.method) {
        case 'key':
          DeskKeyboards.onRawKey(
            a['id'] as int,
            a['code'] as int,
            extended: a['ext'] == true,
            at: a['at'] as int?,
          );
        case 'pos':
          onPos(
            deskDecodeBytes(a['data'] as Uint8List),
            '${a['symbology']}',
            '${a['device']}',
            '${a['physical'] ?? ''}',
            a['at'] as int?,
          );
        case 'posState':
          final id = '${a['device']}', state = '${a['state']}';
          if (id.isEmpty) break;
          final next = {...posScanners.value};
          state == 'gone' ? next.remove(id) : next[id] = state;
          posScanners.value = next;
        case 'devices':
          onDevices();
        case 'active':
          active.value = a['active'] == true;
      }
      return null;
    });
    try {
      active.value = await _channel.invokeMethod<bool>('start') ?? true;
      await refreshKeyboards();
    } on MissingPluginException {
      // Not Windows: keyboard-type scanners still work by their typing.
    }
  }

  static Future<void> refreshKeyboards() async {
    final list = await _list('keyboards');
    DeskKeyboards.setDevices([
      for (final d in list)
        DeskKeyboard(
          d['id'] as int,
          path: '${d['path']}',
          product: '${d['product']}',
          device: '${d['physical'] ?? ''}',
        ),
    ]);
  }

  static Future<List<Map>> comPorts() => _list('comPorts');

  static Future<List<Map>> _list(String method) async {
    try {
      final list = await _channel.invokeListMethod<Object?>(method);
      return [...?list?.whereType<Map>()];
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }
}
