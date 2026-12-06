import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../router/shell_keys.dart';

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

bool _closing = false;

/// The whole Business account was reset on another device (or this
/// employee's company): a short notice, then the app closes itself so it
/// opens again on the emptied account — never left inside a branch that no
/// longer exists (owner, 06-12).
Future<void> closeAfterRemoteBusinessReset() async {
  if (_closing) return;
  _closing = true;
  final context = rootNavigatorKey.currentContext;
  if (context != null && context.mounted) {
    final ar = Localizations.maybeLocaleOf(context)?.languageCode != 'en';
    unawaited(showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Text(
            ar
                ? 'تم تصفير حساب الأعمال من جهاز آخر.\nسيُغلق التطبيق الآن، افتحه من جديد لتبدأ ببيانات جديدة.'
                : 'The Business account was reset on another device.\nThe app will close now; open it again to start fresh.',
            textAlign: TextAlign.center,
            style: const TextStyle(fontFamily: 'Cairo', fontSize: 14, fontWeight: FontWeight.w600),
          ),
        ),
      ),
    ));
    await Future<void>.delayed(const Duration(milliseconds: 2500));
  }
  await restartFyonaApp();
}

/// What a device does when the relay says the account was reset elsewhere
/// (tests replace it: the real one ends the process).
Future<void> Function() onRemoteBusinessReset = closeAfterRemoteBusinessReset;
