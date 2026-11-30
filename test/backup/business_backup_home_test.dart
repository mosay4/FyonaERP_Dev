// The Business backup screen on the real paths (owner, 29-11): on the phone
// a manual backup stopped at 14 % and the restores failed with
// "Cannot use ref after the widget was disposed" — the screen was rebuilt
// (token refresh, branch list update) while the work was running. These
// tests drive the screen itself: the work goes on while the screen is
// thrown away, the branch epoch moves, the scope is rebuilt and the
// account object renewed; a real branch switch still stops a restore, with
// its own message; a busy FYONA SERVER never reads as «no copies».
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/backup/backup_coordinator.dart';
import 'package:fyona_flutter/core/backup/backup_providers.dart';
import 'package:fyona_flutter/core/backup/device_backup_folder.dart';
import 'package:fyona_flutter/core/backup/presentation/business_backup_home.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/media/media_store.dart';
import 'package:fyona_flutter/core/services/connectivity_service.dart';
import 'package:fyona_flutter/shared/widgets/connectivity_widgets.dart';
import 'package:fyona_flutter/core/storage/free_space.dart';
import 'package:fyona_flutter/features/branches/data/branch_epoch.dart';
import 'package:fyona_flutter/features/branches/data/branch_scope.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_party.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/profile/presentation/pages/business_backup_file_actions.dart';
import 'package:fyona_flutter/shared/models/user_model.dart';
import 'package:fyona_flutter/shared/providers/current_user_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../support/directory_test_keys.dart';
import 'backup_coordinator_test.dart' show FakeCloud;

String _id() => const Uuid().v4();
String _t(String k) => AppLocalizations.t(k);

/// The screen, or nothing once [shown] is false (the screen thrown away
/// while its work runs).
final _shown = StateProvider<bool>((_) => true);

/// Moves on every "token refresh": the scope and the user are rebuilt.
final _refresh = StateProvider<int>((_) => 0);

void main() {
  if (!DirectoryPilotBuild.signupEnabled) return;
  sqfliteFfiInit();
  late Directory root;
  late FakeCloud cloud;
  late DirectoryPilotStore store;
  late FixtureDirectoryKeys keys;
  late DirectoryWorkspace workspace;
  late DirectoryAccess a, b;
  late BackupSpace space;
  late BackupCoordinator coordinator;
  final accountKey = SecretKey(List.generate(32, (i) => 7 * i % 256));
  final owner = _id();

  // As on the phone: the branch scope carries this device's writer session
  // (the cash relay), and the live ledger checks it. The first tests here
  // used a scope without one and never saw the restore being refused.
  final session = _id();
  DirectoryAccess branch(String id) => DirectoryAccess(workspace: workspace, branchId: id,
      readable: DirectoryPartyKind.values.toSet(), writable: DirectoryPartyKind.values.toSet(), financialCutover: true,
      writerSession: session);
  final entitlement = {
    'status': 'active', 'business_setup_completed': true,
    'sections': {'business': {'active': true, 'end_date': DateTime.now().add(const Duration(days: 1)).toIso8601String()}},
  };

  setUp(() async {
    // Widget tests answer every HTTP request with 400; the local stand-in
    // for the cloud is a real server on this machine.
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    FreeSpace.probe = (_) async => null;
    root = await Directory.systemTemp.createTemp('fyona-bkhome-');
    cloud = await FakeCloud.start();
    workspace = DirectoryWorkspace(server: DirectoryPilotBuild.baseUrl, accountId: owner, organizationId: _id());
    a = branch(_id());
    b = branch(_id());
    keys = FixtureDirectoryKeys();
    store = DirectoryPilotStore(root: () async => root, keys: keys, writerSession: (_) async => session);
    for (final (s, name) in [(a, 'أ'), (b, 'ب')]) {
      await store.remember(s, entitlement);
      final g = BusinessLedgerAccess(s, BusinessLedgerAction.values.toSet());
      await store.withLedger(g, () => s, (l) => l.createAccount(g, commandId: _id(),
          bankName: 'Cash', accountName: 'Till $name', accountNumber: '1', currency: 'SAR', openingMinor: 150000));
      await store.add(s, DirectoryPartyKind.customer, name: 'عميل $name');
    }
    space = BackupSpace(
      id: 'b-test',
      section: MediaSection.business,
      dbPath: DirectoryDatabase.filePath(root, workspace),
      dbKeyHex: keys.memory[workspace.storageId]!,
      accountKey: () async => accountKey,
    );
    coordinator = BackupCoordinator(remoteFor: (_) => cloud, root: () async => Directory('${root.path}/bk'),
        listRetryDelays: const [Duration.zero, Duration.zero]);
    DeviceBackupFolder.folderOverride = () async => Directory('${root.path}/Download/FYONA ERP');
    await BranchScope.save(
        token: 'test', branchId: a.branchId, branchName: 'أ', allMode: false, organizationId: workspace.organizationId);
  });

  tearDown(() async {
    await BackupCoordinator.settled();
    await BranchScope.clear(); // a test may leave another branch or «All branches» open
    DeviceBackupFolder.folderOverride = null;
    FreeSpace.probe = null;
    await store.close();
    await cloud.close();
    await root.delete(recursive: true);
  });

  /// Real work (files, SQLCipher, the local cloud) runs outside the fake
  /// clock; the frames go on meanwhile.
  Future<void> settle(WidgetTester tester, bool Function() done, {int max = 900}) async {
    for (var i = 0; i < max && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  Future<ProviderContainer> open(WidgetTester tester, {bool online = true}) async {
    await tester.runAsync(() => AppLocalizations.preload('en'));
    AppLocalizations.setStaticLanguage('en');
    final container = ProviderContainer(overrides: [
      backupCoordinatorProvider.overrideWithValue(coordinator),
      backupSpaceResolverProvider.overrideWithValue((_) async => space),
      directoryPilotStoreProvider.overrideWithValue(store),
      // A token refresh rebuilds the scope and the user (same values).
      businessLocalLedgerScopeProvider.overrideWith((ref) {
        ref.watch(_refresh);
        ref.watch(branchEpochProvider);
        return branch(a.branchId);
      }),
      currentUserProvider.overrideWith((ref) {
        ref.watch(_refresh);
        return UserModel(id: owner, organizationId: workspace.organizationId, role: 'owner', status: 'active');
      }),
      businessBackupVerifierProvider.overrideWithValue((_, _, _, _) async => true),
      connectivityServiceProvider.overrideWithValue(ConnectivityService(debugOnline: online)),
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
        home: Scaffold(
          body: Consumer(
            builder: (_, ref, _) => ref.watch(_shown) ? const BusinessBackupHome() : const Text('screen gone'),
          ),
        ),
      ),
    ));
    await settle(tester, () => find.byKey(const Key('bkh-now')).evaluate().isNotEmpty);
    return container;
  }

  bool shows(String text) => find.textContaining(text).evaluate().isNotEmpty;

  /// The screen thrown away, the branch epoch moved, the token renewed.
  void shake(ProviderContainer c, {bool drop = true}) {
    if (drop) c.read(_shown.notifier).state = false;
    c.read(branchEpochProvider.notifier).state++;
    c.read(_refresh.notifier).state++;
  }

  testWidgets('back up now: the screen rebuilt and thrown away mid-way, the backup still completes (no «ref» error)',
      (tester) async {
    final c = await open(tester);
    await tester.tap(find.byKey(const Key('bkh-now')));
    await tester.pump();
    shake(c, drop: false);
    await tester.pump();
    shake(c);
    await settle(tester, () => shows(_t('bkhSaved')) || shows('Bad state') || shows(_t('bk2ErrGenericWhy').split('{').first));
    expect(find.textContaining('Bad state'), findsNothing);
    expect(find.text(_t('bkhSaved')), findsOneWidget);
    expect(tester.takeException(), isNull);
    final st = await tester.runAsync(() => coordinator.status(space.id));
    expect(st!.lastError, isNull);
    expect(st.lastOkAt, isNotNull);
    expect(cloud.objects.keys.any((k) => k.endsWith('manifest.enc')), isTrue, reason: 'on FYONA SERVER');
    final files = await tester.runAsync(() => coordinator.deviceFiles(space));
    expect(files, isNotEmpty, reason: 'on the device');
    await settle(tester, () => false, max: 80); // the motion closes
  });

  testWidgets('restore from the device after a reset: every branch back, while the screen is rebuilt mid-way',
      (tester) async {
    final c = await open(tester);
    await tester.runAsync(() async {
      await coordinator.ensureEnabled(space);
      expect((await coordinator.runNow(space, force: true)).lastError, isNull);
      expect(await coordinator.saveToDevice(space), isNotNull);
      await store.withSync(a, (db) => db.syncWipe());
    });
    expect(await tester.runAsync(() => store.search(a, DirectoryPartyKind.customer, '')), isEmpty);
    await tester.tap(find.byKey(const Key('bkh-device')));
    await settle(tester, () => find.byKey(const Key('bkh-item-1')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 600)); // the sheet slides in
    await tester.tap(find.byKey(const Key('bkh-item-1')));
    await settle(tester, () => find.byKey(const Key('bkh-restore-confirm')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const Key('bkh-restore-confirm')));
    await tester.pump();
    shake(c, drop: false);
    await tester.pump(const Duration(milliseconds: 100));
    shake(c);
    await settle(tester, () => shows(_t('bk2Restored')) || shows('Bad state') || shows('Cannot'));
    expect(find.textContaining('Bad state'), findsNothing);
    expect(find.text(_t('bk2Restored')), findsOneWidget);
    expect(tester.takeException(), isNull);
    for (final (s, name) in [(a, 'أ'), (b, 'ب')]) {
      final back = await tester.runAsync(() => store.search(s, DirectoryPartyKind.customer, ''));
      expect(back!.map((p) => p.name), ['عميل $name'], reason: 'branch $name');
    }
    await settle(tester, () => false, max: 80);
  });

  testWidgets('restore from FYONA SERVER after a reset: listed, restored through the screen while it is rebuilt mid-way',
      (tester) async {
    final c = await open(tester);
    await tester.runAsync(() async {
      await coordinator.ensureEnabled(space);
      expect((await coordinator.runNow(space, force: true)).lastError, isNull);
      await coordinator.uploadMedia(space);
      await store.withSync(a, (db) => db.syncWipe());
    });
    expect(await tester.runAsync(() => store.search(a, DirectoryPartyKind.customer, '')), isEmpty);
    await tester.tap(find.byKey(const Key('bkh-cloud')));
    await settle(tester, () => find.byKey(const Key('bkh-item-1')).evaluate().isNotEmpty);
    expect(find.text(_t('bkhNoCloud')), findsNothing, reason: 'the copy made before the reset is listed');
    await tester.pump(const Duration(milliseconds: 600)); // the sheet slides in
    await tester.tap(find.byKey(const Key('bkh-item-1')));
    await settle(tester, () => find.byKey(const Key('bkh-restore-confirm')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const Key('bkh-restore-confirm')));
    await tester.pump();
    shake(c, drop: false);
    await tester.pump(const Duration(milliseconds: 100));
    shake(c);
    await settle(tester, () => shows(_t('bk2Restored')) || shows('Bad state') || shows('Cannot'));
    expect(find.textContaining('Bad state'), findsNothing);
    expect(find.text(_t('bk2Restored')), findsOneWidget);
    expect(tester.takeException(), isNull);
    for (final (s, name) in [(a, 'أ'), (b, 'ب')]) {
      final back = await tester.runAsync(() => store.search(s, DirectoryPartyKind.customer, ''));
      expect(back!.map((p) => p.name), ['عميل $name'], reason: 'branch $name');
    }
    await settle(tester, () => false, max: 80);
  });

  testWidgets('restore from FYONA SERVER and from the device over branches that already have records: never refused, the missing only, nothing doubled',
      (tester) async {
    await open(tester);
    Future<int> till(DirectoryAccess s, String bank) async {
      final g = BusinessLedgerAccess(s, BusinessLedgerAction.values.toSet());
      final rows = await store.withLedger(g, () => s, (l) => l.accounts(g));
      return rows.firstWhere((r) => r['bank_name'] == bank)['balance_minor'] as int;
    }

    Future<List<String>> customers(DirectoryAccess s) async =>
        [for (final p in await store.search(s, DirectoryPartyKind.customer, '')) p.name]..sort();
    Future<void> restoreFrom(String source) async {
      await tester.tap(find.byKey(Key(source)));
      await settle(tester, () => find.byKey(const Key('bkh-item-1')).evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(find.byKey(const Key('bkh-item-1')));
      await settle(tester, () => find.byKey(const Key('bkh-restore-confirm')).evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(const Key('bkh-restore-confirm')));
      await settle(tester, () => find.byKey(const Key('motion-close')).evaluate().isNotEmpty);
    }

    await tester.runAsync(() async {
      await coordinator.ensureEnabled(space);
      expect((await coordinator.runNow(space, force: true)).lastError, isNull);
      await coordinator.uploadMedia(space);
      expect(await coordinator.saveToDevice(space), isNotNull);
      // No reset: both branches still hold their records, one has a newer one.
      await store.add(b, DirectoryPartyKind.customer, name: 'عميل جديد');
    });

    // 1) From FYONA SERVER over the same records (it used to say «only into
    //    an empty branch»): accepted, nothing added, no balance moved.
    await restoreFrom('bkh-cloud');
    expect(shows(_t('bk2Err_not_empty')), isFalse);
    expect(shows(_t('bk2AlreadyRestored')), isTrue);
    expect(tester.takeException(), isNull);
    expect(await tester.runAsync(() => customers(a)), ['عميل أ']);
    expect(await tester.runAsync(() => customers(b)), ['عميل ب', 'عميل جديد']..sort());
    expect(await tester.runAsync(() => till(a, 'Cash')), 150000);
    expect(await tester.runAsync(() => till(b, 'Cash')), 150000);
    await settle(tester, () => find.byKey(const Key('motion-close')).evaluate().isEmpty);

    // 2) After a reset the open branch got new records of its own; the
    //    other is empty. From the device: the open branch gets what it
    //    lacks beside its own records, the empty one comes back whole.
    await tester.runAsync(() async {
      await store.withSync(a, (db) => db.syncWipe());
      final g = BusinessLedgerAccess(a, BusinessLedgerAction.values.toSet());
      await store.withLedger(g, () => a, (l) => l.createAccount(g, commandId: _id(),
          bankName: 'Bank X', accountName: 'New', accountNumber: '2', currency: 'SAR', openingMinor: 50000));
      await store.add(a, DirectoryPartyKind.customer, name: 'نورة');
    });
    await restoreFrom('bkh-device');
    expect(shows(_t('bk2Err_not_empty')), isFalse);
    expect(find.text(_t('bk2Restored')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await settle(tester, () => find.byKey(const Key('motion-close')).evaluate().isEmpty);

    // 3) The same again, from FYONA SERVER and from the device: nothing
    //    is added a second time and no balance is doubled.
    for (final source in ['', 'bkh-cloud', 'bkh-device']) {
      if (source.isNotEmpty) {
        await restoreFrom(source);
        expect(shows(_t('bk2AlreadyRestored')), isTrue, reason: source);
        await settle(tester, () => find.byKey(const Key('motion-close')).evaluate().isEmpty);
      }
      expect(await tester.runAsync(() => customers(a)), ['عميل أ', 'نورة']..sort(), reason: source);
      expect(await tester.runAsync(() => customers(b)), ['عميل ب'], reason: source);
      expect(await tester.runAsync(() => till(a, 'Cash')), 150000, reason: source);
      expect(await tester.runAsync(() => till(a, 'Bank X')), 50000, reason: source);
      expect(await tester.runAsync(() => till(b, 'Cash')), 150000, reason: source);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('the whole account comes back whatever branch is open: a branch switch (or «All branches») mid-way does not stop it',
      (tester) async {
    final c = await open(tester);
    await tester.runAsync(() async {
      await coordinator.ensureEnabled(space);
      await coordinator.runNow(space, force: true);
      await coordinator.saveToDevice(space);
      await store.withSync(a, (db) => db.syncWipe());
      await store.withSync(b, (db) => db.syncWipe());
    });
    await tester.tap(find.byKey(const Key('bkh-device')));
    await settle(tester, () => find.byKey(const Key('bkh-item-1')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 600)); // the sheet slides in
    await tester.tap(find.byKey(const Key('bkh-item-1')));
    await settle(tester, () => find.byKey(const Key('bkh-restore-confirm')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const Key('bkh-restore-confirm')));
    await tester.pump();
    // The other branch is opened meanwhile (by the user or by the app), then
    // «All branches»: the restore is for the whole account and goes on.
    await tester.runAsync(() => BranchScope.save(
        token: 'test', branchId: b.branchId, branchName: 'ب', allMode: false, organizationId: workspace.organizationId));
    c.read(branchEpochProvider.notifier).state++;
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(() => BranchScope.save(
        token: 'test', branchId: null, branchName: null, allMode: true, organizationId: workspace.organizationId));
    c.read(branchEpochProvider.notifier).state++;
    await settle(tester, () => shows(_t('bk2Restored')) || shows(_t('bk2Denied_branch_changed')) || shows('Bad state'));
    expect(find.text(_t('bk2Restored')), findsOneWidget);
    expect(find.text(_t('bk2Denied_branch_changed')), findsNothing);
    for (final (s, name) in [(a, 'أ'), (b, 'ب')]) {
      final back = await tester.runAsync(() => store.search(s, DirectoryPartyKind.customer, ''));
      expect(back!.map((p) => p.name), ['عميل $name'], reason: 'branch $name');
    }
    await settle(tester, () => false, max: 80);
  });

  testWidgets('another business account opened during a restore stops it with its own reason, nothing written',
      (tester) async {
    final c = await open(tester);
    await tester.runAsync(() async {
      await coordinator.ensureEnabled(space);
      await coordinator.runNow(space, force: true);
      await coordinator.saveToDevice(space);
      await store.withSync(a, (db) => db.syncWipe());
    });
    await tester.tap(find.byKey(const Key('bkh-device')));
    await settle(tester, () => find.byKey(const Key('bkh-item-1')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.byKey(const Key('bkh-item-1')));
    await settle(tester, () => find.byKey(const Key('bkh-restore-confirm')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const Key('bkh-restore-confirm')));
    await tester.pump();
    // An employer's workspace (another organization) is opened meanwhile.
    await tester.runAsync(() => BranchScope.save(
        token: 'test', branchId: b.branchId, branchName: 'ب', allMode: false, organizationId: '00000000-0000-4000-8000-00000000abcd'));
    c.read(branchEpochProvider.notifier).state++;
    final why = _t('bk2Denied_org_changed');
    await settle(tester, () => shows(why) || shows(_t('bk2Restored')));
    expect(find.text(why), findsOneWidget);
    expect(await tester.runAsync(() => store.search(a, DirectoryPartyKind.customer, '')), isEmpty);
    await tester.tap(find.text(_t('motionClose')).last);
    await settle(tester, () => false, max: 40);
  });

  testWidgets('«create a new copy» on this device, with no internet: a new file each time in the list, and it restores',
      (tester) async {
    await open(tester);
    cloud.down = true; // no internet at all
    Future<void> newCopy() async {
      await tester.tap(find.byKey(const Key('bkh-new-copy')));
      await settle(tester, () => find.byKey(const Key('bkh-new-device')).evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byKey(const Key('bkh-new-device')));
      await settle(tester, () => shows(_t('bkhNewCopyDone')) || shows(_t('bk2Err_device_write')) || shows('Bad state'));
      expect(find.text(_t('bkhNewCopyDone')), findsOneWidget);
      await settle(tester, () => find.text(_t('bkhNewCopyDone')).evaluate().isEmpty, max: 120);
      // File names carry the second: the next copy gets its own.
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1100)));
    }

    // Four new copies: four files (the fourth used to take the first away).
    for (var i = 1; i <= 4; i++) {
      if (i == 4) {
        await tester.runAsync(() => store.add(a, DirectoryPartyKind.customer, name: 'عميل جديد'));
      }
      await newCopy();
      final files = (await tester.runAsync(() => coordinator.deviceFiles(space)))!;
      expect(files, hasLength(i), reason: 'copy $i is a new file in the FYONA folder');
      expect(files.first.size, greaterThan(0));
    }
    // The list on the screen shows all four; the newest restores (offline)
    // with the customer added just before it.
    await tester.runAsync(() async {
      await store.withSync(a, (db) => db.syncWipe());
      await store.withSync(b, (db) => db.syncWipe());
    });
    await tester.tap(find.byKey(const Key('bkh-device')));
    await settle(tester, () => find.byKey(const Key('bkh-item-4')).evaluate().isNotEmpty);
    expect(find.byKey(const Key('bkh-item-4')), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.ensureVisible(find.byKey(const Key('bkh-item-4')));
    await tester.tap(find.byKey(const Key('bkh-item-4')));
    await settle(tester, () => find.byKey(const Key('bkh-restore-confirm')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const Key('bkh-restore-confirm')));
    await settle(tester, () => shows(_t('bk2Restored')) || shows(_t('bk2Denied_other')) || shows('Bad state'));
    expect(find.text(_t('bk2Restored')), findsOneWidget);
    final inA = await tester.runAsync(() => store.search(a, DirectoryPartyKind.customer, ''));
    expect(inA!.map((p) => p.name).toSet(), {'عميل أ', 'عميل جديد'});
    final inB = await tester.runAsync(() => store.search(b, DirectoryPartyKind.customer, ''));
    expect(inB!.map((p) => p.name), ['عميل ب']);
    cloud.down = false;
    await settle(tester, () => false, max: 80);
  });

  testWidgets('no internet: FYONA SERVER asks for it with the app\'s own notice; a copy on this device is made as usual',
      (tester) async {
    await open(tester, online: false);
    await tester.runAsync(() async {
      await coordinator.ensureEnabled(space);
      expect((await coordinator.runNow(space, force: true)).lastError, isNull);
    });
    // «From FYONA SERVER»: the «no internet» notice with its motion, no list.
    await tester.tap(find.byKey(const Key('bkh-cloud')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(OfflineSignalArt), findsOneWidget);
    expect(find.byKey(const Key('bkh-item-1')), findsNothing);
    await tester.tap(find.text(_t('offlineDialogHide')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(OfflineSignalArt), findsNothing);
    // «Create a new copy» → FYONA SERVER: the same notice, nothing made.
    await tester.tap(find.byKey(const Key('bkh-new-copy')));
    await settle(tester, () => find.byKey(const Key('bkh-new-server')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const Key('bkh-new-server')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(OfflineSignalArt), findsOneWidget);
    await tester.tap(find.text(_t('offlineDialogHide')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(_t('bkhNewCopyDone')), findsNothing);
    // «Create a new copy» → this device: made without the internet.
    final before = (await tester.runAsync(() => coordinator.deviceFiles(space)))!.length;
    await tester.tap(find.byKey(const Key('bkh-new-copy')));
    await settle(tester, () => find.byKey(const Key('bkh-new-device')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const Key('bkh-new-device')));
    await settle(tester, () => shows(_t('bkhNewCopyDone')) || shows('Bad state'));
    expect(find.text(_t('bkhNewCopyDone')), findsOneWidget);
    expect(find.byType(OfflineSignalArt), findsNothing);
    expect((await tester.runAsync(() => coordinator.deviceFiles(space)))!.length, before + 1);
    await settle(tester, () => false, max: 80);
  });

  testWidgets('FYONA SERVER busy (429): the list says so with a retry — never «no copies» — then shows the copies',
      (tester) async {
    await open(tester);
    await tester.runAsync(() async {
      await coordinator.ensureEnabled(space);
      await coordinator.runNow(space, force: true);
    });
    cloud.busyLists = 99;
    await tester.tap(find.byKey(const Key('bkh-cloud')));
    await settle(tester, () => find.byKey(const Key('bkl-error')).evaluate().isNotEmpty);
    expect(find.text(_t('bklBusy')), findsOneWidget);
    expect(find.text(_t('bkhNoCloud')), findsNothing);
    cloud.busyLists = 0;
    await tester.tap(find.byKey(const Key('bkl-retry')));
    await settle(tester, () => find.byKey(const Key('bkh-item-1')).evaluate().isNotEmpty);
    expect(find.byKey(const Key('bkl-error')), findsNothing);
    expect(find.byKey(const Key('bkh-item-1')), findsOneWidget);
    // Offline now: the copies listed a moment ago stay, marked as such.
    Navigator.of(tester.element(find.byKey(const Key('bkh-item-1')))).pop();
    await settle(tester, () => find.byKey(const Key('bkh-list')).evaluate().isEmpty);
    cloud.down = true;
    await tester.tap(find.byKey(const Key('bkh-cloud')));
    await settle(tester, () => find.byKey(const Key('bkl-error')).evaluate().isNotEmpty);
    expect(find.byKey(const Key('bkh-item-1')), findsOneWidget);
    expect(find.textContaining(_t('bklLastKnown').split('{').first), findsOneWidget);
    cloud.down = false;
  });
}
