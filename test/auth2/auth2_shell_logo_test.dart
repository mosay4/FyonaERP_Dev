import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/theme/app_colors.dart';
import 'package:fyona_flutter/features/auth/auth2/widgets/auth2_widgets.dart';

String _logo(WidgetTester tester) {
  final image = tester.widget<Image>(find.byType(Image));
  return (image.image as AssetImage).assetName;
}

void main() {
  tearDown(() => AppColors.setLightMode(false));

  // Owner 04-12: the white logo vanished on the light verification screen.
  testWidgets('light background shows the black logo', (tester) async {
    AppColors.setLightMode(true);
    await tester.pumpWidget(const MaterialApp(home: Auth2Shell(child: SizedBox())));
    expect(_logo(tester), 'assets/images/fyona_logo_dark.png');
  });

  testWidgets('dark background keeps the white logo', (tester) async {
    AppColors.setLightMode(false);
    await tester.pumpWidget(const MaterialApp(home: Auth2Shell(child: SizedBox())));
    expect(_logo(tester), 'assets/images/fyona_logo_light.png');
  });
}
