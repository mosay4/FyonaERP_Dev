import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

/// Owner 08-12: pictures, videos, voice notes and files never reached the
/// other side — the phones could not reach Cloudflare R2 directly (the
/// server signed 132 upload links; not one upload was ever completed), so the
/// message was never sent. Product pictures and cloud backups had the same
/// silent failure.
///
/// Every transfer to a presigned R2 URL now tries R2 first and, when that
/// network path fails, sends the SAME signed request through the FYONA API
/// (`/storage/relay`), which the phone always reaches. The bytes are already
/// encrypted on the phone; the server only passes them on. Once the direct
/// path failed, this app run goes through the API straight away.
abstract final class R2Relay {
  /// The app's authenticated client (set by the Dio provider).
  static Dio? dio;

  /// Direct R2 failed in this run: skip it (no 20 s wait per file).
  static bool directBlocked = false;

  static const _path = '/storage/relay';
  static const _long = Duration(minutes: 30);

  /// The failure of the direct path is a network one (blocked host, TLS
  /// cut, reset) — not an answer from R2.
  static bool networkFailure(Object error) =>
      error is SocketException ||
      error is HandshakeException ||
      error is TlsException ||
      error is TimeoutException ||
      error is HttpException &&
          !const ['upload ', 'download ', 'no '].any(error.message.startsWith) ||
      error is OSError;

  /// Runs [direct] unless the direct path is known to be blocked; on a
  /// network failure runs [relayed] (and remembers it for this run).
  static Future<T> run<T>(
    Future<T> Function() direct,
    Future<T> Function() relayed,
  ) async {
    if (dio == null) return direct();
    if (!directBlocked) {
      try {
        return await direct();
      } catch (error) {
        if (!networkFailure(error)) rethrow;
      }
    }
    final result = await relayed();
    directBlocked = true;
    return result;
  }

  static Options _options(String url, [Map<String, String>? extra]) => Options(
    headers: {'x-relay-url': url, ...?extra},
    sendTimeout: _long,
    receiveTimeout: _long,
    extra: const {'retryCount': 99}, // never replays a consumed stream
  );

  /// PUT [file] to the presigned [url] through the API. [headers] are the
  /// signed ones (content-type, content-length).
  static Future<int> put(
    String url,
    Map<String, String> headers,
    File file, {
    void Function(int sent, int total)? onProgress,
    bool Function()? cancelled,
  }) async {
    final client = dio!;
    final length = await file.length();
    final type = headers['content-type'] ?? 'application/octet-stream';
    CancelToken? token;
    // One more try after a sign-in refresh (the refreshed request cannot
    // replay the stream it already consumed).
    for (var attempt = 0; ; attempt++) {
      token = CancelToken();
      try {
        final r = await client.put<dynamic>(
          _path,
          data: file.openRead().map((b) {
            if (cancelled?.call() == true) token!.cancel('cancelled');
            return b;
          }),
          options: _options(url, {
            Headers.contentLengthHeader: '$length',
          }).copyWith(contentType: type),
          cancelToken: token,
          onSendProgress: onProgress,
        );
        return r.statusCode ?? 0;
      } on DioException catch (e) {
        if (attempt == 0 && e.response?.statusCode == 401) continue;
        rethrow;
      }
    }
  }

  /// Streams the object into [into] through the API; false when it is gone.
  static Future<bool> download(String url, File into) async {
    final client = dio!;
    final tmp = File('${into.path}.part');
    final r = await client.get<ResponseBody>(
      _path,
      options: _options(url).copyWith(
        responseType: ResponseType.stream,
        validateStatus: (s) => s != null && (s == 200 || s == 404),
      ),
    );
    final body = r.data;
    if (r.statusCode == 404 || body == null) {
      await body?.stream.drain<void>();
      return false;
    }
    await into.parent.create(recursive: true);
    final sink = tmp.openWrite();
    try {
      await sink.addStream(body.stream);
      await sink.flush();
    } finally {
      await sink.close();
    }
    await tmp.rename(into.path);
    return true;
  }

  static Future<Uint8List> get(String url) async {
    final r = await dio!.get<List<int>>(
      _path,
      options: _options(url).copyWith(responseType: ResponseType.bytes),
    );
    return Uint8List.fromList(r.data ?? const []);
  }
}
