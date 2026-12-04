import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

/// «[F]YONA DEV»: the company that built the app (owner, 02-12). The F of the
/// logo is the first letter of FYONA. Small, with a slow light sweep; a tap
/// opens dev.fyonacompany.com.
class FyonaDevCredit extends StatefulWidget {
  const FyonaDevCredit({super.key, this.height = 22});
  final double height;

  static final Uri site = Uri.parse('https://dev.fyonacompany.com');

  @override
  State<FyonaDevCredit> createState() => _FyonaDevCreditState();
}

class _FyonaDevCreditState extends State<FyonaDevCredit> with SingleTickerProviderStateMixin {
  // One slow light pass each time it appears (no endless animation: it
  // costs battery and never lets the screen go idle).
  late final _sweep = AnimationController(vsync: this, duration: const Duration(milliseconds: 2600))..forward();

  static const _green = Color(0xFF7ED321);

  @override
  void dispose() {
    _sweep.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? Colors.white.withValues(alpha: .82) : const Color(0xFF1B1D22);
    final h = widget.height;
    final text = Text.rich(
      TextSpan(children: [
        TextSpan(text: 'YONA ', style: TextStyle(color: ink)),
        const TextSpan(text: 'DEV', style: TextStyle(color: _green)),
      ]),
      textDirection: TextDirection.ltr,
      style: TextStyle(
        fontFamily: 'Cairo',
        fontSize: h * .62,
        fontWeight: FontWeight.w800,
        letterSpacing: 1.6,
        height: 1,
      ),
    );
    // «بواسطة» to the right of DEV in Arabic, «by» before the F in English
    // (owner 04-12): small and quiet, the mark stays the focus.
    final arabic = Localizations.localeOf(context).languageCode == 'ar';
    final by = Padding(
      padding: EdgeInsets.only(bottom: h * .14),
      child: Text(
        arabic ? 'بواسطة' : 'by',
        key: const Key('fyona-dev-by'),
        textDirection: arabic ? TextDirection.rtl : TextDirection.ltr,
        style: TextStyle(
          fontFamily: 'Cairo',
          fontSize: h * .44,
          fontWeight: FontWeight.w600,
          fontStyle: arabic ? FontStyle.normal : FontStyle.italic,
          letterSpacing: arabic ? 0 : .4,
          height: 1,
          color: ink.withValues(alpha: .55),
        ),
      ),
    );
    final gap = SizedBox(width: h * .28);
    return Semantics(
      link: true,
      label: arabic ? 'بواسطة FYONA DEV' : 'by FYONA DEV',
      child: InkWell(
        key: const Key('fyona-dev-credit'),
        borderRadius: BorderRadius.circular(10),
        onTap: () => launchUrl(FyonaDevCredit.site, mode: LaunchMode.externalApplication),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: AnimatedBuilder(
            animation: _sweep,
            builder: (context, child) {
              // A soft light passes over the mark and the word, then rests.
              final t = _sweep.value * 1.6 - .3;
              return ShaderMask(
                blendMode: BlendMode.srcATop,
                shaderCallback: (r) => LinearGradient(
                  colors: [
                    Colors.white.withValues(alpha: 0),
                    Colors.white.withValues(alpha: dark ? .35 : .55),
                    Colors.white.withValues(alpha: 0),
                  ],
                  stops: [t - .12, t, t + .12].map((s) => s.clamp(0.0, 1.0)).toList(),
                ).createShader(r),
                child: child,
              );
            },
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
                if (!arabic) ...[by, gap],
                Image.asset(
                  dark ? 'assets/images/brand/fyona_dev_mark_dark.png' : 'assets/images/brand/fyona_dev_mark_light.png',
                  height: h * 1.25,
                  filterQuality: FilterQuality.medium,
                ),
                Padding(padding: EdgeInsets.only(bottom: h * .1), child: text),
                if (arabic) ...[gap, by],
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
