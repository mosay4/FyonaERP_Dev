import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/personal/data/chat_background_upload.dart';
import 'package:fyona_flutter/features/personal/data/chat_upload_manager.dart';
import 'package:fyona_flutter/features/personal/data/merchant_api.dart';

/// Owner 08-12: pictures/videos written offline vanished once the app was
/// closed, and never reached the other side. They now survive the restart
/// as «جارٍ الإرسال» and leave by themselves once the network is back.
class _Api extends MerchantApi {
  _Api() : super(ApiClient(dio: Dio()));
  bool online = true;
  final sent = <String?>[];
  final uploaded = <String?>[];

  DioException _offline() => DioException.connectionError(
    requestOptions: RequestOptions(),
    reason: 'offline',
    error: const SocketException('offline'),
  );

  @override
  Future<Map<String, String>> uploadChatMedia(
    String linkId,
    List<int> bytes,
    String filename,
    String mime, {
    String? path,
    CancelToken? cancelToken,
    void Function(int, int)? onProgress,
  }) async {
    if (!online) throw _offline();
    uploaded.add(path);
    return {'url': 'fyc:$filename', 'thumbnail': ''};
  }

  @override
  Future<Map<String, dynamic>> sendChat(
    String linkId, {
    required String kind,
    String? side,
    String? text,
    String? mediaPath,
    String? fileName,
    String? invoiceId,
    String? replyToId,
    int? durationMs,
    List<Map<String, dynamic>>? media,
    String? clientId,
  }) async {
    if (!online) throw _offline();
    sent.add(clientId);
    return {
      'message': {'id': 'srv-$clientId', 'client_id': clientId, 'kind': kind},
    };
  }
}

Future<void> _settle() async {
  for (var i = 0; i < 60; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// The app was killed: the «sending now» marks are old.
Future<void> _age(Directory dir) async {
  await for (final f in dir.list()) {
    if (f is File && f.path.endsWith('.live')) {
      await f.setLastModified(DateTime.now().subtract(const Duration(minutes: 5)));
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('chat-restart');
    ChatBackgroundUpload.debugDirectory = dir;
  });
  tearDown(() async {
    ChatBackgroundUpload.debugDirectory = null;
    await dir.delete(recursive: true);
  });

  test('a picture and an album sent offline survive the restart and leave once', () async {
    final before = _Api()..online = false;
    final killed = Completer<void>(); // the app dies while waiting
    final app = ChatUploadManager(wait: (_) => killed.future);
    app.enqueueSingle(
      api: before,
      linkId: 'L1',
      side: 'merchant',
      kind: 'image',
      bytes: Uint8List.fromList([1, 2, 3]),
      fileName: 'photo.jpg',
      caption: 'صورة',
    );
    app.enqueueAlbum(
      api: before,
      linkId: 'L1',
      side: 'merchant',
      items: [
        {'kind': 'image', 'name': 'a.jpg', 'bytes': Uint8List.fromList([4])},
        {'kind': 'video', 'name': 'b.mp4', 'bytes': Uint8List.fromList([5])},
      ],
    );
    await _settle();
    final ids = [for (final p in app.pending('L1')) p['id']];
    expect(ids, hasLength(2));
    expect(before.sent, isEmpty);
    await _age(dir);

    // Restart, still offline: the bubbles are back, nothing is lost.
    final offline = _Api()..online = false;
    final waiting = Completer<void>();
    final again = ChatUploadManager(wait: (_) => waiting.future);
    expect(await again.restore(offline), 2);
    expect({for (final p in again.pending('L1')) p['id']}, ids.toSet());
    final photo = again.pending('L1').firstWhere((p) => p['kind'] == 'image');
    expect(photo['bytes'], [1, 2, 3]); // the picture itself, not a blank tile
    expect(photo['caption'], 'صورة');
    expect(again.hasWork, isTrue);
    await _settle();
    await _age(dir);

    // Network back (the background run of another engine, or the app).
    final online = _Api();
    final sender = ChatUploadManager(wait: (_) async {});
    expect(await sender.restore(online), 2);
    await _settle();
    expect(online.sent.toSet(), ids.toSet()); // same client ids: received once
    expect(online.sent, hasLength(2));
    expect(online.uploaded, hasLength(3));
    expect(sender.pending('L1'), isEmpty);
    expect(sender.hasWork, isFalse);
    expect(await ChatBackgroundUpload.saved(), isEmpty);
    // Nothing comes back a second time.
    expect(await ChatUploadManager(wait: (_) async {}).restore(online), 0);
  });

  test('a red (failed) attachment stays red after a restart until retried', () async {
    await ChatBackgroundUpload.enqueueSingle(
      linkId: 'L1',
      side: 'personal',
      kind: 'file',
      id: 'up-1',
      bytes: Uint8List.fromList([9]),
      fileName: 'doc.pdf',
    );
    await ChatBackgroundUpload.setFailed('up-1', true);
    await _age(dir);
    final api = _Api();
    final manager = ChatUploadManager(wait: (_) async {});
    expect(await manager.restore(api), 1);
    await _settle();
    expect(api.sent, isEmpty);
    expect(manager.pending('L1').single['failed'], isTrue);
    manager.retry('L1', 'up-1');
    await _settle();
    expect(api.sent, ['up-1']);
    expect(manager.pending('L1'), isEmpty);
  });

  test('an attachment another engine is sending right now is left alone', () async {
    await ChatBackgroundUpload.enqueueSingle(
      linkId: 'L1',
      side: 'personal',
      kind: 'image',
      id: 'up-2',
      bytes: Uint8List.fromList([7]),
      fileName: 'p.jpg',
    );
    final api = _Api();
    final manager = ChatUploadManager(wait: (_) async {});
    expect(await manager.restore(api), 0); // fresh «sending now» mark
    await _age(dir);
    expect(await manager.restore(api), 1);
    await _settle();
    expect(api.sent, ['up-2']);
  });
}
