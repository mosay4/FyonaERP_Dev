import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:fyona_flutter/core/network/api_client.dart';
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

/// Owner 08-12: with the internet off, linked merchants never disappear and
/// the conversation opens and sends like WhatsApp (queued as «sending»).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late bool online;
  late List<String> posted;
  late MerchantApi api;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('peer-offline');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    online = true;
    posted = [];
    final dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:1/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (r, h) {
          if (!online) {
            return h.reject(
              DioException.connectionError(
                requestOptions: r,
                reason: 'offline',
                error: const SocketException('offline'),
              ),
            );
          }
          if (r.method == 'POST') posted.add(r.path);
          final Object data = switch (r.path) {
            '/me/merchant-links' => [
              {
                'link_id': 'L1',
                'kind': 'customer',
                'merchant_name': 'متجر الأمل',
                'status': 'active',
              },
            ],
            '/me/merchant-invites' => <Object>[],
            '/chat/L1/messages' when r.method == 'POST' => {
              'message': {'id': 'S1', 'kind': 'text', 'mine': true},
            },
            '/chat/L1/messages' => {'messages': <Object>[]},
            _ => <String, Object>{},
          };
          h.resolve(Response(requestOptions: r, statusCode: 200, data: data));
        },
      ),
    );
    api = MerchantApi(
      ApiClient(dio: dio),
      store: PeerStore.of('u-${DateTime.now().microsecondsSinceEpoch}'),
    );
  });

  tearDown(() => dir.delete(recursive: true));

  test('linked merchants stay on the phone offline', () async {
    expect((await api.myMerchants()).single['merchant_name'], 'متجر الأمل');
    await api.myInvites();
    online = false;
    final kept = await api.myMerchants();
    expect(kept.single['link_id'], 'L1');
    expect(await api.myInvites(), isEmpty);
  });

  test('a chat never opened online still opens offline, named', () async {
    await api.myMerchants();
    online = false;
    final info = await api.chatInfo('L1', side: 'personal');
    expect(info['offline'], isTrue);
    expect(info['other_name'], 'متجر الأمل');
    // Merchant side: no throw; the opening screen supplies the name.
    final merchant = await api.chatInfo('L1', side: 'merchant');
    expect(merchant['offline'], isTrue);
    expect(await api.chatMessages('L1', side: 'personal'), isEmpty);
  });

  test('written offline: shown as sending, delivered once back', () async {
    online = false;
    final r = await api.sendChat('L1', kind: 'text', text: 'hi', clientId: 'c1');
    expect(r['queued'], isTrue);
    expect(r['message']['status'], 'sending');
    final shown = await api.chatMessages('L1', side: 'personal');
    expect(shown.single['status'], 'sending');
    expect(await api.sendQueuedChat(), 0);
    online = true;
    expect(await api.sendQueuedChat(), 1);
    expect(posted, ['/chat/L1/messages']);
    expect(await api.sendQueuedChat(), 0);
  });

  test('an invoice written offline keeps its number on screen', () async {
    online = false;
    await api.sendChat(
      'L1',
      kind: 'invoice',
      invoiceId: 'op-1',
      fileName: 'INV-15',
      clientId: 'c2',
    );
    final shown = await api.chatMessages('L1', side: 'merchant');
    expect(shown.single['invoice_number'], 'INV-15');
    expect(shown.single['status'], 'sending');
    online = true;
    expect(await api.sendQueuedChat(), 1);
  });
}
