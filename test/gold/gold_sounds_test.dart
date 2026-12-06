// Gold in-app sounds are synthesised on the device (nothing in the APK).
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/gold/presentation/gold_sounds.dart';

void main() {
  test('every sound is a valid, distinct, non-clipping 16-bit WAV', () {
    final seen = <int>{};
    for (final n in GoldSounds.names) {
      final w = GoldSounds.wav(n);
      final h = ByteData.sublistView(w, 0, 44);
      expect(String.fromCharCodes(w.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(w.sublist(8, 12)), 'WAVE');
      expect(h.getUint32(24, Endian.little), GoldSounds.rate);
      expect(h.getUint32(40, Endian.little), w.length - 44);
      final pcm = ByteData.sublistView(w, 44);
      var peak = 0;
      for (var i = 0; i < pcm.lengthInBytes; i += 2) {
        peak = peak > pcm.getInt16(i, Endian.little).abs() ? peak : pcm.getInt16(i, Endian.little).abs();
      }
      expect(peak, inInclusiveRange(25000, 32767), reason: n);
      expect(seen.add(Object.hashAll(w.sublist(44, 4044))), isTrue, reason: '$n differs');
    }
  });
}
