// Computer edition sign-in: computers have no hardware key channel, so they
// sign the same ECDSA P-256 proof in Dart (key kept in the OS secure store).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/security/desktop_device_identity.dart';
import 'package:fyona_flutter/core/security/device_identity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('the key and the device id survive a restart', () async {
    final a = DesktopDeviceKeyIdentity();
    final id = await a.deviceId();
    final pk = await a.publicKey();
    final b = DesktopDeviceKeyIdentity();
    expect(await b.deviceId(), id);
    expect(await b.publicKey(), pk);
    expect(DeviceKeyIdentity.cachedDeviceId, id);
  });

  test(
    'public key is a P-256 SubjectPublicKeyInfo, signature is DER',
    () async {
      final k = DesktopDeviceKeyIdentity();
      final der = base64.decode(await k.publicKey());
      expect(der.length, 91);
      expect(der.sublist(0, 2), [0x30, 0x59]);
      expect(der[26], 0x04); // uncompressed point
      final sig = base64.decode(
        await k.signProof(nonce: 'n1', purpose: 'login'),
      );
      expect(sig.first, 0x30);
      expect(sig[1], sig.length - 2);
      final out = Platform.environment['FYONA_DESKTOP_PROOF_OUT'];
      if (out != null) {
        File(out).writeAsStringSync(
          jsonEncode({
            'pk': await k.publicKey(),
            'id': await k.deviceId(),
            'sig': base64.encode(sig),
          }),
        );
      }
    },
  );

  test('computer descriptor names the operating system', () async {
    final d = await DesktopDeviceKeyIdentity().descriptor();
    expect(d.os, Platform.operatingSystem);
    expect(d.model, isNotEmpty);
    expect('${d.os} ${d.osVersion}'.length, lessThanOrEqualTo(50));
  });

  test('der integers keep a leading zero for high bits', () {
    final der = DesktopDeviceKeyIdentity.derSignature(
      BigInt.from(0x80),
      BigInt.one,
    );
    expect(der, [0x30, 7, 0x02, 2, 0x00, 0x80, 0x02, 1, 0x01]);
  });
}
