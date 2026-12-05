import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/core/network/api_client.dart';
import 'package:fyona_flutter/core/theme/app_theme.dart';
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
        theme: AppTheme.lightTheme,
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

  testWidgets('questions: activity → several choices → «كل ما سبق» → saved', (tester) async {
    final c = await pump(tester, const BusinessSetupPage(redo: true));
    // Straight into the questions: no «جميع المميزات» first.
    expect(find.text('وش نوع نشاطك؟'), findsOneWidget);
    expect(find.byKey(const Key('ws-all-features')), findsNothing);
    expect(find.byKey(const Key('ws-exit')), findsOneWidget);
    // Long-press explains an option.
    await tester.longPress(find.byKey(const Key('ws-act-restaurant')));
    await settle(tester);
    expect(find.byKey(const Key('ws-explain')), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await settle(tester);
    await tester.tap(find.byKey(const Key('ws-act-restaurant')));
    await settle(tester);
    // Trade: nothing comes pre-picked and «التالي» waits for a choice.
    expect(find.text('وش تحتاج في البيع والشراء؟'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_rounded), findsNothing);
    expect(tester.widget<FilledButton>(find.byKey(const Key('ws-next'))).onPressed, isNull);
    await tester.tap(find.byKey(const Key('ws-opt-sales')));
    await tester.tap(find.byKey(const Key('ws-opt-purchases')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('ws-next')));
    await settle(tester);
    // Money: «كل ما سبق».
    await tester.tap(find.byKey(const Key('ws-money-all')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('ws-next')));
    await settle(tester);
    // Team: skipped → it keeps both features.
    await tester.tap(find.byKey(const Key('ws-skip')));
    await settle(tester);
    final p = c.read(workspaceProfileProvider);
    expect(p.activity, 'restaurant');
    expect(p.enabled, containsAll([WorkspaceFeature.sales, WorkspaceFeature.purchases,
        WorkspaceFeature.debts, WorkspaceFeature.reconciliation,
        WorkspaceFeature.employees, WorkspaceFeature.branches]));
    expect(p.enabled, isNot(contains(WorkspaceFeature.inventory)));
    expect(p.enabled, isNot(contains(WorkspaceFeature.returns)));
    expect(api.saved.single['branch_workspace_profile']['profile']['activity'], 'restaurant');
    expect(tester.takeException(), isNull);
  });

  testWidgets('«تخطي» skips one question, never the whole customization', (tester) async {
    final c = await pump(tester, const BusinessSetupPage(redo: true));
    await tester.tap(find.byKey(const Key('ws-skip'))); // activity
    await settle(tester);
    expect(find.text('وش تحتاج في البيع والشراء؟'), findsOneWidget);
    await tester.tap(find.byKey(const Key('ws-skip'))); // trade
    await settle(tester);
    expect(find.text('كيف تتعامل مع الفلوس والعملاء؟'), findsOneWidget);
    expect(api.saved, isEmpty);
    await tester.tap(find.byKey(const Key('ws-skip')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('ws-skip')));
    await settle(tester);
    // Nothing answered → every feature.
    expect(c.read(workspaceProfileProvider).showsEverything, isTrue);
  });

  testWidgets('✕ leaves the questions with every feature', (tester) async {
    final c = await pump(tester, const BusinessSetupPage(redo: true),
        profile: const WorkspaceProfile(features: {WorkspaceFeature.sales}, at: 1));
    await tester.tap(find.byKey(const Key('ws-exit')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('ws-exit-ok')));
    await settle(tester);
    expect(c.read(workspaceProfileProvider).showsEverything, isTrue);
  });

  testWidgets('the bottom buttons are whole (app theme, small phone)', (tester) async {
    await pump(tester, const BusinessSetupPage(redo: true));
    await tester.tap(find.byKey(const Key('ws-act-grocery')));
    await settle(tester);
    for (final k in ['ws-back', 'ws-next']) {
      final r = tester.getRect(find.byKey(Key(k)));
      expect(r.height, greaterThanOrEqualTo(52), reason: k);
      expect(r.bottom, lessThanOrEqualTo(640), reason: k);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('«تخطي» is at the top corner, the bar is back + enter (owner, 04-12)',
      (tester) async {
    await pump(tester, const BusinessSetupPage(redo: true));
    await tester.tap(find.byKey(const Key('ws-act-grocery')));
    await settle(tester);
    final skip = tester.getRect(find.byKey(const Key('ws-skip')));
    final exit = tester.getRect(find.byKey(const Key('ws-exit')));
    final back = tester.getRect(find.byKey(const Key('ws-back')));
    expect(skip.top, lessThan(back.top - 200), reason: 'in the app bar, not the bottom bar');
    expect((skip.center.dy - exit.center.dy).abs(), lessThan(4), reason: 'same row as ✕');
    final rtl = Directionality.of(tester.element(find.byKey(const Key('ws-skip')))) ==
        TextDirection.rtl;
    expect(rtl ? skip.left < exit.left : skip.left > exit.left, isTrue,
        reason: 'opposite ✕ (left in Arabic)');
    expect(skip.height, greaterThanOrEqualTo(44));
    // The bottom bar holds exactly «رجوع» and «التالي / الدخول».
    final bar = find.ancestor(of: find.byKey(const Key('ws-next')), matching: find.byType(Row));
    expect(find.descendant(of: bar.first, matching: find.byKey(const Key('ws-skip'))), findsNothing);
    expect(find.descendant(of: bar.first, matching: find.byKey(const Key('ws-back'))), findsOneWidget);
  });

  testWidgets('customization from Sara: the switch is highlighted and works', (tester) async {
    final c = await pump(tester, const WorkspaceCustomizePage(focus: WorkspaceFeature.inventory),
        profile: WorkspaceProfile(
            features: WorkspaceFeature.values.toSet()..remove(WorkspaceFeature.inventory), at: 5));
    await settle(tester);
    expect(c.read(workspaceProfileProvider).has(WorkspaceFeature.inventory), isFalse);
    expect(find.byKey(const Key('ws-feature-inventory')), findsOneWidget);
    // Opened from Sara: that row shows its details; others stay short.
    expect(find.byKey(const Key('ws-details-inventory')), findsOneWidget);
    expect(find.byKey(const Key('ws-details-sales')), findsNothing);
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
    // The summary is one short line with its content (no empty block).
    expect(tester.getSize(find.byKey(const Key('ws-summary'))).height, lessThan(80));
    expect(find.text('1 / 9 ظاهرة'), findsOneWidget);
    // Details only when a row is tapped.
    expect(find.byKey(const Key('ws-details-sales')), findsNothing);
    await tester.tap(find.byKey(const Key('ws-feature-sales')));
    await settle(tester);
    expect(find.byKey(const Key('ws-details-sales')), findsOneWidget);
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
    expect(api.saved.last['branch_workspace_profile']['profile']['features'], isNot(contains('branches')));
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

  group('per branch (owner, 05-12 e)', () {
    tearDown(() {
      BranchScope.branchId = null;
      BranchScope.allMode = false;
    });

    test('a change in one branch never reaches another branch', () async {
      SharedPreferences.setMockInitialValues({});
      final api = FakeSettingsApi();
      final b1 = WorkspaceProfileNotifier('org-1', api, branch: 'b1');
      await b1.ready;
      await b1.save(const WorkspaceProfile(features: {WorkspaceFeature.sales}));
      expect(api.saved.single['branch_workspace_profile']['branch_id'], 'b1');
      final b2 = WorkspaceProfileNotifier('org-1', api, branch: 'b2');
      await b2.ready;
      expect(b2.state.showsEverything, isTrue);
      final again = WorkspaceProfileNotifier('org-1', api, branch: 'b1');
      await again.ready;
      expect(again.state.enabled, {WorkspaceFeature.sales});
    });

    test('«جميع الفروع» is read-only and shows what any branch shows', () async {
      SharedPreferences.setMockInitialValues({});
      final api = FakeSettingsApi();
      for (final (b, f) in [('b1', WorkspaceFeature.sales), ('b2', WorkspaceFeature.debts)]) {
        final n = WorkspaceProfileNotifier('org-1', api, branch: b);
        await n.ready;
        await n.save(WorkspaceProfile(features: {f}));
      }
      final all = WorkspaceProfileNotifier('org-1', api, allMode: true);
      await all.ready;
      expect(all.state.enabled, {WorkspaceFeature.sales, WorkspaceFeature.debts});
      final sent = api.saved.length;
      await all.save(const WorkspaceProfile(features: {WorkspaceFeature.returns}));
      expect(api.saved.length, sent, reason: 'nothing is sent from all branches');
      final b1 = WorkspaceProfileNotifier('org-1', api, branch: 'b1');
      await b1.ready;
      expect(b1.state.enabled, {WorkspaceFeature.sales}, reason: 'no branch changed');
    });

    test('the customization screen is locked in «جميع الفروع»', () {
      BranchScope.allMode = true;
      final c = ProviderContainer();
      addTearDown(c.dispose);
      expect(c.read(canCustomizeWorkspaceProvider), isFalse);
    });

    test('another device of the branch: the newest branch choice wins', () async {
      SharedPreferences.setMockInitialValues({});
      final n = WorkspaceProfileNotifier('org-1', FakeSettingsApi(), branch: 'b1');
      await n.ready;
      await n.save(const WorkspaceProfile(features: {WorkspaceFeature.sales}));
      final mine = n.state.at;
      Map<String, dynamic> remote(int at, WorkspaceFeature f) => {
            'branches': {
              'b1': {'workspace_profile': WorkspaceProfile(features: {f}, at: at).toJson()},
              'b2': {'workspace_profile': WorkspaceProfile(features: const {WorkspaceFeature.returns}, at: mine + 99).toJson()},
            },
          };
      await n.adoptSettings(remote(1, WorkspaceFeature.debts));
      expect(n.state.enabled, {WorkspaceFeature.sales});
      await n.adoptSettings(remote(mine + 10, WorkspaceFeature.debts));
      expect(n.state.enabled, {WorkspaceFeature.debts});
    });

    test('an existing company customization seeds each branch once', () async {
      SharedPreferences.setMockInitialValues({
        'workspace_profile_v1_org-1':
            jsonEncode(const WorkspaceProfile(features: {WorkspaceFeature.sales}, at: 3).toJson()),
      });
      final b1 = WorkspaceProfileNotifier('org-1', FakeSettingsApi(), branch: 'b1');
      await b1.ready;
      expect(b1.state.enabled, {WorkspaceFeature.sales});
      await b1.save(const WorkspaceProfile(features: {WorkspaceFeature.debts}));
      final b2 = WorkspaceProfileNotifier('org-1', FakeSettingsApi(), branch: 'b2');
      await b2.ready;
      expect(b2.state.enabled, {WorkspaceFeature.sales}, reason: 'b1 did not change b2');
    });
  });
}
