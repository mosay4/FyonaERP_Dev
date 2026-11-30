import 'import_plan.dart';
import 'import_schema.dart';
import 'import_source.dart';

/// What Sara is told about a table besides its first rows: measured on the
/// phone over EVERY row (a database of hundreds of thousands of rows is
/// judged from all of them, and none of those rows is sent).
///
/// Per column: its kind (number · date · key · text · empty), how full it
/// is, how many different values, the smallest / largest and the most
/// frequent ones (cut to 60 characters).
Future<List<Map<String, Object?>>> importColumnProfile(ImportTable t) async {
  final n = t.columns.length > 200 ? 200 : t.columns.length;
  final filled = List.filled(n, 0), numbers = List.filled(n, 0), dates = List.filled(n, 0);
  final freq = List.generate(n, (_) => <String, int>{});
  final capped = List.filled(n, false);
  final min = List<double?>.filled(n, null), max = List<double?>.filled(n, null);
  final minText = List<String?>.filled(n, null), maxText = List<String?>.filled(n, null);
  var rows = 0;
  await for (final r in t.rows()) {
    rows++;
    for (var i = 0; i < n && i < r.length; i++) {
      final v = r[i]?.trim();
      if (v == null || v.isEmpty) continue;
      filled[i]++;
      final d = double.tryParse(importDecimal(v) ?? '');
      if (d != null) {
        numbers[i]++;
        if (min[i] == null || d < min[i]!) min[i] = d;
        if (max[i] == null || d > max[i]!) max[i] = d;
      } else {
        if (importDate(v) != null) dates[i]++;
        if (minText[i] == null || v.compareTo(minText[i]!) < 0) minText[i] = v;
        if (maxText[i] == null || v.compareTo(maxText[i]!) > 0) maxText[i] = v;
      }
      // Distinct values are counted up to 5 000 per column (memory stays
      // small on a huge table; «5000+» is said so).
      final f = freq[i];
      if (f.containsKey(v)) {
        f[v] = f[v]! + 1;
      } else if (f.length < 5000) {
        f[v] = 1;
      } else {
        capped[i] = true;
      }
    }
  }
  String cut(String v) => v.length > 60 ? v.substring(0, 60) : v;
  String num(double d) => d == d.truncateToDouble() && d.abs() < 1e15 ? '${d.toInt()}' : '$d';
  return [
    for (var i = 0; i < n; i++)
      () {
        final f = filled[i];
        final kind = f == 0
            ? 'empty'
            : importIsKey(t.columns[i])
                ? 'key'
                : numbers[i] >= f * .95
                    ? 'number'
                    : dates[i] >= f * .9
                        ? 'date'
                        : 'text';
        final top = (freq[i].entries.toList()..sort((a, b) => b.value.compareTo(a.value))).take(6).map((e) => cut(e.key)).toList();
        return <String, Object?>{
          'name': cut(t.columns[i]),
          'kind': kind,
          'filled': rows == 0 ? 0 : double.parse((f / rows).toStringAsFixed(3)),
          'distinct': capped[i] ? 5001 : freq[i].length,
          if (kind == 'number' && min[i] != null) 'min': num(min[i]!),
          if (kind == 'number' && max[i] != null) 'max': num(max[i]!),
          if (kind != 'number' && minText[i] != null) 'min': cut(minText[i]!),
          if (kind != 'number' && maxText[i] != null) 'max': cut(maxText[i]!),
          'top': top,
        };
      }(),
  ];
}

/// For every table: column → «table.column» it really points at (all of
/// its values found among the other table's keys), checked on the phone.
Future<Map<String, Map<String, String>>> importTableLinks(List<TableAnalysis> all) async {
  // Keys of each table: a column whose values are all different.
  final keys = <ImportTable, (String, Set<String>)>{};
  final values = <ImportTable, Map<String, List<String>>>{};
  for (final a in all) {
    final t = a.table;
    final cols = <String, List<String>>{for (final c in t.columns) c: []};
    var n = 0;
    await for (final r in t.rows()) {
      for (var i = 0; i < t.columns.length && i < r.length; i++) {
        final v = r[i]?.trim();
        if (v != null && v.isNotEmpty) cols[t.columns[i]]!.add(importKey(v));
      }
      if (++n >= 20000) break;
    }
    values[t] = cols;
    for (final c in t.columns) {
      final v = cols[c]!;
      if (v.length == n && n > 1 && v.toSet().length == n && (importIsKey(c) || v.every((x) => RegExp(r'^\d+$').hasMatch(x)))) {
        keys[t] = (c, v.toSet());
        break;
      }
    }
  }
  final out = <String, Map<String, String>>{};
  for (final a in all) {
    final t = a.table;
    for (final c in t.columns) {
      if (keys[t]?.$1 == c) continue;
      final v = values[t]![c]!.where((x) => x != '0').toList();
      if (v.length < 2 || v.every((x) => x == '1')) continue;
      for (final e in keys.entries) {
        if (e.key == t || e.value.$2.length < 2) continue;
        if (v.where(e.value.$2.contains).length / v.length < .98) continue;
        // Named after the other table or its key (never a mere number
        // column that happens to fall in its range).
        final w = importWords(c).split(' ').toSet(), other = {...importWords(e.key.name).split(' '), ...importWords(e.value.$1).split(' ')}
          ..removeAll(const {'id', 'no', 'code', ''});
        if (w.intersection(other).isEmpty && !other.any((o) => o.length >= 3 && importWords(c).contains(o.replaceAll(RegExp(r's$'), '')))) {
          continue;
        }
        (out[t.name] ??= {})[c] = '${e.key.name}.${e.value.$1}';
        break;
      }
    }
  }
  return out;
}
