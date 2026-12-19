import 'dart:async';
import 'dart:io';

import 'package:better_keep/models/file_sync_track.dart';
import 'package:better_keep/models/note.dart';
import 'package:better_keep/services/attachment_storage_repository.dart';
import 'package:better_keep/services/cloud_operation.dart';
import 'package:better_keep/services/cloud_session_recovery.dart';
import 'package:better_keep/services/e2ee/e2ee_service.dart';
import 'package:better_keep/services/firebase_backend.dart';
import 'package:better_keep/services/note_sync_service.dart';
import 'package:better_keep/services/storage_object_locator.dart';
import 'package:better_keep/state.dart';
import 'package:better_keep/utils/encryption.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/offline_firebase.dart';
import 'support/sealed_attachment.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  late Database database;
  late Directory directory;
  late File original;
  late FileSyncTrack track;
  late _Storage storage;
  const remote = 'gs://offline-test.invalid/notes/attachment.bin';
  final originalBytes = Uint8List.fromList([1, 2, 3]);
  final replacementBytes = Uint8List.fromList([4, 5, 6]);
  final note = Note(id: 101);

  setUp(() async {
    OfflineFirebase().configure();
    directory = await Directory.systemTemp.createTemp('offline-attachment-');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => directory.path,
    );
    SharedPreferences.setMockInitialValues({});
    await AppState.init(prefs: await SharedPreferences.getInstance());
    database = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    AppState.db = database;
    await FileSyncTrack.createTable(database);
    original = File('${directory.path}/downloaded.bin');
    await original.writeAsBytes(originalBytes);
    track = FileSyncTrack(
      noteId: 101,
      localPath: original.path,
      remotePath: remote,
      contentHash: FileSyncTrack.computeHash(originalBytes),
    );
    await track.save();
    storage = _Storage();
    NoteSyncService.attachmentStorageOverride = storage;
  });
  tearDown(() async {
    NoteSyncService.attachmentStorageOverride = null;
    NoteSyncService().forgetReadableLocalFilesForTesting();
    E2EEService.instance.deviceManager.setCachedUMKForTesting(null);
    E2EEService.instance.status.value = E2EEStatus.notInitialized;
    await database.close();
    // AppLogger can still be writing its log file here.
    for (var attempt = 0; ; attempt++) {
      try {
        await directory.delete(recursive: true);
        break;
      } on FileSystemException {
        if (attempt == 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    FirebaseBackend.resetForTesting();
  });

  Future<FileDownloadResult> replace() =>
      NoteSyncService().downloadFileForTesting(
        remote,
        note,
        expectedContentHash: FileSyncTrack.computeHash(replacementBytes),
      );

  test(
    'failed replacement preserves downloaded bytes and the old tracking row',
    () async {
      storage.downloadResponse = () =>
          Future.error(TimeoutException('offline'));
      await expectLater(replace(), throwsA(isA<TimeoutException>()));
      expect(await original.readAsBytes(), originalBytes);
      final retained = await FileSyncTrack.getByRemotePath(remote);
      expect(retained?.id, track.id);
      expect(retained?.localPath, original.path);
      expect(retained?.contentHash, track.contentHash);
    },
  );

  test(
    'uncommitted replacement retains its mapping and removes staged bytes',
    () async {
      storage.downloadResponse = () async => replacementBytes;
      final result = await replace();
      expect(result.isSuccess, isTrue);
      expect(await File(result.localPath!).exists(), isFalse);
      expect(await original.readAsBytes(), originalBytes);
      final replacement = await FileSyncTrack.getByRemotePath(remote);
      expect(replacement?.id, track.id);
      expect(replacement?.localPath, original.path);
      expect(await FileSyncTrack.get(noteId: 101), hasLength(1));
    },
  );

  test(
    'late download from a superseded session cannot replace the mapping',
    () async {
      var current = true;
      final response = Completer<Uint8List?>();
      final started = Completer<void>();
      storage.downloadResponse = () {
        started.complete();
        return response.future;
      };
      final operation = runCloudOperation(() => current, replace);
      await started.future;
      current = false;
      response.complete(replacementBytes);
      await expectLater(operation, throwsA(isA<CloudOperationCancelled>()));
      expect(
        (await FileSyncTrack.getByRemotePath(remote))?.localPath,
        original.path,
      );
      expect(await original.readAsBytes(), originalBytes);
    },
  );

  test(
    'a verified file without a known header is not downloaded again',
    () async {
      final bytes = Uint8List.fromList(List.generate(64, (i) => 0xF0 - i));
      expect(
        classifyAttachmentCiphertext(bytes),
        AttachmentCiphertextKind.e2ee,
        reason: 'the header alone says nothing here',
      );
      await original.writeAsBytes(bytes);
      track.contentHash = FileSyncTrack.computeHash(bytes);
      await track.save();
      var downloads = 0;
      storage.downloadResponse = () async {
        downloads++;
        return bytes;
      };
      final result = await NoteSyncService().downloadFileForTesting(
        remote,
        note,
        expectedContentHash: FileSyncTrack.computeHash(bytes),
      );
      expect(result.localPath, original.path);
      expect(downloads, 0);
    },
  );

  group('encrypted bytes whose nonce resembles a file', () {
    final key = Uint8List.fromList(List.filled(32, 7));
    setUp(() {
      E2EEService.instance.deviceManager.setCachedUMKForTesting(key);
      E2EEService.instance.status.value = E2EEStatus.ready;
    });

    for (final MapEntry(key: name, value: prefix)
        in fileLikeNoncePrefixes.entries) {
      test('are decrypted ($name)', () async {
        final sealed = await sealAttachment(
          replacementBytes,
          key: key,
          noncePrefix: prefix,
        );
        storage.downloadResponse = () async => sealed;
        expect((await replace()).isSuccess, isTrue);
        final asCiphertext = await NoteSyncService().downloadFileForTesting(
          remote,
          note,
          expectedContentHash: FileSyncTrack.computeHash(sealed),
        );
        expect(asCiphertext.code, 'attachment-hash-mismatch');
      });
    }

    for (final name in ['JSON array', 'JSON object', 'MP3']) {
      test('are not accepted with the wrong key ($name)', () async {
        final sealed = await sealAttachment(
          replacementBytes,
          key: List.filled(32, 8),
          noncePrefix: fileLikeNoncePrefixes[name]!,
        );
        storage.downloadResponse = () async => sealed;
        final result = await NoteSyncService().downloadFileForTesting(
          'gs://offline-test.invalid/notes/new.bin',
          note,
        );
        expect(result.code, 'attachment-decryption-failed');
      });

      test('saved by an earlier version are replaced ($name)', () async {
        final sealed = await sealAttachment(
          replacementBytes,
          key: key,
          noncePrefix: fileLikeNoncePrefixes[name]!,
        );
        await original.writeAsBytes(sealed);
        storage.downloadResponse = () async => sealed;
        final result = await NoteSyncService().downloadFileForTesting(
          remote,
          note,
        );
        expect(result.isSuccess, isTrue);
        expect(result.localPath, isNot(original.path));
      });
    }

    test(
      'a file proven readable is not decrypted again under its key',
      () async {
        final service = NoteSyncService();
        storage.downloadResponse = () => fail('must not download');
        final first = await service.downloadFileForTesting(remote, note);
        expect(first.localPath, original.path);

        // Nothing writes ciphertext over an existing download. If it did, the
        // proof for this key would still stand, which shows it is reused.
        final sealed = await sealAttachment(
          replacementBytes,
          key: key,
          noncePrefix: fileLikeNoncePrefixes['JPEG']!,
        );
        await original.writeAsBytes(sealed);
        final second = await service.downloadFileForTesting(remote, note);
        expect(second.localPath, original.path);

        // Proof made under another key does not carry over.
        final other = Uint8List.fromList(List.filled(32, 9));
        E2EEService.instance.deviceManager.setCachedUMKForTesting(other);
        final foreign = await service.downloadFileForTesting(remote, note);
        expect(foreign.localPath, original.path);
        E2EEService.instance.deviceManager.setCachedUMKForTesting(key);
        storage.downloadResponse = () async => sealed;
        final repaired = await service.downloadFileForTesting(remote, note);
        expect(repaired.isSuccess, isTrue);
        expect(repaired.localPath, isNot(original.path));
      },
    );

    for (final name in ['JPEG', 'PNG', 'PIN header']) {
      test('saved undecrypted are proven and replaced ($name)', () async {
        final sealed = await sealAttachment(
          replacementBytes,
          key: key,
          noncePrefix: fileLikeNoncePrefixes[name]!,
        );
        await original.writeAsBytes(sealed);
        storage.downloadResponse = () async => sealed;
        for (final force in [false, true]) {
          final result = await NoteSyncService().downloadFileForTesting(
            remote,
            note,
            force: force,
          );
          expect(result.isSuccess, isTrue);
          expect(result.localPath, isNot(original.path));
        }
      });

      test('of another key are kept and never downloaded ($name)', () async {
        final foreign = await sealAttachment(
          replacementBytes,
          key: List.filled(32, 8),
          noncePrefix: fileLikeNoncePrefixes[name]!,
        );
        await original.writeAsBytes(foreign);
        storage.downloadResponse = () => fail('must not download');
        final result = await NoteSyncService().downloadFileForTesting(
          remote,
          note,
        );
        expect(result.localPath, original.path);
        expect(await original.readAsBytes(), foreign);
      });

      test('never replace a readable file unless proven ($name)', () async {
        final foreign = await sealAttachment(
          replacementBytes,
          key: List.filled(32, 8),
          noncePrefix: fileLikeNoncePrefixes[name]!,
        );
        storage.downloadResponse = () async => foreign;
        final repair = await NoteSyncService().downloadFileForTesting(
          remote,
          note,
          force: true,
        );
        expect(repair.code, 'attachment-format-ambiguous');
        expect(await original.readAsBytes(), originalBytes);

        // An unknown format looks encrypted, so a note update downloads again.
        final unknown = Uint8List.fromList(List.filled(64, 0xF1));
        await original.writeAsBytes(unknown);
        final update = await NoteSyncService().downloadFileForTesting(
          remote,
          note,
        );
        expect(update.localPath, original.path);
        expect(await original.readAsBytes(), unknown);
      });
    }

    test(
      'a genuine PIN file or image is not mistaken for ciphertext',
      () async {
        storage.downloadResponse = () => fail('must not download');
        final pin = await encryptBytesWithPassword(
          Uint8List.fromList(List.filled(64, 3)),
          '1234',
        );
        for (final genuine in [
          pin,
          Uint8List.fromList([0xFF, 0xD8, 0xFF, ...List.filled(64, 1)]),
        ]) {
          await original.writeAsBytes(genuine);
          final result = await NoteSyncService().downloadFileForTesting(
            remote,
            note,
          );
          expect(result.localPath, original.path);
        }
      },
    );

    test('legacy content still repairs a file with nothing to lose', () async {
      final legacy = Uint8List.fromList([
        0xFF,
        0xD8,
        0xFF,
        ...List.filled(60, 1),
      ]);
      storage.downloadResponse = () async => legacy;
      Future<FileDownloadResult> repair() =>
          NoteSyncService().downloadFileForTesting(remote, note, force: true);
      await original.writeAsBytes([]);
      expect((await repair()).isSuccess, isTrue);
      await original.delete();
      expect((await repair()).isSuccess, isTrue);
      // A damaged copy is replaced when the recorded hash vouches for it.
      await original.writeAsBytes(originalBytes);
      track.contentHash = FileSyncTrack.computeHash(legacy);
      await track.save();
      expect((await repair()).isSuccess, isTrue);
    });

    test('legacy plaintext still downloads with or without a key', () async {
      final legacy = Uint8List.fromList([
        0x89,
        0x50,
        0x4E,
        0x47,
        ...List.filled(60, 1),
      ]);
      storage.downloadResponse = () async => legacy;
      Future<FileDownloadResult> download() =>
          NoteSyncService().downloadFileForTesting(
            'gs://offline-test.invalid/notes/legacy.png',
            note,
            expectedContentHash: FileSyncTrack.computeHash(legacy),
          );
      expect((await download()).isSuccess, isTrue);
      E2EEService.instance.deviceManager.setCachedUMKForTesting(null);
      expect((await download()).isSuccess, isTrue);
    });
  });
}

class _Storage extends AttachmentStorageRepository {
  Future<Uint8List?> Function()? downloadResponse;
  @override
  StorageObjectLocator parse(String locator) => StorageObjectLocator.parse(
    locator,
    configuredBucket: 'offline-test.invalid',
    emulatorMode: false,
  );
  @override
  Future<Uint8List?> download(String locator) => downloadResponse!();
}
