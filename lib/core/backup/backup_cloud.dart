import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../media/media_store.dart';
import '../media/media_sync.dart';
import '../network/api_client.dart';
import 'backup_service.dart';

/// The FYONA server side of cloud backups: it only issues short-lived signed
/// URLs for this user's / organisation's private area (derived from the
/// session on the server, never from the request). Parts go straight
/// between the device and Cloudflare R2; they are already encrypted with a
/// key the server never sees.
abstract class BackupRemote {
  Future<String> uploadUrl(String backupId, String part, int size);
  Future<String> downloadUrl(String backupId, String part);
  Future<List<Map<String, dynamic>>> list();
  Future<void> delete(String backupId);
}

/// A remote that gives many parts' links in one request (Business).
abstract class BatchBackupRemote {
  /// Upload links of [parts] (name → size), in the same order.
  Future<List<String>> uploadUrls(String backupId, List<(String, int)> parts);
  Future<List<String>> downloadUrls(String backupId, List<String> parts);

  /// Parts [from] already holds, copied inside the storage into [to] (no
  /// upload). Returns the ones copied.
  Future<List<String>> copyParts(String from, String to, List<String> parts);
}

class ApiBackupRemote implements BackupRemote, BatchBackupRemote {
  ApiBackupRemote(this._api, this.section);
  final ApiClient _api;
  final MediaSection section; // personal or business

  String get _base => section == MediaSection.business ? '/business-storage' : '/storage';
  Map<String, dynamic> get _scope => section == MediaSection.business ? const {} : const {'section': 'personal'};

  Map<String, dynamic> _data(Response r) {
    final m = r.data is Map ? r.data as Map : const {};
    return m['data'] is Map ? Map<String, dynamic>.from(m['data'] as Map) : const {};
  }

  @override
  Future<String> uploadUrl(String backupId, String part, int size) async => '${_data(await _api.post<Map<String, dynamic>>(
          '$_base/upload-url',
          data: {..._scope, 'area': 'b', 'backup_id': backupId, 'part': part, 'size': size,
            'content_type': 'application/octet-stream'}))['url']}';

  @override
  Future<String> downloadUrl(String backupId, String part) async => '${_data(await _api.post<Map<String, dynamic>>(
          '$_base/download-url', data: {..._scope, 'area': 'b', 'backup_id': backupId, 'part': part}))['url']}';

  @override
  Future<List<String>> uploadUrls(String backupId, List<(String, int)> parts) async {
    if (section != MediaSection.business) {
      return [for (final (p, size) in parts) await uploadUrl(backupId, p, size)];
    }
    final r = await _api.post<Map<String, dynamic>>('$_base/upload-urls', data: {
      'items': [
        for (final (p, size) in parts)
          {'area': 'b', 'backup_id': backupId, 'part': p, 'size': size, 'content_type': 'application/octet-stream'},
      ],
    });
    return [for (final x in (_data(r)['items'] as List)) '${(x as Map)['url']}'];
  }

  @override
  Future<List<String>> downloadUrls(String backupId, List<String> parts) async {
    if (section != MediaSection.business) return [for (final p in parts) await downloadUrl(backupId, p)];
    final r = await _api.post<Map<String, dynamic>>('$_base/download-urls', data: {
      'items': [for (final p in parts) {'area': 'b', 'backup_id': backupId, 'part': p}],
    });
    return [for (final x in (_data(r)['items'] as List)) '${(x as Map)['url']}'];
  }

  @override
  Future<List<String>> copyParts(String from, String to, List<String> parts) async {
    if (section != MediaSection.business) return const [];
    final r = await _api.post<Map<String, dynamic>>('$_base/copy-parts',
        data: {'from_backup': from, 'to_backup': to, 'parts': parts});
    return [for (final p in (_data(r)['copied'] as List? ?? const [])) '$p'];
  }

  @override
  Future<List<Map<String, dynamic>>> list() async {
    final r = await _api.get<Map<String, dynamic>>('$_base/backups',
        queryParameters: section == MediaSection.business ? null : {'section': 'personal'});
    return [for (final b in (_data(r)['backups'] as List? ?? const [])) Map<String, dynamic>.from(b as Map)];
  }

  @override
  Future<void> delete(String backupId) => _api.delete<Map<String, dynamic>>('$_base/backups/$backupId',
      queryParameters: section == MediaSection.business ? null : {'section': 'personal'});
}

/// Cloudflare R2 as a backup destination (through [BackupRemote]).
class CloudBackupDestination implements BackupDestination {
  CloudBackupDestination(this.remote, {MediaTransfer? transfer, required this.temp})
      : transfer = transfer ?? HttpMediaTransfer();
  final BackupRemote remote;
  final MediaTransfer transfer;
  final Directory temp;

  @override
  String get id => 'r2';

  @override
  Future<void> put(String backupId, String part, Uint8List data) async {
    await temp.create(recursive: true);
    final f = File('${temp.path}/up-${DateTime.now().microsecondsSinceEpoch}');
    await f.writeAsBytes(data, flush: true);
    try {
      await putFile(backupId, part, f);
    } finally {
      if (f.existsSync()) f.deleteSync();
    }
  }

  /// To a link already given (batch links).
  Future<void> putFileAt(String url, File source) async {
    final size = await source.length();
    final code = await transfer.put(url, {'content-type': 'application/octet-stream', 'content-length': '$size'}, source);
    if (code != 200) throw HttpException('upload: $code');
  }

  /// Streamed from disk (a chunk is ≤ 32 MB; never read whole).
  @override
  Future<void> putFile(String backupId, String part, File source, {bool move = false}) async {
    final size = await source.length();
    final url = await remote.uploadUrl(backupId, part, size);
    final code = await transfer.put(url, {'content-type': 'application/octet-stream', 'content-length': '$size'}, source);
    if (code != 200) throw HttpException('upload $part: $code');
    if (move && source.existsSync()) source.deleteSync();
  }

  @override
  Future<Uint8List?> get(String backupId, String part) async {
    final f = File('${temp.path}/dl-${DateTime.now().microsecondsSinceEpoch}');
    try {
      if (!await getFile(backupId, part, f)) return null;
      if (await f.length() > backupSmallPartMax) throw const HttpException('part too large');
      return await f.readAsBytes();
    } finally {
      if (f.existsSync()) f.deleteSync();
    }
  }

  @override
  Future<bool> getFile(String backupId, String part, File into) async {
    try {
      return await transfer.download(await remote.downloadUrl(backupId, part), into);
    } on HttpException catch (e) {
      if (e.message.contains('404')) return false;
      rethrow;
    }
  }

  @override
  Future<bool> has(String backupId, String part) async {
    final f = File('${temp.path}/has-${DateTime.now().microsecondsSinceEpoch}');
    try {
      return await getFile(backupId, part, f);
    } finally {
      if (f.existsSync()) f.deleteSync();
    }
  }

  @override
  Future<List<String>> sets() async =>
      [for (final b in await remote.list()) if (b['complete'] == true) '${b['backup_id']}']..sort();

  @override
  Future<void> deleteSet(String backupId) => remote.delete(backupId);
}

/// Uploads a local set folder to the cloud: only files not sent yet (by
/// name + size + time), `manifest.enc` always last, so the cloud copy is
/// either the previous complete state or the new complete state.
class BackupMirror {
  BackupMirror(this.cloud);
  final CloudBackupDestination cloud;

  /// The marker uploaded once every picture of the set is on FYONA SERVER.
  static const mediaDone = 'media.done';

  static bool isMedia(String part) => part.startsWith('m-');

  /// The set's DATA first (records, extras, key, then `manifest.enc` last):
  /// once this returns, the copy on FYONA SERVER can be restored. Pictures
  /// are sent by [pushMedia], in the background.
  Future<int> push(Directory setDir, String backupId, Map<String, String> sent, {int parallel = 8}) =>
      _push(setDir, backupId, sent, media: false, parallel: parallel);

  /// The set's pictures (`m-…`), each once: a part already sent is skipped,
  /// a part an earlier set of the account holds ([copyFrom]: set → parts it
  /// has) is copied inside the storage, the rest is uploaded 8 at a time.
  /// Progress is in [sent] (resumes after a cut). Returns how many are still
  /// missing (0: `media.done` is there).
  Future<int> pushMedia(Directory setDir, String backupId, Map<String, String> sent,
      {Map<String, Set<String>> copyFrom = const {}, int parallel = 8, void Function(int done, int total)? onProgress}) async {
    await _push(setDir, backupId, sent,
        media: true, parallel: parallel, copyFrom: copyFrom, onProgress: onProgress);
    final missing = [
      await for (final e in setDir.list())
        if (e is File && isMedia(_name(e)) && !e.path.endsWith('.tmp') && sent[_name(e)] == null) e,
    ];
    if (missing.isEmpty && sent[mediaDone] == null) {
      final marker = File('${setDir.parent.path}/.${backupId}-$mediaDone');
      await marker.writeAsString('ok');
      try {
        await cloud.putFile(backupId, mediaDone, marker);
      } finally {
        if (await marker.exists()) await marker.delete();
      }
      sent[mediaDone] = 'ok';
    }
    return missing.length;
  }

  Future<int> _push(Directory setDir, String backupId, Map<String, String> sent,
      {required bool media,
      int parallel = 8,
      Map<String, Set<String>> copyFrom = const {},
      void Function(int done, int total)? onProgress}) async {
    if (!await setDir.exists()) return 0;
    final files = [
      await for (final e in setDir.list())
        if (e is File && !e.path.endsWith('.tmp') && isMedia(_name(e)) == media) e,
    ];
    final todo = <(File, String)>[];
    File? manifest;
    String? manifestTag;
    for (final f in files) {
      final st = await f.stat();
      // A picture never changes (its name is its fingerprint): once sent,
      // it is not looked at again.
      final tag = media ? 'm' : '${st.size}:${st.modified.microsecondsSinceEpoch}';
      if (sent[_name(f)] == tag || (media && sent[_name(f)] != null)) continue;
      if (_name(f) == 'manifest.enc') {
        manifest = f;
        manifestTag = tag;
      } else {
        todo.add((f, tag));
      }
    }
    var n = 0;
    final Object remote = cloud.remote;
    final batch = remote is BatchBackupRemote ? remote : null;
    // Copied inside the storage from an earlier set that has them.
    if (batch != null && copyFrom.isNotEmpty && todo.isNotEmpty) {
      for (final e in copyFrom.entries) {
        final wanted = [for (final (f, _) in todo) if (e.value.contains(_name(f))) _name(f)];
        for (var i = 0; i < wanted.length; i += 200) {
          final group = wanted.sublist(i, i + 200 > wanted.length ? wanted.length : i + 200);
          final copied = (await batch.copyParts(e.key, backupId, group)).toSet();
          for (final (f, tag) in todo) {
            if (copied.contains(_name(f))) {
              sent[_name(f)] = tag;
              n++;
            }
          }
        }
        todo.removeWhere((t) => sent[_name(t.$1)] != null);
      }
    }
    final total = todo.length;
    var done = 0;
    for (var i = 0; i < todo.length; i += 200) {
      final group = todo.sublist(i, i + 200 > todo.length ? todo.length : i + 200);
      final urls = batch == null
          ? null
          : await batch.uploadUrls(backupId, [for (final (f, _) in group) (_name(f), await f.length())]);
      var next = 0;
      Future<void> worker() async {
        while (next < group.length) {
          final k = next++;
          final (f, tag) = group[k];
          if (urls != null) {
            await cloud.putFileAt(urls[k], f);
          } else {
            await cloud.putFile(backupId, _name(f), f);
          }
          sent[_name(f)] = tag;
          n++;
          onProgress?.call(++done, total);
        }
      }

      await Future.wait([for (var w = 0; w < parallel; w++) worker()]);
    }
    if (manifest != null) {
      await cloud.putFile(backupId, 'manifest.enc', manifest);
      sent['manifest.enc'] = manifestTag!;
      n++;
    }
    return n;
  }

  /// Copies a complete cloud set into a local folder (for restore).
  Future<void> pull(String backupId, Directory into, Iterable<String> parts,
      {int parallel = 8, void Function(int done, int total)? onProgress}) async {
    await into.create(recursive: true);
    final todo = [
      for (final p in parts)
        if (!await File('${into.path}/$p').exists()) p, // already fetched (resumed restore)
    ];
    final Object remote = cloud.remote;
    final batch = remote is BatchBackupRemote ? remote : null;
    var done = 0;
    for (var i = 0; i < todo.length; i += 200) {
      final group = todo.sublist(i, i + 200 > todo.length ? todo.length : i + 200);
      final urls = batch == null ? null : await batch.downloadUrls(backupId, group);
      var next = 0;
      Future<void> worker() async {
        while (next < group.length) {
          final k = next++;
          final f = File('${into.path}/${group[k]}');
          // Missing parts are reported by the restorer, before anything is used.
          if (urls != null) {
            try {
              await cloud.transfer.download(urls[k], f);
            } on HttpException catch (e) {
              if (!e.message.contains('404')) rethrow;
            }
          } else {
            await cloud.getFile(backupId, group[k], f);
          }
          onProgress?.call(++done, todo.length);
        }
      }

      await Future.wait([for (var w = 0; w < parallel; w++) worker()]);
    }
  }

  static String _name(File f) => f.uri.pathSegments.last;
}
