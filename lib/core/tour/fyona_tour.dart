import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../theme/app_colors.dart';

/// First-time explainers (owner, 02-12, second pass): the screen dims, the
/// explained button glows in a snug spotlight and a small card points at it
/// from right beside it — maroon title and short points, a small moving
/// icon, «التالي» / «تخطي» and ✕ to leave the explainer entirely.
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

  /// Scrolls [id] into view (a button below the fold) before it is shown,
  /// then waits until it stands still: a side menu still sliding in or a
  /// row still growing would put the spotlight off the button (owner, 02-12).
  static Future<void> reveal(String id) async {
    final ctx = _keys[id]?.currentContext;
    if (ctx == null || !ctx.mounted) return;
    try {
      await Scrollable.ensureVisible(ctx,
          alignment: .4, duration: const Duration(milliseconds: 450), curve: Curves.easeInOutCubic);
    } catch (_) {}
    await settled(id);
  }

  /// The same, whole, on-screen rect twice in a row (≤ 3 s).
  static Future<Rect?> settled(String id) async {
    Rect? last;
    for (var i = 0; i < 25; i++) {
      final r = rectOf(id);
      final ctx = _keys[id]?.currentContext;
      final screen = ctx == null || !ctx.mounted ? null : MediaQuery.maybeSizeOf(ctx);
      final whole = r != null &&
          r.height >= 20 &&
          r.width >= 20 &&
          (screen == null || (r.left >= -1 && r.right <= screen.width + 1 && r.top >= 0 && r.bottom <= screen.height));
      if (whole && last != null && (r.topLeft - last.topLeft).distance < .5 && r.size == last.size) return r;
      last = whole ? r : null;
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
    return null;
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

  /// Plays [steps] once per device. Waits until a section switch has
  /// finished and this screen is the top one, so nothing closes the tour as
  /// it opens. [requireAnchor]: that anchor must be shown (else next visit).
  /// It counts as seen only once the user went through it or closed it.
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
      if (!await _settled(context)) return false;
      if (requireAnchor != null) {
        await TourAnchor.reveal(requireAnchor);
        if (!context.mounted || await TourAnchor.settled(requireAnchor) == null) return false;
      }
      final seen = await Navigator.of(context, rootNavigator: true).push<bool>(
        PageRouteBuilder<bool>(
          opaque: false,
          barrierDismissible: false,
          transitionDuration: const Duration(milliseconds: 700),
          reverseTransitionDuration: const Duration(milliseconds: 450),
          pageBuilder: (_, _, _) => _TourOverlay(steps: steps),
          transitionsBuilder: (_, a, _, child) => FadeTransition(
            opacity: CurvedAnimation(parent: a, curve: Curves.easeInOutCubic),
            child: child,
          ),
        ),
      );
      if (seen == true) await markDone(id);
      return seen == true;
    } finally {
      _running = false;
    }
  }

  /// The screen is shown, on top, and stays so for a moment (a section
  /// switch or a redirect rebuilds the pages and would drop the tour).
  static Future<bool> _settled(BuildContext context) async {
    var calm = 0;
    for (var i = 0; i < 40 && calm < 3; i++) {
      if (!context.mounted) return false;
      final route = ModalRoute.of(context);
      calm = (route == null || route.isCurrent) && !busy() ? calm + 1 : 0;
      if (calm < 3) await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return context.mounted && calm >= 3;
  }

  /// Something covers the screen (the app sets it: a section switch).
  static bool Function() busy = () => false;
}

class _TourOverlay extends StatefulWidget {
  const _TourOverlay({required this.steps});
  final List<TourStep> steps;
  @override
  State<_TourOverlay> createState() => _TourOverlayState();
}

class _TourOverlayState extends State<_TourOverlay> with TickerProviderStateMixin {
  late final _loop = AnimationController(vsync: this, duration: const Duration(milliseconds: 2600))..repeat();
  late final _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800))..repeat();
  late final _enter = AnimationController(vsync: this, duration: const Duration(milliseconds: 1300));
  late final _move = AnimationController(vsync: this, duration: const Duration(milliseconds: 650));
  int _i = 0;
  Rect? _from;
  Rect? _to;
  bool _ready = false;

  TourStep get _step => widget.steps[_i];

  @override
  void initState() {
    super.initState();
    _show(0, first: true);
  }

  /// Brings the step's button into view, measures it, then shows the card.
  Future<void> _show(int i, {bool first = false}) async {
    final anchor = widget.steps[i].anchor;
    if (anchor != null) await TourAnchor.reveal(anchor);
    if (!mounted) return;
    final rect = anchor == null ? null : TourAnchor.rectOf(anchor)?.inflate(6);
    setState(() {
      // A step with no button clears the spotlight (card in the middle).
      _from = first || rect == null ? rect : _hole();
      _i = i;
      _to = rect;
      _ready = true;
    });
    _move.forward(from: first ? 1 : 0);
    _enter.forward(from: 0);
  }

  @override
  void dispose() {
    _loop.dispose();
    _pulse.dispose();
    _enter.dispose();
    _move.dispose();
    super.dispose();
  }

  void _close() {
    if (mounted) Navigator.of(context).pop(true);
  }

  Future<void> _go(int? next) async {
    if (next == null || next >= widget.steps.length) return _close();
    await _enter.reverse();
    if (mounted) await _show(next);
  }

  Rect? _hole() {
    // The frame follows its button: a page that finishes loading, a row that
    // grows or a list that moves after the first measure used to leave the
    // frame beside the button (owner 07-12). Read on every painted frame.
    final anchor = _ready ? _step.anchor : null;
    final live = anchor == null ? null : TourAnchor.rectOf(anchor)?.inflate(6);
    if (live != null && _to != null) _to = live;
    final t = Curves.easeInOutCubic.transform(_move.value);
    if (_from == null) return _to;
    if (_to == null) return _from;
    return Rect.lerp(_from, _to, t);
  }

  @override
  Widget build(BuildContext context) {
    final last = _i == widget.steps.length - 1;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: Material(
        type: MaterialType.transparency,
        child: AnimatedBuilder(
          animation: Listenable.merge([_pulse, _move]),
          builder: (context, _) {
            final hole = _hole();
            final media = MediaQuery.paddingOf(context);
            final size = MediaQuery.sizeOf(context);
            final below = hole == null || size.height - hole.bottom >= hole.top;
            return Stack(children: [
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {},
                  child: CustomPaint(painter: _DimPainter(hole: hole, pulse: _pulse.value)),
                ),
              ),
              if (_ready && hole != null)
                Positioned(
                  left: hole.center.dx - 9,
                  top: below ? hole.bottom + 4 : null,
                  bottom: below ? null : size.height - hole.top + 4,
                  child: FadeTransition(
                    opacity: _enter,
                    child: CustomPaint(size: const Size(18, 10), painter: _TailPainter(up: below, color: _TourCard.surface(context))),
                  ),
                ),
              if (_ready)
                Positioned.fill(
                  child: CustomSingleChildLayout(
                    delegate: _CardLayout(hole: hole, safe: media, below: below),
                    child: ScaleTransition(
                      alignment: hole == null
                          ? Alignment.center
                          : (below ? Alignment.topCenter : Alignment.bottomCenter),
                      scale: Tween(begin: .92, end: 1.0).animate(
                          CurvedAnimation(parent: _enter, curve: const Interval(0, .45, curve: Curves.easeOutBack))),
                      child: FadeTransition(
                        opacity: CurvedAnimation(parent: _enter, curve: const Interval(0, .35, curve: Curves.easeOut)),
                        child: _TourCard(
                          step: _step,
                          index: _i,
                          count: widget.steps.length,
                          enter: _enter,
                          loop: _loop,
                          last: last,
                          onNext: () => _go(_i + 1),
                          onSkip: () => _go(_step.skipTo ?? _i + 1),
                          onClose: _close,
                        ),
                      ),
                    ),
                  ),
                ),
            ]);
          },
        ),
      ),
    );
  }
}

/// The card sits right next to the explained button: below it when there
/// is more room there, else above; centred on the button, kept on screen.
class _CardLayout extends SingleChildLayoutDelegate {
  _CardLayout({required this.hole, required this.safe, required this.below});
  final Rect? hole;
  final EdgeInsets safe;
  final bool below;
  static const _gap = 14.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints c) {
    final width = math.min(c.maxWidth - 32, 360.0);
    final h = hole;
    final room = h == null
        ? c.maxHeight - safe.vertical - 32
        : below
            ? c.maxHeight - safe.bottom - h.bottom - _gap - 12
            : h.top - safe.top - _gap - 12;
    return BoxConstraints(minWidth: width, maxWidth: width, maxHeight: math.max(room, 160));
  }

  @override
  Offset getPositionForChild(Size size, Size child) {
    final h = hole;
    if (h == null) return Offset((size.width - child.width) / 2, (size.height - child.height) / 2);
    final x = (h.center.dx - child.width / 2).clamp(16.0, math.max(16.0, size.width - 16 - child.width)).toDouble();
    final y = below ? h.bottom + _gap : h.top - _gap - child.height;
    return Offset(x, y.clamp(safe.top + 8, math.max(safe.top + 8, size.height - safe.bottom - 8 - child.height)).toDouble());
  }

  @override
  bool shouldRelayout(_CardLayout old) => old.hole != hole || old.below != below || old.safe != safe;
}

class _TailPainter extends CustomPainter {
  _TailPainter({required this.up, required this.color});
  final bool up;
  final Color color;
  @override
  void paint(Canvas canvas, Size s) {
    final p = Path();
    if (up) {
      p..moveTo(0, s.height)..lineTo(s.width / 2, 0)..lineTo(s.width, s.height);
    } else {
      p..moveTo(0, 0)..lineTo(s.width / 2, s.height)..lineTo(s.width, 0);
    }
    canvas.drawPath(p..close(), Paint()..color = color);
  }

  @override
  bool shouldRepaint(_TailPainter old) => old.up != up || old.color != color;
}

/// The dim layer with a snug spotlight on the button and a breathing ring.
class _DimPainter extends CustomPainter {
  _DimPainter({required this.hole, required this.pulse});
  final Rect? hole;
  final double pulse;

  @override
  void paint(Canvas canvas, Size size) {
    final dim = Paint()..color = const Color(0xCC080A10);
    final all = Path()..addRect(Offset.zero & size);
    if (hole == null) {
      canvas.drawPath(all, dim);
      return;
    }
    final r = RRect.fromRectAndRadius(hole!, const Radius.circular(14));
    canvas.drawPath(Path.combine(PathOperation.difference, all, Path()..addRRect(r)), dim);
    canvas.drawRRect(
        r,
        Paint()
          ..color = AppColors.primaryLight
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2);
    final t = Curves.easeOut.transform(pulse);
    canvas.drawRRect(
        r.inflate(3 + 10 * t),
        Paint()
          ..color = AppColors.primaryLight.withValues(alpha: (1 - t) * .7)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6);
  }

  @override
  bool shouldRepaint(_DimPainter old) => old.hole != hole || old.pulse != pulse;
}

class _TourCard extends StatelessWidget {
  const _TourCard({
    required this.step,
    required this.index,
    required this.count,
    required this.enter,
    required this.loop,
    required this.last,
    required this.onNext,
    required this.onSkip,
    required this.onClose,
  });

  final TourStep step;
  final int index;
  final int count;
  final AnimationController enter;
  final Animation<double> loop;
  final bool last;
  final VoidCallback onNext;
  final VoidCallback onSkip;
  final VoidCallback onClose;

  static bool _dark(BuildContext c) => Theme.of(c).brightness == Brightness.dark;
  static Color surface(BuildContext c) => _dark(c) ? const Color(0xFF1A1C22) : Colors.white;

  /// The app's maroon; a lighter one on the dark card so it stays readable.
  static Color maroon(BuildContext c) => _dark(c) ? const Color(0xFFF0A7B3) : AppColors.primary;

  @override
  Widget build(BuildContext context) {
    final ar = Localizations.localeOf(context).languageCode == 'ar';
    final maroon = TourCard.maroonOf(context);
    final soft = _dark(context) ? Colors.white60 : const Color(0xFF6B6F78);
    final n = step.points.length;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: surface(context),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: maroon.withValues(alpha: .28)),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: .30), blurRadius: 24, offset: const Offset(0, 10))],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            SizedBox(width: 48, height: 48, child: step.art(loop)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(step.title,
                  style: TextStyle(fontFamily: _font, fontSize: 16, fontWeight: FontWeight.w800, color: maroon, height: 1.3)),
            ),
            IconButton(
              key: const Key('tour-close'),
              tooltip: ar ? 'إغلاق الشرح' : 'Close',
              visualDensity: VisualDensity.compact,
              onPressed: onClose,
              icon: Icon(Icons.close_rounded, size: 20, color: soft),
            ),
          ]),
          const SizedBox(height: 6),
          Flexible(
            child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                for (var p = 0; p < n; p++)
                  _Point(
                    text: step.points[p],
                    color: maroon,
                    // Points arrive one by one, after the card.
                    anim: CurvedAnimation(
                      parent: enter,
                      curve: Interval(.3 + .55 * p / n, math.min(1, .3 + .55 * (p + 1) / n + .1), curve: Curves.easeOutCubic),
                    ),
                  ),
              ]),
            ),
          ),
          const SizedBox(height: 8),
          Row(children: [
            for (var d = 0; d < count; d++)
              AnimatedContainer(
                duration: const Duration(milliseconds: 400),
                curve: Curves.easeInOutCubic,
                margin: const EdgeInsets.symmetric(horizontal: 2.5),
                width: d == index ? 16 : 6,
                height: 6,
                decoration: BoxDecoration(
                  color: d == index ? maroon : soft.withValues(alpha: .35),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            const Spacer(),
            if (!last)
              TextButton(
                key: const Key('tour-skip'),
                onPressed: onSkip,
                child: Text(ar ? 'تخطي' : 'Skip',
                    style: TextStyle(fontFamily: _font, fontWeight: FontWeight.w700, color: soft)),
              ),
            const SizedBox(width: 4),
            FilledButton(
              key: const Key('tour-next'),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.primary,
                padding: const EdgeInsets.symmetric(horizontal: 18),
                minimumSize: const Size(0, 38),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: last ? onClose : onNext,
              child: Text(last ? (ar ? 'فهمت' : 'Got it') : (ar ? 'التالي' : 'Next'),
                  style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w800, color: Colors.white)),
            ),
          ]),
        ],
      ),
    );
  }
}

/// The tour colours, for the drawings too.
abstract final class TourCard {
  static Color maroonOf(BuildContext c) => _TourCard.maroon(c);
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
        position: Tween(begin: const Offset(.06, 0), end: Offset.zero).animate(anim),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              margin: const EdgeInsets.only(top: 8),
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(text,
                  style: TextStyle(fontFamily: _font, fontSize: 13.5, height: 1.5, color: color, fontWeight: FontWeight.w600)),
            ),
          ]),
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
