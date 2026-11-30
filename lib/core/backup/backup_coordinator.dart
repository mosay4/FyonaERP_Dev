import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:synchronized/synchronized.dart';

import '../media/media_store.dart';
import '../network/api_exceptions.dart' show ApiException;
import '../storage/free_space.dart';
import 'backup_cloud.dart';
import 'backup_crypto.dart';
import 'backup_engine.dart';
import 'backup_pack.dart';
import 'device_backup_folder.dart';
import 'backup_service.dart';
import 'backup_stream.dart';
import 'backup_worker.dart';

/// One database the user backs up (their Personal ledger, or a Business
/// workspace on this device they own).
class BackupSpace {
  BackupSpace({
    required this.id,
    required this.section,
    required this.dbPath,
    required this.dbKeyHex,
    this.extras,
    this.exclude = const {},
    this.accountKey,
  });

  /// The account's backup key (Personal user / business owner), fetched
  /// from the FYONA server after sign-in and cached: it wraps this space's
  /// key, so a new device restores with no code. Null in tests/offline.
  final Future<SecretKey?> Function()? accountKey;

  /// Stable, non-identifying id (derived from the ledger storage id).
  final String id;
  final MediaSection section; // personal / business
  final String dbPath;
  final String dbKeyHex;
  final Future<Map<String, dynamic>?> Function()? extras;
  final Set<String> exclude;
}

/// What the screen shows for a space.
class BackupStatus {
  BackupStatus(this.raw);
  final Map<String, dynamic> raw;
  bool get enabled => raw['enabled'] == true;
  bool get cloud => raw['cloud'] == true;

  /// Copies kept on this device (on unless the user paused them).
  bool get device => raw['device'] != false;
  bool get media => raw['media'] != false;
  int? get lastOkAt => (raw['last_ok'] as num?)?.toInt();
  int? get cloudOkAt => (raw['cloud_ok'] as num?)?.toInt();
  String? get lastError => raw['last_error'] as String?;
  String? get cloudError => raw['cloud_error'] as String?;
  int get lastBytes => (raw['last_bytes'] as num?)?.toInt() ?? 0;
  String? get backupId => (raw['state'] as Map?)?['id'] as String?;
}

/// The copies list, and whether FYONA SERVER answered this time.
class BackupSetList {
  const BackupSetList(this.sets, {this.cloudError, this.cachedAt});
  final List<BackupSetInfo> sets;

  /// Why FYONA SERVER did not answer (null: it did, or there is no cloud).
  final Object? cloudError;

  /// When the shown server copies were last listed by the server (only
  /// when this time it did not answer); null when none was ever kept.
  final DateTime? cachedAt;

  bool get cloudFailed => cloudError != null;
}

class BackupSetInfo {
  BackupSetInfo(
      {required this.id, required this.local, required this.cloud, this.bytes = 0, this.updated, this.mediaComplete = true});

  /// On FYONA SERVER: every picture of the set is there too (the data is
  /// restorable as soon as the set is listed; pictures may still be on
  /// their way up).
  final bool mediaComplete;
  final String id;
  final bool local;
  final bool cloud;
  final int bytes;

  /// When the cloud copy last changed (continuous backup keeps adding to
  /// the same set): shown instead of the day the set was started.
  final DateTime? updated;

  /// `bk-YYYYMMDD-HHMMSS-xxxxxx` → when the set was started (UTC).
  DateTime? get startedAt {
    final m = RegExp(r'^bk-(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})').firstMatch(id);
    if (m == null) return null;
    int g(int i) => int.parse(m.group(i)!);
    return DateTime.utc(g(1), g(2), g(3), g(4), g(5), g(6));
  }
}

/// (stage, 0..1) of a long backup operation, for a percentage on screen.
typedef BackupProgress = void Function(String stage, double done);

class BackupRestoreFailure implements Exception {
  const BackupRestoreFailure(this.code, [this.detail]);

  /// key_needed | wrong_code | tampered | not_verified | no_set |
  /// apply_failed | no_space | not_a_backup | key_unavailable
  final String code;
  final String? detail;
  @override
  String toString() => 'BackupRestoreFailure($code${detail == null ? '' : ': $detail'})';
}

/// Keeps every enabled space backed up: a background job every
/// [interval] (and on demand) writes the new changes to this device's
/// backup folder, then mirrors them to Cloudflare R2 when the cloud is on
/// and the device is online. Nothing here can block or fail the user's work.
class BackupCoordinator {
  BackupCoordinator({
    this.remoteFor,
    FlutterSecureStorage? vault,
    Future<Directory> Function()? root,
    this.interval = const Duration(minutes: 1),
    this.deviceEvery = const Duration(minutes: 1),
    this.spaceCheckEvery = const Duration(seconds: 2),
    this.listRetryDelays = const [Duration(seconds: 2), Duration(seconds: 5)],
  })  : _vault = vault ??
            const FlutterSecureStorage(
                aOptions: AndroidOptions(storageNamespace: 'fyona_backup_v2', resetOnError: false)),
        _root = root ?? (() async => Directory('${(await getApplicationSupportDirectory()).path}/backup_v2'));

  final BackupRemote Function(MediaSection section)? remoteFor;
  final FlutterSecureStorage _vault;
  final Future<Directory> Function() _root;
  final Duration interval;

  /// Shortest gap between two automatic files in the FYONA folder.
  final Duration deviceEvery;

  /// How often free space is watched during a rebuild.
  final Duration spaceCheckEvery;

  /// Waits before asking FYONA SERVER for the copies list again after a
  /// busy (429), a server hiccup or a dropped connection.
  final List<Duration> listRetryDelays;
  final _locks = <String, Lock>{};
  Timer? _timer;

  Lock _lock(String id) => _locks.putIfAbsent(id, Lock.new);
  String _prefKey(String id) => 'backup_v2_$id';

  Future<Directory> _sets(String id) async => Directory('${(await _root()).path}/$id/sets');

  Future<Map<String, dynamic>> _load(String id) async {
    final sp = await SharedPreferences.getInstance();
    final s = sp.getString(_prefKey(id));
    return s == null ? <String, dynamic>{} : Map<String, dynamic>.from(jsonDecode(s) as Map);
  }

  /// The user's own switches: set at once (never waiting for a backup
  /// that is running), and never overwritten by one that finishes.
  static const _flags = {'enabled', 'cloud', 'device', 'user_off', 'media'};

  Future<void> _save(String id, Map<String, dynamic> m, {bool flags = false}) async {
    final sp = await SharedPreferences.getInstance();
    if (!flags) {
      final raw = sp.getString(_prefKey(id));
      final now = raw == null ? const <String, dynamic>{} : Map<String, dynamic>.from(jsonDecode(raw) as Map);
      for (final k in _flags) {
        if (now.containsKey(k)) {
          m[k] = now[k];
        }
      }
    }
    await sp.setString(_prefKey(id), jsonEncode(m));
  }

  Future<void> _setFlags(String id, Map<String, Object?> values) async {
    final m = await _load(id);
    m.addAll(values);
    await _save(id, m, flags: true);
  }

  Future<BackupStatus> status(String id) async => BackupStatus(await _load(id));

  Future<Uint8List?> _key(String id) async {
    final s = await _vault.read(key: 'bk2-key-$id');
    return s == null ? null : base64Decode(s);
  }

  /// Continuous backup on, protected by the ACCOUNT key (no code shown or
  /// asked: owner's decision 27-11). Needs the account key once (online).
  Future<void> ensureEnabled(BackupSpace space) async {
    final m = await _load(space.id);
    final wrapped = m['wrapped'] as Map?;
    if (m['enabled'] == true && wrapped?['account'] != null && await _key(space.id) != null) return;
    if (await _account(space) == null) throw const BackupRestoreFailure('key_unavailable');
    if (wrapped != null && await _key(space.id) != null) {
      await configure(space.id, enabled: true, cloud: true);
      return; // the next run adds the account wrap
    }
    await enable(space);
  }

  /// Turns continuous backup on. Returns the recovery code: shown ONCE to
  /// the user — with it (and only with it) a new device can open the
  /// backups. FYONA never stores it.
  Future<String> enable(BackupSpace space, {bool cloud = true, bool media = true, String? password}) =>
      _lock(space.id).synchronized(() async {
        final m = await _load(space.id);
        var raw = await _key(space.id);
        final key = raw == null ? await BackupKeys.newKey() : BackupKeys.keyFrom(raw);
        if (raw == null) {
          raw = await BackupKeys.keyBytes(key);
          await _vault.write(key: 'bk2-key-${space.id}', value: base64Encode(raw));
          if (await _key(space.id) == null) throw StateError('key store');
        }
        final code = BackupKeys.newRecoveryCode();
        // Argon2id is deliberately slow: off the UI isolate.
        m['wrapped'] = await _wrapOff(raw, code, password);
        final account = await _account(space);
        if (account != null) {
          (m['wrapped'] as Map)['account'] = await BackupKeys.wrapForAccount(BackupKeys.keyFrom(raw), account);
        }
        m['enabled'] = true;
        m['cloud'] = cloud;
        m['media'] = media;
        // A new code means the next run starts a fresh set carrying it.
        (m['state'] as Map?)?.remove('id');
        await _save(space.id, m, flags: true);
        return code;
      });

  Future<void> configure(String id, {bool? enabled, bool? cloud, bool? media}) => _setFlags(id, {
        if (enabled != null) 'enabled': enabled,
        if (cloud != null) 'cloud': cloud,
        if (media != null) 'media': media,
      });

  /// One backup run now (no-op when disabled or nothing changed).
  Future<BackupStatus> runNow(BackupSpace space, {bool force = false}) => _lock(space.id).synchronized(() async {
        final m = await _load(space.id);
        if (m['enabled'] != true && !force) return BackupStatus(m);
        final key = await _key(space.id);
        if (key == null || m['wrapped'] == null) {
          m['last_error'] = 'key_missing';
          await _save(space.id, m);
          return BackupStatus(m);
        }
        // Spaces enabled before account keys: add the account wrap once,
        // and start a new set so every set offered carries it.
        if ((m['wrapped'] as Map)['account'] == null) {
          final account = await _account(space);
          if (account != null) {
            (m['wrapped'] as Map)['account'] = await BackupKeys.wrapForAccount(BackupKeys.keyFrom(key), account);
            (m['state'] as Map?)?.remove('id');
          }
        }
        final sets = await _sets(space.id);
        final r = await runBackupJob(BackupJob(
          dbPath: space.dbPath,
          dbKeyHex: space.dbKeyHex,
          backupKey: key,
          wrappedKey: Map<String, dynamic>.from(m['wrapped'] as Map),
          scope: space.section.name,
          localRoot: sets.path,
          state: Map<String, dynamic>.from((m['state'] as Map?) ?? const {}),
          mediaRoot: m['media'] == false ? null : MediaStore.ready?.root.path,
          exclude: space.exclude,
          extras: space.extras == null ? null : await space.extras!(),
        ));
        m['state'] = r.state;
        // New data since the file in the FYONA folder was written: the
        // schedule refreshes that file too (see [start]).
        if (r.error == null && (r.changes > 0 || r.newSet)) m['device_dirty'] = true;
        if (r.error == null) {
          m['last_ok'] = DateTime.now().millisecondsSinceEpoch;
          m.remove('last_error');
          if (r.bytes > 0) m['last_bytes'] = r.bytes;
        } else {
          m['last_error'] = r.error;
        }
        await _save(space.id, m);
        // Every run sends what FYONA SERVER does not have yet — also when
        // nothing changed now but an earlier upload failed (offline): the
        // server copy always catches up with the device.
        final current = r.backupId ?? (r.state['id'] as String?);
        if (m['cloud'] == true && current != null && r.error == null) {
          await _push(space, m, sets, current);
          // Pictures after the data, in the background (never awaited here).
          unawaited(uploadMedia(space));
        }
        return BackupStatus(m);
      });

  Future<void> _push(BackupSpace space, Map<String, dynamic> m, Directory sets, String backupId) async {
    final remote = remoteFor?.call(space.section);
    if (remote == null) return;
    final sent = Map<String, dynamic>.from((m['sent'] as Map?) ?? const {});
    final mine = Map<String, String>.from((sent[backupId] as Map?) ?? const {});
    final cloud = CloudBackupDestination(remote, temp: Directory('${sets.parent.path}/tmp'));
    try {
      await BackupMirror(cloud).push(Directory('${sets.path}/$backupId'), backupId, mine);
      m['cloud_ok'] = DateTime.now().millisecondsSinceEpoch;
      m.remove('cloud_error');
      // FYONA SERVER keeps its copies until the user deletes them there
      // (owner, 29-11): removing a copy from this device — or the device
      // keeping only its newest ones — never deletes a server copy. Only
      // this device's upload bookkeeping of sets it no longer has is let go.
      final keep = {for (final s in await LocalBackupDestination(sets).sets()) s};
      sent.removeWhere((k, _) => !keep.contains(k) && k != backupId);
    } catch (e) {
      m['cloud_error'] = _short(e);
    } finally {
      sent[backupId] = mine;
      m['sent'] = sent;
      await _save(space.id, m);
    }
  }

  static String _short(Object e) {
    final s = '$e';
    return s.length > 160 ? s.substring(0, 160) : s;
  }

  /// Background schedule for the spaces [spaces] returns at each tick.
  void start(Future<List<BackupSpace>> Function() spaces) {
    _timer?.cancel();
    Future<void> tick() async {
      try {
        for (final s in await spaces()) {
          // On by default for every account, unless the user turned it off.
          final m = await _load(s.id);
          if (m['enabled'] != true && m['user_off'] != true) {
            try {
              await ensureEnabled(s);
            } catch (_) {
              // Needs the account key once (online): tried again next tick.
            }
          }
          final st = await runNow(s);
          if (st.enabled) await refreshDeviceFile(s);
          // Pictures still to go up / come down resume by themselves.
          unawaited(uploadMedia(s));
          unawaited(downloadMedia(s));
        }
      } catch (_) {}
    }

    _timer = Timer.periodic(interval, (_) => unawaited(tick()));
    unawaited(Future<void>.delayed(const Duration(seconds: 20), tick));
  }

  void stop() => _timer?.cancel();

  /// Sets on this device and in the cloud (complete ones only). When FYONA
  /// SERVER cannot be reached, its part comes from the last list it gave.
  Future<List<BackupSetInfo>> listSets(BackupSpace space) async => (await listSetsChecked(space)).sets;

  /// The copies list with how the server part was obtained (owner, 29-11:
  /// a failed request — 429, offline — was swallowed and the screen said
  /// «no copies on FYONA SERVER» while they were all there).
  ///
  /// One light request (names, sizes, dates; no content). A busy server or
  /// a dropped connection is asked again after [listRetryDelays]; an answer
  /// is kept on this device, so a failure still shows the last known
  /// copies, marked as such. [cachedOnly]: no request (instant first paint).
  Future<BackupSetList> listSetsChecked(BackupSpace space, {bool cachedOnly = false}) async {
    final local = (await LocalBackupDestination(await _sets(space.id)).sets()).toSet();
    final remote = remoteFor?.call(space.section);
    List<Map<String, dynamic>>? rows;
    Object? error;
    DateTime? cachedAt;
    if (remote != null && !cachedOnly) {
      for (var attempt = 0;; attempt++) {
        try {
          rows = await remote.list();
          error = null;
          break;
        } catch (e) {
          error = e;
          if (!_transient(e) || attempt >= listRetryDelays.length) break;
          await Future<void>.delayed(listRetryDelays[attempt]);
        }
      }
      if (rows != null) await _saveCloudList(space.id, rows);
    }
    if (remote != null && rows == null) {
      final cached = await _cloudList(space.id);
      rows = cached?.rows;
      cachedAt = cached?.at;
    }
    final cloud = <String, int>{};
    final updated = <String, DateTime>{};
    final media = <String, bool>{};
    for (final b in rows ?? const <Map<String, dynamic>>[]) {
      if (b['complete'] != true) continue;
      cloud['${b['backup_id']}'] = (b['bytes'] as num?)?.toInt() ?? 0;
      media['${b['backup_id']}'] = b['media_complete'] != false;
      final u = DateTime.tryParse('${b['updated'] ?? ''}');
      if (u != null) updated['${b['backup_id']}'] = u.toLocal();
    }
    final ids = {...local, ...cloud.keys}.toList()..sort((a, b) => b.compareTo(a));
    return BackupSetList(
      [
        for (final id in ids)
          BackupSetInfo(
              id: id,
              local: local.contains(id),
              cloud: cloud.containsKey(id),
              bytes: cloud[id] ?? 0,
              updated: updated[id],
              mediaComplete: media[id] ?? true),
      ],
      cloudError: remote == null || cachedOnly ? null : error,
      cachedAt: cachedAt,
    );
  }

  /// A busy server (429), a server error or a connection problem: worth
  /// asking again. A refusal (401/403/404) is not.
  static bool _transient(Object e) {
    final code = httpStatusOf(e);
    if (code != null) return code == 429 || code == 408 || code >= 500;
    if (e is DioException) return true; // no answer at all: connection
    return e is SocketException || e is TimeoutException || e is HttpException;
  }

  /// The HTTP status of a failed server call, when it got one.
  static int? httpStatusOf(Object e) {
    if (e is ApiException) return e.statusCode;
    if (e is DioException) {
      final inner = e.error;
      return e.response?.statusCode ?? (inner is ApiException ? inner.statusCode : null);
    }
    return null;
  }

  static String _cloudListKey(String id) => 'bk2-cloudlist-$id';

  Future<void> _saveCloudList(String id, List<Map<String, dynamic>> rows) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(_cloudListKey(id), jsonEncode({
        'at': DateTime.now().toUtc().toIso8601String(),
        'rows': [
          for (final b in rows)
            {for (final k in const ['backup_id', 'complete', 'bytes', 'media_complete', 'updated']) k: b[k]},
        ],
      }));
    } catch (_) {}
  }

  Future<({List<Map<String, dynamic>> rows, DateTime? at})?> _cloudList(String id) async {
    try {
      final sp = await SharedPreferences.getInstance();
      final raw = sp.getString(_cloudListKey(id));
      if (raw == null) return null;
      final m = jsonDecode(raw) as Map;
      return (
        rows: [for (final r in (m['rows'] as List? ?? const [])) Map<String, dynamic>.from(r as Map)],
        at: DateTime.tryParse('${m['at']}')?.toLocal(),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _forgetCloudListed(String spaceId, String backupId) async {
    final cached = await _cloudList(spaceId);
    if (cached == null) return;
    await _saveCloudList(spaceId, [for (final r in cached.rows) if ('${r['backup_id']}' != backupId) r]);
  }

  /// Rebuilds [set] into a NEW verified ledger file next to the live one.
  /// The key comes from this device's vault, else from [secret] (recovery
  /// code or password) with the set's wrapped key. Nothing live is touched:
  /// the caller applies the verified copy through the app's own restore.
  /// [onProgress]: (stage, 0..1) — `download`, `media`, `records`.
  Future<({String path, Map<String, dynamic>? extras})> rebuild(BackupSpace space, BackupSetInfo set,
      {String? secret, BackupProgress? onProgress, bool mediaLater = true}) async {
    final root = await _sets(space.id);
    var from = root;
    if (!set.local) {
      final remote = remoteFor?.call(space.section);
      if (remote == null) throw const BackupRestoreFailure('no_set');
      from = Directory('${root.parent.path}/download');
      if (await from.exists()) await from.delete(recursive: true);
      final mirror = BackupMirror(CloudBackupDestination(remote, temp: Directory('${root.parent.path}/tmp')));
      await mirror.pull(set.id, Directory('${from.path}/${set.id}'), const ['manifest.enc', 'key.json']);
    }
    final key = await _keyFor(space, from, set.id, secret == null ? null : () async => secret);
    if (!set.local) {
      // Now that the key opens the manifest, fetch exactly the listed parts.
      final man = await BackupRestorer(engine: _engine).manifest(
          LocalBackupDestination(from), set.id, BackupKeys.keyFrom(key));
      // The data first (usable at once); the pictures come down in the
      // background afterwards (downloadMedia), each one once.
      final all = backupPartsOf(man);
      final parts = mediaLater ? [for (final p in all) if (!BackupMirror.isMedia(p)) p] : all;
      if (mediaLater) {
        final mp = (man['mparts'] as Map? ?? const {});
        final want = <String, int>{
          for (final sha in (man['media'] as List? ?? const []).cast<String>())
            if (MediaStore.ready?.fileOf(MediaStore.refFor(sha)) == null) sha: (mp[sha] as num?)?.toInt() ?? 1,
        };
        await _setMediaDown(space.id, want.isEmpty ? null : {'set': set.id, 'want': want});
      }
      if (set.bytes > 0) await FreeSpace.require(root.parent.path, set.bytes + freeSpaceMargin);
      final remote = remoteFor!.call(space.section);
      final mirror = BackupMirror(CloudBackupDestination(remote, temp: Directory('${root.parent.path}/tmp')));
      final into = Directory('${from.path}/${set.id}');
      // Eight parts at a time, their links asked for 200 at once (each part
      // is resumable on its own).
      await mirror.pull(set.id, into, parts, onProgress: (d, n) => onProgress?.call('download', n == 0 ? 1 : d / n));
    }
    return _rebuildFrom(space, from, set.id, key, onProgress, mediaLater: !set.local && mediaLater);
  }

  // ── pictures in the background ────────────────────────────────────────

  final _mediaRuns = <String, Future<void>>{};

  /// Every picture upload / download still running, in any coordinator.
  static final _running = <Future<void>>{};

  /// Waits until no background picture work is running (tests, app exit).
  static Future<void> settled() async {
    while (_running.isNotEmpty) {
      await Future.wait(_running.toList());
    }
  }

  /// One run at a time per space and direction; a second call joins it.
  Future<void> _single(String key, Future<void> Function() run) =>
      // (a block: returning the removed future would make it wait on itself)
      _mediaRuns[key] ??= () {
        late final Future<void> f;
        f = run().whenComplete(() {
          _mediaRuns.remove(key);
          _running.remove(f);
        });
        _running.add(f);
        return f;
      }();

  Future<Map<String, dynamic>> _mediaState(String id) async {
    final sp = await SharedPreferences.getInstance();
    final raw = sp.getString('bk2-media-$id');
    return raw == null ? <String, dynamic>{} : Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  Future<void> _saveMediaState(String id, Map<String, dynamic> st) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString('bk2-media-$id', jsonEncode(st));
  }

  Future<void> _setMediaDown(String id, Map<String, dynamic>? job) async {
    final sp = await SharedPreferences.getInstance();
    if (job == null) {
      await sp.remove('bk2-media-down-$id');
    } else {
      await sp.setString('bk2-media-down-$id', jsonEncode(job));
    }
  }

  /// Pictures still to go up (current set) / to come down (after a restore).
  Future<({int up, int down})> mediaPending(BackupSpace space) async {
    final st = await _mediaState(space.id);
    final sp = await SharedPreferences.getInstance();
    final down = sp.getString('bk2-media-down-${space.id}');
    return (
      up: (st['pending'] as num?)?.toInt() ?? 0,
      down: down == null ? 0 : ((jsonDecode(down) as Map)['want'] as Map).length,
    );
  }

  /// Sends the current set's pictures to FYONA SERVER after its data: each
  /// once (a picture an earlier set of this account already has there is
  /// copied inside the storage, nothing uploaded), 8 at a time, progress
  /// kept on the phone (a cut, the app closed: it goes on later). Never
  /// blocks the app or the data backup.
  Future<void> uploadMedia(BackupSpace space) => _single('up-${space.id}', () async {
        try {
          await _uploadMedia(space);
        } catch (_) {
          // Background work never fails anything: the next tick goes on.
        }
      });

  Future<void> _uploadMedia(BackupSpace space) async {
    // Background work: whatever happens (folder gone, offline, key not
    // there yet) it never throws into the app; the next tick tries again.
    try {
      final m = await _load(space.id);
      final id = (m['state'] as Map?)?['id'] as String?;
      final remote = remoteFor?.call(space.section);
      if (m['cloud'] != true || id == null || remote == null) return;
      // Only once the data of the set is on FYONA SERVER.
      final sentData = (m['sent'] as Map?)?[id] as Map?;
      if (sentData == null || sentData['manifest.enc'] == null) return;
      final sets = await _sets(space.id);
      final setDir = Directory('${sets.path}/$id');
      final key = await _key(space.id);
      if (key == null || !await setDir.exists()) return;
      final keyTag = MediaStore.shaHex(key).substring(0, 16);
      final st = await _mediaState(space.id);
      final mine = Map<String, String>.from(((st[id] as Map?)?['p'] as Map?) ?? const {});
      if (mine[BackupMirror.mediaDone] != null) return;
      // Earlier sets of this account, same key: their pictures are reusable.
      final copyFrom = <String, Set<String>>{
        for (final e in st.entries)
          if (e.key != id && e.value is Map && (e.value as Map)['k'] == keyTag)
            e.key: {for (final p in (((e.value as Map)['p'] as Map?) ?? const {}).keys) '$p'},
      };
      final mirror = BackupMirror(CloudBackupDestination(remote, temp: Directory('${sets.parent.path}/tmp')));
      Future<void> save(int pending) async {
        final now = await _mediaState(space.id);
        now[id] = {'k': keyTag, 'p': mine};
        now['pending'] = pending;
        // Sets no longer on this device are forgotten (their pictures stay
        // with them on FYONA SERVER until that set itself is deleted).
        final keep = {...(await LocalBackupDestination(sets).sets()), 'pending'};
        now.removeWhere((k, _) => !keep.contains(k));
        await _saveMediaState(space.id, now);
      }

      var last = 0;
      try {
        final left = await mirror.pushMedia(setDir, id, mine, copyFrom: copyFrom, onProgress: (done, total) {
          if (done - last >= 100) {
            last = done;
            unawaited(save(total - done));
          }
        });
        await save(left);
      } catch (_) {
        // Offline / server busy: what went up is kept; the rest goes later.
        final missing = [
          await for (final e in setDir.list())
            if (e is File && BackupMirror.isMedia(e.uri.pathSegments.last) && mine[e.uri.pathSegments.last] == null) e,
        ].length;
        await save(missing);
      }
    } catch (_) {}
  }

  /// After a restore from FYONA SERVER: the pictures come down in the
  /// background, 8 at a time, each verified (fingerprint) and put in its
  /// place — products show them as they arrive. Resumes after a cut.
  Future<void> downloadMedia(BackupSpace space) => _single('down-${space.id}', () async {
        try {
          await _downloadMedia(space);
        } catch (_) {
          // Background work never fails anything: the next tick goes on.
        }
      });

  Future<void> _downloadMedia(BackupSpace space) async {
    try {
      final sp = await SharedPreferences.getInstance();
      final raw = sp.getString('bk2-media-down-${space.id}');
      final store = MediaStore.ready;
      final remote = remoteFor?.call(space.section);
      if (raw == null || store == null || remote == null) return;
      final job = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      final id = '${job['set']}';
      final want = Map<String, dynamic>.from(job['want'] as Map)
        ..removeWhere((sha, _) => store.fileOf(MediaStore.refFor(sha)) != null);
      if (want.isEmpty) {
        await _setMediaDown(space.id, null);
        return;
      }
      final root = await _sets(space.id);
      final work = Directory('${root.parent.path}/media-down/$id');
      await work.create(recursive: true);
      final mirror = BackupMirror(CloudBackupDestination(remote, temp: Directory('${root.parent.path}/tmp')));
      await mirror.pull(id, work, const ['manifest.enc', 'key.json']);
      final key = BackupKeys.keyFrom(await _keyFor(space, work.parent, id, null));
      final shas = want.keys.toList();
      for (var i = 0; i < shas.length; i += 200) {
        final group = shas.sublist(i, i + 200 > shas.length ? shas.length : i + 200);
        final names = [for (final sha in group) ...backupChunks('m-$sha', (want[sha] as num).toInt())];
        await mirror.pull(id, work, names);
        for (final sha in group) {
          final files = [for (final n in backupChunks('m-$sha', (want[sha] as num).toInt())) File('${work.path}/$n')];
          if (!files.every((f) => f.existsSync())) continue;
          final out = File('${work.path}/$sha.plain');
          final sink = out.openWrite();
          try {
            await sink.addStream(BackupStream.bytes(files, key, sha: sha));
            await sink.close();
            await store.adopt(sha, out, mime: 'application/octet-stream');
            want.remove(sha);
          } catch (_) {
            await sink.close();
          } finally {
            for (final f in [...files, out]) {
              if (f.existsSync()) f.deleteSync();
            }
          }
        }
        await _setMediaDown(space.id, want.isEmpty ? null : {'set': id, 'want': want});
      }
      if (want.isEmpty && await work.exists()) await work.delete(recursive: true);
    } catch (_) {
      // Offline: tried again on the next tick.
    }
  }

  /// The set's key: this device's own when it opens the manifest, else
  /// unwrapped from key.json with the secret [ask] returns.
  Future<Uint8List> _keyFor(BackupSpace space, Directory from, String id, Future<String?> Function()? ask) async {
    final own = await _key(space.id);
    if (own != null && await _opens(from, id, own)) return own;
    // The account key (after sign-in): no code for sets that carry it.
    final kj0 = File('${from.path}/$id/key.json');
    if (await kj0.exists() && await kj0.length() <= 1024 * 1024) {
      try {
        final w = jsonDecode(await kj0.readAsString());
        final acc = w is Map && w['account'] is Map ? Map<String, dynamic>.from(w['account'] as Map) : null;
        final account = acc == null ? null : await _account(space);
        if (acc != null && account != null) {
          final k = await BackupKeys.unwrapForAccount(acc, account);
          if (k != null) {
            final raw = await BackupKeys.keyBytes(k);
            if (await _opens(from, id, raw)) return raw;
          }
        }
      } on FormatException {
        throw const BackupRestoreFailure('not_a_backup');
      }
    }
    final secret = ask == null ? null : await ask();
    if (secret == null || secret.isEmpty) throw const BackupRestoreFailure('key_needed');
    final kj = File('${from.path}/$id/key.json');
    if (!await kj.exists() || await kj.length() > 1024 * 1024) throw const BackupRestoreFailure('no_set');
    final Object? w;
    try {
      w = jsonDecode(await kj.readAsString());
    } on FormatException {
      throw const BackupRestoreFailure('not_a_backup');
    }
    if (w is! Map) throw const BackupRestoreFailure('not_a_backup');
    final wraps = [for (final v in w.values) if (v is Map && v['kind'] != 'account') Map<String, dynamic>.from(v)];
    final found = await _unwrapOff(wraps, secret);
    if (found == null || !await _opens(from, id, found)) throw const BackupRestoreFailure('wrong_code');
    return found;
  }

  Future<({String path, Map<String, dynamic>? extras})> _rebuildFrom(
      BackupSpace space, Directory from, String id, Uint8List key, BackupProgress? onProgress,
      {bool mediaLater = false}) async {
    // Leftovers of an interrupted earlier restore are never reused.
    await _sweepRestores(space);
    final setDir = Directory('${from.path}/$id');
    var media = 0, records = 0;
    await for (final f in setDir.list()) {
      if (f is! File) continue;
      final n = f.uri.pathSegments.last;
      if (n.startsWith('m-')) {
        media += await f.length();
      } else {
        records += await f.length();
      }
    }
    // Staged media + the new ledger (records expand when unpacked; the
    // monitor below stops cleanly if that is still not enough).
    final ledgerDir = File(space.dbPath).parent.path;
    await FreeSpace.require(ledgerDir, media + 4 * records + freeSpaceMargin);
    final target = '${space.dbPath}.restore-${DateTime.now().millisecondsSinceEpoch}';
    final root = await _sets(space.id);
    final work = Directory('${root.parent.path}/restore-work');
    await work.create(recursive: true);
    final stop = File('${work.parent.path}/restore-stop');
    if (await stop.exists()) await stop.delete();
    final watch = Timer.periodic(spaceCheckEvery, (_) async {
      final free = await FreeSpace.of(ledgerDir);
      if (free != null && free < freeSpaceMargin ~/ 2 && !stop.existsSync()) stop.createSync(recursive: true);
    });
    final RestoreOutcome out;
    try {
      out = await runRestoreJob(
        workRoot: work.path,
        setRoot: from.path,
        backupId: id,
        backupKey: key,
        targetPath: target,
        dbKeyHex: space.dbKeyHex,
        mediaRoot: MediaStore.ready?.root.path,
        exclude: space.exclude,
        onProgress: onProgress,
        stopFile: stop.path,
      );
    } finally {
      watch.cancel();
      if (await stop.exists()) await stop.delete();
    }
    // Pictures coming later (downloadMedia) are not a problem of the data.
    final problems = [
      for (final p in out.problems)
        if (!(mediaLater && p.startsWith('media ') && p.endsWith('not in the backup'))) p,
    ];
    if (problems.isNotEmpty) {
      final f = File(target);
      if (f.existsSync()) f.deleteSync();
      final first = problems.first;
      throw BackupRestoreFailure(
          first == 'no_space' ? 'no_space' : first.startsWith('tampered') ? 'tampered' : 'not_verified',
          problems.join('; '));
    }
    return (path: target, extras: out.extras);
  }

  /// File names of this space's backups in the FYONA folder on the device.
  String devicePrefix(BackupSpace space) =>
      'FYONA-${space.section == MediaSection.business ? 'Business' : 'Personal'}-'
      '${space.id.codeUnits.fold<int>(7, (a, b) => (a * 31 + b) & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

  /// With automatic backup on, the newest file in the FYONA folder follows
  /// the data: once something changed and [deviceEvery] passed since the
  /// last file, a fresh file replaces the oldest (3 are kept). Off: only
  /// "Back up now" writes a file.
  Future<DeviceBackupFile?> refreshDeviceFile(BackupSpace space, {DateTime? now}) async {
    final m = await _load(space.id);
    if (m['enabled'] != true || m['device'] == false || m['device_dirty'] != true || m['last_error'] != null) return null;
    final last = (m['device_at'] as num?)?.toInt() ?? 0;
    final t = (now ?? DateTime.now()).millisecondsSinceEpoch;
    if (t - last < deviceEvery.inMilliseconds) return null;
    try {
      // The newest file follows the data (owner, 28-11): the automatic
      // refresh replaces it instead of adding a new copy each time; "Back
      // up now" adds a new one.
      return await saveToDevice(space, replaceNewest: true);
    } catch (_) {
      return null; // no space / folder unavailable: tried again next tick
    }
  }

  /// Keeps the newest local set as one file in the FYONA folder (it
  /// survives reinstalling the app); the 3 newest files are kept.
  Future<DeviceBackupFile?> saveToDevice(BackupSpace space,
      {BackupProgress? onProgress, bool replaceNewest = false, bool force = false}) async {
    // The latest copy follows the data (automatic run and "Back up now"
    // update it); a NEW copy is only made by "Create a new copy" (or kept
    // before a reset): those are never overwritten afterwards.
    final m0 = await _load(space.id);
    if (m0['device'] == false && !force) return null; // paused by the user
    final latest = m0['device_latest'];
    final newest = replaceNewest ? (await deviceFiles(space)).where((f) => f.name == latest).firstOrNull : null;
    final before = newest;
    // This device's own sets only: nothing is asked of FYONA SERVER (the
    // device copy is made the same with or without internet).
    final sets = (await listSetsChecked(space, cachedOnly: true)).sets.where((s) => s.local).toList();
    if (sets.isEmpty) {
      if (force) throw const BackupRestoreFailure('device_write');
      return null;
    }
    final set = sets.first;
    final root = await _sets(space.id);
    final t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final name = '${devicePrefix(space)}-${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}${two(t.second)}.$backupPackExtension';
    final tmp = File('${root.parent.path}/out/$name');
    try {
      await exportToFile(space, set, tmp, onProgress: onProgress);
      final size = await tmp.length();
      await DeviceBackupFolder.save(tmp, name);
      // Said to be saved only once the file is really in the folder, whole
      // (owner, 30-11: a new copy was announced and no file was there).
      final written = (await deviceFiles(space)).where((f) => f.name == name).firstOrNull;
      if (written == null || written.size != size) throw const BackupRestoreFailure('device_write');
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
    await _lock(space.id).synchronized(() async {
      final m = await _load(space.id);
      m['device_at'] = DateTime.now().millisecondsSinceEpoch;
      m.remove('device_dirty');
      m['device_latest'] = name;
      await _save(space.id, m);
    });
    if (before != null && before.name != name) {
      try {
        await DeviceBackupFolder.delete(before);
      } catch (_) {}
    }
    final mine = await deviceFiles(space);
    for (final old in mine.skip(deviceCopiesKept)) {
      try {
        await DeviceBackupFolder.delete(old);
      } catch (_) {}
    }
    return mine.where((f) => f.name == name).firstOrNull;
  }

  /// How many copies stay in the FYONA folder (it was 3: a fourth «new
  /// copy» silently took the oldest away, so the list never grew and the
  /// new one looked missing). The oldest beyond these make room.
  static const deviceCopiesKept = 10;

  /// The next run starts a new backup set (after a reset of the account:
  /// the copies from before stay as they are).
  Future<void> startNewSet(String id) => _lock(id).synchronized(() async {
        final m = await _load(id);
        (m['state'] as Map?)?.remove('id');
        m.remove('device_latest');
        await _save(id, m);
      });

  /// Pauses / resumes keeping copies on this device or on FYONA SERVER
  /// (each on its own; the other goes on).
  Future<void> setPlace(String id, {bool? device, bool? server}) => _setFlags(id, {
        if (device != null) 'device': device,
        if (server != null) 'cloud': server,
      });

  /// The user turned automatic backup off themselves (it is on by default
  /// otherwise: [start] turns it on for every account that has not).
  Future<void> setUserOff(String id, bool off) => _setFlags(id, {'user_off': off});

  /// "Create a new copy" on FYONA SERVER: a new numbered set holding the
  /// whole account; later updates go into it.
  Future<BackupStatus> newServerCopy(BackupSpace space) async {
    await startNewSet(space.id);
    return runNow(space, force: true);
  }

  /// "Create a new copy" on this device: a new numbered file holding the
  /// whole account; later updates go into it.
  Future<DeviceBackupFile> newDeviceCopy(BackupSpace space, {BackupProgress? onProgress}) async {
    // The newest data of every branch first (the local part needs no
    // internet; FYONA SERVER follows by itself when it is reachable).
    final st = await runNow(space, force: true);
    if (st.lastError != null) throw const BackupRestoreFailure('device_write');
    final file = await saveToDevice(space, onProgress: onProgress, force: true);
    if (file == null) throw const BackupRestoreFailure('device_write');
    return file;
  }

  /// Deletes the backup [id] from FYONA cloud. The set the schedule is
  /// still writing starts over as a new set on the next run, so the cloud
  /// never keeps half a set.
  Future<void> deleteCloudSet(BackupSpace space, String id) => _lock(space.id).synchronized(() async {
        final remote = remoteFor?.call(space.section);
        if (remote == null) throw const BackupRestoreFailure('cloud_unavailable');
        await remote.delete(id);
        await _forgetCloudListed(space.id, id);
        final m = await _load(space.id);
        final sent = Map<String, dynamic>.from((m['sent'] as Map?) ?? const {})..remove(id);
        m['sent'] = sent;
        final state = m['state'];
        if (state is Map && state['id'] == id) state.remove('id');
        await _save(space.id, m);
      });

  /// This space's backup files in the FYONA folder, newest first.
  Future<List<DeviceBackupFile>> deviceFiles(BackupSpace space) async => [
        for (final f in await DeviceBackupFolder.list([backupPackExtension]))
          if (f.name.startsWith(devicePrefix(space))) f,
      ];

  /// Restores a file of the FYONA folder (copied in, then the same verified
  /// path as any file). No code: this device's key or the account key.
  Future<({String path, Map<String, dynamic>? extras})> restoreDeviceFile(BackupSpace space, DeviceBackupFile file,
      {Future<String?> Function()? askSecret, BackupProgress? onProgress}) async {
    final root = await _sets(space.id);
    final tmp = File('${root.parent.path}/incoming/${file.name}');
    await FreeSpace.require(root.parent.path, file.size + freeSpaceMargin);
    onProgress?.call('reading', 0);
    try {
      await DeviceBackupFolder.copyTo(file, tmp);
      return await importFile(space, tmp.openRead(), size: await tmp.length(), askSecret: askSecret, onProgress: onProgress);
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
  }

  /// Saves the local set [set] as ONE file [out] (see backup_pack.dart) the
  /// user can keep on the phone and restore from without the cloud. The
  /// file holds the set exactly as backed up: encrypted, and opened only
  /// with this device's key or the recovery code / password.
  Future<int> exportToFile(BackupSpace space, BackupSetInfo set, File out, {BackupProgress? onProgress}) =>
      _lock(space.id).synchronized(() async {
        if (!set.local) throw const BackupRestoreFailure('no_set');
        final key = await _key(space.id);
        if (key == null) throw const BackupRestoreFailure('key_needed');
        final root = await _sets(space.id);
        final man = await BackupRestorer(engine: _engine)
            .manifest(LocalBackupDestination(root), set.id, BackupKeys.keyFrom(key));
        final names = backupPartsOf(man);
        var bytes = 0;
        for (final n in ['key.json', 'manifest.enc', ...names]) {
          final f = File('${root.path}/${set.id}/$n');
          if (!await f.exists()) throw const BackupRestoreFailure('no_set');
          bytes += await f.length();
        }
        await out.parent.create(recursive: true);
        await FreeSpace.require(out.parent.path, bytes + freeSpaceMargin);
        return writeBackupPack(Directory('${root.path}/${set.id}'), set.id, names, out,
            onProgress: (d, t) => onProgress?.call('saving', t == 0 ? 1 : d / t));
      });

  /// Restores from a backup file the user picked (made by [exportToFile],
  /// on this or another device). Only its small index is read before the
  /// key opens it ([askSecret] is asked when this device's key does not);
  /// then exactly the parts it lists are copied, checked for room first,
  /// and rebuilt like any set. Returns the verified copy to apply.
  Future<({String path, Map<String, dynamic>? extras})> importFile(BackupSpace space, Stream<List<int>> input,
      {int? size, Future<String?> Function()? askSecret, BackupProgress? onProgress}) async {
    final root = await _sets(space.id);
    final dir = Directory('${root.parent.path}/imported');
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
    if (size != null) {
      if (size > backupPackMaxBytes) throw const BackupRestoreFailure('not_a_backup');
      await FreeSpace.require(dir.path, size + freeSpaceMargin);
    }
    try {
      Uint8List? key;
      final String id;
      try {
        id = await readBackupPack(input, dir,
            authenticate: (id, setDir) async {
              key = await _keyFor(space, dir, id, askSecret);
              final man = await BackupRestorer(engine: _engine)
                  .manifest(LocalBackupDestination(dir), id, BackupKeys.keyFrom(key!));
              return backupPartsOf(man).toSet();
            },
            beforeBulk: (rest) => FreeSpace.require(dir.path, rest + freeSpaceMargin),
            onProgress: (d, t) => onProgress?.call('reading', t == 0 ? 1 : d / t));
      } on BackupPackRejected {
        throw const BackupRestoreFailure('not_a_backup');
      } on BackupTampered {
        throw const BackupRestoreFailure('tampered');
      }
      return await _rebuildFrom(space, dir, id, key!, onProgress);
    } finally {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  }

  static final _engine = BackupEngine();

  Future<SecretKey?> _account(BackupSpace space) async {
    try {
      return await space.accountKey?.call();
    } catch (_) {
      return null;
    }
  }

  /// Whether set [set] opens without any code here (this device's key or
  /// the account key): the screen then never asks for one.
  bool needsNoCode(BackupSpace space) => space.accountKey != null;

  Future<void> _sweepRestores(BackupSpace space) async {
    final dir = File(space.dbPath).parent;
    final name = File(space.dbPath).uri.pathSegments.last;
    if (!await dir.exists()) return;
    await for (final e in dir.list()) {
      final n = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (e is File && n.startsWith('$name.restore-')) await e.delete();
      if (e is Directory && n.startsWith('bk2-apply-')) await e.delete(recursive: true);
    }
  }

  Future<bool> _opens(Directory from, String id, Uint8List key) async {
    try {
      await BackupRestorer(engine: _engine).manifest(LocalBackupDestination(from), id, BackupKeys.keyFrom(key));
      return true;
    } catch (_) {
      return false;
    }
  }
}

// Top-level so the isolate receives only plain values.
Future<Map<String, dynamic>> _wrapOff(Uint8List key, String code, String? password) => Isolate.run(() async => {
      'recovery': await BackupKeys.wrap(BackupKeys.keyFrom(key), code),
      if (password != null && password.isNotEmpty)
        'password': await BackupKeys.wrap(BackupKeys.keyFrom(key), password, kind: 'password'),
    });

Future<Uint8List?> _unwrapOff(List<Map<String, dynamic>> wraps, String secret) => Isolate.run(() async {
      for (final v in wraps) {
        final k = await BackupKeys.unwrap(v, secret);
        if (k != null) return BackupKeys.keyBytes(k);
      }
      return null;
    });
