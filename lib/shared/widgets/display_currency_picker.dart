import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/utils/currency_formatter.dart';

/// «عملة العرض» chooser (owner 07-12): a frosted-glass card in the middle of
/// the screen, the website's glass style, for both themes — each currency
/// with its country flag; the current one is marked. Returns the code, or
/// null when dismissed.
Future<String?> showDisplayCurrencyPicker(
  BuildContext context, {
  required Iterable<String> currencies,
  String? current,
  String? title,
}) {
  final codes = currencies.toList()..sort();
  if (codes.isEmpty) return Future.value(null);
  final arabic = Localizations.localeOf(context).languageCode == 'ar';
  return showGeneralDialog<String>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.black.withAlpha(70),
    transitionDuration: const Duration(milliseconds: 320),
    pageBuilder: (ctx, _, __) => _DisplayCurrencyGlass(
      codes: codes,
      current: current?.toUpperCase(),
      title: title ?? (arabic ? 'عملة العرض' : 'Display currency'),
    ),
    transitionBuilder: (ctx, animation, _, child) {
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return BackdropFilter(
        filter: ImageFilter.blur(
          sigmaX: 10 * animation.value,
          sigmaY: 10 * animation.value,
        ),
        child: FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: .92, end: 1).animate(curved),
            child: child,
          ),
        ),
      );
    },
  );
}

class _DisplayCurrencyGlass extends StatelessWidget {
  const _DisplayCurrencyGlass({
    required this.codes,
    required this.current,
    required this.title,
  });

  final List<String> codes;
  final String? current;
  final String title;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final text = dark ? Colors.white : const Color(0xFF1C1C1E);
    final muted = dark ? Colors.white60 : const Color(0xFF6B6B73);
    final size = MediaQuery.sizeOf(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 26),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 420,
            maxHeight: size.height * .7,
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(26),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
              child: Material(
                type: MaterialType.transparency,
                child: Container(
                  key: const Key('display-currency-glass'),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(26),
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: dark
                          ? [
                              Colors.white.withAlpha(34),
                              Colors.white.withAlpha(14),
                            ]
                          : [
                              Colors.white.withAlpha(215),
                              Colors.white.withAlpha(165),
                            ],
                    ),
                    border: Border.all(
                      color: dark
                          ? Colors.white.withAlpha(46)
                          : Colors.white.withAlpha(230),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withAlpha(dark ? 90 : 40),
                        blurRadius: 40,
                        offset: const Offset(0, 18),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(height: 10),
                      Container(
                        width: 38,
                        height: 4,
                        decoration: BoxDecoration(
                          color: muted.withAlpha(90),
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 14, 20, 8),
                        child: Row(
                          children: [
                            Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: AppColors.primary.withAlpha(28),
                                borderRadius: BorderRadius.circular(11),
                              ),
                              child: const Icon(
                                Icons.currency_exchange_rounded,
                                size: 19,
                                color: AppColors.primary,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                title,
                                style: TextStyle(
                                  fontFamily: 'Cairo',
                                  fontSize: 16,
                                  fontWeight: FontWeight.w800,
                                  color: text,
                                ),
                              ),
                            ),
                            InkResponse(
                              onTap: () => Navigator.of(context).pop(),
                              radius: 20,
                              child: Icon(Icons.close_rounded, color: muted, size: 21),
                            ),
                          ],
                        ),
                      ),
                      Flexible(
                        child: ListView.separated(
                          shrinkWrap: true,
                          padding: const EdgeInsets.fromLTRB(12, 4, 12, 14),
                          itemCount: codes.length,
                          separatorBuilder: (_, __) => const SizedBox(height: 6),
                          itemBuilder: (context, i) {
                            final code = codes[i];
                            final selected = code.toUpperCase() == current;
                            final flag = currencyFlagEmoji(code);
                            return Material(
                              color: selected
                                  ? AppColors.primary.withAlpha(dark ? 60 : 26)
                                  : (dark
                                        ? Colors.white.withAlpha(10)
                                        : Colors.white.withAlpha(120)),
                              borderRadius: BorderRadius.circular(16),
                              child: InkWell(
                                key: Key('display-currency-$code'),
                                borderRadius: BorderRadius.circular(16),
                                onTap: () => Navigator.of(context).pop(code),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 10,
                                  ),
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(
                                      color: selected
                                          ? AppColors.primary.withAlpha(140)
                                          : (dark
                                                ? Colors.white.withAlpha(20)
                                                : Colors.black.withAlpha(12)),
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Container(
                                        width: 38,
                                        height: 38,
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: dark
                                              ? Colors.white.withAlpha(18)
                                              : Colors.white,
                                          border: Border.all(
                                            color: dark
                                                ? Colors.white.withAlpha(30)
                                                : Colors.black.withAlpha(14),
                                          ),
                                        ),
                                        child: flag.isEmpty
                                            ? Icon(Icons.payments_outlined,
                                                size: 18, color: muted)
                                            : Text(flag,
                                                style: const TextStyle(fontSize: 21)),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              appLocale == 'ar'
                                                  ? currencyName(code, locale: 'ar')
                                                  : (localizedCurrencyName(code,
                                                          locale: 'en') ??
                                                      currencyCode(code)),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontFamily: 'Cairo',
                                                fontSize: 14,
                                                fontWeight: FontWeight.w700,
                                                color: text,
                                              ),
                                            ),
                                            Text(
                                              currencyCode(code),
                                              style: TextStyle(
                                                fontSize: 11,
                                                letterSpacing: .4,
                                                color: muted,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      AnimatedOpacity(
                                        opacity: selected ? 1 : 0,
                                        duration: const Duration(milliseconds: 200),
                                        child: const Icon(
                                          Icons.check_circle_rounded,
                                          color: AppColors.primary,
                                          size: 22,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
