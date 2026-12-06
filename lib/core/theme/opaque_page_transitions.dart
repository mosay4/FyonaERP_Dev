import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// iPhone / iPad page transitions without see-through overlap (owner 05-12).
///
/// Many FYONA pages draw on a transparent Scaffold over the shell's plain
/// background. On iOS the default (Cupertino) slide and the edge swipe-back
/// keep BOTH pages on screen while they move, so the lower page showed
/// through the upper one («the pages appear on top of each other» on iPhone
/// only; Android's default transition hides the old page). Each page now
/// paints the theme's own background colour under itself during the
/// transition — the same colour that was behind it, so nothing looks
/// different — while the iOS slide and swipe-back stay exactly as they were.
class OpaqueCupertinoPageTransitionsBuilder extends PageTransitionsBuilder {
  const OpaqueCupertinoPageTransitionsBuilder();

  static const _cupertino = CupertinoPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return _cupertino.buildTransitions<T>(
      route,
      context,
      animation,
      secondaryAnimation,
      ColoredBox(
        color: Theme.of(context).scaffoldBackgroundColor,
        child: child,
      ),
    );
  }
}

/// Android: the same fix (owner, 06-12: opening a bank card from the home
/// screen showed the home page and the bank page on top of each other for a
/// moment, «the same problem the iPhone had»). Android's default animation
/// is kept; only the page's own background colour is painted under it.
class OpaqueAndroidPageTransitionsBuilder extends PageTransitionsBuilder {
  const OpaqueAndroidPageTransitionsBuilder(this.inner);

  final PageTransitionsBuilder inner;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return inner.buildTransitions<T>(
      route,
      context,
      animation,
      secondaryAnimation,
      ColoredBox(
        color: Theme.of(context).scaffoldBackgroundColor,
        child: child,
      ),
    );
  }
}

/// The platform defaults, with iOS and Android painted opaque (the
/// animations themselves are unchanged).
PageTransitionsTheme fyonaPageTransitions() {
  const defaults = PageTransitionsTheme();
  return PageTransitionsTheme(
    builders: {
      ...defaults.builders,
      TargetPlatform.iOS: const OpaqueCupertinoPageTransitionsBuilder(),
      TargetPlatform.android: OpaqueAndroidPageTransitionsBuilder(
        defaults.builders[TargetPlatform.android] ?? const ZoomPageTransitionsBuilder(),
      ),
    },
  );
}
