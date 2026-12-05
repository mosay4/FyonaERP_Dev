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

/// The business section's customization, Local-First and PER BRANCH (owner,
/// 05-12 e): read at once from the device, shared with the owner's devices
/// and the employees through the business settings (`branches.{id}.
/// workspace_profile`), the newest change winning. Offline changes wait on
/// the device and are sent when the connection is back.
///
/// «جميع الفروع» is read-only: it shows what any branch shows (the union of
/// the branches' choices) and never saves.
class WorkspaceProfileNotifier extends StateNotifier<WorkspaceProfile> {
  WorkspaceProfileNotifier(this._org, this._api,
      {DateTime Function()? clock, String? branch, bool allMode = false})
      : _clock = clock ?? DateTime.now,
        _branch = branch,
        _all = allMode,
        super(WorkspaceProfile.all) {
    _ready = _init();
  }

  final String? _org;
  final String? _branch;
  final bool _all;
  final ProjectSettingsApi? _api;
  final DateTime Function() _clock;
  late final Future<void> _ready;
  bool _loaded = false;

  Future<void> get ready => _ready;
  bool get loaded => _loaded;

  /// Saving is refused in «جميع الفروع».
  bool get readOnly => _all;

  String get _legacyKey => 'workspace_profile_v1_${_org ?? '-'}';
  String get _prefix => 'workspace_profile_v2_${_org ?? '-'}_';
  String get _key => '$_prefix${_branch ?? '-'}';
  String get _pendingKey => 'workspace_profile_pending_v2_${_org ?? '-'}_${_branch ?? '-'}';

  static WorkspaceProfile? _decode(String? raw) {
    if (raw == null) return null;
    try {
      return WorkspaceProfile.fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  /// What «جميع الفروع» shows: a feature any branch shows.
  static WorkspaceProfile union(Iterable<WorkspaceProfile> profiles) {
    final list = profiles.toList();
    if (list.isEmpty || list.any((p) => p.features == null)) {
      return WorkspaceProfile(at: list.fold(0, (a, p) => p.at > a ? p.at : a));
    }
    return WorkspaceProfile(
      features: {for (final p in list) ...p.features!},
      at: list.fold(0, (a, p) => p.at > a ? p.at : a),
    );
  }

  WorkspaceProfile _allBranches(SharedPreferences sp) {
    final branches = [
      for (final k in sp.getKeys())
        if (k.startsWith(_prefix)) _decode(sp.getString(k)),
    ].whereType<WorkspaceProfile>().toList();
    if (branches.isNotEmpty) return union(branches);
    return _decode(sp.getString(_legacyKey)) ?? WorkspaceProfile.all;
  }

  Future<void> _init() async {
    if (_org == null) {
      _loaded = true;
      return;
    }
    final sp = await SharedPreferences.getInstance();
    if (_all) {
      if (mounted) state = _allBranches(sp);
      _loaded = true;
      return;
    }
    // A branch without its own choice yet starts from the company's earlier
    // (single) customization, so nothing the merchant chose disappears.
    final own = _decode(sp.getString(_key));
    final start = own ?? _decode(sp.getString(_legacyKey));
    if (start != null && mounted) state = start;
    _loaded = true;
    if (!readOnly && (sp.getBool(_pendingKey) ?? false)) unawaited(_push());
  }

  static Map<String, dynamic>? _branchEntry(Map<String, dynamic> settings, String? branch) {
    final branches = settings['branches'];
    if (branch == null || branches is! Map) return null;
    final entry = branches[branch];
    return entry is Map ? Map<String, dynamic>.from(entry) : null;
  }

  /// The business settings changed somewhere (another device / employee
  /// view refresh): adopt them when newer than ours.
  Future<void> adoptSettings(Map<String, dynamic> settings) async {
    await _ready;
    if (_org == null) return;
    final sp = await SharedPreferences.getInstance();
    if (_all) {
      // Keep every branch's copy current, then show their union.
      final branches = settings['branches'];
      if (branches is Map) {
        for (final e in branches.entries) {
          final raw = e.value is Map ? (e.value as Map)['workspace_profile'] : null;
          if (raw is! Map || e.key is! String) continue;
          final remote = WorkspaceProfile.fromJson(raw);
          final key = '$_prefix${e.key}';
          final mine = _decode(sp.getString(key));
          if (mine == null || remote.at > mine.at) {
            await sp.setString(key, jsonEncode(remote.toJson()));
          }
        }
      }
      final legacy = settings['workspace_profile'];
      if (legacy is Map && sp.getString(_legacyKey) == null) {
        await sp.setString(_legacyKey, jsonEncode(WorkspaceProfile.fromJson(legacy).toJson()));
      }
      if (mounted) state = _allBranches(sp);
      return;
    }
    // No branch chosen: the company-level choice is this one's own.
    final raw = _branch == null
        ? settings['workspace_profile']
        : _branchEntry(settings, _branch)?['workspace_profile'];
    final hasOwn = sp.getString(_key) != null;
    if (raw is! Map) {
      // No choice for this branch on the server yet: the company's earlier
      // one seeds a branch that has nothing of its own.
      final legacy = settings['workspace_profile'];
      if (!hasOwn && legacy is Map) {
        final seed = WorkspaceProfile.fromJson(legacy);
        await sp.setString(_legacyKey, jsonEncode(seed.toJson()));
        if (mounted && seed.at > state.at) state = seed;
      } else if (hasOwn && (sp.getBool(_pendingKey) ?? false)) {
        unawaited(_push());
      }
      return;
    }
    final remote = WorkspaceProfile.fromJson(raw);
    if (hasOwn && remote.at <= state.at) {
      // Ours is newer: make sure it reaches the others.
      if (remote.at < state.at && (sp.getBool(_pendingKey) ?? false)) unawaited(_push());
      return;
    }
    if (!mounted) return;
    state = remote;
    await sp.setString(_key, jsonEncode(remote.toJson()));
  }

  /// Saves [p] for this branch on the device at once, then shares it.
  /// Nothing is saved from «جميع الفروع».
  Future<void> save(WorkspaceProfile p) async {
    await _ready;
    if (readOnly || _org == null) return;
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
    if (api == null || _org == null || readOnly) return false;
    try {
      final sp = await SharedPreferences.getInstance();
      final mine = _decode(sp.getString(_key)) ?? state;
      await api.save({
        'branch_workspace_profile': {'branch_id': _branch, 'profile': mine.toJson()},
      });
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
  final notifier = WorkspaceProfileNotifier(
    org,
    ref.watch(projectSettingsApiProvider),
    branch: BranchScope.allMode ? null : BranchScope.branchId,
    allMode: BranchScope.allMode,
  );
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
  ref.watch(branchEpochProvider);
  // «جميع الفروع» is read-only: each branch is customized on its own.
  if (BranchScope.allMode) return false;
  if (ref.watch(employeeWorkspaceCompanyProvider) == null) return true;
  return employeeHasFullAccess(ref.watch(employeePermissionsProvider));
});
