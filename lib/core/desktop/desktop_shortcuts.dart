import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Keyboard shortcuts of the computer edition (owner 11-12): two keys
/// together open a screen or do an action. The merchant sees them in
/// Profile → «اختصارات الكمبيوتر», changes any of them, or turns one (or
/// all) off. Saved on this computer.
enum DesktopAction {
  newSale,
  newPurchase,
  newSaleReturn,
  newPurchaseReturn,
  closeSession,
  nextSession,
  home,
  invoices,
  customers,
  suppliers,
  inventory,
  banks,
  debts,
  reports,
  employees,
  toggleMenu,
  shortcuts,
}

/// One key combination: Ctrl/Alt/Shift + a key.
class DesktopKeys {
  const DesktopKeys(
    this.key, {
    this.ctrl = true,
    this.alt = false,
    this.shift = false,
  });

  final LogicalKeyboardKey key;
  final bool ctrl;
  final bool alt;
  final bool shift;

  bool matches(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final hw = HardwareKeyboard.instance;
    return event.logicalKey == key &&
        hw.isControlPressed == ctrl &&
        hw.isAltPressed == alt &&
        hw.isShiftPressed == shift;
  }

  /// «Ctrl + N».
  String get label => [
    if (ctrl) 'Ctrl',
    if (alt) 'Alt',
    if (shift) 'Shift',
    _keyName(key),
  ].join(' + ');

  static String _keyName(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.tab) return 'Tab';
    if (key == LogicalKeyboardKey.backslash) return '\\';
    final label = key.keyLabel;
    return label.length == 1 ? label.toUpperCase() : label;
  }

  Map<String, dynamic> toJson() => {
    'k': key.keyId,
    'c': ctrl,
    'a': alt,
    's': shift,
  };

  static DesktopKeys? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['k'];
    if (id is! int) return null;
    final key = LogicalKeyboardKey.findKeyByKeyId(id);
    if (key == null) return null;
    return DesktopKeys(
      key,
      ctrl: raw['c'] == true,
      alt: raw['a'] == true,
      shift: raw['s'] == true,
    );
  }

  /// A key alone (no Ctrl/Alt) would steal typing in invoice fields.
  bool get usable => ctrl || alt;

  @override
  bool operator ==(Object other) =>
      other is DesktopKeys &&
      other.key == key &&
      other.ctrl == ctrl &&
      other.alt == alt &&
      other.shift == shift;

  @override
  int get hashCode => Object.hash(key, ctrl, alt, shift);
}

const Map<DesktopAction, DesktopKeys> kDesktopDefaultShortcuts = {
  DesktopAction.newSale: DesktopKeys(LogicalKeyboardKey.keyN),
  DesktopAction.newPurchase: DesktopKeys(LogicalKeyboardKey.keyP),
  // The invoice's own key with Shift: its return.
  DesktopAction.newSaleReturn: DesktopKeys(
    LogicalKeyboardKey.keyN,
    shift: true,
  ),
  DesktopAction.newPurchaseReturn: DesktopKeys(
    LogicalKeyboardKey.keyP,
    shift: true,
  ),
  DesktopAction.closeSession: DesktopKeys(LogicalKeyboardKey.keyW),
  DesktopAction.nextSession: DesktopKeys(LogicalKeyboardKey.tab),
  DesktopAction.home: DesktopKeys(LogicalKeyboardKey.keyH),
  DesktopAction.invoices: DesktopKeys(LogicalKeyboardKey.keyI),
  DesktopAction.customers: DesktopKeys(LogicalKeyboardKey.keyK),
  DesktopAction.suppliers: DesktopKeys(LogicalKeyboardKey.keyU),
  DesktopAction.inventory: DesktopKeys(LogicalKeyboardKey.keyG),
  DesktopAction.banks: DesktopKeys(LogicalKeyboardKey.keyB),
  DesktopAction.debts: DesktopKeys(LogicalKeyboardKey.keyD),
  DesktopAction.reports: DesktopKeys(LogicalKeyboardKey.keyR),
  DesktopAction.employees: DesktopKeys(LogicalKeyboardKey.keyE),
  DesktopAction.toggleMenu: DesktopKeys(LogicalKeyboardKey.keyM),
  DesktopAction.shortcuts: DesktopKeys(LogicalKeyboardKey.slash),
};

/// Groups shown on the shortcuts page.
const kDesktopShortcutGroups = <String, List<DesktopAction>>{
  'deskGroupSessions': [
    DesktopAction.newSale,
    DesktopAction.newPurchase,
    DesktopAction.newSaleReturn,
    DesktopAction.newPurchaseReturn,
    DesktopAction.closeSession,
    DesktopAction.nextSession,
  ],
  'deskGroupScreens': [
    DesktopAction.home,
    DesktopAction.invoices,
    DesktopAction.customers,
    DesktopAction.suppliers,
    DesktopAction.inventory,
    DesktopAction.banks,
    DesktopAction.debts,
    DesktopAction.reports,
    DesktopAction.employees,
  ],
  'deskGroupWindow': [DesktopAction.toggleMenu, DesktopAction.shortcuts],
};

String desktopActionLabelKey(DesktopAction a) => 'deskAct_${a.name}';

class DesktopShortcutsState {
  const DesktopShortcutsState({
    required this.enabled,
    required this.keys,
    required this.off,
  });

  /// All shortcuts on/off.
  final bool enabled;
  final Map<DesktopAction, DesktopKeys> keys;

  /// Shortcuts turned off one by one.
  final Set<DesktopAction> off;

  static DesktopShortcutsState get defaults => DesktopShortcutsState(
    enabled: true,
    keys: Map.of(kDesktopDefaultShortcuts),
    off: const {},
  );

  bool isOn(DesktopAction a) => enabled && !off.contains(a);

  /// The action bound to [event], if any is on.
  DesktopAction? actionFor(KeyEvent event) {
    if (!enabled) return null;
    for (final entry in keys.entries) {
      if (!off.contains(entry.key) && entry.value.matches(event))
        return entry.key;
    }
    return null;
  }

  /// Another action already using [keys].
  DesktopAction? conflict(DesktopAction self, DesktopKeys combo) {
    for (final entry in keys.entries) {
      if (entry.key != self && entry.value == combo) return entry.key;
    }
    return null;
  }

  DesktopShortcutsState copyWith({
    bool? enabled,
    Map<DesktopAction, DesktopKeys>? keys,
    Set<DesktopAction>? off,
  }) => DesktopShortcutsState(
    enabled: enabled ?? this.enabled,
    keys: keys ?? this.keys,
    off: off ?? this.off,
  );
}

class DesktopShortcutsNotifier extends StateNotifier<DesktopShortcutsState> {
  DesktopShortcutsNotifier() : super(DesktopShortcutsState.defaults) {
    _load();
  }

  static const _prefKey = 'desktop_shortcuts_v1';

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefKey);
      if (raw == null || !mounted) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final keys = Map.of(kDesktopDefaultShortcuts);
      final saved = data['keys'];
      if (saved is Map) {
        for (final a in DesktopAction.values) {
          final k = DesktopKeys.fromJson(saved[a.name]);
          if (k != null && k.usable) keys[a] = k;
        }
      }
      final off = <DesktopAction>{
        for (final name in (data['off'] as List? ?? const []))
          ...DesktopAction.values.where((a) => a.name == name),
      };
      // A shortcut newer than the saved copy never takes a combination the
      // merchant gave to something else.
      if (saved is Map) {
        for (final a in DesktopAction.values) {
          if (saved[a.name] == null &&
              keys.entries.any((e) => e.key != a && e.value == keys[a])) {
            off.add(a);
          }
        }
      }
      state = DesktopShortcutsState(
        enabled: data['enabled'] != false,
        keys: keys,
        off: off,
      );
    } catch (_) {
      // A damaged saved copy falls back to the defaults.
    }
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefKey,
        jsonEncode({
          'enabled': state.enabled,
          'keys': {
            for (final e in state.keys.entries) e.key.name: e.value.toJson(),
          },
          'off': [for (final a in state.off) a.name],
        }),
      );
    } catch (_) {}
  }

  void setEnabled(bool value) {
    state = state.copyWith(enabled: value);
    _save();
  }

  void setOn(DesktopAction action, bool on) {
    final off = {...state.off};
    on ? off.remove(action) : off.add(action);
    state = state.copyWith(off: off);
    _save();
  }

  /// Binds [combo] to [action]; an action that used it is swapped to the old
  /// combination of [action] (never two actions on one combination).
  void bind(DesktopAction action, DesktopKeys combo) {
    if (!combo.usable) return;
    final keys = Map.of(state.keys);
    final other = state.conflict(action, combo);
    final previous = keys[action];
    keys[action] = combo;
    if (other != null && previous != null) keys[other] = previous;
    state = state.copyWith(keys: keys);
    _save();
  }

  void resetAll() {
    state = DesktopShortcutsState.defaults;
    _save();
  }
}

final desktopShortcutsProvider =
    StateNotifierProvider<DesktopShortcutsNotifier, DesktopShortcutsState>(
      (ref) => DesktopShortcutsNotifier(),
    );
