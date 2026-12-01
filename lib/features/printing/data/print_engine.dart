import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../domain/printer_models.dart';
import 'escpos.dart';
import 'ipp_client.dart';
import 'printer_link.dart';
import 'windows_spooler.dart';

/// Why a job did not print (an l10n key + an optional technical detail).
class PrintFailure {
  final String key;
  final String? detail;
  const PrintFailure(this.key, [this.detail]);
}

/// One job for [PrintEngine.run].
class PrintRequest {
  final PrinterDevice printer;
  final PrintPaper paper;

  /// The document as PDF (the same one the preview shows).
  final Future<Uint8List> Function() pdf;
  final int copies;
  final bool autoCut;

  /// Identity of WHAT is printed (e.g. invoice id + template + copies):
  /// the same fingerprint again within [PrintEngine.duplicateWindow] needs
  /// an explicit confirmation ([force]).
  final String fingerprint;
  final bool force;
  final String jobName;

  /// Colour, or black & white. Sent as the printer's own colour mode when
  /// it announces one; otherwise the pages are turned to gray shades first
  /// (which does not guarantee the printer uses black ink only).
  final bool color;

  const PrintRequest({
    required this.printer,
    required this.paper,
    required this.pdf,
    required this.fingerprint,
    this.copies = 1,
    this.autoCut = true,
    this.force = false,
    this.jobName = 'FYONA',
    this.color = true,
  });
}

/// Rasterized page for the printer.
typedef RasterPage = ({Uint8List rgba, int width, int height});

/// FYONA's print engine — 100% on the device (no server, no internet).
///
/// Picks the protocol for each printer ([PrintProtocolX.choose]), prepares
/// the document at the paper's real resolution, sends it with real progress,
/// asks the printer whether it really finished (ESC/POS process id, IPP job
/// state) and only then reports "printed". It never prints the same job
/// twice by accident: one job per printer at a time, a repeat of the same
/// document within a few seconds needs a confirmation, and a connection lost
/// mid-job is never silently re-sent.
class PrintEngine {
  PrintEngine({
    PrinterLink Function(PrinterDevice)? linkFor,
    Future<List<RasterPage>> Function(Uint8List pdf, double dpi)? raster,
    IppClient Function(PrinterDevice)? ippFor,
    this.duplicateWindow = const Duration(seconds: 8),
    this.confirmTimeout,
    Future<bool?> Function(PrinterDevice printer, Uint8List pdf, String jobName)? osDirect,
    Future<bool> Function(Uint8List pdf, String jobName)? systemPrint,
  })  : _linkFor = linkFor ?? defaultLink,
        _raster = raster ?? rasterizePdf,
        _ippFor = ippFor ?? defaultIpp,
        _osDirect = osDirect ?? (_isIos ? airPrint : null),
        _systemPrint = systemPrint ?? (_isPhone ? osDialog : null);

  static bool get _isIos => !kIsWeb && Platform.isIOS;
  static bool get _isPhone => !kIsWeb && (Platform.isIOS || Platform.isAndroid);

  /// iPhone / iPad: the system's own AirPrint straight to this printer, no
  /// dialog — the way the phone itself prints (null = it could not try).
  static Future<bool?> airPrint(PrinterDevice p, Uint8List pdf, String jobName) async {
    try {
      final ok = await Printing.directPrintPdf(
        printer: Printer(url: 'ipp://${p.address}:${p.port}${p.path}', name: p.name),
        onLayout: (_) async => pdf,
        name: jobName,
      );
      return ok ? true : null;
    } catch (_) {
      return null;
    }
  }

  /// The phone's own print service (Android: Mopria / the maker's plugin;
  /// iPhone: AirPrint) — used only when the printer refused every format.
  static Future<bool> osDialog(Uint8List pdf, String jobName) =>
      Printing.layoutPdf(onLayout: (_) async => pdf, name: jobName);

  final Future<bool?> Function(PrinterDevice printer, Uint8List pdf, String jobName)? _osDirect;
  final Future<bool> Function(Uint8List pdf, String jobName)? _systemPrint;

  /// The IPP path that answered for each printer (some are not /ipp/print).
  final Map<String, String> _ippPath = {};

  final PrinterLink Function(PrinterDevice) _linkFor;
  final Future<List<RasterPage>> Function(Uint8List pdf, double dpi) _raster;
  final IppClient Function(PrinterDevice) _ippFor;
  final Duration duplicateWindow;

  /// Test seam: how long to wait for the printer's "finished" answer.
  final Duration? confirmTimeout;

  final Set<String> _busy = {};
  final Map<String, DateTime> _recent = {};

  /// Bluetooth / USB links stay open between jobs (reconnecting costs
  /// seconds); a stale one is reopened automatically.
  final Map<String, PrinterLink> _kept = {};

  static PrinterLink defaultLink(PrinterDevice d) => switch (d.kind) {
        PrinterKind.network => TcpPrinterLink(d.address, d.port),
        PrinterKind.windows => WindowsSpoolerLink(d.address),
        _ => NativePrinterLink(d),
      };

  static IppClient defaultIpp(PrinterDevice d) => IppClient(d.address,
      port: d.port, path: d.path, username: d.username, password: d.password);

  static Future<List<RasterPage>> rasterizePdf(Uint8List pdf, double dpi) async {
    final out = <RasterPage>[];
    await for (final page in Printing.raster(pdf, dpi: dpi)) {
      out.add((rgba: page.pixels, width: page.width, height: page.height));
    }
    return out;
  }

  /// True while [printer] has a job running.
  bool isBusy(PrinterDevice printer) => _busy.contains(printer.id);

  /// Was the same document printed moments ago?
  bool isRecentDuplicate(String fingerprint) {
    final at = _recent[fingerprint];
    return at != null && DateTime.now().difference(at) < duplicateWindow;
  }

  Future<void> dispose() async {
    for (final l in _kept.values) {
      await l.close();
    }
    _kept.clear();
  }

  /// Runs one job. The last event is `done` (with [PrintProgress.confirmed]
  /// true only when the printer said so) or `failed` (with an l10n key in
  /// [PrintProgress.error]).
  Stream<PrintProgress> run(PrintRequest r) {
    final out = StreamController<PrintProgress>();
    () async {
      void emit(PrintProgress p) {
        if (!out.isClosed) out.add(p);
      }

      if (!r.force && isRecentDuplicate(r.fingerprint)) {
        emit(const PrintProgress(PrintStage.failed, error: 'printErrDuplicate'));
        await out.close();
        return;
      }
      if (!_busy.add(r.printer.id)) {
        emit(const PrintProgress(PrintStage.failed, error: 'printErrBusy'));
        await out.close();
        return;
      }
      try {
        emit(const PrintProgress(PrintStage.preparing));
        final bool result;
        if (r.printer.kind == PrinterKind.ipp) {
          result = await _ippJob(r, emit);
        } else {
          result = await _dispatch(PrintProtocolX.choose(r.printer, r.paper), r, emit);
        }
        _recent[r.fingerprint] = DateTime.now();
        emit(PrintProgress(PrintStage.done, fraction: 1, confirmed: result));
      } on PrintFailure catch (f) {
        emit(PrintProgress(PrintStage.failed, error: f.key, detail: f.detail));
      } on PrinterLinkException catch (e) {
        emit(PrintProgress(PrintStage.failed, error: _linkKey(e)));
      } on IppException catch (e) {
        emit(PrintProgress(PrintStage.failed, error: ippErrorKey(e), detail: ippDetail(e)));
      } on SocketException {
        emit(const PrintProgress(PrintStage.failed, error: 'printErrConnect'));
      } on TimeoutException {
        emit(const PrintProgress(PrintStage.failed, error: 'printErrConnect'));
      } catch (_) {
        emit(const PrintProgress(PrintStage.failed, error: 'printErrPrepare'));
      } finally {
        _busy.remove(r.printer.id);
        await out.close();
      }
    }();
    return out.stream;
  }

  static String _linkKey(PrinterLinkException e) => switch (e.code) {
        'permission' => 'printErrPermission',
        'unsupported' => 'printErrUnsupported',
        'lost' || 'write' => 'printErrLost',
        _ => 'printErrConnect',
      };

  /// The printer's own answer, for the small line under the message.
  static String? ippDetail(IppException e) => e.status < 0
      ? null
      : 'IPP 0x${e.status.toRadixString(16).padLeft(4, '0')} · ${e.message}';

  /// The reason an IPP answer gives, in the user's words (an l10n key).
  static String ippErrorKey(IppException e) => switch (e.status) {
        0x0402 || 0x0403 => 'printErrAuth',
        IppException.noAnswer => 'printErrLost',
        IppException.wrongPath => 'printErrConnect',
        0x040A || 0x040B || 0x040E || 0x040F || 0x0410 || 0x0411 => 'printErrFormat',
        0x0506 => 'printErrNotAccepting',
        0x0505 || 0x0507 => 'printErrPrinterBusy',
        _ => 'printErrRefused',
      };

  /// The printer with the IPP path that answered last time.
  PrinterDevice _at(PrinterDevice p) {
    final path = _ippPath[p.id];
    if (path == null || path == p.path) return p;
    return PrinterDevice(
        id: p.id, name: p.name, kind: p.kind, address: p.address, port: p.port, path: path,
        username: p.username, password: p.password, thermal: p.thermal);
  }

  IppClient _ipp(PrinterDevice p) => _ippFor(_at(p));

  /// Paths printers use for IPP, the saved one first.
  static const _ippPaths = ['/ipp/print', '/ipp', '/ipp/printer', '/printer', '/ipp/port1', '/'];

  /// What the printer announced (formats, resolutions, colour, state). A
  /// printer that is not at the saved path is looked for at the usual ones.
  Future<IppCapabilities> ippCapabilities(PrinterDevice p) async {
    Future<IppCapabilities> ask() async {
      final r = await _ipp(p).printerAttributes();
      // client-error-not-found: no printer at this path (HTTP 200 + IPP).
      if (r.status == 0x0406) throw const IppException(IppException.wrongPath, 'not found');
      return IppCapabilities.of(r);
    }

    try {
      return await ask();
    } on IppException catch (e) {
      if (e.status == 0x0402 || e.status == 0x0403) rethrow;
      if (e.status == IppException.wrongPath && !_ippPath.containsKey(p.id)) {
        for (final path in _ippPaths) {
          if (path == p.path) continue;
          _ippPath[p.id] = path;
          try {
            return await ask();
          } on IppException catch (e2) {
            if (e2.status == 0x0402 || e2.status == 0x0403) rethrow;
          }
        }
        _ippPath.remove(p.id);
      }
      return IppCapabilities.unknown();
    }
  }

  /// One IPP job: the printer's state first (paper, ink, cover — the real
  /// reason, before anything is sent), then a document in a format and
  /// raster it announced. Another announced format is tried only when the
  /// printer refused the document outright (no job was made); a job that
  /// may exist is never sent again.
  Future<bool> _ippJob(PrintRequest r, void Function(PrintProgress) emit) async {
    // iPhone / iPad: AirPrint, the phone's own way, first (owner, 01-12).
    final direct = _osDirect;
    if (direct != null) {
      emit(const PrintProgress(PrintStage.connecting));
      final pdf = await _document(r);
      emit(const PrintProgress(PrintStage.sending, fraction: .3));
      if (await direct(_at(r.printer), pdf, r.jobName) == true) return false;
    }
    final caps = await ippCapabilities(r.printer);
    final blocked = caps.blocking;
    if (blocked != null) throw PrintFailure(blocked, caps.reasons.join(' '));
    // Every format it announced, the best first. Another one is tried only
    // when the printer refused the document outright (no job was made).
    final plans = <_IppPlan>[
      if (caps.pdf) _IppPlan.pdf,
      if (caps.pwg) _IppPlan.pwg,
      if (caps.pwg && caps.rasterTypes.contains('srgb_8') && caps.rasterTypes.contains('sgray_8'))
        _IppPlan.pwgOther,
      if (caps.jpeg) _IppPlan.jpeg,
    ];
    IppException? refused;
    for (final plan in plans) {
      try {
        return await _ippSend(r, emit, caps, plan);
      } on IppException catch (e) {
        if (!e.refusedDocument) rethrow;
        refused = e;
      }
    }
    // Nothing it took (or only a vendor format): the phone's own print
    // service — Mopria / the maker's plugin / AirPrint — prints it.
    final system = _systemPrint;
    if (system != null) {
      final pdf = await _document(r);
      if (await system(pdf, r.jobName)) return false;
      throw const PrintFailure('printErrCancelled');
    }
    if (refused != null) throw refused;
    return _dispatch(PrintProtocol.systemDialog, r, emit);
  }

  /// Returns whether the printer confirmed the job is finished.
  Future<bool> _dispatch(PrintProtocol protocol, PrintRequest r,
      void Function(PrintProgress) emit) async {
    switch (protocol) {
      case PrintProtocol.escpos:
      case PrintProtocol.windowsRaw:
        return _escpos(r, emit);
      case PrintProtocol.ippPdf:
      case PrintProtocol.ippPwg:
        return _ippJob(r, emit);
      case PrintProtocol.rawPdf:
        return _raw(await _document(r), r, emit);
      case PrintProtocol.osDirectPdf:
        final pdf = await _document(r);
        emit(const PrintProgress(PrintStage.sending, fraction: .3));
        final ok = await Printing.directPrintPdf(
          printer: Printer(url: r.printer.address, name: r.printer.name),
          onLayout: (_) async => pdf,
          name: r.jobName,
        );
        if (!ok) throw const PrintFailure('printErrRefused');
        return false; // handed to the OS spooler; it does not report back
      case PrintProtocol.systemDialog:
        final pdf = await _document(r);
        final ok = await Printing.layoutPdf(onLayout: (_) async => pdf, name: r.jobName);
        if (!ok) throw const PrintFailure('printErrCancelled');
        return false;
    }
  }

  // ── ESC/POS ──

  /// The receipt as ESC/POS bands at the printer's exact width.
  Future<List<Uint8List>> escposBands(PrintRequest r) async {
    final pdf = await r.pdf();
    final paper = r.paper.isThermal ? r.paper : PrintPaper.thermal80;
    // PDF width (mm) → dots across the head.
    final dpi = paper.dots / (paper.widthMm / 25.4);
    final pages = await _raster(pdf, dpi);
    if (pages.isEmpty) throw const PrintFailure('printErrPrepare');
    final bands = <Uint8List>[];
    for (final p in pages) {
      bands.addAll(EscPos.rasterBands(_fit(p, paper.dots).rgba,
          math.min(p.width, paper.dots), p.height));
    }
    return bands;
  }

  /// Crops a page wider than the head (centered) — never wraps lines.
  static RasterPage _fit(RasterPage p, int dots) {
    if (p.width <= dots) return p;
    final left = (p.width - dots) ~/ 2;
    final out = Uint8List(dots * p.height * 4);
    for (var y = 0; y < p.height; y++) {
      out.setRange(y * dots * 4, (y + 1) * dots * 4, p.rgba, (y * p.width + left) * 4);
    }
    return (rgba: out, width: dots, height: p.height);
  }

  Future<bool> _escpos(PrintRequest r, void Function(PrintProgress) emit) async {
    final bands = await escposBands(r);
    final copies = r.copies.clamp(1, 999);
    final total = bands.fold<int>(0, (s, b) => s + b.length) * copies;

    emit(const PrintProgress(PrintStage.connecting));
    final link = await _open(r.printer);
    var sent = 0;
    try {
      // Before printing: no paper / cover open → say so, print nothing.
      final before = await _status(link);
      if (before != null && !before.ready) throw PrintFailure(_statusKey(before));

      for (var c = 0; c < copies; c++) {
        await link.write(EscPos.init());
        for (final band in bands) {
          final base = sent;
          await link.write(band, onSent: (n) {
            emit(PrintProgress(PrintStage.sending,
                fraction: total == 0 ? 1 : ((base + n) / total).clamp(0, .97)));
          });
          sent += band.length;
        }
        await link.write(EscPos.feed(4));
        // Cut only at the very end of the whole job.
        if (r.autoCut && c == copies - 1) await link.write(EscPos.cut());
      }
      emit(const PrintProgress(PrintStage.finishing, fraction: .98));
      return await _confirm(link, total);
    } on PrinterLinkException catch (e) {
      _kept.remove(r.printer.id);
      await link.close();
      // Lost mid-job: never re-send by itself (that could print twice).
      if (sent > 0 && e.code != 'permission') throw const PrintFailure('printErrLost');
      rethrow;
    } finally {
      if (!_keepOpen(r.printer)) await link.close();
    }
  }

  bool _keepOpen(PrinterDevice p) =>
      p.kind == PrinterKind.bluetooth || p.kind == PrinterKind.usb;

  /// Opens (or reuses) the link; one automatic reconnect when the first
  /// attempt fails — nothing was printed yet, so it is safe.
  Future<PrinterLink> _open(PrinterDevice p) async {
    final kept = _kept[p.id];
    if (kept != null && kept.isOpen) return kept;
    _kept.remove(p.id);
    var link = _linkFor(p);
    try {
      await link.open();
    } on PrinterLinkException catch (e) {
      if (e.code == 'permission' || e.code == 'unsupported') rethrow;
      await link.close();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      link = _linkFor(p);
      await link.open();
    }
    if (_keepOpen(p)) _kept[p.id] = link;
    return link;
  }

  Future<EscPosStatus?> _status(PrinterLink link) async {
    if (!link.canRead) return null;
    await link.read(timeout: const Duration(milliseconds: 1)); // drain
    await link.write(Uint8List.fromList([
      ...EscPos.statusRequest(1),
      ...EscPos.statusRequest(2),
      ...EscPos.statusRequest(4),
    ]));
    final reply = await link.read(timeout: const Duration(milliseconds: 700));
    if (reply == null || reply.length < 3) return null;
    return EscPos.parseStatus(Uint8List.sublistView(reply, reply.length - 3));
  }

  static String _statusKey(EscPosStatus s) => s.paperOut
      ? 'printErrPaper'
      : s.coverOpen
          ? 'printErrCover'
          : s.online
              ? 'printErrPrinter'
              : 'printErrOffline';

  /// Waits for the printer's own "finished" (GS ( H process id). Printers
  /// that do not support it answer the real-time status instead: data
  /// delivered and printer fine → `false` (sent, not claimed printed).
  Future<bool> _confirm(PrinterLink link, int bytes) async {
    if (!link.canRead) return false;
    final id = [1 + DateTime.now().millisecond % 9, 2, 3, 4];
    await link.write(EscPos.processIdRequest(id));
    // ~ 8 KB/s of raster on slow heads, plus mechanics.
    final wait = confirmTimeout ??
        Duration(milliseconds: (4000 + bytes / 8).clamp(4000, 30000).round());
    final deadline = DateTime.now().add(wait);
    final got = BytesBuilder();
    while (DateTime.now().isBefore(deadline)) {
      final r = await link.read(timeout: const Duration(milliseconds: 500));
      if (r == null) {
        // Silence: printers without process ids never answer.
        if (got.isEmpty &&
            DateTime.now().isAfter(deadline.subtract(wait ~/ 2))) {
          break;
        }
        continue;
      }
      got.add(r);
      if (EscPos.hasProcessIdReply(got.toBytes(), id)) return true;
    }
    final after = await _status(link);
    if (after != null && !after.ready) throw PrintFailure(_statusKey(after));
    return false;
  }

  // ── Raw PDF (port 9100) ──
  Future<bool> _raw(Uint8List data, PrintRequest r, void Function(PrintProgress) emit) async {
    emit(const PrintProgress(PrintStage.connecting));
    final link = await _open(r.printer);
    try {
      final copies = r.copies.clamp(1, 999);
      final total = data.length * copies;
      for (var c = 0; c < copies; c++) {
        await link.write(data, onSent: (n) {
          emit(PrintProgress(PrintStage.sending,
              fraction: ((c * data.length + n) / total).clamp(0, .97)));
        });
      }
      return false;
    } finally {
      if (!_keepOpen(r.printer)) await link.close();
    }
  }

  /// The PDF as printed: black & white turns every page to gray shades
  /// when the printer has no colour switch of its own (this does not
  /// promise the printer uses black ink only).
  Future<Uint8List> _document(PrintRequest r, {bool printerMakesGray = false}) async {
    final pdf = await r.pdf();
    if (r.color || printerMakesGray) return pdf;
    return grayPdf(pdf, _raster);
  }

  /// Every page of [pdf] as a gray picture page of the same size.
  static Future<Uint8List> grayPdf(
      Uint8List pdf, Future<List<RasterPage>> Function(Uint8List pdf, double dpi) raster,
      {double dpi = 200}) async {
    final doc = pw.Document();
    for (final p in await raster(pdf, dpi)) {
      final gray = PwgRaster.grayFromRgba(p.rgba, p.width, p.height);
      final rgba = Uint8List(p.width * p.height * 4);
      for (var i = 0, o = 0; i < gray.length; i++, o += 4) {
        rgba[o] = rgba[o + 1] = rgba[o + 2] = gray[i];
        rgba[o + 3] = 255;
      }
      final format = PdfPageFormat(p.width * 72 / dpi, p.height * 72 / dpi);
      final image = pw.RawImage(bytes: rgba, width: p.width, height: p.height);
      doc.addPage(pw.Page(
          pageFormat: format,
          margin: pw.EdgeInsets.zero,
          build: (_) => pw.Image(image, fit: pw.BoxFit.fill)));
    }
    return doc.save();
  }

  // ── IPP ──
  Future<bool> _ippSend(PrintRequest r, void Function(PrintProgress) emit, IppCapabilities caps,
      _IppPlan plan) async {
    if (plan == _IppPlan.jpeg) return _ippJpeg(r, emit, caps);
    final pwg = plan != _IppPlan.pdf;
    final mode = caps.colorMode(color: r.color);
    Uint8List doc;
    if (pwg) {
      // A resolution and colour type the printer announced (it refuses
      // any other: owner's Epson L3250 «الطابعة رفضت المهمة»); the second
      // try uses its other colour type.
      final dpi = caps.pwgDpi;
      final rgb = plan == _IppPlan.pwgOther
          ? !caps.pwgRgb(color: r.color)
          : caps.pwgRgb(color: r.color);
      final pages = await _raster(await r.pdf(), dpi.toDouble());
      doc = PwgRaster.encodePixels([
        for (final p in pages)
          (
            pixels: rgb
                ? (r.color
                    ? PwgRaster.rgbFromRgba(p.rgba, p.width, p.height)
                    : PwgRaster.rgbFromGray(PwgRaster.grayFromRgba(p.rgba, p.width, p.height)))
                : PwgRaster.grayFromRgba(p.rgba, p.width, p.height),
            width: p.width,
            height: p.height,
          ),
      ], dpi: dpi, rgb: rgb);
    } else {
      doc = await _document(r, printerMakesGray: mode != null);
    }
    emit(const PrintProgress(PrintStage.connecting));
    final ipp = _ipp(r.printer);
    emit(const PrintProgress(PrintStage.sending, fraction: .2));
    final jobId = await ipp.printJob(doc,
        format: pwg ? 'image/pwg-raster' : 'application/pdf',
        jobName: r.jobName,
        copies: r.copies.clamp(1, 999),
        colorMode: mode);
    emit(const PrintProgress(PrintStage.sending, fraction: .45));
    return _follow(r, emit, ipp, jobId);
  }

  /// JPEG, one page per job (printers that print photos take it).
  Future<bool> _ippJpeg(PrintRequest r, void Function(PrintProgress) emit, IppCapabilities caps) async {
    final pages = await _raster(await r.pdf(), 200);
    if (pages.isEmpty) throw const PrintFailure('printErrPrepare');
    emit(const PrintProgress(PrintStage.connecting));
    final ipp = _ipp(r.printer);
    var confirmed = true;
    for (var i = 0; i < pages.length; i++) {
      final p = pages[i];
      final rgb = PwgRaster.rgbFromRgba(p.rgba, p.width, p.height);
      final image = img.Image.fromBytes(
          width: p.width, height: p.height, bytes: rgb.buffer, numChannels: 3);
      final jpg = Uint8List.fromList(img.encodeJpg(image, quality: 92));
      emit(PrintProgress(PrintStage.sending, fraction: (.2 + .7 * i / pages.length).clamp(.2, .9)));
      final jobId = await ipp.printJob(jpg,
          format: 'image/jpeg',
          jobName: r.jobName,
          copies: r.copies.clamp(1, 999),
          colorMode: caps.colorMode(color: r.color));
      // A later page is never sent while an earlier one may have failed.
      confirmed = await _follow(r, emit, ipp, jobId) && confirmed;
    }
    return confirmed;
  }

  /// Follows the printer's own job state until it is finished.
  Future<bool> _follow(PrintRequest r, void Function(PrintProgress) emit, IppClient ipp, int jobId) async {
    if (jobId == 0) return false;
    final deadline = DateTime.now().add(const Duration(minutes: 3));
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 700));
      final s = await ipp.jobState(jobId);
      switch (s.state) {
        case IppJobState.completed:
          return true;
        case IppJobState.canceled:
          throw const PrintFailure('printErrCancelled');
        case IppJobState.aborted:
        case IppJobState.stopped:
        case IppJobState.held:
          // The printer's own reason (paper, ink, jam…) when it gives one.
          final why = (await ippCapabilities(r.printer)).blocking;
          throw PrintFailure(why ?? 'printErrPrinter');
        case IppJobState.processing:
          emit(PrintProgress(PrintStage.sending,
              fraction: (.55 + .1 * s.impressions).clamp(.55, .95)));
        default:
          emit(const PrintProgress(PrintStage.sending, fraction: .5));
      }
    }
    return false;
  }
}

/// The formats tried on an IPP printer, in order.
enum _IppPlan { pdf, pwg, pwgOther, jpeg }
