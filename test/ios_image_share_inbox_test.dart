import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_sync_track.dart';
import 'package:better_keep/services/ios_image_share_inbox.dart';
import 'package:better_keep/services/cloud_session_recovery.dart';
import 'package:better_keep/services/file_system.dart';
import 'package:better_keep/services/intent_handler_service.dart';
import 'package:better_keep/services/shared_image_note_service.dart';
import 'package:better_keep/l10n/app_localization_config.dart';
import 'package:better_keep/state.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  late Database db;
  late _Importer importer;
  late List<Map<String, dynamic>> pending;
  final completed = <String>[];
  var failAcknowledgement = false;
  final attempts = <String, int>{};
  final failures = <Object>[];
  const id = 'C1D3C7DB-9F89-4EBD-BFC7-32FDE2A00B00';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppState.init(prefs: await SharedPreferences.getInstance());
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await Note.createTable(db);
    await NoteSyncTrack.createTable(db);
    AppState.db = db;
    importer = _Importer();
    completed.clear();
    attempts.clear();
    failures.clear();
    failAcknowledgement = false;
    pending = [
      {
        'id': id,
        'paths': ['/inbox/one.png', '/inbox/two.png'],
      },
    ];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(IosImageShareInbox.channel, (call) async {
          if (call.method == 'pending') {
            return pending
                .where((batch) => (attempts[batch['id']] ?? 0) < 3)
                .toList();
          }
          if (call.method == 'failed') {
            final id = call.arguments as String;
            return attempts[id] = (attempts[id] ?? 0) + 1;
          }
          if (failAcknowledgement) throw PlatformException(code: 'disk_error');
          completed.add(call.arguments as String);
          pending = pending
              .where((batch) => batch['id'] != call.arguments)
              .toList();
          return null;
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(IosImageShareInbox.channel, null);
    await db.close();
  });

  test('imports an ordered batch and acknowledges only after saving', () async {
    final busy = <bool>[];
    final inbox = IosImageShareInbox(
      importer,
      onImportFailed: failures.add,
      onBusy: busy.add,
    );
    expect(await inbox.importPending(), 1);
    expect(importer.paths, ['/inbox/one.png', '/inbox/two.png']);
    expect((await Note.findBySyncId(id))?.syncId, id);
    expect(completed, [id]);
    expect(await inbox.importPending(), 0);
    expect(importer.calls, 1);
    expect(busy, [
      true,
      false,
    ], reason: 'Empty resume checks must not flash a loading overlay');
  });

  test('an acknowledgement retry does not create another note', () async {
    final opened = <Note>[];
    final inbox = IosImageShareInbox(
      importer,
      onImportFailed: failures.add,
      onImported: opened.add,
    );
    failAcknowledgement = true;
    expect(await inbox.importPending(), 1);
    expect(attempts, isEmpty);
    expect(failures, isEmpty);
    failAcknowledgement = false;
    expect(await inbox.importPending(), 0);
    expect(importer.calls, 1);
    expect(completed, [id]);
    expect(await db.query('note'), hasLength(1));
    expect(opened, hasLength(1));
    expect(opened.single.syncId, id);
  });

  test('a backlog opens only the newest successfully imported note', () async {
    const nextId = 'C1D3C7DB-9F89-4EBD-BFC7-32FDE2A00B01';
    pending.add({
      'id': nextId,
      'paths': ['/inbox/last.png'],
    });
    final opened = <Note>[];
    final inbox = IosImageShareInbox(importer, onImported: opened.add);
    expect(await inbox.importPending(), 2);
    expect(opened.map((note) => note.syncId), [nextId]);
    expect(await inbox.importPending(), 0);
    expect(opened, hasLength(1));
  });

  test('failed imports remain available to retry', () async {
    importer.fail = true;
    final busy = <bool>[];
    final inbox = IosImageShareInbox(
      importer,
      onImportFailed: failures.add,
      onBusy: busy.add,
    );
    expect(await inbox.importPending(), 0);
    expect(failures, hasLength(1));
    expect(completed, isEmpty);
    expect(pending, hasLength(1));
    expect(await db.query('note'), isEmpty);
    expect(busy, [true, false], reason: 'Import failure must dismiss progress');
    importer.fail = false;
    expect(await inbox.importPending(), 1);
    expect(completed, [id]);
  });

  test('three permanent failures quarantine a batch and notify only on its first failure', () async {
    importer.fail = true;
    for (var i = 0; i < 5; i++) {
      // New instances simulate relaunches; retry counts survive them natively.
      await IosImageShareInbox(
        importer,
        onImportFailed: failures.add,
      ).importPending();
    }
    expect(importer.calls, 3);
    expect(attempts[id], 3);
    expect(failures, hasLength(1));
    expect(completed, isEmpty);
  });

  for (final error in <Object>[
    const SharedImageImportException(
      '/inbox/one.png',
      FileSystemException('Locked'),
    ),
    const CloudOperationCancelled(),
    PlatformException(code: 'temporarily_unavailable'),
    StateError('Failed to save shared image note'),
  ]) {
    test(
      'transient ${error.runtimeType} remains retryable after three failures',
      () async {
        importer.fail = true;
        importer.failure = error;
        final inbox = IosImageShareInbox(
          importer,
          onImportFailed: failures.add,
        );
        for (var attempt = 0; attempt < 4; attempt++) {
          expect(await inbox.importPending(), 0);
        }
        expect(attempts, isEmpty);
        expect(failures, hasLength(1));
        expect(pending, hasLength(1));
        expect(completed, isEmpty);
        importer.fail = false;
        expect(await inbox.importPending(), 1);
        expect(completed, [id]);
      },
    );
  }

  test('a failed batch does not block later valid shares', () async {
    const nextId = 'C1D3C7DB-9F89-4EBD-BFC7-32FDE2A00B01';
    importer.failIds.add(id);
    pending.add({
      'id': nextId,
      'paths': ['/inbox/valid.png'],
    });
    expect(
      await IosImageShareInbox(
        importer,
        onImportFailed: failures.add,
      ).importPending(),
      1,
    );
    expect(completed, [nextId]);
    expect(pending.single['id'], id);
    expect(await Note.findBySyncId(nextId), isNotNull);
  });

  group('library ownership', () {
    const nextId = 'C1D3C7DB-9F89-4EBD-BFC7-32FDE2A00B01';
    const libraryA = '11111111-1111-4111-8111-111111111111';
    const libraryB = '22222222-2222-4222-8222-222222222222';
    const ownerA = 'live/$libraryA live/a';
    late _Store store;
    late SharedPreferences prefs;
    late List<Note> opened;
    late IntentHandlerService handler;
    String? signedIn;

    Future<void> library(String generation, String? uid) async {
      await prefs.setString('account_files.live.active', generation);
      await prefs.setString('account_files.live.active.backup', generation);
      uid == null
          ? await prefs.remove('user_uid')
          : await prefs.setString('user_uid', uid);
      signedIn = uid;
    }

    setUp(() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      prefs = await SharedPreferences.getInstance();
      initializeAccountFileStorage(prefs);
      store = _Store()..install();
      opened = [];
      await library(libraryA, 'a');
      handler = IntentHandlerService(
        sharingIntent: _NoIntent(),
        imageNotes: importer,
        openImageNote: opened.add,
        signedInUid: () => signedIn,
      );
    });
    tearDown(() {
      handler.dispose();
      debugDefaultTargetPlatformOverride = null;
    });

    test('names the open library before reading the inbox', () async {
      store.batches.addAll({id: ownerA, nextId: 'live/$libraryB live/b'});
      handler.init();
      await handler.checkPendingIntents();
      expect(store.calls.take(3), ['owner', 'pending', 'complete']);
      expect(store.batches.keys, [nextId]);
      expect(opened.single.syncId, id);
    });

    test('an unusable or covered library imports nothing', () async {
      store.batches[id] = ownerA;
      signedIn = 'b';
      handler.init();
      await handler.checkPendingIntents();
      signedIn = 'a';
      await prefs.setString('account_files.live.active', libraryB);
      await handler.checkPendingIntents();
      expect(store.calls, isNot(contains('pending')));
      expect(store.batches, {id: ownerA});

      await library(libraryA, 'a');
      await handler.checkPendingIntents();
      expect(opened, hasLength(1));
    });

    test(
      'sign-out waits for one batch, keeps it and starts no other',
      () async {
        store.batches.addAll({id: ownerA, nextId: ownerA});
        final reached = Completer<void>();
        final release = Completer<void>();
        importer.beforeSave = () {
          reached.complete();
          return release.future;
        };
        handler.init();
        await reached.future;
        var paused = false;
        final pause = handler.pauseForSignOut().then((_) => paused = true);
        await pumpEventQueue();
        expect(store.calls.last, 'seal');
        expect(paused, isFalse);
        release.complete();
        await pause;
        expect(importer.calls, 1);
        expect(opened, isEmpty, reason: 'it would cover the signed-out screen');
        expect(store.batches.keys, [id, nextId]);

        importer.beforeSave = null;
        await pumpEventQueue();
        expect(store.calls.last, 'seal', reason: 'no library is open');
        await db.delete('note');
        await library(libraryB, 'b');
        handler.resumeAfterSignOut();
        await handler.checkPendingIntents();
        expect(await db.query('note'), isEmpty);
        expect(store.batches.keys, [id, nextId]);
      },
    );

    test('sign-out stops a batch before its note is saved', () async {
      store.batches.addAll({id: ownerA});
      final reached = Completer<void>();
      final release = Completer<void>();
      importer.beforeSave = () {
        reached.complete();
        return release.future;
      };
      handler.init();
      await reached.future;
      final pause = handler.pauseForSignOut();
      release.complete();
      await pause;
      expect(await db.query('note'), isEmpty);
      expect(store.calls, isNot(contains('failed')));
      expect(store.calls, isNot(contains('complete')));
      expect(store.batches.keys, [id]);
    });

    test(
      'a batch that fails during sign-out is not followed by others',
      () async {
        store.batches.addAll({id: ownerA, nextId: ownerA});
        final reached = Completer<void>();
        final release = Completer<void>();
        importer.beforeSave = () async {
          if (!reached.isCompleted) reached.complete();
          await release.future;
          throw const FileSystemException('Locked');
        };
        handler.init();
        await reached.future;
        final pause = handler.pauseForSignOut();
        release.complete();
        await pause;
        expect(importer.calls, 1);
        expect(store.batches.keys, [id, nextId]);
      },
    );

    test('a sign-out that cannot seal the inbox fails', () async {
      store.sealError = PlatformException(code: 'image_share_failed');
      await expectLater(
        handler.pauseForSignOut(),
        throwsA(isA<PlatformException>()),
      );
      store.sealError = PlatformException(code: 'image_share_unavailable');
      await handler.pauseForSignOut();
    });

    testWidgets('a batch that could not be claimed is offered again', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: AppState.navigatorKey,
          scaffoldMessengerKey: AppState.scaffoldMessengerKey,
          localizationsDelegates: betterKeepLocalizationDelegates,
          supportedLocales: betterKeepSupportedLocales,
          home: const Scaffold(),
        ),
      );
      store.unowned.add(id);
      store.adoptError = PlatformException(code: 'image_share_failed');
      Future<void> check() async {
        await tester.runAsync(() async {
          handler.init();
          await handler.checkPendingIntents();
          await pumpEventQueue();
        });
        await tester.pumpAndSettle();
      }

      await check();
      await tester.tap(find.text('Add'));
      await tester.pump();
      await tester.runAsync(pumpEventQueue);
      await tester.pump();
      expect(find.textContaining('Something went wrong'), findsOneWidget);
      expect(store.unowned, [id]);
      await tester.pumpAndSettle();

      store.adoptError = null;
      await check();
      expect(find.textContaining('1 earlier share '), findsOneWidget);
      await tester.tap(find.text('Add'));
      await tester.pump();
      await tester.runAsync(pumpEventQueue);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
      expect(opened.single.syncId, id);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('a claimed batch is imported at once', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: AppState.navigatorKey,
          localizationsDelegates: betterKeepLocalizationDelegates,
          supportedLocales: betterKeepSupportedLocales,
          home: const Scaffold(),
        ),
      );
      store.unowned.add(id);
      await tester.runAsync(() async {
        handler.init();
        await handler.checkPendingIntents();
        await pumpEventQueue();
      });
      await tester.pumpAndSettle();
      expect(importer.calls, 0);
      await tester.tap(find.text('Add'));
      await tester.pump();
      await tester.runAsync(pumpEventQueue);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
      expect(opened.single.syncId, id);
      expect(store.batches, isEmpty);
      debugDefaultTargetPlatformOverride = null;
    });
  });
}

class _NoIntent extends ReceiveSharingIntent {
  @override
  Stream<List<SharedMediaFile>> getMediaStream() => const Stream.empty();
  @override
  Future<List<SharedMediaFile>> getInitialMedia() async => [];
}

/// The native store's contract: batches reach only the library that is named.
class _Store {
  final calls = <String>[];
  final batches = <String, String?>{};
  final unowned = <String>{};
  String? current;
  PlatformException? sealError;
  PlatformException? adoptError;

  void install() => TestDefaultBinaryMessengerBinding
      .instance
      .defaultBinaryMessenger
      .setMockMethodCallHandler(IosImageShareInbox.channel, (call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'owner':
            final owner = call.arguments as Map;
            current = '${owner['library']} ${owner['account']}';
          case 'seal':
            if (sealError case final error?) throw error;
            current = null;
          case 'pending':
            return [
              for (final MapEntry(:key, :value) in batches.entries)
                if (value != null && value == current)
                  {
                    'id': key,
                    'paths': ['/inbox/$key.png'],
                  },
            ];
          case 'unowned':
            return current == null ? <String>[] : unowned.toList();
          case 'adopt':
            if (adoptError case final error?) throw error;
            for (final id in (call.arguments as List).cast<String>()) {
              if (unowned.remove(id)) batches[id] = current;
            }
          case 'complete':
            batches.remove(call.arguments);
        }
        return null;
      });
}

class _Importer extends SharedImageNoteService {
  var calls = 0;
  var fail = false;
  Object failure = const SharedImageImportException(
    '/inbox/one.png',
    FormatException('Invalid image'),
  );
  final failIds = <String>{};
  List<String> paths = [];
  Future<void> Function()? beforeSave;

  @override
  Future<Note> create(
    List<SharedMediaFile> images, {
    String? shareId,
    bool Function()? isCancelled,
  }) async {
    calls++;
    if (fail || failIds.contains(shareId)) {
      throw failure;
    }
    await beforeSave?.call();
    if (isCancelled?.call() ?? false) throw const SharedImageImportCancelled();
    paths = images.map((image) => image.path).toList();
    final note = Note(
      // This stub skips image I/O, so saves can occur in the same millisecond.
      id: calls,
      title: 'Shared images',
      syncId: shareId,
      content: jsonEncode([
        {'insert': 'Images\n'},
      ]),
    );
    expect(await note.save(false), greaterThan(0));
    return note;
  }
}
