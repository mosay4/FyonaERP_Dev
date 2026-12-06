import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/section_scope.dart';

/// Information Clicker preferences: on/off (the long press is a fixed 2 s).
///
/// Stored PER SECTION (personal / business) so changing them in one section
/// never affects the other. Persisted locally only — never touches
/// notifications, sync or backup.
class HelpClickerSettings {
  final bool enabled;
  final int seconds;
  const HelpClickerSettings({this.enabled = true, this.seconds = 2});

  HelpClickerSettings copyWith({bool? enabled, int? seconds}) =>
      HelpClickerSettings(
        enabled: enabled ?? this.enabled,
        seconds: seconds ?? this.seconds,
      );
}

class HelpClickerNotifier extends Notifier<HelpClickerSettings> {
  static const _kEnabled = 'help_clicker_enabled';
  static const fixedSeconds = 2;

  AppSection _section = AppSection.business;
  String _k(String base) => '${base}_${_section.name}';

  @override
  HelpClickerSettings build() {
    _section = ref.watch(activeSectionProvider);
    _load();
    return const HelpClickerSettings();
  }

  Future<void> _load() async {
    try {
      final sp = await SharedPreferences.getInstance();
      // Section key first, then the legacy global key (migration/back-compat).
      // Owner 06-12: the long press is always 2 seconds (the duration
      // choice was removed; an older saved choice is ignored).
      state = HelpClickerSettings(
        enabled: sp.getBool(_k(_kEnabled)) ?? sp.getBool(_kEnabled) ?? true,
        seconds: fixedSeconds,
      );
    } catch (_) {}
  }

  Future<void> setEnabled(bool value) async {
    state = state.copyWith(enabled: value);
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setBool(_k(_kEnabled), value);
    } catch (_) {}
  }
}

final helpClickerProvider =
    NotifierProvider<HelpClickerNotifier, HelpClickerSettings>(
        HelpClickerNotifier.new);
