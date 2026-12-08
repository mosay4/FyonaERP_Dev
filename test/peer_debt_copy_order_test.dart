import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/features/personal/data/peer_store.dart';

/// Owner 08-12e: a merchant device behind on sync publishes an older ledger
/// state with a newer clock — the customer keeps the most advanced copy.
void main() {
  Map<String, Object?> copy(int at, [int? seq]) => {
    'published_us': at,
    'ledger_seq': ?seq,
  };

  test('the ledger position decides before the clock', () {
    // Device A synced through 40 at t=100; device B (behind, at 25) at t=200.
    expect(PeerStore.newerDebtCopy(copy(200, 25), copy(100, 40)), isFalse);
    expect(PeerStore.newerDebtCopy(copy(100, 40), copy(200, 25)), isTrue);
  });

  test('same position: the later publish wins (same as before)', () {
    expect(PeerStore.newerDebtCopy(copy(200, 40), copy(100, 40)), isTrue);
    expect(PeerStore.newerDebtCopy(copy(100, 40), copy(200, 40)), isFalse);
  });

  test('a copy from an older app (no position) compares by time only', () {
    expect(PeerStore.newerDebtCopy(copy(300), copy(100, 40)), isTrue);
    expect(PeerStore.newerDebtCopy(copy(50), copy(100, 40)), isFalse);
    expect(PeerStore.newerDebtCopy(copy(300, 10), copy(100)), isTrue);
  });
}
