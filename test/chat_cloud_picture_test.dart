// Owner 07-12h: pictures sent from the camera/gallery showed the broken tile
// and did not open — SecureImage read the encrypted cloud reference
// (`fyc:…`) as a file path. The kept device copy must be shown.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/services/media/chat_media_store.dart';
import 'package:fyona_flutter/shared/widgets/secure_image.dart';

// A 1x1 transparent PNG.
const _png = <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
];

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('chat_pic');
    ChatMediaStore.debugFolder = dir;
  });
  tearDown(() {
    ChatMediaStore.debugFolder = null;
    dir.deleteSync(recursive: true);
  });

  testWidgets('a chat picture by cloud reference shows its device copy', (
    tester,
  ) async {
    final ref = 'fyc:11111111-2222-3333-4444-555555555555/'
        '${'a' * 64}.jpg#${'A' * 43}';
    await tester.runAsync(() => ChatMediaStore.save(ref, _png));
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: SecureImage(
            url: ref,
            width: 50,
            height: 50,
            errorBuilder: (_, __, ___) => const Text('broken'),
          ),
        ),
      ),
    );
    for (var i = 0; i < 20 && find.byType(Image).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.text('broken'), findsNothing);
    expect(find.byType(Image), findsOneWidget);
  });
}
