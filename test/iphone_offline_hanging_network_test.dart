// Owner, 05-12 (iPhone, TestFlight 6201): started with no internet, the
// Business home bank card stayed an empty placeholder, the promo banner an
// empty grey card, and reports took minutes. The same account on Android
// showed everything at once.
//
// Android fails a request without network immediately (SocketException), so
// every "server first, device copy on a connection error" read falls back at
// once. On iPhone a connect without a route waits for the whole connect
// timeout, per request. These tests simulate that iPhone: every request that
// leaves the device HANGS (never answers), and assert that:
//   * nothing leaves the device while the app knows it is offline, and the
//     caller gets an instant connection error (classified as offline);
//   * going back online lets requests leave again (nothing was queued);
//   * the home bank accounts and the reports come from the device ledger
//     within a short time while the network hangs;
//   * the banner picture is kept where iOS does not purge it and is shown
//     from the device without waiting on the network.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/config/directory_pilot_build.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/core/network/dio_provider.dart'
    show apiClientProvider;
import 'package:fyona_flutter/core/network/error_handler.dart';
import 'package:fyona_flutter/core/network/offline_gate_interceptor.dart';
import 'package:fyona_flutter/core/offline/offline_guard.dart';
import 'package:fyona_flutter/core/services/connectivity_service.dart';
import 'package:fyona_flutter/features/auth/presentation/providers/auth_provider.dart';
import 'package:fyona_flutter/features/branches/data/branch_scope.dart';
import 'package:fyona_flutter/features/business_banks/presentation/providers/local_business_banking.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_pilot.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_scope.dart';
import 'package:fyona_flutter/features/core_business/presentation/providers/business_relay_http_provider.dart';
import 'package:fyona_flutter/features/dashboard/presentation/providers/business_dashboard_providers.dart';
import 'package:fyona_flutter/features/employees/presentation/providers/employee_providers.dart';
import 'package:fyona_flutter/features/reports/data/reports_api.dart';
import 'package:fyona_flutter/shared/models/user_model.dart';
import 'package:fyona_flutter/shared/widgets/secure_image.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'support/directory_test_keys.dart';

/// An iPhone without a route: the request never answers.
class _Hanging implements HttpClientAdapter {
  int calls = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    calls++;
    return Completer<ResponseBody>().future;
  }

  @override
  void close({bool force = false}) {}
}

/// The server answers.
class _Answering implements HttpClientAdapter {
  _Answering([this.bytes]);
  final List<int>? bytes;
  final paths = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    paths.add(options.uri.path);
    final picture = bytes;
    if (picture != null) {
      return ResponseBody.fromBytes(picture, 200);
    }
    return ResponseBody.fromString(
      jsonEncode({'success': true, 'data': <String, Object?>{}}),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
  @override
  Future<String?> getTemporaryPath() async => '$root/tmp';
  @override
  Future<String?> getApplicationDocumentsPath() async => '$root/docs';
}

class _SignedIn extends StateNotifier<AuthState> implements AuthNotifier {
  _SignedIn(UserModel user)
    : super(AuthState(status: AuthStatus.authenticated, user: user));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

String _id() => const Uuid().v4();

String _jwt(Map<String, Object?> claims) =>
    'header.${base64Url.encode(utf8.encode(jsonEncode(claims)))}.signature';

// What a phone without network gives: a connection error, mapped to
// "offline" (or "server unavailable" for the loopback pilot server), which
// every caller treats as a reason to use the device copy.
Matcher get _offlineError => isA<DioException>()
    .having((e) => e.type, 'type', DioExceptionType.connectionError)
    .having(isConnectivityError, 'isConnectivityError', isTrue)
    .having(
      (e) => isConnectivityError(handleDioException(e)),
      'mapped to offline',
      isTrue,
    );

// 1x1 transparent PNG.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('offline gate', () {
    test('offline: a request that would hang fails at once, as offline, and '
        'never leaves the device', () async {
      final network = ConnectivityService(debugOnline: false);
      addTearDown(network.dispose);
      final hanging = _Hanging();
      final dio = Dio(BaseOptions(baseUrl: 'https://fixture.example.test'))
        ..httpClientAdapter = hanging
        ..interceptors.add(OfflineGateInterceptor(network));
      final watch = Stopwatch()..start();
      await expectLater(dio.get<dynamic>('/business/payment-options'),
          throwsA(_offlineError));
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(hanging.calls, 0);
    });

    test('back online: requests leave again; nothing was queued', () async {
      final network = ConnectivityService(debugOnline: false);
      addTearDown(network.dispose);
      final server = _Answering();
      final dio = Dio(BaseOptions(baseUrl: 'https://fixture.example.test'))
        ..httpClientAdapter = server
        ..interceptors.add(OfflineGateInterceptor(network));
      await expectLater(dio.get<dynamic>('/a'), throwsA(_offlineError));
      await expectLater(dio.post<dynamic>('/b'), throwsA(_offlineError));
      network.debugSetOnline(true);
      final response = await dio.get<dynamic>('/c');
      expect(response.statusCode, 200);
      // Only the request made online reached the server: the two refused
      // while offline are not replayed later.
      expect(server.paths, ['/c']);
      network.debugSetOnline(false);
      await expectLater(dio.get<dynamic>('/d'), throwsA(_offlineError));
      expect(server.paths, ['/c']);
    });

    test('a request marked to bypass the gate still tries the network',
        () async {
      final network = ConnectivityService(debugOnline: false);
      addTearDown(network.dispose);
      final server = _Answering();
      final dio = Dio(BaseOptions(baseUrl: 'https://fixture.example.test'))
        ..httpClientAdapter = server
        ..interceptors.add(OfflineGateInterceptor(network));
      final response = await dio.get<dynamic>(
        '/version',
        options: Options(extra: {OfflineGateInterceptor.bypassKey: true}),
      );
      expect(response.statusCode, 200);
    });

    test('the app client and the relay client are gated', () async {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final network = ConnectivityService(debugOnline: false);
      final container = ProviderContainer(
        overrides: [
          connectivityServiceProvider.overrideWithValue(network),
          // The pilot build only lets its own server through.
          serverBaseUrlProvider.overrideWith(
            (_) => DirectoryPilotBuild.enabled
                ? DirectoryPilotBuild.baseUrl
                : 'https://fixture.example.test/api/v1',
          ),
        ],
      );
      addTearDown(() {
        container.dispose();
        network.dispose();
      });
      final hanging = _Hanging();
      final app = container.read(dioProvider)..httpClientAdapter = hanging;
      final relay = container.read(businessRelayHttpProvider)
        ..httpClientAdapter = hanging;
      final watch = Stopwatch()..start();
      await expectLater(app.get<dynamic>('/personal/accounts'),
          throwsA(_offlineError));
      await expectLater(
        relay.post<dynamic>('https://fixture.example.test/api/v1/business-relay/pull'),
        throwsA(_offlineError),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(hanging.calls, 0);

      // Back online the same clients reach the server.
      network.debugSetOnline(true);
      final server = _Answering();
      app.httpClientAdapter = server;
      final response = await app.get<dynamic>('/personal/accounts');
      expect(response.statusCode, 200);
      expect(server.paths, hasLength(1));
      expect(server.paths.single, endsWith('/personal/accounts'));
    });
  });

  group('iPhone-like offline start of Business (network hangs)', () {
    if (!DirectoryPilotBuild.enabled || !DirectoryPilotBuild.signupEnabled) {
      return;
    }
    late Directory root;
    late DirectoryPilotStore store;
    final account = _id(), org = _id(), branch = _id(), sid = _id();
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
    final scope = DirectoryAccess(
      workspace: workspace,
      branchId: branch,
      readable: DirectoryPartyKind.values.toSet(),
      writable: DirectoryPartyKind.values.toSet(),
      financialCutover: true,
      writerSession: sid,
    );
    final context = _jwt({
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

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      await BranchScope.clear();
      root = await Directory.systemTemp.createTemp('fyona-iphone-offline-');
      store = DirectoryPilotStore(
        root: () async => root,
        keys: FixtureDirectoryKeys(),
        writerSession: (_) async => sid,
      );
      await store.remember(scope, {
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
      final g = BusinessLedgerAccess(scope, {BusinessLedgerAction.createBank});
      await store.withLedger(
        g,
        () => scope,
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
      await BranchScope.save(
        token: context,
        branchId: branch,
        branchName: 'فرع الصافية',
        allMode: false,
        organizationId: org,
      );
    });

    tearDown(() async {
      await BranchScope.clear();
      await store.close();
      await root.delete(recursive: true);
    });

    ({ProviderContainer container, _Hanging hanging, ConnectivityService network})
    start() {
      final network = ConnectivityService(debugOnline: false);
      final container = ProviderContainer(
        overrides: [
          authProvider.overrideWith((_) => _SignedIn(user)),
          serverBaseUrlProvider.overrideWith(
            (_) => DirectoryPilotBuild.baseUrl,
          ),
          connectivityServiceProvider.overrideWithValue(network),
          directoryPilotStoreProvider.overrideWithValue(store),
          employeeWorkspaceCompanyProvider.overrideWithValue(null),
          employeeCanProvider.overrideWith((_, _) => true),
        ],
      );
      // The real app clients, with an iPhone that never gets an answer.
      final hanging = _Hanging();
      container.read(dioProvider).httpClientAdapter = hanging;
      container.read(businessRelayHttpProvider).httpClientAdapter = hanging;
      addTearDown(() {
        container.dispose();
        network.dispose();
      });
      return (container: container, hanging: hanging, network: network);
    }

    test('home bank accounts come from the device ledger at once', () async {
      final s = start();
      expect(s.container.read(localBusinessBankingProvider), isNotNull);
      final accounts = await s.container
          .read(businessAccountsProvider.future)
          .timeout(const Duration(seconds: 3));
      expect(accounts.map((a) => a.bankName), contains('بنك الكريمي'));
      expect(s.hanging.calls, 0);
    });

    test('reports load from the device ledger at once', () async {
      final s = start();
      final api = s.container.read(businessReportsApiProvider);
      final home = await api
          .home(null, null, 'SAR')
          .timeout(const Duration(seconds: 3));
      expect(home, isNotEmpty);
      final money = await api
          .money(null, null, 'SAR')
          .timeout(const Duration(seconds: 3));
      expect(money, isNotEmpty);
      expect(s.hanging.calls, 0);
    });

    test('a server-first read gets the offline answer at once and nothing '
        'waits on the hanging request', () async {
      final s = start();
      final watch = Stopwatch()..start();
      // The legacy (server) source a screen falls back from on a
      // connection error.
      await expectLater(
        s.container.read(apiClientProvider).get<dynamic>('/banking/accounts'),
        throwsA(_offlineError),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(s.hanging.calls, 0);
    });
  });

  group('banner picture offline (iOS purges the temporary directory)', () {
    late Directory root;
    const url = '/uploads/banners/promo.png?v=2';

    setUp(() async {
      root = await Directory.systemTemp.createTemp('fyona-banner-');
      PathProviderPlatform.instance = _Paths(root.path);
      SecureImage.debugResetMemory();
    });

    tearDown(() async {
      SecureImage.debugResetMemory();
      await root.delete(recursive: true);
    });

    Future<void> pump(WidgetTester tester, Dio dio, String address) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [dioProvider.overrideWithValue(dio)],
          child: MaterialApp(
            home: SizedBox(
              width: 300,
              height: 110,
              child: SecureImage(url: address),
            ),
          ),
        ),
      );
    }

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    bool showsPicture(WidgetTester tester) => tester
        .widgetList<Image>(find.byType(Image))
        .any((image) => image.image is MemoryImage);

    testWidgets('kept outside the temporary directory, shown offline after '
        'a restart without touching the network', (tester) async {
      // Online: the picture arrives once.
      final online = Dio()..httpClientAdapter = _Answering(_png);
      await pump(tester, online, url);
      await settle(tester);
      expect(showsPicture(tester), isTrue);
      final kept = Directory('${root.path}/support/secure_img');
      expect(kept.listSync().whereType<File>(), isNotEmpty);
      expect(Directory('${root.path}/tmp/secure_img').existsSync(), isFalse);

      // iOS empties tmp; the app restarts with no network that answers.
      await tester.pumpWidget(const SizedBox.shrink());
      final tmp = Directory('${root.path}/tmp');
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      SecureImage.debugResetMemory();
      final network = ConnectivityService(debugOnline: false);
      addTearDown(network.dispose);
      final hanging = _Hanging();
      final offline = Dio()
        ..httpClientAdapter = hanging
        ..interceptors.add(OfflineGateInterceptor(network));
      await pump(tester, offline, url);
      await settle(tester);
      expect(showsPicture(tester), isTrue);
      expect(hanging.calls, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a new version not downloaded yet: the last copy shows at '
        'once even while the network hangs', (tester) async {
      final online = Dio()..httpClientAdapter = _Answering(_png);
      await pump(tester, online, url);
      await settle(tester);
      expect(showsPicture(tester), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      SecureImage.debugResetMemory();

      // No gate here: the link looks up but never answers.
      final hanging = _Hanging();
      final stuck = Dio()..httpClientAdapter = hanging;
      await pump(tester, stuck, '/uploads/banners/promo.png?v=3');
      await settle(tester);
      expect(hanging.calls, 1); // still waiting...
      expect(showsPicture(tester), isTrue); // ...but the banner is shown
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a copy an earlier build left in tmp is moved and used',
        (tester) async {
      final online = Dio()..httpClientAdapter = _Answering(_png);
      await pump(tester, online, url);
      await settle(tester);
      expect(showsPicture(tester), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      // Put the mirror where earlier builds kept it.
      final kept = Directory('${root.path}/support/secure_img');
      final legacy = Directory('${root.path}/tmp/secure_img')
        ..createSync(recursive: true);
      for (final f in kept.listSync().whereType<File>()) {
        f.renameSync('${legacy.path}/${f.uri.pathSegments.last}');
      }
      SecureImage.debugResetMemory();
      final network = ConnectivityService(debugOnline: false);
      addTearDown(network.dispose);
      final hanging = _Hanging();
      final offline = Dio()
        ..httpClientAdapter = hanging
        ..interceptors.add(OfflineGateInterceptor(network));
      await pump(tester, offline, url);
      await settle(tester);
      expect(showsPicture(tester), isTrue);
      expect(hanging.calls, 0);
      expect(kept.listSync().whereType<File>(), isNotEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
