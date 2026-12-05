import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../shared/providers/current_user_provider.dart';
import '../../../branches/data/branch_api.dart';
import '../../../branches/data/branch_scope.dart';
import '../../../personal/data/merchant_api.dart';
import '../../data/invoice_design_models.dart';
import 'package:fyona_flutter/features/branches/data/branch_epoch.dart';
import '../../../core_business/data/project_settings_api.dart';
import '../../../core_business/data/local_directory/directory_pilot.dart';
import '../../../core_business/data/local_directory/directory_scope.dart';

String invoiceDesignBranchKey(String org, String branch, String id) =>
    'biz_invoice_design_v2_${org}_${branch}_$id';

/// Business invoice-design presets (paper + thermal + returns). Separate from
/// Personal. The merchant's registered phone is used as the default company
/// phone (changeable later from the editor).
class InvoiceDesignNotifier
    extends StateNotifier<Map<String, InvoiceDesignPreset>> {
  InvoiceDesignNotifier(this._ref) : super(const {}) {
    load();
  }

  final Ref _ref;

  static const _ids = [
    'paper',
    'thermal',
    'thermal58',
    'return_paper',
    'return_thermal',
    'return_thermal58',
  ];
  String get _scopeKey =>
      BranchScope.allMode ? 'all' : (BranchScope.branchId ?? 'main');
  String get _org =>
      BranchScope.organizationId ?? _ref.read(currentUserProvider)?.organizationId ?? 'local';
  /// The company's design (before designs were per branch): the starting
  /// point of a branch that has none of its own yet.
  String _key(String id) => 'biz_invoice_design_${_org}_$id';
  /// Each branch has its own design (owner, 05-12 e).
  String? _branchKey(String id) => BranchScope.allMode || BranchScope.branchId == null
      ? null
      : invoiceDesignBranchKey(_org, BranchScope.branchId!, id);

  /// «جميع الفروع» only shows designs; nothing is changed from it.
  bool get readOnly => BranchScope.allMode;
  String _mainKey(String id) => 'biz_invoice_design_main_$id';
  String _legacyKey(String id) => 'biz_invoice_design_$id';

  String get _phone =>
      BranchScope.organizationId != null &&
          BranchScope.organizationId !=
              _ref.read(currentUserProvider)?.organizationId
      ? ''
      : _ref.read(currentUserProvider)?.phone ?? '';

  InvoiceDesignPreset _withPhone(InvoiceDesignPreset p) {
    final ph = _phone.trim();
    if (ph.isEmpty) return p;
    if (p.companyPhone.trim().isEmpty ||
        p.companyPhone == InvoiceDesignPreset.companyPhonePlaceholder) {
      return p.copyWith(companyPhone: ph);
    }
    return p;
  }

  Future<void> load() async {
    final scope = _scopeKey;
    final p = await SharedPreferences.getInstance();
    Map shared = const {};
    Map sharedBranch = const {};
    try {
      final settings = await _ref.read(projectSettingsProvider.future);
      shared = settings['invoice_design'] as Map? ?? const {};
      final branches = settings['branches'];
      final entry = branches is Map ? branches[BranchScope.branchId] : null;
      sharedBranch = (entry is Map ? entry['invoice_design'] as Map? : null) ?? const {};
    } catch (_) {}
    if (!mounted || scope != _scopeKey) return;
    final map = <String, InvoiceDesignPreset>{};
    for (final id in _ids) {
      // This branch's own design first: saved on this device, else the copy
      // another device of the branch shared.
      final bk = _branchKey(id);
      final mine = bk == null ? null : p.getString(bk);
      if (mine != null && mine.isNotEmpty) {
        try {
          map[id] = _withPhone(
            InvoiceDesignPreset.fromJson(jsonDecode(mine) as Map<String, dynamic>),
          );
          continue;
        } catch (_) {}
      }
      if (bk != null && sharedBranch[id] is Map) {
        map[id] = InvoiceDesignPreset.fromJson(
          Map<String, dynamic>.from(sharedBranch[id]),
        );
        continue;
      }
      // This device's saved design wins: it is written first on every
      // change, the server copy only follows (and may lag or fail).
      final local = p.getString(_key(id));
      if (shared[id] is Map && (local == null || local.isEmpty)) {
        map[id] = InvoiceDesignPreset.fromJson(
          Map<String, dynamic>.from(shared[id]),
        );
        continue;
      }
      final own =
          BranchScope.organizationId == null ||
          BranchScope.organizationId ==
              _ref.read(currentUserProvider)?.organizationId;
      final raw =
          p.getString(_key(id)) ??
          (own
              ? (_scopeKey == 'main'
                    ? p.getString(_legacyKey(id))
                    : p.getString(_mainKey(id)))
              : null);
      if (raw != null && raw.isNotEmpty) {
        try {
          map[id] = _withPhone(
            InvoiceDesignPreset.fromJson(
              jsonDecode(raw) as Map<String, dynamic>,
            ),
          );
          continue;
        } catch (_) {}
      }
      map[id] = InvoiceDesignPreset.defaults(id, phone: _phone);
    }
    if (!mounted || scope != _scopeKey) return;
    state = map;
    // Best-effort: sync the current paper design so a linked party sees the
    // merchant's real A4 artwork (403 for personal accounts → ignored).
    // Loading never pushes device-local identity/design into another company.
  }

  InvoiceDesignPreset getPreset(String templateId) => _withPhone(
    state[templateId] ??
        InvoiceDesignPreset.defaults(templateId, phone: _phone),
  );

  /// Saves on this device first (owner, 02-12: saving never failed because
  /// the server copy did). The shared copy for linked parties / staff is
  /// best-effort and may come later.
  Future<void> savePreset(InvoiceDesignPreset preset) async {
    if (readOnly) return; // «جميع الفروع»: nothing changes from here
    final p = await SharedPreferences.getInstance();
    final branch = BranchScope.branchId;
    final bk = _branchKey(preset.templateId);
    await p.setString(bk ?? _key(preset.templateId), jsonEncode(preset.toJson()));
    if (mounted) state = {...state, preset.templateId: preset};
    try {
      await _ref.read(projectSettingsApiProvider).save(bk == null
          ? {'invoice_design': {preset.templateId: preset.toJson()}}
          : {
              'branch_invoice_design': {
                'branch_id': branch,
                'design': {preset.templateId: preset.toJson()},
              },
            });
    } catch (_) {}
  }

  Future<void> resetToDefaults(String templateId) async {
    final preset = InvoiceDesignPreset.defaults(templateId, phone: _phone);
    await savePreset(preset);
  }
}

final invoiceDesignProvider =
    StateNotifierProvider<
      InvoiceDesignNotifier,
      Map<String, InvoiceDesignPreset>
    >((ref) {
      final n = InvoiceDesignNotifier(ref);
      ref.listen(branchEpochProvider, (_, __) => n.load());
      ref.listen(projectSettingsProvider, (_, next) {
        if (next.hasValue) n.load();
      });
      return n;
    });

final invoiceDesignDirtyProvider = StateProvider<bool>((ref) => false);

/// Scoped, restore-only artwork for an opening invoice. Never read the
/// unscoped legacy preference or trigger the connected editor's request.
final localInvoiceDesignProvider = FutureProvider.autoDispose
    .family<Map<String, InvoiceDesignPreset>, DirectoryAccess>((ref, scope) async {
  final prefs = await SharedPreferences.getInstance();
  if (!sameDirectoryScope(scope, ref.read(businessLocalLedgerScopeProvider))) {
    throw const DirectoryAccessDenied();
  }
  final result = <String, InvoiceDesignPreset>{};
  for (final id in InvoiceDesignNotifier._ids) {
    final raw = prefs.getString(
            invoiceDesignBranchKey(scope.workspace.organizationId, scope.branchId, id)) ??
        prefs.getString('biz_invoice_design_${scope.workspace.organizationId}_$id');
    if (raw == null || raw.isEmpty) continue;
    try {
      result[id] = InvoiceDesignPreset.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } on FormatException {
      continue;
    } on TypeError {
      continue;
    }
  }
  return result;
});

/// Set by the design editor while mounted. Lets the bottom navigation offer
/// the same «حفظ وخروج» action without the editor's local state leaking.
Future<void> Function()? invoiceDesignSaveAndExitCallback;

/// Whether a printed invoice carries the QR (and the QR search shows). On a
/// device-ledger branch it is read from this device's saved designs only —
/// the returns/invoices screens never wait on or call the server for it.
/// A design never saved is the default one, which prints the QR.
final invoiceQrPrintedProvider = Provider<bool>((ref) {
  final scope = ref.watch(businessLocalLedgerScopeProvider);
  if (scope != null) {
    final saved = ref.watch(localInvoiceDesignProvider(scope)).value;
    if (saved == null) return true;
    return saved.length < InvoiceDesignNotifier._ids.length || saved.values.any((p) => p.showQR);
  }
  final presets = ref.watch(invoiceDesignProvider);
  if (presets.isEmpty) return true; // the default design prints it
  return presets.values.any((p) => p.showQR);
});
