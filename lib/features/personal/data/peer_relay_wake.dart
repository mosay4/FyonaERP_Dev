import 'package:flutter/foundation.dart';

/// Wakes the peer relay runtime at once (a push from a linked party arrived
/// while the app is open), so the new debt copy is fetched within a second.
abstract final class PeerRelayWake {
  static final ValueNotifier<int> signal = ValueNotifier<int>(0);
  static void poke() => signal.value++;
}
