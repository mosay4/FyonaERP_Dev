import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'desk_serial_scanner.dart';
import 'desktop_edition.dart';

/// A USB / Bluetooth barcode scanner on the computer (owner 11-12).
///
/// Scanners type like a keyboard — but far faster than a person — and end
/// with Enter (some with Tab). Nothing to switch on: once the scanner is
/// plugged in, a fast burst of characters ending in Enter is a scan, and it
/// goes to the screen on top that accepts scans ([DeskScanTarget]): the sale
/// / purchase invoice adds the product, returns tick it, invoices open the
/// scanned invoice, inventory opens the product… without any window.
///
/// Typing by hand is never a scan (people are slower than [maxGap]), so the
/// normal fields and the manual pickers work exactly as before. If a text
/// field had focus, the scanned characters are taken back out of it.
class DeskBarcode {
  DeskBarcode._();

  /// The longest pause between two scanner characters.
  static const defaultMaxGap = Duration(milliseconds: 45);
  static Duration maxGap = defaultMaxGap;

  /// The shortest code accepted as a scan.
  static const minLength = 4;

  static final _targets = <_DeskScanTargetState>[];
  static final _clock = Stopwatch()..start();
  static final _buf = StringBuffer();
  static int? _lastMs;

  static DeskSerialScanners? _serial;

  /// Listens once (re-attached if the keyboard's handlers were reset).
  /// On Windows the COM-port scanners (Virtual COM, RS-232, Bluetooth SPP)
  /// are watched too.
  static void _ensureInstalled() {
    HardwareKeyboard.instance
      ..removeHandler(_onKey)
      ..addHandler(_onKey);
    if (_serial == null && deskSerialAvailable) {
      _serial = DeskSerialScanners(
        WindowsSerialBackend(),
        (code, port) => submit(code, source: port),
      )..start();
    }
  }

  /// The clock [submit] uses (tests replace it).
  @visibleForTesting
  static int Function() clockMs = _realMs;
  static int _realMs() => _clock.elapsedMilliseconds;

  static String? _lastCode;
  static String? _lastSource;
  static int _lastAt = -100000;

  /// One code read by any scanner (keyboard-type or COM port) → the screen
  /// on top. The same code twice from two channels of one device (some
  /// send both) or an echo a few ms later counts once; a real second scan
  /// (scanners need ≥ 150 ms between reads) always counts. Returns whether
  /// a screen took it.
  static bool submit(String raw, {String source = 'keyboard'}) {
    final code = deskCleanScan(raw);
    if (code.length < minLength) return false;
    final now = clockMs();
    final dt = now - _lastAt;
    if (code == _lastCode && ((source != _lastSource && dt < 120) || dt < 30)) {
      return true;
    }
    final target = _current();
    if (target == null) return false;
    _lastCode = code;
    _lastSource = source;
    _lastAt = now;
    target._deliver(code);
    return true;
  }

  /// For tests: forget any half-read burst.
  @visibleForTesting
  static void reset() {
    _buf.clear();
    _lastMs = null;
  }

  /// For tests: forget the last delivered code too.
  @visibleForTesting
  static void resetAll() {
    reset();
    _lastCode = _lastSource = null;
    _lastAt = -100000;
  }

  static bool _onKey(KeyEvent e) {
    if (e is! KeyDownEvent) return false;
    final now = _clock.elapsedMilliseconds;
    final key = e.logicalKey;
    final kb = HardwareKeyboard.instance;
    if (kb.isControlPressed || kb.isAltPressed || kb.isMetaPressed) {
      reset();
      return false;
    }
    final gapOk = _lastMs != null && now - _lastMs! <= maxGap.inMilliseconds;
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.tab) {
      final typed = _buf.toString();
      final code = deskCleanScan(typed);
      reset();
      if (!gapOk || code.length < minLength) return false;
      if (_current() == null) return false;
      _takeBackFromField(typed.trim());
      submit(code);
      return true; // the Enter is the scanner's, not the form's
    }
    final ch = e.character;
    // Shift and other keys without a character do not break a burst.
    if (ch == null || ch.isEmpty || ch.codeUnitAt(0) < 0x20) return false;
    if (!gapOk) _buf.clear();
    _buf.write(ch);
    _lastMs = now;
    return false;
  }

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
  static void _takeBackFromField(String code) {
    void strip() {
      final ctx = FocusManager.instance.primaryFocus?.context;
      final state = ctx?.findAncestorStateOfType<EditableTextState>();
      if (state == null || !state.mounted) return;
      final c = state.widget.controller;
      final text = c.text;
      if (!text.endsWith(code)) return;
      final rest = text.substring(0, text.length - code.length);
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

/// Marks a screen that takes scans from a barcode scanner (computer only;
/// on phones it is just [child]).
class DeskScanTarget extends StatefulWidget {
  const DeskScanTarget({super.key, required this.onScan, required this.child});

  final FutureOr<void> Function(String code) onScan;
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
  void _deliver(String code) {
    _queue = _queue.then((_) async {
      if (!mounted) return;
      try {
        await widget.onScan(code);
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
