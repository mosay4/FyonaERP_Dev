import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../accounting_export_writer.dart';
import '../../../features/core_business/data/local_directory/directory_scope.dart';
import '../../../features/core_business/data/local_directory/directory_database.dart';
import '../../../features/branches/data/branch_scope.dart';
import '../../../features/branches/data/branch_api.dart';
import '../../backup/presentation/backup_message.dart';
import '../../../features/core_business/data/local_directory/directory_pilot.dart';
import '../../config/app_config.dart';
import '../../localization/app_localizations.dart';
import '../../media/media_store.dart';
import '../../theme/app_colors.dart';
import '../accounting_export_service.dart';

String _t(String key, [Map<String, dynamic>? p]) => AppLocalizations.t(key, p);
const _font = 'Cairo';

/// Entry card on the Business backup screen (owner of a device ledger).
class AccountingExportEntry extends ConsumerWidget {
  const AccountingExportEntry({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scope = ref.watch(businessLocalLedgerScopeProvider);
    if (scope == null || scope.member) return const SizedBox.shrink();
    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      color: AppColors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: BorderSide(color: AppColors.border)),
      child: ListTile(
        key: const Key('ax-entry'),
        leading: const Icon(Icons.table_view_outlined, color: AppColors.primary),
        title: Text(_t('axTitle'), style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w800)),
        subtitle: Text(_t('axEntrySubtitle'), style: const TextStyle(fontFamily: _font, fontSize: 12)),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const AccountingExportPage())),
      ),
    );
  }
}

/// What to export.
enum ExportKind { balances, all, parts }

/// The parts a user can pick, each with the sheets it holds.
const exportParts = <String, List<String>>{
  'accounts': ['opening_accounts'],
  'parties': ['opening_parties'],
  'stock': ['opening_stock'],
  'documents': ['documents', 'document_lines'],
  'payments': ['payments', 'returns'],
  'movements': ['bank_movements'],
};

const _partIcons = <String, IconData>{
  'accounts': Icons.account_balance_rounded,
  'parties': Icons.people_alt_rounded,
  'stock': Icons.inventory_2_rounded,
  'documents': Icons.receipt_long_rounded,
  'payments': Icons.payments_rounded,
  'movements': Icons.swap_vert_rounded,
};

class AccountingExportPage extends ConsumerStatefulWidget {
  const AccountingExportPage({super.key});
  @override
  ConsumerState<AccountingExportPage> createState() => _AccountingExportPageState();
}

class _AccountingExportPageState extends ConsumerState<AccountingExportPage> {
  DateTime _cutoff = DateTime.now();
  ExportKind _kind = ExportKind.balances;
  final Set<String> _parts = {'parties', 'stock'};
  bool _images = true;
  bool _busy = false;
  ExportFormat _format = ExportFormat.xlsx;
  ExportLayout _layout = ExportLayout.fyona;

  /// Movements of every date, or only from [_from] to the cut-off day.
  bool _range = false;
  DateTime _from = DateTime(DateTime.now().year, DateTime.now().month, 1);

  /// Branches with records on this phone (others are shown as empty).
  Set<String> _withData = const {};

  /// The branches with records on this phone (id → name); null = the one
  /// the user is in. «جميع الفروع»: every one of them in one file.
  Map<String, String> _branches = const {};
  String? _branch; // null: all branches (only offered with more than one)

  @override
  void initState() {
    super.initState();
    _loadBranches();
  }

  Future<void> _loadBranches() async {
    final scope = ref.read(businessLocalLedgerScopeProvider);
    if (scope == null) return;
    try {
      final here = await ref.read(directoryPilotStoreProvider).withSync(scope, (db) => db.branchesWithData());
      final names = <String, String>{};
      try {
        // Online, or the list kept on this phone when offline.
        for (final b in await ref.read(branchApiProvider).list().timeout(const Duration(seconds: 15))) {
          final n = '${b['name'] ?? ''}'.trim();
          if (n.isNotEmpty) names['${b['id']}'] = n;
        }
      } catch (_) {}
      if (BranchScope.branchId != null && (BranchScope.branchName ?? '').isNotEmpty) {
        names.putIfAbsent(BranchScope.branchId!, () => BranchScope.branchName!);
      }
      final all = {...here, scope.branchId};
      var unnamed = 0;
      if (!mounted) return;
      setState(() {
        _withData = here;
        _branches = {
          for (final id in all) id: names[id] ?? _t('axBranchUnnamed', {'n': '${++unnamed}'}),
        };
        // The branch the user is in when it has records; else all of them
        // (or the one that has).
        _branch = here.contains(scope.branchId)
            ? scope.branchId
            : here.length == 1
                ? here.first
                : null;
      });
    } catch (_) {}
  }

  DirectoryAccess _scopeOf(DirectoryAccess base, String id) => DirectoryAccess(
        workspace: base.workspace,
        branchId: id,
        readable: {for (final k in DirectoryPartyKind.values) if (base.canRead(k)) k},
        writable: {for (final k in DirectoryPartyKind.values) if (base.canCreate(k)) k},
        financialCutover: base.financialCutover,
      );

  String get _ext => switch (_format) { ExportFormat.xlsx => 'xlsx', ExportFormat.csv => 'zip', ExportFormat.json => 'json' };
  String get _mime => switch (_format) {
        ExportFormat.xlsx => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        ExportFormat.csv => 'application/zip',
        ExportFormat.json => 'application/json',
      };
  String? _done;
  int _warnings = 0;

  String _day(DateTime d) => '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Set<String>? get _sheets => switch (_kind) {
        ExportKind.all => null,
        ExportKind.balances => {'opening_accounts', 'opening_parties', 'opening_stock'},
        ExportKind.parts => {for (final p in _parts) ...exportParts[p]!},
      };

  bool get _hasStock => _sheets == null || _sheets!.contains('opening_stock');

  Future<void> _pick() async {
    final now = DateTime.now();
    final d = await showDatePicker(context: context, initialDate: _cutoff, firstDate: DateTime(2000), lastDate: now);
    if (d != null) setState(() => _cutoff = d);
  }

  Future<void> _export() async {
    final scope = ref.read(businessLocalLedgerScopeProvider);
    if (scope == null || scope.member) return;
    if (_kind == ExportKind.parts && _parts.isEmpty) return;
    setState(() {
      _busy = true;
      _done = null;
    });
    try {
      final base = await getTemporaryDirectory();
      // One Excel workbook: opens in any accounting program (not a ZIP).
      final name = 'FYONA-${_t('axFile_${_kind.name}')}-${_day(_cutoff)}.$_ext';
      final r = await exportBusinessAccounting(
        store: ref.read(directoryPilotStoreProvider),
        access: scope,
        cutoff: _cutoff,
        arabic: AppLocalizations.currentLanguage == 'ar',
        work: Directory('${base.path}/accounting-export-work'),
        into: File('${base.path}/accounting-export/$name'),
        media: MediaStore.ready,
        images: _images && _hasStock,
        appVersion: AppConfig.appVersion,
        only: _sheets,
        format: _format,
        layout: _layout,
        from: _range ? _from : null,
        branches: _branch == null
            ? [for (final e in _branches.entries) if (_withData.contains(e.key)) (_scopeOf(scope, e.key), e.value)]
            : _branch == scope.branchId
                ? null
                : [(_scopeOf(scope, _branch!), _branches[_branch] ?? '')],
      );
      if (!mounted) return;
      setState(() {
        _done = r.file.path;
        _warnings = r.result.warnings.length;
      });
      await Share.shareXFiles([XFile(r.file.path, mimeType: _mime)], text: name);
    } catch (_) {
      if (mounted) {
        showBackupMessage(context, _t('axFailed'), kind: BackupMessageKind.error);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// One numbered step of the export (a card with its title).
  Widget _step(int n, String title, Widget child) => Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
        decoration: BoxDecoration(
            color: AppColors.surface, borderRadius: BorderRadius.circular(18), border: Border.all(color: AppColors.border)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Container(
              width: 26,
              height: 26,
              alignment: Alignment.center,
              decoration: const BoxDecoration(color: AppColors.primary, shape: BoxShape.circle),
              child: Text('$n', style: const TextStyle(fontFamily: _font, color: Colors.white, fontWeight: FontWeight.w800, height: 1.2)),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(title, style: const TextStyle(fontFamily: _font, fontSize: 15, fontWeight: FontWeight.w800, height: 1.4)),
            ),
          ]),
          const SizedBox(height: 10),
          child,
        ]),
      );

  /// A choice in a step: icon, name (whole), a short note, a radio mark.
  Widget _row(String key, IconData icon, String label, bool on, VoidCallback onTap, {String? note}) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Material(
          color: on ? AppColors.primary.withValues(alpha: .07) : AppColors.background,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            key: Key(key),
            borderRadius: BorderRadius.circular(14),
            onTap: _busy ? null : onTap,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: on ? AppColors.primary : AppColors.border, width: on ? 1.5 : 1),
              ),
              child: Row(children: [
                Icon(icon, color: AppColors.primary, size: 21),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(label, style: const TextStyle(fontFamily: _font, fontSize: 14, fontWeight: FontWeight.w800, height: 1.4)),
                    if (note != null)
                      Text(note, style: TextStyle(fontFamily: _font, fontSize: 11.5, color: AppColors.textSecondary, height: 1.4)),
                  ]),
                ),
                Icon(on ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                    color: on ? AppColors.primary : AppColors.textSecondary),
              ]),
            ),
          ),
        ),
      );

  Widget _dateTile(String key, String label, DateTime d, VoidCallback? onTap) => ListTile(
        key: Key(key),
        contentPadding: const EdgeInsets.symmetric(horizontal: 4),
        leading: const Icon(Icons.event_rounded, color: AppColors.primary),
        title: Text(label, style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w700)),
        subtitle: Text(_day(d), style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w800)),
        trailing: const Icon(Icons.edit_calendar_rounded),
        onTap: onTap,
      );

  Widget _choice(String key, IconData icon, String label, bool on, VoidCallback onTap) => ChoiceChip(
        key: Key(key),
        avatar: Icon(icon, size: 18, color: on ? Colors.white : AppColors.primary),
        label: Text(label, style: TextStyle(fontFamily: _font, fontWeight: FontWeight.w700, color: on ? Colors.white : null)),
        selected: on,
        selectedColor: AppColors.primary,
        showCheckmark: false,
        onSelected: _busy ? null : (_) => onTap(),
      );

  Widget _kindCard(ExportKind k, IconData icon) {
    final on = _kind == k;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: on ? AppColors.primary.withValues(alpha: .07) : AppColors.surface,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          key: Key('ax-kind-${k.name}'),
          borderRadius: BorderRadius.circular(18),
          onTap: _busy ? null : () => setState(() => _kind = k),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: on ? AppColors.primary : AppColors.border, width: on ? 1.6 : 1),
            ),
            child: Row(children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                    color: on ? AppColors.primary : AppColors.primary.withValues(alpha: .10), borderRadius: BorderRadius.circular(13)),
                child: Icon(icon, color: on ? Colors.white : AppColors.primary),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(_t('axKind_${k.name}'), style: const TextStyle(fontFamily: _font, fontSize: 15, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 2),
                  Text(_t('axKindHint_${k.name}'),
                      style: TextStyle(fontFamily: _font, fontSize: 12, color: AppColors.textSecondary, height: 1.4)),
                ]),
              ),
              Icon(on ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                  color: on ? AppColors.primary : AppColors.border),
            ]),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: AppColors.background,
        appBar: AppBar(title: Text(_t('axTitle'), style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w800))),
        body: Column(children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              children: [
                _step(1, _t('axWhat'), Column(children: [
                  _kindCard(ExportKind.balances, Icons.account_balance_wallet_rounded),
                  _kindCard(ExportKind.all, Icons.all_inbox_rounded),
                  _kindCard(ExportKind.parts, Icons.checklist_rounded),
                  AnimatedSize(
                    duration: const Duration(milliseconds: 250),
                    child: _kind != ExportKind.parts
                        ? const SizedBox(width: double.infinity)
                        : Wrap(spacing: 8, runSpacing: 8, children: [
                            for (final p in exportParts.keys)
                              FilterChip(
                                key: Key('ax-part-$p'),
                                avatar: Icon(_partIcons[p], size: 18, color: _parts.contains(p) ? Colors.white : AppColors.primary),
                                label: Text(_t('axPart_$p'),
                                    style: TextStyle(
                                        fontFamily: _font, fontWeight: FontWeight.w700, color: _parts.contains(p) ? Colors.white : null)),
                                selected: _parts.contains(p),
                                selectedColor: AppColors.primary,
                                showCheckmark: false,
                                onSelected: _busy ? null : (v) => setState(() => v ? _parts.add(p) : _parts.remove(p)),
                              ),
                          ]),
                  ),
                ])),
                if (_branches.length > 1)
                  _step(2, _t('axBranch'), Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    _row('ax-branch-all', Icons.hub_rounded, _t('axAllBranches'), _branch == null,
                        () => setState(() => _branch = null)),
                    for (final e in _branches.entries)
                      _row('ax-branch-${e.key}', Icons.storefront_rounded, e.value, _branch == e.key,
                          () => setState(() => _branch = e.key),
                          note: _withData.contains(e.key) ? null : _t('axBranchEmpty')),
                  ])),
                _step(_branches.length > 1 ? 3 : 2, _t('axPeriod'), Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  _row('ax-period-all', Icons.all_inclusive_rounded, _t('axPeriodAll'), !_range, () => setState(() => _range = false)),
                  _row('ax-period-range', Icons.date_range_rounded, _t('axPeriodRange'), _range, () => setState(() => _range = true)),
                  if (_range)
                    _dateTile('ax-from', _t('axFrom'), _from, () async {
                      final d = await showDatePicker(context: context, initialDate: _from, firstDate: DateTime(2000), lastDate: _cutoff);
                      if (d != null) setState(() => _from = d);
                    }),
                  _dateTile('ax-cutoff', _range ? _t('axTo') : _t('axCutoff'), _cutoff, _busy ? null : _pick),
                ])),
                _step(_branches.length > 1 ? 4 : 3, _t('axFormat'), Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  _row('ax-format-xlsx', Icons.grid_on_rounded, 'Excel (.xlsx)', _format == ExportFormat.xlsx,
                      () => setState(() => _format = ExportFormat.xlsx), note: _t('axFormatHint_xlsx')),
                  _row('ax-format-csv', Icons.table_rows_rounded, 'CSV', _format == ExportFormat.csv,
                      () => setState(() => _format = ExportFormat.csv), note: _t('axFormatHint_csv')),
                  _row('ax-format-json', Icons.data_object_rounded, 'JSON', _format == ExportFormat.json,
                      () => setState(() => _format = ExportFormat.json), note: _t('axFormatHint_json')),
                  if (_hasStock)
                    SwitchListTile.adaptive(
                      key: const Key('ax-images'),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                      value: _images,
                      onChanged: _busy ? null : (v) => setState(() => _images = v),
                      secondary: const Icon(Icons.photo_library_rounded, color: AppColors.primary),
                      title: Text(_t('axImages'), style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w700)),
                    ),
                ])),
                // Optional: column names another program's import expects.
                Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                      color: AppColors.surface, borderRadius: BorderRadius.circular(18), border: Border.all(color: AppColors.border)),
                  clipBehavior: Clip.antiAlias,
                  child: Material(
                    color: Colors.transparent,
                    child: ExpansionTile(
                      key: const Key('ax-layout'),
                      shape: const Border(),
                      leading: const Icon(Icons.swap_horiz_rounded, color: AppColors.primary),
                      title: Text(_t('axLayout'), style: const TextStyle(fontFamily: _font, fontWeight: FontWeight.w800)),
                      subtitle: Text(_t('axLayout_${_layout.name}'),
                          style: TextStyle(fontFamily: _font, fontSize: 12, color: AppColors.textSecondary)),
                      childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                      children: [
                        Text(_t('axLayoutHint'), style: TextStyle(fontFamily: _font, fontSize: 12, color: AppColors.textSecondary, height: 1.5)),
                        const SizedBox(height: 8),
                        Wrap(spacing: 8, runSpacing: 8, children: [
                          for (final l in ExportLayout.values)
                            _choice('ax-layout-${l.name}', Icons.check_rounded, _t('axLayout_${l.name}'), _layout == l,
                                () => setState(() => _layout = l)),
                        ]),
                      ],
                    ),
                  ),
                ),
                if (_done != null) ...[
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(color: AppColors.success.withValues(alpha: .08), borderRadius: BorderRadius.circular(16)),
                    child: Row(children: [
                      const Icon(Icons.check_circle_rounded, color: AppColors.success),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(_t('axDone'), style: const TextStyle(fontFamily: _font, color: AppColors.success, fontWeight: FontWeight.w800)),
                          if (_warnings > 0)
                            Text(_t('axWarnings', {'n': _warnings}), style: const TextStyle(fontFamily: _font, fontSize: 12)),
                        ]),
                      ),
                      IconButton(
                        onPressed: () => Share.shareXFiles([XFile(_done!, mimeType: _mime)]),
                        icon: const Icon(Icons.share_rounded, color: AppColors.success),
                      ),
                    ]),
                  ),
                ],
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: SizedBox(
                width: double.infinity,
                height: 56,
                child: FilledButton.icon(
                  key: const Key('ax-run'),
                  style: FilledButton.styleFrom(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18))),
                  onPressed: _busy || (_kind == ExportKind.parts && _parts.isEmpty) ? null : _export,
                  icon: _busy
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.file_download_rounded),
                  label: Text(_busy ? _t('axWorking') : _t('axRun'),
                      style: const TextStyle(fontFamily: _font, fontSize: 16, fontWeight: FontWeight.w800)),
                ),
              ),
            ),
          ),
        ]),
      );
}
