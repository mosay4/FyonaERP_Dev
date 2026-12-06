import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

/// The Gold Wallet's in-app sounds, synthesised on the device (bell-like
/// partials with a soft attack and exponential decay — the same recipe as
/// tools/gold/make_sounds.py) and cached as small WAV files: nothing ships
/// in the APK. Notification sounds (played by the OS) stay as raw files.
abstract final class GoldSounds {
  static const rate = 22050;
  static const names = ['up', 'down', 'opportunity', 'alert', 'open'];

  static const _c5 = 523.25, _e5 = 659.25, _g5 = 783.99, _c6 = 1046.5, _e6 = 1318.5, _g6 = 1568.0;
  static const _a5 = 880.0, _d6 = 1174.7;

  static void _bell(Float64List buf, double freq, double start, double dur, [double amp = .5]) {
    final n0 = (start * rate).round(), n = (dur * rate).round();
    for (var i = 0; i < n && n0 + i < buf.length; i++) {
      final t = i / rate;
      final env = math.min(1.0, t / .006) * math.exp(-t * 4.2 / dur);
      final v = math.sin(2 * math.pi * freq * t) +
          .42 * math.sin(2 * math.pi * freq * 2.76 * t) * math.exp(-t * 6) +
          .18 * math.sin(2 * math.pi * freq * 5.4 * t) * math.exp(-t * 9);
      buf[n0 + i] += amp * env * v;
    }
  }

  static void _shimmer(Float64List buf, double start, double dur, [double amp = .12]) {
    final n0 = (start * rate).round(), n = (dur * rate).round();
    final rnd = math.Random(11);
    final freqs = [for (var k = 0; k < 6; k++) 2400 + rnd.nextDouble() * 2600];
    for (var i = 0; i < n && n0 + i < buf.length; i++) {
      final t = i / rate;
      final env = math.pow(math.sin(math.pi * math.min(1, t / dur)), 2).toDouble();
      var v = 0.0;
      for (final f in freqs) {
        v += math.sin(2 * math.pi * f * t + f);
      }
      buf[n0 + i] += amp * env * v / freqs.length;
    }
  }

  /// 16-bit mono PCM WAV of the sound [name].
  static Uint8List wav(String name) {
    final (length, build) = switch (name) {
      'up' => (1.3, (Float64List b) {
          _bell(b, _c6, 0, 1.0);
          _bell(b, _e6, .09, 1.0);
          _bell(b, _g6, .18, 1.1);
          _shimmer(b, .15, .6);
        }),
      'down' => (1.5, (Float64List b) {
          _bell(b, _g5, 0, 1.1, .45);
          _bell(b, _e5, .14, 1.1, .45);
          _bell(b, _c5, .28, 1.2, .4);
        }),
      'opportunity' => (1.4, (Float64List b) {
          _bell(b, _a5, 0, .9);
          _bell(b, _d6, .12, .9);
          _bell(b, _a5 * 2, .36, 1.0, .35);
          _shimmer(b, 0, .9, .16);
        }),
      'open' => (1.1, (Float64List b) {
          _shimmer(b, 0, .8, .2);
          _bell(b, _e6, .18, .9, .3);
          _bell(b, _g6, .3, .9, .25);
        }),
      _ => (1.2, (Float64List b) {
          _bell(b, _c5 / 2 * 1.5, 0, .7, .55);
          _bell(b, _c5 / 2 * 1.5, .32, .8, .5);
        }),
    };
    final buf = Float64List((length * rate).round());
    build(buf);
    var peak = 1e-9;
    for (final v in buf) {
      peak = math.max(peak, v.abs());
    }
    final gain = .89 / peak;
    final fade = (.03 * rate).round();
    final pcm = ByteData(buf.length * 2);
    for (var i = 0; i < buf.length; i++) {
      var v = buf[i] * gain;
      final fromEnd = buf.length - 1 - i;
      if (fromEnd < fade) v *= fromEnd / fade;
      pcm.setInt16(i * 2, (v.clamp(-1.0, 1.0) * 32767).round(), Endian.little);
    }
    final dataLen = buf.length * 2;
    final h = ByteData(44)
      ..setUint32(0, 0x52494646) // RIFF
      ..setUint32(4, 36 + dataLen, Endian.little)
      ..setUint32(8, 0x57415645) // WAVE
      ..setUint32(12, 0x666d7420) // fmt
      ..setUint32(16, 16, Endian.little)
      ..setUint16(20, 1, Endian.little)
      ..setUint16(22, 1, Endian.little)
      ..setUint32(24, rate, Endian.little)
      ..setUint32(28, rate * 2, Endian.little)
      ..setUint16(32, 2, Endian.little)
      ..setUint16(34, 16, Endian.little)
      ..setUint32(36, 0x64617461) // data
      ..setUint32(40, dataLen, Endian.little);
    return Uint8List.fromList([...h.buffer.asUint8List(), ...pcm.buffer.asUint8List()]);
  }

  static final _files = <String, String>{};

  /// A cached file for [name] (created once per install).
  static Future<String> file(String name) async {
    final known = _files[name];
    if (known != null) return known;
    final dir = Directory('${(await getApplicationSupportDirectory()).path}/gold_sounds_v1');
    await dir.create(recursive: true);
    final f = File('${dir.path}/$name.wav');
    if (!await f.exists() || await f.length() < 1000) await f.writeAsBytes(wav(name), flush: true);
    return _files[name] = f.path;
  }
}
