import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../localization/app_localizations.dart';
import '../router/shell_keys.dart';
import '../theme/app_colors.dart';

/// Explicit consent before any data reaches Sara's external AI provider
/// (App Store 5.1.2(i), owner 04-12). One gate in the network layer: no
/// screen can send a question, file, voice note or report data to the AI
/// before the user agreed. Asked on entering Sara (owner 05-12): once
/// granted it is never asked again; a refusal is asked again next time.
///
/// Owner 08-12: iPhone only — on Android the prompt has no purpose, so the
/// gate is open there and nothing is ever asked.
abstract final class AiConsent {
  static const prefsKey = 'fyona_ai_consent_v1';
  static Completer<bool>? _asking;

  /// Test seam: replaces the dialog.
  @visibleForTesting
  static Future<bool> Function()? askOverride;

  /// Test seam: forces the platform rule (null = iPhone only).
  @visibleForTesting
  static bool? requiredOverride;

  /// Whether this platform asks at all (iPhone/iPad only).
  static bool get required =>
      requiredOverride ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS);

  static bool isAiPath(String path) =>
      path.startsWith('/ai/') ||
      path.startsWith('/business-sara/') ||
      path == '/inventory/falcon/analyze' ||
      path == '/inventory/falcon/chat';

  static Future<bool> granted() async {
    if (!required) return true;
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
    final ok = await showGeneralDialog<bool>(
      context: ctx,
      barrierDismissible: false,
      barrierColor: Colors.black.withAlpha(90),
      transitionDuration: const Duration(milliseconds: 380),
      pageBuilder: (_, _, _) => const AiConsentDialog(),
      transitionBuilder: (_, a, _, child) {
        final pop = CurvedAnimation(parent: a, curve: Curves.easeOutBack);
        return BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 12 * a.value, sigmaY: 12 * a.value),
          child: FadeTransition(
            opacity: CurvedAnimation(parent: a, curve: Curves.easeOut),
            child: ScaleTransition(
              scale: Tween<double>(begin: .88, end: 1).animate(pop),
              child: child,
            ),
          ),
        );
      },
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

/// Owner 08-12: a quiet glass card (the site's design) — Sara's photo in an
/// animated glass ring, one question, three short lines, two choices.
class AiConsentDialog extends StatelessWidget {
  const AiConsentDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? Colors.white : const Color(0xFF1C1C1E);
    final muted = dark ? Colors.white70 : const Color(0xFF5B5B63);
    final line = dark ? Colors.white.withAlpha(36) : Colors.black.withAlpha(18);
    Widget point(IconData icon, String key) => Padding(
          padding: const EdgeInsets.only(bottom: 9),
          child: Row(children: [
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppColors.primary.withAlpha(dark ? 46 : 26),
                border: Border.all(color: AppColors.primary.withAlpha(60)),
              ),
              child: Icon(icon, size: 15, color: AppColors.primary),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(t.translate(key),
                  style: TextStyle(fontFamily: 'Cairo', fontSize: 13, height: 1.45, color: muted)),
            ),
          ]),
        );
    Widget choice(Key key, String label, bool value, {bool strong = false}) => SizedBox(
          width: double.infinity,
          height: 50,
          child: TextButton(
            key: key,
            onPressed: () => Navigator.of(context).pop(value),
            child: Text(label,
                style: TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: 15,
                    fontWeight: strong ? FontWeight.w800 : FontWeight.w600,
                    color: strong ? AppColors.primary : muted)),
          ),
        );
    return Center(
      key: const Key('ai-consent-dialog'),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 34),
        child: ConstrainedBox(
          constraints: BoxConstraints(
              maxWidth: 340, maxHeight: MediaQuery.sizeOf(context).height * 0.85),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(28),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 26, sigmaY: 26),
              child: Material(
                type: MaterialType.transparency,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(28),
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: dark
                          ? [Colors.white.withAlpha(34), Colors.white.withAlpha(14)]
                          : [Colors.white.withAlpha(232), Colors.white.withAlpha(196)],
                    ),
                    border: Border.all(
                        color: dark ? Colors.white.withAlpha(52) : Colors.white.withAlpha(235)),
                  ),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(22, 24, 22, 12),
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          const SaraGlassAvatar(),
                          const SizedBox(height: 14),
                          Text(t.translate('aiConsentTitle'),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                  fontFamily: 'Cairo',
                                  fontSize: 17,
                                  fontWeight: FontWeight.w800,
                                  color: ink)),
                          const SizedBox(height: 14),
                          point(Icons.chat_bubble_outline_rounded, 'aiConsentWhat'),
                          point(Icons.cloud_outlined, 'aiConsentWho'),
                          point(Icons.shield_outlined, 'aiConsentNoAds'),
                        ]),
                      ),
                    ),
                    Divider(height: 1, thickness: .6, color: line),
                    choice(const Key('ai-consent-accept'), t.translate('aiConsentAccept'), true,
                        strong: true),
                    Divider(height: 1, thickness: .6, color: line),
                    choice(const Key('ai-consent-decline'), t.translate('aiConsentDecline'), false),
                  ]),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Sara's photo in a glass ring: a slow turning light and a gentle breath —
/// calm motion, never busy.
class SaraGlassAvatar extends StatefulWidget {
  const SaraGlassAvatar({super.key, this.size = 76});
  final double size;

  @override
  State<SaraGlassAvatar> createState() => _SaraGlassAvatarState();
}

class _SaraGlassAvatarState extends State<SaraGlassAvatar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 6),
  );

  @override
  void initState() {
    super.initState();
    // Reduced motion (accessibility) keeps it still.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!(MediaQuery.maybeDisableAnimationsOf(context) ?? false)) _c.repeat();
    });
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.size;
    final ring = s + 18;
    return SizedBox(
      width: ring + 16,
      height: ring + 16,
      child: AnimatedBuilder(
        animation: _c,
        builder: (_, child) {
          final v = _c.value;
          final breath = (1 - math.cos(v * 2 * math.pi)) / 2; // 0..1..0
          return Stack(alignment: Alignment.center, children: [
            // Soft glow that breathes.
            Container(
              width: ring + 8 * breath,
              height: ring + 8 * breath,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: AppColors.primary.withAlpha((40 + 40 * breath).round()),
                    blurRadius: 18 + 10 * breath,
                  ),
                ],
              ),
            ),
            // Turning light on the glass rim.
            Transform.rotate(
              angle: v * 2 * math.pi,
              child: Container(
                width: ring,
                height: ring,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: SweepGradient(colors: [
                    Colors.white.withAlpha(20),
                    AppColors.primary.withAlpha(200),
                    Colors.white.withAlpha(235),
                    AppColors.primary.withAlpha(120),
                    Colors.white.withAlpha(20),
                  ], stops: const [0, .3, .5, .7, 1]),
                ),
              ),
            ),
            // Frosted glass between the rim and the photo.
            ClipOval(
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
                child: Container(
                  width: ring - 4,
                  height: ring - 4,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.white.withAlpha(70),
                  ),
                ),
              ),
            ),
            child!,
          ]);
        },
        child: Container(
          width: s,
          height: s,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white.withAlpha(220), width: 1.5),
          ),
          child: ClipOval(
            child: Image.asset('assets/images/sara_avatar.jpg',
                width: s, height: s, fit: BoxFit.cover,
                errorBuilder: (_, _, _) => SizedBox(width: s, height: s)),
          ),
        ),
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
