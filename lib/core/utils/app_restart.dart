import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';


/// Closes the app so the next start is a fresh one (owner, 06-12-2026).
///
/// Android starts again by itself (MainActivity.restartApp). iOS has no
/// restart and ignores SystemNavigator.pop, so the app ends and the user
/// opens it again onto the fresh data. Everything must already be on disk.
Future<void> restartFyonaApp() async {
  if (Platform.isIOS || Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
    // Let pending preference/database writes land, then end the process.
    await Future<void>.delayed(const Duration(milliseconds: 250));
    exit(0);
  }
  try {
    await const MethodChannel('com.fyona.erp/alarm_native').invokeMethod('restartApp');
  } catch (_) {
    await SystemNavigator.pop();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    exit(0);
  }
}
