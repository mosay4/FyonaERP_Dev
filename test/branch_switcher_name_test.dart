// Owner 11-12: the main branch renamed in «إدارة الفروع» still showed the
// account holder's name in the branch switcher.
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/branches/data/branch_api.dart';

class _Docs extends PathProviderPlatform {
  _Docs(this.root);
  final String root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the switcher shows the name given in branch management', () async {
    SharedPreferences.setMockInitialValues({});
    final docs = await Directory.systemTemp.createTemp('branch-name-');
    addTearDown(() => docs.delete(recursive: true));
    PathProviderPlatform.instance = _Docs(docs.path);
    const main = '11111111-1111-4111-8111-111111111111';
    var online = true;
    final dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:1/api/v1'));
    dio.interceptors.add(InterceptorsWrapper(onRequest: (r, h) {
      if (!online) {
        return h.reject(DioException.connectionError(requestOptions: r, reason: 'offline'));
      }
      final branches = [
        {'id': main, 'name': 'عبدالرحمن القرشي', 'is_default': true},
      ];
      h.resolve(Response(requestOptions: r, data: {
        'data': switch (r.path) {
          '/branches/access' => {
              'companies': [
                {'organization_id': 'org-1', 'role': 'owner', 'organization_name': 'x', 'branches': branches},
                {'organization_id': 'org-2', 'role': 'member', 'branches': [
                  {'id': 'm-1', 'name': 'فرع التاجر'},
                ]},
              ],
            },
          '/business/media-transit' => {'items': <Map<String, dynamic>>[]},
          _ => {'branches': branches},
        },
      }));
    }));
    final api = BranchApi(ApiClient(dio: dio), account: 'u1', homeOrganization: 'org-1');
    await api.list(archived: true);
    await api.rename(main, 'الفرع الرئيسي - صنعاء');

    List<String> names(List<Map<String, dynamic>> companies) => [
          for (final c in companies)
            for (final b in (c['branches'] as List)) '${(b as Map)['name']}',
        ];
    expect(names(await api.access()), ['الفرع الرئيسي - صنعاء', 'فرع التاجر']);
    online = false;
    expect(names(await api.access()), ['الفرع الرئيسي - صنعاء', 'فرع التاجر']);
  });
}
