import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/branches/data/branch_scope.dart';

String _token(Map<String, Object?> claims) {
  String part(Object o) =>
      base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
  return '${part({'alg': 'HS256'})}.${part(claims)}.sig';
}

/// Owner 08-12: a branch opened with another branch's lent context asked the
/// server for its customer's link state, got «none» from the OTHER branch and
/// showed a linked customer as «غير مرتبط».
void main() {
  tearDown(() {
    BranchScope.token = null;
    BranchScope.branchId = null;
    BranchScope.allMode = false;
  });

  test('a context lent by another branch is recognised', () {
    BranchScope.branchId = 'ksa';
    BranchScope.token = _token({'mode': 'branch', 'branch': 'hadda'});
    expect(BranchScope.borrowedToken, isTrue);
  });

  test('the branch own context, all-branches and no context are not lent', () {
    BranchScope.branchId = 'ksa';
    BranchScope.token = _token({'mode': 'branch', 'branch': 'ksa'});
    expect(BranchScope.borrowedToken, isFalse);
    BranchScope.token = null;
    expect(BranchScope.borrowedToken, isFalse);
    BranchScope.token = _token({'mode': 'all', 'branch_ids': ['ksa']});
    BranchScope.allMode = true;
    expect(BranchScope.borrowedToken, isFalse);
  });
}
