import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:workmanager/workmanager.dart';

/// Owner 08-12 (WhatsApp-like): what waits on the phone — chat written
/// offline (text, pictures, videos, invoices), Business operations, shared
/// debts, employee work — leaves as soon as the internet is back, even with
/// the app closed.
///
/// * Android: a WorkManager job with the «network connected» constraint. The
///   system starts it the moment a network is available, app closed or not.
/// * iPhone: Apple gives no such trigger to a closed app. iOS runs the
///   background refresh / processing task when IT chooses (minutes to hours),
///   and a short window right after the app goes to the background.
///
/// The app's own sync runtimes stop while the app is paused (battery); a
/// background run opens a [window] in which they work again, and [wake]
/// pokes all of them at once.
abstract final class BackgroundSync {
  static const task = 'fyona.sync';
  static const iosRefresh = 'fyona.sync.refresh';
  static const iosProcessing = 'fyona.sync.processing';
  static const _androidWhenOnline = 'fyona-sync-when-online';
  static const _androidPeriodic = 'fyona-sync-periodic';

  /// True in the isolate that runs the app's screens (set by main()).
  static bool appIsolate = false;
  static bool _ready = false;
  static DateTime? _windowUntil;

  /// Poked when a background run starts: every runtime ticks at once.
  static final ValueNotifier<int> wake = ValueNotifier<int>(0);

  static bool get windowOpen {
    final until = _windowUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  /// The sync runtimes may work: the app is on screen, or a background run
  /// is in progress.
  static bool get mayRun =>
      WidgetsBinding.instance.lifecycleState != AppLifecycleState.paused ||
      windowOpen;

  static void openWindow(Duration length) {
    _windowUntil = DateTime.now().add(length);
    wake.value++;
  }

  static void closeWindow() => _windowUntil = null;

  // ── What still waits on this phone ───────────────────────────────────────
  // Owner 09-12: a closed-app run ended as «done» while Business operations
  // were still on the phone — it only looked at the chat queue. Every sync
  // runtime now says for itself whether something of its own still waits.

  static final Map<Object, Future<bool> Function()> _work = {};

  /// Registers a «does something still wait?» answer; call the returned
  /// function when the runtime stops.
  static void Function() trackWork(Future<bool> Function() waiting) {
    final key = Object();
    _work[key] = waiting;
    return () => _work.remove(key);
  }

  static Future<bool> workRemains() async {
    for (final waiting in _work.values.toList()) {
      try {
        if (await waiting()) return true;
      } catch (_) {
        // A runtime that cannot answer does not hold the run open.
      }
    }
    return false;
  }

  static DateTime? _asked;

  /// Something was just saved on this phone: make sure the «when online»
  /// job exists (at most once every few seconds). Without it a phone whose
  /// app was killed while offline had nothing waiting for the network.
  static void requestSoon() {
    final last = _asked;
    final now = DateTime.now();
    if (last != null && now.difference(last) < const Duration(seconds: 5)) return;
    _asked = now;
    unawaited(request());
  }

  static Future<void> init(Function dispatcher) async {
    if (kIsWeb || !(Platform.isAndroid || Platform.isIOS)) return;
    try {
      await Workmanager().initialize(dispatcher);
      _ready = true;
    } catch (_) {
      return;
    }
    try {
      if (Platform.isIOS) {
        await Workmanager().registerPeriodicTask(
          iosRefresh,
          iosRefresh,
          frequency: const Duration(minutes: 15),
          constraints: Constraints(networkType: NetworkType.connected),
        );
      } else {
        await Workmanager().registerPeriodicTask(
          _androidPeriodic,
          task,
          frequency: const Duration(minutes: 15),
          constraints: Constraints(networkType: NetworkType.connected),
          existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
        );
      }
    } catch (_) {}
  }

  /// Owner 09-12: a push arrived with the app closed (a message, a debt, or
  /// the silent «sync now» the relay sends when another phone recorded
  /// something for this account). Android starts the sync run at once — the
  /// waiting changes are on the phone before the app is opened.
  /// Called from the push's own background engine.
  static Future<void> requestFromPush(Function dispatcher) async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      // Only (re)records the entry point; the app registered it before.
      await Workmanager().initialize(dispatcher);
      _ready = true;
    } catch (_) {}
    await request(fresh: true);
  }

  /// Work remains after a background run (Android): a new job of its own,
  /// so the wait never grows with the number of tries.
  static Future<void> again() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await Workmanager().registerOneOffTask(
        'fyona-sync-again',
        task,
        initialDelay: const Duration(seconds: 20),
        constraints: Constraints(networkType: NetworkType.connected),
        existingWorkPolicy: ExistingWorkPolicy.replace,
      );
    } catch (_) {}
  }

  /// A background run is working right now (its beat is fresh).
  static Future<bool> runAlive() async {
    try {
      final f = await _runFile();
      if (!await f.exists()) return false;
      return DateTime.now().difference((await f.stat()).modified) <
          const Duration(seconds: 25);
    } catch (_) {
      return false;
    }
  }

  /// Something is waiting on this phone: send it the moment a network is
  /// available, whether the app is open, in the background or closed.
  ///
  /// [fresh] (the app is leaving the screen, or a push arrived): start a new
  /// job instead of keeping the old one. A kept job that had been asked to
  /// «try again» several times waits longer after every try (30 s, 60 s,
  /// 90 s … up to hours) — the phone was online and nothing left until the
  /// app was opened (owner 09-12). A run in progress is never replaced.
  static Future<void> request({bool fresh = false}) async {
    // A background engine exists only because the app initialised the
    // work manager earlier: it may ask too.
    if (kIsWeb || !(Platform.isAndroid || Platform.isIOS)) return;
    if (!_ready && appIsolate) return;
    try {
      if (Platform.isIOS) {
        await Workmanager().registerProcessingTask(
          iosProcessing,
          iosProcessing,
          constraints: Constraints(networkType: NetworkType.connected),
        );
      } else {
        await Workmanager().registerOneOffTask(
          _androidWhenOnline,
          task,
          constraints: Constraints(networkType: NetworkType.connected),
          // A run already waiting for the network stays; a run in progress
          // asks for another one itself if work remains (see the runner).
          existingWorkPolicy: fresh && !await runAlive()
              ? ExistingWorkPolicy.replace
              : ExistingWorkPolicy.keep,
          backoffPolicy: BackoffPolicy.linear,
          backoffPolicyDelay: const Duration(seconds: 30),
        );
      }
    } catch (_) {}
  }

  /// The app goes to the background: iOS lends a short window right now
  /// (the in-flight uploads finish), Android keeps its network job.
  static Future<void> leavingApp() async {
    if (!_ready) return;
    await request(fresh: true);
    if (!Platform.isIOS) return;
    try {
      await Workmanager().registerOneOffTask('fyona-sync-leaving', task);
    } catch (_) {}
  }

  // ── The app on screen ────────────────────────────────────────────────────
  // A background run in another engine leaves the work to the app while it
  // is on screen (it is already doing it).

  static Timer? _beat;

  static Future<File> _beatFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/app_on_screen.beat');
  }

  static void appOnScreen(bool onScreen) {
    _beat?.cancel();
    _beat = null;
    if (!onScreen) {
      unawaited(_beatFile().then((f) async {
        if (await f.exists()) await f.delete();
      }).catchError((Object _) {}));
      return;
    }
    Future<void> beat() => _beatFile()
        .then((f) => f.writeAsString('1', flush: true))
        .then((_) {}, onError: (Object _) {});
    unawaited(beat());
    _beat = Timer.periodic(const Duration(seconds: 10), (_) => beat());
  }

  // ── One background run at a time ─────────────────────────────────────────
  // «When online», the 15-minute job and a push can each start a run in an
  // engine of its own; two of them must never work on the same ledger.

  static Future<File> _runFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/background_run.beat');
  }

  /// True when this engine now holds the run (renew with [runBeat], end
  /// with [runEnded]); false when another run is alive.
  static Future<bool> runStarted(String engine) async {
    try {
      // A run that was cut short leaves a fresh beat behind; the run asked
      // to replace it must not give up because of it (owner 09-12).
      if (await otherRunAlive(engine)) return false;
      final f = await _runFile();
      await f.writeAsString(engine, flush: true);
      return true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> runBeat(String engine) async {
    try {
      await (await _runFile()).writeAsString(engine, flush: true);
    } catch (_) {}
  }

  static Future<void> runEnded(String engine) async {
    try {
      final f = await _runFile();
      if (await f.exists() && (await f.readAsString()).trim() == engine) {
        await f.delete();
      }
    } catch (_) {}
  }

  /// The app's screens are open in another engine right now.
  ///
  /// Owner 09-12 (root cause): the beat file used to be believed for 30
  /// seconds. An app closed (or killed) a moment before the internet came
  /// back left a fresh file behind, so the run that the network started
  /// said «the app is doing it» and ended — nothing left the phone until
  /// the app was opened. A living app renews its beat every 10 seconds:
  /// only a beat that MOVES while we watch counts.
  static Future<bool> appIsOnScreen({
    Duration watch = const Duration(seconds: 13),
  }) async {
    try {
      return await _advances(await _beatFile(), const Duration(seconds: 30), watch);
    } catch (_) {
      return false;
    }
  }

  /// Another background run is really working (its beat moves).
  static Future<bool> otherRunAlive(
    String engine, {
    Duration watch = const Duration(seconds: 11),
  }) async {
    try {
      final f = await _runFile();
      if (!await f.exists()) return false;
      if ((await f.readAsString()).trim() == engine) return false;
      return await _advances(f, const Duration(seconds: 25), watch);
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _advances(File f, Duration fresh, Duration watch) async {
    if (!await f.exists()) return false;
    final first = (await f.stat()).modified;
    if (DateTime.now().difference(first) >= fresh) return false;
    final until = DateTime.now().add(watch);
    while (DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!await f.exists()) return false;
      if ((await f.stat()).modified.isAfter(first)) return true;
    }
    return false;
  }

  @visibleForTesting
  static Future<bool> debugAdvances(File f, Duration fresh, Duration watch) =>
      _advances(f, fresh, watch);
}
