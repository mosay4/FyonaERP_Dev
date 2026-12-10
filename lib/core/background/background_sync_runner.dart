import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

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
import '../logging/release_output.dart';
import '../di/providers.dart' show apiClientProvider, secureStorageProvider;
import '../services/connectivity_service.dart';
import 'background_sync.dart';

/// Entry point of every background run (Android WorkManager, iOS background
/// tasks). Registered by main() through [BackgroundSync.init].
@pragma('vm:entry-point')
void fyonaBackgroundDispatcher() {
  quietReleaseOutput();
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
          var ok = false;
          try {
            ok = await (BackgroundSync.appIsolate ? _inApp() : _headless());
          } catch (error) {
            // The run itself failed: recorded, and tried again below.
            unawaited(ClientDiagnostics.record('bgrun', '$task failed ${_describe(error)}')
                .catchError((Object _) {}));
          }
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
          // Owner 09-12 (root cause): one stray error of any runtime (a
          // request that failed after its screen was gone, a timer…) used
          // to END the whole run — 13 of the runs the phone reported. In
          // the open app the same errors are harmless. They are recorded
          // and the run goes on; only its own result ends it.
          unawaited(ClientDiagnostics.record('bgrun', '$task error ${_describe(error)}')
              .catchError((Object _) {}));
        },
      );
      return await done.future;
    } finally {
      _running = false;
    }
  }

  /// What failed, without any user data: the kind, and for a request its
  /// path and status.
  static String _describe(Object error) {
    try {
      if (error is DioException) {
        final path = error.requestOptions.path.split('?').first;
        final short = path.length > 40 ? path.substring(path.length - 40) : path;
        return 'http ${error.type.name} ${error.response?.statusCode ?? '-'} $short';
      }
      final text = '$error'.replaceAll(RegExp(r'[0-9a-fA-F]{8}-[0-9a-fA-F-]{27}'), 'ID');
      return '${error.runtimeType} ${text.length > 60 ? text.substring(0, 60) : text}';
    } catch (_) {
      return '${error.runtimeType}';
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
    // The app is really open (its beat moves): it is doing the work.
    if (await BackgroundSync.appIsOnScreen()) return true;
    // Another background run is really working (its beat moves).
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
    Future<void> Function()? session;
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
      // Owner 09-12: the sign-in key lasts an hour and only the open app
      // renewed it. A phone closed for longer sent nothing (every request
      // refused) and the run still ended as «done».
      session = () => _session(container);
      await _session(container);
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
        keepSession: session,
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

  /// Renews the sign-in key when it has run out (or is about to), through
  /// the app's own renewal — the same one every screen uses. Never signs
  /// anyone out by itself.
  static Future<void> _session(ProviderContainer container) async {
    try {
      final secure = container.read(secureStorageProvider);
      final token = await secure.getToken();
      if (token == null || !sessionNeedsRenewal(token, DateTime.now())) return;
      // Any signed request: the «expired» answer makes the client renew and
      // save the new key, which every runtime then reads.
      await container
          .read(apiClientProvider)
          .get<dynamic>('/auth/me')
          .timeout(const Duration(seconds: 25));
    } catch (_) {
      // Offline or the server is busy: the next round tries again.
    }
  }

  /// The key is unreadable, expired, or expires within the run's own time.
  @visibleForTesting
  static bool sessionNeedsRenewal(String token, DateTime now) {
    try {
      final parts = token.split('.');
      if (parts.length != 3) return false;
      final claims = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      final exp = claims is Map ? claims['exp'] : null;
      if (exp is! num) return false;
      final until = DateTime.fromMillisecondsSinceEpoch(exp.toInt() * 1000);
      return until.difference(now) < const Duration(seconds: 45);
    } catch (_) {
      return false;
    }
  }

  /// Waits until everything has left (or the time is up / the network is
  /// gone). Returns true when work remains.
  static Future<bool> _drain({
    required bool Function() online,
    required Future<bool> Function() outboxEmpty,
    Future<void> Function()? keepSession,
  }) => drain(
    online: online,
    remains: () async =>
        ChatUploadManager.instance.hasWork ||
        !await outboxEmpty() ||
        await BackgroundSync.workRemains(),
    budget: _budget,
    settle: _settle,
    keepSession: keepSession,
  );

  /// The waiting loop itself (testable): done only when NOTHING waits any
  /// more — chat, attachments, Business operations, shared debts.
  @visibleForTesting
  static Future<bool> drain({
    required bool Function() online,
    required Future<bool> Function() remains,
    required Duration budget,
    required Duration settle,
    Future<void> Function()? keepSession,
    Duration step = const Duration(seconds: 2),
    Duration offlineGrace = const Duration(seconds: 15),
    DateTime Function() now = DateTime.now,
    Future<void> Function(Duration)? wait,
  }) async {
    final pause = wait ?? Future<void>.delayed;
    final started = now();
    final deadline = started.add(budget);
    var renewed = started;
    var quiet = 0;
    while (now().isBefore(deadline)) {
      await pause(step);
      // The job starts the instant a network appears; the phone's own
      // «connected» signal can lag a few seconds behind it.
      if (!online()) {
        if (now().difference(started) < offlineGrace) continue;
        return true; // retried when the network is back
      }
      if (keepSession != null && now().difference(renewed) >= const Duration(seconds: 30)) {
        renewed = now();
        await keepSession();
      }
      // Receiving needs a moment after the runtimes start.
      if (now().difference(started) < settle) continue;
      if (await remains()) {
        quiet = 0;
        continue;
      }
      // Two quiet looks in a row: a send that had just started is seen.
      if (++quiet >= 2) return false;
    }
    return remains();
  }
}
