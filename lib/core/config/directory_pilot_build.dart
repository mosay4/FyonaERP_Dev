/// Build-time fence for the separate Phase 1 app. It can use the USB lab or
/// an explicitly approved HTTPS sandbox, never the production API.
abstract final class DirectoryPilotBuild {
  static const enabled = bool.fromEnvironment('FYONA_DIRECTORY_PILOT');
  static const signupEnabled =
      enabled && bool.fromEnvironment('FYONA_DIRECTORY_PILOT_SIGNUP');
  static const loopbackBase = 'http://127.0.0.1:18083/api/v1';
  static const stagingBase = 'https://qa.fyonacompany.com:18443/api/v1';
  static const accountId = String.fromEnvironment('FYONA_DIRECTORY_ACCOUNT');
  static const organizationId = String.fromEnvironment('FYONA_DIRECTORY_ORG');
  static const branchId = String.fromEnvironment('FYONA_DIRECTORY_BRANCH');
  static const setupUrl = String.fromEnvironment(
    'FYONA_DIRECTORY_SETUP_URL',
    defaultValue: loopbackBase,
  );
  static String get baseUrl => setupUri?.toString() ?? loopbackBase;

  static Uri? get setupUri =>
      const {loopbackBase, stagingBase}.contains(setupUrl) || approved(setupUrl)
      ? Uri.parse(setupUrl)
      : null;

  /// Production readiness (10-12): the public release names its own server
  /// at build time. Only an encrypted address on the company's own domain is
  /// accepted — anything else falls back to the loopback lab, as before.
  static bool approved(String url) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        uri.scheme == 'https' &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        uri.path == '/api/v1' &&
        uri.host.endsWith('.fyonacompany.com') &&
        RegExp(r'^[a-z0-9-]+(\.[a-z0-9-]+)*$').hasMatch(uri.host);
  }

  static bool allows(Uri uri) {
    final origin = setupUri ?? Uri.parse(loopbackBase);
    return uri.scheme == origin.scheme &&
        uri.host == origin.host &&
        uri.port == origin.port &&
        uri.userInfo.isEmpty;
  }
}
