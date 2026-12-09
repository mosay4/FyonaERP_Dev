import 'package:fyona_flutter/core/background/background_sync_runner.dart';
import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/background/background_sync.dart';

/// Owner 08-12: the sync runtimes rest while the app is in the background,
/// except inside a background run (network back, app closed).
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(BackgroundSync.closeWindow);

  test('paused app: runtimes rest, a background run wakes them', () {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(BackgroundSync.mayRun, isTrue);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(BackgroundSync.mayRun, isFalse);
    var woken = 0;
    void listener() => woken++;
    BackgroundSync.wake.addListener(listener);
    BackgroundSync.openWindow(const Duration(minutes: 1));
    expect(woken, 1);
    expect(BackgroundSync.mayRun, isTrue);
    BackgroundSync.closeWindow();
    expect(BackgroundSync.mayRun, isFalse);
    BackgroundSync.wake.removeListener(listener);
  });

  test('scheduling before init is a no-op (tests, desktop)', () async {
    await BackgroundSync.request();
    await BackgroundSync.leavingApp();
  });

  group('owner 09-12: closed-app run', () {
    test('a beat left behind by an app that was just closed is not believed; '
        'a beat that moves is', () async {
      final dir = await Directory.systemTemp.createTemp('fyona-beat-');
      addTearDown(() => dir.delete(recursive: true));
      final f = File('${dir.path}/app_on_screen.beat');
      await f.writeAsString('1', flush: true);
      // Fresh, but nobody renews it: the app is gone.
      expect(
        await BackgroundSync.debugAdvances(
            f, const Duration(seconds: 30), const Duration(seconds: 3)),
        isFalse,
      );
      // A living app renews it while we watch.
      final beat = Timer.periodic(const Duration(milliseconds: 1100), (_) {
        f.writeAsStringSync('${DateTime.now().microsecondsSinceEpoch}', flush: true);
      });
      addTearDown(beat.cancel);
      expect(
        await BackgroundSync.debugAdvances(
            f, const Duration(seconds: 30), const Duration(seconds: 6)),
        isTrue,
      );
      beat.cancel();
      // No file, or an old one: nobody there.
      await f.delete();
      expect(
        await BackgroundSync.debugAdvances(
            f, const Duration(seconds: 30), const Duration(seconds: 1)),
        isFalse,
      );
    });

    Future<bool> run({
      required List<bool> remains,
      bool Function()? online,
      Duration budget = const Duration(minutes: 8),
      void Function()? onSession,
    }) {
      var clock = DateTime(2026, 12, 9, 12);
      var look = 0;
      return BackgroundSyncRunner.drain(
        online: online ?? () => true,
        remains: () async => remains[look < remains.length ? look++ : remains.length - 1],
        budget: budget,
        settle: const Duration(seconds: 20),
        keepSession: () async => onSession?.call(),
        now: () => clock,
        wait: (d) async => clock = clock.add(d),
      );
    }

    test('the run is not «done» while Business operations still wait', () async {
      // Waiting for the first five looks, then gone.
      expect(await run(remains: [true, true, true, true, true, false]), isFalse);
      // Still waiting when the time is up: work remains (a new job is asked).
      expect(
        await run(remains: [true], budget: const Duration(seconds: 60)),
        isTrue,
      );
    });

    test('one quiet look is not enough: a send that just started is seen', () async {
      expect(await run(remains: [false, true, true, false, false]), isFalse);
      var looks = 0;
      var clock = DateTime(2026, 12, 9, 12);
      final done = await BackgroundSyncRunner.drain(
        online: () => true,
        remains: () async => ++looks == 2, // quiet, busy, quiet, quiet
        budget: const Duration(minutes: 8),
        settle: const Duration(seconds: 20),
        now: () => clock,
        wait: (d) async => clock = clock.add(d),
      );
      expect(done, isFalse);
      expect(looks, 4);
    });

    test('no network after the grace time: work remains, nothing is dropped', () async {
      expect(await run(remains: [true], online: () => false), isTrue);
    });

    test('the sign-in key is looked after during a long run', () async {
      var renewals = 0;
      await run(
        remains: [true],
        budget: const Duration(minutes: 3),
        onSession: () => renewals++,
      );
      expect(renewals, greaterThanOrEqualTo(4));
    });

    test('an expired (or nearly expired) key is renewed, a fresh one is left alone', () {
      String token(DateTime exp) {
        String part(Map<String, Object?> m) =>
            base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
        return '${part({'alg': 'none'})}.'
            '${part({'exp': exp.millisecondsSinceEpoch ~/ 1000, 'type': 'access'})}.x';
      }
      final now = DateTime(2026, 12, 9, 12);
      expect(BackgroundSyncRunner.sessionNeedsRenewal(
          token(now.subtract(const Duration(hours: 3))), now), isTrue);
      expect(BackgroundSyncRunner.sessionNeedsRenewal(
          token(now.add(const Duration(seconds: 20))), now), isTrue);
      expect(BackgroundSyncRunner.sessionNeedsRenewal(
          token(now.add(const Duration(minutes: 40))), now), isFalse);
      expect(BackgroundSyncRunner.sessionNeedsRenewal('not-a-token', now), isFalse);
    });

    test('every runtime answers for its own waiting work', () async {
      var business = true;
      final stopA = BackgroundSync.trackWork(() async => business);
      final stopB = BackgroundSync.trackWork(() async => throw StateError('closed'));
      expect(await BackgroundSync.workRemains(), isTrue);
      business = false;
      expect(await BackgroundSync.workRemains(), isFalse);
      business = true;
      stopA();
      expect(await BackgroundSync.workRemains(), isFalse);
      stopB();
    });
  });
}
