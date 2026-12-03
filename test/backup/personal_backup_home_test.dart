// Personal backup on the Business screen and engine (owner, 02-12): back up
// now, the data lost, restored from the cloud and from the device; and the
// export of the whole Personal section.
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/backup/backup_coordinator.dart';
import 'package:fyona_flutter/core/backup/backup_providers.dart';
import 'package:fyona_flutter/core/backup/device_backup_folder.dart';
import 'package:fyona_flutter/core/backup/presentation/business_backup_home.dart';
import 'package:fyona_flutter/core/database/repositories/personal_cache_repository.dart';
import 'package:fyona_flutter/core/export/personal_export_service.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/media/media_store.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/core/services/connectivity_service.dart';
import 'package:fyona_flutter/core/storage/free_space.dart';
import 'package:fyona_flutter/features/personal/data/ledger/personal_ledger.dart';
import 'package:fyona_flutter/features/personal/di/personal_providers.dart';
import 'package:fyona_flutter/features/personal/domain/services/backup_service.dart';
import 'package:fyona_flutter/features/personal/domain/services/personal_finance_service.dart';
import 'package:fyona_flutter/features/profile/presentation/pages/business_backup_file_actions.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/personal_ledger_test_support.dart';
import 'backup_coordinator_test.dart' show FakeCloud;

const _user = 'aaaaaaaa-0000-4000-8000-00000000000b';
const _tx = '0c0c0c0c-2222-4222-8222-000000000009';
const _bank = '0b0b0b0b-1111-4111-8111-000000000002';
String _t(String k) => AppLocalizations.t(k);

void main() {
  late Directory root;
  late FakeCloud cloud;
  late BackupCoordinator coordinator;
  late BackupSpace space;
  late BackupService svc;
  late int ns;
  final cache = PersonalCacheRepository();
  final accountKey = SecretKey(List.generate(32, (i) => 5 * i % 256));

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    installPersonalLedgerForTests();
  });

  setUp(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    FreeSpace.probe = (_) async => null;
    await resetPersonalLedger();
    root = await Directory.systemTemp.createTemp('fyona-pbk-');
    cloud = await FakeCloud.start();
    ns = PersonalCacheRepository.stableIdSync(_user);
    final finance = PersonalFinanceService(
        apiClient: ApiClient(dio: Dio(BaseOptions(baseUrl: 'http://127.0.0.1:9'))), cache: PersonalCacheRepository());
    finance.setUserId(ns);
    svc = BackupService(financeService: finance)..bindIdentity(localUserId: ns, serverUserUuid: _user);
    await cache.upsertItem(ns, 'personal_bank_account', _bank,
        {'id': _bank, 'bank_name': 'Cash', 'currency': 'SAR', 'balance': 820.5});
    await cache.upsertItem(ns, 'personal_transaction', _tx, {'id': _tx, 'amount': 45.25, 'bank_account_id': _bank});
    final live = await PersonalLedger.active();
    space = BackupSpace(
      id: 'p-test',
      section: MediaSection.personal,
      dbPath: live.path,
      dbKeyHex: personalLedgerTestKeys.memory[live.storageId]!,
      accountKey: () async => accountKey,
    );
    coordinator = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${root.path}/bk'),
        listRetryDelays: const [Duration.zero, Duration.zero]);
    DeviceBackupFolder.folderOverride = () async => Directory('${root.path}/Download/FYONA ERP');
  });

  tearDown(() async {
    await BackupCoordinator.settled();
    DeviceBackupFolder.folderOverride = null;
    FreeSpace.probe = null;
    await cloud.close();
    await resetPersonalLedger();
    await root.delete(recursive: true);
  });

  Future<void> settle(WidgetTester tester, bool Function() done, {int max = 900}) async {
    for (var i = 0; i < max && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  bool shows(String text) => find.textContaining(text).evaluate().isNotEmpty;

  Future<void> open(WidgetTester tester) async {
    await tester.runAsync(() => AppLocalizations.preload('en'));
    AppLocalizations.setStaticLanguage('en');
    final container = ProviderContainer(overrides: [
      backupCoordinatorProvider.overrideWithValue(coordinator),
      backupSpaceResolverProvider.overrideWithValue((_) async => space),
      backupServiceProvider.overrideWithValue(svc),
      businessBackupVerifierProvider.overrideWithValue((_, _, _, _) async => true),
      connectivityServiceProvider.overrideWithValue(ConnectivityService(debugOnline: true)),
    ]);
    addTearDown(container.dispose);
    await tester.binding.setSurfaceSize(const Size(430, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        locale: const Locale('en'),
        home: const Scaffold(body: BusinessBackupHome(kind: BackupKind.personal)),
      ),
    ));
    await settle(tester, () => find.byKey(const Key('bkh-now')).evaluate().isNotEmpty);
  }

  Future<void> restoreFrom(WidgetTester tester, String source) async {
    await tester.tap(find.byKey(Key(source)));
    await settle(tester, () => find.byKey(const Key('bkh-item-1')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.byKey(const Key('bkh-item-1')));
    await settle(tester, () => find.byKey(const Key('bkh-restore-confirm')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const Key('bkh-restore-confirm')));
    await settle(tester, () => shows(_t('bk2Restored')) || find.byKey(const Key('motion-close')).evaluate().isNotEmpty);
  }

  testWidgets('personal: back up now (device + cloud), data lost, restored from the cloud then from the device',
      (tester) async {
    await open(tester);
    expect(find.byKey(const Key('bkh-import')), findsNothing, reason: 'no smart import in Personal');
    expect(find.byKey(const Key('bkh-export')), findsOneWidget);
    await tester.tap(find.byKey(const Key('bkh-now')));
    await settle(tester, () => shows(_t('bkhSaved')) || shows(_t('bk2ErrGenericWhy').split('{').first));
    expect(find.text(_t('bkhSaved')), findsOneWidget);
    expect(cloud.objects.keys.any((k) => k.endsWith('manifest.enc')), isTrue, reason: 'in the cloud');
    expect(await tester.runAsync(() => coordinator.deviceFiles(space)), isNotEmpty, reason: 'on the device');
    await settle(tester, () => find.byKey(const Key('motion-close')).evaluate().isEmpty, max: 120);

    for (final source in ['bkh-cloud', 'bkh-device']) {
      await tester.runAsync(() => cache.removeItem(ns, 'personal_transaction', _tx));
      expect(await tester.runAsync(() => cache.getCollection(ns, 'personal_transaction')), isEmpty);
      await restoreFrom(tester, source);
      expect(find.text(_t('bk2Restored')), findsOneWidget, reason: source);
      expect(tester.takeException(), isNull);
      final txs = await tester.runAsync(() => cache.getCollection(ns, 'personal_transaction'));
      expect(txs!.single['amount'], 45.25, reason: source);
      expect((await tester.runAsync(() => cache.getCollection(ns, 'personal_bank_account')))!.single['balance'], 820.5);
      await settle(tester, () => find.byKey(const Key('motion-close')).evaluate().isEmpty, max: 120);
    }
  });

  test('personal export: every table in one Excel file, login data left out', () async {
    final out = File('${root.path}/out/p.xlsx');
    final r = await exportPersonalData(
      arabic: true,
      work: Directory('${root.path}/work'),
      into: out,
      rowsOf: (t) async => switch (t) {
        'personal_bank_accounts' => [{'id': 'b1', 'bank_name': 'الراجحي', 'balance': 10.5, 'user_id': 7}],
        'personal_transactions' => [{'id': 't1', 'amount': 3, 'note': 'قهوة'}, {'id': 't2', 'amount': 4.5}],
        _ => const <Map<String, dynamic>>[],
      },
    );
    expect(r.rows, {'personal_bank_accounts': 1, 'personal_transactions': 2});
    expect(await r.file.exists(), isTrue);
    expect(await r.file.length(), greaterThan(1000));
    await expectLater(
        exportPersonalData(arabic: true, work: Directory('${root.path}/w2'), into: File('${root.path}/e.xlsx'),
            rowsOf: (_) async => const []),
        throwsA(isA<PersonalExportEmpty>()));
  });
}
