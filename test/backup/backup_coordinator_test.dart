import 'dart:math';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/backup/backup_cloud.dart';
import 'package:fyona_flutter/core/backup/account_backup_keys.dart';
import 'package:fyona_flutter/core/backup/backup_coordinator.dart';
import 'package:fyona_flutter/core/backup/backup_crypto.dart';
import 'package:fyona_flutter/core/backup/device_backup_folder.dart';
import 'package:cryptography/cryptography.dart';
import 'package:fyona_flutter/core/backup/backup_pack.dart';
import 'package:fyona_flutter/core/storage/free_space.dart';
import 'package:fyona_flutter/core/backup/backup_worker.dart';
import 'package:fyona_flutter/core/media/media_store.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Server + R2 stand-in: a private object store per tenant, signed-URL
/// style (real HTTP PUT/GET through the app's transfer code).
class FakeCloud implements BackupRemote, BatchBackupRemote {
  /// Link requests (one per part one by one, one per 200 in a batch).
  int linkRequests = 0;

  /// Parts copied inside the storage (never uploaded).
  int copies = 0;

  /// After this many more uploads the connection drops (null: never).
  int? dropAfter;

  /// Picture uploads fail (the connection drops while pictures go up).
  bool dropMedia = false;

  /// The next this-many copies lists answer 429 Too Many Requests.
  int busyLists = 0;
  int listCalls = 0;
  final deleted = <String>[];
  FakeCloud._(this._server);
  final HttpServer _server;
  final objects = <String, Uint8List>{};
  bool down = false;

  static Future<FakeCloud> start() async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final c = FakeCloud._(s);
    s.listen((req) async {
      final key = req.uri.path.substring(1);
      if (req.method == 'PUT') {
        if (c.dropMedia && key.contains('/m-')) {
          await req.drain<void>();
          req.response.statusCode = 503;
          await req.response.close();
          return;
        }
        final left = c.dropAfter;
        if (left != null) c.dropAfter = left - 1;
        if (left != null && left <= 0) {
          await req.drain<void>();
          req.response.statusCode = 503;
          await req.response.close();
          return;
        }
        final b = BytesBuilder();
        await for (final x in req) {
          b.add(x);
        }
        c.objects[key] = b.takeBytes();
      } else {
        final o = c.objects[key];
        if (o == null) {
          req.response.statusCode = 404;
        } else {
          req.response.add(o);
        }
      }
      await req.response.close();
    });
    return c;
  }

  String _u(String id, String part) => 'http://127.0.0.1:${_server.port}/b/$id/$part';
  void _check() {
    if (down) throw const SocketException('offline');
  }

  @override
  Future<String> uploadUrl(String backupId, String part, int size) async {
    _check();
    linkRequests++;
    return _u(backupId, part);
  }
  @override
  Future<String> downloadUrl(String backupId, String part) async {
    _check();
    linkRequests++;
    return _u(backupId, part);
  }

  @override
  Future<List<String>> uploadUrls(String backupId, List<(String, int)> parts) async {
    _check();
    linkRequests++;
    return [for (final (p, _) in parts) _u(backupId, p)];
  }

  @override
  Future<List<String>> copyParts(String from, String to, List<String> parts) async {
    _check();
    final done = <String>[];
    for (final p in parts) {
      final o = objects['b/$from/$p'];
      if (o == null) continue;
      objects['b/$to/$p'] = o;
      copies++;
      done.add(p);
    }
    return done;
  }

  @override
  Future<List<String>> downloadUrls(String backupId, List<String> parts) async {
    _check();
    linkRequests++;
    return [for (final p in parts) _u(backupId, p)];
  }
  @override
  Future<List<Map<String, dynamic>>> list() async {
    listCalls++;
    if (busyLists > 0) {
      busyLists--;
      final req = RequestOptions(path: '/business-storage/backups');
      throw DioException(requestOptions: req, response: Response(requestOptions: req, statusCode: 429));
    }
    _check();
    final ids = {for (final k in objects.keys) k.split('/')[1]};
    return [
      for (final id in ids)
        {
          'backup_id': id,
          'complete': objects.containsKey('b/$id/manifest.enc'),
          'media_complete': objects.containsKey('b/$id/media.done'),
        },
    ];
  }

  @override
  Future<void> delete(String backupId) async {
    deleted.add(backupId);
    objects.removeWhere((k, _) => k.startsWith('b/$backupId/'));
  }
  Future<void> close() => _server.close(force: true);
}

void main() {
  sqfliteFfiInit();
  late Directory dir;
  late FakeCloud cloud;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('fyona-bkc-');
    cloud = await FakeCloud.start();
  });
  tearDown(() async {
    // Background picture work of the test ends before its folder goes.
    await BackupCoordinator.settled();
    FreeSpace.probe = null;
    await cloud.close();
    await dir.delete(recursive: true);
  });

  Future<BackupSpace> space() async {
    final path = '${dir.path}/ledger.sqlite';
    final db = await openLedgerFile(path, '', create: true);
    await db.execute('CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, v TEXT, amount INTEGER)');
    await db.close();
    return BackupSpace(id: 'p-test', section: MediaSection.personal, dbPath: path, dbKeyHex: '');
  }

  Future<void> write(String path, String sql) async {
    final db = await openLedgerFile(path, '');
    await db.execute(sql);
    await db.close();
  }

  test('on, backed up to device + cloud; a new device opens it only with the recovery code', () async {
    final s = await space();
    final c = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/device1'));
    final code = await c.enable(s, password: 'p@ss-1');
    await write(s.dbPath, "INSERT INTO t VALUES (1, 'رصيد', 125000)");
    var st = await c.runNow(s);
    expect(st.lastError, isNull);
    expect(st.cloudError, isNull);
    await write(s.dbPath, 'UPDATE t SET amount = amount - 500 WHERE id = 1');
    st = await c.runNow(s);
    expect(cloud.objects.keys.any((k) => k.endsWith('manifest.enc')), isTrue);
    // Nothing readable in the cloud.
    for (final o in cloud.objects.values) {
      expect(String.fromCharCodes(o).contains('رصيد'), isFalse);
    }

    // New device: empty vault, nothing local, only the cloud.
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    final c2 = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/device2'));
    final sets = await c2.listSets(s);
    expect(sets.single.cloud, isTrue);
    expect(sets.single.local, isFalse);
    await expectLater(c2.rebuild(s, sets.single), throwsA(isA<BackupRestoreFailure>().having((e) => e.code, 'code', 'key_needed')));
    await expectLater(c2.rebuild(s, sets.single, secret: 'AAAA-BBBB-CCCC-DDDD-EEEE-FFFF'),
        throwsA(isA<BackupRestoreFailure>().having((e) => e.code, 'code', 'wrong_code')));
    for (final secret in [code.toLowerCase(), 'p@ss-1']) {
      final copy = await c2.rebuild(s, sets.single, secret: secret);
      final db = await openLedgerFile(copy.path, '');
      expect(await db.rawQuery('SELECT * FROM t'), [{'id': 1, 'v': 'رصيد', 'amount': 124500}]);
      await db.close();
      File(copy.path).deleteSync();
    }
  });

  test('cloud down: device copy still made, cloud catches up later; turning off stops runs', () async {
    final s = await space();
    final c = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/d'));
    await c.enable(s);
    cloud.down = true;
    await write(s.dbPath, "INSERT INTO t VALUES (2, 'x', 1)");
    var st = await c.runNow(s);
    expect(st.lastError, isNull);
    expect(st.cloudError, isNotNull);
    expect((await c.listSets(s)).single.local, isTrue);
    cloud.down = false;
    await write(s.dbPath, "INSERT INTO t VALUES (3, 'y', 2)");
    st = await c.runNow(s);
    expect(st.cloudError, isNull);
    final sets = await c.listSets(s);
    expect(sets.single.local && sets.single.cloud, isTrue);
    await c.configure(s.id, enabled: false);
    final before = (await c.status(s.id)).lastOkAt;
    await write(s.dbPath, "INSERT INTO t VALUES (4, 'z', 3)");
    expect((await c.runNow(s)).lastOkAt, before);
  });

  group('backup kept as ONE file on the phone (no cloud)', () {
    Future<(BackupSpace, BackupCoordinator, String, File)> made() async {
      final s = await space();
      final c = BackupCoordinator(root: () async => Directory('${dir.path}/phone1'));
      final code = await c.enable(s, cloud: false);
      await write(s.dbPath, "INSERT INTO t VALUES (1, 'رصيد افتتاحي', 125000)");
      await write(s.dbPath, "WITH RECURSIVE n(v) AS (SELECT 1 UNION ALL SELECT v + 1 FROM n WHERE v < 3000) "
          "INSERT INTO t SELECT 1 + v, hex(randomblob(400)), v FROM n");
      expect((await c.runNow(s)).lastError, isNull);
      await write(s.dbPath, 'UPDATE t SET amount = amount - 500 WHERE id = 1');
      expect((await c.runNow(s)).lastError, isNull);
      final set = (await c.listSets(s)).single;
      final out = File('${dir.path}/Download/fyona.$backupPackExtension');
      final steps = <double>[];
      final size = await c.exportToFile(s, set, out, onProgress: (_, d) => steps.add(d));
      expect(size, out.lengthSync());
      expect(steps.last, 1.0);
      // Nothing readable in the file.
      expect(latin1.decode(out.readAsBytesSync()).contains('125000'), isFalse);
      return (s, c, code, out);
    }

    /// A new phone: empty vault and settings, no cloud.
    BackupCoordinator newPhone() {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      return BackupCoordinator(root: () async => Directory('${dir.path}/phone2'));
    }

    /// The file as the picker streams it, counting the bytes read.
    (Stream<List<int>>, int Function()) stream(File f) {
      var read = 0;
      return (f.openRead().map((b) {
        read += b.length;
        return b;
      }), () => read);
    }

    Future<List<Map<String, Object?>>> rows(String path) async {
      final db = await openLedgerFile(path, '');
      try {
        return await db.rawQuery('SELECT id, amount FROM t WHERE id = 1');
      } finally {
        await db.close();
      }
    }

    test('restores on a new phone with the recovery code, with progress', () async {
      final (s, _, code, file) = await made();
      final c2 = newPhone();
      final stages = <String, double>{};
      var asked = 0;
      final copy = await c2.importFile(s, file.openRead(), size: file.lengthSync(),
          askSecret: () async {
            asked++;
            return code;
          },
          onProgress: (st, d) => stages[st] = d);
      expect(asked, 1);
      expect(await rows(copy.path), [{'id': 1, 'amount': 124500}]);
      expect(stages['reading'], 1.0);
      expect(stages['records'], 1.0);
      File(copy.path).deleteSync();
      // Nothing of the file is left in the app's folders.
      expect(Directory('${dir.path}/phone2/imported').existsSync(), isFalse);
    });

    test('the same phone opens it with its own key (no code asked)', () async {
      final (s, c, _, file) = await made();
      final copy = await c.importFile(s, file.openRead(), askSecret: () async => fail('asked'));
      expect(await rows(copy.path), [{'id': 1, 'amount': 124500}]);
      File(copy.path).deleteSync();
    });

    test('wrong code: refused after reading only the small index', () async {
      final (s, _, _, file) = await made();
      final c2 = newPhone();
      final (input, read) = stream(file);
      await expectLater(c2.importFile(s, input, askSecret: () async => 'AAAA-BBBB-CCCC-DDDD-EEEE-FFFF'),
          throwsA(isA<BackupRestoreFailure>().having((e) => e.code, 'code', 'wrong_code')));
      expect(read(), lessThan(file.lengthSync() ~/ 2));
      expect(Directory('${dir.path}/phone2/imported').existsSync(), isFalse);
    });

    test('not a FYONA file, truncated, altered, or a part the manifest does not list: refused', () async {
      final (s, _, code, file) = await made();
      final c2 = newPhone();
      Future<void> refused(List<int> bytes, String want) => expectLater(
          c2.importFile(s, Stream.value(bytes), askSecret: () async => code),
          throwsA(isA<BackupRestoreFailure>().having((e) => e.code, 'code', want)));
      final good = file.readAsBytesSync();
      await refused(utf8.encode('PK\x03\x04 not a backup' * 100), 'not_a_backup');
      await refused(good.sublist(0, good.length - 10), 'not_a_backup');
      final altered = Uint8List.fromList(good)..[good.length - 100] ^= 1;
      await expectLater(c2.importFile(s, Stream.value(altered), askSecret: () async => code),
          throwsA(isA<BackupRestoreFailure>().having((e) => e.code, 'code', anyOf('tampered', 'not_verified'))));
      // Header naming an extra part (path tricks are refused by name too).
      final len = ByteData.sublistView(good, 10, 14).getUint32(0);
      final header = jsonDecode(utf8.decode(good.sublist(14, 14 + len))) as Map;
      for (final name in ['extra.fybk', '../../evil.fybk']) {
        final h = Map.of(header)..['files'] = [...header['files'] as List, {'n': name, 's': 3}];
        final hb = utf8.encode(jsonEncode(h));
        await refused([...good.sublist(0, 10), ...(ByteData(4)..setUint32(0, hb.length)).buffer.asUint8List(), ...hb,
          ...good.sublist(14 + len), 1, 2, 3], 'not_a_backup');
      }
      expect(Directory('${dir.path}/phone2/imported').existsSync(), isFalse);
      expect(File('${dir.path}/evil.fybk').existsSync(), isFalse);
    });

    test('not enough free space: refused before copying, nothing changed', () async {
      final (s, _, code, file) = await made();
      final c2 = newPhone();
      FreeSpace.probe = (_) async => 10 * 1024 * 1024;
      final (input, read) = stream(file);
      await expectLater(c2.importFile(s, input, size: file.lengthSync(), askSecret: () async => code),
          throwsA(isA<NotEnoughSpace>().having((e) => e.missingMb, 'missing MB', greaterThan(100))));
      expect(read(), 0);
      FreeSpace.probe = null;
      // Size unknown (some pickers): checked once the index proves the file.
      FreeSpace.probe = (_) async => 10 * 1024 * 1024;
      final (input2, read2) = stream(file);
      await expectLater(c2.importFile(s, input2, askSecret: () async => code), throwsA(isA<NotEnoughSpace>()));
      expect(read2(), lessThan(file.lengthSync()));
      expect(Directory('${dir.path}/phone2/imported').existsSync(), isFalse);
    });

    test('disk fills up during the rebuild: stopped cleanly, nothing left', () async {
      final (s, _, code, file) = await made();
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final c2 = BackupCoordinator(
          root: () async => Directory('${dir.path}/phone2'), spaceCheckEvery: const Duration(milliseconds: 1));
      var calls = 0;
      // Room for the checks before starting; then the disk is nearly full.
      FreeSpace.probe = (_) async => ++calls <= 2 ? 1 << 40 : 1024;
      await expectLater(c2.importFile(s, file.openRead(), askSecret: () async => code),
          throwsA(isA<BackupRestoreFailure>().having((e) => e.code, 'code', 'no_space')));
      final left = Directory(dir.path).listSync().where((f) => f.path.contains('.restore-'));
      expect(left, isEmpty);
      expect(Directory('${dir.path}/phone2/imported').existsSync(), isFalse);
      expect(File('${dir.path}/phone2/restore-stop').existsSync(), isFalse);
    });
  });

  group('no code: the account key (server-derived) opens the backups', () {
    final accountA = SecretKey(List.generate(32, (i) => i));
    final accountB = SecretKey(List.generate(32, (i) => 100 + i));

    Future<BackupSpace> spaceWith(SecretKey? account) async {
      final s0 = await space();
      return BackupSpace(id: s0.id, section: s0.section, dbPath: s0.dbPath, dbKeyHex: '',
          accountKey: () async => account);
    }

    test('a new device restores from the cloud with NO code; another account cannot', () async {
      final s = await spaceWith(accountA);
      final c = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/phoneA'));
      await c.ensureEnabled(s);
      await write(s.dbPath, "INSERT INTO t VALUES (1, 'رصيد', 125000)");
      expect((await c.runNow(s)).cloudError, isNull);
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final c2 = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/phoneB'));
      final set = (await c2.listSets(s)).single;
      final copy = await c2.rebuild(s, set); // no secret at all
      final db = await openLedgerFile(copy.path, '');
      expect(await db.rawQuery('SELECT amount FROM t'), [{'amount': 125000}]);
      await db.close();
      final other = await spaceWith(accountB);
      await expectLater(c2.rebuild(other, set),
          throwsA(isA<BackupRestoreFailure>().having((e) => e.code, 'code', 'key_needed')));
    });

    test('a space enabled before account keys gets them on its next run (new set)', () async {
      final old = await spaceWith(null);
      final c = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/p'));
      await c.enable(old); // recovery code only (older app)
      await write(old.dbPath, "INSERT INTO t VALUES (2, 'x', 5)");
      await c.runNow(old);
      await c.uploadMedia(old); // the background part of the run, settled
      final first = (await c.listSets(old)).single.id;
      final s = await spaceWith(accountA);
      await write(s.dbPath, "INSERT INTO t VALUES (3, 'y', 6)");
      await c.runNow(s);
      await c.uploadMedia(s);
      final sets = await c.listSets(s);
      final fresh = sets.map((e) => e.id).where((id) => id != first).single;
      final kj = jsonDecode(File('${dir.path}/p/${s.id}/sets/$fresh/key.json').readAsStringSync()) as Map;
      expect(kj['account'], isNotNull);
      expect(await BackupKeys.unwrapForAccount(Map<String, dynamic>.from(kj['account'] as Map), accountA), isNotNull);
    });

    test('automatic backup on: the newest file in the FYONA folder follows the data; off: it does not', () async {
      final folder = Directory('${dir.path}/Download/FYONA ERP');
      DeviceBackupFolder.folderOverride = () async => folder;
      addTearDown(() => DeviceBackupFolder.folderOverride = null);
      final s = await spaceWith(accountA);
      final c = BackupCoordinator(root: () async => Directory('${dir.path}/auto'), deviceEvery: Duration.zero);
      await c.ensureEnabled(s);
      await c.configure(s.id, cloud: false);
      await write(s.dbPath, "INSERT INTO t VALUES (20, 'v', 1)");
      await c.runNow(s);
      expect(await c.refreshDeviceFile(s), isNotNull); // first file
      final first = (await c.deviceFiles(s)).single;
      // Nothing new: no new file.
      await c.runNow(s);
      expect(await c.refreshDeviceFile(s), isNull);
      // The user enters data: the next schedule tick writes a fresh file
      // holding it (bigger, newer).
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      for (var i = 0; i < 300; i++) {
        await write(s.dbPath, "INSERT INTO t VALUES (${100 + i}, '${'x' * 200}', $i)");
      }
      await c.runNow(s);
      final fresh = await c.refreshDeviceFile(s);
      expect(fresh, isNotNull);
      expect(fresh!.name, isNot(first.name));
      expect(fresh.size, greaterThan(first.size));
      // It replaced the newest file (owner, 28-11): still one file, the
      // latest data in it — no new copy per change.
      expect((await c.deviceFiles(s)).map((f) => f.name), [fresh.name]);
      // "Back up now" adds a copy of its own.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      final manual = await c.saveToDevice(s);
      expect(await c.deviceFiles(s), hasLength(2));
      // That new copy is the latest now: the next updates go into it.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await write(s.dbPath, "INSERT INTO t VALUES (700, 'n', 1)");
      await c.runNow(s);
      expect(await c.refreshDeviceFile(s), isNotNull);
      final names = (await c.deviceFiles(s)).map((f) => f.name).toList();
      expect(names, hasLength(2));
      expect(names, isNot(contains(manual!.name)), reason: 'the latest copy was updated, not a third one added');
      // A copy kept before a reset (startNewSet) is never replaced: the next
      // update writes a new file.
      final kept = names.first;
      await c.startNewSet(s.id);
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await write(s.dbPath, "INSERT INTO t VALUES (701, 'n', 1)");
      await c.runNow(s);
      expect(await c.refreshDeviceFile(s), isNotNull);
      expect((await c.deviceFiles(s)).map((f) => f.name), contains(kept));
      // Paused on this device: nothing is written there.
      await c.setPlace(s.id, device: false);
      await write(s.dbPath, "INSERT INTO t VALUES (702, 'n', 1)");
      await c.runNow(s);
      expect(await c.refreshDeviceFile(s), isNull);
      await c.setPlace(s.id, device: true);
      // Automatic backup off: changes do not touch the folder.
      await c.configure(s.id, enabled: false);
      await write(s.dbPath, "INSERT INTO t VALUES (999, 'z', 1)");
      await c.runNow(s);
      expect(await c.refreshDeviceFile(s), isNull);
     }, timeout: const Timeout(Duration(minutes: 3))); // three waits of 1.1 s and six backups: a slow CI disk passed 30 s (Windows, 30-11)

    test('offline when the data changed: the next run (nothing new) still brings FYONA SERVER up to date', () async {
      final s = await spaceWith(accountA);
      final c = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/catchup'));
      await c.ensureEnabled(s);
      await write(s.dbPath, "INSERT INTO t VALUES (60, 'v', 1)");
      await c.runNow(s);
      final first = Map.of(cloud.objects);
      cloud.down = true;
      await write(s.dbPath, "INSERT INTO t VALUES (61, 'w', 2)");
      expect((await c.runNow(s)).cloudError, isNotNull);
      cloud.down = false;
      // No new change, but the server copy catches up.
      final st = await c.runNow(s);
      expect(st.cloudError, isNull);
      expect(cloud.objects.length, greaterThan(first.length));
      final set = (await c.listSets(s)).firstWhere((x) => x.cloud);
      final copy = await c.rebuild(s, BackupSetInfo(id: set.id, local: false, cloud: true, bytes: set.bytes));
      final db = await openLedgerFile(copy.path, '');
      expect((await db.rawQuery('SELECT COUNT(*) AS n FROM t WHERE id IN (60, 61)')).single['n'], 2);
      await db.close();
    });

    test('the copy on FYONA SERVER and the copy on the phone are the same backup, byte for byte', () async {
      final folder = Directory('${dir.path}/Download/FYONA ERP');
      DeviceBackupFolder.folderOverride = () async => folder;
      addTearDown(() => DeviceBackupFolder.folderOverride = null);
      final s = await spaceWith(accountA);
      final c = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/same'));
      await c.ensureEnabled(s);
      for (var i = 0; i < 50; i++) {
        await write(s.dbPath, "INSERT INTO t VALUES (${300 + i}, '${'x' * 100}', $i)");
      }
      final st = await c.runNow(s, force: true);
      expect(st.cloudError, isNull);
      final file = (await c.saveToDevice(s, replaceNewest: true))!;
      final set = (await c.listSets(s)).firstWhere((x) => x.cloud && x.local);
      // Every file of the set on the phone is on the server, identical.
      final local = Directory('${dir.path}/same/${s.id}/sets/${set.id}');
      var bytes = 0;
      await for (final f in local.list()) {
        if (f is! File) continue;
        final name = f.uri.pathSegments.last;
        expect(cloud.objects['b/${set.id}/$name'], f.readAsBytesSync(), reason: name);
        bytes += f.lengthSync();
      }
      expect(set.bytes == 0 || set.bytes == bytes, isTrue);
      // The phone's file restores to the same data as the server's copy.
      Future<List<Map<String, Object?>>> rows(String p) async {
        final db = await openLedgerFile(p, '');
        final r = await db.rawQuery('SELECT * FROM t ORDER BY id');
        await db.close();
        return r;
      }
      final fromFile = await rows((await c.restoreDeviceFile(s, file)).path);
      final fromServer = await rows((await c.rebuild(s, BackupSetInfo(id: set.id, local: false, cloud: true))).path);
      expect(fromFile, fromServer);
      expect(fromFile.length, greaterThanOrEqualTo(50));
    });

    test('pictures: data first, pictures in the background (resumed after a cut), reused by a new set, '
        'restored after the data', () async {
      final media = MediaStore(Directory('${dir.path}/media'));
      MediaStore.rootProvider = () async => media.root;
      MediaStore.reset();
      await MediaStore.instance();
      addTearDown(MediaStore.reset);
      final s = await spaceWith(accountA);
      final c = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/pics'));
      await c.ensureEnabled(s);
      // 60 products with their own pictures.
      final refs = <String>[];
      for (var i = 0; i < 60; i++) {
        final ref = await media.put(Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, ...List.filled(200, i)]), mime: 'image/png');
        refs.add(ref);
        await write(s.dbPath, "INSERT INTO t VALUES (${500 + i}, '$ref', $i)");
      }
      cloud.dropMedia = true; // the data goes up; the connection drops for the pictures
      final st = await c.runNow(s, force: true);
      expect(st.cloudError, isNull);
      await c.uploadMedia(s); // joins the background run
      // The data is restorable at once; the pictures are still to come.
      var set = (await c.listSets(s)).firstWhere((x) => x.cloud);
      expect(set.mediaComplete, isFalse);
      expect((await c.mediaPending(s)).up, 60, reason: 'cut: nothing lost, all waits');
      cloud.dropMedia = false;
      await c.uploadMedia(s);
      set = (await c.listSets(s)).firstWhere((x) => x.cloud);
      expect(set.mediaComplete, isTrue);
      expect((await c.mediaPending(s)).up, 0);
      final mediaOnServer = cloud.objects.keys.where((k) => k.contains('/${set.id}/m-')).length;
      expect(mediaOnServer, 60);
      // A new set (new copy): its pictures are copied inside the storage,
      // none uploaded again.
      await c.startNewSet(s.id);
      await write(s.dbPath, "INSERT INTO t VALUES (999, 'x', 1)");
      cloud.copies = 0;
      final before = cloud.objects.length;
      await c.runNow(s, force: true);
      await c.uploadMedia(s);
      final fresh = (await c.listSets(s)).where((x) => x.cloud && x.id != set.id).single;
      expect(fresh.mediaComplete, isTrue);
      expect(cloud.copies, 60, reason: 'copied, not uploaded');
      expect(cloud.objects.length, greaterThan(before));
      // A new phone: the data first (no picture yet), then the pictures.
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final media2 = MediaStore(Directory('${dir.path}/media2'));
      MediaStore.rootProvider = () async => media2.root;
      MediaStore.reset();
      await MediaStore.instance();
      final c2 = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/pics2'));
      final s2 = await spaceWith(accountA);
      final copy = await c2.rebuild(s2, (await c2.listSets(s2)).firstWhere((x) => x.id == fresh.id));
      final db = await openLedgerFile(copy.path, '');
      expect((await db.rawQuery('SELECT COUNT(*) AS n FROM t WHERE id >= 500 AND id < 560')).single['n'], 60);
      await db.close();
      expect(media2.fileOf(refs.first), isNull, reason: 'the data did not wait for the pictures');
      expect((await c2.mediaPending(s2)).down, 60);
      await c2.downloadMedia(s2);
      expect((await c2.mediaPending(s2)).down, 0);
      for (final r in refs) {
        expect(media2.fileOf(r)!.readAsBytesSync(), media.fileOf(r)!.readAsBytesSync());
      }
    });

    // FYONA_MEDIA_BENCH=5000: the same flow with thousands of pictures,
    // timed stage by stage (opt-in: a long run).
    final mediaBench = int.tryParse(Platform.environment['FYONA_MEDIA_BENCH'] ?? '');
    test('bench: ${mediaBench ?? 0} pictures — data up, pictures up, data back, pictures back', () async {
      final n = mediaBench!;
      final media = MediaStore(Directory('${dir.path}/bmedia'));
      MediaStore.rootProvider = () async => media.root;
      MediaStore.reset();
      await MediaStore.instance();
      addTearDown(MediaStore.reset);
      final s = await spaceWith(accountA);
      final c = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/bench'));
      await c.ensureEnabled(s);
      final db = await openLedgerFile(s.dbPath, '');
      final rnd = Random(7);
      await db.transaction((tx) async {
        for (var i = 0; i < n; i++) {
          final bytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, ...List.generate(12000, (_) => rnd.nextInt(256)), 0xFF, 0xD9]);
          final ref = await media.put(bytes, mime: 'image/jpeg');
          await tx.execute("INSERT INTO t VALUES (?, ?, ?)", [10000 + i, ref, i]);
        }
      });
      await db.close();
      final sw = Stopwatch()..start();
      cloud.dropMedia = true; // time the data alone
      await c.runNow(s, force: true);
      await c.uploadMedia(s);
      final dataUp = sw.elapsedMilliseconds;
      cloud.dropMedia = false;
      cloud.linkRequests = 0;
      sw.reset();
      await c.uploadMedia(s);
      final mediaUp = sw.elapsedMilliseconds;
      final upLinks = cloud.linkRequests;
      final set = (await c.listSets(s)).firstWhere((x) => x.cloud);
      expect(set.mediaComplete, isTrue);
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final media2 = MediaStore(Directory('${dir.path}/bmedia2'));
      MediaStore.rootProvider = () async => media2.root;
      MediaStore.reset();
      await MediaStore.instance();
      final c2 = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/bench2'));
      final s2 = await spaceWith(accountA);
      sw.reset();
      final copy = await c2.rebuild(s2, (await c2.listSets(s2)).firstWhere((x) => x.id == set.id));
      final dataBack = sw.elapsedMilliseconds;
      final back = await openLedgerFile(copy.path, '');
      expect((await back.rawQuery('SELECT COUNT(*) AS n FROM t WHERE id >= 10000')).single['n'], n);
      await back.close();
      cloud.linkRequests = 0;
      sw.reset();
      await c2.downloadMedia(s2);
      final mediaBack = sw.elapsedMilliseconds;
      expect((await c2.mediaPending(s2)).down, 0);
      // ignore: avoid_print
      print('MEDIA_BENCH pictures=$n dataUp=${dataUp}ms picturesUp=${mediaUp}ms (link requests $upLinks) '
          'dataBack=${dataBack}ms picturesBack=${mediaBack}ms (link requests ${cloud.linkRequests})');
    }, skip: mediaBench == null ? 'set FYONA_MEDIA_BENCH' : null, timeout: const Timeout(Duration(minutes: 30)));

    test('hundreds of parts go up and come back in a few link requests, 8 at a time', () async {
      final setDir = Directory('${dir.path}/many/bk-20261128-000000-aaaaaa')..createSync(recursive: true);
      for (var i = 0; i < 450; i++) {
        File('${setDir.path}/m-$i').writeAsBytesSync(List.filled(64, i % 256));
      }
      File('${setDir.path}/manifest.enc').writeAsStringSync('m');
      final mirror = BackupMirror(CloudBackupDestination(cloud, temp: Directory('${dir.path}/tmp')));
      cloud.linkRequests = 0;
      final sent = <String, String>{};
      // The data (here only the manifest) first, then the pictures.
      expect(await mirror.push(setDir, 'bk-20261128-000000-aaaaaa', sent), 1);
      expect(await mirror.pushMedia(setDir, 'bk-20261128-000000-aaaaaa', sent), 0);
      expect(cloud.linkRequests, lessThanOrEqualTo(5), reason: '3 batches + the manifest + the marker');
      expect(cloud.objects.keys.where((k) => k.startsWith('b/bk-20261128-000000-aaaaaa/')).length, 452);
      // Nothing new: nothing sent again.
      expect(await mirror.push(setDir, 'bk-20261128-000000-aaaaaa', sent), 0);
      expect(await mirror.pushMedia(setDir, 'bk-20261128-000000-aaaaaa', sent), 0);
      cloud.linkRequests = 0;
      final back = Directory('${dir.path}/back');
      await mirror.pull('bk-20261128-000000-aaaaaa', back, [for (var i = 0; i < 450; i++) 'm-$i']);
      expect(cloud.linkRequests, 3);
      for (var i = 0; i < 450; i += 97) {
        expect(File('${back.path}/m-$i').readAsBytesSync(), List.filled(64, i % 256));
      }
    });

    test('a cloud backup deleted by the user is gone; the next run starts a complete new one', () async {
      final s = await spaceWith(accountA);
      final c = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/del'));
      await c.ensureEnabled(s);
      await write(s.dbPath, "INSERT INTO t VALUES (40, 'v', 1)");
      await c.runNow(s);
      final set = (await c.listSets(s)).firstWhere((x) => x.cloud);
      await c.deleteCloudSet(s, set.id);
      expect(cloud.objects.keys.where((k) => k.contains(set.id)), isEmpty);
      await write(s.dbPath, "INSERT INTO t VALUES (41, 'v', 2)");
      await c.runNow(s);
      final again = (await c.listSets(s)).where((x) => x.cloud).toList();
      expect(again.single.id, isNot(set.id)); // a new, complete set
      final copy = await c.rebuild(s, again.single);
      final db = await openLedgerFile(copy.path, '');
      expect((await db.rawQuery('SELECT COUNT(*) AS n FROM t WHERE id >= 40')).single['n'], 2);
      await db.close();
    });

    test('copies list: a busy server (429) is asked again; it never reads as «no copies» (owner 29-11)', () async {
      final s = await spaceWith(accountA);
      final c = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/busy'),
          listRetryDelays: const [Duration.zero, Duration.zero]);
      await c.ensureEnabled(s);
      await write(s.dbPath, "INSERT INTO t VALUES (50, 'v', 1)");
      await c.runNow(s);
      // Busy twice, then it answers: the copy is listed, no error.
      cloud.busyLists = 2;
      cloud.listCalls = 0;
      var r = await c.listSetsChecked(s);
      expect(cloud.listCalls, 3);
      expect(r.cloudFailed, isFalse);
      final id = r.sets.firstWhere((x) => x.cloud).id;
      // Busy every time (and offline): the failure is told, the copies the
      // server listed last time are still shown (from this device).
      cloud.busyLists = 99;
      r = await c.listSetsChecked(s);
      expect(r.cloudFailed, isTrue);
      expect(r.cachedAt, isNotNull);
      expect(r.sets.where((x) => x.cloud).map((x) => x.id), [id]);
      cloud.busyLists = 0;
      cloud.down = true;
      r = await c.listSetsChecked(s);
      expect(r.cloudFailed, isTrue);
      expect(r.sets.where((x) => x.cloud).map((x) => x.id), [id]);
      cloud.down = false;
      // A refusal (not transient) is not asked again.
      cloud.listCalls = 0;
      final refusing = BackupCoordinator(
          remoteFor: (_) => _Refusing(), root: () async => Directory('${dir.path}/busy'),
          listRetryDelays: const [Duration.zero, Duration.zero]);
      expect((await refusing.listSetsChecked(s)).cloudFailed, isTrue);
      // The instant first paint reads only what is kept here.
      cloud.listCalls = 0;
      expect((await c.listSetsChecked(s, cachedOnly: true)).sets.where((x) => x.cloud).single.id, id);
      expect(cloud.listCalls, 0);
    });

    test('FYONA SERVER copies are never deleted because the device dropped its own (owner 29-11)', () async {
      final folder = Directory('${dir.path}/Download/FYONA ERP');
      DeviceBackupFolder.folderOverride = () async => folder;
      addTearDown(() => DeviceBackupFolder.folderOverride = null);
      final s = await spaceWith(accountA);
      final c = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${dir.path}/keep'));
      await c.ensureEnabled(s);
      final ids = <String>[];
      // Five new copies: the device keeps its newest sets only.
      for (var i = 0; i < 5; i++) {
        await write(s.dbPath, "INSERT INTO t VALUES (${60 + i}, 'v', $i)");
        await c.runNow(s, force: true);
        ids.add((await c.status(s.id)).backupId!);
        await c.startNewSet(s.id);
        await Future<void>.delayed(const Duration(milliseconds: 1100)); // distinct set ids
      }
      // The device keeps only its newest set(s); the older ones are gone here.
      expect((await c.listSets(s)).where((x) => x.local).length, lessThan(ids.length));
      await write(s.dbPath, "INSERT INTO t VALUES (70, 'v', 9)");
      await c.runNow(s, force: true);
      expect(cloud.deleted, isEmpty);
      final listed = (await c.listSets(s)).where((x) => x.cloud).map((x) => x.id).toSet();
      expect(listed, containsAll(ids));
      // Deleting on the server is the user's own action, and it is honoured.
      await c.deleteCloudSet(s, ids.first);
      expect(cloud.deleted, [ids.first]);
      final after = await c.listSetsChecked(s, cachedOnly: true);
      expect(after.sets.where((x) => x.cloud).map((x) => x.id), isNot(contains(ids.first)));
    });

    test('backup kept in the FYONA folder; listed, numbered and restored there', () async {
      final folder = Directory('${dir.path}/Download/FYONA ERP');
      DeviceBackupFolder.folderOverride = () async => folder;
      addTearDown(() => DeviceBackupFolder.folderOverride = null);
      final s = await spaceWith(accountA);
      final c = BackupCoordinator(root: () async => Directory('${dir.path}/phone1'));
      await c.ensureEnabled(s);
      await c.configure(s.id, cloud: false);
      for (var i = 0; i < 5; i++) {
        await write(s.dbPath, "INSERT INTO t VALUES (${10 + i}, 'v', $i)");
        await c.runNow(s, force: true);
        await c.saveToDevice(s);
        await Future<void>.delayed(const Duration(milliseconds: 1100)); // distinct names
      }
      final files = await c.deviceFiles(s);
      expect(files.length, 5); // every new copy is a file (up to BackupCoordinator.deviceCopiesKept)
      // A new phone (app reinstalled): the folder is still there.
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final c2 = BackupCoordinator(root: () async => Directory('${dir.path}/phone2'));
      final copy = await c2.restoreDeviceFile(s, files.first);
      final db = await openLedgerFile(copy.path, '');
      expect((await db.rawQuery('SELECT COUNT(*) AS n FROM t WHERE id >= 10')).single['n'], 5);
      await db.close();
    });
  });

  test('a personal backup text is encrypted with the account key; older plain text still reads', () async {
    final k = SecretKey(List.filled(32, 9));
    const plain = '{"schema_version":"4.0.0","rows":"سري"}';
    final sealed = await BackupEnvelope.sealText(plain, k);
    expect(BackupEnvelope.isSealedText(sealed), isTrue);
    expect(sealed.contains('سري'), isFalse);
    expect(await BackupEnvelope.openText(sealed, k), plain);
    expect(BackupEnvelope.isSealedText(plain), isFalse);
    await expectLater(BackupEnvelope.openText(sealed, SecretKey(List.filled(32, 8))), throwsA(anything));
  });
}

/// A server that refuses the list (403): not worth asking again.
class _Refusing implements BackupRemote {
  int calls = 0;
  @override
  Future<List<Map<String, dynamic>>> list() async {
    calls++;
    final req = RequestOptions(path: '/business-storage/backups');
    throw DioException(requestOptions: req, response: Response(requestOptions: req, statusCode: 403));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
