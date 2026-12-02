import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../theme/app_colors.dart';

/// First-time explainers (owner, 02-12): the screen dims, the explained
/// button glows in a soft spotlight, an animated drawing plays and the points
/// come in one after the other, slowly. «تخطي» always works.
///
/// Every tour runs once per device: [FyonaTour.maybeRun] remembers it.

const _font = 'Cairo';

/// Marks a widget a tour can point at. Adds no gesture and no layout.
class TourAnchor extends StatefulWidget {
  const TourAnchor({super.key, required this.id, required this.child});
  final String id;
  final Widget child;

  static final Map<String, GlobalKey> _keys = {};

  /// Where [id] is on screen now, or null when it is not shown.
  static Rect? rectOf(String id) {
    final ctx = _keys[id]?.currentContext;
    final box = ctx?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  @override
  State<TourAnchor> createState() => _TourAnchorState();
}

class _TourAnchorState extends State<TourAnchor> {
  final _key = GlobalKey();

  @override
  void initState() {
    super.initState();
    TourAnchor._keys[widget.id] = _key;
  }

  @override
  void dispose() {
    if (TourAnchor._keys[widget.id] == _key) TourAnchor._keys.remove(widget.id);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      KeyedSubtree(key: _key, child: widget.child);
}

/// One page of a tour.
class TourStep {
  const TourStep({
    required this.title,
    required this.points,
    required this.art,
    this.anchor,
    this.skipTo,
  });

  final String title;
  final List<String> points;

  /// The animated drawing; [loop] repeats 0→1 forever.
  final Widget Function(Animation<double> loop) art;

  /// The [TourAnchor] id to spotlight (null: no spotlight).
  final String? anchor;

  /// «تخطي» on this step jumps here instead of closing the tour.
  final int? skipTo;
}

abstract final class FyonaTour {
  static const _prefix = 'fyona_tour_v1:';
  static bool _running = false;

  /// Off under `flutter test` so screen tests never meet an overlay.
  static bool enabled = !Platform.environment.containsKey('FLUTTER_TEST');

  static Future<bool> isDone(String id) async =>
      (await SharedPreferences.getInstance()).getBool('$_prefix$id') ?? false;

  static Future<void> markDone(String id) async =>
      (await SharedPreferences.getInstance()).setBool('$_prefix$id', true);

  /// Plays [steps] once per device. [requireAnchor]: wait for that anchor to
  /// be on screen (else try again next visit). Returns whether it played.
  static Future<bool> maybeRun(
    BuildContext context,
    String id,
    List<TourStep> steps, {
    Duration delay = const Duration(milliseconds: 900),
    String? requireAnchor,
  }) async {
    if (!enabled || _running || steps.isEmpty || await isDone(id)) return false;
    _running = true;
    try {
      await Future<void>.delayed(delay);
      if (!context.mounted) return false;
      if (requireAnchor != null && TourAnchor.rectOf(requireAnchor) == null)
        return false;
      await markDone(id);
      if (!context.mounted) return false;
      await Navigator.of(context, rootNavigator: true).push(
        PageRouteBuilder<void>(
          opaque: false,
          barrierDismissible: false,
          transitionDuration: const Duration(milliseconds: 900),
          reverseTransitionDuration: const Duration(milliseconds: 600),
          pageBuilder: (_, _, _) => _TourOverlay(steps: steps),
          transitionsBuilder: (_, a, _, child) => FadeTransition(
            opacity: CurvedAnimation(parent: a, curve: Curves.easeInOutCubic),
            child: child,
          ),
        ),
      );
      return true;
    } finally {
      _running = false;
    }
  }
}

class _TourOverlay extends StatefulWidget {
  const _TourOverlay({required this.steps});
  final List<TourStep> steps;
  @override
  State<_TourOverlay> createState() => _TourOverlayState();
}

class _TourOverlayState extends State<_TourOverlay>
    with TickerProviderStateMixin {
  late final _loop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2600),
  )..repeat();
  late final _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  )..repeat();
  late final _enter = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
  );
  late final _move = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 850),
  );
  int _i = 0;
  Rect? _from;
  Rect? _to;

  TourStep get _step => widget.steps[_i];

  @override
  void initState() {
    super.initState();
    _to = _anchorRect(_step);
    _from = _to;
    _enter.forward();
  }

  Rect? _anchorRect(TourStep s) =>
      s.anchor == null ? null : TourAnchor.rectOf(s.anchor!)?.inflate(8);

  @override
  void dispose() {
    _loop.dispose();
    _pulse.dispose();
    _enter.dispose();
    _move.dispose();
    super.dispose();
  }

  Future<void> _go(int? next) async {
    if (next == null || next >= widget.steps.length) {
      Navigator.of(context).pop();
      return;
    }
    await _enter.reverse();
    if (!mounted) return;
    setState(() {
      _from = _currentHole();
      _i = next;
      _to = _anchorRect(_step);
    });
    _move.forward(from: 0);
    _enter.forward(from: 0);
  }

  Rect? _currentHole() {
    final t = Curves.easeInOutCubic.transform(_move.value);
    if (_from == null) return _to;
    if (_to == null) return _from;
    return Rect.lerp(_from, _to, t);
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final last = _i == widget.steps.length - 1;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _go(_step.skipTo);
      },
      child: Material(
        type: MaterialType.transparency,
        child: AnimatedBuilder(
          animation: Listenable.merge([_pulse, _move]),
          builder: (context, _) {
            final hole = _currentHole();
            return Stack(
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {},
                    child: CustomPaint(
                      painter: _DimPainter(hole: hole, pulse: _pulse.value),
                    ),
                  ),
                ),
                _card(context, size, hole, last, rtl),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _card(
    BuildContext context,
    Size size,
    Rect? hole,
    bool last,
    bool rtl,
  ) {
    final width = math.min(size.width - 32, 420.0);
    final media = MediaQuery.paddingOf(context);
    // The card goes where there is more room: above or below the spotlight.
    final below = hole == null || size.height - hole.bottom >= hole.top;
    final top = hole == null
        ? null
        : below
        ? math.min(hole.bottom + 18, size.height - media.bottom - 120)
        : null;
    final bottom = hole != null && !below
        ? math.max(size.height - hole.top + 18, media.bottom + 16)
        : null;
    final card = FadeTransition(
      opacity: CurvedAnimation(
        parent: _enter,
        curve: const Interval(0, .45, curve: Curves.easeOut),
      ),
      child: SlideTransition(
        position: Tween(begin: Offset(0, below ? .06 : -.06), end: Offset.zero)
            .animate(
              CurvedAnimation(
                parent: _enter,
                curve: const Interval(0, .6, curve: Curves.easeOutCubic),
              ),
            ),
        child: _TourCard(
          width: width,
          step: _step,
          index: _i,
          count: widget.steps.length,
          enter: _enter,
          loop: _loop,
          last: last,
          onNext: () => _go(_i + 1),
          onSkip: () => _go(_step.skipTo),
        ),
      ),
    );
    if (hole == null) return Center(child: card);
    return Positioned(
      left: (size.width - width) / 2,
      top: top,
      bottom: bottom,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: below
              ? size.height - (top ?? 0) - media.bottom - 12
              : size.height - (bottom ?? 0) - media.top - 12,
        ),
        child: card,
      ),
    );
  }
}

/// The dim layer with a soft spotlight hole and a breathing ring.
class _DimPainter extends CustomPainter {
  _DimPainter({required this.hole, required this.pulse});
  final Rect? hole;
  final double pulse;

  @override
  void paint(Canvas canvas, Size size) {
    final dim = Paint()..color = const Color(0xD9080A10);
    final all = Path()..addRect(Offset.zero & size);
    if (hole == null) {
      canvas.drawPath(all, dim);
      return;
    }
    final r = RRect.fromRectAndRadius(hole!, const Radius.circular(18));
    canvas.drawPath(
      Path.combine(PathOperation.difference, all, Path()..addRRect(r)),
      dim,
    );
    // Soft inner glow + one ring that breathes outwards, slowly.
    final glow = Paint()
      ..color = AppColors.primary.withValues(alpha: .55)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4;
    canvas.drawRRect(r, glow);
    final t = Curves.easeOut.transform(pulse);
    final ring = Paint()
      ..color = Colors.white.withValues(alpha: (1 - t) * .55)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas.drawRRect(r.inflate(4 + 14 * t), ring);
  }

  @override
  bool shouldRepaint(_DimPainter old) => old.hole != hole || old.pulse != pulse;
}

class _TourCard extends StatelessWidget {
  const _TourCard({
    required this.width,
    required this.step,
    required this.index,
    required this.count,
    required this.enter,
    required this.loop,
    required this.last,
    required this.onNext,
    required this.onSkip,
  });

  final double width;
  final TourStep step;
  final int index;
  final int count;
  final AnimationController enter;
  final Animation<double> loop;
  final bool last;
  final VoidCallback onNext;
  final VoidCallback onSkip;

  @override
  Widget build(BuildContext context) {
    final ar = Localizations.localeOf(context).languageCode == 'ar';
    final dark = Theme.of(context).brightness == Brightness.dark;
    final surface = dark ? const Color(0xFF15171C) : Colors.white;
    final ink = dark ? Colors.white : const Color(0xFF16181D);
    final soft = dark ? Colors.white70 : const Color(0xFF4A4F5A);
    final n = step.points.length;
    return Container(
      width: width,
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: .35),
            blurRadius: 30,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      // Buttons always stay visible; only the text scrolls on small screens.
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(height: 118, child: Center(child: step.art(loop))),
                  const SizedBox(height: 8),
                  Text(
                    step.title,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: _font,
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      color: ink,
                      height: 1.3,
                    ),
                  ),
                  const SizedBox(height: 10),
                  for (var p = 0; p < n; p++)
                    _Point(
                      text: step.points[p],
                      color: soft,
                      // Points arrive one by one, slowly, after the drawing.
                      anim: CurvedAnimation(
                        parent: enter,
                        curve: Interval(
                          .25 + .6 * p / n,
                          math.min(1, .25 + .6 * (p + 1) / n + .1),
                          curve: Curves.easeOutCubic,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              TextButton(
                key: const Key('tour-skip'),
                onPressed: onSkip,
                child: Text(
                  ar ? 'تخطي' : 'Skip',
                  style: TextStyle(
                    fontFamily: _font,
                    fontWeight: FontWeight.w700,
                    color: soft,
                  ),
                ),
              ),
              const Spacer(),
              for (var d = 0; d < count; d++)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 500),
                  curve: Curves.easeInOutCubic,
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  width: d == index ? 18 : 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: d == index
                        ? AppColors.primary
                        : soft.withValues(alpha: .3),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              const Spacer(),
              FilledButton(
                key: const Key('tour-next'),
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: onNext,
                child: Text(
                  last ? (ar ? 'فهمت' : 'Got it') : (ar ? 'التالي' : 'Next'),
                  style: const TextStyle(
                    fontFamily: _font,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Point extends StatelessWidget {
  const _Point({required this.text, required this.color, required this.anim});
  final String text;
  final Color color;
  final Animation<double> anim;

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: anim,
      child: SlideTransition(
        position: Tween(
          begin: const Offset(.08, 0),
          end: Offset.zero,
        ).animate(anim),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                margin: const EdgeInsets.only(top: 8),
                width: 8,
                height: 8,
                decoration: const BoxDecoration(
                  color: AppColors.primary,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  text,
                  style: TextStyle(
                    fontFamily: _font,
                    fontSize: 14,
                    height: 1.55,
                    color: color,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shared pieces for the drawings.
abstract final class TourArtKit {
  /// 0→1→0 over one loop, eased (a slow breath).
  static double breath(double t) => .5 - .5 * math.cos(2 * math.pi * t);

  static Widget bubble(String text, {double opacity = 1}) => Opacity(
    opacity: opacity.clamp(0, 1),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: AppColors.primary,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        text,
        style: const TextStyle(
          fontFamily: _font,
          fontSize: 11,
          fontWeight: FontWeight.w800,
          color: Colors.white,
        ),
      ),
    ),
  );
}

/// Lets screens wait for their first frame before asking for a tour.
void afterFirstFrame(VoidCallback run) =>
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(Future(run)));

/// Starts [run] once, after this subtree's first frame (screens that are
/// plain widgets use it to offer their first-time explainer).
class TourTrigger extends StatefulWidget {
  const TourTrigger({super.key, required this.run, required this.child});
  final Future<void> Function(BuildContext context) run;
  final Widget child;
  @override
  State<TourTrigger> createState() => _TourTriggerState();
}

class _TourTriggerState extends State<TourTrigger> {
  @override
  void initState() {
    super.initState();
    if (FyonaTour.enabled) {
      afterFirstFrame(() {
        if (mounted) widget.run(context);
      });
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
