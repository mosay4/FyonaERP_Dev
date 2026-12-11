import '../../../../core/bank_logos/bank_logo_widgets.dart';
import 'package:flutter/material.dart';
import '../../../../shared/widgets/premium_switch_transition.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'widgets/business_recent_ops.dart';
// Same widgets as the personal home (read-only import — the personal section
// itself is untouched): identical sizes, spacing, and behavior by construction.
import '../../../personal/presentation/pages/widgets/home_account_card.dart';
import '../../../personal/presentation/pages/widgets/home_promo_banner.dart';
import '../providers/business_dashboard_providers.dart';
import 'widgets/business_services_grid.dart';
import '../../../employees/presentation/providers/employee_providers.dart';
import '../../../business_banks/presentation/providers/local_business_banking.dart';
import '../../../business_banks/presentation/providers/business_banks_providers.dart'
    show localCashWarmupProvider;
import '../../../reports/data/business_report_rates.dart';
import 'package:fyona_flutter/shared/widgets/fyona_refresh.dart';
import 'package:fyona_flutter/core/tour/fyona_tour.dart';
import 'package:fyona_flutter/core/desktop/desktop_edition.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/responsive/r_api.dart';
import 'package:fyona_flutter/core/theme/app_colors.dart';
import 'package:fyona_flutter/features/branches/data/branch_scope.dart';
import 'package:fyona_flutter/features/onboarding/fyona_tours.dart';

/// Business section home: bank cards + promo banners, mirroring the personal
/// home layout exactly (same widgets, same sizes) minus the net-worth card.
///
/// Business-only refresh gesture. A small reserved extent makes the cards
/// settle gently; the existing cards stay mounted and no spinner is drawn.
///
/// Tapping a bank card opens that account's detail — same destination pattern
/// as the personal home (account detail, not the bank group page).
class BusinessDashboardPage extends ConsumerWidget {
  const BusinessDashboardPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(businessReportRateWarmupProvider);
    ref.watch(localCashWarmupProvider);
    // A server-kept Business: the cash cards the warm-up added show at once.
    ref.listen(localCashWarmupProvider, (prev, next) {
      if (next.value == true) {
        ref.invalidate(businessAccountsProvider);
      }
    });
    final balances = ref.watch(employeeCanProvider('banks.balances'));
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    return TourTrigger(run: FyonaTours.business, child: FyonaRefresh(
      onRefresh: () async {
        if (!context.mounted) return;
        if (balances) ref.invalidate(businessAccountsProvider);
        if (ref.read(employeeCanProvider('transactions'))) {
          ref.invalidate(businessRecentProvider);
        }
        // Only for the release motion; the data itself is local.
        if (!reducedMotion) {
          await Future<void>.delayed(const Duration(milliseconds: 420));
        }
      },
      child: CustomScrollView(
        clipBehavior: Clip.none,
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: [
          SliverToBoxAdapter(
            child: _desktopLayout(context, ref, Column(
              children: [
                const SizedBox(height: 16),
                const BusinessBankCards(),
                if (balances) const SizedBox(height: 12),
                const HomePromoBanners(section: 'business'),
                // Computer edition: the buttons live in the side menu.
                if (!DesktopEdition.enabled) ...[
                  const SizedBox(height: 20),
                  const BusinessServicesGrid(),
                  const SizedBox(height: 20),
                  if (ref.watch(employeeCanProvider('transactions')))
                    const BusinessRecentOps(),
                ],
                const SizedBox(height: 32),
              ],
            )),
          ),
        ],
      ),
    ));
  }
}


/// The business bank cards (the phone's home; on the computer the top of the
/// Banks section, enlarged by [desktopScale] across the full width).
class BusinessBankCards extends ConsumerWidget {
  const BusinessBankCards({super.key, this.desktopScale});

  final double? desktopScale;

  /// The branch whose cards are on screen.
  static String? _shownScope;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final balances = ref.watch(employeeCanProvider('banks.balances'));
    if (!balances) return const SizedBox.shrink();
    final local = ref.watch(localBusinessBankingProvider);
    final accountsAsync = ref.watch(businessAccountsProvider);
    // A branch / section switch keeps its curtain closed until the balances
    // are here (no reveal of the previous screen, then a jump).
    if (accountsAsync is AsyncLoading) {
      PremiumSwitch.hold(ref.read(businessAccountsProvider.future));
    }
    final scope = '${BranchScope.organizationId}|${BranchScope.branchId}|'
        '${BranchScope.allMode}|${BranchScope.selectionOwner}';
    final sameScope = _shownScope == scope;
    if (accountsAsync.hasValue && !accountsAsync.isLoading) {
      _shownScope = scope;
    }
    final cards = accountsAsync.when(
        skipLoadingOnRefresh: true,
        // Owner 09-12 (cards vanishing, an empty red card, then
        // back): every sync or save reloads the accounts, and
        // each reload replaced the cards with the «on their
        // way» card. The cards of the SAME branch stay while
        // they are re-read; only another branch's cards are
        // never shown in their place.
        skipLoadingOnReload: sameScope,
        // A failed reload keeps the cards it already had.
        skipError: accountsAsync.hasValue,
        data: (accounts) => HomeAccountCard(
          accounts: accounts,
          distinctAccountTypes: true,
          desktopScale: desktopScale,
          logoScope: BankLogoScope.business(),
          onAccountTap: (account) {
            // Riverpod may keep previous data while refreshing. A
            // stale card must not turn into a URL for the next scope.
            if (accountsAsync.isLoading ||
                !identical(
                  local,
                  ref.read(localBusinessBankingProvider),
                ))
              return;
            if (local != null && !local.isCurrent) return;
            if (!ref.read(employeeCanProvider('banks.details'))) {
              return;
            }
            // The same bank screen as the Banks section, opened
            // on this card's currency.
            context.push(
              '/banks/detail?bankName=${Uri.encodeComponent(account.bankName)}'
              '&currency=${Uri.encodeComponent(account.currency)}',
            );
          },
        ),
        // Never «no bank accounts / 0» for data that is not here
        // yet, or whose source is briefly closed (owner, 05-12).
        loading: () => const BusinessAccountsPendingCard(),
        error: (_, _) => BusinessAccountsPendingCard(
          unavailable: true,
          onRetry: () =>
              ref.invalidate(businessAccountsProvider),
        ),
      );
    if (desktopScale == null || accountsAsync.hasValue) return cards;
    // The «on their way» card keeps a card's size on the computer.
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 300 * desktopScale! + 40),
        child: cards,
      ),
    );
  }
}

/// Computer edition (owner 11-12): the phone's home, in a moderate width —
/// the bank cards and banners on one side, the latest operations beside
/// them (one column when the window is narrow). Phones: unchanged.
Widget _desktopLayout(BuildContext context, WidgetRef ref, Widget phoneColumn) {
  if (!DesktopEdition.enabled) return phoneColumn;
  final recent = ref.watch(employeeCanProvider('transactions'));
  // A phone-like column in the middle of the free area (owner 11-12): the
  // cards keep a phone width; the latest operations follow below them.
  return Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 600),
      child: Column(children: [
        phoneColumn,
        if (recent) const BusinessRecentOps(),
        const SizedBox(height: 24),
      ]),
    ),
  );
}

/// The home bank card while the accounts are on their way (or their source is
/// briefly closed): the card's place and shape, without claiming that the
/// business has no bank accounts. Unavailable: a tap reads them again.
class BusinessAccountsPendingCard extends StatelessWidget {
  const BusinessAccountsPendingCard({
    super.key,
    this.unavailable = false,
    this.onRetry,
  });

  final bool unavailable;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return GestureDetector(
      key: const ValueKey('business-accounts-pending'),
      onTap: unavailable ? onRetry : null,
      child: Container(
        width: double.infinity,
        height: 175,
        margin: const EdgeInsets.symmetric(horizontal: 20),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment(-1.0, -1.0),
            end: Alignment(1.5, 1.5),
            colors: [Color(0xFFC01838), AppColors.primary, Color(0xFF7A1020)],
          ),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Center(
          child: unavailable
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.refresh_rounded,
                        color: Colors.white.withAlpha(200), size: 22),
                    const SizedBox(height: 6),
                    Text(
                      l10n.translate('retry'),
                      style: TextStyle(
                        fontFamily: 'Cairo',
                        fontSize: R.fontSize(context, 13),
                        fontWeight: FontWeight.w600,
                        color: Colors.white.withAlpha(200),
                      ),
                    ),
                  ],
                )
              // The card's place only (this home draws no spinner): the
              // device ledger answers within moments.
              : Semantics(
                  label: l10n.translate('loading'),
                  child: const SizedBox.shrink(),
                ),
        ),
      ),
    );
  }
}
