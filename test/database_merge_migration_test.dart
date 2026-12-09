import 'dart:io';

import 'package:better_keep/models/app_progress.dart';
import 'package:better_keep/services/external_sync/sync_mutation_journal.dart';
import 'package:better_keep/services/external_sync/sync_revision.dart';
import 'package:better_keep/services/database.dart';
import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/label.dart';
import 'package:better_keep/models/note_sync_track.dart';
import 'package:better_keep/services/note_sync_base.dart';
import 'package:better_keep/services/import/import_fingerprint_store.dart';
import 'package:better_keep/services/remote_content_retry_ledger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  Future<bool> hasTable(Database database, String table) async {
    final rows = await database.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
      [table],
    );
    return rows.isNotEmpty;
  }

  test(
    'v15 reopens at v16 preserving rows and tracking subsequent edits',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'better-keep-v15-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final path = '${directory.path}/fixture.sqlite';
      var db = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 15,
          onCreate: (db, _) async {
            final sql = await File('test/fixtures/schema_v11_sync.sql')
                .readAsString();
            for (final statement in sql.split(';')) {
              if (statement.trim().isNotEmpty) await db.execute(statement);
            }
            await upgradeReplicaTables(db, 11, 15);
            await NoteSyncTrack.createTable(db);
            await db.insert('note', {
              'id': 1,
              'sync_id': 'upgrade-note',
              'title': 'Keep title',
              'content': '[{"insert":"Keep text\\n"}]',
              'labels': 'Work',
              'reminder':
                  '{"type":"notification","dateTime":"2030-01-01T12:00:00Z"}',
            });
            await db.insert('label', {
              'id': 1,
              'sync_id': 'upgrade-label',
              'name': 'Work',
            });
            await db.insert('sync_track', {
              'local_id': 1,
              'remote_id': 'upgrade-note',
              'action': 'upload',
              'status': 'synced',
            });
            await db.insert('note', {
              'id': 2,
              'sync_id': 'pending-note',
              'title': 'Unsynced',
              'content': '[{"insert":"Pending text\\n"}]',
            });
            await db.insert('sync_track', {
              'local_id': 2,
              'remote_id': 'pending-note',
              'action': 'upload',
              'status': 'pending',
            });
            for (final operation in [
              'insert',
              'update',
              'delete',
              'identity',
            ]) {
              await db.execute(
                'DROP TRIGGER IF EXISTS replica_note_$operation',
              );
            }
            await db.execute('DROP TABLE ${NoteSyncBase.table}');
          },
        ),
      );
      final notes = await db.query(Note.model);
      final labels = await db.query(Label.model);
      final revision = (await SyncMutationJournal.current(
        db,
        SyncEntityKind.note,
        'upgrade-note',
      ))!;
      await db.close();
      db = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(version: 16, onUpgrade: upgradeDatabase),
      );
      addTearDown(db.close);
      expect(await db.getVersion(), 16);
      expect(await db.query(Note.model), notes);
      expect(await db.query(Label.model), labels);
      expect(
        (await SyncMutationJournal.current(
          db,
          SyncEntityKind.note,
          'upgrade-note',
        ))!.revisionId,
        revision.revisionId,
      );
      expect(
        (await NoteSyncBase.read(db, 'upgrade-note'))?.revisionId,
        revision.revisionId,
      );
      expect(await NoteSyncBase.read(db, 'pending-note'), isNull);
      await db.update('note', {'title': 'After upgrade'}, where: 'id = 1');
      final base = (await NoteSyncBase.read(db, 'upgrade-note'))!;
      expect(base.snapshot!['title'], 'Keep title');
      expect(
        (await SyncMutationJournal.current(
          db,
          SyncEntityKind.note,
          'upgrade-note',
        ))!.revisionId,
        isNot(revision.revisionId),
      );
    },
  );

  test(
    'v14 reopens at v15 preserving notes, labels, reminders and revisions',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'better-keep-v14-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final path = '${directory.path}/fixture.sqlite';
      var db = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 14,
          onCreate: (db, _) async {
            final sql = await File('test/fixtures/schema_v11_sync.sql')
                .readAsString();
            for (final statement in sql.split(';')) {
              if (statement.trim().isNotEmpty) await db.execute(statement);
            }
            await db.execute('''CREATE TABLE replica_local_versions (
            kind TEXT NOT NULL, entity_id TEXT NOT NULL, local_id TEXT NOT NULL,
            revision_id TEXT NOT NULL, modified_at_micros INTEGER NOT NULL,
            deleted INTEGER NOT NULL, PRIMARY KEY(kind, entity_id))''');
            await db.insert('note', {
              'id': 1,
              'sync_id': 'note-1',
              'title': 'Preserved title',
              'content': '[{"insert":"Preserved content\\n"}]',
              'labels': 'Work',
              'reminder':
                  '{"type":"notification","time":"2030-01-01T12:00:00Z"}',
            });
            await db.insert('label', {
              'id': 1,
              'sync_id': 'label-1',
              'name': 'Work',
            });
            await db.insert(SyncMutationJournal.table, {
              'kind': 'note',
              'entity_id': 'note-1',
              'local_id': '1',
              'revision_id': 'before-upgrade',
              'modified_at_micros': 123,
              'deleted': 0,
            });
          },
        ),
      );
      final notes = await db.query('note');
      final labels = await db.query('label');
      await db.close();
      db = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(version: 15, onUpgrade: upgradeDatabase),
      );
      addTearDown(db.close);
      expect(await db.getVersion(), 15);
      expect(await db.query('note'), notes);
      expect(await db.query('label'), labels);
      final plans = [
        await db.rawQuery(
          '''EXPLAIN QUERY PLAN SELECT revision_id FROM replica_acknowledgements
          WHERE scope = ? AND kind = ? AND entity_id = ? AND revision_id = ?''',
          ['s', 'note', 'n', 'r'],
        ),
        await db.rawQuery(
          '''EXPLAIN QUERY PLAN SELECT change FROM replica_local_versions
          WHERE kind = 'note' AND local_id IN (?, ?)''',
          ['1', '2'],
        ),
      ].map((rows) => rows.map((row) => row['detail']).join(' '));
      expect(plans, [
        contains('replica_acknowledgements_revision'),
        contains('replica_local_versions_local'),
      ]);
      expect(
        (await SyncMutationJournal.current(
          db,
          SyncEntityKind.note,
          'note-1',
        ))!.revisionId,
        'before-upgrade',
      );
      expect(await SyncMutationJournal.commonNoteChange(db, [1]), isNull);
      await db.update('note', {'archived': 1}, where: 'id = 1');
      expect(
        await SyncMutationJournal.commonNoteChange(db, [1]),
        NoteChange.archived,
      );
      await db.delete('note', where: 'id = 1');
      expect(
        await SyncMutationJournal.commonNoteChange(db, [1]),
        NoteChange.deleted,
      );
    },
  );

  test(
    'v11 reopens through the production upgrade and journals later writes',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'better-keep-v11-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final path = '${directory.path}/fixture.sqlite';
      var db = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 11,
          onCreate: (db, _) async {
            final sql = await File('test/fixtures/schema_v11_sync.sql')
                .readAsString();
            for (final statement in sql.split(';')) {
              if (statement.trim().isNotEmpty) await db.execute(statement);
            }
          },
        ),
      );
      await db.insert('note', {
        'id': 1,
        'sync_id': 'note-1',
        'content': 'preserve-media-and-text',
        'labels': 'Work',
      });
      for (var i = 1; i <= 2; i++) {
        await db.insert('label', {
          'id': i,
          'sync_id': 'label-$i',
          'name': 'Work',
        });
      }
      await db.insert('note_sort_context', {
        'context_key': 'all',
        'sort_mode': 'manual',
        'revision': 'order-1',
        'updated_at': '2026-01-01T00:00:00Z',
      });
      final before = {
        for (final table in ['note', 'label', 'note_sort_context'])
          table: await db.query(table),
      };
      await db.close();
      db = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(version: 12, onUpgrade: upgradeDatabase),
      );
      addTearDown(db.close);
      expect(await db.getVersion(), 12);
      for (final table in before.keys) {
        expect(await db.query(table), before[table]);
      }
      expect(await db.query(SyncMutationJournal.table), hasLength(4));
      final triggers = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'replica_%'",
      );
      expect(triggers, hasLength(12));
      final initial = (await SyncMutationJournal.current(
        db,
        SyncEntityKind.note,
        'note-1',
      ))!;
      await db.update('note', {'title': 'edited'}, where: 'id = 1');
      final updated = (await SyncMutationJournal.current(
        db,
        SyncEntityKind.note,
        'note-1',
      ))!;
      expect(updated.compareTo(initial), greaterThan(0));
      await db.delete('label', where: 'id = 2');
      expect(
        (await SyncMutationJournal.current(
          db,
          SyncEntityKind.label,
          'label-2',
        ))!.deleted,
        true,
      );
      await db.update('note_sort_context', {'revision': 'order-2'});
      expect(
        (await SyncMutationJournal.current(
          db,
          SyncEntityKind.order,
          'all',
        ))!.revisionId,
        isNot('order-1'),
      );
      await db.insert('note', {'id': 2, 'sync_id': 'new-note'});
      expect(
        await SyncMutationJournal.current(db, SyncEntityKind.note, 'new-note'),
        isNotNull,
      );
      final versions = await db.query(SyncMutationJournal.table);
      await SyncMutationJournal.install(db);
      expect(await db.query(SyncMutationJournal.table), versions);
    },
  );

  for (final existingTable in [
    ImportFingerprintStore.table,
    RemoteContentRetryLedger.table,
  ]) {
    test(
      'version 11 completes the version 10 schema with $existingTable',
      () async {
        final database = await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
        );
        addTearDown(database.close);

        if (existingTable == ImportFingerprintStore.table) {
          await ImportFingerprintStore.createTable(database);
        } else {
          await RemoteContentRetryLedger.createTable(database);
        }

        await upgradeMergedFeatureTables(database, 10, 11);

        expect(await hasTable(database, ImportFingerprintStore.table), isTrue);
        expect(
          await hasTable(database, RemoteContentRetryLedger.table),
          isTrue,
        );
      },
    );
  }

  test(
    'v13 upgrade adds upload intents without losing sync history or notes',
    () async {
      final database = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
      );
      addTearDown(database.close);
      await Note.createTable(database);
      await database.insert('note', {'id': 1, 'content': 'keep me'});
      await database.execute("""CREATE TABLE replica_connection_status (
      scope TEXT NOT NULL, connection_id TEXT NOT NULL,
      last_success_micros INTEGER NOT NULL,
      PRIMARY KEY(scope, connection_id))""");
      await database.insert('replica_connection_status', {
        'scope': 'account/library',
        'connection_id': 'drive:1',
        'last_success_micros': 123,
      });
      await upgradeReplicaTables(database, 13, 14);
      await database.insert('replica_upload_intents', {
        'scope': 'account/library',
        'connection_id': 'drive:1',
      });
      await upgradeReplicaTables(database, 13, 14);
      expect((await database.query('note')).single['content'], 'keep me');
      expect(
        (await database.query('replica_connection_status'))
            .single['last_success_micros'],
        123,
      );
      expect(await database.query('replica_upload_intents'), hasLength(1));
    },
  );

  for (final oldVersion in [11, 12]) {
    test(
      'version $oldVersion cursors upgrade to v13 repeatedly without data loss',
      () async {
        final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
        addTearDown(db.close);
        await Note.createTable(db);
        await db.execute(
          'CREATE TABLE replica_cursors (scope TEXT, connection_id TEXT, cursor TEXT)',
        );
        await db.insert('replica_cursors', {
          'scope': 'library',
          'connection_id': 'dropbox',
          'cursor': 'page-2',
        });
        await upgradeReplicaTables(db, oldVersion, 13);
        await upgradeReplicaTables(db, oldVersion, 13);
        final row = (await db.query('replica_cursors')).single;
        expect(row['cursor'], 'page-2');
        expect(row['checked_notes'], 0);
      },
    );
  }

  test(
    'version 12 adds replica state without changing existing data',
    () async {
      final database = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
      );
      addTearDown(database.close);
      await Note.createTable(database);
      await database.insert('note', {'id': 1, 'content': 'keep me'});
      await upgradeReplicaTables(database, 11, 12);
      await upgradeReplicaTables(database, 11, 12);
      for (final table in [
        'replica_entities',
        'replica_acknowledgements',
        'replica_inbox',
        'replica_cursors',
        'replica_attachment_cache',
        'replica_connection_status',
        'replica_upload_intents',
      ]) {
        expect(await hasTable(database, table), isTrue);
      }
      expect((await database.query('note')).single['content'], 'keep me');
    },
  );
}
