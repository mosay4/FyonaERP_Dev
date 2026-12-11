import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/purchases/presentation/providers/purchase_providers.dart';
import '../../features/returns/presentation/providers/return_draft.dart';
import '../../features/sales/presentation/providers/sale_providers.dart';
import '../router/route_names.dart';

/// Invoice sessions on the computer (owner 11-12, «مثل جلسات Kali Linux»).
///
/// A customer still counting the money never blocks the next customer: the
/// cashier opens another sale (or purchase) session in the top bar, serves
/// the next one, and comes back. Each session keeps its own invoice draft —
/// the same draft the phone screen uses, swapped in and out when switching.
///
/// The first session is the workspace (Home + every side-menu screen); it
/// cannot be closed. Invoice sessions close when their invoice is issued and
/// left, or by the × on their tab.
///
/// Returns are sessions too (owner 11-12): a merchant often has more than one
/// return open at the same time.
enum DesktopSessionKind {
  workspace,
  sale,
  purchase,
  saleReturn,
  purchaseReturn;

  bool get isReturn => this == saleReturn || this == purchaseReturn;

  /// The `kind` the returns pages and records use.
  String get returnKind => this == purchaseReturn ? 'purchase_return' : 'sale_return';

  static DesktopSessionKind ofReturn(String kind) =>
      kind == 'purchase_return' ? purchaseReturn : saleReturn;
}

class DesktopSession {
  DesktopSession({
    required this.id,
    required this.kind,
    required this.number,
    required this.location,
    this.draft,
  });

  final String id;
  final DesktopSessionKind kind;

  /// «بيع 2», «شراء 1» … counted per kind among the open sessions.
  final int number;
  String location;

  /// The session's invoice draft while another session is on screen.
  Object? draft;

  bool get isInvoice => kind != DesktopSessionKind.workspace;
}

class DesktopSessionsState {
  const DesktopSessionsState(this.sessions, this.activeId);
  final List<DesktopSession> sessions;
  final String activeId;

  DesktopSession get active => sessions.firstWhere(
    (s) => s.id == activeId,
    orElse: () => sessions.first,
  );
}

/// Max open sessions (a full top bar stays readable).
const kDesktopMaxSessions = 12;

String desktopSessionHome(DesktopSessionKind kind) => switch (kind) {
  DesktopSessionKind.sale => RouteNames.salesAdd,
  DesktopSessionKind.purchase => RouteNames.purchasesAdd,
  DesktopSessionKind.saleReturn ||
  DesktopSessionKind.purchaseReturn =>
    '${RouteNames.returnsAdd}?kind=${kind.returnKind}',
  DesktopSessionKind.workspace => RouteNames.banks,
};

class DesktopSessionsNotifier extends StateNotifier<DesktopSessionsState> {
  DesktopSessionsNotifier(this._ref)
    : super(
        DesktopSessionsState([
          DesktopSession(
            id: 'workspace',
            kind: DesktopSessionKind.workspace,
            number: 0,
            location: RouteNames.banks,
          ),
        ], 'workspace'),
      );

  final Ref _ref;
  int _seq = 0;

  /// Keeps the active session's place up to date (the shell reports every
  /// route change). Leaving an invoice for a screen outside it (after
  /// issuing, «exit») closes that invoice session and returns to the
  /// workspace there.
  void routeChanged(String location) {
    final active = state.active;
    if (active.kind == DesktopSessionKind.workspace) {
      if (_isInvoiceRoute(location)) return;
      active.location = location;
      return;
    }
    if (_belongsTo(active.kind, location)) {
      // A return's place carries its kind; the router reports only the path.
      if (!active.kind.isReturn) active.location = location;
      return;
    }
    // The invoice was left: the session ends, the workspace shows `location`.
    final sessions = [...state.sessions]..remove(active);
    final workspace = sessions.first..location = location;
    _restoreDraft(workspace);
    state = DesktopSessionsState(_renumber(sessions), workspace.id);
  }

  static bool _isInvoiceRoute(String location) =>
      location.startsWith(RouteNames.salesAdd) ||
      location.startsWith(RouteNames.purchasesAdd);

  static bool _belongsTo(DesktopSessionKind kind, String location) {
    if (kind.isReturn) {
      return location.startsWith(RouteNames.returnsAdd) ||
          location.startsWith(RouteNames.returnsPickInvoice);
    }
    if (kind == DesktopSessionKind.sale) {
      return location.startsWith(RouteNames.salesAdd) ||
          location.startsWith('/inventory/barcode') ||
          location.startsWith('/customers/add');
    }
    return location.startsWith(RouteNames.purchasesAdd) ||
        location.startsWith('/inventory/barcode') ||
        location.startsWith('/suppliers/add');
  }

  /// Opens a new invoice session and returns its location (null when the
  /// top bar is full).
  String? open(DesktopSessionKind kind) {
    assert(kind != DesktopSessionKind.workspace);
    if (state.sessions.length >= kDesktopMaxSessions) return null;
    _saveDraft(state.active);
    final session = DesktopSession(
      id: 's${++_seq}',
      kind: kind,
      number: 0,
      location: desktopSessionHome(kind),
    );
    _restoreDraft(session); // a fresh, empty invoice
    state = DesktopSessionsState(
      _renumber([...state.sessions, session]),
      session.id,
    );
    return session.location;
  }

  /// The side menu's sale/purchase button: the newest session of that kind,
  /// or a new one.
  String? openOrFocus(DesktopSessionKind kind) {
    final existing = state.sessions.lastWhere(
      (s) => s.kind == kind,
      orElse: () => state.sessions.first,
    );
    if (existing.kind == kind) return activate(existing.id);
    return open(kind);
  }

  /// The return on screen turned out to be for the other side's invoice
  /// (customer ↔ supplier): its session follows.
  void changeReturnKind(String kind) {
    final active = state.active;
    final to = DesktopSessionKind.ofReturn(kind);
    if (!active.kind.isReturn || active.kind == to) return;
    state = DesktopSessionsState(
      _renumber([
        for (final s in state.sessions)
          if (identical(s, active))
            DesktopSession(
              id: s.id,
              kind: to,
              number: 0,
              location: desktopSessionHome(to),
            )
          else
            s,
      ]),
      state.activeId,
    );
  }

  /// Puts session [id] on screen; returns the location to show.
  String? activate(String id) {
    final target = state.sessions.where((s) => s.id == id).firstOrNull;
    if (target == null) return null;
    if (target.id == state.activeId) return target.location;
    _saveDraft(state.active);
    _restoreDraft(target);
    state = DesktopSessionsState(state.sessions, target.id);
    return target.location;
  }

  /// Workspace navigation from the side menu: always in the workspace.
  void showWorkspace(String location) {
    final workspace = state.sessions.first;
    if (state.activeId != workspace.id) {
      _saveDraft(state.active);
      _restoreDraft(workspace);
    }
    workspace.location = location;
    state = DesktopSessionsState(state.sessions, workspace.id);
  }

  /// Closes session [id] (never the workspace); returns the location of the
  /// session now on screen.
  String close(String id) {
    final target = state.sessions.where((s) => s.id == id).firstOrNull;
    if (target == null || target.kind == DesktopSessionKind.workspace) {
      return state.active.location;
    }
    final index = state.sessions.indexOf(target);
    final sessions = [...state.sessions]..remove(target);
    if (state.activeId != id) {
      state = DesktopSessionsState(_renumber(sessions), state.activeId);
      return state.active.location;
    }
    final next = sessions[(index - 1).clamp(0, sessions.length - 1)];
    _restoreDraft(next);
    state = DesktopSessionsState(_renumber(sessions), next.id);
    return next.location;
  }

  /// Next / previous session (Ctrl+Tab).
  String? cycle({bool back = false}) {
    final list = state.sessions;
    if (list.length < 2) return null;
    final i = list.indexWhere((s) => s.id == state.activeId);
    final next = list[(i + (back ? -1 : 1)) % list.length];
    return activate(next.id);
  }

  /// Whether session [id] holds an invoice with entered data.
  bool hasData(String id) {
    final s = state.sessions.where((e) => e.id == id).firstOrNull;
    if (s == null || !s.isInvoice) return false;
    final live = s.id == state.activeId;
    if (s.kind.isReturn) {
      return (live ? _ref.read(returnDraftProvider) : s.draft) is ReturnDraft;
    }
    if (s.kind == DesktopSessionKind.sale) {
      final d = live ? _ref.read(saleDraftProvider) : s.draft;
      return d is SaleDraft && d.hasEnteredData;
    }
    final d = live ? _ref.read(purchaseDraftProvider) : s.draft;
    return d is PurchaseDraft && d.hasEnteredData;
  }

  void _saveDraft(DesktopSession s) {
    switch (s.kind) {
      case DesktopSessionKind.sale:
        s.draft = _ref.read(saleDraftProvider);
      case DesktopSessionKind.purchase:
        s.draft = _ref.read(purchaseDraftProvider);
      case DesktopSessionKind.saleReturn:
      case DesktopSessionKind.purchaseReturn:
        s.draft = _ref.read(returnDraftProvider);
      case DesktopSessionKind.workspace:
        break;
    }
  }

  void _restoreDraft(DesktopSession s) {
    switch (s.kind) {
      case DesktopSessionKind.sale:
        final d = s.draft;
        final n = _ref.read(saleDraftProvider.notifier);
        d is SaleDraft ? n.restore(d) : n.reset();
      case DesktopSessionKind.purchase:
        final d = s.draft;
        final n = _ref.read(purchaseDraftProvider.notifier);
        d is PurchaseDraft ? n.restore(d) : n.reset();
      case DesktopSessionKind.saleReturn:
      case DesktopSessionKind.purchaseReturn:
        final d = s.draft;
        _ref.read(returnDraftProvider.notifier).state =
            d is ReturnDraft && d.kind == s.kind.returnKind ? d : null;
      case DesktopSessionKind.workspace:
        break;
    }
  }

  static List<DesktopSession> _renumber(List<DesktopSession> sessions) {
    final counts = <DesktopSessionKind, int>{};
    return [
      for (final s in sessions)
        if (!s.isInvoice)
          s
        else
          DesktopSession(
            id: s.id,
            kind: s.kind,
            number: counts.update(s.kind, (n) => n + 1, ifAbsent: () => 1),
            location: s.location,
            draft: s.draft,
          ),
    ];
  }
}

final desktopSessionsProvider =
    StateNotifierProvider<DesktopSessionsNotifier, DesktopSessionsState>(
      DesktopSessionsNotifier.new,
    );
