import 'dart:convert';

import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_attachment.dart';
import 'package:better_keep/models/note_sync_track.dart';
import 'package:better_keep/services/encrypted_file_storage.dart';
import 'package:better_keep/services/note_content_merge.dart';
import 'package:better_keep/services/note_sync_base.dart';
import 'package:better_keep/services/sync_track_store.dart';
import 'package:better_keep/utils/file_utils.dart';
import 'package:better_keep/utils/logger.dart';
import 'package:better_keep/utils/quill_config.dart';
import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import 'external_sync/portable_sync_codec.dart';
import 'external_sync/sync_version.dart';
import 'external_sync/sync_mutation_journal.dart';

/// Writes the result of a [NoteSyncConflict] as a new local edit on top of
/// the incoming revision, inside the transaction that applied it, so the
/// merged note is published and wins on every replica.
class NoteSyncConflictResolver {
  /// Call after the incoming revision has been written and recorded as
  /// received. [localRow] is the stored note before that write, or null when
  /// the local edit was a deletion. Returns the note when a new edit was
  /// written.
  static Future<Note?> resolve(
    Transaction txn, {
    required NoteSyncConflict conflict,
    required SyncVersion incoming,
    required Map<String, Object?>? localRow,
    required int localId,
  }) async {
    if (localRow == null) return null;
    final rows = await txn.query(
      Note.model,
      where: 'id = ?',
      whereArgs: [localId],
    );
    if (rows.isEmpty) {
      return keepLocal(
        txn,
        localRow: localRow,
        localId: localId,
        after: conflict.local,
      );
    }
    final incomingRow = rows.single;
    ({Map<String, Object?> row, Note note})? merged;
    try {
      merged = await mergeRows(
        ancestor: conflict.ancestor,
        local: localRow,
        incoming: incomingRow,
      );
    } catch (error) {
      if (error is! FormatException && error is! TypeError) rethrow;
      AppLogger.error(
        '[SYNC] Conflict for note $localId cannot be merged',
        error,
      );
    }
    if (merged == null) {
      return conflict.local.compareTo(incoming) > 0
          ? keepLocal(
              txn,
              localRow: localRow,
              localId: localId,
              after: conflict.local,
            )
          : null;
    }
    if (identical(merged.row, incomingRow)) return null;
    await txn.update(
      Note.model,
      merged.row,
      where: 'id = ?',
      whereArgs: [localId],
    );
    await _queue(txn, localId, conflict.local);
    AppLogger.log('[SYNC] Merged concurrent edits of note $localId');
    return merged.note;
  }

  /// Restores the local note over an incoming deletion or an unmergeable
  /// revision, as a new edit so that it is published again.
  static Future<Note> keepLocal(
    Transaction txn, {
    required Map<String, Object?> localRow,
    required int localId,
    required SyncVersion after,
  }) async {
    final row = {
      ...localRow,
      'id': localId,
      'updated_at': _now(localRow['updated_at']),
    };
    final updated = await txn.update(
      Note.model,
      row,
      where: 'id = ?',
      whereArgs: [localId],
    );
    if (updated == 0) await txn.insert(Note.model, row);
    await _queue(txn, localId, after);
    AppLogger.log('[SYNC] Kept the concurrent local edit of note $localId');
    return Note.fromJsonAsync(Map<String, dynamic>.of(row));
  }

  static Future<void> _queue(
    Transaction txn,
    int localId,
    SyncVersion after,
  ) async {
    await txn.rawUpdate(
      '''UPDATE ${SyncMutationJournal.table}
      SET modified_at_micros = MAX(modified_at_micros, ?)
      WHERE kind = 'note' AND entity_id = ? AND local_id = ?''',
      [after.modifiedAtMicros + 1, after.entityId, localId.toString()],
    );
    await SyncTrackStore.queueInTransaction(
      transaction: txn,
      table: NoteSyncTrack.model,
      localId: localId,
      action: 'upload',
    );
    await txn.update(
      NoteSyncTrack.model,
      {'action': 'upload'},
      where: 'local_id = ?',
      whereArgs: [localId],
    );
  }

  static String _now(Object? previous) {
    var now = DateTime.now();
    final last = DateTime.tryParse(previous?.toString() ?? '');
    if (last != null && !now.isAfter(last)) {
      now = last.add(const Duration(milliseconds: 1));
    }
    return now.toIso8601String();
  }

  static bool _locked(Map<String, Object?> row) =>
      row['locked'] == 1 || row['locked'] == true;

  /// The stored row combining both edits, [incoming] itself when the local
  /// edit adds nothing, or null when the note cannot be merged as text.
  static Future<({Map<String, Object?> row, Note note})?> mergeRows({
    required Map<String, Object?>? ancestor,
    required Map<String, Object?> local,
    required Map<String, Object?> incoming,
  }) async {
    if (_locked(local) ||
        _locked(incoming) ||
        (ancestor != null && _locked(ancestor))) {
      return null;
    }
    final r = await Note.fromJsonAsync(
      Map<String, dynamic>.of(incoming),
      strict: true,
    );
    final l = await Note.fromJsonAsync({
      ...incoming,
      ...local,
      'id': incoming['id'],
    }, strict: true);
    final a = ancestor == null
        ? null
        : await Note.fromJsonAsync({
            ...incoming,
            ...ancestor,
            'id': incoming['id'],
          }, strict: true);

    T pick<T>(T Function(Note note) read, [String Function(T value)? key]) {
      final k = key ?? (T value) => '$value';
      final lv = read(l), rv = read(r);
      if (a == null) return rv;
      final av = read(a);
      return k(lv) != k(av) && k(rv) == k(av) ? lv : rv;
    }

    final content = _mergeContent(a, l, r);
    // Moving to Trash also clears pin/archive and enables read-only. Those
    // derived changes must not override the edit that survives the conflict.
    final survivor = l.trashed == r.trashed ? null : (l.trashed ? r : l);
    final pinned = survivor?.pinned ?? pick<bool>((n) => n.pinned);
    final color = pick((n) => n.color, (c) => c.toARGB32().toString());
    final trashed = l.trashed && r.trashed;
    final archived = survivor?.archived ?? pick<bool>((n) => n.archived);
    final readOnly = survivor?.readOnly ?? pick<bool>((n) => n.readOnly);
    final completed = pick((n) => n.completed);
    final reminder = pick(
      (n) => n.reminder,
      (value) => value == null ? '' : json.encode(value.toJson()),
    );
    final mergedLabels = _mergeLabels(a?.labels, l.labels, r.labels);
    final labels = mergedLabels == _labelList(r.labels).join(',')
        ? r.labels ?? ''
        : mergedLabels;
    final attachments = await _mergeAttachments(
      a?.attachments,
      l.attachments,
      r.attachments,
    );
    if ((content.title ?? '') == (r.title ?? '') &&
        content.content == r.content &&
        pinned == r.pinned &&
        color == r.color &&
        trashed == r.trashed &&
        archived == r.archived &&
        readOnly == r.readOnly &&
        completed == r.completed &&
        identical(reminder, r.reminder) &&
        labels == (r.labels ?? '') &&
        identical(attachments, r.attachments)) {
      return (row: incoming, note: r);
    }
    r
      ..title = content.title
      ..content = content.content
      ..pinned = pinned
      ..color = color
      ..trashed = trashed
      ..archived = archived
      ..readOnly = readOnly
      ..completed = completed
      ..reminder = reminder
      ..labels = labels
      ..attachments = attachments
      ..updatedAt = DateTime.parse(_now(incoming['updated_at']));
    final row = {...await r.toJsonAsync(), 'id': incoming['id']}
      ..removeWhere((key, _) => !incoming.containsKey(key));
    return (row: row, note: r);
  }

  static ({String? title, String? content}) _mergeContent(
    Note? a,
    Note l,
    Note r,
  ) {
    if (l.content == r.content && (l.title ?? '') == (r.title ?? '')) {
      return (title: r.title, content: r.content);
    }
    if (a != null && a.content == l.content && a.title == l.title) {
      return (title: r.title, content: r.content);
    }
    if (a != null && a.content == r.content && a.title == r.title) {
      return (title: l.title, content: l.content);
    }
    final header = [a, l, r].any((n) => n != null && _hasHeader(n.content));
    NoteEditorContent parse(Note n) =>
        NoteEditorContent.parse(n.content, fallbackTitle: n.title ?? '');
    final local = parse(l), remote = parse(r);
    final NoteEditorContent merged;
    if (a == null) {
      merged = NoteEditorContent(
        remote.title.isEmpty ? local.title : remote.title,
        documentFromJsonSafe(
          mergeNoteDocumentsWithoutBase(local: local.body, remote: remote.body),
        ).toDelta().toJson(),
      );
    } else {
      merged = mergeNoteEditorContent(
        base: parse(a),
        local: local,
        remote: remote,
      );
    }
    if (merged.title == remote.title &&
        json.encode(merged.body) == json.encode(remote.body)) {
      return (title: r.title, content: r.content);
    }
    return (
      title: merged.title,
      content: header ? merged.encode() : json.encode(merged.body),
    );
  }

  static bool _hasHeader(String? content) {
    if (content == null || content.isEmpty) return false;
    final decoded = json.decode(content);
    if (decoded is! List) throw const FormatException('Invalid note content');
    return decoded.any(
      (op) =>
          op is Map &&
          op['insert'] == '\n' &&
          op['attributes'] is Map &&
          (op['attributes'] as Map)['header'] == 1,
    );
  }

  static List<String> _labelList(String? value) => [
    for (final label in (value ?? '').split(','))
      if (label.trim().isNotEmpty) label.trim(),
  ];

  static String _mergeLabels(String? a, String? l, String? r) {
    final base = _labelList(a), local = _labelList(l), remote = _labelList(r);
    final removed = a == null
        ? const <String>{}
        : base.where((label) => !local.contains(label)).toSet();
    final added = local.where((label) => !base.contains(label));
    final result = [
      for (final label in remote)
        if (!removed.contains(label)) label,
      for (final label in added)
        if (!remote.contains(label)) label,
    ];
    if (a == null) {
      for (final label in local) {
        if (!result.contains(label)) result.add(label);
      }
    }
    return result.join(',');
  }

  /// The same attachment on every device: its id, or the fields stored alike
  /// everywhere, since each device keeps media at its own local paths.
  static String _attachmentKey(NoteAttachment attachment) {
    final value = attachment.toJson();
    if (value['id'] case final String id) return 'id:$id';
    return _attachmentContent(attachment);
  }

  /// What every device stores alike for [attachment], without file paths.
  static String _attachmentContent(NoteAttachment attachment) {
    final value = attachment.toJson();
    final type = value['type'] as String;
    final data = Map<String, dynamic>.from(value['data'] as Map);
    return json.encode([
      type,
      for (final field
          in PortableSyncCodec.portableAttachmentFields[type] ?? const [])
        data[field],
    ]);
  }

  /// Merges attachment lists as sets of identities, and each attachment both
  /// sides hold against its ancestor: a change on one side is kept, a removal
  /// on one side holds unless the other side changed the attachment, and
  /// when both changed it the incoming version is kept. An attachment changed
  /// when its portable fields or the contents of its files differ, because a
  /// stored content hash can predate an edit. Files are read only when this
  /// device changed or removed the attachment, since only then can the
  /// incoming version's files decide the result.
  static Future<List<NoteAttachment>> _mergeAttachments(
    List<NoteAttachment>? a,
    List<NoteAttachment> l,
    List<NoteAttachment> r,
  ) async {
    final base = {for (final item in a ?? const []) _attachmentKey(item): item};
    final local = {for (final item in l) _attachmentKey(item): item};
    final remote = {for (final item in r) _attachmentKey(item): item};
    final fileContents = <String, Future<String>>{};
    Future<String> fileContent(String path) => fileContents[path] ??= () async {
      try {
        final bytes = await readEncryptedBytes(await FileUtils.fixPath(path));
        if (bytes.isNotEmpty) return 'sha256:${sha256.convert(bytes)}';
      } catch (_) {}
      return 'path:$path';
    }();
    List<String?> files(NoteAttachment item) {
      final value = item.toJson();
      final data = Map<String, dynamic>.from(value['data'] as Map);
      return [
        for (final field
            in PortableSyncCodec.localFileFields[value['type']] ?? const [])
          data[field] as String?,
      ];
    }

    Future<bool> changed(NoteAttachment item, NoteAttachment? from) async {
      if (from == null ||
          _attachmentContent(item) != _attachmentContent(from)) {
        return true;
      }
      final mine = files(item), theirs = files(from);
      if (mine.length != theirs.length) return true;
      for (var i = 0; i < mine.length; i++) {
        final path = mine[i], ancestorPath = theirs[i];
        if (path == ancestorPath) continue;
        if (path == null || ancestorPath == null) return true;
        if (await fileContent(path) != await fileContent(ancestorPath)) {
          return true;
        }
      }
      return false;
    }

    final present = <String>{};
    final merged = <NoteAttachment>[];
    for (final item in r) {
      final key = _attachmentKey(item);
      if (!present.add(key)) continue;
      final ancestor = base[key];
      final mine = local[key];
      if (mine == null) {
        if (ancestor == null || await changed(item, ancestor)) merged.add(item);
        continue;
      }
      merged.add(
        ancestor != null &&
                await changed(mine, ancestor) &&
                !await changed(item, ancestor)
            ? mine
            : item,
      );
    }
    for (final item in l) {
      final key = _attachmentKey(item);
      if (remote.containsKey(key) || !present.add(key)) continue;
      final ancestor = base[key];
      if (ancestor == null || await changed(item, ancestor)) merged.add(item);
    }
    final same =
        merged.length == r.length &&
        [for (var i = 0; i < r.length; i++) identical(merged[i], r[i])]
            .every((value) => value);
    return same ? r : merged;
  }
}
