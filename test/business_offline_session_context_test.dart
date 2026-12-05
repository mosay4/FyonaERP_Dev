// Owner, 05-12 (iPhone, TestFlight 6200): offline in Business, right after
// the phone had signed in again, the home bank card said «no bank accounts /
// 0», the branch chip was missing and the reports waited minutes — although
// the branch's data was on the device. The branch context the device held
// was signed for the EARLIER session; the device ledger refused it and the
// new one can only come from the server.
//
// These tests pin the rule now applied: a context of an earlier session of
// the same account keeps READING this device's own ledger (offline, at once)
// but never writes with it; a valid context reads and writes; and the home
// card never claims «no bank accounts» while it is still loading or its
// source is briefly unavailable.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/core/network/dio_provider.dart'
    show apiClientProvider;
import 'package:fyona_flutter/core/services/connectivity_service.dart';
import 'package:fyona_flutter/features/auth/presentation/providers/auth_provider.dart';
import 'package:fyona_flutter/features/branches/data/branch_scope.dart';
import 'package:fyona_flutter/features/business_banks/presentation/providers/local_business_banking.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/dashboard/presentation/pages/business_dashboard_page.dart';
import 'package:fyona_flutter/features/dashboard/presentation/providers/business_dashboard_providers.dart';
import 'package:fyona_flutter/features/employees/presentation/providers/employee_providers.dart';
import 'package:fyona_flutter/features/personal/data/models/personal_models.dart';
import 'package:fyona_flutter/shared/models/user_model.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'support/directory_test_keys.dart';

String _id() => const Uuid().v4();

String _jwt(Map<String, Object?> claims) =>
    'header.${base64Url.encode(utf8.encode(jsonEncode(claims)))}.signature';

class _SignedIn extends StateNotifier<AuthState> implements AuthNotifier {
  _SignedIn(UserModel user)
    : super(AuthState(status: AuthStatus.authenticated, user: user));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  if (!DirectoryPilotBuild.enabled || !DirectoryPilotBuild.signupEnabled) {
    return;
  }

  group('device ledger with a context of an earlier session', () {
    late Directory root;
    late FixtureDirectoryKeys keys;
    late DirectoryPilotStore store;
    late String? liveSession;
    final account = _id(), org = _id(), branch = _id();
    final oldSid = _id(), newSid = _id();
    final workspace = DirectoryWorkspace(
      server: DirectoryPilotBuild.baseUrl,
      accountId: account,
      organizationId: org,
    );
    final user = UserModel(
      id: account,
      organizationId: org,
      phoneComplete: true,
      phoneMasked: '***0176',
      role: 'owner',
      status: 'active',
      preferredUsageMode: 'business',
    );

    String context(String sid) => _jwt({
      'typ': 'branch_scope',
      'sub': account,
      'org': org,
      'branch': branch,
      'mode': 'branch',
      'qa_directory': true,
      'qa_business_ledger': true,
      'qa_writer_session': sid,
      'qa_transfer_branches': {branch: 'فرع الصافية'},
      'exp':
          DateTime.now().add(const Duration(hours: 6)).millisecondsSinceEpoch ~/
          1000,
    });

    DirectoryAccess scope(String sid) => DirectoryAccess(
      workspace: workspace,
      branchId: branch,
      readable: DirectoryPartyKind.values.toSet(),
      writable: DirectoryPartyKind.values.toSet(),
      financialCutover: true,
      writerSession: sid,
    );

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await BranchScope.clear();
      root = await Directory.systemTemp.createTemp('fyona-offline-session-');
      liveSession = oldSid;
      store = DirectoryPilotStore(
        root: () async => root,
        keys: keys = FixtureDirectoryKeys(),
        writerSession: (_) async => liveSession,
      );
      await store.remember(scope(oldSid), {
        'status': 'active',
        'business_setup_completed': true,
        'sections': {
          'business': {
            'active': true,
            'end_date': DateTime.now()
                .add(const Duration(days: 3))
                .toIso8601String(),
          },
        },
      });
      // The data was written online, under the earlier session.
      final s = scope(oldSid);
      final g = BusinessLedgerAccess(s, {BusinessLedgerAction.createBank});
      await store.withLedger(
        g,
        () => s,
        (l) => l.createAccount(
          g,
          commandId: _id(),
          bankName: 'بنك الكريمي',
          accountName: 'حساب الفرع',
          accountNumber: '7',
          currency: 'SAR',
          openingMinor: 250000,
        ),
      );
      await store.add(s, DirectoryPartyKind.customer, name: 'عميل الفرع');
      // ... and then the phone signed in again (new session id).
      liveSession = newSid;
    });

    tearDown(() async {
      await BranchScope.clear();
      await store.close();
      await root.delete(recursive: true);
    });

    test('signed in again offline: reads AND saves stay on the device '
        '(owner, 05-12 e), kept across a restart, nothing sent yet', () async {
      final stale = scope(oldSid);
      final read = BusinessLedgerAccess(stale, {BusinessLedgerAction.readBank});
      final accounts = await store.withLedger(
        read,
        () => stale,
        (l) => l.managedBankAccounts(read, includeBalances: true),
      );
      expect(accounts.map((a) => a['bank_name']), contains('بنك الكريمي'));

      final write = BusinessLedgerAccess(stale, {
        BusinessLedgerAction.createBank,
      });
      await store.withLedger(
        write,
        () => stale,
        (l) => l.createAccount(
          write,
          commandId: _id(),
          bankName: 'Cash',
          accountName: 'offline till',
          accountNumber: '1',
          currency: 'SAR',
          openingMinor: 0,
        ),
      );
      await store.add(stale, DirectoryPartyKind.customer, name: 'جديد');
      // The work waits in the outbox for the fresh context (the sync runtime
      // never runs on a held context; see business_sync_provider).
      final waiting = await store.withSync(stale, (db) => db.syncOutbox(), write: false);
      expect(waiting, isNotEmpty);

      // The app is closed and opened again: everything is still there.
      await store.close();
      final reopened = DirectoryPilotStore(
        root: () async => root,
        keys: keys, // the phone's secure storage survives a restart
        writerSession: (_) async => liveSession,
      );
      addTearDown(reopened.close);
      expect(
        (await reopened.search(stale, DirectoryPartyKind.customer, ''))
            .map((p) => p.name),
        containsAll(['عميل الفرع', 'جديد']),
      );
      final again = await reopened.withLedger(
        read,
        () => stale,
        (l) => l.managedBankAccounts(read, includeBalances: true),
      );
      expect(again.map((a) => a['account_name']), contains('offline till'));
      expect(
        (await reopened.withSync(stale, (db) => db.syncOutbox(), write: false)).length,
        waiting.length,
      );

      // Without any current session (signed out) nothing opens.
      liveSession = null;
      await expectLater(
        reopened.search(stale, DirectoryPartyKind.customer, ''),
        throwsA(isA<DirectoryAccessDenied>()),
      );
      await expectLater(
        reopened.add(stale, DirectoryPartyKind.customer, name: 'x'),
        throwsA(isA<DirectoryAccessDenied>()),
      );
    });

    test('a context of the current session reads and writes', () async {
      final fresh = scope(newSid);
      final write = BusinessLedgerAccess(fresh, {
        BusinessLedgerAction.createBank,
      });
      await store.withLedger(
        write,
        () => fresh,
        (l) => l.createAccount(
          write,
          commandId: _id(),
          bankName: 'Cash',
          accountName: 'Till',
          accountNumber: '1',
          currency: 'SAR',
          openingMinor: 1000,
        ),
      );
      await store.add(fresh, DirectoryPartyKind.customer, name: 'جديد');
      final read = BusinessLedgerAccess(fresh, {BusinessLedgerAction.readBank});
      final accounts = await store.withLedger(
        read,
        () => fresh,
        (l) => l.managedBankAccounts(read, includeBalances: true),
      );
      expect(accounts.length, greaterThanOrEqualTo(2));
    });

    Future<ProviderContainer> offlineStart() async {
      final offline = ConnectivityService(debugOnline: false);
      final network = <String>[];
      final container = ProviderContainer(
        overrides: [
          authProvider.overrideWith((_) => _SignedIn(user)),
          serverBaseUrlProvider.overrideWith(
            (_) => DirectoryPilotBuild.baseUrl,
          ),
          connectivityServiceProvider.overrideWithValue(offline),
          directoryPilotStoreProvider.overrideWithValue(store),
          employeeWorkspaceCompanyProvider.overrideWithValue(null),
          employeeCanProvider.overrideWith((_, _) => true),
          businessFinanceApiProvider.overrideWith((_) {
            network.add('finance');
            throw StateError('An offline start must not ask the server');
          }),
        ],
      );
      addTearDown(() {
        container.dispose();
        offline.dispose();
        expect(network, isEmpty);
      });
      return container;
    }

    test(
      'offline start after a new sign-in: the retired context shows the '
      'branch\'s bank accounts at once (held, never sent)',
      () async {
        // What BranchApi.dropStaleSessionToken leaves: no context to send,
        // the retired one held for reading this device's ledger.
        await BranchScope.save(
          token: null,
          branchId: branch,
          branchName: 'فرع الصافية',
          allMode: false,
          organizationId: org,
          heldToken: context(oldSid),
        );
        await BranchScope.load(); // as after an app restart
        expect(BranchScope.token, isNull);
        expect(BranchScope.heldToken, context(oldSid));
        final container = await offlineStart();
        final ledger = container.read(businessLocalLedgerScopeProvider);
        expect(ledger, isNotNull);
        expect(ledger!.writerSession, oldSid);
        expect(container.read(localBusinessBankingProvider), isNotNull);
        final accounts = await container.read(businessAccountsProvider.future);
        expect(accounts.map((a) => a.bankName), contains('بنك الكريمي'));

        // A fresh context forgets the held one.
        await BranchScope.save(
          token: context(newSid),
          branchId: branch,
          branchName: 'فرع الصافية',
          allMode: false,
          organizationId: org,
        );
        expect(BranchScope.heldToken, isNull);
        await BranchScope.load();
        expect(BranchScope.heldToken, isNull);
      },
    );

    test(
      'offline start, context still in place but of the earlier session '
      '(before the workspace check retires it): accounts read locally',
      () async {
        await BranchScope.save(
          token: context(oldSid),
          branchId: branch,
          branchName: 'فرع الصافية',
          allMode: false,
          organizationId: org,
        );
        final container = await offlineStart();
        final accounts = await container.read(businessAccountsProvider.future);
        expect(accounts.map((a) => a.bankName), contains('بنك الكريمي'));
      },
    );

    test('offline start with a valid context: accounts read locally',
        () async {
      await BranchScope.save(
        token: context(newSid),
        branchId: branch,
        branchName: 'فرع الصافية',
        allMode: false,
        organizationId: org,
      );
      final container = await offlineStart();
      final ledger = container.read(businessLocalLedgerScopeProvider);
      expect(ledger?.writerSession, newSid);
      final accounts = await container.read(businessAccountsProvider.future);
      expect(accounts.map((a) => a.bankName), contains('بنك الكريمي'));
    });
  });

  group('home bank card', () {
    Future<void> pump(
      WidgetTester tester,
      Future<List<PersonalBankAccount>> Function() load,
    ) async {
      SharedPreferences.setMockInitialValues({});
      await tester.runAsync(() => AppLocalizations.preload('ar'));
      final dio = Dio(BaseOptions(baseUrl: 'https://fixture.example.test'))
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (r, h) => h.resolve(
              Response(
                requestOptions: r,
                data: {
                  'success': true,
                  'data': {'banners': []},
                },
              ),
            ),
          ),
        );
      addTearDown(() => dio.close(force: true));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
            employeeCanProvider.overrideWith((_, key) => key == 'banks.balances'),
            localBusinessBankingProvider.overrideWithValue(null),
            businessAccountsProvider.overrideWith((_) => load()),
          ],
          child: MaterialApp(
            locale: const Locale('ar'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: const Scaffold(body: BusinessDashboardPage()),
          ),
        ),
      );
    }

    testWidgets('while loading it never says «no bank accounts»',
        (tester) async {
      final pending = Completer<List<PersonalBankAccount>>();
      await pump(tester, () => pending.future);
      await tester.pump();
      expect(
        find.byKey(const ValueKey('business-accounts-pending')),
        findsOneWidget,
      );
      expect(find.text(AppLocalizations.t('noBankAccounts')), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      pending.complete([
        PersonalBankAccount(
          id: 'a',
          bankName: 'بنك الكريمي',
          balance: 2500,
          currency: 'SAR',
          accountType: 'checking',
        ),
      ]);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('business-accounts-pending')),
        findsNothing,
      );
      expect(find.text('بنك الكريمي'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'a briefly unavailable source is not «no bank accounts»; a tap retries',
      (tester) async {
        var reads = 0;
        await pump(tester, () async {
          reads++;
          throw const DirectoryAccessDenied();
        });
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('business-accounts-pending')),
          findsOneWidget,
        );
        expect(find.text(AppLocalizations.t('noBankAccounts')), findsNothing);
        expect(reads, 1);
        await tester.tap(
          find.byKey(const ValueKey('business-accounts-pending')),
        );
        await tester.pumpAndSettle();
        expect(reads, 2);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
