import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/help/catalog/help_catalog.dart';
import 'package:fyona_flutter/core/help/catalog/help_registry.dart';
import 'package:fyona_flutter/core/help/help_detector.dart';
import 'package:fyona_flutter/core/help/help_target.dart';
import 'package:fyona_flutter/core/localization/app_localizations.dart';
import 'package:fyona_flutter/features/inventory/presentation/widgets/falcon_ambient.dart';

import '../test_utils.dart';

void main() {
  setUpAll(() => ensureTestLocalization('ar'));

  const cases = {
    'inv.falcon': 'o.inv.falcon',
    'inv.falcon.category': 'o.inv.falconCategory',
    'inv.falcon.product': 'o.inv.falconProduct',
  };
  for (final dark in [false, true]) {
  for (final c in cases.entries) {
  testWidgets('falcon ${c.key} has its own long-press explanation (dark: $dark)', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: dark ? ThemeData.dark() : ThemeData.light(),
      locale: const Locale('ar'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: Builder(builder: (context) => Scaffold(
        appBar: AppBar(actions: [
          HelpTarget(id: c.key, child: IconButton(
            tooltip: AppLocalizations.of(context).translate('invFalcon'),
            onPressed: () {},
            icon: const FalconMark(26),
          )),
        ]),
      )),
    ));
    await tester.pump(const Duration(milliseconds: 200));
    final at = tester.getCenter(find.byType(FalconMark));
    final view = tester.view;
    final probe = HelpDetector.probeAt(at,
            viewId: view.viewId, screen: view.physicalSize / view.devicePixelRatio)
        .probe;
    expect(probe, isNotNull, reason: 'falcon not detected as a target');
    final m = HelpCatalog(HelpRegistry.all).resolve(probe!, route: '/inventory', arabic: true);
    expect(m?.entry.id, c.value, reason: 'probe: tooltips=${probe.tooltips}');
    expect(m!.entry.arHow, isNotEmpty);
  });
  }
  }
}
