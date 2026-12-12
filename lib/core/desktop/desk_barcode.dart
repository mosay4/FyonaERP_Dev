import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'desk_input_device.dart';
import 'desk_scan.dart';
import 'desk_serial_scanner.dart';
import 'desktop_edition.dart';

export 'desk_scan.dart';

/// A barcode scanner on the computer (owner 11-12): nothing to switch on.
///
/// * HID POS scanners report through Windows' own scanner API;
/// * COM-port scanners (Virtual COM, RS-232, Bluetooth SPP) through
///   [DeskSerialScanners];
/// * keyboard-type scanners type. Windows says which device each key came
///   from ([DeskKeyboards]), so a device known to be a scanner is read
///   whatever its speed and its keys never reach a text field; a person's
///   keyboard is left alone. Where the device is not known yet, a burst no
///   person can type, ended by Enter or Tab, is a scan.
///
/// The label goes to the screen on top that accepts scans
/// ([DeskScanTarget]): the sale / purchase invoice adds the product, returns
/// tick it, invoices open the scanned invoice, inventory opens the product…
class DeskBarcode {
  DeskBarcode._();

  /// The longest pause between two characters of an unknown device.
  static const defaultMaxGap = Duration(milliseconds: 45);
  static Duration maxGap = defaultMaxGap;

  /// A known scanner that sends no Enter: the label ends with this pause.
  static const scannerPause = Duration(milliseconds: 250);

  /// The longest pause inside a label of a scanner that does send Enter
  /// (slow Bluetooth).
  static const scannerGap = Duration(milliseconds: 600);

  /// The shortest code accepted from an unknown device.
  static const minLength = 4;

  /// From a person's keyboard (a scanner sharing its cable), a label has to
  /// be longer to be believed.
  static const minLengthShared = 6;

  static final _targets = <_DeskScanTargetState>[];
  static final _bursts = <int, _Burst>{};

  static DeskSerialScanners? _serial;
  static bool _started = false;

  /// Listens once (re-attached if the keyboard's handlers were reset).
  static void _ensureInstalled() {
    HardwareKeyboard.instance
      ..removeHandler(_onKey)
      ..addHandler(_onKey);
    if (_started || !deskSerialAvailable) return;
    _started = true;
    unawaited(_startWindows());
  }

  static Future<void> _startWindows() async {
    await DeskLearnedDevices.load();
    final serial = _serial = DeskSerialScanners(
      WindowsSerialBackend(),
      (label, port, at) =>
          submit(label, source: port.name, device: port.device, at: at),
    );
    Timer? soon;
    await DeskScannerChannel.start(
      onPos: (raw, symbology, scanner, device, at) => submit(
        raw,
        source: 'pos:$scanner',
        device: device,
        symbology: symbology,
        at: at,
      ),
      onDevices: () {
        // Windows announces one plug many times.
        soon?.cancel();
        soon = Timer(const Duration(milliseconds: 250), () {
          unawaited(DeskScannerChannel.refreshKeyboards());
          unawaited(serial.rescan());
        });
      },
    );
    serial.active = DeskScannerChannel.active.value;
    DeskScannerChannel.active.addListener(
      () => serial.active = DeskScannerChannel.active.value,
    );
    serial.start();
  }

  /// COM ports in use now (for checks).
  static Iterable<String> get ports => _serial?.listening ?? const [];

  /// The clock [submit] uses (tests replace it).
  @visibleForTesting
  static int Function() clockMs = realMs;

  /// The clock between two keys (tests replace it).
  @visibleForTesting
  static int Function() keyMs = realMs;
  @visibleForTesting
  static int realMs() => DateTime.now().millisecondsSinceEpoch;

  /// Labels already counted, from devices that could send them again on
  /// another of their channels.
  static final _counted = <_Counted>[];

  /// Second copies left out so far (for checks).
  static int copies = 0;

  /// How late the other channel of a device may be, from the end of the
  /// first copy to the first character of the second (typing a long label
  /// takes seconds).
  static const _channelLag = 2000;

  /// One label read by any scanner → the screen on top. Every scan counts,
  /// also the same product read by two scanners at the same instant. Only
  /// the second copy of one scan is left out: some scanners send each label
  /// on two channels (say as a keyboard and on a COM port). [device] is the
  /// physical device behind [source] as Windows knows it, and each label of
  /// one channel stands for exactly one label of the other, so fast repeats
  /// all count. Without a known device nothing is ever left out.
  /// [at] is when the label was read: a busy app may handle many together;
  /// [from] is when its first character came, for a channel that types.
  /// Returns whether a screen took it.
  static bool submit(
    String raw, {
    String source = 'keyboard',
    String device = '',
    String symbology = '',
    int? at,
    int? from,
  }) {
    final scan = DeskScan.parse(raw, symbology: symbology);
    if (scan.code.isEmpty) return false;
    final now = at ?? clockMs();
    final start = from != null && from < now ? from : now;
    final label = _sameLabel(scan);
    if (device.isNotEmpty) {
      _counted.removeWhere(
        (c) => start - c.at > _channelLag || c.from - now > _channelLag,
      );
      for (final c in _counted) {
        if (c.device == device && c.label == label && c.channels.add(source)) {
          copies++;
          return true;
        }
      }
    }
    final target = _current();
    if (target == null) return false;
    if (device.isNotEmpty) {
      _counted.add(_Counted(device, label, start, now, {source}));
    }
    target._deliver(scan);
    return true;
  }

  /// One printed label, however a channel writes it: with or without the
  /// separators, an item number in its short or long form.
  static String _sameLabel(DeskScan scan) => scan.gs1 == null && gtinValid(scan.code)
      ? scan.code.padLeft(14, '0')
      : scan.raw.replaceAll(RegExp(r'[\x00-\x20]'), '');

  /// For tests: forget any half-read burst.
  @visibleForTesting
  static void reset() {
    for (final b in _bursts.values) {
      b.clear();
    }
    _bursts.clear();
  }

  /// For tests: forget the last delivered label and the devices too.
  @visibleForTesting
  static void resetAll() {
    reset();
    DeskKeyboards.reset();
    DeskLearnedDevices.ids.clear();
    _counted.clear();
  }

  static final _modifiers = {
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.altGraph,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
    LogicalKeyboardKey.capsLock,
    LogicalKeyboardKey.numLock,
  };

  static bool _onKey(KeyEvent e) {
    if (e is KeyUpEvent) return _onAltUp(e);
    final device = DeskKeyboards.take(e.physicalKey);
    // A key held down on a keyboard is no label. But when a person holds the
    // very key the scanner sends, Windows reports the scanner's as a repeat:
    // that one is a character of the label.
    if (e is KeyRepeatEvent && !(device?.isScanner ?? false)) return false;
    final key = e.logicalKey;
    final b = _bursts.putIfAbsent(device?.id ?? -1, _Burst.new);
    b.device = device;
    final scanner = device?.isScanner ?? false;
    // Only a scan when a screen takes it: elsewhere (the barcode field of
    // the product form) the scanner simply types.
    final target = _current();
    final swallow = scanner && target != null;
    if (_modifiers.contains(key)) return swallow;

    final now = DeskKeyboards.takenAt ?? keyMs();
    final gap = b.lastMs == null ? null : now - b.lastMs!;
    final pause = (device?.endsLabels ?? false) ? scannerGap : scannerPause;
    final limit = scanner && pause > maxGap ? pause : maxGap;
    final gapOk = gap != null && gap <= limit.inMilliseconds;

    final kb = HardwareKeyboard.instance;
    if (kb.isAltPressed) {
      // «Alt + 029»: how some scanners send characters a keyboard lacks.
      final digit = _keypad[e.physicalKey];
      if (digit != null && (scanner || gapOk)) {
        b
          ..alt = '${b.alt}$digit'
          ..lastMs = now;
        return swallow;
      }
    }
    if (kb.isControlPressed || kb.isAltPressed || kb.isMetaPressed) {
      // Ctrl+] is the GS separator of GS1 labels, in the middle of a label.
      if (kb.isControlPressed &&
          e.physicalKey == PhysicalKeyboardKey.bracketRight &&
          gapOk &&
          b.text.isNotEmpty) {
        b
          ..add(DeskScan.separator)
          ..lastMs = now;
        return true;
      }
      if (!scanner && !gapOk) {
        b.clear();
        device?.sawHand();
      }
      return swallow;
    }

    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.tab) {
      final label = b.label;
      final typed = b.typed.toString();
      final lastMs = b.lastMs;
      b.clear();
      if (target == null) return false;
      if (scanner) device!.endsLabels = true;
      // A scanner's Enter never presses a button of the screen, even when it
      // arrives late.
      if (!gapOk || !_isLabel(label, device)) {
        // The pause had ended the label, before the app had time to see it.
        if (scanner && label.isNotEmpty) {
          _read(label, device, lastMs, b.startMs);
        }
        return scanner;
      }
      if (!scanner) _takeBackFromField(typed);
      device?.sawScan();
      _read(label, device, now, b.startMs);
      return true; // the Enter is the scanner's, not the form's
    }

    final ch = e.character;
    if (ch == null || ch.isEmpty || ch.codeUnitAt(0) < 0x20) {
      if (!scanner) {
        b.clear();
        device?.sawHand(certain: true);
      }
      return false;
    }
    if (!gapOk) {
      if (gap != null && gap > 120 && gap < 2000) device?.sawHand();
      final label = b.label;
      final lastMs = b.lastMs;
      b.clear();
      if (swallow && _isLabel(label, device)) {
        _read(label, device, lastMs, b.startMs);
      }
    }
    if (b.text.isEmpty) b.startMs = now;
    b
      ..text.write(ch)
      ..latin.write(
        deskUsCharacter(e.physicalKey, shift: kb.isShiftPressed) ?? ch,
      )
      ..typed.write(ch)
      ..lastMs = now;
    if (swallow) {
      b.idle?.cancel();
      b.idle = deskPause(pause, (t) => b.idle = t, () {
        final label = b.label;
        b.clear();
        if (_isLabel(label, device)) {
          _read(label, device, now, b.startMs);
        }
      });
    }
    return swallow;
  }

  static bool _onAltUp(KeyUpEvent e) {
    if (e.logicalKey != LogicalKeyboardKey.altLeft &&
        e.logicalKey != LogicalKeyboardKey.altRight) {
      return false;
    }
    for (final b in _bursts.values) {
      if (b.alt.isEmpty) continue;
      final code = int.tryParse(b.alt) ?? 0;
      b.alt = '';
      if (code > 0 && code < 0x10FFFF) {
        b
          ..add(String.fromCharCode(code))
          ..lastMs = DeskKeyboards.takenAt ?? keyMs();
      }
    }
    return false;
  }

  static void _read(String label, DeskKeyboard? device, int? at, int? from) =>
      submit(
    label,
    source: device == null ? 'keyboard' : 'keyboard:${device.id}',
    device: device?.device ?? '',
    at: at,
    from: from,
  );

  static bool _isLabel(String label, DeskKeyboard? device) {
    final length = label.trim().length;
    if (device == null) return length >= minLength;
    if (device.isScanner) return length > 0;
    if (!device.human) return length >= minLength;
    // A person types here. With a scanner of its own connected, this
    // keyboard is never one.
    return !DeskKeyboards.hasScanner && length >= minLengthShared;
  }

  static final _keypad = {
    PhysicalKeyboardKey.numpad0: 0,
    PhysicalKeyboardKey.numpad1: 1,
    PhysicalKeyboardKey.numpad2: 2,
    PhysicalKeyboardKey.numpad3: 3,
    PhysicalKeyboardKey.numpad4: 4,
    PhysicalKeyboardKey.numpad5: 5,
    PhysicalKeyboardKey.numpad6: 6,
    PhysicalKeyboardKey.numpad7: 7,
    PhysicalKeyboardKey.numpad8: 8,
    PhysicalKeyboardKey.numpad9: 9,
  };

  static _DeskScanTargetState? _current() {
    for (final t in _targets.reversed) {
      if (!t.mounted) continue;
      final route = ModalRoute.of(t.context);
      if (route != null && !route.isCurrent) continue;
      return t;
    }
    return null;
  }

  /// The burst also landed in the focused field (if any): take it out.
  static void _takeBackFromField(String typed) {
    var done = false;
    void strip() {
      if (done) return;
      final ctx = FocusManager.instance.primaryFocus?.context;
      final state = ctx?.findAncestorStateOfType<EditableTextState>();
      if (state == null || !state.mounted) return;
      final c = state.widget.controller;
      final text = c.text;
      if (typed.isEmpty || !text.endsWith(typed)) return;
      done = true;
      final rest = text.substring(0, text.length - typed.length);
      c.value = TextEditingValue(
        text: rest,
        selection: TextSelection.collapsed(offset: rest.length),
      );
    }

    strip();
    // Text input may land a moment after the key events.
    Timer(const Duration(milliseconds: 70), strip);
  }
}

/// A label counted once, and the channels of its device that have sent it.
class _Counted {
  _Counted(this.device, this.label, this.from, this.at, this.channels);
  final String device;
  final String label;
  final int from;
  final int at;
  final Set<String> channels;
}

/// The characters one device is sending.
class _Burst {
  DeskKeyboard? device;
  final text = StringBuffer(); // as Windows' keyboard language reads it
  final latin = StringBuffer(); // the same keys on a US keyboard
  final typed = StringBuffer(); // what landed in a field
  String alt = '';
  int? lastMs;
  int? startMs; // the first character; kept until the next label begins
  Timer? idle;

  void add(String s) {
    text.write(s);
    latin.write(s);
  }

  static final _arabic = RegExp(r'[\u0600-\u06FF\uFB50-\uFEFC]');
  static final _latin = RegExp('[A-Za-z]');

  /// What the label says. Scanners type as a US keyboard: with Windows set
  /// to Arabic «AB12» arrives as «شلا12», every letter Arabic.
  String get label {
    final s = text.toString();
    return _arabic.hasMatch(s) && !_latin.hasMatch(s) ? latin.toString() : s;
  }

  void clear() {
    text.clear();
    latin.clear();
    typed.clear();
    alt = '';
    lastMs = null;
    idle?.cancel();
  }
}

/// Marks a screen that takes scans from a barcode scanner (computer only;
/// on phones it is just [child]).
class DeskScanTarget extends StatefulWidget {
  const DeskScanTarget({
    super.key,
    this.onScan,
    this.onLabel,
    required this.child,
  });

  /// The product (or invoice) code.
  final FutureOr<void> Function(String code)? onScan;

  /// The whole label, for screens that also keep its batch and dates.
  final FutureOr<void> Function(DeskScan scan)? onLabel;
  final Widget child;

  @override
  State<DeskScanTarget> createState() => _DeskScanTargetState();
}

class _DeskScanTargetState extends State<DeskScanTarget> {
  @override
  void initState() {
    super.initState();
    if (!DesktopEdition.enabled) return;
    DeskBarcode._ensureInstalled();
    DeskBarcode._targets.add(this);
  }

  Future<void> _queue = Future.value();

  /// Scans are handled one after another, in order: a fast series of the
  /// same product adds up on one line and none is lost.
  void _deliver(DeskScan scan) {
    _queue = _queue.then((_) async {
      if (!mounted) return;
      try {
        await widget.onLabel?.call(scan);
        await widget.onScan?.call(scan.code);
      } catch (_) {}
    });
  }

  @override
  void dispose() {
    DeskBarcode._targets.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Camera-scan buttons exist on phones only: the computer reads a plugged-in
/// scanner automatically (owner 11-12).
bool get deskHidesCameraScan => DesktopEdition.enabled;
