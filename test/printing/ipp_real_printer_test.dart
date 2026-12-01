import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/printing/data/ipp_client.dart';
import 'package:fyona_flutter/features/printing/data/print_engine.dart';
import 'package:fyona_flutter/features/printing/domain/printer_models.dart';

/// Against a REAL IPP Everywhere printer: CUPS's own `ippeveprinter`
/// (the reference printer of the PWG), with `ippevepcl` as its print
/// command — CUPS's own PWG raster reader. A page we encode wrongly makes
/// the command fail and the printer abort the job, exactly like a real
/// printer refusing it (owner, 01-12: Epson L3250 «الطابعة رفضت المهمة»).
/// Skipped where CUPS's IPP tools are not installed.
const _eve = '/usr/sbin/ippeveprinter';
const _pcl = '/usr/sbin/ippevepcl';

/// An A4 page at [dpi] (an invoice-like pattern: text bands and a logo).
Future<List<RasterPage>> _a4(Uint8List pdf, double dpi) async {
  final w = (210 / 25.4 * dpi).round();
  final h = (297 / 25.4 * dpi).round();
  final rgba = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      final band = (y ~/ (dpi / 6)).isEven && x > w ~/ 10 && x < w * 9 ~/ 10 && (x ~/ 7).isEven;
      final logo = y < h ~/ 8 && x < w ~/ 4;
      rgba[i] = logo ? 158 : (band ? 30 : 255);
      rgba[i + 1] = logo ? 27 : (band ? 30 : 255);
      rgba[i + 2] = logo ? 50 : (band ? 30 : 255);
      rgba[i + 3] = 255;
    }
  }
  return [(rgba: rgba, width: w, height: h)];
}

class _Printer {
  _Printer(this.process, this.port, this.spool);
  final Process process;
  final int port;
  final Directory spool;
  final log = StringBuffer();

  static Future<_Printer> start({required String formats, String? command}) async {
    final spool = await Directory.systemTemp.createTemp('fyona-ipp-');
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    final p = await Process.start(_eve, [
      '-p', '$port', '-n', 'localhost', '-r', 'off', '-k', '-v',
      '-f', formats, '-d', spool.path,
      '-M', 'EPSON', '-m', 'L3250 Series',
      if (command != null) ...['-c', command],
      'FYONA Test',
    ]);
    final printer = _Printer(p, port, spool);
    p.stdout.listen((d) => printer.log.write(String.fromCharCodes(d)));
    p.stderr.listen((d) => printer.log.write(String.fromCharCodes(d)));
    // Ready when it answers Get-Printer-Attributes.
    for (var i = 0; i < 50; i++) {
      try {
        await IppClient('127.0.0.1', port: port, path: '/ipp/print').printerAttributes();
        return printer;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    throw StateError('ippeveprinter did not start:\n${printer.log}');
  }

  PrinterDevice get device => PrinterDevice(
      id: 'ipp:127.0.0.1:$port/ipp/print',
      name: 'EPSON L3250',
      kind: PrinterKind.ipp,
      address: '127.0.0.1',
      port: port,
      thermal: false);

  Future<void> close() async {
    process.kill();
    await process.exitCode;
    try {
      await spool.delete(recursive: true);
    } catch (_) {}
  }
}

PrintRequest _job(PrinterDevice p, {bool color = true, String fp = 'inv'}) => PrintRequest(
      printer: p,
      paper: PrintPaper.a4,
      pdf: () async => Uint8List(0),
      fingerprint: fp,
      color: color,
    );

void main() {
  final skip = File(_eve).existsSync() && File(_pcl).existsSync() ? false : 'CUPS IPP tools not installed';

  test('PWG raster (colour) is read by CUPS itself and the job completes', () async {
    final printer = await _Printer.start(formats: 'image/pwg-raster', command: _pcl);
    addTearDown(printer.close);
    final caps = await PrintEngine(raster: _a4).ippCapabilities(printer.device);
    expect(caps.pwg, isTrue);
    final events = await PrintEngine(raster: _a4).run(_job(printer.device)).toList();
    expect(events.last.stage, PrintStage.done, reason: '${events.last.error} ${events.last.detail}\n${printer.log}');
    expect(events.last.confirmed, isTrue, reason: printer.log.toString());
    expect(printer.log.toString(), isNot(contains('Unable to')));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));

  test('PWG raster (black & white) completes too', () async {
    final printer = await _Printer.start(formats: 'image/pwg-raster', command: _pcl);
    addTearDown(printer.close);
    final events = await PrintEngine(raster: _a4).run(_job(printer.device, color: false)).toList();
    expect(events.last.stage, PrintStage.done, reason: '${events.last.error} ${events.last.detail}\n${printer.log}');
    expect(events.last.confirmed, isTrue);
  }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));

  test('a printer that takes only JPEG gets a JPEG job and completes', () async {
    final printer = await _Printer.start(formats: 'image/jpeg');
    addTearDown(printer.close);
    final events = await PrintEngine(raster: _a4).run(_job(printer.device)).toList();
    expect(events.last.stage, PrintStage.done, reason: '${events.last.error} ${events.last.detail}\n${printer.log}');
    final kept = printer.spool
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.jpg') || f.path.endsWith('.jpeg'));
    expect(kept, isNotEmpty, reason: printer.log.toString());
    final bytes = kept.first.readAsBytesSync();
    expect(bytes.sublist(0, 2), [0xFF, 0xD8]); // a real JPEG
  }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));

  test('a printer at another IPP path is found by itself', () async {
    final printer = await _Printer.start(formats: 'image/pwg-raster', command: _pcl);
    addTearDown(printer.close);
    final wrong = PrinterDevice(
        id: 'ipp:127.0.0.1:${printer.port}/printers/x',
        name: 'EPSON',
        kind: PrinterKind.ipp,
        address: '127.0.0.1',
        port: printer.port,
        path: '/printers/x',
        thermal: false);
    final events = await PrintEngine(raster: _a4).run(_job(wrong)).toList();
    expect(events.last.stage, PrintStage.done, reason: '${events.last.error} ${events.last.detail}\n${printer.log}');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));
}
