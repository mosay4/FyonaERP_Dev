import '../../../core/media/r2_relay.dart';
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../../../shared/services/notification_service.dart';
import '../../../core/localization/app_localizations.dart';

import 'merchant_api.dart';
import 'chat_background_upload.dart';
import 'chat_timeline.dart';

/// Global background uploader for chat media. Uploads/sends continue even when
/// the chat page is closed; the pending bubbles live here (per relationship)
/// and the page renders them whenever it is open.
class ChatUploadManager {
  ChatUploadManager({
    bool persist = true,
    Future<void> Function(Duration)? wait,
  }) : _persist = persist,
       _wait = wait ?? Future<void>.delayed;
  static final ChatUploadManager instance = ChatUploadManager();
  final bool _persist;
  final Future<void> Function(Duration) _wait;
  static const maxPending = 50;
  static const maxConcurrent = 3;
  final Map<String, _UploadJob> _jobs = {};
  final List<String> _waiting = [];
  int _running = 0;
  Timer? _lease;

  final Map<String, List<Map<String, dynamic>>> _pending = {};
  final Map<String, ValueNotifier<int>> _tick = {};
  final Map<String, String> _errors = {};
  final Map<String, CancelToken> _tokens = {};
  final _rnd = Random();
  final _accepted =
      StreamController<
        ({String linkId, String side, Map<String, dynamic> result})
      >.broadcast();
  Stream<({String linkId, String side, Map<String, dynamic> result})>
  get accepted => _accepted.stream;

  ValueNotifier<int> tick(String linkId) =>
      _tick.putIfAbsent(linkId, () => ValueNotifier<int>(0));

  List<Map<String, dynamic>> pending(String linkId) =>
      _pending[linkId] ?? const [];

  String? takeError(String linkId) => _errors.remove(linkId);

  static const _progressChannel = 'chat_upload_progress';

  /// The same number in every engine and after a restart (a String's
  /// hashCode is not promised to be), so a notice can always be removed.
  static int notificationId(String id) {
    var h = 0x811c9dc5;
    for (final unit in id.codeUnits) {
      h = ((h ^ unit) * 0x01000193) & 0x7fffffff;
    }
    return h;
  }

  /// Owner 09-12: «جارٍ رفع الملف» stayed in the notifications for good. It
  /// was shown the moment an attachment was written — offline too — and was
  /// «ongoing», so nothing removed it when the app was closed before the
  /// upload ended. Now it shows only while bytes are really leaving, can be
  /// swiped away, and Android removes it by itself when it stops moving.
  Future<void> _progressNotification(
    String id,
    String name,
    int pct, {
    bool cancel = false,
  }) async {
    final plugin = NotificationService.sharedPlugin;
    if (plugin == null) return;
    final notifId = notificationId(id);
    try {
      if (cancel) {
        _noticed.remove(id);
        await plugin.cancel(id: notifId);
        return;
      }
      _noticed.add(id);
      await plugin.show(
        id: notifId,
        title: AppLocalizations.t('chatUploadingMedia'),
        body: '$name • $pct%',
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            _progressChannel,
            'Chat uploads',
            channelDescription: 'Background media upload progress',
            importance: Importance.low,
            priority: Priority.low,
            showProgress: true,
            maxProgress: 100,
            progress: pct.clamp(0, 100),
            ongoing: false,
            autoCancel: false,
            onlyAlertOnce: true,
            timeoutAfter: 180000,
            icon: 'ic_launcher',
          ),
        ),
      );
    } catch (_) {}
  }

  final Set<String> _noticed = {};

  /// Upload notices left by an earlier run of the app (nothing is behind
  /// them any more) are removed.
  Future<void> _clearStaleNotifications() async {
    final plugin = NotificationService.sharedPlugin;
    if (plugin == null) return;
    try {
      final android = plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      if (android == null) return;
      final live = {for (final id in _noticed) notificationId(id)};
      for (final shown in await android.getActiveNotifications()) {
        final id = shown.id;
        if (shown.channelId == _progressChannel &&
            id != null &&
            !live.contains(id)) {
          await plugin.cancel(id: id);
        }
      }
    } catch (_) {}
  }

  /// User-initiated cancellation before the server receives the message.
  void cancel(String linkId, String id) {
    final job = _jobs.remove(id);
    _waiting.remove(id);
    if (job != null) job.cancelled = true;
    _tokens.remove(id)?.cancel('cancelled by user');
    _remove(linkId, id);
    _progressNotification(id, '', 0, cancel: true);
    if (_persist) unawaited(ChatBackgroundUpload.remove(id));
  }

  /// Polling may observe acceptance before the send response (or worker).
  bool acknowledge(String linkId, String side, Map<String, dynamic> message) {
    final id = ChatTimeline.clientId(message);
    final job = _jobs[id];
    if (job == null || job.linkId != linkId || job.side != side) return false;
    _jobs.remove(id);
    _waiting.remove(id);
    job.cancelled = true;
    _tokens.remove(id)?.cancel('already accepted');
    _remove(linkId, '$id');
    if (_persist) unawaited(ChatBackgroundUpload.remove('$id'));
    _accepted.add((linkId: linkId, side: side, result: {'message': message}));
    return true;
  }

  void retry(String linkId, String id) {
    final job = _jobs[id];
    if (job == null ||
        job.linkId != linkId ||
        job.item['failed'] != true ||
        job.item['busy'] == true)
      return;
    job.item['failed'] = false;
    job.item['busy'] = true;
    _waiting.add(id);
    _notify(linkId);
    _drain();
  }

  /// Something is still on its way (sending, or waiting for the internet).
  bool get hasWork => _jobs.values.any((job) => job.item['busy'] == true);

  /// An attachment of [linkId] written before [at] (µs) is still on its way
  /// (a red one waits for the user and holds nothing).
  bool uploadingBefore(String linkId, int at) => _jobs.values.any(
    (job) =>
        job.linkId == linkId &&
        !job.cancelled &&
        job.item['busy'] == true &&
        job.created < at,
  );

  bool _restoring = false;
  bool _cleared = false;

  /// Owner 08-12: pictures, videos and files written offline vanished from
  /// the conversation once the app was closed — their bubbles lived only in
  /// memory. Every attachment still saved on the device comes back here as
  /// «جارٍ الإرسال» (or red, if it had failed for good) and leaves by itself
  /// with the SAME client id, so the other side receives it exactly once.
  Future<int> restore(MerchantApi api) async {
    if (!_persist || _restoring) return 0;
    _restoring = true;
    var restored = 0;
    try {
      if (!_cleared) {
        _cleared = true;
        unawaited(_clearStaleNotifications());
      }
      for (final job in await ChatBackgroundUpload.saved()) {
        final id = '${job['id']}';
        // An attachment another engine is sending shows here too («جارٍ
        // الإرسال») and is taken over if that engine stops (owner 09-12:
        // they vanished from the conversation when the app was opened
        // while the background run had them).
        if (_jobs.containsKey(id)) continue;
        final linkId = '${job['link_id']}';
        final side = '${job['side'] ?? ''}';
        final caption = job['caption'] as String?;
        final replyToId = job['reply_to_id'] as String?;
        final written = DateTime.tryParse('${job['created_at'] ?? ''}')
            ?.microsecondsSinceEpoch;
        final _UploadJob upload;
        if ('${job['type']}' == 'album') {
          final items = <Map<String, dynamic>>[];
          for (final m in (job['media'] as List? ?? const []).whereType<Map>()) {
            final path = '${m['path'] ?? ''}';
            if (path.isEmpty || !await File(path).exists()) continue;
            items.add({
              'kind': '${m['kind']}',
              'name': '${m['name']}',
              'path': path,
              'bytes': await _preview('${m['kind']}', path),
            });
          }
          if (items.isEmpty) {
            await ChatBackgroundUpload.remove(id);
            continue;
          }
          final item = <String, dynamic>{
            'id': id,
            'kind': 'album',
            'media': items,
            'caption': caption,
            'progress': 0.0,
            'compressing': false,
          };
          upload = _UploadJob(
            linkId,
            side,
            item,
            0,
            Future<bool>.value(true),
            (token) => _runAlbum(
              api, linkId, side, id, item, items, caption, replyToId, token,
            ),
            created: written,
          );
        } else {
          final path = '${job['path'] ?? ''}';
          if (path.isEmpty || !await File(path).exists()) {
            await ChatBackgroundUpload.remove(id);
            continue;
          }
          final kind = '${job['kind']}';
          final fileName = '${job['file_name']}';
          final durationMs = (job['duration_ms'] as num?)?.toInt();
          final item = <String, dynamic>{
            'id': id,
            'kind': kind,
            'bytes': await _preview(kind, path),
            'path': path,
            'name': fileName,
            'caption': caption,
            'progress': 0.0,
            'compressing': false,
          };
          upload = _UploadJob(
            linkId,
            side,
            item,
            0,
            Future<bool>.value(true),
            (token) => _runSingle(
              api, linkId, side, id, item, null, path, fileName, caption,
              replyToId, durationMs, token,
            ),
            created: written,
          );
        }
        restored++;
        if (job['failed'] == true) {
          // Kept red with its retry button, never sent without the user.
          _jobs[id] = upload;
          upload.item['busy'] = false;
          upload.item['failed'] = true;
          _add(linkId, upload.item);
        } else {
          _schedule(id, upload);
        }
      }
    } finally {
      _restoring = false;
    }
    return restored;
  }

  /// The picture itself for the pending bubble (as when it was picked);
  /// videos and files show their placeholder.
  static Future<Uint8List?> _preview(String kind, String path) async {
    if (kind != 'image') return null;
    try {
      final f = File(path);
      if (await f.length() > 8 * 1024 * 1024) return null;
      return await f.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  bool _canEnqueue(String linkId, int bytes) {
    final retained = _jobs.values.fold<int>(0, (sum, job) => sum + job.bytes);
    if (_jobs.length < maxPending && retained + bytes <= 32 * 1024 * 1024)
      return true;
    _errors[linkId] = 'قائمة الإرسال ممتلئة — أعد المحاولة بعد اكتمال الرسائل';
    _notify(linkId);
    return false;
  }

  void _schedule(String id, _UploadJob job) {
    _jobs[id] = job;
    job.item['busy'] = true;
    job.item['failed'] = false;
    _add(job.linkId, job.item);
    _waiting.add(id);
    _drain();
  }

  void _drain() {
    if (_persist &&
        _lease == null &&
        _jobs.values.any((job) => job.item['busy'] == true)) {
      _lease = Timer.periodic(const Duration(seconds: 5), (_) {
        for (final entry in _jobs.entries) {
          if (entry.value.sending)
            unawaited(ChatBackgroundUpload.touch(entry.key));
        }
        if (!_jobs.values.any((job) => job.item['busy'] == true)) {
          _lease?.cancel();
          _lease = null;
        }
      });
    }
    while (_running < maxConcurrent && _waiting.isNotEmpty) {
      final id = _waiting.removeAt(0);
      final job = _jobs[id];
      if (job == null) continue;
      _running++;
      unawaited(_run(id, job));
    }
  }

  Future<void> _run(String id, _UploadJob job) async {
    final token = CancelToken();
    _tokens[id] = token;
    var saved = false;
    try {
      if (_persist) {
        saved = await job.persisted;
        if (job.cancelled) return;
        if (saved) await ChatBackgroundUpload.setFailed(id, false);
      }
      var offlineWait = 0;
      for (var attempt = 0; attempt < 3 && !job.cancelled; attempt++) {
        if (_persist) {
          final claim = await ChatBackgroundUpload.claim(id, saved: saved);
          if (job.cancelled) return;
          if (claim == ChatUploadClaim.done) {
            _finishedElsewhere(id, job);
            return;
          }
          if (claim == ChatUploadClaim.elsewhere) {
            // The other engine (app ↔ background run) is sending it: wait
            // for its result, or take over if it stops.
            attempt--;
            await _wait(const Duration(seconds: 4));
            continue;
          }
        }
        job.sending = true;
        try {
          final result = await job.operation(token);
          if (job.cancelled) return;
          final raw = result['message'];
          if (raw is! Map || raw['id'] == null)
            throw StateError('Missing accepted message');
          acknowledge(job.linkId, job.side, {
            ...Map<String, dynamic>.from(raw),
            'client_id': id,
            'client_message_id': id,
          });
          return;
        } catch (error) {
          job.sending = false;
          if (job.cancelled) return;
          // Owner 07-12h (WhatsApp-like): no connection is not a failure —
          // the attachment waits on the device and leaves by itself, in
          // order, once the internet is back (the same client id, so it is
          // never sent twice).
          // (The offline gate and a server that is down both report a
          // connection error — the latter keeps its response.)
          final offline =
              (error is DioException &&
                  (error.type == DioExceptionType.connectionError ||
                      (error.type == DioExceptionType.unknown &&
                          error.error is SocketException))) ||
              error is SocketException;
          if (offline) {
            attempt--;
            job.item['waiting'] = true;
            _notify(job.linkId);
            // Waiting holds nothing: whichever engine has the network
            // first sends it (the background run, with the app closed).
            if (_persist) await ChatBackgroundUpload.release(id);
            unawaited(_progressNotification(id, '', 0, cancel: true));
            offlineWait = (offlineWait + 1).clamp(1, 6);
            await _wait(Duration(seconds: 5 * offlineWait));
            continue;
          }
          job.item.remove('waiting');
          // Owner 08-12: a cut / slow transfer of the file itself (TLS, reset,
          // timeout) failed the attachment at once — red, never sent.
          final transient =
              R2Relay.networkFailure(error) ||
              error is DioException &&
                  !CancelToken.isCancel(error) &&
                  (error.response == null ||
                      error.response!.statusCode == 429 ||
                      (error.response!.statusCode ?? 0) >= 500);
          if (!transient || attempt == 2) break;
          await _wait(Duration(milliseconds: 500 * (1 << attempt)));
        } finally {
          job.sending = false;
        }
      }
      if (!job.cancelled) {
        job.item['failed'] = true;
        job.item['busy'] = false;
        if (_persist) {
          await ChatBackgroundUpload.setFailed(id, true);
          await ChatBackgroundUpload.release(id);
        }
        _notify(job.linkId);
      }
    } finally {
      if (identical(_tokens[id], token)) _tokens.remove(id);
      unawaited(_progressNotification(id, '', 0, cancel: true));
      _running--;
      _drain();
    }
  }

  /// The other engine delivered (or the user cancelled) this attachment:
  /// its «sending» bubble leaves; the message itself comes with the chat.
  void _finishedElsewhere(String id, _UploadJob job) {
    _jobs.remove(id);
    _waiting.remove(id);
    job.cancelled = true;
    _remove(job.linkId, id);
    _accepted.add((linkId: job.linkId, side: job.side, result: const {}));
  }

  void _notify(String linkId) {
    tick(linkId).value++;
    _changed.add(null);
  }

  void _add(String linkId, Map<String, dynamic> item) {
    (_pending[linkId] ??= []).insert(0, item);
    _notify(linkId);
  }

  void _remove(String linkId, String id) {
    _pending[linkId]?.removeWhere((p) => p['id'] == id);
    _notify(linkId);
  }

  String _newId() =>
      'up-${DateTime.now().microsecondsSinceEpoch}-${_rnd.nextInt(99999)}';

  static String mimeFor(String name) {
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    switch (ext) {
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'png':
        return 'image/png';
      case 'gif':
        return 'image/gif';
      case 'webp':
        return 'image/webp';
      case 'heic':
        return 'image/heic';
      case 'mp4':
        return 'video/mp4';
      case 'mov':
        return 'video/quicktime';
      case 'm4v':
        return 'video/x-m4v';
      case 'webm':
        return 'video/webm';
      case 'mkv':
        return 'video/x-matroska';
      case '3gp':
        return 'video/3gpp';
      case 'avi':
        return 'video/x-msvideo';
      case 'm4a':
        return 'audio/mp4';
      case 'aac':
        return 'audio/aac';
      case 'mp3':
        return 'audio/mpeg';
      case 'wav':
        return 'audio/wav';
      case 'ogg':
      case 'opus':
        return 'audio/ogg';
      case 'pdf':
        return 'application/pdf';
      case 'doc':
        return 'application/msword';
      case 'docx':
        return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
      case 'xls':
        return 'application/vnd.ms-excel';
      case 'xlsx':
        return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
      case 'csv':
        return 'text/csv';
      case 'txt':
        return 'text/plain';
      case 'ppt':
        return 'application/vnd.ms-powerpoint';
      case 'pptx':
        return 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
      default:
        return 'application/octet-stream';
    }
  }

  void enqueueSingle({
    required MerchantApi api,
    required String linkId,
    required String side,
    required String kind,
    Uint8List? bytes,
    String? path,
    required String fileName,
    String? caption,
    String? replyToId,
    int? durationMs,
    int? notBefore,
  }) {
    if (!_canEnqueue(linkId, bytes?.length ?? 0)) return;
    final id = _newId();
    final created = _stamp(notBefore);
    final item = <String, dynamic>{
      'id': id,
      'kind': kind,
      'bytes': bytes,
      'name': fileName,
      'caption': caption,
      'progress': 0.0,
      'compressing': false,
    };
    final persisted = _persist
        ? ChatBackgroundUpload.enqueueSingle(
            linkId: linkId,
            side: side,
            kind: kind,
            id: id,
            bytes: bytes,
            path: path,
            fileName: fileName,
            caption: caption,
            replyToId: replyToId,
            durationMs: durationMs,
            createdAt: _iso(created),
          )
        : Future<bool>.value(false);
    _schedule(
      id,
      _UploadJob(
        linkId,
        side,
        item,
        bytes?.length ?? 0,
        persisted,
        (token) => _runSingle(
          api,
          linkId,
          side,
          id,
          item,
          bytes,
          path,
          fileName,
          caption,
          replyToId,
          durationMs,
          token,
        ),
        created: created,
      ),
    );
  }

  /// Written now — and never above what the conversation already shows,
  /// even when the phone's clock is behind the server's ([notBefore], µs).
  static int _stamp(int? notBefore) {
    final now = DateTime.now().microsecondsSinceEpoch;
    return notBefore != null && notBefore > now ? notBefore : now;
  }

  static String _iso(int at) =>
      DateTime.fromMicrosecondsSinceEpoch(at, isUtc: true).toIso8601String();

  /// Owner 09-12 «بالترتيب»: several attachments upload side by side, but
  /// each is delivered only after the ones written before it in the same
  /// conversation — the other side receives them in the order written.
  Future<void> _myTurn(String linkId, String id, CancelToken? token) async {
    final at = _jobs[id]?.created;
    if (at == null) return;
    while (token?.isCancelled != true && uploadingBefore(linkId, at)) {
      await _changed.stream.first;
    }
  }

  /// Fires whenever an attachment's state changes (sent, failed, cancelled).
  final _changed = StreamController<void>.broadcast();

  Future<Map<String, dynamic>> _runSingle(
    MerchantApi api,
    String linkId,
    String side,
    String id,
    Map<String, dynamic> item,
    Uint8List? bytes,
    String? path,
    String fileName,
    String? caption,
    String? replyToId,
    int? durationMs,
    CancelToken? cancelToken,
  ) async {
    final media =
        item['_uploaded'] as Map<String, String>? ??
        await api.uploadChatMedia(
          linkId,
          bytes ?? const [],
          fileName,
          mimeFor(fileName),
          path: path,
          cancelToken: cancelToken,
          onProgress: (sent, total) {
            if (total <= 0) return;
            final pct = ((sent / total) * 100).round();
            if (item['pct'] == pct) return;
            item['pct'] = pct;
            item['progress'] = (sent / total).clamp(0.0, 1.0);
            _notify(linkId);
            _progressNotification(id, fileName, pct);
            if (_persist) unawaited(ChatBackgroundUpload.touch(id));
          },
        );
    item['_uploaded'] = media;
    await _myTurn(linkId, id, cancelToken);
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    final url = media['url'] ?? '';
    return api.sendChat(
      linkId,
      kind: '${item['kind']}',
      side: side,
      mediaPath: url,
      fileName: item['kind'] == 'file' ? fileName : null,
      media: [
        {
          'url': url,
          'thumbnail': media['thumbnail'] ?? '',
          'kind': '${item['kind']}',
          'file_name': fileName,
        },
      ],
      text: (caption ?? '').trim().isEmpty ? null : caption!.trim(),
      replyToId: replyToId,
      durationMs: durationMs,
      clientId: id,
    );
  }

  void enqueueAlbum({
    required MerchantApi api,
    required String linkId,
    required String side,
    required List<Map<String, dynamic>> items,
    String? caption,
    String? replyToId,
    int? durationMs,
    int? notBefore,
  }) {
    final retained = items.fold<int>(
      0,
      (sum, item) => sum + ((item['bytes'] as Uint8List?)?.length ?? 0),
    );
    if (!_canEnqueue(linkId, retained)) return;
    final id = _newId();
    final created = _stamp(notBefore);
    final item = <String, dynamic>{
      'id': id,
      'kind': 'album',
      'media': items,
      'caption': caption,
      'progress': 0.0,
      'compressing': false,
    };
    final persisted = _persist
        ? ChatBackgroundUpload.enqueueAlbum(
            linkId: linkId,
            side: side,
            id: id,
            items: items,
            caption: caption,
            replyToId: replyToId,
            createdAt: _iso(created),
          )
        : Future<bool>.value(false);
    _schedule(
      id,
      _UploadJob(
        linkId,
        side,
        item,
        retained,
        persisted,
        (token) => _runAlbum(
          api,
          linkId,
          side,
          id,
          item,
          items,
          caption,
          replyToId,
          token,
        ),
        created: created,
      ),
    );
  }

  Future<Map<String, dynamic>> _runAlbum(
    MerchantApi api,
    String linkId,
    String side,
    String id,
    Map<String, dynamic> item,
    List<Map<String, dynamic>> items,
    String? caption,
    String? replyToId,
    CancelToken? cancelToken,
  ) async {
    final uploaded =
        item.putIfAbsent('_uploaded', () => <Map<String, dynamic>>[])
            as List<Map<String, dynamic>>;
    for (var i = uploaded.length; i < items.length; i++) {
      final it = items[i];
      final p = '${it['path'] ?? ''}'.isEmpty ? null : '${it['path']}';
      final uploadedMedia = await api.uploadChatMedia(
        linkId,
        (it['bytes'] as Uint8List?) ?? const [],
        '${it['name']}',
        mimeFor('${it['name']}'),
        path: p,
        cancelToken: cancelToken,
        onProgress: (sent, total) {
          if (total <= 0) return;
          final pct = (((i + sent / total) / items.length) * 100).round();
          if (item['pct'] == pct) return;
          item['pct'] = pct;
          item['progress'] = ((i + sent / total) / items.length).clamp(
            0.0,
            1.0,
          );
          _notify(linkId);
          _progressNotification(id, '${items.length} files', pct);
          if (_persist) unawaited(ChatBackgroundUpload.touch(id));
        },
      );
      uploaded.add({
        'url': uploadedMedia['url'] ?? '',
        'thumbnail': uploadedMedia['thumbnail'] ?? '',
        'kind': it['kind'],
        'file_name': it['name'],
      });
    }
    await _myTurn(linkId, id, cancelToken);
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    return api.sendChat(
      linkId,
      kind: 'album',
      side: side,
      media: uploaded,
      text: (caption ?? '').trim().isEmpty ? null : caption!.trim(),
      replyToId: replyToId,
      clientId: id,
    );
  }
}

class _UploadJob {
  _UploadJob(
    this.linkId,
    this.side,
    this.item,
    this.bytes,
    this.persisted,
    this.operation, {
    int? created,
  }) : created = created ?? DateTime.now().microsecondsSinceEpoch {
    // Owner 09-12: an attachment carries the time it was written, offline
    // too — the conversation shows it and keeps it in its place.
    item['pending_upload'] = true;
    item['created_at'] = DateTime.fromMicrosecondsSinceEpoch(
      this.created,
      isUtc: true,
    ).toIso8601String();
  }
  final String linkId;

  /// When it was written (orders the messages queued after it).
  final int created;
  final String side;
  final Map<String, dynamic> item;
  final int bytes;

  /// True once the attachment is saved on the device.
  final Future<bool> persisted;
  final Future<Map<String, dynamic>> Function(CancelToken) operation;
  bool cancelled = false;

  /// A try is in flight (bytes leaving / the message being posted).
  bool sending = false;
}
