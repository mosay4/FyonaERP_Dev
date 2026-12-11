import 'dart:ui';

import 'package:flutter/material.dart';

import 'desktop_frame.dart' show DeskColors;

/// The computer edition's glass kit (owner 11-12): the liver/burgundy of the
/// side menu with frosted white glass on top — no gold. Every computer page
/// that is not inside the frame (subscription, payment, intro) uses it.
abstract final class DeskGlass {
  /// Rose-white accent read on the liver background.
  static const rose = Color(0xFFFFD9DF);
  static const ok = Color(0xFF7FE0A8);

  static const background = LinearGradient(
    begin: Alignment.topRight,
    end: Alignment.bottomLeft,
    colors: [
      DeskColors.garnet,
      DeskColors.blood,
      DeskColors.liver,
      DeskColors.ink,
    ],
    stops: [0, 0.35, 0.72, 1],
  );

  static TextStyle text(
    double size, {
    FontWeight weight = FontWeight.w600,
    double alpha = 1,
    double? height,
  }) => TextStyle(
    fontFamily: 'Cairo',
    fontSize: size,
    fontWeight: weight,
    height: height,
    color: Colors.white.withValues(alpha: alpha),
  );
}

/// Full-page liver background with soft light blooms under the glass.
class DeskGlassBackground extends StatelessWidget {
  const DeskGlassBackground({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(gradient: DeskGlass.background),
      child: Stack(
        children: [
          const Positioned(
            top: -160,
            right: -120,
            child: DeskBloom(size: 520, alpha: 60),
          ),
          const Positioned(
            bottom: -200,
            left: -140,
            child: DeskBloom(size: 560, alpha: 38),
          ),
          const Positioned(
            top: 260,
            left: 280,
            child: DeskBloom(size: 320, alpha: 22),
          ),
          Positioned.fill(child: child),
        ],
      ),
    );
  }
}

class DeskBloom extends StatelessWidget {
  const DeskBloom({super.key, required this.size, required this.alpha});
  final double size;
  final int alpha;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: RadialGradient(
          colors: [
            const Color(0xFFFF8FA3).withAlpha(alpha),
            Colors.transparent,
          ],
        ),
      ),
    ),
  );
}

/// A frosted glass panel (Glassmorphism): blur of what is behind, a faint
/// white gradient and a hairline white border.
class GlassPanel extends StatelessWidget {
  const GlassPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(24),
    this.radius = 24,
    this.strong = false,
    this.borderColor,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final bool strong;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          padding: padding,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(radius),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: strong
                  ? [Colors.white.withAlpha(46), Colors.white.withAlpha(14)]
                  : [Colors.white.withAlpha(26), Colors.white.withAlpha(6)],
            ),
            border: Border.all(
              color: borderColor ?? Colors.white.withAlpha(strong ? 70 : 38),
            ),
          ),
          child: child,
        ),
      ),
    );
  }
}

/// Glass button sized to its content (never stretched across the screen).
/// [filled] = the main action (white glass, liver text).
class GlassButton extends StatefulWidget {
  const GlassButton({
    super.key,
    required this.label,
    this.icon,
    this.onTap,
    this.filled = false,
    this.busy = false,
    this.height = 48,
    this.minWidth = 150,
  });

  final String label;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool filled;
  final bool busy;
  final double height;
  final double minWidth;

  @override
  State<GlassButton> createState() => _GlassButtonState();
}

class _GlassButtonState extends State<GlassButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null && !widget.busy;
    final fg = widget.filled ? DeskColors.blood : Colors.white;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() {
        _hover = false;
        _down = false;
      }),
      child: GestureDetector(
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapCancel: () => setState(() => _down = false),
        onTapUp: enabled ? (_) => setState(() => _down = false) : null,
        onTap: enabled ? widget.onTap : null,
        child: AnimatedScale(
          duration: const Duration(milliseconds: 120),
          scale: _down ? 0.97 : 1,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            height: widget.height,
            constraints: BoxConstraints(minWidth: widget.minWidth),
            padding: EdgeInsets.symmetric(
              horizontal: widget.label.isEmpty ? 0 : 22,
            ),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(widget.height / 2.6),
              gradient: widget.filled
                  ? LinearGradient(
                      colors: [
                        Colors.white.withAlpha(
                          enabled ? (_hover ? 255 : 240) : 120,
                        ),
                        const Color(0xFFFFE6EA).withAlpha(enabled ? 255 : 120),
                      ],
                    )
                  : LinearGradient(
                      colors: [
                        Colors.white.withAlpha(_hover ? 50 : 24),
                        Colors.white.withAlpha(_hover ? 20 : 8),
                      ],
                    ),
              border: Border.all(
                color: Colors.white.withAlpha(
                  widget.filled ? 0 : (_hover ? 110 : 60),
                ),
              ),
              boxShadow: [
                if (_hover && enabled)
                  BoxShadow(
                    color: (widget.filled ? Colors.white : Colors.black)
                        .withAlpha(widget.filled ? 60 : 50),
                    blurRadius: 22,
                    offset: const Offset(0, 8),
                  ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (widget.busy)
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2, color: fg),
                  )
                else if (widget.icon != null)
                  AnimatedScale(
                    duration: const Duration(milliseconds: 180),
                    scale: _hover ? 1.12 : 1,
                    child: Icon(
                      widget.icon,
                      size: 20,
                      color: fg.withAlpha(enabled ? 255 : 150),
                    ),
                  ),
                if ((widget.busy || widget.icon != null) &&
                    widget.label.isNotEmpty)
                  const SizedBox(width: 10),
                if (widget.label.isNotEmpty)
                  Text(
                    widget.label,
                    style: TextStyle(
                      fontFamily: 'Cairo',
                      fontSize: 14.5,
                      fontWeight: FontWeight.w800,
                      color: fg.withAlpha(enabled ? 255 : 150),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Small glass pill with an icon (status lines).
class GlassChip extends StatelessWidget {
  const GlassChip({
    super.key,
    required this.icon,
    required this.text,
    this.color,
  });
  final IconData icon;
  final String text;
  final Color? color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
    decoration: BoxDecoration(
      color: Colors.white.withAlpha(20),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: (color ?? Colors.white).withAlpha(90)),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18, color: color ?? DeskGlass.rose),
        const SizedBox(width: 9),
        Flexible(
          child: Text(
            text,
            style: DeskGlass.text(13.5, weight: FontWeight.w700),
          ),
        ),
      ],
    ),
  );
}

/// The «F» glass mark + FYONA / نسخة الكمبيوتر, used on the glass pages.
class DeskGlassBrand extends StatelessWidget {
  const DeskGlassBrand({super.key, required this.subtitle});
  final String subtitle;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      const FyonaLogoBadge(size: 44),
      const SizedBox(width: 12),
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'FYONA',
            style: DeskGlass.text(
              17,
              weight: FontWeight.w900,
              height: 1.1,
            ).copyWith(letterSpacing: 2),
          ),
          Text(
            subtitle,
            style: DeskGlass.text(11, weight: FontWeight.w700, alpha: 0.75),
          ),
        ],
      ),
    ],
  );
}

/// The company logo on the computer (owner 11-12: the white logo on black,
/// never a plain «F»), on a black badge like an app icon.
class FyonaLogoBadge extends StatelessWidget {
  const FyonaLogoBadge({super.key, required this.size, this.glow = false});
  final double size;
  final bool glow;

  static const asset = 'assets/images/fyona_logo_light.png';

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    padding: EdgeInsets.all(size * .1),
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: const RadialGradient(
        colors: [Color(0xFF262022), Colors.black],
        radius: .85,
      ),
      border: Border.all(color: Colors.white.withAlpha(150), width: 1.2),
      boxShadow: [
        BoxShadow(
          color: Colors.black.withAlpha(glow ? 90 : 60),
          blurRadius: size * (glow ? .5 : .25),
          offset: Offset(0, size * .08),
        ),
        if (glow)
          BoxShadow(
            color: const Color(0xFFFF8FA3).withAlpha(110),
            blurRadius: size * .9,
            spreadRadius: size * .05,
          ),
      ],
    ),
    child: Image.asset(
      asset,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
    ),
  );
}
