import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:pointycastle/export.dart';
import 'package:uuid/uuid.dart';

import '../network/api_interceptors.dart' show DeviceIdentity;
import 'device_identity.dart';

/// Device identity for the computer edition (Windows; Linux/macOS builds used
/// for checks). Phones keep their hardware keys (Android Keystore / Secure
/// Enclave) over the native channel, which computers do not have.
///
/// Same contract as the phones: an ECDSA P-256 key pair, a base64
/// SubjectPublicKeyInfo DER public key, base64 DER signatures (SHA-256) over
/// the proof string, and a random device id that changes with the key. The
/// private key lives in the operating system's protected store
/// (flutter_secure_storage → Windows Credential Manager / DPAPI).
class DesktopDeviceKeyIdentity extends DeviceKeyIdentity {
  DesktopDeviceKeyIdentity({FlutterSecureStorage? storage, Random? random})
      : _storage = storage ?? const FlutterSecureStorage(),
        _random = random ?? Random.secure();

  static const keyStorageKey = 'fyona_desktop_device_key_p256_v1';

  final FlutterSecureStorage _storage;
  final Random _random;
  final ECDomainParameters _curve = ECCurve_secp256r1();
  Future<String>? _id;
  ECPrivateKey? _private;
  ECPublicKey? _public;

  @override
  Future<String> deviceId() => _id ??= _resolve().catchError((Object e) {
        _id = null;
        throw e;
      });

  Future<String> _resolve() async {
    var created = false;
    final stored = await _storage.read(key: keyStorageKey);
    final d = stored == null || stored.isEmpty ? null : BigInt.tryParse(stored, radix: 16);
    if (d != null && d > BigInt.zero && d < _curve.n) {
      _setKey(d);
    } else {
      _setKey(_newScalar());
      await _storage.write(key: keyStorageKey, value: _private!.d!.toRadixString(16));
      created = true;
    }
    var id = await _storage.read(key: NativeDeviceKeyIdentity.storageKey);
    // A new key pair is a new device for the server (as on the phones).
    if (created || id == null || id.isEmpty) {
      id = const Uuid().v4();
      await _storage.write(key: NativeDeviceKeyIdentity.storageKey, value: id);
    }
    DeviceKeyIdentity.cachedDeviceId = id;
    return id;
  }

  BigInt _newScalar() {
    while (true) {
      final bytes = Uint8List.fromList(List<int>.generate(32, (_) => _random.nextInt(256)));
      final d = _toBigInt(bytes);
      if (d > BigInt.zero && d < _curve.n) return d;
    }
  }

  void _setKey(BigInt d) {
    _private = ECPrivateKey(d, _curve);
    _public = ECPublicKey(_curve.G * d, _curve);
  }

  /// DER prefix of a P-256 SubjectPublicKeyInfo (id-ecPublicKey, prime256v1).
  static final _spkiPrefix = Uint8List.fromList(const [
    0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, //
    0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
  ]);

  @override
  Future<String> publicKey() async {
    await deviceId();
    final point = _public!.Q!.getEncoded(false); // 0x04 || X || Y
    return base64.encode([..._spkiPrefix, ...point]);
  }

  @override
  Future<String> sign(String message) async {
    await deviceId();
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64)) // RFC 6979
      ..init(true, PrivateKeyParameter<ECPrivateKey>(_private!));
    final sig = signer.generateSignature(Uint8List.fromList(utf8.encode(message))) as ECSignature;
    final s = sig.s > (_curve.n >> 1) ? _curve.n - sig.s : sig.s; // low-S
    return base64.encode(derSignature(sig.r, s));
  }

  @override
  Future<DeviceHardwareInfo> deviceInfo() async {
    var host = '';
    try {
      host = Platform.localHostname;
    } catch (_) {}
    final os = Platform.operatingSystem;
    final label = switch (os) {
      'windows' => 'Windows PC',
      'macos' => 'Mac',
      _ => 'Linux PC',
    };
    var version = '';
    try {
      version = Platform.operatingSystemVersion;
    } catch (_) {}
    return DeviceHardwareInfo(
      name: host.isEmpty ? (DeviceIdentity.name.isEmpty ? label : DeviceIdentity.name) : host,
      model: label,
      os: os,
      // The server keeps "os version" in 50 characters (user_sessions).
      osVersion: version.length > 30 ? version.substring(0, 30).trim() : version,
    );
  }

  /// ASN.1 DER `SEQUENCE { INTEGER r, INTEGER s }`.
  static Uint8List derSignature(BigInt r, BigInt s) {
    List<int> integer(BigInt v) {
      var bytes = _toBytes(v);
      if (bytes.isEmpty) bytes = [0];
      if (bytes.first & 0x80 != 0) bytes = [0, ...bytes];
      return [0x02, bytes.length, ...bytes];
    }

    final body = [...integer(r), ...integer(s)];
    return Uint8List.fromList([0x30, body.length, ...body]);
  }

  static List<int> _toBytes(BigInt v) {
    final out = <int>[];
    var x = v;
    while (x > BigInt.zero) {
      out.insert(0, (x & BigInt.from(0xff)).toInt());
      x = x >> 8;
    }
    return out;
  }

  static BigInt _toBigInt(List<int> bytes) {
    var r = BigInt.zero;
    for (final b in bytes) {
      r = (r << 8) | BigInt.from(b);
    }
    return r;
  }
}
