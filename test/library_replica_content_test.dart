import 'support/dropbox_http_fixture.dart';
import 'support/drive_http_fixture.dart';

import 'package:better_keep/services/cloud_operation.dart';
import 'package:better_keep/services/database.dart';
import 'package:better_keep/services/note_sync_base.dart';

import 'package:better_keep/services/note_lock_transaction_service.dart';
import 'package:better_keep/models/app_progress.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/storage_authorization.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:better_keep/services/file_system_base.dart';

import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_table.dart';
import 'package:better_keep/models/label.dart';
import 'package:better_keep/models/note_sync_track.dart';
import 'package:better_keep/models/file_sync_track.dart';
import 'package:better_keep/models/sketch.dart';
import 'package:better_keep/services/legacy_sketch_migration_service.dart';
import 'package:better_keep/utils/encryption.dart' as pin;
import 'package:better_keep/models/label_sync_track.dart';
import 'package:better_keep/services/note_sort_service.dart';
import 'package:better_keep/services/note_sort_cloud_repository.dart';
import 'package:better_keep/services/note_sort_cloud_manifest.dart';
import 'package:better_keep/state.dart';
import 'package:better_keep/services/attachment_storage_repository.dart';
import 'package:better_keep/services/e2ee/crypto_primitives.dart';
import 'package:better_keep/services/storage_object_locator.dart';
import 'package:better_keep/services/external_sync/firebase_attachment_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:better_keep/services/file_system_io.dart';
import 'package:better_keep/services/external_sync/library_replica_content.dart';
import 'package:better_keep/services/external_sync/file_sync_adapter.dart';
import 'package:better_keep/services/external_sync/dropbox_sync_transport.dart';
import 'package:better_keep/services/external_sync/google_drive_sync_transport.dart';
import 'package:better_keep/services/external_sync/provider_http.dart';
import 'package:better_keep/services/external_sync/library_sync_session.dart';
import 'package:better_keep/services/external_sync/storage_connection_controller.dart';
import 'package:better_keep/services/external_sync/sync_cipher.dart';
import 'package:better_keep/services/external_sync/sync_attachment_store.dart';
import 'package:better_keep/services/external_sync/sync_status_store.dart';
import 'package:better_keep/services/external_sync/sync_mutation_journal.dart';
import 'package:better_keep/services/external_sync/sync_object_cache.dart';
import 'package:better_keep/services/external_sync/sync_provider_adapter.dart';
import 'package:better_keep/services/external_sync/sync_replica_engine.dart';
import 'package:better_keep/services/external_sync/sync_replica_store.dart';
import 'package:better_keep/services/external_sync/sync_revision.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/offline_firebase.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  late _Device a;
  late _Device b;
  setUp(() async {
    a = await _Device.create();
    b = await _Device.create();
  });
  tearDown(() async {
    await a.dispose();
    await b.dispose();
  });

  for (final encoded in [
    '[{"type":"audio","data":"/source.mp3"},{"type":"unknown","data":{}}]',
    '{"bad":"shape"}',
    'ENC:AA==',
    jsonEncode([
      {
        'type': 'sketch',
        'data': {
          'strokesFilePath': '/synthetic/drawing.json',
          'previewImage': '/synthetic/preview.png',
          'aspectRatio': 'bad',
        },
      },
    ]),
  ]) {
    test(
      'editable recovery rejects incomplete attachment decoding: $encoded',
      () async {
        await a.note();
        await a.db.update('note', {'attachments': encoded});
        final before = Map.of((await a.db.query('note')).single);
        await expectLater(
          a.content.openAffectedNote('note-id'),
          throwsA(anything),
        );
        expect((await a.db.query('note')).single, before);
      },
    );
  }

  for (final body in [
    'ENC:AA==',
    '{invalid-json',
    '{}',
    '[42]',
    '[{"insert":"body","attributes":"bad"}]',
    '[{"retain":1}]',
  ]) {
    test('editable recovery refuses malformed content: $body', () async {
      await a.note();
      await a.db.update('note', {'content': body});
      final before = Map.of((await a.db.query('note')).single);
      await expectLater(
        a.content.openAffectedNote('note-id'),
        throwsA(isA<FormatException>()),
      );
      expect((await a.db.query('note')).single, before);
    });
  }

  test('editable recovery preserves every valid attachment and rejects retired reads', () async {
    await a.note(
      attachments: [
        {'type': 'audio', 'data': '/first.mp3'},
        {'type': 'audio', 'data': '/second.mp3'},
      ],
    );
    final note = (await a.content.openAffectedNote('note-id'))!;
    expect(note.attachments, hasLength(2));
    expect(
      jsonDecode(await note.serializeAttachmentsForLocalStorage()),
      hasLength(2),
    );
    await a.session.close();
    await expectLater(
      a.content.openAffectedNote('note-id'),
      throwsA(isA<SyncReplicaCancelled>()),
    );
  });

  for (final pendingDeletion in [false, true]) {
    test(
      'restore respects a pending lock reservation and deletion floor ($pendingDeletion)',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        await AppState.init(prefs: prefs);
        AppState.db = b.db;
        const files = IoFileSystem();
        Note.lockFileOperationsOverride = NoteLockFileOperations(
          exists: files.exists,
          read: files.readBytes,
          write: files.writeBytes,
          delete: files.delete,
          documentDirectory: () async => b.root.path,
          encryptWithPassword: pin.encryptBytesWithPassword,
          decryptWithPassword: pin.decryptBytesWithPassword,
          newId: () => 'lock-reservation-test',
        );
        Note.lockCommittedNotifierOverride = (_, _) {};
        addTearDown(() {
          Note.lockBeforeCommitOverride = null;
          Note.lockFileOperationsOverride = null;
          Note.lockCommittedNotifierOverride = null;
        });
        final futureId = DateTime.now().millisecondsSinceEpoch + 10000000;
        await b.db.insert('note', {
          'id': futureId,
          'sync_id': 'existing',
          'content': '[]',
          'attachments': '[]',
        });
        await a.note();
        final remote = _Remote('dropbox');
        await a.engine.sync(remote);
        final locking = Note(
          title: 'New draft',
          content: jsonEncode([
            {'insert': 'secret\n'},
          ]),
          plainText: 'secret',
        );
        late int reserved;
        Note.lockBeforeCommitOverride = (_) async {
          reserved = (await NoteLockJournal(prefs).load()).single.noteId;
          if (pendingDeletion) {
            await b.db.insert('sync_track', {
              'local_id': reserved + 1000,
              'action': 'delete',
            });
          }
          await b.engine.sync(remote, downloadOnly: true);
        };
        await locking.lock('1234');
        final restored = (await b.db.query(
          'note',
          where: 'sync_id = ?',
          whereArgs: ['note-id'],
        )).single;
        expect(
          restored['id'],
          greaterThan(reserved + (pendingDeletion ? 1000 : 0)),
        );
        expect(locking.id, reserved);
        expect(locking.locked, true);
        expect(await b.db.query('note'), hasLength(3));
        expect(await NoteLockJournal(prefs).load(), isEmpty);
      },
    );
  }

  test('a clock-ahead download merges an edit made in flight', () async {
    await a.note();
    final remote = _Remote('drive');
    await a.engine.sync(remote);
    await b.engine.sync(remote);
    await a.db.update('note', {'title': 'Incoming edit'}, where: 'id = 1');
    await a.db.update(SyncMutationJournal.table, {
      'modified_at_micros': DateTime.now().microsecondsSinceEpoch + 600000000,
    }, where: "kind = 'note'");
    await a.engine.sync(remote);
    remote.beforeRead = () async {
      remote.beforeRead = null;
      await b.db.update('note', {'pinned': 1});
    };
    await b.engine.sync(remote);
    final merged = (await b.db.query('note')).single;
    expect(merged['title'], 'Incoming edit');
    expect(merged['pinned'], 1);
    expect(await b.store.inbox('drive'), isEmpty);
  });

  test(
    'local edit during incoming download wins and drains the inbox in one pass',
    () async {
      await a.note();
      final remote = _Remote('drive');
      await a.engine.sync(remote);
      await b.engine.sync(remote);
      await a.db.update('note', {'title': 'Incoming edit'}, where: 'id = 1');
      await a.engine.sync(remote);
      var edited = false;
      remote.beforeRead = () async {
        if (edited) return;
        edited = true;
        await b.db.update('note', {'title': 'Local winner'});
        // Keep conflict ordering deterministic even on a low-resolution clock.
        await b.db.update(SyncMutationJournal.table, {
          'modified_at_micros': remote.revisions.last.modifiedAtMicros + 1,
        });
      };
      await b.engine.sync(remote);
      expect(edited, isTrue);
      expect((await b.db.query('note')).single['title'], 'Local winner');
      expect(await b.store.inbox('drive'), isEmpty);
      expect(await b.store.pending('drive'), isEmpty);
      expect(remote.revisions, hasLength(3));
      remote.beforeRead = null;
      await a.engine.sync(remote);
      expect((await a.db.query('note')).single['title'], 'Local winner');
    },
  );

  test('uncaptured newer local note skips missing stale media beyond the capture page', () async {
    await a.note();
    for (var i = 0; i < 100; i++) {
      await a.db.insert('note', {
        'id': i + 2,
        'sync_id': 'bulk-$i',
        'title': 'Bulk',
        'content': '[]',
        'attachments': '[]',
        'created_at': '2026-01-01T00:00:00Z',
      });
    }
    final remote = _Remote('drive');
    remote.revisions.add(
      SyncRevision(
        kind: SyncEntityKind.note,
        entityId: 'note-id',
        revisionId: 'old',
        modifiedAtMicros: 1,
        deleted: false,
        payloadObjectId: 'f' * 64,
      ),
    );
    remote.beforeRead = () async => fail('Must not download an older body');
    await a.engine.sync(remote);
    expect(await a.store.inbox('drive'), isEmpty);
    expect(await a.store.pending('drive'), isEmpty);
    expect(
      remote.revisions.where((r) => r.entityId == 'note-id'),
      hasLength(2),
    );
    expect((await a.db.query('note', where: 'id = 1')).single['title'], 'Note');
  });

  test('encrypted Dropbox-to-Drive migration restores notes and media through both HTTP transports', () async {
    const count =
        104; // Cross both the outgoing and Drive discovery page limits.
    final media = [0, 255, 128, 3, 7];
    final image = await a.source('migration.png', media);
    await a.note(
      attachments: [
        {
          'type': 'image',
          'data': {
            'src': image,
            'size': media.length,
            'index': 0,
            'aspectRatio': '1:1',
            'lastModified': 'first',
          },
        },
      ],
    );
    final original = (await a.db.query('note')).single;
    await a.db.transaction((txn) async {
      for (var i = 2; i <= count; i++) {
        await txn.insert('note', {
          ...original,
          'id': i,
          'sync_id': 'migration-$i',
          'title': 'Migration note $i',
        });
      }
    });
    final dropbox = DropboxHttpFixture(
      accessToken: 'synthetic-access',
      pageSize: 1 << 30,
    );
    final dropboxHttp = MockClient(dropbox.handle);
    addTearDown(dropboxHttp.close);
    final source = FileSyncAdapter(
      connectionId: 'dropbox:1',
      cipher: a.cipher,
      transport: DropboxSyncTransport(
        httpClient: ProviderHttp(dropboxHttp),
        accessToken: () async => 'synthetic-access',
        libraryId: a.cipher.libraryId,
      ),
    );
    await a.engine.sync(source);
    expect(await a.store.pendingNoteCount(source.connectionId), 0);
    final server = DriveHttpFixture();
    final driveHttp = MockClient(server.handle);
    addTearDown(driveHttp.close);
    FileSyncAdapter destination(SyncCipher cipher) => FileSyncAdapter(
      connectionId: 'drive:1',
      cipher: cipher,
      transport: GoogleDriveSyncTransport(
        httpClient: ProviderHttp(driveHttp),
        accessToken: () async => 'synthetic-access',
        libraryId: cipher.libraryId,
      ),
    );
    final drive = destination(a.cipher);
    await a.engine.sync(drive);
    expect(server.peakUploads, greaterThan(1));
    expect(server.peakUploads, lessThanOrEqualTo(4));
    // Includes discovery and shared-object verification: still fewer requests
    // than three per file, without depending on the page/lookup implementation.
    expect(server.requests, lessThan(server.uploads * 3));
    expect(await a.store.pendingNoteCount(drive.connectionId), 0);
    expect(await a.store.pendingNoteCount(source.connectionId), 0);
    final uploads = server.uploads;
    await a.engine.sync(drive);
    expect(server.uploads, uploads);
    await b.engine.sync(destination(b.cipher), downloadOnly: true);
    final restored = await b.db.query('note');
    expect(restored, hasLength(count));
    expect(
      restored.map((r) => r['sync_id']).toSet(),
      (await a.db.query('note')).map((r) => r['sync_id']).toSet(),
    );
    for (final row in restored) {
      expect(row['content'], original['content']);
      final attachment =
          (jsonDecode(row['attachments'] as String) as List).single;
      expect(
        await b.session.attachments.read(attachment['data']['src'] as String),
        media,
      );
    }
    expect(server.uploads, uploads);
    // No plaintext content or filenames are transmitted to either provider.
    for (final bytes in server.files.values) {
      expect(latin1.decode(bytes).contains('Migration note'), false);
      expect(latin1.decode(bytes).contains('migration.png'), false);
    }
  });

  for (final retireDuringRead in [false, true]) {
    test(
      'external restore owns its session guard after startup ends (retire=$retireDuringRead)',
      () async {
        await a.note();
        final remote = _Remote('drive:startup-zone');
        await a.engine.sync(remote);
        if (retireDuringRead) {
          remote.beforeRead = () async => b.session.retire();
        }
        final scheduler = b.session.scheduler;
        scheduler.setAutomatic(false);
        scheduler.setForeground(true);
        var startupCurrent = true;
        await runCloudOperation(() => startupCurrent, () async {
          scheduler.setAdapters([remote]);
          startupCurrent = false;
          await scheduler.syncNow();
        });
        expect(await b.db.query('note'), hasLength(retireDuringRead ? 0 : 1));
        if (!retireDuringRead) {
          expect(scheduler.progress[remote.connectionId]!.failure, isNull);
        }
        scheduler.setForeground(false);
      },
    );
  }

  test('queued session pass clears the previous completed transfer before notifying', () async {
    await a.note();
    final provider = _Remote('google_drive:queued');
    final scheduler = a.session.scheduler;
    a.session.setAutomatic(false);
    a.session.setForeground(true);
    scheduler.setAdapters([provider]);
    Future<void>? queued;
    var sawNextPass = false;
    a.session.addListener(() {
      final state = scheduler.progress[provider.connectionId];
      final transfer = a.session.transfers[provider.connectionId];
      if (queued != null && state?.running == true && transfer == null) {
        sawNextPass = true;
      }
      if (queued == null &&
          transfer?.stage == NoteTransferStage.uploading &&
          transfer!.done == transfer.total) {
        queued = scheduler.syncNow();
      }
    });
    await scheduler.syncNow();
    expect(queued, isNotNull);
    await queued;
    expect(sawNextPass, true);
    expect(a.session.transfers, isEmpty);
    expect(scheduler.progress[provider.connectionId]!.failure, isNull);
  });

  test('switching providers preserves independent progress for notes, media and deletions', () async {
    final media = await a.source('switch-image.png', [1, 2, 3, 4]);
    await a.note(
      attachments: [
        {
          'type': 'image',
          'data': {
            'src': media,
            'size': 4,
            'index': 0,
            'aspectRatio': '1:1',
            'lastModified': 'first',
          },
        },
      ],
    );
    final row = (await a.db.query('note')).single;
    await a.db.insert('note', {...row, 'id': 2, 'sync_id': 'to-delete'});
    final drive = _Remote('google_drive:1');
    final dropbox = _Remote('dropbox:1');
    final scheduler = a.session.scheduler;
    var uploading = false;
    a.session.addListener(() {
      for (final entry in scheduler.progress.entries) {
        final transfer = a.session.transfers[entry.key];
        if (!entry.value.running) {
          expect(transfer, isNull);
          uploading = false;
        } else if (transfer?.stage == NoteTransferStage.uploading) {
          uploading = true;
        } else if (uploading) {
          // Engine completion must not erase the transfer while status and
          // mutation-journal checks are still running.
          expect(transfer, isNotNull);
        }
      }
    });
    a.session.setAutomatic(false);
    a.session.setForeground(true);
    Future<void> select(_Remote provider) async {
      scheduler.setAdapters([provider]);
      await scheduler.syncNow();
      expect(scheduler.progress[provider.connectionId]!.failure, isNull);
      expect(await a.store.pending(provider.connectionId), isEmpty);
    }

    await select(drive);
    final driveSuccess = await a.session.status.read(drive.connectionId);
    expect(driveSuccess, isNotNull);
    expect(await a.session.status.read(dropbox.connectionId), isNull);
    expect(await a.store.pending(dropbox.connectionId), hasLength(2));
    await select(dropbox);
    expect(await a.session.status.read(drive.connectionId), driveSuccess);
    expect(dropbox.revisions, hasLength(2));

    final replacement = await a.source('switch-replacement.png', [5, 6, 7]);
    final attachments = jsonDecode(row['attachments'] as String) as List;
    attachments.single['data']['src'] = replacement;
    attachments.single['data']['lastModified'] = 'second';
    await a.db.update('note', {
      'title': 'Changed while using Dropbox',
      'attachments': jsonEncode(attachments),
    }, where: 'id = 1');
    await a.db.delete('note', where: 'id = 2');
    final driveCursor = await a.store.cursor(drive.connectionId);
    await select(dropbox);
    expect(drive.revisions, hasLength(2));
    expect(await a.store.cursor(drive.connectionId), driveCursor);
    expect(await a.store.pending(drive.connectionId), hasLength(2));
    expect(await a.session.status.read(drive.connectionId), driveSuccess);

    await select(drive);
    expect(drive.revisions, hasLength(4));
    expect(
      drive.revisions.lastWhere((r) => r.entityId == 'to-delete').deleted,
      isTrue,
    );
    final published = drive.publishCalls;
    final writes = drive.objectWrites;
    await select(dropbox);
    await select(drive);
    expect(drive.publishCalls, published);
    expect(drive.objectWrites, writes);
    await b.engine.sync(drive);
    final restored = (await b.db.query('note')).single;
    expect(restored['title'], 'Changed while using Dropbox');
    final restoredMedia =
        (jsonDecode(
              restored['attachments'] as String,
            ) as List).single['data']['src']
            as String;
    expect(await File(restoredMedia).readAsBytes(), [5, 6, 7]);
  });

  test('clean login restores the library through saved grants without old files or cursors', () async {
    final provider = DropboxHttpFixture(
      accessToken: 'synthetic-access',
      pageSize: 1 << 30,
    );
    final provisioning = await SyncCipher.create(
      'synthetic-user',
      Uint8List(32),
    );
    final capability = SyncCipher.newCapability();
    final metadata = <String, Map<String, dynamic>>{
      for (final name in ['dropbox', 'google_drive'])
        name: {
          'provider': name,
          'connectionId': name,
          'libraryId': provisioning.libraryId,
          'accountLabel': 'Synthetic test account',
          'generation': 1,
          'credentialVersion': 2,
          'clientId': 'test-client',
          'encryptedCapability': await provisioning.encryptCapability(
            name,
            capability,
          ),
          'enabled': name == 'dropbox',
          'state': 'ready',
          'updatedAt': 1,
        },
    };
    final encryptedCredentials = await provisioning.encryptCredentials(
      provider: 'dropbox',
      generation: 1,
      clientId: 'test-client',
      credentials: {
        'type': 'oauth',
        'grant': 'test',
        'clientId': 'test-client',
        'accountId': 'test-account',
        'accessToken': 'synthetic-access',
        'expiresAt': DateTime.now()
            .add(const Duration(hours: 1))
            .millisecondsSinceEpoch,
      },
    );
    provisioning.dispose();
    final authorizedDevices = <String>[];
    StorageConnectionController connect(
      String deviceId,
      SyncCipher cipher,
      bool Function() current,
    ) => StorageConnectionController(
      cipher: cipher,
      deviceId: deviceId,
      isCurrent: current,
      metadata: Stream.value(metadata),
      readConnection: (name) async => metadata[name],
      launchAuthorization: (_) async =>
          throw StateError('Consent must survive login'),
      createClient: () => MockClient(provider.handle),
      authorization: FakeStorageAuthorization(),
      call: (name, data) async {
        expect(name, 'getEncryptedStorageCredentials');
        expect(data['provider'], 'dropbox');
        expect(data['capability'], capability);
        expect(data['deviceId'], deviceId);
        authorizedDevices.add(deviceId);
        return {
          'generation': 1,
          'revision': 1,
          'clientId': 'test-client',
          'encryptedCredentials': encryptedCredentials,
        };
      },
    );
    Future<void> sync(_Device device) async {
      await device.session.connections.waitForMetadata();
      device.session.setForeground(true);
      await device.session.scheduler.syncNow();
      final progress = device.session.scheduler.progress['dropbox:1']!;
      expect(progress.failure, isNull);
      expect(progress.blockedEntities, 0);
      expect(progress.lastSuccess, isNotNull);
    }

    final original = await _Device.create(
      createConnections: (cipher, current) =>
          connect('before-logout', cipher, current),
    );
    addTearDown(() async {
      if (original.db.isOpen) await original.dispose();
    });
    const password = '2468';
    final body = jsonEncode([
      {'insert': 'Recovered private note\n'},
    ]);
    final content = await pin.encrypt(body, password);
    final plaintextMedia = Uint8List.fromList([1, 2, 3, 4]);
    final media = await pin.encryptBytesWithPassword(plaintextMedia, password);
    final source = await original.source('protected-image.png', media);
    await original.note(
      locked: true,
      attachments: [
        {
          'id': 'image',
          'type': 'image',
          'data': {
            'src': source,
            'size': media.length,
            'index': 0,
            'aspectRatio': '1:1',
            'lastModified': '',
          },
        },
      ],
    );
    await original.db.update('note', {'content': content}, where: 'id = 1');
    await original.db.insert('label', {
      'id': 1,
      'sync_id': 'label-id',
      'name': 'Work',
    });
    await original.db.insert('note_sort_context', {
      'context_key': 'main:grid',
      'sort_mode': 'custom',
      'revision': 'initial',
      'updated_at': '2026-01-01T00:00:00Z',
    });
    await original.db.insert('note_sort_position', {
      'context_key': 'main:grid',
      'note_sync_id': 'note-id',
      'position': 0,
    });
    await original.db.insert('note', {
      ...(await original.db.query('note')).single,
      'id': 2,
      'sync_id': 'deleted-id',
    });
    await sync(original);
    await original.db.delete('note', where: 'id = 2');
    await sync(original);
    final sourceVersion = await SyncMutationJournal.current(
      original.db,
      SyncEntityKind.note,
      'note-id',
    );
    final deletion = await SyncMutationJournal.current(
      original.db,
      SyncEntityKind.note,
      'deleted-id',
    );
    final oldAdapter = original.session.connections.adapters.single;
    final fileCount = provider.files.length;
    expect(await original.store.cursor('dropbox:1'), isNotNull);
    // Simulate completed logout cleanup, including media/cache.
    await original.dispose();
    expect(await File(source).exists(), isFalse);
    expect(original.db.isOpen, isFalse);
    await expectLater(oldAdapter.changes(null), throwsStateError);

    final restored = await _Device.create(
      createConnections: (cipher, current) =>
          connect('after-login', cipher, current),
    );
    addTearDown(restored.dispose);
    expect(await restored.db.query('note'), isEmpty);
    expect(await restored.store.cursor('dropbox:1'), isNull);
    await sync(restored);
    final note = (await restored.db.query('note')).single;
    expect(note['sync_id'], 'note-id');
    expect(note['locked'], 1);
    expect(note['content'], content);
    expect(await pin.decrypt(note['content'] as String, password), body);
    expect(jsonDecode(note['reminder'] as String)['revision'], 7);
    final path =
        jsonDecode(note['attachments'] as String)[0]['data']['src'] as String;
    expect(p.isWithin(restored.root.path, path), isTrue);
    expect(await File(path).readAsBytes(), media);
    expect(
      await pin.decryptBytesWithPassword(
        await File(path).readAsBytes(),
        password,
      ),
      plaintextMedia,
    );
    expect((await restored.db.query('label')).single['name'], 'Work');
    expect(
      (await restored.db.query('note_sort_position')).single['note_sync_id'],
      'note-id',
    );
    expect(
      (await SyncMutationJournal.current(
        restored.db,
        SyncEntityKind.note,
        'note-id',
      ))?.revisionId,
      sourceVersion?.revisionId,
    );
    expect(
      (await SyncMutationJournal.current(
        restored.db,
        SyncEntityKind.note,
        'deleted-id',
      ))?.revisionId,
      deletion?.revisionId,
    );
    expect(
      (await SyncMutationJournal.current(
        restored.db,
        SyncEntityKind.note,
        'deleted-id',
      ))?.deleted,
      isTrue,
    );
    expect(
      restored.session.connections.connections['google_drive']!.enabled,
      isFalse,
    );
    expect(restored.session.connections.adapters.map((a) => a.connectionId), [
      'dropbox:1',
    ]);
    expect(
      provider.files.length,
      fileCount,
    ); // Restoration does not create new revisions.
    expect(authorizedDevices.toSet(), {'before-logout', 'after-login'});

    final wrongKey = await _Device.create(
      masterKey: Uint8List.fromList(List.filled(32, 1)),
      createConnections: (cipher, current) =>
          connect('wrong-key', cipher, current),
    );
    addTearDown(wrongKey.dispose);
    await wrongKey.session.connections.waitForMetadata();
    expect(wrongKey.session.connections.needsKeyRecovery('dropbox'), isTrue);
    expect(wrongKey.session.connections.adapters, isEmpty);
    expect(authorizedDevices.toSet(), {'before-logout', 'after-login'});
  });

  test('ordering deletion crosses an external provider, Firebase and another provider without restamping', () async {
    await a.db.insert('note_sort_context', {
      'context_key': 'main:grid',
      'sort_mode': 'custom',
      'revision': 'initial',
      'updated_at': '2026-01-01T00:00:00Z',
    });
    final drive = _Remote('drive');
    await a.engine.sync(drive);
    await b.engine.sync(drive);
    await a.db.delete(
      'note_sort_context',
      where: 'context_key = ?',
      whereArgs: ['main:grid'],
    );
    await a.engine.sync(drive);
    final deletion = drive.revisions.lastWhere(
      (r) => r.entityId == 'main:grid',
    );
    expect(deletion.deleted, isTrue);
    await b.engine.sync(drive);
    final firestore = OfflineFirestore();
    final sort = NoteSortService();
    final previousDb = AppState.get('db');
    final fresh = await _Device.create();
    try {
      AppState.db = b.db;
      await sort.init();
      NoteSortService.cloudRepositoryOverride =
          FirestoreNoteSortCloudRepository(
            firestore: firestore,
            userId: 'test-user',
            schemaVersion: NoteSortService.cloudSchemaVersion,
          );
      NoteSortService.canReceiveCloudOverride = true;
      NoteSortService.canPushCloudOverride = true;
      await sort.flushCloudForTesting();
      final payload =
          firestore.documents['users/test-user/note_order_contexts/main:grid']!;
      final firebaseVersion = NoteSortCloudManifest.version(payload);
      expect(firebaseVersion.revisionId, deletion.revisionId);
      expect(firebaseVersion.modifiedAtMicros, deletion.modifiedAtMicros);
      expect(firebaseVersion.deleted, isTrue);
      await sort.dispose();
      NoteSortService.canReceiveCloudOverride = null;
      NoteSortService.canPushCloudOverride = null;
      AppState.db = fresh.db;
      await sort.init();
      NoteSortService.canReceiveCloudOverride = true;
      NoteSortService.canPushCloudOverride = true;
      expect(await sort.receiveRemoteContextForTesting('main:grid'), 'deleted');
      final dropbox = _Remote('dropbox');
      await fresh.engine.sync(dropbox);
      final forwarded = dropbox.revisions.singleWhere(
        (r) => r.entityId == 'main:grid',
      );
      expect(forwarded.sameContent(deletion), isTrue);
    } finally {
      await sort.dispose();
      NoteSortService.cloudRepositoryOverride = null;
      NoteSortService.canReceiveCloudOverride = null;
      NoteSortService.canPushCloudOverride = null;
      AppState.set('db', previousDb);
      await fresh.dispose();
    }
  });

  test(
    'Firebase-only media becomes self-contained and forwards without Firebase',
    () async {
      final firebase = _FirebaseSources();
      final sourceDevice = await _Device.create(firebase: firebase);
      addTearDown(sourceDevice.dispose);
      const url = 'gs://test-bucket/users/synthetic-user/notes/n/source.json';
      final strokes = Uint8List.fromList(
        utf8.encode('{"strokes":[],"bgColor":42}'),
      );
      firebase.sources[url] = await FileEncryption.encryptBytes(
        strokes,
        Uint8List(32),
      );
      await sourceDevice.note(
        attachments: [
          {
            'id': 'sketch-id',
            'type': 'sketch',
            'data': {
              'strokesFilePath': url,
              'strokesContentHash': sha256.convert(strokes).toString(),
            },
          },
        ],
      );
      final drive = _Remote('drive');
      await sourceDevice.engine.sync(drive);
      expect(sourceDevice.content.captureFailures, isEmpty);
      final revision = drive.revisions.single;
      final payload = utf8.decode(
        await sourceDevice.objects.decrypt(revision.payloadObjectId!),
      );
      expect(payload, isNot(contains('gs://')));
      expect(payload, isNot(contains('test-bucket')));
      firebase.sources.clear();
      await a.engine.sync(drive);
      final attachment = (jsonDecode(
        (await a.db.query('note')).single['attachments'] as String,
      ) as List).single;
      expect(
        await File(attachment['data']['strokesFilePath']).readAsBytes(),
        strokes,
      );
      final dropbox = _Remote('dropbox');
      await a.engine.sync(dropbox);
      expect(dropbox.revisions.single.revisionId, revision.revisionId);
      await b.engine.sync(dropbox);
      expect((await b.db.query('note')).single['sync_id'], 'note-id');
    },
  );

  test('missing mapped media publishes a complete note that restores without Firebase', () async {
    final firebase = _FirebaseSources();
    final sourceDevice = await _Device.create(firebase: firebase);
    addTearDown(sourceDevice.dispose);
    final bytes = Uint8List.fromList([69, 78, 67, 80, 1, 2, 3]);
    final local = await sourceDevice.source('missing.png', bytes);
    await File(local).delete();
    const url = 'gs://test-bucket/users/synthetic-user/notes/n/source.png';
    firebase.sources[url] = await FileEncryption.encryptBytes(
      bytes,
      Uint8List(32),
    );
    await sourceDevice.note(
      locked: true,
      attachments: [
        {
          'id': 'image-id',
          'type': 'image',
          'data': {
            'src': local,
            'size': 7,
            'index': 0,
            'aspectRatio': '1:1',
            'lastModified': '',
          },
        },
      ],
    );
    await sourceDevice.db.insert('file_sync_track', {
      'note_id': 1,
      'local_path': local,
      'remote_path': url,
      'content_hash': FileSyncTrack.computeHash(bytes),
    });
    final remote = _Remote('drive');
    await sourceDevice.engine.sync(remote);
    expect(sourceDevice.content.captureFailures, isEmpty);
    expect(remote.revisions, hasLength(1));
    firebase.sources.clear();
    await a.engine.sync(remote);
    final incoming = jsonDecode(
      (await a.db.query('note')).single['attachments'] as String,
    );
    expect(await File(incoming[0]['data']['src']).readAsBytes(), bytes);
    expect(await File(local).exists(), isFalse);
  });

  test('overwritten Firebase sketch cannot be published under an older source hash', () async {
    final firebase = _FirebaseSources();
    final sourceDevice = await _Device.create(firebase: firebase);
    addTearDown(sourceDevice.dispose);
    const url = 'gs://test-bucket/users/synthetic-user/notes/n/source.json';
    final expected = Uint8List.fromList(utf8.encode('{"strokes":[]}'));
    firebase.sources[url] = Uint8List.fromList(
      utf8.encode('{"strokes":["changed"]}'),
    );
    await sourceDevice.note(
      attachments: [
        {
          'type': 'sketch',
          'data': {
            'strokesFilePath': url,
            'strokesContentHash': sha256.convert(expected).toString(),
          },
        },
      ],
    );
    final remote = _Remote('drive');
    await sourceDevice.engine.sync(remote);
    expect(remote.revisions, isEmpty);
    expect(sourceDevice.content.captureFailures, isNotEmpty);
    firebase.sources[url] = expected;
    await sourceDevice.engine.sync(remote);
    expect(remote.revisions, hasLength(1));
    expect(sourceDevice.content.captureFailures, isEmpty);
  });

  test('notes, opaque PIN media, labels, reminders and order sync and forward without restamping', () async {
    final image = await a.source('photo.png', [1, 2, 3]);
    final audio = await a.source('recording.m4a', [4, 5]);
    final sketch = await a.source(
      'drawing.json',
      utf8.encode('PIN-protected-sketch-source'),
    );
    await a.db.insert('label', {
      'id': 2,
      'sync_id': 'label-id',
      'name': 'Work',
    });
    await a.note(
      attachments: [
        {
          'id': 'image-id',
          'type': 'image',
          'data': {
            'src': image,
            'size': 3,
            'index': 0,
            'aspectRatio': '1:1',
            'lastModified': 'source-time',
          },
        },
        {
          'id': 'audio-id',
          'type': 'audio',
          'data': {'src': audio, 'length': 5, 'title': 'Recording'},
        },
        {
          'id': 'sketch-id',
          'type': 'sketch',
          'data': {
            'strokesFilePath': sketch,
            'backgroundImage': image,
            'previewImage': '/must-not-read-preview.png',
            'aspectRatio': 1.0,
          },
        },
      ],
      locked: true,
    );
    await a.db.transaction((txn) async {
      await txn.insert('note_sort_context', {
        'context_key': 'main:grid',
        'sort_mode': 'custom',
        'revision': 'local-order',
        'updated_at': '2026-01-01T00:00:00Z',
        'dirty': 1,
      });
      await txn.insert('note_sort_position', {
        'context_key': 'main:grid',
        'note_sync_id': 'note-id',
        'position': 0,
      });
    });
    final drive = _Remote('drive');
    final dropbox = _Remote('dropbox');
    await a.engine.sync(drive);
    expect(a.content.captureFailures, isEmpty);
    final original = drive.revisions
        .where((r) => r.kind == SyncEntityKind.note)
        .single;
    expect(
      original.blobIds.length,
      3,
    ); // Shared background is encrypted only once.
    final payload = jsonDecode(
      utf8.decode(await a.objects.decrypt(original.payloadObjectId!)),
    );
    expect(jsonEncode(payload), isNot(contains(a.root.path)));
    expect(jsonEncode(payload), isNot(contains('must-not-read-preview')));
    await b.engine.sync(drive);
    final row = (await b.db.query('note')).single;
    final created = b.appliedChanges
        .where((change) => change.revision.kind == SyncEntityKind.note)
        .single;
    expect(created.event, 'created');
    expect(created.localId, row['id'].toString());
    expect(created.row!['title'], 'Note');
    expect(row['title'], 'Note');
    expect(row['content'], 'PIN-ciphertext');
    expect(row['locked'], 1);
    expect(row['plain_text'], '');
    expect(jsonDecode(row['reminder'] as String)['revision'], 7);
    expect((await b.db.query('label')).single['name'], 'Work');
    expect(
      (await b.db.query('note_sort_position')).single['note_sync_id'],
      'note-id',
    );
    final attachments = jsonDecode(row['attachments'] as String) as List;
    expect(await File(attachments[0]['data']['src']).readAsBytes(), [1, 2, 3]);
    expect(await File(attachments[1]['data']['src']).readAsBytes(), [4, 5]);
    expect(
      await File(attachments[2]['data']['strokesFilePath']).readAsString(),
      'PIN-protected-sketch-source',
    );
    expect(attachments[2]['data']['previewImage'], isNull);
    await b.engine.sync(dropbox);
    final forwarded = dropbox.revisions
        .where((r) => r.kind == SyncEntityKind.note)
        .single;
    expect(forwarded.encode(), original.encode());
    expect(await SyncMutationJournal.pending(b.db, b.store.scope), isEmpty);

    await a.db.delete('note', where: "sync_id = 'note-id'");
    await a.engine.sync(drive);
    await b.engine.sync(drive);
    await b.engine.sync(dropbox);
    expect(await b.db.query('note'), isEmpty);
    final tombstone = dropbox.revisions.lastWhere(
      (r) => r.kind == SyncEntityKind.note,
    );
    expect(tombstone.deleted, true);
    expect(tombstone.payloadObjectId, isNull);
    expect((await b.db.query('sync_track')).single['action'], 'delete');
    final removed = b.appliedChanges.lastWhere(
      (change) => change.revision.kind == SyncEntityKind.note,
    );
    expect(removed.event, 'deleted');
    expect(removed.row!['title'], 'Note');
  });

  test('edit committed while remote objects download wins without losing its outgoing work', () async {
    await a.note();
    final remote = _Remote('drive');
    await a.engine.sync(remote);
    await b.engine.sync(remote);
    await a.db.update('note', {
      'title': 'Remote edit',
    }, where: "sync_id = 'note-id'");
    await a.engine.sync(remote);
    final incoming = remote.revisions.last;
    remote.beforeRead = () async {
      remote.beforeRead = null;
      // Give the fixture a deterministic clock ahead of the incoming revision.
      await b.db.update(SyncMutationJournal.table, {
        'modified_at_micros': incoming.modifiedAtMicros + 1000,
      }, where: "entity_id = 'note-id'");
      await b.db.update('note', {
        'title': 'Local concurrent edit',
      }, where: "sync_id = 'note-id'");
    };
    await b.engine.sync(remote);
    expect((await b.db.query('note')).single['title'], 'Local concurrent edit');
    expect(
      (await b.store.current(
        b.db,
        SyncEntityKind.note,
        'note-id',
      ))!.modifiedAtMicros,
      greaterThan(incoming.modifiedAtMicros),
    );
    await b.engine.sync(remote);
    expect(await b.store.inbox('drive'), isEmpty);
    await a.engine.sync(remote);
    expect((await a.db.query('note')).single['title'], 'Local concurrent edit');
  });

  group('concurrent edits', () {
    var clock = DateTime.utc(2026, 3, 1);
    String stamp() =>
        (clock = clock.add(const Duration(minutes: 1))).toIso8601String();
    Future<void> edit(_Device device, List<String> lines) {
      clock = clock.add(const Duration(minutes: 1));
      return device.db.update('note', {
        'content': jsonEncode([
          {'insert': '${lines.join('\n')}\n'},
        ]),
        'updated_at': clock.toIso8601String(),
      }, where: "sync_id = 'note-id'");
    }

    Future<String> body(_Device device) async {
      final row = (await device.db.query(
        'note',
        where: "sync_id = 'note-id'",
      )).single;
      final ops = jsonDecode(row['content'] as String) as List;
      return ops.map((op) => (op as Map)['insert']).join();
    }

    Future<_Remote> shared() async {
      await a.note();
      final remote = _Remote('drive');
      await a.engine.sync(remote);
      await b.engine.sync(remote);
      await edit(a, ['Intro', 'Middle', 'End']);
      await a.engine.sync(remote);
      await b.engine.sync(remote);
      expect(await body(b), 'Intro\nMiddle\nEnd\n');
      return remote;
    }

    test(
      'concurrent metadata and image additions survive on both replicas',
      () async {
        final remote = await shared();
        final first = await a.source('first.png', [1, 2, 3]);
        final second = await b.source('second.png', [4, 5, 6]);
        Map<String, Object?> image(String id, String source) => {
          'id': id,
          'type': 'image',
          'data': {
            'src': source,
            'aspectRatio': '1:1',
            'lastModified': id,
            'size': 3,
            'index': 0,
          },
        };
        await a.db.update('note', {
          'color': '4294901760',
          'pinned': 1,
          'attachments': jsonEncode([image('first', first)]),
        });
        await b.db.update('note', {
          'labels': 'Work,Travel',
          'attachments': jsonEncode([image('second', second)]),
        });
        await a.engine.sync(remote);
        await b.engine.sync(remote);
        await a.engine.sync(remote);
        for (final device in [a, b]) {
          final row = (await device.db.query('note')).single;
          expect(row['color'], '4294901760');
          expect(row['pinned'], 1);
          expect(row['labels'], 'Work,Travel');
          final images = jsonDecode(row['attachments'] as String) as List;
          expect(images, hasLength(2));
          for (final image in images) {
            expect(
              await File(image['data']['src'] as String).readAsBytes(),
              image['id'] == 'first' ? [1, 2, 3] : [4, 5, 6],
            );
          }
        }
        final published = remote.publishCalls;
        await b.engine.sync(remote);
        await a.engine.sync(remote);
        expect(remote.publishCalls, published);
      },
    );

    for (final scenario in ['different cells', 'same cell', 'new row']) {
      test(
        'table conflicts converge without repeated uploads: $scenario',
        () async {
          final remote = await shared();
          String tableBody(Map<String, String> cells, {int rows = 3}) =>
              jsonEncode([
                {
                  'insert': {
                    NoteTableData.type: {
                      'id': 'shared-table',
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
          await a.db.update('note', {
            'content': tableBody({}),
            'updated_at': stamp(),
          });
          await a.engine.sync(remote);
          await b.engine.sync(remote);
          await a.db.update('note', {
            'content': tableBody({
              '0:0': 'A edit',
            }, rows: scenario == 'new row' ? 4 : 3),
            'updated_at': stamp(),
          });
          await b.db.update('note', {
            'content': tableBody({
              scenario == 'same cell' ? '0:0' : '2:1': 'B edit',
            }),
            'updated_at': stamp(),
          });
          await a.engine.sync(remote);
          await b.engine.sync(remote);
          await a.engine.sync(remote);
          final expected = (await a.db.query('note')).single['content'];
          expect(expected, allOf(contains('A edit'), contains('B edit')));
          final ops = jsonDecode(expected as String) as List;
          final tables = [
            for (final op in ops)
              if (op['insert'] is Map) op['insert'][NoteTableData.type],
          ];
          expect(tables, hasLength(scenario == 'new row' ? 2 : 1));
          if (scenario == 'same cell') {
            expect(
              (tables.single['cells']['0:0'] as List)
                  .map((op) => op['insert'])
                  .join(),
              'A edit\nB edit\n',
            );
          }
          final published = remote.publishCalls;
          for (var pass = 0; pass < 3; pass++) {
            for (final device in [a, b]) {
              await device.engine.sync(remote);
              expect(
                (await device.db.query('note')).single['content'],
                expected,
              );
              expect(await device.store.pending('drive'), isEmpty);
            }
          }
          expect(remote.publishCalls, published);
        },
      );
    }

    test(
      'a stale device merges its edit into revisions it had not seen',
      () async {
        final remote = await shared();
        await edit(a, ['Intro from A', 'Middle', 'End']);
        await a.engine.sync(remote);
        await edit(b, ['Intro', 'Middle', 'End from B']);
        await b.engine.sync(remote);
        expect(await body(b), 'Intro from A\nMiddle\nEnd from B\n');
        await a.engine.sync(remote);
        expect(await body(a), 'Intro from A\nMiddle\nEnd from B\n');
        await b.engine.sync(remote);
        expect(await body(b), 'Intro from A\nMiddle\nEnd from B\n');
        expect(await b.store.pending('drive'), isEmpty);
        expect(await a.store.pending('drive'), isEmpty);
      },
    );

    test(
      'upgraded provider acknowledgements protect the first concurrent edit',
      () async {
        final remote = await shared();
        for (final device in [a, b]) {
          await device.db.delete(NoteSyncBase.table);
          await upgradeReplicaTables(device.db, 15, 16);
          expect(await NoteSyncBase.read(device.db, 'note-id'), isNotNull);
        }
        await edit(a, ['A after upgrade', 'Middle', 'End']);
        await edit(b, ['Intro', 'Middle', 'B after upgrade']);
        await a.engine.sync(remote);
        await b.engine.sync(remote);
        await a.engine.sync(remote);
        for (final device in [a, b]) {
          expect(
            await body(device),
            'A after upgrade\nMiddle\nB after upgrade\n',
          );
        }
      },
    );

    test(
      'the same paragraph edited on both devices keeps both versions',
      () async {
        final remote = await shared();
        await edit(a, ['Intro', 'Middle by A', 'End']);
        await a.engine.sync(remote);
        await edit(b, ['Intro', 'Middle by B', 'End']);
        await b.engine.sync(remote);
        await a.engine.sync(remote);
        for (final device in [a, b]) {
          expect(await body(device), 'Intro\nMiddle by A\nMiddle by B\nEnd\n');
        }
      },
    );

    test(
      'edits published at the same time are merged by the older side',
      () async {
        final remote = await shared();
        await edit(a, ['Intro from A', 'Middle', 'End']);
        await a.engine.sync(remote);
        final fromA = remote.revisions.removeLast();
        await edit(b, ['Intro', 'Middle', 'End from B']);
        await b.engine.sync(remote);
        final fromB = remote.revisions.last;
        expect(fromA.parentRevisionId, fromB.parentRevisionId);
        remote.revisions.add(fromA);
        await b.engine.sync(remote);
        expect(await body(b), 'Intro\nMiddle\nEnd from B\n');
        await a.engine.sync(remote);
        expect(await body(a), 'Intro from A\nMiddle\nEnd from B\n');
        await b.engine.sync(remote);
        expect(await body(b), 'Intro from A\nMiddle\nEnd from B\n');
      },
    );

    test(
      'a newer remote edit applied without local changes is not a conflict',
      () async {
        final remote = await shared();
        final published = remote.revisions.length;
        await edit(a, ['Intro', 'Middle', 'End', 'More']);
        await a.engine.sync(remote);
        await b.engine.sync(remote);
        expect(await body(b), 'Intro\nMiddle\nEnd\nMore\n');
        expect(remote.revisions, hasLength(published + 1));
        expect(
          remote.revisions.last.parentRevisionId,
          remote.revisions[published - 1].revisionId,
        );
      },
    );

    for (final localTrashed in [false, true]) {
      test(
        'concurrent trash and edit converge: local trash $localTrashed',
        () async {
          final remote = await shared();
          final deleting = localTrashed ? b : a;
          final editing = localTrashed ? a : b;
          await edit(editing, ['Intro', 'Edited', 'End']);
          await deleting.db.update('note', {
            'trashed': 1,
            'read_only': 1,
            'pinned': 0,
            'archived': 0,
          }, where: "sync_id = 'note-id'");
          await a.engine.sync(remote);
          await b.engine.sync(remote);
          await a.engine.sync(remote);
          final published = remote.publishCalls;
          for (var pass = 0; pass < 3; pass++) {
            for (final device in [a, b]) {
              await device.engine.sync(remote);
              expect(await body(device), 'Intro\nEdited\nEnd\n');
              expect((await device.db.query('note')).single['trashed'], 0);
              expect((await device.db.query('note')).single['read_only'], 0);
              expect(await device.store.pending('drive'), isEmpty);
            }
          }
          expect(remote.publishCalls, published);
        },
      );
    }

    test('a local edit survives a newer concurrent remote deletion', () async {
      final remote = await shared();
      await edit(b, ['Intro', 'Middle', 'End', 'Kept by B']);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await a.db.delete('note', where: "sync_id = 'note-id'");
      await a.engine.sync(remote);
      await b.engine.sync(remote);
      expect(await body(b), 'Intro\nMiddle\nEnd\nKept by B\n');
      await a.engine.sync(remote);
      expect(await body(a), 'Intro\nMiddle\nEnd\nKept by B\n');
    });

    test('a remote edit survives a concurrent local deletion', () async {
      final remote = await shared();
      await edit(a, ['Intro', 'Middle', 'End', 'Added by A']);
      await a.engine.sync(remote);
      await b.db.delete('note', where: "sync_id = 'note-id'");
      await b.engine.sync(remote);
      expect(await body(b), 'Intro\nMiddle\nEnd\nAdded by A\n');
    });
  });

  test('missing media cannot publish partial notes and retries preserve the journal revision', () async {
    final missing = p.join(a.root.path, 'missing.png');
    await a.note(
      attachments: [
        {
          'type': 'image',
          'data': {
            'src': missing,
            'size': 2,
            'index': 0,
            'aspectRatio': '1:1',
            'lastModified': '',
          },
        },
      ],
    );
    final version = (await SyncMutationJournal.current(
      a.db,
      SyncEntityKind.note,
      'note-id',
    ))!;
    final remote = _Remote('drive');
    await a.engine.sync(remote);
    expect(remote.revisions, isEmpty);
    expect(a.content.captureFailures, isNotEmpty);
    expect(a.content.notesRequiringUnlock, 0);
    await File(missing).writeAsBytes([3, 4]);
    await a.engine.sync(remote);
    expect(remote.revisions.single.revisionId, version.revisionId);
    expect(a.content.captureFailures, isEmpty);
  });

  for (final operation in ['source read', 'cache write']) {
    test(
      'local $operation failure reaches the scheduler and retains the revision',
      () async {
        final files = _FailingLocalFiles();
        final device = await _Device.create(files: files);
        addTearDown(device.dispose);
        final source = await device.source('source.png', [1, 2, 3]);
        await device.note(
          attachments: [
            {
              'type': 'image',
              'data': {
                'src': source,
                'size': 3,
                'index': 0,
                'aspectRatio': '1:1',
                'lastModified': '',
              },
            },
          ],
        );
        final healthy =
            Map<String, Object?>.from((await device.db.query('note')).single)
              ..['id'] = 2
              ..['sync_id'] = 'zz-healthy'
              ..['attachments'] = '[]';
        await device.db.insert('note', healthy);
        files.failingRead = operation == 'source read' ? source : null;
        files.failWrites = operation == 'cache write';
        final remote = _Remote('drive');
        final scheduler = device.session.scheduler;
        scheduler.setAutomatic(false);
        scheduler.setAdapters([remote]);
        scheduler.setForeground(true);
        await scheduler.syncNow();
        expect(
          scheduler.progress['drive']!.failure,
          operation == 'source read'
              ? SyncProviderFailureKind.sourceRead
              : SyncProviderFailureKind.localStorage,
        );
        expect(scheduler.progress['drive']!.lastSuccess, isNull);
        expect(
          remote.revisions.map((r) => r.entityId),
          operation == 'source read' ? ['zz-healthy'] : isEmpty,
        );
        expect(
          await device.session.status.hasPendingUpload('drive'),
          operation != 'source read',
        );
        expect(
          await SyncMutationJournal.current(
            device.db,
            SyncEntityKind.note,
            'note-id',
          ),
          isNotNull,
        );
        files.failingRead = null;
        files.failWrites = false;
        await scheduler.syncNow();
        expect(scheduler.progress['drive']!.failure, isNull);
        expect(
          remote.revisions.map((r) => r.entityId),
          unorderedEquals(['note-id', 'zz-healthy']),
        );
      },
    );
  }

  test(
    'pending provider metadata is paged and uses current local identities',
    () async {
      for (var i = 0; i < 105; i++) {
        final id = 'queued-${i.toString().padLeft(3, '0')}';
        await a.db.insert('replica_entities', {
          'scope': a.store.scope,
          'kind': 'note',
          'entity_id': id,
          'revision_id': 'captured-$i',
          'revision': 'must not decode payload',
        });
        if (i < 104) {
          await a.db.insert(SyncMutationJournal.table, {
            'kind': 'note',
            'entity_id': id,
            'local_id': id,
            'revision_id': 'newer-$i',
            'modified_at_micros': i,
            'deleted': 0,
          });
        }
      }
      final first = await a.store.pendingLocalVersions('drive');
      expect(first, hasLength(100));
      expect(first.first.localRevisionId, 'newer-0');
      final second = await a.store.pendingLocalVersions(
        'drive',
        after: (first.last.kind, first.last.entityId),
      );
      expect(second, hasLength(5));
      expect(second.first.localRevisionId, 'newer-100');
      expect(second.last.localRevisionId, isNull);
      await a.db.insert('replica_acknowledgements', {
        'scope': a.store.scope,
        'connection_id': 'drive',
        'kind': 'note',
        'entity_id': 'queued-000',
        'revision_id': 'captured-0',
        'revision': '',
      });
      expect(
        (await a.store.pendingLocalVersions('drive')).first.entityId,
        'queued-001',
      );
      expect(
        (await a.store.pendingLocalVersions('dropbox')).first.entityId,
        'queued-000',
      );
      expect(
        await SyncReplicaStore(
          a.db,
          scope: 'other',
        ).pendingLocalVersions('drive'),
        isEmpty,
      );
    },
  );

  test(
    'blocked revision does not hide a newer edit from runnable work',
    () async {
      await a.note();
      await a.content.captureLocalChanges();
      await a.db.update('note', {
        'title': 'Changed attachment',
        'attachments': jsonEncode([
          {
            'type': 'image',
            'data': {
              'src': '/missing.png',
              'size': 0,
              'index': 0,
              'aspectRatio': '1:1',
              'lastModified': '',
            },
          },
        ]),
      });
      final remote = _Remote('drive');
      await a.engine.sync(remote);
      expect(await a.content.pendingUploadState('drive'), (
        pending: true,
        runnable: false,
      ));
      final issues = await a.content.affectedNotes();
      expect(issues.single.syncId, 'note-id');
      expect(issues.single.title, 'Changed attachment');
      expect((await a.content.openAffectedNote('note-id'))!.syncId, 'note-id');
      await a.db.update('note', {'attachments': '[]', 'title': 'Fixed'});
      expect(await a.content.affectedNotes(), isEmpty);
      expect(await a.content.pendingUploadState('drive'), (
        pending: true,
        runnable: true,
      ));
      await a.engine.sync(remote);
      expect(await a.content.pendingUploadState('drive'), (
        pending: false,
        runnable: false,
      ));
    },
  );

  test('download cache failure keeps inbox and retries without a network diagnosis', () async {
    await a.note();
    final remote = _Remote('drive');
    await a.engine.sync(remote);
    final files = _FailingLocalFiles()..failWrites = true;
    final device = await _Device.create(files: files);
    addTearDown(device.dispose);
    final scheduler = device.session.scheduler;
    scheduler.setAutomatic(false);
    scheduler.setAdapters([remote]);
    scheduler.setForeground(true);
    await scheduler.waitForIdle();
    expect(
      scheduler.progress['drive']!.failure,
      SyncProviderFailureKind.localStorage,
    );
    expect(scheduler.progress['drive']!.lastSuccess, isNull);
    expect(await device.db.query('note'), isEmpty);
    expect(await device.db.query('replica_inbox'), isNotEmpty);
    files.failWrites = false;
    await scheduler.syncNow();
    expect(scheduler.progress['drive']!.failure, isNull);
    expect((await device.db.query('note')).single['sync_id'], 'note-id');
  });

  test('quiescent cache cleanup retains entity, inbox and provider acknowledgement objects', () async {
    final ids = <String>[];
    for (var i = 0; i < 4; i++) {
      ids.add(await a.objects.encrypt(Uint8List.fromList([i])));
    }
    for (var i = 0; i < 3; i++) {
      final table = [
        'replica_entities',
        'replica_inbox',
        'replica_acknowledgements',
      ][i];
      final revision = SyncRevision(
        kind: SyncEntityKind.note,
        entityId: 'note-$i',
        revisionId: 'revision-$i',
        modifiedAtMicros: 1,
        deleted: false,
        payloadObjectId: ids[i],
      );
      await a.db.insert(table, {
        'scope': a.store.scope,
        'kind': 'note',
        'entity_id': revision.entityId,
        'revision_id': revision.revisionId,
        'revision': revision.encode(),
        if (i > 0) 'connection_id': 'drive',
      });
    }
    expect(await a.objects.pruneUnreferenced(), 1);
    for (final id in ids.take(3)) {
      expect(await a.objects.read(id), isNotNull);
    }
    expect(await a.objects.read(ids.last), isNull);
    final webStyle = SyncObjectCache(
      database: a.db,
      files: const _ChildNameFileSystem(),
      root: p.join(a.root.path, 'external_sync'),
      scope: a.store.scope,
      cipher: a.cipher,
    );
    final extra = await a.objects.encrypt(Uint8List.fromList([9]));
    expect(await webStyle.pruneUnreferenced(), 1);
    expect(await a.objects.read(extra), isNull);
    expect(
      await a.db.query(
        'replica_object_sources',
        where: 'object_id = ?',
        whereArgs: [ids.last],
      ),
      isEmpty,
    );
  });

  test(
    'persistent media fingerprints reuse ciphertext across cache instances',
    () async {
      final bytes = Uint8List.fromList([8, 9]);
      final id = await a.objects.encrypt(bytes);
      final reopened = SyncObjectCache(
        database: a.db,
        files: const IoFileSystem(),
        root: p.join(a.root.path, 'external_sync'),
        scope: a.store.scope,
        cipher: a.cipher,
      );
      expect(await reopened.encrypt(bytes), id);
      expect(await reopened.decrypt(id), bytes);
      await reopened.write(id, (await a.objects.read(id))!);
      await expectLater(
        reopened.write(id, Uint8List.fromList([0])),
        throwsFormatException,
      );
    },
  );

  test(
    'cold native small-object reads reject large files before buffering',
    () async {
      final small = Uint8List.fromList([1, 2, 3]);
      final large = Uint8List(1024 * 1024 + 1);
      final smallId = sha256.convert(small).toString();
      final largeId = sha256.convert(large).toString();
      await a.objects.write(smallId, small);
      await a.objects.write(largeId, large);
      final files = _CountingReadFileSystem();
      final cold = SyncObjectCache(
        database: a.db,
        files: files,
        root: a.objects.root,
        scope: a.objects.scope,
        cipher: a.cipher,
      );
      expect(await cold.readSmall(largeId, maxBytes: 1024 * 1024), null);
      expect(files.reads, 0);
      expect(await cold.readSmall(smallId, maxBytes: 1024 * 1024), small);
      expect(files.reads, 1);
      expect(await cold.readSmall('f' * 64, maxBytes: 1024 * 1024), null);
      expect(files.reads, 1);
    },
  );

  test('existence probe never bypasses cache integrity verification', () async {
    final id = await a.objects.encrypt(Uint8List.fromList([42]));
    final file = File(
      p.join(a.objects.root, a.cipher.libraryId, 'objects', id),
    );
    await file.writeAsBytes([0]);
    expect(await a.objects.contains(id), isTrue);
    expect(await a.objects.read(id), isNull);
    expect(await a.objects.contains(id), isFalse);
  });

  test('legacy inline sketches become portable source files without uploading previews', () async {
    await a.note(
      attachments: [
        {
          'type': 'sketch',
          'data': {
            'strokes': <String>[],
            'bgColor': 0xFF123456,
            'pagePattern': 'blank',
            'aspectRatio': 1.5,
            'previewImage': '/derived-preview.png',
          },
        },
      ],
    );
    final remote = _Remote('drive');
    await a.engine.sync(remote);
    expect(a.content.captureFailures, isEmpty);
    await b.engine.sync(remote);
    final attachments = jsonDecode(
      (await b.db.query('note')).single['attachments'] as String,
    );
    final data = attachments[0]['data'];
    final source = jsonDecode(
      await File(data['strokesFilePath']).readAsString(),
    );
    expect(source['bgColor'], 0xFF123456);
    expect(source['strokes'], isEmpty);
    expect(data['previewImage'], isNull);
  });

  test('locked device-key sketch stays pending until PIN migration replaces the source', () async {
    final file = await a.source('protected.json', [69, 78, 67, 80, 1, 2, 3]);
    final sketch = <String, dynamic>{
      'strokesFilePath': file,
      'encrypted_metadata': 'device-key-only-ciphertext',
    };
    await a.note(
      locked: true,
      attachments: [
        {'id': 'sketch-id', 'type': 'sketch', 'data': sketch},
      ],
    );
    final remote = _Remote('drive');
    await a.engine.sync(remote);
    expect(remote.revisions, isEmpty);
    expect(a.content.captureFailures, isNotEmpty);
    expect(a.content.notesRequiringUnlock, 1);
    final issues = await a.content.affectedNotes();
    expect(issues.single.locked, isTrue);
    expect(issues.single.title, isEmpty);
    // The existing unlock migration verifies the sources before replacing the
    // stored metadata with a PIN-protected file. Sync must retry that change.
    sketch.remove('encrypted_metadata');
    await a.db.update('note', {
      'attachments': jsonEncode([
        {'id': 'sketch-id', 'type': 'sketch', 'data': sketch},
      ]),
    }, where: 'id = 1');
    await a.engine.sync(remote);
    expect(a.content.captureFailures, isEmpty);
    expect(a.content.notesRequiringUnlock, 0);
    await b.engine.sync(remote);
    final incoming = jsonDecode(
      (await b.db.query('note')).single['attachments'] as String,
    )[0]['data'];
    expect(incoming, isNot(contains('encrypted_metadata')));
    expect(await File(incoming['strokesFilePath']).readAsBytes(), [
      69,
      78,
      67,
      80,
      1,
      2,
      3,
    ]);
  });

  test(
    'legacy PIN sketch retains its opaque strokes and drawing defaults',
    () async {
      final ciphertext = await pin.encrypt(jsonEncode([]), '2468');
      await a.note(
        locked: true,
        attachments: [
          {
            'id': 'sketch-id',
            'type': 'sketch',
            'data': {
              'encryptedStrokes': ciphertext,
              'bgColor': 0xFF123456,
              'pagePattern': 'grid',
            },
          },
        ],
      );
      final remote = _Remote('drive');
      await a.engine.sync(remote);
      await b.engine.sync(remote);
      final incoming = jsonDecode(
        (await b.db.query('note')).single['attachments'] as String,
      )[0]['data'];
      expect(incoming['encryptedStrokes'], ciphertext);
      expect(incoming['bgColor'], 0xFF123456);
      expect(incoming['pagePattern'], 'grid');
      // Loading and saving the note must retain defaults used by the oldest
      // ciphertext shape, whose decrypted body contains strokes only.
      final sketch = SketchData.fromJson(
        SketchData.fromJson(incoming).toJson(),
      );
      final drawing = await LegacyEncryptedSketchDecoder.decode(
        ciphertext: sketch.encryptedStrokes!,
        password: '2468',
        fallbackBackgroundColor: sketch.backgroundColor,
        fallbackPagePattern: sketch.pagePattern,
      );
      expect(drawing.backgroundColor.toARGB32(), 0xFF123456);
      expect(drawing.pagePattern, PagePattern.grid);
      expect(drawing.strokes, isEmpty);
    },
  );

  test('authenticated payloads cannot inject filesystem paths as attachment references', () async {
    await b.note();
    final payload = {
      'version': 1,
      'kind': 'note',
      'entityId': 'note-id',
      'data': {
        'title': 'Injected',
        'labels': '',
        'color': '',
        'locked': 0,
        'pinned': 0,
        'trashed': 0,
        'archived': 0,
        'read_only': 0,
        'completed': 0,
        'content': '',
        'attachments': [
          {
            'type': 'image',
            'data': {
              'src': '/arbitrary/path.png',
              'size': 1,
              'index': 0,
              'aspectRatio': '1:1',
              'lastModified': '',
            },
          },
        ],
      },
    };
    final id = await b.objects.encrypt(
      Uint8List.fromList(utf8.encode(jsonEncode(payload))),
    );
    final revision = SyncRevision(
      kind: SyncEntityKind.note,
      entityId: 'note-id',
      revisionId: 'bad-path',
      modifiedAtMicros: DateTime.now().microsecondsSinceEpoch,
      deleted: false,
      payloadObjectId: id,
    );
    await expectLater(b.content.prepare(revision), throwsFormatException);
    expect((await b.db.query('note')).single['title'], 'Note');
  });

  test('independent encryption of one source revision converges without upload loops', () async {
    final photoA = await a.source('photo.png', [1, 2, 3]);
    final photoB = await b.source('download.bin', [1, 2, 3]);
    Map<String, dynamic> photo(String path, String thumbnail) => {
      'id': 'photo-id',
      'type': 'image',
      'data': {
        'src': path,
        'size': 3,
        'index': 0,
        'aspectRatio': '1:1',
        'lastModified': '',
        'blurredThumbnail': thumbnail,
      },
    };
    await a.note(attachments: [photo(photoA, 'generated-a')]);
    await b.note(attachments: [photo(photoB, 'generated-b')]);
    final source = (await SyncMutationJournal.pending(
      a.db,
      a.store.scope,
    )).single;
    await b.db.transaction(
      (txn) => SyncMutationJournal.received(txn, source, '1'),
    );
    final drive = _Remote('drive');
    final dropbox = _Remote('dropbox');
    await a.engine.sync(drive);
    await b.engine.sync(dropbox);
    final first = drive.revisions.single;
    final second = dropbox.revisions.single;
    expect(first.payloadObjectId, isNot(second.payloadObjectId));
    expect(first.blobIds, isNot(second.blobIds));
    expect(first.contentFingerprint, second.contentFingerprint);
    expect(first.sameContent(second), isTrue);
    await a.engine.sync(dropbox);
    await b.engine.sync(drive);
    expect(await a.store.pending('dropbox'), isEmpty);
    expect(await b.store.pending('drive'), isEmpty);
    expect(drive.revisions.length, 1);
    expect(dropbox.revisions.length, 1);

    // Reusing an edit identity with a different body is still corruption.
    final changed = SyncRevision(
      kind: first.kind,
      entityId: first.entityId,
      revisionId: first.revisionId,
      modifiedAtMicros: first.modifiedAtMicros,
      deleted: false,
      payloadObjectId: first.payloadObjectId,
      blobIds: first.blobIds,
      contentFingerprint: '0' * 64,
    );
    await expectLater(
      a.db.transaction((txn) => a.store.accept(txn, changed)),
      throwsFormatException,
    );
  });

  for (final downloadOnlyFirst in [false, true]) {
    test(
      'a second device joining a filled provider does not re-upload bootstrapped notes${downloadOnlyFirst ? ' after a download-only restore' : ''}',
      () async {
        final photoA = await a.source('photo.png', [1, 2, 3]);
        final photoB = await b.source('download.bin', [1, 2, 3]);
        Map<String, dynamic> photo(String path, String thumbnail) => {
          'id': 'photo-id',
          'type': 'image',
          'data': {
            'src': path,
            'size': 3,
            'index': 0,
            'aspectRatio': '1:1',
            'lastModified': '',
            'blurredThumbnail': thumbnail,
          },
        };
        await a.note(attachments: [photo(photoA, 'generated-a')]);
        await b.note(attachments: [photo(photoB, 'generated-b')]);
        // Each device bootstraps its existing notes with its own random identity.
        for (final (device, id) in [
          (a, '00000000-0000-4000-8000-000000000000'),
          (b, 'ffffffff-ffff-4fff-bfff-ffffffffffff'),
        ]) {
          await device.db.delete(SyncMutationJournal.table);
          await SyncMutationJournal.install(device.db);
          await device.db.update(SyncMutationJournal.table, {
            'revision_id': id,
          });
        }
        final first = (await SyncMutationJournal.pending(
          a.db,
          a.store.scope,
        )).single;
        final second = (await SyncMutationJournal.pending(
          b.db,
          b.store.scope,
        )).single;
        expect(second.modifiedAtMicros, first.modifiedAtMicros);
        expect(second.compareTo(first), greaterThan(0));

        final drive = _Remote('drive');
        await a.engine.sync(drive);
        expect(drive.publishCalls, 1);
        if (downloadOnlyFirst) {
          await b.engine.sync(drive, downloadOnly: true);
          expect(drive.publishCalls, 1);
        }
        await b.engine.sync(drive);
        expect(drive.publishCalls, 1);
        expect(drive.revisions.single.revisionId, first.revisionId);
        expect(await b.store.pending('drive'), isEmpty);
        expect(
          (await SyncMutationJournal.current(
            b.db,
            SyncEntityKind.note,
            'note-id',
          ))!.revisionId,
          first.revisionId,
        );
        expect((await b.db.query('note')).single['id'], 1);
        await b.engine.sync(drive);
        await a.engine.sync(drive);
        expect(drive.publishCalls, 1);
        expect(await a.store.pending('drive'), isEmpty);
      },
    );
  }

  test('authenticated payload cannot claim another body fingerprint', () async {
    await a.note();
    final remote = _Remote('drive');
    await a.engine.sync(remote);
    final original = remote.revisions.single;
    final payload = jsonDecode(
      utf8.decode(await a.objects.decrypt(original.payloadObjectId!)),
    );
    payload['data']['title'] = 'Different content';
    final id = await a.objects.encrypt(
      Uint8List.fromList(utf8.encode(jsonEncode(payload))),
    );
    final altered = SyncRevision(
      kind: original.kind,
      entityId: original.entityId,
      revisionId: original.revisionId,
      modifiedAtMicros: original.modifiedAtMicros,
      deleted: false,
      payloadObjectId: id,
      contentFingerprint: original.contentFingerprint,
    );
    await expectLater(a.content.prepare(altered), throwsFormatException);
    expect((await a.db.query('note')).single['title'], 'Note');
  });

  test('newer live revisions can revive a tombstone and replace the pending Firebase deletion', () async {
    await a.note();
    final remote = _Remote('drive');
    await a.engine.sync(remote);
    await b.engine.sync(remote);
    await a.db.delete('note');
    await a.engine.sync(remote);
    await b.engine.sync(remote);
    await a.note();
    await a.engine.sync(remote);
    await b.engine.sync(remote);
    expect((await b.db.query('note')).single['title'], 'Note');
    expect((await b.db.query('sync_track')).single['action'], 'upload');
  });

  test(
    'retiring the library drains a pending download before database cleanup',
    () async {
      await a.note();
      final remote = _Remote('drive');
      await a.engine.sync(remote);
      final started = Completer<void>(), release = Completer<void>();
      remote.beforeRead = () async {
        started.complete();
        await release.future;
      };
      final syncing = b.engine.sync(remote);
      final rejected = expectLater(
        syncing,
        throwsA(isA<SyncReplicaCancelled>()),
      );
      await started.future;
      var closed = false;
      final closing = b.session.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      await expectLater(
        b.content.read(remote.revisions.single.payloadObjectId!),
        throwsA(isA<SyncReplicaCancelled>()),
      );
      release.complete();
      await rejected;
      await closing;
      expect(closed, isTrue);
      expect(await b.db.query('note'), isEmpty);
      expect(await b.db.query('replica_attachment_cache'), isEmpty);
      expect(await b.db.query('replica_entities'), isEmpty);
    },
  );

  for (final blocked in [false, true]) {
    test(
      'manual sync drains 1005 notes with blocked media: $blocked',
      () async {
        await a.db.transaction((txn) async {
          for (var i = 0; i < 1005; i++) {
            await txn.insert('note', {
              'id': i + 1,
              'sync_id': 'bulk-$i',
              'title': 'Note $i',
              'content': '',
              'attachments': blocked && i == 0
                  ? jsonEncode([
                      {
                        'type': 'image',
                        'data': {'src': '/missing-photo.png'},
                      },
                    ])
                  : '[]',
              'created_at': '2026-01-01T00:00:00Z',
              'updated_at': '2026-01-01T00:00:00Z',
            });
          }
        });
        final remote = _Remote('drive');
        final scheduler = a.session.scheduler;
        scheduler.setAutomatic(false);
        scheduler.setAdapters([remote]);
        scheduler.setForeground(true);
        await scheduler.syncNow();
        expect(remote.revisions, hasLength(blocked ? 1004 : 1005));
        expect(scheduler.progress['drive']!.pendingLocalChanges, blocked);
        expect(scheduler.progress['drive']!.blockedEntities, blocked ? 1 : 0);
        expect(
          scheduler.progress['drive']!.lastSuccess,
          blocked ? isNull : isNotNull,
        );
        expect(await a.session.status.hasPendingUpload('drive'), isFalse);
        final published = remote.revisions.length;
        a.session.persistedChanged();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await scheduler.syncNow();
        expect(
          remote.revisions.length,
          published,
          reason: 'unchanged notes are not republished',
        );
        scheduler.setForeground(false);
      },
    );
  }

  test(
    'remote journal notifications do not mark a clean replica dirty',
    () async {
      await a.note();
      final remote = _Remote('drive');
      await a.engine.sync(remote);
      final scheduler = b.session.scheduler;
      scheduler.setAutomatic(false);
      scheduler.setAdapters([remote]);
      scheduler.setForeground(true);
      await scheduler.syncNow();
      b.session.persistedChanged();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(scheduler.progress['drive']!.pendingLocalChanges, false);
      await b.db.update('note', {'title': 'Actual local change'});
      b.session.persistedChanged();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(scheduler.progress['drive']!.pendingLocalChanges, true);
      scheduler.setForeground(false);
    },
  );

  test('late capture failure cannot block a newer incoming note', () async {
    final firebase = _FirebaseSources();
    final device = await _Device.create(firebase: firebase);
    addTearDown(device.dispose);
    final started = Completer<void>();
    final release = Completer<void>();
    firebase.beforeDownload = () async {
      started.complete();
      await release.future;
    };
    await device.note(
      attachments: [
        {
          'type': 'audio',
          'data': {
            'src': 'gs://test-bucket/users/synthetic-user/notes/n/missing.mp3',
            'length': 1,
          },
        },
      ],
    );
    final capturing = device.content.captureLocalChanges();
    await started.future;
    await a.note();
    final previous = (await SyncMutationJournal.current(
      device.db,
      SyncEntityKind.note,
      'note-id',
    ))!;
    await a.db.update(SyncMutationJournal.table, {
      'modified_at_micros': previous.modifiedAtMicros + 1000,
    });
    final remote = _Remote('drive');
    await a.engine.sync(remote);
    final revision = remote.revisions.single;
    for (final entry in remote.objects.entries) {
      await device.content.cache(entry.key, entry.value);
    }
    // A second provider can finish applying a download while a new capture
    // retries this device's old, unavailable source.
    final prepared = await device.content.prepare(revision);
    await device.db.transaction((txn) async {
      await device.store.accept(txn, revision);
      await prepared.apply(txn);
    });
    await prepared.didCommit?.call();
    release.complete();
    await capturing;
    expect(device.content.captureFailures, isEmpty);
    await device.content.captureLocalChanges();
    expect(device.content.captureFailures, isEmpty);
    expect((await device.db.query('note')).single['attachments'], '[]');
  });

  test('a newer incoming note clears a failed capture for the replaced local source', () async {
    await b.note(
      attachments: [
        {
          'type': 'image',
          'data': {
            'src': p.join(b.root.path, 'missing.png'),
            'size': 2,
            'index': 0,
            'aspectRatio': '1:1',
            'lastModified': '',
          },
        },
      ],
    );
    final remote = _Remote('drive');
    await b.engine.sync(remote);
    expect(b.content.captureFailures, isNotEmpty);
    final local = (await SyncMutationJournal.current(
      b.db,
      SyncEntityKind.note,
      'note-id',
    ))!;
    await a.note();
    await a.db.update(SyncMutationJournal.table, {
      'modified_at_micros': local.modifiedAtMicros + 1000,
    }, where: "entity_id = 'note-id'");
    await a.engine.sync(remote);
    await b.engine.sync(remote);
    expect(b.content.captureFailures, isEmpty);
    expect((await b.db.query('note')).single['attachments'], '[]');
  });
}

class _FirebaseSources extends AttachmentStorageRepository {
  final sources = <String, Uint8List>{};
  Future<void> Function()? beforeDownload;
  @override
  StorageObjectLocator parse(String source) => StorageObjectLocator.parse(
    source,
    configuredBucket: 'test-bucket',
    emulatorMode: false,
  );
  @override
  Future<Uint8List?> download(String source) async {
    await beforeDownload?.call();
    return sources[source];
  }
}

class _Device {
  _Device(
    this.db,
    this.root,
    this.cipher,
    this.store,
    this.objects,
    this.content,
    this.engine,
    this.session,
    this.appliedChanges,
  );
  final Database db;
  final Directory root;
  final SyncCipher cipher;
  final SyncReplicaStore store;
  final SyncObjectCache objects;
  final LibraryReplicaContent content;
  final SyncReplicaEngine engine;
  final LibrarySyncSession session;
  final List<SyncAppliedChange> appliedChanges;
  static Future<_Device> create({
    FileSystem files = const IoFileSystem(),
    AttachmentStorageRepository? firebase,
    Uint8List? masterKey,
    StorageConnectionController Function(SyncCipher, bool Function())?
    createConnections,
  }) async {
    final root = await Directory.systemTemp.createTemp(
      'betterkeep-replica-test-',
    );
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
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
    final key = masterKey ?? Uint8List(32);
    final cipher = await SyncCipher.create('synthetic-user', key);
    final changes = <SyncAppliedChange>[];
    final session = LibrarySyncSession(
      uid: 'synthetic-user',
      database: db,
      files: files,
      documentRoot: root.path,
      cacheRoot: p.join(root.path, 'cache'),
      cipher: cipher,
      foreground: false,
      createAttachmentReader: firebase == null
          ? null
          : (readLocal, current) => FirebaseAttachmentReader(
              uid: 'synthetic-user',
              database: db,
              storage: firebase,
              readLocal: readLocal,
              readKey: () => key,
              isCurrent: current,
            ).read,
      onApplied: (change) async {
        changes.add(change);
      },
      isCurrent: () => true,
      createConnections: (current) =>
          createConnections?.call(cipher, current) ??
          StorageConnectionController(
            cipher: cipher,
            deviceId: 'synthetic-device',
            isCurrent: current,
            call: (_, _) async => throw StateError('No real broker in tests'),
            readConnection: (_) async => null,
            metadata: const Stream.empty(),
            launchAuthorization: (_) async => false,
          ),
    );
    return _Device(
      db,
      root,
      cipher,
      session.engine.store,
      session.objects,
      session.content,
      session.engine,
      session,
      changes,
    );
  }

  Future<String> source(String name, List<int> bytes) async {
    final path = p.join(root.path, name);
    await File(path).writeAsBytes(bytes);
    return path;
  }

  Future<void> note({
    List<Map<String, dynamic>> attachments = const [],
    bool locked = false,
  }) => db.insert('note', {
    'id': 1,
    'sync_id': 'note-id',
    'title': 'Note',
    'labels': 'Work',
    'locked': locked ? 1 : 0,
    'content': locked ? 'PIN-ciphertext' : '[{"insert":"Note body\\n"}]',
    'reminder': jsonEncode({
      'dateTime': '2030-01-02T03:04:05Z',
      'recurrenceAnchor': '2030-01-02T03:04:05Z',
      'repeat': 'Once',
      'isAllDay': false,
      'type': 'notification',
      'revision': 7,
    }),
    'created_at': '2026-01-01T00:00:00Z',
    'updated_at': '2026-01-01T00:00:00Z',
    'attachments': jsonEncode(attachments),
  });
  Future<void> dispose() async {
    await session.close();
    await db.close();
    await root.delete(recursive: true);
  }
}

class _Remote implements SyncProviderAdapter {
  _Remote(this.connectionId);
  @override
  final String connectionId;
  final objects = <String, Uint8List>{};
  final revisions = <SyncRevision>[];
  int publishCalls = 0;
  int objectWrites = 0;
  Future<void> Function()? beforeRead;
  @override
  Future<SyncChangePage> changes(
    String? cursor, {
    void Function(int count)? onCheckedNotes,
  }) async => SyncChangePage(
    revisions: revisions.skip(int.parse(cursor ?? '0')).toList(),
    cursor: '${revisions.length}',
    hasMore: false,
  );
  @override
  Future<Uint8List> readObject(String id) async {
    await beforeRead?.call();
    return objects[id]!;
  }

  @override
  Future<void> putObject(String id, Uint8List bytes) async {
    objectWrites++;
    objects[id] = Uint8List.fromList(bytes);
  }

  @override
  Future<void> publish(SyncRevision revision) async {
    publishCalls++;
    if (!revisions.any(
      (r) =>
          r.kind == revision.kind &&
          r.entityId == revision.entityId &&
          r.revisionId == revision.revisionId,
    )) {
      revisions.add(revision);
    }
  }
}

class _ChildNameFileSystem extends IoFileSystem {
  const _ChildNameFileSystem();
  @override
  Future<List<String>> list([String directory = '/']) async =>
      (await super.list(directory)).map(p.basename).toList();
}

class _CountingReadFileSystem extends IoFileSystem {
  int reads = 0;
  @override
  Future<Uint8List> readBytes(String path) {
    reads++;
    return super.readBytes(path);
  }
}

class _FailingLocalFiles extends IoFileSystem {
  String? failingRead;
  bool failWrites = false;
  @override
  Future<Uint8List> readBytes(String path) {
    if (path == failingRead) {
      throw const FileSystemException('synthetic read failure');
    }
    return super.readBytes(path);
  }

  @override
  Future<void> writeBytes(String path, Uint8List data, {bool append = false}) {
    if (failWrites) throw const FileSystemException('synthetic disk full');
    return super.writeBytes(path, data, append: append);
  }
}
