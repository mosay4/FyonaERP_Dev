import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:win32/win32.dart';

import 'desk_input_device.dart';
import 'desk_scan.dart';

/// Scanners that are not a keyboard (owner 11-12): USB Virtual COM
/// (CDC / serial mode), RS-232 through an adapter and Bluetooth SPP all
/// appear in Windows as a COM port.
///
/// A COM port can be anything — a scale, a customer display, a cash drawer —
/// and only one program may hold it. So every port is looked at first
/// ([DeskPort.role]) and:
/// * a port that says it is something else is never opened;
/// * a port that could be anything is only listened to while FYONA is the
///   program in front, nothing is ever written to it, and it is given back
///   at once if what it sends is not a barcode;
/// * a port in use by another program stays with that program.
class DeskPort {
  const DeskPort(
    this.name, {
    this.instance = '',
    this.label = '',
    this.hardware = '',
    this.kind = '',
    this.device = '',
  });

  factory DeskPort.fromWindows(Map<dynamic, dynamic> m) => DeskPort(
    '${m['port']}'.toUpperCase(),
    instance: '${m['instance']}',
    label: '${m['reported']} ${m['friendly']} ${m['maker']}',
    hardware: '${m['hardware']}',
    kind: '${m['class']}',
    device: '${m['physical'] ?? ''}',
  );

  /// COM3
  final String name;

  /// Windows' id of the device (stays the same when plugged back).
  final String instance;
  final String label;
  final String hardware;
  final String kind;

  /// The physical device (the same for every channel of one scanner).
  final String device;

  static final _other = RegExp(
    r'modem|\bgps\b|gnss|arduino|scale|weigh|balance|display|\bvfd\b|printer|'
    r'receipt|drawer|fingerprint|active management|\bsol\b|debug|jtag|'
    r'card reader|pin ?pad|terminal|\bups\b|plc|ميزان|طابعة',
    caseSensitive: false,
  );

  bool get bluetooth => instance.toUpperCase().startsWith('BTHENUM');

  static final _com = RegExp(r'^COM\d+$');

  DeskPortRole get role {
    // Ports with names of their own belong to the program that made them.
    if (!_com.hasMatch(name)) return DeskPortRole.other;
    final named = deskNamesScanner('$instance $hardware', label);
    if (kind.toLowerCase() == 'modem') return DeskPortRole.other;
    if (!named && _other.hasMatch(label)) return DeskPortRole.other;
    // Windows' own «incoming» Bluetooth port: no device behind it.
    if (bluetooth && instance.contains('_000000000000')) {
      return DeskPortRole.other;
    }
    if (named || DeskLearnedDevices.ids.contains(instance)) {
      return DeskPortRole.scanner;
    }
    return DeskPortRole.unknown;
  }
}

enum DeskPortRole { scanner, unknown, other }

/// An open (or opening) port.
abstract class DeskPortLink {
  void close();
}

abstract class DeskSerialBackend {
  Future<List<DeskPort>> ports();

  /// Ports printers use — never opened (they belong to the spooler).
  Set<String> printerPorts();

  /// Opens [name]; `at` is when the bytes arrived, not when the app had time
  /// for them. Without holding the app ([onOpen] false: busy or away).
  DeskPortLink open(
    String name, {
    required int baud,
    required void Function(bool ok) onOpen,
    required void Function(Uint8List data, int at) onData,
    required void Function() onGone,
  });
}

/// Turns the raw bytes of one port into labels (separators kept).
class DeskScanDecoder {
  final _bytes = BytesBuilder(copy: false);

  bool get pending => _bytes.isNotEmpty;

  /// Returns the labels [data] completed (CR, LF, Tab, ETX end a label).
  List<String> feed(List<int> data) {
    final out = <String>[];
    for (final b in data) {
      if (b == 0x0D || b == 0x0A || b == 0x09 || b == 0x03) {
        _emit(out);
      } else if (b != 0x02) {
        _bytes.addByte(b);
      }
    }
    return out;
  }

  /// The label ended with a pause instead of a terminator.
  List<String> flush() {
    final out = <String>[];
    _emit(out);
    return out;
  }

  void clear() => _bytes.clear();

  void _emit(List<String> out) {
    if (_bytes.isEmpty) return;
    final text = deskDecodeBytes(_bytes.takeBytes());
    if (text.trim().isNotEmpty) out.add(text);
  }
}

/// Runs [done] after [pause]. When the app was busy, what arrived meanwhile
/// is handled first: it may be the rest of the same label.
Timer deskPause(
  Duration pause,
  void Function(Timer) replace,
  void Function() done,
) => Timer(
  pause,
  () => replace(Timer(const Duration(milliseconds: 15), done)),
);

class _OpenPort {
  _OpenPort(this.port, this.baud);
  final DeskPort port;
  final int baud;
  late final DeskPortLink link;
  final decoder = DeskScanDecoder();
  final times = <int>[];
  Timer? idle;
  bool open = false;
  int lastAt = 0;
}

class DeskSerialScanners {
  DeskSerialScanners(
    this.backend,
    this.onCode, {
    this.rescanEvery = const Duration(seconds: 2),
    this.idle = const Duration(milliseconds: 60),
    int Function()? clock,
  }) : _clock = clock ?? _defaultClock;

  final DeskSerialBackend backend;

  /// A label from a port; returns whether a screen took it.
  final bool Function(String label, DeskPort port, int at) onCode;
  final Duration rescanEvery;

  /// A pause this long ends a label that has no terminator.
  final Duration idle;
  final int Function() _clock;

  static final _watch = Stopwatch()..start();
  static int _defaultClock() => _watch.elapsedMilliseconds;

  /// Speeds tried in turn when a real RS-232 scanner sends unreadable bytes
  /// (USB and Bluetooth ports ignore the speed).
  static const speeds = [9600, 115200, 38400, 19200, 57600, 4800];

  final _ports = <String, _OpenPort>{};
  final _retryAt = <String, int>{};
  final _failures = <String, int>{};
  final _speed = <String, int>{};

  /// Ports that turned out not to be scanners (until plugged again).
  final _refused = <String>{};
  Set<String> _present = const {};
  Timer? _timer;
  bool _active = true;
  bool _scanning = false;

  /// Ports being listened to now.
  Iterable<String> get listening =>
      _ports.values.where((p) => p.open).map((p) => p.port.name);

  void start() {
    if (_timer != null) return;
    unawaited(rescan());
    _timer = Timer.periodic(rescanEvery, (_) => unawaited(rescan()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    for (final name in [..._ports.keys]) {
      _drop(name);
    }
  }

  /// Another program came to the front: ports that are not known scanners
  /// are given back, so it can open them.
  set active(bool value) {
    if (_active == value) return;
    _active = value;
    if (value) {
      unawaited(rescan());
      return;
    }
    for (final p in [..._ports.values]) {
      if (p.port.role != DeskPortRole.scanner) _drop(p.port.name);
    }
  }

  /// Picks up new ports, drops the ones that disappeared.
  Future<void> rescan() async {
    if (_scanning) return;
    _scanning = true;
    try {
      final list = await backend.ports();
      final printers = backend.printerPorts();
      final now = {for (final p in list) p.name};
      for (final name in _present.difference(now)) {
        _refused.remove(name);
        _failures.remove(name);
        _retryAt.remove(name);
      }
      _present = now;
      for (final name in [..._ports.keys]) {
        if (!now.contains(name) || printers.contains(name)) _drop(name);
      }
      for (final port in list) {
        if (_ports.containsKey(port.name) ||
            printers.contains(port.name) ||
            _refused.contains(port.name)) {
          continue;
        }
        final role = port.role;
        if (role == DeskPortRole.other) continue;
        if (role == DeskPortRole.unknown && !_active) continue;
        if (_clock() < (_retryAt[port.name] ?? 0)) continue;
        _listen(port);
      }
    } catch (_) {
    } finally {
      _scanning = false;
    }
  }

  void _listen(DeskPort port) {
    final entry = _OpenPort(port, _speed[port.name] ?? speeds.first);
    _ports[port.name] = entry;
    bool mine() => identical(_ports[port.name], entry);
    entry.link = backend.open(
      port.name,
      baud: entry.baud,
      onOpen: (ok) {
        if (!mine()) return;
        if (ok) {
          entry.open = true;
          _failures.remove(port.name);
          return;
        }
        // Busy, or a Bluetooth scanner that is off or far: wait longer each
        // time (6 s … 1 min) instead of calling it all day.
        _ports.remove(port.name);
        final n = _failures.update(port.name, (v) => v + 1, ifAbsent: () => 1);
        final seconds = (6 << (n - 1).clamp(0, 4)).clamp(6, 60);
        _retryAt[port.name] = _clock() + seconds * 1000;
      },
      onData: (data, at) {
        if (mine()) _received(entry, data, at);
      },
      onGone: () {
        if (!mine()) return;
        _drop(port.name);
      },
    );
  }

  void _received(_OpenPort p, Uint8List data, int at) {
    p.idle?.cancel();
    // The label before ended with a pause that the app was too busy to see.
    if (p.decoder.pending && at - p.lastAt > idle.inMilliseconds) {
      final before = p.lastAt;
      for (final label in p.decoder.flush()) {
        if (!_label(p, label, before)) return;
      }
    }
    p.lastAt = at;
    for (final label in p.decoder.feed(data)) {
      if (!_label(p, label, at)) return;
    }
    if (p.decoder.pending) {
      p.idle = deskPause(idle, (t) => p.idle = t, () {
        for (final label in p.decoder.flush()) {
          if (!_label(p, label, at)) return;
        }
      });
    }
  }

  /// Returns false when the port was given back.
  bool _label(_OpenPort p, String label, int at) {
    final known = p.port.role == DeskPortRole.scanner;
    if (_unreadable(label)) {
      // Wrong speed, or not text at all.
      final next = speeds.indexOf(p.baud) + 1;
      _drop(p.port.name);
      if (next < speeds.length) {
        _speed[p.port.name] = speeds[next];
        _listen(p.port);
      } else if (known) {
        _speed.remove(p.port.name);
        _listen(p.port);
      } else {
        _refused.add(p.port.name);
      }
      return false;
    }
    if (!known) {
      p.times
        ..removeWhere((t) => at - t > 1500)
        ..add(at);
      if (deskNotALabel(label) || p.times.length > 8) {
        _drop(p.port.name);
        _refused.add(p.port.name);
        return false;
      }
    }
    final taken = onCode(label, p.port, at);
    // A whole item number a screen accepted: remember the device.
    final scan = DeskScan.parse(label);
    if (taken && !known && (scan.gs1 != null || gtinValid(scan.code))) {
      DeskLearnedDevices.add(p.port.instance);
    }
    return true;
  }

  static bool _unreadable(String s) {
    var bad = 0;
    for (final c in s.codeUnits) {
      if ((c < 0x20 && c != 0x1D && c != 0x1E && c != 0x04) ||
          (c >= 0x7F && c <= 0x9F) ||
          c == 0xFFFD) {
        bad++;
      }
    }
    return bad * 5 > s.length;
  }

  void _drop(String name) {
    final p = _ports.remove(name);
    p?.idle?.cancel();
    p?.link.close();
  }
}

/// What scales, displays and modems send — never a product label.
bool deskNotALabel(String s) {
  final t = s.trim();
  return RegExp(
        r'^(ST|US|OL|NT|GS|WT|NET|GROSS)\s*[,:]',
        caseSensitive: false,
      ).hasMatch(t) ||
      RegExp(
        r'^[+-]?\s*\d+([.,]\d+)?\s*(kg|g|lb|oz|كجم|كغ)\s*$',
        caseSensitive: false,
      ).hasMatch(t) ||
      RegExp(r'^\d+[.,]\d+$').hasMatch(t) ||
      RegExp(r'^[+-]\s*\d').hasMatch(t) ||
      RegExp(r'^(AT\b|OK$|RING|NO CARRIER|\$G[PNL])').hasMatch(t);
}

/// The real ports, through the Windows API (computer edition only).
class WindowsSerialBackend implements DeskSerialBackend {
  @override
  Future<List<DeskPort>> ports() async => [
    for (final m in await DeskScannerChannel.comPorts()) DeskPort.fromWindows(m),
  ];

  @override
  Set<String> printerPorts() {
    final out = <String>{};
    final needed = calloc<Uint32>();
    final returned = calloc<Uint32>();
    const flags = PRINTER_ENUM_LOCAL | PRINTER_ENUM_CONNECTIONS;
    try {
      EnumPrinters(flags, nullptr, 5, nullptr, 0, needed, returned);
      if (needed.value == 0) return out;
      final buffer = calloc<Uint8>(needed.value);
      try {
        if (EnumPrinters(
              flags,
              nullptr,
              5,
              buffer,
              needed.value,
              needed,
              returned,
            ) ==
            0) {
          return out;
        }
        final infos = buffer.cast<PRINTER_INFO_5>();
        for (var i = 0; i < returned.value; i++) {
          if (infos[i].pPortName == nullptr) continue;
          for (final p in infos[i].pPortName.toDartString().split(',')) {
            out.add(p.trim().replaceAll(':', '').toUpperCase());
          }
        }
      } finally {
        calloc.free(buffer);
      }
    } catch (_) {
    } finally {
      calloc
        ..free(needed)
        ..free(returned);
    }
    return out;
  }

  @override
  DeskPortLink open(
    String name, {
    required int baud,
    required void Function(bool ok) onOpen,
    required void Function(Uint8List data, int at) onData,
    required void Function() onGone,
  }) => _WindowsPort(name, baud, onOpen, onData, onGone);
}

/// One port on its own isolate: opening a Bluetooth port can take many
/// seconds, and reading waits inside Windows (no polling).
class _WindowsPort implements DeskPortLink {
  _WindowsPort(
    String name,
    int baud,
    void Function(bool ok) onOpen,
    void Function(Uint8List data, int at) onData,
    void Function() onGone,
  ) {
    _inbox.listen((message) {
      if (message == null) {
        // The worker is done with the handle and the flag.
        _inbox.close();
        calloc.free(_stop);
        return;
      }
      if (_closed) return;
      switch (message) {
        case final bool ok:
          onOpen(ok);
        case (final Uint8List data, final int at):
          onData(data, at);
        case 'gone':
          onGone();
      }
    });
    unawaited(() async {
      try {
        await Isolate.spawn(_portWorker, (
          _inbox.sendPort,
          name,
          baud,
          _stop.address,
        ));
      } catch (_) {
        if (!_closed) onOpen(false);
        _inbox.close();
        calloc.free(_stop);
      }
    }());
  }

  final _inbox = ReceivePort();
  final _stop = calloc<Int32>();
  bool _closed = false;

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _stop.value = 1;
  }
}

void _portWorker((SendPort, String, int, int) args) {
  final (out, name, baud, stopAddress) = args;
  final stop = Pointer<Int32>.fromAddress(stopAddress);
  final path = '\\\\.\\$name'.toNativeUtf16();
  // Read only: FYONA never writes to a port.
  final handle = CreateFile(path, GENERIC_READ, 0, nullptr, OPEN_EXISTING, 0, 0);
  calloc.free(path);
  if (handle == INVALID_HANDLE_VALUE) {
    out
      ..send(false)
      ..send(null);
    return;
  }
  final dcb = calloc<DCB>()..ref.DCBlength = sizeOf<DCB>();
  if (GetCommState(handle, dcb) != 0) {
    dcb.ref
      ..BaudRate = baud
      ..ByteSize = 8
      ..Parity = 0
      ..StopBits = 0;
    SetCommState(handle, dcb);
  }
  calloc.free(dcb);
  // A read returns at the first bytes, or empty after 100 ms.
  final t = calloc<COMMTIMEOUTS>()
    ..ref.ReadIntervalTimeout = 0xFFFFFFFF
    ..ref.ReadTotalTimeoutMultiplier = 0xFFFFFFFF
    ..ref.ReadTotalTimeoutConstant = 100;
  final ready = SetCommTimeouts(handle, t) != 0;
  calloc.free(t);
  if (ready) {
    PurgeComm(handle, PURGE_RXCLEAR);
    out.send(true);
    final buffer = calloc<Uint8>(1024);
    final got = calloc<Uint32>();
    while (stop.value == 0) {
      if (ReadFile(handle, buffer, 1024, got, nullptr) == 0) {
        out.send('gone');
        break;
      }
      if (got.value > 0) {
        out.send((
          Uint8List.fromList(buffer.asTypedList(got.value)),
          DateTime.now().millisecondsSinceEpoch,
        ));
      }
    }
    calloc
      ..free(buffer)
      ..free(got);
  } else {
    out.send(false);
  }
  CloseHandle(handle);
  out.send(null);
}

/// True where the Windows API exists.
bool get deskSerialAvailable => !kIsWeb && Platform.isWindows;
