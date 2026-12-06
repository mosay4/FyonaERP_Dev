import 'dart:math' as math;

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart' as intl;

import 'gold_sounds.dart';

/// FYONA GOLD identity: burgundy with gold accents, readable in the black and
/// the white themes alike.
abstract final class GoldTheme {
  static const burgundy = Color(0xFF6B1027);
  static const burgundyDeep = Color(0xFF2B0710);
  static const gold = Color(0xFFD4AF37);
  static const goldLight = Color(0xFFF4E3A1);
  static const goldDeep = Color(0xFF9C7A1C);
  static const up = Color(0xFF2EBD85);
  static const down = Color(0xFFE5484D);

  static bool dark(BuildContext c) => Theme.of(c).brightness == Brightness.dark;

  static Color surface(BuildContext c) => dark(c) ? const Color(0xFF1A1316) : Colors.white;
  static Color page(BuildContext c) => dark(c) ? const Color(0xFF120D0F) : const Color(0xFFF7F3EE);
  static Color text(BuildContext c) => dark(c) ? const Color(0xFFF6EFE6) : const Color(0xFF2A1218);
  static Color muted(BuildContext c) => dark(c) ? const Color(0xFFB9A9AE) : const Color(0xFF7D6A70);
  static Color line(BuildContext c) =>
      dark(c) ? gold.withValues(alpha: .18) : burgundy.withValues(alpha: .12);
  static Color accent(BuildContext c) => dark(c) ? gold : burgundy;

  static const heroGradient = LinearGradient(
    begin: Alignment.topRight,
    end: Alignment.bottomLeft,
    colors: [Color(0xFF7A1530), burgundyDeep],
  );

  static const goldGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [goldLight, gold, goldDeep],
  );

  static TextStyle style(BuildContext c,
          {double size = 14, FontWeight weight = FontWeight.w600, Color? color, double? height}) =>
      TextStyle(fontFamily: 'Cairo', fontSize: size, fontWeight: weight, color: color ?? text(c), height: height);
}

/// Arabic or English by the app language (the section is bilingual).
String gt(BuildContext c, String ar, String en) =>
    Localizations.localeOf(c).languageCode == 'ar' ? ar : en;

String goldMoney(num v, String currency, {int? digits}) {
  final d = digits ?? (v.abs() >= 1000 ? 0 : 2);
  return '${intl.NumberFormat.decimalPatternDigits(locale: 'en', decimalDigits: d).format(v)} $currency';
}

String goldGrams(num g) => '${intl.NumberFormat.decimalPatternDigits(locale: 'en', decimalDigits: g % 1 == 0 ? 0 : 2).format(g)} g';

/// «قبل دقيقة / 5 m ago»: the age of a price, always shown next to it.
String goldAge(BuildContext c, DateTime at) {
  final s = DateTime.now().toUtc().difference(at.toUtc()).inSeconds;
  if (s < 60) return gt(c, 'قبل ${math.max(s, 1)} ث', '${math.max(s, 1)} s ago');
  if (s < 3600) return gt(c, 'قبل ${s ~/ 60} د', '${s ~/ 60} min ago');
  if (s < 86400) return gt(c, 'قبل ${s ~/ 3600} س', '${s ~/ 3600} h ago');
  return intl.DateFormat('yyyy/MM/dd HH:mm').format(at.toLocal());
}

/// A card with a thin gold edge.
class GoldCard extends StatelessWidget {
  const GoldCard({super.key, required this.child, this.padding = const EdgeInsets.all(16), this.onTap});
  final Widget child;
  final EdgeInsets padding;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: GoldTheme.surface(context),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: GoldTheme.line(context)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(onTap: onTap, child: Padding(padding: padding, child: child)),
    );
  }
}

/// A slow light sweep across gold surfaces (the section's motion signature).
class GoldShimmer extends StatefulWidget {
  const GoldShimmer({super.key, required this.child, this.enabled = true});
  final Widget child;
  final bool enabled;

  @override
  State<GoldShimmer> createState() => _GoldShimmerState();
}

class _GoldShimmerState extends State<GoldShimmer> with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 3200));

  @override
  void initState() {
    super.initState();
    if (widget.enabled) _c.repeat();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled || MediaQuery.of(context).disableAnimations) return widget.child;
    return AnimatedBuilder(
      animation: _c,
      child: widget.child,
      builder: (_, child) => ShaderMask(
        blendMode: BlendMode.srcATop,
        shaderCallback: (r) {
          final x = -1.5 + 3 * _c.value;
          return LinearGradient(
            begin: Alignment(x - .4, -1),
            end: Alignment(x + .4, 1),
            colors: const [Color(0x00FFFFFF), Color(0x55FFF6D5), Color(0x00FFFFFF)],
          ).createShader(r);
        },
        child: child,
      ),
    );
  }
}

/// The gold ingot mark (drawn, no image asset).
class GoldMark extends StatelessWidget {
  const GoldMark({super.key, this.size = 44});
  final double size;

  @override
  Widget build(BuildContext context) => CustomPaint(size: Size.square(size), painter: _IngotPainter());
}

class _IngotPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size s) {
    final w = s.width, h = s.height;
    final top = Path()
      ..moveTo(w * .28, h * .30)
      ..lineTo(w * .72, h * .30)
      ..lineTo(w * .86, h * .55)
      ..lineTo(w * .14, h * .55)
      ..close();
    final front = Path()
      ..moveTo(w * .14, h * .55)
      ..lineTo(w * .86, h * .55)
      ..lineTo(w * .94, h * .76)
      ..lineTo(w * .06, h * .76)
      ..close();
    canvas.drawPath(front, Paint()..shader = GoldTheme.goldGradient.createShader(Offset.zero & s));
    canvas.drawPath(
        top,
        Paint()
          ..shader = const LinearGradient(colors: [Color(0xFFFFF3C4), GoldTheme.gold])
              .createShader(Offset.zero & s));
    canvas.drawPath(
        front,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = w * .02
          ..color = GoldTheme.goldDeep.withValues(alpha: .6));
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// The section's sounds (rise, fall, opportunity, alert, open). Quiet, short,
/// and only when the user acts or asked for an alert.
abstract final class GoldSfx {
  static AudioPlayer? _p;

  /// Tests (no audio plugin) turn the sounds off.
  static bool muted = false;

  static Future<void> play(String name) async {
    if (muted) return;
    try {
      final p = _p ??= AudioPlayer();
      await p.stop();
      await p.play(DeviceFileSource(await GoldSounds.file(name)), volume: .7);
    } catch (_) {}
  }
}
