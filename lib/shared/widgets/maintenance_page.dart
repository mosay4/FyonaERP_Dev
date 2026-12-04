import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/localization/app_localizations.dart';
import '../../../core/router/route_names.dart';
import '../../../core/theme/app_colors.dart';
import '../../../shared/providers/platform_controls_provider.dart';
import '../../../features/auth/presentation/providers/auth_provider.dart';
import '../../../core/services/section_scope.dart';
import '../../../features/subscription/domain/section_access.dart';
import '../../../features/subscription/presentation/providers/subscription_providers.dart';
import '../../../core/backup/presentation/operation_motion.dart' show playMotionSound;
import 'premium_switch_transition.dart';

class MaintenancePage extends ConsumerStatefulWidget {
  const MaintenancePage({super.key});

  @override
  ConsumerState<MaintenancePage> createState() => _MaintenancePageState();
}

class _MaintenancePageState extends ConsumerState<MaintenancePage>
    with TickerProviderStateMixin {
  // Entrance (staggered, once) and the emblem's slow loop.
  late final AnimationController _intro;
  late final AnimationController _loop;
  Timer? _poll;

  static String _featureLabel(AppLocalizations l10n, String key) {
    final k = key.startsWith('/') ? key.substring(1) : key;
    return switch (k.split('/').last) {
      'debts' => l10n.translate('personalDebts'),
      'savings' => l10n.translate('personalSavingsGoals'),
      'banks' => l10n.translate('personalBanks'),
      'budget' => l10n.translate('personalBudget'),
      'transactions' => l10n.translate('personalTransactions'),
      'ai' => l10n.translate('personalSara'),
      'suggestions' => l10n.translate('personalSuggestions'),
      _ => k.split('/').last,
    };
  }

  bool _isSectionLevel(String? key) =>
      key == null || key == 'all' || key == 'personal' || key == 'business';

  @override
  void initState() {
    super.initState();
    _intro = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..forward();
    _loop = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 6),
    )..repeat();
    // One soft cue as the notice appears (the phone's silent mode mutes it).
    unawaited(playMotionSound('audio/maintenance_lock.wav', volume: .5));
    _poll = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!mounted) return;
      ref.read(platformControlsProvider.notifier).refresh().then((_) {
        if (mounted) _checkAndDismiss();
      });
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _intro.dispose();
    _loop.dispose();
    super.dispose();
  }

  String? _queryKey(BuildContext ctx) =>
      GoRouterState.of(ctx).uri.queryParameters['key'];

  void _checkAndDismiss() {
    if (!mounted) return;
    final ctrl = ref.read(platformControlsProvider).valueOrNull;
    if (ctrl == null) return;
    final key = _queryKey(context);

    if (_isSectionLevel(key)) {
      if (key == 'all' && !ctrl.isAppMaintenance) {
        _navigateBack();
        return;
      }
      if ((key == 'personal' || key == 'business') &&
          ctrl.maintenance[key] != true &&
          !ctrl.isAppMaintenance) {
        _navigateBack();
        return;
      }
      return;
    }

    if (!ctrl.isFeatureDisabled(key ?? '') &&
        !ctrl.isRouteUnderMaintenance(key ?? '')) {
      _navigateBack();
    }
  }

  void _navigateBack() {
    if (!mounted) return;
    final key = _queryKey(context);

    if (_isSectionLevel(key)) {
      context.go(RouteNames.login);
      return;
    }

    final user = ref.read(authProvider).user;
    final mode = user?.preferredUsageMode;
    context.go(mode == 'personal'
        ? RouteNames.personalDashboard
        : RouteNames.dashboard);
  }

  /// The other section, when this account may use it and it is open: a
  /// stopped section offers a switch instead of forcing the user out
  /// (owner, 02-12).
  String? _openOtherSection(String? key) {
    if (key != 'personal' && key != 'business') return null;
    final other = key == 'business' ? 'personal' : 'business';
    final ctrl = ref.watch(platformControlsProvider).valueOrNull;
    if (ctrl == null || ctrl.isAppMaintenance || ctrl.maintenance[other] == true) {
      return null;
    }
    final user = ref.watch(authProvider).user;
    if (user?.isPlatformAdmin == true) return other;
    final status = ref.watch(subscriptionStatusProvider).valueOrNull;
    return hasSectionAccess(status, other) ? other : null;
  }

  /// Switch with the app's own section motion (owner 04-12: never a jump).
  Future<void> _switchTo(String section) async {
    final l10n = AppLocalizations.of(context);
    final router = GoRouter.of(context);
    final target = section == 'business'
        ? RouteNames.dashboard
        : RouteNames.personalDashboard;
    final container = ProviderScope.containerOf(context, listen: false);
    await PremiumSwitch.run(
      kind: section == 'business'
          ? PremiumSwitchKind.business
          : PremiumSwitchKind.personal,
      from: l10n.translate(section == 'business'
          ? 'maintenanceSectionPersonal'
          : 'maintenanceSectionBusiness'),
      to: l10n.translate(section == 'business'
          ? 'maintenanceSectionBusiness'
          : 'maintenanceSectionPersonal'),
      arabic: l10n.locale.languageCode == 'ar',
      arrived: () =>
          router.routerDelegate.currentConfiguration.uri.path.startsWith(target),
      action: () async {
        container.read(activeSectionProvider.notifier).state =
            section == 'business' ? AppSection.business : AppSection.personal;
        await container.read(authProvider.notifier).setUsageMode(section);
        router.go(target);
      },
    );
  }

  Widget _stagger(int index, Widget child) {
    final start = (index * .12).clamp(0.0, .7);
    final anim = CurvedAnimation(
      parent: _intro,
      curve: Interval(start, (start + .45).clamp(0.0, 1.0),
          curve: Curves.easeOutCubic),
    );
    return AnimatedBuilder(
      animation: anim,
      child: child,
      builder: (_, c) => Opacity(
        opacity: anim.value,
        child: Transform.translate(
          offset: Offset(0, 18 * (1 - anim.value)),
          child: c,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final key = _queryKey(context);
    final isSection = _isSectionLevel(key);
    final other = _openOtherSection(key);
    final ar = l10n.locale.languageCode == 'ar';

    final String title;
    final String body;
    final IconData icon;
    if (key == 'all' || key == null) {
      title = l10n.translate('maintenanceAppTitleShort');
      body = l10n.translate('maintenanceAppBodyShort');
      icon = Icons.settings_suggest_rounded;
    } else if (key == 'business') {
      title = l10n.translate('maintenanceBusinessTitle');
      body = l10n.translate('maintenanceBusinessBody');
      icon = Icons.storefront_rounded;
    } else if (key == 'personal') {
      title = l10n.translate('maintenancePersonalTitle');
      body = l10n.translate('maintenancePersonalBody');
      icon = Icons.account_balance_wallet_rounded;
    } else {
      title = l10n.translate('maintenanceFeatureTitleShort',
          params: {'feature': _featureLabel(l10n, key)});
      body = l10n.translate('maintenanceFeatureBodyShort');
      icon = Icons.tune_rounded;
    }
    // Sections and the whole app are announced on the device; a single
    // feature only inside the app (owner 04-12).
    final note = l10n.translate(
        isSection ? 'maintenanceNotifyDevice' : 'maintenanceNotifyInApp');

    return Scaffold(
      backgroundColor: AppColors.background,
      body: Stack(
        children: [
          // Soft breathing glow behind the card.
          Positioned.fill(
            child: AnimatedBuilder(
              animation: _loop,
              builder: (_, _) {
                final t = (math.sin(_loop.value * 2 * math.pi) + 1) / 2;
                return DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(0, -.45),
                      radius: .9 + .15 * t,
                      colors: [
                        AppColors.primary.withAlpha(
                            (AppColors.isLightMode ? 28 : 40) + (14 * t).round()),
                        AppColors.background.withAlpha(0),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _stagger(
                          0,
                          ScaleTransition(
                            scale: CurvedAnimation(
                                parent: _intro,
                                curve: const Interval(0, .55,
                                    curve: Curves.easeOutBack)),
                            child: _Emblem(loop: _loop, icon: icon),
                          )),
                      const SizedBox(height: 22),
                      _stagger(1, _StatusChip(loop: _loop, arabic: ar)),
                      const SizedBox(height: 16),
                      _stagger(
                        2,
                        Text(
                          title,
                          key: const Key('maintenance-title'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontFamily: 'Cairo',
                            fontSize: 22,
                            fontWeight: FontWeight.w900,
                            color: AppColors.textPrimary,
                            height: 1.35,
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      _stagger(
                        3,
                        Text(
                          body,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontFamily: 'Cairo',
                            fontSize: 14.5,
                            color: AppColors.textSecondary,
                            height: 1.75,
                          ),
                        ),
                      ),
                      const SizedBox(height: 18),
                      _stagger(4, _NotifyNote(text: note, device: isSection)),
                      const SizedBox(height: 28),
                      if (other != null) ...[
                        _stagger(
                          5,
                          SizedBox(
                            width: double.infinity,
                            height: 56,
                            child: FilledButton.icon(
                              key: const Key('maintenance-switch-section'),
                              onPressed: () => _switchTo(other),
                              style: FilledButton.styleFrom(
                                backgroundColor: AppColors.primary,
                                foregroundColor: Colors.white,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(18),
                                ),
                              ),
                              icon: const Icon(Icons.swap_horiz_rounded,
                                  size: 22),
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  l10n.translate(other == 'personal'
                                      ? 'switchToPersonal'
                                      : 'switchToBusiness'),
                                  style: const TextStyle(
                                    fontFamily: 'Cairo',
                                    fontSize: 15.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      _stagger(
                        6,
                        SizedBox(
                          width: double.infinity,
                          height: 52,
                          child: OutlinedButton.icon(
                            onPressed: _navigateBack,
                            style: OutlinedButton.styleFrom(
                              foregroundColor: AppColors.primary,
                              side: BorderSide(
                                  color: AppColors.primary.withAlpha(120),
                                  width: 1.4),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(18),
                              ),
                            ),
                            icon: Icon(
                                ar
                                    ? Icons.arrow_forward_rounded
                                    : Icons.arrow_back_rounded,
                                size: 19),
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                l10n.translate('maintenanceModalBackToHome'),
                                style: const TextStyle(
                                  fontFamily: 'Cairo',
                                  fontSize: 15,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The emblem: a turning arc ring and a slowly turning gear around the
/// section's own icon.
class _Emblem extends StatelessWidget {
  const _Emblem({required this.loop, required this.icon});
  final Animation<double> loop;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 148,
      height: 148,
      child: AnimatedBuilder(
        animation: loop,
        builder: (_, _) {
          final t = loop.value;
          final breathe = (math.sin(t * 2 * math.pi) + 1) / 2;
          return Stack(
            alignment: Alignment.center,
            children: [
              CustomPaint(
                size: const Size(148, 148),
                painter: _RingPainter(turn: t, color: AppColors.primary),
              ),
              Container(
                width: 98,
                height: 98,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [AppColors.primaryLight, AppColors.primaryDark],
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.primary
                          .withAlpha(70 + (50 * breathe).round()),
                      blurRadius: 22 + 10 * breathe,
                      spreadRadius: 1,
                    ),
                  ],
                ),
                child: Icon(icon, color: Colors.white, size: 44),
              ),
              PositionedDirectional(
                bottom: 14,
                end: 14,
                child: Transform.rotate(
                  angle: t * 2 * math.pi,
                  child: Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppColors.surface,
                      border: Border.all(
                          color: AppColors.primary.withAlpha(90), width: 1.4),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withAlpha(30),
                          blurRadius: 8,
                          offset: const Offset(0, 3),
                        ),
                      ],
                    ),
                    child: const Icon(Icons.settings_rounded,
                        size: 22, color: AppColors.primary),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter({required this.turn, required this.color});
  final double turn;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.width / 2 - 4;
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..color = color.withAlpha(45),
    );
    final rect = Rect.fromCircle(center: c, radius: r);
    final start = turn * 2 * math.pi;
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.2
      ..strokeCap = StrokeCap.round
      ..shader = SweepGradient(
        startAngle: 0,
        endAngle: 2 * math.pi,
        transform: GradientRotation(start),
        colors: [color.withAlpha(0), color.withAlpha(220)],
      ).createShader(rect);
    canvas.drawArc(rect, start, math.pi * 1.25, false, arc);
    // Small orbiting dot at the arc head.
    final head = start + math.pi * 1.25;
    canvas.drawCircle(c + Offset(math.cos(head), math.sin(head)) * r, 4.2,
        Paint()..color = color);
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.turn != turn || old.color != color;
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.loop, required this.arabic});
  final Animation<double> loop;
  final bool arabic;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      decoration: BoxDecoration(
        color: AppColors.primary.withAlpha(22),
        borderRadius: BorderRadius.circular(30),
        border: Border.all(color: AppColors.primary.withAlpha(60)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedBuilder(
            animation: loop,
            builder: (_, _) {
              final t = (math.sin(loop.value * 6 * math.pi) + 1) / 2;
              return Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: AppColors.primary.withAlpha(120 + (135 * t).round()),
                ),
              );
            },
          ),
          const SizedBox(width: 8),
          Text(
            arabic ? 'صيانة جارية' : 'Maintenance in progress',
            style: const TextStyle(
              fontFamily: 'Cairo',
              fontSize: 12,
              fontWeight: FontWeight.w800,
              color: AppColors.primary,
            ),
          ),
        ],
      ),
    );
  }
}

class _NotifyNote extends StatelessWidget {
  const _NotifyNote({required this.text, required this.device});
  final String text;
  final bool device;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            device
                ? Icons.notifications_active_rounded
                : Icons.notifications_none_rounded,
            size: 18,
            color: AppColors.primary,
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              text,
              style: TextStyle(
                fontFamily: 'Cairo',
                fontSize: 12.5,
                color: AppColors.textSecondary,
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
