import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:win32/win32.dart';

/// Scanners that are not a keyboard (owner 11-12): USB Virtual COM
/// (CDC / serial mode), RS-232 through a USB adapter and Bluetooth SPP all
/// appear in Windows as a COM port. Nothing to set up: every COM port that
/// is not a printer's is watched, new ports are picked up within
/// [rescanEvery], an unplugged one is dropped and re-opened when it returns.
///
/// Each code the scanner sends (ending in CR / LF / Tab, or a short pause)
/// goes to [DeskSerialScanners.onCode].
abstract class DeskSerialBackend {
  /// The COM ports Windows lists now (e.g. COM3).
  List<String> ports();

  /// Ports printers use — never opened (they belong to the spooler).
  Set<String> printerPorts();

  /// Opens [name] for reading, or null if it is busy / not a device.
  DeskSerialPort? open(String name);
}

abstract class DeskSerialPort {
  /// The bytes waiting (empty when none); null when the device is gone.
  Uint8List? read();
  void close();
}

/// Turns the raw bytes of one port into codes.
class DeskScanDecoder {
  DeskScanDecoder({this.idle = const Duration(milliseconds: 60)});

  /// A pause this long ends a code even without CR / LF.
  final Duration idle;
  final _bytes = BytesBuilder(copy: false);
  int? _lastMs;

  /// Bytes arrived at [nowMs]; returns the codes they completed.
  List<String> feed(List<int> data, int nowMs) {
    final out = <String>[];
    for (final b in data) {
      if (b == 0x0D || b == 0x0A || b == 0x09 || b == 0x03 || b == 0x04) {
        _emit(out);
      } else {
        _bytes.addByte(b);
      }
    }
    if (data.isNotEmpty) _lastMs = nowMs;
    return out;
  }

  /// Called often: a code without a terminator ends after [idle].
  List<String> tick(int nowMs) {
    if (_bytes.isEmpty || _lastMs == null) return const [];
    if (nowMs - _lastMs! < idle.inMilliseconds) return const [];
    final out = <String>[];
    _emit(out);
    return out;
  }

  void _emit(List<String> out) {
    if (_bytes.isEmpty) return;
    final code = deskCleanScan(
      utf8.decode(_bytes.takeBytes(), allowMalformed: true),
    );
    if (code.isNotEmpty) out.add(code);
  }
}

/// The code itself: no control characters (GS of GS1 codes, STX…), no
/// AIM symbology prefix (]E0, ]C1, ]Q1…) some scanners add, no spaces
/// around it. Works for EAN-8/13, UPC-A/E, Code 39/128, QR, Data Matrix.
String deskCleanScan(String raw) {
  var s = raw.replaceAll(RegExp(r'[\x00-\x1F\x7F�]'), '').trim();
  final aim = RegExp(r'^\][A-Za-z][0-9A-Za-z]');
  if (aim.hasMatch(s) && s.length > 3) s = s.substring(3).trim();
  return s;
}

class DeskSerialScanners {
  DeskSerialScanners(
    this.backend,
    this.onCode, {
    this.pollEvery = const Duration(milliseconds: 10),
    this.rescanEvery = const Duration(seconds: 2),
    int Function()? clock,
  }) : _clock = clock ?? _defaultClock;

  final DeskSerialBackend backend;
  final void Function(String code, String port) onCode;
  final Duration pollEvery;
  final Duration rescanEvery;
  final int Function() _clock;

  static final _watch = Stopwatch()..start();
  static int _defaultClock() => _watch.elapsedMilliseconds;

  final _open = <String, (DeskSerialPort, DeskScanDecoder)>{};
  final _failedAt = <String, int>{};
  Timer? _poll;
  Timer? _rescan;

  /// Ports being listened to now.
  Iterable<String> get listening => _open.keys;

  void start() {
    if (_poll != null) return;
    rescan();
    _poll = Timer.periodic(pollEvery, (_) => poll());
    _rescan = Timer.periodic(rescanEvery, (_) => rescan());
  }

  void stop() {
    _poll?.cancel();
    _rescan?.cancel();
    _poll = _rescan = null;
    for (final (port, _) in _open.values) {
      port.close();
    }
    _open.clear();
  }

  /// Picks up new ports, drops the ones that disappeared.
  @visibleForTesting
  void rescan() {
    final List<String> now;
    final Set<String> printers;
    try {
      now = backend.ports();
      printers = backend.printerPorts();
    } catch (_) {
      return;
    }
    for (final name in [..._open.keys]) {
      if (!now.contains(name) || printers.contains(name)) _drop(name);
    }
    final t = _clock();
    for (final name in now) {
      if (_open.containsKey(name) || printers.contains(name)) continue;
      // A busy port is retried, but not on every rescan.
      final failed = _failedAt[name];
      if (failed != null && t - failed < rescanEvery.inMilliseconds * 3) {
        continue;
      }
      DeskSerialPort? port;
      try {
        port = backend.open(name);
      } catch (_) {
        port = null;
      }
      if (port == null) {
        _failedAt[name] = t;
        continue;
      }
      _failedAt.remove(name);
      _open[name] = (port, DeskScanDecoder());
    }
  }

  /// Reads every open port once.
  @visibleForTesting
  void poll() {
    final t = _clock();
    for (final entry in [..._open.entries]) {
      final (port, decoder) = entry.value;
      Uint8List? data;
      try {
        data = port.read();
      } catch (_) {
        data = null;
      }
      if (data == null) {
        // Unplugged: forget it; the rescan re-opens it when it is back.
        _drop(entry.key);
        continue;
      }
      for (final code in [...decoder.feed(data, t), ...decoder.tick(t)]) {
        onCode(code, entry.key);
      }
    }
  }

  void _drop(String name) {
    final open = _open.remove(name);
    try {
      open?.$1.close();
    } catch (_) {}
  }
}

/// The real ports, through the Windows API (computer edition only).
class WindowsSerialBackend implements DeskSerialBackend {
  @override
  List<String> ports() {
    final out = <String>[];
    final key = calloc<IntPtr>();
    final path = 'HARDWARE\\DEVICEMAP\\SERIALCOMM'.toNativeUtf16();
    try {
      if (RegOpenKeyEx(HKEY_LOCAL_MACHINE, path, 0, KEY_READ, key) !=
          ERROR_SUCCESS) {
        return out;
      }
      final name = calloc<Uint16>(256).cast<Utf16>();
      final nameLen = calloc<Uint32>();
      final data = calloc<Uint8>(512);
      final dataLen = calloc<Uint32>();
      final type = calloc<Uint32>();
      try {
        for (var i = 0; i < 256; i++) {
          nameLen.value = 256;
          dataLen.value = 512;
          final r = RegEnumValue(
            key.value,
            i,
            name,
            nameLen,
            nullptr,
            type,
            data,
            dataLen,
          );
          if (r != ERROR_SUCCESS) break;
          if (type.value != REG_SZ) continue;
          final port = data.cast<Utf16>().toDartString().trim();
          if (port.isNotEmpty) out.add(port.toUpperCase());
        }
      } finally {
        calloc
          ..free(name)
          ..free(nameLen)
          ..free(data)
          ..free(dataLen)
          ..free(type);
        RegCloseKey(key.value);
      }
    } finally {
      calloc
        ..free(key)
        ..free(path);
    }
    return out;
  }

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
  DeskSerialPort? open(String name) {
    final path = '\\\\.\\$name'.toNativeUtf16();
    final handle = CreateFile(
      path,
      GENERIC_READ | GENERIC_WRITE,
      0,
      nullptr,
      OPEN_EXISTING,
      0,
      0,
    );
    calloc.free(path);
    if (handle == INVALID_HANDLE_VALUE) return null;
    // Scanners in serial mode: 9600 8N1 (virtual COM ignores the speed).
    final dcb = calloc<DCB>()..ref.DCBlength = sizeOf<DCB>();
    if (GetCommState(handle, dcb) != 0) {
      dcb.ref
        ..BaudRate = 9600
        ..ByteSize = 8
        ..Parity = 0
        ..StopBits = 0;
      SetCommState(handle, dcb);
    }
    calloc.free(dcb);
    // Reads return at once with whatever is waiting.
    final t = calloc<COMMTIMEOUTS>()
      ..ref.ReadIntervalTimeout = 0xFFFFFFFF
      ..ref.ReadTotalTimeoutMultiplier = 0
      ..ref.ReadTotalTimeoutConstant = 0;
    final ok = SetCommTimeouts(handle, t) != 0;
    calloc.free(t);
    if (!ok) {
      CloseHandle(handle);
      return null;
    }
    PurgeComm(handle, PURGE_RXCLEAR);
    return _WindowsPort(handle);
  }
}

class _WindowsPort implements DeskSerialPort {
  _WindowsPort(this._handle);
  final int _handle;
  final _buf = calloc<Uint8>(1024);
  final _got = calloc<Uint32>();
  bool _closed = false;

  @override
  Uint8List? read() {
    if (_closed) return null;
    if (ReadFile(_handle, _buf, 1024, _got, nullptr) == 0) return null;
    final n = _got.value;
    return n == 0 ? Uint8List(0) : Uint8List.fromList(_buf.asTypedList(n));
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    CloseHandle(_handle);
    calloc
      ..free(_buf)
      ..free(_got);
  }
}

/// True where the Windows API exists.
bool get deskSerialAvailable => !kIsWeb && Platform.isWindows;
