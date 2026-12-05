import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../localization/app_localizations.dart';
import '../router/shell_keys.dart';

/// Explicit consent before any data reaches Sara's external AI provider
/// (App Store 5.1.2(i), owner 04-12). One gate in the network layer: no
/// screen can send a question, file, voice note or report data to the AI
/// before the user agreed, and the user can withdraw at any time (Profile).
abstract final class AiConsent {
  static const prefsKey = 'fyona_ai_consent_v1';
  static Completer<bool>? _asking;

  /// Test seam: replaces the dialog.
  @visibleForTesting
  static Future<bool> Function()? askOverride;

  static bool isAiPath(String path) =>
      path.startsWith('/ai/') ||
      path.startsWith('/business-sara/') ||
      path == '/inventory/falcon/analyze' ||
      path == '/inventory/falcon/chat';

  static Future<bool> granted() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(prefsKey) ?? false;
  }

  static Future<void> setGranted(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefsKey, value);
  }

  /// True when the user agreed (now or before). Concurrent AI requests share
  /// one dialog.
  static Future<bool> ensure() async {
    if (await granted()) return true;
    final pending = _asking;
    if (pending != null) return pending.future;
    final c = _asking = Completer<bool>();
    try {
      final ok = await (askOverride?.call() ?? _ask());
      if (ok) await setGranted(true);
      c.complete(ok);
      return ok;
    } catch (_) {
      c.complete(false);
      return false;
    } finally {
      _asking = null;
    }
  }

  static Future<bool> _ask() async {
    final ctx = rootNavigatorKey.currentContext;
    if (ctx == null) return false;
    final ok = await showDialog<bool>(
      context: ctx,
      barrierDismissible: false,
      builder: (_) => const AiConsentDialog(),
    );
    return ok ?? false;
  }

  /// Dio gate: AI requests wait for the answer; a refusal never leaves the device.
  static InterceptorsWrapper interceptor() => InterceptorsWrapper(
        onRequest: (options, handler) async {
          if (!isAiPath(options.path)) return handler.next(options);
          if (await ensure()) return handler.next(options);
          handler.reject(DioException(
            requestOptions: options,
            type: DioExceptionType.cancel,
            error: 'ai_consent_declined',
            message: AppLocalizations.t('aiConsentDeclined'),
          ));
        },
      );
}

class AiConsentDialog extends StatelessWidget {
  const AiConsentDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context);
    final theme = Theme.of(context);
    Widget point(IconData icon, String key) => Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(icon, size: 20, color: theme.colorScheme.primary),
            const SizedBox(width: 10),
            Expanded(child: Text(t.translate(key), style: theme.textTheme.bodyMedium?.copyWith(height: 1.45))),
          ]),
        );
    return AlertDialog(
      key: const Key('ai-consent-dialog'),
      title: Text(t.translate('aiConsentTitle'), style: const TextStyle(fontWeight: FontWeight.w700)),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          point(Icons.outbox_outlined, 'aiConsentWhat'),
          point(Icons.dns_outlined, 'aiConsentWho'),
          point(Icons.block_outlined, 'aiConsentNoAds'),
          point(Icons.toggle_on_outlined, 'aiConsentWithdraw'),
        ]),
      ),
      actions: [
        TextButton(
          key: const Key('ai-consent-decline'),
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(t.translate('aiConsentDecline')),
        ),
        FilledButton(
          key: const Key('ai-consent-accept'),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(t.translate('aiConsentAccept')),
        ),
      ],
    );
  }
}
