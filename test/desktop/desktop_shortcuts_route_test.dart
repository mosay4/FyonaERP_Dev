import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/router/role_config.dart';
import 'package:fyona_flutter/core/router/route_names.dart';

void main() {
  // The side menu opens the shortcuts page for business owners and
  // employees: the route guard must not bounce it back to the home.
  test('computer shortcuts page is allowed for owner and staff', () {
    expect(isRouteAllowed(RouteNames.desktopShortcuts, 'owner'), isTrue);
    expect(isRouteAllowed(RouteNames.desktopShortcuts, 'employee'), isTrue);
  });
}
