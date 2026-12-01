import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/bank_logos/bank_edit_sheet.dart';
import 'package:fyona_flutter/core/bank_logos/bank_logo_engine.dart';
import 'package:fyona_flutter/core/bank_logos/bank_logo_widgets.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

/// The pencil beside the report button (owner, 01-12): name, a picture from
/// the device, the official logo again, or back to the original icon.
class _Remote implements BankLogoRemote {
  final Map<String, Uint8List> logos = {};

  @override
  Future<Uint8List?> logo(String institutionId) async => logos[institutionId];

  @override
  Future<Map<String, dynamic>> lookup(String query, {String? country, bool discover = true}) async =>
      {'institution': null, 'confidence': 0.0, 'candidates': []};
}

Uint8List _jpg() {
  final im = img.Image(width: 400, height: 300);
  img.fill(im, color: img.ColorRgb8(20, 90, 200));
  img.fillRect(im, x1: 50, y1: 50, x2: 200, y2: 200, color: img.ColorRgb8(250, 250, 250));
  return Uint8List.fromList(img.encodeJpg(im));
}

void main() {
  late Directory tmp;
  late BankLogoEngine engine;
  late _Remote remote;
  const scope = 'p:user-1';

  Future<void> pump(WidgetTester tester, {Future<void> Function(String)? onRename}) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(() async {
      await AppLocalizations.preload('ar');
      tmp = await Directory.systemTemp.createTemp('fyona-bank-sheet-');
      remote = _Remote();
      engine = BankLogoEngine(
        remote: remote,
        filesRoot: () async => Directory('${tmp.path}/l'),
        loadAsset: (p) => File(p).readAsString(),
      );
      await engine.load();
    });
    addTearDown(() => tmp.deleteSync(recursive: true));
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(ProviderScope(
      overrides: [bankLogoEngineProvider.overrideWithValue(engine)],
      child: MaterialApp(
        locale: const Locale('ar'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: BankEditSheet(
            scope: scope,
            bankName: 'بنكي',
            defaultIcon: const Icon(Icons.account_balance),
            onRename: onRename,
            pickImage: () async => _jpg(),
          ),
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 25; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('a picture from the device, then back to the original icon', (tester) async {
    await pump(tester);
    expect(find.text('الأيقونة الأصلية'), findsOneWidget);
    expect(find.byKey(const Key('bank-edit-remove')), findsNothing);
    await tester.tap(find.byKey(const Key('bank-edit-pick')));
    await settle(tester);
    expect(engine.appearanceOf(scope, 'بنكي')!.isCustom, isTrue);
    expect(find.text('صورة مخصصة'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('bank-edit-remove')));
    await tester.tap(find.byKey(const Key('bank-edit-remove')));
    await settle(tester);
    expect(engine.appearanceOf(scope, 'بنكي')!.isNone, isTrue);
    expect(find.text('الأيقونة الأصلية'), findsOneWidget);
  });

  testWidgets('re-search lists the official institutions; picking one applies it', (tester) async {
    await pump(tester);
    remote.logos['sa-al-rajhi-bank'] = _jpg();
    await tester.ensureVisible(find.byKey(const Key('bank-edit-search')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('bank-edit-search')));
    await settle(tester);
    expect(find.byKey(const Key('bank-edit-search-panel')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('bank-edit-query')));
    await tester.pump();
    await tester.enterText(find.byKey(const Key('bank-edit-query')), 'الراجحي');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await settle(tester);
    final row = find.byKey(const Key('bank-edit-result-sa-al-rajhi-bank'));
    expect(row, findsOneWidget);
    await tester.ensureVisible(row);
    await tester.tap(row);
    await settle(tester);
    final a = engine.appearanceOf(scope, 'بنكي')!;
    expect(a.institutionId, 'sa-al-rajhi-bank');
    expect(a.manual, isTrue);
  });

  testWidgets('no logo available → it says so and nothing changes (owner, 01-12)', (tester) async {
    await pump(tester);
    await tester.ensureVisible(find.byKey(const Key('bank-edit-search')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('bank-edit-search')));
    await settle(tester);
    await tester.ensureVisible(find.byKey(const Key('bank-edit-query')));
    await tester.pump();
    await tester.enterText(find.byKey(const Key('bank-edit-query')), 'الراجحي');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await settle(tester);
    final row = find.byKey(const Key('bank-edit-result-sa-al-rajhi-bank'));
    await tester.ensureVisible(row);
    await tester.tap(row);
    await settle(tester);
    expect(engine.appearanceOf(scope, 'بنكي'), isNull);
    expect(find.textContaining('ما توفر شعار رسمي'), findsOneWidget);
    expect(find.text('تم اعتماد الشعار الرسمي'), findsNothing);
  });

  testWidgets('rename: every account of the bank, and the picture follows', (tester) async {
    String? renamed;
    await pump(tester, onRename: (n) async => renamed = n);
    await tester.tap(find.byKey(const Key('bank-edit-pick')));
    await settle(tester);
    await tester.enterText(find.byKey(const Key('bank-edit-name')), 'بنكي الجديد');
    await tester.pump();
    await tester.tap(find.byKey(const Key('bank-edit-name-save')));
    await settle(tester);
    expect(renamed, 'بنكي الجديد');
    expect(engine.appearanceOf(scope, 'بنكي الجديد')!.isCustom, isTrue);
    expect(engine.appearanceOf(scope, 'بنكي'), isNull);
  });
}
