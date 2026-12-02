import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/printing/data/ipp_client.dart';

/// A printer that answers HTTP 426 (owner, 02-12: «IPP 0x0500 http 426»)
/// only takes IPP over TLS: the client asks again over ipps by itself.
void main() {
  test('HTTP 426 → the same request again over ipps', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var plain = 0;
    server.listen((r) async {
      plain++;
      await r.drain<void>();
      r.response.statusCode = 426;
      await r.response.close();
    });
    final c = IppClient('127.0.0.1', port: server.port, timeout: const Duration(seconds: 3));
    await expectLater(c.printerAttributes(), throwsA(anything));
    expect(plain, 1);
    expect(c.secure, isTrue);
    expect(c.printerUri, startsWith('ipps://'));
  });
}
