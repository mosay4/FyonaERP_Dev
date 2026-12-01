import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../branches/data/branch_epoch.dart';
import '../../branches/data/branch_scope.dart';
import '../../core_business/data/project_settings_api.dart';
import '../../employees/data/employee_permissions.dart';
import '../../employees/presentation/providers/employee_providers.dart';
import '../../../shared/providers/current_user_provider.dart';
import '../domain/workspace_features.dart';

/// The business section's customization, Local-First: read at once from the
/// device, shared with the owner's devices and the employees through the
/// business settings (`workspace_profile`), the newest change winning.
/// Offline changes wait on the device and are sent when the connection is
/// back.
class WorkspaceProfileNotifier extends StateNotifier<WorkspaceProfile> {
  WorkspaceProfileNotifier(this._org, this._api, {DateTime Function()? clock})
      : _clock = clock ?? DateTime.now,
        super(WorkspaceProfile.all) {
    _ready = _init();
  }

  final String? _org;
  final ProjectSettingsApi? _api;
  final DateTime Function() _clock;
  late final Future<void> _ready;
  bool _loaded = false;

  Future<void> get ready => _ready;
  bool get loaded => _loaded;

  String get _key => 'workspace_profile_v1_${_org ?? '-'}';
  String get _pendingKey => 'workspace_profile_pending_v1_${_org ?? '-'}';

  Future<void> _init() async {
    if (_org == null) {
      _loaded = true;
      return;
    }
    final sp = await SharedPreferences.getInstance();
    final raw = sp.getString(_key);
    if (raw != null) {
      try {
        if (mounted) state = WorkspaceProfile.fromJson(jsonDecode(raw));
      } catch (_) {}
    }
    _loaded = true;
    if (sp.getBool(_pendingKey) ?? false) unawaited(_push());
  }

  /// The business settings changed somewhere (another device / employee
  /// view refresh): adopt them when newer than ours.
  Future<void> adoptSettings(Map<String, dynamic> settings) async {
    await _ready;
    final raw = settings['workspace_profile'];
    if (raw is! Map) return;
    final remote = WorkspaceProfile.fromJson(raw);
    if (remote.at <= state.at) {
      // Ours is newer: make sure it reaches the others.
      final sp = await SharedPreferences.getInstance();
      if (remote.at < state.at && (sp.getBool(_pendingKey) ?? false)) unawaited(_push());
      return;
    }
    if (!mounted) return;
    state = remote;
    final sp = await SharedPreferences.getInstance();
    await sp.setString(_key, jsonEncode(remote.toJson()));
  }

  /// Saves [p] on the device at once, then shares it.
  Future<void> save(WorkspaceProfile p) async {
    await _ready;
    final stamped = WorkspaceProfile(
      features: p.features == null ? null : WorkspaceRules.normalize(p.features!),
      activity: p.activity,
      answers: p.answers,
      at: _clock().millisecondsSinceEpoch,
    );
    if (mounted) state = stamped;
    final sp = await SharedPreferences.getInstance();
    await sp.setString(_key, jsonEncode(stamped.toJson()));
    await sp.setBool(_pendingKey, true);
    await _push();
  }

  Future<bool> _push() async {
    final api = _api;
    if (api == null || _org == null) return false;
    try {
      await api.save({'workspace_profile': state.toJson()});
      final sp = await SharedPreferences.getInstance();
      await sp.setBool(_pendingKey, false);
      return true;
    } catch (_) {
      return false; // offline: sent on the next change or settings refresh
    }
  }
}

String? _workspaceOrg(Ref ref) =>
    BranchScope.organizationId ?? ref.watch(currentUserProvider)?.organizationId;

final workspaceProfileProvider =
    StateNotifierProvider<WorkspaceProfileNotifier, WorkspaceProfile>((ref) {
  ref.watch(branchEpochProvider);
  final org = _workspaceOrg(ref);
  final notifier = WorkspaceProfileNotifier(org, ref.watch(projectSettingsApiProvider));
  final unlisten = notifier.addListener((p) => WorkspaceVisibility.current = p);
  ref.onDispose(unlisten);
  // No request here: screens read the device copy. The app's background
  // check (MainShell, online) hands the shared settings to adoptSettings.
  return notifier;
});

/// Shown by the customization (does not look at employee permissions).
final workspaceAllowsProvider = Provider.family<bool, String>(
    (ref, key) => WorkspaceRules.allows(ref.watch(workspaceProfileProvider), key));

/// The one switch for the business UI: the employee may AND the merchant
/// shows it. Data providers keep using [employeeCanProvider], so hiding a
/// feature never changes balances, reports or accounting.
final businessVisibleProvider = Provider.family<bool, String>((ref, key) =>
    ref.watch(employeeCanProvider(key)) && ref.watch(workspaceAllowsProvider(key)));

/// Only the account owner (or an employee with full rights) customizes.
final canCustomizeWorkspaceProvider = Provider<bool>((ref) {
  if (ref.watch(employeeWorkspaceCompanyProvider) == null) return true;
  return employeeHasFullAccess(ref.watch(employeePermissionsProvider));
});
