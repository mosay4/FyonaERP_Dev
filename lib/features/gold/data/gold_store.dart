import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:synchronized/synchronized.dart';

import '../domain/gold_models.dart';

/// Key vault of the Gold Wallet file (same platform vault rules as the
/// Personal ledger: never reset on error — fail closed instead).
abstract interface class GoldKeyStore {
  Future<String?> read(String storageId);
  Future<void> write(String storageId, String key);
}

final class SecureGoldKeys implements GoldKeyStore {
  const SecureGoldKeys();

  static const _vault = FlutterSecureStorage(
    aOptions: AndroidOptions(storageNamespace: 'fyona_gold_wallet_v1', resetOnError: false),
  );

  @override
  Future<String?> read(String storageId) => _vault.read(key: 'gold-wallet-key-$storageId');

  @override
  Future<void> write(String storageId, String key) =>
      _vault.write(key: 'gold-wallet-key-$storageId', value: key);
}

Future<Directory> goldWalletRoot() async =>
    Directory(p.join((await getApplicationSupportDirectory()).path, 'gold_wallet_v1'));

class GoldStoreUnavailable implements Exception {
  const GoldStoreUnavailable(this.reason);
  final String reason;
  @override
  String toString() => 'GoldStoreUnavailable($reason)';
}

/// The Gold Wallet on this device: an SQLCipher file per account, like the
/// Personal ledger. Entries, settings and the last price / analysis copies
/// (shown offline with their date). Never talks to the network.
final class GoldStore {
  GoldStore._(this._db);

  static final _opening = Lock();
  static final _factory = createDatabaseFactoryFfi();
  final Database _db;
  final _write = Lock();

  static String storageIdFor(String owner) =>
      sha256.convert(utf8.encode('fyona-gold-wallet:v1:$owner')).toString().substring(0, 40);

  static Future<GoldStore> open({
    required Directory root,
    required String owner,
    required GoldKeyStore keys,
    DatabaseFactory? factory,
  }) =>
      _opening.synchronized(() async {
        if (owner.isEmpty) throw const GoldStoreUnavailable('no_owner');
        final id = storageIdFor(owner);
        final path = p.join(root.path, '$id.sqlite');
        var key = await keys.read(id);
        if (key == null) {
          // A missing key never resets an existing wallet.
          if (await File(path).exists()) throw const GoldStoreUnavailable('key_missing');
          final r = Random.secure();
          key = List.generate(32, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
          await keys.write(id, key);
          if (await keys.read(id) != key) throw const GoldStoreUnavailable('key_store');
        }
        if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(key)) throw const GoldStoreUnavailable('key_invalid');
        final rawKey = key;
        await root.create(recursive: true);
        try {
          final db = await (factory ?? _factory).openDatabase(
            path,
            options: OpenDatabaseOptions(
              version: 1,
              singleInstance: false,
              onConfigure: (db) async {
                if ((await db.rawQuery('PRAGMA cipher_version')).isEmpty) {
                  throw const GoldStoreUnavailable('no_cipher');
                }
                await db.execute('PRAGMA key = "x\'$rawKey\'"');
                await db.rawQuery('SELECT count(*) FROM sqlite_master');
                await db.execute('PRAGMA busy_timeout = 3000');
                await db.rawQuery('PRAGMA journal_mode = DELETE');
                await db.execute('PRAGMA synchronous = FULL');
              },
              onCreate: (db, _) async {
                await db.execute('''
                  CREATE TABLE gold_entries (
                    id TEXT PRIMARY KEY NOT NULL,
                    at_us INTEGER NOT NULL,
                    data TEXT NOT NULL
                  )''');
                await db.execute('CREATE INDEX gold_entries_at ON gold_entries (at_us)');
                await db.execute(
                    'CREATE TABLE gold_kv (k TEXT PRIMARY KEY NOT NULL, v TEXT NOT NULL)');
              },
            ),
          );
          return GoldStore._(db);
        } on GoldStoreUnavailable {
          rethrow;
        } catch (e) {
          throw GoldStoreUnavailable('open_failed: $e');
        }
      });

  Future<void> close() => _db.close();

  Future<List<GoldEntry>> entries() async => [
        for (final r in await _db.query('gold_entries', orderBy: 'at_us, id'))
          GoldEntry.fromJson(Map<String, Object?>.from(jsonDecode('${r['data']}') as Map)),
      ];

  Future<GoldPortfolio> portfolio() async => GoldPortfolio.from(await entries());

  /// Adds [e] only if the wallet stays valid (never sells more than held).
  Future<GoldPortfolio> add(GoldEntry e) => _write.synchronized(() async {
        final next = GoldPortfolio.from([...await entries(), e]);
        await _db.insert(
          'gold_entries',
          {'id': e.id, 'at_us': e.at.microsecondsSinceEpoch, 'data': jsonEncode(e.toJson())},
          conflictAlgorithm: ConflictAlgorithm.abort,
        );
        return next;
      });

  /// Removes an entry only if what remains is still valid (deleting a
  /// purchase that a later sale needs is refused).
  Future<GoldPortfolio> remove(String id) => _write.synchronized(() async {
        final rest = (await entries()).where((e) => e.id != id).toList();
        final next = GoldPortfolio.from(rest);
        await _db.delete('gold_entries', where: 'id = ?', whereArgs: [id]);
        return next;
      });

  Future<String?> getValue(String k) async {
    final r = await _db.query('gold_kv', where: 'k = ?', whereArgs: [k], limit: 1);
    return r.isEmpty ? null : '${r.first['v']}';
  }

  Future<void> setValue(String k, String v) => _write.synchronized(() => _db.insert(
      'gold_kv', {'k': k, 'v': v}, conflictAlgorithm: ConflictAlgorithm.replace));

  Future<Map<String, Object?>?> getJson(String k) async {
    final raw = await getValue(k);
    if (raw == null) return null;
    try {
      final v = jsonDecode(raw);
      return v is Map ? Map<String, Object?>.from(v) : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> setJson(String k, Object v) => setValue(k, jsonEncode(v));

  /// Saved keys starting with [prefix] (e.g. the last quote per currency).
  Future<List<String>> keysLike(String prefix) async {
    final r = await _db.query('gold_kv', columns: ['k'], where: 'k LIKE ?', whereArgs: ['$prefix%']);
    return [for (final row in r) '${row['k']}'];
  }
}
