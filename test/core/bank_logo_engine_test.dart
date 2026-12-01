import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/bank_logos/bank_logo_engine.dart';
import 'package:fyona_flutter/core/bank_logos/bank_matcher.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

/// FYONA Bank Logo Engine (owner, 01-12): the right logo, fast, offline —
/// or none. What the user chose is never replaced.
Uint8List _png([int seed = 1]) {
  final im = img.Image(width: 192, height: 192);
  img.fill(im, color: img.ColorRgb8(255, 255, 255));
  img.fillRect(im, x1: 40, y1: 40, x2: 150, y2: 150, color: img.ColorRgb8(150, seed * 20 % 255, 40));
  return Uint8List.fromList(img.encodePng(im));
}

class FakeRemote implements BankLogoRemote {
  final Map<String, Uint8List?> logos = {};
  Map<String, dynamic> lookupResult = const {'institution': null, 'confidence': 0.0, 'candidates': []};
  bool offline = false;
  final List<String> calls = [];

  @override
  Future<Uint8List?> logo(String institutionId) async {
    calls.add('logo:$institutionId');
    if (offline) throw const SocketException('offline');
    return logos[institutionId];
  }

  @override
  Future<Map<String, dynamic>> lookup(String query, {String? country, bool discover = true}) async {
    calls.add('lookup:$query');
    if (offline) throw const SocketException('offline');
    return lookupResult;
  }
}

void main() {
  late Directory tmp;
  late FakeRemote remote;
  late BankLogoEngine engine;
  const scope = 'p:user-1';

  Future<BankLogoEngine> fresh() async {
    final e = BankLogoEngine(
      remote: remote,
      filesRoot: () async => Directory('${tmp.path}/logos'),
      loadAsset: (p) => File(p).readAsString(),
    );
    await e.load();
    return e;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('fyona-banklogo-');
    remote = FakeRemote();
    engine = await fresh();
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('matching (local, instant)', () {
    final cases = {
      'الكريمي': 'ye-al-kuraimi-islamic-microfinance-bank',
      'بنك الكريمى': 'ye-al-kuraimi-islamic-microfinance-bank',
      'مصرف الراجحي': 'sa-al-rajhi-bank',
      'Al Rajhi Bnak': 'sa-al-rajhi-bank',
      'YKB': 'ye-yemen-kuwait-bank',
      'جوالي': 'ye-jawali',
      'Western Unoin': 'global-western-union',
      'ويسترن يونيون': 'global-western-union',
      'بنك التضامن': 'ye-tadhamon-bank',
    };
    cases.forEach((typed, id) {
      test('«$typed» → $id', () {
        final m = engine.matchLocal(typed);
        expect(m.institution?.id, id, reason: '${m.candidates.map((c) => '${c.$1.id}:${c.$2}')}');
      });
    });

    for (final typed in ['كاش', 'Cash', 'محفظتي', 'الصندوق', 'بنك', 'البنك الأهلي', 'الوطني', 'xyz']) {
      test('doubt or a generic name → no institution: «$typed»', () {
        expect(engine.matchLocal(typed).institution, isNull);
      });
    }

    test('the country breaks a tie between namesakes', () {
      expect(engine.matchLocal('البنك الأهلي اليمني', countries: {'YE'}).institution?.id,
          'ye-national-bank-of-yemen');
      expect(engine.matchLocal('البنك الأهلي المصري', countries: {'YE'}).institution?.id,
          'eg-national-bank-of-egypt');
    });

    test('matcher agrees with itself on Arabic variants', () {
      expect(BankMatcher.norm('بنك الإنماء'), BankMatcher.norm('بنك الانماء'));
      expect(BankMatcher.norm('الكريمى'), BankMatcher.norm('الكريمي'));
      expect(BankMatcher.norm('مصرف ٣٦٠'), 'مصرف 360');
    });
  });

  group('automatic logo', () {
    test('screens never wait on the network: ensure() is local only', () async {
      remote.logos['sa-al-rajhi-bank'] = _png();
      engine.ensure(scope, 'مصرف الراجحي');
      engine.ensure(scope, 'Bank Nizwa');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(remote.calls, isEmpty);
      // The background (online) does the rest.
      await engine.drainRemote();
      expect(remote.calls, contains('logo:sa-al-rajhi-bank'));
      expect(remote.calls, contains('lookup:Bank Nizwa'));
      expect(engine.imageOf(scope, 'مصرف الراجحي'), isNotNull);
    });

    test('a new bank gets its verified logo; the second time is offline', () async {
      remote.logos['sa-al-rajhi-bank'] = _png();
      await engine.ensureNow(scope, 'مصرف الراجحي');
      final image = engine.imageOf(scope, 'مصرف الراجحي');
      expect(image?.file?.existsSync(), isTrue);
      // A new engine (app restart), the server gone: still there.
      remote.offline = true;
      final again = await fresh();
      expect(again.imageOf(scope, 'مصرف الراجحي')?.file?.existsSync(), isTrue);
    });

    test('a built-in logo needs no network at all', () async {
      remote.offline = true;
      await engine.ensureNow(scope, 'الكريمي');
      expect(engine.imageOf(scope, 'الكريمي')?.asset, 'assets/images/banks/kuraimi.jpg');
      expect(remote.calls, isEmpty);
    });

    test('no verified logo → default icon, not asked again for a week', () async {
      remote.logos['sa-riyad-bank'] = null;
      await engine.ensureNow(scope, 'بنك الرياض');
      expect(engine.imageOf(scope, 'بنك الرياض'), isNull);
      final before = remote.calls.length;
      await engine.ensureNow(scope, 'بنك الرياض');
      expect(remote.calls.length, before);
    });

    test('offline: nothing remembered wrongly, it comes when online', () async {
      remote.offline = true;
      await engine.ensureNow(scope, 'مصرف الراجحي');
      expect(engine.imageOf(scope, 'مصرف الراجحي'), isNull);
      remote.offline = false;
      remote.logos['sa-al-rajhi-bank'] = _png();
      await engine.ensureNow(scope, 'مصرف الراجحي');
      expect(engine.imageOf(scope, 'مصرف الراجحي'), isNotNull);
    });

    test('a logo is refreshed after a month; the old one stays meanwhile', () async {
      var now = DateTime(2026, 12, 1);
      final e = BankLogoEngine(
        remote: remote,
        filesRoot: () async => Directory('${tmp.path}/clock'),
        loadAsset: (p) => File(p).readAsString(),
        clock: () => now,
      );
      await e.load();
      remote.logos['sa-al-rajhi-bank'] = _png(1);
      await e.ensureNow(scope, 'مصرف الراجحي');
      final first = e.imageOf(scope, 'مصرف الراجحي')!.file!.path;
      remote.calls.clear();
      await e.ensureNow(scope, 'مصرف الراجحي');
      expect(remote.calls, isEmpty);
      now = now.add(const Duration(days: 31));
      remote.logos['sa-al-rajhi-bank'] = null; // nothing new: keep the old
      await e.ensureNow(scope, 'مصرف الراجحي');
      expect(remote.calls, ['logo:sa-al-rajhi-bank']);
      expect(e.imageOf(scope, 'مصرف الراجحي')!.file!.path, first);
      now = now.add(const Duration(days: 31));
      remote.logos['sa-al-rajhi-bank'] = _png(9);
      await e.ensureNow(scope, 'مصرف الراجحي');
      expect(e.imageOf(scope, 'مصرف الراجحي')!.file!.path, isNot(first));
    });

    test('the cash account never gets a wallet logo', () async {
      await engine.ensureNow(scope, 'كاش');
      expect(engine.appearanceOf(scope, 'كاش'), isNull);
      expect(remote.calls, isEmpty);
    });

    test('an unknown name asks the server once; a verified answer enriches the directory', () async {
      remote.lookupResult = {
        'institution': {'id': 'x-abc', 'country': 'OM', 'type': 'bank', 'en': 'Bank Nizwa', 'ar': '', 'aliases': []},
        'confidence': 1.0,
        'candidates': [],
      };
      remote.logos['x-abc'] = _png(3);
      await engine.ensureNow(scope, 'Bank Nizwa');
      expect(engine.imageOf(scope, 'Bank Nizwa'), isNotNull);
      // Next time it is local.
      expect(engine.matchLocal('Bank Nizwa').institution?.id, 'x-abc');
    });

    test('a weak server answer is refused', () async {
      remote.lookupResult = {
        'institution': {'id': 'x-weak', 'en': 'Something'},
        'confidence': 0.6,
        'candidates': [],
      };
      await engine.ensureNow(scope, 'Somthing Bank Ltd');
      expect(engine.appearanceOf(scope, 'Somthing Bank Ltd'), isNull);
    });

    test('many banks at once: one request per institution', () async {
      remote.logos['sa-al-rajhi-bank'] = _png();
      await Future.wait([
        engine.ensureNow(scope, 'مصرف الراجحي'),
        engine.ensureNow('p:user-2', 'الراجحي'),
        engine.ensureNow('p:user-3', 'Al Rajhi Bank'),
      ]);
      expect(remote.calls.where((c) => c == 'logo:sa-al-rajhi-bank').length, 1);
    });
  });

  group('the user decides', () {
    test('a picture from the device wins and is never replaced', () async {
      remote.logos['sa-al-rajhi-bank'] = _png();
      await engine.setPicture(scope, 'مصرف الراجحي', _png(7));
      await engine.ensureNow(scope, 'مصرف الراجحي');
      final a = engine.appearanceOf(scope, 'مصرف الراجحي')!;
      expect(a.isCustom, isTrue);
      expect(remote.calls.where((c) => c.startsWith('logo:')), isEmpty);
    });

    test('remove the picture → original icon, and it stays so', () async {
      remote.logos['sa-al-rajhi-bank'] = _png();
      await engine.ensureNow(scope, 'مصرف الراجحي');
      expect(engine.imageOf(scope, 'مصرف الراجحي'), isNotNull);
      await engine.removePicture(scope, 'مصرف الراجحي');
      expect(engine.imageOf(scope, 'مصرف الراجحي'), isNull);
      await engine.ensureNow(scope, 'مصرف الراجحي');
      expect(engine.imageOf(scope, 'مصرف الراجحي'), isNull);
      expect(engine.appearanceOf(scope, 'مصرف الراجحي')!.isNone, isTrue);
    });

    test('pick an institution by hand', () async {
      remote.logos['ye-tadhamon-bank'] = _png(4);
      final inst = engine.institution('ye-tadhamon-bank')!;
      expect(await engine.setInstitution(scope, 'حسابي في البنك', inst), isTrue);
      expect(engine.imageOf(scope, 'حسابي في البنك'), isNotNull);
      expect(engine.appearanceOf(scope, 'حسابي في البنك')!.manual, isTrue);
    });

    test('picking an institution with no logo changes nothing and says so (owner, 01-12)',
        () async {
      remote.logos['ye-floosak'] = null;
      final inst = engine.institution('ye-floosak')!;
      expect(await engine.setInstitution(scope, 'فلوسك', inst), isFalse);
      expect(engine.appearanceOf(scope, 'فلوسك'), isNull);
      // An earlier «no logo» never blocks what the user asks: asked again.
      remote.calls.clear();
      remote.logos['ye-floosak'] = _png(2);
      expect(await engine.setInstitution(scope, 'فلوسك', inst), isTrue);
      expect(remote.calls, ['logo:ye-floosak']);
      expect(engine.imageOf(scope, 'فلوسك'), isNotNull);
    });

    test('rename: the look follows the bank', () async {
      await engine.setPicture(scope, 'بنكي', _png(5));
      await engine.rename(scope, 'بنكي', 'بنكي الجديد');
      expect(engine.imageOf(scope, 'بنكي'), isNull);
      expect(engine.imageOf(scope, 'بنكي الجديد'), isNotNull);
    });

    test('scopes are isolated (user / branch)', () async {
      await engine.setPicture('b:org:branch-1', 'بنك س', _png(6));
      expect(engine.imageOf('b:org:branch-2', 'بنك س'), isNull);
      expect(engine.imageOf('b:org:branch-1', 'بنك س'), isNotNull);
    });

    test('a too-small or broken picture is refused', () async {
      expect(squarePicture(Uint8List.fromList([1, 2, 3])), isNull);
      final big = img.Image(width: 1200, height: 800);
      img.fill(big, color: img.ColorRgb8(10, 120, 200));
      final out = img.decodeImage(squarePicture(Uint8List.fromList(img.encodeJpg(big)))!)!;
      expect(out.width, 256);
      expect(out.height, 256);
    });
  });

  group('between devices (business relay)', () {
    test('this device reports its change; another device applies the newest', () async {
      final sent = <(String, String, BankAppearance, Uint8List?)>[];
      engine.onLocalChange = (s, n, a, p) => sent.add((s, n, a, p));
      await engine.setPicture('b:org:br', 'بنك س', _png(8));
      expect(sent.single.$3.isCustom, isTrue);
      expect(sent.single.$4, isNotNull);

      SharedPreferences.setMockInitialValues({});
      final other = BankLogoEngine(
        remote: remote,
        filesRoot: () async => Directory('${tmp.path}/other'),
        loadAsset: (p) => File(p).readAsString(),
      );
      await other.load();
      expect(await other.applyRemote('b:org:br', 'بنك س', sent.single.$3, picture: sent.single.$4),
          isTrue);
      expect(other.imageOf('b:org:br', 'بنك س')?.file?.existsSync(), isTrue);
      // An older change never overwrites a newer one.
      final old = BankAppearance(mode: 'none', at: sent.single.$3.at - 1000);
      expect(await other.applyRemote('b:org:br', 'بنك س', old), isFalse);
      expect(other.imageOf('b:org:br', 'بنك س'), isNotNull);
    });
  });
}
