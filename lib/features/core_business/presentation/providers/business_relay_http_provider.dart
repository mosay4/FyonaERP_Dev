import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_config.dart';
import '../../../../core/network/offline_gate_interceptor.dart';
import '../../../../core/services/connectivity_service.dart';

/// Only the QA Business relay/sharing adapters use this client. Do not
/// install the app-wide retry/auth/branch interceptors: a background 401
/// must not clear or refresh saved credentials or reset the selected branch.
final businessRelayHttpProvider = Provider<Dio>((ref) {
  final dio = Dio(
    BaseOptions(
      followRedirects: false,
      connectTimeout: const Duration(
        seconds: AppConfig.apiConnectTimeoutSeconds,
      ),
      receiveTimeout: const Duration(
        seconds: AppConfig.apiReceiveTimeoutSeconds,
      ),
      sendTimeout: const Duration(seconds: AppConfig.apiTimeoutSeconds),
      headers: {
        'Accept': 'application/json',
        'Content-Type': 'application/json',
      },
    ),
  );
  // Offline the relay is not tried at all (no connect timeout on iPhone).
  dio.interceptors.add(
    OfflineGateInterceptor(ref.watch(connectivityServiceProvider)),
  );
  ref.onDispose(() => dio.close(force: true));
  return dio;
});
