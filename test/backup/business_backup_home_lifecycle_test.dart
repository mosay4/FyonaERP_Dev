import 'dart:async';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/backup/backup_cloud.dart';
import 'package:fyona_flutter/core/backup/backup_coordinator.dart';
import 'package:fyona_flutter/core/backup/backup_providers.dart';
import 'package:fyona_flutter/core/backup/device_backup_folder.dart';
import 'package:fyona_flutter/core/backup/presentation/business_backup_home.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/media/media_store.dart';
import 'package:fyona_flutter/core/storage/free_space.dart';
import 'package:fyona_flutter/features/auth/presentation/providers/auth_provider.dart';
import 'package:fyona_flutter/features/branches/data/branch_epoch.dart';
import 'package:fyona_flutter/features/branches/data/branch_scope.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/core_business/presentation/providers/business_backup_provider.dart';
import 'package:fyona_flutter/features/profile/presentation/pages/business_backup_file_actions.dart';
import 'package:fyona_flutter/features/profile/presentation/pages/business_backup_page.dart';
import 'package:fyona_flutter/shared/models/user_model.dart';
import 'package:fyona_flutter/shared/providers/current_user_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../support/directory_test_keys.dart';

/// The real backup screen, driven like on the phone (owner, 29-11): the
/// manual backup stopped at 14% and restores failed with «Cannot use "ref"
/// after the widget was disposed» — a token refresh or a branch-list update
/// rebuilt the screen while the work was running. Here the work is held at
/// that very point, the providers are rebuilt (account refreshed, branch
/// epoch bumped), then it goes on: it must finish, with the data intact.

String _id() => const Uuid().v4();
String _t(String k) => AppLocalizations.t(k);

class _Session extends StateNotifier<AuthState> implements AuthNotifier {
  _Session() : super(const AuthState());
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The real coordinator; it can stop once right after a step, until the
/// test lets it go on.
class _Held extends BackupCoordinator {
  _Held({super.root, super.remoteFor}) : super(listRetryDelays: const [Duration.zero, Duration.zero]);
  Completer<void>? stopped;
  Completer<void>? go;

  Future<void> _hold() async {
    final s = stopped, g = go;
    if (s == null || g == null) return;
    stopped = null;
    s.complete();
    await g.future;
  }

  @override
  Future<void> ensureEnabled(BackupSpace space) async {
    await super.ensureEnabled(space);
    await _hold();
  }

  @override
  Future<({String path, Map<String, dynamic>? extras})> restoreDeviceFile(BackupSpace space, DeviceBackupFile file,
      {Future<String?> Function()? askSecret, BackupProgress? onProgress}) async {
    final r = await super.restoreDeviceFile(space, file, askSecret: askSecret, onProgress: onProgress);
    await _hold();
    return r;
  }
}

/// FYONA SERVER answering «too many requests» to every copies list.
class _BusyServer implements BackupRemote {
  int lists = 0;
  @override
  Future<List<Map<String, dynamic>>> list() async {
    lists++;
    final req = RequestOptions(path: '/business-storage/backups');
    throw DioException(requestOptions: req, response: Response(requestOptions: req, statusCode: 429));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Lets real file/database work finish between frames.
Future<void> _until(WidgetTester t, bool Function() done, {int rounds = 600}) async {
  for (var i = 0; i < rounds && !done(); i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await t.pump(const Duration(milliseconds: 40));
  }
  if (!done()) {
    // ignore: avoid_print
    print([for (final e in find.byType(Text, skipOffstage: false).evaluate()) (e.widget as Text).data].whereType<String>().toList());
  }
  expect(done(), isTrue, reason: 'timed out');
}

void main() {
  if (!DirectoryPilotBuild.signupEnabled) return;
  final workspace = DirectoryWorkspace(server: DirectoryPilotBuild.baseUrl, accountId: _id(), organizationId: _id());
  final branchId = _id();
  DirectoryAccess scope({bool member = false}) => DirectoryAccess(
      workspace: workspace,
      branchId: branchId,
      readable: DirectoryPartyKind.values.toSet(),
      writable: DirectoryPartyKind.values.toSet(),
      financialCutover: true,
      member: member);
  final entitlement = {
    'status': 'active',
    'business_setup_completed': true,
    'sections': {
      'business': {'active': true, 'end_date': DateTime.now().add(const Duration(days: 1)).toIso8601String()},
    },
  };

  late Directory root;
  late DirectoryPilotStore store;
  late FixtureDirectoryKeys keys;
  // Bumped to rebuild the account (as a token refresh does).
  final account = StateProvider<int>((_) => 0);
  var gap = false;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    FreeSpace.probe = (_) async => null;
    BranchScope.organizationId = workspace.organizationId;
    BranchScope.branchId = branchId;
    BranchScope.allMode = false;
    BranchScope.token = 'token';
  });
  tearDown(() {
    FreeSpace.probe = null;
    DeviceBackupFolder.folderOverride = null;
    BranchScope.organizationId = null;
    BranchScope.branchId = null;
    BranchScope.token = null;
  });

  Future<BackupSpace> prepare(WidgetTester tester) async {
    await tester.runAsync(() => AppLocalizations.preload('en'));
    AppLocalizations.setStaticLanguage('en');
    late BackupSpace space;
    await tester.runAsync(() async {
      root = await Directory.systemTemp.createTemp('fyona-bkh-');
      keys = FixtureDirectoryKeys();
      final ledger = Directory('${root.path}/ledger');
      store = DirectoryPilotStore(root: () async => ledger, keys: keys);
      await store.remember(scope(), entitlement);
      for (var i = 1; i <= 3; i++) {
        await store.add(scope(), DirectoryPartyKind.customer, name: 'عميل $i');
      }
      DeviceBackupFolder.folderOverride = () async => Directory('${root.path}/Download/FYONA ERP');
      space = BackupSpace(
        id: 'b-lifecycle-test',
        section: MediaSection.business,
        dbPath: DirectoryDatabase.filePath(ledger, workspace),
        dbKeyHex: keys.memory[workspace.storageId]!,
        accountKey: () async => SecretKey(List.filled(32, 3)),
      );
    });
    return space;
  }

  Future<ProviderContainer> open(WidgetTester tester, BackupSpace space, BackupCoordinator c) async {
    await tester.binding.setSurfaceSize(const Size(430, 1400));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        authProvider.overrideWith((ref) => _Session()),
        // A NEW scope object on every rebuild, as on the phone.
        businessLocalLedgerScopeProvider.overrideWith((ref) {
          ref.watch(account);
          ref.watch(branchEpochProvider);
          return gap ? null : scope();
        }),
        currentUserProvider.overrideWith((ref) {
          ref.watch(account);
          return UserModel(id: workspace.accountId, organizationId: workspace.organizationId, role: 'owner');
        }),
        directoryPilotStoreProvider.overrideWithValue(store),
        businessBackupRootProvider.overrideWithValue(() async => Directory('${root.path}/archives')),
        backupCoordinatorProvider.overrideWithValue(c),
        backupSpaceResolverProvider.overrideWithValue((_) async => space),
        businessBackupVerifierProvider.overrideWithValue((_, _, _, _) async => true),
      ],
      child: MaterialApp(
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        locale: const Locale('en'),
        home: const BusinessBackupPage(),
      ),
    ));
    await _until(tester, () => find.byKey(const Key('bkh-now')).evaluate().isNotEmpty);
    // The screen has its space (buttons enabled).
    await _until(tester, () {
      final b = tester.widgetList<Widget>(find.byKey(const Key('bkh-now'))).first;
      return b is ButtonStyleButton ? b.onPressed != null : true;
    });
    return ProviderScope.containerOf(tester.element(find.byType(BusinessBackupPage)));
  }

  /// What the phone did meanwhile: the account refreshed (new token) and
  /// the branch list updated.
  Future<void> rebuildEverything(WidgetTester tester, ProviderContainer box) async {
    box.read(account.notifier).state++;
    box.read(branchEpochProvider.notifier).state++;
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  /// The branch scope is momentarily not resolvable (as while a token is
  /// being renewed on the phone).
  Future<void> scopeGap(WidgetTester tester, ProviderContainer box) async {
    gap = true;
    box.read(account.notifier).state++;
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
    gap = false;
    box.read(account.notifier).state++;
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  Future<List<String>> customers() async =>
      [for (final p in await store.search(scope(), DirectoryPartyKind.customer, '')) p.name]..sort();

  bool shown(String text) => find.textContaining(text, skipOffstage: false).evaluate().isNotEmpty;

  Future<void> closeMotion(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 3));
    await _until(tester, () => find.byKey(const Key('motion-close')).evaluate().isEmpty);
  }

  testWidgets('back up now and restore from this device both finish while the screen is rebuilt mid-way',
      (tester) async {
    final space = await prepare(tester);
    final c = _Held(root: () async => Directory('${root.path}/bk'));
    final box = await open(tester, space, c);
    final home = tester.state(find.byType(BusinessBackupHome, skipOffstage: false));

    // 1) «Back up now», held right after «preparing» — where it used to fail
    //    at 14% — then everything is rebuilt.
    c.stopped = Completer<void>();
    c.go = Completer<void>();
    final atHold = c.stopped!.future;
    await tester.tap(find.byKey(const Key('bkh-now')));
    var held = false;
    unawaited(atHold.then((_) => held = true));
    await _until(tester, () => held);
    await rebuildEverything(tester, box);
    await scopeGap(tester, box);
    // The very same screen: never thrown away by a token or branch update,
    // nor by a moment without a resolvable branch scope.
    expect(identical(tester.state(find.byType(BusinessBackupHome, skipOffstage: false)), home), isTrue);
    c.go!.complete();
    await _until(tester, () => find.byKey(const Key('motion-close')).evaluate().isNotEmpty);
    expect(shown('disposed'), isFalse, reason: 'no "ref after the widget was disposed"');
    expect(shown(_t('bkhSaved')), isTrue);
    await closeMotion(tester);
    final files = (await tester.runAsync(() => c.deviceFiles(space)))!;
    expect(files, hasLength(1), reason: 'the device copy was written (the backup went past 14%)');

    // 2) The account emptied (as a reset does), then «restore from this
    //    device» — held after the copy is read, everything rebuilt again.
    await tester.runAsync(() => store.withSync(scope(), (db) => db.syncWipe()));
    expect(await tester.runAsync(customers), isEmpty);
    await tester.tap(find.byKey(const Key('bkh-device')));
    await _until(tester, () => find.byKey(const Key('bkh-item-1')).evaluate().isNotEmpty);
    await tester.pump(const Duration(seconds: 1)); // the sheet has slid in
    await tester.tap(find.byKey(const Key('bkh-item-1')));
    await _until(tester, () => find.byKey(const Key('bkh-restore-confirm')).evaluate().isNotEmpty);
    c.stopped = Completer<void>();
    c.go = Completer<void>();
    held = false;
    unawaited(c.stopped!.future.then((_) => held = true));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byKey(const Key('bkh-restore-confirm')));
    await _until(tester, () => held);
    await rebuildEverything(tester, box);
    c.go!.complete();
    await _until(tester, () => find.byKey(const Key('motion-close')).evaluate().isNotEmpty);
    expect(shown('disposed'), isFalse);
    expect(shown(_t('bk2Restored')), isTrue, reason: 'restored, no «all branches» refusal');
    await closeMotion(tester);
    expect(await tester.runAsync(customers), ['عميل 1', 'عميل 2', 'عميل 3']);

    // 3) Another branch is opened during a restore (by the user or by the
    //    app itself): the restore is for the whole account and goes on —
    //    every branch comes back, nothing doubled.
    await tester.runAsync(() => store.withSync(scope(), (db) => db.syncWipe()));
    await tester.tap(find.byKey(const Key('bkh-device')));
    await _until(tester, () => find.byKey(const Key('bkh-item-1')).evaluate().isNotEmpty);
    await tester.pump(const Duration(seconds: 1)); // the sheet has slid in
    await tester.tap(find.byKey(const Key('bkh-item-1')));
    await _until(tester, () => find.byKey(const Key('bkh-restore-confirm')).evaluate().isNotEmpty);
    c.stopped = Completer<void>();
    c.go = Completer<void>();
    held = false;
    unawaited(c.stopped!.future.then((_) => held = true));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byKey(const Key('bkh-restore-confirm')));
    await _until(tester, () => held);
    BranchScope.branchId = _id();
    c.go!.complete();
    await _until(tester, () =>
        shown(_t('bk2Restored')) || shown(_t('bk2Denied_branch_changed')) || shown(_t('bk2Denied_other')));
    expect(shown(_t('bk2Denied_branch_changed')), isFalse);
    expect(shown(_t('bk2Restored')), isTrue);
    BranchScope.branchId = branchId;
    await closeMotion(tester);
    expect(await tester.runAsync(customers), ['عميل 1', 'عميل 2', 'عميل 3']);

    // 4) A branch that already has records (a new customer after the
    //    reset): the full restore refuses to overwrite it and offers the
    //    merge preview; only the missing customers are added, once.
    await tester.runAsync(() async {
      await store.withSync(scope(), (db) => db.syncWipe());
      await store.add(scope(), DirectoryPartyKind.customer, name: 'نورة');
    });
    await tester.tap(find.byKey(const Key('bkh-device')));
    await _until(tester, () => find.byKey(const Key('bkh-item-1')).evaluate().isNotEmpty);
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const Key('bkh-item-1')));
    await _until(tester, () => find.byKey(const Key('bkh-restore-confirm')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byKey(const Key('bkh-restore-confirm')));
    await _until(tester, () => find.byKey(const Key('motion-close')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(const Key('motion-close')));
    await _until(tester, () => find.byKey(const Key('bkm-preview')).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byKey(const Key('bkm-preview')));
    await _until(tester, () => find.byKey(const Key('bkm-add')).evaluate().isNotEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(shown(_t('bkmCat_customers')), isTrue);
    await tester.tap(find.byKey(const Key('bkm-add')));
    await _until(tester, () => find.byKey(const Key('motion-close')).evaluate().isNotEmpty);
    expect(shown(_t('bkmAdded')), isTrue);
    await closeMotion(tester);
    expect(await tester.runAsync(customers), ['عميل 1', 'عميل 2', 'عميل 3', 'نورة']..sort());

    await tester.runAsync(() async {
      await BackupCoordinator.settled();
      await store.close();
      await root.delete(recursive: true);
    });
  });

  testWidgets('copies on FYONA SERVER: a busy server reads «could not reach», never «no copies»', (tester) async {
    final space = await prepare(tester);
    final server = _BusyServer();
    final c = _Held(root: () async => Directory('${root.path}/bk'), remoteFor: (_) => server);
    await open(tester, space, c);
    await tester.tap(find.byKey(const Key('bkh-cloud')));
    await _until(tester, () => find.byKey(const Key('bkl-error')).evaluate().isNotEmpty);
    expect(server.lists, 3, reason: 'asked again twice before telling');
    expect(shown(_t('bklBusy')), isTrue);
    expect(shown(_t('bkhNoCloud')), isFalse);
    expect(find.byKey(const Key('bkl-retry')), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const Key('bkl-retry')));
    await _until(tester, () => server.lists == 6 && find.byKey(const Key('bkl-loading')).evaluate().isEmpty);
    expect(shown(_t('bkhNoCloud')), isFalse);
    await tester.runAsync(() async {
      await store.close();
      await root.delete(recursive: true);
    });
  });

  test('restore permission: the exact reason, and a token renewal alone never refuses', () {
    final user = StateProvider<UserModel?>((_) => UserModel(id: workspace.accountId, role: 'owner'));
    final live = StateProvider<DirectoryAccess?>((_) => scope());
    final box = ProviderContainer(overrides: [
      currentUserProvider.overrideWith((ref) => ref.watch(user)),
      businessLocalLedgerScopeProvider.overrideWith((ref) => ref.watch(live)),
    ]);
    addTearDown(box.dispose);
    String? why() => backupBusinessDenial(box.read, scope(), actor: workspace.accountId);
    expect(why(), isNull);
    // The token being renewed: the scope is briefly not resolvable.
    box.read(live.notifier).state = null;
    expect(why(), isNull);
    box.read(live.notifier).state = scope();
    BranchScope.allMode = true;
    expect(why(), 'all_branches');
    BranchScope.allMode = false;
    BranchScope.branchId = _id();
    expect(why(), 'branch_changed');
    BranchScope.branchId = branchId;
    BranchScope.organizationId = _id();
    expect(why(), 'org_changed');
    BranchScope.organizationId = workspace.organizationId;
    box.read(user.notifier).state = null;
    expect(why(), 'signed_out');
    box.read(user.notifier).state = UserModel(id: _id(), role: 'owner');
    expect(why(), 'account_changed');
    box.read(user.notifier).state = UserModel(id: workspace.accountId, role: 'owner');
    expect(backupBusinessDenial(box.read, scope(member: true), actor: workspace.accountId), 'not_owner');
    box.read(live.notifier).state = scope(member: true);
    expect(why(), 'not_owner');
    // Without a known account (older callers) an unresolvable scope refuses.
    box.read(live.notifier).state = null;
    expect(backupBusinessDenial(box.read, scope()), 'branch_changed');
  });
}
