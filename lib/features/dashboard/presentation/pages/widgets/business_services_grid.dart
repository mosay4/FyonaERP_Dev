import '../../../../reconciliation/data/reconciliation_api.dart';
import '../../../../workspace/presentation/workspace_providers.dart';
import '../../../../core_business/presentation/providers/business_all_branches_provider.dart';
import 'package:flutter/material.dart';
import '../../../../core_business/data/local_directory/directory_pilot.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import '../../../../../shared/providers/platform_controls_provider.dart';
import '../../../../../shared/widgets/maintenance_motion.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../providers/business_dashboard_providers.dart';
import '../../../../../core/localization/app_localizations.dart';
import '../../../../../core/responsive/r_api.dart';
import '../../../../../core/router/route_names.dart';
import 'package:hugeicons/hugeicons.dart';

import '../../../../../core/theme/app_colors.dart';
import '../../../../branches/data/branch_scope.dart';
import '../../../../core_business/presentation/widgets/business_online_gate.dart';

import '../../../../../shared/widgets/two_tone_icon.dart';
import '../../../../../shared/widgets/two_tone_icons.dart';
import 'package:fyona_flutter/core/tour/fyona_tour.dart';

/// Business services grid — the 9 shell buttons from the approved PDF design
/// (`FYONA_Main_Screen.pdf`).
///
/// Layout metrics mirror the personal home grid (3 per row, 8px tile gap,
/// card radius 12, label 11/w600). Glyphs and colors follow the PDF exactly:
/// crimson [bizIconRed] on a light-pink chip [bizIconChip], including the
/// mixed solid/outline compositions (invoice+$ badge, cart+receipt,
/// wallet+arrow, person+box). Every button is a shell: taps acknowledge with
/// haptics + a "coming soon" note until the features are wired. Nothing here
/// touches the personal section.
class BusinessServicesGrid extends ConsumerWidget {
  const BusinessServicesGrid({super.key});

  static const _rows = [
    ['bizSaleInvoice', 'bizPurchaseInvoice', 'bizReturns'],
    ['bizCustomers', 'bizSuppliers', 'bizWarehouse'],
    ['bizExpenses', 'bizReconcile', 'bizInvoices'],
    ['bizTransactions', 'bizSara', 'bizEmployees'],
  ];

  /// The same visual language as the Personal home grid: ONE two-tone
  /// icon per button (32px, theme-aware grey outline + the burgundy
  /// detail accent). No colored chips, no per-button palettes.
  static Widget _glyph(BuildContext context, String key) => glyph(context, key);

  /// The button's icon; [size]/[color] let the bottom bar reuse it.
  static Widget glyph(BuildContext context, String key, {double size = 32, Color? color}) {
    final grey = color ?? AppColors.textSecondary;
    final accent = color ?? AppColors.primary;
    switch (key) {
      case 'bizSaleInvoice':
        // Sale invoice: a receipt with the money mark — one clear outline, no red marks (owner, 02-12).
        return TwoToneIcon(
          data: const TwoToneIconData(outline: HugeIcons.strokeRoundedReceiptDollar),
          size: size,
          outlineColor: grey,
        );
      case 'bizPurchaseInvoice':
        // Purchase invoice: the shopping cart — one clear outline, no red marks (owner, 02-12).
        return TwoToneIcon(
          data: const TwoToneIconData(outline: HugeIcons.strokeRoundedShoppingCart01),
          size: size,
          outlineColor: grey,
        );
      case 'bizReturns':
        return TwoToneIcon(
          data: TwoToneIcons.repeat,
          size: size,
          outlineColor: grey,
          detailColor: accent,
        );
      case 'bizCustomers':
        return TwoToneIcon(
          data: TwoToneIcons.users,
          size: size,
          outlineColor: grey,
          detailColor: accent,
        );
      case 'bizSuppliers':
        return TwoToneIcon(
          data: TwoToneIcons.truck,
          size: size,
          outlineColor: grey,
          detailColor: accent,
        );
      case 'bizWarehouse':
        // Inventory: a stock box — one clear outline, no red marks (owner, 02-12).
        return TwoToneIcon(
          data: const TwoToneIconData(outline: HugeIcons.strokeRoundedPackage),
          size: size,
          outlineColor: grey,
        );
      case 'bizExpenses':
        // Expense / income: a wallet with money going in and out.
        return TwoToneIcon(
          data: const TwoToneIconData(
            outline: HugeIcons.strokeRoundedWallet02,
            detail: HugeIcons.strokeRoundedArrowDataTransferVertical,
            detailScale: 0.36,
            detailOffsetX: -1,
            detailOffsetY: 1.5,
          ),
          size: size,
          outlineColor: grey,
          detailColor: accent,
        );
      case 'bizReconcile':
        return TwoToneIcon(
          data: TwoToneIcons.check,
          size: size,
          outlineColor: grey,
          detailColor: accent,
        );
      case 'bizInvoices':
        // All invoices: a stack of papers — one clear outline, no red marks (owner, 02-12).
        return TwoToneIcon(
          data: const TwoToneIconData(outline: HugeIcons.strokeRoundedFiles02),
          size: size,
          outlineColor: grey,
        );
      case 'bizTransactions':
        // Transactions: money moving — one clear outline, no red marks (owner, 02-12).
        return TwoToneIcon(
          data: const TwoToneIconData(outline: HugeIcons.strokeRoundedTransaction),
          size: size,
          outlineColor: grey,
        );
      case 'bizEmployees':
        // Employees: a staff ID card — one clear outline, no red marks (owner, 02-12).
        return TwoToneIcon(
          data: const TwoToneIconData(outline: HugeIcons.strokeRoundedIdentityCard),
          size: size,
          outlineColor: grey,
        );
      case 'bizSara':
      default:
        return TwoToneIcon(
          data: TwoToneIcons.sara,
          size: size,
          outlineColor: grey,
          detailColor: accent,
        );
    }
  }

  /// The buttons this user may use here, in the grid's order (employee
  /// rights + the merchant's customization + read-only all-branches).
  static List<String> allowedKeys(WidgetRef ref) {
    const permissionKeys = <String, String>{
      'bizSaleInvoice': 'sales.create',
      'bizPurchaseInvoice': 'purchases.create',
      'bizReturns': 'returns',
      'bizCustomers': 'customers',
      'bizSuppliers': 'suppliers',
      'bizWarehouse': 'inventory',
      'bizExpenses': 'expenses',
      'bizReconcile': 'reconciliation',
      'bizInvoices': 'invoices',
      'bizTransactions': 'transactions',
      'bizSara': 'ai',
      'bizEmployees': 'employees',
    };
    final allowed = _rows
        .expand((r) => r)
        // «جميع الفروع» is read-only: tiles that only start an operation are
        // not shown at all (reading tiles stay).
        .where(
          (key) =>
              !ref.watch(businessReadOnlyProvider) ||
              !const {
                'bizExpenses',
                'bizSaleInvoice',
                'bizPurchaseInvoice',
                'bizReconcile',
              }.contains(key),
        )
        .where(
          // Employee rights AND the merchant's customization (hidden
          // features leave no gap: the rows are rebuilt below).
          (k) => k == 'bizReturns'
              ? ref.watch(businessVisibleProvider('returns')) && (ref.watch(businessVisibleProvider('sales.returns')) || ref.watch(businessVisibleProvider('purchases.returns')))
              : k == 'bizReconcile'
              // Owner 07-12h: hidden with both of its sections.
              ? ref.watch(businessVisibleProvider('reconciliation')) &&
                  ref.watch(reconAnySectionProvider)
              : k == 'bizExpenses'
              ? ref.watch(businessVisibleProvider('income')) ||
                  ref.watch(businessVisibleProvider('expenses'))
              : ref.watch(businessVisibleProvider(permissionKeys[k] ?? 'dashboard')),
        )
        .toList();
    return allowed;
  }

  /// What a home button does — the bottom bar uses the same (owner 08-12).
  ///
  /// The computer edition (owner 11-12) opens the same buttons from its side
  /// menu: [replace] shows the screen in place (no stack of pages), and
  /// [onInvoice] opens a sale/purchase in an invoice session instead.
  static Future<void> open(BuildContext context, String key,
      {bool replace = false, Future<void> Function(String key)? onInvoice}) async {
    // Live buttons navigate; the rest stay shells until their step lands.
    // A button the admin stopped plays the maintenance motion instead.
    final maintenanceKey = kBusinessTileMaintenanceKey[key];
    if (maintenanceKey != null &&
        await blockIfMaintenance(context, maintenanceKey,
            label: AppLocalizations.of(context).translate(key))) {
      return;
    }
    if (!context.mounted) return;
    // Sara always needs the internet. Employees work on the device when
    // the branch is local; only linking an account needs the internet.
    final local = ProviderScope.containerOf(context, listen: false)
            .read(businessLocalLedgerScopeProvider) !=
        null;
    if (key == 'bizSara' || (key == 'bizEmployees' && !local)) {
      if (!await ensureBusinessOnline(context) || !context.mounted) return;
    }
    if (BranchScope.readOnly &&
        (key == 'bizSaleInvoice' ||
            key == 'bizPurchaseInvoice' ||
            key == 'bizReconcile')) {
      await showBusinessReadOnlyDialog(context);
      return;
    }
    if (onInvoice != null &&
        (key == 'bizSaleInvoice' || key == 'bizPurchaseInvoice')) {
      await onInvoice(key);
      return;
    }
    if (key == 'bizSaleInvoice') {
      await _nav(context, RouteNames.salesAdd, replace);
      if (context.mounted) {
        ProviderScope.containerOf(context).invalidate(businessRecentProvider);
      }
      return;
    }
    if (key == 'bizInvoices') {
      await _nav(context, RouteNames.invoices, replace);
      if (context.mounted) {
        ProviderScope.containerOf(context).invalidate(businessRecentProvider);
      }
      return;
    }
    if (key == 'bizPurchaseInvoice') {
      await _nav(context, RouteNames.purchasesAdd, replace);
      if (context.mounted) {
        ProviderScope.containerOf(context).invalidate(businessRecentProvider);
      }
      return;
    }
    if (key == 'bizReturns') {
      await _nav(context, RouteNames.returns, replace);
      if (context.mounted) {
        ProviderScope.containerOf(context).invalidate(businessRecentProvider);
      }
      return;
    }
    if (key == 'bizCustomers') {
      await _nav(context, RouteNames.customers, replace);
      if (context.mounted) {
        ProviderScope.containerOf(context).invalidate(businessRecentProvider);
      }
      return;
    }
    if (key == 'bizSuppliers') {
      await _nav(context, RouteNames.suppliers, replace);
      if (context.mounted) {
        ProviderScope.containerOf(context).invalidate(businessRecentProvider);
      }
      return;
    }
    if (key == 'bizWarehouse') {
      await _nav(context, RouteNames.inventory, replace);
      if (context.mounted) {
        ProviderScope.containerOf(context).invalidate(businessRecentProvider);
      }
      return;
    }
    if (key == 'bizExpenses') {
      await _nav(context, RouteNames.businessIncomeExpense, replace);
      if (context.mounted) {
        ProviderScope.containerOf(context).invalidate(businessRecentProvider);
      }
      return;
    }
    if (key == 'bizTransactions') {
      await _nav(context, RouteNames.businessTransactions, replace);
      if (context.mounted) {
        ProviderScope.containerOf(context).invalidate(businessRecentProvider);
      }
      return;
    }
    if (key == 'bizEmployees') {
      await _nav(context, '/employees', replace);
      if (context.mounted) {
        ProviderScope.containerOf(context).invalidate(businessRecentProvider);
      }
      return;
    }
    if (key == 'bizSara') {
      await _nav(context, RouteNames.ai, replace);
      return;
    }
    if (key == 'bizReconcile') {
      await _nav(context, RouteNames.reconciliation, replace);
      if (context.mounted) {
        ProviderScope.containerOf(context).invalidate(businessRecentProvider);
      }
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

  static Future<void> _nav(BuildContext context, String route, bool replace) async {
    if (replace) {
      context.go(route);
      return;
    }
    await context.push(route);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final allowed = allowedKeys(ref);
    final rows = <List<String>>[];
    for (var i = 0; i < allowed.length; i += 3) {
      rows.add(allowed.sublist(i, (i + 3).clamp(0, allowed.length)));
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Column(
        children: [
          for (var r = 0; r < rows.length; r++) ...[
            if (r > 0) const SizedBox(height: 8),
            Row(
              children: [
                // Natural 3-column grid: the last row keeps the EXACT same
                // tile sizes; its third slot stays completely empty.
                for (var i = 0; i < rows[r].length; i++)
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: rows[r][i] == 'bizSara'
                          ? TourAnchor(id: 'biz.sara', child: _BusinessActionCard(labelKey: rows[r][i]))
                          : _BusinessActionCard(labelKey: rows[r][i]),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _BusinessActionCard extends StatefulWidget {
  final String labelKey;

  const _BusinessActionCard({required this.labelKey});

  @override
  State<_BusinessActionCard> createState() => _BusinessActionCardState();
}

class _BusinessActionCardState extends State<_BusinessActionCard>
    with SingleTickerProviderStateMixin {
  double _scale = 1.0;

  Future<void> _tap(BuildContext context) async {
    HapticFeedback.lightImpact();
    setState(() => _scale = 0.96);
    Future.delayed(const Duration(milliseconds: 120), () {
      if (mounted) setState(() => _scale = 1.0);
    });
    await BusinessServicesGrid.open(context, widget.labelKey);
  }


  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Consumer(builder: (context, ref, _) {
    // Watch only when the app already holds the controls, so building the
    // grid never starts a fetch of its own.
    final live = ProviderScope.containerOf(context, listen: false)
        .exists(platformControlsProvider);
    final stopped = isUnderMaintenance(
      live ? ref.watch(platformControlsProvider).valueOrNull : null,
      kBusinessTileMaintenanceKey[widget.labelKey] ?? '',
    );
    return GestureDetector(
      onTap: () => _tap(context),
      child: AnimatedScale(
        scale: _scale,
        duration: const Duration(milliseconds: 120),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 4),
          decoration: BoxDecoration(
            color: stopped ? AppColors.danger.withAlpha(15) : AppColors.surface,
            // Every business tile carries the same burgundy border as Sara;
            // a stopped tile turns red, exactly like the Personal section.
            border: Border.all(
              color: stopped
                  ? AppColors.danger.withAlpha(80)
                  : AppColors.primary.withAlpha(80),
            ),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // The icon floats directly (no chip) — identical to Personal.
              Stack(
                clipBehavior: Clip.none,
                children: [
                  BusinessServicesGrid._glyph(context, widget.labelKey),
                  if (stopped)
                    const Positioned(
                      top: -4,
                      right: -4,
                      child: MaintenanceBadge(),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              // Fixed label slot → every tile is the same height, and the
              // FULL name always fits (scaled down, never cut or wrapped).
              SizedBox(
                height: R.fontSize(context, 18),
                child: Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      l10n.translate(widget.labelKey),
                      style: TextStyle(
                        fontFamily: 'Cairo',
                        fontSize: R.fontSize(context, 11),
                        fontWeight: FontWeight.w600,
                        // Label follows the theme (black on light, white on
                        // dark) on every tile — only the border stays burgundy.
                        color: stopped
                            ? AppColors.danger
                            : AppColors.textPrimary,
                      ),
                      maxLines: 1,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    });
  }
}

/// «جميع الفروع» is read-only: the notice shown when an action would change
/// something (shared by every Business screen, same look everywhere).
Future<void> showBusinessReadOnlyDialog(BuildContext context) async {
  final l10n = AppLocalizations.of(context);
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: AppColors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 54,
            height: 54,
            decoration: BoxDecoration(
              color: AppColors.primary.withAlpha(15),
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.visibility_rounded,
              color: AppColors.primary,
              size: 27,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            l10n.translate('branchReadOnlyDialogTitle'),
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontFamily: 'Cairo',
              fontSize: 15,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 7),
          Text(
            l10n.translate('branchReadOnlyDialogBody'),
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: 'Cairo',
              fontSize: 11.5,
              height: 1.55,
              color: AppColors.textSecondary,
            ),
          ),
        ],
      ),
      actions: [
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.primary),
            onPressed: () => Navigator.pop(ctx),
            child: Text(
              l10n.translate('branchReadOnlyDialogOk'),
              style: const TextStyle(
                fontFamily: 'Cairo',
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ),
      ],
    ),
  );
}
