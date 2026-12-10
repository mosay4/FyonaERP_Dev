import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';

/// Production readiness (10-12): the release names its server at build
/// time; only an encrypted address on the company's own domain is accepted.
void main() {
  test('only an HTTPS /api/v1 address on fyonacompany.com is approved', () {
    for (final ok in [
      'https://api.fyonacompany.com/api/v1',
      'https://erp-api.fyonacompany.com/api/v1',
      'https://qa.fyonacompany.com:18443/api/v1',
    ]) {
      expect(DirectoryPilotBuild.approved(ok), isTrue, reason: ok);
    }
    for (final bad in [
      'http://api.fyonacompany.com/api/v1', // not encrypted
      'https://api.fyonacompany.com.evil.test/api/v1',
      'https://evilfyonacompany.com/api/v1',
      'https://fyonacompany.com.evil.test/api/v1',
      'https://user:pass@api.fyonacompany.com/api/v1',
      'https://api.fyonacompany.com/api/v1?x=1',
      'https://api.fyonacompany.com/other',
      'https://187.7.30.197/api/v1',
      'https://API.fyonacompany.com@evil.test/api/v1',
      '',
    ]) {
      expect(DirectoryPilotBuild.approved(bad), isFalse, reason: bad);
    }
  });
}
