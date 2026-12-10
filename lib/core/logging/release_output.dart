import 'package:flutter/foundation.dart';

/// Production readiness (10-12): in a released app nothing is written to the
/// device log through `debugPrint` — request addresses, a signed-in e-mail,
/// push payloads and text typed to Sara were readable there by anyone with
/// a cable. Debug and profile builds are unchanged, and what the server
/// needs to find a problem (ClientDiagnostics) does not pass through here.
void quietReleaseOutput() {
  if (kReleaseMode) debugPrint = (String? message, {int? wrapWidth}) {};
}
