import 'dart:io';

import '../../features/core_business/data/local_directory/directory_database.dart';
import '../../features/core_business/data/local_directory/directory_pilot.dart';
import '../../features/core_business/data/local_directory/directory_scope.dart';
import '../media/media_store.dart';
import 'accounting_export_writer.dart';

/// Result of an accounting export: the Excel workbook and what it proved.
typedef AccountingExportFile = ({File file, BusinessExportResult result});

/// Exports one Business branch's accounting at a cut-off day into ONE
/// Excel workbook (.xlsx): a sheet per table, the product pictures inside
/// the stock sheet, and a «File details» sheet. Read-only; owner only (the
/// export holds every balance of the branch).
Future<AccountingExportFile> exportBusinessAccounting({
  required DirectoryPilotStore store,
  required DirectoryAccess access,
  required DateTime cutoff,
  required bool arabic,
  required Directory work,
  required File into,
  MediaStore? media,
  bool images = true,
  String appVersion = '',
  Set<String>? only,
  ExportFormat format = ExportFormat.xlsx,
  ExportLayout layout = ExportLayout.fyona,
  /// Several branches in one file (each row says its branch); null: [access]
  /// alone. Each is (its access, its name).
  List<(DirectoryAccess, String)>? branches,
  /// Movements (documents, lines, payments, returns, account movements)
  /// from this day on; null: every date. Balances stay at [cutoff].
  DateTime? from,
}) async {
  if (access.member || !access.financialCutover) throw const DirectoryAccessDenied();
  final targets = branches ?? [(access, '')];
  if (targets.any((b) => b.$1.member || !b.$1.financialCutover || b.$1.workspace.storageId != access.workspace.storageId)) {
    throw const DirectoryAccessDenied();
  }
  final multi = targets.length > 1;
  if (await work.exists()) await work.delete(recursive: true);
  await work.create(recursive: true);
  // Only the parts asked for (final balances, all, or chosen parts); with
  // several branches every row starts with its branch.
  final sheets = {
    for (final e in businessExportSheets.entries)
      if (only == null || only.contains(e.key)) e.key: [if (multi) 'branch', ...e.value],
  };
  if (sheets.isEmpty) throw ArgumentError('nothing to export');
  if (!sheets.containsKey('opening_stock')) images = false;
  final writer = AccountingExportWriter(
      work: work, sheets: sheets, numeric: businessExportNumeric, arabic: arabic, format: format, layout: layout);
  var branchName = '';
  final since = from == null ? null : '${from.year.toString().padLeft(4, '0')}-${from.month.toString().padLeft(2, '0')}-${from.day.toString().padLeft(2, '0')}';
  final dropped = <String>{}; // documents before [from]: their lines and payments too
  Future<void> emit(String sheet, List<Object?> row) async {
    if (!sheets.containsKey(sheet)) return;
    if (since != null) {
      final cols = businessExportSheets[sheet]!;
      final dateCol = cols.indexOf('date') >= 0 ? cols.indexOf('date') : cols.indexOf('date_time');
      final docCol = cols.indexOf('document_id');
      if (dateCol >= 0 && dateCol < row.length) {
        final d = '${row[dateCol] ?? ''}';
        if (d.isNotEmpty && d.compareTo(since) < 0) {
          if (sheet == 'documents' && docCol >= 0) dropped.add('${row[docCol]}');
          return;
        }
      } else if (docCol >= 0 && docCol < row.length && dropped.contains('${row[docCol]}')) {
        return;
      }
    }
    await writer.add(sheet, multi ? [branchName, ...row] : row);
  }

  String name(String ref, String productId) {
    final f = images ? media?.fileOf(ref) : null;
    return f == null ? '' : 'images/$productId.${_ext(f)}';
  }

  try {
    BusinessExportResult? result;
    final perBranch = <String, Object?>{};
    for (final (scope, label) in targets) {
      branchName = label;
      final grant = BusinessLedgerAccess(scope, {BusinessLedgerAction.readBank, BusinessLedgerAction.readDebt});
      final r = await store.withLedger(grant, () => scope,
          (l) => l.exportAccounting(grant, cutoff: cutoff, emit: emit, imageName: name));
      if (multi) perBranch[label.isEmpty ? scope.branchId : label] = r.toJson();
      if (result == null) {
        result = r;
      } else {
        result.warnings.addAll(r.warnings);
        result.images.addAll(r.images);
      }
    }
    result!;
    final files = <String, File>{};
    var missing = 0;
    var unsupported = 0;
    for (final e in result.images.entries) {
      final f = media?.fileOf(e.key);
      if (e.value.isEmpty || f == null) {
        if (images) missing++;
        continue;
      }
      // Excel shows PNG, JPEG and GIF pictures only.
      if (!const {'png', 'jpg', 'gif'}.contains(_ext(f))) {
        unsupported++;
        continue;
      }
      files[e.value] = f;
    }
    if (missing > 0) result.warnings.add('images_not_on_device: $missing');
    if (unsupported > 0) result.warnings.add('images_not_shown_in_excel: $unsupported');
    await into.parent.create(recursive: true);
    if (await into.exists()) await into.delete();
    final file = await writer.finish(into, {
      'format': 'fyona.accounting-export.v2 (xlsx)',
      'app_version': appVersion,
      'generated_at': DateTime.now().toUtc().toIso8601String(),
      'scope': {'organization': access.workspace.organizationId, 'branch': access.branchId},
      'language': arabic ? 'ar' : 'en',
      'parts': sheets.keys.toList(),
      'layout': layout.name,
      if (since != null) 'from': since,
      ...result.toJson(),
      if (multi) 'branches': perBranch,
      'definitions': {
        'balance_cutoff': 'today\'s balance with every later movement taken back (end of the cut-off day, device time)',
        'remaining_cutoff': 'document total minus payments and returns dated on or before the cut-off',
        'quantity_cutoff': 'today\'s stock minus stock movements after the cut-off',
        'money': 'decimal, 2 places, in the row currency',
        'warnings': 'documents edited, deleted or cancelled after the cut-off (today\'s figures kept)',
      },
    }, files: files);
    return (file: file, result: result);
  } finally {
    if (await work.exists()) await work.delete(recursive: true);
  }
}

String _ext(File f) {
  try {
    final raf = f.openSync();
    final h = raf.readSync(12);
    raf.closeSync();
    if (h.length >= 3 && h[0] == 0xFF && h[1] == 0xD8) return 'jpg';
    if (h.length >= 4 && h[0] == 0x89 && h[1] == 0x50 && h[2] == 0x4E && h[3] == 0x47) return 'png';
    if (h.length >= 12 && h[0] == 0x52 && h[1] == 0x49 && h[8] == 0x57 && h[9] == 0x45) return 'webp';
    if (h.length >= 3 && h[0] == 0x47 && h[1] == 0x49 && h[2] == 0x46) return 'gif';
  } catch (_) {}
  return 'bin';
}
