// Owner 05-12: one server welcome showed as 43 identical rows. Every refresh
// used to INSERT the fetched list again into an account-less local table.
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/notifications/domain/services/notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Server extends Interceptor {
  List<Map<String, dynamic>> rows = [];
  @override
  void onRequest(RequestOptions o, RequestInterceptorHandler h) {
    h.resolve(Response(requestOptions: o, statusCode: 200, data: {
      'data': {'items': rows, 'total': rows.length}
    }));
  }
}

Map<String, dynamic> row(String id, {bool read = false}) => {
      'id': id,
      'type': 'success',
      'title': 'شركة فيونا',
      'message': 'يا مراحب',
      'is_read': read,
      'created_at': '2026-12-05T09:12:51',
      'is_system': true,
    };

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('repeated refreshes keep ONE copy per server row', () async {
    final server = _Server()..rows = [row('a1')];
    final dio = Dio(BaseOptions(baseUrl: 'https://x.test'))..interceptors.add(server);
    final s = NotificationServiceImpl(apiClient: ApiClient(dio: dio))..accountKey = 'user-1';
    for (var i = 0; i < 43; i++) {
      await s.getAll();
    }
    final cached = await s.getCached();
    expect(cached, hasLength(1));
    expect(cached.single.id, 'a1');
    // The server says read → the copy says read (replaced, not appended).
    server.rows = [row('a1', read: true), row('b2')];
    await s.getAll();
    final again = await s.getCached();
    expect(again.map((n) => n.id), ['a1', 'b2']);
    expect(again.first.isRead, isTrue);
  });

  test('another account on the same device sees nothing of the first', () async {
    final server = _Server()..rows = [row('a1')];
    final dio = Dio(BaseOptions(baseUrl: 'https://x.test'))..interceptors.add(server);
    await (NotificationServiceImpl(apiClient: ApiClient(dio: dio))..accountKey = 'user-1').getAll();
    final other = NotificationServiceImpl(apiClient: ApiClient(dio: dio))..accountKey = 'user-2';
    expect(await other.getCached(), isEmpty);
    expect(await NotificationServiceImpl(apiClient: ApiClient(dio: dio)).getCached(), isEmpty);
  });
}
