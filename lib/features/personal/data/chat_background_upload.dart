import 'dart:convert';
import 'dart:io';
import 'dart:math';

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
/// Who sends a saved attachment right now.
enum ChatUploadClaim {
  /// This engine holds it: send.
  mine,

  /// Another engine (the app ↔ the background run) is sending it.
  elsewhere,

  /// Already accepted by the server (or cancelled) in another engine.
  done,
}

class ChatBackgroundUpload {
  static Directory? debugDirectory;

  /// This engine's name on the leases it holds. The app and a background
  /// run are two engines of the same process: each has its own.
  static String engine =
      '$pid-${DateTime.now().microsecondsSinceEpoch}-${Random().nextInt(1 << 30)}';

  /// A lease not renewed for this long is free (its engine stopped).
  static const leaseLength = Duration(seconds: 20);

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

  /// True when the attachment is saved on the device (survives a restart).
  static Future<bool> enqueueSingle({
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
    String? createdAt,
  }) async {
    try {
      final stored = await _copy(path, id, 0, fileName, bytes);
      if (stored == null) return false;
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
        'created_at': createdAt ?? DateTime.now().toUtc().toIso8601String(),
      });
      await BackgroundSync.request();
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> enqueueAlbum({
    required String linkId,
    required String side,
    required String id,
    required List<Map<String, dynamic>> items,
    String? caption,
    String? replyToId,
    String? createdAt,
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
      if (stored.isEmpty) return false;
      await _write(id, {
        'id': id,
        'type': 'album',
        'link_id': linkId,
        'side': side,
        'kind': 'album',
        'media': stored,
        'caption': caption,
        'reply_to_id': replyToId,
        'created_at': createdAt ?? DateTime.now().toUtc().toIso8601String(),
      });
      await BackgroundSync.request();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// «This job is being sent right now by this engine» (renewed every few
  /// seconds while it really is being sent): the other engine leaves it.
  static Future<void> touch(String id) async {
    try {
      final d = await _dir();
      await File('${d.path}/$id.live').writeAsString(engine, flush: true);
    } catch (_) {}
  }

  /// Owner 09-12: attachments written offline left only when the app was
  /// opened. The app kept every WAITING attachment marked «being sent», so
  /// the background run skipped them all (texts and invoices went, pictures
  /// and files stayed). Now an attachment is held only while it is really
  /// being sent; before each try the sender asks who holds it.
  static Future<ChatUploadClaim> claim(String id, {bool saved = true}) async {
    try {
      final d = await _dir();
      if (await File('${d.path}/$id.done').exists()) return ChatUploadClaim.done;
      // A saved attachment whose file is gone was finished and tidied up.
      if (saved && !await File('${d.path}/$id.json').exists()) {
        return ChatUploadClaim.done;
      }
      final live = File('${d.path}/$id.live');
      if (await _heldElsewhere(live)) return ChatUploadClaim.elsewhere;
      await live.writeAsString(engine, flush: true);
      // Two engines asking in the same instant: the last writer holds it.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (await _heldElsewhere(live)) return ChatUploadClaim.elsewhere;
      if (await File('${d.path}/$id.done').exists()) return ChatUploadClaim.done;
      return ChatUploadClaim.mine;
    } catch (_) {
      return ChatUploadClaim.mine;
    }
  }

  static Future<bool> _heldElsewhere(File live) async {
    try {
      if (!await live.exists()) return false;
      final age = DateTime.now().difference((await live.stat()).modified);
      if (age >= leaseLength) return false;
      return (await live.readAsString()).trim() != engine;
    } catch (_) {
      return false;
    }
  }

  /// Waiting (no internet): the attachment is free for whichever engine has
  /// the network first.
  static Future<void> release(String id) async {
    try {
      final d = await _dir();
      final live = File('${d.path}/$id.live');
      if (await live.exists() && (await live.readAsString()).trim() == engine) {
        await live.delete();
      }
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
        if (await _heldElsewhere(File('$base.live'))) {
          job['sending_elsewhere'] = true;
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
