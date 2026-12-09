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

  Future<void> slow(Duration _) =>
      Future<void>.delayed(const Duration(milliseconds: 10));

  Future<void> heldBy(String engine, String id) =>
      File('${dir.path}/$id.live').writeAsString(engine, flush: true);

  test('an attachment another engine is sending shows here and is taken over '
      'when that engine stops', () async {
    await ChatBackgroundUpload.enqueueSingle(
      linkId: 'L1',
      side: 'personal',
      kind: 'image',
      id: 'up-2',
      bytes: Uint8List.fromList([7]),
      fileName: 'p.jpg',
    );
    await heldBy('the-background-run', 'up-2');
    final api = _Api();
    final manager = ChatUploadManager(wait: slow);
    // Owner 09-12: it used to be hidden (the bubbles «vanished»).
    expect(await manager.restore(api), 1);
    await _settle();
    expect(manager.pending('L1').single['id'], 'up-2');
    expect(api.sent, isEmpty); // never sent twice
    expect(manager.hasWork, isTrue);
    await _age(dir); // that engine stopped
    await _settle();
    expect(api.sent, ['up-2']);
    expect(manager.pending('L1'), isEmpty);
  });

  test('an attachment the other engine delivered leaves the conversation',
      () async {
    await ChatBackgroundUpload.enqueueSingle(
      linkId: 'L1',
      side: 'personal',
      kind: 'image',
      id: 'up-3',
      bytes: Uint8List.fromList([7]),
      fileName: 'p.jpg',
    );
    await heldBy('the-background-run', 'up-3');
    final api = _Api();
    final manager = ChatUploadManager(wait: slow);
    final refreshed = <String>[];
    final sub = manager.accepted.listen((e) => refreshed.add(e.linkId));
    await manager.restore(api);
    await _settle();
    expect(manager.pending('L1'), hasLength(1));
    await ChatBackgroundUpload.remove('up-3'); // accepted over there
    await _settle();
    expect(manager.pending('L1'), isEmpty);
    expect(manager.hasWork, isFalse);
    expect(api.sent, isEmpty);
    expect(refreshed, ['L1']);
    await sub.cancel();
  });

  test('waiting for the internet holds nothing: the background run takes it '
      '(owner 09-12: media left only when the app was opened)', () async {
    final app = _Api()..online = false;
    final nextTry = Completer<void>(); // the app's wait before its next try
    final appEngine = ChatUploadManager(wait: (_) => nextTry.future);
    appEngine.enqueueSingle(
      api: app,
      linkId: 'L1',
      side: 'personal',
      kind: 'image',
      bytes: Uint8List.fromList([1, 2, 3]),
      fileName: 'p.jpg',
    );
    await _settle();
    final id = '${appEngine.pending('L1').single['id']}';
    expect(appEngine.pending('L1').single['waiting'], isTrue);
    // The app keeps waiting offline; its attachment is NOT marked «being
    // sent», so another engine with a network sends it.
    expect(
      await ChatBackgroundUpload.saved(),
      [isNot(containsPair('sending_elsewhere', true))],
    );
    final mine = ChatBackgroundUpload.engine;
    ChatBackgroundUpload.engine = 'the-background-run';
    try {
      expect(await ChatBackgroundUpload.claim(id), ChatUploadClaim.mine);
      await ChatBackgroundUpload.remove(id); // delivered by that run
    } finally {
      ChatBackgroundUpload.engine = mine;
    }
    app.online = true;
    nextTry.complete();
    await _settle();
    expect(app.sent, isEmpty); // the app never sends it a second time
    expect(appEngine.pending('L1'), isEmpty);
  });

  test('attachments are delivered in the order they were written', () async {
    final api = _OrderedApi();
    final manager = ChatUploadManager(persist: false, wait: slow);
    for (final name in ['first.mp4', 'second.jpg', 'third.pdf']) {
      manager.enqueueSingle(
        api: api,
        linkId: 'L1',
        side: 'personal',
        kind: 'file',
        bytes: Uint8List.fromList([1]),
        fileName: name,
      );
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    // The big first one finishes uploading last.
    api.release('third.pdf');
    api.release('second.jpg');
    await _settle();
    expect(api.delivered, isEmpty);
    api.release('first.mp4');
    await _settle();
    expect(api.delivered, ['first.mp4', 'second.jpg', 'third.pdf']);
    expect(manager.pending('L1'), isEmpty);
  });

  test('a pending attachment carries the time it was written', () async {
    final api = _Api()..online = false;
    final manager = ChatUploadManager(persist: false, wait: slow);
    final before = DateTime.now().toUtc();
    manager.enqueueSingle(
      api: api,
      linkId: 'L1',
      side: 'personal',
      kind: 'image',
      bytes: Uint8List.fromList([1]),
      fileName: 'p.jpg',
      notBefore: before.add(const Duration(hours: 1)).microsecondsSinceEpoch,
    );
    final item = manager.pending('L1').single;
    expect(item['pending_upload'], isTrue);
    // Never above what the conversation shows (a phone clock that is behind).
    expect(
      DateTime.parse('${item['created_at']}'),
      before.add(const Duration(hours: 1)),
    );
    manager.cancel('L1', '${item['id']}');
  });

  test('the upload notice number is the same in every run', () {
    expect(ChatUploadManager.notificationId('up-1796816707277-4521'), 1603854800);
  });
}

class _OrderedApi extends _Api {
  final _gates = <String, Completer<void>>{};
  final delivered = <String?>[];

  void release(String name) =>
      _gates.putIfAbsent(name, Completer<void>.new).complete();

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
    await _gates.putIfAbsent(filename, Completer<void>.new).future;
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
    delivered.add(fileName);
    return {
      'message': {'id': 'srv-$clientId', 'client_id': clientId, 'kind': kind},
    };
  }
}
