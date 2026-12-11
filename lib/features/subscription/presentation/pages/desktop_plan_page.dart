import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/desktop/desktop_edition.dart';
import '../../../../core/localization/app_localizations.dart';
import '../../../../core/network/api_exceptions.dart';
import '../../../../core/network/dio_provider.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../shared/providers/platform_controls_provider.dart';
import '../../../auth/presentation/providers/auth_provider.dart';
import '../../../employees/presentation/providers/employee_providers.dart';
import '../../data/payment_methods_config.dart';
import '../providers/subscription_providers.dart';

/// The computer's subscription page (owner 11-12): one plan only, the
/// «Merchant subscription», priced by the administration; the separate
/// computer trial when the administration opens it; and «التوظيف» for an
/// employee invited by a merchant to work on a computer.
///
/// A phone plan (Personal, Business or both) never opens the computer: the
/// same account subscribes here, then works in its store as usual.
class DesktopPlanPage extends ConsumerStatefulWidget {
  const DesktopPlanPage({super.key});

  @override
  ConsumerState<DesktopPlanPage> createState() => _DesktopPlanPageState();
}

/// Luxury palette: onyx, garnet and champagne gold — rich on the dark theme,
/// ivory-and-garnet on the light one.
abstract final class _Lux {
  static const onyx = Color(0xFF120709);
  static const garnet = Color(0xFF5E0A18);
  static const wine = Color(0xFF8A1328);
  static const gold = Color(0xFFE6C27A);
  static const goldDeep = Color(0xFFB8893B);
  static const goldFoil = LinearGradient(
    colors: [Color(0xFFF6E3B4), gold, goldDeep, Color(0xFFF3D99C)],
    stops: [0, 0.35, 0.7, 1],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );
}

class _DesktopPlanPageState extends ConsumerState<DesktopPlanPage> {
  bool _paying = false;
  bool _busy = false;
  final List<PlatformFile> _proofs = [];

  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      ref.invalidate(subscriptionStatusProvider);
      ref.read(platformControlsProvider.notifier).refresh();
    });
  }

  ApiClient get _api => ref.read(apiClientProvider);

  void _snack(String text, {bool error = false}) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        behavior: SnackBarBehavior.floating,
        backgroundColor: error ? AppColors.danger : null,
        content: Text(text, style: const TextStyle(fontFamily: 'Cairo')),
      ));
  }

  String _error(Object e) {
    if (e is ApiException) return e.message;
    return AppLocalizations.of(context).translate('deskPlanFailed');
  }

  Future<void> _startTrial() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _api.postSafe<Map<String, dynamic>>('/desktop/trial', data: const {});
      ref.invalidate(subscriptionStatusProvider);
      await ref.read(subscriptionStatusProvider.future);
      if (mounted) context.go('/account-entry');
    } catch (e) {
      if (mounted) _snack(_error(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickProofs() async {
    final picked = await FilePicker.pickFiles(
      allowMultiple: true,
      type: FileType.custom,
      allowedExtensions: const ['png', 'jpg', 'jpeg', 'webp', 'heic'],
      withData: true,
    );
    if (picked == null || !mounted) return;
    setState(() {
      for (final f in picked.files) {
        if (f.bytes != null && _proofs.length < 6) _proofs.add(f);
      }
    });
  }

  Future<void> _send() async {
    if (_busy) return;
    if (_proofs.isEmpty) {
      _snack(AppLocalizations.of(context).translate('subPayNeedProof'), error: true);
      return;
    }
    setState(() => _busy = true);
    try {
      final form = FormData();
      for (final f in _proofs) {
        form.files.add(MapEntry(
          'proof_images',
          MultipartFile.fromBytes(f.bytes!, filename: f.name),
        ));
      }
      await _api.postSafe<Map<String, dynamic>>(
        '/desktop/subscribe',
        data: form,
        options: Options(
          contentType: 'multipart/form-data',
          sendTimeout: const Duration(seconds: 60),
          receiveTimeout: const Duration(seconds: 60),
        ),
      );
      ref.invalidate(subscriptionStatusProvider);
      if (!mounted) return;
      setState(() {
        _paying = false;
        _proofs.clear();
      });
      _snack(AppLocalizations.of(context).translate('subPaySubmittedOk'));
    } catch (e) {
      if (mounted) _snack(_error(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final ar = l10n.locale.languageCode == 'ar';
    final statusAsync = ref.watch(subscriptionStatusProvider);
    final status = statusAsync.valueOrNull;
    final desk = DesktopEdition.desktopPart(status);
    final plan = desk['plan'] is Map ? Map<String, dynamic>.from(desk['plan'] as Map) : const <String, dynamic>{};
    final dark = Theme.of(context).brightness == Brightness.dark;
    final invites = ref.watch(myInvitationsProvider).valueOrNull ?? const [];
    final pendingInvites = invites.where((i) => i['status'] == 'pending').length;
    final user = ref.watch(authProvider).user;

    return Scaffold(
      backgroundColor: dark ? const Color(0xFF0D0E11) : const Color(0xFFF4EFEA),
      body: Stack(
        children: [
          // Ambient light of the page.
          Positioned(
            top: -180,
            right: -120,
            child: _Glow(size: 520, color: (dark ? _Lux.wine : _Lux.gold).withAlpha(dark ? 70 : 60)),
          ),
          Positioned(
            bottom: -220,
            left: -160,
            child: _Glow(size: 560, color: _Lux.garnet.withAlpha(dark ? 80 : 30)),
          ),
          SafeArea(
            child: Column(
              children: [
                _TopBar(
                  name: user?.fullName ?? '',
                  onLogout: () => ref.read(authProvider.notifier).logout(),
                ),
                Expanded(
                  child: statusAsync.isLoading && status == null
                      ? const Center(child: CircularProgressIndicator())
                      : LayoutBuilder(
                          builder: (context, box) {
                            final wide = box.maxWidth >= 980;
                            final card = _PlanCard(
                              plan: plan,
                              desk: desk,
                              ar: ar,
                              dark: dark,
                              busy: _busy,
                              onSubscribe: () => setState(() => _paying = true),
                              onTrial: _startTrial,
                              onEnter: () => context.go('/account-entry'),
                            );
                            final side = Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _EmploymentButton(
                                  pending: pendingInvites,
                                  dark: dark,
                                  onTap: () => context.push('/job-requests'),
                                ),
                                const SizedBox(height: 16),
                                if (_paying && desk['pending_request'] == null)
                                  _PaymentPanel(
                                    plan: plan,
                                    ar: ar,
                                    dark: dark,
                                    proofs: _proofs,
                                    busy: _busy,
                                    onPick: _pickProofs,
                                    onRemove: (f) => setState(() => _proofs.remove(f)),
                                    onSend: _send,
                                    onCancel: () => setState(() => _paying = false),
                                  )
                                else
                                  _InfoPanel(desk: desk, dark: dark),
                              ],
                            );
                            return SingleChildScrollView(
                              padding: const EdgeInsets.fromLTRB(32, 8, 32, 32),
                              child: Center(
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 1180),
                                  child: wide
                                      ? Row(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Expanded(flex: 11, child: card),
                                            const SizedBox(width: 28),
                                            Expanded(flex: 9, child: side),
                                          ],
                                        )
                                      : Column(children: [card, const SizedBox(height: 24), side]),
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Glow extends StatelessWidget {
  const _Glow({required this.size, required this.color});
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(colors: [color, Colors.transparent]),
          ),
        ),
      );
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.name, required this.onLogout});
  final String name;
  final VoidCallback onLogout;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(32, 18, 32, 10),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(colors: [_Lux.wine, _Lux.garnet]),
            ),
            alignment: Alignment.center,
            child: const Text('F',
                style: TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w900, fontSize: 20, color: Colors.white)),
          ),
          const SizedBox(width: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('FYONA',
                  style: TextStyle(
                      fontFamily: 'Cairo',
                      fontWeight: FontWeight.w900,
                      letterSpacing: 2,
                      fontSize: 17,
                      color: AppColors.textPrimary,
                      height: 1.1)),
              Text(l10n.translate('deskEditionLabel'),
                  style: const TextStyle(
                      fontFamily: 'Cairo', fontSize: 11, fontWeight: FontWeight.w700, color: _Lux.goldDeep)),
            ],
          ),
          const Spacer(),
          if (name.isNotEmpty)
            Text(name,
                style: TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w700, color: AppColors.textSecondary)),
          const SizedBox(width: 12),
          OutlinedButton.icon(
            onPressed: onLogout,
            icon: const Icon(Icons.logout_rounded, size: 18),
            label: Text(l10n.translate('logout'), style: const TextStyle(fontFamily: 'Cairo')),
            style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 44), // the app theme makes buttons full-width
            
              foregroundColor: AppColors.textSecondary,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
          ),
        ],
      ),
    );
  }
}

class _PlanCard extends StatelessWidget {
  const _PlanCard({
    required this.plan,
    required this.desk,
    required this.ar,
    required this.dark,
    required this.busy,
    required this.onSubscribe,
    required this.onTrial,
    required this.onEnter,
  });

  final Map<String, dynamic> plan;
  final Map<String, dynamic> desk;
  final bool ar;
  final bool dark;
  final bool busy;
  final VoidCallback onSubscribe;
  final VoidCallback onTrial;
  final VoidCallback onEnter;

  String _price() {
    final p = plan['price'];
    final v = p is num ? p : num.tryParse('$p') ?? 0;
    final s = v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2);
    return s;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final name = '${plan[ar ? 'name_ar' : 'name_en'] ?? l10n.translate('deskPlanName')}';
    final features = [
      for (final f in (plan[ar ? 'features_ar' : 'features_en'] as List? ?? const [])) '$f',
    ];
    final active = desk['active'] == true;
    final isTrial = desk['plan'] == 'trial';
    final pending = desk['pending_request'] != null;
    final trialOpen = desk['trial_available'] == true;
    final selling = plan['enabled'] != false;
    final end = DateTime.tryParse('${desk['end_date'] ?? ''}');
    final days = '${plan['duration_days'] ?? 365}';
    final trialDays = '${(plan['trial'] is Map ? (plan['trial'] as Map)['days'] : null) ?? 7}';
    final textOn = Colors.white;

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        gradient: _Lux.goldFoil,
        borderRadius: BorderRadius.circular(30),
        boxShadow: [
          BoxShadow(
            color: (dark ? Colors.black : _Lux.garnet).withAlpha(dark ? 150 : 55),
            blurRadius: 40,
            offset: const Offset(0, 22),
          ),
        ],
      ),
      child: Container(
        padding: const EdgeInsets.fromLTRB(34, 30, 34, 30),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(28),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [_Lux.wine, _Lux.garnet, _Lux.onyx],
            stops: [0, 0.45, 1],
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                  decoration: BoxDecoration(
                    gradient: _Lux.goldFoil,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.workspace_premium_rounded, size: 16, color: _Lux.onyx),
                      const SizedBox(width: 5),
                      Text(l10n.translate('deskPlanBadge'),
                          style: const TextStyle(
                              fontFamily: 'Cairo', fontSize: 11.5, fontWeight: FontWeight.w900, color: _Lux.onyx)),
                    ],
                  ),
                ),
                const Spacer(),
                Icon(Icons.desktop_windows_rounded, color: _Lux.gold.withAlpha(200), size: 26),
              ],
            ),
            const SizedBox(height: 22),
            ShaderMask(
              shaderCallback: (r) => _Lux.goldFoil.createShader(r),
              child: Text(
                name,
                style: const TextStyle(
                  fontFamily: 'Cairo',
                  fontSize: 34,
                  fontWeight: FontWeight.w900,
                  color: Colors.white,
                  height: 1.2,
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(l10n.translate('deskPlanTagline'),
                style: TextStyle(fontFamily: 'Cairo', fontSize: 13.5, color: textOn.withAlpha(200))),
            const SizedBox(height: 22),
            Directionality(
              textDirection: TextDirection.ltr,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisAlignment: ar ? MainAxisAlignment.end : MainAxisAlignment.start,
                children: [
                  Text(
                    _price(),
                    style: const TextStyle(
                        fontFamily: 'Cairo', fontSize: 52, fontWeight: FontWeight.w900, color: Colors.white, height: 1),
                  ),
                  const SizedBox(width: 8),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text('${plan['currency'] ?? 'USD'}',
                        style: const TextStyle(
                            fontFamily: 'Cairo', fontSize: 18, fontWeight: FontWeight.w800, color: _Lux.gold)),
                  ),
                ],
              ),
            ),
            Text(l10n.translate('deskPlanPeriod', params: {'days': days}),
                style: TextStyle(fontFamily: 'Cairo', fontSize: 12.5, color: textOn.withAlpha(170))),
            const SizedBox(height: 22),
            Container(height: 1, decoration: const BoxDecoration(gradient: _Lux.goldFoil)),
            const SizedBox(height: 18),
            for (final f in features)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  children: [
                    Container(
                      width: 22,
                      height: 22,
                      decoration: const BoxDecoration(shape: BoxShape.circle, gradient: _Lux.goldFoil),
                      child: const Icon(Icons.check_rounded, size: 15, color: _Lux.onyx),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(f,
                          style: const TextStyle(
                              fontFamily: 'Cairo', fontSize: 14, fontWeight: FontWeight.w600, color: Colors.white)),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 22),
            if (active) ...[
              _StatusChip(
                icon: isTrial ? Icons.hourglass_top_rounded : Icons.verified_rounded,
                text: l10n.translate(isTrial ? 'deskPlanTrialUntil' : 'deskPlanActiveUntil', params: {
                  'date': end == null ? '' : '${end.year}/${end.month}/${end.day}',
                }),
              ),
              const SizedBox(height: 16),
              _GoldButton(label: l10n.translate('deskPlanEnter'), icon: Icons.login_rounded, onTap: onEnter),
              if (isTrial && selling) ...[
                const SizedBox(height: 10),
                _GhostButton(label: l10n.translate('deskPlanSubscribe'), onTap: onSubscribe),
              ],
            ] else if (pending) ...[
              _StatusChip(icon: Icons.hourglass_top_rounded, text: l10n.translate('deskPlanPending')),
            ] else if (!selling) ...[
              _StatusChip(icon: Icons.pause_circle_outline_rounded, text: l10n.translate('deskPlanPaused')),
            ] else ...[
              _GoldButton(
                label: l10n.translate('deskPlanSubscribe'),
                icon: Icons.workspace_premium_rounded,
                onTap: busy ? null : onSubscribe,
              ),
              if (trialOpen) ...[
                const SizedBox(height: 10),
                _GhostButton(
                  label: l10n.translate('deskPlanTrial', params: {'days': trialDays}),
                  onTap: busy ? null : onTrial,
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: Colors.white.withAlpha(22),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: _Lux.gold.withAlpha(120)),
        ),
        child: Row(
          children: [
            Icon(icon, color: _Lux.gold, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(text,
                  style: const TextStyle(
                      fontFamily: 'Cairo', fontSize: 13.5, fontWeight: FontWeight.w700, color: Colors.white)),
            ),
          ],
        ),
      );
}

class _GoldButton extends StatefulWidget {
  const _GoldButton({required this.label, required this.icon, required this.onTap});
  final String label;
  final IconData icon;
  final VoidCallback? onTap;

  @override
  State<_GoldButton> createState() => _GoldButtonState();
}

class _GoldButtonState extends State<_GoldButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            height: 56,
            decoration: BoxDecoration(
              gradient: _Lux.goldFoil,
              borderRadius: BorderRadius.circular(16),
              boxShadow: [
                BoxShadow(
                  color: _Lux.gold.withAlpha(_hover ? 110 : 50),
                  blurRadius: _hover ? 26 : 14,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            alignment: Alignment.center,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(widget.icon, color: _Lux.onyx),
                const SizedBox(width: 10),
                Text(widget.label,
                    style: const TextStyle(
                        fontFamily: 'Cairo', fontSize: 16, fontWeight: FontWeight.w900, color: _Lux.onyx)),
              ],
            ),
          ),
        ),
      );
}

class _GhostButton extends StatelessWidget {
  const _GhostButton({required this.label, required this.onTap});
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: double.infinity,
        height: 50,
        child: OutlinedButton(
          onPressed: onTap,
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 44), // the app theme makes buttons full-width
            
            foregroundColor: _Lux.gold,
            side: BorderSide(color: _Lux.gold.withAlpha(160)),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          ),
          child: Text(label, style: const TextStyle(fontFamily: 'Cairo', fontSize: 14.5, fontWeight: FontWeight.w800)),
        ),
      );
}

/// «التوظيف»: invitations of merchants to work on this computer.
class _EmploymentButton extends StatefulWidget {
  const _EmploymentButton({required this.pending, required this.dark, required this.onTap});
  final int pending;
  final bool dark;
  final VoidCallback onTap;

  @override
  State<_EmploymentButton> createState() => _EmploymentButtonState();
}

class _EmploymentButtonState extends State<_EmploymentButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final dark = widget.dark;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: dark ? Colors.white.withAlpha(_hover ? 18 : 10) : Colors.white.withAlpha(_hover ? 255 : 220),
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: _Lux.goldDeep.withAlpha(_hover ? 200 : 110), width: 1.2),
            boxShadow: [
              BoxShadow(
                color: (dark ? Colors.black : _Lux.garnet).withAlpha(_hover ? 70 : 30),
                blurRadius: _hover ? 26 : 14,
                offset: const Offset(0, 10),
              ),
            ],
          ),
          child: Row(
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  gradient: const LinearGradient(colors: [_Lux.wine, _Lux.garnet]),
                ),
                child: const Icon(Icons.badge_rounded, color: _Lux.gold, size: 28),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(l10n.translate('deskEmploymentTitle'),
                        style: TextStyle(
                            fontFamily: 'Cairo', fontSize: 17, fontWeight: FontWeight.w900, color: AppColors.textPrimary)),
                    Text(l10n.translate('deskEmploymentBody'),
                        style: TextStyle(fontFamily: 'Cairo', fontSize: 12.5, color: AppColors.textSecondary, height: 1.5)),
                  ],
                ),
              ),
              if (widget.pending > 0)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(color: _Lux.wine, borderRadius: BorderRadius.circular(12)),
                  child: Text('${widget.pending}',
                      style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w900, color: Colors.white)),
                ),
              const SizedBox(width: 8),
              AnimatedSlide(
                duration: const Duration(milliseconds: 180),
                offset: Offset(_hover ? -0.15 : 0, 0),
                child: Icon(
                  Directionality.of(context) == TextDirection.rtl
                      ? Icons.arrow_back_ios_new_rounded
                      : Icons.arrow_forward_ios_rounded,
                  size: 18,
                  color: _Lux.goldDeep,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InfoPanel extends StatelessWidget {
  const _InfoPanel({required this.desk, required this.dark});
  final Map<String, dynamic> desk;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final rejected = desk['last_rejected'] is Map ? desk['last_rejected'] as Map : null;
    Widget line(IconData icon, String key) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 7),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 20, color: _Lux.goldDeep),
              const SizedBox(width: 12),
              Expanded(
                child: Text(l10n.translate(key),
                    style: TextStyle(fontFamily: 'Cairo', fontSize: 13, height: 1.6, color: AppColors.textSecondary)),
              ),
            ],
          ),
        );
    return Container(
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: dark ? Colors.white.withAlpha(8) : Colors.white.withAlpha(200),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: dark ? Colors.white.withAlpha(20) : const Color(0xFFE7DCD3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.translate('deskInfoTitle'),
              style: TextStyle(fontFamily: 'Cairo', fontSize: 15, fontWeight: FontWeight.w900, color: AppColors.textPrimary)),
          const SizedBox(height: 8),
          line(Icons.desktop_windows_outlined, 'deskInfoBusinessOnly'),
          line(Icons.phone_iphone_rounded, 'deskInfoPhonePlan'),
          line(Icons.groups_2_outlined, 'deskInfoEmployees'),
          line(Icons.verified_user_outlined, 'deskInfoVerify'),
          if (rejected != null) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.danger.withAlpha(18),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Text(
                l10n.translate('deskPlanRejected', params: {'reason': '${rejected['reason'] ?? ''}'}),
                style: const TextStyle(fontFamily: 'Cairo', fontSize: 12.5, color: AppColors.danger),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

String _amount(Object? price) {
  final v = price is num ? price : num.tryParse('$price') ?? 0;
  return v == v.roundToDouble() ? '${v.toInt()}' : v.toStringAsFixed(2);
}

class _PaymentPanel extends ConsumerWidget {
  const _PaymentPanel({
    required this.plan,
    required this.ar,
    required this.dark,
    required this.proofs,
    required this.busy,
    required this.onPick,
    required this.onRemove,
    required this.onSend,
    required this.onCancel,
  });

  final Map<String, dynamic> plan;
  final bool ar;
  final bool dark;
  final List<PlatformFile> proofs;
  final bool busy;
  final VoidCallback onPick;
  final ValueChanged<PlatformFile> onRemove;
  final VoidCallback onSend;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final pm = PaymentMethodsConfig.fromJson(
      ref.watch(platformControlsProvider).valueOrNull?.paymentMethods ?? const {},
    );
    final accounts = pm.accounts.where((a) => a.enabled).toList();
    return Container(
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: dark ? Colors.white.withAlpha(10) : Colors.white,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: _Lux.goldDeep.withAlpha(110)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(l10n.translate('deskPayTitle'),
                    style: TextStyle(
                        fontFamily: 'Cairo', fontSize: 16, fontWeight: FontWeight.w900, color: AppColors.textPrimary)),
              ),
              IconButton(onPressed: onCancel, icon: const Icon(Icons.close_rounded)),
            ],
          ),
          Text(
            l10n.translate('deskPayAmount', params: {
              'amount': _amount(plan['price']),
              'currency': '${plan['currency'] ?? ''}',
            }),
            style: const TextStyle(fontFamily: 'Cairo', fontSize: 13, fontWeight: FontWeight.w700, color: _Lux.goldDeep),
          ),
          const SizedBox(height: 12),
          if (!pm.bankTransfer)
            Text(l10n.translate('deskPayBankOff'),
                style: const TextStyle(fontFamily: 'Cairo', color: AppColors.danger))
          else ...[
            for (final a in accounts)
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: dark ? Colors.white.withAlpha(8) : const Color(0xFFF8F3EE),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.account_balance_rounded, size: 20, color: _Lux.wine),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(a.title,
                              style: TextStyle(
                                  fontFamily: 'Cairo', fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
                          Text(a.holder,
                              style: TextStyle(fontFamily: 'Cairo', fontSize: 12, color: AppColors.textSecondary)),
                        ],
                      ),
                    ),
                    SelectableText(a.number,
                        style: TextStyle(
                            fontFamily: 'Cairo', fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
                    IconButton(
                      tooltip: l10n.translate('copy'),
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      onPressed: () => Clipboard.setData(ClipboardData(text: a.number)),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final f in proofs)
                  InputChip(
                    label: Text(f.name, style: const TextStyle(fontFamily: 'Cairo', fontSize: 12)),
                    onDeleted: () => onRemove(f),
                  ),
                ActionChip(
                  avatar: const Icon(Icons.upload_file_rounded, size: 18),
                  label: Text(l10n.translate('deskPayAttach'), style: const TextStyle(fontFamily: 'Cairo')),
                  onPressed: busy ? null : onPick,
                ),
              ],
            ),
            const SizedBox(height: 14),
            SizedBox(
              height: 50,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
            minimumSize: const Size(0, 44), // the app theme makes buttons full-width
            
                  backgroundColor: _Lux.wine,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                onPressed: busy ? null : onSend,
                icon: busy
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.send_rounded),
                label: Text(l10n.translate('deskPaySend'),
                    style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800)),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
