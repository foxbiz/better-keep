import '../test/support/dropbox_http_fixture.dart';
import '../test/support/drive_http_fixture.dart';

import 'package:better_keep/services/external_sync/google_drive_sync_transport.dart';

import 'package:better_keep/services/external_sync/sync_replica_engine.dart';
import 'package:better_keep/services/external_sync/sync_metadata_index.dart';

import '../test/support/offline_firebase.dart';

import 'package:better_keep/services/firebase_backend.dart';
import 'package:better_keep/services/firebase_sync_preference.dart';
import 'package:better_keep/pages/home/home.dart';
import 'package:better_keep/services/sync_presentation.dart';

import 'account_file_cleanup_test.dart' as cleanup;

import 'package:better_keep/models/app_progress.dart';
import 'package:better_keep/services/note_sync_batch.dart';
import 'package:better_keep/services/sync_logout_check.dart';
import 'package:better_keep/components/sync_progress_widget.dart';

// Real platform SQLite/files/crypto, synthetic Dropbox HTTP boundary.
// The optional automatic matrix authenticates only with disposable emulators.
// Neither matrix touches a user's library/provider files.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:better_keep/components/note_card.dart';
import 'package:better_keep/l10n/app_localizations.dart';
import 'package:better_keep/pages/home/notes.dart';
import 'package:better_keep/pages/note_editor/note_editor.dart';
import 'package:better_keep/state.dart';
import 'package:better_keep/services/external_sync/replica_model_notifier.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:better_keep/models/file_sync_track.dart';
import 'package:better_keep/models/label.dart';
import 'package:better_keep/models/label_sync_track.dart';
import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_sync_track.dart';
import 'package:better_keep/models/note_table.dart';
import 'package:better_keep/models/sketch.dart';
import 'package:better_keep/services/sketch_preview_generator.dart';
import 'package:better_keep/services/reminder_coordinator.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:better_keep/services/sketch_strokes_file_service.dart';
import 'package:better_keep/services/file_system.dart';
import 'package:better_keep/services/note_sort_service.dart';
import 'package:better_keep/services/external_sync/dropbox_sync_transport.dart';
import 'package:better_keep/services/external_sync/file_sync_adapter.dart';
import 'package:better_keep/services/external_sync/external_sync_refresh.dart';
import 'package:better_keep/services/external_sync/external_sync_progress.dart';
import 'package:better_keep/services/cloud_session_recovery.dart';
import 'package:better_keep/services/external_sync/library_sync_session.dart';
import 'package:better_keep/services/external_sync/library_replica_content.dart';
import 'package:better_keep/services/external_sync/provider_http.dart';
import 'package:better_keep/services/external_sync/storage_connection_controller.dart';
import 'package:better_keep/services/external_sync/sync_attachment_store.dart';
import 'package:better_keep/services/external_sync/sync_cipher.dart';
import 'package:better_keep/services/external_sync/sync_mutation_journal.dart';
import 'package:better_keep/services/external_sync/sync_replica_store.dart';
import 'package:better_keep/services/external_sync/sync_revision.dart';
import 'package:better_keep/services/external_sync/sync_status_store.dart';
import 'package:better_keep/services/external_sync/storage_connection.dart';
import 'package:better_keep/services/external_sync/sync_change_signals.dart';
import 'package:better_keep/services/external_sync/sync_provider_adapter.dart';
import 'package:crypto/crypto.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:better_keep/utils/db_init.dart'
    if (dart.library.html) 'package:better_keep/utils/db_init_web.dart'
    if (dart.library.io) 'package:better_keep/utils/db_init_native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (const bool.fromEnvironment('NOTE_MERGE_QA')) {
    _registerConcurrentMergeTests();
    return;
  }
  if (const bool.fromEnvironment('DRIVE_RESTORE_BENCHMARK')) {
    _registerDriveRestoreBenchmark();
    return;
  }
  if (const bool.fromEnvironment('DOWNLOAD_RESUME_QA')) {
    _registerDownloadResumeTest();
    return;
  }
  if (const bool.fromEnvironment('UPLOAD_RESUME_QA')) {
    _registerUploadResumeTest();
    return;
  }
  if (const bool.fromEnvironment('SYNC_STRESS')) {
    if (kIsWeb) {
      testWidgets('browser sync skips unsupported reminder library scans', (
        tester,
      ) async {
        var initializations = 0;
        final coordinator = ReminderCoordinator.forTesting(
          initialize: () async {
            initializations++;
            throw StateError('Browser must not initialize reminder scheduling');
          },
        );
        for (var i = 0; i < 1000; i++) {
          coordinator.requestReconciliation();
        }
        await coordinator.waitForRequestedReconciliation();
        await coordinator.reconcileAll();
        expect(initializations, 0);
      });
    }
    testWidgets('1000-note image sync stress and durable retry', (
      tester,
    ) async {
      await _stressMatrix(tester);
    }, timeout: const Timeout(Duration(minutes: 30)));
    return;
  }
  cleanup.registerFileCleanupTest();

  testWidgets(
    'free login restores nine notes and image; unchanged refresh completes',
    (tester) async {
      initializeDb();
      final files = await fileSystem();
      final root = p.join(
        await files.documentDir,
        'sync-restore-qa-${DateTime.now().microsecondsSinceEpoch}',
      );
      final server = DropboxHttpFixture();
      final replicas = <_Replica>[];
      addTearDown(() async {
        for (final replica in replicas) {
          await replica.session.close();
          replica.client.close();
          await replica.db.close();
          await deleteDatabase(replica.db.path);
        }
        await _deleteTestFiles(files, root);
      });
      final a = await _Replica.create(files, p.join(root, 'a'), server);
      replicas.add(a);
      final image = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNwWXXmPwAFqgK6oQQFNwAAAABJRU5ErkJggg==',
      );
      final imagePath = p.join(a.root, 'image.png');
      await files.writeBytes(imagePath, image);
      for (var i = 0; i < 9; i++) {
        await a.db.insert('note', {
          'id': i + 1,
          'sync_id': 'restore-note-$i',
          'title': 'QA restore $i',
          'content': jsonEncode([
            {'insert': 'QA content $i\n'},
          ]),
          'created_at': '2030-01-01T00:00:00.000Z',
          'updated_at': '2030-01-01T00:00:01.000Z',
          'attachments': jsonEncode(
            i == 0
                ? [
                    {
                      'id': 'image',
                      'type': 'image',
                      'data': {
                        'src': imagePath,
                        'size': image.length,
                        'index': 0,
                        'aspectRatio': '1:1',
                        'lastModified': '',
                      },
                    },
                  ]
                : [],
          ),
        });
      }
      await a.sync();
      // A small visible library can retain many deletions. Restore must process
      // that history without re-creating notes or downloading obsolete payloads.
      for (var i = 0; i < 100; i++) {
        await a.adapter.publish(
          SyncRevision(
            kind: SyncEntityKind.note,
            entityId: 'removed-$i',
            revisionId: 'deleted-$i',
            modifiedAtMicros: i,
            deleted: true,
            payloadObjectId: null,
          ),
        );
      }
      final writes = server.uploads;
      final indexWrites = server.indexWrites;
      server.delay = const Duration(milliseconds: 100);
      final clock = Stopwatch()..start();
      final interrupted = Completer<void>();
      final closing = Completer<void>();
      final partial = await _Replica.create(
        files,
        p.join(root, 'b'),
        server,
        restoreOnStart: true,
        onApplied: (change) async {
          if (change.revision.kind == SyncEntityKind.note &&
              !change.revision.deleted &&
              !interrupted.isCompleted) {
            interrupted.complete();
            await closing.future;
          }
        },
      );
      replicas.add(partial);
      final checked = <int>[];
      void observeChecking() {
        final notes = externalSyncProgress(
          connections: partial.session.connections.connections.values,
          progress: partial.session.scheduler.progress,
          transfers: partial.session.transfers,
          automatic: false,
        ).notes;
        if (notes != null && notes.stage == NoteTransferStage.checking) {
          if (notes.done == 0) checked.clear();
          if (checked.isEmpty || checked.last != notes.done) {
            checked.add(notes.done);
          }
        }
      }

      partial.session.addListener(observeChecking);
      try {
        await interrupted.future.timeout(const Duration(seconds: 30));
        expect(checked.last, 109);
        expect(checked, orderedEquals(checked.toSet().toList()..sort()));
        expect(
          checked.any((done) => done > 0 && done < 109),
          isTrue,
          reason: 'Show progress during listing, before downloading',
        );
        expect(await partial.db.query('note'), hasLength(1));
        final progress =
            partial.session.transfers[partial.adapter.connectionId]!;
        expect(progress.stage, NoteTransferStage.downloading);
        expect(
          progress.total,
          9,
          reason: 'Deleted notes have no content to download',
        );
        partial.session.retire();
      } finally {
        partial.session.removeListener(observeChecking);
        closing.complete();
      }
      await partial.session.close(pruneCache: false);
      partial.client.close();
      await partial.db.close();
      replicas.remove(partial);
      final b = await _Replica.create(
        files,
        p.join(root, 'b'),
        server,
        restoreOnStart: true,
        notifyModels: true,
      );
      replicas.add(b);
      // Reopening must drain the durable inbox without a manual refresh.
      await b.session.scheduler.waitForIdle().timeout(
        const Duration(seconds: 30),
      );
      expect(
        externalSyncProgress(
          connections: b.session.connections.connections.values,
          progress: b.session.scheduler.progress,
          automatic: false,
        ).phase,
        SyncPhase.complete,
      );
      expect(await b.db.query('note'), hasLength(9));
      expect(
        server.uploads,
        writes,
        reason: 'Free initial restore is download-only',
      );
      expect(
        server.indexWrites,
        indexWrites,
        reason: 'Download-only also skips cache writes',
      );
      expect(server.maxConcurrentDownloads, inInclusiveRange(8, 16));
      final row = (await b.db.query(
        'note',
        where: "sync_id = 'restore-note-0'",
      )).single;
      final media = jsonDecode(row['attachments'] as String) as List;
      expect(
        await b.session.attachments.read(media.single['data']['src'] as String),
        image,
      );
      debugPrint(
        'RESTORE QA: nine notes, image and 100 deletions in ${clock.elapsedMilliseconds}ms at 100ms/request',
      );
      final reads = server.downloads;
      final requests = server.requests;
      for (var i = 0; i < 2; i++) {
        final outcome = await refreshExternalSession(
          b.session,
          isCurrent: () => true,
          progress: () => externalSyncProgress(
            connections: b.session.connections.connections.values,
            progress: b.session.scheduler.progress,
            automatic: false,
          ),
        );
        expect(outcome, SyncRefreshOutcome.complete);
      }
      expect(server.uploads, writes);
      expect(server.downloads, reads);
      expect(
        server.requests - requests,
        2,
        reason: 'Each unchanged refresh only checks the cursor',
      );

      // Publish a real remote edit while B still has the old image note.
      await a.db.update(
        'note',
        {'title': 'New title from A', 'updated_at': '2031-01-01T00:00:00.000Z'},
        where: 'sync_id = ?',
        whereArgs: ['restore-note-0'],
      );
      await a.sync();
      final writesAfterEdit = server.uploads;
      await AppState.init();
      AppState.db = b.db;
      final stale = await Note.fromJsonAsync(row);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: [
            ...AppLocalizations.localizationsDelegates,
            FlutterQuillLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => NoteEditor(note: stale),
                  ),
                ),
                child: const Text('Open stale note'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open stale note'));
      await tester.pumpAndSettle();
      expect(find.byType(NoteEditor), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('Open stale note'), findsOneWidget);
      Future<Map<String, Object?>> localNote() async => (await b.db.query(
        'note',
        where: 'sync_id = ?',
        whereArgs: ['restore-note-0'],
      )).single;
      expect(
        await localNote(),
        row,
        reason: 'An untouched editor must leave the stored revision intact',
      );
      await b.sync();
      expect((await localNote())['title'], 'New title from A');
      expect(
        server.uploads,
        writesAfterEdit,
        reason: 'A stale editor visit must produce zero upstream writes',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      debugPrint(
        'SYNC QA PASS: closing a stale image note preserves its row and fetches the newer title with zero uploads',
      );

      // Exercise real replica notifications while the user has two cards selected.
      final sort = NoteSortService();
      await sort.init();
      try {
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: [
              ...AppLocalizations.localizationsDelegates,
              FlutterQuillLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(body: Notes()),
          ),
        );
        final cards = find.byType(NoteCard).hitTestable();
        final deadline = DateTime.now().add(const Duration(seconds: 15));
        while (cards.evaluate().length < 2 &&
            DateTime.now().isBefore(deadline)) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        final selected = tester
            .widgetList<NoteCard>(cards)
            .take(2)
            .map((c) => c.note.syncId!)
            .toList();
        expect(selected, hasLength(2));
        await tester.longPress(cards.first);
        await tester.pumpAndSettle();
        final second = find.byWidgetPredicate(
          (w) => w is NoteCard && w.note.syncId == selected.last,
        );
        await tester.ensureVisible(second);
        await tester.tap(second);
        await tester.pumpAndSettle();
        Iterable<String?> selectedIds() =>
            AppState.selectedNotes.map((note) => note.syncId);
        expect(selectedIds(), selected);
        final unrelated = List.generate(
          9,
          (i) => 'restore-note-$i',
        ).firstWhere((id) => !selected.contains(id));
        Future<void> publishEdit(
          String id,
          Map<String, Object?> changes,
        ) async {
          await a.db.update(
            'note',
            changes,
            where: 'sync_id = ?',
            whereArgs: [id],
          );
          await a.sync();
          await b.sync();
          await tester.pumpAndSettle();
        }

        await publishEdit(unrelated, {
          'title': 'Unrelated edit',
          'updated_at': '2032-01-01T00:00:00.000Z',
        });
        expect(selectedIds(), selected);
        await publishEdit(selected.first, {
          'title': 'Updated selected note',
          'updated_at': '2032-01-02T00:00:00.000Z',
        });
        expect(selectedIds(), selected);
        expect(AppState.selectedNotes.first.title, 'Updated selected note');
        await publishEdit(selected.last, {
          'archived': 1,
          'updated_at': '2032-01-03T00:00:00.000Z',
        });
        expect(selectedIds(), [selected.first]);
        debugPrint(
          'SYNC QA PASS: unrelated edits retain selection, selected cards use the new revision, and archiving removes only the affected card',
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        AppState.selectedNotes = [];
        await sort.dispose();
      }
      final priorUploads = server.uploads;
      final fresh = await _Replica.create(
        files,
        p.join(root, 'fresh-logout'),
        server,
        restoreOnStart: true,
      );
      replicas.add(fresh);
      AppState.db = fresh.db;
      await Label.fixLabels();
      await fresh.session.scheduler.waitForIdle();
      expect(await fresh.db.query('note', columns: ['id']), hasLength(9));
      expect(server.uploads, priorUploads);

      Future<SyncLogoutState> logoutState() => inspectSyncBeforeLogout(
        database: fresh.db,
        firebaseAccountId: 'isolated-platform-qa',
        scope: fresh.session.engine.store.scope,
        externalReplicaId: fresh.adapter.connectionId,
        metadataReady: true,
        isCurrent: () => fresh.session.isCurrent,
      );
      Future<int> pendingNotes(String replicaId) =>
          SyncMutationJournal.pendingNotesForProvider(
            fresh.db,
            fresh.session.engine.store.scope,
            replicaId,
          );
      expect(await pendingNotes(fresh.adapter.connectionId), 0);
      // A new provider must receive the nine notes and 100 deletion records.
      expect(await pendingNotes('another-provider'), 109);
      expect(await logoutState(), SyncLogoutState.complete);
      await fresh.db.update(
        'note',
        {'title': 'Local edit before logout'},
        where: 'sync_id = ?',
        whereArgs: ['restore-note-0'],
      );
      expect(await pendingNotes(fresh.adapter.connectionId), 1);
      expect(await logoutState(), SyncLogoutState.pending);
    },
  );
  testWidgets(
    'restart during Dropbox discovery keeps the note created from Home',
    (tester) async {
      initializeDb();
      final files = await fileSystem();
      final root = p.join(
        await files.documentDir,
        'scan-restart-${DateTime.now().microsecondsSinceEpoch}',
      );
      final server = DropboxHttpFixture()..pageSize = 2;
      final open = <_Replica>[];
      Future<_Replica> device(String name, {bool restore = false}) async {
        final replica = await _Replica.create(
          files,
          p.join(root, name),
          server,
          restoreOnStart: restore,
        );
        open.add(replica);
        return replica;
      }

      Future<void> close(_Replica r) async {
        await r.session.close(pruneCache: false);
        r.client.close();
        await r.db.close();
        open.remove(r);
      }

      final release = Completer<void>();
      final reached = Completer<void>();
      final presentation = SyncPresentation.instance;
      final previous = presentation.value;
      final oldTrigger = Note.syncTriggerOverride;
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        server.beforeContinue = null;
        Note.syncTriggerOverride = oldTrigger;
        presentation.value = previous;
        for (final r in open.toList()) {
          await close(r);
        }
        await _deleteTestFiles(files, root);
      });
      final backend = OfflineFirebase()..configure();
      addTearDown(() async {
        FirebaseSyncPreference.instanceOverride = null;
        backend.firebaseSync.dispose();
        FirebaseBackend.resetForTesting();
        await backend.auth.changes.close();
        await backend.firestore.events.close();
      });
      final a = await device('a');
      await AppState.init();
      Note.syncTriggerOverride = () {};
      AppState.db = a.db;
      for (var i = 0; i < 4; i++) {
        expect(
          await Note(title: 'Existing note $i', content: '[]').save(),
          greaterThan(0),
        );
      }
      await a.sync();
      final priorWrites = server.uploads;
      server.beforeContinue = (offset) async {
        if (!server.files.keys
            .take(offset)
            .any((path) => p.basename(path).startsWith('c-'))) {
          return;
        }
        if (!reached.isCompleted) reached.complete();
        await release.future;
        throw const SyncReplicaCancelled();
      };
      final b = await device('b', restore: true);
      await reached.future.timeout(const Duration(seconds: 20));
      final checkpoint = await b.session.engine.store.checkpoint(
        b.adapter.connectionId,
      );
      expect(checkpoint!.checkedNotes, greaterThan(0));
      expect(await b.db.query('note'), isEmpty);
      AppState.db = b.db;
      presentation.value = const SyncProgress(SyncPhase.checkingForUpdates);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: [
            ...AppLocalizations.localizationsDelegates,
            FlutterQuillLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Home(),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Create your first note'), findsNothing);
      await tester.tap(find.byIcon(Icons.add).hitTestable());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(NoteEditor), findsOneWidget);
      await tester.enterText(
        find.descendant(
          of: find.byType(NoteEditor),
          matching: find.byWidgetPredicate(
            (w) =>
                w is TextField &&
                w.decoration?.hintText ==
                    AppLocalizations.of(
                      tester.element(find.byType(NoteEditor)),
                    )!.titleYourThought,
          ),
        ),
        'Created while checking',
      );
      await tester.pump();
      await tester.tap(find.byType(BackButton));
      for (
        var i = 0;
        i < 30 && find.byType(NoteEditor).evaluate().isNotEmpty;
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      expect(
        (await b.db.query('note')).single['title'],
        'Created while checking',
      );
      b.session.retire();
      release.complete();
      server.beforeContinue = null;
      await close(b);
      int? restartOffset;
      server.beforeContinue = (offset) async {
        restartOffset ??= offset;
      };
      final b2 = await device('b', restore: true);
      await b2.session.scheduler.waitForIdle();
      expect(restartOffset.toString(), checkpoint.cursor);
      expect(await b2.db.query('note'), hasLength(5));
      expect(server.uploads, priorWrites);
      expect(
        await SyncMutationJournal.pendingNotesForProvider(
          b2.db,
          b2.session.engine.store.scope,
          b2.adapter.connectionId,
        ),
        1,
      );
      await b2.sync();
      await a.sync();
      expect(
        (await a.db.query(
          'note',
          where: 'title = ?',
          whereArgs: ['Created while checking'],
        )),
        hasLength(1),
      );
    },
  );

  const automatic = bool.fromEnvironment('AUTOMATIC_SYNC_EMULATOR_TEST');
  if (automatic) {
    testWidgets(
      'automatic replication through real Firebase emulator hints',
      _automaticMatrix,
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
  testWidgets(
    'platform replica matrix: rich content, media, edits and recovery',
    (tester) async {
      initializeDb();
      final files = await fileSystem();
      final run = DateTime.now().microsecondsSinceEpoch;
      final root = p.join(await files.documentDir, 'sync-qa-$run');
      final server = DropboxHttpFixture();
      final replicas = <_Replica>[];
      Future<_Replica> create(String name) async {
        final replica = await _Replica.create(
          files,
          p.join(root, name),
          server,
        );
        replicas.add(replica);
        return replica;
      }

      addTearDown(() async {
        for (final replica in replicas) {
          await replica.session.close();
          replica.client.close();
          await replica.db.close();
          await deleteDatabase(replica.db.path);
        }
        await _deleteTestFiles(files, root);
      });
      final a = await create('a');
      final b = await create('b');
      var revision = 0;
      String stamp() =>
          DateTime.utc(2030)
              .add(Duration(seconds: revision++))
              .toIso8601String();
      final image = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNwWXXmPwAFqgK6oQQFNwAAAABJRU5ErkJggg==',
      );
      final audio = Uint8List.fromList(List.generate(128, (i) => i));
      final sketch = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'strokes': [
              SketchStroke(
                points: '10,20,0.5;30,40,0.5;',
                color: Colors.indigo,
                size: 6,
              ).toString(),
            ],
            'bgColor': Colors.white.toARGB32(),
            'pagePattern': 'blank',
            'aspectRatio': 1.0,
          }),
        ),
      );
      final expected = {'image': image, 'audio': audio, 'sketch': sketch};
      final attachments = <Map<String, dynamic>>[];
      for (final entry in expected.entries) {
        final source = p.join(a.root, '${entry.key}.bin');
        await files.writeBytes(source, entry.value);
        attachments.add({
          'id': entry.key,
          'type': entry.key,
          'data': switch (entry.key) {
            'sketch' => {'strokesFilePath': source, 'aspectRatio': 1.0},
            'audio' => {'src': source, 'length': 128, 'title': 'QA recording'},
            _ => {
              'src': source,
              'size': entry.value.length,
              'index': 0,
              'aspectRatio': '1:1',
              'lastModified': '',
            },
          },
        });
      }
      String content(int version) => jsonEncode([
        {'insert': 'Sync QA $version\n'},
        {'insert': 'Complete task'},
        {
          'insert': '\n',
          'attributes': {'list': version.isEven ? 'unchecked' : 'checked'},
        },
        {
          'insert': {
            NoteTableData.type:
                NoteTableData(rows: 2, columns: 2, id: 'qa-table').withCell(
                  0,
                  1,
                  [
                    {'insert': 'Cell $version\n'},
                  ],
                ).toJson(),
          },
        },
        {'insert': '\n'},
      ]);
      await a.db.insert('note', {
        'id': 1,
        'sync_id': 'qa-note',
        'title': 'Synthetic QA',
        'content': content(0),
        'created_at': stamp(),
        'updated_at': stamp(),
        'attachments': jsonEncode(attachments),
      });
      await a.sync();
      await b.sync();
      expect((await b.row())['content'], content(0));
      await b.verifyMedia(expected);
      debugPrint(
        'SYNC QA PASS: initial text/table/task/image/audio/sketch transfer',
      );

      final received =
          jsonDecode((await b.row())['attachments'] as String) as List;
      final drawing = SketchData.fromJson(
        Map<String, dynamic>.from(received.last['data'] as Map),
      );
      expect(
        (await SketchStrokesFileService.hydrate(drawing)).hasStrokes,
        isTrue,
      );
      drawing.previewImage = p.join(b.root, 'preview.jpg');
      expect(
        await SketchPreviewGenerator.generatePreview(
          drawing,
          updateCache: false,
        ),
        isTrue,
      );
      final codec = await ui.instantiateImageCodec(
        await files.readBytes(drawing.previewImage!),
      );
      final frame = await codec.getNextFrame();
      expect(frame.image.width, greaterThan(1));
      expect(frame.image.height, greaterThan(1));
      frame.image.dispose();
      codec.dispose();
      debugPrint(
        'SYNC QA PASS: downloaded sketch renders a decodable local preview',
      );

      for (var edit = 1; edit <= 6; edit++) {
        final writer = edit.isOdd ? b : a;
        final reader = edit.isOdd ? a : b;
        await writer.db.update('note', {
          'content': content(edit),
          'updated_at': stamp(),
        }, where: "sync_id = 'qa-note'");
        await writer.sync();
        await reader.sync();
        expect((await reader.row())['content'], content(edit));
        await reader.verifyMedia(expected);
      }
      debugPrint(
        'SYNC QA PASS: six alternating-device edits retain tables/tasks/media',
      );

      final updated =
          jsonDecode((await b.row())['attachments'] as String) as List;
      final imagePath = updated.first['data']['src'] as String;
      final replacement = Uint8List.fromList([...image, 0]);
      await files.writeBytes(imagePath, replacement);
      updated.first['data']['size'] = replacement.length;
      updated.first['data']['lastModified'] = 'replacement';
      expected['image'] = replacement;
      await b.db.update('note', {
        'attachments': jsonEncode(updated),
        'updated_at': stamp(),
      }, where: "sync_id = 'qa-note'");
      await b.sync();
      await a.sync();
      await a.verifyMedia(expected);
      debugPrint('SYNC QA PASS: media replacement reaches the other replica');

      final restored = await create('clean-login');
      await restored.sync();
      expect((await restored.row())['content'], content(6));
      await restored.verifyMedia(expected);
      final fileCount = server.files.length;
      await a.sync();
      await b.sync();
      await restored.sync();
      expect(
        server.files.length,
        fileCount,
        reason: 'No echo uploads after convergence',
      );
      debugPrint(
        'SYNC QA PASS: empty replica restores all media without echo uploads',
      );

      await a.db.delete('note', where: "sync_id = 'qa-note'");
      await a.sync();
      await b.sync();
      await restored.sync();
      expect(await b.db.query('note'), isEmpty);
      expect(await restored.db.query('note'), isEmpty);
      debugPrint('SYNC QA PASS: deletion converges on both receivers');
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: Text(
                'SYNC QA PASSED\nRich content · media · edits · restore · deletion',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    },
    skip: automatic,
  );
}

void _registerConcurrentMergeTests() {
  for (final provider in ['dropbox', 'drive']) {
    testWidgets('native concurrent merge matrix: $provider', (tester) async {
      initializeDb();
      final backend = OfflineFirebase()..configure();
      final oldTrigger = Note.syncTriggerOverride;
      Note.syncTriggerOverride = () {};
      await AppState.init();
      final files = await fileSystem();
      final root = p.join(
        await files.documentDir,
        'merge-qa-${DateTime.now().microsecondsSinceEpoch}',
      );
      final replicas = <_Replica>[];
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        Note.syncTriggerOverride = oldTrigger;
        for (final replica in replicas) {
          await replica.session.close();
          replica.client.close();
          await replica.db.close();
          await deleteDatabase(replica.db.path);
        }
        await _deleteTestFiles(files, root);
        FirebaseSyncPreference.instanceOverride = null;
        backend.firebaseSync.dispose();
        FirebaseBackend.resetForTesting();
        await backend.auth.changes.close();
        await backend.firestore.events.close();
      });
      for (final scenario in [
        'different cells',
        'same cell',
        'new row',
        'paragraphs',
        'open editor',
        'close editor',
        'trash',
        'delete',
        'locked',
      ]) {
        final server = DropboxHttpFixture();
        final drive = provider == 'drive' ? DriveHttpFixture() : null;
        final editorCase = scenario.endsWith('editor');
        final a = await _Replica.create(
          files,
          p.join(root, '$scenario-a'),
          server,
          drive: drive,
          uid: 'merge-$scenario',
          notifyModels: editorCase,
        );
        final b = await _Replica.create(
          files,
          p.join(root, '$scenario-b'),
          server,
          drive: drive,
          uid: 'merge-$scenario',
        );
        replicas.addAll([a, b]);
        final isTable = [
          'different cells',
          'same cell',
          'new row',
        ].contains(scenario);
        String text(String first, String last) => jsonEncode([
          {'insert': '$first\nMiddle\n$last\n'},
        ]);
        String table(Map<String, String> cells, {int rows = 3}) => jsonEncode([
          {
            'insert': {
              NoteTableData.type: {
                'id': 'native-table',
                'rows': rows,
                'columns': 2,
                'cells': {
                  for (final cell in cells.entries)
                    cell.key: [
                      {'insert': '${cell.value}\n'},
                    ],
                },
              },
            },
          },
          {'insert': '\n'},
        ]);
        final base = isTable
            ? table({})
            : scenario == 'locked'
            ? 'opaque-base'
            : text('Intro', 'End');
        await a.db.insert('note', {
          'id': 1,
          'sync_id': 'qa-note',
          'title': 'Merge QA',
          'content': base,
          'locked': scenario == 'locked' ? 1 : 0,
          'attachments': '[]',
          'created_at': '2026-01-01T00:00:00Z',
          'updated_at': '2026-01-01T00:00:00Z',
        });
        await a.sync();
        await b.sync();
        final navigator = GlobalKey<NavigatorState>();
        QuillController? editor;
        AppState.db = a.db;
        if (editorCase) {
          final note = await Note.fromJsonAsync(
            Map<String, dynamic>.from(await a.row()),
          );
          await tester.pumpWidget(
            MaterialApp(
              navigatorKey: navigator,
              localizationsDelegates: [
                ...AppLocalizations.localizationsDelegates,
                FlutterQuillLocalizations.delegate,
              ],
              supportedLocales: AppLocalizations.supportedLocales,
              home: const SizedBox(),
            ),
          );
          unawaited(
            navigator.currentState!.push(
              MaterialPageRoute<void>(builder: (_) => NoteEditor(note: note)),
            ),
          );
          await tester.pumpAndSettle();
          editor = tester
              .widget<QuillEditor>(find.bySubtype<QuillEditor>().first)
              .controller;
          editor.replaceText(0, 5, 'Local', null);
        }
        if (!editorCase) {
          await a.db.update('note', {
            'content': isTable
                ? table({'0:0': 'Local'}, rows: scenario == 'new row' ? 4 : 3)
                : scenario == 'locked'
                ? 'opaque-local'
                : text('Local', 'End'),
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          });
        }
        if (scenario == 'locked') {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        if (scenario == 'delete') {
          await b.db.delete('note');
        } else if (scenario == 'trash') {
          await b.db.update('note', {
            'trashed': 1,
            'read_only': 1,
            'pinned': 0,
            'archived': 0,
          });
        } else {
          await b.db.update('note', {
            'content': isTable
                ? table({scenario == 'same cell' ? '0:0' : '2:1': 'Remote'})
                : scenario == 'locked'
                ? 'opaque-newest'
                : text('Intro', 'Remote'),
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          });
        }
        if (!editorCase) await a.sync();
        await b.sync();
        await a.sync();
        if (editorCase) {
          if (scenario == 'close editor') {
            unawaited(navigator.currentState!.maybePop());
          }
          for (var frame = 0; frame < 30; frame++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          if (scenario == 'open editor') {
            expect(
              editor!.document.toPlainText(),
              allOf(contains('Local'), contains('Remote')),
            );
            unawaited(navigator.currentState!.maybePop());
          }
          for (
            var frame = 0;
            frame < 100 && find.byType(NoteEditor).evaluate().isNotEmpty;
            frame++
          ) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(find.byType(NoteEditor), findsNothing);
          final reopened = await Note.fromJsonAsync(
            Map<String, dynamic>.from(await a.row()),
          );
          unawaited(
            navigator.currentState!.push(
              MaterialPageRoute<void>(
                builder: (_) => NoteEditor(note: reopened),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<QuillEditor>(find.bySubtype<QuillEditor>().first)
                .controller
                .document
                .toPlainText(),
            allOf(contains('Local'), contains('Remote')),
          );
          unawaited(navigator.currentState!.maybePop());
          for (
            var frame = 0;
            frame < 100 && find.byType(NoteEditor).evaluate().isNotEmpty;
            frame++
          ) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(find.byType(NoteEditor), findsNothing);
          await a.sync();
          await b.sync();
          await a.sync();
        }
        final result = (await a.row())['content'] as String;
        if (scenario == 'locked') {
          expect(result, 'opaque-newest');
        } else {
          expect(result, contains('Local'));
          if (!['trash', 'delete'].contains(scenario)) {
            expect(result, contains('Remote'));
          }
          expect((await a.row())['trashed'], 0);
          expect((await a.row())['read_only'], 0);
        }
        if (isTable) {
          expect(
            (jsonDecode(result) as List).where((op) => op['insert'] is Map),
            hasLength(scenario == 'new row' ? 2 : 1),
          );
        }
        final count = drive?.files.length ?? server.files.length;
        for (var pass = 0; pass < 3; pass++) {
          for (final replica in [a, b]) {
            await replica.sync();
            expect((await replica.row())['content'], result);
            expect(
              await replica.session.engine.store.pending(
                replica.adapter.connectionId,
              ),
              isEmpty,
            );
          }
        }
        expect(drive?.files.length ?? server.files.length, count);
        debugPrint(
          'MERGE QA PASS: $provider $scenario; both replicas stable after three idle passes',
        );
      }
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: Text('$provider merge matrix passed')),
        ),
      );
      await tester.pumpAndSettle();
    }, timeout: const Timeout(Duration(minutes: 5)));
  }
}

void _registerDriveRestoreBenchmark() {
  const count = int.fromEnvironment('DRIVE_RESTORE_NOTES', defaultValue: 1040);
  testWidgets('Drive restores $count notes with bounded requests', (
    tester,
  ) async {
    initializeDb();
    final files = await fileSystem();
    final root = p.join(
      await files.documentDir,
      'drive-restore-qa-${DateTime.now().microsecondsSinceEpoch}',
    );
    final drive = DriveHttpFixture();
    final server = DropboxHttpFixture();
    final replicas = <_Replica>[];
    addTearDown(() async {
      for (final replica in replicas) {
        await replica.session.close();
        replica.client.close();
        await replica.db.close();
        await deleteDatabase(replica.db.path);
      }
      await _deleteTestFiles(files, root);
    });
    final source = await _Replica.create(
      files,
      p.join(root, 'source'),
      server,
      drive: drive,
    );
    replicas.add(source);
    await source.db.transaction((txn) async {
      for (var i = 0; i < count; i++) {
        await txn.insert('note', {
          'id': i + 1,
          'sync_id': 'benchmark-$i',
          'title': 'QA restore $i',
          'content': jsonEncode([
            {'insert': 'Private QA note $i\n'},
          ]),
          'created_at': '2030-01-01T00:00:00.000Z',
          'updated_at': '2030-01-01T00:00:00.000Z',
          'attachments': '[]',
        });
      }
    });
    await source.sync();
    for (final indexed in [false, true]) {
      final clock = Stopwatch();
      int? firstNoteMs;
      final receiver = await _Replica.create(
        files,
        p.join(root, 'receiver-$indexed'),
        server,
        drive: drive,
        onApplied: (change) async {
          if (change.revision.kind == SyncEntityKind.note) {
            firstNoteMs ??= clock.elapsedMilliseconds;
          }
        },
      );
      replicas.add(receiver);
      drive.readLatency = const Duration(milliseconds: 20);
      drive.requests = drive.mediaReads = drive.lookups = drive.peakReads = 0;
      clock.start();
      await receiver.sync();
      clock.stop();
      final rows = await receiver.db.query('note', orderBy: 'sync_id');
      expect(rows, hasLength(count));
      for (final row in rows) {
        final i = int.parse((row['sync_id'] as String).split('-').last);
        expect(row['title'], 'QA restore $i');
        expect(
          row['content'],
          jsonEncode([
            {'insert': 'Private QA note $i\n'},
          ]),
        );
      }
      final metrics = {
        'indexed': indexed,
        'notes': count,
        'requestLatencyMs': drive.readLatency.inMilliseconds,
        'firstNoteMs': firstNoteMs,
        'totalMs': clock.elapsedMilliseconds,
        'requests': drive.requests,
        'mediaReads': drive.mediaReads,
        'lookups': drive.lookups,
        'peakReads': drive.peakReads,
      };
      final uploads = drive.uploads;
      final requests = drive.requests;
      await receiver.sync();
      expect(
        drive.uploads,
        uploads,
        reason: 'Unchanged restore must not echo uploads',
      );
      expect(drive.requests - requests, lessThan(5));
      debugPrint('DRIVE RESTORE BENCHMARK ${jsonEncode(metrics)}');
      final pages =
          (count + SyncMetadataIndex.maxPageEntries - 1) ~/
          SyncMetadataIndex.maxPageEntries;
      expect(
        drive.indexWrites,
        pages,
        reason: 'The first validated restore builds one reusable chain',
      );
      if (indexed) {
        expect(
          metrics['mediaReads'],
          count + pages,
          reason: 'Only index pages and encrypted note payloads are downloaded',
        );
        expect(
          metrics['lookups'],
          count + pages,
          reason: 'Cached commits do not need individual name lookups',
        );
      }
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}

Future<void> _deleteTestFiles(FileSystem files, String directory) async {
  for (final entry in await files.list(directory)) {
    final path = p.isAbsolute(entry) ? entry : p.join(directory, entry);
    if (!p.isWithin(directory, path)) {
      throw StateError('Invalid test file path');
    }
    if (await files.isDirectory(path)) {
      await _deleteTestFiles(files, path);
    } else {
      await files.delete(path);
    }
  }
  // Some file-system implementations remove only files; empty directories
  // can remain, but no test media or encrypted payload is retained.
  await files.delete(directory);
}

Future<void> _automaticMatrix(WidgetTester tester) async {
  // Matches functions/test/support/seedAutomaticSync.cjs. All credentials and
  // encryption material here are public disposable fixtures, never app secrets.
  const uid = 'automatic-sync-qa';
  final platform = kIsWeb
      ? 'web'
      : switch (defaultTargetPlatform) {
          TargetPlatform.iOS || TargetPlatform.macOS => 'ios',
          TargetPlatform.android => 'android',
          _ => 'web',
        };
  final options = FirebaseOptions(
    apiKey: 'A00000000000000000000000000000000000000',
    appId: '1:1234567890:$platform:0123456789abcdef01234567',
    messagingSenderId: '1234567890',
    projectId: 'demo-better-keep-signals',
  );
  final apps = <FirebaseApp>[];
  final replicas = <_Replica>[];
  initializeDb();
  final files = await fileSystem();
  final root = p.join(
    await files.documentDir,
    'automatic-qa-${DateTime.now().microsecondsSinceEpoch}',
  );
  final server = DropboxHttpFixture();
  addTearDown(() async {
    for (final replica in replicas) {
      await replica.session.close();
      replica.client.close();
      await replica.db.close();
      await deleteDatabase(replica.db.path);
    }
    await _deleteTestFiles(files, root);
    for (final app in apps) {
      await FirebaseAuth.instanceFor(app: app).signOut();
      await FirebaseFirestore.instanceFor(app: app).terminate();
      await app.delete();
    }
  });
  Future<_Replica> device(String id) async {
    final app = await Firebase.initializeApp(
      name: 'automatic-$id',
      options: options,
    );
    apps.add(app);
    final auth = FirebaseAuth.instanceFor(app: app);
    await auth.useAuthEmulator('127.0.0.1', 39099);
    final db = FirebaseFirestore.instanceFor(app: app);
    db.useFirestoreEmulator('127.0.0.1', 38183);
    db.settings = const Settings(persistenceEnabled: false);
    final signedIn = await auth.signInWithEmailAndPassword(
      email: 'automatic-sync-qa@example.test',
      password: 'Disposable-QA-Only-123!',
    );
    expect(signedIn.user!.uid, uid);
    expect((await signedIn.user!.getIdTokenResult()).claims!['plan'], 'lite');
    final replica = await _Replica.create(
      files,
      p.join(root, id),
      server,
      uid: uid,
      firestore: db,
      deviceId: id,
    );
    replicas.add(replica);
    await replica.session.scheduler.waitForIdle();
    return replica;
  }

  Future<void> until(Future<bool> Function() ready) async {
    final deadline = DateTime.now().add(const Duration(seconds: 50));
    while (!await ready()) {
      if (DateTime.now().isAfter(deadline)) {
        fail(
          'Automatic sync timed out: ${replicas.map((r) => r.session.scheduler.progress)}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<bool> hasTitle(_Replica device, String title) async {
    final rows = await device.db.query('note');
    return rows.length == 1 && rows.single['title'] == title;
  }

  final a = await device('device-a');
  final b = await device('device-b');
  final image = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNwWXXmPwAFqgK6oQQFNwAAAABJRU5ErkJggg==',
  );
  final imagePath = p.join(a.root, 'image.png');
  await files.writeBytes(imagePath, image);
  final content = jsonEncode([
    {'insert': 'Automatic fixture\n'},
    {'insert': 'Task'},
    {
      'insert': '\n',
      'attributes': {'list': 'checked'},
    },
    {
      'insert': {
        NoteTableData.type:
            NoteTableData(rows: 2, columns: 2, id: 'automatic-table').withCell(
              0,
              1,
              [
                {'insert': 'Synced cell\n'},
              ],
            ).toJson(),
      },
    },
    {'insert': '\n'},
  ]);
  await a.db.insert('note', {
    'id': 1,
    'sync_id': 'automatic-note',
    'title': 'First automatic save',
    'content': content,
    'created_at': '2030-01-01T00:00:00.000Z',
    'updated_at': '2030-01-01T00:00:01.000Z',
    'attachments': jsonEncode([
      {
        'id': 'image',
        'type': 'image',
        'data': {
          'src': imagePath,
          'size': image.length,
          'index': 0,
          'aspectRatio': '1:1',
          'lastModified': '',
        },
      },
    ]),
  });
  a.session.localChanged();
  await until(() => hasTitle(b, 'First automatic save'));
  expect((await b.row())['content'], content);
  await b.verifyMedia({'image': image});
  debugPrint(
    'AUTOMATIC QA PASS: save → encrypted provider commit → Firestore hint → second replica, with table/task/image',
  );

  final received = jsonDecode((await b.row())['attachments'] as String) as List;
  final replacement = Uint8List.fromList([...image, 0]);
  await files.writeBytes(received.single['data']['src'] as String, replacement);
  received.single['data']['size'] = replacement.length;
  received.single['data']['lastModified'] = 'replacement';
  await b.db.update('note', {
    'title': 'Edited on second device',
    'updated_at': '2030-01-01T00:00:02.000Z',
    'attachments': jsonEncode(received),
  }, where: "sync_id = 'automatic-note'");
  b.session.localChanged();
  await until(() => hasTitle(a, 'Edited on second device'));
  await a.verifyMedia({'image': replacement});
  debugPrint(
    'AUTOMATIC QA PASS: reverse edit and media replacement without manual sync',
  );

  b.session.setForeground(false);
  await a.db.update('note', {
    'title': 'While receiver sleeps',
    'updated_at': '2030-01-01T00:00:03.000Z',
  }, where: "sync_id = 'automatic-note'");
  a.session.localChanged();
  final signalRef = FirebaseFirestore.instanceFor(app: apps.first)
      .doc('users/$uid/storage_sync_signals/dropbox');
  await until(
    () async =>
        (await signalRef.get(const GetOptions(source: Source.server)))
            .data()?['deviceId'] ==
        'device-a',
  );
  expect(await hasTitle(b, 'Edited on second device'), isTrue);
  b.session.setForeground(true);
  await until(() => hasTitle(b, 'While receiver sleeps'));
  await a.session.scheduler.waitForIdle();
  await b.session.scheduler.waitForIdle();
  // Drain the apply debounce before measuring a full former polling interval.
  await Future<void>.delayed(const Duration(seconds: 3));
  final requests = server.requests;
  final signalToken = (await signalRef.get(
    const GetOptions(source: Source.server),
  )).data()!['token'];
  await Future<void>.delayed(const Duration(seconds: 35));
  expect(
    server.requests,
    requests,
    reason: 'Idle clients must not poll providers',
  );
  expect(
    (await signalRef.get(const GetOptions(source: Source.server)))
        .data()!['token'],
    signalToken,
  );
  debugPrint(
    'AUTOMATIC QA PASS: background/resume catches up, no idle polling or notification echo',
  );

  a.session.setAutomatic(false);
  b.session.setAutomatic(false);
  await a.db.update('note', {
    'title': 'Manual only',
    'updated_at': '2030-01-01T00:00:04.000Z',
  }, where: "sync_id = 'automatic-note'");
  a.session.localChanged();
  await Future<void>.delayed(const Duration(seconds: 3));
  expect(await hasTitle(b, 'While receiver sleeps'), isTrue);
  expect(server.requests, requests);
  await a.session.scheduler.syncNow();
  await b.session.scheduler.syncNow();
  expect(await hasTitle(b, 'Manual only'), isTrue);
  expect(
    (await signalRef.get(const GetOptions(source: Source.server)))
        .data()!['token'],
    signalToken,
  );
  debugPrint(
    'AUTOMATIC QA PASS: disabling automatic access stops triggers but manual sync still transfers notes',
  );
}

class _ReadyConnection extends ChangeNotifier
    implements StorageConnectionController {
  _ReadyConnection(StorageConnection connection, SyncProviderAdapter adapter)
    : connections = {connection.provider: connection},
      adapters = [adapter];
  @override
  final Map<String, StorageConnection> connections;
  @override
  final List<SyncProviderAdapter> adapters;
  @override
  bool isSelected(String provider) => connections.containsKey(provider);
  @override
  Future<void> waitForMetadata() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Holds one real applied download until a foreground wake, then reports the
// interrupted pass's cancellation late. No refresh/syncNow starts recovery.
void _registerDownloadResumeTest() {
  testWidgets(
    'Dropbox download resumes after background without manual refresh',
    (tester) async {
      initializeDb();
      final files = await fileSystem();
      final root = p.join(
        await files.documentDir,
        'download-resume-qa-${DateTime.now().microsecondsSinceEpoch}',
      );
      final server = DropboxHttpFixture();
      final replicas = <_Replica>[];
      addTearDown(() async {
        for (final replica in replicas) {
          await replica.session.close();
          replica.client.close();
          await replica.db.close();
          await deleteDatabase(replica.db.path);
        }
        await _deleteTestFiles(files, root);
      });
      final source = await _Replica.create(
        files,
        p.join(root, 'source'),
        server,
      );
      replicas.add(source);
      final image = Uint8List.fromList([0, 255, 3, 8, 128]);
      final imagePath = p.join(source.root, 'image.png');
      await files.writeBytes(imagePath, image);
      const count = 104;
      await source.db.transaction((txn) async {
        for (var i = 0; i < count; i++) {
          await txn.insert('note', {
            'id': i + 1,
            'sync_id': 'download-resume-$i',
            'title': 'Resume QA $i',
            'content': jsonEncode([
              {'insert': 'Resume content $i\n'},
            ]),
            'created_at': '2030-01-01T00:00:00.000Z',
            'updated_at': '2030-01-01T00:00:01.000Z',
            'attachments': jsonEncode(
              i == 0
                  ? [
                      {
                        'id': 'image',
                        'type': 'image',
                        'data': {
                          'src': imagePath,
                          'size': image.length,
                          'index': 0,
                          'aspectRatio': '1:1',
                          'lastModified': '',
                        },
                      },
                    ]
                  : [],
            ),
          });
        }
      });
      await source.sync();
      final writes = server.uploads;
      final indexWrites = server.indexWrites;
      final paused = Completer<void>();
      final resumed = Completer<void>();
      var applied = 0;
      final receiver = await _Replica.create(
        files,
        p.join(root, 'receiver'),
        server,
        restoreOnStart: true,
        onApplied: (change) async {
          if (change.revision.kind == SyncEntityKind.note && ++applied == 5) {
            paused.complete();
            await resumed.future;
            throw const SyncReplicaCancelled();
          }
        },
      );
      replicas.add(receiver);
      final lifecycle = _DownloadResumeLifecycle(receiver.session, resumed);
      WidgetsBinding.instance.addObserver(lifecycle);
      addTearDown(() {
        WidgetsBinding.instance.removeObserver(lifecycle);
        if (!resumed.isCompleted) resumed.complete();
      });
      await paused.future.timeout(const Duration(minutes: 2));
      debugPrint('DOWNLOAD RESUME READY FOR BACKGROUND');
      if (!const bool.fromEnvironment('DOWNLOAD_RESUME_OS_LIFECYCLE')) {
        lifecycle.didChangeAppLifecycleState(AppLifecycleState.paused);
        lifecycle.didChangeAppLifecycleState(AppLifecycleState.resumed);
      }
      await resumed.future.timeout(const Duration(minutes: 2));
      await receiver.session.scheduler.waitForIdle();
      final rows = await receiver.db.query('note');
      expect(rows, hasLength(count));
      for (final row in rows) {
        final id = int.parse((row['sync_id'] as String).split('-').last);
        expect(row['title'], 'Resume QA $id');
        expect(
          row['content'],
          jsonEncode([
            {'insert': 'Resume content $id\n'},
          ]),
        );
        if (id == 0) {
          final attachment =
              (jsonDecode(row['attachments'] as String) as List).single;
          expect(
            await receiver.session.attachments.read(
              attachment['data']['src'] as String,
            ),
            image,
          );
        }
      }
      expect(
        server.uploads,
        writes,
        reason: 'Free restoration must not upload',
      );
      expect(server.indexWrites, indexWrites);
      expect(
        receiver
            .session
            .scheduler
            .progress[receiver.adapter.connectionId]!
            .failure,
        isNull,
      );
      debugPrint(
        'DOWNLOAD RESUME PASS: 104 notes and media; no manual refresh or uploads',
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

class _DownloadResumeLifecycle extends WidgetsBindingObserver {
  _DownloadResumeLifecycle(this.session, this.resumed);
  final LibrarySyncSession session;
  final Completer<void> resumed;
  bool backgrounded = false;
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    session.setForeground(state == AppLifecycleState.resumed);
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      backgrounded = true;
      debugPrint('DOWNLOAD RESUME BACKGROUNDED');
    }
    if (state == AppLifecycleState.resumed &&
        backgrounded &&
        !resumed.isCompleted) {
      resumed.complete();
    }
  }
}

// Exercises the same session startup/lifecycle used by the app, with native
// SQLite/files and real encrypted provider transports. No live account access.
void _registerUploadResumeTest() {
  testWidgets('Dropbox to Drive resumes after restart and sleep without refresh', (
    tester,
  ) async {
    initializeDb();
    final files = await fileSystem();
    const processRun = String.fromEnvironment('UPLOAD_RESUME_PROCESS');
    final root = p.join(
      await files.documentDir,
      'upload-resume-qa-${processRun.isEmpty ? DateTime.now().microsecondsSinceEpoch : processRun}',
    );
    final checkpointPath = p.join(root, 'provider-fixture.json');
    final dropbox = DropboxHttpFixture();
    final drive = DriveHttpFixture();
    final live = <_Replica>[];
    Future<void> stop(_Replica replica) async {
      await replica.session.close();
      replica.client.close();
      await replica.db.close();
      live.remove(replica);
    }

    addTearDown(() async {
      for (final replica in live.toList()) {
        await stop(replica);
      }
      await _deleteTestFiles(files, root);
    });
    Future<_Replica> open({
      bool useDrive = false,
      bool start = false,
      String name = 'a',
    }) async {
      final replica = await _Replica.create(
        files,
        p.join(root, name),
        dropbox,
        drive: useDrive ? drive : null,
        restoreOnStart: start,
      );
      live.add(replica);
      return replica;
    }

    const count = 104; // Cross the revision/discovery page boundary.
    final media = Uint8List.fromList([0, 255, 128, 3, 7]);
    if (processRun.isNotEmpty && await files.exists(checkpointPath)) {
      final saved = jsonDecode(await files.readString(checkpointPath)) as Map;
      drive.uploads = saved['uploads'] as int;
      for (final entry in (saved['files'] as Map).entries) {
        drive.files[entry.key as String] = base64Decode(entry.value as String);
      }
      for (final entry in (saved['metadata'] as Map).entries) {
        drive.metadata[entry.key as String] = Map<String, dynamic>.from(
          entry.value as Map,
        );
      }
      // This branch is entered by a new native process after force-stop.
      // No manual refresh or syncNow is allowed to start the resumed upload.
      final resumed = await open(useDrive: true, start: true);
      await resumed.session.scheduler.waitForIdle();
      expect(
        await resumed.session.content.store.pendingNoteCount(
          resumed.adapter.connectionId,
        ),
        0,
      );
      expect(
        await resumed.session.status.hasPendingUpload(
          resumed.adapter.connectionId,
        ),
        isFalse,
      );
      expect(
        resumed
            .session
            .scheduler
            .progress[resumed.adapter.connectionId]!
            .failure,
        isNull,
      );
      final writes = drive.uploads;
      final receiver = await open(
        useDrive: true,
        start: true,
        name: 'receiver',
      );
      await receiver.session.scheduler.waitForIdle();
      final rows = await receiver.db.query('note');
      expect(rows, hasLength(count));
      for (final row in rows) {
        final attachment =
            (jsonDecode(row['attachments'] as String) as List).single;
        expect(
          await receiver.session.attachments.read(
            attachment['data']['src'] as String,
          ),
          media,
        );
      }
      expect(drive.uploads, writes);
      debugPrint(
        'UPLOAD PROCESS RESTART PASS: $count notes + media, no manual refresh',
      );
      return;
    }
    final source = await open();
    final imagePath = p.join(source.root, 'migration.png');
    await files.writeBytes(imagePath, media);
    await source.db.transaction((txn) async {
      for (var i = 0; i < count; i++) {
        await txn.insert('note', {
          'id': i + 1,
          'sync_id': 'resume-$i',
          'title': 'QA upload $i',
          'content': '[{"insert":"QA body\\n"}]',
          'created_at': '2030-01-01T00:00:00Z',
          'updated_at': '2030-01-01T00:00:00Z',
          'attachments': jsonEncode([
            {
              'id': 'image',
              'type': 'image',
              'data': {
                'src': imagePath,
                'size': media.length,
                'index': 0,
                'aspectRatio': '1:1',
                'lastModified': '',
              },
            },
          ]),
        });
      }
    });
    await source.sync();
    expect(
      await source.session.content.store.pendingNoteCount(
        source.adapter.connectionId,
      ),
      0,
    );
    final dropboxWrites = dropbox.uploads;
    await stop(source);

    var uploading = await open(useDrive: true, start: true);
    await uploading.session.scheduler.waitForIdle();
    expect(
      drive.uploads,
      0,
      reason: 'Choosing a provider must not enable free automatic uploads',
    );
    final restoredStatus =
        uploading.session.scheduler.progress[uploading.adapter.connectionId]!;
    expect(restoredStatus.pendingLocalChanges, isTrue);
    expect(
      restoredStatus.lastSuccess,
      isNull,
      reason: 'Download-only startup cannot declare queued uploads complete',
    );
    final interrupted = Completer<void>(), release = Completer<void>();
    var heldUploads = 0;
    drive.beforeUpload = () async {
      if (drive.uploads >= 12) {
        heldUploads++;
        if (!interrupted.isCompleted) interrupted.complete();
        await release.future;
      }
    };
    final requested = uploading.session.scheduler.syncNow();
    await interrupted.future;
    expect(
      await uploading.session.status.hasPendingUpload(
        uploading.adapter.connectionId,
      ),
      isTrue,
    );
    final pending = await uploading.session.content.store.pendingNoteCount(
      uploading.adapter.connectionId,
    );
    expect(pending, greaterThan(0));
    expect(pending, lessThan(count));
    if (processRun.isNotEmpty) {
      // Freeze the synthetic provider at a stable checkpoint. Local SQLite and
      // encrypted caches are left open for an actual OS process termination.
      while (drive.activeUploads != heldUploads) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await files.writeString(
        checkpointPath,
        jsonEncode({
          'uploads': drive.uploads,
          'files': drive.files.map(
            (id, bytes) => MapEntry(id, base64Encode(bytes)),
          ),
          'metadata': drive.metadata,
        }),
      );
      debugPrint('UPLOAD PROCESS READY FOR FORCE STOP: $pending pending notes');
      await Completer<void>().future;
    }
    uploading.session.retire();
    release.complete();
    await requested;
    await stop(uploading);
    drive.beforeUpload = null;

    // Reopen the same on-disk database/cache. Deliberately no syncNow/refresh.
    uploading = await open(useDrive: true, start: true);
    await uploading.session.scheduler.waitForIdle();
    expect(
      await uploading.session.content.store.pendingNoteCount(
        uploading.adapter.connectionId,
      ),
      0,
    );
    expect(
      await uploading.session.status.hasPendingUpload(
        uploading.adapter.connectionId,
      ),
      isFalse,
    );
    expect(
      uploading
          .session
          .scheduler
          .progress[uploading.adapter.connectionId]!
          .lastSuccess,
      isNotNull,
    );
    expect(dropbox.uploads, dropboxWrites);

    // A new edit still waits for a gesture once the previous request completed.
    await uploading.db.update('note', {
      'title': 'Edited after completion',
    }, where: 'id = 1');
    uploading.session.localChanged();
    final settledWrites = drive.uploads;
    uploading.session.setForeground(false);
    uploading.session.setForeground(true);
    await uploading.session.scheduler.waitForIdle();
    expect(drive.uploads, settledWrites);

    final asleep = Completer<void>(), wake = Completer<void>();
    drive.beforeUpload = () async {
      if (!asleep.isCompleted) asleep.complete();
      await wake.future;
      throw const SyncProviderFailure(SyncProviderFailureKind.unavailable);
    };
    final manual = uploading.session.scheduler.syncNow();
    await asleep.future;
    uploading.session.setForeground(false);
    wake.complete();
    await manual;
    expect(
      await uploading.session.status.hasPendingUpload(
        uploading.adapter.connectionId,
      ),
      isTrue,
    );
    drive.beforeUpload = null;
    // Let the transient provider backoff elapse while asleep.
    await Future<void>.delayed(const Duration(seconds: 6));
    uploading.session.setForeground(true);
    await uploading.session.scheduler.waitForIdle();
    expect(
      await uploading.session.content.store.pendingNoteCount(
        uploading.adapter.connectionId,
      ),
      0,
    );
    expect(
      await uploading.session.status.hasPendingUpload(
        uploading.adapter.connectionId,
      ),
      isFalse,
    );
    expect(
      uploading
          .session
          .scheduler
          .progress[uploading.adapter.connectionId]!
          .failure,
      isNull,
    );

    final writes = drive.uploads;
    final downloaded = await open(useDrive: true, start: true, name: 'b');
    await downloaded.session.scheduler.waitForIdle();
    final restored = await downloaded.db.query('note');
    expect(restored, hasLength(count));
    expect(
      restored.singleWhere((row) => row['sync_id'] == 'resume-0')['title'],
      'Edited after completion',
    );
    for (final row in restored) {
      final attachment =
          (jsonDecode(row['attachments'] as String) as List).single;
      expect(
        await downloaded.session.attachments.read(
          attachment['data']['src'] as String,
        ),
        media,
      );
    }
    expect(
      drive.uploads,
      writes,
      reason: 'Restore must not echo unchanged notes',
    );
    debugPrint(
      'UPLOAD RESUME QA PASS: Dropbox → Drive, reopen, sleep/unlock, 104 notes + media, no refresh',
    );
  }, timeout: const Timeout(Duration(minutes: 10)));
}

class _Replica {
  _Replica(
    this.db,
    this.root,
    this.files,
    this.session,
    this.adapter,
    this.client,
  );
  final Database db;
  final String root;
  final FileSystem files;
  final LibrarySyncSession session;
  final FileSyncAdapter adapter;
  final http.Client client;
  static Future<_Replica> create(
    FileSystem files,
    String root,
    DropboxHttpFixture server, {
    DriveHttpFixture? drive,
    String uid = 'isolated-platform-qa',
    FirebaseFirestore? firestore,
    String deviceId = 'synthetic-device',
    bool restoreOnStart = false,
    bool notifyModels = false,
    Future<void> Function(SyncAppliedChange)? onApplied,
  }) async {
    await files.createDirectory(root);
    final db = await openDatabase(p.join(root, 'qa.sqlite'));
    await Note.createTable(db);
    await Label.createTable(db);
    await NoteSyncTrack.createTable(db);
    await FileSyncTrack.createTable(db);
    await LabelSyncTrack.createTable(db);
    await NoteSortService.createTable(db);
    await SyncReplicaStore.createTables(db);
    await SyncAttachmentStore.createTable(db);
    await SyncStatusStore.createTable(db);
    await SyncMutationJournal.install(db);
    final cipher = await SyncCipher.create(uid, Uint8List(32));
    final client = MockClient(drive?.handle ?? server.handle);
    final connection = StorageConnection(
      provider: drive == null ? 'dropbox' : 'google_drive',
      libraryId: cipher.libraryId,
      accountLabel: '',
      encryptedCapability: '',
      generation: 1,
      enabled: true,
      state: 'ready',
    );
    final adapter = FileSyncAdapter(
      connectionId: connection.replicaId,
      cipher: cipher,
      transport: drive == null
          ? DropboxSyncTransport(
              httpClient: ProviderHttp(client),
              accessToken: () async => 'synthetic',
              libraryId: cipher.libraryId,
            )
          : GoogleDriveSyncTransport(
              httpClient: ProviderHttp(client),
              accessToken: () async => 'synthetic-access',
              libraryId: cipher.libraryId,
            ),
    );
    final session = LibrarySyncSession(
      uid: uid,
      database: db,
      onApplied: notifyModels
          ? ReplicaModelNotifier(
              database: db,
              isCurrent: () => true,
              queueNoteSync: () async {},
              queueLabelSync: () async {},
              reconcileReminders: () {},
              cancelReminder: (_) async {},
            ).apply
          : onApplied,
      files: files,
      documentRoot: root,
      cacheRoot: p.join(root, 'cache'),
      cipher: cipher,
      foreground: firestore != null || restoreOnStart,
      automatic: !restoreOnStart,
      isCurrent: () => true,
      createSignals: firestore == null
          ? null
          : (store, changed) => SyncChangeSignals.firebase(
              uid: uid,
              deviceId: deviceId,
              store: store,
              isCurrent: () => true,
              firestore: firestore,
              onRemoteChange: changed,
            ),
      createConnections: (current) => firestore != null || restoreOnStart
          ? _ReadyConnection(connection, adapter)
          : StorageConnectionController(
              cipher: cipher,
              deviceId: root,
              isCurrent: current,
              call: (_, _) async =>
                  throw StateError('No Firebase calls allowed'),
              readConnection: (_) async => null,
              metadata: const Stream.empty(),
              launchAuthorization: (_) async => false,
            ),
    );
    return _Replica(db, root, files, session, adapter, client);
  }

  Future<void> sync() async {
    await session.engine.sync(adapter);
    expect(session.content.captureFailures, isEmpty);
  }

  Future<Map<String, Object?>> row() async => (await db.query('note')).single;
  Future<void> verifyMedia(Map<String, Uint8List> expected) async {
    final attachments =
        jsonDecode((await row())['attachments'] as String) as List;
    expect(attachments.length, expected.length);
    for (final attachment in attachments) {
      final data = attachment['data'] as Map;
      final source = (data['src'] ?? data['strokesFilePath']) as String;
      expect(
        await session.attachments.read(source),
        expected[attachment['id']],
      );
      expect(source, startsWith(root));
    }
  }
}

// Opt-in stress fixtures are supplied from a local defines file; no live
// credentials, downloaded photos, or generated libraries are committed.
Future<void> _stressMatrix(WidgetTester tester) async {
  const showGrid = bool.fromEnvironment('SYNC_STRESS_UI');
  final response = await http.get(
    Uri.parse(const String.fromEnvironment('SYNC_STRESS_FIXTURE_URL')),
  );
  expect(response.statusCode, 200);
  Future<void> report(String stage, [int? milliseconds]) async {
    debugPrint(
      'STRESS PASS $stage${milliseconds == null ? '' : ': ${milliseconds}ms'}',
    );
    const endpoint = String.fromEnvironment('SYNC_STRESS_PROGRESS_URL');
    if (endpoint.isNotEmpty) {
      await http.post(
        Uri.parse(endpoint),
        body: jsonEncode({'stage': stage, 'milliseconds': milliseconds}),
      );
    }
  }

  await report('fixture-loaded');
  final fixture = jsonDecode(utf8.decode(response.bodyBytes)) as Map;
  final data = (fixture['notes'] as List).cast<Map<String, dynamic>>();
  final photos = (fixture['images'] as List)
      .map((value) => base64Decode(value as String))
      .toList();
  expect(data.length, 1000);
  expect(photos, isNotEmpty);
  initializeDb();
  final files = await fileSystem();
  final root = p.join(
    await files.documentDir,
    'sync-stress-${DateTime.now().microsecondsSinceEpoch}',
  );
  final server = DropboxHttpFixture();
  final active = <String, _Replica>{};
  Future<_Replica> open(String name) async {
    final replica = await _Replica.create(
      files,
      p.join(root, name),
      server,
      notifyModels: showGrid && name == 'c',
    );
    active[name] = replica;
    return replica;
  }

  Future<void> close(String name) async {
    final replica = active.remove(name)!;
    await replica.session.close();
    replica.client.close();
    await replica.db.close();
  }

  addTearDown(() async {
    for (final name in active.keys.toList()) {
      await close(name);
    }
    for (final name in ['a', 'b', 'c']) {
      await deleteDatabase(p.join(root, name, 'qa.sqlite'));
    }
    await _deleteTestFiles(files, root);
  });
  final timings = <String, int>{};
  Future<void> timed(String name, Future<void> Function() operation) async {
    final clock = Stopwatch()..start();
    await operation();
    timings[name] = clock.elapsedMilliseconds;
    await report(name, clock.elapsedMilliseconds);
  }

  var a = await open('a');
  await report('first-replica-open');
  for (var i = 0; i < photos.length; i++) {
    await files.writeBytes(p.join(a.root, 'pexels-$i.jpg'), photos[i]);
  }
  final expected = <String, Map<String, dynamic>>{};
  await a.db.transaction((txn) async {
    for (var i = 0; i < data.length; i++) {
      final item = data[i];
      final photo = item['imageIndex'] as int;
      final id = 'stress-${i.toString().padLeft(4, '0')}';
      final content = jsonEncode([
        {'insert': '${item['text']}\n'},
      ]);
      expected[id] = {
        'title': item['title'],
        'content': content,
        'imageHash': sha256.convert(photos[photo]).toString(),
      };
      await txn.insert('note', {
        'id': i + 1,
        'sync_id': id,
        'title': item['title'],
        'content': content,
        'created_at': '2030-01-01T00:00:00.000Z',
        'updated_at': '2030-01-01T00:00:01.000Z',
        'attachments': jsonEncode([
          {
            'id': 'image-$i',
            'type': 'image',
            'data': {
              'src': p.join(a.root, 'pexels-$photo.jpg'),
              'size': photos[photo].length,
              'index': 0,
              'aspectRatio': '3:2',
              'lastModified': '',
            },
          },
        ]),
      });
    }
  });
  await report('1000-notes-created');
  Future<void> drain(_Replica replica, {bool downloadOnly = false}) async {
    for (var pass = 0; pass < 30; pass++) {
      await replica.session.engine.sync(
        replica.adapter,
        downloadOnly: downloadOnly,
      );
      expect(replica.session.content.captureFailures, isEmpty);
      if (downloadOnly ||
          (await SyncMutationJournal.pending(
            replica.db,
            replica.session.engine.store.scope,
            limit: 1,
          )).isEmpty) {
        return;
      }
    }
    fail('Capture did not drain in 30 passes');
  }

  Future<void> verify(_Replica replica) async {
    final rows = await replica.db.query('note');
    expect(rows.length, expected.length);
    expect(rows.map((r) => r['sync_id']).toSet(), expected.keys.toSet());
    for (final row in rows) {
      final wanted = expected[row['sync_id']]!;
      expect(row['title'], wanted['title'], reason: '${row['sync_id']} title');
      expect(
        row['content'],
        wanted['content'],
        reason: '${row['sync_id']} content',
      );
      final media = jsonDecode(row['attachments'] as String) as List;
      expect(media.length, 1);
      final bytes = await replica.session.attachments.read(
        media.single['data']['src'] as String,
      );
      expect(bytes, isNotNull);
      expect(
        sha256.convert(bytes).toString(),
        wanted['imageHash'],
        reason: '${row['sync_id']} image',
      );
    }
  }

  // Persist a write but lose its response: retry must not duplicate the commit.
  server.loseUploadAckAt = 137;
  await expectLater(drain(a), throwsA(isA<SyncProviderFailure>()));
  server.loseUploadAckAt = null;
  await close('a');
  a = await open('a');
  var showedUploadProgress = false;
  void observeUpload() {
    final update = a.session.transfers[a.adapter.connectionId];
    if (update?.stage == NoteTransferStage.uploading && update!.done > 0) {
      showedUploadProgress = true;
    }
  }

  a.session.addListener(observeUpload);
  try {
    await timed('upload-after-lost-ack-and-reopen', () => drain(a));
    expect(showedUploadProgress, isTrue);
  } finally {
    a.session.removeListener(observeUpload);
  }
  final committedFiles = server.files.length;
  final writes = server.uploads;
  var b = await open('b');
  server.failDownloadAt = server.downloads + 37;
  await expectLater(
    drain(b, downloadOnly: true),
    throwsA(isA<SyncProviderFailure>()),
  );
  server.failDownloadAt = null;
  await close('b');
  b = await open('b');
  await timed(
    'restore-after-interruption-and-reopen',
    () => drain(b, downloadOnly: true),
  );
  expect(server.uploads, writes);
  await timed('verify-all-1000-notes-and-images', () => verify(b));
  await close('b');
  b = await open('b');
  await verify(
    b,
  ); // Durable local data is usable before contacting the provider.
  final downloads = server.downloads;
  await timed('unchanged-refresh', () => drain(b));
  expect(server.downloads, downloads);
  expect(server.files.length, committedFiles);
  expect(server.uploads, writes);
  server.offline = true;
  await expectLater(drain(b), throwsA(isA<SyncProviderFailure>()));
  await verify(b);
  server.offline = false;
  // Fifty edits from each device, plus an independently newer local winner.
  for (var i = 0; i < 100; i++) {
    final writer = i.isEven ? a : b;
    final id = 'stress-${i.toString().padLeft(4, '0')}';
    final title = 'Edited from ${i.isEven ? 'a' : 'b'} $i';
    expected[id]!['title'] = title;
    await writer.db.update(
      'note',
      {'title': title, 'updated_at': '2030-01-01T00:00:02.000Z'},
      where: 'sync_id = ?',
      whereArgs: [id],
    );
  }
  await b.db.update('note', {
    'title': 'Newest local winner',
    'updated_at': '2030-01-01T00:00:03.000Z',
  }, where: "sync_id = 'stress-0000'");
  expected['stress-0000']!['title'] = 'Newest local winner';
  // Replace twenty images and remove fifty notes while the other device is offline.
  for (var i = 100; i < 120; i++) {
    final id = 'stress-${i.toString().padLeft(4, '0')}';
    final row = (await a.db.query(
      'note',
      where: 'sync_id = ?',
      whereArgs: [id],
    )).single;
    final media = jsonDecode(row['attachments'] as String) as List;
    final photo = ((data[i]['imageIndex'] as int) + 1) % photos.length;
    media.single['data']['src'] = p.join(a.root, 'pexels-$photo.jpg');
    media.single['data']['size'] = photos[photo].length;
    media.single['data']['lastModified'] = 'replacement';
    await a.db.update(
      'note',
      {
        'attachments': jsonEncode(media),
        'updated_at': '2030-01-01T00:00:02.000Z',
      },
      where: 'sync_id = ?',
      whereArgs: [id],
    );
    expected[id]!['imageHash'] = sha256.convert(photos[photo]).toString();
  }
  for (var i = 900; i < 950; i++) {
    final id = 'stress-${i.toString().padLeft(4, '0')}';
    await a.db.delete('note', where: 'sync_id = ?', whereArgs: [id]);
    expected.remove(id);
  }
  await timed('bidirectional-edits-images-deletions', () async {
    await drain(a);
    await drain(b);
    await drain(a);
    await verify(a);
    await verify(b);
  });
  final c = await open('c');
  var displayedChanges = 0;
  var sawBulkProgress = false;
  var renderedDuringBulk = false;
  void reportGridProgress(NoteEvent event) {
    displayedChanges++;
    if (displayedChanges % 100 == 0) {
      final progress = NoteSyncBatch.progress.value;
      if (progress != null && progress.done > 0 && NoteSyncBatch.active.value) {
        sawBulkProgress |= find.byType(BulkSyncProgress).evaluate().isNotEmpty;
        renderedDuringBulk |= find.byType(NoteCard).evaluate().isNotEmpty;
      }
      unawaited(report('visible-grid-applied-$displayedChanges'));
    }
  }

  if (showGrid) {
    Note.on('changed', reportGridProgress);
    await AppState.init();
    AppState.db = c.db;
    AppState.showNotes = NoteType.all;
    AppState.selectedNotes = [];
    AppState.filterLabels = [];
    AppState.currentFolder = null;
    AppState.set('notes_view_mode', NoteViewMode.grid);
    await NoteSortService().init();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: Notes()),
      ),
    );
    // Mount with the test binding's default policy. On web, fullyLive during
    // the preceding headless sync stages can leave the first UI pump pending.
    final binding = IntegrationTestWidgetsFlutterBinding.instance;
    final previous = binding.framePolicy;
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
    addTearDown(() => binding.framePolicy = previous);
    await tester.pump();
  }
  try {
    await timed(
      'fresh-third-device-restore',
      () => drain(c, downloadOnly: true),
    );
    await verify(c);
    if (showGrid) {
      expect(sawBulkProgress, isTrue);
      expect(renderedDuringBulk, isFalse);
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(NoteCard).evaluate().length, inInclusiveRange(1, 60));
      final scroll = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(NoteCard).evaluate().length, inInclusiveRange(1, 60));
      scroll.jumpTo(0);
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(NoteCard).evaluate().length, inInclusiveRange(1, 60));
      await report('visible-grid-restored-${expected.length}-notes');
    }
  } finally {
    if (showGrid) {
      Note.off('changed', reportGridProgress);
      await tester.pumpWidget(const SizedBox.shrink());
      await NoteSortService().dispose();
    }
  }
  final finalWrites = server.uploads;
  // Writers still need to advance their listing cursor past their own commits.
  // That metadata read is expected; it must not cause uploads or reapplication.
  await drain(a);
  await drain(b);
  await drain(c);
  expect(server.uploads, finalWrites);
  final finalDownloads = server.downloads;
  await drain(a);
  await drain(b);
  await drain(c);
  expect(server.uploads, finalWrites);
  expect(server.downloads, finalDownloads);
  debugPrint(
    'STRESS RESULT ${jsonEncode({'notes': data.length, 'finalNotes': expected.length, 'requests': server.requests, 'uploads': server.uploads, 'downloads': server.downloads, 'maxConcurrentDownloads': server.maxConcurrentDownloads, 'timingsMs': timings})}',
  );
}
