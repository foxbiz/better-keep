import 'package:better_keep/models/app_progress.dart';
import 'package:sqflite/sqflite.dart';

import 'sync_mutation_journal.dart';
import 'sync_object_cache.dart';
import 'sync_provider_adapter.dart';
import 'sync_revision.dart';

/// Durable replica bookkeeping. [scope] binds an account and encryption-library
/// generation. Environment separation is provided by the existing database.
/// No plaintext note bodies or credentials belong in these tables.
class SyncReplicaStore {
  const SyncReplicaStore(this.database, {required this.scope});

  final Database database;
  final String scope;
  static final _missingJsonExtract = Expando<bool>();

  static Future<void> createTables(DatabaseExecutor db) async {
    await SyncObjectCache.createTable(db);
    await db.execute('''CREATE TABLE IF NOT EXISTS replica_signal_outbox (
      scope TEXT NOT NULL, connection_id TEXT NOT NULL, token TEXT NOT NULL,
      PRIMARY KEY(scope, connection_id))''');
    await db.execute('''CREATE TABLE IF NOT EXISTS replica_entities (
      scope TEXT NOT NULL, kind TEXT NOT NULL, entity_id TEXT NOT NULL,
      revision_id TEXT NOT NULL, revision TEXT NOT NULL,
      PRIMARY KEY(scope, kind, entity_id))''');
    await db.execute('''CREATE TABLE IF NOT EXISTS replica_acknowledgements (
      scope TEXT NOT NULL, connection_id TEXT NOT NULL, kind TEXT NOT NULL,
      entity_id TEXT NOT NULL, revision_id TEXT NOT NULL, revision TEXT NOT NULL,
      PRIMARY KEY(scope, connection_id, kind, entity_id))''');
    await db.execute('''CREATE TABLE IF NOT EXISTS replica_inbox (
      scope TEXT NOT NULL, connection_id TEXT NOT NULL, kind TEXT NOT NULL,
      entity_id TEXT NOT NULL, revision_id TEXT NOT NULL, revision TEXT NOT NULL,
      PRIMARY KEY(scope, connection_id, kind, entity_id, revision_id))''');
    await db.execute('''CREATE TABLE IF NOT EXISTS replica_cursors (
      scope TEXT NOT NULL, connection_id TEXT NOT NULL, cursor TEXT, checked_notes INTEGER,
      PRIMARY KEY(scope, connection_id))''');
    await createIndexes(db);
  }

  /// Lets [isPublished] find an acknowledgement without knowing the connection.
  static Future<void> createIndexes(DatabaseExecutor db) =>
      db.execute('''CREATE INDEX IF NOT EXISTS replica_acknowledgements_revision
    ON replica_acknowledgements(scope, kind, entity_id, revision_id)''');

  /// Queued atomically with an acknowledgement after a remote commit. A crash
  /// or temporary Firebase failure cannot lose the notification obligation.
  Future<void> queueSignal(
    Transaction txn,
    String connectionId,
    String token,
  ) => txn
      .insert('replica_signal_outbox', {
        'scope': scope,
        'connection_id': connectionId,
        'token': token,
      }, conflictAlgorithm: ConflictAlgorithm.replace)
      .then((_) {});

  Future<String?> pendingSignal(String connectionId) async {
    final rows = await database.query(
      'replica_signal_outbox',
      where: 'scope = ? AND connection_id = ?',
      whereArgs: [scope, connectionId],
    );
    return rows.isEmpty ? null : rows.single['token'] as String;
  }

  Future<void> acknowledgeSignal(String connectionId, String token) async {
    await database.delete(
      'replica_signal_outbox',
      where: 'scope = ? AND connection_id = ? AND token = ?',
      whereArgs: [scope, connectionId, token],
    );
  }

  Future<SyncRevision?> current(
    DatabaseExecutor db,
    SyncEntityKind kind,
    String entityId,
  ) async {
    final rows = await db.query(
      'replica_entities',
      where: 'scope = ? AND kind = ? AND entity_id = ?',
      whereArgs: [scope, kind.name, entityId],
    );
    return rows.isEmpty
        ? null
        : SyncRevision.decode(rows.single['revision'] as String);
  }

  /// Call within the same transaction that changes the domain model.
  /// Remote application must compare here before modifying domain content.
  Future<bool> accept(Transaction txn, SyncRevision incoming) async {
    final existing = await current(txn, incoming.kind, incoming.entityId);
    if (existing != null) {
      _checkIdentity(existing, incoming);
      if (incoming.compareTo(existing) <= 0) return false;
    }
    await _setCurrent(txn, incoming);
    return true;
  }

  /// Applies a revision made concurrently with the current, unpublished local
  /// revision, which the caller then merges into a new local edit.
  Future<bool> acceptConflicting(Transaction txn, SyncRevision incoming) async {
    final existing = await current(txn, incoming.kind, incoming.entityId);
    if (existing == null ||
        incoming.compareTo(existing) > 0 ||
        await isPublished(txn, existing)) {
      return accept(txn, incoming);
    }
    _checkIdentity(existing, incoming);
    if (existing.revisionId == incoming.revisionId) return false;
    await _setCurrent(txn, incoming);
    return true;
  }

  Future<SyncRevision?> incomingRevision(
    String connectionId,
    SyncEntityKind kind,
    String entityId,
    String revisionId,
  ) async {
    final rows = await database.query(
      'replica_inbox',
      columns: ['revision'],
      where: 'scope = ? AND connection_id = ? AND kind = ? AND entity_id = ? AND revision_id = ?',
      whereArgs: [scope, connectionId, kind.name, entityId, revisionId],
    );
    return rows.isEmpty
        ? null
        : SyncRevision.decode(rows.single['revision'] as String);
  }

  /// Replaces the current revision with an equivalent one under another
  /// identity. Callers must have verified equal timestamp and content.
  Future<void> adoptEquivalent(Transaction txn, SyncRevision revision) =>
      _setCurrent(txn, revision);

  Future<void> _setCurrent(Transaction txn, SyncRevision revision) =>
      txn.insert('replica_entities', {
        'scope': scope,
        'kind': revision.kind.name,
        'entity_id': revision.entityId,
        'revision_id': revision.revisionId,
        'revision': revision.encode(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);

  /// Whether any provider connection has acknowledged this exact revision.
  Future<bool> isPublished(DatabaseExecutor db, SyncRevision revision) async =>
      (await db.query(
        'replica_acknowledgements',
        columns: ['revision_id'],
        where: 'scope = ? AND kind = ? AND entity_id = ? AND revision_id = ?',
        whereArgs: [
          scope,
          revision.kind.name,
          revision.entityId,
          revision.revisionId,
        ],
        limit: 1,
      )).isNotEmpty;

  static const _pendingFrom = '''
      FROM replica_entities e
      LEFT JOIN replica_acknowledgements a ON a.scope = e.scope
        AND a.kind = e.kind AND a.entity_id = e.entity_id
        AND a.connection_id = ?
      WHERE e.scope = ? AND (a.revision_id IS NULL OR a.revision_id != e.revision_id)
    ''';

  Future<int> pendingNoteCount(String connectionId) async =>
      Sqflite.firstIntValue(
        await database.rawQuery(
          'SELECT COUNT(*) $_pendingFrom AND e.kind = ?',
          [connectionId, scope, SyncEntityKind.note.name],
        ),
      )!;

  /// The local change shared by every pending note, or null when the changes
  /// differ or any pending note has no recorded change.
  Future<NoteChange?> pendingNoteChange(String connectionId) async {
    if (!await SyncMutationJournal.isInstalled(database)) return null;
    final rows = await database.rawQuery(
      '''SELECT COUNT(*) AS notes,
        COUNT(DISTINCT COALESCE(v.change, '')) AS kinds,
        MIN(COALESCE(v.change, '')) AS change
      FROM (SELECT e.entity_id $_pendingFrom AND e.kind = ?) p
      LEFT JOIN ${SyncMutationJournal.table} v
        ON v.kind = ? AND v.entity_id = p.entity_id''',
      [connectionId, scope, SyncEntityKind.note.name, SyncEntityKind.note.name],
    );
    final row = rows.single;
    if (row['notes'] == 0 || row['kinds'] != 1) return null;
    return NoteChange.parse(row['change'] as String?);
  }

  /// Counts notes, not revisions: a provider listing can stage several
  /// immutable revisions of one note. A note counts when its newest staged
  /// revision is live, matching [SyncVersion.compareTo].
  Future<int> incomingNoteCount(String connectionId) async {
    if (_missingJsonExtract[database] != true) {
      try {
        return Sqflite.firstIntValue(
          await database.rawQuery(
            r"""SELECT COUNT(*) FROM replica_inbox i
            WHERE i.scope = ? AND i.connection_id = ? AND i.kind = ?
            AND json_extract(i.revision, '$.deleted') = 0
            AND NOT EXISTS (
              SELECT 1 FROM replica_inbox n
              WHERE n.scope = i.scope AND n.connection_id = i.connection_id
              AND n.kind = i.kind AND n.entity_id = i.entity_id
              AND (
                json_extract(n.revision, '$.modifiedAtMicros') >
                  json_extract(i.revision, '$.modifiedAtMicros')
                OR (
                  json_extract(n.revision, '$.modifiedAtMicros') =
                    json_extract(i.revision, '$.modifiedAtMicros')
                  AND (
                    json_extract(n.revision, '$.deleted') != 0
                    OR n.revision_id > i.revision_id
                  )
                )
              )
            )""",
            [scope, connectionId, SyncEntityKind.note.name],
          ),
        )!;
      } on DatabaseException catch (error) {
        if (!error.toString().contains('no such function: json_extract')) {
          rethrow;
        }
        _missingJsonExtract[database] = true;
      }
    }
    final rows = await database.rawQueryCursor(
      'SELECT revision FROM replica_inbox WHERE scope = ? AND connection_id = ? AND kind = ? '
      'ORDER BY entity_id',
      [scope, connectionId, SyncEntityKind.note.name],
      bufferSize: 256,
    );
    var count = 0;
    SyncRevision? newest;
    void settle() {
      if (newest case final last? when !last.deleted) count++;
    }

    try {
      while (await rows.moveNext()) {
        final revision = SyncRevision.decode(
          rows.current['revision'] as String,
        );
        final last = newest;
        if (last != null && last.entityId != revision.entityId) {
          settle();
          newest = revision;
        } else if (last == null || revision.compareTo(last) > 0) {
          newest = revision;
        }
      }
      settle();
    } finally {
      await rows.close();
    }
    return count;
  }

  Future<List<SyncRevision>> pending(
    String connectionId, {
    int limit = 100,
    (String, String)? after,
  }) async {
    final rows = await database.rawQuery(
      '''
      SELECT e.revision $_pendingFrom
      AND (? IS NULL OR e.kind > ? OR (e.kind = ? AND e.entity_id > ?))
      ORDER BY e.kind, e.entity_id LIMIT ?
    ''',
      [connectionId, scope, after?.$1, after?.$1, after?.$1, after?.$2, limit],
    );
    return rows
        .map((row) => SyncRevision.decode(row['revision'] as String))
        .toList();
  }

  /// Metadata only for runnable-work checks. Read current local identity in the
  /// same query, without decoding payloads or issuing one query per entity.
  Future<List<({String kind, String entityId, String? localRevisionId})>>
  pendingLocalVersions(String connectionId, {(String, String)? after}) async {
    final rows = await database.rawQuery(
      '''SELECT e.kind, e.entity_id,
        (SELECT v.revision_id FROM ${SyncMutationJournal.table} v
          WHERE v.kind = e.kind AND v.entity_id = e.entity_id) AS local_revision_id
        $_pendingFrom
        AND (? IS NULL OR e.kind > ? OR (e.kind = ? AND e.entity_id > ?))
        ORDER BY e.kind, e.entity_id LIMIT 100''',
      [connectionId, scope, after?.$1, after?.$1, after?.$1, after?.$2],
    );
    return rows
        .map(
          (row) => (
            kind: row['kind'] as String,
            entityId: row['entity_id'] as String,
            localRevisionId: row['local_revision_id'] as String?,
          ),
        )
        .toList();
  }

  /// Acknowledge the captured revision, never whatever is current after upload.
  /// An older in-flight upload cannot replace a newer acknowledgement.
  Future<void> acknowledge(
    Transaction txn,
    String connectionId,
    SyncRevision revision,
  ) async {
    final rows = await txn.query(
      'replica_acknowledgements',
      where: 'scope = ? AND connection_id = ? AND kind = ? AND entity_id = ?',
      whereArgs: [scope, connectionId, revision.kind.name, revision.entityId],
    );
    if (rows.isNotEmpty) {
      final previous = SyncRevision.decode(rows.single['revision'] as String);
      _checkIdentity(previous, revision);
      if (previous.compareTo(revision) >= 0) return;
    }
    await txn.insert('replica_acknowledgements', {
      'scope': scope,
      'connection_id': connectionId,
      'kind': revision.kind.name,
      'entity_id': revision.entityId,
      'revision_id': revision.revisionId,
      'revision': revision.encode(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<String?> cursor(String connectionId) async =>
      (await checkpoint(connectionId))?.cursor;

  Future<({String? cursor, int? checkedNotes})?> checkpoint(
    String connectionId,
  ) async {
    final rows = await database.query(
      'replica_cursors',
      where: 'scope = ? AND connection_id = ?',
      whereArgs: [scope, connectionId],
    );
    if (rows.isEmpty) return null;
    return (
      cursor: rows.single['cursor'] as String?,
      checkedNotes: rows.single['checked_notes'] as int?,
    );
  }

  /// The cursor and every discovered record commit together. A restart after
  /// this point can distinguish unfinished discovery from pending downloads.
  Future<void> stagePage(
    String connectionId,
    SyncChangePage page, {
    int checkedBeforePage = 0,
    void Function()? ensureCurrent,
  }) => database.transaction((txn) async {
    ensureCurrent?.call();
    final batch = txn.batch();
    for (final revision in page.revisions) {
      // rawInsert returns the last row ID even for some ignored inserts.
      // Use SQLite's affected-row count to identify duplicates for validation.
      batch.rawUpdate(
        '''INSERT OR IGNORE INTO replica_inbox
          (scope, connection_id, kind, entity_id, revision_id, revision)
          VALUES (?, ?, ?, ?, ?, ?)''',
        [
          scope,
          connectionId,
          revision.kind.name,
          revision.entityId,
          revision.revisionId,
          revision.encode(),
        ],
      );
    }
    final inserted = page.revisions.isEmpty ? const [] : await batch.commit();
    for (var i = 0; i < inserted.length; i++) {
      if (inserted[i] == 1) continue;
      final revision = page.revisions[i];
      final rows = await txn.query(
        'replica_inbox',
        columns: ['revision'],
        where: 'scope = ? AND connection_id = ? AND kind = ? AND entity_id = ? AND revision_id = ?',
        whereArgs: [
          scope,
          connectionId,
          revision.kind.name,
          revision.entityId,
          revision.revisionId,
        ],
      );
      if (rows.length != 1) {
        throw const FormatException('Could not stage a sync revision');
      }
      _checkIdentity(
        SyncRevision.decode(rows.single['revision'] as String),
        revision,
      );
    }
    await txn.insert('replica_cursors', {
      'scope': scope,
      'connection_id': connectionId,
      'cursor': page.cursor,
      'checked_notes': page.hasMore
          ? checkedBeforePage +
                page.revisions
                    .where((r) => r.kind == SyncEntityKind.note)
                    .length
          : null,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    ensureCurrent?.call();
  });

  Future<List<SyncRevision>> inbox(
    String connectionId, {
    int limit = 100,
    (String, String, String)? after,
  }) async {
    final rows = await database.rawQuery(
      '''SELECT revision FROM replica_inbox
      WHERE scope = ? AND connection_id = ? AND
      (? IS NULL OR kind > ? OR (kind = ? AND entity_id > ?) OR
        (kind = ? AND entity_id = ? AND revision_id > ?))
      ORDER BY kind, entity_id, revision_id LIMIT ?''',
      [
        scope,
        connectionId,
        after?.$1,
        after?.$1,
        after?.$1,
        after?.$2,
        after?.$1,
        after?.$2,
        after?.$3,
        limit,
      ],
    );
    return rows
        .map((row) => SyncRevision.decode(row['revision'] as String))
        .toList();
  }

  /// Execute with domain application and source acknowledgement in one txn.
  Future<void> removeIncoming(
    Transaction txn,
    String connectionId,
    SyncRevision revision,
  ) async {
    await txn.delete(
      'replica_inbox',
      where: 'scope = ? AND connection_id = ? AND kind = ? AND entity_id = ? AND revision_id = ?',
      whereArgs: [
        scope,
        connectionId,
        revision.kind.name,
        revision.entityId,
        revision.revisionId,
      ],
    );
  }

  static void _checkIdentity(SyncRevision a, SyncRevision b) {
    if (a.revisionId == b.revisionId && !a.sameContent(b)) {
      throw const SyncRevisionIdentityConflict();
    }
  }
}

/// A revision ID must never describe two different contents.
class SyncRevisionIdentityConflict extends FormatException {
  const SyncRevisionIdentityConflict()
    : super('Sync revision identity reused with different content');
}
