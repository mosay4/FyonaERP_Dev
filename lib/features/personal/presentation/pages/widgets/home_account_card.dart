import '../../../../../core/bank_logos/bank_logo_widgets.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import '../../../../../core/theme/app_colors.dart';
import '../../../../../core/localization/app_localizations.dart';
import '../../../../../shared/widgets/two_tone_icon.dart';
import '../../../../../shared/widgets/two_tone_icons.dart';
import '../../../data/models/personal_models.dart';
import '../../../../../core/responsive/r_api.dart';
import '../../../../../core/utils/currency_formatter.dart' show currencyFlagEmoji, currencyLabel, fmtNum;
import '../../../../../shared/widgets/app_icon_badge.dart';
import '../../../../../shared/widgets/account_type_bar.dart';
import '../../../domain/services/personal_finance_service.dart';

/// Display-dedup key of the Personal home card. Cash collapses per bucket
/// (YER_NEW shares YER's); a bank account is keyed by currency AND type, so
/// USD جاري and USD توفير in one bank are two entries, never one.
String homeAccountLogicalKey(PersonalBankAccount a) {
  final cur = a.currency.trim().toUpperCase();
  final name = a.bankName.trim();
  final isCash = name == 'كاش' || name == 'Cash' || name == 'CASH';
  if (isCash) return cur == 'YER_NEW' ? 'YER' : cur;
  return '$cur|${a.accountType}';
}

class HomeAccountCard extends StatefulWidget {
  final List<PersonalBankAccount> accounts;
  final void Function(PersonalBankAccount account)? onAccountTap;

  /// When true, accounts are kept per (currency + account type) instead of
  /// collapsing to one row per currency. Business uses this so a currency that
  /// exists as BOTH جاري and توفير shows two independent entries. Default
  /// false → Personal behavior is byte-for-byte unchanged.
  final bool distinctAccountTypes;

  /// Bank Logo Engine scope (personal user / business branch): each card
  /// shows its bank's logo (owner, 01-12). Null → the default icon.
  final String? logoScope;

  /// Computer edition (owner 11-12): the same cards, enlarged by this factor
  /// across the full width — the focused card in the middle and parts of the
  /// previous and next cards on its sides. Null (phones): unchanged.
  final double? desktopScale;

  const HomeAccountCard({
    super.key,
    required this.accounts,
    this.onAccountTap,
    this.distinctAccountTypes = false,
    this.logoScope,
    this.desktopScale,
  });

  @override
  State<HomeAccountCard> createState() => _HomeAccountCardState();
}

class _HomeAccountCardState extends State<HomeAccountCard> {
  int _activeIndex = 0;
  final Map<String, ValueNotifier<int>> _currencyPage = {};
  PageController? _pageCtrl;
  double _currentPage = 0;

  /// The banks the pager was built for, and whether the pager is on screen.
  String? _signature;
  bool _pagerShown = false;

  /// The pager's card share of the width (0.62 on phones).
  double _fraction = 0.62;

  /// Phone design size of one card; the computer scales it.
  static const double _phoneCardWidth = 300;
  static const double _phoneCardHeight = 165;

  PageController _newController(int page) {
    // keepPage: false — a restored page from PageStorage could disagree with
    // the focused-card state below (shrunk, half-transparent current card).
    final controller = PageController(
      viewportFraction: _fraction,
      initialPage: page,
      keepPage: false,
    );
    controller.addListener(() {
      if (!identical(controller, _pageCtrl) || !controller.hasClients) return;
      final v = controller.page ?? _currentPage;
      if ((v - _currentPage).abs() > 0.01 && mounted) {
        setState(() => _currentPage = v);
      }
    });
    return controller;
  }

  /// A branch switch or a data reload (the card passes through its empty
  /// state while loading) gives the pager a new set of banks or re-mounts
  /// it. Its controller then starts exactly at the focused card, so the
  /// focused card is always full size and opacity — no swipe needed.
  void _syncPager(List<_BankGroup> groups, {double fraction = 0.62}) {
    final resized = (fraction - _fraction).abs() > 0.004;
    _fraction = fraction;
    if (groups.length <= 1) {
      // Empty while loading / one bank: no pager. The focused bank is kept
      // for a reload of the same banks.
      _pagerShown = false;
      return;
    }
    // The SET of banks: the same banks arriving in another order (a reload
    // after a sync) are the same pager — it must not jump back to the first
    // card or be rebuilt (owner 09-12: cards flickering / one over another).
    final signature = ([for (final g in groups) g.name]..sort()).join('\u0001');
    final changed = signature != _signature;
    if (changed) {
      // Other banks (a branch switch): start at the first card.
      _signature = signature;
      _activeIndex = 0;
    }
    if (changed || !_pagerShown || resized) {
      _activeIndex = _activeIndex.clamp(0, groups.length - 1);
      _currentPage = _activeIndex.toDouble();
      final old = _pageCtrl;
      _pageCtrl = _newController(_activeIndex);
      // The old pager (keyed by its banks) detaches first; then dispose.
      if (old != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
      _pagerShown = true;
    }
  }

  @override
  void dispose() {
    _pageCtrl?.dispose();
    for (final n in _currencyPage.values) {
      n.dispose();
    }
    super.dispose();
  }

  /// Logical currency key for display dedup. Mirrors the engine's cash
  /// bucket rule (YER_NEW shares YER's bucket; YER_OLD stays distinct) and
  /// uses the exact code otherwise — read-only, no engine change. Restore
  /// merge keeps the source clean; this keeps the card truthful even when
  /// historical duplicate rows exist.
  static String _logicalCurrencyKey(PersonalBankAccount a) =>
      homeAccountLogicalKey(a);

  List<_BankGroup> get _grouped {
    final map = <String, List<PersonalBankAccount>>{};
    for (final a in widget.accounts) {
      final key = a.bankName;
      map.putIfAbsent(key, () => []).add(a);
    }
    return map.entries
        .map((e) {
          var rows = e.value;
          // Business keeps EVERY currency+type as an independent entry: a
          // currency that exists as both جاري and توفير must show two rows.
          if (widget.distinctAccountTypes) {
            // Business all-branches: the SAME bank/currency/type exists once
            // per branch. Sum them into ONE row (50 + 500 = 550) instead of
            // showing only the first branch's balance.
            final merged = <String, PersonalBankAccount>{};
            for (final a in rows) {
              final key =
                  '${a.currency.trim().toUpperCase()}|${a.accountType}';
              final existing = merged[key];
              if (existing == null) {
                merged[key] = a;
              } else {
                merged[key] = PersonalBankAccount(
                  id: existing.id,
                  bankName: existing.bankName,
                  balance: existing.balance + a.balance,
                  currency: existing.currency,
                  notes: existing.notes,
                  accountType: existing.accountType,
                );
              }
            }
            return _BankGroup(name: e.key, accounts: merged.values.toList());
          }
          // Cash: one logical row per currency bucket. Historical duplicate
          // rows (same bucket) collapse here with SUMMED balances — a stale
          // zero stub can never again be the visible card while the money
          // sits on its twin. Identity taps through to the canonical
          // (first non-zero, else first) row.
          if (rows.isNotEmpty && isCashAccount(rows.first.bankName)) {
            rows = PersonalFinanceService.canonicalCashAccounts(rows);
          }
          final seen = <String>{};
          final unique = <PersonalBankAccount>[];
          for (final a in rows) {
            if (seen.add(_logicalCurrencyKey(a))) unique.add(a);
          }
          return _BankGroup(name: e.key, accounts: unique);
        })
        .toList()
      // Cash is always the first card (the right-most in Arabic), in both
      // sections, whatever order the banks were added in (owner, 02-12).
      // The other banks keep the place they were first shown in: a reload
      // that lists them in another order never reshuffles the cards.
      ..sort((a, b) {
        final cash = (isCashAccount(a.name) ? 0 : 1)
            .compareTo(isCashAccount(b.name) ? 0 : 1);
        if (cash != 0) return cash;
        return _place(a.name).compareTo(_place(b.name));
      });
  }

  /// The order the banks were first shown in (this screen's lifetime).
  final List<String> _shownOrder = [];
  int _place(String bank) {
    final at = _shownOrder.indexOf(bank);
    if (at >= 0) return at;
    _shownOrder.add(bank);
    return _shownOrder.length - 1;
  }

  ValueNotifier<int> _getCurrencyNotifier(String bankName) {
    return _currencyPage.putIfAbsent(bankName, () => ValueNotifier(0));
  }

  @override
  Widget build(BuildContext context) {
    final k = widget.desktopScale;
    if (k != null) {
      return LayoutBuilder(builder: (context, box) {
        final cardW = _phoneCardWidth * k + 12;
        final fraction = (cardW / box.maxWidth).clamp(0.2, 1.0);
        return _build(context, fraction: fraction, k: k);
      });
    }
    return _build(context);
  }

  /// Computer (owner 11-12): the pager drags smoothly with the mouse, turns
  /// with the wheel, and its edges fade so the side cards read as «more».
  Widget _deskPager(double? k, Widget pager) {
    if (k == null) return pager;
    return Listener(
      onPointerSignal: (e) {
        if (e is! PointerScrollEvent) return;
        final c = _pageCtrl;
        if (c == null || !c.hasClients || _wheelBusy) return;
        final d = e.scrollDelta.dy.abs() > e.scrollDelta.dx.abs() ? e.scrollDelta.dy : e.scrollDelta.dx;
        if (d.abs() < 4) return;
        final groups = _grouped.length;
        final next = (_activeIndex + (d > 0 ? 1 : -1)).clamp(0, groups - 1);
        if (next == _activeIndex) return;
        _wheelBusy = true;
        c
            .animateToPage(next, duration: const Duration(milliseconds: 420), curve: Curves.easeOutCubic)
            .whenComplete(() => _wheelBusy = false);
      },
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          dragDevices: {
            PointerDeviceKind.touch,
            PointerDeviceKind.mouse,
            PointerDeviceKind.trackpad,
            PointerDeviceKind.stylus,
          },
          scrollbars: false,
        ),
        child: ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (r) => const LinearGradient(
            colors: [Color(0x33FFFFFF), Colors.white, Colors.white, Color(0x33FFFFFF)],
            stops: [0, .14, .86, 1],
          ).createShader(r),
          child: pager,
        ),
      ),
    );
  }

  bool _wheelBusy = false;

  /// A card at the computer's size: the phone card, scaled as a picture.
  Widget _sized(Widget card, double? k) => k == null
      ? card
      : SizedBox(
          width: _phoneCardWidth * k,
          height: _phoneCardHeight * k,
          child: FittedBox(
            child: SizedBox(width: _phoneCardWidth, height: _phoneCardHeight, child: card),
          ),
        );

  Widget _build(BuildContext context, {double fraction = 0.62, double? k}) {
    final groups = _grouped;
    _syncPager(groups, fraction: fraction);
    if (groups.isEmpty) return k == null ? const _EmptyCard() : Center(child: _sized(const _EmptyCard(), k));

    if (groups.length == 1) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: k == null ? 20 : 0),
        child: k != null ? Center(child: _sized(_WalletCard(
          logoScope: widget.logoScope,
          group: groups[0],
          isActive: true,
          currencyPage: _getCurrencyNotifier(groups[0].name),
          onTap: widget.onAccountTap == null
              ? null
              : () {
                  final notifier = _getCurrencyNotifier(groups[0].name);
                  final idx = notifier.value.clamp(0, groups[0].accounts.length - 1);
                  widget.onAccountTap?.call(groups[0].accounts[idx]);
                },
        ), k)) : _WalletCard(
          logoScope: widget.logoScope,
          group: groups[0],
          isActive: true,
          currencyPage: _getCurrencyNotifier(groups[0].name),
          onTap: widget.onAccountTap == null
              ? null
              : () {
                  final notifier = _getCurrencyNotifier(groups[0].name);
                  final idx = notifier.value.clamp(0, groups[0].accounts.length - 1);
                  widget.onAccountTap?.call(groups[0].accounts[idx]);
                },
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          // Computer: room above and below for the cards' shadows (clipped strip).
          height: k == null ? 165 : _phoneCardHeight * k + 44,
          child: _deskPager(k, PageView.builder(
            key: ValueKey(_pageCtrl),
            controller: _pageCtrl,
            padEnds: true,
            // Computer: the neighbours show ~40% each, cut at the edges.
            clipBehavior: k == null ? Clip.none : Clip.hardEdge,
            physics: k == null
                ? null
                : const PageScrollPhysics(parent: BouncingScrollPhysics()),
            itemCount: groups.length,
            onPageChanged: (i) {
              HapticFeedback.lightImpact();
              setState(() => _activeIndex = i);
            },
            itemBuilder: (context, i) {
              final bn = groups[i].name;
              final rel = i - _currentPage;
              final dist = rel.abs().clamp(0.0, 2.0);

              final t = (dist / 1.5).clamp(0.0, 1.0);
              final angle = rel.clamp(-1.0, 1.0) * -0.12;
              final scale = 1.0 - (t * 0.2);
              final opacity = 1.0 - (t * 0.5);

              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: AnimatedOpacity(
                  opacity: opacity,
                  // Computer: follows the drag frame by frame (no lag).
                  duration: k == null ? const Duration(milliseconds: 100) : Duration.zero,
                  child: Transform(
                    alignment: Alignment.center,
                    transform: Matrix4.identity()
                      ..setEntry(3, 2, 0.001)
                      ..rotateY(angle)
                      ..setEntry(0, 0, scale)
                      ..setEntry(1, 1, scale),
                    child: _sized(_WalletCard(
                      logoScope: widget.logoScope,
                      group: groups[i],
                      isActive: i == _activeIndex,
                      currencyPage: _getCurrencyNotifier(bn),
                      onTap: widget.onAccountTap == null
                          ? null
                          : () {
                              if (i == _activeIndex) {
                                final notifier = _getCurrencyNotifier(bn);
                                final idx = notifier.value.clamp(0, groups[i].accounts.length - 1);
                                widget.onAccountTap?.call(groups[i].accounts[idx]);
                              } else {
                                HapticFeedback.mediumImpact();
                                _pageCtrl!.animateToPage(
                                  i,
                                  duration: const Duration(milliseconds: 400),
                                  curve: Curves.easeOutCubic,
                                );
                              }
                            },
                    ), k),
                  ),
                ),
              );
            },
          )),
        ),
        if (groups.length > 1) ...[
          const SizedBox(height: 12),
          _DotIndicator(count: groups.length, activeIndex: _activeIndex),
        ],
      ],
    );
  }
}

class _BankGroup {
  final String name;
  final List<PersonalBankAccount> accounts;
  _BankGroup({required this.name, required this.accounts});
}

class _WalletCard extends StatelessWidget {
  final _BankGroup group;
  final bool isActive;
  final ValueNotifier<int> currencyPage;
  final VoidCallback? onTap;
  final String? logoScope;

  const _WalletCard({
    this.logoScope,
    required this.group,
    required this.isActive,
    required this.currencyPage,
    this.onTap,
  });

  /// The bank's logo when it has one; the default icon in white (the red
  /// icon did not show on the red card).
  Widget _bankIcon() {
    final fallback = AppIconBadge(
      icon: TwoToneIcons.bank.outline,
      size: 32,
      iconSize: 15,
      backgroundColor: Colors.white.withAlpha(20),
      borderColor: Colors.white.withAlpha(30),
      accentColor: Colors.white,
    );
    final scope = logoScope;
    if (scope == null) return fallback;
    return BankLogo(
      scope: scope,
      bankName: group.name,
      size: 32,
      radius: 10,
      auto: !isCashAccount(group.name),
      currencies: [for (final a in group.accounts) a.currency],
      fallback: fallback,
    );
  }

  @override
  Widget build(BuildContext context) {
    final hasMultiple = group.accounts.length > 1;
    final l10n = AppLocalizations.of(context);

    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment(-1.0, -1.0),
            end: Alignment(1.5, 1.5),
            colors: [Color(0xFFC01838), AppColors.primary, Color(0xFF7A1020)],
          ),
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
              color: AppColors.primary.withAlpha(isActive ? 90 : 40),
              blurRadius: 28,
              offset: const Offset(0, 12),
            ),
            BoxShadow(
              color: AppColors.primaryDark.withAlpha(isActive ? 50 : 20),
              blurRadius: 40,
              offset: const Offset(0, 17),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                top: -20, right: -12,
                child: _dc(60, 12),
              ),
              Positioned(
                bottom: -20, left: -8,
                child: _dc(68, 8),
              ),
              Positioned(
                top: 30, left: -24,
                child: _dc(48, 6),
              ),
              Positioned(
                bottom: 22, right: -16,
                child: _dc(40, 5),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _bankIcon(),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          isCashAccount(group.name) ? cashDisplayName() : group.name,
                          style: TextStyle(
                            fontFamily: 'Cairo',
                            fontSize: R.fontSize(context, 13),
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (hasMultiple) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            color: Colors.white.withAlpha(20),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            l10n.translate('personalCurrenciesCount', params: {'count': '${group.accounts.length}'}),
                            style: TextStyle(
                              fontFamily: 'Cairo',
                              fontSize: R.fontSize(context, 9),
                              fontWeight: FontWeight.w700,
                              color: Colors.white.withAlpha(180),
                            ),
                          ),
                        ),
                      ] else ...[
                        if (group.accounts.first.accountType != 'cash') ...[
                          const SizedBox(width: 6),
                          AccountTypeBadge(
                              type: group.accounts.first.accountType,
                              dense: true),
                        ],
                      ],
                    ],
                  ),
                  const SizedBox(height: 10),
                  ValueListenableBuilder<int>(
                    valueListenable: currencyPage,
                    builder: (context, cPage, _) {
                      final account = group.accounts[cPage.clamp(0, group.accounts.length - 1)];
                      final curLabel = _currencyDisplay(account.currency, l10n);
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // Long balances shrink to fit — never cut.
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                            fmtNum(account.balance),
                            maxLines: 1,
                            softWrap: false,
                            style: TextStyle(
                              fontFamily: 'Cairo',
                              fontSize: R.fontSize(context, 22),
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                              height: 1.0,
                            ),
                          ),
                          ),
                          const SizedBox(height: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.white.withAlpha(25),
                              borderRadius: BorderRadius.circular(5),
                              border: Border.all(color: Colors.white.withAlpha(40), width: 0.5),
                            ),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                              curLabel,
                              maxLines: 1,
                              softWrap: false,
                              style: TextStyle(
                                fontFamily: 'Cairo',
                                fontSize: R.fontSize(context, 9),
                                fontWeight: FontWeight.w600,
                                color: Colors.white.withAlpha(220),
                              ),
                            ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                  if (hasMultiple && isActive) ...[
                    const SizedBox(height: 6),
                    _CurrencyWheel(
                      accounts: group.accounts,
                      currencyPage: currencyPage,
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _dc(double s, double a) => Container(
        width: s,
        height: s,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.white.withAlpha(a.toInt()),
        ),
      );
}

class _CurrencyWheel extends StatelessWidget {
  final List<PersonalBankAccount> accounts;
  final ValueNotifier<int> currencyPage;

  const _CurrencyWheel({
    required this.accounts,
    required this.currencyPage,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);

    if (accounts.length == 1) {
      final a = accounts.first;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: AccountTypeBadge(type: a.accountType, dense: true),
      );
    }

    return SizedBox(
      height: 32,
      child: ValueListenableBuilder<int>(
        valueListenable: currencyPage,
        builder: (context, cIndex, _) {
          // A branch switch can replace the accounts list while this stateful
          // card keeps its old page index. Clamp before indexing; otherwise
          // the wheel throws RangeError and renders the white empty strip.
          final cPage = cIndex.clamp(0, accounts.length - 1);
          if (cPage != cIndex) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (currencyPage.value != cPage) currencyPage.value = cPage;
            });
          }
          final a = accounts[cPage];
          final hasNext = cPage < accounts.length - 1;
          final hasPrev = cPage > 0;

          return Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: hasPrev
                    ? () {
                        HapticFeedback.lightImpact();
                        currencyPage.value = cPage - 1;
                      }
                    : null,
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: hasPrev ? Colors.white.withAlpha(25) : Colors.white.withAlpha(10),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.white.withAlpha(hasPrev ? 40 : 12), width: 0.5),
                  ),
                  child: TwoToneIcon(
                    data: TwoToneIcons.arrowRight,
                    size: 17,
                    outlineColor: hasPrev ? Colors.white.withAlpha(220) : Colors.white.withAlpha(60),
                    detailColor: hasPrev ? AppColors.primary : Colors.white.withAlpha(60),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (a.accountType != 'cash')
                Container(
                  height: 26,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(
                    color: Colors.white.withAlpha(25),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.white.withAlpha(40), width: 0.5),
                  ),
                  child: Center(
                    child: AccountTypeBadge(type: a.accountType, dense: true),
                  ),
                ),
              const SizedBox(width: 8),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: hasNext
                    ? () {
                        HapticFeedback.lightImpact();
                        currencyPage.value = cPage + 1;
                      }
                    : null,
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: hasNext ? Colors.white.withAlpha(25) : Colors.white.withAlpha(10),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.white.withAlpha(hasNext ? 40 : 12), width: 0.5),
                  ),
                  child: TwoToneIcon(
                    data: TwoToneIcons.arrowLeft,
                    size: 17,
                    outlineColor: hasNext ? Colors.white.withAlpha(220) : Colors.white.withAlpha(60),
                    detailColor: hasNext ? AppColors.primary : Colors.white.withAlpha(60),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _DotIndicator extends StatelessWidget {
  final int count;
  final int activeIndex;

  const _DotIndicator({required this.count, required this.activeIndex});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List.generate(count, (i) {
        final isActive = i == activeIndex;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 350),
          curve: Curves.easeOutCubic,
          margin: const EdgeInsets.symmetric(horizontal: 3),
          width: isActive ? 22 : 6,
          height: 6,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(3),
            color: isActive
                ? AppColors.primary
                : AppColors.primary.withAlpha(60),
          ),
        );
      }),
    );
  }
}

class _EmptyCard extends StatelessWidget {
  const _EmptyCard();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Center(
      child: Container(
        width: double.infinity,
        margin: const EdgeInsets.symmetric(horizontal: 20),
        padding: const EdgeInsets.all(20),
        height: 175,
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment(-1.0, -1.0),
            end: Alignment(1.5, 1.5),
            colors: [
              Color(0xFFC01838),
              AppColors.primary,
              Color(0xFF7A1020),
            ],
          ),
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
              color: AppColors.primary.withAlpha(100),
              blurRadius: 24,
              offset: const Offset(0, 8),
            ),
            BoxShadow(
              color: AppColors.primaryDark.withAlpha(60),
              blurRadius: 40,
              offset: const Offset(0, 16),
            ),
          ],
        ),
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(
              top: -20,
              right: -12,
              child: _ec(60, 12),
            ),
            Positioned(
              bottom: -20,
              left: -8,
              child: _ec(68, 8),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: [
                AppIconBadge(
                  icon: TwoToneIcons.wallet.outline,
                  size: 36,
                  iconSize: 18,
                  backgroundColor: Colors.white.withAlpha(20),
                  borderColor: Colors.white.withAlpha(30),
                ),
                const SizedBox(height: 8),
                Text(
                  l10n.translate('noBankAccounts'),
                  style: TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: R.fontSize(context, 13),
                    fontWeight: FontWeight.w600,
                    color: Colors.white.withAlpha(180),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '0',
                  style: TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: R.fontSize(context, 26),
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                    height: 1.0,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  l10n.translate('addBankAccountToStart'),
                  style: TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: R.fontSize(context, 10),
                    color: Colors.white.withAlpha(100),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _ec(double s, double a) => Container(
        width: s,
        height: s,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.white.withAlpha(a.toInt()),
        ),
      );
}

String _accountTypeKey(String type) {
  switch (type) {
    case 'checking': return 'accountTypeCheckingFull';
    case 'savings': return 'accountTypeSavingsFull';
    case 'credit': return 'accountTypeCreditFull';
    case 'wallet': return 'accountTypeWalletFull';
    case 'cash': return 'accountTypeCashFull';
    default: return 'accountTypeCheckingFull';
  }
}


String _currencyDisplay(String currency, AppLocalizations l10n) {
  // Compact badge → the short ISO code (YER_OLD, YER_NEW, SAR, USD, …) so a
  // long name can never crowd or wrap next to the balance.
  final flag = currencyFlagEmoji(currency);
  final label = currencyLabel(currency, locale: l10n.locale.languageCode);
  return flag.isEmpty ? label : '$flag $label';
}
