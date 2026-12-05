import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../localization/app_localizations.dart';
import '../router/shell_keys.dart';

/// Explicit consent before any data reaches Sara's external AI provider
/// (App Store 5.1.2(i), owner 04-12). One gate in the network layer: no
/// screen can send a question, file, voice note or report data to the AI
/// before the user agreed. Asked on entering Sara (owner 05-12): once
/// granted it is never asked again; a refusal is asked again next time.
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

/// System-permission style prompt (owner 05-12): Sara's photo, one clear
/// question, the facts in short lines, two full-width choices.
class AiConsentDialog extends StatelessWidget {
  const AiConsentDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.color ?? cs.onSurface.withAlpha(170);
    Widget point(IconData icon, String key) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(icon, size: 17, color: cs.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(t.translate(key),
                  style: TextStyle(fontFamily: 'Cairo', fontSize: 12.5, height: 1.5, color: muted)),
            ),
          ]),
        );
    final divider = Divider(height: 1, thickness: 0.6, color: cs.outlineVariant.withAlpha(140));
    return Dialog(
      key: const Key('ai-consent-dialog'),
      insetPadding: const EdgeInsets.symmetric(horizontal: 36, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
            maxWidth: 330, maxHeight: MediaQuery.sizeOf(context).height * 0.85),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 22, 20, 14),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                ClipOval(
                  child: Image.asset('assets/images/sara_avatar.jpg',
                      width: 64, height: 64, fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => const SizedBox(width: 64, height: 64)),
                ),
                const SizedBox(height: 12),
                Text(t.translate('aiConsentTitle'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        fontFamily: 'Cairo', fontSize: 16.5, fontWeight: FontWeight.w800)),
                const SizedBox(height: 12),
                point(Icons.outbox_outlined, 'aiConsentWhat'),
                point(Icons.dns_outlined, 'aiConsentWho'),
                point(Icons.block_outlined, 'aiConsentNoAds'),
                point(Icons.verified_user_outlined, 'aiConsentWithdraw'),
              ]),
            ),
          ),
          divider,
          SizedBox(
            width: double.infinity,
            height: 50,
            child: TextButton(
              key: const Key('ai-consent-accept'),
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(t.translate('aiConsentAccept'),
                  style: TextStyle(
                      fontFamily: 'Cairo', fontSize: 15, fontWeight: FontWeight.w800,
                      color: cs.primary)),
            ),
          ),
          divider,
          SizedBox(
            width: double.infinity,
            height: 50,
            child: TextButton(
              key: const Key('ai-consent-decline'),
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(t.translate('aiConsentDecline'),
                  style: TextStyle(
                      fontFamily: 'Cairo', fontSize: 15, fontWeight: FontWeight.w600,
                      color: muted)),
            ),
          ),
        ]),
      ),
    );
  }
}

/// Shown over Sara while the permission is declined: nothing reaches the AI;
/// the next entry (or this button) asks again.
class AiConsentBlocked extends StatelessWidget {
  const AiConsentBlocked({super.key, required this.onAsk});
  final VoidCallback onAsk;

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return Material(
      key: const Key('ai-consent-blocked'),
      color: theme.scaffoldBackgroundColor.withAlpha(245),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.lock_outline_rounded, size: 44, color: theme.colorScheme.primary),
            const SizedBox(height: 14),
            Text(t.translate('aiConsentDeclined'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontFamily: 'Cairo', fontSize: 15, fontWeight: FontWeight.w700)),
            const SizedBox(height: 18),
            FilledButton(
              key: const Key('ai-consent-ask-again'),
              onPressed: onAsk,
              child: Text(t.translate('aiConsentReview'),
                  style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700)),
            ),
          ]),
        ),
      ),
    );
  }
}
