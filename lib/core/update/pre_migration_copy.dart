import 'dart:io';

/// Update safety (round 2): before a database is opened by a build with a
/// newer schema, keep one copy of the file exactly as it is (still encrypted
/// — it is copied byte for byte, never decrypted). The migration itself runs
/// in one transaction and rolls back on failure; this copy is the extra net
/// should a migration bug only show later. One copy per database, replaced
/// at the next upgrade; nothing leaves the device.
class PreMigrationCopy {
  static const _parts = ['', '-wal', '-shm', '-journal'];

  static String markerOf(String path) => '$path.schema';
  static String copyOf(String path) => '$path.pre-upgrade';

  /// Call before opening. Copies when the file exists and was last opened
  /// with an older (or unknown) schema. Never throws: a failed copy must not
  /// stop the app from opening its data.
  static Future<bool> beforeOpen(String path, int schema) async {
    try {
      if (!await File(path).exists()) return false;
      final marker = File(markerOf(path));
      final prev = await marker.exists()
          ? int.tryParse((await marker.readAsString()).trim())
          : null;
      if (prev != null && prev >= schema) return false;
      for (final s in _parts) {
        final src = File('$path$s'), dst = File('${copyOf(path)}$s');
        if (await dst.exists()) await dst.delete();
        if (await src.exists()) await src.copy(dst.path);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Removes the copy (account reset / wipe): it must not outlive the data.
  static Future<void> discard(String path) async {
    for (final s in _parts) {
      final f = File('${copyOf(path)}$s');
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  /// Call after a successful open (migration done).
  static Future<void> afterOpen(String path, int schema) async {
    try {
      await File(markerOf(path)).writeAsString('$schema', flush: true);
    } catch (_) {}
  }
}
