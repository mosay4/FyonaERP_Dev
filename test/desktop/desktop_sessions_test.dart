// Computer edition (owner 11-12): invoice sessions keep their own drafts,
// shortcuts never collide, and phones never enter the computer frame.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/desktop/desktop_edition.dart';
import 'package:fyona_flutter/core/desktop/desktop_sessions.dart';
import 'package:fyona_flutter/core/desktop/desktop_shortcuts.dart';
import 'package:fyona_flutter/core/router/route_names.dart';
import 'package:fyona_flutter/features/sales/presentation/providers/sale_providers.dart';
import 'package:fyona_flutter/features/purchases/presentation/providers/purchase_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('tests and phones see the phone app unless turned on', () {
    expect(DesktopEdition.enabled, isFalse);
    DesktopEdition.debugOverride = true;
    expect(DesktopEdition.enabled, isTrue);
    DesktopEdition.debugOverride = null;
    expect(DesktopEdition.isDesktopStatus({'edition': 'desktop'}), isTrue);
    expect(DesktopEdition.isDesktopStatus({'status': 'active'}), isFalse);
  });

  group('sessions', () {
    late ProviderContainer c;
    late DesktopSessionsNotifier n;
    setUp(() {
      c = ProviderContainer();
      n = c.read(desktopSessionsProvider.notifier);
    });
    tearDown(() => c.dispose());

    test('starts with the workspace only', () {
      final s = c.read(desktopSessionsProvider);
      expect(s.sessions, hasLength(1));
      expect(s.active.kind, DesktopSessionKind.workspace);
      expect(s.active.location, RouteNames.banks);
      expect(n.close('workspace'), RouteNames.banks); // never closes
    });

    test('each sale session keeps its own customer', () {
      expect(n.open(DesktopSessionKind.sale), RouteNames.salesAdd);
      final first = c.read(desktopSessionsProvider).activeId;
      c
          .read(saleDraftProvider.notifier)
          .setCustomer(SaleCustomer(id: 'c1', name: 'Ali'));

      n.open(DesktopSessionKind.sale);
      final second = c.read(desktopSessionsProvider).activeId;
      expect(
        c.read(saleDraftProvider).customer,
        isNull,
        reason: 'a new session is empty',
      );
      c
          .read(saleDraftProvider.notifier)
          .setCustomer(SaleCustomer(id: 'c2', name: 'Sara'));

      n.activate(first);
      expect(c.read(saleDraftProvider).customer?.id, 'c1');
      n.activate(second);
      expect(c.read(saleDraftProvider).customer?.id, 'c2');

      final tabs = c.read(desktopSessionsProvider).sessions;
      expect([for (final t in tabs) t.number], [0, 1, 2]);
      expect(n.hasData(first), isTrue);
    });

    test('purchase and sale drafts never mix', () {
      n.open(DesktopSessionKind.sale);
      c
          .read(saleDraftProvider.notifier)
          .setCustomer(SaleCustomer(id: 'c1', name: 'Ali'));
      n.open(DesktopSessionKind.purchase);
      c
          .read(purchaseDraftProvider.notifier)
          .setSupplier(const PurchaseSupplier(id: 's1', name: 'Supplier'));
      final sale = c.read(desktopSessionsProvider).sessions[1].id;
      n.activate(sale);
      expect(c.read(saleDraftProvider).customer?.id, 'c1');
      n.activate(c.read(desktopSessionsProvider).sessions[2].id);
      expect(c.read(purchaseDraftProvider).supplier?.id, 's1');
    });

    test('leaving an issued invoice ends its session', () {
      n.open(DesktopSessionKind.sale);
      n.routeChanged(RouteNames.salesAdd);
      n.routeChanged(RouteNames.banks);
      final s = c.read(desktopSessionsProvider);
      expect(s.sessions, hasLength(1));
      expect(s.active.kind, DesktopSessionKind.workspace);
      expect(s.active.location, RouteNames.banks);
    });

    test('closing renumbers and shows the neighbour', () {
      n.open(DesktopSessionKind.sale);
      n.open(DesktopSessionKind.sale);
      n.open(DesktopSessionKind.sale);
      final tabs = c.read(desktopSessionsProvider).sessions;
      n.close(tabs[2].id);
      final after = c.read(desktopSessionsProvider).sessions;
      expect([for (final t in after) t.number], [0, 1, 2]);
      expect(c.read(desktopSessionsProvider).activeId, tabs[3].id);
      expect(n.cycle(), RouteNames.banks);
    });

    test('side menu sale reuses the newest sale session', () {
      n.open(DesktopSessionKind.sale);
      final id = c.read(desktopSessionsProvider).activeId;
      n.showWorkspace(RouteNames.customers);
      expect(
        c.read(desktopSessionsProvider).active.location,
        RouteNames.customers,
      );
      n.openOrFocus(DesktopSessionKind.sale);
      expect(c.read(desktopSessionsProvider).activeId, id);
      expect(c.read(desktopSessionsProvider).sessions, hasLength(2));
    });

    test('the bar holds at most twelve sessions', () {
      for (var i = 0; i < kDesktopMaxSessions - 1; i++) {
        expect(n.open(DesktopSessionKind.sale), isNotNull);
      }
      expect(n.open(DesktopSessionKind.sale), isNull);
    });
  });

  group('shortcuts', () {
    test('returns have their own, beside the invoices', () async {
      expect(kDesktopDefaultShortcuts[DesktopAction.newSaleReturn]!.label, 'Ctrl + Shift + N');
      expect(kDesktopDefaultShortcuts[DesktopAction.newPurchaseReturn]!.label, 'Ctrl + Shift + P');
      // A merchant who already gave Ctrl+Shift+N to something else keeps it.
      SharedPreferences.setMockInitialValues({
        'desktop_shortcuts_v1': jsonEncode({
          'enabled': true,
          'keys': {'reports': kDesktopDefaultShortcuts[DesktopAction.newSaleReturn]!.toJson()},
          'off': <String>[],
        }),
      });
      final n = DesktopShortcutsNotifier();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(n.state.isOn(DesktopAction.reports), isTrue);
      expect(n.state.isOn(DesktopAction.newSaleReturn), isFalse);
      expect(n.state.isOn(DesktopAction.newPurchaseReturn), isTrue);
    });

    test('defaults are unique and all use Ctrl', () {
      final combos = kDesktopDefaultShortcuts.values.toList();
      expect(combos.toSet(), hasLength(combos.length));
      expect(combos.every((k) => k.usable), isTrue);
      expect(
        kDesktopShortcutGroups.values.expand((g) => g).toSet(),
        DesktopAction.values.toSet(),
      );
      expect(
        kDesktopDefaultShortcuts[DesktopAction.newSale]!.label,
        'Ctrl + N',
      );
    });

    test('binding a used combination swaps the two', () {
      final n = DesktopShortcutsNotifier();
      final oldSale = n.state.keys[DesktopAction.newSale]!;
      final home = n.state.keys[DesktopAction.home]!;
      n.bind(DesktopAction.newSale, home);
      expect(n.state.keys[DesktopAction.newSale], home);
      expect(n.state.keys[DesktopAction.home], oldSale);
      n.bind(
        DesktopAction.home,
        const DesktopKeys(LogicalKeyboardKey.keyQ, ctrl: false),
      );
      expect(
        n.state.keys[DesktopAction.home],
        oldSale,
        reason: 'a key alone is refused',
      );
    });

    test('switches turn one or all off', () {
      final n = DesktopShortcutsNotifier();
      n.setOn(DesktopAction.reports, false);
      expect(n.state.isOn(DesktopAction.reports), isFalse);
      expect(n.state.isOn(DesktopAction.home), isTrue);
      n.setEnabled(false);
      expect(n.state.isOn(DesktopAction.home), isFalse);
      n.resetAll();
      expect(n.state.isOn(DesktopAction.reports), isTrue);
    });

    test('saved settings survive a restart', () async {
      final n = DesktopShortcutsNotifier();
      n.bind(
        DesktopAction.reports,
        const DesktopKeys(LogicalKeyboardKey.keyY, alt: true, ctrl: false),
      );
      n.setOn(DesktopAction.debts, false);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final again = DesktopShortcutsNotifier();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(again.state.keys[DesktopAction.reports]!.label, 'Alt + Y');
      expect(again.state.isOn(DesktopAction.debts), isFalse);
    });
  });
}
