import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// End-to-end sealed debt copies between a merchant and a linked customer or
/// supplier (security round 06-12).
///
/// The merchant's phone encrypts the copy with a fresh AES-256-GCM key (the
/// link and operation ids are authenticated with it), then wraps that key for
/// each of the customer's devices: X25519 with a fresh ephemeral key, HKDF-
/// SHA256, AES-256-GCM. The relay sees only ciphertext and deletes it after
/// delivery (or after 90 days). Each receiving device keeps its private key in
/// the platform's secure storage (Keychain / Keystore) and never sends it.
///
/// Same format as backend/tests/support/peer_seal.py (cross-checked by
/// test/security/peer_sealed_box_test.dart).
class PeerSealedBox {
  PeerSealedBox({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  static const alg = 'X25519-HKDF-SHA256-A256GCM';
  static const _prefix = 'fyona_peer_x25519_v1_';

  static final _x25519 = X25519();
  static final _aead = AesGcm.with256bits();
  static final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);

  final FlutterSecureStorage _storage;

  Future<SimpleKeyPair> _keyPair(String deviceId) async {
    final saved = await _storage.read(key: '$_prefix$deviceId');
    if (saved != null) {
      try {
        final seed = base64Decode(saved);
        if (seed.length == 32) return await _x25519.newKeyPairFromSeed(seed);
      } on FormatException {
        // Damaged entry: replaced below (the new public key is registered).
      }
    }
    final pair = await _x25519.newKeyPair();
    final seed = await pair.extractPrivateKeyBytes();
    await _storage.write(key: '$_prefix$deviceId', value: base64Encode(seed));
    return pair;
  }

  /// This device's public key (base64), created on first use.
  Future<String> publicKey(String deviceId) async {
    final pair = await _keyPair(deviceId);
    return base64Encode((await pair.extractPublicKey()).bytes);
  }

  static List<int> _contentAad(String linkId, String opId) =>
      utf8.encode('fyona-peer-v1|$linkId|$opId');

  static Future<SecretKey> _kek(
    SecretKey shared,
    List<int> ephemeral,
    List<int> recipient,
    String deviceId,
    String linkId,
    String opId,
  ) async {
    final bytes = await shared.extractBytes();
    if (bytes.every((b) => b == 0)) {
      throw const FormatException('weak key');
    }
    return _hkdf.deriveKey(
      secretKey: shared,
      nonce: [...ephemeral, ...recipient],
      info: utf8.encode('fyona-peer-wrap-v1|$deviceId|$linkId|$opId'),
    );
  }

  /// Seals [plain] for the devices in [recipients] (device id → base64
  /// X25519 public key).
  static Future<Map<String, Object?>> seal(
    List<int> plain, {
    required Map<String, String> recipients,
    required String linkId,
    required String opId,
  }) async {
    if (recipients.isEmpty) throw ArgumentError('no recipients');
    final cek = await _aead.newSecretKey();
    final cekBytes = await cek.extractBytes();
    final nonce = _aead.newNonce();
    final body = await _aead.encrypt(
      plain,
      secretKey: cek,
      nonce: nonce,
      aad: _contentAad(linkId, opId),
    );
    final keys = <String, Object?>{};
    for (final entry in recipients.entries) {
      final recipient = base64Decode(entry.value);
      if (recipient.length != 32) throw const FormatException('bad key');
      final ephemeral = await _x25519.newKeyPair();
      final ephemeralPublic = (await ephemeral.extractPublicKey()).bytes;
      final shared = await _x25519.sharedSecretKey(
        keyPair: ephemeral,
        remotePublicKey: SimplePublicKey(recipient, type: KeyPairType.x25519),
      );
      final kek = await _kek(shared, ephemeralPublic, recipient, entry.key, linkId, opId);
      final wrapNonce = _aead.newNonce();
      final wrapped = await _aead.encrypt(cekBytes, secretKey: kek, nonce: wrapNonce);
      keys[entry.key] = {
        'e': base64Encode(ephemeralPublic),
        'n': base64Encode(wrapNonce),
        'w': base64Encode([...wrapped.cipherText, ...wrapped.mac.bytes]),
      };
    }
    return {
      'v': 1,
      'alg': alg,
      'n': base64Encode(nonce),
      'c': base64Encode([...body.cipherText, ...body.mac.bytes]),
      'k': keys,
    };
  }

  /// Whether a relayed payload is a sealed envelope.
  static bool isSealed(Object? payload) =>
      payload is Map && payload['v'] == 1 && payload['alg'] == alg && payload['k'] is Map;

  /// Opens an envelope sealed for [deviceId]; throws if it was not sealed for
  /// this device or was altered anywhere (link, operation, keys, content).
  Future<List<int>> open(
    Map envelope, {
    required String deviceId,
    required String linkId,
    required String opId,
  }) async {
    final wrap = (envelope['k'] as Map)[deviceId];
    if (wrap is! Map) throw const FormatException('not for this device');
    final pair = await _keyPair(deviceId);
    final own = (await pair.extractPublicKey()).bytes;
    final ephemeral = base64Decode('${wrap['e']}');
    final shared = await _x25519.sharedSecretKey(
      keyPair: pair,
      remotePublicKey: SimplePublicKey(ephemeral, type: KeyPairType.x25519),
    );
    final kek = await _kek(shared, ephemeral, own, deviceId, linkId, opId);
    final cek = await _aead.decrypt(
      _box(base64Decode('${wrap['w']}'), base64Decode('${wrap['n']}')),
      secretKey: kek,
    );
    return _aead.decrypt(
      _box(base64Decode('${envelope['c']}'), base64Decode('${envelope['n']}')),
      secretKey: SecretKey(cek),
      aad: _contentAad(linkId, opId),
    );
  }

  static SecretBox _box(List<int> sealed, List<int> nonce) {
    if (sealed.length < 16) throw const FormatException('short');
    return SecretBox(
      sealed.sublist(0, sealed.length - 16),
      nonce: nonce,
      mac: Mac(sealed.sublist(sealed.length - 16)),
    );
  }
}
