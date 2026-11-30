import 'dart:io';

/// Removes a test's temporary folder. Windows keeps a file busy for a
/// moment after it is closed (and its virus scanner may hold it), so there
/// the delete is retried for a few seconds and then left to the system's
/// temp cleanup; anywhere else a failure is a real failure. It never
/// touches what the test itself checked.
Future<void> deleteTempDir(Directory dir) async {
  for (var i = 0; i < 20; i++) {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
      return;
    } on FileSystemException {
      if (!Platform.isWindows) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }
}
