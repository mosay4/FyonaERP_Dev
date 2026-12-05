import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../core/localization/app_localizations.dart';
import '../providers/apple_iap_provider.dart';

/// Apple's standard licence (the subscription terms of use for App Store
/// purchases) and FYONA's privacy policy — required next to the buy button.
final appleEulaUri = Uri.parse('https://www.apple.com/legal/internet-services/itunes/dev/stdeula/');
const fyonaPrivacyUrl = String.fromEnvironment(
  'FYONA_PRIVACY_URL',
  defaultValue: 'https://api.dssdfs.fun/api/v1/legal/privacy',
);

const _black = Color(0xFF000000);

/// Pure-black App Store button with the white Apple mark. Same height and
/// radius as the other pay buttons; in dark mode a hairline keeps its edge.
class AppleBuyButton extends StatelessWidget {
  final bool enabled;
  final bool busy;
  final String label;
  final VoidCallback? onPressed;
  const AppleBuyButton({super.key, required this.enabled, required this.busy, required this.label, this.onPressed});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Semantics(
      button: true,
      enabled: enabled && !busy,
      label: label,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 200),
        opacity: enabled ? 1 : .45,
        child: Material(
          color: _black,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: dark ? const BorderSide(color: Color(0x33FFFFFF)) : BorderSide.none,
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const Key('apple-buy-button'),
            onTap: enabled && !busy ? onPressed : null,
            splashColor: Colors.white24,
            child: SizedBox(
              height: 54,
              child: Center(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 200),
                  child: busy
                      ? const SizedBox(
                          key: ValueKey('busy'),
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(strokeWidth: 2.4, color: Colors.white),
                        )
                      : Padding(
                          key: const ValueKey('label'),
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    label,
                                    maxLines: 1,
                                    style: const TextStyle(
                                      fontFamily: 'Cairo',
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                      color: Colors.white,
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
          ),
        ),
      ),
    );
  }
}

/// The App Store option in the payment-method picker.
class AppleMethodChip extends StatelessWidget {
  final bool selected;
  final VoidCallback onTap;
  const AppleMethodChip({super.key, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      decoration: BoxDecoration(
        color: selected ? _black : (dark ? const Color(0xFF1C1C1E) : Colors.white),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: selected ? _black : (dark ? const Color(0x33FFFFFF) : const Color(0x22000000)),
          width: selected ? 1.5 : 1,
        ),
        boxShadow: selected ? const [BoxShadow(color: Color(0x33000000), blurRadius: 12, offset: Offset(0, 4))] : null,
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.storefront_rounded, size: 26, color: selected || !dark ? (selected ? Colors.white : _black) : Colors.white),
              const SizedBox(height: 6),
              Text(
                AppLocalizations.of(context).translate('appleMethod'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: 'Cairo',
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: selected ? Colors.white : (dark ? Colors.white : _black),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Price (from StoreKit), renewal terms, the buy button, restore, links.
class AppleStoreSection extends ConsumerWidget {
  final AppleIapState apple;
  final String plan;
  final String planName;
  final bool renew;
  const AppleStoreSection({
    super.key,
    required this.apple,
    required this.plan,
    required this.planName,
    this.renew = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final product = apple.productFor(plan);
    final ready = apple.ready && product != null;
    final muted = theme.textTheme.bodySmall?.copyWith(height: 1.5, color: theme.hintColor);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (product != null)
          Text(
            t.translate('applePricePerYear', params: {'price': product.price}),
            key: const Key('apple-price'),
            textAlign: TextAlign.center,
            style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800, fontFamily: 'Cairo'),
          ),
        const SizedBox(height: 6),
        Text(
          t.translate('appleRenewTerms', params: {'plan': planName}),
          textAlign: TextAlign.center,
          style: muted,
        ),
        const SizedBox(height: 16),
        AppleBuyButton(
          enabled: ready,
          busy: apple.busy || apple.loading,
          label: t.translate(ready ? (renew ? 'appleRenewButton' : 'appleBuyButton') : 'appleNotReady'),
          onPressed: () => ref.read(appleIapProvider.notifier).buy(plan),
        ),
        if (!ready && !apple.loading)
          TextButton.icon(
            key: const Key('apple-retry'),
            onPressed: () => ref.read(appleIapProvider.notifier).load(),
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: Text(t.translate('appleRetry'), style: const TextStyle(fontFamily: 'Cairo')),
          ),
        const SizedBox(height: 6),
        TextButton(
          key: const Key('apple-restore'),
          onPressed: apple.busy ? null : () => ref.read(appleIapProvider.notifier).restore(),
          child: Text(t.translate('appleRestore'), style: const TextStyle(fontFamily: 'Cairo')),
        ),
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 14,
          children: [
            TextButton(
              key: const Key('apple-terms'),
              onPressed: () => launchUrl(appleEulaUri, mode: LaunchMode.externalApplication),
              child: Text(t.translate('appleTerms'), style: muted),
            ),
            TextButton(
              key: const Key('apple-privacy'),
              onPressed: () => launchUrl(Uri.parse(fyonaPrivacyUrl), mode: LaunchMode.externalApplication),
              child: Text(t.translate('applePrivacy'), style: muted),
            ),
          ],
        ),
      ],
    );
  }
}

/// iPhone/iPad when neither Apple (not yet switched on) nor another method
/// (not allowed in this storefront) can take the payment.
class AppleUnavailableNotice extends StatelessWidget {
  const AppleUnavailableNotice({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: .5),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Icon(Icons.info_outline_rounded, color: theme.colorScheme.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              AppLocalizations.of(context).translate('appleUnavailable'),
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.5, fontFamily: 'Cairo'),
            ),
          ),
        ],
      ),
    );
  }
}
