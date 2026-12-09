import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'external_sync/sync_mutation_journal.dart';
import 'external_sync/sync_version.dart';

/// The last revision of a note this device knows another replica also holds,
/// and a snapshot of the note as it was when local edits started from it.
///
/// A local edit is unshared while the journal revision differs from
/// [revisionId]. An incoming revision newer than [revisionId] was then made
/// without seeing that edit, so both must be merged rather than ordered.
/// [ownParentId] is set once this device publishes its own edit: the revision
/// that edit derived from, so a concurrent sibling can be recognized. The
/// snapshot then holds the published edit as captured for publication, and
/// [parentSnapshot] the revision it derived from, the ancestor of a sibling.
class NoteSyncBase {
  NoteSyncBase._(this.row);

  static const table = 'note_sync_base';
  static const snapshotFields = [
    'title',
    'content',
    'labels',
    'color',
    'locked',
    'pinned',
    'trashed',
    'archived',
    'read_only',
    'completed',
    'reminder',
    'attachments',
  ];

  final Map<String, Object?> row;

  String get entityId => row['entity_id'] as String;
  String get revisionId => row['revision_id'] as String;
  String? get ownParentId => row['own_parent_id'] as String?;
  bool get hasSnapshot => row['snapshot'] == 1;

  SyncVersion get version => SyncVersion(
    kind: SyncEntityKind.note,
    entityId: entityId,
    revisionId: revisionId,
    modifiedAtMicros: row['modified_at_micros'] as int,
    deleted: row['deleted'] == 1,
  );

  Map<String, Object?>? get snapshot =>
      hasSnapshot ? _withId(fieldsOf(row)) : null;

  Map<String, Object?>? get parentSnapshot =>
      _withId(_decode(row['parent_snapshot']));

  Map<String, Object?>? _withId(Map<String, Object?>? fields) =>
      fields == null ? null : {'sync_id': entityId, ...fields};

  static Map<String, Object?> fieldsOf(Map<String, Object?> row) => {
    for (final field in snapshotFields) field: row[field],
  };

  static bool _isLocked(Map<String, Object?> row) =>
      row['locked'] == 1 || row['locked'] == true;

  static Map<String, Object?>? _decode(Object? value) =>
      value is String ? Map<String, Object?>.from(json.decode(value)) : null;

  static const _slotColumns = {'parent_snapshot': 'TEXT', 'sent': 'TEXT'};
  static const _sentLimit = 8;

  /// This device's revisions read for publication and not yet known to be
  /// superseded: id and captured fields, oldest first.
  List<Map<String, Object?>> get _sent => [
    if (row['sent'] case final String value)
      for (final entry in json.decode(value) as List)
        Map<String, Object?>.from(entry as Map),
  ];

  /// Whether [revisionId] is a revision this device itself wrote.
  bool isOwn(String revisionId) =>
      revisionId == this.revisionId ||
      _sent.any((entry) => entry['id'] == revisionId);
  static final _columnsReady = Expando<bool>();

  static Future<void> createTable(DatabaseExecutor db) async {
    await db.execute('''
    CREATE TABLE IF NOT EXISTS $table (
      entity_id TEXT PRIMARY KEY,
      revision_id TEXT NOT NULL,
      modified_at_micros INTEGER NOT NULL,
      deleted INTEGER NOT NULL,
      own_parent_id TEXT,
      snapshot INTEGER NOT NULL DEFAULT 0,
      title TEXT, content TEXT, labels TEXT, color TEXT, locked INTEGER,
      pinned INTEGER, trashed INTEGER, archived INTEGER, read_only INTEGER,
      completed INTEGER, reminder TEXT, attachments TEXT,
      parent_snapshot TEXT, sent TEXT)''');
    await _addSlotColumns(db);
    await _forgetLocked(db);
    _columnsReady[db.database] = true;
  }

  static final _forgotten =
      'snapshot = 0, parent_snapshot = NULL, sent = NULL, '
      '${snapshotFields.map((f) => '$f = NULL').join(', ')}';

  /// Drops note content kept for merges of notes that are now locked, so the
  /// PIN protects every copy of their content.
  static Future<void> _forgetLocked(DatabaseExecutor db) async {
    final noteColumns = {
      for (final column in await db.rawQuery('PRAGMA table_info(note)'))
        column['name'],
    };
    final notes =
        noteColumns.contains('sync_id') && noteColumns.contains('locked');
    await db.execute(
      '''UPDATE $table SET $_forgotten
      WHERE locked = 1${notes ? ' OR entity_id IN (SELECT sync_id FROM note WHERE locked = 1)' : ''}''',
    );
  }

  /// Journals installed before locked notes were excluded from snapshots
  /// still copy them, so their triggers are replaced.
  static Future<void> _replaceStaleTriggers(DatabaseExecutor db) async {
    final stale = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'trigger' "
      "AND name = 'replica_note_update' AND sql LIKE '%$table%' "
      "AND sql NOT LIKE '%COALESCE(NEW.locked, 0) != 0%'",
    );
    if (stale.isNotEmpty) await SyncMutationJournal.upgradeChangeTracking(db);
  }

  static Future<void> _addSlotColumns(DatabaseExecutor db) async {
    final present = {
      for (final column in await db.rawQuery('PRAGMA table_info($table)'))
        column['name'],
    };
    for (final entry in _slotColumns.entries) {
      if (present.contains(entry.key)) continue;
      await db.execute(
        'ALTER TABLE $table ADD COLUMN ${entry.key} ${entry.value}',
      );
    }
  }

  /// Trigger SQL run before a local note update replaces the journal row:
  /// while an unlocked note is still at its shared revision, remember its
  /// content. Locking a note forgets every kept copy of its content.
  static String snapshotSql(String old, String updated) =>
      '''UPDATE $table SET snapshot = 1,
        ${snapshotFields.map((f) => '$f = $old.$f').join(', ')}
      WHERE entity_id = $old.sync_id
        AND COALESCE($old.locked, 0) = 0 AND COALESCE($updated.locked, 0) = 0
        AND revision_id = (
          SELECT revision_id FROM ${SyncMutationJournal.table}
          WHERE kind = 'note' AND entity_id = $old.sync_id);
      UPDATE $table SET $_forgotten
      WHERE entity_id = $updated.sync_id AND COALESCE($updated.locked, 0) != 0;''';

  static Future<bool> _installed(
    DatabaseExecutor db, [
    String name = table,
  ]) async {
    final exists = (await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      [name],
    )).isNotEmpty;
    if (exists && name == table && _columnsReady[db.database] != true) {
      _columnsReady[db.database] = true;
      await _addSlotColumns(db);
      await _replaceStaleTriggers(db);
      await _forgetLocked(db);
    }
    return exists;
  }

  static Future<void> seedAcknowledged(DatabaseExecutor db) async {
    final acknowledged = <String>[
      if (await _installed(db, 'replica_acknowledgements'))
        '''EXISTS (SELECT 1 FROM replica_acknowledgements a
          WHERE a.kind = 'note' AND a.entity_id = v.entity_id
            AND a.revision_id = v.revision_id)''',
      if (await _installed(db, 'sync_track'))
        '''(v.deleted = 0 AND EXISTS (SELECT 1 FROM sync_track t
          WHERE t.local_id = CAST(v.local_id AS INTEGER)
            AND t.remote_id = v.entity_id
            AND t.status = 'synced' AND t.action = 'upload'))''',
    ];
    if (acknowledged.isEmpty) return;
    await db.execute('''INSERT OR IGNORE INTO $table
      (entity_id, revision_id, modified_at_micros, deleted)
      SELECT v.entity_id, v.revision_id, v.modified_at_micros, v.deleted
      FROM ${SyncMutationJournal.table} v
      WHERE v.kind = 'note' AND (${acknowledged.join(' OR ')})''');
  }

  static Future<NoteSyncBase?> read(
    DatabaseExecutor db,
    String entityId,
  ) async {
    if (!await _installed(db)) return null;
    final rows = await db.query(
      table,
      where: 'entity_id = ?',
      whereArgs: [entityId],
    );
    return rows.isEmpty ? null : NoteSyncBase._(rows.single);
  }

  /// The local note now holds [revision] exactly as another replica wrote it.
  static Future<void> received(
    DatabaseExecutor txn,
    SyncVersion revision,
  ) async {
    if (revision.kind != SyncEntityKind.note || !await _installed(txn)) return;
    await txn.insert(table, {
      'entity_id': revision.entityId,
      'revision_id': revision.revisionId,
      'modified_at_micros': revision.modifiedAtMicros,
      'deleted': revision.deleted ? 1 : 0,
      'own_parent_id': null,
      'snapshot': 0,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Local [revision] was read for publication with fields [row], null for a
  /// deletion. A published edit then serves as the ancestor of later merges,
  /// and the revision is recognized as this device's own when it comes back.
  static Future<void> captured(
    DatabaseExecutor txn,
    SyncVersion revision,
    Map<String, Object?>? row,
  ) async {
    if (revision.kind != SyncEntityKind.note) return;
    final current = await read(txn, revision.entityId);
    if (current == null) return;
    final sent = [
      for (final entry in current._sent)
        if (entry['id'] != revision.revisionId) entry,
      {
        'id': revision.revisionId,
        'fields': row == null || _isLocked(row) ? null : fieldsOf(row),
      },
    ];
    await txn.update(
      table,
      {
        'sent': json.encode(
          sent.length > _sentLimit
              ? sent.sublist(sent.length - _sentLimit)
              : sent,
        ),
      },
      where: 'entity_id = ?',
      whereArgs: [revision.entityId],
    );
  }

  /// [revision], a local edit made from [parentRevisionId], reached a remote
  /// replica. Its captured fields become the snapshot, and the snapshot of
  /// [parentRevisionId] is kept as the ancestor of concurrent siblings.
  static Future<void> published(
    DatabaseExecutor txn,
    SyncVersion revision, {
    required String? parentRevisionId,
  }) async {
    if (revision.kind != SyncEntityKind.note || !await _installed(txn)) return;
    final current = await read(txn, revision.entityId);
    if (current == null) {
      if (parentRevisionId != null) return;
      await txn.insert(table, {
        'entity_id': revision.entityId,
        'revision_id': revision.revisionId,
        'modified_at_micros': revision.modifiedAtMicros,
        'deleted': revision.deleted ? 1 : 0,
        'snapshot': 0,
      });
      return;
    }
    if (current.revisionId == revision.revisionId ||
        current.revisionId != parentRevisionId ||
        revision.compareTo(current.version) <= 0) {
      return;
    }
    final sent = current._sent;
    final index = sent.indexWhere(
      (entry) => entry['id'] == revision.revisionId,
    );
    final captured = index < 0
        ? null
        : (sent[index]['fields'] as Map?)?.cast<String, Object?>();
    await txn.update(
      table,
      {
        'revision_id': revision.revisionId,
        'modified_at_micros': revision.modifiedAtMicros,
        'deleted': revision.deleted ? 1 : 0,
        'own_parent_id': parentRevisionId,
        'parent_snapshot': current.hasSnapshot && !_isLocked(current.row)
            ? json.encode(fieldsOf(current.row))
            : null,
        'snapshot': captured == null ? 0 : 1,
        for (final field in snapshotFields) field: captured?[field],
        'sent': index < 0
            ? current.row['sent']
            : json.encode(sent.sublist(index + 1)),
      },
      where: 'entity_id = ?',
      whereArgs: [revision.entityId],
    );
  }

  /// The revision a new local edit derives from, for publication.
  static Future<String?> parentFor(
    DatabaseExecutor db,
    SyncVersion local,
  ) async {
    final base = await read(db, local.entityId);
    if (base == null || base.revisionId == local.revisionId) return null;
    return base.revisionId;
  }

  /// Whether the [remote] revision must be applied before [local] can replace
  /// it: it is newer, or it was written after the revision [local] was made
  /// from and so has to be merged into it first.
  static bool remoteSupersedes(
    SyncVersion remote,
    SyncVersion local,
    NoteSyncBase? base,
  ) {
    final comparison = remote.compareTo(local);
    if (comparison == 0) return false;
    if (base != null && base.isOwn(remote.revisionId)) return false;
    if (comparison > 0) return true;
    return base != null &&
        base.revisionId != local.revisionId &&
        remote.revisionId != base.revisionId &&
        remote.compareTo(base.version) > 0;
  }

  /// Whether [incoming] was made without seeing this device's current edit.
  ///
  /// [incomingParent] is the revision [incoming] derived from, when known.
  /// [descendsFrom] answers whether a revision reaches another through
  /// revisions that are known but not yet applied. [linear] states that every
  /// incoming revision derives from the last one this device shares, as on a
  /// store whose writers must apply newer revisions before writing.
  ///
  /// The conflict's ancestor is a snapshot only when [incoming] is known to
  /// derive from it; otherwise it is null and the merge keeps both sides.
  static Future<NoteSyncConflict?> detect(
    DatabaseExecutor db,
    SyncVersion incoming, {
    String? incomingParent,
    Future<bool> Function(String revisionId, String ancestorId)? descendsFrom,
    bool linear = false,
  }) async {
    if (incoming.kind != SyncEntityKind.note) return null;
    final base = await read(db, incoming.entityId);
    if (base == null) return null;
    final local = await SyncMutationJournal.current(
      db,
      SyncEntityKind.note,
      incoming.entityId,
    );
    if (local == null ||
        incoming.revisionId == local.revisionId ||
        base.isOwn(incoming.revisionId)) {
      return null;
    }
    Future<bool> reaches(String ancestor) async =>
        incomingParent != null &&
        (incomingParent == ancestor ||
            (descendsFrom != null &&
                await descendsFrom(incomingParent, ancestor)));
    Future<bool> sibling() async {
      final ownParent = base.ownParentId;
      if (ownParent == null || incomingParent == null) return false;
      return !await reaches(base.revisionId) && await reaches(ownParent);
    }

    if (local.revisionId != base.revisionId) {
      if (incoming.compareTo(base.version) <= 0) return null;
      final Map<String, Object?>? ancestor;
      if (incomingParent == null ? linear : await reaches(base.revisionId)) {
        ancestor = base.snapshot;
      } else if (await sibling()) {
        ancestor = base.parentSnapshot;
      } else {
        ancestor = null;
      }
      return NoteSyncConflict._(base, local, ancestor);
    }
    if (base.ownParentId == null ||
        incomingParent == null ||
        incoming.compareTo(local) <= 0 ||
        await reaches(local.revisionId)) {
      return null;
    }
    return NoteSyncConflict._(
      base,
      local,
      await sibling() ? base.parentSnapshot : null,
    );
  }
}

/// A local note edit and an incoming revision made concurrently.
class NoteSyncConflict {
  NoteSyncConflict._(this.base, this.local, this.ancestor);

  final NoteSyncBase base;
  final SyncLocalVersion local;

  /// The note as it was where both edits diverged, or null when unknown.
  final Map<String, Object?>? ancestor;

  /// The conflict still describes the stored note.
  Future<bool> isCurrent(DatabaseExecutor db) async {
    final now = await SyncMutationJournal.current(
      db,
      SyncEntityKind.note,
      local.entityId,
    );
    final stored = await NoteSyncBase.read(db, local.entityId);
    return now?.revisionId == local.revisionId &&
        stored?.revisionId == base.revisionId;
  }
}
