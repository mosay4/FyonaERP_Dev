import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Short technical facts the server cannot see (owner 05-12: iPhone offline
/// Business). Kept on the device while offline and sent once online to the
/// existing diagnostics endpoint. Codes only: no tokens, ids or user data.
abstract final class ClientDiagnostics {
  static const _key = 'client_diagnostics_pending_v1';
  static final Set<String> _sentThisRun = {};

  static String get platform {
    try {
      return Platform.isIOS ? 'ios' : (Platform.isAndroid ? 'android' : 'other');
    } catch (_) {
      return 'other';
    }
  }

  /// Remembers [stage]/[detail] (deduplicated per run).
  static Future<void> record(String stage, String detail) async {
    final entry = '$stage|$detail';
    if (!_sentThisRun.add(entry)) return;
    try {
      final sp = await SharedPreferences.getInstance();
      // Background engines write here too: read what is on disk.
      await sp.reload();
      final list = sp.getStringList(_key) ?? <String>[];
      if (list.length >= 20) list.removeAt(0);
      list.add(jsonEncode({'stage': stage, 'detail': detail}));
      await sp.setStringList(_key, list);
    } catch (_) {}
  }

  /// Sends what was recorded (call when online). Kept on failure.
  static Future<void> flush(Dio dio, String path) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.reload();
      final list = sp.getStringList(_key) ?? const <String>[];
      if (list.isEmpty) return;
      var version = '';
      try {
        final info = await PackageInfo.fromPlatform();
        version = '${info.version}+${info.buildNumber}';
      } catch (_) {}
      final left = <String>[];
      for (final raw in list) {
        try {
          final m = jsonDecode(raw) as Map;
          await dio.post(path, data: {
            'platform': platform,
            'stage': '${m['stage']}'.substring(0, '${m['stage']}'.length.clamp(0, 24)),
            'detail': '${m['detail']}'.substring(0, '${m['detail']}'.length.clamp(0, 120)),
            'app_version': version,
          });
        } on DioException catch (e) {
          if (e.response == null) left.add(raw); // offline: keep for later
        } catch (_) {}
      }
      await sp.setStringList(_key, left);
    } catch (_) {}
  }
}
