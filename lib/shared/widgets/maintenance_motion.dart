import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/backup/presentation/operation_motion.dart' show playMotionSound;
import '../../core/theme/app_colors.dart';
import '../providers/platform_controls_provider.dart';

/// Canonical maintenance keys of the Business home tiles (admin catalog keys).
/// The admin panel lists the same keys, so a tile, its route and its inner
/// features can be stopped one by one.
const Map<String, String> kBusinessTileMaintenanceKey = {
  'bizSaleInvoice': 'business/sales',
  'bizPurchaseInvoice': 'business/purchases',
  'bizInvoices': 'business/invoices',
  'bizReturns': 'business/returns',
  'bizCustomers': 'business/customers',
  'bizSuppliers': 'business/suppliers',
  'bizWarehouse': 'business/inventory',
  'bizExpenses': 'business/income-expense',
  'bizTransactions': 'business/transactions',
  'bizEmployees': 'business/employees',
  'bizSara': 'business/ai',
  'bizReconcile': 'business/reconciliation',
};

/// True when [key] (a catalog key such as `business/sales` or a sub-feature
/// `business/sales/print`) is stopped by the admin: whole app, its section,
/// the button itself, or a parent of it.
bool isUnderMaintenance(PlatformControls? ctrl, String key) {
  if (ctrl == null || key.isEmpty) return false;
  if (ctrl.isAppMaintenance) return true;
  final k = key.startsWith('/') ? key.substring(1) : key;
  final section = k.split('/').first;
  if ((section == 'personal' || section == 'business') &&
      ctrl.maintenance[section] == true) {
    return true;
  }
  return ctrl.isFeatureDisabled(k);
}

/// Reads the controls once and, when [key] is under maintenance, plays the
/// maintenance motion and returns true (the caller must not open the screen).
Future<bool> blockIfMaintenance(
  BuildContext context,
  String key, {
  String? label,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  // Only use controls the app already loaded (the maintenance gate keeps them
  // alive): a tap must never be what starts a network fetch.
  final ctrl = container.exists(platformControlsProvider)
      ? container.read(platformControlsProvider).valueOrNull
      : null;
  if (!isUnderMaintenance(ctrl, key)) return false;
  await showMaintenanceMotion(context, label: label);
  return true;
}

/// FYONA maintenance motion: the card slides in with a short "blocked" shake,
/// a wrench tightens over two turning gears, and a caution band runs under
/// it. A ratchet + soft falling chime plays with it (the phone's silent mode
/// still applies). Closes by itself after a few seconds or on tap.
Future<void> showMaintenanceMotion(BuildContext context, {String? label}) {
  HapticFeedback.heavyImpact();
  unawaited(playMotionSound('audio/maintenance_lock.wav', volume: .55));
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'maintenance',
    barrierColor: Colors.black.withAlpha(110),
    transitionDuration: const Duration(milliseconds: 260),
    pageBuilder: (_, _, _) => _MaintenanceMotion(label: label),
    transitionBuilder: (_, anim, _, child) => FadeTransition(
      opacity: CurvedAnimation(parent: anim, curve: Curves.easeOut),
      child: child,
    ),
  );
}

class _MaintenanceMotion extends StatefulWidget {
  final String? label;
  const _MaintenanceMotion({this.label});

  @override
  State<_MaintenanceMotion> createState() => _MaintenanceMotionState();
}

class _MaintenanceMotionState extends State<_MaintenanceMotion>
    with TickerProviderStateMixin {
  late final AnimationController _enter = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 820),
  )..forward();
  late final AnimationController _loop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2400),
  )..repeat();
  Timer? _auto;

  @override
  void initState() {
    super.initState();
    _auto = Timer(const Duration(milliseconds: 3600), () {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  @override
  void dispose() {
    _auto?.cancel();
    _enter.dispose();
    _loop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ar = Localizations.localeOf(context).languageCode == 'ar';
    final name = widget.label?.trim();
    final title = ar ? 'تحت الصيانة' : 'Under maintenance';
    final body = name != null && name.isNotEmpty
        ? (ar
            ? '«$name» متوقف مؤقتاً للصيانة والتحسين، وسيعود قريباً.'
            : '“$name” is paused for maintenance and will be back soon.')
        : (ar
            ? 'هذه الميزة متوقفة مؤقتاً للصيانة والتحسين، وستعود قريباً.'
            : 'This feature is paused for maintenance and will be back soon.');
    const red = AppColors.danger;
    return Center(
      child: AnimatedBuilder(
        animation: Listenable.merge([_enter, _loop]),
        builder: (context, _) {
          final e = _enter.value;
          final pop = Curves.easeOutBack.transform((e / .45).clamp(0, 1));
          // Two quick "no" shakes after the card lands.
          final sh = ((e - .45) / .4).clamp(0.0, 1.0);
          final shake = math.sin(sh * math.pi * 4) * 9 * (1 - sh);
          return Transform.translate(
            offset: Offset(shake, (1 - pop) * 40),
            child: Transform.scale(
              scale: .85 + .15 * pop,
              child: Material(
                color: Colors.transparent,
                child: GestureDetector(
                  onTap: () => Navigator.of(context).maybePop(),
                  child: Container(
                    width: 300,
                    padding: const EdgeInsets.fromLTRB(22, 24, 22, 18),
                    decoration: BoxDecoration(
                      color: AppColors.surface,
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(color: red.withAlpha(90)),
                      boxShadow: [
                        BoxShadow(
                          color: red.withAlpha(60),
                          blurRadius: 30,
                          offset: const Offset(0, 12),
                        ),
                      ],
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 120,
                          height: 104,
                          child: CustomPaint(
                            painter: _GearsPainter(
                              turn: _loop.value,
                              wrench: e,
                              color: red,
                              soft: red.withAlpha(40),
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: SizedBox(
                            height: 8,
                            width: double.infinity,
                            child: CustomPaint(
                              painter: _CautionPainter(_loop.value, red),
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),
                        Text(
                          title,
                          style: const TextStyle(
                            fontFamily: 'Cairo',
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: red,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          body,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontFamily: 'Cairo',
                            fontSize: 12.5,
                            height: 1.6,
                            color: AppColors.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 14),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton(
                            style: FilledButton.styleFrom(
                              backgroundColor: red,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                              ),
                            ),
                            onPressed: () => Navigator.of(context).maybePop(),
                            child: Text(
                              ar ? 'حسناً' : 'OK',
                              style: const TextStyle(
                                fontFamily: 'Cairo',
                                fontWeight: FontWeight.w800,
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
          );
        },
      ),
    );
  }
}

class _GearsPainter extends CustomPainter {
  final double turn;
  final double wrench;
  final Color color;
  final Color soft;
  _GearsPainter({
    required this.turn,
    required this.wrench,
    required this.color,
    required this.soft,
  });

  void _gear(Canvas c, Offset o, double r, int teeth, double angle, Paint p) {
    final path = Path();
    for (var i = 0; i < teeth * 2; i++) {
      final a = angle + i * math.pi / teeth;
      final rr = i.isEven ? r : r * .78;
      final a2 = a + math.pi / teeth;
      final p1 = o + Offset(math.cos(a), math.sin(a)) * rr;
      final p2 = o + Offset(math.cos(a2), math.sin(a2)) * rr;
      if (i == 0) {
        path.moveTo(p1.dx, p1.dy);
      } else {
        path.lineTo(p1.dx, p1.dy);
      }
      path.lineTo(p2.dx, p2.dy);
    }
    path.close();
    c.drawPath(path, p);
    c.drawCircle(o, r * .3, Paint()..color = Colors.white.withAlpha(230));
  }

  @override
  void paint(Canvas canvas, Size size) {
    final big = Offset(size.width * .42, size.height * .55);
    final small = Offset(size.width * .78, size.height * .3);
    final a = turn * 2 * math.pi;
    _gear(canvas, big, 34, 10, a, Paint()..color = soft);
    _gear(canvas, small, 19, 8, -a * 1.8, Paint()..color = color.withAlpha(110));
    // Wrench: swings in, then "tightens" twice.
    final t = wrench.clamp(0.0, 1.0);
    final swing = Curves.easeOutCubic.transform((t / .5).clamp(0, 1));
    final tight = math.sin(((t - .45) / .55).clamp(0, 1) * math.pi * 2) * .22;
    canvas.save();
    canvas.translate(big.dx, big.dy);
    canvas.rotate(-.9 + swing * .9 + tight);
    final paint = Paint()
      ..color = color
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 9;
    canvas.drawLine(const Offset(-30, 26), const Offset(6, -10), paint);
    final head = Paint()..color = color;
    canvas.drawCircle(const Offset(12, -16), 13, head);
    canvas.drawRect(
      Rect.fromCenter(center: const Offset(17, -21), width: 10, height: 12),
      Paint()..color = AppColors.surface,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GearsPainter old) =>
      old.turn != turn || old.wrench != wrench;
}

class _CautionPainter extends CustomPainter {
  final double t;
  final Color color;
  _CautionPainter(this.t, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = color.withAlpha(30));
    final p = Paint()..color = color;
    const w = 14.0;
    final shift = (t * w * 4) % (w * 2);
    for (var x = -w * 2 + shift; x < size.width + w; x += w * 2) {
      final path = Path()
        ..moveTo(x, size.height)
        ..lineTo(x + w * .6, 0)
        ..lineTo(x + w * 1.6, 0)
        ..lineTo(x + w, size.height)
        ..close();
      canvas.drawPath(path, p);
    }
  }

  @override
  bool shouldRepaint(_CautionPainter old) => old.t != t;
}

/// Red wrench badge placed on a tile's icon corner while it is stopped.
class MaintenanceBadge extends StatelessWidget {
  const MaintenanceBadge({super.key});

  @override
  Widget build(BuildContext context) => Container(
        width: 18,
        height: 18,
        decoration: BoxDecoration(
          color: AppColors.danger,
          shape: BoxShape.circle,
          border: Border.all(color: AppColors.surface, width: 1.5),
        ),
        child: const Icon(Icons.build_rounded, size: 10, color: Colors.white),
      );
}
