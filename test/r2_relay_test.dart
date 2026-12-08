import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/media/media_sync.dart';
import 'package:fyona_flutter/core/media/r2_relay.dart';

/// Owner 08-12: the phone could not reach R2 directly, so no picture, video,
/// voice note or file ever left it. A blocked direct path now goes through
/// the FYONA API with the same signed request.
void main() {
  late HttpServer api;
  late Directory dir;
  final stored = <String, List<int>>{};
  final seen = <String>[];

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('r2relay');
    api = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    api.listen((req) async {
      final url = req.headers.value('x-relay-url') ?? '';
      seen.add('${req.method} ${req.uri.path} ${req.headers.contentType?.mimeType}');
      if (req.method == 'PUT') {
        final bytes = <int>[];
        await for (final b in req) {
          bytes.addAll(b);
        }
        if (bytes.length != req.contentLength) {
          req.response.statusCode = 400;
        } else {
          stored[url] = bytes;
          req.response.write(jsonEncode({'success': true}));
        }
      } else {
        final body = stored[url];
        if (body == null) {
          req.response.statusCode = 404;
        } else {
          req.response.add(body);
        }
      }
      await req.response.close();
    });
    R2Relay.dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:${api.port}/api/v1'));
    R2Relay.directBlocked = false;
  });

  tearDown(() async {
    R2Relay.dio = null;
    R2Relay.directBlocked = false;
    await api.close(force: true);
    await dir.delete(recursive: true);
    stored.clear();
    seen.clear();
  });

  // A port nothing listens on: the "blocked" R2 host.
  const blocked = 'http://127.0.0.1:1/bucket/t/c_x/m/abc?X-Amz-Signature=s&X-Amz-Expires=600';

  test('blocked R2: upload and download go through the API, bytes intact', () async {
    final file = File('${dir.path}/sealed')..writeAsBytesSync(List.generate(70000, (i) => i % 251));
    final transfer = HttpMediaTransfer(timeout: const Duration(seconds: 5));
    final code = await transfer.put(
      blocked,
      {'content-type': 'video/mp4', 'content-length': '70000'},
      file,
    );
    expect(code, 200);
    expect(R2Relay.directBlocked, isTrue);
    expect(seen.single, 'PUT /api/v1/storage/relay video/mp4');
    expect(stored[blocked], file.readAsBytesSync());

    final back = File('${dir.path}/back');
    expect(await transfer.download(blocked, back), isTrue);
    expect(back.readAsBytesSync(), file.readAsBytesSync());
    expect(await transfer.get(blocked), file.readAsBytesSync());
    expect(await transfer.download('$blocked&gone=1', File('${dir.path}/none')), isFalse);
  });

  test('an answer from R2 itself (not a network failure) is not hidden', () async {
    final refusing = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    refusing.listen((req) async {
      await req.drain<void>();
      req.response.statusCode = 403;
      await req.response.close();
    });
    final file = File('${dir.path}/f')..writeAsBytesSync([1, 2, 3]);
    final code = await HttpMediaTransfer().put(
      'http://127.0.0.1:${refusing.port}/bucket/t/x',
      {'content-type': 'image/jpeg', 'content-length': '3'},
      file,
    );
    expect(code, 403);
    expect(seen, isEmpty);
    expect(R2Relay.directBlocked, isFalse);
    await refusing.close(force: true);
  });
}
