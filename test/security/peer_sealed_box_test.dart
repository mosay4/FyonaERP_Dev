// Security round 06-12: debt copies between a merchant and a linked customer
// are sealed end to end. These tests prove the copy opens only on the device
// it was sealed for, that any change (content, link, operation, key) is
// detected, and that the Dart format is the one the server tests use
// (backend/tests/support/peer_seal.py produced the vector).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/security/peer_sealed_box.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const link = '11111111-1111-4111-8111-111111111111';
  const op = '22222222-2222-4222-8222-222222222222';

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('opens only on the device it was sealed for; keys stay on the device', () async {
    final box = PeerSealedBox();
    final phone = await box.publicKey('phone');
    final tablet = await box.publicKey('tablet');
    expect(await box.publicKey('phone'), phone, reason: 'key is kept');
    final plain = utf8.encode('{"debts":[{"currency":"SAR","remaining_minor":2600}]}');
    final env = await PeerSealedBox.seal(plain,
        recipients: {'phone': phone, 'tablet': tablet}, linkId: link, opId: op);
    expect(PeerSealedBox.isSealed(env), isTrue);
    expect(jsonEncode(env), isNot(contains('SAR')), reason: 'ciphertext only');
    for (final d in ['phone', 'tablet']) {
      expect(await box.open(env, deviceId: d, linkId: link, opId: op), plain);
    }
    await expectLater(box.open(env, deviceId: 'stranger', linkId: link, opId: op),
        throwsA(isA<FormatException>()));
    // The private key is in secure storage, never in the envelope.
    final stored = await const FlutterSecureStorage().readAll();
    for (final seed in stored.values) {
      expect(jsonEncode(env), isNot(contains(seed)));
    }
  });

  test('any change is detected: other link, other operation, edited bytes, '
      'swapped key', () async {
    final box = PeerSealedBox();
    final pk = await box.publicKey('phone');
    final env = await PeerSealedBox.seal(utf8.encode('{"x":1}'),
        recipients: {'phone': pk}, linkId: link, opId: op);
    Future<void> refused(Future<Object?> f) => expectLater(f, throwsA(anything));
    await refused(box.open(env, deviceId: 'phone', linkId: op, opId: op));
    await refused(box.open(env, deviceId: 'phone', linkId: link, opId: link));
    final c = base64Decode(env['c'] as String)..[0] ^= 1;
    await refused(box.open({...env, 'c': base64Encode(c)},
        deviceId: 'phone', linkId: link, opId: op));
    final other = await PeerSealedBox.seal(utf8.encode('{"x":2}'),
        recipients: {'phone': pk}, linkId: link, opId: op);
    await refused(box.open({...env, 'k': other['k']},
        deviceId: 'phone', linkId: link, opId: op));
  });

  test('a readable copy is not mistaken for a sealed one', () {
    expect(PeerSealedBox.isSealed({'debts': []}), isFalse);
    expect(PeerSealedBox.isSealed({'v': 1, 'alg': 'none', 'k': {}}), isFalse);
  });

  test('opens the server reference implementation vector (same format)', () async {
    final v = jsonDecode(File('test/fixtures/peer_sealed_vector.json').readAsStringSync()) as Map;
    final device = v['device_id'] as String;
    FlutterSecureStorage.setMockInitialValues({'fyona_peer_x25519_v1_$device': v['device_seed'] as String});
    final box = PeerSealedBox();
    expect(await box.publicKey(device), v['public_key']);
    final plain = await box.open(v['envelope'] as Map,
        deviceId: device, linkId: v['link_id'] as String, opId: v['op_id'] as String);
    expect(utf8.decode(plain), v['plain']);
  });
}
