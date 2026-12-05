import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import '../services/connectivity_service.dart';

/// While the app knows it is offline (no network on the device, or a link
/// judged practically unusable — see [ConnectivityService.isOnline]), every
/// request fails AT ONCE with the same connection error a phone without
/// network gives, instead of leaving the device.
///
/// Why: the screens try the server first and fall back to the device copy on
/// a connection error ([isConnectivityError]). On Android a request without
/// network fails immediately (SocketException), so the fallback is instant.
/// On iPhone a connect without a route waits for the whole connect timeout
/// (15 s), per request — the home bank card, the reports and every other
/// "server first" read then sat behind it (owner, TestFlight 6201).
///
/// Nothing is queued: a rejected request is simply failed, exactly as with no
/// network. The connectivity probe has its own client, so coming back online
/// is still detected, and requests started after that leave normally.
class OfflineGateInterceptor extends Interceptor {
  OfflineGateInterceptor(this.connectivity, {this.initTimeout = _initTimeout});

  final ConnectivityService connectivity;

  /// Upper bound for the first platform check (the service starts as
  /// "online" until it has asked the platform once).
  final Duration initTimeout;

  static const _initTimeout = Duration(seconds: 2);

  /// Set `extra[bypassKey] = true` on a request that must try the network
  /// whatever the app's connectivity state.
  static const bypassKey = 'offlineGateBypass';

  /// The message of the rejection; kept recognisable in logs.
  static const reason = 'offline_gate';

  @override
  Future<void> onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    if (options.extra[bypassKey] == true) return handler.next(options);
    // The app asks the platform at start-up (sync engine); here only make
    // sure it was asked, without holding the request on a timer: until the
    // first answer the service says "online", as before this gate.
    unawaited(connectivity.init().catchError((Object _) {}));
    if (connectivity.isOnline) return handler.next(options);
    handler.reject(offlineError(options));
  }

  /// The error a request gets while offline: a plain connection error, so
  /// [isConnectivityError] and the API error mapping treat it as "offline".
  static DioException offlineError(RequestOptions options) => DioException(
    requestOptions: options,
    type: DioExceptionType.connectionError,
    error: const SocketException('No network (offline)'),
    message: reason,
  );
}
