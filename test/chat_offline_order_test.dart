import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/personal/data/chat_timeline.dart';
import 'package:fyona_flutter/features/personal/data/merchant_api.dart';
import 'package:fyona_flutter/features/personal/data/peer_store.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

/// Owner 08-12: what was written offline (texts, invoices) appears at the
/// bottom, in the order it was written — like WhatsApp — before and after it
/// is delivered, and after the app restarts.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late bool online;
  late List<Map<String, dynamic>> server;
  late MerchantApi api;
  late String user;
  var clock = DateTime.utc(2026, 12, 8, 10);

  String stamp() {
    clock = clock.add(const Duration(seconds: 1));
    // Python's isoformat (the real server).
    return clock.toIso8601String().replaceFirst('Z', '+00:00');
  }

  MerchantApi build() {
    final dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:1/api/v1'));
    dio.interceptors.add(InterceptorsWrapper(onRequest: (r, h) {
      if (!online) {
        return h.reject(DioException.connectionError(
            requestOptions: r, reason: 'offline', error: const SocketException('offline')));
      }
      Object data = <String, Object>{};
      if (r.path == '/chat/L1/messages' && r.method == 'POST') {
        final b = Map<String, dynamic>.from(r.data as Map);
        final m = {
          'id': 'S${server.length + 1}',
          'client_id': b['client_id'],
          'mine': true,
          'kind': b['kind'],
          'text': b['text'],
          'invoice_number': b['file_name'],
          'created_at': stamp(),
        };
        server.add(m);
        data = {'message': m};
      } else if (r.path == '/chat/L1/messages') {
        final after = r.queryParameters['after'];
        final i = after == null ? -1 : server.indexWhere((m) => m['id'] == after);
        data = {'messages': server.sublist(i + 1)};
      }
      h.resolve(Response(requestOptions: r, statusCode: 200, data: {'data': data}));
    }));
    return MerchantApi(ApiClient(dio: dio), store: PeerStore.of(user));
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('chat-order');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    online = true;
    server = [
      {'id': 'S1', 'mine': false, 'kind': 'text', 'text': 'old 1', 'created_at': stamp()},
      {'id': 'S2', 'mine': false, 'kind': 'text', 'text': 'old 2', 'created_at': stamp()},
    ];
    user = 'u-${DateTime.now().microsecondsSinceEpoch}';
    api = build();
  });

  tearDown(() => dir.delete(recursive: true));

  List<String> labels(List<Map<String, dynamic>> rows) =>
      [for (final m in rows) '${m['text'] ?? m['invoice_number']}'];

  test('offline text, invoice, text: bottom, in order, before and after delivery', () async {
    final page = ChatTimeline();
    page.merge(await api.chatMessages('L1', side: 'merchant'));
    online = false;
    // The phone's clock runs a little behind the server (common).
    for (final (kind, text, file, id) in [
      ('text', 'a', null, 'c1'),
      ('invoice', null, 'INV-7', 'c2'),
      ('text', 'b', null, 'c3'),
    ]) {
      final r = await api.sendChat('L1', kind: kind, text: text, fileName: file,
          invoiceId: kind == 'invoice' ? 'op-7' : null, clientId: id, side: 'merchant');
      page.merge([Map<String, dynamic>.from(r['message'] as Map)]);
    }
    expect(labels(page.messages), ['old 1', 'old 2', 'a', 'INV-7', 'b']);

    // The app restarts offline.
    api = build();
    final reopened = ChatTimeline()..merge(await api.chatMessages('L1', side: 'merchant'));
    expect(labels(reopened.messages), ['old 1', 'old 2', 'a', 'INV-7', 'b']);
    expect(reopened.messages.skip(2).every((m) => m['mine'] == true), isTrue);

    // Someone else wrote meanwhile (server time earlier than nothing of ours).
    online = true;
    expect(await api.sendQueuedChat(), 3);
    final after = ChatTimeline()..merge(await api.chatMessages('L1', side: 'merchant'));
    expect(labels(after.messages), ['old 1', 'old 2', 'a', 'INV-7', 'b']);
    reopened.merge(await api.chatMessages('L1', side: 'merchant'));
    expect(labels(reopened.messages), ['old 1', 'old 2', 'a', 'INV-7', 'b']);
  });

  test('a phone clock behind the server never puts new messages above old ones', () async {
    clock = DateTime.now().toUtc().add(const Duration(hours: 3)); // server ahead of the phone
    server.add({'id': 'S3', 'mine': false, 'kind': 'text', 'text': 'latest', 'created_at': stamp()});
    final page = ChatTimeline()..merge(await api.chatMessages('L1', side: 'merchant'));
    online = false;
    final r = await api.sendChat('L1', kind: 'invoice', fileName: 'INV-9', invoiceId: 'op-9',
        clientId: 'c9', side: 'merchant');
    page.merge([Map<String, dynamic>.from(r['message'] as Map)]);
    expect(labels(page.messages).last, 'INV-9');
    api = build();
    final reopened = ChatTimeline()..merge(await api.chatMessages('L1', side: 'merchant'));
    expect(labels(reopened.messages).last, 'INV-9');
  });
}
