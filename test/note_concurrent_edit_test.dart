import 'dart:async';
import 'dart:convert';

import 'package:better_keep/components/note_audio_player.dart';
import 'package:better_keep/l10n/app_localization_config.dart';
import 'package:better_keep/models/base_model.dart';
import 'package:better_keep/models/file_sync_track.dart';
import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_attachment.dart';
import 'package:better_keep/models/note_image.dart';
import 'package:better_keep/models/note_recording.dart';
import 'package:better_keep/pages/image_viewer.dart';
import 'package:better_keep/pages/note_editor/note_editor_action_service.dart';
import 'package:better_keep/models/note_sync_track.dart';
import 'package:better_keep/models/note_table.dart';
import 'package:better_keep/models/sketch.dart';
import 'package:better_keep/pages/note_editor/note_editor.dart';
import 'package:better_keep/pages/note_editor/note_editor_app_bar.dart';
import 'package:better_keep/services/external_sync/sync_mutation_journal.dart';
import 'package:better_keep/services/external_sync/sync_replica_store.dart';
import 'package:better_keep/services/lock_draft_store.dart';
import 'package:better_keep/services/note_content_merge.dart';
import 'package:better_keep/services/note_lock_transaction_service.dart';
import 'package:better_keep/state.dart';
import 'package:better_keep/utils/encryption.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

List<dynamic> _doc(List<String> lines) => [
  for (final line in lines) {'insert': '$line\n'},
];

String _text(List<dynamic> doc) => doc
    .map((op) => op is Map && op['insert'] is String ? op['insert'] : '')
    .join();

Map<String, dynamic> _tableOp(Map<String, dynamic> table) => {
  'insert': {NoteTableData.type: table},
};

Map<String, dynamic> _table({
  String id = 'table-1',
  int rows = 2,
  int columns = 2,
  Map<String, List<dynamic>> cells = const {},
  Map<String, num> widths = const {},
}) => {
  'id': id,
  'rows': rows,
  'columns': columns,
  if (cells.isNotEmpty) 'cells': cells,
  if (widths.isNotEmpty) 'widths': widths,
};

List<dynamic> _bullets(List<String> items) => [
  for (final item in items) ...[
    {'insert': item},
    {
      'insert': '\n',
      'attributes': {'list': 'bullet'},
    },
  ],
];

List<dynamic> _withTable(Map<String, dynamic> table) => [
  {'insert': 'Plan\n'},
  _tableOp(table),
  {'insert': 'Footer\n'},
];

List<Map<String, dynamic>> _tables(List<dynamic> doc) => [
  for (final op in doc)
    if (op is Map &&
        op['insert'] is Map &&
        (op['insert'] as Map).containsKey(NoteTableData.type))
      Map<String, dynamic>.from(
        (op['insert'] as Map)[NoteTableData.type] as Map,
      ),
];

String _content(String title, List<dynamic> body) =>
    NoteEditorContent(title, body).encode();

void main() {
  group('mergeNoteDocuments', () {
    test('a two-line edit beside a one-line edit keeps document order', () {
      final merged = mergeNoteDocuments(
        base: _doc(['P', 'Q', 'R']),
        local: _doc(['P local', 'Q local', 'R']),
        remote: _doc(['P', 'Q remote', 'R']),
      );
      final text = _text(merged);
      expect(text.indexOf('P local'), lessThan(text.indexOf('Q local')));
      expect(text.indexOf('P local'), lessThan(text.indexOf('Q remote')));
      expect(text, endsWith('R\n'));
    });

    test('a merge without an ancestor does not duplicate moved lines', () {
      final merged = mergeNoteDocumentsWithoutBase(
        local: _doc(['first', 'second']),
        remote: _doc(['second', 'first']),
      );
      final lines = _text(merged).split('\n')..removeLast();
      expect(lines.where((line) => line == 'first'), hasLength(1));
      expect(lines.where((line) => line == 'second'), hasLength(1));
    });

    test(
      'adjacent paragraph edits keep their original order on either side',
      () {
        final base = _doc(['one', 'two', 'three']);
        final first = _doc(['one edited', 'two', 'three']);
        final second = _doc(['one', 'two edited', 'three']);
        for (final swapped in [false, true]) {
          expect(
            _text(
              mergeNoteDocuments(
                base: base,
                local: swapped ? first : second,
                remote: swapped ? second : first,
              ),
            ),
            'one edited\ntwo edited\nthree\n',
          );
        }
      },
    );

    test('independent replacements and insertions retain paragraph order', () {
      final base = _doc(['one', 'two', 'three', 'four']);
      for (var first = 0; first < 4; first++) {
        for (var second = 0; second < 4; second++) {
          if (first == second) continue;
          final local = ['one', 'two', 'three', 'four'];
          final remote = [...local];
          final expected = [...local];
          local[first] += ' local';
          remote[second] += ' remote';
          expected[first] = local[first];
          expected[second] = remote[second];
          expect(
            _text(
              mergeNoteDocuments(
                base: base,
                local: _doc(local),
                remote: _doc(remote),
              ),
            ),
            '${expected.join('\n')}\n',
          );
        }
      }
      expect(
        _text(
          mergeNoteDocuments(
            base: base,
            local: _doc(['before', 'one', 'two', 'three', 'four']),
            remote: _doc(['ONE', 'two', 'three', 'four', 'after']),
          ),
        ),
        'before\nONE\ntwo\nthree\nfour\nafter\n',
      );
    });

    test('keeps both sides when they edit different paragraphs', () {
      final merged = mergeNoteDocuments(
        base: _doc(['one', 'two', 'three']),
        local: _doc(['one', 'two local', 'three']),
        remote: _doc(['one remote', 'two', 'three', 'four']),
      );
      expect(_text(merged), 'one remote\ntwo local\nthree\nfour\n');
    });

    test('both deleting the same line never removes its neighbours', () {
      final merged = mergeNoteDocuments(
        base: _doc(['keep', 'stale extra', 'tail']),
        local: _doc(['keep', 'tail']),
        remote: _doc(['keep', 'tail', 'new work']),
      );
      expect(_text(merged), 'keep\ntail\nnew work\n');
    });

    test('keeps both versions of a paragraph edited on both sides', () {
      final merged = mergeNoteDocuments(
        base: _doc(['intro', 'draft', 'end']),
        local: _doc(['intro', 'draft from phone', 'end']),
        remote: _doc(['intro', 'draft from desktop', 'end']),
      );
      expect(
        _text(merged),
        'intro\ndraft from desktop\ndraft from phone\nend\n',
      );
    });

    test('an edit survives the other side deleting its paragraph', () {
      final merged = mergeNoteDocuments(
        base: _doc(['a', 'b', 'c']),
        local: _doc(['a', 'c']),
        remote: _doc(['a', 'b edited', 'c']),
      );
      expect(_text(merged), 'a\nb edited\nc\n');
    });

    test('merges large documents with scattered edits', () {
      final base = [for (var i = 0; i < 3000; i++) 'line $i'];
      final local = [...base]..[100] = 'local 100';
      final remote = [...base]
        ..[2900] = 'remote 2900'
        ..insert(1500, 'remote insert');
      final merged = _text(
        mergeNoteDocuments(
          base: _doc(base),
          local: _doc(local),
          remote: _doc(remote),
        ),
      );
      expect(merged, contains('local 100\n'));
      expect(merged, contains('remote 2900\n'));
      expect(merged, contains('line 1499\nremote insert\nline 1500\n'));
      expect(merged, isNot(contains('line 100\n')));
    });

    test('takes the only side that changed', () {
      final base = _doc(['a']);
      final changed = _doc(['a', 'b']);
      expect(
        mergeNoteDocuments(base: base, local: base, remote: changed),
        changed,
      );
      expect(
        mergeNoteDocuments(base: base, local: changed, remote: base),
        changed,
      );
    });

    test('merges edits to different cells of the same table', () {
      final base = _withTable(_table());
      final local = _withTable(
        _table(
          cells: {
            '0:0': [
              {'insert': 'local\n'},
            ],
          },
        ),
      );
      final remote = _withTable(
        _table(
          cells: {
            '1:1': [
              {'insert': 'remote\n'},
            ],
          },
        ),
      );
      final merged = mergeNoteDocuments(
        base: base,
        local: local,
        remote: remote,
      );
      final tables = _tables(merged);
      expect(tables, hasLength(1));
      expect(tables.single['id'], 'table-1');
      expect(_text(tables.single['cells']['0:0'] as List), 'local\n');
      expect(_text(tables.single['cells']['1:1'] as List), 'remote\n');
    });

    test(
      'same-cell edits retain both versions without repeating on replay',
      () {
        final base = _withTable(
          _table(
            cells: {
              '0:0': _doc(['Original']),
            },
          ),
        );
        final local = _withTable(
          _table(
            cells: {
              '0:0': _doc(['Local']),
            },
          ),
        );
        final remote = _withTable(
          _table(
            cells: {
              '0:0': _doc(['Remote']),
            },
          ),
        );
        final merged = mergeNoteDocuments(
          base: base,
          local: local,
          remote: remote,
        );
        expect(
          _text(_tables(merged).single['cells']['0:0'] as List),
          'Remote\nLocal\n',
        );
        expect(
          mergeNoteDocuments(base: remote, local: merged, remote: remote),
          merged,
        );
      },
    );

    test('a new row and a concurrent cell edit keep both table versions', () {
      final base = _withTable(_table());
      final local = _withTable(
        _table(
          rows: 3,
          cells: {
            '2:0': _doc(['Added row']),
          },
        ),
      );
      final remote = _withTable(
        _table(
          cells: {
            '0:0': _doc(['Edited cell']),
          },
        ),
      );
      final tables = _tables(
        mergeNoteDocuments(base: base, local: local, remote: remote),
      );
      expect(tables, hasLength(2));
      expect(tables.map((table) => table['id']).toSet(), hasLength(2));
      expect(
        jsonEncode(tables),
        allOf(contains('Added row'), contains('Edited cell')),
      );
    });

    test('keeps a column resize and the other device\'s cell edits', () {
      final staleCell = _bullets(['keep', 'stale extra', 'tail']);
      final base = _withTable(_table(cells: {'0:0': staleCell}));
      final remote = _withTable(
        _table(
          cells: {
            '0:0': _bullets(['keep', 'tail', 'hours of work']),
            '1:0': [
              {'insert': 'more work\n'},
            ],
          },
        ),
      );
      final local = _withTable(
        _table(
          cells: {
            '0:0': _bullets(['keep', 'tail']),
          },
          widths: {'0': 240},
        ),
      );
      final merged = mergeNoteDocuments(
        base: base,
        local: local,
        remote: remote,
      );
      final table = _tables(merged).single;
      expect(
        _text(table['cells']['0:0'] as List),
        'keep\ntail\nhours of work\n',
      );
      expect(_text(table['cells']['1:0'] as List), 'more work\n');
      expect(table['widths'], {'0': 240});
    });

    test('keeps both tables when both reshape the same table', () {
      final base = _withTable(_table());
      final local = _withTable(
        _table(
          rows: 3,
          cells: {
            '2:0': [
              {'insert': 'local row\n'},
            ],
          },
        ),
      );
      final remote = _withTable(
        _table(
          columns: 3,
          cells: {
            '0:2': [
              {'insert': 'remote column\n'},
            ],
          },
        ),
      );
      final tables = _tables(
        mergeNoteDocuments(base: base, local: local, remote: remote),
      );
      expect(tables, hasLength(2));
      expect(tables.map((t) => t['id']).toSet(), hasLength(2));
      expect(
        tables.map((t) => jsonEncode(t['cells'])).join(),
        allOf(contains('local row'), contains('remote column')),
      );
    });

    test('a column resize is not lost to a row added elsewhere', () {
      final base = _withTable(_table());
      final local = _withTable(_table(widths: {'0': 240}));
      final remote = _withTable(_table(rows: 3));
      final tables = _tables(
        mergeNoteDocuments(base: base, local: local, remote: remote),
      );
      expect(tables, hasLength(2));
      expect(tables.map((t) => t['id']).toSet(), hasLength(2));
      expect(tables.map((t) => t['rows']), containsAll([2, 3]));
      expect(tables.map((t) => t['widths']), contains(equals({'0': 240})));
    });

    test('an identical change on both sides is not duplicated', () {
      final base = _withTable(_table());
      final both = _withTable(_table(widths: {'1': 300}));
      expect(
        _tables(mergeNoteDocuments(base: base, local: both, remote: both)),
        hasLength(1),
      );
    });
  });

  test('editor content round-trips titles and merges them', () {
    final parsed = NoteEditorContent.parse(_content('Title', _doc(['Body'])));
    expect(parsed.title, 'Title');
    expect(_text(parsed.body), 'Body\n');
    final legacy = NoteEditorContent.parse(
      jsonEncode(_doc(['Body'])),
      fallbackTitle: 'Stored title',
    );
    expect(legacy.title, 'Stored title');

    final merged = mergeNoteEditorContent(
      base: NoteEditorContent.parse(_content('Trip', _doc(['a']))),
      local: NoteEditorContent.parse(_content('Trip', _doc(['a', 'local']))),
      remote: NoteEditorContent.parse(_content('Trip 2026', _doc(['a']))),
    );
    expect(merged.title, 'Trip 2026');
    expect(_text(merged.body), 'a\nlocal\n');
  });

  group('stored revisions', () {
    late Database db;
    setUpAll(sqfliteFfiInit);
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await AppState.init(prefs: await SharedPreferences.getInstance());
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await Note.createTable(db);
      await NoteSyncTrack.createTable(db);
      await FileSyncTrack.createTable(db);
      await SyncReplicaStore.createTables(db);
      await SyncMutationJournal.install(db);
      AppState.db = db;
      Note.syncTriggerOverride = () {};
    });
    tearDown(() async {
      Note.syncTriggerOverride = null;
      await db.close();
    });

    Future<void> applyRemote(
      int id,
      String content, {
      bool? pinned,
      String? labels,
    }) async {
      final row = (await db.query(
        'note',
        where: 'id = ?',
        whereArgs: [id],
      )).single;
      final remote = await Note.fromJsonAsync(Map<String, dynamic>.from(row));
      remote
        ..content = content
        ..updatedAt = DateTime.now().toUtc();
      if (pinned != null) remote.pinned = pinned;
      if (labels != null) remote.labels = labels;
      expect(await remote.save(false, ModelChangeOrigin.remoteSync), id);
    }

    test('a guarded save never overwrites a newer stored revision', () async {
      final base = _content('Note', _doc(['base']));
      final note = Note(title: 'Note', content: base);
      await note.save();
      final remoteContent = _content('Note', _doc(['base', 'remote work']));
      await applyRemote(note.id!, remoteContent);

      await expectLater(
        note.saveEditorSnapshot(
          title: 'Note',
          content: _content('Note', _doc(['base', 'stale edit'])),
          plainText: 'Note base stale edit',
          expectedStoredContent: base,
        ),
        throwsA(isA<NoteEditorBaseChanged>()),
      );
      expect(note.content, base);
      expect((await note.readStoredEditorState())!.content, remoteContent);

      final merged = _content('Note', _doc(['base', 'remote work', 'edit']));
      expect(
        await note.saveEditorSnapshot(
          title: 'Note',
          content: merged,
          plainText: 'Note base remote work edit',
          expectedStoredContent: remoteContent,
        ),
        note.id,
      );
      expect((await note.readStoredEditorState())!.content, merged);
    });

    test(
      'a guarded text save preserves newer metadata without a text change',
      () async {
        final base = _content('Note', _doc(['base']));
        final note = Note(title: 'Note', content: base);
        await note.save();
        await db.update(
          'note',
          {'pinned': 1, 'labels': 'Remote label'},
          where: 'id = ?',
          whereArgs: [note.id],
        );
        await note.saveEditorSnapshot(
          title: 'Note',
          content: _content('Note', _doc(['Edited'])),
          plainText: 'Edited',
          expectedStoredContent: base,
        );
        final stored = (await db.query('note')).single;
        expect(stored['pinned'], 1);
        expect(stored['labels'], 'Remote label');
      },
    );

    test('a guarded save refuses a stored row it cannot read', () async {
      final base = _content('Note', _doc(['base']));
      final note = Note(title: 'Note', content: base);
      await note.save();
      await db.update(
        'note',
        {'locked': 1, 'content': 'PIN-ciphertext'},
        where: 'id = ?',
        whereArgs: [note.id],
      );
      await expectLater(
        note.saveEditorSnapshot(
          title: 'Note',
          content: _content('Note', _doc(['base', 'edit'])),
          plainText: 'Note base edit',
          expectedStoredContent: base,
        ),
        throwsA(isA<NoteEditorBaseChanged>()),
      );
      final stored = (await db.query('note')).single;
      expect(stored['locked'], 1);
      expect(stored['content'], 'PIN-ciphertext');
    });

    test('a stale pin publishes only the current locked note', () async {
      final note = Note(
        title: 'Note',
        content: _content('Note', _doc(['secret'])),
      );
      await note.save();
      await db.update('note', {
        'locked': 1,
        'content': 'PIN-ciphertext',
        'plain_text': '',
        'labels': 'Remote',
        'archived': 1,
      });
      Note? published;
      void listener(NoteEvent event) => published = event.note;
      Note.on('updated', listener);
      addTearDown(() => Note.off('updated', listener));
      expect(await note.updateMetadata((n) => n.pinned = true), note.id);
      final stored = (await db.query('note')).single;
      expect(stored['content'], 'PIN-ciphertext');
      expect(stored['archived'], 1);
      expect(stored['labels'], 'Remote');
      expect(stored['pinned'], 1);
      expect(published!.locked, isTrue);
      expect(published!.content, 'PIN-ciphertext');
    });

    test(
      'saving a sketch preserves text and labels received while open',
      () async {
        final note = Note(
          title: 'Note',
          content: _content('Note', _doc(['base'])),
        );
        await note.save();
        final remote = _content('Note', _doc(['new paragraph']));
        await applyRemote(note.id!, remote, labels: 'Remote');
        await note.persistSketchMutation(() async {
          note.attachments.add(
            NoteAttachment.sketch(SketchData(strokesFilePath: '/s.json')),
          );
        });
        final stored = (await db.query('note')).single;
        expect(stored['content'], remote);
        expect(stored['labels'], 'Remote');
        expect(stored['attachments'], contains('/s.json'));
      },
    );

    test(
      'clearing rechecks the sketch after the stored drawing changes',
      () async {
        final sketch = SketchData(strokesFilePath: '/old.json');
        final note = Note(
          title: 'Draft',
          attachments: [NoteAttachment.sketch(sketch)..id = 'drawing'],
        );
        await note.save();
        final remote = NoteAttachment.sketch(
          SketchData(strokesFilePath: '/new.json'),
        )..id = 'drawing';
        await db.update('note', {
          'attachments': jsonEncode([remote.toJson()]),
        });
        final removed = await note.removeSketchIfCurrent(
          sketch,
          () async => sketch.strokesFilePath == '/old.json',
        );
        expect(removed, isNull);
        expect(sketch.strokesFilePath, '/new.json');
        expect(
          (await db.query('note')).single['attachments'],
          contains('/new.json'),
        );
      },
    );

    test('renaming a recording keeps a remote transcript and text', () async {
      final recording = NoteRecording(src: '/voice.m4a');
      final note = Note(
        title: 'Note',
        attachments: [NoteAttachment.audio(recording)],
      );
      await note.save();
      final remoteText = _content('Note', _doc(['remote']));
      final remote = NoteRecording(
        src: recording.src,
        transcript: 'transcribed',
      );
      await db.update('note', {
        'content': remoteText,
        'attachments': jsonEncode([NoteAttachment.audio(remote).toJson()]),
      });
      await note.updateRecording(
        NoteRecording(src: recording.src, title: 'Renamed'),
      );
      final saved = (await Note.findById(note.id!))!;
      expect(saved.content, remoteText);
      expect(saved.recordings.single.title, 'Renamed');
      expect(saved.recordings.single.transcript, 'transcribed');
    });

    test(
      'draft cleanup never deletes remote changes or a reused local id',
      () async {
        final draft = _content('Tasks', _doc(['']));
        final note = Note(title: 'Tasks', content: draft);
        await note.save();
        final fresh = _content('Tasks', _doc(['remote task']));
        await db.update('note', {'content': fresh});
        expect(await note.delete(expectedDraftContent: draft), 0);
        expect((await db.query('note')).single['content'], fresh);
        await db.update('note', {'content': draft, 'sync_id': 'replacement'});
        expect(await note.delete(expectedDraftContent: draft), 0);
        expect(await note.updateMetadata((n) => n.pinned = true), -1);
        expect(note.pinned, isFalse);
        expect(await note.save(), -1);
        final row = (await db.query('note')).single;
        expect(row['sync_id'], 'replacement');
        expect(row['pinned'], 0);
      },
    );

    test('a metadata change that fails undoes only itself', () async {
      final note = Note(title: 'Note', content: _content('Note', _doc(['a'])));
      await note.save();
      await db.update('note', {'sync_id': 'replacement'});
      final failed = note.updateMetadata(
        (n) => n
          ..pinned = true
          ..labels = 'Mine',
      );
      note.labels = 'Newer';
      expect(note.pinned, isTrue, reason: 'shown before it is stored');
      expect(await failed, -1);
      expect(note.pinned, isFalse);
      expect(note.labels, 'Newer');

      await db.close();
      await expectLater(
        note.updateMetadata((n) => n.archived = true),
        throwsA(anything),
      );
      expect(note.archived, isFalse);

      final draft = Note(title: '', content: '');
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await Note.createTable(db);
      AppState.db = db;
      expect(await draft.updateMetadata((n) => n.pinned = true), -1);
      expect(draft.pinned, isTrue, reason: 'the first save stores it');
    });

    test('a plain save never undoes a lock made elsewhere', () async {
      final note = Note(title: 'Note', content: _content('Note', _doc(['a'])));
      await note.save();
      await db.update(
        'note',
        {'locked': 1, 'content': 'PIN-ciphertext'},
        where: 'id = ?',
        whereArgs: [note.id],
      );
      note.content = _content('Note', _doc(['a', 'image added']));
      expect(await note.save(), -1);
      final stored = (await db.query('note')).single;
      expect(stored['locked'], 1);
      expect(stored['content'], 'PIN-ciphertext');
    });

    test('a guarded save restores a note deleted meanwhile', () async {
      final base = _content('Note', _doc(['base']));
      final note = Note(title: 'Note', content: base);
      await note.save();
      await db.delete('note', where: 'id = ?', whereArgs: [note.id]);
      final edited = _content('Note', _doc(['base', 'edit']));
      await note.saveEditorSnapshot(
        title: 'Note',
        content: edited,
        plainText: 'Note base edit',
        expectedStoredContent: base,
      );
      expect((await note.readStoredEditorState())!.content, edited);
    });

    test(
      'a metadata change keeps text another device stored meanwhile',
      () async {
        final note = Note(
          title: 'Note',
          content: _content('Note', _doc(['base'])),
        );
        await note.save();
        final remoteContent = _content('Note', _doc(['base', 'remote work']));
        await db.update(
          'note',
          {'content': remoteContent, 'labels': 'Remote label'},
          where: 'id = ?',
          whereArgs: [note.id],
        );
        await note.updateMetadata((value) => value.pinned = true);
        final stored = (await db.query('note')).single;
        expect(stored['pinned'], 1);
        expect(stored['labels'], 'Remote label');
        expect((await note.readStoredEditorState())!.content, remoteContent);
        expect(note.content, remoteContent);
        expect(note.pinned, isTrue);
      },
    );

    test('a guarded save keeps attachment data stored meanwhile', () async {
      NoteAttachment image(String src) => NoteAttachment.image(
        NoteImage(
          src: src,
          size: 4,
          index: 0,
          aspectRatio: '1:1',
          lastModified: src,
        ),
      )..id = 'photo';
      final base = _content('Note', _doc(['base']));
      final note = Note(
        title: 'Note',
        content: base,
        attachments: [image('/old.jpg')],
      );
      await note.save();
      final held = note.attachments.single;
      final viewed = held.image!;
      await db.update(
        'note',
        {
          'attachments': jsonEncode([image('/new.jpg').toJson()]),
        },
        where: 'id = ?',
        whereArgs: [note.id],
      );
      await note.saveEditorSnapshot(
        title: 'Note',
        content: _content('Note', _doc(['base', 'edit'])),
        plainText: 'Note base edit',
        expectedStoredContent: base,
      );
      expect(identical(note.attachments.single, held), isTrue);
      expect(identical(held.image, viewed), isTrue);
      expect(viewed.src, '/new.jpg');
      expect(note.hasImage(viewed), isTrue);
      final stored = jsonDecode(
        (await db.query('note')).single['attachments'] as String,
      ) as List;
      expect(((stored.single as Map)['data'] as Map)['src'], '/new.jpg');
    });

    test(
      'a guarded save keeps attachment objects and ids assigned here',
      () async {
        final base = _content('Note', _doc(['base']));
        final note = Note(
          title: 'Note',
          content: base,
          attachments: [
            NoteAttachment.image(
              NoteImage(
                src: '/images/a.jpg',
                size: 4,
                index: 0,
                aspectRatio: '1:1',
                lastModified: '2026-07-20T00:00:00.000Z',
              ),
            ),
          ],
        );
        await note.save();
        final held = note.attachments.single..id = 'inline';
        await note.saveEditorSnapshot(
          title: 'Note',
          content: _content('Note', _doc(['base', 'attachment://inline'])),
          plainText: 'Note base',
          expectedStoredContent: base,
        );
        expect(identical(note.attachments.single, held), isTrue);
        final stored = jsonDecode(
          (await db.query('note')).single['attachments'] as String,
        ) as List;
        expect((stored.single as Map)['id'], 'inline');
      },
    );

    Future<void> settle(
      WidgetTester tester,
      bool Function() done, {
      int rounds = 200,
    }) async {
      for (var i = 0; i < rounds && !done(); i++) {
        await tester.pump(const Duration(milliseconds: 50));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
      }
    }

    Future<String?> storedContent(WidgetTester tester, int id) async {
      String? value;
      await tester.runAsync(() async {
        final row = (await db.query(
          'note',
          where: 'id = ?',
          whereArgs: [id],
        )).single;
        value = row['content'] as String?;
      });
      return value;
    }

    Widget host(Note note) => MaterialApp(
      localizationsDelegates: betterKeepLocalizationDelegates,
      supportedLocales: betterKeepSupportedLocales,
      home: NoteEditor(note: note),
    );

    QuillController editorController(WidgetTester tester) =>
        tester.widget<QuillEditor>(find.byType(QuillEditor).first).controller;

    testWidgets('an open editor takes in a revision from another device', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late Note note;
      final staleCell = _bullets(['keep', 'stale extra']);
      final freshCell = _bullets(['keep', 'hours of work']);
      await tester.runAsync(() async {
        note = Note(
          title: 'Table',
          content: _content(
            'Table',
            _withTable(_table(cells: {'0:0': staleCell})),
          ),
        );
        await note.save();
      });
      await tester.pumpWidget(host(note));
      await settle(tester, () => false, rounds: 20);

      final remoteContent = _content(
        'Table',
        _withTable(_table(cells: {'0:0': freshCell})),
      );
      await tester.runAsync(() => applyRemote(note.id!, remoteContent));
      await settle(
        tester,
        () =>
            jsonEncode(editorController(tester).document.toDelta().toJson())
                .contains('hours of work'),
      );
      final shown = jsonEncode(
        editorController(tester).document.toDelta().toJson(),
      );
      expect(shown, contains('hours of work'));
      expect(shown, isNot(contains('stale extra')));

      final controller = editorController(tester);
      controller.replaceText(
        controller.document.length - 1,
        0,
        'phone edit',
        null,
      );
      await tester.pump(const Duration(seconds: 1));
      String? saved;
      for (var i = 0; i < 40; i++) {
        await settle(tester, () => false, rounds: 5);
        saved = await storedContent(tester, note.id!);
        if (saved?.contains('phone edit') ?? false) break;
      }
      expect(saved, contains('phone edit'));
      expect(saved, contains('hours of work'));
      expect(saved, isNot(contains('stale extra')));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    testWidgets('an open editor takes a remote format on its last line', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      List<dynamic> body(Map<String, dynamic>? lastLine) => [
        {
          'insert': 'Bold',
          'attributes': {'bold': true},
        },
        {'insert': ' intro\nMiddle\n'},
        {
          'insert': 'Italic',
          'attributes': {'italic': true},
        },
        {'insert': ' tail'},
        {'insert': '\n', 'attributes': ?lastLine},
      ];
      late Note note;
      await tester.runAsync(() async {
        note = Note(title: 'Log', content: _content('Log', body(null)));
        await note.save();
      });
      await tester.pumpWidget(host(note));
      await settle(tester, () => false, rounds: 20);
      final document = editorController(tester).document;

      await tester.runAsync(
        () => applyRemote(note.id!, _content('Log', body({'list': 'bullet'}))),
      );
      Map<String, dynamic>? lastAttributes() =>
          editorController(tester).document
                  .toDelta()
                  .toJson()
                  .last['attributes']
              as Map<String, dynamic>?;
      await settle(tester, () => lastAttributes() != null);
      expect(lastAttributes(), {'list': 'bullet'});
      expect(identical(editorController(tester).document, document), isTrue);
      expect(editorController(tester).hasUndo, isFalse);
      expect(
        editorController(tester).document.toPlainText(),
        contains('Italic tail'),
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    testWidgets('a save racing an unannounced revision merges first', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late Note note;
      await tester.runAsync(() async {
        note = Note(title: 'Log', content: _content('Log', _doc(['day one'])));
        await note.save();
      });
      await tester.pumpWidget(host(note));
      await settle(tester, () => false, rounds: 20);

      final controller = editorController(tester);
      controller.replaceText(0, 0, 'phone: ', null);
      await tester.runAsync(() async {
        final other = await Note.findById(note.id!);
        other!
          ..content = _content('Log', _doc(['day one', 'day two on desktop']))
          ..pinned = true
          ..labels = 'Remote label'
          ..updatedAt = DateTime.now().toUtc();
        await db.update(
          'note',
          await other.toJsonAsync(),
          where: 'id = ?',
          whereArgs: [note.id],
        );
      });
      await tester.pump(const Duration(seconds: 1));
      String? saved;
      for (var i = 0; i < 40; i++) {
        await settle(tester, () => false, rounds: 5);
        saved = await storedContent(tester, note.id!);
        if (saved?.contains('phone') ?? false) break;
      }
      expect(saved, contains('phone: day one'));
      expect(saved, contains('day two on desktop'));
      expect(controller.document.toPlainText(), contains('day two on desktop'));
      final persisted = await tester.runAsync(() => Note.findById(note.id!));
      expect(persisted!.pinned, isTrue);
      expect(persisted.labels, 'Remote label');
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    testWidgets(
      'locking during a remote lock writes only PIN-protected edits',
      (tester) async {
        tester.view.physicalSize = const Size(900, 1200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        Note.lockFileOperationsOverride = _NoAttachments();
        addTearDown(() => Note.lockFileOperationsOverride = null);
        final note = Note(
          title: 'Log',
          content: _content('Log', _doc(['base'])),
        );
        await tester.runAsync(() => note.save());
        await tester.pumpWidget(host(note));
        await settle(tester, () => false, rounds: 20);
        editorController(tester).replaceText(0, 0, 'private ', null);
        tester
            .widget<NoteEditorOverflowMenu>(find.byType(NoteEditorOverflowMenu))
            .onLockedChanged!(true);
        await settle(
          tester,
          () => find.byType(TextFormField).evaluate().length == 2,
        );
        final original = note.content;
        String? beforeLock;
        Note.lockBeforeCommitOverride = (candidate) async {
          if (!identical(candidate, note)) return;
          beforeLock = (await db.query('note')).single['content'] as String?;
          await db.update('note', {'locked': 1, 'content': 'remote'});
        };
        addTearDown(() => Note.lockBeforeCommitOverride = null);
        await tester.pump(const Duration(seconds: 2));
        await tester.enterText(find.byType(TextFormField).first, '2468');
        await tester.enterText(find.byType(TextFormField).last, '2468');
        await tester.tap(find.widgetWithText(ElevatedButton, 'Lock'));
        final rows = <Map<String, Object?>>[];
        for (var i = 0; i < 40 && rows.length < 2; i++) {
          await settle(tester, () => false, rounds: 5);
          rows
            ..clear()
            ..addAll(
              (await tester.runAsync(() => db.query('note', orderBy: 'id')))!,
            );
        }
        expect(rows, hasLength(2));
        expect(beforeLock, original);
        expect(rows.first['content'], 'remote');
        expect(rows.last['locked'], 1);
        expect(rows.last['plain_text'], isNot(contains('private')));
        expect(
          await tester.runAsync(
            () => decrypt(rows.last['content'] as String, '2468'),
          ),
          contains('private base'),
        );
        await tester.pumpWidget(const SizedBox());
      },
    );

    group('edits made before choosing a PIN', () {
      setUp(() {
        LockDraftStore.masterKeyOverride = Uint8List.fromList(
          List.generate(32, (i) => i),
        );
        LockDraftStore.simulateRestart();
        NoteLockJournal.resetQueueForTesting();
        Note.lockFileOperationsOverride = _NoAttachments();
      });
      tearDown(() {
        LockDraftStore.masterKeyOverride = null;
        Note.lockFileOperationsOverride = null;
      });

      Future<List<Map<String, Object?>>> drafts(WidgetTester tester) async =>
          (await tester.runAsync(() async {
            final exists = await db.rawQuery(
              "SELECT 1 FROM sqlite_master WHERE name = 'lock_draft'",
            );
            return exists.isEmpty
                ? <Map<String, Object?>>[]
                : await db.query('lock_draft');
          }))!;

      Future<List<Map<String, Object?>>> notes(WidgetTester tester) async =>
          (await tester.runAsync(() => db.query('note', orderBy: 'id')))!;

      Future<void> openPinDialog(WidgetTester tester, Note note) async {
        tester.view.physicalSize = const Size(900, 1200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(host(note));
        await settle(tester, () => false, rounds: 20);
        editorController(tester).replaceText(0, 0, 'private ', null);
        tester
            .widget<NoteEditorOverflowMenu>(find.byType(NoteEditorOverflowMenu))
            .onLockedChanged!(true);
        await settle(
          tester,
          () => find.byType(TextFormField).evaluate().length == 2,
        );
        await settle(tester, () => false, rounds: 20);
      }

      Future<Note> savedNote(WidgetTester tester) async {
        final note = Note(
          title: 'Log',
          content: _content('Log', _doc(['base'])),
        );
        await tester.runAsync(() => note.save());
        return note;
      }

      Future<void> restart(WidgetTester tester) async {
        await tester.pumpWidget(const SizedBox());
        await settle(tester, () => false, rounds: 10);
        LockDraftStore.simulateRestart();
        await tester.runAsync(LockDraftStore.recover);
      }

      Future<void> choosePin(WidgetTester tester) async {
        await tester.enterText(find.byType(TextFormField).first, '2468');
        await tester.enterText(find.byType(TextFormField).last, '2468');
        await tester.tap(find.widgetWithText(ElevatedButton, 'Lock'));
      }

      testWidgets('are kept encrypted and restored after the app was killed', (
        tester,
      ) async {
        final note = await savedNote(tester);
        await openPinDialog(tester, note);
        final draft = (await drafts(tester)).single;
        expect(draft.values.join(), isNot(contains('private')));
        expect(
          (await notes(tester)).single['content'],
          isNot(contains('private')),
        );

        // The dialog of this process is still open.
        await tester.runAsync(LockDraftStore.recover);
        expect(await drafts(tester), hasLength(1));
        expect(
          (await notes(tester)).single['content'],
          isNot(contains('private')),
        );

        await restart(tester);
        final row = (await notes(tester)).single;
        expect(row['content'], contains('private base'));
        expect((row['plain_text'] as String).trim(), 'private base');
        expect(row['locked'], 0);
        expect(await drafts(tester), isEmpty);
      });

      testWidgets('are merged with changes from another device', (
        tester,
      ) async {
        final note = await savedNote(tester);
        await openPinDialog(tester, note);
        await tester.runAsync(
          () => applyRemote(
            note.id!,
            _content('Log', _doc(['base', 'remote line'])),
          ),
        );
        await restart(tester);
        final content = (await notes(tester)).single['content'] as String;
        expect(content, contains('private base'));
        expect('remote line'.allMatches(content), hasLength(1));
      });

      testWidgets('restore a note that had never been saved, once', (
        tester,
      ) async {
        await openPinDialog(tester, Note(content: '', labels: 'Work'));
        expect(await notes(tester), isEmpty);
        final draft = (await drafts(tester)).single;
        await restart(tester);
        final row = (await notes(tester)).single;
        expect(row['content'], contains('private'));
        expect(row['labels'], 'Work');

        // As if the app was killed before the draft could be removed.
        await tester.runAsync(() => db.insert('lock_draft', draft));
        await restart(tester);
        expect(await notes(tester), hasLength(1));
        expect(await drafts(tester), isEmpty);
      });

      for (final isNew in [false, true]) {
        testWidgets(
          'leave with the lock commit (${isNew ? 'new' : 'saved'} note)',
          (tester) async {
            final note = isNew ? Note(content: '') : await savedNote(tester);
            await openPinDialog(tester, note);
            expect(await drafts(tester), hasLength(1));
            // Runs right after the commit, where the app could be killed.
            Future<List<Map<String, Object?>>>? atCommit;
            Note.lockCommittedNotifierOverride = (_, _) =>
                atCommit = db.query('lock_draft');
            addTearDown(() => Note.lockCommittedNotifierOverride = null);
            await choosePin(tester);
            await settle(tester, () => atCommit != null, rounds: 1000);
            expect(atCommit, isNotNull);
            expect(await tester.runAsync(() => atCommit!), isEmpty);
            await restart(tester);
            final row = (await notes(tester)).single;
            expect(row['locked'], 1);
            expect(row.values.join(), isNot(contains('private')));
          },
        );
      }

      testWidgets('stay kept when locking fails', (tester) async {
        final note = await savedNote(tester);
        await openPinDialog(tester, note);
        var failed = false;
        Note.lockBeforeCommitOverride = (_) async {
          failed = true;
          throw StateError('full');
        };
        addTearDown(() => Note.lockBeforeCommitOverride = null);
        await choosePin(tester);
        await settle(tester, () => failed, rounds: 1000);
        await settle(tester, () => false, rounds: 20);
        expect(failed, isTrue);
        expect((await notes(tester)).single['locked'], 0);
        expect(await drafts(tester), hasLength(1));
        await tester.pump(const Duration(seconds: 5));
      });

      testWidgets('are saved normally when the dialog is cancelled', (
        tester,
      ) async {
        final note = await savedNote(tester);
        await openPinDialog(tester, note);
        Navigator.of(tester.element(find.byType(TextFormField).first)).pop();
        await settle(tester, () => false, rounds: 10);
        expect(await drafts(tester), hasLength(1));
        await tester.pump(const Duration(seconds: 2));
        await settle(tester, () => false, rounds: 20);
        expect(
          (await notes(tester)).single['content'],
          contains('private base'),
        );
        expect(await drafts(tester), isEmpty);
      });

      testWidgets('are never written without the account key', (tester) async {
        LockDraftStore.masterKeyOverride = null;
        await openPinDialog(tester, await savedNote(tester));
        expect(await drafts(tester), isEmpty);
      });

      testWidgets('wait for the right key instead of being dropped', (
        tester,
      ) async {
        await openPinDialog(tester, await savedNote(tester));
        final key = LockDraftStore.masterKeyOverride;
        LockDraftStore.masterKeyOverride = Uint8List(32);
        await restart(tester);
        expect(await drafts(tester), hasLength(1));
        LockDraftStore.masterKeyOverride = key;
        await restart(tester);
        expect(
          (await notes(tester)).single['content'],
          contains('private base'),
        );
      });

      testWidgets('become a new note if the note was locked elsewhere', (
        tester,
      ) async {
        await openPinDialog(tester, await savedNote(tester));
        await tester.runAsync(
          () => db.update('note', {'locked': 1, 'content': 'remote'}),
        );
        await restart(tester);
        final rows = await notes(tester);
        expect(rows, hasLength(2));
        expect(rows.first['content'], 'remote');
        expect(rows.last['content'], contains('private base'));
        expect(await drafts(tester), isEmpty);
      });
    });

    testWidgets('edits to a note locked elsewhere are kept as a new note', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late Note note;
      await tester.runAsync(() async {
        note = Note(
          title: 'Log',
          content: _content('Log', _doc(['day one'])),
          attachments: [
            NoteAttachment.image(
              NoteImage(
                src: '/photo.jpg',
                size: 3,
                index: 0,
                aspectRatio: '1',
                lastModified: '2026-01-01',
              ),
            )..id = 'photo',
          ],
        );
        await note.save();
      });
      await tester.pumpWidget(host(note));
      await settle(tester, () => false, rounds: 20);

      final copying = Completer<void>();
      final release = Completer<void>();
      NoteEditorActionService.beforeCopyOverride = () {
        if (!copying.isCompleted) copying.complete();
        return release.future;
      };
      addTearDown(() => NoteEditorActionService.beforeCopyOverride = null);
      final controller = editorController(tester);
      controller.replaceText(0, 0, 'phone: ', null);
      await tester.runAsync(
        () => db.update(
          'note',
          {'locked': 1, 'content': 'PIN-ciphertext'},
          where: 'id = ?',
          whereArgs: [note.id],
        ),
      );
      for (var i = 0; i < 40 && !copying.isCompleted; i++) {
        await settle(tester, () => false, rounds: 5);
      }
      expect(copying.isCompleted, isTrue);
      await tester.pump();
      expect(controller.readOnly, isTrue);
      expect(
        tester
            .widget<QuillEditor>(find.byType(QuillEditor).first)
            .config
            .checkBoxReadOnly,
        isTrue,
      );
      release.complete();
      List<Map<String, Object?>> rows = const [];
      for (var i = 0; i < 40 && rows.length < 2; i++) {
        await settle(tester, () => false, rounds: 5);
        rows = (await tester.runAsync(() => db.query('note', orderBy: 'id')))!;
      }
      expect(rows, hasLength(2));
      expect(rows.first['content'], 'PIN-ciphertext');
      final copy = await tester.runAsync(
        () => Note.findById(rows.last['id'] as int),
      );
      expect(copy!.content, contains('phone: day one'));
      expect(copy.locked, isFalse);
      expect(copy.attachments.map((a) => a.id), ['photo']);
      expect(controller.readOnly, isTrue);
      await tester.pump();
      final title = tester.widget<TextField>(
        find.byWidgetPredicate(
          (widget) => widget is TextField && widget.controller?.text == 'Log',
        ),
      );
      expect(title.readOnly, isTrue);
      await tester.tap(find.byKey(const ValueKey('note_editor_overflow_menu')));
      await tester.pumpAndSettle();
      expect(find.text('Archive'), findsOneWidget);
      expect(find.text('Read Only'), findsNothing);
      expect(find.text('Locked'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    testWidgets('a copy stored before its save fails is not made again', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late Note note;
      await tester.runAsync(() async {
        note = Note(title: 'Log', content: _content('Log', _doc(['day one'])));
        await note.save();
      });
      final copying = Completer<void>();
      final release = Completer<void>();
      NoteEditorActionService.beforeCopyOverride = () {
        if (!copying.isCompleted) copying.complete();
        return release.future;
      };
      final previousTrigger = Note.syncTriggerOverride;
      addTearDown(() {
        NoteEditorActionService.beforeCopyOverride = null;
        Note.syncTriggerOverride = previousTrigger;
      });
      await tester.pumpWidget(host(note));
      await settle(tester, () => false, rounds: 20);

      final controller = editorController(tester);
      controller.replaceText(0, 0, 'phone: ', null);
      await tester.runAsync(
        () => db.update(
          'note',
          {'locked': 1, 'content': 'PIN-ciphertext'},
          where: 'id = ?',
          whereArgs: [note.id],
        ),
      );
      for (var i = 0; i < 40 && !copying.isCompleted; i++) {
        await settle(tester, () => false, rounds: 5);
      }
      expect(copying.isCompleted, isTrue);
      Note.syncTriggerOverride = () => throw StateError('listener failed');
      release.complete();
      List<Map<String, Object?>> stored = const [];
      for (var i = 0; i < 40 && stored.length < 2; i++) {
        await settle(tester, () => false, rounds: 5);
        stored = (await tester.runAsync(() => db.query('note')))!;
      }
      expect(stored, hasLength(2));
      await settle(tester, () => false, rounds: 20);
      Note.syncTriggerOverride = previousTrigger;
      controller.replaceText(0, 0, 'later ', null);
      await tester.pump(const Duration(seconds: 2));
      await settle(tester, () => false, rounds: 20);

      final rows = (await tester.runAsync(
        () => db.query('note', orderBy: 'id'),
      ))!;
      expect(rows, hasLength(2));
      expect(rows.first['content'], 'PIN-ciphertext');
      expect(controller.readOnly, isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    testWidgets('closing while a revision merges keeps that revision', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late Note note;
      await tester.runAsync(() async {
        note = Note(title: 'Log', content: _content('Log', _doc(['day one'])));
        await note.save();
      });
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          localizationsDelegates: betterKeepLocalizationDelegates,
          supportedLocales: betterKeepSupportedLocales,
          home: const SizedBox(),
        ),
      );
      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(builder: (_) => NoteEditor(note: note)),
        ),
      );
      await settle(tester, () => false, rounds: 20);

      final controller = editorController(tester);
      controller.replaceText(0, 0, 'phone: ', null);
      await tester.runAsync(
        () => applyRemote(
          note.id!,
          _content('Log', _doc(['day one', 'day two on desktop'])),
          pinned: true,
          labels: 'Closing remote label',
        ),
      );
      unawaited(navigator.currentState!.maybePop());
      String? saved;
      for (var i = 0; i < 40; i++) {
        await settle(tester, () => false, rounds: 5);
        saved = await storedContent(tester, note.id!);
        if (saved?.contains('phone') ?? false) break;
      }
      expect(saved, contains('phone: day one'));
      expect(saved, contains('day two on desktop'));
      final afterClose = await tester.runAsync(() => Note.findById(note.id!));
      expect(afterClose!.pinned, isTrue);
      expect(afterClose.labels, 'Closing remote label');
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    group('saves still queued when the editor is gone', () {
      late Note note;

      Future<void> open(WidgetTester tester) async {
        tester.view.physicalSize = const Size(900, 1200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.runAsync(() async {
          note = Note(
            title: 'Log',
            content: _content('Log', _doc(['', 'day two'])),
          );
          await note.save();
        });
        await tester.pumpWidget(host(note));
        await settle(tester, () => false, rounds: 20);
      }

      // The app was sent to the background, which saves immediately. Nothing
      // reaches the database before the next [settle].
      void type(WidgetTester tester, int at, String text) {
        editorController(tester).replaceText(at, 0, text, null);
        (tester.state(find.byType(NoteEditor)) as WidgetsBindingObserver)
            .didChangeAppLifecycleState(AppLifecycleState.paused);
      }

      Future<List<String>> storedLines(WidgetTester tester) async {
        final content = NoteEditorContent.parse(
          await storedContent(tester, note.id!),
        );
        return _text(content.body).split('\n')..removeLast();
      }

      testWidgets('keep one copy of the text being typed', (tester) async {
        await open(tester);
        type(tester, 0, 'Hel');
        type(tester, 3, 'lo');
        await tester.pumpWidget(const SizedBox());
        await settle(tester, () => false, rounds: 20);
        expect(await storedLines(tester), ['Hello', 'day two']);
      });

      testWidgets('keep one copy beside an edit from elsewhere', (
        tester,
      ) async {
        await open(tester);
        type(tester, 0, 'Hel');
        type(tester, 3, 'lo');
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() async {
          await db.update('note', {
            'content': _content('Log', _doc(['', 'day two, desktop'])),
          });
        });
        await settle(tester, () => false, rounds: 20);
        expect(await storedLines(tester), ['Hello', 'day two, desktop']);
      });

      testWidgets('do not undo a merge the open editor already saved', (
        tester,
      ) async {
        await open(tester);
        // Holds the second save after the first one, which ran in the editor.
        final gate = Completer<void>();
        var saves = 0;
        Note.syncTriggerOverride = () {
          if (saves++ > 0) return;
          unawaited(
            note
                .persistSketchMutation(() async {
                  await gate.future;
                  throw StateError('released');
                })
                .catchError((Object _) {}),
          );
        };
        type(tester, 0, 'Hel');
        type(tester, 3, 'lo');
        editorController(tester).replaceText(5, 0, ' again', null);
        await tester.runAsync(() async {
          await db.update('note', {
            'content': _content('Log', _doc(['', 'day two, desktop'])),
          });
        });
        await settle(tester, () => saves > 0);
        expect(await storedLines(tester), ['Hello again', 'day two, desktop']);
        await tester.pumpWidget(const SizedBox());
        gate.complete();
        await settle(tester, () => false, rounds: 20);
        expect(await storedLines(tester), ['Hello again', 'day two, desktop']);
      });
    });

    // Recordings need the plugin only to exist; nothing is played.
    void mockAudioPlayers(WidgetTester tester) {
      const name = 'xyz.luan/audioplayers';
      final messenger = tester.binding.defaultBinaryMessenger;
      final channels = <String>{};
      void mock(String channel, [void Function(MethodCall call)? onCall]) {
        channels.add(channel);
        messenger.setMockMethodCallHandler(MethodChannel(channel), (
          call,
        ) async {
          onCall?.call(call);
          return null;
        });
      }

      mock('$name.global');
      mock('$name.global/events');
      mock(name, (call) {
        if (call.method != 'create') return;
        mock('$name/events/${(call.arguments as Map)['playerId']}');
      });
      addTearDown(() {
        for (final channel in channels) {
          messenger.setMockMethodCallHandler(MethodChannel(channel), null);
        }
      });
    }

    Widget messengerHost(Widget home) => MaterialApp(
      scaffoldMessengerKey: AppState.scaffoldMessengerKey,
      localizationsDelegates: betterKeepLocalizationDelegates,
      supportedLocales: betterKeepSupportedLocales,
      home: home,
    );

    for (final locked in [false, true]) {
      testWidgets(
        'a recording ${locked ? 'that cannot be deleted keeps' : 'is deleted with'} its links',
        (tester) async {
          tester.view.physicalSize = const Size(900, 1200);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final note = Note(
            title: 'Log',
            content: _content('Log', [
              {
                'insert': 'spoken',
                'attributes': {'link': 'audio://0'},
              },
              {'insert': '\n'},
            ]),
            attachments: [
              NoteAttachment.audio(NoteRecording(src: '/missing.m4a')),
            ],
          );
          mockAudioPlayers(tester);
          await tester.runAsync(() => note.save());
          await tester.pumpWidget(messengerHost(NoteEditor(note: note)));
          await settle(tester, () => false, rounds: 20);
          if (locked) {
            await tester.runAsync(() => db.update('note', {'locked': 1}));
          }

          tester
              .widget<NoteAudioPlayer>(find.byType(NoteAudioPlayer))
              .onDelete!();
          await settle(tester, () => false, rounds: 10);
          final text = jsonEncode(
            editorController(tester).document.toDelta().toJson(),
          );
          expect(text.contains('audio://0'), locked);
          expect(note.recordings, hasLength(locked ? 1 : 0));
          expect(
            find.text('Error saving note'),
            locked ? findsOneWidget : findsNothing,
          );

          if (locked) {
            ScaffoldMessenger.of(tester.element(find.byType(NoteEditor)))
                .removeCurrentSnackBar();
            await tester.pump();
            tester
                .widget<NoteAudioPlayer>(find.byType(NoteAudioPlayer))
                .onUpdate!(NoteRecording(src: '/missing.m4a', title: 'New'));
            await settle(tester, () => false, rounds: 10);
            expect(note.recordings.single.title, isNull);
            expect(find.text('Error saving note'), findsOneWidget);
          }
          await tester.pumpWidget(const SizedBox());
          await settle(tester, () => false, rounds: 5);
        },
      );

      testWidgets(
        'the viewer ${locked ? 'stays open when an image cannot be' : 'closes once its image is'} deleted',
        (tester) async {
          final image = NoteImage(
            src: '/missing.jpg',
            size: 4,
            index: 0,
            aspectRatio: '1:1',
            lastModified: '2026-07-20T00:00:00.000Z',
          );
          final note = Note(
            title: 'Log',
            content: _content('Log', _doc(['base'])),
            attachments: [NoteAttachment.image(image)],
          );
          await tester.runAsync(() => note.save());
          await tester.pumpWidget(messengerHost(const SizedBox()));
          final navigator = tester.state<NavigatorState>(
            find.byType(Navigator),
          );
          unawaited(
            navigator.push(
              MaterialPageRoute<void>(
                builder: (_) => ImageViewer(note: note, image: image),
              ),
            ),
          );
          await settle(tester, () => false, rounds: 10);
          if (locked) {
            await tester.runAsync(() => db.update('note', {'locked': 1}));
          }
          await tester.tap(find.byIcon(Icons.delete));
          await settle(tester, () => false, rounds: 10);
          await tester.tap(find.text('Delete').last);
          await settle(tester, () => false, rounds: 20);
          expect(note.images, hasLength(locked ? 1 : 0));
          expect(
            find.byType(ImageViewer),
            locked ? findsOneWidget : findsNothing,
          );
          expect(
            find.text('Error saving note'),
            locked ? findsOneWidget : findsNothing,
          );
          await tester.pumpWidget(const SizedBox());
          await settle(tester, () => false, rounds: 5);
        },
      );
    }

    testWidgets('leaving the viewer during a delete keeps the page below', (
      tester,
    ) async {
      final image = NoteImage(
        src: '/missing.jpg',
        size: 4,
        index: 0,
        aspectRatio: '1:1',
        lastModified: '2026-07-20T00:00:00.000Z',
      );
      final note = Note(
        title: 'Log',
        content: _content('Log', _doc(['base'])),
        attachments: [NoteAttachment.image(image)],
      );
      await tester.runAsync(() => note.save());
      await tester.pumpWidget(messengerHost(const Text('home')));
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      for (final page in [
        const Text('below'),
        ImageViewer(note: note, image: image),
      ]) {
        unawaited(
          navigator.push(MaterialPageRoute<void>(builder: (_) => page)),
        );
        await settle(tester, () => false, rounds: 10);
      }
      await tester.tap(find.byIcon(Icons.delete));
      await settle(tester, () => false, rounds: 10);
      // Nothing reaches the database before the next [settle].
      await tester.tap(find.text('Delete').last);
      await tester.pump();
      navigator.pop();
      // The clock stands still, so the viewer is leaving but still mounted.
      for (var i = 0; i < 200 && note.images.isNotEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      expect(find.byType(ImageViewer), findsOneWidget);
      await settle(tester, () => false, rounds: 20);
      expect(note.images, isEmpty);
      expect(find.text('below'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await settle(tester, () => false, rounds: 5);
    });

    testWidgets('the editor reports metadata that could not be stored', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final note = Note(title: 'Log', content: _content('Log', _doc(['a'])));
      await tester.runAsync(() => note.save());
      await tester.pumpWidget(messengerHost(NoteEditor(note: note)));
      await settle(tester, () => false, rounds: 20);
      await tester.runAsync(
        () => db.update('note', {'sync_id': 'replacement'}),
      );
      tester
          .widget<NoteEditorOverflowMenu>(find.byType(NoteEditorOverflowMenu))
          .onArchivedChanged(true);
      await settle(tester, () => false, rounds: 10);
      expect(note.archived, isFalse);
      expect(find.text('Failed to save the note'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await settle(tester, () => false, rounds: 5);
    });

    testWidgets('a stale note instance cannot overwrite stored edits', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late Note stale;
      final remoteContent = _content(
        'Plan',
        _doc(['shared', 'desktop paragraph']),
      );
      await tester.runAsync(() async {
        stale = Note(
          title: 'Plan',
          content: _content('Plan', _doc(['shared'])),
        );
        await stale.save();
        final other = await Note.findById(stale.id!);
        other!
          ..content = remoteContent
          ..updatedAt = DateTime.now().toUtc();
        await db.update(
          'note',
          await other.toJsonAsync(),
          where: 'id = ?',
          whereArgs: [stale.id],
        );
      });

      await tester.pumpWidget(host(stale));
      await settle(tester, () => false, rounds: 20);
      final controller = editorController(tester);
      controller.replaceText(0, 0, 'phone ', null);
      await tester.pump(const Duration(seconds: 1));
      String? saved;
      for (var i = 0; i < 40; i++) {
        await settle(tester, () => false, rounds: 5);
        saved = await storedContent(tester, stale.id!);
        if (saved?.contains('phone') ?? false) break;
      }
      expect(saved, contains('phone'));
      expect(saved, contains('desktop paragraph'));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  });
}

class _NoAttachments implements NoteLockFileOperations {
  @override
  String Function() get newId =>
      () => 'test-lock';
  @override
  NoteLockDocumentDirectory get documentDirectory =>
      () async => '/unused';
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('No attachments');
}
