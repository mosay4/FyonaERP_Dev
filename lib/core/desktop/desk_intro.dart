import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../backup/presentation/operation_motion.dart' show playMotionSound;
import 'desk_glass.dart';
import 'desktop_edition.dart';
import 'desktop_frame.dart' show DeskColors;

/// The computer edition's opening (owner 11-12): liver red, the FYONA mark
/// and a soft sound — once every 3 days, never on phones. A click or any
/// key skips it.
class DeskIntroGate extends StatefulWidget {
  const DeskIntroGate({super.key, required this.child});
  final Widget child;

  static const _key = 'desk_intro_shown_at';
  static const every = Duration(days: 3);

  /// Whether the intro is due (pure, for tests).
  static bool due(DateTime? last, DateTime now) => last == null || now.difference(last) >= every;

  @override
  State<DeskIntroGate> createState() => _DeskIntroGateState();
}

class _DeskIntroGateState extends State<DeskIntroGate> with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 3600));
  bool _show = false;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    if (!DesktopEdition.enabled) {
      _done = true;
      return;
    }
    // Decided before the first frame paints the app (no flash of it).
    _show = true;
    unawaited(_decide());
  }

  Future<void> _decide() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final last = DateTime.tryParse(prefs.getString(DeskIntroGate._key) ?? '');
      final now = DateTime.now();
      if (!DeskIntroGate.due(last, now)) {
        if (mounted) setState(() => _finish());
        return;
      }
      await prefs.setString(DeskIntroGate._key, now.toIso8601String());
    } catch (_) {}
    if (!mounted) return;
    unawaited(playMotionSound('audio/desk_intro.wav', volume: .55));
    _c.forward().whenComplete(() {
      if (mounted) setState(_finish);
    });
  }

  void _finish() {
    _show = false;
    _done = true;
  }

  void _skip() {
    if (_done) return;
    _c.stop();
    setState(_finish);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_done || !_show) return widget.child;
    return Stack(
      textDirection: TextDirection.ltr,
      children: [
        // The app builds underneath so it is ready when the curtain lifts.
        Positioned.fill(child: widget.child),
        Positioned.fill(
          child: Focus(
            autofocus: true,
            onKeyEvent: (_, _) {
              _skip();
              return KeyEventResult.handled;
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _skip,
              // Above the app's Navigator: its own Material for text styles.
              child: Material(
                type: MaterialType.transparency,
                child: AnimatedBuilder(animation: _c, builder: (context, _) => _IntroScene(t: _c.value)),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _IntroScene extends StatelessWidget {
  const _IntroScene({required this.t});
  final double t;

  static double _seg(double t, double a, double b, [Curve curve = Curves.easeOutCubic]) =>
      curve.transform(((t - a) / (b - a)).clamp(0.0, 1.0));

  @override
  Widget build(BuildContext context) {
    // 0–.15 glow in · .10–.42 ring draws · .30–.50 mark lands · .42–.66
    // letters · .55–.72 tagline · .86–1 curtain lifts.
    final lift = _seg(t, .86, 1, Curves.easeInCubic);
    final glow = _seg(t, 0, .18);
    final ring = _seg(t, .10, .42, Curves.easeInOutCubic);
    final mark = _seg(t, .30, .50, Curves.elasticOut);
    final tag = _seg(t, .55, .72);
    const word = 'FYONA';
    return Opacity(
      opacity: 1 - lift,
      child: Transform.scale(
        scale: 1 + lift * .06,
        child: DecoratedBox(
          decoration: const BoxDecoration(
            gradient: RadialGradient(
              radius: 1.1,
              colors: [DeskColors.garnet, DeskColors.blood, DeskColors.liver, DeskColors.ink],
              stops: [0, .35, .7, 1],
            ),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              // Rising light behind the mark.
              Opacity(
                opacity: glow,
                child: Container(
                  width: 620 + 120 * glow,
                  height: 620 + 120 * glow,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(colors: [
                      const Color(0xFFFF8FA3).withValues(alpha: .38),
                      Colors.transparent,
                    ]),
                  ),
                ),
              ),
              // Drifting glass particles.
              CustomPaint(size: Size.infinite, painter: _Particles(t)),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 190,
                    height: 190,
                    child: CustomPaint(
                      painter: _Ring(ring),
                      child: Center(
                        child: Transform.scale(
                          scale: .4 + .6 * mark,
                          child: Opacity(
                            opacity: mark.clamp(0.0, 1.0),
                            child: Container(
                              width: 118,
                              height: 118,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: [Colors.white.withValues(alpha: .34), Colors.white.withValues(alpha: .08)],
                                ),
                                border: Border.all(color: Colors.white.withValues(alpha: .7), width: 1.4),
                                boxShadow: [
                                  BoxShadow(color: Colors.black.withValues(alpha: .35), blurRadius: 40, offset: const Offset(0, 16)),
                                ],
                              ),
                              child: Text('F', style: DeskGlass.text(64, weight: FontWeight.w900, height: 1)),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 34),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    textDirection: TextDirection.ltr,
                    children: [
                      for (var i = 0; i < word.length; i++)
                        Builder(builder: (_) {
                          final v = _seg(t, .42 + i * .045, .56 + i * .045);
                          return Opacity(
                            opacity: v,
                            child: Transform.translate(
                              offset: Offset(0, 26 * (1 - v)),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 7),
                                child: Text(word[i],
                                    style: DeskGlass.text(58, weight: FontWeight.w900, height: 1)
                                        .copyWith(letterSpacing: 4)),
                              ),
                            ),
                          );
                        }),
                    ],
                  ),
                  const SizedBox(height: 18),
                  Opacity(
                    opacity: tag,
                    child: Transform.translate(
                      offset: Offset(0, 12 * (1 - tag)),
                      child: Column(children: [
                        Container(
                          width: 160 * tag,
                          height: 1.4,
                          color: Colors.white.withValues(alpha: .6),
                        ),
                        const SizedBox(height: 14),
                        Text('نسخة الكمبيوتر  ·  DESKTOP EDITION',
                            textDirection: TextDirection.rtl,
                            style: DeskGlass.text(15, weight: FontWeight.w700, alpha: .82)
                                .copyWith(letterSpacing: 1.5)),
                      ]),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Ring extends CustomPainter {
  _Ring(this.p);
  final double p;

  @override
  void paint(Canvas canvas, Size size) {
    if (p <= 0) return;
    final c = size.center(Offset.zero);
    final r = size.width / 2 - 4;
    final rect = Rect.fromCircle(center: c, radius: r);
    canvas.drawCircle(c, r, Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = Colors.white.withValues(alpha: .12 * p));
    canvas.drawArc(
      rect,
      -math.pi / 2,
      2 * math.pi * p,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = 3
        ..shader = SweepGradient(
          colors: [Colors.white.withValues(alpha: .1), Colors.white, const Color(0xFFFFD9DF)],
          transform: const GradientRotation(-math.pi / 2),
        ).createShader(rect),
    );
    // The bright head of the stroke.
    final a = -math.pi / 2 + 2 * math.pi * p;
    if (p < 1) {
      canvas.drawCircle(Offset(c.dx + r * math.cos(a), c.dy + r * math.sin(a)), 5,
          Paint()..color = Colors.white..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4));
    }
  }

  @override
  bool shouldRepaint(_Ring old) => old.p != p;
}

class _Particles extends CustomPainter {
  _Particles(this.t);
  final double t;
  static final _seeds = List.generate(38, (i) {
    final r = math.Random(i * 7919);
    return (r.nextDouble(), r.nextDouble(), 1.5 + r.nextDouble() * 3.5, .3 + r.nextDouble() * .7);
  });

  @override
  void paint(Canvas canvas, Size size) {
    final fade = (t / .2).clamp(0.0, 1.0);
    for (final (x, y, s, speed) in _seeds) {
      final dy = (y - t * speed * .35) % 1.0;
      final p = Offset(x * size.width, dy * size.height);
      canvas.drawCircle(
        p,
        s,
        Paint()
          ..color = Colors.white.withValues(alpha: .22 * fade * (0.4 + 0.6 * math.sin(math.pi * dy)))
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2),
      );
    }
  }

  @override
  bool shouldRepaint(_Particles old) => old.t != t;
}
