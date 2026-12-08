import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/branches/data/branch_api.dart';
import 'package:fyona_flutter/features/branches/data/branch_scope.dart';

/// Owner 08-12: an employee working in the employer's branch reopened the app
/// in Personal. The saved place (branch or all branches) is reopened when it
/// belongs to this account and is still open to it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const base = 'http://127.0.0.1:1/api/v1';
  final owner = jsonEncode([base, 'employee', 'own-org']);

  Future<BranchApi> setUp(List<Map<String, Object?>> companies) async {
    SharedPreferences.setMockInitialValues({
      BranchScope.accessCacheKey(owner): jsonEncode(companies),
    });
    return BranchApi(
      ApiClient(dio: Dio(BaseOptions(baseUrl: base))),
      account: 'employee',
      homeOrganization: 'own-org',
    );
  }

  final employer = {
    'organization_id': 'employer',
    'role': 'member',
    'branches': [
      {'id': 'b1', 'name': 'الفرع 1'},
      {'id': 'b2', 'name': 'الفرع 2'},
    ],
  };

  void select({String? branch, bool all = false, String org = 'employer', String? by}) {
    BranchScope.organizationId = org;
    BranchScope.branchId = branch;
    BranchScope.allMode = all;
    BranchScope.selectionOwner = by ?? owner;
  }

  tearDown(() => select(org: 'x', by: 'x'));

  test("the employer's branch and all-branches reopen", () async {
    final api = await setUp([employer]);
    select(branch: 'b2');
    expect(await api.savedSelectionUsable(), isTrue);
    select(all: true);
    expect(await api.savedSelectionUsable(), isTrue);
  });

  test('a branch no longer granted, a closed company or another account: not reopened', () async {
    var api = await setUp([employer]);
    select(branch: 'b9');
    expect(await api.savedSelectionUsable(), isFalse);
    select(branch: 'b1', by: jsonEncode([base, 'someone-else', 'x']));
    expect(await api.savedSelectionUsable(), isFalse);
    api = await setUp([{...employer, 'owner_expired': true}]);
    select(branch: 'b1');
    expect(await api.savedSelectionUsable(), isFalse);
    api = await setUp([{...employer, 'offline_all_denied': true}]);
    select(all: true);
    expect(await api.savedSelectionUsable(), isFalse);
  });
}
