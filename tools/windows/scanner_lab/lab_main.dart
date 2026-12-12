// FYONA's real screens and encrypted store against devices Windows sees as
// real ones. Test machines only: see README.md. Nothing is sent anywhere.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/desktop/desk_barcode.dart';
import 'package:fyona_flutter/core/desktop/desk_input_device.dart';
import 'package:fyona_flutter/core/desktop/desktop_sessions.dart';
import 'package:fyona_flutter/core/di/providers.dart' show secureStorageProvider;
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/core/network/dio_provider.dart'
    show apiClientProvider;
import 'package:fyona_flutter/core/router/route_names.dart';
import 'package:fyona_flutter/core/services/connectivity_service.dart';
import 'package:fyona_flutter/core/storage/secure_storage.dart'
    show SecureStorageService;
import 'package:fyona_flutter/features/auth/presentation/providers/auth_provider.dart';
import 'package:fyona_flutter/features/branches/data/branch_api.dart';
import 'package:fyona_flutter/features/branches/data/branch_scope.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/core_business/presentation/providers/business_relay_http_provider.dart';
import 'package:fyona_flutter/features/inventory/presentation/providers/inventory_providers.dart';
import 'package:fyona_flutter/features/purchases/presentation/pages/purchase_invoice_page.dart';
import 'package:fyona_flutter/features/purchases/presentation/providers/purchase_providers.dart';
import 'package:fyona_flutter/features/returns/presentation/pages/return_create_page.dart';
import 'package:fyona_flutter/features/returns/presentation/providers/return_draft.dart';
import 'package:fyona_flutter/features/returns/presentation/providers/returns_providers.dart';
import 'package:fyona_flutter/features/sales/presentation/pages/sale_invoice_page.dart';
import 'package:fyona_flutter/features/sales/presentation/providers/sale_providers.dart';
import 'package:fyona_flutter/shared/models/user_model.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _owner = UserModel(
  id: '8dfa2ad5-66b2-4762-ae97-2f66fd64fd9b',
  organizationId: '869f687d-0873-4bfa-b4a4-4ae2ebc45bb5',
  role: 'owner',
  status: 'active',
  phoneComplete: true,
  phoneMasked: '***0000',
  preferredUsageMode: 'business',
);
const _branch = 'b539002c-6787-4c7a-af95-11ffe0779ade';

class _SignedIn extends StateNotifier<AuthState> implements AuthNotifier {
  _SignedIn()
    : super(const AuthState(status: AuthStatus.authenticated, user: _owner));
  @override
  dynamic noSuchMethod(Invocation call) => super.noSuchMethod(call);
}

String _part(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

class _Session extends SecureStorageService {
  @override
  Future<String?> getToken() async =>
      'lab.${_part({'type': 'access', 'sub': _owner.id, 'sid': '920ef047-6829-4fee-9f80-bda286cc54fd'})}.signature';
}

class _Keys implements DirectoryKeyStore {
  final _memory = <String, String>{};
  @override
  Future<String?> read(String workspaceId) async => _memory[workspaceId];
  @override
  Future<void> write(String workspaceId, String key) async =>
      _memory[workspaceId] = key;
}

// ── the player of the devices ────────────────────────────────────────────

class _Player {
  late final Process _process;
  final _waiting = <String, Completer<String>>{};
  var _n = 0;

  Future<void> start() async {
    if (_dry) return;
    _process = await Process.start(Platform.environment['FYONA_LAB_PLAYER']!, []);
    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          final at = line.indexOf(' ');
          if (at > 0) {
            _waiting.remove(line.substring(0, at))?.complete(line.substring(at + 1));
          }
        });
  }

  /// [beside]: at the same time as the other commands.
  Future<void> call(String command, {bool beside = false}) async {
    if (_dry) return _rehearse(command);
    final id = '${beside ? '&' : ''}${++_n}';
    final done = _waiting[id] = Completer<String>();
    _process.stdin.writeln('$id $command');
    final answer = await done.future.timeout(const Duration(seconds: 120));
    if (!answer.startsWith('ok')) throw StateError('$command → $answer');
  }

  void stop() {
    if (!_dry) _process.kill();
  }

  /// Without devices (any computer): the labels go in directly, to check the
  /// lab's own steps. It proves nothing about scanners.
  Future<void> _rehearse(String command) async {
    final m = RegExp(r'^(pos|pos5|com) (\S+) (\d+) (\d+) (.*)$').firstMatch(command);
    final k = RegExp(r'^keys 2 \d+ (.*)$').firstMatch(command);
    if (m == null && k == null) return;
    final text = (m?[5] ?? k![1]!)
        .replaceAll(r'\x1D', DeskScan.separator)
        .replaceAll(r'\x0A', '');
    for (var i = 0; i < int.parse(m?[4] ?? '1'); i++) {
      for (final label in text.split(r'\r').where((l) => l.isNotEmpty)) {
        await _pause(35);
        DeskBarcode.submit(label, source: m?[1] ?? 'keys',
            symbology: m?[1] == 'pos' ? m![2]! : '');
      }
    }
  }
}

// ── checks ───────────────────────────────────────────────────────────────

final _dry = Platform.environment['FYONA_LAB_PLAYER'] == 'none';
final _log = File(Platform.environment['FYONA_LAB_LOG']!);
var _failed = 0;
void _say(String s) =>
    _log.writeAsStringSync('$s\n', mode: FileMode.append, flush: true);

Future<void> _check(
  String name,
  Future<String?> Function() body, {
  bool devices = false,
}) async {
  if (devices && _dry) return _say('SKIP  $name');
  // Pulling a device out takes an administrator; a packaged app is not one.
  if (name.contains('unplugged') && Platform.environment['FYONA_LAB_PLUG'] == 'none') {
    return _say('SKIP  $name');
  }
  _say('      … $name');
  final sw = Stopwatch()..start();
  try {
    final note = await body().timeout(const Duration(minutes: 4));
    _say('PASS  $name${note == null ? '' : '  [$note]'}  (${sw.elapsed.inSeconds}s)');
  } catch (e, s) {
    _failed++;
    _say('FAIL  $name: $e\n      ${'$s'.split('\n').take(4).join('\n      ')}');
  }
}

Future<void> _pause(int ms) => Future.delayed(Duration(milliseconds: ms));

Future<void> _until(
  bool Function() ok,
  String Function() what, {
  int seconds = 15,
}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw StateError('not reached: ${what()}');
    await _pause(5);
  }
}

void _same(Object? got, Object? want, String what) {
  if ('$got' != '$want') throw StateError('$what: got $got, wanted $want');
}

Iterable<Element> _elements() sync* {
  final todo = <Element>[WidgetsBinding.instance.rootElement!];
  while (todo.isNotEmpty) {
    final e = todo.removeLast();
    yield e;
    e.visitChildren(todo.add);
  }
}

String _shown() => [
  for (final e in _elements())
    if (e.widget case Text(:final data?)) data,
].join(' | ');

/// Presses the button that says [label], as a merchant would.
Future<void> _press(String label) async {
  VoidCallback? press;
  await _until(() {
    for (final e in _elements()) {
      final w = e.widget;
      if (w is! Text || w.data != label) continue;
      e.visitAncestorElements((a) {
        if (a.widget case final ButtonStyleButton b) press = b.onPressed;
        return press == null;
      });
    }
    return press != null;
  }, () => 'button «$label»');
  press!();
}

final _typed = TextEditingController();
final _labels = <DeskScan>[];

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterError.onError = (d) => _say('      flutter: ${d.exceptionAsString().split('\n').first}');
  unawaited(_run());
}

Future<void> _run() async {
  final root = await Directory.systemTemp.createTemp('fyona-lab-');
  final player = _Player();
  try {
    await player.start();
    await _lab(root, player.call);
  } catch (e, s) {
    _failed++;
    _say('FAIL  the lab itself: $e\n$s');
  }
  _say('DONE  failed=$_failed');
  if (!_dry) {
    // Closed as the merchant closes it; hanging here is a failure too.
    Timer(const Duration(seconds: 15), () {
      _say('FAIL  the window did not close');
      exit(1);
    });
    await player.call('close');
    return;
  }
  exit(_failed == 0 ? 0 : 1);
}

/// Back in its socket.
Future<void> _replug(String device) async {
  final id = Platform.environment[device]!;
  final r = await Process.run('pnputil', ['/restart-device', id]);
  if (r.exitCode != 0) throw StateError('restart $id: ${r.stdout}');
}

Future<void> _lab(
  Directory root,
  Future<void> Function(String, {bool beside}) play,
) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setStringList('enabled_currencies_biz_${_owner.id}_$_branch', ['SAR']);
  final store = DirectoryPilotStore(root: () async => root, keys: _Keys());
  // No network at all: any request is refused.
  final dio = Dio()
    ..interceptors.add(
      InterceptorsWrapper(
        onRequest: (r, h) => h.reject(
          DioException.connectionError(requestOptions: r, reason: 'lab'),
        ),
      ),
    );
  final c = ProviderContainer(
    overrides: [
      authProvider.overrideWith((_) => _SignedIn()),
      serverBaseUrlProvider.overrideWith((_) => DirectoryPilotBuild.baseUrl),
      directoryPilotStoreProvider.overrideWithValue(store),
      connectivityServiceProvider.overrideWithValue(
        ConnectivityService(debugOnline: false),
      ),
      branchAccessProvider.overrideWith((_) async => const []),
      apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
      businessRelayHttpProvider.overrideWith((_) => dio),
      secureStorageProvider.overrideWithValue(_Session()),
      dioProvider.overrideWithValue(dio),
    ],
  );
  await BranchScope.save(
    token:
        'lab.${_part({'typ': 'branch_scope', 'mode': 'branch', 'sub': _owner.id, 'org': _owner.organizationId, 'branch': _branch, 'qa_directory': true, 'qa_business_ledger': true})}.signature',
    branchId: _branch,
    branchName: 'معمل',
    allMode: false,
    organizationId: _owner.organizationId,
  );
  await BranchScope.load();
  final access = c.read(directoryPilotAccessProvider)!;
  await store.remember(access, {
    'status': 'active',
    'business_setup_completed': true,
    'sections': {
      'business': {
        'active': true,
        'end_date': DateTime.now().add(const Duration(days: 2)).toIso8601String(),
      },
    },
  });
  await AppLocalizations.preload('ar');
  _say('      store open');

  final inventory = c.read(inventoryApiProvider);
  Future<String> product(String name, String barcode) async =>
      '${(await inventory.createProduct({
        'name': name, 'unit': 'قطعة', 'price': 2.0, 'stock': 5000, 'barcode': barcode, //
      }))['id']}';
  const codeA = '6281000000014', codeB = '96385074', codeC = '036000291452';
  final a = await product('ماء', codeA);
  final b = await product('علكة', codeB);
  final cc = await product('UPC', codeC);
  for (var i = 0; i < 2000; i++) {
    await product('صنف $i', '72900${'$i'.padLeft(8, '0')}');
  }
  await store.add(access, DirectoryPartyKind.customer, name: 'عميل المعمل');
  await store.add(access, DirectoryPartyKind.supplier, name: 'مورد المعمل');
  final customer = (await store.search(access, DirectoryPartyKind.customer, 'عميل المعمل')).single;
  final supplier = (await store.search(access, DirectoryPartyKind.supplier, 'مورد المعمل')).single;

  final router = GoRouter(
    initialLocation: '/type',
    routes: [
      GoRoute(
        path: '/type',
        builder: (_, _) => DeskScanTarget(
          onLabel: _labels.add,
          child: Scaffold(body: TextField(controller: _typed, autofocus: true)),
        ),
      ),
      GoRoute(path: RouteNames.salesAdd, builder: (_, _) => const SaleInvoicePage()),
      GoRoute(path: RouteNames.purchasesAdd, builder: (_, _) => const PurchaseInvoicePage()),
      GoRoute(
        path: RouteNames.returnsAdd,
        builder: (_, _) => Consumer(
          builder: (_, ref, _) => ReturnCreatePage(
            key: ValueKey(ref.watch(desktopSessionsProvider.select((s) => s.activeId))),
            kind: 'sale_return',
          ),
        ),
      ),
      GoRoute(path: RouteNames.returns, builder: (_, _) => const Scaffold()),
    ],
  );
  runApp(
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp.router(
        routerConfig: router,
        locale: const Locale('ar'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
      ),
    ),
  );
  await _pause(3000);
  _say('      screens up');
  await play('comon CNCB0');
  await play('front');

  String states() => 'pos=${DeskScannerChannel.posScanners.value} '
      'keyboards=${[for (final k in DeskKeyboards.all) '${k.product}${k.isScanner ? '*' : ''} @${k.device}']} '
      'ports=${DeskBarcode.ports.toList()} front=${DeskScannerChannel.active.value}';
  bool posReady() => DeskScannerChannel.posScanners.value.values.any((s) => s == 'listening');
  bool keysReady() => DeskKeyboards.hasScanner;
  bool comReady() => DeskBarcode.ports.contains('COM20');
  Map<String, double> sold() => {
    for (final i in c.read(saleDraftProvider).items) i.productId ?? '': i.quantity,
  };

  await _check('Windows shows the three scanners and FYONA finds them', () async {
    await _until(() => posReady() && keysReady() && comReady(), states, seconds: 40);
    _same(DeskKeyboards.all.where((k) => k.product.contains('USB Keyboard')).every((k) => !k.isScanner),
        true, 'the ordinary keyboard is not a scanner');
    return states();
  }, devices: true);

  // ── whose scan is it ──
  await _check('one scanner that sends each scan on two channels: once', () async {
    await _until(() => DeskScannerChannel.posScanners.value.values.where((s) => s == 'listening').length == 3 &&
        DeskKeyboards.all.any((k) => k.product.contains('Two Ways')), states, seconds: 40);
    _labels.clear();
    DeskBarcode.copies = 0;
    await play('both 30 25 $codeA');
    await _pause(1500);
    _same((_labels.length, DeskBarcode.copies), (25, 25), 'scans, copies');
    return '25 scans, 50 events';
  }, devices: true);
  await _check('two HID POS scanners read one product at the same instant: all count', () async {
    _labels.clear();
    DeskBarcode.copies = 0;
    await Future.wait([
      play('pos ]E0 25 60 $codeA', beside: true),
      play('pos5 ]E0 25 60 $codeA', beside: true),
    ]);
    await _until(() => _labels.length >= 120, () => '${_labels.length} labels');
    await _pause(1000);
    _same((_labels.length, DeskBarcode.copies), (120, 0), 'scans, copies');
    return null;
  }, devices: true);
  await _check('five scanners of every kind, one product, same instant: all count', () async {
    _labels.clear();
    DeskBarcode.copies = 0;
    await Future.wait([
      play('pos ]E0 40 40 $codeA', beside: true),
      play('pos5 ]E0 40 40 $codeA', beside: true),
      play('com CNCB0 40 40 $codeA\\r', beside: true),
      play('keys 2 4 ${'$codeA\\r' * 40}', beside: true),
      play('both 10 20 $codeA', beside: true),
    ]);
    await _until(() => _labels.length >= 180, () => '${_labels.length} labels', seconds: 30);
    await _pause(1500);
    _same((_labels.length, DeskBarcode.copies), (180, 20), 'scans, copies');
    _same(_typed.text, '', 'field');
    await play('pull 4');
    await play('pull 5');
    await _until(() => DeskScannerChannel.posScanners.value.length == 1 &&
        !DeskKeyboards.all.any((k) => k.product.contains('Two Ways')), states, seconds: 30);
    return '4 × 40 + 20';
  }, devices: true);

  // ── who typed ──
  await _check('keyboard typing stays in the field', () async {
    _labels.clear();
    _typed.clear();
    await play('keys 3 70 7654321');
    await _until(() => _typed.text == '7654321', () => 'field «${_typed.text}»');
    _same(_labels.length, 0, 'labels');
    return null;
  }, devices: true);
  await _check('a person types while the scanner reads: both whole', () async {
    _labels.clear();
    _typed.clear();
    final hand = play('keys 3 60 1234567890123456789012345678901234567890', beside: true);
    for (var i = 0; i < 12; i++) {
      await play('keys 2 4 $codeA\\r', beside: true);
      await _pause(120);
    }
    await hand;
    await _until(() => _labels.length >= 12, () => 'labels ${_labels.length}');
    await _pause(500);
    _same([for (final l in _labels) l.code].toSet(), {codeA}, 'labels');
    _same(_labels.length, 12, 'labels');
    _same(_typed.text, '1234567890' * 4, 'field');
    return null;
  }, devices: true);
  await _check('slow scanner, letters, symbols, no Enter', () async {
    _labels.clear();
    _typed.clear();
    await play('keys 2 90 $codeB\\r');
    await play('keys 2 3 Fy-01/A+b.%7\\r');
    await play('keys 2 3 $codeA');
    await _until(() => _labels.length >= 3, () => '${[for (final l in _labels) l.code]}');
    _same([for (final l in _labels) l.code], [codeB, 'Fy-01/A+b.%7', codeA], 'labels');
    _same(_typed.text, '', 'field');
    return null;
  }, devices: true);
  await _check('the app is busy for seconds while labels arrive', () async {
    for (final (name, command) in [
      ('HID POS', 'pos ]E0 40 30 $codeA'),
      ('keyboard', 'keys 2 3 ${'$codeA\\r' * 30}'),
      ('COM', 'com CNCB0 40 30 $codeA\\r'),
    ]) {
      _labels.clear();
      final sent = play(command, beside: true);
      for (var i = 0; i < 3; i++) {
        await _pause(20);
        sleep(const Duration(milliseconds: 900)); // nothing is handled now
      }
      await sent;
      await _until(() => _labels.length >= 30, () => '$name ${_labels.length}');
      await _pause(700);
      _same(_labels.length, 30, name);
      _same([for (final l in _labels) l.code].toSet(), {codeA}, name);
    }
    return null;
  }, devices: true);
  const gs1 = '01062810000000141726123110AB-7\\x1D21SN9';
  await _check('GS1 separators arrive through the three channels', () async {
    _labels.clear();
    await play('pos ]C1 0 1 $gs1');
    await _pause(400);
    await play('keys 2 4 $gs1\\r');
    await _pause(400);
    await play('com CNCB0 0 1 $gs1\\r');
    await _until(() => _labels.length >= 3, () => '${_labels.length} labels');
    for (final l in _labels) {
      _same((l.code, l.gs1?.lot, l.gs1?.expiry, l.gs1?.serial, l.gs1?.uncertain),
          (codeA, 'AB-7', DateTime(2026, 12, 31), 'SN9', false), 'label «${l.symbology}»');
    }
    return [for (final l in _labels) l.symbology].join(' | ');
  });
  await _check('a long QR (several reports) arrives whole', () async {
    _labels.clear();
    final qr = 'https://example.com/p?x=${'0123456789' * 15}';
    await play('pos ]Q1 0 1 $qr');
    await _until(() => _labels.isNotEmpty, () => 'nothing');
    _same(_labels.single.raw, qr, 'QR');
    return _labels.single.symbology;
  });

  // ── a sale ──
  c.read(desktopSessionsProvider.notifier).open(DesktopSessionKind.sale);
  router.go(RouteNames.salesAdd);
  await _pause(1500);
  final times = <int>[];
  await _check('HID POS: scan → product on the invoice, timed', () async {
    for (var i = 1; i <= 30; i++) {
      final sw = Stopwatch()..start();
      await play('pos ]E0 0 1 $codeA');
      await _until(() => sold()[a] == i.toDouble(), () => '${sold()}', seconds: 5);
      times.add(sw.elapsedMilliseconds);
      await _pause(60);
    }
    times.sort();
    return 'median ${times[15]} ms, worst ${times.last} ms, 2003 products';
  });
  // What an earlier check left short (or added) is not counted against the
  // checks after it: each one answers for its own scans.
  final off = {a: 0.0, b: 0.0, cc: 0.0};
  Future<void> expectSold(double wa, double wb, double wc) async {
    final given = {a: wa, b: wb, cc: wc};
    final want = {for (final e in given.entries) if (e.value > 0) e.key: e.value + off[e.key]!};
    try {
      await _until(() => want.entries.every((e) => (sold()[e.key] ?? 0) >= e.value),
          () => '${sold()} of $want', seconds: 60);
      await _pause(800);
      _same([sold()[a], sold()[b], sold()[cc] ?? 0],
          [for (final e in given.entries) e.value == 0 ? 0.0 : e.value + off[e.key]!], 'quantities');
    } catch (_) {
      await _pause(1500);
      for (final e in given.entries) {
        if (e.value > 0) off[e.key] = (sold()[e.key] ?? 0) - e.value;
      }
      rethrow;
    }
  }
  await _check('HID POS: 100 fast scans of one product', () async {
    await play('pos ]E0 60 100 $codeA');
    await _until(() => (sold()[a] ?? 0) >= 130, () => '${sold()}', seconds: 60);
    await _pause(800);
    _same(sold()[a], 130.0, 'quantity');
    return null;
  });
  await _check('HID POS: 200 scans of two products, 40 ms apart', () async {
    for (var i = 0; i < 100; i++) {
      await play('pos ]E0 40 1 $codeA');
      await play('pos ]E4 40 1 $codeB');
    }
    await expectSold(230, 100, 0);
    off[a] = off[a]! + 100;
    off[b] = off[b]! + 100;
    return null;
  });
  await _check('HID POS: 200 scans of two products without a pause', () async {
    for (var i = 0; i < 100; i++) {
      await play('pos ]E0 0 1 $codeA');
      await play('pos ]E4 0 1 $codeB');
    }
    await expectSold(230, 100, 0);
    return null;
  });
  await _check('keyboard scanner: 100 fast scans', () async {
    await play('keys 2 4 ${'$codeA\\r$codeB\\r' * 50}');
    await expectSold(280, 150, 0);
    return null;
  });
  await _check('COM scanner: 100 fast scans', () async {
    await play('com CNCB0 60 100 $codeC\\r\\x0A');
    await expectSold(280, 150, 100);
    return null;
  });
  await _check('three scanners at the same time', () async {
    await Future.wait([
      play('pos ]E0 70 60 $codeA', beside: true),
      play('keys 2 5 ${'$codeB\\r' * 60}', beside: true),
      play('com CNCB0 70 60 $codeC\\r', beside: true),
    ]);
    await expectSold(340, 210, 160);
    return null;
  });

  // ── plugging ──
  await _check('HID POS scanner unplugged and plugged back', () async {
    await play('pull 1');
    await _until(() => DeskScannerChannel.posScanners.value.isEmpty, states, seconds: 30);
    await play('keys 2 4 $codeB\\r');
    await expectSold(340, 211, 160);
    await _replug('FYONA_LAB_POS');
    await _until(posReady, states, seconds: 40);
    await play('pos ]E0 100 3 $codeA');
    await expectSold(343, 211, 160);
    return null;
  }, devices: true);
  await _check('keyboard scanner unplugged and plugged back', () async {
    await play('pull 2');
    await _until(() => !keysReady(), states, seconds: 30);
    await _replug('FYONA_LAB_KEYS');
    await _until(keysReady, states, seconds: 30);
    await _pause(500);
    await play('keys 2 4 ${'$codeB\\r' * 3}');
    await expectSold(343, 214, 160);
    return null;
  }, devices: true);
  await _check('COM scanner unplugged and plugged back', () async {
    await play('comoff CNCB0');
    await _until(() => !comReady(), states, seconds: 30);
    await play('comon CNCB0');
    await _until(comReady, states, seconds: 30);
    await play('com CNCB0 100 3 $codeC\\r');
    await expectSold(343, 214, 163);
    return null;
  }, devices: true);
  await _check('another program in front: its scans are its own', () async {
    await play('away');
    await _until(() => !DeskScannerChannel.active.value, states);
    await _pause(1000);
    await play('keys 2 4 $codeB\\r');
    await play('pos ]E0 0 1 $codeA');
    await _pause(1500);
    _same([sold()[a], sold()[b]], [343.0 + off[a]!, 214.0 + off[b]!], 'nothing added');
    // A port that has not shown itself a scanner is free for it; FYONA
    // waits while it is in use.
    await play('hold COM2');
    await play('front');
    await _until(() => posReady() && DeskScannerChannel.active.value, states);
    await _pause(3000);
    _same(DeskBarcode.ports.contains('COM2'), false, 'a port in use is left alone');
    await play('drop');
    await _until(() => comReady() && DeskBarcode.ports.contains('COM2'), states, seconds: 70);
    await play('pos ]E0 100 2 $codeA');
    await play('keys 2 4 $codeB\\r');
    await play('com CNCB0 0 1 $codeC\\r');
    await expectSold(345, 215, 164);
    return null;
  }, devices: true);

  final wants = _dry ? (340, 210, 160) : (345, 215, 164);
  String? invoice;
  await _check('the sale is saved once and stock goes down exactly', () async {
    c.read(saleDraftProvider.notifier)
      ..setCurrency('SAR')
      ..setCustomer(SaleCustomer(id: customer.id, name: 'عميل المعمل'))
      ..setPayMode(2);
    await _pause(300);
    await _press(AppLocalizations.t('saleIssue'));
    final api = c.read(salesApiProvider);
    for (var i = 0; i < 200 && invoice == null; i++) {
      await _pause(100);
      final all = await api.saleInvoices();
      if (all.isNotEmpty) invoice = '${(all.first as Map)['id']}';
      if (all.length > 1) throw StateError('${all.length} invoices');
    }
    if (invoice == null) {
      throw StateError('no invoice: ${c.read(saleDraftProvider.notifier).validateForIssue()} / ${_shown()}');
    }
    _same([
      for (final p in [a, b, cc]) num.parse('${(await inventory.getProduct(p))['stock']}').round(),
    ], [
      5000 - wants.$1 - off[a]!.round(), 5000 - wants.$2 - off[b]!.round(), 5000 - wants.$3 - off[cc]!.round(), //
    ], 'stock');
    return null;
  });

  // ── a purchase: batch and expiry ──
  await _check('purchase: batch and expiry from GS1 reach the stock lot', () async {
    WidgetsBinding.instance.focusManager.primaryFocus?.unfocus();
    Navigator.of(_elements().firstWhere((e) => e.widget is SaleInvoicePage), rootNavigator: true)
        .popUntil((r) => r.isFirst);
    c.read(desktopSessionsProvider.notifier).open(DesktopSessionKind.purchase);
    router.go(RouteNames.purchasesAdd);
    await _pause(1500);
    await play('pos ]C1 100 2 $gs1');
    await _pause(300);
    await play('keys 2 4 $gs1\\r');
    await _pause(300);
    await play('com CNCB0 0 1 010628100000001417270630${'10'}CD-8\\r');
    await _until(() => c.read(purchaseDraftProvider).items.length == 2 &&
        c.read(purchaseDraftProvider).items.first.quantity == 3,
        () => '${[for (final i in c.read(purchaseDraftProvider).items) (i.lotNumber, i.expiryDate, i.quantity)]}');
    final n = c.read(purchaseDraftProvider.notifier);
    for (var i = 0; i < 2; i++) {
      n.updateItem(i, c.read(purchaseDraftProvider).items[i].copyWith(unitPrice: 1));
    }
    n
      ..setCurrency('SAR')
      ..setSupplier(PurchaseSupplier(id: supplier.id, name: 'مورد المعمل'))
      ..setPayMode(2);
    await _pause(300);
    await _press(AppLocalizations.t('purIssue'));
    var lots = const <Map<String, dynamic>>[];
    for (var i = 0; i < 100; i++) {
      await _pause(100);
      lots = [
        for (final l in await inventory.productLots(a))
          if ('${l['lot_number'] ?? ''}'.isNotEmpty) l,
      ];
      if (lots.length >= 2) break;
    }
    final got = {
      for (final l in lots)
        '${l['lot_number']}': '${'${l['expiry_date']}'.split('T').first} x${num.parse('${l['received']}').toInt()}',
    };
    if (got.isEmpty) {
      throw StateError('no lots: ${c.read(purchaseDraftProvider.notifier).validateForIssue()} / ${_shown()}');
    }
    _same(got['AB-7'], '2026-12-31 x3', 'lot AB-7 in $lots');
    _same(got['CD-8'], '2027-06-30 x1', 'lot CD-8 in $lots');
    return '$got';
  });

  // ── two returns at once ──
  await _check('two return sessions, scanned in turn, saved once each', () async {
    Navigator.of(_elements().firstWhere((e) => e.widget is PurchaseInvoicePage), rootNavigator: true)
        .popUntil((r) => r.isFirst);
    final sessions = c.read(desktopSessionsProvider.notifier);
    final number = '${(await c.read(salesApiProvider).getInvoice(invoice!))['invoice_number']}';
    Future<void> openReturn() async {
      sessions.open(DesktopSessionKind.saleReturn);
      router.go(RouteNames.returnsAdd);
      await _pause(1200);
      await play('keys 2 4 $number\\r');
      await _until(() => c.read(returnDraftProvider) != null, () => 'invoice $number not opened');
      await _pause(300);
    }
    double qty(String p) {
      final d = c.read(returnDraftProvider)!;
      final line = d.items.firstWhere((i) => '${i['product_id']}' == p);
      return d.qty['${line['id']}'] ?? 0;
    }
    await openReturn();
    final first = c.read(desktopSessionsProvider).activeId;
    await play('pos ]E0 80 10 $codeA');
    await _until(() => qty(a) == 10, () => 'first ${qty(a)}');
    await openReturn();
    final second = c.read(desktopSessionsProvider).activeId;
    _same(qty(a), 0.0, 'the second starts empty');
    await play('com CNCB0 80 7 $codeC\\r');
    await _until(() => qty(cc) == 7, () => 'second ${qty(cc)}');
    sessions.activate(first);
    await _pause(1200);
    _same((qty(a), qty(cc)), (10.0, 0.0), 'the first is as it was left');
    await play('keys 2 4 $codeA\\r');
    await _until(() => qty(a) == 11, () => 'first ${qty(a)}');
    final api = c.read(returnsApiProvider);
    Future<void> save(int count) async {
      await _press(AppLocalizations.t('retConfirm'));
      for (var i = 0; i < 100; i++) {
        await _pause(100);
        if ((await api.list(invoiceId: invoice)).length == count) break;
      }
      _same((await api.list(invoiceId: invoice)).length, count, 'returns saved');
      await _pause(800);
      final page = _elements().where((e) => e.widget is ReturnCreatePage);
      if (page.isNotEmpty) {
        Navigator.of(page.first, rootNavigator: true).popUntil((r) => r.isFirst);
      }
    }
    await save(1);
    sessions.activate(second);
    router.go(RouteNames.returnsAdd);
    await _pause(1500);
    _same(qty(cc), 7.0, 'the second is as it was left');
    await save(2);
    _same([
      for (final p in [a, cc]) num.parse('${(await inventory.getProduct(p))['stock']}').round(),
    ], [5000 - wants.$1 - off[a]!.round() + 4 + 11, 5000 - wants.$3 - off[cc]!.round() + 7], 'stock');
    return null;
  });

  // ── batches: sold and returned by their labels, sessions side by side ──
  await _check('batches: two sales and a return, each from its own batch', () async {
    final sessions = c.read(desktopSessionsProvider.notifier);
    final api = c.read(salesApiProvider);
    const cd = '010628100000001417270630${'10'}CD-8';
    Future<String> lots() async => ([
      for (final l in await inventory.productLots(a))
        if ('${l['lot_number'] ?? ''}'.isNotEmpty)
          '${l['lot_number']}=${num.parse('${l['remaining']}').toInt()}',
    ]..sort()).join(' ');
    Future<int> stock() async => num.parse('${(await inventory.getProduct(a))['stock']}').round();
    void top(Type page) {
      final on = _elements().where((e) => e.widget.runtimeType == page);
      if (on.isNotEmpty) Navigator.of(on.first, rootNavigator: true).popUntil((r) => r.isFirst);
    }
    top(ReturnCreatePage);
    final before = await stock();
    _same(await lots(), 'AB-7=3 CD-8=1', 'before');
    Future<String> openSale() async {
      sessions.open(DesktopSessionKind.sale);
      router.go('/type');
      await _pause(400);
      router.go(RouteNames.salesAdd);
      await _pause(1200);
      return c.read(desktopSessionsProvider).activeId;
    }
    Future<String> issue() async {
      final known = {for (final i in await api.saleInvoices()) '${(i as Map)['id']}'};
      c.read(saleDraftProvider.notifier)
        ..setCurrency('SAR')
        ..setCustomer(SaleCustomer(id: customer.id, name: 'عميل المعمل'))
        ..setPayMode(2);
      await _pause(300);
      await _press(AppLocalizations.t('saleIssue'));
      for (var i = 0; i < 100; i++) {
        await _pause(100);
        for (final n in await api.saleInvoices()) {
          final id = '${(n as Map)['id']}';
          if (known.contains(id)) continue;
          await _pause(600);
          top(SaleInvoicePage);
          return id;
        }
      }
      throw StateError('not saved: ${c.read(saleDraftProvider.notifier).validateForIssue()} / ${_shown()}');
    }
    final one = await openSale();
    await play('pos ]C1 100 1 $cd');
    await play('keys 2 4 $gs1\\r');
    await _until(() => sold()[a] == 2, () => 'first sale ${sold()}');
    await openSale();
    await play('com CNCB0 100 1 $gs1\\r');
    await _until(() => sold()[a] == 1, () => 'second sale ${sold()}');
    await issue();
    _same(await lots(), 'AB-7=2 CD-8=1', 'after the second sale');
    sessions.activate(one);
    router.go('/type');
    await _pause(400);
    router.go(RouteNames.salesAdd);
    await _pause(1200);
    _same(sold()[a], 2.0, 'the first sale is as it was left');
    final sale = await issue();
    _same(await lots(), 'AB-7=1 CD-8=0', 'after both sales');
    _same(await stock(), before - 3, 'stock');
    sessions.open(DesktopSessionKind.saleReturn);
    router.go('/type');
    await _pause(400);
    router.go(RouteNames.returnsAdd);
    await _pause(1200);
    await play('keys 2 4 ${(await api.getInvoice(sale))['invoice_number']}\\r');
    await _until(() => c.read(returnDraftProvider) != null, () => 'invoice not opened');
    await _pause(300);
    await play('pos ]C1 100 1 $gs1');
    await _until(() => c.read(returnDraftProvider)!.qty.values.any((q) => q == 1), () => 'nothing ticked');
    await _press(AppLocalizations.t('retConfirm'));
    final returns = c.read(returnsApiProvider);
    for (var i = 0; i < 100 && (await returns.list(invoiceId: sale)).isEmpty; i++) {
      await _pause(100);
    }
    _same(await lots(), 'AB-7=2 CD-8=0', 'the returned piece is back in its batch');
    _same(await stock(), before - 2, 'stock');
    return lots();
  });
}
