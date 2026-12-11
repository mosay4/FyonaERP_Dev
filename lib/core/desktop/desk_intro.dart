import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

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
  static bool due(DateTime? last, DateTime now) =>
      last == null || now.difference(last) >= every;

  @override
  State<DeskIntroGate> createState() => _DeskIntroGateState();
}

class _DeskIntroGateState extends State<DeskIntroGate>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 4400),
  );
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
                child: AnimatedBuilder(
                  animation: _c,
                  builder: (context, _) => _IntroScene(t: _c.value),
                ),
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

  static double _seg(
    double t,
    double a,
    double b, [
    Curve curve = Curves.easeOutCubic,
  ]) => curve.transform(((t - a) / (b - a)).clamp(0.0, 1.0));

  @override
  Widget build(BuildContext context) {
    // 0–.18 light rises · .04–.36 particles gather, rings draw · .30 flash ·
    // .30–.56 logo focuses in · .50–.70 sweep + orbit · .52–.74 FYONA ERP ·
    // .88–1 curtain lifts.
    final lift = _seg(t, .88, 1, Curves.easeInCubic);
    final glow = _seg(t, 0, .18);
    final words = _seg(t, .52, .74, Curves.easeOutQuart);
    final erp = _seg(t, .62, .78, Curves.easeOutBack);
    final line = _seg(t, .68, .84, Curves.easeInOutCubic);
    return Opacity(
      opacity: 1 - lift,
      child: Transform.scale(
        scale: 1 + lift * .08,
        child: DecoratedBox(
          decoration: const BoxDecoration(
            gradient: RadialGradient(
              radius: 1.15,
              colors: [
                DeskColors.garnet,
                DeskColors.blood,
                DeskColors.liver,
                DeskColors.ink,
              ],
              stops: [0, .32, .68, 1],
            ),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              // Slow light beams turning behind the mark.
              Opacity(
                opacity: glow * .9,
                child: Transform.rotate(
                  angle: t * math.pi * .5,
                  child: SizedBox.square(
                    dimension: 1400,
                    child: CustomPaint(painter: _Beams()),
                  ),
                ),
              ),
              Opacity(
                opacity: glow,
                child: Container(
                  width: 560 + 160 * glow,
                  height: 560 + 160 * glow,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [
                        const Color(0xFFFF8FA3).withValues(alpha: .34),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
              ),
              CustomPaint(size: Size.infinite, painter: _Particles(t)),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(width: 320, height: 320, child: _LogoMark(t: t)),
                  const SizedBox(height: 30),
                  // FYONA (white) + ERP (liver on a light chip so it reads on red).
                  Opacity(
                    opacity: words,
                    child: Transform.translate(
                      offset: Offset(0, 22 * (1 - words)),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        textDirection: TextDirection.ltr,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          ImageFiltered(
                            imageFilter: ui.ImageFilter.blur(
                              sigmaX: 8 * (1 - words),
                              sigmaY: 8 * (1 - words),
                            ),
                            child: Text(
                              'FYONA',
                              style:
                                  DeskGlass.text(
                                    62,
                                    weight: FontWeight.w900,
                                    height: 1,
                                  ).copyWith(
                                    letterSpacing: 10 + 22 * (1 - words),
                                    shadows: [
                                      Shadow(
                                        color: Colors.black.withValues(
                                          alpha: .35,
                                        ),
                                        blurRadius: 18,
                                        offset: const Offset(0, 6),
                                      ),
                                    ],
                                  ),
                            ),
                          ),
                          SizedBox(width: 14 + 30 * (1 - erp.clamp(0.0, 1.0))),
                          Opacity(
                            opacity: erp.clamp(0.0, 1.0),
                            child: Transform.scale(
                              scale: .7 + .3 * erp,
                              child: Container(
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  8,
                                  14,
                                  8,
                                ),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(14),
                                  gradient: const LinearGradient(
                                    colors: [Colors.white, Color(0xFFF3E3D3)],
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black.withValues(
                                        alpha: .35,
                                      ),
                                      blurRadius: 20,
                                      offset: const Offset(0, 8),
                                    ),
                                  ],
                                ),
                                child: Text(
                                  'ERP',
                                  style:
                                      DeskGlass.text(
                                        40,
                                        weight: FontWeight.w900,
                                        height: 1,
                                      ).copyWith(
                                        color: DeskColors.liver,
                                        letterSpacing: 5,
                                      ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 22),
                  Container(
                    width: 300 * line,
                    height: 2,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(2),
                      gradient: LinearGradient(
                        colors: [
                          Colors.white.withValues(alpha: 0),
                          Colors.white.withValues(alpha: .85),
                          Colors.white.withValues(alpha: 0),
                        ],
                      ),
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

/// The company logo's entrance: two rings draw in opposite directions, a
/// flash, the black disc lands, the logo comes into focus, a light sweep
/// crosses it and a bright point orbits the ring.
class _LogoMark extends StatelessWidget {
  const _LogoMark({required this.t});
  final double t;

  static double _seg(
    double t,
    double a,
    double b, [
    Curve curve = Curves.easeOutCubic,
  ]) => curve.transform(((t - a) / (b - a)).clamp(0.0, 1.0));

  @override
  Widget build(BuildContext context) {
    final ring = _seg(t, .04, .34, Curves.easeInOutCubic);
    final flash = _seg(t, .28, .34) * (1 - _seg(t, .34, .48));
    final disc = _seg(t, .30, .48, Curves.easeOutBack);
    final focus = _seg(t, .34, .58, Curves.easeOutCubic);
    final sweep = _seg(t, .54, .72, Curves.easeInOut);
    final ripple = _seg(t, .34, .70, Curves.easeOut);
    final orbit = _seg(t, .46, .92, Curves.easeInOutSine);
    const d = 190.0;
    return Stack(
      alignment: Alignment.center,
      children: [
        if (ripple > 0 && ripple < 1)
          for (final k in [0.0, .25])
            Builder(
              builder: (_) {
                final r = ((ripple - k) / (1 - k)).clamp(0.0, 1.0);
                return Container(
                  width: d + 150 * r,
                  height: d + 150 * r,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: Colors.white.withValues(alpha: .4 * (1 - r)),
                      width: 1.6,
                    ),
                  ),
                );
              },
            ),
        SizedBox.square(
          dimension: 262,
          child: CustomPaint(painter: _Ring(ring, orbit: orbit)),
        ),
        SizedBox.square(
          dimension: 226,
          child: CustomPaint(painter: _Ring(ring, reverse: true)),
        ),
        // The flash the disc lands in.
        if (flash > 0)
          Container(
            width: 120 + 220 * flash,
            height: 120 + 220 * flash,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  Colors.white.withValues(alpha: .9 * flash),
                  const Color(0xFFFFB3C0).withValues(alpha: .4 * flash),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        Transform.scale(
          scale: disc.clamp(0.0, 1.2),
          child: Container(
            width: d,
            height: d,
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: const RadialGradient(
                colors: [Color(0xFF262022), Colors.black],
                radius: .85,
              ),
              border: Border.all(
                color: Colors.white.withValues(alpha: .55),
                width: 1.4,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: .5),
                  blurRadius: 50,
                  offset: const Offset(0, 20),
                ),
                BoxShadow(
                  color: const Color(
                    0xFFFF8FA3,
                  ).withValues(alpha: .4 * disc.clamp(0.0, 1.0)),
                  blurRadius: 80,
                  spreadRadius: 4,
                ),
              ],
            ),
            child: ClipOval(
              child: ShaderMask(
                blendMode: BlendMode.srcATop,
                shaderCallback: (rect) => LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    Colors.white.withValues(alpha: 0),
                    Colors.white.withValues(
                      alpha: sweep > 0 && sweep < 1 ? .7 : 0,
                    ),
                    Colors.white.withValues(alpha: 0),
                  ],
                  stops: [
                    (sweep * 1.6 - .5).clamp(0.0, 1.0),
                    (sweep * 1.6 - .3).clamp(0.0, 1.0),
                    (sweep * 1.6 - .1).clamp(0.0, 1.0),
                  ],
                ).createShader(rect),
                child: Opacity(
                  opacity: focus,
                  child: Transform.scale(
                    scale: 1.3 - .3 * focus,
                    child: ImageFiltered(
                      imageFilter: ui.ImageFilter.blur(
                        sigmaX: 10 * (1 - focus),
                        sigmaY: 10 * (1 - focus),
                      ),
                      child: Image.asset(
                        FyonaLogoBadge.asset,
                        fit: BoxFit.contain,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Soft light beams (a slow searchlight fan) behind the mark.
class _Beams extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final rect = Rect.fromCircle(center: c, radius: size.width / 2);
    canvas.drawCircle(
      c,
      size.width / 2,
      Paint()
        ..shader = SweepGradient(
          colors: [
            for (var i = 0; i < 6; i++) ...[
              Colors.white.withValues(alpha: 0),
              Colors.white.withValues(alpha: .07),
              Colors.white.withValues(alpha: 0),
            ],
          ],
        ).createShader(rect)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 30),
    );
  }

  @override
  bool shouldRepaint(_Beams old) => false;
}

class _Ring extends CustomPainter {
  _Ring(this.p, {this.reverse = false, this.orbit = 0});
  final double p;
  final bool reverse;
  final double orbit;

  @override
  void paint(Canvas canvas, Size size) {
    if (p <= 0) return;
    final c = size.center(Offset.zero);
    final r = size.width / 2 - 4;
    final rect = Rect.fromCircle(center: c, radius: r);
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = Colors.white.withValues(alpha: .12 * p),
    );
    final dir = reverse ? -1.0 : 1.0;
    canvas.drawArc(
      rect,
      reverse ? math.pi / 2 : -math.pi / 2,
      dir * 2 * math.pi * p,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = reverse ? 1.4 : 3
        ..shader = SweepGradient(
          colors: [
            Colors.white.withValues(alpha: .1),
            Colors.white,
            const Color(0xFFFFD9DF),
          ],
          transform: const GradientRotation(-math.pi / 2),
        ).createShader(rect),
    );
    // The bright head of the stroke.
    final a = (reverse ? math.pi / 2 : -math.pi / 2) + dir * 2 * math.pi * p;
    if (orbit > 0 && orbit < 1) {
      final o = -math.pi / 2 + 2 * math.pi * orbit;
      canvas.drawCircle(
        Offset(c.dx + r * math.cos(o), c.dy + r * math.sin(o)),
        4.5,
        Paint()
          ..color = Colors.white
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
      );
    }
    if (p < 1) {
      canvas.drawCircle(
        Offset(c.dx + r * math.cos(a), c.dy + r * math.sin(a)),
        5,
        Paint()
          ..color = Colors.white
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
      );
    }
  }

  @override
  bool shouldRepaint(_Ring old) => old.p != p || old.orbit != orbit;
}

class _Particles extends CustomPainter {
  _Particles(this.t);
  final double t;
  static final _seeds = List.generate(38, (i) {
    final r = math.Random(i * 7919);
    return (
      r.nextDouble(),
      r.nextDouble(),
      1.5 + r.nextDouble() * 3.5,
      .3 + r.nextDouble() * .7,
    );
  });

  @override
  void paint(Canvas canvas, Size size) {
    final fade = (t / .2).clamp(0.0, 1.0);
    for (final (x, y, s, speed) in _seeds) {
      final dy = (y - t * speed * .35) % 1.0;
      // Pulled toward the mark while it forms, then released.
      final pull = math.sin(math.pi * (t / .4).clamp(0.0, 1.0)) * .35;
      final c = size.center(Offset.zero);
      final free = Offset(x * size.width, dy * size.height);
      final p = Offset.lerp(free, c, pull * speed)!;
      canvas.drawCircle(
        p,
        s,
        Paint()
          ..color = Colors.white.withValues(
            alpha: .22 * fade * (0.4 + 0.6 * math.sin(math.pi * dy)),
          )
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2),
      );
    }
  }

  @override
  bool shouldRepaint(_Particles old) => old.t != t;
}
