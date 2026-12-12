// Computer (owner 11-12): returns are sessions too — several open at once,
// each keeping what was entered, none ever saved twice.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/desktop/desk_barcode.dart';
import 'package:fyona_flutter/core/desktop/desktop_edition.dart';
import 'package:fyona_flutter/core/desktop/desktop_sessions.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/core/router/route_names.dart';
import 'package:fyona_flutter/features/inventory/data/inventory_api.dart';
import 'package:fyona_flutter/features/inventory/presentation/providers/inventory_providers.dart';
import 'package:fyona_flutter/features/returns/data/returns_api.dart';
import 'package:fyona_flutter/features/returns/presentation/pages/return_create_page.dart';
import 'package:fyona_flutter/features/returns/presentation/providers/return_draft.dart';
import 'package:fyona_flutter/features/returns/presentation/providers/returns_providers.dart';
import 'package:fyona_flutter/features/sales/presentation/providers/sale_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Returns extends ReturnsApi {
  _Returns() : super(ApiClient(dio: Dio()));

  /// Pieces already returned from each invoice.
  final returned = <String, double>{};

  @override
  Future<List<dynamic>> searchInvoices(String type, String q) async => [
    if (q.startsWith('INV-')) {'id': q, 'invoice_type': type},
  ];

  @override
  Future<Map<String, dynamic>> getInvoice(String id) async => {
    'id': id,
    'invoice_number': id,
    'currency': 'SAR',
    'total': 50,
    'balance': 0,
    'items': [
      {'id': 'l-$id', 'product_id': 'p1', 'description': 'ماء', 'quantity': 5, 'unit_price': 10, 'discount': 0},
    ],
  };

  @override
  Future<List<dynamic>> list({String? kind, String? search, String? invoiceId, int page = 1}) async => [
    if ((returned[invoiceId] ?? 0) > 0)
      {
        'items': [
          {'invoice_item_id': 'l-$invoiceId', 'quantity': returned[invoiceId]},
        ],
      },
  ];
}

class _Inventory extends InventoryApi {
  _Inventory() : super(ApiClient(dio: Dio()));
  @override
  Future<Map<String, dynamic>> resolveBarcode(String code) async {
    if (code != '6281000000014') throw Exception('not found');
    return {
      'product': {'id': 'p1', 'name': 'ماء'},
    };
  }
}

void main() {
  var now = 0;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    DesktopEdition.debugOverride = true;
    DeskBarcode.resetAll();
    DeskBarcode.clockMs = () => now += 1000;
  });
  tearDown(() {
    DesktopEdition.debugOverride = null;
    DeskBarcode.clockMs = DeskBarcode.realMs;
  });

  test('return tabs: own numbers, own kind, closed like invoices', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final n = c.read(desktopSessionsProvider.notifier);
    expect(
      n.open(DesktopSessionKind.saleReturn),
      '${RouteNames.returnsAdd}?kind=sale_return',
    );
    n.open(DesktopSessionKind.saleReturn);
    n.open(DesktopSessionKind.purchaseReturn);
    n.open(DesktopSessionKind.sale);
    final tabs = c.read(desktopSessionsProvider).sessions;
    expect([for (final t in tabs) t.number], [0, 1, 2, 1, 1]);

    // The router reports the path alone: the kind is not lost.
    n.activate(tabs[3].id);
    n.routeChanged(RouteNames.returnsAdd);
    n.activate(tabs[4].id);
    expect(n.activate(tabs[3].id), '${RouteNames.returnsAdd}?kind=purchase_return');
    n.routeChanged(RouteNames.returnsPickInvoice);
    expect(c.read(desktopSessionsProvider).sessions, hasLength(5));

    // Leaving it for the list of returns ends it.
    n.routeChanged(RouteNames.returns);
    final after = c.read(desktopSessionsProvider);
    expect(after.sessions, hasLength(4));
    expect(after.active.location, RouteNames.returns);
  });

  test('a sale beside a return keeps its own draft', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final n = c.read(desktopSessionsProvider.notifier);
    n.open(DesktopSessionKind.sale);
    c.read(saleDraftProvider.notifier).setCustomer(SaleCustomer(id: 'c1', name: 'Ali'));
    n.open(DesktopSessionKind.saleReturn);
    expect(c.read(returnDraftProvider), isNull);
    n.activate(c.read(desktopSessionsProvider).sessions[1].id);
    expect(c.read(saleDraftProvider).customer?.id, 'c1');
  });

  testWidgets('two returns side by side; scans count in the one on screen', (tester) async {
    await tester.runAsync(() => AppLocalizations.preload('ar'));
    final api = _Returns();
    final c = ProviderContainer(
      overrides: [
        returnsApiProvider.overrideWithValue(api),
        inventoryApiProvider.overrideWithValue(_Inventory()),
      ],
    );
    addTearDown(c.dispose);
    final n = c.read(desktopSessionsProvider.notifier);
    n.open(DesktopSessionKind.saleReturn);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Consumer(
            builder: (_, ref, _) => ReturnCreatePage(
              key: ValueKey(ref.watch(desktopSessionsProvider.select((s) => s.activeId))),
              kind: 'sale_return',
            ),
          ),
        ),
      ),
    );
    Future<void> settle() async {
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    Future<void> scan(String code, [int times = 1]) async {
      for (var i = 0; i < times; i++) {
        expect(DeskBarcode.submit(code, source: 'COM3'), isTrue);
      }
      await settle();
    }

    ReturnDraft draft() => c.read(returnDraftProvider)!;

    await settle();
    await scan('INV-1');
    await scan('6281000000014', 2);
    expect(draft().qty, {'l-INV-1': 2.0});
    final first = c.read(desktopSessionsProvider).activeId;
    expect(n.hasData(first), isTrue);

    n.open(DesktopSessionKind.purchaseReturn);
    await settle();
    expect(c.read(returnDraftProvider), isNull, reason: 'a new return is empty');
    await scan('INV-2');
    await scan('6281000000014', 9);
    expect(draft().kind, 'purchase_return');
    expect(draft().qty, {'l-INV-2': 5.0}, reason: 'never more than was bought');
    final second = c.read(desktopSessionsProvider).activeId;

    n.activate(first);
    await settle();
    expect(draft().invoice['id'], 'INV-1');
    expect(draft().qty, {'l-INV-1': 2.0});
    await scan('6281000000014');
    expect(draft().qty, {'l-INV-1': 3.0});

    // Four of INV-1 were returned elsewhere while this tab was away.
    n.activate(second);
    await settle();
    expect(draft().qty, {'l-INV-2': 5.0});
    api.returned['INV-1'] = 4;
    n.activate(first);
    await settle();
    expect(draft().qty, {'l-INV-1': 1.0}, reason: 'only one is still left');
    await scan('6281000000014');
    expect(draft().qty, {'l-INV-1': 1.0});
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a label names its batch: its own line is returned', (tester) async {
    await tester.runAsync(() => AppLocalizations.preload('ar'));
    final api = _Batches();
    final c = ProviderContainer(
      overrides: [
        returnsApiProvider.overrideWithValue(api),
        inventoryApiProvider.overrideWithValue(_Inventory()),
      ],
    );
    addTearDown(c.dispose);
    c.read(desktopSessionsProvider.notifier).open(DesktopSessionKind.purchaseReturn);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const ReturnCreatePage(kind: 'purchase_return'),
        ),
      ),
    );
    Future<void> scan(String code) async {
      DeskBarcode.submit(code, source: 'COM3');
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await tester.pump();
    await scan('INV-9');
    await scan(']C1010628100000001410CD');
    await scan(']C1010628100000001410CD');
    await scan('6281000000014');
    final draft = c.read(returnDraftProvider)!;
    expect(draft.qty, {'ab': 1.0, 'cd': 2.0});
    expect(draft.lots['cd'], [(lot: 'CD', expiry: '', quantity: 2.0)]);
    expect(draft.lots['ab'], isEmpty);
    await tester.pump(const Duration(seconds: 5));
  });
}

/// One product bought on two lines, a batch each.
class _Batches extends _Returns {
  @override
  Future<Map<String, dynamic>> getInvoice(String id) async => {
    ...await super.getInvoice(id),
    'items': [
      for (final l in ['ab', 'cd'])
        {'id': l, 'product_id': 'p1', 'description': 'ماء', 'quantity': 3, 'unit_price': 10, 'discount': 0},
    ],
  };

  @override
  Future<List<Map<String, dynamic>>> lineLots(String invoiceId) async => [
    {'invoice_item_id': 'ab', 'lot_number': 'AB', 'expiry_date': null, 'quantity': 3},
    {'invoice_item_id': 'cd', 'lot_number': 'CD', 'expiry_date': null, 'quantity': 3},
  ];
}
