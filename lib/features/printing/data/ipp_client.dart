import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// One IPP attribute value as read from a response.
typedef IppAttributes = Map<String, List<Object>>;

/// IPP/2.0 job states (RFC 8011 §5.3.7).
abstract final class IppJobState {
  static const pending = 3;
  static const held = 4;
  static const processing = 5;
  static const stopped = 6;
  static const canceled = 7;
  static const aborted = 8;
  static const completed = 9;
}

class IppException implements Exception {
  final int status;
  final String message;
  const IppException(this.status, this.message);

  /// Sent, but the printer did not answer: the job may have been made.
  static const noAnswer = -1;

  /// The printer is there but not at this IPP path (HTTP 404).
  static const wrongPath = -2;

  /// HTTP 426: the printer only takes encrypted IPP (ipps / TLS).
  static const upgradeTls = -3;

  /// The printer refused the document as sent (no job was created), so a
  /// different, announced format may be tried safely.
  bool get refusedDocument => const {0x0400, 0x040A, 0x040B, 0x040E, 0x040F, 0x0410, 0x0411}.contains(status);
  @override
  String toString() => 'IppException(0x${status.toRadixString(16)}): $message';
}

/// Response of one IPP operation.
class IppResponse {
  final int status;
  final IppAttributes operation;
  final IppAttributes printer;
  final IppAttributes job;
  const IppResponse(this.status, this.operation, this.printer, this.job);

  bool get ok => status < 0x0100; // successful-ok*

  /// The printer's own explanation of a refusal, when it gives one.
  String? get statusMessage {
    final m = operation['status-message']?.firstOrNull;
    return m is String && m.trim().isNotEmpty ? m.trim() : null;
  }
}

/// Minimal, dependency-free IPP client (RFC 8010 / 8011): Get-Printer-
/// Attributes, Print-Job and Get-Job-Attributes over HTTP (:631). Works on
/// every platform from Dart, so A4 / office printers print without the
/// system dialog.
class IppClient {
  IppClient(this.host,
      {this.port = 631,
      this.path = '/ipp/print',
      this.username,
      this.password,
      this.secure = false,
      this.timeout = const Duration(seconds: 15)});

  final String host;
  final int port;
  final String path;
  final String? username;
  final String? password;
  /// Starts as asked and turns on by itself when the printer answers 426.
  bool secure;
  final Duration timeout;
  int _requestId = 1;

  String get printerUri => '${secure ? 'ipps' : 'ipp'}://$host:$port$path';

  // ── Encoding ──
  static const _tagOperation = 0x01;
  static const _tagJob = 0x02;
  static const _tagEnd = 0x03;
  static const _tagPrinter = 0x04;
  static const _integer = 0x21;
  static const _boolean = 0x22;
  static const _enum = 0x23;
  static const _keyword = 0x44;
  static const _uri = 0x45;
  static const _charset = 0x47;
  static const _language = 0x48;
  static const _mime = 0x49;
  static const _name = 0x42;
  static const _resolution = 0x32;

  static void _attr(BytesBuilder b, int tag, String name, List<int> value) {
    final n = utf8.encode(name);
    b
      ..addByte(tag)
      ..add([n.length >> 8, n.length & 0xFF])
      ..add(n)
      ..add([value.length >> 8, value.length & 0xFF])
      ..add(value);
  }

  static void _str(BytesBuilder b, int tag, String name, String value) =>
      _attr(b, tag, name, utf8.encode(value));

  static void _int(BytesBuilder b, int tag, String name, int value) =>
      _attr(b, tag, name, [
        (value >> 24) & 0xFF,
        (value >> 16) & 0xFF,
        (value >> 8) & 0xFF,
        value & 0xFF
      ]);

  /// An IPP request: header, operation attributes and optional job
  /// attributes, then the document bytes.
  Uint8List encode(int operation, void Function(BytesBuilder ops) ops,
      {void Function(BytesBuilder job)? job, Uint8List? document}) {
    final b = BytesBuilder(copy: false);
    final id = _requestId++;
    b.add([0x02, 0x00, operation >> 8, operation & 0xFF,
      (id >> 24) & 0xFF, (id >> 16) & 0xFF, (id >> 8) & 0xFF, id & 0xFF]);
    b.addByte(_tagOperation);
    _str(b, _charset, 'attributes-charset', 'utf-8');
    _str(b, _language, 'attributes-natural-language', 'en');
    _str(b, _uri, 'printer-uri', printerUri);
    ops(b);
    if (job != null) {
      b.addByte(_tagJob);
      job(b);
    }
    b.addByte(_tagEnd);
    if (document != null) b.add(document);
    return b.toBytes();
  }

  // ── Decoding ──
  static IppResponse decode(Uint8List data) {
    if (data.length < 9) throw const IppException(0x0500, 'short response');
    final bd = ByteData.sublistView(data);
    final status = bd.getUint16(2);
    final groups = <int, IppAttributes>{};
    var group = 0;
    var i = 8;
    String? last;
    while (i < data.length) {
      final tag = data[i++];
      if (tag == _tagEnd) break;
      if (tag < 0x10) {
        group = tag;
        groups.putIfAbsent(group, () => {});
        continue;
      }
      if (i + 2 > data.length) break;
      final nl = bd.getUint16(i);
      i += 2;
      final name = nl == 0 ? last : utf8.decode(data.sublist(i, i + nl), allowMalformed: true);
      i += nl;
      if (i + 2 > data.length) break;
      final vl = bd.getUint16(i);
      i += 2;
      if (i + vl > data.length) break;
      final raw = data.sublist(i, i + vl);
      i += vl;
      if (name == null) continue;
      last = name;
      final Object value = switch (tag) {
        _integer || _enum => vl == 4 ? ByteData.sublistView(raw).getInt32(0) : 0,
        _boolean => vl == 1 && raw[0] != 0,
        // resolution: cross-feed, feed (int32 each), units (3 = dots/inch).
        _resolution when vl == 9 => (
            x: ByteData.sublistView(raw).getInt32(0),
            y: ByteData.sublistView(raw).getInt32(4),
            perInch: raw[8] == 3),
        _ when tag >= 0x40 => utf8.decode(raw, allowMalformed: true),
        _ => raw,
      };
      (groups[group] ??= {}).putIfAbsent(name, () => []).add(value);
    }
    return IppResponse(status, groups[_tagOperation] ?? {},
        groups[_tagPrinter] ?? {}, groups[_tagJob] ?? {});
  }

  // ── Transport ──
  Future<IppResponse> send(Uint8List body) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      // A printer's TLS certificate is self-made (no public authority signs
      // a LAN device), so it is accepted for this printer's own address only.
      if (secure) client.badCertificateCallback = (_, h, p) => h == host && p == port;
      final uri = Uri(scheme: secure ? 'https' : 'http', host: host, port: port, path: path);
      final req = await client.postUrl(uri).timeout(timeout);
      req.headers.contentType = ContentType('application', 'ipp');
      req.contentLength = body.length;
      if (username != null && username!.isNotEmpty) {
        final token = base64.encode(utf8.encode('$username:${password ?? ''}'));
        req.headers.set(HttpHeaders.authorizationHeader, 'Basic $token');
      }
      req.add(body);
      final HttpClientResponse res;
      try {
        res = await req.close().timeout(timeout);
      } on TimeoutException {
        // The request went out but no answer came: the job may exist, so
        // it is never sent again by itself (no double print).
        throw const IppException(IppException.noAnswer, 'no answer after sending');
      }
      final bytes = await res
          .fold<BytesBuilder>(BytesBuilder(copy: false), (b, d) => b..add(d))
          .timeout(timeout);
      if (res.statusCode == 401) throw const IppException(0x0403, 'unauthorized');
      // Wrong resource path on this printer: another path is tried.
      if (res.statusCode == 404) throw const IppException(IppException.wrongPath, 'http 404');
      if (res.statusCode == 426) throw const IppException(IppException.upgradeTls, 'http 426');
      if (res.statusCode != 200) {
        throw IppException(0x0500, 'http ${res.statusCode}');
      }
      return decode(bytes.toBytes());
    } finally {
      client.close(force: true);
    }
  }

  /// Sends a request; a printer that wants TLS (426, nothing was made) gets
  /// the same request again over ipps on the same port.
  Future<IppResponse> _call(Uint8List Function() build) async {
    try {
      return await send(build());
    } on IppException catch (e) {
      if (e.status != IppException.upgradeTls || secure) rethrow;
      secure = true;
      return send(build());
    }
  }

  /// What the printer can do and its state: the formats it takes, the
  /// raster resolutions and colour types it announces (a printer refuses a
  /// raster it did not announce), colour modes, readiness and its reasons.
  Future<IppResponse> printerAttributes() => _call(() => encode(0x000B, (b) {
        _str(b, _keyword, 'requested-attributes', 'document-format-supported');
        for (final a in const [
          'printer-state', 'printer-state-reasons', 'printer-is-accepting-jobs', 'printer-make-and-model',
          'pwg-raster-document-resolution-supported', 'pwg-raster-document-type-supported',
          'print-color-mode-supported', 'color-supported', 'urf-supported',
          'media-supported', 'media-default',
        ]) {
          _str(b, _keyword, '', a);
        }
      }));

  /// Sends a document; returns the job id. [colorMode]: `color` or
  /// `monochrome` (only when the printer announced it).
  Future<int> printJob(Uint8List document,
      {required String format, String jobName = 'FYONA', int copies = 1, String? colorMode}) async {
    final res = await _call(() => encode(0x0002, (b) {
      _str(b, _name, 'requesting-user-name', username?.isNotEmpty == true ? username! : 'FYONA');
      _str(b, _name, 'job-name', jobName);
      _str(b, _mime, 'document-format', format);
    }, job: (b) {
      if (copies > 1) _int(b, _integer, 'copies', copies);
      if (colorMode != null) _str(b, _keyword, 'print-color-mode', colorMode);
    }, document: document));
    if (!res.ok) throw IppException(res.status, res.statusMessage ?? 'print-job refused');
    final id = res.job['job-id']?.firstOrNull;
    return id is int ? id : 0;
  }

  /// Current state of [jobId] (see [IppJobState]) and pages done.
  Future<({int state, int impressions})> jobState(int jobId) async {
    final res = await _call(() => encode(0x0009, (b) {
      _int(b, _integer, 'job-id', jobId);
      _str(b, _keyword, 'requested-attributes', 'job-state');
      _str(b, _keyword, '', 'job-impressions-completed');
    }));
    if (!res.ok) throw IppException(res.status, 'get-job-attributes refused');
    final s = res.job['job-state']?.firstOrNull;
    final n = res.job['job-impressions-completed']?.firstOrNull;
    return (state: s is int ? s : 0, impressions: n is int ? n : 0);
  }
}

/// PWG Raster (PWG 5102.4) encoder: 8-bit grayscale pages with the
/// standard run-length compression, for IPP Everywhere printers that do not
/// take PDF.
abstract final class PwgRaster {
  /// 8-bit gray pages (`sgray_8`).
  static Uint8List encode(List<({Uint8List gray, int width, int height})> pages,
      {int dpi = 300}) =>
      encodePixels([for (final p in pages) (pixels: p.gray, width: p.width, height: p.height)], dpi: dpi);

  /// [rgb]: 24-bit sRGB pixels (`srgb_8`), else 8-bit gray (`sgray_8`).
  static Uint8List encodePixels(List<({Uint8List pixels, int width, int height})> pages,
      {int dpi = 300, bool rgb = false}) {
    final b = BytesBuilder(copy: false)..add(ascii.encode('RaS2'));
    final bpp = rgb ? 3 : 1;
    for (final p in pages) {
      b.add(_header(p.width, p.height, dpi, rgb: rgb, pages: pages.length));
      _compress(b, p.pixels, p.width, p.height, bpp);
    }
    return b.toBytes();
  }

  /// 8-bit gray → 24-bit RGB with equal channels.
  static Uint8List rgbFromGray(Uint8List gray) {
    final out = Uint8List(gray.length * 3);
    for (var i = 0, o = 0; i < gray.length; i++, o += 3) {
      out[o] = out[o + 1] = out[o + 2] = gray[i];
    }
    return out;
  }

  /// RGBA8888 → 24-bit RGB (white where transparent).
  static Uint8List rgbFromRgba(Uint8List rgba, int w, int h) {
    final out = Uint8List(w * h * 3);
    for (var i = 0, o = 0; o < out.length; i += 4, o += 3) {
      final a = rgba[i + 3];
      if (a < 100) {
        out[o] = out[o + 1] = out[o + 2] = 255;
      } else {
        out[o] = rgba[i];
        out[o + 1] = rgba[i + 1];
        out[o + 2] = rgba[i + 2];
      }
    }
    return out;
  }

  static Uint8List _header(int w, int h, int dpi, {bool rgb = false, int pages = 1}) {
    final hd = ByteData(1796);
    void str(int off, String s) {
      final bytes = ascii.encode(s);
      for (var i = 0; i < bytes.length && i < 63; i++) {
        hd.setUint8(off + i, bytes[i]);
      }
    }
    // As CUPS writes it (cupsRasterInitPWGHeader): MediaClass "PwgRaster",
    // MediaColor / MediaType / PrintContentOptimize left empty — strict
    // printers refuse words they do not know.
    str(0, 'PwgRaster');
    final ptW = (w * 72 / dpi).round();
    final ptH = (h * 72 / dpi).round();
    hd.setUint32(276, dpi); // HWResolution x
    hd.setUint32(280, dpi); // y
    hd.setUint32(352, ptW); // PageSize width (pt)
    hd.setUint32(356, ptH);
    hd.setUint32(372, w); // Width
    hd.setUint32(376, h); // Height
    hd.setUint32(384, 8); // BitsPerColor
    hd.setUint32(388, rgb ? 24 : 8); // BitsPerPixel
    hd.setUint32(392, rgb ? w * 3 : w); // BytesPerLine
    hd.setUint32(396, 0); // ColorOrder chunky
    hd.setUint32(400, rgb ? 19 : 18); // ColorSpace sRGB / sgray
    hd.setUint32(420, rgb ? 3 : 1); // NumColors
    hd.setUint32(452, pages); // TotalPageCount
    hd.setUint32(456, 1); // CrossFeedTransform
    hd.setUint32(460, 1); // FeedTransform
    hd.setUint32(472, w); // ImageBoxRight
    hd.setUint32(476, h); // ImageBoxBottom
    hd.setUint32(484, 4); // PrintQuality: normal
    str(1732, pageSizeName(ptW, ptH)); // PageSizeName
    return hd.buffer.asUint8List();
  }

  /// The PWG media name of a page of [w] × [h] points (A4, A5, Letter…),
  /// else a custom size in millimetres.
  static String pageSizeName(int w, int h) {
    bool near(int a, int b) => (a - b).abs() <= 2;
    for (final m in const [
      (595, 842, 'iso_a4_210x297mm'),
      (420, 595, 'iso_a5_148x210mm'),
      (612, 792, 'na_letter_8.5x11in'),
      (612, 1008, 'na_legal_8.5x14in'),
      (842, 1191, 'iso_a3_297x420mm'),
    ]) {
      if (near(w, m.$1) && near(h, m.$2)) return m.$3;
    }
    String mm(int pt) => (pt * 25.4 / 72).toStringAsFixed(0);
    return 'custom_${mm(w)}x${mm(h)}mm_${mm(w)}x${mm(h)}mm';
  }

  /// Line repeat + PackBits-like runs (PWG 5102.4 §4.3).
  /// Runs count whole pixels of [bpp] bytes (PWG 5102.4 §4.3).
  static void _compress(BytesBuilder out, Uint8List px, int w, int h, [int bpp = 1]) {
    final stride = w * bpp;
    bool samePixel(Uint8List line, int a, int b) {
      for (var k = 0; k < bpp; k++) {
        if (line[a * bpp + k] != line[b * bpp + k]) return false;
      }
      return true;
    }

    var y = 0;
    while (y < h) {
      final line = Uint8List.sublistView(px, y * stride, (y + 1) * stride);
      var repeat = 0;
      while (repeat < 255 && y + repeat + 1 < h) {
        final next = Uint8List.sublistView(px, (y + repeat + 1) * stride, (y + repeat + 2) * stride);
        if (!_same(line, next)) break;
        repeat++;
      }
      out.addByte(repeat);
      var x = 0;
      while (x < w) {
        var run = 1;
        while (x + run < w && run < 128 && samePixel(line, x + run, x)) {
          run++;
        }
        if (run > 1) {
          out.addByte(run - 1);
          out.add(Uint8List.sublistView(line, x * bpp, (x + 1) * bpp));
          x += run;
          continue;
        }
        var lit = 1;
        while (x + lit < w && lit < 128 &&
            (x + lit + 1 >= w || !samePixel(line, x + lit, x + lit + 1))) {
          lit++;
        }
        if (lit == 1) {
          // A single pixel is a run of one.
          out.addByte(0);
          out.add(Uint8List.sublistView(line, x * bpp, (x + 1) * bpp));
        } else {
          out.addByte(257 - lit);
          out.add(Uint8List.sublistView(line, x * bpp, (x + lit) * bpp));
        }
        x += lit;
      }
      y += repeat + 1;
    }
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// RGBA8888 → 8-bit gray (white for transparent).
  static Uint8List grayFromRgba(Uint8List rgba, int w, int h) {
    final out = Uint8List(w * h);
    for (var i = 0, p = 0; p < out.length; i += 4, p++) {
      final a = rgba[i + 3];
      final lum = (rgba[i] * 299 + rgba[i + 1] * 587 + rgba[i + 2] * 114) ~/ 1000;
      out[p] = a < 100 ? 255 : lum;
    }
    return out;
  }
}

/// What an IPP printer announced about itself (Get-Printer-Attributes).
class IppCapabilities {
  IppCapabilities({
    this.formats = const {},
    this.resolutions = const [],
    this.rasterTypes = const {},
    this.colorModes = const {},
    this.reasons = const {},
    this.accepting = true,
    this.known = true,
  });

  /// The printer did not answer the question (old firmware): PDF is tried.
  IppCapabilities.unknown() : this(known: false);

  factory IppCapabilities.of(IppResponse r) {
    Set<String> words(String k) => {for (final v in r.printer[k] ?? const []) if (v is String) v.toLowerCase()};
    return IppCapabilities(
      formats: words('document-format-supported'),
      resolutions: [
        for (final v in r.printer['pwg-raster-document-resolution-supported'] ?? const [])
          if (v is ({int x, int y, bool perInch}) && v.perInch && v.x == v.y) v.x,
      ]..sort(),
      rasterTypes: words('pwg-raster-document-type-supported'),
      colorModes: words('print-color-mode-supported'),
      reasons: words('printer-state-reasons'),
      accepting: (r.printer['printer-is-accepting-jobs'] ?? const []).firstOrNull != false,
    );
  }

  final Set<String> formats;
  final List<int> resolutions;
  final Set<String> rasterTypes;
  final Set<String> colorModes;
  final Set<String> reasons;
  final bool accepting;
  final bool known;

  bool get pdf => !known || formats.isEmpty || formats.contains('application/pdf');
  bool get pwg => formats.contains('image/pwg-raster');
  bool get jpeg => formats.contains('image/jpeg');

  /// The raster resolution to use: one the printer announced (300 when it
  /// is there, else the nearest above it — Epson inkjets announce 360/720).
  int get pwgDpi {
    if (resolutions.isEmpty) return 300;
    if (resolutions.contains(300)) return 300;
    return resolutions.firstWhere((d) => d >= 300 && d <= 600, orElse: () => resolutions.first);
  }

  /// Whether the raster is sent as colour (sRGB) — only a type the printer
  /// announced; black & white uses gray when it is offered.
  bool pwgRgb({required bool color}) {
    if (rasterTypes.isEmpty) return true;
    if (color) return rasterTypes.contains('srgb_8') || !rasterTypes.contains('sgray_8');
    return !rasterTypes.contains('sgray_8') && rasterTypes.contains('srgb_8');
  }

  /// The printer's own colour mode keyword, when it announces it.
  String? colorMode({required bool color}) {
    final want = color ? 'color' : 'monochrome';
    return colorModes.contains(want) ? want : null;
  }

  /// Why the printer cannot print now (an l10n key), or null. Warnings
  /// (ink low, paper low) never stop the job.
  String? get blocking {
    for (final raw in reasons) {
      if (raw.endsWith('-warning') || raw.endsWith('-report')) continue;
      final r = raw.endsWith('-error') ? raw.substring(0, raw.length - 6) : raw;
      if (r.startsWith('media-empty') || r == 'media-needed') return 'printErrPaper';
      if (r.startsWith('media-jam')) return 'printErrJam';
      if (r == 'cover-open' || r == 'door-open' || r == 'interlock-open') return 'printErrCover';
      if (r == 'marker-supply-empty' || r == 'toner-empty') return 'printErrInk';
      if (r == 'offline' || r == 'shutdown') return 'printErrOffline';
    }
    if (!accepting) return 'printErrNotAccepting';
    return null;
  }
}
