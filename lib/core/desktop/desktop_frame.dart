import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'desk_glass.dart' show FyonaLogoBadge;
import '../../shared/providers/current_user_provider.dart';
import '../../features/branches/data/branch_scope.dart';
import '../../features/dashboard/presentation/pages/widgets/business_services_grid.dart';
import '../../features/employees/presentation/providers/employee_providers.dart';
import '../../features/workspace/presentation/workspace_providers.dart';
import '../../shared/widgets/maintenance_motion.dart';
import '../localization/app_localizations.dart';
import '../router/route_names.dart';
import 'desktop_sessions.dart';
import 'desktop_shortcuts.dart';

/// The computer frame (owner 11-12): a dark-red glass side menu (right in
/// Arabic, left in English) holding every Business button, the invoice
/// sessions bar on top, and the working area in front of the merchant.
/// The buttons, screens, texts and sounds are the phone's own.
class DesktopFrame extends ConsumerStatefulWidget {
  const DesktopFrame({
    super.key,
    required this.location,
    required this.header,
    required this.content,
  });

  /// The route on screen (matched location).
  final String location;

  /// The app's own top bar (branch, notifications, profile).
  final Widget header;
  final Widget content;

  @override
  ConsumerState<DesktopFrame> createState() => _DesktopFrameState();
}

/// Side menu width, saved on this computer. Dragging its edge resizes it.
class DesktopMenuWidth extends StateNotifier<double> {
  DesktopMenuWidth() : super(kDefault) {
    _load();
  }

  static const kMin = 78.0;
  static const kMax = 330.0;
  static const kDefault = 248.0;
  static const kCompact = 150.0; // below this only the icons show
  static const _pref = 'desktop_menu_width_v1';
  double _beforeCollapse = kDefault;

  Future<void> _load() async {
    try {
      final v = (await SharedPreferences.getInstance()).getDouble(_pref);
      if (v != null && mounted) state = v.clamp(kMin, kMax);
    } catch (_) {}
  }

  void drag(double delta) => state = (state + delta).clamp(kMin, kMax);

  Future<void> save() async {
    try {
      await (await SharedPreferences.getInstance()).setDouble(_pref, state);
    } catch (_) {}
  }

  void toggle() {
    if (state > kCompact) {
      _beforeCollapse = state;
      state = kMin;
    } else {
      state = _beforeCollapse < kCompact ? kDefault : _beforeCollapse;
    }
    save();
  }
}

final desktopMenuWidthProvider =
    StateNotifierProvider<DesktopMenuWidth, double>(
      (ref) => DesktopMenuWidth(),
    );

/// The palette of the computer frame: deep blood-red / liver tones.
abstract final class DeskColors {
  static const blood = Color(0xFF6E0B1C);
  static const liver = Color(0xFF4A0912);
  static const garnet = Color(0xFF8E1530);
  static const ink = Color(0xFF2B050B);
  static const champagne = Color(0xFFF2D7A6);
}

class _DesktopFrameState extends ConsumerState<DesktopFrame> {
  String? _reported;
  GoRouterDelegate? _delegate;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Pages opened with push (the profile from the top bar) leave the shell
    // location unchanged: the side menu follows the router's real location.
    final delegate = GoRouter.maybeOf(context)?.routerDelegate;
    if (delegate != _delegate) {
      _delegate?.removeListener(_onRoute);
      _delegate = delegate?..addListener(_onRoute);
    }
  }

  void _onRoute() {
    if (mounted) setState(() {});
  }

  /// The screen really on top (including pushed pages).
  String _liveLocation() {
    try {
      // `state` is the top-most page (a pushed one included); the
      // configuration's uri stays on the base location.
      final path = _delegate?.state.uri.path;
      if (path != null && path.isNotEmpty) return path;
    } catch (_) {}
    return widget.location;
  }

  @override
  void dispose() {
    _delegate?.removeListener(_onRoute);
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  bool _onKey(KeyEvent event) {
    if (!mounted) return false;
    // A dialog / sheet on top keeps the keyboard to itself.
    if (ModalRoute.of(context)?.isCurrent == false) return false;
    final action = ref.read(desktopShortcutsProvider).actionFor(event);
    if (action == null) return false;
    unawaited(_perform(action));
    return true;
  }

  Future<void> _perform(DesktopAction action) async {
    final sessions = ref.read(desktopSessionsProvider.notifier);
    switch (action) {
      case DesktopAction.newSale:
        _openSession(DesktopSessionKind.sale);
      case DesktopAction.newPurchase:
        _openSession(DesktopSessionKind.purchase);
      case DesktopAction.newSaleReturn:
        _openSession(DesktopSessionKind.saleReturn);
      case DesktopAction.newPurchaseReturn:
        _openSession(DesktopSessionKind.purchaseReturn);
      case DesktopAction.closeSession:
        await _closeSession(ref.read(desktopSessionsProvider).activeId);
      case DesktopAction.nextSession:
        final to = sessions.cycle(
          back: HardwareKeyboard.instance.isShiftPressed,
        );
        if (to != null && mounted) context.go(to);
      case DesktopAction.home:
        _workspace(RouteNames.banks);
      case DesktopAction.invoices:
        await _service('bizInvoices');
      case DesktopAction.customers:
        await _service('bizCustomers');
      case DesktopAction.suppliers:
        await _service('bizSuppliers');
      case DesktopAction.inventory:
        await _service('bizWarehouse');
      case DesktopAction.employees:
        await _service('bizEmployees');
      case DesktopAction.banks:
        _workspace('/banks');
      case DesktopAction.debts:
        _workspace(RouteNames.debts);
      case DesktopAction.reports:
        _workspace(RouteNames.reports);
      case DesktopAction.toggleMenu:
        ref.read(desktopMenuWidthProvider.notifier).toggle();
      case DesktopAction.shortcuts:
        _workspace(RouteNames.desktopShortcuts);
    }
  }

  bool _readOnlyInvoice() => BranchScope.readOnly;

  /// Shows a session's screen. The router may refuse it (a gate sends the
  /// app elsewhere, e.g. while a new store's ledger is still preparing):
  /// the location then never changes, so check where it really landed and
  /// end the session instead of leaving a tab over another screen.
  void _goSession(String to) {
    context.go(to);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final now = GoRouter.of(
        context,
      ).routerDelegate.currentConfiguration.uri.toString();
      if (Uri.parse(now).path != Uri.parse(to).path) {
        ref.read(desktopSessionsProvider.notifier).routeChanged(now);
      }
    });
  }

  static bool _mayReturn(WidgetRef ref, DesktopSessionKind kind) => ref.read(
    employeeCanProvider(
      kind == DesktopSessionKind.saleReturn
          ? 'sales.returns'
          : 'purchases.returns',
    ),
  );

  void _openSession(DesktopSessionKind kind) {
    if (_readOnlyInvoice()) {
      unawaited(showBusinessReadOnlyDialog(context));
      return;
    }
    final allowed = BusinessServicesGrid.allowedKeys(ref);
    final key = switch (kind) {
      DesktopSessionKind.sale => 'bizSaleInvoice',
      DesktopSessionKind.purchase => 'bizPurchaseInvoice',
      _ => 'bizReturns',
    };
    if (!allowed.contains(key)) return;
    if (kind.isReturn && !_mayReturn(ref, kind)) return;
    final to = ref.read(desktopSessionsProvider.notifier).open(kind);
    if (to == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            AppLocalizations.of(context).translate('deskSessionsFull'),
            style: const TextStyle(fontFamily: 'Cairo'),
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    HapticFeedback.selectionClick();
    _goSession(to);
  }

  Future<void> _closeSession(String id) async {
    final sessions = ref.read(desktopSessionsProvider.notifier);
    if (id == 'workspace') return;
    if (sessions.hasData(id)) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => _CloseSessionDialog(),
      );
      if (ok != true || !mounted) return;
    }
    final to = sessions.close(id);
    if (mounted) context.go(to);
  }

  void _workspace(String route) {
    ref.read(desktopSessionsProvider.notifier).showWorkspace(route);
    context.go(route);
  }

  Future<void> _service(String key) async {
    if (!BusinessServicesGrid.allowedKeys(ref).contains(key)) return;
    final sessions = ref.read(desktopSessionsProvider.notifier);
    final active = ref.read(desktopSessionsProvider).active;
    if (active.isInvoice) {
      final at = sessions.activate('workspace');
      if (at != null) context.go(at);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
    }
    await BusinessServicesGrid.open(
      context,
      key,
      replace: true,
      onInvoice: (k) async => _openOrFocus(
        k == 'bizSaleInvoice'
            ? DesktopSessionKind.sale
            : DesktopSessionKind.purchase,
      ),
    );
  }

  Future<void> _openOrFocus(DesktopSessionKind kind) async {
    if (_readOnlyInvoice()) {
      await showBusinessReadOnlyDialog(context);
      return;
    }
    final to = ref.read(desktopSessionsProvider.notifier).openOrFocus(kind);
    if (to != null && mounted) _goSession(to);
  }

  Future<void> _tab(
    String route,
    String maintenanceKey,
    String labelKey,
  ) async {
    if (await blockIfMaintenance(
      context,
      maintenanceKey,
      label: AppLocalizations.of(context).translate(labelKey),
    )) {
      return;
    }
    if (mounted) _workspace(route);
  }

  @override
  Widget build(BuildContext context) {
    final location = widget.location;
    if (_reported != location) {
      _reported = location;
      // After this frame: the session bar is a listener of the same state.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted)
          ref.read(desktopSessionsProvider.notifier).routeChanged(location);
      });
    }
    final width = ref.watch(desktopMenuWidthProvider);
    final sessions = ref.watch(desktopSessionsProvider);
    return Row(
      children: [
        _SideMenu(
          width: width,
          location: _liveLocation(),
          activeSession: sessions.active,
          onHome: () => _workspace(RouteNames.banks),
          onService: _service,
          onTab: _tab,
          onShortcuts: () => _workspace(RouteNames.desktopShortcuts),
        ),
        Expanded(
          child: Column(
            children: [
              _SessionBar(
                state: sessions,
                onSelect: (id) {
                  final to = ref
                      .read(desktopSessionsProvider.notifier)
                      .activate(id);
                  if (to != null) _goSession(to);
                },
                onClose: _closeSession,
                onNew: _openSession,
              ),
              widget.header,
              Expanded(
                child: KeyedSubtree(
                  // Each session is its own page (a fresh invoice form).
                  key: ValueKey('desk-session-${sessions.activeId}'),
                  child: DeskContentFrame(
                    fullWidth: _liveLocation() == RouteNames.banks,
                    child: widget.content,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Computer pages (owner 11-12: «buttons as wide as the screen»): the phone
/// pages keep every feature, but on the computer their buttons are sized to
/// their content (the phone theme stretches them to the full width) and the
/// page keeps a readable width in the middle of large screens.
class DeskContentFrame extends StatelessWidget {
  const DeskContentFrame({
    super.key,
    required this.child,
    this.fullWidth = false,
  });

  final Widget child;

  /// Pages that lay themselves out across the width (Banks: the cards).
  final bool fullWidth;

  static const double maxWidth = 1180;

  static ButtonStyle _size(ButtonStyle? s) =>
      (s ?? const ButtonStyle()).copyWith(
        minimumSize: const WidgetStatePropertyAll(Size(64, 44)),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 20, vertical: 10),
        ),
        textStyle: WidgetStatePropertyAll(
          (s?.textStyle?.resolve(const {}) ??
                  const TextStyle(fontFamily: 'Cairo'))
              .copyWith(fontSize: 14.5),
        ),
      );

  static ThemeData theme(ThemeData t) => t.copyWith(
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: _size(t.elevatedButtonTheme.style),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: _size(t.filledButtonTheme.style),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: _size(t.outlinedButtonTheme.style),
    ),
    // Sheets keep a panel's width on a wide screen.
    bottomSheetTheme: t.bottomSheetTheme.copyWith(
      constraints: const BoxConstraints(maxWidth: 600),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final themed = Theme(data: theme(Theme.of(context)), child: child);
    if (fullWidth) return themed;
    return LayoutBuilder(
      builder: (context, box) {
        if (box.maxWidth <= maxWidth + 40) return themed;
        return ColoredBox(
          color: Theme.of(context).scaffoldBackgroundColor,
          child: Center(
            child: SizedBox(width: maxWidth, child: themed),
          ),
        );
      },
    );
  }
}

// ─────────────────────────── Side menu ───────────────────────────

class _MenuEntry {
  const _MenuEntry(this.key, this.route, {this.icon});
  final String key;
  final String? route;
  final IconData? icon;
}

class _SideMenu extends ConsumerWidget {
  const _SideMenu({
    required this.width,
    required this.location,
    required this.activeSession,
    required this.onHome,
    required this.onService,
    required this.onTab,
    required this.onShortcuts,
  });

  final double width;
  final String location;
  final DesktopSession activeSession;
  final VoidCallback onHome;
  final Future<void> Function(String key) onService;
  final Future<void> Function(
    String route,
    String maintenanceKey,
    String labelKey,
  )
  onTab;
  final VoidCallback onShortcuts;

  static const _routes = {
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

  bool _isActive(String key) {
    if (key == 'bizSaleInvoice')
      return activeSession.kind == DesktopSessionKind.sale;
    if (key == 'bizPurchaseInvoice')
      return activeSession.kind == DesktopSessionKind.purchase;
    if (key == 'bizReturns' && activeSession.kind.isReturn) return true;
    if (activeSession.isInvoice) return false;
    final r = _routes[key];
    return r != null && location.startsWith(r);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final compact = width < DesktopMenuWidth.kCompact;
    final services = BusinessServicesGrid.allowedKeys(ref);
    final tabs = <(_MenuEntry, bool)>[
      (
        const _MenuEntry(
          'bizBanks',
          '/banks',
          icon: Icons.account_balance_outlined,
        ),
        ref.watch(employeeCanProvider('banks')),
      ),
      (
        const _MenuEntry(
          'bizDebts',
          RouteNames.debts,
          icon: Icons.monetization_on_outlined,
        ),
        ref.watch(businessVisibleProvider('debts')),
      ),
      (
        const _MenuEntry(
          'bizReports',
          RouteNames.reports,
          icon: Icons.assessment_outlined,
        ),
        ref.watch(employeeAnyReportProvider),
      ),
    ];
    final user = ref.watch(currentUserProvider);
    final isRtl = Directionality.of(context) == TextDirection.rtl;

    Widget item({
      required String label,
      required Widget icon,
      required bool active,
      required VoidCallback onTap,
      String? hint,
    }) => _GlassMenuButton(
      label: label,
      icon: icon,
      active: active,
      compact: compact,
      tooltip: hint,
      onTap: onTap,
    );

    final menu = Container(
      width: width,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            DeskColors.garnet,
            DeskColors.blood,
            DeskColors.liver,
            DeskColors.ink,
          ],
          stops: [0, 0.35, 0.75, 1],
        ),
      ),
      child: Stack(
        children: [
          // Soft light blooms under the glass (what the blur bends).
          const Positioned(
            top: -60,
            left: -40,
            child: _Bloom(size: 220, alpha: 70),
          ),
          const Positioned(
            bottom: 120,
            right: -70,
            child: _Bloom(size: 240, alpha: 46),
          ),
          Column(
            children: [
              _MenuBrand(compact: compact, name: user?.fullName),
              Expanded(
                child: ScrollConfiguration(
                  behavior: const _NoGlow(),
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
                    children: [
                      _MenuSection(
                        label: l10n.translate('deskMenuWork'),
                        compact: compact,
                      ),
                      for (final key in services)
                        item(
                          label: l10n.translate(key),
                          icon: BusinessServicesGrid.glyph(
                            context,
                            key,
                            size: 21,
                            color: Colors.white,
                          ),
                          active: _isActive(key),
                          onTap: () => onService(key),
                        ),
                      _MenuSection(
                        label: l10n.translate('deskMenuMoney'),
                        compact: compact,
                      ),
                      for (final (entry, visible) in tabs)
                        if (visible)
                          item(
                            label: l10n.translate(entry.key),
                            icon: Icon(
                              entry.icon,
                              size: 21,
                              color: Colors.white,
                            ),
                            active:
                                !activeSession.isInvoice &&
                                location.startsWith(entry.route!),
                            onTap: () => onTab(
                              entry.route!,
                              'business/${entry.route!.replaceFirst('/', '')}',
                              entry.key,
                            ),
                          ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
                child: item(
                  label: l10n.translate('deskShortcutsTitle'),
                  icon: const Icon(
                    Icons.keyboard_alt_outlined,
                    size: 21,
                    color: Colors.white,
                  ),
                  active: location == RouteNames.desktopShortcuts,
                  onTap: onShortcuts,
                ),
              ),
            ],
          ),
        ],
      ),
    );

    return Stack(
      clipBehavior: Clip.none,
      children: [
        menu,
        // The edge facing the work area: drag to resize.
        PositionedDirectional(
          top: 0,
          bottom: 0,
          end: -4,
          child: _ResizeHandle(isRtl: isRtl),
        ),
      ],
    );
  }
}

class _ResizeHandle extends ConsumerStatefulWidget {
  const _ResizeHandle({required this.isRtl});
  final bool isRtl;

  @override
  ConsumerState<_ResizeHandle> createState() => _ResizeHandleState();
}

class _ResizeHandleState extends ConsumerState<_ResizeHandle> {
  bool _hover = false;
  bool _drag = false;

  @override
  Widget build(BuildContext context) {
    final on = _hover || _drag;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragStart: (_) => setState(() => _drag = true),
        onHorizontalDragUpdate: (d) => ref
            .read(desktopMenuWidthProvider.notifier)
            // Arabic: the menu is on the right — dragging left widens it.
            .drag(widget.isRtl ? -d.delta.dx : d.delta.dx),
        onHorizontalDragEnd: (_) {
          setState(() => _drag = false);
          ref.read(desktopMenuWidthProvider.notifier).save();
        },
        onDoubleTap: () => ref.read(desktopMenuWidthProvider.notifier).toggle(),
        child: SizedBox(
          width: 8,
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              width: on ? 3 : 0,
              height: on ? 64 : 0,
              decoration: BoxDecoration(
                color: DeskColors.champagne.withAlpha(220),
                borderRadius: BorderRadius.circular(3),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MenuBrand extends StatelessWidget {
  const _MenuBrand({required this.compact, this.name});
  final bool compact;
  final String? name;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    const logo = FyonaLogoBadge(size: 42);
    return Padding(
      padding: EdgeInsets.fromLTRB(compact ? 0 : 16, 18, compact ? 0 : 16, 10),
      child: compact
          ? Center(child: logo)
          : Row(
              children: [
                logo,
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'FYONA',
                        style: TextStyle(
                          fontFamily: 'Cairo',
                          fontWeight: FontWeight.w900,
                          fontSize: 17,
                          letterSpacing: 2,
                          color: Colors.white,
                          height: 1.1,
                        ),
                      ),
                      Text(
                        l10n.translate('deskEditionLabel'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'Cairo',
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: DeskColors.champagne.withAlpha(230),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

class _MenuSection extends StatelessWidget {
  const _MenuSection({required this.label, required this.compact});
  final String label;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (compact) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 14),
        child: Divider(height: 1, color: Colors.white.withAlpha(40)),
      );
    }
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(12, 14, 12, 6),
      child: Text(
        label,
        style: TextStyle(
          fontFamily: 'Cairo',
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.4,
          color: Colors.white.withAlpha(150),
        ),
      ),
    );
  }
}

/// One glass button of the side menu: frosted, with a light rim; under the
/// mouse it lifts, glows and its icon leans forward.
class _GlassMenuButton extends StatefulWidget {
  const _GlassMenuButton({
    required this.label,
    required this.icon,
    required this.active,
    required this.compact,
    required this.onTap,
    this.tooltip,
  });

  final String label;
  final Widget icon;
  final bool active;
  final bool compact;
  final VoidCallback onTap;
  final String? tooltip;

  @override
  State<_GlassMenuButton> createState() => _GlassMenuButtonState();
}

class _GlassMenuButtonState extends State<_GlassMenuButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final active = widget.active;
    final lit = active || _hover;
    final body = AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      height: 44,
      padding: EdgeInsets.symmetric(horizontal: widget.compact ? 0 : 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: active
              ? [Colors.white.withAlpha(70), Colors.white.withAlpha(26)]
              : _hover
              ? [Colors.white.withAlpha(46), Colors.white.withAlpha(14)]
              : [Colors.white.withAlpha(14), Colors.white.withAlpha(4)],
        ),
        border: Border.all(
          color: active
              ? DeskColors.champagne.withAlpha(170)
              : Colors.white.withAlpha(_hover ? 70 : 22),
          width: active ? 1.2 : 1,
        ),
        boxShadow: lit
            ? [
                BoxShadow(
                  color: (active ? DeskColors.champagne : Colors.black)
                      .withAlpha(active ? 40 : 60),
                  blurRadius: active ? 18 : 14,
                  offset: const Offset(0, 6),
                ),
              ]
            : const [],
      ),
      child: Row(
        mainAxisAlignment: widget.compact
            ? MainAxisAlignment.center
            : MainAxisAlignment.start,
        children: [
          AnimatedSlide(
            duration: const Duration(milliseconds: 180),
            offset: Offset(_hover && !widget.compact ? 0.08 : 0, 0),
            child: AnimatedScale(
              duration: const Duration(milliseconds: 180),
              scale: _hover ? 1.12 : 1,
              child: widget.icon,
            ),
          ),
          if (!widget.compact) ...[
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                widget.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: 'Cairo',
                  fontSize: 13,
                  fontWeight: active ? FontWeight.w800 : FontWeight.w600,
                  color: Colors.white.withAlpha(active || _hover ? 255 : 220),
                ),
              ),
            ),
            AnimatedOpacity(
              duration: const Duration(milliseconds: 180),
              opacity: active ? 1 : 0,
              child: Container(
                width: 6,
                height: 6,
                decoration: const BoxDecoration(
                  color: DeskColors.champagne,
                  shape: BoxShape.circle,
                ),
              ),
            ),
          ],
        ],
      ),
    );
    Widget button = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() {
        _hover = false;
        _down = false;
      }),
      child: GestureDetector(
        onTapDown: (_) => setState(() => _down = true),
        onTapCancel: () => setState(() => _down = false),
        onTapUp: (_) => setState(() => _down = false),
        onTap: widget.onTap,
        child: AnimatedScale(
          duration: const Duration(milliseconds: 120),
          scale: _down ? 0.97 : (_hover ? 1.02 : 1),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(sigmaX: 10, sigmaY: 10),
              child: body,
            ),
          ),
        ),
      ),
    );
    if (widget.compact) {
      button = Tooltip(
        message: widget.label,
        waitDuration: const Duration(milliseconds: 300),
        child: button,
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: button,
    );
  }
}

class _Bloom extends StatelessWidget {
  const _Bloom({required this.size, required this.alpha});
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
            const Color(0xFFFF5A72).withAlpha(alpha),
            Colors.transparent,
          ],
        ),
      ),
    ),
  );
}

class _NoGlow extends ScrollBehavior {
  const _NoGlow();
  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;
}

// ─────────────────────────── Sessions bar ───────────────────────────

class _SessionBar extends ConsumerWidget {
  const _SessionBar({
    required this.state,
    required this.onSelect,
    required this.onClose,
    required this.onNew,
  });

  final DesktopSessionsState state;
  final ValueChanged<String> onSelect;
  final Future<void> Function(String id) onClose;
  final ValueChanged<DesktopSessionKind> onNew;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final shortcuts = ref.watch(desktopShortcutsProvider);
    String hint(DesktopAction a) =>
        shortcuts.isOn(a) ? '  (${shortcuts.keys[a]!.label})' : '';
    return Container(
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF16171B) : const Color(0xFFF7F4F5),
        border: Border(
          bottom: BorderSide(
            color: dark ? Colors.white.withAlpha(18) : const Color(0xFFE6DDE0),
          ),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(vertical: 7),
              children: [
                for (final s in state.sessions)
                  _SessionTab(
                    session: s,
                    active: s.id == state.activeId,
                    hasData: ref
                        .read(desktopSessionsProvider.notifier)
                        .hasData(s.id),
                    label: switch (s.kind) {
                      DesktopSessionKind.workspace => l10n.translate(
                        'deskSessionWorkspace',
                      ),
                      DesktopSessionKind.sale => l10n.translate(
                        'deskSessionSale',
                        params: {'n': s.number},
                      ),
                      DesktopSessionKind.purchase => l10n.translate(
                        'deskSessionPurchase',
                        params: {'n': s.number},
                      ),
                      DesktopSessionKind.saleReturn => l10n.translate(
                        'deskSessionSaleReturn',
                        params: {'n': s.number},
                      ),
                      DesktopSessionKind.purchaseReturn => l10n.translate(
                        'deskSessionPurchaseReturn',
                        params: {'n': s.number},
                      ),
                    },
                    onTap: () => onSelect(s.id),
                    onClose: s.isInvoice ? () => onClose(s.id) : null,
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          PopupMenuButton<DesktopSessionKind>(
            tooltip: l10n.translate('deskSessionNew'),
            position: PopupMenuPosition.under,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            onSelected: onNew,
            itemBuilder: (_) => [
              PopupMenuItem(
                value: DesktopSessionKind.sale,
                child: _NewItem(
                  icon: BusinessServicesGrid.glyph(
                    context,
                    'bizSaleInvoice',
                    size: 20,
                  ),
                  label:
                      l10n.translate('deskNewSale') +
                      hint(DesktopAction.newSale),
                ),
              ),
              PopupMenuItem(
                value: DesktopSessionKind.purchase,
                child: _NewItem(
                  icon: BusinessServicesGrid.glyph(
                    context,
                    'bizPurchaseInvoice',
                    size: 20,
                  ),
                  label:
                      l10n.translate('deskNewPurchase') +
                      hint(DesktopAction.newPurchase),
                ),
              ),
              if (BusinessServicesGrid.allowedKeys(ref).contains('bizReturns'))
                for (final kind in const [
                  DesktopSessionKind.saleReturn,
                  DesktopSessionKind.purchaseReturn,
                ])
                  if (_DesktopFrameState._mayReturn(ref, kind))
                    PopupMenuItem(
                      value: kind,
                      child: _NewItem(
                        icon: BusinessServicesGrid.glyph(
                          context,
                          'bizReturns',
                          size: 20,
                        ),
                        label: kind == DesktopSessionKind.saleReturn
                            ? l10n.translate('retCustomerReturn') +
                                  hint(DesktopAction.newSaleReturn)
                            : l10n.translate('retSupplierReturn') +
                                  hint(DesktopAction.newPurchaseReturn),
                      ),
                    ),
            ],
            child: Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [DeskColors.garnet, DeskColors.blood],
                ),
                borderRadius: BorderRadius.circular(11),
                boxShadow: [
                  BoxShadow(
                    color: DeskColors.blood.withAlpha(70),
                    blurRadius: 10,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: const Icon(
                Icons.add_rounded,
                color: Colors.white,
                size: 21,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _NewItem extends StatelessWidget {
  const _NewItem({required this.icon, required this.label});
  final Widget icon;
  final String label;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      icon,
      const SizedBox(width: 10),
      Text(
        label,
        style: const TextStyle(
          fontFamily: 'Cairo',
          fontWeight: FontWeight.w600,
        ),
      ),
    ],
  );
}

class _SessionTab extends StatefulWidget {
  const _SessionTab({
    required this.session,
    required this.active,
    required this.hasData,
    required this.label,
    required this.onTap,
    this.onClose,
  });

  final DesktopSession session;
  final bool active;
  final bool hasData;
  final String label;
  final VoidCallback onTap;
  final VoidCallback? onClose;

  @override
  State<_SessionTab> createState() => _SessionTabState();
}

class _SessionTabState extends State<_SessionTab> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final active = widget.active;
    final fg = active
        ? Colors.white
        : (dark ? Colors.white70 : const Color(0xFF4A2B31));
    final icon = switch (widget.session.kind) {
      DesktopSessionKind.workspace => const Icon(
        Icons.dashboard_rounded,
        size: 16,
      ),
      DesktopSessionKind.sale => BusinessServicesGrid.glyph(
        context,
        'bizSaleInvoice',
        size: 16,
        color: fg,
      ),
      DesktopSessionKind.purchase => BusinessServicesGrid.glyph(
        context,
        'bizPurchaseInvoice',
        size: 16,
        color: fg,
      ),
      DesktopSessionKind.saleReturn ||
      DesktopSessionKind.purchaseReturn => BusinessServicesGrid.glyph(
        context,
        'bizReturns',
        size: 16,
        color: fg,
      ),
    };
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: 6),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          onTertiaryTapUp: widget.onClose == null
              ? null
              : (_) => widget.onClose!(),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 6, 0),
            decoration: BoxDecoration(
              gradient: active
                  ? const LinearGradient(
                      colors: [DeskColors.garnet, DeskColors.blood],
                    )
                  : null,
              color: active
                  ? null
                  : (_hover
                        ? (dark
                              ? Colors.white.withAlpha(22)
                              : const Color(0xFFEDE3E6))
                        : (dark ? Colors.white.withAlpha(8) : Colors.white)),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: active
                    ? Colors.transparent
                    : (dark
                          ? Colors.white.withAlpha(20)
                          : const Color(0xFFE3D6DA)),
              ),
              boxShadow: active
                  ? [
                      BoxShadow(
                        color: DeskColors.blood.withAlpha(60),
                        blurRadius: 10,
                        offset: const Offset(0, 3),
                      ),
                    ]
                  : const [],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconTheme(
                  data: IconThemeData(color: fg),
                  child: icon,
                ),
                const SizedBox(width: 7),
                Text(
                  widget.label,
                  style: TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: 12.5,
                    fontWeight: active ? FontWeight.w800 : FontWeight.w600,
                    color: fg,
                  ),
                ),
                if (widget.hasData) ...[
                  const SizedBox(width: 6),
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: active ? DeskColors.champagne : DeskColors.garnet,
                      shape: BoxShape.circle,
                    ),
                  ),
                ],
                if (widget.onClose != null) ...[
                  const SizedBox(width: 4),
                  InkResponse(
                    radius: 14,
                    onTap: widget.onClose,
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: Icon(
                        Icons.close_rounded,
                        size: 14,
                        color: fg.withAlpha(200),
                      ),
                    ),
                  ),
                ] else
                  const SizedBox(width: 6),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CloseSessionDialog extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      title: Text(
        l10n.translate('deskCloseSessionTitle'),
        style: const TextStyle(
          fontFamily: 'Cairo',
          fontWeight: FontWeight.w800,
        ),
      ),
      content: Text(
        l10n.translate('deskCloseSessionBody'),
        style: const TextStyle(fontFamily: 'Cairo'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(
            l10n.translate('cancel'),
            style: const TextStyle(fontFamily: 'Cairo'),
          ),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            minimumSize: const Size(
              0,
              44,
            ), // the app theme makes buttons full-width
            backgroundColor: DeskColors.blood,
          ),
          onPressed: () => Navigator.pop(context, true),
          child: Text(
            l10n.translate('deskCloseSessionOk'),
            style: const TextStyle(
              fontFamily: 'Cairo',
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ],
    );
  }
}
