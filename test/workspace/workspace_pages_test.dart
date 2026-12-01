import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/features/branches/data/branch_scope.dart';
import 'package:fyona_flutter/features/core_business/data/project_settings_api.dart';
import 'package:fyona_flutter/features/dashboard/presentation/pages/business_setup_page.dart';
import 'package:fyona_flutter/features/workspace/domain/workspace_features.dart';
import 'package:fyona_flutter/features/workspace/presentation/workspace_customize_page.dart';
import 'package:fyona_flutter/features/workspace/presentation/workspace_hidden_view.dart';
import 'package:fyona_flutter/features/workspace/presentation/workspace_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// FYONA Smart Workspace screens (owner, 01-12): questions, customization,
/// a hidden page — on a small phone, RTL, with nothing clipped.
class FakeSettingsApi extends ProjectSettingsApi {
  FakeSettingsApi() : super(ApiClient(dio: Dio()));
  final saved = <Map<String, dynamic>>[];
  bool offline = false;

  @override
  Future<Map<String, dynamic>> load() async => {};

  @override
  Future<void> save(Map<String, dynamic> patch) async {
    if (offline) throw DioException(requestOptions: RequestOptions());
    saved.add(patch);
  }
}

void main() {
  late FakeSettingsApi api;
  setUp(() => BranchScope.organizationId = 'org-test');
  tearDown(() => BranchScope.organizationId = null);

  Future<void> tapSwitch(WidgetTester tester, String name) async {
    final f = find.byKey(Key('ws-switch-$name'));
    await tester.scrollUntilVisible(f, 120, scrollable: find.byType(Scrollable).first);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(f);
  }

  Future<ProviderContainer> pump(WidgetTester tester, Widget page,
      {WorkspaceProfile? profile, bool owner = true}) async {
    // The device copy (what screens read; the shared copy arrives in the
    // background check).
    SharedPreferences.setMockInitialValues({
      if (profile != null) 'workspace_profile_v1_org-test': jsonEncode(profile.toJson()),
    });
    await tester.runAsync(() => AppLocalizations.preload('ar'));
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    api = FakeSettingsApi();
    final container = ProviderContainer(overrides: [
      projectSettingsApiProvider.overrideWithValue(api),
      projectSettingsProvider.overrideWith((ref) async => <String, dynamic>{
            if (profile != null) 'workspace_profile': profile.toJson(),
          }),
      canCustomizeWorkspaceProvider.overrideWithValue(owner),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        locale: const Locale('ar'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(body: page),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    return container;
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 120));
    }
  }

  testWidgets('questions: restaurant → only its questions → review → saved', (tester) async {
    final c = await pump(tester, const BusinessSetupPage(redo: true));
    expect(find.text('خلّنا نجهّز فيونا على مقاس شغلك'), findsOneWidget);
    expect(find.byKey(const Key('ws-all-features')), findsOneWidget);
    expect(find.byKey(const Key('ws-skip')), findsOneWidget);
    await tester.tap(find.byKey(const Key('ws-next')));
    await settle(tester);
    expect(find.text('وش نوع نشاطك؟'), findsOneWidget);
    // Long-press explains an option.
    await tester.longPress(find.byKey(const Key('ws-act-restaurant')));
    await settle(tester);
    expect(find.byKey(const Key('ws-explain')), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await settle(tester);
    await tester.tap(find.byKey(const Key('ws-act-restaurant')));
    await settle(tester);
    // A restaurant is asked about stock first.
    expect(find.byKey(const Key('ws-q-stock')), findsOneWidget);
    await tester.tap(find.byKey(const Key('ws-stock-no')));
    await settle(tester);
    expect(find.byKey(const Key('ws-q-credit')), findsOneWidget);
    await tester.tap(find.byKey(const Key('ws-credit-no')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('ws-team-yes')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('ws-branches-no')));
    await settle(tester);
    expect(find.text('هذي المميزات اللي بتظهر لك'), findsOneWidget);
    final next = tester.getRect(find.byKey(const Key('ws-next')));
    expect(next.bottom, lessThanOrEqualTo(640));
    await tester.tap(find.byKey(const Key('ws-next')));
    await settle(tester);
    final p = c.read(workspaceProfileProvider);
    expect(p.activity, 'restaurant');
    expect(p.enabled, containsAll([WorkspaceFeature.sales, WorkspaceFeature.employees]));
    expect(p.enabled, isNot(contains(WorkspaceFeature.inventory)));
    expect(p.enabled, isNot(contains(WorkspaceFeature.debts)));
    expect(api.saved.single['workspace_profile']['activity'], 'restaurant');
    expect(tester.takeException(), isNull);
  });

  testWidgets('skip → every feature', (tester) async {
    final c = await pump(tester, const BusinessSetupPage(redo: true),
        profile: const WorkspaceProfile(features: {WorkspaceFeature.sales}, at: 1));
    await tester.tap(find.byKey(const Key('ws-skip')));
    await settle(tester);
    expect(c.read(workspaceProfileProvider).showsEverything, isTrue);
  });

  testWidgets('customization from Sara: the switch is highlighted and works', (tester) async {
    final c = await pump(tester, const WorkspaceCustomizePage(focus: WorkspaceFeature.inventory),
        profile: WorkspaceProfile(
            features: WorkspaceFeature.values.toSet()..remove(WorkspaceFeature.inventory), at: 5));
    await settle(tester);
    expect(c.read(workspaceProfileProvider).has(WorkspaceFeature.inventory), isFalse);
    expect(find.byKey(const Key('ws-feature-inventory')), findsOneWidget);
    await tester.tap(find.byKey(const Key('ws-switch-inventory')));
    await settle(tester);
    expect(c.read(workspaceProfileProvider).has(WorkspaceFeature.inventory), isTrue);
    // «جميع المميزات» disappears once everything shows.
    expect(find.byKey(const Key('ws-all')), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    expect(tester.takeException(), isNull);
  });

  testWidgets('an employee sees the customization but cannot change it', (tester) async {
    final c = await pump(tester, const WorkspaceCustomizePage(), owner: false,
        profile: const WorkspaceProfile(features: {WorkspaceFeature.sales}, at: 5));
    await settle(tester);
    expect(find.text('صاحب الحساب فقط يقدر يغيّر التخصيص.'), findsOneWidget);
    await tapSwitch(tester, 'employees');
    await settle(tester);
    expect(c.read(workspaceProfileProvider).has(WorkspaceFeature.employees), isFalse);
    expect(find.byKey(const Key('ws-redo')), findsNothing);
  });

  testWidgets('a hidden page explains and turns the feature back on', (tester) async {
    final c = await pump(tester, const WorkspaceHiddenView(feature: WorkspaceFeature.inventory),
        profile: const WorkspaceProfile(features: {WorkspaceFeature.sales}, at: 5));
    await settle(tester);
    expect(find.text('هذي الميزة مخفية'), findsOneWidget);
    await tester.tap(find.byKey(const Key('ws-enable')));
    await settle(tester);
    expect(c.read(workspaceProfileProvider).has(WorkspaceFeature.inventory), isTrue);
    expect(c.read(workspaceProfileProvider).has(WorkspaceFeature.sales), isTrue);
  });

  testWidgets('offline: the change applies at once and is sent later', (tester) async {
    final c = await pump(tester, const WorkspaceCustomizePage());
    api.offline = true;
    await tapSwitch(tester, 'branches');
    await settle(tester);
    expect(c.read(workspaceProfileProvider).has(WorkspaceFeature.branches), isFalse);
    expect(api.saved, isEmpty);
    api.offline = false;
    await tapSwitch(tester, 'employees');
    await settle(tester);
    expect(api.saved.last['workspace_profile']['features'], isNot(contains('branches')));
  });

  test('the newest choice wins between devices', () async {
    SharedPreferences.setMockInitialValues({});
    final n = WorkspaceProfileNotifier('org-1', FakeSettingsApi());
    await n.ready;
    await n.save(const WorkspaceProfile(features: {WorkspaceFeature.sales}));
    final mine = n.state.at;
    await n.adoptSettings({
      'workspace_profile': const WorkspaceProfile(features: {WorkspaceFeature.debts}, at: 1).toJson(),
    });
    expect(n.state.enabled, {WorkspaceFeature.sales});
    await n.adoptSettings({
      'workspace_profile': WorkspaceProfile(features: const {WorkspaceFeature.debts}, at: mine + 10).toJson(),
    });
    expect(n.state.enabled, {WorkspaceFeature.debts});
    // A new device of the same business reads it from the device copy.
    final again = WorkspaceProfileNotifier('org-1', FakeSettingsApi());
    await again.ready;
    expect(again.state.enabled, {WorkspaceFeature.debts});
  });
}
