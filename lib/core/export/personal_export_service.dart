import 'dart:io';

import '../../features/personal/domain/services/backup/backup_snapshot.dart';
import 'accounting_export_writer.dart';

/// The Personal tables a user exports (owner, 02-12: «تصدير القسم الشخصي
/// بالكامل وبياناته»), in this order. Login and cache tables never leave.
const personalExportTables = [
  'personal_bank_accounts',
  'personal_bank_transactions',
  'personal_transactions',
  'personal_wallets',
  'personal_debts',
  'personal_debt_payments',
  'savings_goals',
  'personal_budgets',
  'budget_categories',
  'spending_categories',
  'personal_recurring_transactions',
  'personal_exchange_rates',
];

/// Columns that never go into the file (internal sync bookkeeping).
const _hidden = {'user_id', 'sync_status', 'is_dirty', 'server_version'};

/// Every Personal record in ONE Excel workbook: a sheet per table (its
/// rows as stored), and a «File details» sheet. Read-only.
///
/// [rowsOf] reads a table (tests give their own); by default the active
/// user's encrypted ledger through the same reader the backup uses.
Future<({File file, Map<String, int> rows})> exportPersonalData({
  required bool arabic,
  required Directory work,
  required File into,
  String appVersion = '',
  Future<List<Map<String, dynamic>>> Function(String table)? rowsOf,
}) async {
  final read = rowsOf ?? _liveRows;
  final data = <String, List<Map<String, dynamic>>>{};
  for (final t in personalExportTables) {
    try {
      data[t] = await read(t);
    } catch (_) {
      data[t] = const [];
    }
  }
  final sheets = <String, List<String>>{};
  final numeric = <String>{};
  for (final e in data.entries) {
    final cols = <String>[];
    for (final row in e.value) {
      for (final k in row.keys) {
        if (!_hidden.contains(k) && !cols.contains(k)) cols.add(k);
      }
    }
    if (cols.isEmpty) continue;
    sheets[e.key] = cols;
    for (final c in cols) {
      if (e.value.every((r) => r[c] == null || r[c] is num) && e.value.any((r) => r[c] is num)) numeric.add(c);
    }
  }
  if (sheets.isEmpty) throw const PersonalExportEmpty();
  if (await work.exists()) await work.delete(recursive: true);
  await work.create(recursive: true);
  try {
    final writer = AccountingExportWriter(work: work, sheets: sheets, numeric: numeric, arabic: arabic);
    final counts = <String, int>{};
    for (final e in sheets.entries) {
      for (final row in data[e.key]!) {
        await writer.add(e.key, [for (final c in e.value) row[c]]);
      }
      counts[e.key] = data[e.key]!.length;
    }
    await into.parent.create(recursive: true);
    if (await into.exists()) await into.delete();
    final file = await writer.finish(into, {
      'format': 'fyona.personal-export.v1 (xlsx)',
      'app_version': appVersion,
      'generated_at': DateTime.now().toUtc().toIso8601String(),
      'language': arabic ? 'ar' : 'en',
      'rows': counts,
    });
    return (file: file, rows: counts);
  } finally {
    if (await work.exists()) await work.delete(recursive: true);
  }
}

Future<List<Map<String, dynamic>>> _liveRows(String table) async {
  // The same snapshot reader as the Personal backup (ledger tables).
  final snap = await BackupSnapshotBuilder.readTable(table);
  return snap;
}

class PersonalExportEmpty implements Exception {
  const PersonalExportEmpty();
}
