import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/notifications/data/models/notification_models.dart';

/// Owner 05-12: a notice sent a moment ago showed "3 hours ago" (UTC+3).
void main() {
  test('server times are UTC with or without a zone, and survive the device copy', () {
    final utc = DateTime.utc(2026, 12, 5, 14, 46, 29);
    for (final raw in ['2026-12-05T14:46:29Z', '2026-12-05T14:46:29+00:00', '2026-12-05T14:46:29']) {
      expect(serverTime(raw).toUtc(), utc, reason: raw);
    }
    final item = NotificationItem.fromJson({'id': '1', 'title': 't', 'created_at': '2026-12-05T14:46:29'});
    final copy = NotificationItem.fromJson(item.toJson());
    expect(copy.createdAt.toUtc(), utc);
    expect(item.toJson()['created_at'], endsWith('Z'));
  });
}
