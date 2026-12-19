import 'dart:convert';
import 'dart:typed_data';

import 'package:better_keep/models/note_table.dart';
import 'package:better_keep/utils/quill_config.dart';
import 'package:flutter_quill/quill_delta.dart';
import 'package:uuid/uuid.dart';

class NoteEditorContent {
  const NoteEditorContent(this.title, this.body);

  final String title;
  final List<dynamic> body;

  factory NoteEditorContent.parse(String? raw, {String? fallbackTitle}) {
    var title = fallbackTitle ?? '';
    var body = <dynamic>[];
    if (raw != null && raw.isNotEmpty) {
      final parsed = json.decode(raw) as List<dynamic>;
      var h1Index = -1;
      for (var i = 0; i < parsed.length; i++) {
        final op = parsed[i] as Map<String, dynamic>;
        final insert = op['insert'];
        final attrs = op['attributes'] as Map<String, dynamic>?;
        if ((insert == '\n' || insert == '\\n') && attrs?['header'] == 1) {
          h1Index = i;
          break;
        }
      }
      if (h1Index >= 0) {
        final buffer = StringBuffer();
        for (var i = 0; i < h1Index; i++) {
          final insert = (parsed[i] as Map<String, dynamic>)['insert'];
          if (insert is String) buffer.write(insert);
        }
        title = buffer.toString();
        body = parsed.sublist(h1Index + 1);
      } else {
        body = parsed;
      }
    }
    return NoteEditorContent(
      title,
      documentFromJsonSafe(body).toDelta().toJson(),
    );
  }

  String encode() => json.encode([
    if (title.isNotEmpty) ...[
      {'insert': title},
      {
        'insert': '\n',
        'attributes': {'header': 1},
      },
    ],
    ...body,
  ]);
}

NoteEditorContent mergeNoteEditorContent({
  required NoteEditorContent base,
  required NoteEditorContent local,
  required NoteEditorContent remote,
}) {
  final title = local.title == base.title ? remote.title : local.title;
  final body = mergeNoteDocuments(
    base: base.body,
    local: local.body,
    remote: remote.body,
  );
  return NoteEditorContent(
    title,
    documentFromJsonSafe(body).toDelta().toJson(),
  );
}

List<dynamic> mergeNoteDocuments({
  required List<dynamic> base,
  required List<dynamic> local,
  required List<dynamic> remote,
}) {
  if (_same(local, remote) || _same(base, remote)) return local;
  if (_same(base, local)) return remote;

  final baseLines = _lines(base);
  final localLines = _lines(local);
  final remoteLines = _lines(remote);
  final tokens = <String, int>{};
  List<int> tokenize(List<_Line> lines) => [
    for (final line in lines) tokens.putIfAbsent(line.key, () => tokens.length),
  ];
  final baseTokens = tokenize(baseLines);
  final localMatch = _matches(baseTokens, tokenize(localLines));
  final remoteMatch = _matches(baseTokens, tokenize(remoteLines));

  final edits =
      [
        ..._lineEdits(baseLines.length, localLines, localMatch, true),
        ..._lineEdits(baseLines.length, remoteLines, remoteMatch, false),
      ]..sort((a, b) {
        final order = a.start.compareTo(b.start);
        return order != 0 ? order : a.end.compareTo(b.end);
      });
  final merged = <_Line>[];
  var position = 0;
  for (var i = 0; i < edits.length;) {
    final start = edits[i].start;
    var end = edits[i].end;
    final group = [edits[i++]];
    while (i < edits.length &&
        (edits[i].start < end ||
            (edits[i].start == start && edits[i].end == end))) {
      final edit = edits[i++];
      group.add(edit);
      if (edit.end > end) end = edit.end;
    }
    List<_Line> side(bool local) {
      final result = <_Line>[];
      var cursor = start;
      for (final edit in group.where((edit) => edit.local == local)) {
        result.addAll(baseLines.sublist(cursor, edit.start));
        result.addAll(edit.lines);
        cursor = edit.end;
      }
      return result..addAll(baseLines.sublist(cursor, end));
    }

    merged.addAll(baseLines.sublist(position, start));
    merged.addAll(
      _mergeChunk(baseLines.sublist(start, end), side(true), side(false)),
    );
    position = end;
  }
  merged.addAll(baseLines.sublist(position));
  return Delta.fromJson([for (final line in merged) ...line.ops]).toJson();
}

class _LineEdit {
  const _LineEdit(this.start, this.end, this.lines, this.local);

  final int start;
  final int end;
  final List<_Line> lines;
  final bool local;
}

List<_LineEdit> _lineEdits(
  int baseLength,
  List<_Line> lines,
  List<int> matches,
  bool local,
) {
  final edits = <_LineEdit>[];
  var baseStart = 0, otherStart = 0;
  for (var i = 0; i <= baseLength; i++) {
    final other = i == baseLength ? lines.length : matches[i];
    if (other < 0) continue;
    if (i - baseStart == other - otherStart) {
      for (var line = 0; line < i - baseStart; line++) {
        edits.add(
          _LineEdit(baseStart + line, baseStart + line + 1, [
            lines[otherStart + line],
          ], local),
        );
      }
    } else {
      edits.add(
        _LineEdit(baseStart, i, lines.sublist(otherStart, other), local),
      );
    }
    baseStart = i + 1;
    otherStart = other + 1;
  }
  return edits;
}

List<dynamic> mergeNoteDocumentsWithoutBase({
  required List<dynamic> local,
  required List<dynamic> remote,
}) {
  if (_same(local, remote)) return local;
  final localLines = _lines(local);
  final remoteLines = _lines(remote);
  final tokens = <String, int>{};
  List<int> tokenize(List<_Line> lines) => [
    for (final line in lines) tokens.putIfAbsent(line.key, () => tokens.length),
  ];
  final localTokens = tokenize(localLines);
  final matches = _matches(localTokens, tokenize(remoteLines));
  final common = [
    for (var i = 0; i < localLines.length; i++)
      if (matches[i] >= 0) ...localLines[i].ops,
  ];
  final merged = mergeNoteDocuments(
    base: common.isEmpty
        ? const [
            {'insert': '\n'},
          ]
        : common,
    local: local,
    remote: remote,
  );
  Map<String, int> counts(List<_Line> lines) {
    final result = <String, int>{};
    for (final line in lines) {
      result[line.key] = (result[line.key] ?? 0) + 1;
    }
    return result;
  }

  final inLocal = counts(localLines);
  final inRemote = counts(remoteLines);
  final emitted = <String, int>{};
  final kept = [
    for (final line in _lines(merged))
      if (_keepOccurrence(line.key, emitted, inLocal, inRemote)) ...line.ops,
  ];
  final seen = <String>{};
  return [
    for (final raw in Delta.fromJson(kept).toJson())
      if (_tableData(raw) case final table?
          when table['id'] is String && !seen.add(table['id'] as String))
        {
          ...raw,
          'insert': {
            NoteTableData.type: {...table, 'id': const Uuid().v4()},
          },
        }
      else
        raw,
  ];
}

bool _keepOccurrence(
  String key,
  Map<String, int> emitted,
  Map<String, int> inLocal,
  Map<String, int> inRemote,
) {
  final shown = (emitted[key] ?? 0) + 1;
  emitted[key] = shown;
  final local = inLocal[key] ?? 0;
  final remote = inRemote[key] ?? 0;
  final limit = local > remote ? local : remote;
  return limit == 0 || shown <= limit;
}

class _Line {
  _Line(this.ops) : key = _canonical(ops);

  final List<Map<String, dynamic>> ops;
  final String key;

  int get _tableAt {
    var found = -1;
    for (var i = 0; i < ops.length; i++) {
      if (_tableData(ops[i]) == null) continue;
      if (found >= 0) return -1;
      found = i;
    }
    return found;
  }

  Map<String, dynamic>? get table {
    final index = _tableAt;
    return index < 0 ? null : _tableData(ops[index]);
  }

  _Line withTable(Map<String, dynamic> data) {
    final index = _tableAt;
    return _Line([
      for (var i = 0; i < ops.length; i++)
        if (i == index)
          {
            ...ops[i],
            'insert': {NoteTableData.type: data},
          }
        else
          ops[i],
    ]);
  }
}

List<_Line> _lines(List<dynamic> doc) {
  final lines = <_Line>[];
  var current = <Map<String, dynamic>>[];
  for (final raw in ensureDeltaEndsWithNewline(doc)) {
    final op = Map<String, dynamic>.from(raw as Map);
    final insert = op['insert'];
    if (insert is! String) {
      current.add(op);
      continue;
    }
    final parts = insert.split('\n');
    for (var i = 0; i < parts.length; i++) {
      if (parts[i].isNotEmpty) current.add({...op, 'insert': parts[i]});
      if (i < parts.length - 1) {
        current.add({...op, 'insert': '\n'});
        lines.add(_Line(current));
        current = [];
      }
    }
  }
  if (current.isNotEmpty) lines.add(_Line(current));
  return lines;
}

String _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key.toString()).toList()..sort();
    return '{${keys.map((key) => '${json.encode(key)}:${_canonical(value[key])}').join(',')}}';
  }
  if (value is List) return '[${value.map(_canonical).join(',')}]';
  if (value is double && value.isFinite && value == value.roundToDouble()) {
    return value.toInt().toString();
  }
  return json.encode(value);
}

List<int> _matches(List<int> base, List<int> other) {
  final result = List<int>.filled(base.length, -1);
  var start = 0;
  while (start < base.length &&
      start < other.length &&
      base[start] == other[start]) {
    result[start] = start;
    start++;
  }
  var endBase = base.length, endOther = other.length;
  while (endBase > start &&
      endOther > start &&
      base[endBase - 1] == other[endOther - 1]) {
    endBase--;
    endOther--;
    result[endBase] = endOther;
  }
  final a = base.sublist(start, endBase);
  final c = other.sublist(start, endOther);
  for (final (x, y) in _myers(a, c)) {
    result[start + x] = start + y;
  }
  return result;
}

const _maxEditDistance = 2000;

List<(int, int)> _myers(List<int> a, List<int> b) {
  final n = a.length, m = b.length;
  if (n == 0 || m == 0) return const [];
  final limit = n + m < _maxEditDistance ? n + m : _maxEditDistance;
  final trace = <Int32List>[];
  Int32List? previous;
  var found = -1;
  for (var d = 0; d <= limit && found < 0; d++) {
    final current = Int32List(2 * d + 1);
    for (var k = -d; k <= d; k += 2) {
      int x;
      if (d == 0) {
        x = 0;
      } else if (k == -d ||
          (k != d && previous![k - 1 + d - 1] < previous[k + 1 + d - 1])) {
        x = previous![k + 1 + d - 1];
      } else {
        x = previous![k - 1 + d - 1] + 1;
      }
      var y = x - k;
      while (x < n && y < m && a[x] == b[y]) {
        x++;
        y++;
      }
      current[k + d] = x;
      if (x >= n && y >= m) found = d;
    }
    trace.add(current);
    previous = current;
  }
  if (found < 0) return const [];

  final pairs = <(int, int)>[];
  var x = n, y = m;
  for (var d = found; d > 0; d--) {
    final prior = trace[d - 1];
    final k = x - y;
    final priorK =
        (k == -d || (k != d && prior[k - 1 + d - 1] < prior[k + 1 + d - 1]))
        ? k + 1
        : k - 1;
    final priorX = prior[priorK + d - 1];
    final priorY = priorX - priorK;
    while (x > priorX && y > priorY) {
      x--;
      y--;
      pairs.add((x, y));
    }
    x = priorX;
    y = priorY;
  }
  while (x > 0 && y > 0) {
    x--;
    y--;
    pairs.add((x, y));
  }
  return pairs.reversed.toList();
}

bool _sameLines(List<_Line> a, List<_Line> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].key != b[i].key) return false;
  }
  return true;
}

List<_Line> _mergeChunk(
  List<_Line> base,
  List<_Line> local,
  List<_Line> remote,
) {
  if (_sameLines(local, base)) return remote;
  if (_sameLines(remote, base) || _sameLines(local, remote)) return local;

  final remoteOut = [...remote];
  final localOut = <_Line?>[...local];
  Map<String, int> tableIndex(List<_Line?> lines) {
    final found = <String, int>{};
    final repeated = <String>{};
    for (var i = 0; i < lines.length; i++) {
      final id = lines[i]?.table?['id'];
      if (id is! String) continue;
      if (found.containsKey(id)) repeated.add(id);
      found[id] = i;
    }
    return found..removeWhere((id, _) => repeated.contains(id));
  }

  final baseTables = tableIndex(base);
  final localTables = tableIndex(localOut);
  final remoteTables = tableIndex(remoteOut);
  for (final entry in baseTables.entries) {
    final li = localTables[entry.key];
    final ri = remoteTables[entry.key];
    if (li == null || ri == null) continue;
    final b = base[entry.value].table!;
    final l = localOut[li]!.table!;
    final r = remoteOut[ri].table!;
    final merged = _same(l, b)
        ? r
        : _same(r, b) || _same(l, r)
        ? l
        : _mergeTable(b, l, r);
    if (merged != null) {
      remoteOut[ri] = remoteOut[ri].withTable(merged);
      localOut[li] = null;
    } else {
      localOut[li] = localOut[li]!.withTable({...l, 'id': const Uuid().v4()});
    }
  }

  Map<String, int> counts(Iterable<_Line?> lines) {
    final result = <String, int>{};
    for (final line in lines) {
      if (line != null) result[line.key] = (result[line.key] ?? 0) + 1;
    }
    return result;
  }

  final inBase = counts(base);
  final inLocal = counts(local);
  final output = <_Line>[];
  final emitted = <String, int>{};
  for (final line in remoteOut) {
    final unchangedHere = (inBase[line.key] ?? 0) > 0;
    if (unchangedHere && (inLocal[line.key] ?? 0) == 0) continue;
    output.add(line);
    emitted[line.key] = (emitted[line.key] ?? 0) + 1;
  }
  for (final line in localOut) {
    if (line == null || (inBase[line.key] ?? 0) > 0) continue;
    final shown = emitted[line.key] ?? 0;
    if (shown > 0) {
      emitted[line.key] = shown - 1;
      continue;
    }
    output.add(line);
  }
  return output;
}

bool _same(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key) || !_same(a[key], b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_same(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

Map<String, dynamic>? _tableData(Object? op) {
  if (op is! Map) return null;
  final insert = op['insert'];
  if (insert is! Map || insert[NoteTableData.type] is! Map) return null;
  return Map<String, dynamic>.from(insert[NoteTableData.type] as Map);
}

Map<String, dynamic>? _mergeTable(
  Map<String, dynamic> base,
  Map<String, dynamic> local,
  Map<String, dynamic> remote,
) {
  bool sameShape(Map<String, dynamic> a, Map<String, dynamic> b) =>
      a['rows'] == b['rows'] && a['columns'] == b['columns'];
  bool sameCells(Map<String, dynamic> a, Map<String, dynamic> b) =>
      _same(a['cells'] ?? const {}, b['cells'] ?? const {}) &&
      _same(a['widths'] ?? const {}, b['widths'] ?? const {}) &&
      _same(a['heights'] ?? const {}, b['heights'] ?? const {});

  final localReshaped = !sameShape(base, local);
  final remoteReshaped = !sameShape(base, remote);
  if (localReshaped || remoteReshaped) {
    if (localReshaped && remoteReshaped) return null;
    final reshaped = localReshaped ? local : remote;
    final other = localReshaped ? remote : local;
    return sameCells(base, other) ? reshaped : null;
  }

  Map<String, dynamic> section(Map<String, dynamic> table, String key) =>
      Map<String, dynamic>.from(table[key] as Map? ?? const {});

  final baseCells = section(base, 'cells');
  final localCells = section(local, 'cells');
  final remoteCells = section(remote, 'cells');
  const empty = [
    {'insert': '\n'},
  ];
  final cells = <String, dynamic>{};
  for (final key in {
    ...baseCells.keys,
    ...localCells.keys,
    ...remoteCells.keys,
  }) {
    final merged = mergeNoteDocuments(
      base: List<dynamic>.from(baseCells[key] as List? ?? empty),
      local: List<dynamic>.from(localCells[key] as List? ?? empty),
      remote: List<dynamic>.from(remoteCells[key] as List? ?? empty),
    );
    if (!_same(merged, empty)) cells[key] = merged;
  }

  Map<String, dynamic> sizes(String key) {
    final b = section(base, key);
    final l = section(local, key);
    final r = section(remote, key);
    return {
      for (final index in {...b.keys, ...l.keys, ...r.keys})
        if ((l[index] != b[index] ? l[index] : r[index]) != null)
          index: l[index] != b[index] ? l[index] : r[index],
    };
  }

  return {
    ...base,
    'cells': cells,
    'widths': sizes('widths'),
    'heights': sizes('heights'),
  }..removeWhere((key, value) => value is Map && value.isEmpty);
}
