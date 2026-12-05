import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/update/app_update_service.dart';
import 'package:fyona_flutter/core/update/pre_migration_copy.dart';
import 'package:fyona_flutter/core/update/update_gate.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> reply({Map? update, Map? whatsNew}) => {
      'success': true,
      'data': {'update': update, 'whats_new': whatsNew},
    };

const _rel = {'id': 'r1', 'version': '1.4.134', 'build': 6200, 'kind': 'optional', 'notes_ar': ['أسرع'], 'notes_en': ['Faster']};

class _Host extends ConsumerWidget {
  const _Host(this.appBuild, this.probe);
  final int appBuild;
  final RouteProbe probe;
  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
        body: Center(
          child: ElevatedButton(
            key: const Key('go'),
            onPressed: () => runUpdateGate(context, ref, buildOverride: appBuild, platformOverride: 'android', probe: probe),
            child: const Text('go'),
          ),
        ),
      );
}

Future<void> pump(WidgetTester t, UpdateFetcher fetch, int build,
    {RouteProbe? probe}) async {
  await t.pumpWidget(ProviderScope(
    overrides: [appUpdateServiceProvider.overrideWithValue(AppUpdateService(fetch: fetch))],
    child: MaterialApp(
      locale: const Locale('ar'),
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: _Host(build, probe ?? (_, _) async => UpdateRoute.store),
    ),
  ));
  await t.tap(find.byKey(const Key('go')));
  await t.pump();
  await t.pump(const Duration(seconds: 1));
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    resetUpdateGateForTest();
  });

  testWidgets('offline / server error: nothing shown, nothing blocked', (t) async {
    await pump(t, (_, _, _) async => throw const SocketException('offline'), 6193);
    expect(find.byKey(const Key('update-forced')), findsNothing);
    expect(find.byKey(const Key('update-optional')), findsNothing);
    expect(find.byKey(const Key('go')).hitTestable(), findsOneWidget);
  });

  testWidgets("what's new: once per version, not on a fresh install", (t) async {
    final notes = {'version': '1.4.134', 'build': 6200, 'notes_ar': ['فواتير أسرع', 'إصلاح المزامنة'], 'notes_en': []};
    await pump(t, (_, _, _) async => reply(whatsNew: notes), 6193); // fresh install
    expect(find.byKey(const Key('whats-new')), findsNothing);
    resetUpdateGateForTest();
    // the update arrives, first launch offline: kept for later
    await pump(t, (_, _, _) async => throw const SocketException('x'), 6200);
    expect(find.byKey(const Key('whats-new')), findsNothing);
    resetUpdateGateForTest();
    await pump(t, (_, _, _) async => reply(whatsNew: notes), 6200);
    expect(find.byKey(const Key('whats-new')), findsOneWidget);
    expect(find.text('إصلاح المزامنة'), findsOneWidget);
    await t.tap(find.byKey(const Key('whats-new-ok')));
    await t.pumpAndSettle(const Duration(seconds: 1));
    resetUpdateGateForTest();
    await pump(t, (_, _, _) async => reply(whatsNew: notes), 6200);
    expect(find.byKey(const Key('whats-new')), findsNothing);
  });

  testWidgets('optional: «لاحقاً» closes and is not asked again today', (t) async {
    await pump(t, (_, _, _) async => reply(update: _rel), 6193);
    expect(find.byKey(const Key('update-optional')), findsOneWidget);
    await t.tap(find.byKey(const Key('update-later')));
    await t.pumpAndSettle(const Duration(seconds: 1));
    expect(find.byKey(const Key('update-optional')), findsNothing);
    resetUpdateGateForTest();
    await pump(t, (_, _, _) async => reply(update: _rel), 6193);
    expect(find.byKey(const Key('update-optional')), findsNothing);
  });

  testWidgets('forced: no «later», back does not close it', (t) async {
    await pump(t, (_, _, _) async => reply(update: {..._rel, 'kind': 'forced'}), 6193);
    expect(find.byKey(const Key('update-forced')), findsOneWidget);
    expect(find.byKey(const Key('update-later')), findsNothing);
    await t.binding.handlePopRoute();
    await t.pump(const Duration(seconds: 1)); // the burgundy waves keep moving
    expect(find.byKey(const Key('update-forced')), findsOneWidget);
  });

  testWidgets('forced but this install has no way to update: never blocked', (t) async {
    await pump(t, (_, _, _) async => reply(update: {..._rel, 'kind': 'forced'}), 6193, probe: (_, _) async => null);
    expect(find.byKey(const Key('update-forced')), findsNothing);
  });

  test('iOS release without a store link still has a route (App Store fallback)', () async {
    final u = AppUpdateInfo.fromJson({..._rel, 'kind': 'forced', 'store_url': null})!;
    expect(await probeRoute('ios', u), UpdateRoute.store);
    expect(kIosAppStoreUrl, 'https://apps.apple.com/app/id6839845206');
  });

  test('a forced release is never snoozed', () async {
    final svc = AppUpdateService(fetch: (_, _, _) async => reply());
    final u = AppUpdateInfo.fromJson({..._rel, 'kind': 'forced'})!;
    await svc.snooze(u);
    expect(await svc.snoozed(u), isFalse);
  });

  testWidgets('returning to the app checks again, at most every 30 minutes', (t) async {
    PackageInfo.setMockInitialValues(appName: 'FYONA ERP', packageName: 'com.fyona.erp',
        version: '1.4.133', buildNumber: '6193', buildSignature: '');
    var calls = 0;
    var clock = DateTime(2026, 12, 5, 10);
    await t.pumpWidget(ProviderScope(
      overrides: [appUpdateServiceProvider.overrideWithValue(AppUpdateService(fetch: (_, _, _) async {
        calls++;
        return reply();
      }))],
      child: MaterialApp(
        home: Consumer(builder: (context, ref, _) => Column(children: [
          ElevatedButton(key: const Key('start'), onPressed: () => runUpdateGate(context, ref,
              buildOverride: 6193, platformOverride: 'ios', now: clock), child: const Text('s')),
          ElevatedButton(key: const Key('resume'), onPressed: () => runUpdateGate(context, ref,
              platformOverride: 'ios', resume: true, now: clock), child: const Text('r')),
        ])),
      ),
    ));
    Future<void> tap(String k) async {
      await t.tap(find.byKey(Key(k)));
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
    }
    await tap('start');
    expect(calls, 1);
    clock = clock.add(const Duration(minutes: 10));
    await tap('resume');
    expect(calls, 1); // throttled
    clock = clock.add(const Duration(minutes: 25));
    await tap('resume');
    expect(calls, 2);
  });


  test('Windows package: size and SHA-256 must match', () async {
    final dir = await Directory.systemTemp.createTemp('fy-upd');
    final f = File('${dir.path}/p.exe')..writeAsBytesSync(utf8.encode('MZ-fyona'));
    final good = sha256.convert(utf8.encode('MZ-fyona')).toString();
    expect(await AppUpdateService.verifyPackage(f, sha256Hex: good, size: 8), isTrue);
    expect(await AppUpdateService.verifyPackage(f, sha256Hex: good, size: 9), isFalse);
    expect(await AppUpdateService.verifyPackage(f, sha256Hex: 'ab' * 32, size: 8), isFalse);
    await dir.delete(recursive: true);
  });

  test('a database is copied (encrypted bytes as-is) before a schema upgrade, once', () async {
    final dir = await Directory.systemTemp.createTemp('fy-mig');
    final db = '${dir.path}/w.sqlite';
    File(db).writeAsStringSync('v18-bytes');
    File('$db-wal').writeAsStringSync('wal');
    expect(await PreMigrationCopy.beforeOpen(db, 19), isTrue); // unknown → copy
    expect(File(PreMigrationCopy.copyOf(db)).readAsStringSync(), 'v18-bytes');
    expect(File('${PreMigrationCopy.copyOf(db)}-wal').existsSync(), isTrue);
    await PreMigrationCopy.afterOpen(db, 19);
    expect(await PreMigrationCopy.beforeOpen(db, 19), isFalse); // same schema: no copy
    expect(await PreMigrationCopy.beforeOpen(db, 20), isTrue); // next upgrade
    await PreMigrationCopy.discard(db); // account reset
    expect(File(PreMigrationCopy.copyOf(db)).existsSync(), isFalse);
    expect(File(db).readAsStringSync(), 'v18-bytes'); // live data untouched
    expect(await PreMigrationCopy.beforeOpen('${dir.path}/none.sqlite', 19), isFalse);
    await dir.delete(recursive: true);
  });
}
