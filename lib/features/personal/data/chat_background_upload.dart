import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/background/background_sync.dart';

/// The device copy of every chat attachment that has not reached the other
/// side yet (owner 08-12: pictures, videos and files written offline
/// vanished from the conversation once the app was closed).
///
/// Each job is a JSON file plus the attachment copied next to it. It is
/// removed only when the server accepted the message (or the user cancelled
/// it). [ChatUploadManager.restore] brings the pending bubbles back after a
/// restart and sends them — in the app, or in the background sync with the
/// app closed (see [BackgroundSync]). No sign-in token is ever written here:
/// the sender uses the account's current session.
class ChatBackgroundUpload {
  static Directory? debugDirectory;

  static Future<Directory> _dir() async {
    final fixed = debugDirectory;
    if (fixed != null) return fixed;
    final docs = await getApplicationDocumentsDirectory();
    final d = Directory('${docs.path}/chat_upload_queue');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  static Future<String?> _copy(
    String? path,
    String id,
    int index,
    String name,
    Uint8List? bytes,
  ) async {
    final dir = await _dir();
    final safe = name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final target = '${dir.path}/${id}_$index-$safe';
    if (bytes != null) {
      await File(target).writeAsBytes(bytes, flush: true);
      return target;
    }
    if (path != null && path.isNotEmpty) {
      final f = File(path);
      if (await f.exists()) {
        await f.copy(target);
        return target;
      }
    }
    return null;
  }

  static Future<void> _write(String id, Map<String, dynamic> job) async {
    final file = File('${(await _dir()).path}/$id.json');
    // Written whole, then renamed: a crash never leaves half a job.
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(job), flush: true);
    await tmp.rename(file.path);
  }

  static Future<void> enqueueSingle({
    required String linkId,
    required String side,
    required String kind,
    required String id,
    Uint8List? bytes,
    String? path,
    required String fileName,
    String? caption,
    String? replyToId,
    int? durationMs,
  }) async {
    try {
      final stored = await _copy(path, id, 0, fileName, bytes);
      if (stored == null) return;
      await _write(id, {
        'id': id,
        'type': 'single',
        'link_id': linkId,
        'side': side,
        'kind': kind,
        'file_name': fileName,
        'path': stored,
        'caption': caption,
        'reply_to_id': replyToId,
        'duration_ms': durationMs,
        'created_at': DateTime.now().toUtc().toIso8601String(),
      });
      await touch(id);
      await BackgroundSync.request();
    } catch (_) {}
  }

  static Future<void> enqueueAlbum({
    required String linkId,
    required String side,
    required String id,
    required List<Map<String, dynamic>> items,
    String? caption,
    String? replyToId,
  }) async {
    try {
      final stored = <Map<String, dynamic>>[];
      for (var i = 0; i < items.length; i++) {
        final it = items[i];
        final path = await _copy(
          it['path'] == null ? null : '${it['path']}',
          id,
          i,
          '${it['name']}',
          it['bytes'] as Uint8List?,
        );
        if (path == null) continue;
        stored.add({
          'path': path,
          'name': '${it['name']}',
          'kind': '${it['kind']}',
        });
      }
      if (stored.isEmpty) return;
      await _write(id, {
        'id': id,
        'type': 'album',
        'link_id': linkId,
        'side': side,
        'kind': 'album',
        'media': stored,
        'caption': caption,
        'reply_to_id': replyToId,
        'created_at': DateTime.now().toUtc().toIso8601String(),
      });
      await touch(id);
      await BackgroundSync.request();
    } catch (_) {}
  }

  /// «This job is being sent right now» (refreshed every few seconds by the
  /// sender): another engine (app ↔ background sync) leaves it alone.
  static Future<void> touch(String id) async {
    try {
      final d = await _dir();
      await File('${d.path}/$id.live').writeAsString('1', flush: true);
    } catch (_) {}
  }

  /// A failure the user must retry (red bubble) is kept as such across
  /// restarts; a retry clears it and asks for a background run.
  static Future<void> setFailed(String id, bool failed) async {
    try {
      final dir = await _dir();
      final file = File('${dir.path}/$id.json');
      if (!await file.exists()) return;
      final job = Map<String, dynamic>.from(
        jsonDecode(await file.readAsString()) as Map,
      );
      if ((job['failed'] == true) == failed) return;
      job['failed'] = failed;
      await _write(id, job);
      if (!failed) await BackgroundSync.request();
    } catch (_) {}
  }

  static Future<void> remove(String id) async {
    try {
      final dir = await _dir();
      try {
        final live = File('${dir.path}/$id.live');
        if (await live.exists()) await live.delete();
      } catch (_) {}
      // A completion/cancel tombstone closes the race where another engine
      // read the job just before it was finished here.
      await File('${dir.path}/$id.done').writeAsString('1', flush: true);
      final f = File('${dir.path}/$id.json');
      if (await f.exists()) {
        final job = jsonDecode(await f.readAsString()) as Map;
        for (final m in (job['media'] as List? ?? const [])) {
          if (m is Map && m['path'] != null) {
            final p = File('${m['path']}');
            if (await p.exists()) await p.delete();
          }
        }
        if (job['path'] != null) {
          final p = File('${job['path']}');
          if (await p.exists()) await p.delete();
        }
        await f.delete();
      }
    } catch (_) {}
  }

  /// Every attachment still waiting on this device, oldest first. Jobs that
  /// another engine is sending right now carry `sending_elsewhere: true`.
  static Future<List<Map<String, dynamic>>> saved() async {
    final out = <Map<String, dynamic>>[];
    try {
      final dir = await _dir();
      if (!await dir.exists()) return out;
      await for (final entity in dir.list()) {
        if (entity is! File || !entity.path.endsWith('.json')) continue;
        final base = entity.path.substring(0, entity.path.length - 5);
        final done = File('$base.done');
        if (await done.exists()) {
          // Accepted already: finish the cleanup the other engine started.
          try {
            await entity.delete();
            await done.delete();
          } catch (_) {}
          continue;
        }
        Map<String, dynamic> job;
        try {
          job = Map<String, dynamic>.from(
            jsonDecode(await entity.readAsString()) as Map,
          );
        } catch (_) {
          continue;
        }
        if ('${job['id'] ?? ''}'.isEmpty ||
            '${job['link_id'] ?? ''}'.isEmpty) {
          continue;
        }
        final live = File('$base.live');
        if (await live.exists()) {
          final age = DateTime.now().difference((await live.stat()).modified);
          if (age < const Duration(seconds: 20)) {
            job['sending_elsewhere'] = true;
          }
        }
        out.add(job);
      }
      // Old done tombstones of jobs that no longer exist.
      await for (final entity in dir.list()) {
        if (entity is File && entity.path.endsWith('.done')) {
          final json = File(entity.path.replaceFirst(RegExp(r'\.done$'), '.json'));
          if (!await json.exists() &&
              DateTime.now().difference((await entity.stat()).modified) >
                  const Duration(hours: 1)) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
    out.sort(
      (a, b) => '${a['created_at'] ?? ''}'.compareTo('${b['created_at'] ?? ''}'),
    );
    return out;
  }
}
