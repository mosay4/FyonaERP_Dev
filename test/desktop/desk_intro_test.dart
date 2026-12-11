import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/desktop/desk_intro.dart';

void main() {
  test('the computer intro shows once every 3 days', () {
    final now = DateTime(2026, 12, 11, 10);
    expect(DeskIntroGate.due(null, now), isTrue);
    expect(
      DeskIntroGate.due(now.subtract(const Duration(hours: 5)), now),
      isFalse,
    );
    expect(
      DeskIntroGate.due(now.subtract(const Duration(days: 2, hours: 23)), now),
      isFalse,
    );
    expect(
      DeskIntroGate.due(now.subtract(const Duration(days: 3)), now),
      isTrue,
    );
  });
}
