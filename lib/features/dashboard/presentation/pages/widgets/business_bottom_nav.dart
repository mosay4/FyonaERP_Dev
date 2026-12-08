import '../../../../../shared/widgets/design_exit_guard.dart';
import '../../../../workspace/presentation/workspace_providers.dart';
import 'package:flutter/material.dart';
import '../../../../employees/presentation/providers/employee_navigation_guard.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../../../shared/widgets/maintenance_motion.dart';
import '../../../../../core/localization/app_localizations.dart';
import '../../../../../shared/widgets/liquid_glass_nav_bar.dart';
import '../../../../../core/router/route_names.dart';
import 'business_icon_theme.dart';
import 'business_services_grid.dart';
import '../../../../personal/presentation/providers/merchant_unread_provider.dart';
import '../../../../purchases/presentation/providers/purchase_providers.dart';
import '../../../../sales/presentation/providers/sale_providers.dart';
import '../../../../../shared/widgets/unsaved_exit_dialog.dart';
import '../../../../employees/presentation/providers/employee_providers.dart';

/// Business bottom navigation — الرئيسية / البنوك / الديون / التقارير.
///
/// Metrics mirror the personal `HomeBottomNav` (height 68 + pad, surface +
/// 0.5 top border, 36px chip, 18px glyph, 10sp label). Glyphs and colors follow
/// the approved PDF exactly: outline bank / coin-$ / doc-chart in grey, the
/// active home as a solid house in PDF crimson on the pink chip (no extra
/// circle or indicator bar, as drawn). Home and banks are live; debts and
/// reports are shells until their steps land.
class BusinessBottomNav extends ConsumerStatefulWidget {
  const BusinessBottomNav({super.key});
  @override
  ConsumerState<BusinessBottomNav> createState() => _BusinessBottomNavState();
}

class _BusinessBottomNavState extends ConsumerState<BusinessBottomNav> {
  static const _items = [
    _BizNavItem(icon: Icons.home_rounded, labelKey: 'bizHome', route: null),
    _BizNavItem(icon: Icons.account_balance_outlined, labelKey: 'bizBanks'),
    _BizNavItem(icon: Icons.monetization_on_outlined, labelKey: 'bizDebts'),
    _BizNavItem(
      icon: Icons.assessment_outlined,
      labelKey: 'bizReports',
      route: RouteNames.reports,
    ),
  ];

  /// A tap is still being handled (guards / maintenance check are async).
  bool _navigating = false;

  /// The tab root a tap opens.
  static String _tabRoute(int i) => switch (i) {
        1 => '/banks',
        2 => RouteNames.debts,
        3 => RouteNames.reports,
        _ => RouteNames.dashboard,
      };

  Future<void> _onTap(BuildContext context, WidgetRef ref, int i) async {
    // Fast repeated taps used to stack Debts / Reports pages on top of each
    // other (push) until Android killed the app for memory and it reopened
    // on the logo (owner, 04-12). One tap at a time; a tab REPLACES the
    // current page; the open tab's own root is not reopened.
    if (_navigating) return;
    if (GoRouterState.of(context).uri.path == _tabRoute(i)) return;
    _navigating = true;
    try {
      await _open(context, ref, i);
    } finally {
      _navigating = false;
    }
  }

  Future<void> _open(BuildContext context, WidgetRef ref, int i) async {
    HapticFeedback.lightImpact();
    if (!await _leaveInvoiceIfNeeded(context, ref)) return;
    if (!context.mounted) return;
    final item = _items[i];
    const keys = {
      'bizBanks': 'business/banks',
      'bizDebts': 'business/debts',
      'bizReports': 'business/reports',
    };
    final mk = keys[item.labelKey];
    if (mk != null &&
        await blockIfMaintenance(context, mk,
            label: AppLocalizations.of(context).translate(item.labelKey))) {
      return;
    }
    if (!context.mounted) return;
    if (item.route != null) {
      // Reports section is LIVE — same shell, replaces the page like /banks.
      context.go(item.route!);
      return;
    }
    if (i == 0) {
      context.go(RouteNames.dashboard);
      return;
    }
    if (i == 1) {
      // Banks section is live now.
      context.go('/banks');
      return;
    }
    if (i == 2) {
      // Debts section (لك عند العملاء / عليك للموردين) is live now.
      context.go(RouteNames.debts);
      return;
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            AppLocalizations.of(context).translate('bizComingSoon'),
            style: const TextStyle(fontFamily: 'Cairo'),
          ),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
        ),
      );
  }

  /// Bottom navigation must never bypass the sale/purchase invoice guard.
  /// The back arrow and system back already use PopScope, but `go` replaces
  /// the shell route and skips it; this asks the same keep/discard/cancel
  /// question before any bottom-tab navigation away from a filled invoice.
  Future<bool> _leaveInvoiceIfNeeded(
    BuildContext context,
    WidgetRef ref,
  ) async {
    if (employeePermissionsLeaveGuard != null &&
        !await employeePermissionsLeaveGuard!())
      return false;
    final path = GoRouterState.of(context).uri.path;
    final isSale = path == RouteNames.salesAdd;
    final isPurchase = path == RouteNames.purchasesAdd;
    final isDesign = path == RouteNames.invoicesDesignEdit;
    if (isDesign && designLeaveGuard != null) {
      return designLeaveGuard!(context);
    }
    if (!isSale && !isPurchase) return true;
    final hasData = isSale
        ? ref.read(saleDraftProvider).hasEnteredData
        : ref.read(purchaseDraftProvider).hasEnteredData;
    if (!hasData) return true;
    final action = await showUnsavedExitDialog(context);
    if (action == UnsavedExitAction.cancel) return false;
    if (action == UnsavedExitAction.discard) {
      if (isSale) {
        ref.read(saleDraftProvider.notifier).reset();
      } else {
        ref.read(purchaseDraftProvider.notifier).reset();
      }
    }
    return true;
  }

  /// Where each home button leads (the bar marks the one that is open).
  static const _serviceRoutes = {
    'bizSaleInvoice': RouteNames.salesAdd,
    'bizPurchaseInvoice': RouteNames.purchasesAdd,
    'bizReturns': RouteNames.returns,
    'bizCustomers': RouteNames.customers,
    'bizSuppliers': RouteNames.suppliers,
    'bizWarehouse': RouteNames.inventory,
    'bizExpenses': RouteNames.businessIncomeExpense,
    'bizReconcile': RouteNames.reconciliation,
    'bizInvoices': RouteNames.invoices,
    'bizTransactions': RouteNames.businessTransactions,
    'bizEmployees': '/employees',
    'bizSara': RouteNames.ai,
  };

  Future<void> _onService(BuildContext context, String key) async {
    if (_navigating) return;
    final route = _serviceRoutes[key];
    if (route != null && GoRouterState.of(context).uri.path.startsWith(route)) return;
    _navigating = true;
    try {
      HapticFeedback.lightImpact();
      if (!await _leaveInvoiceIfNeeded(context, ref) || !context.mounted) return;
      await BusinessServicesGrid.open(context, key);
    } finally {
      _navigating = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final unread = ref.watch(debtUnreadProvider('merchant')).valueOrNull ?? 0;
    final allowed = [
      ref.watch(employeeCanProvider('dashboard')),
      ref.watch(employeeCanProvider('banks')),
      ref.watch(businessVisibleProvider('debts')),
      ref.watch(employeeAnyReportProvider),
    ];
    final visible = <(int, _BizNavItem)>[
      for (var i = 0; i < _items.length; i++)
        if (allowed[i])
          (i, _items[i]),
    ];
    final path = GoRouterState.of(context).uri.path;
    final currentOriginal = path.startsWith('/banks')
        ? 1
        : path.startsWith('/debts')
        ? 2
        : path.startsWith('/reports')
        ? 3
        : 0;
    // Owner 08-12: an employee whose Banks / Debts / Reports are off had an
    // EMPTY bar. The free places take the home buttons this employee may
    // use, in the home screen's order — the bar follows the permissions.
    final services = ref.watch(employeeWorkspaceCompanyProvider) != null &&
            visible.length < _items.length
        ? BusinessServicesGrid.allowedKeys(ref)
            .take(_items.length - visible.length)
            .toList()
        : const <String>[];
    final openService = services.indexWhere(
      (k) => _serviceRoutes[k] != null && path.startsWith(_serviceRoutes[k]!),
    );
    final currentIndex = openService >= 0
        ? visible.length + openService
        : visible.indexWhere((e) => e.$1 == currentOriginal);
    final l10n = AppLocalizations.of(context);
    return LiquidGlassNavBar(
      currentIndex: currentIndex,
      accent: bizIconRed(context),
      onTap: (vi) => vi < visible.length
          ? _onTap(context, ref, visible[vi].$1)
          : _onService(context, services[vi - visible.length]),
      items: [
        for (final (originalIndex, item) in visible)
          LiquidGlassNavItem(
            label: l10n.translate(item.labelKey),
            badge: originalIndex == 2 && unread > 0,
            icon: (active, color) => Icon(item.icon, size: 20, color: color),
          ),
        for (final key in services)
          LiquidGlassNavItem(
            label: l10n.translate(key),
            badge: false,
            icon: (active, color) =>
                BusinessServicesGrid.glyph(context, key, size: 20, color: color),
          ),
      ],
    );
  }
}

class _BizNavItem {
  final IconData icon;
  final String labelKey;
  final String? route;
  const _BizNavItem({required this.icon, required this.labelKey, this.route});
}
