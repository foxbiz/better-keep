import 'dart:math';

import 'package:better_keep/models/app_progress.dart';
import 'package:better_keep/services/note_sync_base.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'sync_revision.dart';

/// Local revisions are captured by SQLite triggers, including writes from
/// imports, notification actions, lock/repair transactions and permanent deletes.
/// Content encryption happens later; the local version guards that preparation.
class SyncMutationJournal {
  static const table = 'replica_local_versions';
  static const unacknowledgedFrom =
      '''
    FROM $table v WHERE NOT EXISTS (
      SELECT 1 FROM replica_acknowledgements a
      WHERE a.scope = ? AND a.connection_id = ? AND a.kind = v.kind
        AND a.entity_id = v.entity_id AND a.revision_id = v.revision_id
    )''';

  static Future<int> pendingNotesForProvider(
    DatabaseExecutor db,
    String scope,
    String replicaId,
  ) async => Sqflite.firstIntValue(
    await db.rawQuery(
      "SELECT COUNT(*) $unacknowledgedFrom AND v.kind = 'note'",
      [scope, replicaId],
    ),
  )!;

  static const guardTable = 'replica_write_guard';
  // Content/attachment byte changes without updated_at are local encryption,
  // hydration or derived-preview maintenance. User edits, locks and protected
  // source repairs advance updated_at; those are the semantic revision boundary.
  static const _sources = {
    SyncEntityKind.note: (
      'note',
      'sync_id',
      'id',
      [
        'title',
        'labels',
        'locked',
        'pinned',
        'trashed',
        'archived',
        'read_only',
        'completed',
        'color',
        'updated_at',
        'reminder',
      ],
    ),
    SyncEntityKind.label: (
      'label',
      'sync_id',
      'id',
      ['name', 'is_system', 'updated_at'],
    ),
    SyncEntityKind.order: (
      'note_sort_context',
      'context_key',
      'context_key',
      ['revision', 'sort_mode', 'updated_at'],
    ),
  };

  static Future<void> install(DatabaseExecutor db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS $table (
      kind TEXT NOT NULL, entity_id TEXT NOT NULL, local_id TEXT NOT NULL,
      revision_id TEXT NOT NULL, modified_at_micros INTEGER NOT NULL,
      deleted INTEGER NOT NULL, change TEXT, PRIMARY KEY(kind, entity_id))''');
    await db.execute('''CREATE INDEX IF NOT EXISTS ${table}_local
      ON $table(kind, local_id)''');
    await db.execute('''CREATE TABLE IF NOT EXISTS $guardTable (
      id INTEGER PRIMARY KEY CHECK(id = 1), depth INTEGER NOT NULL)''');
    await NoteSyncBase.createTable(db);
    for (final entry in _sources.entries) {
      final (source, identity, localId, fields) = entry.value;
      // Individual model tests and older schemas may not have every domain table.
      if (!await _hasTable(db, source)) continue;
      final kind = entry.key.name;
      final snapshot =
          entry.key == SyncEntityKind.note &&
              await _hasColumns(db, source, NoteSyncBase.snapshotFields)
          ? NoteSyncBase.snapshotSql('OLD', 'NEW')
          : '';
      for (final operation in ['INSERT', 'UPDATE', 'DELETE']) {
        final ref = operation == 'DELETE' ? 'OLD' : 'NEW';
        final changes = operation == 'UPDATE'
            ? 'AND (OLD.$identity IS NOT NEW.$identity OR ${fields.map((f) => 'OLD.$f IS NOT NEW.$f').join(' OR ')})'
            : '';
        final change = switch (operation) {
          'INSERT' => "'${NoteChange.created.name}'",
          'DELETE' => "'${NoteChange.deleted.name}'",
          _ when entry.key == SyncEntityKind.note => _noteUpdateChange,
          _ => "'${NoteChange.edited.name}'",
        };
        await db.execute(
          '''CREATE TRIGGER IF NOT EXISTS replica_${kind}_${operation.toLowerCase()}
          AFTER $operation ON $source
          WHEN $ref.$identity IS NOT NULL AND $ref.$identity != ''
            AND NOT EXISTS(SELECT 1 FROM $guardTable WHERE id = 1) $changes
          BEGIN
            ${operation == 'UPDATE' ? snapshot : ''}
            ${_writeSql(kind, '$ref.$identity', '$ref.$localId', operation == 'DELETE', change)}
          END''',
        );
      }
      // Identity corrections must not leave the previous identity live remotely.
      await db.execute(
        '''CREATE TRIGGER IF NOT EXISTS replica_${kind}_identity
        AFTER UPDATE ON $source
        WHEN OLD.$identity IS NOT NULL AND OLD.$identity != ''
          AND OLD.$identity IS NOT NEW.$identity
          AND NOT EXISTS(SELECT 1 FROM $guardTable WHERE id = 1)
        BEGIN ${_writeSql(kind, 'OLD.$identity', 'OLD.$localId', true, "'${NoteChange.deleted.name}'")} END''',
      );
      await _bootstrap(db, entry.key, source, identity, localId);
    }
  }

  static const _triggerOperations = ['insert', 'update', 'delete', 'identity'];

  static Future<int> restoreLostNoteIdentities(DatabaseExecutor db) async {
    if (!await _hasTable(db, table) ||
        !await _hasColumns(db, 'note', const ['id', 'sync_id', 'created_at'])) {
      return 0;
    }
    final tracked = await _hasColumns(db, 'sync_track', const [
      'local_id',
      'remote_id',
    ]);
    final lost = await db.rawQuery(
      """SELECT n.id, n.created_at,
        v.entity_id AS journaled, v.deleted, v.modified_at_micros,
        ${tracked ? """(SELECT t.remote_id FROM sync_track t
          WHERE t.local_id = n.id AND t.remote_id IS NOT NULL
            AND t.remote_id != '' LIMIT 1)""" : 'NULL'} AS tracked
      FROM note n LEFT JOIN $table v ON v.rowid = (
        SELECT rowid FROM $table WHERE kind = 'note'
          AND local_id = CAST(n.id AS TEXT)
        ORDER BY modified_at_micros DESC LIMIT 1)
      WHERE n.sync_id IS NULL OR n.sync_id = ?""",
      [''],
    );
    final queueUploads =
        lost.isNotEmpty &&
        tracked &&
        await _hasColumns(db, 'sync_track', const [
          'action',
          'status',
          'updated_at',
        ]);
    var restored = 0;
    for (final row in lost) {
      final String? identity;
      if (row['journaled'] case final String journaled) {
        final created = DateTime.tryParse(row['created_at']?.toString() ?? '');
        final deletedAt = row['modified_at_micros'];
        identity =
            row['deleted'] == 1 &&
                created != null &&
                deletedAt is int &&
                created.microsecondsSinceEpoch < deletedAt
            ? journaled
            : null;
      } else {
        identity = row['tracked'] as String?;
      }
      if (identity == null || identity.isEmpty) continue;
      final taken = await db.query(
        'note',
        columns: ['id'],
        where: 'sync_id = ?',
        whereArgs: [identity],
        limit: 1,
      );
      if (taken.isNotEmpty) continue;
      if (queueUploads) {
        final conflicts = await db.rawQuery(
          "SELECT 1 FROM sync_track WHERE (local_id = ? AND remote_id IS NOT NULL "
          "AND remote_id != '' AND remote_id != ?) OR (remote_id = ? AND local_id != ?) LIMIT 1",
          [row['id'], identity, identity, row['id']],
        );
        if (conflicts.isNotEmpty) continue;
      }
      final changed = await db.update(
        'note',
        {'sync_id': identity},
        where: "id = ? AND (sync_id IS NULL OR sync_id = '')",
        whereArgs: [row['id']],
      );
      restored += changed;
      if (changed > 0 && queueUploads) {
        final track = {
          'remote_id': identity,
          'action': 'upload',
          'status': 'pending',
          'updated_at': DateTime.now().toIso8601String(),
        };
        if (await db.update(
              'sync_track',
              track,
              where: 'local_id = ?',
              whereArgs: [row['id']],
            ) ==
            0) {
          await db.insert('sync_track', {...track, 'local_id': row['id']});
        }
      }
    }
    return restored;
  }

  static final _noteUpdateChange =
      '''CASE
        WHEN OLD.trashed IS NOT NEW.trashed THEN CASE WHEN NEW.trashed
          THEN '${NoteChange.trashed.name}' ELSE '${NoteChange.restored.name}' END
        WHEN OLD.archived IS NOT NEW.archived THEN CASE WHEN NEW.archived
          THEN '${NoteChange.archived.name}' ELSE '${NoteChange.unarchived.name}' END
        ELSE '${NoteChange.edited.name}' END''';

  /// Journals created before change tracking need the column and replacement
  /// triggers, because [install] only creates missing triggers. A missing
  /// journal is installed with the current schema.
  static Future<void> upgradeChangeTracking(DatabaseExecutor db) async {
    if (await _hasTable(db, table)) {
      final columns = await db.rawQuery('PRAGMA table_info($table)');
      if (!columns.any((column) => column['name'] == 'change')) {
        await db.execute('ALTER TABLE $table ADD COLUMN change TEXT');
      }
    }
    for (final kind in _sources.keys) {
      for (final operation in _triggerOperations) {
        await db.execute(
          'DROP TRIGGER IF EXISTS replica_${kind.name}_$operation',
        );
      }
    }
    await install(db);
  }

  /// The latest local change shared by every given note, or null when they
  /// differ or any note has no recorded change.
  static Future<NoteChange?> commonNoteChange(
    DatabaseExecutor db,
    Iterable<int> localIds,
  ) async {
    if (!await isInstalled(db)) return null;
    final ids = localIds.map((id) => id.toString()).toSet().toList();
    String? common;
    for (var start = 0; start < ids.length; start += 500) {
      final chunk = ids.sublist(start, min(start + 500, ids.length));
      final rows = await db.rawQuery(
        '''SELECT COUNT(DISTINCT local_id) AS notes,
          COUNT(DISTINCT COALESCE(change, '')) AS kinds, MIN(change) AS change
        FROM $table WHERE kind = 'note'
        AND local_id IN (${List.filled(chunk.length, '?').join(', ')})''',
        chunk,
      );
      final row = rows.single;
      final change = row['change'] as String?;
      if (row['notes'] != chunk.length || row['kinds'] != 1 || change == null) {
        return null;
      }
      if (common != null && common != change) return null;
      common = change;
    }
    return NoteChange.parse(common);
  }

  static String _writeSql(
    String kind,
    String id,
    String localId,
    bool deleted,
    String change,
  ) {
    // UTC milliseconds from SQLite's clock, made strictly monotonic per entity.
    // A previous received revision can be ahead of this device's clock.
    const clock =
        "CAST(strftime('%s','now') AS INTEGER) * 1000000 + CAST(substr(strftime('%f','now'),4,3) AS INTEGER) * 1000";
    return '''INSERT OR REPLACE INTO $table
      (kind, entity_id, local_id, revision_id, modified_at_micros, deleted, change)
      VALUES ('$kind', $id, CAST($localId AS TEXT), lower(hex(randomblob(16))),
        MAX($clock, COALESCE((SELECT modified_at_micros + 1 FROM $table
          WHERE kind = '$kind' AND entity_id = $id), 0)), ${deleted ? 1 : 0},
        $change);''';
  }

  static Future<void> _bootstrap(
    DatabaseExecutor db,
    SyncEntityKind kind,
    String source,
    String identity,
    String localId,
  ) async {
    String after = '';
    while (true) {
      final rows = await db.rawQuery(
        '''SELECT s.$identity AS entity_id,
        s.$localId AS local_id, s.updated_at,
        ${kind == SyncEntityKind.order ? 's.revision' : 'NULL'} AS source_revision
        FROM $source s
        LEFT JOIN $table v ON v.kind = ? AND v.entity_id = s.$identity
        WHERE s.$identity > ? AND v.entity_id IS NULL
        ORDER BY s.$identity LIMIT 100''',
        [kind.name, after],
      );
      if (rows.isEmpty) return;
      for (final row in rows) {
        final timestamp =
            DateTime.tryParse(row['updated_at']?.toString() ?? '')
                ?.toUtc()
                .microsecondsSinceEpoch ??
            0;
        await db.insert(table, {
          'kind': kind.name,
          'entity_id': row['entity_id'],
          'local_id': row['local_id'].toString(),
          'revision_id': row['source_revision'] ?? const Uuid().v4(),
          'modified_at_micros': timestamp < 0 ? 0 : timestamp,
          'deleted': 0,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      after = rows.last['entity_id'] as String;
    }
  }

  static Future<SyncLocalVersion?> current(
    DatabaseExecutor db,
    SyncEntityKind kind,
    String entityId,
  ) async {
    if (!await isInstalled(db)) return null;
    final rows = await db.query(
      table,
      where: 'kind = ? AND entity_id = ?',
      whereArgs: [kind.name, entityId],
    );
    return rows.isEmpty ? null : SyncLocalVersion.fromRow(rows.single);
  }

  static Future<List<SyncLocalVersion>> pending(
    DatabaseExecutor db,
    String scope, {
    int limit = 50,
    (String, String)? after,
  }) async {
    final rows = await db.rawQuery(
      '''SELECT v.* FROM $table v
      LEFT JOIN replica_entities e ON e.scope = ? AND e.kind = v.kind AND e.entity_id = v.entity_id
      WHERE (e.revision_id IS NULL OR e.revision_id != v.revision_id)
      AND (? IS NULL OR v.kind > ? OR (v.kind = ? AND v.entity_id > ?))
      ORDER BY v.kind, v.entity_id LIMIT ?''',
      [scope, after?.$1, after?.$1, after?.$1, after?.$2, limit],
    );
    return rows.map(SyncLocalVersion.fromRow).toList();
  }

  static Future<void> received(
    Transaction txn,
    SyncVersion revision,
    String localId,
  ) async {
    if (!await isInstalled(txn)) return;
    await txn.insert(table, {
      'kind': revision.kind.name,
      'entity_id': revision.entityId,
      'local_id': localId,
      'revision_id': revision.revisionId,
      'modified_at_micros': revision.modifiedAtMicros,
      'deleted': revision.deleted ? 1 : 0,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await NoteSyncBase.received(txn, revision);
  }

  static Future<bool> isInstalled(DatabaseExecutor db) => _hasTable(db, table);

  /// Use inside the same transaction as the remote domain write and [received].
  /// Nested suppression is safe; rollback restores both the guard and content.
  static Future<T> withoutCapture<T>(
    Transaction txn,
    Future<T> Function() action,
  ) async {
    if (!await _hasTable(txn, guardTable)) return action();
    await txn.rawInsert('''INSERT INTO $guardTable (id, depth) VALUES (1, 1)
      ON CONFLICT(id) DO UPDATE SET depth = depth + 1''');
    try {
      return await action();
    } finally {
      await txn.rawUpdate(
        'UPDATE $guardTable SET depth = depth - 1 WHERE id = 1',
      );
      await txn.delete(guardTable, where: 'depth = 0');
    }
  }

  static Future<bool> _hasColumns(
    DatabaseExecutor db,
    String table,
    List<String> names,
  ) async {
    final columns = {
      for (final row in await db.rawQuery('PRAGMA table_info($table)'))
        row['name'],
    };
    return names.every(columns.contains);
  }

  static Future<bool> _hasTable(DatabaseExecutor db, String name) async =>
      (await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
        [name],
      )).isNotEmpty;
}

class SyncLocalVersion extends SyncVersion {
  SyncLocalVersion({
    required super.kind,
    required super.entityId,
    required this.localId,
    required super.revisionId,
    required super.modifiedAtMicros,
    required super.deleted,
  });
  final String localId;
  factory SyncLocalVersion.fromRow(Map<String, Object?> row) =>
      SyncLocalVersion(
        kind: SyncEntityKind.values.byName(row['kind'] as String),
        entityId: row['entity_id'] as String,
        localId: row['local_id'] as String,
        revisionId: row['revision_id'] as String,
        modifiedAtMicros: row['modified_at_micros'] as int,
        deleted: row['deleted'] == 1,
      );

  SyncRevision materialize({
    String? payloadObjectId,
    String? contentFingerprint,
    Iterable<String> legacyContentFingerprints = const [],
    Iterable<String> blobIds = const [],
  }) => SyncRevision(
    kind: kind,
    entityId: entityId,
    revisionId: revisionId,
    modifiedAtMicros: modifiedAtMicros,
    deleted: deleted,
    payloadObjectId: payloadObjectId,
    contentFingerprint: contentFingerprint,
    legacyContentFingerprints: legacyContentFingerprints,
    blobIds: blobIds,
  );
}
