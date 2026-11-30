import 'dart:convert';

import 'package:dio/dio.dart';

import '../network/api_client.dart';
import 'import_plan.dart';
import 'import_schema.dart';
import 'import_source.dart';
import 'import_profile.dart';

/// Sara thinks before she answers. The server answers at once and keeps
/// the line alive (a space every few seconds) until her answer, so no
/// proxy cuts her off (owner, 30-11: the QA proxy cut her at 25 s); the
/// wait here is only for silence on the line.
final _saraOptions = Options(receiveTimeout: const Duration(minutes: 4), sendTimeout: const Duration(seconds: 60));

String? _cut(String? v) => v == null ? null : (v.length > 60 ? v.substring(0, 60) : v);

/// The kept-alive answer arrives as text (spaces, then the JSON) or as
/// JSON already read; a failure is {"success": false, …}.
Map<String, dynamic>? _answer(Object? data) {
  Object? d = data;
  if (d is String) {
    try {
      d = jsonDecode(d.trim());
    } catch (_) {
      return null;
    }
  }
  if (d is! Map || d['success'] == false) return null;
  return Map<String, dynamic>.from(d);
}

/// Asks Sara which column is which field. Sends ONLY the column titles and
/// at most 30 sample rows (values cut to 60 characters); the answer is a
/// suggestion the user sees and can change. Any failure returns null and
/// the deterministic mapping stays.
Future<Map<String, String>?> saraImportMapping(ApiClient api, ImportTarget target, ImportTable table) async {
  try {
    final sample = [
      for (final r in await table.sample(30)) [for (final v in r) _cut(v)],
    ];
    final r = await api.post<Map<String, dynamic>>('/ai/import-mapping', data: {
      'target': target.name,
      'columns': table.columns,
      'sample': sample,
    }, options: _saraOptions);
    final m = (r.data?['data'] as Map?)?['mapping'];
    if (m is! Map) return null;
    final fields = {for (final f in importFields[target]!) f.key};
    return {
      for (final e in m.entries)
        if (fields.contains('${e.key}') && table.columns.contains('${e.value}')) '${e.key}': '${e.value}',
    };
  } catch (_) {
    return null;
  }
}

/// Sara's view of the tables: names, columns, at most 5 sample rows, and
/// what the phone MEASURED over every row of every column (how full, how
/// varied, its kind, min / max, its most frequent values) and the links it
/// verified between tables — so she judges a database of any size from
/// all of it, never from its first rows alone. No row beyond the 5
/// samples leaves the phone. Every table goes (30 per request, all of
/// them). Null when Sara is unavailable.
Future<List<Map<String, dynamic>>?> saraImportSchema(ApiClient api, List<TableAnalysis> tables, {List<TableAnalysis>? all}) async {
  if (tables.isEmpty) return const [];
  final out = <Map<String, dynamic>>[];
  final links = await importTableLinks(all ?? tables);
  try {
    for (var i = 0; i < tables.length; i += 30) {
      final chunk = tables.sublist(i, i + 30 > tables.length ? tables.length : i + 30);
      final body = [
        for (final a in chunk)
          {
            'name': a.table.name.length > 120 ? a.table.name.substring(0, 120) : a.table.name,
            'columns': a.table.columns.take(200).toList(),
            'sample': [
              for (final r in await a.table.sample(5)) [for (final v in r.take(200)) _cut(v)],
            ],
            'rows': await a.table.count(),
            'profile': await importColumnProfile(a.table),
            if (links[a.table.name]?.isNotEmpty ?? false) 'links': links[a.table.name],
            if (a.by == 'structure' || a.by == 'user') 'system_role': a.role.name,
            if ((a.by == 'structure' || a.by == 'user') && a.reason != null) 'system_reason': a.reason,
          },
      ];
      final r = await api.post<dynamic>('/ai/import-schema', data: {'tables': body}, options: _saraOptions);
      final list = (_answer(r.data)?['data'] as Map?)?['tables'];
      if (list is! List) return out.isEmpty ? null : out;
      out.addAll([for (final e in list) if (e is Map) Map<String, dynamic>.from(e)]);
    }
    return out;
  } catch (_) {
    return out.isEmpty ? null : out;
  }
}

/// One answer of Sara inside the import window.
class SaraAgentAnswer {
  const SaraAgentAnswer(this.reply, this.ops);
  final String reply;
  final List<Map<String, dynamic>> ops;
}

/// Sends the user's request with the file's OUTLINE (table names, roles,
/// columns, mapping, ≤3 sample rows cut to 60 characters). Null when Sara
/// is unavailable.
Future<SaraAgentAnswer?> saraImportAgent(
  ApiClient api, {
  required String message,
  required String? currency,
  required List<TableAnalysis> tables,
}) async {
  try {
    final outline = [
      for (final a in tables.take(60))
        {
          'name': a.table.name.length > 120 ? a.table.name.substring(0, 120) : a.table.name,
          'role': a.role.name,
          'rows': await a.table.count(),
          'columns': a.table.columns.take(120).toList(),
          'mapping': a.mapping,
          'sample': [
            for (final r in await a.table.sample(3)) [for (final v in r.take(40)) _cut(v)],
          ],
        },
    ];
    final r = await api.post<dynamic>('/ai/import-agent', data: {
      'message': message.length > 800 ? message.substring(0, 800) : message,
      // FYONA's own code (YER_NEW…); none until the user chooses one.
      if (currency != null) 'currency': currency,
      'tables': outline,
    }, options: _saraOptions);
    final d = _answer(r.data)?['data'];
    if (d is! Map) return null;
    return SaraAgentAnswer('${d['reply'] ?? ''}', [
      for (final o in (d['ops'] as List? ?? const []))
        if (o is Map) Map<String, dynamic>.from(o),
    ]);
  } catch (_) {
    return null;
  }
}
