import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import '../../features/auth/di/auth_providers.dart';
import '../../features/auth/presentation/providers/auth_provider.dart';
import '../../features/branches/data/branch_scope.dart';
import '../../features/core_business/data/local_directory/directory_pilot.dart'
    show DeviceLedgerOrganizations;
import '../../features/core_business/presentation/providers/business_cash_relay_provider.dart';
import '../../features/core_business/presentation/providers/business_party_sharing_provider.dart';
import '../../features/core_business/presentation/providers/business_sync_provider.dart';
import '../../features/employees/presentation/providers/employee_device_finance_provider.dart';
import '../diagnostics/client_diagnostics.dart';
import '../../features/personal/data/chat_background_upload.dart';
import '../../features/personal/data/chat_upload_manager.dart';
import '../../features/personal/data/merchant_api.dart';
import '../../features/personal/data/peer_store.dart';
import '../../features/personal/presentation/providers/peer_relay_provider.dart';
import '../../features/personal/presentation/providers/personal_relay_provider.dart';
import '../config/app_config.dart';
import '../services/connectivity_service.dart';
import 'background_sync.dart';

/// Entry point of every background run (Android WorkManager, iOS background
/// tasks). Registered by main() through [BackgroundSync.init].
@pragma('vm:entry-point')
void fyonaBackgroundDispatcher() {
  WidgetsFlutterBinding.ensureInitialized();
  Workmanager().executeTask(
    (task, inputData) => BackgroundSyncRunner.run(task),
  );
}

/// One background run: send everything waiting on this phone and receive
/// what the other devices / parties sent, then stop.
abstract final class BackgroundSyncRunner {
  static bool _running = false;

  /// Business operations and shared debts need a few seconds after the
  /// runtimes start (push, then the other side's answer).
  static const _settle = Duration(seconds: 20);

  static Duration get _budget => Platform.isIOS
      // iOS ends a background task after ~30 s.
      ? const Duration(seconds: 25)
      // Android WorkManager allows 10 minutes (large videos).
      : const Duration(minutes: 8);

  /// True = done; false = work remains, run again later (Android retries
  /// with its backoff once a network is there).
  static Future<bool> run(String task) async {
    if (_running) return true;
    _running = true;
    try {
      final done = Completer<bool>();
      runZonedGuarded(
        () async {
          final where = BackgroundSync.appIsolate ? 'app' : 'closed';
          final at = DateTime.now().toUtc().toIso8601String().substring(11, 19);
          // Trace for support (no user data): did a background run happen?
          unawaited(ClientDiagnostics.record('bgrun', '$task $where start $at')
              .catchError((Object _) {}));
          final ok = await (BackgroundSync.appIsolate ? _inApp() : _headless());
          unawaited(ClientDiagnostics.record(
                  'bgrun', '$task $where ${ok ? 'done' : 'more'} $at')
              .catchError((Object _) {}));
          // Work remains: ask for a new job instead of «retry» (whose wait
          // grows with every try). The job itself always ends as done.
          if (!ok && !BackgroundSync.appIsolate && Platform.isAndroid) {
            await BackgroundSync.again();
            if (!done.isCompleted) done.complete(true);
          }
          if (!done.isCompleted) done.complete(ok);
        },
        (error, stack) {
          // A background run never crashes the app; the next one retries.
          unawaited(ClientDiagnostics.record(
                  'bgrun', '$task error ${error.runtimeType}')
              .catchError((Object _) {}));
          if (!BackgroundSync.appIsolate && Platform.isAndroid) {
            unawaited(BackgroundSync.again().whenComplete(() {
              if (!done.isCompleted) done.complete(true);
            }));
            return;
          }
          if (!done.isCompleted) done.complete(false);
        },
      );
      return await done.future;
    } finally {
      _running = false;
    }
  }

  /// The app's process is alive (in the background): its own runtimes do
  /// the work inside the window.
  static Future<bool> _inApp() async {
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      return true; // on screen: already syncing
    }
    BackgroundSync.openWindow(_budget + const Duration(seconds: 5));
    try {
      return !await _drain(online: () => true, outboxEmpty: () async => true);
    } finally {
      BackgroundSync.closeWindow();
    }
  }

  /// The app is closed: the same runtimes, in a container of their own,
  /// with the account saved on this device (never signs anyone out).
  static Future<bool> _headless() async {
    if (await BackgroundSync.appIsOnScreen()) return true;
    // Another background run is already doing this work.
    final engine = ChatBackgroundUpload.engine;
    if (!await BackgroundSync.runStarted(engine)) return true;
    final beat = Timer.periodic(
      const Duration(seconds: 8),
      (_) => unawaited(BackgroundSync.runBeat(engine)),
    );
    try {
      return await _headlessRun();
    } finally {
      beat.cancel();
      await BackgroundSync.runEnded(engine);
    }
  }

  static Future<bool> _headlessRun() async {
    try {
      final sp = await SharedPreferences.getInstance();
      final saved = sp.getString('server_base_url');
      if (saved != null && saved.isNotEmpty) AppConfig.overrideBaseUrl = saved;
    } catch (_) {}
    try {
      await BranchScope.load();
    } catch (_) {}
    try {
      await DeviceLedgerOrganizations.load();
    } catch (_) {}

    AuthState? restored;
    final container = ProviderContainer(
      overrides: [
        authStateProvider.overrideWith(
          (ref) => AuthNotifier.restored(
            ref.watch(authServiceProvider),
            ref.watch(authLocalDataSourceProvider),
            ref.watch(firebaseAuthServiceProvider),
            ref,
            restored ?? const AuthState(status: AuthStatus.unauthenticated),
          ),
        ),
      ],
    );
    final subscriptions = <ProviderSubscription<void>>[];
    try {
      final local = container.read(authLocalDataSourceProvider);
      if (!await local.hasSession()) return true;
      final user = await local.getUser();
      if (user == null) return true;
      final mode = await local.getUsageMode();
      restored = AuthState(
        status: AuthStatus.authenticated,
        user: mode != null ? user.copyWith(preferredUsageMode: mode) : user,
        preferredUsageMode: mode ?? user.preferredUsageMode,
      );
      final network = container.read(connectivityServiceProvider);
      try {
        await network.init().timeout(const Duration(seconds: 3));
      } catch (_) {}
      BackgroundSync.openWindow(_budget + const Duration(seconds: 5));
      for (final runtime in [
        peerRelayBackgroundRuntime,
        personalRelayBackgroundRuntime,
        businessSyncBackgroundRuntime,
        businessCashRelayBackgroundRuntime,
        businessPartyShareBackgroundRuntime,
        employeeFinanceBackgroundRuntime,
      ]) {
        try {
          subscriptions.add(container.listen<void>(runtime, (_, _) {}));
        } catch (_) {
          // One runtime that cannot start here never stops the others.
        }
      }
      await ChatUploadManager.instance.restore(
        container.read(merchantApiProvider),
      );
      final store = PeerStore.of(user.id);
      final more = await _drain(
        online: () => network.isOnline,
        outboxEmpty: () async => (await store.chatOutbox()).isEmpty,
      );
      return !more;
    } finally {
      BackgroundSync.closeWindow();
      for (final s in subscriptions) {
        s.close();
      }
      container.dispose();
    }
  }

  /// Waits until everything has left (or the time is up / the network is
  /// gone). Returns true when work remains.
  static Future<bool> _drain({
    required bool Function() online,
    required Future<bool> Function() outboxEmpty,
  }) async {
    final started = DateTime.now();
    final deadline = started.add(_budget);
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(seconds: 2));
      // The job starts the instant a network appears; the phone's own
      // «connected» signal can lag a few seconds behind it. Giving up at
      // once sent the run to the retry queue (owner 09-12: nothing left
      // until the app was opened).
      if (!online()) {
        if (DateTime.now().difference(started) < const Duration(seconds: 15)) {
          continue;
        }
        return true; // retried when the network is back
      }
      final settled =
          DateTime.now().difference(started) >= _settle ||
          DateTime.now().add(_settle).isAfter(deadline);
      if (!settled) continue;
      if (!ChatUploadManager.instance.hasWork && await outboxEmpty()) {
        return false;
      }
    }
    return ChatUploadManager.instance.hasWork || !await outboxEmpty();
  }
}
