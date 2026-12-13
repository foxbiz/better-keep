import 'dart:convert';
import 'dart:io';

import 'package:better_keep/models/file_sync_track.dart';
import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_sync_track.dart';
import 'package:better_keep/services/external_sync/sync_mutation_journal.dart';
import 'package:better_keep/services/external_sync/sync_revision.dart';
import 'package:better_keep/services/database.dart';
import 'package:better_keep/services/note_content_merge.dart';
import 'package:better_keep/services/note_sync_base.dart';
import 'package:better_keep/services/note_sync_conflict_resolver.dart';
import 'package:better_keep/state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  var clock = DateTime.utc(2026, 5, 1);

  String content(List<String> lines) => jsonEncode([
    {'insert': '${lines.join('\n')}\n'},
  ]);

  SyncVersion version(String id, int micros, {bool deleted = false}) =>
      SyncVersion(
        kind: SyncEntityKind.note,
        entityId: 'note-id',
        revisionId: id,
        modifiedAtMicros: micros,
        deleted: deleted,
      );

  Future<Map<String, Object?>> row() async =>
      (await db.query('note', where: "sync_id = 'note-id'")).single;

  Future<SyncLocalVersion> journal() async =>
      (await SyncMutationJournal.current(db, SyncEntityKind.note, 'note-id'))!;

  Future<void> edit(Map<String, Object?> values) {
    clock = clock.add(const Duration(minutes: 1));
    return db.update('note', {
      ...values,
      'updated_at': clock.toIso8601String(),
    }, where: "sync_id = 'note-id'");
  }

  Future<SyncLocalVersion> capture() async {
    final local = await journal();
    await db.transaction(
      (txn) async => NoteSyncBase.captured(
        txn,
        local,
        (await txn.query('note', where: "sync_id = 'note-id'")).single,
      ),
    );
    return local;
  }

  Future<void> publish(SyncVersion local, [String parent = 'shared']) =>
      db.transaction(
        (txn) => NoteSyncBase.published(txn, local, parentRevisionId: parent),
      );

  List<String> lines(Object? stored) {
    final ops = jsonDecode(stored as String) as List;
    final text = ops.map((op) => (op as Map)['insert']).whereType<String>();
    return text.join().split('\n')..removeLast();
  }

  Future<void> receive(SyncVersion revision, Map<String, Object?> values) =>
      db.transaction(
        (txn) => SyncMutationJournal.withoutCapture(txn, () async {
          if (values.isNotEmpty) {
            await txn.update('note', values, where: "sync_id = 'note-id'");
          }
          await SyncMutationJournal.received(txn, revision, '1');
        }),
      );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppState.init(prefs: await SharedPreferences.getInstance());
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await Note.createTable(db);
    await NoteSyncTrack.createTable(db);
    await FileSyncTrack.createTable(db);
    await SyncMutationJournal.install(db);
    AppState.db = db;
    await db.insert('note', {
      'id': 1,
      'sync_id': 'note-id',
      'title': 'Note',
      'labels': 'Work',
      'content': content(['Intro', 'Middle', 'End']),
      'attachments': '[]',
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-01-01T00:00:00Z',
    });
    await receive(version('shared', 10), {});
  });

  tearDown(() => db.close());

  group('base tracking', () {
    test('the first upload snapshots exactly the revision sent', () async {
      await db.delete(NoteSyncBase.table);
      final first = await capture();
      expect(await NoteSyncBase.read(db, 'note-id'), isNull);
      await edit({'title': 'Edited during upload'});
      await db.transaction(
        (txn) => NoteSyncBase.published(txn, first, parentRevisionId: null),
      );
      final base = (await NoteSyncBase.read(db, 'note-id'))!;
      expect(base.snapshot!['title'], 'Note');
      expect(base.ownParentId, isNull);
    });

    test('a rolled back schema upgrade is retried', () async {
      final legacy = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      addTearDown(legacy.close);
      await legacy.execute(
        'CREATE TABLE note_sync_base (entity_id TEXT, locked INTEGER, snapshot INTEGER, ${NoteSyncBase.snapshotFields.where((f) => f != 'locked').join(', ')})',
      );
      await expectLater(
        legacy.transaction((txn) async {
          await NoteSyncBase.read(txn, 'note-id');
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      await NoteSyncBase.read(legacy, 'note-id');
      final fields = await legacy.rawQuery('PRAGMA table_info(note_sync_base)');
      expect(
        fields.map((f) => f['name']),
        containsAll(['sent', 'parent_snapshot']),
      );
    });

    test('received revisions become the base without a snapshot', () async {
      final base = (await NoteSyncBase.read(db, 'note-id'))!;
      expect(base.revisionId, 'shared');
      expect(base.hasSnapshot, isFalse);
    });

    test('the first local edit snapshots the shared note once', () async {
      await edit({
        'content': content(['Intro', 'Middle', 'End', 'One']),
      });
      await edit({
        'content': content(['Intro', 'Middle', 'End', 'Two']),
      });
      final base = (await NoteSyncBase.read(db, 'note-id'))!;
      expect(base.revisionId, 'shared');
      expect(base.snapshot!['content'], content(['Intro', 'Middle', 'End']));
      expect((await journal()).revisionId, isNot('shared'));
    });

    test(
      'publishing an edit advances the base and records its parent',
      () async {
        await edit({'title': 'Edited'});
        final local = await capture();
        await publish(local);
        final base = (await NoteSyncBase.read(db, 'note-id'))!;
        expect(base.revisionId, local.revisionId);
        expect(base.ownParentId, 'shared');
        expect(base.snapshot!['title'], 'Edited');
        expect(base.parentSnapshot!['title'], 'Note');
      },
    );

    test(
      'an edit published without its captured fields has no snapshot',
      () async {
        await edit({'title': 'Edited'});
        await publish(await journal());
        final base = (await NoteSyncBase.read(db, 'note-id'))!;
        expect(base.hasSnapshot, isFalse);
        expect(base.parentSnapshot!['title'], 'Note');
      },
    );

    test('an edit published after a newer capture keeps its fields', () async {
      await edit({'title': 'First'});
      final first = await capture();
      await edit({'title': 'Second'});
      await capture();
      await publish(first);
      final base = (await NoteSyncBase.read(db, 'note-id'))!;
      expect(base.revisionId, first.revisionId);
      expect(base.snapshot!['title'], 'First');
    });

    test(
      'an edit whose captured fields were dropped keeps the parent snapshot',
      () async {
        await edit({'title': 'First'});
        final first = await capture();
        for (var i = 0; i < 4; i++) {
          await edit({'title': 'Later $i'});
          await capture();
        }
        await publish(first);
        final base = (await NoteSyncBase.read(db, 'note-id'))!;
        expect(base.revisionId, first.revisionId);
        expect(base.snapshot!['title'], 'Note');
      },
    );

    test('publishing from a stale parent leaves the base alone', () async {
      await edit({'title': 'Edited'});
      await db.transaction(
        (txn) => NoteSyncBase.published(
          txn,
          version('other', 1 << 52),
          parentRevisionId: 'unknown',
        ),
      );
      expect((await NoteSyncBase.read(db, 'note-id'))!.revisionId, 'shared');
    });

    test('the parent of a new edit is the shared revision', () async {
      expect(await NoteSyncBase.parentFor(db, await journal()), isNull);
      await edit({'title': 'Edited'});
      expect(await NoteSyncBase.parentFor(db, await journal()), 'shared');
    });
  });

  group('locked notes', () {
    Future<Map<String, Object?>> stored() async =>
        (await NoteSyncBase.read(db, 'note-id'))!.row;

    void expectNoKeptContent(Map<String, Object?> base) {
      expect(base['snapshot'], 0);
      expect(base['content'], isNull);
      expect(base['title'], isNull);
      expect(base['parent_snapshot'], isNull);
      final sent = base['sent'] as String?;
      expect([
        for (final entry in jsonDecode(sent ?? '[]') as List)
          (entry as Map)['fields'],
      ], everyElement(isNull));
    }

    test('a remote lock clears earlier upload content', () async {
      await edit({'title': 'private edit'});
      await capture();
      await receive(version('locked', 1 << 52), {
        'locked': 1,
        'content': 'PIN-ciphertext',
      });
      expectNoKeptContent(await stored());
    });

    test('locking forgets the content kept for merges', () async {
      await edit({
        'content': content(['Intro', 'Middle edited', 'End']),
      });
      await publish(await capture());
      await edit({
        'content': content(['Intro', 'Middle edited', 'End', 'More']),
      });
      await capture();
      expect((await stored())['parent_snapshot'], isNotNull);
      await edit({'locked': 1, 'content': 'PIN-ciphertext'});
      expectNoKeptContent(await stored());
    });

    test('locking a shared note does not snapshot its content', () async {
      await edit({'locked': 1, 'content': 'PIN-ciphertext'});
      expectNoKeptContent(await stored());
      final locked = await capture();
      await publish(locked);
      expectNoKeptContent(await stored());
      await edit({'content': 'PIN-ciphertext 2'});
      expectNoKeptContent(await stored());
    });

    test(
      'content kept before locked notes were excluded is forgotten',
      () async {
        final directory = await Directory.systemTemp.createTemp('sync-base');
        addTearDown(() => directory.delete(recursive: true));
        final path = '${directory.path}/notes.db';
        var file = await databaseFactoryFfi.openDatabase(path);
        await Note.createTable(file);
        await SyncMutationJournal.install(file);
        final update =
            (await file.rawQuery(
                  "SELECT sql FROM sqlite_master WHERE name = 'replica_note_update'",
                )).single['sql']
                as String;
        await file.execute('DROP TRIGGER replica_note_update');
        await file.execute(
          update
              .replaceAll(
                RegExp(r'\s*UPDATE note_sync_base SET snapshot = 0[^;]*;'),
                '',
              )
              .replaceAll(RegExp(r'AND COALESCE\(OLD\.locked[^\n]*'), ''),
        );
        final stale =
            (await file.rawQuery(
                  "SELECT sql FROM sqlite_master WHERE name = 'replica_note_update'",
                )).single['sql']
                as String;
        expect(stale, isNot(contains('COALESCE(NEW.locked, 0) != 0')));
        expect(stale, contains('note_sync_base'));
        await file.insert('note', {
          'id': 1,
          'sync_id': 'note-id',
          'title': 'Note',
          'content': 'Secret',
          'locked': 1,
          'created_at': '2026-01-01T00:00:00Z',
          'updated_at': '2026-01-01T00:00:00Z',
        });
        await file.insert(NoteSyncBase.table, {
          'entity_id': 'note-id',
          'revision_id': 'shared',
          'modified_at_micros': 10,
          'deleted': 0,
          'snapshot': 1,
          'content': 'Secret before locking',
          'parent_snapshot': '{"content": "Older secret"}',
        });
        await file.close();

        file = await databaseFactoryFfi.openDatabase(path);
        addTearDown(file.close);
        expectNoKeptContent((await NoteSyncBase.read(file, 'note-id'))!.row);
        final trigger =
            (await file.rawQuery(
                  "SELECT sql FROM sqlite_master WHERE name = 'replica_note_update'",
                )).single['sql']
                as String;
        expect(trigger, contains('COALESCE(NEW.locked, 0) != 0'));
      },
    );
  });

  group('conflict detection', () {
    test(
      'a revision this device sent is not a conflict when it returns',
      () async {
        await edit({
          'content': content(['Intro', 'Middle', 'End', 'One']),
        });
        final sent = await capture();
        await edit({
          'content': content(['Intro', 'Middle', 'End', 'One', 'Two']),
        });
        final base = await NoteSyncBase.read(db, 'note-id');
        expect(await NoteSyncBase.detect(db, sent), isNull);
        expect(
          NoteSyncBase.remoteSupersedes(sent, await journal(), base),
          isFalse,
        );
      },
    );

    test(
      'an edit made while publishing merges against the published edit',
      () async {
        await edit({
          'content': content(['Intro', 'Middle', 'End', 'Added']),
        });
        final published = await capture();
        await edit({
          'content': content(['Intro', 'Middle', 'End', 'Added', 'More']),
        });
        await publish(published);
        final conflict = (await NoteSyncBase.detect(
          db,
          version('remote', 1 << 52),
          incomingParent: published.revisionId,
        ))!;
        expect(
          conflict.ancestor!['content'],
          content(['Intro', 'Middle', 'End', 'Added']),
        );
        final local = await row();
        final merged = (await NoteSyncConflictResolver.mergeRows(
          ancestor: conflict.ancestor,
          local: local,
          incoming: {
            ...local,
            'content': content(['Intro', 'Middle', 'End']),
          },
        ))!;
        expect(lines(merged.row['content']), [
          'Intro',
          'Middle',
          'End',
          'More',
        ]);
      },
    );

    test(
      'a sibling merges against the shared parent after a further edit',
      () async {
        await edit({
          'content': content(['Intro', 'Middle edited', 'End']),
        });
        await publish(await capture());
        await edit({
          'content': content(['Intro', 'Middle edited', 'End', 'Later']),
        });
        final conflict = (await NoteSyncBase.detect(
          db,
          version('sibling', 1 << 52),
          incomingParent: 'shared',
        ))!;
        expect(
          conflict.ancestor!['content'],
          content(['Intro', 'Middle', 'End']),
        );
        final local = await row();
        final merged = (await NoteSyncConflictResolver.mergeRows(
          ancestor: conflict.ancestor,
          local: local,
          incoming: {
            ...local,
            'content': content(['Intro remote', 'Middle', 'End']),
          },
        ))!;
        expect(lines(merged.row['content']), [
          'Intro remote',
          'Middle edited',
          'End',
          'Later',
        ]);
      },
    );

    Future<List<String>> mergeAfterPublishing({
      required bool publishTwice,
      String? incomingParent,
      bool linear = false,
    }) async {
      await edit({
        'content': content(['Intro', 'Middle edited', 'End']),
      });
      final first = await capture();
      await publish(first);
      final published = ['Intro', 'Middle edited', 'End'];
      if (publishTwice) {
        published.add('More');
        await edit({'content': content(published)});
        await publish(await capture(), first.revisionId);
      }
      await edit({
        'content': content([...published, 'Later']),
      });
      final conflict = (await NoteSyncBase.detect(
        db,
        version('remote', 1 << 52),
        incomingParent: incomingParent,
        linear: linear,
      ))!;
      final local = await row();
      final merged = (await NoteSyncConflictResolver.mergeRows(
        ancestor: conflict.ancestor,
        local: local,
        incoming: {
          ...local,
          'content': content(['Intro remote', 'Middle', 'End']),
        },
      ))!;
      return lines(merged.row['content']);
    }

    test('a revision without a parent keeps the published edit', () async {
      final merged = await mergeAfterPublishing(publishTwice: false);
      expect(
        merged,
        containsAll(['Intro remote', 'Middle edited', 'End', 'Later']),
      );
    });

    test('a revision older than the last publish keeps both edits', () async {
      final merged = await mergeAfterPublishing(
        publishTwice: true,
        incomingParent: 'shared',
      );
      expect(
        merged,
        containsAll(['Intro remote', 'Middle edited', 'More', 'Later']),
      );
    });

    test('a linear store merges against the published edit', () async {
      final merged = await mergeAfterPublishing(
        publishTwice: false,
        linear: true,
      );
      expect(merged, ['Intro remote', 'Middle', 'End', 'Later']);
    });

    test('no base means ordinary ordering', () async {
      await db.delete(NoteSyncBase.table);
      await edit({'title': 'Edited'});
      expect(await NoteSyncBase.detect(db, version('remote', 1 << 52)), isNull);
    });

    test('a newer remote revision without local edits fast-forwards', () async {
      expect(await NoteSyncBase.detect(db, version('remote', 20)), isNull);
    });

    test(
      'an unshared local edit conflicts with any later remote revision',
      () async {
        await edit({'title': 'Edited'});
        expect(await NoteSyncBase.detect(db, version('remote', 20)), isNotNull);
        expect(
          await NoteSyncBase.detect(db, version('remote', 1 << 52)),
          isNotNull,
        );
        expect(await NoteSyncBase.detect(db, version('older', 5)), isNull);
        expect(await NoteSyncBase.detect(db, version('shared', 10)), isNull);
      },
    );

    test(
      'a sibling of a published edit is merged only by the older side',
      () async {
        await edit({'title': 'Edited'});
        final local = await journal();
        await db.transaction(
          (txn) =>
              NoteSyncBase.published(txn, local, parentRevisionId: 'shared'),
        );
        final newer = version('sibling', local.modifiedAtMicros + 1);
        final older = version('sibling', local.modifiedAtMicros - 1);
        expect(
          await NoteSyncBase.detect(db, newer, incomingParent: 'shared'),
          isNotNull,
        );
        expect(
          await NoteSyncBase.detect(db, older, incomingParent: 'shared'),
          isNull,
        );
        expect(
          await NoteSyncBase.detect(
            db,
            newer,
            incomingParent: local.revisionId,
          ),
          isNull,
        );
        expect(await NoteSyncBase.detect(db, newer), isNull);
        expect(
          await NoteSyncBase.detect(
            db,
            newer,
            incomingParent: 'staged',
            descendsFrom: (id, ancestor) async =>
                id == 'staged' && ancestor == local.revisionId,
          ),
          isNull,
        );
      },
    );

    test('a push yields to remote edits made after its base', () async {
      await edit({'title': 'Edited'});
      final local = await journal();
      final base = await NoteSyncBase.read(db, 'note-id');
      final olderRemote = version('remote', local.modifiedAtMicros - 1);
      expect(NoteSyncBase.remoteSupersedes(olderRemote, local, base), isTrue);
      expect(
        NoteSyncBase.remoteSupersedes(version('shared', 10), local, base),
        isFalse,
      );
      expect(NoteSyncBase.remoteSupersedes(olderRemote, local, null), isFalse);
      expect(
        NoteSyncBase.remoteSupersedes(
          version('remote', local.modifiedAtMicros + 1),
          local,
          null,
        ),
        isTrue,
      );
    });
  });

  group('Firebase apply', () {
    Future<(RemoteNoteCommitResult, bool)> apply(
      SyncVersion incoming,
      Map<String, dynamic> data,
    ) async {
      final expected = await row();
      final track = await db.query('sync_track');
      final note = await Note.fromJsonAsync(expected);
      var merged = false;
      final result = await note.applyRemoteIfUnchanged(
        database: db,
        expectedRow: expected,
        expectedSyncRow: track.isEmpty ? null : track.single,
        incoming: {
          ...expected,
          ...data,
          'sync_id': 'note-id',
          'updated_at': DateTime.fromMicrosecondsSinceEpoch(
            incoming.modifiedAtMicros,
            isUtc: true,
          ).toIso8601String(),
        },
        commitAttachments: (_) async => true,
        incomingVersion: incoming,
        onMerged: () => merged = true,
      );
      return (result, merged);
    }

    test('an older concurrent remote edit is merged, not discarded', () async {
      await edit({
        'content': content(['Intro', 'Middle', 'End by local']),
      });
      final local = await journal();
      final (result, merged) = await apply(
        version('remote', local.modifiedAtMicros - 1),
        {
          'content': content(['Intro by remote', 'Middle', 'End']),
        },
      );
      expect(result, RemoteNoteCommitResult.applied);
      expect(merged, isTrue);
      expect(
        (await row())['content'],
        content(['Intro by remote', 'Middle', 'End by local']),
      );
      final now = await journal();
      expect(now.revisionId, isNot(anyOf('remote', local.revisionId)));
      expect(now.modifiedAtMicros, greaterThan(local.modifiedAtMicros));
      expect((await NoteSyncBase.read(db, 'note-id'))!.revisionId, 'remote');
      expect((await db.query('sync_track')).single['status'], 'pending');
    });

    test('a newer concurrent remote edit keeps the local edit too', () async {
      await edit({
        'content': content(['Intro', 'Middle', 'End by local']),
      });
      final (_, merged) = await apply(version('remote', 1 << 52), {
        'content': content(['Intro by remote', 'Middle', 'End']),
      });
      expect(merged, isTrue);
      expect(
        (await row())['content'],
        content(['Intro by remote', 'Middle', 'End by local']),
      );
    });

    test(
      'a merge advances beyond a local revision from a faster clock',
      () async {
        await edit({
          'content': content(['Intro', 'Middle', 'Local']),
        });
        const future = 1 << 52;
        await db.update(SyncMutationJournal.table, {
          'modified_at_micros': future,
        }, where: "entity_id = 'note-id'");
        final (_, merged) = await apply(version('remote', 20), {
          'content': content(['Remote', 'Middle', 'End']),
        });
        expect(merged, isTrue);
        expect((await journal()).modifiedAtMicros, greaterThan(future));
      },
    );

    test('a remote edit without local changes is applied as is', () async {
      final (_, merged) = await apply(version('remote', 20), {
        'content': content(['Intro by remote', 'Middle', 'End']),
      });
      expect(merged, isFalse);
      expect((await journal()).revisionId, 'remote');
    });

    test(
      'a remote edit the local edit already contains adds no revision',
      () async {
        await edit({
          'content': content(['Intro by remote', 'Middle', 'End']),
        });
        final (_, merged) = await apply(version('remote', 1 << 52), {
          'content': content(['Intro by remote', 'Middle', 'End']),
        });
        expect(merged, isFalse);
        expect((await journal()).revisionId, 'remote');
      },
    );
  });

  group('row merge', () {
    Map<String, Object?> note(Map<String, Object?> values) => {
      'id': 1,
      'sync_id': 'note-id',
      'title': 'Note',
      'labels': 'Work',
      'pinned': 0,
      'archived': 0,
      'trashed': 0,
      'read_only': 0,
      'completed': 0,
      'locked': 0,
      'color': '4294967295',
      'content': content(['Intro']),
      'plain_text': '',
      'reminder': null,
      'attachments': '[]',
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-01-02T00:00:00Z',
      ...values,
    };

    String images(List<(String, String)> images) => jsonEncode([
      for (final (src, modified) in images)
        {
          'type': 'image',
          'data': {
            'src': src,
            'size': 10,
            'index': 0,
            'aspectRatio': '1:1',
            'lastModified': modified,
          },
        },
    ]);

    List<String> modifiedOf(Object? attachments) => [
      for (final item in jsonDecode(attachments as String) as List)
        (item as Map)['data']['lastModified'] as String,
    ];

    test(
      'sibling edits kept over a deletion retain both notes and media',
      () async {
        final original = await row();
        await edit({
          'content': content(['Local']),
          'attachments': images([('/local.jpg', 'local')]),
        });
        final local = await journal();
        final saved = await row();
        final deletion = version(
          'gone',
          local.modifiedAtMicros + 1,
          deleted: true,
        );
        await receive(deletion, {});
        await db.transaction(
          (txn) => NoteSyncConflictResolver.keepLocal(
            txn,
            localRow: saved,
            localId: 1,
            after: local,
          ),
        );
        final revived = await capture();
        await publish(revived, 'gone');
        final sibling = (await NoteSyncBase.detect(
          db,
          version('other', revived.modifiedAtMicros + 1),
          incomingParent: 'gone',
        ))!;
        expect(sibling.ancestor, isNull);
        final merged = (await NoteSyncConflictResolver.mergeRows(
          ancestor: sibling.ancestor,
          local: await row(),
          incoming: {
            ...original,
            'content': content(['Remote']),
            'attachments': images([('/remote.jpg', 'remote')]),
          },
        ))!;
        expect(lines(merged.row['content']), containsAll(['Local', 'Remote']));
        expect(
          modifiedOf(merged.row['attachments']),
          containsAll(['local', 'remote']),
        );
      },
    );

    test(
      'an image stored at another path on each device stays single',
      () async {
        final merged = (await NoteSyncConflictResolver.mergeRows(
          ancestor: note({
            'attachments': images([('/local/a.jpg', 'a')]),
          }),
          local: note({
            'attachments': images([
              ('/local/a.jpg', 'a'),
              ('/local/b.jpg', 'b'),
            ]),
          }),
          incoming: note({
            'attachments': images([('/synced/a.jpg', 'a')]),
            'content': content(['Remote']),
          }),
        ))!;
        expect(modifiedOf(merged.row['attachments']), ['a', 'b']);
      },
    );

    String identified(List<(String, String)> items) => jsonEncode([
      for (final (index, item) in (jsonDecode(images(items)) as List).indexed)
        {...item as Map, 'id': 'attachment-$index'},
    ]);

    for (final localEdits in [true, false]) {
      test('an attachment edited on one side survives an addition: '
          'local edit $localEdits', () async {
        final edited = identified([('/a.jpg', 'edited')]);
        final added = identified([('/a.jpg', 'old'), ('/b.jpg', 'added')]);
        final merged = (await NoteSyncConflictResolver.mergeRows(
          ancestor: note({
            'attachments': identified([('/a.jpg', 'old')]),
          }),
          local: note({'attachments': localEdits ? edited : added}),
          incoming: note({'attachments': localEdits ? added : edited}),
        ))!;
        expect(modifiedOf(merged.row['attachments']), ['edited', 'added']);
      });
    }

    test('a drawing edited under its old content hash is kept', () async {
      final directory = await Directory.systemTemp.createTemp('sketch-merge');
      addTearDown(() => directory.delete(recursive: true));
      Future<String> file(String name, String strokes) async {
        final path = '${directory.path}/$name.json';
        await File(path).writeAsString(strokes);
        return path;
      }

      final original = await file('original', '{"strokes":["line"]}');
      final edited = await file('edited', '{"strokes":["line","circle"]}');
      final downloaded = await file('downloaded', '{"strokes":["line"]}');
      String attachments(String strokes, {bool withImage = false}) =>
          jsonEncode([
            {
              'type': 'sketch',
              'id': 'drawing',
              'data': {
                'strokesFilePath': strokes,
                'strokesContentHash': 'hash-of-original',
                'aspectRatio': 1.0,
              },
            },
            if (withImage) ...jsonDecode(images([('/b.jpg', 'added')])),
          ]);
      final merged = (await NoteSyncConflictResolver.mergeRows(
        ancestor: note({'attachments': attachments(original)}),
        local: note({'attachments': attachments(edited)}),
        incoming: note({
          'attachments': attachments(downloaded, withImage: true),
        }),
      ))!;
      final result =
          jsonDecode(merged.row['attachments'] as String) as List<dynamic>;
      expect(result, hasLength(2));
      expect((result.first as Map)['data']['strokesFilePath'], edited);
    });

    test('look-alike sketches without ids are both kept', () async {
      String sketches(List<String> paths) => jsonEncode([
        for (final path in paths)
          {
            'type': 'sketch',
            'data': {'strokesFilePath': path, 'aspectRatio': 1.0},
          },
      ]);
      final merged = (await NoteSyncConflictResolver.mergeRows(
        ancestor: note({
          'attachments': sketches(['/one.json', '/two.json']),
        }),
        local: note({
          'attachments': sketches(['/one.json', '/two.json']),
          'content': content(['Local']),
        }),
        incoming: note({
          'attachments': sketches(['/one.json', '/two.json']),
          'title': 'Remote',
        }),
      ))!;
      expect(
        [
          for (final item in jsonDecode(merged.row['attachments'] as String))
            (item as Map)['data']['strokesFilePath'],
        ],
        ['/one.json', '/two.json'],
      );
    });

    test('an attachment edited on one side outlives its removal', () async {
      final merged = (await NoteSyncConflictResolver.mergeRows(
        ancestor: note({
          'attachments': identified([('/a.jpg', 'old'), ('/b.jpg', 'b')]),
        }),
        local: note({
          'attachments': identified([('/a.jpg', 'edited'), ('/b.jpg', 'b')]),
        }),
        incoming: note({
          'attachments': jsonEncode([
            (jsonDecode(identified([('/a.jpg', 'old'), ('/b.jpg', 'b')]))
                as List)[1],
          ]),
        }),
      ))!;
      expect(modifiedOf(merged.row['attachments']), ['b', 'edited']);
    });

    test('an image removed on one side stays removed', () async {
      final merged = (await NoteSyncConflictResolver.mergeRows(
        ancestor: note({
          'attachments': images([('/a.jpg', 'a'), ('/b.jpg', 'b')]),
        }),
        local: note({
          'attachments': images([('/b.jpg', 'b')]),
        }),
        incoming: note({
          'attachments': images([
            ('/a.jpg', 'a'),
            ('/b.jpg', 'b'),
            ('/c.jpg', 'c'),
          ]),
        }),
      ))!;
      expect(modifiedOf(merged.row['attachments']), ['b', 'c']);
    });

    for (final localTrashed in [false, true]) {
      test(
        'an edit survives concurrent trash: local trash $localTrashed',
        () async {
          final base = note({'pinned': 1, 'archived': 1});
          final edited = {
            ...base,
            'content': content(['Edited']),
          };
          final trashed = note({'trashed': 1, 'read_only': 1});
          final merged = (await NoteSyncConflictResolver.mergeRows(
            ancestor: base,
            local: localTrashed ? trashed : edited,
            incoming: localTrashed ? edited : trashed,
          ))!;
          expect(merged.row['content'], content(['Edited']));
          expect(merged.row['trashed'], 0);
          expect(merged.row['read_only'], 0);
          expect(merged.row['pinned'], 1);
          expect(merged.row['archived'], 1);
        },
      );
    }

    test(
      'trash conflict preserves an intentionally read-only survivor',
      () async {
        final merged = (await NoteSyncConflictResolver.mergeRows(
          ancestor: note({}),
          local: note({'trashed': 1, 'read_only': 1}),
          incoming: note({
            'content': content(['Edited']),
            'read_only': 1,
          }),
        ))!;
        expect(merged.row['trashed'], 0);
        expect(merged.row['read_only'], 1);
      },
    );

    test('metadata changed on one side is kept', () async {
      final merged = (await NoteSyncConflictResolver.mergeRows(
        ancestor: note({}),
        local: note({'pinned': 1, 'labels': 'Work,Home'}),
        incoming: note({'archived': 1, 'labels': ''}),
      ))!;
      expect(merged.row['pinned'], 1);
      expect(merged.row['archived'], 1);
      expect(merged.row['labels'], 'Home');
    });

    test('without an ancestor nothing from either side is dropped', () async {
      final merged = (await NoteSyncConflictResolver.mergeRows(
        ancestor: null,
        local: note({
          'labels': 'Work,Home',
          'content': content(['Intro', 'Local']),
        }),
        incoming: note({
          'labels': 'Work,Travel',
          'content': content(['Intro', 'Remote']),
        }),
      ))!;
      expect(merged.row['labels'], 'Work,Travel,Home');
      expect(merged.row['content'], content(['Intro', 'Remote', 'Local']));
    });

    test('locked notes are not merged as text', () async {
      expect(
        await NoteSyncConflictResolver.mergeRows(
          ancestor: note({}),
          local: note({'locked': 1, 'content': 'PIN-ciphertext'}),
          incoming: note({}),
        ),
        isNull,
      );
    });

    test('identical sides return the incoming row', () async {
      final incoming = note({'title': 'Same'});
      final merged = (await NoteSyncConflictResolver.mergeRows(
        ancestor: note({}),
        local: note({'title': 'Same'}),
        incoming: incoming,
      ))!;
      expect(identical(merged.row, incoming), isTrue);
    });
  });

  test(
    'upgrading from v15 installs base tracking in the journal triggers',
    () async {
      await db.execute('DROP TABLE ${NoteSyncBase.table}');
      for (final operation in ['insert', 'update', 'delete', 'identity']) {
        await db.execute('DROP TRIGGER IF EXISTS replica_note_$operation');
      }
      await upgradeReplicaTables(db, 15, 16);
      await receive(version('upgraded', 30), {});
      await edit({'title': 'After upgrade'});
      final base = (await NoteSyncBase.read(db, 'note-id'))!;
      expect(base.revisionId, 'upgraded');
      expect(base.snapshot!['title'], 'Note');
    },
  );

  test(
    'two-way merge keeps unique lines and gives repeated tables new IDs',
    () {
      final merged = mergeNoteDocumentsWithoutBase(
        local: [
          {'insert': 'Shared\nLocal only\nTail\n'},
        ],
        remote: [
          {'insert': 'Shared\nRemote only\nTail\n'},
        ],
      );
      expect(
        merged.map((op) => (op as Map)['insert']).join(),
        'Shared\nRemote only\nLocal only\nTail\n',
      );
    },
  );
}
