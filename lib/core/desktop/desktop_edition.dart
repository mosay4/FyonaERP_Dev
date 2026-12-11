import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

/// The computer (Windows) edition — owner 11-12.
///
/// Same Flutter code, same buttons, screens, storage, printing and sync as
/// the phones. Only three things differ on a computer:
/// * the Business section only (the Personal section does not exist here);
/// * its own «Merchant subscription», priced by the administration (the
///   server answers a computer with that plan — `edition: desktop`);
/// * the large-screen frame: side menu, invoice sessions and shortcuts.
///
/// Phones (Android / iPhone) never enter any of this.
/// Text scale of the full-screen motions (reports, reconciliation) on the
/// computer; 1 on phones.
double get deskTextScale => DesktopEdition.enabled ? 1.35 : 1.0;

abstract final class DesktopEdition {
  static bool? _override;

  /// True on Windows (and the Linux/macOS desktop builds used for checks).
  static bool get enabled {
    final forced = _override;
    if (forced != null) return forced;
    if (kIsWeb) return false;
    try {
      // Widget tests run on the host computer: they test the phone app
      // unless a test turns the computer edition on.
      if (Platform.environment.containsKey('FLUTTER_TEST')) return false;
      return Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    } catch (_) {
      return false;
    }
  }

  /// Test seam (widget tests run on the host desktop platform).
  @visibleForTesting
  static set debugOverride(bool? value) => _override = value;

  /// The server answered for the computer edition (projected status).
  static bool isDesktopStatus(Map<String, dynamic>? status) =>
      status?['edition'] == 'desktop';

  /// The computer part of a status: plan, trial, pending request.
  static Map<String, dynamic> desktopPart(Map<String, dynamic>? status) {
    final value = status?['desktop'];
    return value is Map ? Map<String, dynamic>.from(value) : const {};
  }
}
